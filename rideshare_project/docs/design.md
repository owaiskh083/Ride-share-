# RideShare - database design

## 1. Entity-relationship diagram

```mermaid
erDiagram
    ZONES ||--o{ RIDERS        : "home zone"
    ZONES ||--o{ DRIVERS       : "home zone"
    ZONES ||--o{ TRIPS         : "pickup"
    ZONES ||--o{ TRIPS         : "dropoff"

    RIDERS     ||--o{ TRIPS    : books
    DRIVERS    ||--o{ TRIPS    : drives
    DRIVERS    ||--o{ VEHICLES : owns
    VEHICLES   ||--o{ TRIPS    : "used in"

    FARE_RULES }o--|| VEHICLES : "category tariff"
    TRIPS ||--|| FARES         : "billed by"
    TRIPS ||--|| PAYMENTS      : "settled by"
    TRIPS ||--o| TRIP_RATINGS  : "rated by"
    TRIPS ||--o{ TRIP_STATUS_LOG : "audited"

    ZONES {
        serial   zone_id PK
        varchar  zone_name
        varchar  city
        varchar  zone_type
        numeric  center_lat
        numeric  center_lng
    }
    RIDERS {
        serial   rider_id PK
        varchar  full_name
        varchar  email UK
        date     signup_date
        int      home_zone_id FK
        boolean  is_active
    }
    DRIVERS {
        serial   driver_id PK
        varchar  full_name
        varchar  license_number UK
        date     joined_date
        int      home_zone_id FK
        varchar  driver_status
    }
    VEHICLES {
        serial   vehicle_id PK
        int      driver_id FK
        varchar  plate_number UK
        varchar  category
        smallint seats
        boolean  is_active
    }
    FARE_RULES {
        varchar  category PK
        numeric  base_fare
        numeric  per_km
        numeric  per_min
        numeric  min_fare
    }
    TRIPS {
        bigserial trip_id PK
        int       rider_id FK
        int       driver_id FK
        int       vehicle_id FK
        int       pickup_zone_id FK
        int       dropoff_zone_id FK
        timestamp requested_at
        timestamp accepted_at
        timestamp completed_at
        varchar   trip_status
        numeric   distance_km
        numeric   surge_multiplier
    }
    FARES {
        bigserial fare_id PK
        bigint    trip_id FK, UK
        numeric   base_fare
        numeric   distance_fare
        numeric   time_fare
        numeric   surge_component
        numeric   total_fare
    }
    PAYMENTS {
        bigserial payment_id PK
        bigint    trip_id FK, UK
        numeric   amount
        varchar   payment_method
        varchar   payment_status
    }
    TRIP_RATINGS {
        bigint   trip_id PK, FK
        smallint rider_rating
        smallint driver_rating
        varchar  rider_comment
    }
    TRIP_STATUS_LOG {
        bigserial log_id PK
        bigint    trip_id FK
        varchar   old_status
        varchar   new_status
        timestamp changed_at
    }
```

The GPS half of the model is not relational: `trip_telemetry` in MongoDB
(one document per trip, pings embedded). See `docs/sql_vs_nosql.md`.

## 2. Why this is in third normal form

The starting point for a naive design would be one wide `trips` table holding
the driver name, car model, fare rate, zone names, payment method and rating
on every row. That table is not even in 1NF once it stores a list of GPS
points, and it repeats hundreds of facts per trip.

**1NF - atomic values.** Every column holds one value. The GPS path, which is
a list, is deliberately *not* in PostgreSQL; it lives in a document where a
list is a first-class value.

**2NF - no partial dependency.** Each table has a single-column surrogate key
(`trip_id`, `driver_id`, ...), so no non-key attribute can depend on part of a
composite key. The only composite candidate keys are natural ones
(`zones(city, zone_name)`), and they are enforced by a UNIQUE constraint
rather than used as the primary key.

**3NF - no transitive dependency.** Each dependency chain was broken:

| Old (transitive) dependency | Broken into |
|---|---|
| `trip_id -> vehicle_id -> category` | `trips.vehicle_id`, `vehicles.category` |
| `category -> base_fare, per_km, per_min` | `fare_rules(category, ...)` |
| `trip_id -> rider_id -> full_name, email` | `riders` |
| `trip_id -> pickup_zone_id -> zone_name, city` | `zones` |
| `trip_id -> fare_id -> total_fare` | `fares` (1:1, its own lifecycle) |
| `trip_id -> payment_method, payment_status` | `payments` (1:1, may be retried) |
| `trip_id -> driver_rating, rider_rating` | `trip_ratings` (optional, arrives later) |

Non-key → non-key dependencies left in the schema are only *derived* money
columns (`distance_fare`, `time_fare`, `surge_component`, `total_fare`). Those
are written by trigger, never by hand, so they cannot drift from the rule that
produced them.

### Why fares and payments are separate tables

They look 1:1 with `trips`, which a purist could collapse. They are kept apart
because they have different lifecycles and different owners: a fare is priced
the moment the trip completes (trigger), while a payment can be pending,
failed and retried. Keeping them separate also lets the finance report read
money without touching trip telemetry.

## 3. Objects created

**Tables (10):** `zones`, `riders`, `drivers`, `vehicles`, `fare_rules`,
`trips`, `fares`, `payments`, `trip_ratings`, `trip_status_log`.

**Triggers (3):**

| Trigger | Timing | What it does |
|---|---|---|
| `trg_trip_completion_fare` | AFTER INSERT/UPDATE OF trip_status on `trips` | When a trip reaches `completed`, reads the tariff for the vehicle category from `fare_rules` and inserts (or refreshes) the `fares` row. |
| `trg_fare_autocalculate` | BEFORE INSERT/UPDATE on `fares` | Derives `total_fare = base + distance + time + surge - discount`, floored at 0. |
| `trg_trip_status_audit` | AFTER UPDATE OF trip_status on `trips` | Appends `(old_status, new_status)` to `trip_status_log`. |

The second trigger is what makes the money columns trustworthy: any client -
the app, the notebook, an ad-hoc `UPDATE` - gets the same total.

**Views (5):**

| View | Answers |
|---|---|
| `vw_driver_performance` | Trips, cancellations, earnings, ratings per driver |
| `vw_zone_hourly_demand` | Requests, wait time and surge per zone and hour |
| `vw_rider_activity` | Lifetime spend and recency per rider |
| `vw_daily_revenue` | Daily gross revenue split by payment method |
| `vw_od_matrix` | Origin-destination pairs with distance and fare |

**Indexes:** every foreign key used in a join (`driver_id`, `rider_id`,
`pickup_zone_id`, `dropoff_zone_id`), the timestamp used for time filters
(`requested_at`), `trip_status`, plus payment method/status for the finance
queries. `sql/03_queries.sql` Q17 shows the planner using
`idx_trips_requested_at` with an `EXPLAIN (ANALYZE, BUFFERS)`.

## 4. Constraints that keep the data honest

* `trips` CHECKs enforce the time ordering `requested_at <= accepted_at <=
  pickup_at <= completed_at`, positive distance and duration, surge between
  1.0 and 3.0, and require distance/duration/completion time whenever the
  status is `completed`.
* `fares.trip_id` and `payments.trip_id` are UNIQUE: one bill, one settlement.
* `trip_ratings` checks both ratings are 1..5.
* `ON DELETE CASCADE` on child rows of a trip, `RESTRICT` on the driver and
  rider references so a trip can never lose its participants.

## 5. Data volume

`sql/02_data.sql` loads 24 zones, 150 riders, 80 drivers, 85 vehicles,
1,508 trips, 1,232 fares, 1,232 payments and 1,123 ratings, plus 24 audit-log
rows from the trigger demonstration at the end of the file. That is far above
the 500-row minimum; the trips span 60 days so time-series analysis is
meaningful.
