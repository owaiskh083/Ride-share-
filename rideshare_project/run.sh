#!/usr/bin/env bash
# =====================================================================
# RideShare - set up and run the whole project
#
#   ./run.sh                 load everything, run the analysis, start the dashboard
#   ./run.sh --no-notebook   skip the notebook execution
#   ./run.sh --load-only     only rebuild the two databases
#   ./run.sh --check         run every query/aggregation and exit
#
# Requirements (already installed in the course VM image):
#   PostgreSQL, MongoDB server + mongosh, python3 with psycopg2 / pymongo /
#   pandas / matplotlib / jupyter / flask  (see requirements.txt)
# =====================================================================
set -euo pipefail

cd "$(dirname "$0")"

MODE="full"
for arg in "$@"; do
  case "$arg" in
    --load-only)   MODE="load" ;;
    --no-notebook) MODE="nocheck" ;;
    --check)       MODE="check" ;;
    -h|--help)     sed -n '3,12p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 1 ;;
  esac
done

export PGPASSWORD="${PGPASSWORD:-ubuntu}"
PG_USER="${PG_USER:-ubuntu}"
PG_DB="${PG_DB:-app}"
PG_HOST="${PG_HOST:-localhost}"
MONGO_PORT="${MONGO_PORT:-27017}"

say() { printf '\n\033[1;35m== %s\033[0m\n' "$*"; }

say "1/7  PostgreSQL"
if ! pg_isready -h "$PG_HOST" -q 2>/dev/null; then
  echo "starting PostgreSQL ..."
  sudo service postgresql start >/dev/null 2>&1 || pg_ctlcluster 16 main start 2>/dev/null || true
  for _ in $(seq 1 30); do pg_isready -h "$PG_HOST" -q 2>/dev/null && break; sleep 1; done
fi
pg_isready -h "$PG_HOST" || { echo "PostgreSQL is not reachable" >&2; exit 1; }

say "2/7  MongoDB"
if ! (exec 3<>/dev/tcp/127.0.0.1/$MONGO_PORT) 2>/dev/null; then
  echo "starting mongod ..."
  DATA="${MONGO_DATA_DIR:-/var/lib/mongodb}"
  LOG="${MONGO_LOG_PATH:-/var/log/mongodb/mongod.log}"
  if [ ! -w "$DATA" ]; then
    DATA="$HOME/.rideshare-mongo/data"; LOG="$HOME/.rideshare-mongo/mongod.log"
    mkdir -p "$DATA" "$(dirname "$LOG")"
  fi
  mongod --dbpath "$DATA" --logpath "$LOG" --bind_ip 127.0.0.1 \
         --port "$MONGO_PORT" --fork >/dev/null
  for _ in $(seq 1 30); do
    mongosh --quiet --port "$MONGO_PORT" --eval 'db.runCommand({ping:1}).ok' >/dev/null 2>&1 && break
    sleep 1
  done
fi
mongosh --quiet --port "$MONGO_PORT" --eval 'db.runCommand({ping:1}).ok' >/dev/null \
  || { echo "MongoDB is not reachable" >&2; exit 1; }

if [ "$MODE" != "check" ]; then
  say "3/7  Loading the relational schema"
  psql -h "$PG_HOST" -U "$PG_USER" -d "$PG_DB" -v ON_ERROR_STOP=1 -q -f sql/01_schema.sql

  say "4/7  Loading the sample data"
  psql -h "$PG_HOST" -U "$PG_USER" -d "$PG_DB" -v ON_ERROR_STOP=1 -q -f sql/02_data.sql | tail -14

  say "5/7  Building the MongoDB telemetry collection"
  python3 mongodb/etl_trips_to_mongo.py
fi

if [ "$MODE" != "load" ]; then
  say "6/7  Running the query pack and MongoDB pipelines"
  mkdir -p analysis/results analysis/charts
  psql -h "$PG_HOST" -U "$PG_USER" -d "$PG_DB" -f sql/03_queries.sql > analysis/results/queries_output.txt
  echo "SQL output    -> analysis/results/queries_output.txt"
  { mongosh --quiet "mongodb://127.0.0.1:$MONGO_PORT" mongodb/01_model_and_crud.js
    mongosh --quiet "mongodb://127.0.0.1:$MONGO_PORT" mongodb/02_aggregations.js
    mongosh --quiet "mongodb://127.0.0.1:$MONGO_PORT" mongodb/03_geospatial.js
  } > analysis/results/mongodb_output.txt
  echo "MongoDB output -> analysis/results/mongodb_output.txt"
fi

if [ "$MODE" = "full" ]; then
  say "7/7  Executing the analysis notebook"
  python3 scripts/build_notebook.py
  jupyter nbconvert --to notebook --execute --inplace notebooks/rideshare_analysis.ipynb \
    >/dev/null 2>&1 && echo "notebook executed, 8 charts in analysis/charts/" \
    || echo "notebook execution failed - open it in Jupyter to see the traceback"
fi

say "Done"
psql -h "$PG_HOST" -U "$PG_USER" -d "$PG_DB" -t -c "SELECT
    (SELECT COUNT(*) FROM rideshare.trips) || ' trips | ' ||
    (SELECT COUNT(*) FROM rideshare.fares) || ' fares | ' ||
    (SELECT COUNT(*) FROM rideshare.payments) || ' payments'"

if [ "$MODE" = "full" ] || [ "$MODE" = "nocheck" ]; then
  say "Starting the dashboard on http://localhost:${PORT:-3000}"
  exec python3 app/dashboard.py
fi
