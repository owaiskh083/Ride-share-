# Why RideShare uses two databases

The project stores the same trips in two stores, on purpose:

| Store | Holds | Reason |
|---|---|---|
| PostgreSQL `rideshare` | zones, riders, drivers, vehicles, trips, fares, payments, ratings, audit log | Money, references and reporting need transactions, foreign keys and joins. |
| MongoDB `rideshare_mongo.trip_telemetry` | one document per trip: route LineString, every GPS ping, device, app version | A trip's GPS path is read as one unit and is a long list of points. |

## The document shape

```json
{
  "trip_id": 653,
  "driver_id": 41,
  "vehicle_category": "sedan",
  "pickup":  { "zone": "MG Road",
               "loc": { "type": "Point", "coordinates": [77.6042, 12.9748] } },
  "dropoff": { "zone": "Whitefield",
               "loc": { "type": "Point", "coordinates": [77.7511, 12.9702] } },
  "started_at": "2025-10-03T09:12:00Z",
  "ended_at":   "2025-10-03T09:58:00Z",
  "distance_km": 18.55,
  "duration_min": 46.0,
  "surge_multiplier": 1.4,
  "avg_speed_kmph": 24.2,
  "route": { "type": "LineString", "coordinates": [[77.6042, 12.9748], "..."] },
  "samples": [
    { "seq": 0, "ts": "2025-10-03T09:12:00Z",
      "loc": { "type": "Point", "coordinates": [77.6042, 12.9748] },
      "speed_kmph": 11.4, "heading_deg": 214 }
  ],
  "device": { "make": "Samsung", "model": "Galaxy A54", "os": "Android 14" },
  "app_version": "9.0.0"
}
```

Indexes: `route` (2dsphere), `samples.loc` (multikey 2dsphere), `pickup.loc`
(2dsphere), `pickup.zone`, and a compound `(driver_id, started_at)` for the
"last trips of this driver" read.

## The same question in both stores

**Average speed per time band.**

MongoDB - one `$group`, because the pings already sit inside the document:

```javascript
db.trip_telemetry.aggregate([
  { $group: {
      _id: { $switch: { branches: [
          { case: { $lt: [{ $hour: { date: "$started_at", timezone: "+05:30" } }, 11] }, then: "morning" },
          { case: { $lt: [{ $hour: { date: "$started_at", timezone: "+05:30" } }, 22] }, then: "evening" }
      ], default: "night" } },
      trips: { $sum: 1 },
      avg_speed: { $avg: "$avg_speed_kmph" } } }
])
```

PostgreSQL - needs a `trip_gps(trip_id, seq, ts, lat, lng, speed)` table with
about 38,000 rows for the same 1,232 trips, then a join and an `AVG`:

```sql
SELECT CASE WHEN EXTRACT(HOUR FROM t.requested_at) < 11 THEN 'morning'
            WHEN EXTRACT(HOUR FROM t.requested_at) < 22 THEN 'evening'
            ELSE 'night' END AS band,
       COUNT(DISTINCT g.trip_id), AVG(g.speed_kmph)
FROM trip_gps g JOIN trips t USING (trip_id)
GROUP BY 1;
```

**Revenue by zone with rider segments** is the reverse: four joins and a
window function in SQL, a `$lookup` chain (or duplicated data) in MongoDB.

## What MongoDB buys us here

* **One read per trip.** Loading a trip for the app is a single document
  fetch instead of 1 + N ping rows.
* **Geospatial queries are first class.** `$geoNear` (trips that started
  within 1.5 km of MG Road), `$geoWithin` (pings inside a polygon) and
  `$near` on a LineString (routes passing within 300 m of a point) all use
  one 2dsphere index. In PostgreSQL the ping table would need PostGIS plus an
  extra `geometry` column.
* **No migration when a device adds a field.** A new sensor can be written
  into `samples` without an `ALTER TABLE` on a 38,000-row table.

## What MongoDB costs us

* **No referential integrity.** Nothing stops a telemetry document naming a
  `driver_id` that was deleted. The ETL is the only writer, and the foreign
  key lives in PostgreSQL; a nightly reconciliation query catches drift.
* **Document growth.** A trip of 40 pings is fine; a 24-hour delivery route
  with a ping a second would hit the 16 MB document limit. That is why
  `samples` is capped at one ping per ~350 m, and why long-haul telemetry
  would move to a time-series collection instead.
* **Cross-store reporting.** Fleet KPIs cannot join across the two stores;
  the notebook reads each one separately.

## Practical rule used in this project

* Transactional truth (who, what, how much) → **PostgreSQL**.
* High-volume sensor detail attached to one entity → **MongoDB**.
* Never store money in MongoDB; never store a 40-point GPS path in one
  PostgreSQL row.
