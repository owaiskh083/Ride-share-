# RideShare - Cab Trip and Driver Performance Analytics

DBMS for Analytics (25MSDA1S04) - Problem statement 10.

A ride-hailing analytics platform built on two stores: **PostgreSQL** for the
normalized operational schema (trips, fares, payments, drivers) and
**MongoDB** for GPS telemetry (one document per trip with every ping and the
route LineString). A Python analysis notebook answers the business questions
and a small Flask dashboard shows the live numbers.

## Quick start

```bash
./run.sh                # load both databases, run every query, execute the
                        # notebook, then serve the dashboard on :3000
```

Other modes: `./run.sh --load-only`, `./run.sh --no-notebook`, `./run.sh --check`.

Prerequisites: PostgreSQL and MongoDB running locally, plus the Python packages
in `requirements.txt`. The script starts both services if they are down.

The database name defaults to `app` with user `ubuntu`/`ubuntu`; override with
`PG_USER`, `PG_DB`, `PG_HOST`, `PGPASSWORD`, `MONGO_URI`, `PORT`.

## What is in the repository

| Path | What it is |
|---|---|
| `sql/01_schema.sql` | 3NF schema: 10 tables, constraints, 3 triggers, 5 views, indexes |
| `sql/02_data.sql` | Seeded sample data (24 zones, 150 riders, 80 drivers, 85 vehicles, 1,508 trips, 1,232 fares/payments, 1,123 ratings) |
| `sql/03_queries.sql` | 17 analytical queries (CTEs, window functions, anti-joins, EXPLAIN) |
| `scripts/generate_data.py` | Deterministic generator that produced `02_data.sql` |
| `mongodb/etl_trips_to_mongo.py` | Loads completed trips + synthesized GPS paths into MongoDB |
| `mongodb/01_model_and_crud.js` | Schema validator, CRUD walkthrough, index inventory |
| `mongodb/02_aggregations.js` | 6 aggregation pipelines (bucketing, `$facet`, `$filter`, `$bucket`) |
| `mongodb/03_geospatial.js` | `$geoNear`, `$geoWithin`, `$near` on LineStrings, data-quality check |
| `notebooks/rideshare_analysis.ipynb` | DB-API analysis: cleaning, 8 charts, SQL vs NoSQL discussion |
| `app/dashboard.py` + `app/templates/` | Flask dashboard with live KPIs |
| `reports/rideshare_report.html` | Print-ready project report (A4): design, results, findings; exports to PDF |
| `docs/design.md` | ER diagram, normalization argument, table/trigger/view dictionary |
| `docs/sql_vs_nosql.md` | Why two stores, the same query in both, trade-offs |
| `analysis/charts/` | PNG charts produced by the notebook |
| `analysis/results/` | Saved output of the SQL pack and the MongoDB scripts |

## How the requirements are met

| Requirement | Where |
|---|---|
| Normalized PostgreSQL schema, 3NF, >= 5 related tables | `sql/01_schema.sql` (10 tables), argued in `docs/design.md` |
| Primary keys, foreign keys, constraints | Every table; CHECKs enforce trip time order, surge range, rating range, one fare/payment per trip |
| At least one trigger | Three: auto-fare on completion, fare total calculation, status audit log |
| At least one view | Five analytical views |
| >= 500 rows of data | 4,400+ rows across tables, generated deterministically |
| `schema.sql`, `data.sql`, `queries.sql` | `sql/01_schema.sql`, `sql/02_data.sql`, `sql/03_queries.sql` |
| Python notebook using DB-API, loads data, runs queries, charts | `notebooks/rideshare_analysis.ipynb` (psycopg2 cursors, pandas, matplotlib) |
| MongoDB model with embedded documents | `trip_telemetry` collection: route + ping array |
| CRUD operations on the collection | `mongodb/01_model_and_crud.js` |
| Geospatial index and queries | `route`/`samples.loc`/`pickup.loc` 2dsphere indexes, `$geoNear`, `$geoWithin` |
| >= 2 aggregation pipelines | Six in `mongodb/02_aggregations.js` |
| SQL vs NoSQL comparison | `docs/sql_vs_nosql.md` and notebook section 11 |

## The business questions answered

1. **Demand** - which hours carry the load (peaks 08-09 and 18-20).
2. **Revenue** - which pickup zones earn most, and why (airport distance).
3. **Pricing** - does surge suppress completion? (only slightly)
4. **Drivers** - earnings, rating and cancellation league table, top 3 per zone.
5. **Riders** - spend segments, retention, riders who never complete a trip.
6. **Money** - payment method mix, pending cash settlements, monthly growth.
7. **Fleet telemetry** - speeds per time band, harsh-event pings, route
   popularity, and trips passing a fixed point.

## Schema at a glance

```
zones ─┬─ riders ──┐
       ├─ drivers ┴─ vehicles ── trips ─┬─ fares ── payments
       │                                ├─ trip_ratings
       └──── pickup / drop-off ─────────┴─ trip_status_log
                                        fare_rules (category tariff)
```

## Assumptions

* The data is synthetic and seeded (`random.seed(42)`): no real rider, driver
  or GPS data. Rates are INR tariffs typical of a Bengaluru cab aggregator.
* One city (Bengaluru) and 24 operating zones keep the analysis readable.
* "Completed" trips are the only ones that carry a fare, so revenue analysis
  filters on that status.
* MongoDB runs without authentication on the local machine, since this is a
  course project; a deployment would enable auth and TLS.
