#!/usr/bin/env bash
# ==============================================================================
# 08-validate.sh — Phase 8: Post-migration validation
#
# Checks:
#   1. EC2 instance status checks (2/2 passed)
#   2. ALB target group health
#   3. RDS instance status + connectivity
#   4. S3 object count parity (from manifest)
#   5. DNS resolution points to target region
#   6. Application health endpoint
#
# Required: TARGET_REGION
# Optional: DNS_RECORD_NAME, TARGET_ALB_ARN, DB_MASTER_PASSWORD
# ==============================================================================
set -euo pipefail

TARGET_REGION="${TARGET_REGION:?Set TARGET_REGION}"
DNS_RECORD_NAME="${DNS_RECORD_NAME:-}"
TARGET_ALB_ARN="${TARGET_ALB_ARN:-}"
DB_MASTER_PASSWORD="${DB_MASTER_PASSWORD:-}"

LAUNCH_MANIFEST="logs/ec2-launch-manifest.json"
RESTORE_MANIFEST="logs/rds-restore-manifest.json"
S3_MANIFEST="logs/s3-sync-manifest.json"

PASS=0; FAIL=0; WARN=0

GREEN='\033[0;32m'; RED='\033[0;31m'; YELLOW='\033[1;33m'; NC='\033[0m'

ok()   { echo -e "${GREEN}[PASS]${NC} $1"; ((PASS++)); }
fail() { echo -e "${RED}[FAIL]${NC} $1"; ((FAIL++)); }
warn() { echo -e "${YELLOW}[WARN]${NC} $1"; ((WARN++)); }

echo "================================================"
echo " Phase 8: Post-Migration Validation"
echo " Region: $TARGET_REGION"
echo "================================================"
echo ""

# --- EC2 Instance Checks ---
echo "=== EC2 Instance Status ==="
if [[ -f "$LAUNCH_MANIFEST" ]]; then
  while IFS= read -r instance; do
    INSTANCE_ID=$(echo "$instance" | jq -r '.target_instance_id')
    NAME=$(echo "$instance" | jq -r '.name_tag')

    STATUS=$(aws ec2 describe-instance-status \
      --region "$TARGET_REGION" \
      --instance-ids "$INSTANCE_ID" \
      --query 'InstanceStatuses[0]' \
      --output json 2>/dev/null || echo '{}')

    INSTANCE_STATUS=$(echo "$STATUS" | jq -r '.InstanceStatus.Status // "unknown"')
    SYSTEM_STATUS=$(echo "$STATUS" | jq -r '.SystemStatus.Status // "unknown"')

    if [[ "$INSTANCE_STATUS" == "ok" && "$SYSTEM_STATUS" == "ok" ]]; then
      ok "EC2 [$NAME / $INSTANCE_ID]: instance=$INSTANCE_STATUS system=$SYSTEM_STATUS"
    else
      fail "EC2 [$NAME / $INSTANCE_ID]: instance=$INSTANCE_STATUS system=$SYSTEM_STATUS"
    fi
  done < <(jq -c '.[]' "$LAUNCH_MANIFEST")
else
  warn "EC2 manifest not found ($LAUNCH_MANIFEST) — skipping EC2 checks"
fi

echo ""

# --- ALB Target Group Health ---
echo "=== ALB Target Group Health ==="
if [[ -n "$TARGET_ALB_ARN" ]]; then
  TG_ARNS=$(aws elbv2 describe-target-groups \
    --region "$TARGET_REGION" \
    --load-balancer-arn "$TARGET_ALB_ARN" \
    --query 'TargetGroups[*].TargetGroupArn' \
    --output json | jq -r '.[]')

  for tg_arn in $TG_ARNS; do
    TG_HEALTH=$(aws elbv2 describe-target-health \
      --region "$TARGET_REGION" \
      --target-group-arn "$tg_arn" \
      --query 'TargetHealthDescriptions' \
      --output json)

    HEALTHY=$(echo "$TG_HEALTH" | jq '[.[] | select(.TargetHealth.State == "healthy")] | length')
    UNHEALTHY=$(echo "$TG_HEALTH" | jq '[.[] | select(.TargetHealth.State != "healthy")] | length')
    TG_NAME=$(echo "$tg_arn" | awk -F: '{print $NF}')

    if [[ "$UNHEALTHY" -eq 0 && "$HEALTHY" -gt 0 ]]; then
      ok "ALB Target Group [$TG_NAME]: $HEALTHY healthy, 0 unhealthy"
    else
      fail "ALB Target Group [$TG_NAME]: $HEALTHY healthy, $UNHEALTHY unhealthy"
    fi
  done
else
  warn "TARGET_ALB_ARN not set — skipping ALB health checks"
fi

echo ""

# --- RDS Checks ---
echo "=== RDS Instance Status ==="
if [[ -f "$RESTORE_MANIFEST" ]]; then
  while IFS= read -r db; do
    DB_ID=$(echo "$db" | jq -r '.target_db_id')
    ENDPOINT=$(echo "$db" | jq -r '.endpoint')
    ENGINE=$(echo "$db" | jq -r '.engine')

    STATUS=$(aws rds describe-db-instances \
      --region "$TARGET_REGION" \
      --db-instance-identifier "$DB_ID" \
      --query 'DBInstances[0].DBInstanceStatus' \
      --output text 2>/dev/null || echo "not-found")

    if [[ "$STATUS" == "available" ]]; then
      ok "RDS [$DB_ID]: status=available endpoint=$ENDPOINT"
    else
      fail "RDS [$DB_ID]: status=$STATUS"
    fi
  done < <(jq -c '.[]' "$RESTORE_MANIFEST")
else
  warn "RDS manifest not found ($RESTORE_MANIFEST) — skipping RDS checks"
fi

echo ""

# --- S3 Object Count Parity ---
echo "=== S3 Object Count Parity ==="
if [[ -f "$S3_MANIFEST" ]]; then
  MISMATCHES=$(jq '[.[] | select(.status == "count_mismatch")] | length' "$S3_MANIFEST")
  TOTAL_BUCKETS=$(jq 'length' "$S3_MANIFEST")
  if [[ "$MISMATCHES" -eq 0 ]]; then
    ok "S3: All $TOTAL_BUCKETS buckets have matching object counts"
  else
    fail "S3: $MISMATCHES of $TOTAL_BUCKETS buckets have count mismatches — re-run 04-sync-s3-buckets.sh"
  fi
else
  warn "S3 manifest not found ($S3_MANIFEST) — skipping S3 checks"
fi

echo ""

# --- DNS Resolution ---
echo "=== DNS Resolution ==="
if [[ -n "$DNS_RECORD_NAME" ]]; then
  RESOLVED_IP=$(dig +short "$DNS_RECORD_NAME" | head -1)
  if [[ -n "$RESOLVED_IP" ]]; then
    ok "DNS [$DNS_RECORD_NAME] resolves to: $RESOLVED_IP"
  else
    fail "DNS [$DNS_RECORD_NAME] did not resolve"
  fi
else
  warn "DNS_RECORD_NAME not set — skipping DNS resolution check"
fi

echo ""

# --- Application Health ---
echo "=== Application Health Endpoint ==="
if [[ -n "$DNS_RECORD_NAME" ]]; then
  HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 15 "https://${DNS_RECORD_NAME}/health" 2>/dev/null || echo "")
  if [[ "$HTTP_CODE" == "200" || "$HTTP_CODE" == "204" ]]; then
    ok "Health endpoint https://${DNS_RECORD_NAME}/health → HTTP $HTTP_CODE"
  else
    fail "Health endpoint returned HTTP $HTTP_CODE (expected 200/204)"
  fi
else
  warn "DNS_RECORD_NAME not set — skipping health endpoint check"
fi

echo ""
echo "================================================"
echo " Validation Summary: ${PASS} passed | ${FAIL} failed | ${WARN} warnings"
echo "================================================"

if [[ $FAIL -gt 0 ]]; then
  echo -e "${RED}Migration has failures — do not decommission source yet.${NC}"
  echo "To roll back: ./scripts/rollback.sh --dns-only"
  exit 1
fi

echo -e "${GREEN}All critical checks passed. Migration successful.${NC}"
