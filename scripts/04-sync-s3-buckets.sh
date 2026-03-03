#!/usr/bin/env bash
# ==============================================================================
# 04-sync-s3-buckets.sh — Phase 4: Sync S3 buckets to target region
#
# Behavior:
#   1. List all S3 buckets in source region (by bucket location filtering)
#   2. Create a corresponding bucket in TARGET_REGION (if not exists)
#   3. Run aws s3 sync --exact-timestamps for each bucket
#   4. Validate object count matches source
#   5. Emit logs/s3-sync-manifest.json
#
# Run again after Phase 8 (during maintenance window) for delta sync.
#
# Required: SOURCE_REGION, TARGET_REGION
# Optional: S3_BUCKET_PREFIX — if set, only sync buckets matching this prefix
# ==============================================================================
set -euo pipefail

SOURCE_REGION="${SOURCE_REGION:?Set SOURCE_REGION}"
TARGET_REGION="${TARGET_REGION:?Set TARGET_REGION}"
S3_BUCKET_PREFIX="${S3_BUCKET_PREFIX:-}"
MANIFEST="logs/s3-sync-manifest.json"

mkdir -p logs

echo "=== Phase 4: Sync S3 Buckets to $TARGET_REGION ==="
echo ""

# List all buckets and filter by source region
ALL_BUCKETS=$(aws s3api list-buckets --query 'Buckets[*].Name' --output json)

echo "Filtering buckets in $SOURCE_REGION..."
SOURCE_BUCKETS="[]"

while IFS= read -r bucket; do
  LOCATION=$(aws s3api get-bucket-location --bucket "$bucket" --query 'LocationConstraint' --output text 2>/dev/null || echo "unknown")
  # us-east-1 returns "None" for location
  if [[ "$LOCATION" == "None" ]]; then LOCATION="us-east-1"; fi

  if [[ "$LOCATION" == "$SOURCE_REGION" ]]; then
    if [[ -z "$S3_BUCKET_PREFIX" ]] || [[ "$bucket" == ${S3_BUCKET_PREFIX}* ]]; then
      SOURCE_BUCKETS=$(echo "$SOURCE_BUCKETS" | jq --arg b "$bucket" '. + [$b]')
    fi
  fi
done < <(echo "$ALL_BUCKETS" | jq -r '.[]')

BUCKET_COUNT=$(echo "$SOURCE_BUCKETS" | jq 'length')
echo "Found $BUCKET_COUNT buckets in $SOURCE_REGION to sync."
echo ""

if [[ "$BUCKET_COUNT" -eq 0 ]]; then
  echo "No buckets found — writing empty manifest."
  echo "[]" > "$MANIFEST"
  exit 0
fi

MANIFEST_ENTRIES="[]"

while IFS= read -r bucket; do
  TARGET_BUCKET="${bucket}-${TARGET_REGION}"
  echo "  [$bucket] → [$TARGET_BUCKET]"

  # Create target bucket if not exists
  if ! aws s3api head-bucket --bucket "$TARGET_BUCKET" --region "$TARGET_REGION" 2>/dev/null; then
    echo "    Creating target bucket: $TARGET_BUCKET"
    if [[ "$TARGET_REGION" == "us-east-1" ]]; then
      aws s3api create-bucket \
        --bucket "$TARGET_BUCKET" \
        --region "$TARGET_REGION" > /dev/null
    else
      aws s3api create-bucket \
        --bucket "$TARGET_BUCKET" \
        --region "$TARGET_REGION" \
        --create-bucket-configuration LocationConstraint="$TARGET_REGION" > /dev/null
    fi

    # Enable versioning if source has it
    SRC_VERSIONING=$(aws s3api get-bucket-versioning --bucket "$bucket" --query 'Status' --output text 2>/dev/null || echo "")
    if [[ "$SRC_VERSIONING" == "Enabled" ]]; then
      aws s3api put-bucket-versioning \
        --bucket "$TARGET_BUCKET" \
        --versioning-configuration Status=Enabled
      echo "    Versioning enabled on target bucket"
    fi
  fi

  # Count source objects
  SOURCE_COUNT=$(aws s3api list-objects-v2 \
    --bucket "$bucket" \
    --query 'length(Contents)' \
    --output text 2>/dev/null || echo "0")
  [[ "$SOURCE_COUNT" == "None" ]] && SOURCE_COUNT=0

  echo "    Source object count: $SOURCE_COUNT"
  echo "    Syncing..."

  aws s3 sync \
    "s3://${bucket}" \
    "s3://${TARGET_BUCKET}" \
    --source-region "$SOURCE_REGION" \
    --region "$TARGET_REGION" \
    --exact-timestamps \
    --no-progress

  # Validate target object count
  TARGET_COUNT=$(aws s3api list-objects-v2 \
    --bucket "$TARGET_BUCKET" \
    --region "$TARGET_REGION" \
    --query 'length(Contents)' \
    --output text 2>/dev/null || echo "0")
  [[ "$TARGET_COUNT" == "None" ]] && TARGET_COUNT=0

  STATUS="ok"
  if [[ "$SOURCE_COUNT" -ne "$TARGET_COUNT" ]]; then
    echo "    WARNING: count mismatch — source=$SOURCE_COUNT target=$TARGET_COUNT"
    STATUS="count_mismatch"
  else
    echo "    Validated: $TARGET_COUNT objects match"
  fi

  ENTRY=$(jq -n \
    --arg src "$bucket" \
    --arg tgt "$TARGET_BUCKET" \
    --argjson src_count "$SOURCE_COUNT" \
    --argjson tgt_count "$TARGET_COUNT" \
    --arg status "$STATUS" \
    '{
      source_bucket: $src,
      target_bucket: $tgt,
      source_object_count: $src_count,
      target_object_count: $tgt_count,
      status: $status
    }')

  MANIFEST_ENTRIES=$(echo "$MANIFEST_ENTRIES" | jq --argjson entry "$ENTRY" '. + [$entry]')

done < <(echo "$SOURCE_BUCKETS" | jq -r '.[]')

echo "$MANIFEST_ENTRIES" | jq '.' > "$MANIFEST"

MISMATCHES=$(jq '[.[] | select(.status == "count_mismatch")] | length' "$MANIFEST")

echo ""
echo "=== Phase 4 complete ==="
echo "  Buckets synced: $BUCKET_COUNT"
echo "  Count mismatches: $MISMATCHES"
echo "  Manifest: $MANIFEST"
if [[ "$MISMATCHES" -gt 0 ]]; then
  echo "  WARNING: Re-run this script after resolving mismatches."
fi
echo "  Next step: terraform apply (then ./scripts/05-launch-ec2-instances.sh)"
