# Clearlink — AWS Infrastructure (CloudFormation)

Full infrastructure-as-code for the Clearlink platform, deployed entirely via AWS CloudFormation nested stacks. A single config file and two shell commands stand up or tear down the complete environment.

> **Note:** Before running any deploy command, open `config.env` and update all values to match your project — AWS region, domain name, ACM certificate ARNs, Fargate CPU and memory, Redis node type, WAF rate limit, whitelisted IPs, and desired task counts. Every tuneable setting lives in that one file; no CloudFormation template needs to be edited directly.

---

## Architecture Overview

```
                          ┌─────────────────────────────────────────────────┐
                          │                    Internet                      │
                          └──────────┬──────────────────────┬───────────────┘
                                     │                      │
                           ┌─────────▼──────────┐  ┌───────▼───────────────┐
                           │  CloudFront (Web)   │  │  CloudFront (Admin)   │
                           │  CloudFront (Media) │  │   + WAF (us-east-1)   │
                           └─────────┬──────────┘  └───────┬───────────────┘
                                     │                      │
                           ┌─────────▼──────────────────────▼───────────────┐
                           │              S3 Static Buckets                  │
                           │     web-frontend  |  admin-frontend  |  media   │
                           └─────────────────────────────────────────────────┘

                           ┌─────────────────────────────────────────────────┐
                           │        WAF Web ACL (Regional — ALBs)            │
                           │  IP whitelist/blacklist · Rate limit · OWASP    │
                           └─────────────────┬───────────────────────────────┘
                                             │
                           ┌─────────────────▼───────────────────────────────┐
                           │         Application Load Balancer (ALB)         │
                           │              HTTPS/HTTP · Path routing           │
                           └──┬──────┬──────┬──────┬──────┬──────────────────┘
                              │      │      │      │      │
              ┌───────────────▼──────▼──────▼──────▼──────▼────────────────┐
              │                    Private VPC Subnets                      │
              │  ┌──────────┐ ┌──────────┐ ┌────────────┐ ┌─────────────┐ │
              │  │   User   │ │   Auth   │ │Notification│ │  Analytics  │ │
              │  │ Service  │ │ Service  │ │  Service   │ │   Service   │ │
              │  │  :3001   │ │  :3002   │ │   :3003    │ │    :3004    │ │
              │  └──────────┘ └──────────┘ └────────────┘ └─────────────┘ │
              │                    ┌──────────┐                             │
              │                    │  Admin   │                             │
              │                    │ Service  │                             │
              │                    │  :3005   │                             │
              │                    └──────────┘                             │
              │              ECS Fargate Cluster                            │
              └────────────────────────┬───────────────────────────────────┘
                                       │
              ┌────────────────────────▼───────────────────────────────────┐
              │               ElastiCache Redis Cluster                    │
              └────────────────────────────────────────────────────────────┘

              ┌─────────────────────────────────────────────────────────────┐
              │                   CI/CD (CodePipeline)                      │
              │                                                             │
              │  Backend:  Source → CodeBuild (Docker build + ECR push)    │
              │            → ECS rolling deploy (5 services)               │
              │                                                             │
              │  Frontend: Source → CodeBuild (npm install + build)        │
              │            → S3 sync + CloudFront invalidation (2 apps)    │
              └─────────────────────────────────────────────────────────────┘

              ┌─────────────────────────────────────────────────────────────┐
              │                   Logging (S3 buckets)                      │
              │                                                             │
              │  VPC Flow Logs  → {project}-{env}-vpc-flow-logs-{acct}     │
              │  ALB Access Logs → {project}-{env}-alb-logs-{acct}         │
              └─────────────────────────────────────────────────────────────┘
```

---

## Tech Stack

| Layer | Service | Detail |
|---|---|---|
| Compute | AWS ECS Fargate | 5 backend microservices + 1 web frontend, no EC2 to manage |
| Container Registry | AWS ECR | One repo per service (`{project}-{env}-{service}`) |
| Load Balancing | AWS ALB | Path-based routing to each microservice |
| WAF (Regional) | AWS WAFv2 | Attached to both ALBs — IP lists, OWASP CRS, rate limiting, geo block |
| WAF (CloudFront) | AWS WAFv2 | Separate WebACL deployed to us-east-1, attached to CloudFront distributions |
| Cache | AWS ElastiCache Redis | Multi-node cluster in private subnets |
| Frontend Hosting | AWS S3 + CloudFront | Static Next.js build served via CDN |
| Media CDN | AWS S3 + CloudFront | User-uploaded media behind CloudFront |
| Secrets | AWS Secrets Manager | Backend secrets at `{project}/{env}/backend-secrets` |
| CI/CD | AWS CodePipeline + CodeBuild | Fully automated build and deploy pipelines |
| Networking | AWS VPC | Public/private subnets across 2 AZs, NAT Gateway |
| Logging | AWS S3 | VPC flow logs + ALB access logs in dedicated buckets |
| Bastion | AWS EC2 | Jump host — SSH or SSM Session Manager (optional) |
| IaC | AWS CloudFormation | Nested stacks, everything parameterised |

---

## Project Structure

```
cloudformation/
├── config.env                              # Single config file — edit this only
├── scripts/
│   ├── bootstrap.sh                        # Run once: creates S3 template bucket
│   └── deploy.sh                           # All deploy and delete operations
└── templates/
    ├── master.yaml                         # Root nested stack (infra)
    ├── logging/
    │   └── logging.yaml                    # VPC flow logs bucket + ALB access logs bucket
    ├── secrets-manager/backend.yaml        # Secrets Manager secret
    ├── ecr/ecr.yaml                        # ECR repositories (5 services)
    ├── vpc/
    │   ├── vpc.yaml                        # VPC, subnets, NAT Gateway, IGW
    │   ├── routing.yaml                    # Route tables
    │   └── flow-logs.yaml                  # VPC Flow Logs → S3
    ├── ecs-alb-backend/
    │   ├── ecs-alb-backend.yaml            # Backend ALB sub-master
    │   ├── alb.yaml                        # Application Load Balancer (with access logs)
    │   └── security-groups.yaml            # ALB and app security groups
    ├── ecs-alb-frontend/
    │   ├── ecs-alb-frontend.yaml           # Frontend ALB sub-master
    │   ├── alb.yaml                        # Frontend Application Load Balancer (with access logs)
    │   └── security-groups.yaml            # Frontend ALB and app security groups
    ├── ecs/
    │   ├── ecs.yaml                        # ECS sub-master
    │   ├── cluster.yaml                    # Fargate cluster, task/exec IAM roles
    │   └── services/
    │       ├── user.yaml
    │       ├── auth.yaml
    │       ├── notification.yaml
    │       ├── analytics.yaml
    │       ├── admin.yaml
    │       └── web-frontend.yaml
    ├── elasticache/
    │   ├── elasticache.yaml                # Redis sub-master
    │   ├── redis.yaml                      # ElastiCache replication group
    │   └── security-group.yaml
    ├── media/
    │   ├── media.yaml                      # Media sub-master
    │   ├── s3.yaml                         # Media S3 bucket
    │   └── cloudfront.yaml                 # Media CloudFront distribution + WAF
    ├── admin-frontend/
    │   ├── admin-frontend.yaml             # Admin frontend sub-master
    │   ├── s3.yaml                         # Admin frontend S3 bucket
    │   └── cloudfront.yaml                 # Admin CloudFront distribution + WAF
    ├── waf/
    │   ├── waf.yaml                        # Regional WAF (attached to both ALBs)
    │   └── waf-cloudfront.yaml             # CloudFront WAF (deployed to us-east-1)
    ├── bastion/
    │   ├── bastion.yaml                    # Bastion sub-master
    │   ├── ec2.yaml                        # Bastion EC2 instance
    │   ├── security-group.yaml
    │   └── ssm-role.yaml                   # SSM Session Manager IAM role
    ├── ecs-codepipeline-backend/
    │   ├── ecs-codepipeline-backend.yaml   # Backend pipelines sub-master
    │   ├── shared.yaml                     # Shared artifact bucket + IAM roles
    │   └── pipeline.yaml                   # Reusable pipeline template (x5)
    └── ecs-codepipeline-frontend/
        ├── ecs-codepipeline-frontend.yaml  # Frontend pipelines sub-master
        ├── shared.yaml                     # Shared artifact bucket + IAM roles
        └── pipeline.yaml                   # Reusable pipeline template (x2)
```

---

## CloudFormation Stack Layout

| Stack | Name | Contents |
|---|---|---|
| CloudFront WAF | `{project}-{env}-waf-cf` | WAF WebACL (us-east-1) for CloudFront — deployed first |
| Infra | `{project}-{env}` | VPC, ECS, ALB, Redis, WAF, S3, CloudFront, ECR, Secrets, Logging, Bastion |
| Backend Pipelines | `{project}-{env}-backend-pipelines` | CodePipeline + CodeBuild for 5 backend services |
| Frontend Pipelines | `{project}-{env}-frontend-pipelines` | CodePipeline + CodeBuild for web + admin frontends |

> **Deploy order matters:** The CloudFront WAF stack (us-east-1) is always deployed first so its WebACL ARN can be passed into the CloudFront distributions. `deploy.sh` handles this automatically.

---

## Deployment Approaches

There are three ways to run these templates. All three use the same `config.env` and `templates/` — only the execution environment differs.

---

### Option 1 — Local Machine (Developer / One-off deploys)

Run directly from your laptop or workstation. Best for development, initial setup, and ad-hoc changes.

**Requirements:**
- AWS CLI installed and configured (`aws configure` or `AWS_PROFILE` set)
- IAM user/role with sufficient permissions (CloudFormation, ECS, EC2, S3, IAM, WAF, etc.)
- `bash` shell

**Steps:**

```bash
# 1. Bootstrap (run once per account/region)
./scripts/bootstrap.sh

# 2. Deploy preprod (fully automated)
./scripts/deploy.sh preprod

# 3. Deploy prod (change set review before apply)
./scripts/deploy.sh prod          # creates change set — review in AWS Console
./scripts/deploy.sh prod --execute  # applies the change set

# 4. Tear down
./scripts/deploy.sh preprod --delete
./scripts/deploy.sh prod --delete
```

> **Note:** All tunable values (WAF rate limits, Fargate CPU/memory, Redis node type, desired task count, etc.) are set in `config.env`. Change them there before running deploy. No template edits needed.

---

### Option 2 — EC2 Instance (Centralised ops / Bastion-style runner)

Run from an EC2 instance inside (or with access to) your AWS account. Useful when your local machine lacks AWS access or you want a persistent, auditable runner.

**Recommended setup:**

1. Launch an EC2 instance (Amazon Linux 2023, `t3.small` is sufficient) with an IAM instance profile that has CloudFormation/ECS/S3/WAF permissions.
2. SSH in or use SSM Session Manager:
   ```bash
   aws ssm start-session --target i-xxxxxxxxxxxxxxxxx
   ```
3. Install the AWS CLI (pre-installed on Amazon Linux 2023) and clone your repo:
   ```bash
   sudo yum install -y git
   git clone <your-repo-url>
   cd cloudformation
   ```
4. Run deploy commands exactly as you would locally:
   ```bash
   ./scripts/bootstrap.sh
   ./scripts/deploy.sh preprod
   ```

**Advantages over local:**
- No need to distribute AWS credentials to developers
- All deploy activity is auditable via CloudTrail from a known instance
- The instance stays running between deploys so you don't need to re-authenticate

> **Note:** The EC2 instance's IAM instance profile is used automatically — no `aws configure` needed. Adjust `config.env` values before each deploy to control sizing and WAF policies.

---

### Option 3 — AWS CodePipeline (Fully automated CI/CD for infra)

Trigger infrastructure deploys automatically on every push to your infra repo. Best for teams that want GitOps-style infrastructure management.

**High-level setup:**

1. Store this repository in CodeCommit, GitHub, or GitLab.
2. Create a CodePipeline with:
   - **Source stage:** your infra repo (main or release branch)
   - **Build/deploy stage:** CodeBuild project that runs `./scripts/deploy.sh prod --execute`
3. The CodeBuild environment needs:
   - Runtime: `aws/codebuild/standard:7.0` (includes bash + AWS CLI)
   - IAM role with the same permissions as Option 1/2
   - Environment variables or SSM parameters for any secrets not in `config.env`

**Example `buildspec.yml`:**

```yaml
version: 0.2

phases:
  install:
    commands:
      - echo "No extra installs needed"
  pre_build:
    commands:
      - ./scripts/bootstrap.sh
  build:
    commands:
      - ./scripts/deploy.sh prod --execute
```

4. For prod safety, add a **Manual Approval** stage between the change set creation and execution:
   ```bash
   # Stage 1 (CodeBuild): ./scripts/deploy.sh prod
   # Stage 2: Manual approval (review change set in AWS Console)
   # Stage 3 (CodeBuild): ./scripts/deploy.sh prod --execute
   ```

**Advantages:**
- Every infra change goes through source control and is peer-reviewed
- Full audit trail in CodePipeline history
- No manual steps for preprod — push to branch and it deploys automatically

> **Note:** Environment-specific tuning (CPU, memory, WAF rules) is controlled entirely through `config.env` committed to your repo. Update that file and push — the pipeline picks it up automatically.

---

## Customising for Your Use Case

All environment-specific values live in `config.env`. **You do not need to edit any CloudFormation template** to tune the deployment. Common customisations:

### Fargate Task Sizing

Scale CPU and memory independently per environment:

```bash
# Preprod (cost-optimised)
PREPROD_ECS_CPU="512"           # 0.5 vCPU
PREPROD_ECS_MEMORY="1024"       # 1 GB RAM
PREPROD_DESIRED_COUNT="1"       # tasks per service

# Prod (production-grade)
PROD_ECS_CPU="1024"             # 1 vCPU
PROD_ECS_MEMORY="2048"          # 2 GB RAM
PROD_DESIRED_COUNT="2"          # tasks per service (2 for HA across AZs)

# Web frontend sizing (separate from backend)
PROD_FRONTEND_ECS_CPU="512"
PROD_FRONTEND_ECS_MEMORY="1024"
PROD_FRONTEND_DESIRED_COUNT="2"
```

Valid CPU/memory combinations follow [AWS Fargate task size limits](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/task-cpu-memory-error.html) — e.g. 512 CPU can only pair with 1024–2048 MB memory.

### WAF Policy

```bash
WAF_RATE_LIMIT="2000"               # max requests per 5 min per IP — lower for stricter throttling
WAF_WHITELIST_IPS="1.2.3.4/32,5.6.7.8/32"  # your office / VPN IPs — always allowed
WAF_BLACKLIST_IPS="9.10.11.12/32"           # permanently blocked IPs
WAF_BLOCKED_COUNTRIES="KP,IR,CU"           # ISO codes to geo-block; "NONE" to disable
WAF_LOGS_RETENTION_DAYS="30"               # how long WAF logs are kept in CloudWatch
```

The same WAF config is applied to both the regional WAF (ALBs) and the CloudFront WAF (CDN distributions) so behaviour is consistent across all entry points.

### Redis Sizing

```bash
PREPROD_REDIS_NODE_TYPE="cache.t3.micro"   # cheapest, fine for dev
PREPROD_REDIS_NUM_NODES="1"

PROD_REDIS_NODE_TYPE="cache.r6g.large"     # memory-optimised for production
PROD_REDIS_NUM_NODES="2"                   # primary + replica for HA
```

### Bastion Host

```bash
BASTION_ENABLED="true"          # "false" to skip entirely (saves cost in preprod)
BASTION_INSTANCE_TYPE="t3.micro"
BASTION_AMI=""                  # leave empty for latest Amazon Linux 2023
```

### Logging Retention

ALB access logs and VPC flow logs land in dedicated S3 buckets with a 90-day lifecycle expiry. To change retention, edit the `ExpirationInDays` value in `templates/logging/logging.yaml`.

---

## Prerequisites

- AWS CLI configured with sufficient IAM permissions
- `aws` and `bash` available in your shell

---

## Step 1 — Configure

Edit `config.env` at the project root. This is the **only file you need to touch**.

```bash
PROJECT_NAME="clearlink"
AWS_REGION="us-east-2"
DOMAIN_NAME="clearlink.com"
ACM_CERT_CF="none"            # CloudFront cert — MUST be in us-east-1 (N. Virginia)
ACM_CERT_ALB="none"           # ALB cert — must be in same region as ALB (AWS_REGION)

# Fargate sizing — change based on your workload
PROD_ECS_CPU="512"
PROD_ECS_MEMORY="1024"
PROD_DESIRED_COUNT="0"        # Set to 1+ after pushing ECR images

# Redis
PROD_REDIS_NODE_TYPE="cache.t3.micro"
PROD_REDIS_NUM_NODES="2"

# WAF — tune to your security requirements
WAF_RATE_LIMIT="2000"
WAF_WHITELIST_IPS="127.0.0.1/32"
WAF_BLOCKED_COUNTRIES="NONE"
```

---

## Step 2 — Bootstrap (run once)

Creates the S3 bucket used to store packaged CloudFormation templates.

```bash
./scripts/bootstrap.sh
```

This only needs to be run once per AWS account + region.

---

## Step 3 — Deploy

### Preprod — single command

```bash
./scripts/deploy.sh preprod
```

Deploys infra + backend pipelines + frontend pipelines in one shot.

### Prod — two commands (change set review)

```bash
# Step 1: package templates and create a change set for review
./scripts/deploy.sh prod

# Review changes in AWS Console:
# CloudFormation → clearlink-prod → Change Sets

# Step 2: apply the change set and deploy all pipeline stacks
./scripts/deploy.sh prod --execute
```

The two-step prod flow gives you a chance to review what will change before it applies.

---

## Step 4 — Post-Deploy: Push ECR Images

ECS services start with `DesiredCount=0`. Once your Docker images are pushed to ECR, update `PROD_DESIRED_COUNT` (or `PREPROD_DESIRED_COUNT`) in `config.env` to `1` or higher and redeploy.

ECR repository names follow the pattern:
```
{project}-{env}-user
{project}-{env}-auth
{project}-{env}-notification
{project}-{env}-analytics
{project}-{env}-admin
{project}-{env}-web-frontend
```

Push example:
```bash
ACCOUNT=570282481953
REGION=us-east-2
aws ecr get-login-password --region $REGION | docker login --username AWS --password-stdin $ACCOUNT.dkr.ecr.$REGION.amazonaws.com

docker build -t $ACCOUNT.dkr.ecr.$REGION.amazonaws.com/clearlink-prod-user:latest .
docker push $ACCOUNT.dkr.ecr.$REGION.amazonaws.com/clearlink-prod-user:latest
```

---

## Step 5 — Connect CodePipeline to Your Git Repo

Pipelines are created with a placeholder CodeCommit source. To connect to GitLab, GitHub, or Bitbucket:

1. Go to **AWS Console → CodePipeline**
2. Select a pipeline (e.g. `clearlink-prod-user-pipeline`)
3. Click **Edit → Source stage → Edit action**
4. Change provider to **GitHub (via CodeConnections)** or **GitLab**
5. Authenticate and select your repo + branch
6. Repeat for all 7 pipelines (5 backend + 2 frontend)

---

## Destroy

```bash
# Preprod
./scripts/deploy.sh preprod --delete

# Prod
./scripts/deploy.sh prod --delete
```

The delete script:
1. Empties all S3 buckets (ECR, logging, artifact, frontend, media)
2. Deletes frontend pipelines stack → waits
3. Deletes backend pipelines stack → waits
4. Deletes infra stack → waits
5. Deletes CloudFront WAF stack (us-east-1) → waits
6. Force-removes logging buckets (retained by CloudFormation to survive concurrent log writes)

---

## CI/CD Pipeline Flow

### Backend (5 services)

```
Git push
  └─► CodePipeline triggered
        ├─ Stage 1: Source    — pulls source from repo
        └─ Stage 2: Build     — CodeBuild:
                                  docker build \
                                    --build-arg NODE_ENV=$NODE_ENV \
                                    --build-arg AWS_SECRETS=$SECRETS_NAME \
                                    --build-arg AWS_DEFAULT_REGION=$AWS_DEFAULT_REGION
                                  docker push → ECR
                                  generates imagedefinitions.json
        └─ Stage 3: Deploy    — ECS rolling update (new task definition → service update)
```

### Frontend (web + admin)

```
Git push
  └─► CodePipeline triggered
        ├─ Stage 1: Source    — pulls source from repo
        └─ Stage 2: Build     — CodeBuild:
                                  npm install
                                  npm run build     → .next/
                                  aws s3 sync .next → S3 bucket
                                  CloudFront invalidation (/* )
```

---

## IAM Permissions Summary

All IAM roles follow least-privilege:

| Role | Scope |
|---|---|
| CodePipeline role (backend) | Artifact bucket, CodeBuild trigger, ECS deploy, ECR read, PassRole scoped to project |
| CodeBuild role (backend) | Artifact bucket, ECR push/pull (scoped to project repos), SSM/Secrets (scoped to project path), CloudWatch Logs |
| CodePipeline role (frontend) | Artifact bucket, CodeBuild trigger, PassRole scoped to project |
| CodeBuild role (frontend) | Artifact bucket, S3 sync to frontend buckets, CloudFront invalidation (2 specific distributions), SSM/Secrets |
| ECS Task role | Media S3 bucket, ECR pull, Secrets Manager (project-scoped) |
| ECS Execution role | ECR pull, Secrets Manager (project-scoped), CloudWatch Logs |

Source provider permissions (`codestar-connections:*`, `codeconnections:*`, `codecommit:*`) are left on `*` as required by AWS — these cannot be resource-scoped.

---

## WAF Rules

Two separate WAF WebACLs are deployed — both share the same rule configuration:

| WebACL | Scope | Attached to |
|---|---|---|
| `{project}-{env}-waf` | REGIONAL | Backend ALB + Frontend ALB |
| `{project}-{env}-cf-waf` | CLOUDFRONT (us-east-1) | Media CloudFront + Admin CloudFront |

Rules evaluated in priority order:

| Priority | Rule | Action |
|---|---|---|
| 0 | IP Whitelist | Allow |
| 1 | AWS Managed IP Reputation List | Block |
| 2 | AWS Managed Anonymous IP List (VPN/Tor) | Count |
| 3 | AWS Managed Known Bad Inputs | Block |
| 4 | AWS Managed Core Rule Set (OWASP) | Block |
| 5 | Rate Limit (`WAF_RATE_LIMIT` req / 5 min per IP) | Block |
| 6 | Geo Block (set `WAF_BLOCKED_COUNTRIES` in config.env) | Block |
| 7 | IP Blacklist | Block |

> Tune `WAF_RATE_LIMIT`, `WAF_WHITELIST_IPS`, `WAF_BLACKLIST_IPS`, and `WAF_BLOCKED_COUNTRIES` in `config.env` to match your traffic patterns and security requirements. No template edits needed.

---

## Key Outputs (after deploy)

Retrieve from the AWS Console under **CloudFormation → {stack} → Outputs**, or via CLI:

```bash
aws cloudformation describe-stacks \
  --stack-name clearlink-prod \
  --query 'Stacks[0].Outputs' \
  --output table \
  --region us-east-2
```

| Output Key | Description |
|---|---|
| `ALBDNSName` | Point your backend domain CNAME here |
| `FrontendALBDNSName` | Point your web frontend domain CNAME here |
| `AdminFrontendCDNDomain` | Admin app CloudFront URL |
| `MediaCDNDomain` | Media CDN base URL |
| `RedisEndpoint` | Redis connection string for backend services |
| `BastionPublicIp` | SSH / SSM jump host IP (only when `BASTION_ENABLED=true`) |
| `AdminFrontendDistributionId` | Invalidate this after each admin frontend deploy |
| `MediaDistributionId` | CloudFront distribution ID for the media CDN |
