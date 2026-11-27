-- =====================================================================
-- RideShare: Cab Trip and Driver Performance Analytics
-- DBMS for Analytics - Project 10
-- Schema definition (PostgreSQL 14+)
--
-- Normal form: every table is in 3NF.
--   * 1NF: all columns are atomic; the GPS "path" is deliberately kept
--          out of PostgreSQL and lives in MongoDB (see mongodb/).
--   * 2NF: every table has a single-column surrogate primary key, so no
--          non-key column depends on part of a key.
--   * 3NF: no non-key column depends on another non-key column
--          (fare rates moved to fare_rules, vehicle attributes to
--          vehicles, status history to trip_status_log).
--
-- Run order: 01_schema.sql -> 02_data.sql -> 03_queries.sql
-- =====================================================================

DROP SCHEMA IF EXISTS rideshare CASCADE;
CREATE SCHEMA rideshare;
SET search_path TO rideshare, public;

-- ---------------------------------------------------------------------
-- 1. zones: the city is divided into operational pickup/drop zones.
-- ---------------------------------------------------------------------
CREATE TABLE zones (
    zone_id      SERIAL PRIMARY KEY,
    zone_name    VARCHAR(60)  NOT NULL,
    city         VARCHAR(60)  NOT NULL,
    zone_type    VARCHAR(20)  NOT NULL,          -- airport, business, residential, nightlife, transit
    center_lat   NUMERIC(9,6) NOT NULL,
    center_lng   NUMERIC(9,6) NOT NULL,
    CONSTRAINT uq_zone_city_name UNIQUE (city, zone_name),
    CONSTRAINT ck_zone_type CHECK (zone_type IN ('airport','business','residential','nightlife','transit')),
    CONSTRAINT ck_zone_lat CHECK (center_lat BETWEEN -90 AND 90),
    CONSTRAINT ck_zone_lng CHECK (center_lng BETWEEN -180 AND 180)
);

-- ---------------------------------------------------------------------
-- 2. riders: people who book trips.
-- ---------------------------------------------------------------------
CREATE TABLE riders (
    rider_id      SERIAL PRIMARY KEY,
    full_name     VARCHAR(80)  NOT NULL,
    email         VARCHAR(120) NOT NULL,
    phone         VARCHAR(20)  NOT NULL,
    signup_date   DATE         NOT NULL,
    home_zone_id  INTEGER      REFERENCES zones(zone_id) ON DELETE SET NULL,
    is_active     BOOLEAN      NOT NULL DEFAULT TRUE,
    CONSTRAINT uq_rider_email UNIQUE (email),
    CONSTRAINT ck_rider_signup CHECK (signup_date >= DATE '2022-01-01')
);

-- ---------------------------------------------------------------------
-- 3. drivers: fleet partners who accept trips.
-- ---------------------------------------------------------------------
CREATE TABLE drivers (
    driver_id       SERIAL PRIMARY KEY,
    full_name       VARCHAR(80)  NOT NULL,
    email           VARCHAR(120) NOT NULL,
    phone           VARCHAR(20)  NOT NULL,
    license_number  VARCHAR(20)  NOT NULL,
    joined_date     DATE         NOT NULL,
    home_zone_id    INTEGER      REFERENCES zones(zone_id) ON DELETE SET NULL,
    driver_status   VARCHAR(15)  NOT NULL DEFAULT 'active',  -- active, inactive, suspended
    CONSTRAINT uq_driver_email   UNIQUE (email),
    CONSTRAINT uq_driver_license UNIQUE (license_number),
    CONSTRAINT ck_driver_status  CHECK (driver_status IN ('active','inactive','suspended'))
);

-- ---------------------------------------------------------------------
-- 4. vehicles: one current vehicle per driver (1:N kept for history).
-- ---------------------------------------------------------------------
CREATE TABLE vehicles (
    vehicle_id    SERIAL PRIMARY KEY,
    driver_id     INTEGER      NOT NULL REFERENCES drivers(driver_id) ON DELETE CASCADE,
    plate_number  VARCHAR(15)  NOT NULL,
    make          VARCHAR(30)  NOT NULL,
    model         VARCHAR(40)  NOT NULL,
    model_year    SMALLINT     NOT NULL,
    category      VARCHAR(15)  NOT NULL,         -- mini, sedan, suv, premium
    seats         SMALLINT     NOT NULL,
    is_active     BOOLEAN      NOT NULL DEFAULT TRUE,
    CONSTRAINT uq_vehicle_plate UNIQUE (plate_number),
    CONSTRAINT ck_vehicle_cat   CHECK (category IN ('mini','sedan','suv','premium')),
    CONSTRAINT ck_vehicle_year  CHECK (model_year BETWEEN 2005 AND 2030),
    CONSTRAINT ck_vehicle_seats CHECK (seats BETWEEN 2 AND 8)
);

-- ---------------------------------------------------------------------
-- 5. fare_rules: tariff per vehicle category (keeps rates out of fares).
-- ---------------------------------------------------------------------
CREATE TABLE fare_rules (
    category      VARCHAR(15)   PRIMARY KEY,
    base_fare     NUMERIC(6,2)  NOT NULL,
    per_km        NUMERIC(6,2)  NOT NULL,
    per_min       NUMERIC(6,2)  NOT NULL,
    min_fare      NUMERIC(6,2)  NOT NULL,
    cancellation_fee NUMERIC(6,2) NOT NULL DEFAULT 0,
    CONSTRAINT ck_rule_positive CHECK (base_fare >= 0 AND per_km >= 0 AND per_min >= 0 AND min_fare >= 0)
);

-- ---------------------------------------------------------------------
-- 6. trips: the central fact table. One row per booking request.
-- ---------------------------------------------------------------------
CREATE TABLE trips (
    trip_id          BIGSERIAL PRIMARY KEY,
    rider_id         INTEGER     NOT NULL REFERENCES riders(rider_id)   ON DELETE RESTRICT,
    driver_id        INTEGER     NOT NULL REFERENCES drivers(driver_id) ON DELETE RESTRICT,
    vehicle_id       INTEGER     NOT NULL REFERENCES vehicles(vehicle_id) ON DELETE RESTRICT,
    pickup_zone_id   INTEGER     NOT NULL REFERENCES zones(zone_id) ON DELETE RESTRICT,
    dropoff_zone_id  INTEGER     NOT NULL REFERENCES zones(zone_id) ON DELETE RESTRICT,
    requested_at     TIMESTAMP   NOT NULL,
    accepted_at      TIMESTAMP,
    pickup_at        TIMESTAMP,
    completed_at     TIMESTAMP,
    trip_status      VARCHAR(12) NOT NULL DEFAULT 'requested', -- requested, accepted, ongoing, completed, cancelled
    distance_km      NUMERIC(6,2),
    duration_min     NUMERIC(6,2),
    surge_multiplier NUMERIC(3,2) NOT NULL DEFAULT 1.00,
    CONSTRAINT ck_trip_status CHECK (trip_status IN ('requested','accepted','ongoing','completed','cancelled')),
    CONSTRAINT ck_trip_times  CHECK (accepted_at IS NULL OR accepted_at >= requested_at),
    CONSTRAINT ck_trip_pickup CHECK (pickup_at   IS NULL OR pickup_at  >= accepted_at),
    CONSTRAINT ck_trip_done   CHECK (completed_at IS NULL OR completed_at >= pickup_at),
    CONSTRAINT ck_trip_dist   CHECK (distance_km IS NULL OR distance_km > 0),
    CONSTRAINT ck_trip_dur    CHECK (duration_min IS NULL OR duration_min > 0),
    CONSTRAINT ck_trip_surge  CHECK (surge_multiplier BETWEEN 1.00 AND 3.00),
    CONSTRAINT ck_trip_complete_fields CHECK (
        trip_status <> 'completed'
        OR (completed_at IS NOT NULL AND distance_km IS NOT NULL AND duration_min IS NOT NULL)
    )
);

-- ---------------------------------------------------------------------
-- 7. fares: the money side of a completed trip (1:1 with trip).
--    distance_fare, time_fare, surge_component and total_fare are
--    DERIVED columns written by trigger trg_fare_autocalculate.
-- ---------------------------------------------------------------------
CREATE TABLE fares (
    fare_id          BIGSERIAL PRIMARY KEY,
    trip_id          BIGINT       NOT NULL,
    base_fare        NUMERIC(7,2) NOT NULL,
    distance_fare    NUMERIC(7,2) NOT NULL DEFAULT 0,
    time_fare        NUMERIC(7,2) NOT NULL DEFAULT 0,
    surge_component  NUMERIC(7,2) NOT NULL DEFAULT 0,
    discount         NUMERIC(7,2) NOT NULL DEFAULT 0,
    total_fare       NUMERIC(7,2) NOT NULL DEFAULT 0,
    currency         CHAR(3)      NOT NULL DEFAULT 'INR',
    CONSTRAINT uq_fare_trip UNIQUE (trip_id),
    CONSTRAINT fk_fare_trip FOREIGN KEY (trip_id) REFERENCES trips(trip_id) ON DELETE CASCADE,
    CONSTRAINT ck_fare_discount CHECK (discount >= 0)
);

-- ---------------------------------------------------------------------
-- 8. payments: one settlement row per fare.
-- ---------------------------------------------------------------------
CREATE TABLE payments (
    payment_id      BIGSERIAL PRIMARY KEY,
    trip_id         BIGINT       NOT NULL,
    amount          NUMERIC(8,2) NOT NULL,
    payment_method  VARCHAR(15)  NOT NULL,   -- upi, card, wallet, cash
    payment_status  VARCHAR(12)  NOT NULL,   -- paid, pending, failed, refunded
    paid_at         TIMESTAMP,
    CONSTRAINT uq_payment_trip UNIQUE (trip_id),
    CONSTRAINT fk_payment_trip FOREIGN KEY (trip_id) REFERENCES trips(trip_id) ON DELETE CASCADE,
    CONSTRAINT ck_payment_money CHECK (amount > 0),
    CONSTRAINT ck_payment_method CHECK (payment_method IN ('upi','card','wallet','cash')),
    CONSTRAINT ck_payment_status CHECK (payment_status IN ('paid','pending','failed','refunded'))
);

-- ---------------------------------------------------------------------
-- 9. trip_ratings: both sides rate each other after a trip.
-- ---------------------------------------------------------------------
CREATE TABLE trip_ratings (
    trip_id        BIGINT       PRIMARY KEY,
    rider_rating   SMALLINT     NOT NULL,
    driver_rating  SMALLINT     NOT NULL,
    rider_comment  VARCHAR(200),
    rated_at       TIMESTAMP    NOT NULL DEFAULT now(),
    CONSTRAINT fk_rating_trip FOREIGN KEY (trip_id) REFERENCES trips(trip_id) ON DELETE CASCADE,
    CONSTRAINT ck_rider_rating  CHECK (rider_rating BETWEEN 1 AND 5),
    CONSTRAINT ck_driver_rating CHECK (driver_rating BETWEEN 1 AND 5)
);

-- ---------------------------------------------------------------------
-- 10. trip_status_log: append-only audit trail written by a trigger.
-- ---------------------------------------------------------------------
CREATE TABLE trip_status_log (
    log_id       BIGSERIAL PRIMARY KEY,
    trip_id      BIGINT      NOT NULL,
    old_status   VARCHAR(12),
    new_status   VARCHAR(12) NOT NULL,
    changed_at   TIMESTAMP   NOT NULL DEFAULT now(),
    CONSTRAINT fk_log_trip FOREIGN KEY (trip_id) REFERENCES trips(trip_id) ON DELETE CASCADE
);

-- ---------------------------------------------------------------------
-- Indexes for the analytical query patterns in 03_queries.sql
-- ---------------------------------------------------------------------
CREATE INDEX idx_trips_requested_at  ON trips (requested_at);
CREATE INDEX idx_trips_status        ON trips (trip_status);
CREATE INDEX idx_trips_driver        ON trips (driver_id);
CREATE INDEX idx_trips_rider         ON trips (rider_id);
CREATE INDEX idx_trips_pickup_zone   ON trips (pickup_zone_id);
CREATE INDEX idx_trips_dropoff_zone  ON trips (dropoff_zone_id);
CREATE INDEX idx_payments_method     ON payments (payment_method);
CREATE INDEX idx_payments_status     ON payments (payment_status);
CREATE INDEX idx_log_trip            ON trip_status_log (trip_id);

-- =====================================================================
-- TRIGGER 1: derive the money columns of a fare row.
--   total_fare = base + distance + time + surge - discount, floored at 0.
-- =====================================================================
CREATE OR REPLACE FUNCTION fn_fare_autocalculate()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.distance_fare   := ROUND(COALESCE(NEW.distance_fare, 0), 2);
    NEW.time_fare       := ROUND(COALESCE(NEW.time_fare, 0), 2);
    NEW.surge_component := ROUND(COALESCE(NEW.surge_component, 0), 2);
    NEW.discount        := ROUND(COALESCE(NEW.discount, 0), 2);
    NEW.total_fare      := GREATEST(
                               ROUND(NEW.base_fare + NEW.distance_fare + NEW.time_fare
                                     + NEW.surge_component - NEW.discount, 2),
                               0
                           );
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_fare_autocalculate
BEFORE INSERT OR UPDATE ON fares
FOR EACH ROW
EXECUTE FUNCTION fn_fare_autocalculate();

-- =====================================================================
-- TRIGGER 2: when a trip reaches 'completed', price it automatically
-- from fare_rules for that vehicle category and insert the fare row.
--   surge_component = surge-portion of the (base + distance) amount
-- =====================================================================
CREATE OR REPLACE FUNCTION fn_trip_completion_fare()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_category VARCHAR(15);
    v_rule     fare_rules%ROWTYPE;
    v_base     NUMERIC(7,2);
    v_dist     NUMERIC(7,2);
    v_time     NUMERIC(7,2);
    v_surge    NUMERIC(7,2);
BEGIN
    IF NEW.trip_status = 'completed'
       AND (TG_OP = 'INSERT' OR OLD.trip_status IS DISTINCT FROM 'completed') THEN

        SELECT v.category INTO v_category
        FROM vehicles v
        WHERE v.vehicle_id = NEW.vehicle_id;

        SELECT * INTO v_rule FROM fare_rules WHERE category = v_category;

        IF FOUND THEN
            v_base  := v_rule.base_fare;
            v_dist  := ROUND(NEW.distance_km * v_rule.per_km, 2);
            v_time  := ROUND(NEW.duration_min * v_rule.per_min, 2);
            v_surge := ROUND((v_base + v_dist) * (NEW.surge_multiplier - 1.0), 2);

            INSERT INTO fares (trip_id, base_fare, distance_fare, time_fare,
                               surge_component, discount, total_fare)
            VALUES (NEW.trip_id, v_base, v_dist, v_time, v_surge, 0, 0)
            ON CONFLICT (trip_id) DO UPDATE
               SET base_fare       = EXCLUDED.base_fare,
                   distance_fare   = EXCLUDED.distance_fare,
                   time_fare       = EXCLUDED.time_fare,
                   surge_component = EXCLUDED.surge_component;
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_trip_completion_fare
AFTER INSERT OR UPDATE OF trip_status, distance_km, duration_min, surge_multiplier ON trips
FOR EACH ROW
EXECUTE FUNCTION fn_trip_completion_fare();

-- =====================================================================
-- TRIGGER 3: audit every trip status change into trip_status_log.
-- =====================================================================
CREATE OR REPLACE FUNCTION fn_trip_status_audit()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    INSERT INTO trip_status_log (trip_id, old_status, new_status)
    VALUES (NEW.trip_id, OLD.trip_status, NEW.trip_status);
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_trip_status_audit
AFTER UPDATE OF trip_status ON trips
FOR EACH ROW
WHEN (OLD.trip_status IS DISTINCT FROM NEW.trip_status)
EXECUTE FUNCTION fn_trip_status_audit();

-- =====================================================================
-- VIEWS
-- =====================================================================

-- Driver level performance scorecard.
CREATE OR REPLACE VIEW vw_driver_performance AS
SELECT  d.driver_id,
        d.full_name                                        AS driver_name,
        d.driver_status,
        COUNT(t.trip_id)                                   AS total_trips,
        COUNT(*) FILTER (WHERE t.trip_status = 'completed')  AS completed_trips,
        COUNT(*) FILTER (WHERE t.trip_status = 'cancelled')  AS cancelled_trips,
        ROUND(100.0 * COUNT(*) FILTER (WHERE t.trip_status = 'cancelled')
              / NULLIF(COUNT(t.trip_id), 0), 2)            AS cancellation_pct,
        ROUND(COALESCE(SUM(f.total_fare) FILTER (WHERE t.trip_status = 'completed'), 0), 2)
                                                           AS total_earnings,
        ROUND(AVG(f.total_fare) FILTER (WHERE t.trip_status = 'completed'), 2)
                                                           AS avg_fare,
        ROUND(AVG(t.distance_km) FILTER (WHERE t.trip_status = 'completed'), 2)
                                                           AS avg_distance_km,
        ROUND(AVG(r.driver_rating), 2)                     AS avg_rider_rating,
        COUNT(r.trip_id)                                   AS rated_trips
FROM drivers d
LEFT JOIN trips        t ON t.driver_id = d.driver_id
LEFT JOIN fares        f ON f.trip_id   = t.trip_id
LEFT JOIN trip_ratings r ON r.trip_id   = t.trip_id
GROUP BY d.driver_id, d.full_name, d.driver_status;

-- Demand and price by zone and hour of day.
CREATE OR REPLACE VIEW vw_zone_hourly_demand AS
SELECT  z.zone_id,
        z.zone_name,
        z.zone_type,
        EXTRACT(HOUR FROM t.requested_at)::SMALLINT        AS hour_of_day,
        COUNT(*)                                           AS trip_requests,
        COUNT(*) FILTER (WHERE t.trip_status = 'completed') AS completed,
        ROUND(AVG(f.total_fare), 2)                        AS avg_fare,
        ROUND(AVG(EXTRACT(EPOCH FROM (t.accepted_at - t.requested_at)) / 60.0), 2)
                                                           AS avg_wait_min,
        ROUND(AVG(t.surge_multiplier), 2)                  AS avg_surge
FROM zones z
JOIN trips t ON t.pickup_zone_id = z.zone_id
LEFT JOIN fares f ON f.trip_id = t.trip_id
GROUP BY z.zone_id, z.zone_name, z.zone_type, EXTRACT(HOUR FROM t.requested_at);

-- Rider spend and loyalty.
CREATE OR REPLACE VIEW vw_rider_activity AS
SELECT  r.rider_id,
        r.full_name                                        AS rider_name,
        z.zone_name                                        AS home_zone,
        COUNT(t.trip_id)                                   AS total_trips,
        COUNT(*) FILTER (WHERE t.trip_status = 'completed') AS completed_trips,
        ROUND(COALESCE(SUM(f.total_fare) FILTER (WHERE t.trip_status = 'completed'), 0), 2)
                                                           AS lifetime_spend,
        ROUND(AVG(f.total_fare) FILTER (WHERE t.trip_status = 'completed'), 2)
                                                           AS avg_trip_value,
        MAX(t.requested_at)::DATE                          AS last_trip_date
FROM riders r
LEFT JOIN zones z ON z.zone_id = r.home_zone_id
LEFT JOIN trips t ON t.rider_id = r.rider_id
LEFT JOIN fares f ON f.trip_id = t.trip_id
GROUP BY r.rider_id, r.full_name, z.zone_name;

-- Daily revenue split by payment method.
CREATE OR REPLACE VIEW vw_daily_revenue AS
SELECT  t.requested_at::DATE                               AS trip_date,
        COUNT(DISTINCT t.trip_id)                          AS trips,
        ROUND(SUM(f.total_fare), 2)                        AS gross_revenue,
        ROUND(SUM(CASE WHEN p.payment_method = 'cash' THEN f.total_fare ELSE 0 END), 2)   AS cash_revenue,
        ROUND(SUM(CASE WHEN p.payment_method = 'upi'  THEN f.total_fare ELSE 0 END), 2)   AS upi_revenue,
        ROUND(SUM(CASE WHEN p.payment_method = 'card' THEN f.total_fare ELSE 0 END), 2)   AS card_revenue,
        ROUND(SUM(CASE WHEN p.payment_method = 'wallet' THEN f.total_fare ELSE 0 END), 2) AS wallet_revenue
FROM trips t
JOIN fares f    ON f.trip_id = t.trip_id
JOIN payments p ON p.trip_id = t.trip_id
WHERE t.trip_status = 'completed'
GROUP BY t.requested_at::DATE;

-- Zone-to-zone OD matrix (only the pairs that actually occur).
CREATE OR REPLACE VIEW vw_od_matrix AS
SELECT  pz.zone_name AS pickup_zone,
        dz.zone_name AS dropoff_zone,
        COUNT(*)     AS trip_count,
        ROUND(AVG(t.distance_km), 2) AS avg_distance_km,
        ROUND(AVG(f.total_fare), 2)  AS avg_fare
FROM trips t
JOIN zones pz ON pz.zone_id = t.pickup_zone_id
JOIN zones dz ON dz.zone_id = t.dropoff_zone_id
LEFT JOIN fares f ON f.trip_id = t.trip_id
WHERE t.trip_status = 'completed'
GROUP BY pz.zone_name, dz.zone_name;
