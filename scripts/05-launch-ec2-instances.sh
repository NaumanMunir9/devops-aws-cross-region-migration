#!/usr/bin/env bash
# ==============================================================================
# 05-launch-ec2-instances.sh — Phase 5: Launch EC2 instances in target region
#
# Reads:
#   - logs/ami-copy-manifest.json  (instance_id → target_ami_id, instance_type)
#   - config/instance-mapping.json (maps source instance_id to target placement)
#
# config/instance-mapping.json schema:
# [
#   {
#     "source_instance_id": "i-0abc123",
#     "instance_type_override": "t3.medium",   (optional — defaults to source type)
#     "target_subnet_id": "subnet-xxx",         (from terraform output)
#     "security_group_ids": ["sg-yyy"],         (from terraform output)
#     "key_name": "my-target-key",
#     "iam_instance_profile": "MyAppRole",      (optional)
#     "name_tag": "app-server-1"
#   }
# ]
#
# Emits logs/ec2-launch-manifest.json
#
# Required: TARGET_REGION env var
# ==============================================================================
set -euo pipefail

TARGET_REGION="${TARGET_REGION:?Set TARGET_REGION}"
AMI_MANIFEST="logs/ami-copy-manifest.json"
INSTANCE_MAP="config/instance-mapping.json"
LAUNCH_MANIFEST="logs/ec2-launch-manifest.json"

mkdir -p logs

echo "=== Phase 5: Launch EC2 Instances in $TARGET_REGION ==="
echo ""

# Validate input files
for f in "$AMI_MANIFEST" "$INSTANCE_MAP"; do
  if [[ ! -f "$f" ]]; then
    echo "ERROR: Required file not found: $f"
    exit 1
  fi
done

# Confirm all AMIs are available (not copying)
STILL_COPYING=$(jq '[.[] | select(.status != "available")] | length' "$AMI_MANIFEST")
if [[ "$STILL_COPYING" -gt 0 ]]; then
  echo "ERROR: $STILL_COPYING AMIs are still copying. Run with --wait flag on 01-copy-amis.sh first."
  exit 1
fi

MANIFEST_ENTRIES="[]"

TOTAL=$(jq 'length' "$INSTANCE_MAP")
echo "Launching $TOTAL instances..."
echo ""

while IFS= read -r mapping; do
  SOURCE_INSTANCE_ID=$(echo "$mapping" | jq -r '.source_instance_id')
  SUBNET_ID=$(echo "$mapping" | jq -r '.target_subnet_id')
  SG_IDS=$(echo "$mapping" | jq -r '.security_group_ids | join(",")')
  KEY_NAME=$(echo "$mapping" | jq -r '.key_name // empty')
  IAM_PROFILE=$(echo "$mapping" | jq -r '.iam_instance_profile // empty')
  NAME_TAG=$(echo "$mapping" | jq -r '.name_tag // $ENV.SOURCE_INSTANCE_ID')

  # Look up target AMI from manifest
  TARGET_AMI=$(jq -r --arg iid "$SOURCE_INSTANCE_ID" '.[] | select(.instance_id == $iid) | .target_ami_id' "$AMI_MANIFEST")
  SOURCE_TYPE=$(jq -r --arg iid "$SOURCE_INSTANCE_ID" '.[] | select(.instance_id == $iid) | .instance_type' "$AMI_MANIFEST")
  INSTANCE_TYPE=$(echo "$mapping" | jq -r --arg src_type "$SOURCE_TYPE" '.instance_type_override // $src_type')

  if [[ -z "$TARGET_AMI" ]]; then
    echo "  WARNING: No AMI found for $SOURCE_INSTANCE_ID — skipping"
    continue
  fi

  echo "  Launching [$NAME_TAG] — $INSTANCE_TYPE from $TARGET_AMI"

  # Build run-instances command
  LAUNCH_ARGS=(
    --region "$TARGET_REGION"
    --image-id "$TARGET_AMI"
    --instance-type "$INSTANCE_TYPE"
    --subnet-id "$SUBNET_ID"
    --security-group-ids "$SG_IDS"
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$NAME_TAG},{Key=MigratedFrom,Value=$SOURCE_INSTANCE_ID}]"
    --query 'Instances[0].InstanceId'
    --output text
  )

  [[ -n "$KEY_NAME" ]] && LAUNCH_ARGS+=(--key-name "$KEY_NAME")
  [[ -n "$IAM_PROFILE" ]] && LAUNCH_ARGS+=(--iam-instance-profile Name="$IAM_PROFILE")

  # shellcheck disable=SC2068
  NEW_INSTANCE_ID=$(aws ec2 run-instances ${LAUNCH_ARGS[@]})

  echo "    Launched: $NEW_INSTANCE_ID — waiting for running state..."
  aws ec2 wait instance-running \
    --region "$TARGET_REGION" \
    --instance-ids "$NEW_INSTANCE_ID"

  # Get private IP
  PRIVATE_IP=$(aws ec2 describe-instances \
    --region "$TARGET_REGION" \
    --instance-ids "$NEW_INSTANCE_ID" \
    --query 'Reservations[0].Instances[0].PrivateIpAddress' \
    --output text)

  echo "    Running: $NEW_INSTANCE_ID ($PRIVATE_IP)"

  ENTRY=$(jq -n \
    --arg src_id "$SOURCE_INSTANCE_ID" \
    --arg new_id "$NEW_INSTANCE_ID" \
    --arg ami "$TARGET_AMI" \
    --arg type "$INSTANCE_TYPE" \
    --arg subnet "$SUBNET_ID" \
    --arg ip "$PRIVATE_IP" \
    --arg name "$NAME_TAG" \
    '{
      source_instance_id: $src_id,
      target_instance_id: $new_id,
      ami_id: $ami,
      instance_type: $type,
      subnet_id: $subnet,
      private_ip: $ip,
      name_tag: $name,
      status: "running"
    }')

  MANIFEST_ENTRIES=$(echo "$MANIFEST_ENTRIES" | jq --argjson entry "$ENTRY" '. + [$entry]')

done < <(jq -c '.[]' "$INSTANCE_MAP")

echo "$MANIFEST_ENTRIES" | jq '.' > "$LAUNCH_MANIFEST"

echo ""
echo "=== Phase 5 complete ==="
echo "  Instances launched: $(jq 'length' "$LAUNCH_MANIFEST")"
echo "  Manifest: $LAUNCH_MANIFEST"
echo "  Next step: ./scripts/06-restore-database.sh"
