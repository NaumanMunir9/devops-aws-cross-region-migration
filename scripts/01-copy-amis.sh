#!/usr/bin/env bash
# ==============================================================================
# 01-copy-amis.sh — Phase 1: Copy AMI images from source to target region
#
# Behavior:
#   1. Discover all running EC2 instances in SOURCE_REGION
#   2. Create an AMI from each (source instance keeps running — zero downtime)
#   3. Initiate async copy-image to TARGET_REGION
#   4. Emit logs/ami-copy-manifest.json for use by 05-launch-ec2-instances.sh
#
# Optional flag: --wait   (poll until all copied AMIs are 'available')
#
# Required: SOURCE_REGION, TARGET_REGION env vars
# ==============================================================================
set -euo pipefail

SOURCE_REGION="${SOURCE_REGION:?Set SOURCE_REGION}"
TARGET_REGION="${TARGET_REGION:?Set TARGET_REGION}"
MANIFEST="logs/ami-copy-manifest.json"
WAIT_FLAG="${1:-}"
TIMESTAMP=$(date +%Y%m%d-%H%M%S)

mkdir -p logs

echo "=== Phase 1: Copy AMIs from $SOURCE_REGION → $TARGET_REGION ==="
echo ""

# Discover running instances
echo "Discovering running EC2 instances in $SOURCE_REGION..."
INSTANCES=$(aws ec2 describe-instances \
  --region "$SOURCE_REGION" \
  --filters "Name=instance-state-name,Values=running" \
  --query 'Reservations[*].Instances[*].{InstanceId:InstanceId, Name:Tags[?Key==`Name`]|[0].Value, InstanceType:InstanceType}' \
  --output json | jq 'flatten')

INSTANCE_COUNT=$(echo "$INSTANCES" | jq 'length')
echo "Found $INSTANCE_COUNT running instances."
echo ""

if [[ "$INSTANCE_COUNT" -eq 0 ]]; then
  echo "No running instances found in $SOURCE_REGION. Exiting."
  exit 1
fi

# Build manifest array
MANIFEST_ENTRIES="[]"

while IFS= read -r instance; do
  INSTANCE_ID=$(echo "$instance" | jq -r '.InstanceId')
  INSTANCE_NAME=$(echo "$instance" | jq -r '.Name // "unnamed"')
  INSTANCE_TYPE=$(echo "$instance" | jq -r '.InstanceType')

  echo "  [$INSTANCE_ID] $INSTANCE_NAME ($INSTANCE_TYPE)"

  # Create AMI from running instance (no-reboot = source stays running)
  AMI_NAME="migration-${INSTANCE_NAME:-$INSTANCE_ID}-${TIMESTAMP}"
  SOURCE_AMI_ID=$(aws ec2 create-image \
    --region "$SOURCE_REGION" \
    --instance-id "$INSTANCE_ID" \
    --name "$AMI_NAME" \
    --no-reboot \
    --query 'ImageId' \
    --output text)

  echo "    Created source AMI: $SOURCE_AMI_ID — waiting for available..."

  # Wait for source AMI to be available before copying
  aws ec2 wait image-available \
    --region "$SOURCE_REGION" \
    --image-ids "$SOURCE_AMI_ID"

  echo "    Source AMI available. Initiating cross-region copy..."

  # Copy AMI to target region
  TARGET_AMI_ID=$(aws ec2 copy-image \
    --region "$TARGET_REGION" \
    --source-region "$SOURCE_REGION" \
    --source-image-id "$SOURCE_AMI_ID" \
    --name "$AMI_NAME" \
    --query 'ImageId' \
    --output text)

  echo "    Target AMI copy initiated: $TARGET_AMI_ID"

  # Append to manifest
  ENTRY=$(jq -n \
    --arg iid "$INSTANCE_ID" \
    --arg iname "$INSTANCE_NAME" \
    --arg itype "$INSTANCE_TYPE" \
    --arg src_ami "$SOURCE_AMI_ID" \
    --arg tgt_ami "$TARGET_AMI_ID" \
    --arg ami_name "$AMI_NAME" \
    '{
      instance_id: $iid,
      instance_name: $iname,
      instance_type: $itype,
      source_ami_id: $src_ami,
      target_ami_id: $tgt_ami,
      ami_name: $ami_name,
      status: "copying"
    }')

  MANIFEST_ENTRIES=$(echo "$MANIFEST_ENTRIES" | jq --argjson entry "$ENTRY" '. + [$entry]')

done < <(echo "$INSTANCES" | jq -c '.[]')

# Write manifest
echo "$MANIFEST_ENTRIES" | jq '.' > "$MANIFEST"
echo ""
echo "Manifest written to $MANIFEST"

# Optional: wait for all copies to complete
if [[ "$WAIT_FLAG" == "--wait" ]]; then
  echo ""
  echo "Waiting for all AMI copies to become available in $TARGET_REGION..."
  TARGET_AMIS=$(jq -r '.[].target_ami_id' "$MANIFEST" | tr '\n' ' ')
  # shellcheck disable=SC2086
  aws ec2 wait image-available \
    --region "$TARGET_REGION" \
    --image-ids $TARGET_AMIS
  echo "All AMIs available."

  # Update manifest status
  UPDATED=$(jq '[.[] | .status = "available"]' "$MANIFEST")
  echo "$UPDATED" > "$MANIFEST"
fi

echo ""
echo "=== Phase 1 complete ==="
echo "  Instances processed: $INSTANCE_COUNT"
echo "  Manifest: $MANIFEST"
echo "  Next step: ./scripts/02-copy-rds-snapshots.sh"
