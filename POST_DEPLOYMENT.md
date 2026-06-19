# Post-Deployment Guide — Clearlink

Everything you need to do **after** the CloudFormation stacks are deployed and before the platform is live. Complete the steps in order — some depend on earlier ones being done first.

---

## Overview

| Step | What | Estimated time |
|---|---|---|
| 1 | VPC Peering with MongoDB Atlas | 20–30 min |
| 2 | Connect CodePipeline to your source repos | 20–30 min |
| 3 | Push Docker images to ECR | Depends on build time |
| 4 | Scale up ECS Fargate tasks | 5–10 min |
| 5 | Point your domains to ALB and CloudFront | 5 min setup, up to 48h DNS propagation |

---

## Step 1 — VPC Peering with MongoDB Atlas

ECS services run in private subnets and cannot reach the public internet directly. To connect to MongoDB Atlas, you need VPC peering so your services can reach Atlas over private IPs.

### 1.1 — Collect your AWS VPC details

Go to **AWS Console → VPC** and note down:

- **AWS Account ID**
- **AWS Region** (e.g. `us-east-2`)
- **VPC ID** — the VPC created by the stack (tagged with your project name and environment)
- **VPC CIDR Block** — e.g. `10.0.0.0/16`

### 1.2 — Initiate peering from MongoDB Atlas

1. Log in to [cloud.mongodb.com](https://cloud.mongodb.com)
2. Go to **Project → Network Access → Peering**
3. Click **Add Peering Connection**
4. Select provider: **AWS**
5. Enter your **AWS Account ID**, **Region**, **VPC ID**, and **VPC CIDR**
6. Click **Initiate Peering**

Atlas will show the connection in **Pending** state. It will give you:
- A **Peering Connection ID** (starts with `pcx-`) — copy it
- The **Atlas VPC CIDR** (e.g. `192.168.248.0/21`) — copy it, you need this for routing

### 1.3 — Accept the peering request in AWS

Go to **AWS Console → VPC → Peering Connections**. You will see the connection in **Pending Acceptance** state. Select it and click **Actions → Accept Request**.

Or via CLI:
```bash
aws ec2 accept-vpc-peering-connection \
  --vpc-peering-connection-id pcx-xxxxxxxxxxxxxxxxx \
  --region YOUR_REGION
```

### 1.4 — Add routes to private subnet route tables

Your ECS tasks are in private subnets. Each private subnet's route table needs a route so traffic to Atlas goes through the peering connection.

Go to **VPC → Route Tables**. For each **private** route table:

1. Select the route table
2. Click **Routes → Edit routes → Add route**
3. Set **Destination** to the Atlas VPC CIDR (from step 1.2)
4. Set **Target** to the peering connection (`pcx-xxxxxxxxxxxxxxxxx`)
5. Save

### 1.5 — Allow MongoDB port in ECS security group

Go to **EC2 → Security Groups**. Find the security group attached to your ECS tasks (named something like `{project}-{env}-app-sg`).

Add an **outbound rule**:
- **Protocol:** TCP
- **Port:** 27017
- **Destination:** Atlas VPC CIDR (e.g. `192.168.248.0/21`)

### 1.6 — Allow your VPC CIDR in Atlas Network Access

Back in MongoDB Atlas:
1. Go to **Network Access → IP Access List**
2. Click **Add IP Address**
3. Enter your **VPC CIDR** (e.g. `10.0.0.0/16`)
4. Add a comment (e.g. `clearlink-preprod-vpc`) and confirm

### 1.7 — Update your MongoDB connection string

Use the **private** Atlas hostname (not the public one). You can find it in Atlas under **Clusters → Connect → Private Endpoint** once peering is active.

Update the MongoDB connection string in AWS Secrets Manager (`{project}/{env}/backend-secrets`) to use the private hostname:

```
mongodb+srv://<user>:<password>@<private-atlas-hostname>/dbname?retryWrites=true&w=majority
```

### 1.8 — Verify connection

Once ECS tasks are running (Step 4), check the service logs in CloudWatch to confirm the MongoDB connection succeeds:

```bash
aws logs tail /ecs/{project}-{env}-user --follow --region YOUR_REGION
```

---

## Step 2 — Connect CodePipeline to Your Source Repositories

The pipelines are created with a placeholder source. You must connect each one to your actual Git repository before they can build and deploy anything.

### 2.1 — Create a CodeConnections connection (one-time)

If you are using GitHub, GitLab, or Bitbucket:

1. Go to **AWS Console → Developer Tools → Settings → Connections**
2. Click **Create connection** and select your provider
3. Follow the OAuth flow to authorise AWS
4. Click **Connect** — status becomes **Available**

Keep the **Connection ARN** handy — you need it for each pipeline.

### 2.2 — Update each pipeline's source stage

There are **7 pipelines** to update:

| Pipeline | What it deploys |
|---|---|
| `{project}-{env}-user-pipeline` | User microservice |
| `{project}-{env}-auth-pipeline` | Auth microservice |
| `{project}-{env}-notification-pipeline` | Notification microservice |
| `{project}-{env}-analytics-pipeline` | Analytics microservice |
| `{project}-{env}-admin-pipeline` | Admin microservice |
| `{project}-{env}-web-frontend-pipeline` | Web frontend app |
| `{project}-{env}-admin-frontend-pipeline` | Admin frontend app |

For each pipeline:

1. Go to **CodePipeline → Pipelines** and open the pipeline
2. Click **Edit**
3. In the **Source** stage, click **Edit action**
4. Change **Action provider** to your provider (e.g. `GitHub (via CodeConnections)`)
5. Select your **Connection**, **Repository**, and **Branch**
6. Click **Done → Save**

### 2.3 — Verify pipeline runs

Push a commit to the connected branch. The pipeline should trigger within ~30 seconds. Watch the run in the CodePipeline console and confirm all stages pass (Source → Build → Deploy).

---

## Step 3 — Push Docker Images to ECR

ECS Fargate tasks will not start until a valid image exists in ECR for each service. Build and push images before scaling up tasks.

### 3.1 — Authenticate Docker with ECR

```bash
aws ecr get-login-password --region YOUR_REGION \
  | docker login --username AWS --password-stdin YOUR_ACCOUNT_ID.dkr.ecr.YOUR_REGION.amazonaws.com
```

### 3.2 — Build and push each service

ECR repository names follow the pattern: `{project}-{env}-{service}`

```bash
ECR_URI="YOUR_ACCOUNT_ID.dkr.ecr.YOUR_REGION.amazonaws.com/{project}-{env}-{service}"

docker build -t $ECR_URI:latest ./path/to/service
docker push $ECR_URI:latest
```

Services to push images for:
- `user`
- `auth`
- `notification`
- `analytics`
- `admin`
- `web-frontend`

> Once CodePipeline is connected (Step 2), it handles image builds and pushes automatically on every Git push. This manual step is only needed for the initial deploy or for testing before pipelines are wired up.

---

## Step 4 — Scale Up ECS Fargate Tasks

Tasks are initially deployed with `DesiredCount = 0` to prevent failures before images exist in ECR. Once images are pushed, scale them up.

### 4.1 — Update config.env

Open `config.env` and set the desired count for your environment:

```bash
# Preprod — 1 task per service is usually sufficient
PREPROD_DESIRED_COUNT="1"
PREPROD_FRONTEND_DESIRED_COUNT="1"

# Prod — 2 tasks for high availability across AZs
PROD_DESIRED_COUNT="2"
PROD_FRONTEND_DESIRED_COUNT="2"
```

### 4.2 — Tune CPU and memory for your workload

Set CPU and memory based on your actual service requirements. Change these values in `config.env` — no template edits needed:

```bash
# Preprod (cost-optimised)
PREPROD_ECS_CPU="512"         # 0.5 vCPU
PREPROD_ECS_MEMORY="1024"     # 1 GB

# Prod (production-grade — increase based on load)
PROD_ECS_CPU="1024"           # 1 vCPU
PROD_ECS_MEMORY="2048"        # 2 GB

# Web frontend (sized separately from backend)
PROD_FRONTEND_ECS_CPU="512"
PROD_FRONTEND_ECS_MEMORY="1024"
```

Valid CPU and memory combinations (AWS Fargate):

| CPU | Allowed memory range |
|---|---|
| 256 (0.25 vCPU) | 512 MB – 2 GB |
| 512 (0.5 vCPU) | 1 GB – 4 GB |
| 1024 (1 vCPU) | 2 GB – 8 GB |
| 2048 (2 vCPU) | 4 GB – 16 GB |
| 4096 (4 vCPU) | 8 GB – 30 GB |

> **Rule of thumb:** Start with `512` CPU / `1024` MB for preprod. Monitor memory usage in CloudWatch after a few days of traffic and increase if tasks are hitting memory limits. For production with real traffic, `1024` CPU / `2048` MB is a safe starting point for most Node.js microservices.

### 4.3 — Redeploy to apply changes

```bash
./scripts/deploy.sh preprod

# For prod
./scripts/deploy.sh prod --execute
```

### 4.4 — Verify tasks are running

```bash
aws ecs describe-services \
  --cluster {project}-{env} \
  --services {project}-{env}-user \
  --region YOUR_REGION \
  --query 'services[0].{Running:runningCount,Desired:desiredCount,Pending:pendingCount}'
```

All services should show `Running` equal to `Desired`. If a task keeps stopping, check the logs:

```bash
aws logs tail /ecs/{project}-{env}-user --follow --region YOUR_REGION
```

---

## Step 5 — Domain Pointing (DNS)

Point your custom domains to the ALB and CloudFront distributions. Fetch the DNS targets from the stack outputs:

```bash
aws cloudformation describe-stacks \
  --stack-name {project}-{env} \
  --region YOUR_REGION \
  --query 'Stacks[0].Outputs[*].{Key:OutputKey,Value:OutputValue}' \
  --output table
```

### 5.1 — DNS records to create

| Subdomain | Points to | Stack output key |
|---|---|---|
| `api.yourdomain.com` | Backend ALB DNS name | `ALBDNSName` |
| `yourdomain.com` / `www` | Frontend ALB DNS name | `FrontendALBDNSName` |
| `admin.yourdomain.com` | Admin CloudFront domain | `AdminFrontendCDNDomain` |
| `media.yourdomain.com` | Media CloudFront domain | `MediaCDNDomain` |

All DNS records should be **CNAME** type (or **ALIAS** in Route 53 for root domains).

> **Root domain note:** Most DNS providers do not allow a CNAME on the bare/root domain (e.g. `yourdomain.com`). Use an **ALIAS** record in Route 53, or enable **CNAME flattening** in Cloudflare to point the root to the ALB.

### 5.2 — If using Route 53

1. Go to **Route 53 → Hosted Zones → your domain**
2. Click **Create record**
3. Set the record name (e.g. `api`), type **CNAME**, and paste the ALB DNS name as the value
4. Repeat for each subdomain

Or via CLI:
```bash
aws route53 change-resource-record-sets \
  --hosted-zone-id YOUR_HOSTED_ZONE_ID \
  --change-batch '{
    "Changes": [{
      "Action": "UPSERT",
      "ResourceRecordSet": {
        "Name": "api.yourdomain.com",
        "Type": "CNAME",
        "TTL": 300,
        "ResourceRecords": [{"Value": "YOUR_ALB_DNS_NAME"}]
      }
    }]
  }'
```

### 5.3 — Verify DNS propagation

```bash
nslookup api.yourdomain.com
dig admin.yourdomain.com
dig media.yourdomain.com
```

DNS changes can take anywhere from a few minutes to 48 hours to propagate fully depending on your TTL settings and DNS provider.

### 5.4 — Verify HTTPS end-to-end

```bash
curl -I https://api.yourdomain.com/health
curl -I https://admin.yourdomain.com
curl -I https://media.yourdomain.com
```

All should return a `200` or a valid redirect. If you see a certificate error, check:

- The **ALB certificate** is in the same region as the ALB (e.g. `us-east-2`) and set in `ACM_CERT_ALB` in `config.env`
- The **CloudFront certificate** is in **us-east-1 (N. Virginia)** regardless of your deploy region, and set in `ACM_CERT_CF` in `config.env`
- The certificate covers the exact subdomain you are using (or is a wildcard `*.yourdomain.com`)
- The certificate status in ACM is **Issued** — not **Pending validation**

---

## Useful Commands Reference

```bash
# Force a new ECS deployment (pulls latest image without config change)
aws ecs update-service \
  --cluster {project}-{env} \
  --service {project}-{env}-user \
  --force-new-deployment \
  --region YOUR_REGION

# Tail logs for any service
aws logs tail /ecs/{project}-{env}-user --follow --region YOUR_REGION

# Get the Secrets Manager secret name
aws secretsmanager list-secrets --region YOUR_REGION \
  --query "SecretList[?contains(Name,'{project}-{env}')].Name"

# Check ALB target health
aws elbv2 describe-target-health \
  --target-group-arn YOUR_TARGET_GROUP_ARN \
  --region YOUR_REGION

# Invalidate CloudFront cache (after a frontend deploy)
aws cloudfront create-invalidation \
  --distribution-id YOUR_DISTRIBUTION_ID \
  --paths "/*"
```

---

## Troubleshooting

### ECS task stops immediately after starting
- Check the stopped reason: **ECS Console → Clusters → Tasks → (stopped task) → Stopped reason**
- Check logs: `aws logs tail /ecs/{project}-{env}-{service} --follow`
- Common causes: image not in ECR, out of memory, bad MongoDB connection string, missing secret key

### ALB returns 502 Bad Gateway
- Task is not running or failing health checks
- Check target health: `aws elbv2 describe-target-health --target-group-arn <arn>`
- Make sure the health check path configured on the target group matches your service's actual health endpoint

### MongoDB connection refused / timeout
- VPC peering not accepted yet — check AWS Console → VPC → Peering Connections
- Route not added to private route tables — check Step 1.4
- Atlas IP access list does not include your VPC CIDR — check Step 1.6
- Connection string uses public hostname instead of private — check Step 1.7

### CodePipeline fails at Build stage
- Open the pipeline → failed run → Build stage → View logs
- Common causes: missing `buildspec.yml` in repo, ECR push permission denied, wrong image name or tag

### HTTPS certificate error
- ALB cert must be in the same region as the ALB
- CloudFront cert must be in `us-east-1` regardless of deploy region
- Certificate must be in **Issued** state in ACM (not Pending validation)
- Certificate must cover the exact domain or use a wildcard
