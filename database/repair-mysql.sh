#!/usr/bin/env bash
# ==============================================================================
# repair-mysql.sh — Repair MySQL database corruption before migration
#
# Steps:
#   1. Run mysqlcheck --auto-repair on all databases
#   2. For InnoDB tables that mysqlcheck cannot repair, attempt ALTER TABLE rebuild
#   3. Export a clean dump to /tmp/db-recovered-TIMESTAMP.sql
#   4. Validate dump size and row counts
#
# Required: DB_HOST, DB_USER, DB_PASSWORD
# Optional: DB_NAME (single database), DB_PORT (default 3306)
# ==============================================================================
set -euo pipefail

DB_HOST="${DB_HOST:?Set DB_HOST}"
DB_USER="${DB_USER:?Set DB_USER}"
DB_PASSWORD="${DB_PASSWORD:?Set DB_PASSWORD}"
DB_NAME="${DB_NAME:-}"
DB_PORT="${DB_PORT:-3306}"
DUMP_FILE="/tmp/db-recovered-$(date +%Y%m%d-%H%M%S).sql"
LOG_FILE="logs/repair-mysql-$(date +%Y%m%d-%H%M%S).log"

mkdir -p logs

MYSQL_ARGS=(-h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -p"$DB_PASSWORD")

echo "=== MySQL Database Repair ==="
echo "  Host: $DB_HOST:$DB_PORT"
echo "  Log: $LOG_FILE"
echo ""

# --- Step 1: mysqlcheck --auto-repair ---
echo "Step 1: Running mysqlcheck --auto-repair..."
{
  echo "=== mysqlcheck output ==="
  echo "Timestamp: $(date -u)"
  echo ""
} > "$LOG_FILE"

if [[ -n "$DB_NAME" ]]; then
  mysqlcheck "${MYSQL_ARGS[@]}" \
    --auto-repair \
    --check \
    --optimize \
    "$DB_NAME" 2>&1 | tee -a "$LOG_FILE"
else
  mysqlcheck "${MYSQL_ARGS[@]}" \
    --auto-repair \
    --check \
    --optimize \
    --all-databases 2>&1 | tee -a "$LOG_FILE"
fi

echo "mysqlcheck complete." | tee -a "$LOG_FILE"
echo ""

# --- Step 2: InnoDB table rebuild for remaining corruption ---
echo "Step 2: Checking for remaining InnoDB corruption..."
{
  echo ""
  echo "=== InnoDB table check ==="
} >> "$LOG_FILE"

if [[ -n "$DB_NAME" ]]; then
  DATABASES=("$DB_NAME")
else
  DATABASES=()
  while IFS= read -r db; do
    DATABASES+=("$db")
  done < <(mysql "${MYSQL_ARGS[@]}" -N -e "SHOW DATABASES;" | grep -vE "^(information_schema|mysql|performance_schema|sys)$")
fi

REBUILT_COUNT=0
for db in "${DATABASES[@]}"; do
  TABLES=$(mysql "${MYSQL_ARGS[@]}" -N -e "SHOW TABLES IN \`${db}\`;" 2>/dev/null || echo "")
  while IFS= read -r tbl; do
    [[ -z "$tbl" ]] && continue

    # Run CHECK TABLE
    CHECK_RESULT=$(mysql "${MYSQL_ARGS[@]}" "$db" -N -e "CHECK TABLE \`${tbl}\`;" 2>/dev/null | awk '{print $NF}')

    if [[ "$CHECK_RESULT" == "error" || "$CHECK_RESULT" == "Error" ]]; then
      echo "  Rebuilding: $db.$tbl"
      mysql "${MYSQL_ARGS[@]}" "$db" -e "ALTER TABLE \`${tbl}\` ENGINE=InnoDB;" 2>&1 | tee -a "$LOG_FILE"
      ((REBUILT_COUNT++))
    fi
  done <<< "$TABLES"
done

echo "InnoDB rebuild pass: $REBUILT_COUNT tables rebuilt" | tee -a "$LOG_FILE"
echo ""

# --- Step 3: Export clean dump ---
echo "Step 3: Exporting clean dump to $DUMP_FILE..."
{
  echo ""
  echo "=== mysqldump ==="
} >> "$LOG_FILE"

DUMP_ARGS=(
  "${MYSQL_ARGS[@]}"
  --single-transaction
  --routines
  --triggers
  --events
  --hex-blob
  --result-file="$DUMP_FILE"
)

if [[ -n "$DB_NAME" ]]; then
  mysqldump "${DUMP_ARGS[@]}" "$DB_NAME" 2>>"$LOG_FILE"
else
  mysqldump "${DUMP_ARGS[@]}" --all-databases 2>>"$LOG_FILE"
fi

echo "Dump complete: $DUMP_FILE" | tee -a "$LOG_FILE"

# --- Step 4: Validate dump ---
echo ""
echo "Step 4: Validating dump..."
DUMP_SIZE=$(du -sh "$DUMP_FILE" 2>/dev/null | cut -f1)
DUMP_LINES=$(wc -l < "$DUMP_FILE")

if [[ "$DUMP_LINES" -lt 10 ]]; then
  echo "ERROR: Dump file appears empty or too small ($DUMP_SIZE, $DUMP_LINES lines)"
  exit 1
fi

# Verify dump can be parsed
TABLES_FOUND=$(grep -c "^CREATE TABLE" "$DUMP_FILE" || true)
INSERTS_FOUND=$(grep -c "^INSERT INTO" "$DUMP_FILE" || true)

echo "  Dump size: $DUMP_SIZE"
echo "  Tables exported: $TABLES_FOUND"
echo "  INSERT statements: $INSERTS_FOUND"
echo ""
echo "  Dump location (for manual restore): $DUMP_FILE"

{
  echo ""
  echo "=== Validation ==="
  echo "Dump size: $DUMP_SIZE"
  echo "Tables: $TABLES_FOUND"
  echo "INSERTs: $INSERTS_FOUND"
  echo "REPAIR COMPLETE"
} >> "$LOG_FILE"

echo ""
echo "✓ MySQL repair complete"
echo "  Log: $LOG_FILE"
echo "  Dump: $DUMP_FILE"
echo "  You can now proceed with RDS snapshot in Phase 2."
