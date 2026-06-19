#!/usr/bin/env bash
# Usage:
#   ./scripts/deploy.sh preprod            → deploy preprod (infra + pipelines)
#   ./scripts/deploy.sh preprod --delete   → delete all preprod stacks
#   ./scripts/deploy.sh prod               → create prod change set (review first)
#   ./scripts/deploy.sh prod --execute     → apply change set + deploy prod pipelines
#   ./scripts/deploy.sh prod --delete      → delete all prod stacks
set -euo pipefail

ENV="${1:?Usage: deploy.sh <preprod|prod> [--execute|--delete]}"
ACTION="${2:-}"

# Validate environment
if [[ "${ENV}" != "preprod" && "${ENV}" != "prod" ]]; then
  echo "ERROR: env must be 'preprod' or 'prod', got '${ENV}'"
  exit 1
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "${ROOT}/config.env"

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
BUCKET="${PROJECT_NAME}-cfn-templates-${ACCOUNT_ID}-${AWS_REGION}"
STACK="${PROJECT_NAME}-${ENV}"
PIPELINE_STACK="${PROJECT_NAME}-${ENV}-backend-pipelines"
FRONTEND_PIPELINE_STACK="${PROJECT_NAME}-${ENV}-frontend-pipelines"
VERSION="local"

# Load env-specific variables from config.env via indirect expansion
# e.g. ENV=preprod → reads PREPROD_VPC_CIDR, PREPROD_ECS_CPU, etc.
ENV_UPPER="${ENV^^}"
_var() { local name="${ENV_UPPER}_${1}"; echo "${!name}"; }

VPC_CIDR=$(_var VPC_CIDR)
ECS_CPU=$(_var ECS_CPU)
ECS_MEMORY=$(_var ECS_MEMORY)
DESIRED_COUNT=$(_var DESIRED_COUNT)
FRONTEND_ECS_CPU=$(_var FRONTEND_ECS_CPU)
FRONTEND_ECS_MEMORY=$(_var FRONTEND_ECS_MEMORY)
FRONTEND_DESIRED_COUNT=$(_var FRONTEND_DESIRED_COUNT)
REDIS_NODE_TYPE=$(_var REDIS_NODE_TYPE)
REDIS_NUM_NODES=$(_var REDIS_NUM_NODES)

echo "Project  : ${PROJECT_NAME}"
echo "Env      : ${ENV}"
echo "Region   : ${AWS_REGION}"
echo "Version  : ${VERSION}"
echo ""

# ── Execute prod change set + deploy pipelines ────────────────────────────────
if [[ "${ACTION}" == "--execute" ]]; then
  CHANGE_SET=$(aws cloudformation list-change-sets \
    --stack-name "${STACK}" \
    --query "Summaries[?Status=='CREATE_COMPLETE'] | sort_by(@, &CreationTime) | [-1].ChangeSetId" \
    --output text --region "${AWS_REGION}")

  if [[ -z "${CHANGE_SET}" || "${CHANGE_SET}" == "None" ]]; then
    echo "ERROR: No change set found for ${STACK}. Run deploy.sh prod first."
    exit 1
  fi

  echo "Applying: ${CHANGE_SET}"
  aws cloudformation execute-change-set \
    --change-set-name "${CHANGE_SET}" --region "${AWS_REGION}"

  STACK_STATUS=$(aws cloudformation describe-stacks \
    --stack-name "${STACK}" --region "${AWS_REGION}" \
    --query 'Stacks[0].StackStatus' --output text)

  if [[ "${STACK_STATUS}" == "REVIEW_IN_PROGRESS" || "${STACK_STATUS}" == "CREATE_IN_PROGRESS" ]]; then
    aws cloudformation wait stack-create-complete \
      --stack-name "${STACK}" --region "${AWS_REGION}"
  else
    aws cloudformation wait stack-update-complete \
      --stack-name "${STACK}" --region "${AWS_REGION}"
  fi
  echo "✓ Prod infra deployed"

  # ── Deploy pipelines after infra ────────────────────────────────────────────
  echo ""
  echo "==> Fetching ECSClusterName from ${STACK}..."
  ECS_CLUSTER=$(aws cloudformation describe-stacks \
    --stack-name "${STACK}" \
    --query "Stacks[0].Outputs[?OutputKey=='ECSClusterName'].OutputValue" \
    --output text --region "${AWS_REGION}")

  echo "  ECS Cluster: ${ECS_CLUSTER}"
  echo ""
  echo "==> Packaging pipelines → s3://${BUCKET}/${VERSION}/"
  aws cloudformation package \
    --template-file "${ROOT}/templates/ecs-codepipeline-backend/ecs-codepipeline-backend.yaml" \
    --s3-bucket "${BUCKET}" \
    --s3-prefix "${VERSION}" \
    --output-template-file "${ROOT}/packaged-pipelines.yaml" \
    --region "${AWS_REGION}"

  echo "==> Deploying prod pipelines..."
  aws cloudformation deploy \
    --template-file "${ROOT}/packaged-pipelines.yaml" \
    --stack-name "${PIPELINE_STACK}" \
    --parameter-overrides \
      "Environment=${ENV}" \
      "ProjectName=${PROJECT_NAME}" \
      "ECSClusterName=${ECS_CLUSTER}" \
    --capabilities CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND \
    --no-fail-on-empty-changeset \
    --tags Environment="${ENV}" Project="${PROJECT_NAME}" ManagedBy=CloudFormation \
    --region "${AWS_REGION}"
  echo "✓ Prod pipelines deployed"

  rm -f "${ROOT}/packaged-pipelines.yaml"

  echo ""
  echo "==> Fetching frontend stack outputs from ${STACK}..."
  ADMIN_BUCKET=$(aws cloudformation describe-stacks \
    --stack-name "${STACK}" \
    --query "Stacks[0].Outputs[?OutputKey=='AdminFrontendBucketName'].OutputValue" \
    --output text --region "${AWS_REGION}")
  ADMIN_DIST=$(aws cloudformation describe-stacks \
    --stack-name "${STACK}" \
    --query "Stacks[0].Outputs[?OutputKey=='AdminFrontendDistributionId'].OutputValue" \
    --output text --region "${AWS_REGION}")

  echo "==> Packaging frontend pipelines → s3://${BUCKET}/${VERSION}/"
  aws cloudformation package \
    --template-file "${ROOT}/templates/ecs-codepipeline-frontend/ecs-codepipeline-frontend.yaml" \
    --s3-bucket "${BUCKET}" \
    --s3-prefix "${VERSION}" \
    --output-template-file "${ROOT}/packaged-frontend-pipelines.yaml" \
    --region "${AWS_REGION}"

  echo "==> Deploying prod frontend pipelines..."
  aws cloudformation deploy \
    --template-file "${ROOT}/packaged-frontend-pipelines.yaml" \
    --stack-name "${FRONTEND_PIPELINE_STACK}" \
    --parameter-overrides \
      "Environment=${ENV}" \
      "ProjectName=${PROJECT_NAME}" \
      "AdminFrontendBucketName=${ADMIN_BUCKET}" \
      "AdminFrontendDistributionId=${ADMIN_DIST}" \
    --capabilities CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND \
    --no-fail-on-empty-changeset \
    --tags Environment="${ENV}" Project="${PROJECT_NAME}" ManagedBy=CloudFormation \
    --region "${AWS_REGION}"
  echo "✓ Prod frontend pipelines deployed"

  rm -f "${ROOT}/packaged-frontend-pipelines.yaml"

  echo ""
  echo "✓ All prod stacks deployed"
  exit 0
fi

# ── Delete all stacks (frontend pipelines → backend pipelines → infra) ────────
if [[ "${ACTION}" == "--delete" ]]; then

  # Empty an S3 bucket including all versions and delete markers.
  # Paginates in batches of 1000 so buckets with any number of old versions are fully cleared.
  empty_bucket() {
    local bucket="$1"
    if ! aws s3api head-bucket --bucket "${bucket}" --region "${AWS_REGION}" 2>/dev/null; then
      echo "  (bucket ${bucket} does not exist, skipping)"
      return 0
    fi
    echo "  Emptying s3://${bucket}..."
    aws s3 rm "s3://${bucket}" --recursive --region "${AWS_REGION}" 2>/dev/null || true
    # Paginate and delete all versions then all delete markers
    for TYPE in Versions DeleteMarkers; do
      while true; do
        local BATCH
        BATCH=$(aws s3api list-object-versions --bucket "${bucket}" \
          --region "${AWS_REGION}" \
          --query "{Objects: ${TYPE}[0:1000].{Key:Key,VersionId:VersionId}}" \
          --output json 2>/dev/null)
        local COUNT
        COUNT=$(echo "${BATCH}" | python3 -c \
          "import json,sys; d=json.load(sys.stdin); print(len(d.get('Objects') or []))" 2>/dev/null)
        [[ "${COUNT:-0}" -eq 0 ]] && break
        echo "${BATCH}" | python3 -c "
import json,sys,subprocess
d=json.load(sys.stdin)
o=d.get('Objects') or []
if not o: sys.exit()
subprocess.run(['aws','s3api','delete-objects','--bucket','${bucket}',
  '--region','${AWS_REGION}','--delete',json.dumps({'Objects':o,'Quiet':True})],
  capture_output=True)
" 2>/dev/null || true
      done
    done
    echo "  ✓ s3://${bucket} emptied"
  }

  # Delete all images from an ECR repo so CloudFormation can delete it
  empty_ecr_repo() {
    local repo="$1"
    local images
    images=$(aws ecr list-images --repository-name "${repo}" \
      --region "${AWS_REGION}" --query 'imageIds[*]' --output json 2>/dev/null)
    if [[ -z "${images}" || "${images}" == "[]" ]]; then
      echo "  (repo ${repo} is empty or does not exist, skipping)"
      return 0
    fi
    echo "  Clearing ECR repo ${repo}..."
    aws ecr batch-delete-image --repository-name "${repo}" \
      --region "${AWS_REGION}" --image-ids "${images}" > /dev/null 2>&1 || true
    echo "  ✓ ${repo} cleared"
  }

  # Must be emptied before CloudFormation can delete them
  echo "==> Emptying S3 buckets..."
  empty_bucket "${PROJECT_NAME}-${ENV}-pipeline-artifacts-${ACCOUNT_ID}"
  empty_bucket "${PROJECT_NAME}-${ENV}-frontend-pipeline-artifacts-${ACCOUNT_ID}"
  empty_bucket "${PROJECT_NAME}-${ENV}-admin-frontend-${ACCOUNT_ID}"
  empty_bucket "${PROJECT_NAME}-${ENV}-media-${ACCOUNT_ID}"
  # Logging buckets use DeletionPolicy: Retain — pre-empty them now;
  # any logs that arrive during stack teardown are cleaned up below.
  empty_bucket "${PROJECT_NAME}-${ENV}-alb-logs-${ACCOUNT_ID}"
  empty_bucket "${PROJECT_NAME}-${ENV}-vpc-flow-logs-${ACCOUNT_ID}"

  echo "==> Clearing ECR repositories..."
  for SVC in user auth notification analytics admin web-frontend; do
    empty_ecr_repo "${PROJECT_NAME}-${ENV}-${SVC}"
  done

  echo "==> Deleting ${FRONTEND_PIPELINE_STACK}..."
  aws cloudformation delete-stack --stack-name "${FRONTEND_PIPELINE_STACK}" --region "${AWS_REGION}" || true
  aws cloudformation wait stack-delete-complete --stack-name "${FRONTEND_PIPELINE_STACK}" --region "${AWS_REGION}" || true
  echo "✓ ${FRONTEND_PIPELINE_STACK} deleted"

  echo "==> Deleting ${PIPELINE_STACK}..."
  aws cloudformation delete-stack --stack-name "${PIPELINE_STACK}" --region "${AWS_REGION}" || true
  aws cloudformation wait stack-delete-complete --stack-name "${PIPELINE_STACK}" --region "${AWS_REGION}" || true
  echo "✓ ${PIPELINE_STACK} deleted"

  echo "==> Deleting ${STACK}..."
  aws cloudformation delete-stack --stack-name "${STACK}" --region "${AWS_REGION}"
  aws cloudformation wait stack-delete-complete --stack-name "${STACK}" --region "${AWS_REGION}"
  echo "✓ ${STACK} deleted"

  # Delete CloudFront WAF after main stack (CF distributions are gone, no dangling refs)
  CF_WAF_STACK="${PROJECT_NAME}-${ENV}-waf-cf"
  echo "==> Deleting ${CF_WAF_STACK} (us-east-1)..."
  aws cloudformation delete-stack --stack-name "${CF_WAF_STACK}" --region us-east-1 || true
  aws cloudformation wait stack-delete-complete --stack-name "${CF_WAF_STACK}" --region us-east-1 || true
  echo "✓ ${CF_WAF_STACK} deleted"

  # Logging buckets have DeletionPolicy: Retain so CloudFormation never fails
  # on them. Remove them explicitly here; --force handles any stragglers written
  # during the stack teardown window.
  echo "==> Removing retained logging buckets..."
  aws s3 rb --force "s3://${PROJECT_NAME}-${ENV}-alb-logs-${ACCOUNT_ID}" \
    --region "${AWS_REGION}" 2>/dev/null || true
  aws s3 rb --force "s3://${PROJECT_NAME}-${ENV}-vpc-flow-logs-${ACCOUNT_ID}" \
    --region "${AWS_REGION}" 2>/dev/null || true
  echo "✓ Logging buckets removed"

  echo ""
  echo "✓ All ${ENV} stacks deleted"
  exit 0
fi


# ── Deploy CloudFront WAF first (us-east-1) — its ARN is needed by main infra ─
# CloudFront WAF must be Scope: CLOUDFRONT and live in us-east-1. It is deployed
# as a standalone stack before the main infra so the WebACL ARN can be passed
# into the CloudFront distribution configs (WebAclId property).
CF_WAF_STACK="${PROJECT_NAME}-${ENV}-waf-cf"
echo "==> Deploying CloudFront WAF (us-east-1) → ${CF_WAF_STACK}..."
aws cloudformation deploy \
  --template-file "${ROOT}/templates/waf/waf-cloudfront.yaml" \
  --stack-name "${CF_WAF_STACK}" \
  --parameter-overrides \
    "Environment=${ENV}" \
    "ProjectName=${PROJECT_NAME}" \
    "RateLimit=${WAF_RATE_LIMIT}" \
    "WhitelistIPs=${WAF_WHITELIST_IPS}" \
    "BlacklistIPs=${WAF_BLACKLIST_IPS}" \
    "BlockedCountries=${WAF_BLOCKED_COUNTRIES}" \
    "WafLogsRetentionDays=${WAF_LOGS_RETENTION_DAYS}" \
  --capabilities CAPABILITY_NAMED_IAM \
  --no-fail-on-empty-changeset \
  --tags Environment="${ENV}" Project="${PROJECT_NAME}" ManagedBy=CloudFormation \
  --region us-east-1
echo "✓ CloudFront WAF deployed"

echo "==> Fetching CloudFront WAF WebACL ARN..."
CF_WAF_ARN=$(aws cloudformation describe-stacks \
  --stack-name "${CF_WAF_STACK}" \
  --query "Stacks[0].Outputs[?OutputKey=='WebACLArn'].OutputValue" \
  --output text --region us-east-1)
echo "  WebACL ARN: ${CF_WAF_ARN}"
echo ""

# ── Pre-deploy: clean up orphaned logging buckets from an interrupted delete ──
# Logging buckets use DeletionPolicy: Retain. If a previous --delete was killed
# before the final `aws s3 rb` step, the buckets survive without a CF stack
# owning them. The next deploy would fail because LoggingStack can't create
# buckets that already exist. This block removes them only when the stack is
# absent, so it is a no-op on updates (where the stack and buckets both exist).
if ! aws cloudformation describe-stacks --stack-name "${STACK}" \
    --region "${AWS_REGION}" > /dev/null 2>&1; then
  aws s3 rb --force "s3://${PROJECT_NAME}-${ENV}-alb-logs-${ACCOUNT_ID}" \
    --region "${AWS_REGION}" 2>/dev/null || true
  aws s3 rb --force "s3://${PROJECT_NAME}-${ENV}-vpc-flow-logs-${ACCOUNT_ID}" \
    --region "${AWS_REGION}" 2>/dev/null || true
fi

# ── Package master template ───────────────────────────────────────────────────
echo "==> Packaging infra → s3://${BUCKET}/${VERSION}/"
aws cloudformation package \
  --template-file "${ROOT}/templates/master.yaml" \
  --s3-bucket "${BUCKET}" \
  --s3-prefix "${VERSION}" \
  --output-template-file "${ROOT}/packaged.yaml" \
  --region "${AWS_REGION}"

# ── All parameters sourced from config.env — nothing hardcoded ───────────────
PARAMS=(
  "Environment=${ENV}"
  "ProjectName=${PROJECT_NAME}"
  "TemplateBucketName=${BUCKET}"
  "TemplateVersion=${VERSION}"
  "VpcCidr=${VPC_CIDR}"
  "ACMCertFrontend=${ACM_CERT_CF}"
  "ACMCertBackend=${ACM_CERT_ALB}"
  "AppDesiredCount=${DESIRED_COUNT}"
  "ECSCpu=${ECS_CPU}"
  "ECSMemory=${ECS_MEMORY}"
  "FrontendECSCpu=${FRONTEND_ECS_CPU}"
  "FrontendECSMemory=${FRONTEND_ECS_MEMORY}"
  "FrontendDesiredCount=${FRONTEND_DESIRED_COUNT}"
  "UserPort=${USER_SVC_PORT}"
  "AuthPort=${AUTH_SVC_PORT}"
  "NotificationPort=${NOTIFICATION_SVC_PORT}"
  "AnalyticsPort=${ANALYTICS_SVC_PORT}"
  "AdminPort=${ADMIN_SVC_PORT}"
  "WebFrontendPort=${WEB_FRONTEND_SVC_PORT}"
  "DomainName=${DOMAIN_NAME}"
  "BastionEnabled=${BASTION_ENABLED}"
  "BastionInstanceType=${BASTION_INSTANCE_TYPE}"
  "BastionAmiId=${BASTION_AMI}"
  "RedisNodeType=${REDIS_NODE_TYPE}"
  "RedisNumNodes=${REDIS_NUM_NODES}"
  "WafRateLimit=${WAF_RATE_LIMIT}"
  "WafWhitelistIPs=${WAF_WHITELIST_IPS}"
  "WafBlacklistIPs=${WAF_BLACKLIST_IPS}"
  "WafBlockedCountries=${WAF_BLOCKED_COUNTRIES}"
  "WafLogsRetentionDays=${WAF_LOGS_RETENTION_DAYS}"
  "CfWafWebAclArn=${CF_WAF_ARN}"
)

# ── Deploy infra ──────────────────────────────────────────────────────────────
if [[ "${ENV}" == "preprod" ]]; then
  echo "==> Deploying preprod infra..."
  aws cloudformation deploy \
    --template-file "${ROOT}/packaged.yaml" \
    --stack-name "${STACK}" \
    --parameter-overrides "${PARAMS[@]}" \
    --capabilities CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND \
    --no-fail-on-empty-changeset \
    --tags Environment="${ENV}" Project="${PROJECT_NAME}" ManagedBy=CloudFormation Version="${VERSION}" \
    --region "${AWS_REGION}"
  echo "✓ Preprod infra deployed"

  # ── Deploy pipelines (after infra so ECSClusterName is available) ──────────
  echo ""
  echo "==> Fetching ECSClusterName from ${STACK}..."
  ECS_CLUSTER=$(aws cloudformation describe-stacks \
    --stack-name "${STACK}" \
    --query "Stacks[0].Outputs[?OutputKey=='ECSClusterName'].OutputValue" \
    --output text --region "${AWS_REGION}")

  echo "  ECS Cluster: ${ECS_CLUSTER}"
  echo ""
  echo "==> Packaging pipelines → s3://${BUCKET}/${VERSION}/"
  aws cloudformation package \
    --template-file "${ROOT}/templates/ecs-codepipeline-backend/ecs-codepipeline-backend.yaml" \
    --s3-bucket "${BUCKET}" \
    --s3-prefix "${VERSION}" \
    --output-template-file "${ROOT}/packaged-pipelines.yaml" \
    --region "${AWS_REGION}"

  echo "==> Deploying preprod pipelines..."
  aws cloudformation deploy \
    --template-file "${ROOT}/packaged-pipelines.yaml" \
    --stack-name "${PIPELINE_STACK}" \
    --parameter-overrides \
      "Environment=${ENV}" \
      "ProjectName=${PROJECT_NAME}" \
      "ECSClusterName=${ECS_CLUSTER}" \
    --capabilities CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND \
    --no-fail-on-empty-changeset \
    --tags Environment="${ENV}" Project="${PROJECT_NAME}" ManagedBy=CloudFormation \
    --region "${AWS_REGION}"
  echo "✓ Preprod pipelines deployed"

  rm -f "${ROOT}/packaged-pipelines.yaml"

  # ── Deploy frontend pipelines ──────────────────────────────────────────────
  echo ""
  echo "==> Fetching frontend stack outputs from ${STACK}..."
  ADMIN_BUCKET=$(aws cloudformation describe-stacks \
    --stack-name "${STACK}" \
    --query "Stacks[0].Outputs[?OutputKey=='AdminFrontendBucketName'].OutputValue" \
    --output text --region "${AWS_REGION}")
  ADMIN_DIST=$(aws cloudformation describe-stacks \
    --stack-name "${STACK}" \
    --query "Stacks[0].Outputs[?OutputKey=='AdminFrontendDistributionId'].OutputValue" \
    --output text --region "${AWS_REGION}")

  echo "  Admin bucket  : ${ADMIN_BUCKET}"
  echo "  Admin CF dist : ${ADMIN_DIST}"
  echo ""
  echo "==> Packaging frontend pipelines → s3://${BUCKET}/${VERSION}/"
  aws cloudformation package \
    --template-file "${ROOT}/templates/ecs-codepipeline-frontend/ecs-codepipeline-frontend.yaml" \
    --s3-bucket "${BUCKET}" \
    --s3-prefix "${VERSION}" \
    --output-template-file "${ROOT}/packaged-frontend-pipelines.yaml" \
    --region "${AWS_REGION}"

  echo "==> Deploying preprod frontend pipelines..."
  aws cloudformation deploy \
    --template-file "${ROOT}/packaged-frontend-pipelines.yaml" \
    --stack-name "${FRONTEND_PIPELINE_STACK}" \
    --parameter-overrides \
      "Environment=${ENV}" \
      "ProjectName=${PROJECT_NAME}" \
      "AdminFrontendBucketName=${ADMIN_BUCKET}" \
      "AdminFrontendDistributionId=${ADMIN_DIST}" \
    --capabilities CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND \
    --no-fail-on-empty-changeset \
    --tags Environment="${ENV}" Project="${PROJECT_NAME}" ManagedBy=CloudFormation \
    --region "${AWS_REGION}"
  echo "✓ Preprod frontend pipelines deployed"

  rm -f "${ROOT}/packaged-frontend-pipelines.yaml"

else
  echo "==> Creating prod change set..."
  aws cloudformation deploy \
    --template-file "${ROOT}/packaged.yaml" \
    --stack-name "${STACK}" \
    --parameter-overrides "${PARAMS[@]}" \
    --capabilities CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND \
    --no-execute-changeset \
    --tags Environment="${ENV}" Project="${PROJECT_NAME}" ManagedBy=CloudFormation Version="${VERSION}" \
    --region "${AWS_REGION}" || true

  echo ""
  echo "✓ Change set ready."
  echo "  Review: AWS Console → CloudFormation → ${STACK} → Change Sets"
  echo "  Apply:  ./scripts/deploy.sh prod --execute"
fi

rm -f "${ROOT}/packaged.yaml"
