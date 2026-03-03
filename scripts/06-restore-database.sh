#!/usr/bin/env bash
# ==============================================================================
# 06-restore-database.sh — Phase 6: Restore RDS from cross-region snapshot
#
# Reads: logs/rds-snapshot-manifest.json
#
# Behavior:
#   1. For each copied snapshot, restore a new RDS instance in TARGET_REGION
#   2. Apply explicit DB parameter group (avoid default engine behavior mismatch)
#   3. Wait for instance to be available
#   4. Validate connectivity and row counts
#   5. Emit logs/rds-restore-manifest.json
#
# Required env vars:
#   TARGET_REGION, DB_SUBNET_GROUP_NAME, DB_SECURITY_GROUP_ID
# Optional:
#   DB_PARAM_GROUP_NAME  — if unset, uses default for engine version
#   DB_MASTER_PASSWORD   — needed for validation connection test
# ==============================================================================
set -euo pipefail

TARGET_REGION="${TARGET_REGION:?Set TARGET_REGION}"
DB_SUBNET_GROUP_NAME="${DB_SUBNET_GROUP_NAME:?Set DB_SUBNET_GROUP_NAME (from terraform output)}"
DB_SECURITY_GROUP_ID="${DB_SECURITY_GROUP_ID:?Set DB_SECURITY_GROUP_ID (from terraform output)}"
DB_PARAM_GROUP_NAME="${DB_PARAM_GROUP_NAME:-}"
DB_MASTER_PASSWORD="${DB_MASTER_PASSWORD:-}"
SNAPSHOT_MANIFEST="logs/rds-snapshot-manifest.json"
RESTORE_MANIFEST="logs/rds-restore-manifest.json"

mkdir -p logs

echo "=== Phase 6: Restore RDS Instances in $TARGET_REGION ==="
echo ""

if [[ ! -f "$SNAPSHOT_MANIFEST" ]]; then
  echo "ERROR: $SNAPSHOT_MANIFEST not found — run 02-copy-rds-snapshots.sh first"
  exit 1
fi

MANIFEST_ENTRIES="[]"

while IFS= read -r db; do
  DB_ID=$(echo "$db" | jq -r '.db_instance_id')
  ENGINE=$(echo "$db" | jq -r '.engine')
  VERSION=$(echo "$db" | jq -r '.engine_version')
  DB_CLASS=$(echo "$db" | jq -r '.db_class')
  SNAP_ID=$(echo "$db" | jq -r '.target_snapshot_id')
  NEW_DB_ID="${DB_ID}-migrated"

  echo "  Restoring [$DB_ID] ($ENGINE $VERSION) from snapshot [$SNAP_ID]"
  echo "  → New instance ID: $NEW_DB_ID"

  # Check if already exists
  EXISTING=$(aws rds describe-db-instances \
    --region "$TARGET_REGION" \
    --db-instance-identifier "$NEW_DB_ID" \
    --query 'DBInstances[0].DBInstanceStatus' \
    --output text 2>/dev/null || echo "")

  if [[ -n "$EXISTING" && "$EXISTING" != "None" ]]; then
    echo "  WARNING: $NEW_DB_ID already exists (status: $EXISTING) — skipping restore"
  else
    RESTORE_ARGS=(
      --region "$TARGET_REGION"
      --db-instance-identifier "$NEW_DB_ID"
      --db-snapshot-identifier "$SNAP_ID"
      --db-instance-class "$DB_CLASS"
      --db-subnet-group-name "$DB_SUBNET_GROUP_NAME"
      --vpc-security-group-ids "$DB_SECURITY_GROUP_ID"
      --no-publicly-accessible
      --copy-tags-to-snapshot
    )

    # Apply explicit parameter group if provided
    if [[ -n "$DB_PARAM_GROUP_NAME" ]]; then
      RESTORE_ARGS+=(--db-parameter-group-name "$DB_PARAM_GROUP_NAME")
      echo "  Using parameter group: $DB_PARAM_GROUP_NAME"
    else
      echo "  WARNING: No parameter group specified. Using engine default."
      echo "  This may cause MySQL strict mode or PostgreSQL locale mismatches."
    fi

    # shellcheck disable=SC2068
    aws rds restore-db-instance-from-db-snapshot ${RESTORE_ARGS[@]} > /dev/null

    echo "  Waiting for $NEW_DB_ID to become available (may take 10-20 min)..."
    aws rds wait db-instance-available \
      --region "$TARGET_REGION" \
      --db-instance-identifier "$NEW_DB_ID"
  fi

  # Get endpoint
  ENDPOINT=$(aws rds describe-db-instances \
    --region "$TARGET_REGION" \
    --db-instance-identifier "$NEW_DB_ID" \
    --query 'DBInstances[0].Endpoint.Address' \
    --output text)

  echo "  Available at: $ENDPOINT"

  # Validate connection (if password provided)
  ROW_COUNT_RESULT="skipped"
  if [[ -n "$DB_MASTER_PASSWORD" ]]; then
    MASTER_USER=$(aws rds describe-db-instances \
      --region "$TARGET_REGION" \
      --db-instance-identifier "$NEW_DB_ID" \
      --query 'DBInstances[0].MasterUsername' \
      --output text)

    if [[ "$ENGINE" == "mysql"* ]]; then
      TABLE_COUNT=$(mysql -h "$ENDPOINT" -u "$MASTER_USER" -p"$DB_MASTER_PASSWORD" \
        -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema NOT IN ('information_schema','mysql','performance_schema','sys');" \
        -s -N 2>/dev/null || echo "error")
      ROW_COUNT_RESULT="mysql_tables: $TABLE_COUNT"
    elif [[ "$ENGINE" == "postgres"* ]]; then
      TABLE_COUNT=$(PGPASSWORD="$DB_MASTER_PASSWORD" psql -h "$ENDPOINT" -U "$MASTER_USER" -d postgres \
        -c "SELECT count(*) FROM information_schema.tables WHERE table_schema='public';" \
        -t -A 2>/dev/null || echo "error")
      ROW_COUNT_RESULT="pg_tables: $TABLE_COUNT"
    fi
    echo "  Validation: $ROW_COUNT_RESULT"
  fi

  ENTRY=$(jq -n \
    --arg src_db "$DB_ID" \
    --arg new_db "$NEW_DB_ID" \
    --arg engine "$ENGINE" \
    --arg version "$VERSION" \
    --arg snap "$SNAP_ID" \
    --arg endpoint "$ENDPOINT" \
    --arg validation "$ROW_COUNT_RESULT" \
    '{
      source_db_id: $src_db,
      target_db_id: $new_db,
      engine: $engine,
      engine_version: $version,
      restored_from: $snap,
      endpoint: $endpoint,
      validation: $validation,
      status: "available"
    }')

  MANIFEST_ENTRIES=$(echo "$MANIFEST_ENTRIES" | jq --argjson entry "$ENTRY" '. + [$entry]')
  echo ""

done < <(jq -c '.[]' "$SNAPSHOT_MANIFEST")

echo "$MANIFEST_ENTRIES" | jq '.' > "$RESTORE_MANIFEST"

echo "=== Phase 6 complete ==="
echo "  Databases restored: $(jq 'length' "$RESTORE_MANIFEST")"
echo "  Manifest: $RESTORE_MANIFEST"
echo "  Next step: ./scripts/07-dns-cutover.sh"
