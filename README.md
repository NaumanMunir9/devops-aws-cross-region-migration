# AWS Cross-Region Infrastructure Migration — EC2, RDS, VPC & DNS Cutover

> Production-tested runbook and automation scripts for migrating a full AWS environment across regions — covering EC2 AMIs, RDS snapshots, EBS volumes, S3 data, VPC rebuild, and zero-downtime DNS cutover.

## Problem Statement

AWS cross-region migrations fail in predictable ways: AMI copies that complete but produce instances that won't boot in the target region due to virtualization type mismatches, RDS snapshots that restore with the wrong parameter groups, VPC configurations rebuilt from memory rather than source-of-truth code, and DNS cutovers with TTLs that weren't lowered 24 hours in advance. The result is multi-hour outages instead of the planned 15-minute maintenance window. When a database corruption or engine failure is also in scope, the risk compounds — a broken database migrated to a new region is still a broken database, just in a different location.

## Solution Overview

This repository provides a phased, scripted migration approach that separates each concern: AMI copies complete asynchronously before any instance is touched, the VPC and networking layer in the target region is rebuilt reproducibly via Terraform (not point-and-click), database recovery runs and validates before any snapshot migration begins, and DNS cutover uses a pre-lowered TTL + health check gate. Every phase produces a validation checkpoint that must pass before the next phase runs. The rollback script undoes phases in reverse order.

## Architecture

```mermaid
flowchart LR
    subgraph Source["📍 Source Region (e.g. us-east-1)"]
        direction TB
        SRC_VPC["🌐 VPC + Subnets"]
        SRC_EC2["💻 EC2 Instances\n(AMIs copied before stop)"]
        SRC_RDS["🗄️ RDS Instance\n(snapshot before migration)"]
        SRC_EBS["💾 EBS Volumes\n(snapshots copied)"]
        SRC_S3["🪣 S3 Buckets\n(cross-region replication)"]
        SRC_LB["⚖️ Load Balancer\n(ALB/NLB)"]
        SRC_R53["🌍 Route53 DNS\n(TTL lowered 24h prior)"]
    end

    subgraph Migration["⚙️ Migration Engine (this repo)"]
        direction TB
        Phase1["Phase 1: AMI Copy\nscripts/01-copy-amis.sh"]
        Phase2["Phase 2: RDS Snapshot Copy\nscripts/02-copy-rds-snapshots.sh"]
        Phase3["Phase 3: EBS Snapshot Copy\nscripts/03-migrate-ebs-volumes.sh"]
        Phase4["Phase 4: S3 Sync\nscripts/04-sync-s3-buckets.sh"]
        Phase5["Phase 5: VPC + Network\nterraform apply"]
        Phase6["Phase 6: Launch EC2\nscripts/05-launch-ec2-instances.sh"]
        Phase7["Phase 7: DB Restore\nscripts/06-restore-database.sh"]
        Phase8["Phase 8: DNS Cutover\nscripts/07-dns-cutover.sh"]
    end

    subgraph Target["🎯 Target Region (e.g. eu-west-1)"]
        direction TB
        TGT_VPC["🌐 VPC + Subnets\n(Terraform managed)"]
        TGT_EC2["💻 EC2 Instances\n(launched from copied AMIs)"]
        TGT_RDS["🗄️ RDS Instance\n(restored from snapshot)"]
        TGT_EBS["💾 EBS Volumes\n(attached to new EC2s)"]
        TGT_S3["🪣 S3 Buckets\n(replicated + validated)"]
        TGT_LB["⚖️ Load Balancer\n(same config, new region)"]
        TGT_SG["🔒 Security Groups\n(recreated via Terraform)"]
        TGT_IAM["👤 IAM Roles\n(documented + verified)"]
    end

    Source -->|"Phase 1–4\n(async, source stays running)"| Migration
    Migration -->|"Phase 5–8\n(target built, then cutover)"| Target

    SRC_R53 -->|"TTL 60s → cutover → point to TGT_LB"| TGT_LB

    style Source fill:#fff3e0,stroke:#E65100
    style Target fill:#e8f5e9,stroke:#2E7D32
    style Migration fill:#e3f2fd,stroke:#1565C0
```

## Tech Stack

| Layer | Technology | Notes |
|---|---|---|
| Cloud | AWS | EC2, RDS, EBS, S3, VPC, IAM, Route53, ALB |
| IaC | Terraform ≥ 1.7 | VPC + networking in target region |
| Automation | AWS CLI v2 + bash | Migration phase scripts |
| DB Recovery | MySQL 8.x / PostgreSQL 14+ | Repair, export, restore |
| DNS | Route53 + low-TTL cutover | Health-check gated |
| OS | Amazon Linux 2023 / Ubuntu 22.04 | EC2 instances |

## Prerequisites

- [ ] AWS CLI v2 installed and configured (`aws configure` with source-region credentials)
- [ ] AWS CLI profile for target region configured (`aws configure --profile target`)
- [ ] Terraform ≥ 1.7 installed (`brew install terraform` / `tfenv install 1.7.5`)
- [ ] `jq` installed (`brew install jq` / `apt install jq`)
- [ ] IAM permissions: EC2 full, RDS full, S3 full, Route53 full, IAM read (for role audit)
- [ ] MySQL client or `psql` installed (for database recovery phase)
- [ ] Sufficient quota in target region for EC2 instance types in use
- [ ] TTL on production DNS records **already lowered to 60 seconds** (do this 24h before cutover)

## Quick Start

```bash
# 1. Clone repository
git clone https://github.com/NaumanMunir9/devops-aws-cross-region-migration.git
cd devops-aws-cross-region-migration

# 2. Set environment variables
export SOURCE_REGION="us-east-1"
export TARGET_REGION="eu-west-1"
export AWS_PROFILE="default"          # profile with source region access
export TARGET_PROFILE="target"        # profile with target region access

# 3. Run prerequisites check
bash scripts/prerequisites.sh

# 4. Phase 1: Copy AMIs to target region (runs in background, takes 15-60 min)
bash scripts/01-copy-amis.sh

# 5. Phase 2-4: Copy RDS snapshots, EBS volumes, S3 data (can run in parallel)
bash scripts/02-copy-rds-snapshots.sh
bash scripts/03-migrate-ebs-volumes.sh
bash scripts/04-sync-s3-buckets.sh

# 6. Phase 5: Build VPC + networking in target region
cd terraform && terraform init && terraform apply -auto-approve
cd ..

# 7. Phase 6-7: Launch EC2 instances and restore database
bash scripts/05-launch-ec2-instances.sh
bash scripts/06-restore-database.sh

# 8. Validate everything before DNS cutover
bash scripts/08-validate.sh

# 9. DNS cutover (point of no easy return)
bash scripts/07-dns-cutover.sh
```

## Detailed Migration Steps

### Step 1 — Database Recovery (If Database Is Broken)

**Run this before any migration if the source database is corrupted.** Do not migrate a broken database.

```bash
# Diagnose the database engine and error state
bash database/diagnose-db.sh

# For MySQL corruption:
bash database/repair-mysql.sh

# For PostgreSQL corruption:
bash database/repair-postgres.sh
```

The repair scripts:
1. Identify corrupted tables via `SHOW TABLE STATUS` or `pg_catalog.pg_tables`
2. Attempt `REPAIR TABLE` (MySQL) or `REINDEX` (PostgreSQL)
3. Export a clean dump to `/tmp/db-recovered.sql`
4. Validate the dump file size and row counts before declaring success

### Step 2 — AMI Copy (Phase 1)

AMIs are region-specific. `01-copy-amis.sh` discovers all running EC2 instances, creates AMIs of each, then copies them to the target region. The source instance stays running during this phase — no downtime yet.

```bash
bash scripts/01-copy-amis.sh
# Output: logs/ami-copy-manifest.json (maps source AMI IDs → target AMI IDs)
```

Wait for all AMIs to reach `available` state before proceeding:
```bash
bash scripts/01-copy-amis.sh --wait
```

### Step 3 — RDS Snapshot Copy (Phase 2)

```bash
bash scripts/02-copy-rds-snapshots.sh
# Output: logs/rds-snapshot-manifest.json
```

The script creates a final snapshot of each RDS instance, then copies it cross-region with KMS re-encryption if the source uses CMK.

### Step 4 — EBS + S3 Copy (Phases 3–4)

These can run in parallel after Phase 1–2 are underway:

```bash
bash scripts/03-migrate-ebs-volumes.sh &
bash scripts/04-sync-s3-buckets.sh &
wait
```

`04-sync-s3-buckets.sh` uses `aws s3 sync` with `--exact-timestamps` and validates object counts post-sync.

### Step 5 — Rebuild VPC + Networking (Terraform)

The source VPC configuration is documented in `terraform/environments/source-audit/` (read-only reference). The target VPC is built to match:

```bash
cd terraform

# Configure target region
export AWS_DEFAULT_REGION="${TARGET_REGION}"
export AWS_PROFILE="${TARGET_PROFILE}"

terraform init
terraform plan -var-file="target.tfvars"
terraform apply -var-file="target.tfvars"
```

### Step 6 — Launch EC2 Instances (Phase 5)

`05-launch-ec2-instances.sh` reads `logs/ami-copy-manifest.json` and launches one EC2 instance per source server, placing each in the correct subnet based on the tag mapping in `config/instance-mapping.json`.

```bash
bash scripts/05-launch-ec2-instances.sh
# Output: logs/ec2-launch-manifest.json (source instance ID → new instance ID)
```

### Step 7 — Restore Database (Phase 6)

```bash
bash scripts/06-restore-database.sh
```

This script:
1. Restores the RDS snapshot created in Phase 2
2. Applies the correct parameter group for the target region
3. Verifies connectivity and row counts against the source database export
4. Outputs a connection string for application configuration

### Step 8 — Validate Before Cutover

**Do not proceed to DNS cutover until this passes.**

```bash
bash scripts/08-validate.sh
```

Checks:
- All EC2 instances in target region pass status checks
- Database connectivity + row count matches source
- S3 object counts match
- Load balancer health checks pass
- Security group rules match source configuration
- IAM roles exist and have correct policies

### Step 9 — DNS Cutover (Phase 8)

The lowest-risk part of the entire migration, if done correctly:

```bash
bash scripts/07-dns-cutover.sh
```

Prerequisites enforced by the script:
- TTL on all records must be ≤ 60 seconds (script reads current TTL and aborts if not)
- Target load balancer health checks must be passing
- Rollback DNS (old values) saved to `logs/dns-rollback.json` before any changes

The script updates Route53 records to point to the new region's load balancers atomically via a change batch.

## Configuration Reference

| Variable | Description | Default | Required |
|---|---|---|---|
| `SOURCE_REGION` | AWS region to migrate from | `us-east-1` | Yes |
| `TARGET_REGION` | AWS region to migrate to | `eu-west-1` | Yes |
| `AWS_PROFILE` | AWS CLI profile for source region | `default` | Yes |
| `TARGET_PROFILE` | AWS CLI profile for target region | `target` | Yes |
| `DB_ENGINE` | `mysql` or `postgres` | `mysql` | Yes |
| `DB_HOST` | Source database hostname | — | Yes |
| `DB_PORT` | Database port | `3306` | No |
| `DB_NAME` | Database name | — | Yes |
| `DB_USER` | Database superuser | `admin` | Yes |
| `DNS_HOSTED_ZONE_ID` | Route53 hosted zone ID | — | Yes |
| `VALIDATE_ROW_COUNTS` | Check row counts post-restore | `true` | No |
| `MAX_AMI_WAIT_MINUTES` | Timeout waiting for AMI copy | `120` | No |

## Architecture Decisions

- **Why sequential numbered scripts over a single all-in-one script:** Each phase has a distinct failure mode. Composable phase scripts mean you can re-run Phase 3 in isolation after a network error without restarting the entire migration. An all-in-one script that fails at hour 3 and requires a full restart is a production incident.
- **Why Terraform for VPC rebuild over AWS Console:** A VPC manually recreated from memory in the console will miss something — a missing route table association, an incorrect CIDR, a security group rule with the wrong ephemeral port range. Terraform is the only approach that produces a verifiable, diffable, repeatable network configuration.
- **Why AMI copy before stopping source instances:** The source environment stays fully operational during Phases 1–4. There is no downtime until Phase 9 (DNS cutover). This reduces the actual maintenance window from hours to the time it takes Route53 propagation to complete.
- **Why validate row counts before DNS cutover:** The most common database migration failure mode is a successful `mysqldump` / `pg_dump` that silently misses tables due to permission errors or character encoding issues. Row count validation catches this before customers hit the new environment.

## Cost Estimate (Approximate)

| Activity | One-time Cost |
|---|---|
| AMI copies (data transfer) | ~$0.02/GB between regions |
| RDS snapshot copy | ~$0.02/GB |
| EBS snapshot copy | ~$0.02/GB |
| S3 data transfer (PUT requests) | ~$0.005/1000 requests |
| EC2 instances (new region) run during testing | Variable — matches source instance costs |
| **Total migration data transfer (100GB example)** | **~$6–20 one-time** |

*Running costs in the target region are identical to source — this migration does not change instance costs.*

## Rollback

```bash
# Revert DNS to source region (executes instantly)
bash scripts/rollback.sh --dns-only

# Full rollback (DNS + terminate target EC2s + delete restored RDS)
bash scripts/rollback.sh --full
```

The rollback script reads all manifest files from `logs/` to know exactly what to revert. It does not touch source-region resources.

## Author

**Nauman Munir** — Senior DevOps & Cloud Engineer
- 🔗 [LinkedIn](https://www.linkedin.com/in/nauman-munir/)
- 💼 [Upwork](https://www.upwork.com/freelancers/~01bcb291153fc784dd?mp_source=share)
- 🐙 [GitHub](https://github.com/NaumanMunir9)

---
*Available for DevOps and Cloud Engineering engagements. Open to discussing your infrastructure challenges.*
