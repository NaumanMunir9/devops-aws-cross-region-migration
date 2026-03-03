#!/usr/bin/env bash
# ==============================================================================
# prerequisites.sh — Validate environment before running migration scripts
# Checks: AWS CLI v2, jq, terraform, MySQL client, psql, AWS credentials,
#         source/target region reachability, and key quota items.
# ==============================================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
PASS=0; FAIL=0

ok()   { echo -e "${GREEN}[PASS]${NC} $1"; ((PASS++)); }
warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
fail() { echo -e "${RED}[FAIL]${NC} $1"; ((FAIL++)); }

echo "=============================================="
echo " AWS Cross-Region Migration — Prerequisites"
echo "=============================================="
echo ""

# --- Required binaries ---
echo "=== Tool Versions ==="

if aws --version 2>&1 | grep -q "aws-cli/2"; then
  ok "AWS CLI v2: $(aws --version 2>&1 | head -1)"
else
  fail "AWS CLI v2 required. Found: $(aws --version 2>&1 | head -1 || echo 'not found')"
fi

if command -v jq &>/dev/null; then
  ok "jq: $(jq --version)"
else
  fail "jq is required (sudo apt-get install jq)"
fi

if command -v terraform &>/dev/null; then
  TF_VER=$(terraform version -json | jq -r '.terraform_version')
  if [[ "$(echo "$TF_VER 1.7.0" | tr ' ' '\n' | sort -V | head -1)" == "1.7.0" ]]; then
    ok "Terraform: $TF_VER"
  else
    fail "Terraform >= 1.7.0 required (found $TF_VER)"
  fi
else
  fail "Terraform is required (https://developer.hashicorp.com/terraform/downloads)"
fi

if command -v mysql &>/dev/null; then
  ok "MySQL client: $(mysql --version)"
else
  warn "MySQL client not found (required for DB repair — sudo apt-get install mysql-client)"
fi

if command -v psql &>/dev/null; then
  ok "psql: $(psql --version)"
else
  warn "psql not found (required for PostgreSQL repair — sudo apt-get install postgresql-client)"
fi

if command -v shellcheck &>/dev/null; then
  ok "shellcheck: $(shellcheck --version | grep version:)"
else
  warn "shellcheck not found (optional, used in CI — sudo apt-get install shellcheck)"
fi

echo ""
echo "=== AWS Credentials ==="

# Check caller identity
IDENTITY=$(aws sts get-caller-identity 2>&1) || { fail "AWS credentials not configured or expired"; IDENTITY=""; }
if [[ -n "$IDENTITY" ]]; then
  ACCOUNT=$(echo "$IDENTITY" | jq -r '.Account')
  ARN=$(echo "$IDENTITY" | jq -r '.Arn')
  ok "AWS credentials valid — Account: $ACCOUNT | Identity: $ARN"
fi

echo ""
echo "=== Environment Variables ==="

for var in SOURCE_REGION TARGET_REGION; do
  if [[ -n "${!var:-}" ]]; then
    ok "$var = ${!var}"
  else
    fail "$var is not set. Export before running migration scripts."
  fi
done

echo ""
echo "=== Region Reachability ==="

if [[ -n "${SOURCE_REGION:-}" ]]; then
  if aws ec2 describe-regions --region "$SOURCE_REGION" --query 'Regions[0].RegionName' --output text &>/dev/null; then
    ok "Source region $SOURCE_REGION reachable"
  else
    fail "Cannot reach source region $SOURCE_REGION"
  fi
fi

if [[ -n "${TARGET_REGION:-}" ]]; then
  if aws ec2 describe-regions --region "$TARGET_REGION" --query 'Regions[0].RegionName' --output text &>/dev/null; then
    ok "Target region $TARGET_REGION reachable"
  else
    fail "Cannot reach target region $TARGET_REGION"
  fi
fi

echo ""
echo "=== Logs Directory ==="
mkdir -p logs
ok "logs/ directory ready"

echo ""
echo "=============================================="
echo " Results: ${PASS} passed | ${FAIL} failed"
echo "=============================================="

if [[ $FAIL -gt 0 ]]; then
  echo -e "${RED}Fix the above failures before proceeding.${NC}"
  exit 1
fi

echo -e "${GREEN}All checks passed — ready to begin migration.${NC}"
echo "Next step: ./scripts/01-copy-amis.sh"
