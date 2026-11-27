#!/usr/bin/env python3
"""
RideShare analytics dashboard (Flask).

Live KPIs straight from PostgreSQL, the charts produced by the notebook, and
the MongoDB telemetry counter. Run:

    python3 app/dashboard.py           # http://localhost:3000

Environment:
    PG_DSN     default host=localhost dbname=app user=ubuntu password=ubuntu
    MONGO_URI  default mongodb://127.0.0.1:27017
    PORT       default 3000
"""
from __future__ import annotations

import os
from pathlib import Path

import psycopg2
import psycopg2.extras
from flask import Flask, jsonify, render_template, send_from_directory

ROOT = Path(__file__).resolve().parent.parent
CHARTS = ROOT / "analysis" / "charts"

PG_DSN = os.environ.get("PG_DSN", "host=localhost dbname=app user=ubuntu password=ubuntu")
MONGO_URI = os.environ.get("MONGO_URI", "mongodb://127.0.0.1:27017")

app = Flask(__name__, template_folder="templates", static_folder="static")


def fetch(sql: str, params=None):
    conn = psycopg2.connect(PG_DSN, connect_timeout=4)
    try:
        with conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor) as cur:
            cur.execute("SET search_path TO rideshare, public")
            cur.execute(sql, params)
            return [dict(r) for r in cur.fetchall()]
    finally:
        conn.close()


def kpis() -> dict:
    row = fetch("""
        SELECT (SELECT COUNT(*) FROM trips)                               AS requests,
               (SELECT COUNT(*) FROM trips WHERE trip_status = 'completed') AS completed,
               (SELECT COUNT(*) FROM trips WHERE trip_status = 'cancelled') AS cancelled,
               (SELECT ROUND(SUM(total_fare), 0) FROM fares)              AS revenue,
               (SELECT ROUND(AVG(total_fare), 0) FROM fares)              AS avg_fare,
               (SELECT COUNT(*) FROM drivers WHERE driver_status = 'active') AS active_drivers,
               (SELECT ROUND(AVG(driver_rating), 2) FROM trip_ratings)    AS avg_rating
    """)[0]
    row["completion_pct"] = round(100 * row["completed"] / row["requests"], 1) if row["requests"] else 0
    try:
        from pymongo import MongoClient
        client = MongoClient(MONGO_URI, serverSelectionTimeoutMS=1200)
        row["telemetry_docs"] = client["rideshare_mongo"]["trip_telemetry"].count_documents({})
        client.close()
    except Exception:
        row["telemetry_docs"] = None
    return row


@app.route("/")
def index():
    try:
        stats = kpis()
        drivers = fetch("""
            SELECT driver_name, completed_trips, total_earnings, avg_rider_rating,
                   cancellation_pct
            FROM vw_driver_performance
            WHERE completed_trips > 0
            ORDER BY total_earnings DESC
            LIMIT 10
        """)
        routes = fetch("""
            SELECT pickup_zone, dropoff_zone, trip_count, avg_distance_km, avg_fare
            FROM vw_od_matrix
            ORDER BY trip_count DESC
            LIMIT 8
        """)
        daily = fetch("""
            SELECT trip_date, trips, gross_revenue FROM vw_daily_revenue
            ORDER BY trip_date DESC LIMIT 1
        """)
        error = None
    except Exception as exc:                     # noqa: BLE001 - surface the reason on the page
        stats, drivers, routes, daily, error = {}, [], [], [], str(exc)
    charts = sorted(p.name for p in CHARTS.glob("*.png"))
    return render_template("index.html", stats=stats, drivers=drivers,
                           routes=routes, daily=daily, charts=charts, error=error)


@app.route("/chart/<path:name>")
def chart(name: str):
    return send_from_directory(CHARTS, name, max_age=60)


@app.route("/api/kpis")
def api_kpis():
    try:
        return jsonify(kpis())
    except Exception as exc:                     # noqa: BLE001
        return jsonify({"error": str(exc)}), 503


@app.route("/health")
def health():
    try:
        fetch("SELECT 1")
        return {"status": "ok"}
    except Exception as exc:                     # noqa: BLE001
        return {"status": "degraded", "error": str(exc)}, 503


if __name__ == "__main__":
    port = int(os.environ.get("PORT", "3000"))
    print(f"RideShare dashboard on http://127.0.0.1:{port}")
    app.run(host="0.0.0.0", port=port, debug=False)
