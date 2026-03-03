#!/usr/bin/env bash
# ==============================================================================
# 02-copy-rds-snapshots.sh — Phase 2: Cross-region RDS snapshot copy
#
# Behavior:
#   1. Discover all RDS instances in SOURCE_REGION
#   2. Create a final snapshot of each
#   3. Copy snapshots to TARGET_REGION (with KMS re-encryption)
#   4. Emit logs/rds-snapshot-manifest.json for 06-restore-database.sh
#
# Optional: RDS_KMS_KEY_ARN env var — KMS CMK in target region for re-encryption
#           (if unset, uses the target region's default RDS KMS key)
#
# Required: SOURCE_REGION, TARGET_REGION
# ==============================================================================
set -euo pipefail

SOURCE_REGION="${SOURCE_REGION:?Set SOURCE_REGION}"
TARGET_REGION="${TARGET_REGION:?Set TARGET_REGION}"
RDS_KMS_KEY_ARN="${RDS_KMS_KEY_ARN:-}"
MANIFEST="logs/rds-snapshot-manifest.json"
TIMESTAMP=$(date +%Y%m%d-%H%M%S)

mkdir -p logs

echo "=== Phase 2: Copy RDS Snapshots $SOURCE_REGION → $TARGET_REGION ==="
echo ""

# Discover all available RDS instances
DB_INSTANCES=$(aws rds describe-db-instances \
  --region "$SOURCE_REGION" \
  --query 'DBInstances[?DBInstanceStatus==`available`].{DBId:DBInstanceIdentifier,Engine:Engine,EngineVersion:EngineVersion,DBClass:DBInstanceClass,StorageGB:AllocatedStorage}' \
  --output json)

DB_COUNT=$(echo "$DB_INSTANCES" | jq 'length')
echo "Found $DB_COUNT available RDS instances."
echo ""

if [[ "$DB_COUNT" -eq 0 ]]; then
  echo "No available RDS instances found. Exiting."
  exit 1
fi

MANIFEST_ENTRIES="[]"

while IFS= read -r db; do
  DB_ID=$(echo "$db" | jq -r '.DBId')
  ENGINE=$(echo "$db" | jq -r '.Engine')
  VERSION=$(echo "$db" | jq -r '.EngineVersion')
  DB_CLASS=$(echo "$db" | jq -r '.DBClass')

  SNAP_ID="migration-${DB_ID}-${TIMESTAMP}"
  echo "  [$DB_ID] $ENGINE $VERSION ($DB_CLASS)"
  echo "    Creating final snapshot: $SNAP_ID"

  # Create snapshot
  aws rds create-db-snapshot \
    --region "$SOURCE_REGION" \
    --db-instance-identifier "$DB_ID" \
    --db-snapshot-identifier "$SNAP_ID" \
    --output text > /dev/null

  echo "    Waiting for source snapshot to complete..."
  aws rds wait db-snapshot-completed \
    --region "$SOURCE_REGION" \
    --db-snapshot-identifier "$SNAP_ID"

  echo "    Source snapshot ready. Initiating cross-region copy..."

  # Build copy command
  COPY_ARGS=(
    --region "$TARGET_REGION"
    --source-region "$SOURCE_REGION"
    --source-db-snapshot-identifier "$SNAP_ID"
    --target-db-snapshot-identifier "$SNAP_ID"
    --copy-tags
  )
  if [[ -n "$RDS_KMS_KEY_ARN" ]]; then
    COPY_ARGS+=(--kms-key-id "$RDS_KMS_KEY_ARN")
  fi

  TARGET_SNAP_ARN=$(aws rds copy-db-snapshot \
    "${COPY_ARGS[@]}" \
    --query 'DBSnapshot.DBSnapshotArn' \
    --output text)

  echo "    Copy initiated: $TARGET_SNAP_ARN"

  ENTRY=$(jq -n \
    --arg db_id "$DB_ID" \
    --arg engine "$ENGINE" \
    --arg version "$VERSION" \
    --arg class "$DB_CLASS" \
    --arg src_snap "$SNAP_ID" \
    --arg tgt_snap "$SNAP_ID" \
    --arg tgt_arn "$TARGET_SNAP_ARN" \
    '{
      db_instance_id: $db_id,
      engine: $engine,
      engine_version: $version,
      db_class: $class,
      source_snapshot_id: $src_snap,
      target_snapshot_id: $tgt_snap,
      target_snapshot_arn: $tgt_arn,
      status: "copying"
    }')

  MANIFEST_ENTRIES=$(echo "$MANIFEST_ENTRIES" | jq --argjson entry "$ENTRY" '. + [$entry]')

done < <(echo "$DB_INSTANCES" | jq -c '.[]')

echo "$MANIFEST_ENTRIES" | jq '.' > "$MANIFEST"
echo ""
echo "Waiting for all target snapshots to become available..."

while IFS= read -r snap_id; do
  echo "  Polling: $snap_id"
  aws rds wait db-snapshot-completed \
    --region "$TARGET_REGION" \
    --db-snapshot-identifier "$snap_id"
  echo "  Available: $snap_id"
done < <(jq -r '.[].target_snapshot_id' "$MANIFEST")

# Mark all available
UPDATED=$(jq '[.[] | .status = "available"]' "$MANIFEST")
echo "$UPDATED" > "$MANIFEST"

echo ""
echo "=== Phase 2 complete ==="
echo "  Databases processed: $DB_COUNT"
echo "  Manifest: $MANIFEST"
echo "  Next step: ./scripts/03-migrate-ebs-volumes.sh"
