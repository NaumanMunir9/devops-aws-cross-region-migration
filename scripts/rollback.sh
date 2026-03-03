#!/usr/bin/env bash
# ==============================================================================
# rollback.sh — Emergency rollback for AWS cross-region migration
#
# Modes:
#   --dns-only   Revert DNS in Route53 only (instant, < 60s propagation)
#                Use when: health check fails after cutover, target issues
#
#   --full       DNS revert + terminate target EC2s + delete restored RDS
#                Use when: major issue requiring complete target teardown
#
# Reads: logs/dns-rollback.json  (saved by 07-dns-cutover.sh)
#        logs/ec2-launch-manifest.json
#        logs/rds-restore-manifest.json
#
# Required: TARGET_REGION, HOSTED_ZONE_ID (for --full mode)
# ==============================================================================
set -euo pipefail

MODE="${1:-}"
TARGET_REGION="${TARGET_REGION:-}"
DNS_ROLLBACK_FILE="logs/dns-rollback.json"
LAUNCH_MANIFEST="logs/ec2-launch-manifest.json"
RESTORE_MANIFEST="logs/rds-restore-manifest.json"

RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'; NC='\033[0m'

usage() {
  echo "Usage: $0 --dns-only | --full"
  echo ""
  echo "  --dns-only   Revert DNS to source ALB (reads logs/dns-rollback.json)"
  echo "  --full       Revert DNS + terminate target EC2s + delete restored RDS"
  exit 1
}

if [[ -z "$MODE" ]]; then
  usage
fi

# --- DNS rollback (common to both modes) ---
dns_rollback() {
  echo "=== DNS Rollback ==="

  if [[ ! -f "$DNS_ROLLBACK_FILE" ]]; then
    echo -e "${RED}ERROR: $DNS_ROLLBACK_FILE not found.${NC}"
    echo "DNS cutover may not have been run yet, or rollback file was deleted."
    exit 1
  fi

  ZONE_ID=$(jq -r '.hosted_zone_id' "$DNS_ROLLBACK_FILE")
  RECORD_NAME=$(jq -r '.record_name' "$DNS_ROLLBACK_FILE")
  RECORD_TYPE=$(jq -r '.record_type' "$DNS_ROLLBACK_FILE")
  TTL=$(jq -r '.ttl' "$DNS_ROLLBACK_FILE")
  ORIGINAL_VALUE=$(jq -r '.original_value' "$DNS_ROLLBACK_FILE")

  echo -e "${YELLOW}  Reverting: $RECORD_NAME → $ORIGINAL_VALUE (TTL: ${TTL}s)${NC}"

  CHANGE_BATCH=$(jq -n \
    --arg name "${RECORD_NAME}." \
    --arg type "$RECORD_TYPE" \
    --argjson ttl "$TTL" \
    --arg value "$ORIGINAL_VALUE" \
    '{
      Comment: "Migration rollback — reverting DNS to source",
      Changes: [{
        Action: "UPSERT",
        ResourceRecordSet: {
          Name: $name,
          Type: $type,
          TTL: $ttl,
          ResourceRecords: [{ Value: $value }]
        }
      }]
    }')

  CHANGE_ID=$(aws route53 change-resource-record-sets \
    --hosted-zone-id "$ZONE_ID" \
    --change-batch "$CHANGE_BATCH" \
    --query 'ChangeInfo.Id' \
    --output text)

  echo "  Change submitted: $CHANGE_ID — waiting for INSYNC..."
  aws route53 wait resource-record-sets-changed --id "$CHANGE_ID"

  echo -e "${GREEN}  ✓ DNS reverted to $ORIGINAL_VALUE${NC}"
  mv "$DNS_ROLLBACK_FILE" "${DNS_ROLLBACK_FILE}.used"
}

# --- EC2 teardown ---
ec2_teardown() {
  echo ""
  echo "=== Terminating Target EC2 Instances ==="

  if [[ ! -f "$LAUNCH_MANIFEST" ]]; then
    echo "  No EC2 manifest found — skipping EC2 teardown"
    return
  fi

  if [[ -z "$TARGET_REGION" ]]; then
    echo -e "${RED}  ERROR: TARGET_REGION not set${NC}"
    exit 1
  fi

  INSTANCE_IDS=$(jq -r '.[].target_instance_id' "$LAUNCH_MANIFEST" | tr '\n' ' ')
  INSTANCE_COUNT=$(jq 'length' "$LAUNCH_MANIFEST")

  echo "  Terminating $INSTANCE_COUNT instances: $INSTANCE_IDS"

  # shellcheck disable=SC2086
  aws ec2 terminate-instances \
    --region "$TARGET_REGION" \
    --instance-ids $INSTANCE_IDS

  echo "  Waiting for termination..."
  # shellcheck disable=SC2086
  aws ec2 wait instance-terminated \
    --region "$TARGET_REGION" \
    --instance-ids $INSTANCE_IDS

  echo -e "${GREEN}  ✓ $INSTANCE_COUNT instances terminated${NC}"
  mv "$LAUNCH_MANIFEST" "${LAUNCH_MANIFEST}.rolled-back"
}

# --- RDS teardown ---
rds_teardown() {
  echo ""
  echo "=== Deleting Restored RDS Instances ==="

  if [[ ! -f "$RESTORE_MANIFEST" ]]; then
    echo "  No RDS restore manifest found — skipping RDS teardown"
    return
  fi

  if [[ -z "$TARGET_REGION" ]]; then
    echo -e "${RED}  ERROR: TARGET_REGION not set${NC}"
    exit 1
  fi

  while IFS= read -r db; do
    DB_ID=$(echo "$db" | jq -r '.target_db_id')
    echo "  Deleting: $DB_ID"

    aws rds delete-db-instance \
      --region "$TARGET_REGION" \
      --db-instance-identifier "$DB_ID" \
      --skip-final-snapshot \
      --delete-automated-backups

    echo "  Waiting for deletion: $DB_ID"
    aws rds wait db-instance-deleted \
      --region "$TARGET_REGION" \
      --db-instance-identifier "$DB_ID"

    echo -e "${GREEN}  ✓ Deleted: $DB_ID${NC}"
  done < <(jq -c '.[]' "$RESTORE_MANIFEST")

  mv "$RESTORE_MANIFEST" "${RESTORE_MANIFEST}.rolled-back"
}

# --- Main ---
case "$MODE" in
  --dns-only)
    echo -e "${YELLOW}=== ROLLBACK: DNS ONLY ===${NC}"
    echo ""
    dns_rollback
    echo ""
    echo -e "${GREEN}✓ DNS rollback complete.${NC}"
    echo "Source infrastructure is still running — users are now routing back to source."
    ;;

  --full)
    echo -e "${RED}=== ROLLBACK: FULL (DNS + EC2 + RDS) ===${NC}"
    echo ""
    echo -e "${YELLOW}WARNING: This will terminate ALL target EC2 instances and delete restored RDS instances.${NC}"
    echo -e "${YELLOW}Type 'yes' to confirm:${NC} "
    read -r CONFIRM
    if [[ "$CONFIRM" != "yes" ]]; then
      echo "Aborted."
      exit 1
    fi
    dns_rollback
    ec2_teardown
    rds_teardown
    echo ""
    echo -e "${GREEN}✓ Full rollback complete. Target infrastructure removed.${NC}"
    echo "Source region is now the sole active environment."
    ;;

  *)
    usage
    ;;
esac
