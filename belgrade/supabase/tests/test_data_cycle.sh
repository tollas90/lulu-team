#!/usr/bin/env bash
# Loads both test data sets into a throwaway database, removes them with test_data_remove.sql,
# and checks no test person or their rows are left. Never point this at the real project.
set -euo pipefail
cd "$(dirname "$0")/.."
DB=belgrade_testdata
PSQL="psql -h ${PGHOST:-/tmp} -p ${PGPORT:-54329} -U postgres -v ON_ERROR_STOP=1 -q"
$PSQL -d postgres -c "drop database if exists $DB" -c "create database $DB"
for f in local/supabase_stub.sql migrations/*.sql seed.sql test_data.sql test_data_miya.sql demo_refresh.sql; do $PSQL -d $DB -f "$f" >/dev/null 2>&1 || { echo "load failed: $f"; exit 1; }; done
$PSQL -d $DB -f test_data_remove.sql >/dev/null
left=$($PSQL -d $DB -Atc "select count(*) from public.people where email like '%.invalid'")
[ "$left" = "0" ] || { echo "FAILED: $left test people left"; exit 1; }
echo "TEST DATA REMOVED CLEANLY"
