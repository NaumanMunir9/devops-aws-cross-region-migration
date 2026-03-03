#!/usr/bin/env bash
# ==============================================================================
# diagnose-db.sh — Diagnose database corruption before migration
#
# Run this BEFORE taking the RDS snapshot in Phase 2.
# Fix any issues found with repair-mysql.sh or repair-postgres.sh.
#
# Required env vars:
#   DB_ENGINE      — "mysql" or "postgres"
#   DB_HOST        — database hostname (RDS endpoint)
#   DB_PORT        — port (default: 3306 for MySQL, 5432 for PG)
#   DB_USER        — master username
#   DB_PASSWORD    — master password
#   DB_NAME        — database name (optional — checks all if unset)
# ==============================================================================
set -euo pipefail

DB_ENGINE="${DB_ENGINE:?Set DB_ENGINE (mysql or postgres)}"
DB_HOST="${DB_HOST:?Set DB_HOST}"
DB_PORT="${DB_PORT:-}"
DB_USER="${DB_USER:?Set DB_USER}"
DB_PASSWORD="${DB_PASSWORD:?Set DB_PASSWORD}"
DB_NAME="${DB_NAME:-}"
REPORT_FILE="logs/db-diagnosis-$(date +%Y%m%d-%H%M%S).txt"

mkdir -p logs

echo "=== Database Diagnosis ==="
echo "  Engine: $DB_ENGINE"
echo "  Host: $DB_HOST"
echo "  Report: $REPORT_FILE"
echo ""

{
  echo "Database Diagnosis Report"
  echo "========================="
  echo "Engine: $DB_ENGINE"
  echo "Host: $DB_HOST"
  echo "Timestamp: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo ""
} > "$REPORT_FILE"

# ============================================================================
# MySQL diagnosis
# ============================================================================
if [[ "$DB_ENGINE" == "mysql"* ]]; then
  [[ -z "$DB_PORT" ]] && DB_PORT=3306
  MYSQL_ARGS=(-h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -p"$DB_PASSWORD")

  echo "--- MySQL: Checking InnoDB status ---"
  INNODB_STATUS=$(mysql "${MYSQL_ARGS[@]}" -e "SHOW ENGINE INNODB STATUS\G" 2>/dev/null | head -100)
  echo "$INNODB_STATUS" | tee -a "$REPORT_FILE"
  echo ""

  echo "--- MySQL: Checking error log summary ---"
  mysql "${MYSQL_ARGS[@]}" -e "SHOW GLOBAL STATUS LIKE 'Innodb_data_reads';" 2>/dev/null | tee -a "$REPORT_FILE"
  mysql "${MYSQL_ARGS[@]}" -e "SHOW GLOBAL STATUS LIKE 'Innodb_os_log_written';" 2>/dev/null | tee -a "$REPORT_FILE"
  echo ""

  echo "--- MySQL: Table status scan ---"
  if [[ -n "$DB_NAME" ]]; then
    DATABASES=("$DB_NAME")
  else
    DATABASES=()
    while IFS= read -r db; do
      DATABASES+=("$db")
    done < <(mysql "${MYSQL_ARGS[@]}" -N -e "SHOW DATABASES;" | grep -vE "^(information_schema|mysql|performance_schema|sys)$")
  fi

  CORRUPTED_COUNT=0
  for db in "${DATABASES[@]}"; do
    echo "  Checking database: $db"
    {
      echo ""
      echo "Database: $db"
    } >> "$REPORT_FILE"

    TABLE_STATUS=$(mysql "${MYSQL_ARGS[@]}" "$db" -e "SHOW TABLE STATUS\G" 2>/dev/null)
    echo "$TABLE_STATUS" >> "$REPORT_FILE"

    # Check for tables with errors
    ERRORED=$(echo "$TABLE_STATUS" | grep -E "^.*Comment:.*crash|corrupted|needs repair" || true)
    if [[ -n "$ERRORED" ]]; then
      echo -e "\033[0;31m  CORRUPTED TABLES FOUND in $db\033[0m"
      echo "$ERRORED" | tee -a "$REPORT_FILE"
      ((CORRUPTED_COUNT++))
    else
      echo "  ✓ $db — no corruption detected"
    fi
  done

  echo ""
  {
    echo ""
    echo "Summary: $CORRUPTED_COUNT databases with corruption detected"
  } >> "$REPORT_FILE"

  if [[ $CORRUPTED_COUNT -gt 0 ]]; then
    echo "⚠️  Corruption found in $CORRUPTED_COUNT database(s)"
    echo "Run: ./database/repair-mysql.sh"
  else
    echo "✓ No MySQL corruption detected — safe to proceed with snapshot"
  fi

# ============================================================================
# PostgreSQL diagnosis
# ============================================================================
elif [[ "$DB_ENGINE" == "postgres"* ]]; then
  [[ -z "$DB_PORT" ]] && DB_PORT=5432
  export PGPASSWORD="$DB_PASSWORD"
  PG_ARGS=(-h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER")
  TARGET_DB="${DB_NAME:-postgres}"

  echo "--- PostgreSQL: Server version ---"
  psql "${PG_ARGS[@]}" -d "$TARGET_DB" -c "SELECT version();" 2>/dev/null | tee -a "$REPORT_FILE"
  echo ""

  echo "--- PostgreSQL: pg_stat_bgwriter (buffer errors) ---"
  psql "${PG_ARGS[@]}" -d "$TARGET_DB" -c "SELECT * FROM pg_stat_bgwriter;" 2>/dev/null | tee -a "$REPORT_FILE"
  echo ""

  echo "--- PostgreSQL: Bloated indexes ---"
  psql "${PG_ARGS[@]}" -d "$TARGET_DB" -c "
    SELECT schemaname, tablename, indexname, pg_size_pretty(pg_relation_size(indexrelid)) AS index_size
    FROM pg_stat_user_indexes
    WHERE idx_scan = 0 AND schemaname='public'
    ORDER BY pg_relation_size(indexrelid) DESC
    LIMIT 20;" 2>/dev/null | tee -a "$REPORT_FILE"
  echo ""

  echo "--- PostgreSQL: Invalid indexes ---"
  INVALID_INDEXES=$(psql "${PG_ARGS[@]}" -d "$TARGET_DB" -t -A -c "
    SELECT indexrelid::regclass FROM pg_index WHERE NOT indisvalid;" 2>/dev/null || echo "")

  if [[ -n "$INVALID_INDEXES" ]]; then
    echo "⚠️  INVALID INDEXES FOUND:"
    echo "$INVALID_INDEXES" | tee -a "$REPORT_FILE"
    echo "Run: ./database/repair-postgres.sh"
  else
    echo "✓ No invalid indexes found"
  fi

  echo "--- PostgreSQL: Dead rows (vacuum needed) ---"
  psql "${PG_ARGS[@]}" -d "$TARGET_DB" -c "
    SELECT schemaname, relname, n_dead_tup, n_live_tup,
           round(100.0 * n_dead_tup / NULLIF(n_live_tup + n_dead_tup, 0), 2) AS dead_pct
    FROM pg_stat_user_tables
    WHERE n_dead_tup > 1000
    ORDER BY n_dead_tup DESC
    LIMIT 10;" 2>/dev/null | tee -a "$REPORT_FILE"

  echo "✓ PostgreSQL diagnosis complete"
  echo "Run ./database/repair-postgres.sh to REINDEX + VACUUM before snapshot"

else
  echo "ERROR: Unknown engine '$DB_ENGINE' — must be 'mysql' or 'postgres'"
  exit 1
fi

echo ""
echo "Full report: $REPORT_FILE"
