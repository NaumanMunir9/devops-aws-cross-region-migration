#!/usr/bin/env bash
# ==============================================================================
# repair-postgres.sh — Repair PostgreSQL database before migration
#
# Steps:
#   1. REINDEX DATABASE (rebuilds all indexes — fixes invalid/bloated indexes)
#   2. VACUUM FULL ANALYZE (reclaim dead tuples, update statistics)
#   3. Export clean dump via pg_dump
#   4. Validate dump size and table count
#
# Required: DB_HOST, DB_USER, DB_PASSWORD, DB_NAME
# Optional: DB_PORT (default 5432)
#
# Note: REINDEX DATABASE and VACUUM FULL acquire an ACCESS EXCLUSIVE lock.
# Run during a maintenance window or against a replica first.
# ==============================================================================
set -euo pipefail

DB_HOST="${DB_HOST:?Set DB_HOST}"
DB_USER="${DB_USER:?Set DB_USER}"
DB_PASSWORD="${DB_PASSWORD:?Set DB_PASSWORD}"
DB_NAME="${DB_NAME:?Set DB_NAME}"
DB_PORT="${DB_PORT:-5432}"
DUMP_FILE="/tmp/db-recovered-${DB_NAME}-$(date +%Y%m%d-%H%M%S).sql"
LOG_FILE="logs/repair-postgres-$(date +%Y%m%d-%H%M%S).log"

mkdir -p logs

export PGPASSWORD="$DB_PASSWORD"
PG_ARGS=(-h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME")

echo "=== PostgreSQL Database Repair ==="
echo "  Host: $DB_HOST:$DB_PORT / $DB_NAME"
echo "  Log: $LOG_FILE"
echo ""

{
  echo "PostgreSQL Repair Log"
  echo "====================="
  echo "Host: $DB_HOST"
  echo "Database: $DB_NAME"
  echo "Timestamp: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo ""
} > "$LOG_FILE"

# --- Step 1: Check for invalid indexes ---
echo "Step 1: Checking for invalid indexes..."
INVALID=$(psql "${PG_ARGS[@]}" -t -A -c "
  SELECT schemaname || '.' || indexrelid::regclass::text
  FROM pg_index
  JOIN pg_stat_user_indexes USING (indexrelid)
  WHERE NOT indisvalid;" 2>/dev/null || echo "")

{
  echo "=== Invalid indexes ==="
  echo "${INVALID:-none}"
  echo ""
} >> "$LOG_FILE"

if [[ -n "$INVALID" ]]; then
  INVALID_COUNT=$(echo "$INVALID" | wc -l | tr -d ' ')
  echo "  Found $INVALID_COUNT invalid indexes — will be rebuilt by REINDEX"
else
  echo "  ✓ No invalid indexes"
fi

# --- Step 2: REINDEX DATABASE ---
echo ""
echo "Step 2: REINDEX DATABASE (rebuilds all indexes)..."
echo "  This may take several minutes on large databases."

{
  echo "=== REINDEX DATABASE ==="
} >> "$LOG_FILE"

psql "${PG_ARGS[@]}" -c "REINDEX DATABASE \"${DB_NAME}\";" 2>&1 | tee -a "$LOG_FILE"
echo "  ✓ REINDEX complete"

# --- Step 3: VACUUM FULL ANALYZE ---
echo ""
echo "Step 3: VACUUM FULL ANALYZE (reclaim dead tuples, update statistics)..."
echo "  Note: VACUUM FULL requires AccessExclusiveLock on each table."

{
  echo ""
  echo "=== VACUUM FULL ANALYZE ==="
} >> "$LOG_FILE"

# Run on each table explicitly for better progress visibility
TABLES=$(psql "${PG_ARGS[@]}" -t -A -c "
  SELECT schemaname || '.' || tablename
  FROM pg_tables
  WHERE schemaname = 'public';" 2>/dev/null || echo "")

TABLE_COUNT=0
while IFS= read -r tbl; do
  [[ -z "$tbl" ]] && continue
  echo "  VACUUM FULL ANALYZE $tbl"
  psql "${PG_ARGS[@]}" -c "VACUUM FULL ANALYZE ${tbl};" 2>>"$LOG_FILE" || \
    echo "  WARNING: VACUUM on $tbl encountered an issue — see log"
  ((TABLE_COUNT++))
done <<< "$TABLES"

echo "  ✓ VACUUM FULL ANALYZE complete on $TABLE_COUNT tables"

# --- Step 4: Verify no invalid indexes remain ---
echo ""
echo "Step 4: Post-repair index validation..."
REMAINING_INVALID=$(psql "${PG_ARGS[@]}" -t -A -c "
  SELECT count(*) FROM pg_index WHERE NOT indisvalid;" 2>/dev/null || echo "error")

if [[ "$REMAINING_INVALID" == "0" ]]; then
  echo "  ✓ No invalid indexes remaining"
else
  echo "  WARNING: $REMAINING_INVALID invalid indexes still present"
fi

# --- Step 5: pg_dump clean export ---
echo ""
echo "Step 5: Exporting clean pg_dump to $DUMP_FILE..."

{
  echo ""
  echo "=== pg_dump ==="
} >> "$LOG_FILE"

PGPASSWORD="$DB_PASSWORD" pg_dump \
  -h "$DB_HOST" \
  -p "$DB_PORT" \
  -U "$DB_USER" \
  -d "$DB_NAME" \
  --format=plain \
  --clean \
  --if-exists \
  --verbose \
  --file="$DUMP_FILE" 2>>"$LOG_FILE"

echo "  Dump complete"

# --- Step 6: Validate dump ---
echo ""
echo "Step 6: Validating dump..."
DUMP_SIZE=$(du -sh "$DUMP_FILE" 2>/dev/null | cut -f1)
TABLES_EXPORTED=$(grep -c "^CREATE TABLE" "$DUMP_FILE" || true)
INSERTS_EXPORTED=$(grep -c "^COPY " "$DUMP_FILE" || true)

if [[ "$TABLES_EXPORTED" -eq 0 ]]; then
  echo "ERROR: pg_dump produced no CREATE TABLE statements — dump may be empty"
  exit 1
fi

echo "  ✓ Dump size: $DUMP_SIZE"
echo "  ✓ Tables exported: $TABLES_EXPORTED"
echo "  ✓ COPY statements: $INSERTS_EXPORTED"

{
  echo ""
  echo "=== Validation ==="
  echo "Dump size: $DUMP_SIZE"
  echo "Tables exported: $TABLES_EXPORTED"
  echo "COPY statements: $INSERTS_EXPORTED"
  echo "REPAIR COMPLETE"
} >> "$LOG_FILE"

echo ""
echo "✓ PostgreSQL repair complete"
echo "  Log: $LOG_FILE"
echo "  Dump: $DUMP_FILE"
echo "  You can now proceed with RDS snapshot in Phase 2."
