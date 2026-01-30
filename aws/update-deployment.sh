#!/usr/bin/env bash

# Karakeep - Code Update Deployment Script
# Usage: ./update-deployment.sh [environment] [region] [profile]

set -euo pipefail

ENVIRONMENT=${1:-dev}
REGION=${2:-us-east-2}
PROFILE=${3:-PowerUserAccess-145612473986}
STACK_NAME="karakeep-${ENVIRONMENT}"
ECR_REPO_NAME="karakeep"
CLUSTER_NAME="${ENVIRONMENT}-karakeep-cluster"
SERVICE_NAME="${ENVIRONMENT}-karakeep-service"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CA_CERT_SOURCE="${KARAKEEP_CA_CERT_PATH:-$HOME/IDEXX-NewPKI-SHA2-Chain.cer.pem}"
CA_CERT_DEST_DIR="$ROOT_DIR/docker/certs"
CA_CERT_DEST_FILE="$CA_CERT_DEST_DIR/corporate-ca.crt"
ASSET_IAM_USER="${ENVIRONMENT}-karakeep-asset-user"
ASSET_POLICY_NAME="${ENVIRONMENT}-karakeep-asset-policy"

echo "🔄 Starting code update deployment..."
echo "Environment: $ENVIRONMENT"
echo "Region: $REGION"
echo "Profile: $PROFILE"
echo "Stack: $STACK_NAME"
echo ""

if ! aws sts get-caller-identity --profile "$PROFILE" --region "$REGION" > /dev/null 2>&1; then
  echo "❌ AWS CLI not configured or profile not accessible"
  echo "Please run: aws sso login --profile $PROFILE"
  exit 1
fi

if ! aws ecr describe-repositories --repository-names "$ECR_REPO_NAME" --profile "$PROFILE" --region "$REGION" > /dev/null 2>&1; then
  echo "❌ ECR repository $ECR_REPO_NAME not found"
  echo "Please run the full deployment first: ./deploy.sh $ENVIRONMENT $REGION $PROFILE"
  exit 1
fi

ECR_REPO_URI=$(aws ecr describe-repositories \
  --repository-names "$ECR_REPO_NAME" \
  --profile "$PROFILE" \
  --region "$REGION" \
  --query 'repositories[0].repositoryUri' \
  --output text)

if [ -z "$ECR_REPO_URI" ]; then
  echo "❌ Failed to get ECR repository URI"
  exit 1
fi

echo "📦 ECR Repository: $ECR_REPO_URI"
echo "🔐 Logging into ECR..."
aws ecr get-login-password --profile "$PROFILE" --region "$REGION" | docker login --username AWS --password-stdin "$(echo "$ECR_REPO_URI" | cut -d'/' -f1)"

echo "🏗️ Building new Docker image (aio target)..."
mkdir -p "$CA_CERT_DEST_DIR"
if [ ! -f "$CA_CERT_SOURCE" ]; then
  echo "❌ Corporate CA cert not found at $CA_CERT_SOURCE"
  echo "Set KARAKEEP_CA_CERT_PATH to override."
  exit 1
fi
cp "$CA_CERT_SOURCE" "$CA_CERT_DEST_FILE"
trap 'rm -f "$CA_CERT_DEST_FILE"' EXIT
docker build --platform linux/amd64 --target aio -t "$ECR_REPO_NAME" -f "$ROOT_DIR/docker/Dockerfile" "$ROOT_DIR"

docker tag "$ECR_REPO_NAME:latest" "$ECR_REPO_URI:latest"
echo "📤 Pushing image to ECR..."
docker push "$ECR_REPO_URI:latest"

echo "🔄 Updating ECS service..."

if ! aws iam get-user --user-name "$ASSET_IAM_USER" --profile "$PROFILE" > /dev/null 2>&1; then
  echo "Creating IAM user for asset store: $ASSET_IAM_USER"
  aws iam create-user --user-name "$ASSET_IAM_USER" --profile "$PROFILE" > /dev/null
fi

ASSET_BUCKET_NAME=$(aws cloudformation describe-stacks \
  --stack-name "$STACK_NAME" \
  --profile "$PROFILE" \
  --region "$REGION" \
  --query 'Stacks[0].Outputs[?OutputKey==`AssetsBucketName`].OutputValue' \
  --output text)

if [ -n "$ASSET_BUCKET_NAME" ]; then
  echo "Ensuring IAM policy for asset bucket..."
  aws iam put-user-policy \
    --user-name "$ASSET_IAM_USER" \
    --policy-name "$ASSET_POLICY_NAME" \
    --policy-document "{
      \"Version\": \"2012-10-17\",
      \"Statement\": [
        {
          \"Effect\": \"Allow\",
          \"Action\": [\"s3:GetObject\",\"s3:PutObject\",\"s3:DeleteObject\",\"s3:ListBucket\"],
          \"Resource\": [
            \"arn:aws:s3:::${ASSET_BUCKET_NAME}\",
            \"arn:aws:s3:::${ASSET_BUCKET_NAME}/*\"
          ]
        }
      ]
    }" \
    --profile "$PROFILE" > /dev/null
fi

if ! aws secretsmanager describe-secret --secret-id "${ENVIRONMENT}-asset-s3-access-key" --region "$REGION" --profile "$PROFILE" &> /dev/null || \
   ! aws secretsmanager describe-secret --secret-id "${ENVIRONMENT}-asset-s3-secret-key" --region "$REGION" --profile "$PROFILE" &> /dev/null; then
  echo "Creating S3 access keys for asset store..."
  ACCESS_KEY_JSON=$(aws iam create-access-key --user-name "$ASSET_IAM_USER" --profile "$PROFILE")
  ASSET_STORE_ACCESS_KEY_ID=$(echo "$ACCESS_KEY_JSON" | jq -r '.AccessKey.AccessKeyId')
  ASSET_STORE_SECRET_ACCESS_KEY=$(echo "$ACCESS_KEY_JSON" | jq -r '.AccessKey.SecretAccessKey')

  aws secretsmanager create-secret \
    --name "${ENVIRONMENT}-asset-s3-access-key" \
    --description "S3 access key ID for ${ENVIRONMENT} asset store" \
    --secret-string "${ASSET_STORE_ACCESS_KEY_ID}" \
    --region "$REGION" \
    --profile "$PROFILE" > /dev/null

  aws secretsmanager create-secret \
    --name "${ENVIRONMENT}-asset-s3-secret-key" \
    --description "S3 secret access key for ${ENVIRONMENT} asset store" \
    --secret-string "${ASSET_STORE_SECRET_ACCESS_KEY}" \
    --region "$REGION" \
    --profile "$PROFILE" > /dev/null
fi

aws ecs update-service \
  --cluster "$CLUSTER_NAME" \
  --service "$SERVICE_NAME" \
  --force-new-deployment \
  --profile "$PROFILE" \
  --region "$REGION"

echo "⏳ Waiting for deployment to complete..."
aws ecs wait services-stable \
  --cluster "$CLUSTER_NAME" \
  --services "$SERVICE_NAME" \
  --profile "$PROFILE" \
  --region "$REGION"

ALB_DNS=$(aws cloudformation describe-stacks \
  --stack-name "$STACK_NAME" \
  --profile "$PROFILE" \
  --region "$REGION" \
  --query 'Stacks[0].Outputs[?OutputKey==`ALBDNSName`].OutputValue' \
  --output text)

CLOUDFRONT_DOMAIN=$(aws cloudfront list-distributions \
  --profile "$PROFILE" \
  --query 'DistributionList.Items[?Comment==`Karakeep HTTPS`].DomainName' \
  --output text)

echo ""
echo "✅ Code update deployment completed successfully!"
echo ""
echo "🌐 Application URLs:"
if [ -n "$CLOUDFRONT_DOMAIN" ]; then
  echo "HTTPS (CloudFront): https://$CLOUDFRONT_DOMAIN"
fi
echo "HTTP (ALB): http://$ALB_DNS"
echo ""
echo "📊 Check deployment status:"
echo "aws ecs describe-services --cluster $CLUSTER_NAME --services $SERVICE_NAME --profile $PROFILE --region $REGION"
echo ""
echo "📋 View logs:"
echo "aws logs tail /ecs/$ENVIRONMENT-karakeep --follow --profile $PROFILE --region $REGION"
