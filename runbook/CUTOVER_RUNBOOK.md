# Cutover Runbook — AWS Cross-Region Migration

**Version:** 1.0  
**Owner:** DevOps / Cloud Infrastructure  
**Criticality:** P0 — Production Cutover

---

## Pre-Requisites

Before opening this runbook, confirm:
- [ ] All scripts are tested against staging environment
- [ ] Rollback procedure tested (`./scripts/rollback.sh --dns-only` dry run)
- [ ] Stakeholders notified of maintenance window
- [ ] Support team on standby
- [ ] AWS support plan active (for quota escalation if needed)

---

## T-24 Hours: Pre-Cutover Checklist

| Time  | Action                                          | Owner  | Status |
|-------|-------------------------------------------------|--------|--------|
| T-24h | Lower DNS TTL to 60s in Route53                 | DevOps | [ ]    |
| T-24h | Verify TTL change propagated (`dig +short`)     | DevOps | [ ]    |
| T-24h | Run `./database/diagnose-db.sh` on source DB    | DBA    | [ ]    |
| T-24h | Run repair scripts if corruption found          | DBA    | [ ]    |
| T-24h | Confirm `./scripts/prerequisites.sh` passes     | DevOps | [ ]    |
| T-24h | Confirm target IAM key pair exists              | DevOps | [ ]    |
| T-4h  | Complete Phases 1–4 (AMIs, RDS, EBS, S3 sync)  | DevOps | [ ]    |
| T-4h  | Run `terraform apply` in target region          | DevOps | [ ]    |
| T-2h  | Launch EC2 instances (Phase 5)                  | DevOps | [ ]    |
| T-2h  | Restore RDS (Phase 6)                           | DevOps | [ ]    |
| T-1h  | Validate target environment health              | DevOps | [ ]    |
| T-1h  | Prepare DNS change batch (do not apply yet)     | DevOps | [ ]    |

---

## T-1 Hour: Final Pre-Cutover Checks

```bash
# 1. Verify all EC2 instances are 2/2 status checks
aws ec2 describe-instance-status \
  --region $TARGET_REGION \
  --instance-ids $(jq -r '.[].target_instance_id' logs/ec2-launch-manifest.json | tr '\n' ' ') \
  --query 'InstanceStatuses[*].{ID:InstanceId,Status:InstanceStatus.Status,System:SystemStatus.Status}'

# 2. Verify RDS is available
aws rds describe-db-instances \
  --region $TARGET_REGION \
  --query 'DBInstances[*].{ID:DBInstanceIdentifier,Status:DBInstanceStatus,Endpoint:Endpoint.Address}'

# 3. Confirm ALB target group healthy
aws elbv2 describe-target-health \
  --region $TARGET_REGION \
  --target-group-arn $TARGET_TG_ARN

# 4. Final S3 delta sync (run immediately before cutover)
./scripts/04-sync-s3-buckets.sh

# 5. Verify DNS TTL is still ≤ 60s
dig +short $DNS_RECORD_NAME
```

**GO / NO-GO Decision Point**

| Check                    | Pass Criteria            | Result |
|--------------------------|--------------------------|--------|
| EC2 status checks        | All 2/2                  | [ ]    |
| RDS available            | All "available"          | [ ]    |
| ALB health               | All targets healthy      | [ ]    |
| S3 object counts         | No mismatches            | [ ]    |
| DNS TTL                  | ≤ 60s                    | [ ]    |
| DB row counts vs source  | Difference ≤ 0.1%        | [ ]    |

**If all checks pass: proceed to T=0**  
**If any check fails: abort and reschedule**

---

## T=0: Cutover Sequence

⚠️ **Communicate to team:** "Starting DNS cutover now — T=0"

### Step 1 — Stop source writes (optional, for maximum consistency)

```bash
# If you can briefly restrict access to source (firewall rule or SG change):
# - Remove the source ALB listener rules for a 30-second window
# - This ensures no writes occur during DNS TTL drain
# This step is OPTIONAL — the AMI + RDS snapshot method works without it
```

### Step 2 — Execute DNS cutover

```bash
export HOSTED_ZONE_ID="Z..."
export DNS_RECORD_NAME="app.example.com"
export TARGET_ALB_DNS_NAME="my-alb-123.eu-west-1.elb.amazonaws.com"

./scripts/07-dns-cutover.sh
```

Expected output:
```
✓ DNS change propagated (INSYNC)
✓ DNS cutover complete — app.example.com → my-alb-123.eu-west-1.elb.amazonaws.com
```

### Step 3 — Confirm live traffic on target (5-minute window)

```bash
# Watch ALB access logs for new requests in target region
watch -n5 'aws cloudwatch get-metric-statistics \
  --region $TARGET_REGION \
  --namespace AWS/ApplicationELB \
  --metric-name RequestCount \
  --statistics Sum \
  --period 60 \
  --start-time $(date -u -Iseconds --date="1 minute ago") \
  --end-time $(date -u -Iseconds) \
  --dimensions Name=LoadBalancer,Value=$TARGET_ALB_SUFFIX'
```

### Step 4 — Run validation suite

```bash
export TARGET_REGION=eu-west-1
export DNS_RECORD_NAME=app.example.com
export TARGET_ALB_ARN=arn:aws:elasticloadbalancing:...

./scripts/08-validate.sh
```

**Expected result:** All checks PASS

---

## ⚡ Rollback Decision Tree

```
❓ Health check returns non-200?
   └── Wait 2 minutes (TTL drain from source)
       └── Still failing?
           └── ./scripts/rollback.sh --dns-only   ← Takes ~60 seconds

❓ EC2 instances failing status checks?
   └── Check AMI copy — did all AMIs report 'available'?
   └── ./scripts/rollback.sh --dns-only (revert traffic to source first)
   └── Debug target EC2 → then re-launch if needed

❓ RDS connectivity failing?
   └── Check security group rules (DB SG allows app tier?)
   └── Check DB parameter group (strict mode mismatch?)
   └── ./scripts/rollback.sh --dns-only (keep source DB running)
```

### Immediate 60-second rollback:

```bash
./scripts/rollback.sh --dns-only
```

### Full teardown (abort migration entirely):

```bash
./scripts/rollback.sh --full
# Prompts for 'yes' confirmation before terminating targets
```

---

## T+1 Hour: Post-Cutover Monitoring

```bash
# 1. Monitor error rates in target region CloudWatch
# 2. Verify no active DB connections pointing at source RDS
# 3. Confirm S3 bucket CORS and lifecycle policies transferred correctly
# 4. Check application logs for any hardcoded source region endpoints

# Source instances: leave running (but stopped) for 48h before decommission
aws ec2 stop-instances --region $SOURCE_REGION \
  --instance-ids $(jq -r '.[].instance_id' logs/ami-copy-manifest.json | tr '\n' ' ')
```

---

## T+48 Hours: Decommission Checklist

- [ ] Confirm zero traffic to source region for 48 hours (CloudWatch)
- [ ] Raise TTL back to 300s on the new record
- [ ] Delete source RDS instances (`--final-db-snapshot-identifier`)
- [ ] Terminate source EC2 instances
- [ ] Delete source AMIs (they are now in target region)
- [ ] Archive migration logs: `tar czf migration-logs-$(date +%Y%m%d).tar.gz logs/`
- [ ] Update DNS record TTL to 300s
- [ ] Tag target resources with `MigrationDate`, `MigratedFrom`

---

## Contacts and Escalation

| Role            | Contact                   | When to escalate              |
|-----------------|---------------------------|-------------------------------|
| Lead DevOps     | (fill in)                 | All decisions during cutover  |
| DB Admin        | (fill in)                 | Any database validation fail  |
| AWS Support     | Case via console          | Quota or service limit issues |
| Client POC      | (fill in)                 | After any rollback            |
