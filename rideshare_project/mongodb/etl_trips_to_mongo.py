#!/usr/bin/env python3
"""
Load GPS trip telemetry from PostgreSQL into MongoDB.

The relational model stores one row per trip. The document model stores the
whole trip, with every GPS ping nested inside it, because a trip is read as
a single unit: "give me the route of trip 1523". A 60-ping GPS path would
mean 60 rows and a join in SQL; here it is one embedded array.

Reads:  PostgreSQL rideshare.trips, zones, vehicles
Writes: MongoDB rideshare_mongo.trip_telemetry

Idempotent: the collection is rebuilt on every run.

Usage:  python3 mongodb/etl_trips_to_mongo.py [--limit N]
"""
from __future__ import annotations

import argparse
import math
import os
import random
from datetime import datetime, timedelta

import psycopg2
import psycopg2.extras
from pymongo import ASCENDING, DESCENDING, MongoClient

PG_DSN = os.environ.get("PG_DSN", "host=localhost dbname=app user=ubuntu password=ubuntu")
MONGO_URI = os.environ.get("MONGO_URI", "mongodb://127.0.0.1:27017")
DB_NAME = "rideshare_mongo"
COLLECTION = "trip_telemetry"

DEVICES = [
    ("Samsung", "Galaxy A54"), ("Xiaomi", "Redmi Note 13"), ("OnePlus", "Nord CE"),
    ("Google", "Pixel 7a"), ("Realme", "Narzo 60"), ("Vivo", "T2x"),
]
APP_VERSIONS = ["8.14.2", "8.15.0", "8.16.1", "9.0.0"]

# Metres per degree at Bengaluru's latitude (~12.97 N).
M_PER_DEG_LAT = 110_574.0
M_PER_DEG_LNG = 108_300.0


def haversine_m(lat1, lng1, lat2, lng2) -> float:
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dlat = p2 - p1
    dlng = math.radians(lng2 - lng1)
    h = math.sin(dlat / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dlng / 2) ** 2
    return 2 * 6_371_000 * math.asin(math.sqrt(h))


def build_path(start, end, distance_km, duration_min, rng):
    """Interpolate a jittered GPS path between pickup and drop-off.

    Returns (coordinates, samples). Coordinates are GeoJSON order [lng, lat].
    """
    lat1, lng1 = start
    lat2, lng2 = end
    # Roughly one ping per 0.35 km, bounded so short trips still have a path.
    n = max(2, min(40, int(distance_km / 0.35) + 2))
    coordinates, samples = [], []
    total_seconds = max(60.0, duration_min * 60)
    bearing = math.atan2(lng2 - lng1, lat2 - lat1)

    for i in range(n):
        t = i / (n - 1)
        # Roads are not straight: add a smooth lateral detour that peaks mid-trip.
        bend = math.sin(math.pi * t) * rng.uniform(-0.0009, 0.0009)
        lat = lat1 + (lat2 - lat1) * t + bend * math.cos(bearing)
        lng = lng1 + (lng2 - lng1) * t - bend * math.sin(bearing)
        # Traffic-aware speed: slower in the middle of the trip.
        speed = max(4.0, rng.gauss(24.0, 7.0) * (1.0 - 0.35 * math.sin(math.pi * t)))
        ts = datetime.fromtimestamp(0)
        coordinates.append([round(lng, 6), round(lat, 6)])
        samples.append({
            "seq": i,
            "offset_s": int(total_seconds * t),
            "loc": {"type": "Point", "coordinates": [round(lng, 6), round(lat, 6)]},
            "speed_kmph": round(speed, 1),
            "heading_deg": int((math.degrees(bearing) + 360) % 360),
        })
    return coordinates, samples


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--limit", type=int, default=0, help="only load the first N trips")
    args = ap.parse_args()

    with psycopg2.connect(PG_DSN) as conn:
        cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        sql = """
            SELECT t.trip_id, t.rider_id, t.driver_id, t.pickup_zone_id, t.dropoff_zone_id,
                   t.pickup_at, t.completed_at, t.distance_km, t.duration_min,
                   t.surge_multiplier,
                   pz.zone_name AS pickup_zone, pz.zone_type AS pickup_type,
                   pz.center_lat AS p_lat, pz.center_lng AS p_lng,
                   dz.zone_name AS dropoff_zone,
                   dz.center_lat AS d_lat, dz.center_lng AS d_lng,
                   v.category
            FROM rideshare.trips t
            JOIN rideshare.zones pz    ON pz.zone_id = t.pickup_zone_id
            JOIN rideshare.zones dz    ON dz.zone_id = t.dropoff_zone_id
            JOIN rideshare.vehicles v  ON v.vehicle_id = t.vehicle_id
            WHERE t.trip_status = 'completed'
              AND t.pickup_at IS NOT NULL AND t.completed_at IS NOT NULL
            ORDER BY t.trip_id
        """
        if args.limit:
            sql += f" LIMIT {int(args.limit)}"
        cur.execute(sql)
        rows = cur.fetchall()

    client = MongoClient(MONGO_URI, serverSelectionTimeoutMS=5000)
    db = client[DB_NAME]
    db[COLLECTION].drop()

    rng = random.Random(42)
    docs = []
    for r in rows:
        # Real pickups happen near the zone centre, not exactly on it, so the
        # demos of $geoNear/$geoWithin see spread-out points.
        start_pt = (float(r["p_lat"]) + rng.gauss(0, 0.0016),
                    float(r["p_lng"]) + rng.gauss(0, 0.0016))
        end_pt = (float(r["d_lat"]) + rng.gauss(0, 0.0016),
                  float(r["d_lng"]) + rng.gauss(0, 0.0016))
        coordinates, samples = build_path(
            start_pt, end_pt,
            float(r["distance_km"]), float(r["duration_min"]), rng,
        )
        started = r["pickup_at"]
        for s in samples:
            s["ts"] = started + timedelta(seconds=s.pop("offset_s"))
        make, model = rng.choice(DEVICES)

        # A few trips contain a "harsh event": one ping far above normal speed.
        if rng.random() < 0.04:
            hot = rng.randrange(len(samples))
            samples[hot]["speed_kmph"] = round(rng.uniform(85.0, 130.0), 1)
            samples[hot]["harsh_event"] = True

        docs.append({
            "trip_id": r["trip_id"],
            "rider_id": r["rider_id"],
            "driver_id": r["driver_id"],
            "vehicle_category": r["category"],
            "city": "Bengaluru",
            "pickup": {
                "zone": r["pickup_zone"],
                "zone_type": r["pickup_type"],
                "loc": {"type": "Point",
                        "coordinates": [round(start_pt[1], 6), round(start_pt[0], 6)]},
            },
            "dropoff": {
                "zone": r["dropoff_zone"],
                "loc": {"type": "Point",
                        "coordinates": [round(end_pt[1], 6), round(end_pt[0], 6)]},
            },
            "started_at": started,
            "ended_at": r["completed_at"],
            "distance_km": float(r["distance_km"]),
            "duration_min": float(r["duration_min"]),
            "surge_multiplier": float(r["surge_multiplier"]),
            "avg_speed_kmph": round(float(r["distance_km"]) / (float(r["duration_min"]) / 60), 1),
            "route": {"type": "LineString", "coordinates": coordinates},
            "samples": samples,
            "device": {"make": make, "model": model,
                       "os": rng.choice(["Android 13", "Android 14", "Android 15"])},
            "app_version": rng.choice(APP_VERSIONS),
        })

    if not docs:
        raise SystemExit("no completed trips found in PostgreSQL - load sql/02_data.sql first")

    db[COLLECTION].insert_many(docs, ordered=False)

    # Indexes: the geospatial one is the reason this lives in MongoDB.
    db[COLLECTION].create_index([("route", "2dsphere")], name="ix_route_2dsphere")
    db[COLLECTION].create_index([("samples.loc", "2dsphere")], name="ix_sample_2dsphere")
    db[COLLECTION].create_index([("pickup.loc", "2dsphere")], name="ix_pickup_2dsphere")
    db[COLLECTION].create_index([("driver_id", ASCENDING), ("started_at", DESCENDING)],
                                name="ix_driver_started")
    db[COLLECTION].create_index([("pickup.zone", ASCENDING)], name="ix_pickup_zone")
    db[COLLECTION].create_index([("started_at", DESCENDING)], name="ix_started_at")

    print(f"loaded {len(docs)} trip documents "
          f"({sum(len(d['samples']) for d in docs)} GPS pings) into {DB_NAME}.{COLLECTION}")
    print("indexes:", ", ".join(i["name"] for i in db[COLLECTION].list_indexes()))
    client.close()


if __name__ == "__main__":
    main()
