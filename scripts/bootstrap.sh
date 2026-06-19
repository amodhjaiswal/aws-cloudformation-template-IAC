#!/usr/bin/env bash
# Run ONCE before your first deploy.
# Reads all config from config.env at the project root.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "${ROOT}/config.env"

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
BUCKET="${PROJECT_NAME}-cfn-templates-${ACCOUNT_ID}-${AWS_REGION}"

echo "Project : ${PROJECT_NAME}"
echo "Region  : ${AWS_REGION}"
echo "Account : ${ACCOUNT_ID}"
echo "Bucket  : ${BUCKET}"
echo ""

# ── S3 bucket for templates ───────────────────────────────────────────────────
echo "==> Creating S3 template bucket..."

if [[ "${AWS_REGION}" == "us-east-1" ]]; then
  aws s3api create-bucket --bucket "${BUCKET}" --region "${AWS_REGION}"
else
  aws s3api create-bucket --bucket "${BUCKET}" --region "${AWS_REGION}" \
    --create-bucket-configuration LocationConstraint="${AWS_REGION}"
fi

aws s3api put-bucket-versioning \
  --bucket "${BUCKET}" \
  --versioning-configuration Status=Enabled

aws s3api put-public-access-block \
  --bucket "${BUCKET}" \
  --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

aws s3api put-bucket-encryption \
  --bucket "${BUCKET}" \
  --server-side-encryption-configuration \
    '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'

echo "✓ Bucket ready"
echo ""
echo "Bootstrap complete. You can now run: ./scripts/deploy.sh preprod"
