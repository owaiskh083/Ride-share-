#!/usr/bin/env python3
"""
Generate a deterministic, realistic sample data set for the RideShare schema
and write it to sql/02_data.sql.

The data is synthetic (no real riders or drivers). It is generated with a
fixed seed so that every rebuild of the database produces the same numbers,
which makes the charts in the notebook reproducible.

Scale: 24 zones, 150 riders, 80 drivers, 85 vehicles, 1500 trips
       (~1250 fares/payments, ~1150 ratings).

Usage:  python3 scripts/generate_data.py
"""
from __future__ import annotations

import math
import random
from datetime import date, datetime, timedelta
from pathlib import Path

random.seed(42)

OUT = Path(__file__).resolve().parent.parent / "sql" / "02_data.sql"

# --------------------------------------------------------------------------
# Reference data
# --------------------------------------------------------------------------
# Bengaluru operating zones: (name, type, lat, lng)
ZONES = [
    ("Kempegowda Airport",  "airport",     13.1989, 77.7068),
    ("Hebbal Flyover",      "transit",     13.0358, 77.5970),
    ("Yeshwanthpur",        "residential", 13.0284, 77.5540),
    ("Malleshwaram",        "residential", 13.0035, 77.5645),
    ("Rajajinagar",         "residential", 12.9910, 77.5520),
    ("Majestic",            "transit",     12.9767, 77.5713),
    ("Chickpete",           "business",    12.9690, 77.5760),
    ("Shivajinagar",        "business",    12.9855, 77.6050),
    ("MG Road",             "business",    12.9756, 77.6068),
    ("Brigade Road",        "nightlife",   12.9719, 77.6070),
    ("Koramangala",         "nightlife",   12.9352, 77.6245),
    ("Indiranagar",         "business",    12.9784, 77.6408),
    ("Domlur",              "residential", 12.9609, 77.6387),
    ("Jayanagar",           "residential", 12.9299, 77.5826),
    ("JP Nagar",            "residential", 12.9077, 77.5851),
    ("Banashankari",        "residential", 12.9255, 77.5468),
    ("BTM Layout",          "residential", 12.9166, 77.6101),
    ("HSR Layout",          "nightlife",   12.9116, 77.6474),
    ("Bellandur",           "business",    12.9257, 77.6762),
    ("Marathahalli",        "transit",     12.9591, 77.6974),
    ("Whitefield",          "business",    12.9698, 77.7500),
    ("Electronic City",     "business",    12.8452, 77.6602),
    ("Bommanahalli",        "residential", 12.9000, 77.6200),
    ("KR Puram",            "transit",     13.0075, 77.6960),
]

FIRST_NAMES = [
    "Aarav", "Aditi", "Akash", "Ananya", "Aniket", "Arjun", "Ayesha", "Bhavya",
    "Chetan", "Deepa", "Dhruv", "Divya", "Farhan", "Gaurav", "Gayatri", "Harini",
    "Imran", "Ishita", "Jatin", "Kavya", "Kiran", "Lakshmi", "Manish", "Meera",
    "Naveen", "Neha", "Nikhil", "Pallavi", "Pooja", "Pranav", "Priya", "Rahul",
    "Rakesh", "Riya", "Rohan", "Sahana", "Sandeep", "Sanjana", "Shreya", "Siddharth",
    "Sneha", "Sourabh", "Suhas", "Swathi", "Tanvi", "Tarun", "Uday", "Varun",
    "Vidya", "Vikram", "Vinod", "Yash", "Zara", "Aakash", "Anjali", "Bharath",
    "Chaitra", "Girish", "Harsha", "Jyothi",
]
LAST_NAMES = [
    "Sharma", "Reddy", "Iyer", "Nair", "Patel", "Rao", "Gowda", "Shetty",
    "Menon", "Kulkarni", "Desai", "Bhat", "Naidu", "Hegde", "Kumar", "Pillai",
    "Singh", "Verma", "Joshi", "Krishnan", "Shenoy", "Kamath", "Prabhu", "Acharya",
]

CARS = {
    "mini":    [("Maruti", "Alto"), ("Maruti", "Wagon R"), ("Tata", "Tiago"), ("Hyundai", "Santro")],
    "sedan":   [("Honda", "Amaze"), ("Hyundai", "Aura"), ("Maruti", "Dzire"), ("Toyota", "Etios")],
    "suv":     [("Toyota", "Innova"), ("Mahindra", "XUV300"), ("Kia", "Sonet"), ("Maruti", "Ertiga")],
    "premium": [("Toyota", "Camry"), ("Hyundai", "Verna"), ("Skoda", "Superb"), ("Honda", "City")],
}
CATEGORY_WEIGHTS = [("mini", 30), ("sedan", 40), ("suv", 20), ("premium", 10)]

FARE_RULES = [
    # category, base, per_km, per_min, min_fare, cancellation_fee
    ("mini",    30.00, 11.00, 1.50,  60.00, 30.00),
    ("sedan",   45.00, 14.00, 1.80,  80.00, 45.00),
    ("suv",     65.00, 18.00, 2.20, 110.00, 60.00),
    ("premium", 90.00, 24.00, 3.00, 150.00, 75.00),
]

# Demand multiplier per zone type: how often that zone is a pickup or drop.
DEMAND = {
    "business": 1.35, "nightlife": 1.30, "transit": 1.20,
    "residential": 1.00, "airport": 0.75,
}

START = datetime(2025, 9, 22)   # 60 day window
DAYS = 60
TRIP_COUNT = 1500


def pick(items, weights=None):
    return random.choices(items, weights=weights, k=1)[0]


def gaussian_time_hour() -> float:
    """Two-peak demand curve: morning 9h, evening 19h."""
    if random.random() < 0.45:
        return min(23.0, max(0.0, random.gauss(9.0, 1.6)))
    if random.random() < 0.80:
        return min(23.0, max(0.0, random.gauss(19.0, 2.0)))
    return random.uniform(0, 23.9)


def zone_distance_km(a, b) -> float:
    """Great-circle distance between two zone centroids, plus detour factor."""
    lat1, lng1 = math.radians(a[2]), math.radians(a[3])
    lat2, lng2 = math.radians(b[2]), math.radians(b[3])
    dlat, dlng = lat2 - lat1, lng2 - lng1
    h = math.sin(dlat / 2) ** 2 + math.cos(lat1) * math.cos(lat2) * math.sin(dlng / 2) ** 2
    great_circle = 2 * 6371 * math.asin(math.sqrt(h))
    return great_circle * random.uniform(1.15, 1.45)   # road network factor


def sql_str(value) -> str:
    if value is None:
        return "NULL"
    if isinstance(value, str):
        return "'" + value.replace("'", "''") + "'"
    if isinstance(value, (int, float)):
        return str(value)
    if isinstance(value, datetime):                     # datetime is a date subclass
        return "'" + value.strftime("%Y-%m-%d %H:%M:%S") + "'"
    if isinstance(value, date):
        return "'" + value.strftime("%Y-%m-%d") + "'"
    raise TypeError(type(value))


def main() -> None:
    zones = ZONES
    zone_weight = [DEMAND[z[1]] for z in zones]

    # ---------------- riders ----------------
    riders = []
    used_email = set()
    for rid in range(1, 151):
        name = f"{pick(FIRST_NAMES)} {pick(LAST_NAMES)}"
        email = f"{name.lower().replace(' ', '.')}{rid}@example.com"
        while email in used_email:
            email = f"r{rid}.{email}"
        used_email.add(email)
        phone = "+9198" + "".join(str(random.randint(0, 9)) for _ in range(8))
        signup = START - timedelta(days=random.randint(30, 900))
        home_zone = random.randint(1, len(zones))
        active = "FALSE" if random.random() < 0.06 else "TRUE"
        riders.append((rid, name, email, phone, signup.date(), home_zone, active))

    # ---------------- drivers + vehicles ----------------
    drivers, vehicles = [], []
    cats = [c for c, _ in CATEGORY_WEIGHTS]
    cat_w = [w for _, w in CATEGORY_WEIGHTS]
    plate_seen = set()
    v_id = 0
    for did in range(1, 81):
        name = f"{pick(FIRST_NAMES)} {pick(LAST_NAMES)}"
        email = f"driver{'{0:03d}'.format(did)}@rideshare.example"
        phone = "+9197" + "".join(str(random.randint(0, 9)) for _ in range(8))
        license = f"KA{did:02d}2024{did:05d}"
        joined = (START - timedelta(days=random.randint(60, 1200))).date()
        home_zone = random.randint(1, len(zones))
        roll = random.random()
        status = "active" if roll < 0.86 else ("inactive" if roll < 0.95 else "suspended")
        drivers.append((did, name, email, phone, license, joined, home_zone, status))

        # 85 vehicles across 80 drivers: five drivers have a replacement car.
        n_vehicles = 2 if did <= 5 else 1
        for _ in range(n_vehicles):
            v_id += 1
            cat = pick(cats, cat_w)
            make, model = pick(CARS[cat])
            while True:
                plate = f"KA{random.randint(1, 60):02d}{random.choice('ABCDEFGHJKLMNPQRSTUVWXYZ')}{random.choice('ABCDEFGHJKLMNPQRSTUVWXYZ')}{random.randint(1000, 9999)}"
                if plate not in plate_seen:
                    plate_seen.add(plate)
                    break
            seats = {"mini": 4, "sedan": 4, "suv": 6, "premium": 4}[cat]
            year = random.randint(2016, 2024)
            active = "FALSE" if (did <= 5 and n_vehicles == 1) else "TRUE"
            vehicles.append((v_id, did, plate, make, model, year, cat, seats, active))

    # map driver -> active vehicle (falling back to their only one)
    driver_vehicle = {}
    for v in vehicles:
        driver_vehicle.setdefault(v[1], v[0])
    for v in vehicles:               # active vehicle wins
        if v[8] == "TRUE":
            driver_vehicle[v[1]] = v[0]

    # ---------------- trips ----------------
    trips = []
    for tid in range(1, TRIP_COUNT + 1):
        day = START + timedelta(days=random.randint(0, DAYS - 1))
        hour = gaussian_time_hour()
        requested = day + timedelta(hours=int(hour), minutes=random.randint(0, 59),
                                    seconds=random.randint(0, 59))

        o = random.choices(range(len(zones)), weights=zone_weight, k=1)[0]
        # A trip must not start and end in the same zone.
        while True:
            d = random.choices(range(len(zones)), weights=zone_weight, k=1)[0]
            if d != o:
                break
        pickup_zone = zones[o]
        drop_zone = zones[d]

        distance = zone_distance_km(pickup_zone, drop_zone)
        # Airport trips are longer than the centroid distance suggests.
        if "airport" in (pickup_zone[0], drop_zone[0]):
            distance *= 1.25
        distance = round(min(distance, 48.0), 2)

        if 8 <= hour <= 10 or 18 <= hour <= 21:
            surge = random.choice([1.00, 1.20, 1.40, 1.60, 1.80, 2.00])
        elif pickup_zone[1] == "nightlife" and (hour >= 22 or hour <= 2):
            surge = random.choice([1.20, 1.40])
        else:
            surge = 1.00

        driver = pick([d[0] for d in drivers if d[7] == "active"])
        vehicle = driver_vehicle[driver]
        category = next(v[6] for v in vehicles if v[0] == vehicle)

        # wait time before a driver accepts: longer at peak hours
        base_wait = 2.5 if 8 <= hour <= 10 or 18 <= hour <= 21 else 4.0
        wait_min = max(0.4, random.gauss(base_wait, 1.8))
        accepted = requested + timedelta(minutes=wait_min)

        r = random.random()
        if r < 0.12:                                    # cancelled (no pickup)
            status = "cancelled"
            pickup = completed = None
            dist_val = dur_val = None
            accepted_col = accepted if random.random() < 0.7 else None
        else:
            pickup = accepted + timedelta(minutes=max(0.5, random.gauss(3.0, 1.5)))
            avg_speed = max(9.0, random.gauss(22.0, 5.0))   # km/h, Bengaluru traffic
            duration = max(4.0, distance / avg_speed * 60 + random.gauss(0, 2))
            duration = round(duration, 2)
            dist_val = distance
            dur_val = duration
            if r < 0.94:
                status = "completed"
                completed = pickup + timedelta(minutes=duration)
                accepted_col = accepted
            elif r < 0.97:
                status = "ongoing"
                completed = None
                accepted_col = accepted
            else:
                status = "accepted"
                completed = None
                pickup = None
                accepted_col = accepted

        rider_id = random.randint(1, 150)

        trips.append((
            tid, rider_id, driver, vehicle, o + 1, d + 1,
            requested, accepted_col, pickup, completed,
            status, dist_val, dur_val, surge,
        ))

    # ---------------- ratings + payments ----------------
    ratings = []
    payments = []
    completed_trips = [t for t in trips if t[10] == "completed"]
    for t in completed_trips:
        was_cancelled_driver = t[0] % 37 == 0          # a few bad trips for realism
        if random.random() < 0.92:
            driver_rating = random.choice([2, 3]) if was_cancelled_driver else random.choices(
                [1, 2, 3, 4, 5], weights=[1, 2, 6, 30, 61])[0]
            rider_rating = random.choices([1, 2, 3, 4, 5], weights=[1, 3, 8, 28, 60])[0]
            comment = None
            if driver_rating <= 2:
                comment = pick([
                    "Driver took a long route.", "Car was not clean.",
                    "Very late pickup, had to wait.", "Rude behaviour on call.",
                    "AC was not working.",
                ])
            elif driver_rating == 5 and random.random() < 0.25:
                comment = pick([
                    "Smooth ride, great driver.", "Reached early, very polite.",
                    "Clean car and safe driving.", "Best ride this week.",
                ])
            ratings.append((t[0], rider_rating, driver_rating, comment,
                            t[9] + timedelta(minutes=random.randint(2, 40))))

        method = random.choices(["upi", "cash", "card", "wallet"],
                                weights=[52, 26, 13, 9])[0]
        if method == "cash" and random.random() < 0.03:
            pay_status, paid_at = "pending", None
        elif random.random() < 0.015:
            pay_status, paid_at = "failed", None
        else:
            pay_status, paid_at = "paid", t[9] + timedelta(minutes=random.randint(1, 5))
        payments.append((t[0], method, pay_status, paid_at))

    # ---------------- write the SQL file ----------------
    lines: list[str] = []
    a = lines.append
    a("-- =====================================================================")
    a("-- RideShare sample data (synthetic, seeded with random.seed(42)).")
    a("-- Produced by scripts/generate_data.py - do not edit by hand.")
    a("-- Volume: 24 zones, 150 riders, 80 drivers, 85 vehicles, %d trips." % len(trips))
    a("-- Fares are NOT inserted here: the trip completion trigger prices them.")
    a("-- Payments are inserted with INSERT ... SELECT from fares.")
    a("-- =====================================================================")
    a("SET search_path TO rideshare, public;")
    a("")
    a("BEGIN;")
    a("")

    a("-- ---------- zones ----------")
    a("INSERT INTO zones (zone_id, zone_name, city, zone_type, center_lat, center_lng) VALUES")
    rows = [f"({i+1}, {sql_str(z[0])}, 'Bengaluru', {sql_str(z[1])}, {z[2]:.6f}, {z[3]:.6f})"
            for i, z in enumerate(zones)]
    a(",\n".join(rows) + ";")
    a("")
    a("-- ---------- fare_rules ----------")
    a("INSERT INTO fare_rules (category, base_fare, per_km, per_min, min_fare, cancellation_fee) VALUES")
    a(",\n".join(f"({sql_str(r[0])}, {r[1]:.2f}, {r[2]:.2f}, {r[3]:.2f}, {r[4]:.2f}, {r[5]:.2f})"
                 for r in FARE_RULES) + ";")
    a("")
    a("-- ---------- riders (150) ----------")
    a("INSERT INTO riders (rider_id, full_name, email, phone, signup_date, home_zone_id, is_active) VALUES")
    a(",\n".join(f"({r[0]}, {sql_str(r[1])}, {sql_str(r[2])}, {sql_str(r[3])}, {sql_str(r[4])}, {r[5]}, {r[6]})"
                 for r in riders) + ";")
    a("")
    a("-- ---------- drivers (80) ----------")
    a("INSERT INTO drivers (driver_id, full_name, email, phone, license_number, joined_date, home_zone_id, driver_status) VALUES")
    a(",\n".join(f"({d[0]}, {sql_str(d[1])}, {sql_str(d[2])}, {sql_str(d[3])}, {sql_str(d[4])}, {sql_str(d[5])}, {d[6]}, {sql_str(d[7])})"
                 for d in drivers) + ";")
    a("")
    a("-- ---------- vehicles (85) ----------")
    a("INSERT INTO vehicles (vehicle_id, driver_id, plate_number, make, model, model_year, category, seats, is_active) VALUES")
    a(",\n".join(f"({v[0]}, {v[1]}, {sql_str(v[2])}, {sql_str(v[3])}, {sql_str(v[4])}, {v[5]}, {sql_str(v[6])}, {v[7]}, {v[8]})"
                 for v in vehicles) + ";")
    a("")
    a("-- ---------- trips (%d) ----------" % len(trips))
    a("-- Trips already in 'completed' state fire trg_trip_completion_fare on INSERT,")
    a("-- so the fares table fills itself from fare_rules.")
    a("INSERT INTO trips (trip_id, rider_id, driver_id, vehicle_id, pickup_zone_id,")
    a("                   dropoff_zone_id, requested_at, accepted_at, pickup_at,")
    a("                   completed_at, trip_status, distance_km, duration_min,")
    a("                   surge_multiplier) VALUES")
    trip_rows = []
    for t in trips:
        trip_rows.append(
            f"({t[0]}, {t[1]}, {t[2]}, {t[3]}, {t[4]}, {t[5]}, {sql_str(t[6])}, "
            f"{sql_str(t[7])}, {sql_str(t[8])}, {sql_str(t[9])}, {sql_str(t[10])}, "
            f"{sql_str(t[11])}, {sql_str(t[12])}, {t[13]:.2f})"
        )
    a(",\n".join(trip_rows) + ";")
    a("")

    a("-- ---------- payments (one per completed trip, amount taken from fares) ----------")
    a("INSERT INTO payments (trip_id, amount, payment_method, payment_status, paid_at)")
    a("SELECT f.trip_id, f.total_fare, p.method, p.status, p.paid_at")
    a("FROM fares f")
    a("JOIN (VALUES")
    pay_rows = []
    for p in payments:
        pay_rows.append(f"    ({p[0]}::bigint, {sql_str(p[1])}, {sql_str(p[2])}, {sql_str(p[3])}::timestamp)")
    a(",\n".join(pay_rows))
    a(") AS p(trip_id, method, status, paid_at) ON p.trip_id = f.trip_id;")
    a("")

    a("-- ---------- trip_ratings ----------")
    a("INSERT INTO trip_ratings (trip_id, rider_rating, driver_rating, rider_comment, rated_at) VALUES")
    a(",\n".join(f"({r[0]}, {r[1]}, {r[2]}, {sql_str(r[3])}, {sql_str(r[4])})" for r in ratings) + ";")
    a("")

    a("-- ---------- keep the id sequences ahead of the loaded rows ----------")
    for tbl, col in [
        ("zones", "zone_id"), ("riders", "rider_id"), ("drivers", "driver_id"),
        ("vehicles", "vehicle_id"), ("trips", "trip_id"), ("fares", "fare_id"),
        ("payments", "payment_id"), ("trip_status_log", "log_id"),
    ]:
        a(f"SELECT setval(pg_get_serial_sequence('{tbl}', '{col}'), "
          f"COALESCE((SELECT MAX({col}) FROM {tbl}), 1));")

    a("")
    a("COMMIT;")
    a("")
    a("-- =====================================================================")
    a("-- Trigger demonstration: a brand-new booking moving through its")
    a("-- lifecycle. Each UPDATE writes a row to trip_status_log, and the final")
    a("-- 'completed' step makes trg_trip_completion_fare create the fare row.")
    a("-- =====================================================================")
    a("SET search_path TO rideshare, public;")
    a("BEGIN;")
    demo_start = datetime(2025, 11, 21, 9, 15, 0)
    for i in range(1, 9):
        d0 = demo_start + timedelta(minutes=7 * i)
        a(f"INSERT INTO trips (rider_id, driver_id, vehicle_id, pickup_zone_id, dropoff_zone_id,")
        a(f"                   requested_at, trip_status, surge_multiplier)")
        a(f"VALUES ({10 + i}, {i}, {i}, {i}, {i + 10}, {sql_str(d0)}, 'requested', 1.00);")
        a(f"UPDATE trips SET trip_status = 'accepted', accepted_at = {sql_str(d0 + timedelta(minutes=2))}")
        a(f" WHERE trip_id = (SELECT MAX(trip_id) FROM trips);")
        a(f"UPDATE trips SET trip_status = 'ongoing', pickup_at = {sql_str(d0 + timedelta(minutes=6))}")
        a(f" WHERE trip_id = (SELECT MAX(trip_id) FROM trips);")
        a(f"UPDATE trips SET trip_status = 'completed', completed_at = {sql_str(d0 + timedelta(minutes=28))},")
        a(f"                   distance_km = {6 + i}.50, duration_min = {22 + i}")
        a(f" WHERE trip_id = (SELECT MAX(trip_id) FROM trips);")
        a("")
    a("COMMIT;")
    a("")
    a("-- settlement rows for the demo trips (amount comes from the generated fare)")
    a("INSERT INTO payments (trip_id, amount, payment_method, payment_status, paid_at)")
    a("SELECT f.trip_id, f.total_fare, 'upi', 'paid', t.completed_at")
    a("FROM fares f JOIN trips t USING (trip_id)")
    a("WHERE NOT EXISTS (SELECT 1 FROM payments p WHERE p.trip_id = f.trip_id);")
    a("")

    a("-- Sanity summary after load")
    a("SELECT 'zones' AS table_name, COUNT(*) FROM zones")
    a("UNION ALL SELECT 'riders', COUNT(*) FROM riders")
    a("UNION ALL SELECT 'drivers', COUNT(*) FROM drivers")
    a("UNION ALL SELECT 'vehicles', COUNT(*) FROM vehicles")
    a("UNION ALL SELECT 'trips', COUNT(*) FROM trips")
    a("UNION ALL SELECT 'fares', COUNT(*) FROM fares")
    a("UNION ALL SELECT 'payments', COUNT(*) FROM payments")
    a("UNION ALL SELECT 'trip_ratings', COUNT(*) FROM trip_ratings")
    a("UNION ALL SELECT 'trip_status_log', COUNT(*) FROM trip_status_log;")
    a("")

    OUT.write_text("\n".join(lines) + "\n", encoding="utf-8")
    total = (len(zones) + len(FIRST_NAMES) * 0 + len(riders) + len(drivers)
             + len(vehicles) + len(trips) + len(payments) + len(ratings))
    print(f"wrote {OUT} ({OUT.stat().st_size/1024:.0f} KB)")
    print(f"rows generated: {total} (plus {len(completed_trips)} auto-generated fares)")


if __name__ == "__main__":
    main()
