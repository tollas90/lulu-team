#!/usr/bin/env bash
# Builds a throwaway local database from the migrations and seed, then runs the tests.
# Needs a local Postgres 15+ reachable with: psql -h $PGHOST -p $PGPORT -U postgres
# Never point this at the real Supabase project: it creates and drops a test database.
set -euo pipefail
cd "$(dirname "$0")/.."
DB=belgrade_test
PSQL="psql -h ${PGHOST:-/tmp} -p ${PGPORT:-54329} -U postgres -v ON_ERROR_STOP=1 -q"

$PSQL -d postgres -c "drop database if exists $DB" -c "create database $DB"
for f in local/supabase_stub.sql migrations/*.sql seed.sql; do
  $PSQL -d $DB -f "$f" >/dev/null
done
$PSQL -d $DB -f tests/access_rules_test.sql
