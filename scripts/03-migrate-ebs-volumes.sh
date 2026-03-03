#!/usr/bin/env bash
# ==============================================================================
# 03-migrate-ebs-volumes.sh — Phase 3: Copy EBS snapshots cross-region
#
# Behavior:
#   1. Find all attached EBS volumes for running instances in SOURCE_REGION
#   2. Create snapshots of each volume
#   3. Copy snapshots to TARGET_REGION
#   4. Emit logs/ebs-snapshot-manifest.json
#
# Note: EBS volumes attached to root devices are already covered by the AMI
# copy in Phase 1. This script handles additional *data* volumes only.
# Set SKIP_ROOT_VOLUMES=true (default) to avoid duplicating root device work.
#
# Required: SOURCE_REGION, TARGET_REGION
# ==============================================================================
set -euo pipefail

SOURCE_REGION="${SOURCE_REGION:?Set SOURCE_REGION}"
TARGET_REGION="${TARGET_REGION:?Set TARGET_REGION}"
SKIP_ROOT_VOLUMES="${SKIP_ROOT_VOLUMES:-true}"
MANIFEST="logs/ebs-snapshot-manifest.json"
TIMESTAMP=$(date +%Y%m%d-%H%M%S)

mkdir -p logs

echo "=== Phase 3: Copy EBS Volume Snapshots $SOURCE_REGION → $TARGET_REGION ==="
echo ""

# Get all attached volumes from running instances
VOLUMES=$(aws ec2 describe-volumes \
  --region "$SOURCE_REGION" \
  --filters "Name=status,Values=in-use" \
  --query 'Volumes[*].{VolumeId:VolumeId, Size:Size, VolumeType:VolumeType, InstanceId:Attachments[0].InstanceId, Device:Attachments[0].Device, DeleteOnTermination:Attachments[0].DeleteOnTermination}' \
  --output json)

# Optionally skip volumes attached as root device (/dev/xvda, /dev/sda1)
if [[ "$SKIP_ROOT_VOLUMES" == "true" ]]; then
  VOLUMES=$(echo "$VOLUMES" | jq '[.[] | select(.Device != "/dev/xvda" and .Device != "/dev/sda1" and .Device != "/dev/sda")]')
  echo "Skipping root device volumes (already covered by AMI copy in Phase 1)"
fi

VOL_COUNT=$(echo "$VOLUMES" | jq 'length')
echo "Found $VOL_COUNT data volumes to snapshot."
echo ""

if [[ "$VOL_COUNT" -eq 0 ]]; then
  echo "No data volumes to migrate — writing empty manifest."
  echo "[]" > "$MANIFEST"
  exit 0
fi

MANIFEST_ENTRIES="[]"

while IFS= read -r vol; do
  VOL_ID=$(echo "$vol" | jq -r '.VolumeId')
  INSTANCE_ID=$(echo "$vol" | jq -r '.InstanceId // "detached"')
  DEVICE=$(echo "$vol" | jq -r '.Device')
  SIZE=$(echo "$vol" | jq -r '.Size')
  VOL_TYPE=$(echo "$vol" | jq -r '.VolumeType')

  SNAP_DESC="migration-${VOL_ID}-${DEVICE//\//-}-${TIMESTAMP}"
  echo "  [$VOL_ID] attached to $INSTANCE_ID at $DEVICE (${SIZE}GiB $VOL_TYPE)"

  SOURCE_SNAP_ID=$(aws ec2 create-snapshot \
    --region "$SOURCE_REGION" \
    --volume-id "$VOL_ID" \
    --description "$SNAP_DESC" \
    --query 'SnapshotId' \
    --output text)

  echo "    Created snapshot $SOURCE_SNAP_ID — waiting..."
  aws ec2 wait snapshot-completed \
    --region "$SOURCE_REGION" \
    --snapshot-ids "$SOURCE_SNAP_ID"

  echo "    Snapshot ready. Copying to $TARGET_REGION..."
  TARGET_SNAP_ID=$(aws ec2 copy-snapshot \
    --region "$TARGET_REGION" \
    --source-region "$SOURCE_REGION" \
    --source-snapshot-id "$SOURCE_SNAP_ID" \
    --description "$SNAP_DESC" \
    --query 'SnapshotId' \
    --output text)

  echo "    Target snapshot: $TARGET_SNAP_ID"

  ENTRY=$(jq -n \
    --arg vol_id "$VOL_ID" \
    --arg instance_id "$INSTANCE_ID" \
    --arg device "$DEVICE" \
    --argjson size "$SIZE" \
    --arg vol_type "$VOL_TYPE" \
    --arg src_snap "$SOURCE_SNAP_ID" \
    --arg tgt_snap "$TARGET_SNAP_ID" \
    '{
      volume_id: $vol_id,
      attached_instance: $instance_id,
      device: $device,
      size_gb: $size,
      volume_type: $vol_type,
      source_snapshot_id: $src_snap,
      target_snapshot_id: $tgt_snap,
      status: "copying"
    }')

  MANIFEST_ENTRIES=$(echo "$MANIFEST_ENTRIES" | jq --argjson entry "$ENTRY" '. + [$entry]')

done < <(echo "$VOLUMES" | jq -c '.[]')

echo "$MANIFEST_ENTRIES" | jq '.' > "$MANIFEST"

echo ""
echo "Waiting for all EBS snapshot copies to complete..."
while IFS= read -r snap_id; do
  echo "  Polling: $snap_id"
  aws ec2 wait snapshot-completed --region "$TARGET_REGION" --snapshot-ids "$snap_id"
  echo "  Complete: $snap_id"
done < <(jq -r '.[].target_snapshot_id' "$MANIFEST")

UPDATED=$(jq '[.[] | .status = "available"]' "$MANIFEST")
echo "$UPDATED" > "$MANIFEST"

echo ""
echo "=== Phase 3 complete ==="
echo "  Volumes processed: $VOL_COUNT"
echo "  Manifest: $MANIFEST"
echo "  Next step: ./scripts/04-sync-s3-buckets.sh"
