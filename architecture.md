# Architecture Diagrams — AWS Cross-Region Migration

---

## 1. Migration Phase Timeline

```mermaid
gantt
    title AWS Cross-Region Migration — Phase Timeline
    dateFormat HH:mm
    axisFormat %H:%M

    section Pre-Migration (T-24h)
    Lower DNS TTL to 60s        :done, ttl, 00:00, 1h

    section Phase 1–4 (Source running — no downtime)
    AMI Copy (async)            :active, ami, 01:00, 90m
    RDS Snapshot + Copy         :rds, 01:00, 60m
    EBS Snapshot Copy           :ebs, 01:30, 45m
    S3 Sync                     :s3, 01:30, 60m

    section Phase 5–7 (Build target — source still running)
    Terraform VPC + Networking  :tf, 02:30, 30m
    Launch EC2 Instances        :ec2, 03:00, 20m
    Restore RDS from Snapshot   :rdsrestore, 03:00, 40m
    Validate target environment :validate, 03:40, 20m

    section Phase 8 — Maintenance Window
    Stop source writes          :stop, 04:00, 5m
    Final S3 sync (delta)       :s3delta, 04:05, 10m
    DNS Cutover                 :dns, 04:15, 5m
    Confirm target live         :confirm, 04:20, 10m
```

---

## 2. VPC Architecture — Source vs Target

```mermaid
flowchart TB
    subgraph SourceVPC["📍 Source VPC (copied configuration)"]
        direction LR
        SIGW["🌐 Internet Gateway"]
        SNGW["🔀 NAT Gateway"]

        subgraph SPublic["Public Subnets"]
            SPub1["snet-pub-az1\n10.0.1.0/24"]
            SPub2["snet-pub-az2\n10.0.2.0/24"]
        end

        subgraph SPrivate["Private Subnets"]
            SPriv1["snet-priv-az1\n10.0.10.0/24"]
            SPriv2["snet-priv-az2\n10.0.11.0/24"]
        end

        SALB["⚖️ ALB\n(public)"]
        SEC2["💻 EC2 instances\n(private subnets)"]
        SRDS["🗄️ RDS\n(private subnets)"]

        SIGW --> SPublic
        SPublic --> SNGW
        SNGW --> SPrivate
        SPublic --> SALB
        SALB --> SEC2
        SEC2 --> SRDS
    end

    subgraph TargetVPC["🎯 Target VPC (Terraform rebuilt)"]
        direction LR
        TIGW["🌐 Internet Gateway"]
        TNGW["🔀 NAT Gateway"]

        subgraph TPublic["Public Subnets"]
            TPub1["snet-pub-az1\n10.0.1.0/24"]
            TPub2["snet-pub-az2\n10.0.2.0/24"]
        end

        subgraph TPrivate["Private Subnets"]
            TPriv1["snet-priv-az1\n10.0.10.0/24"]
            TPriv2["snet-priv-az2\n10.0.11.0/24"]
        end

        TALB["⚖️ ALB\n(public)"]
        TEC2["💻 EC2 instances\n(launched from AMI copies)"]
        TRDS["🗄️ RDS\n(restored from snapshot)"]

        TIGW --> TPublic
        TPublic --> TNGW
        TNGW --> TPrivate
        TPublic --> TALB
        TALB --> TEC2
        TEC2 --> TRDS
    end

    SourceVPC -->|"Terraform audit → export\nconfig/vpc-audit.json"| TargetVPC

    style SourceVPC fill:#fff3e0,stroke:#E65100
    style TargetVPC fill:#e8f5e9,stroke:#2E7D32
```

---

## 3. Database Recovery + Migration Flow

```mermaid
sequenceDiagram
    actor Eng as Engineer
    participant Diag as diagnose-db.sh
    participant Repair as repair-mysql.sh / repair-postgres.sh
    participant Source as Source RDS
    participant Snapshot as RDS Snapshot
    participant Target as Target RDS (new region)
    participant Validate as 08-validate.sh

    Eng->>Diag: Run database diagnostics
    Diag->>Source: SHOW ENGINE INNODB STATUS (MySQL) / pg_stat_activity (PG)
    Source-->>Diag: Error state + corrupted tables list
    Diag-->>Eng: Report: tables affected, engine errors

    alt Database corrupted
        Eng->>Repair: Run repair script
        Repair->>Source: mysqlcheck --repair / REINDEX (PG)
        Source-->>Repair: Repair results
        Repair->>Source: mysqldump / pg_dump (clean export)
        Source-->>Repair: dump file → /tmp/db-recovered.sql
        Repair-->>Eng: ✅ Recovery complete — row counts verified
    else Database healthy (corruption was storage-level)
        Eng->>Source: Proceed directly to snapshot
    end

    Eng->>Snapshot: 02-copy-rds-snapshots.sh
    Snapshot->>Source: CREATE DB SNAPSHOT (final)
    Source-->>Snapshot: snapshot-id
    Snapshot->>Target: COPY DB SNAPSHOT (cross-region)
    Target-->>Snapshot: copied snapshot available

    Eng->>Target: 06-restore-database.sh
    Target->>Target: RESTORE DB INSTANCE FROM SNAPSHOT
    Target->>Target: Apply parameter group
    Target->>Validate: Verify row counts match source export
    Validate-->>Eng: ✅ Database validated — OK to cutover
```

---

## 4. DNS Cutover Strategy

```mermaid
flowchart LR
    subgraph PreCutover["⏱️ T-24h: Pre-Cutover"]
        R53_Old["🌍 Route53\napp.example.com\nTTL: 300s → 60s\nValue: src-alb.us-east-1.elb.amazonaws.com"]
    end

    subgraph Cutover["⚡ T=0: DNS Cutover (atomic change batch)"]
        R53_New["🌍 Route53\napp.example.com\nTTL: 60s\nValue: tgt-alb.eu-west-1.elb.amazonaws.com"]
    end

    subgraph Validation["✅ Post-Cutover Validation"]
        HealthCheck["Health check\ncurl -f https://app.example.com/health"]
        Rollback["🔄 rollback.sh --dns-only\n(if health check fails)"]
    end

    PreCutover -->|"07-dns-cutover.sh\n(reads logs/dns-rollback.json first)"| Cutover
    Cutover --> Validation
    Validation -->|"✅ Pass"| Done["☑️ Migration complete"]
    Validation -->|"❌ Fail within 10 min"| Rollback
    Rollback --> PreCutover
```

---

## 5. Security Group + IAM Audit Flow

```mermaid
flowchart TB
    subgraph SourceAudit["🔍 Source Region Audit"]
        SG_List["aws ec2 describe-security-groups\n→ config/sg-audit.json"]
        IAM_List["aws iam list-roles\n→ config/iam-audit.json"]
        EC2_Tags["aws ec2 describe-instances\n→ config/instance-mapping.json"]
    end

    subgraph TFModules["🏗️ Terraform — Target Region"]
        SG_Module["module: security-groups\n(recreates SG rules from sg-audit.json)"]
        VPC_Module["module: vpc\n(CIDR, subnets, route tables, IGW, NAT)"]
    end

    subgraph IAMVerify["👤 IAM Verification"]
        IAM_Verify["scripts/08-validate.sh\nVerifies each role ARN exists\nin target account"]
        IAM_Note["⚠️ IAM is global — roles exist\nacross all regions.\nOnly verify attachment to new EC2s."]
    end

    SourceAudit -->|"Reference configs"| TFModules
    SourceAudit --> IAMVerify
    TFModules -->|"terraform apply"| TargetSG["🔒 Security Groups\n(target region)"]
    IAMVerify --> IAM_Note
```
