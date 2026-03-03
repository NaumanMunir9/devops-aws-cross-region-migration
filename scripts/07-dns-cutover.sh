#!/usr/bin/env bash
# ==============================================================================
# 07-dns-cutover.sh — Phase 7: Route53 DNS cutover to target region
#
# Safety rules enforced:
#   1. Reads current Route53 record and verifies TTL <= 60s before proceeding
#      (TTL must have been lowered at least 24h before this runs)
#   2. Saves rollback state to logs/dns-rollback.json BEFORE making any change
#   3. Updates record to point at new ALB in TARGET_REGION
#   4. Waits for change to propagate (INSYNC)
#   5. Confirms new endpoint returns HTTP 200
#
# Required env vars:
#   HOSTED_ZONE_ID      — Route53 hosted zone ID (Zxxxxxxxxx)
#   DNS_RECORD_NAME     — FQDN being updated (e.g. app.example.com)
#   TARGET_ALB_DNS_NAME — DNS name of new ALB in target region
#   MAX_TTL_TO_PROCEED  — Override the 60s TTL guard (default: 60)
# ==============================================================================
set -euo pipefail

HOSTED_ZONE_ID="${HOSTED_ZONE_ID:?Set HOSTED_ZONE_ID}"
DNS_RECORD_NAME="${DNS_RECORD_NAME:?Set DNS_RECORD_NAME}"
TARGET_ALB_DNS_NAME="${TARGET_ALB_DNS_NAME:?Set TARGET_ALB_DNS_NAME}"
MAX_TTL_TO_PROCEED="${MAX_TTL_TO_PROCEED:-60}"
ROLLBACK_FILE="logs/dns-rollback.json"

mkdir -p logs

echo "=== Phase 7: Route53 DNS Cutover ==="
echo ""
echo "  Zone: $HOSTED_ZONE_ID"
echo "  Record: $DNS_RECORD_NAME"
echo "  New target: $TARGET_ALB_DNS_NAME"
echo ""

# --- Read current record state ---
echo "Reading current Route53 record..."
CURRENT_RECORD=$(aws route53 list-resource-record-sets \
  --hosted-zone-id "$HOSTED_ZONE_ID" \
  --query "ResourceRecordSets[?Name=='${DNS_RECORD_NAME}.']" \
  --output json | jq '.[0]')

if [[ -z "$CURRENT_RECORD" || "$CURRENT_RECORD" == "null" ]]; then
  echo "ERROR: No DNS record found for $DNS_RECORD_NAME in zone $HOSTED_ZONE_ID"
  exit 1
fi

RECORD_TYPE=$(echo "$CURRENT_RECORD" | jq -r '.Type')
CURRENT_TTL=$(echo "$CURRENT_RECORD" | jq -r '.TTL // 300')
CURRENT_VALUE=$(echo "$CURRENT_RECORD" | jq -r '.ResourceRecords[0].Value // .AliasTarget.DNSName')

echo "  Current record: $RECORD_TYPE $DNS_RECORD_NAME → $CURRENT_VALUE (TTL: ${CURRENT_TTL}s)"

# --- TTL guard ---
if (( CURRENT_TTL > MAX_TTL_TO_PROCEED )); then
  echo ""
  echo "ERROR: TTL is ${CURRENT_TTL}s — must be ≤ ${MAX_TTL_TO_PROCEED}s before cutover."
  echo "Lower the TTL now and wait $(( CURRENT_TTL / 60 )) minutes before re-running."
  exit 1
fi
echo "  ✓ TTL is ${CURRENT_TTL}s — safe to proceed"

# --- Save rollback state BEFORE changing anything ---
jq -n \
  --arg zone "$HOSTED_ZONE_ID" \
  --arg name "$DNS_RECORD_NAME" \
  --arg type "$RECORD_TYPE" \
  --argjson ttl "$CURRENT_TTL" \
  --arg old_value "$CURRENT_VALUE" \
  --arg new_value "$TARGET_ALB_DNS_NAME" \
  --arg timestamp "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{
    hosted_zone_id: $zone,
    record_name: $name,
    record_type: $type,
    ttl: $ttl,
    original_value: $old_value,
    new_value: $new_value,
    cutover_timestamp: $timestamp
  }' > "$ROLLBACK_FILE"

echo "  Rollback state saved to $ROLLBACK_FILE"
echo ""

# --- Build change batch ---
CHANGE_BATCH=$(jq -n \
  --arg name "${DNS_RECORD_NAME}." \
  --arg type "$RECORD_TYPE" \
  --argjson ttl "$CURRENT_TTL" \
  --arg new_value "$TARGET_ALB_DNS_NAME" \
  '{
    Comment: "Cross-region migration DNS cutover",
    Changes: [{
      Action: "UPSERT",
      ResourceRecordSet: {
        Name: $name,
        Type: $type,
        TTL: $ttl,
        ResourceRecords: [{ Value: $new_value }]
      }
    }]
  }')

echo "Applying DNS change..."
CHANGE_ID=$(aws route53 change-resource-record-sets \
  --hosted-zone-id "$HOSTED_ZONE_ID" \
  --change-batch "$CHANGE_BATCH" \
  --query 'ChangeInfo.Id' \
  --output text)

echo "  Change submitted: $CHANGE_ID"
echo "  Waiting for INSYNC..."

aws route53 wait resource-record-sets-changed \
  --id "$CHANGE_ID"

echo "  ✓ DNS change propagated (INSYNC)"

# --- Validate new endpoint ---
echo ""
echo "Validating new endpoint (up to 10 tries)..."
VALIDATED=false
for attempt in $(seq 1 10); do
  HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "https://${DNS_RECORD_NAME}/health" 2>/dev/null || echo "")
  echo "  Attempt $attempt: HTTP $HTTP_CODE"
  if [[ "$HTTP_CODE" == "200" || "$HTTP_CODE" == "204" ]]; then
    VALIDATED=true
    break
  fi
  sleep 10
done

echo ""
if [[ "$VALIDATED" == "true" ]]; then
  echo "✓ DNS cutover complete — $DNS_RECORD_NAME now pointing at $TARGET_ALB_DNS_NAME"
  echo "  To roll back: ./scripts/rollback.sh --dns-only"
else
  echo "WARNING: Health check did not return 200 after 10 attempts."
  echo "Verify the target ALB and EC2 instances are healthy before confirming."
  echo "To roll back immediately: ./scripts/rollback.sh --dns-only"
fi

echo ""
echo "=== Phase 7 complete ==="
echo "  Next step: ./scripts/08-validate.sh"
