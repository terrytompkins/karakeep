#!/usr/bin/env bash

# Karakeep - AWS Deployment Script
# Usage: ./deploy.sh [environment] [region] [profile]

set -euo pipefail

ENVIRONMENT=${1:-dev}
REGION=${2:-us-east-2}
PROFILE=${3:-PowerUserAccess-145612473986}
STACK_NAME="karakeep-${ENVIRONMENT}"
ECR_REPO_NAME="karakeep"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CA_CERT_SOURCE="${KARAKEEP_CA_CERT_PATH:-$HOME/IDEXX-NewPKI-SHA2-Chain.cer.pem}"
CA_CERT_DEST_DIR="$ROOT_DIR/docker/certs"
CA_CERT_DEST_FILE="$CA_CERT_DEST_DIR/corporate-ca.crt"

echo "🚀 Deploying Karakeep to AWS"
echo "Environment: $ENVIRONMENT"
echo "Region: $REGION"
echo "Profile: $PROFILE"
echo "Stack Name: $STACK_NAME"
echo ""

if ! command -v aws &> /dev/null; then
  echo "❌ AWS CLI is not installed. Please install it first."
  exit 1
fi

if ! command -v docker &> /dev/null; then
  echo "❌ Docker is not installed. Please install it first."
  exit 1
fi

if ! command -v jq &> /dev/null; then
  echo "❌ jq is not installed. Please install it first."
  exit 1
fi

if ! aws sts get-caller-identity --profile "$PROFILE" --region "$REGION" > /dev/null 2>&1; then
  echo "❌ AWS CLI not configured or profile not accessible"
  echo "Please run: aws sso login --profile $PROFILE"
  exit 1
fi

AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text --profile "$PROFILE")
ECR_REPO_URI="${AWS_ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/${ECR_REPO_NAME}"

echo "✅ Prerequisites check passed"
echo "AWS Account ID: $AWS_ACCOUNT_ID"
echo ""

echo "📦 Setting up ECR repository..."
if ! aws ecr describe-repositories --repository-names "$ECR_REPO_NAME" --region "$REGION" --profile "$PROFILE" &> /dev/null; then
  aws ecr create-repository --repository-name "$ECR_REPO_NAME" --region "$REGION" --profile "$PROFILE" > /dev/null
  echo "Created ECR repository: $ECR_REPO_NAME"
else
  echo "ECR repository already exists: $ECR_REPO_NAME"
fi

echo "🔐 Logging into ECR..."
aws ecr get-login-password --region "$REGION" --profile "$PROFILE" | docker login --username AWS --password-stdin "$ECR_REPO_URI"

echo "🏗️ Building Docker image (aio target)..."
mkdir -p "$CA_CERT_DEST_DIR"
if [ ! -f "$CA_CERT_SOURCE" ]; then
  echo "❌ Corporate CA cert not found at $CA_CERT_SOURCE"
  echo "Set KARAKEEP_CA_CERT_PATH to override."
  exit 1
fi
cp "$CA_CERT_SOURCE" "$CA_CERT_DEST_FILE"
trap 'rm -f "$CA_CERT_DEST_FILE"' EXIT
docker build --platform linux/amd64 --target aio -t "$ECR_REPO_NAME" -f "$ROOT_DIR/docker/Dockerfile" "$ROOT_DIR"

echo "📤 Tagging and pushing image to ECR..."
docker tag "$ECR_REPO_NAME:latest" "$ECR_REPO_URI:latest"
docker push "$ECR_REPO_URI:latest"
echo "✅ Docker image pushed successfully"

echo "🔐 Setting up secrets..."
if ! aws secretsmanager describe-secret --secret-id "${ENVIRONMENT}-nextauth-secret" --region "$REGION" --profile "$PROFILE" &> /dev/null; then
  aws secretsmanager create-secret \
    --name "${ENVIRONMENT}-nextauth-secret" \
    --description "NEXTAUTH_SECRET for ${ENVIRONMENT} environment" \
    --secret-string "{\"secret\":\"$(openssl rand -base64 36)\"}" \
    --region "$REGION" \
    --profile "$PROFILE" > /dev/null
  echo "Created NEXTAUTH_SECRET"
else
  echo "NEXTAUTH_SECRET already exists"
fi

if ! aws secretsmanager describe-secret --secret-id "${ENVIRONMENT}-meili-master-key" --region "$REGION" --profile "$PROFILE" &> /dev/null; then
  aws secretsmanager create-secret \
    --name "${ENVIRONMENT}-meili-master-key" \
    --description "MEILI_MASTER_KEY for ${ENVIRONMENT} environment" \
    --secret-string "{\"secret\":\"$(openssl rand -base64 36 | tr -dc 'A-Za-z0-9' | head -c 36)\"}" \
    --region "$REGION" \
    --profile "$PROFILE" > /dev/null
  echo "Created MEILI_MASTER_KEY"
else
  echo "MEILI_MASTER_KEY already exists"
fi

if ! aws secretsmanager describe-secret --secret-id "${ENVIRONMENT}-openai-key" --region "$REGION" --profile "$PROFILE" &> /dev/null; then
  echo "Creating OPENAI_API_KEY secret..."
  echo "Please enter your OpenAI API key:"
  read -r -s OPENAI_API_KEY
  echo ""
  aws secretsmanager create-secret \
    --name "${ENVIRONMENT}-openai-key" \
    --description "OpenAI API key for ${ENVIRONMENT} environment" \
    --secret-string "{\"secret\":\"${OPENAI_API_KEY}\"}" \
    --region "$REGION" \
    --profile "$PROFILE" > /dev/null
  echo "Created OPENAI_API_KEY"
else
  echo "OPENAI_API_KEY already exists"
fi

echo "☁️ Deploying CloudFormation stack..."
echo "Optional: provide a custom S3 bucket name for assets."
echo "Leave empty to use default: karakeep-tool"
read -r -p "Asset bucket name (optional): " ASSET_BUCKET_NAME
ASSET_BUCKET_NAME=${ASSET_BUCKET_NAME:-karakeep-tool}

ASSET_IAM_USER="${ENVIRONMENT}-karakeep-asset-user"
ASSET_POLICY_NAME="${ENVIRONMENT}-karakeep-asset-policy"

if ! aws iam get-user --user-name "$ASSET_IAM_USER" --profile "$PROFILE" > /dev/null 2>&1; then
  echo "Creating IAM user for asset store: $ASSET_IAM_USER"
  aws iam create-user --user-name "$ASSET_IAM_USER" --profile "$PROFILE" > /dev/null
else
  echo "IAM user already exists: $ASSET_IAM_USER"
fi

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

  echo "Created asset store access key secrets"
else
  echo "Asset store access key secrets already exist"
fi

NEXTAUTH_SECRET_ARN=$(aws secretsmanager describe-secret \
  --secret-id "${ENVIRONMENT}-nextauth-secret" \
  --region "$REGION" \
  --profile "$PROFILE" \
  --query 'ARN' \
  --output text)

MEILI_MASTER_KEY_ARN=$(aws secretsmanager describe-secret \
  --secret-id "${ENVIRONMENT}-meili-master-key" \
  --region "$REGION" \
  --profile "$PROFILE" \
  --query 'ARN' \
  --output text)

OPENAI_KEY_ARN=$(aws secretsmanager describe-secret \
  --secret-id "${ENVIRONMENT}-openai-key" \
  --region "$REGION" \
  --profile "$PROFILE" \
  --query 'ARN' \
  --output text)

ASSET_STORE_ACCESS_KEY_ARN=$(aws secretsmanager describe-secret \
  --secret-id "${ENVIRONMENT}-asset-s3-access-key" \
  --region "$REGION" \
  --profile "$PROFILE" \
  --query 'ARN' \
  --output text)

ASSET_STORE_SECRET_KEY_ARN=$(aws secretsmanager describe-secret \
  --secret-id "${ENVIRONMENT}-asset-s3-secret-key" \
  --region "$REGION" \
  --profile "$PROFILE" \
  --query 'ARN' \
  --output text)

DEFAULT_VPC_ID="vpc-0abdf25a46992dd9c"
DEFAULT_PUBLIC_SUBNETS="subnet-0742c313cde74f49b,subnet-0616f6350b2fbe779"
DEFAULT_PRIVATE_SUBNETS="subnet-09d8c3e50d4c1a688,subnet-04d679eb5b5f7d49d"

read -r -p "Use existing VPC/subnets? [Y/n]: " USE_EXISTING_VPC_INPUT
USE_EXISTING_VPC_INPUT=${USE_EXISTING_VPC_INPUT:-Y}
if [[ "$USE_EXISTING_VPC_INPUT" =~ ^[Yy]$ ]]; then
  USE_EXISTING_VPC="true"
  read -r -p "Existing VPC ID [$DEFAULT_VPC_ID]: " EXISTING_VPC_ID
  EXISTING_VPC_ID=${EXISTING_VPC_ID:-$DEFAULT_VPC_ID}
  read -r -p "Existing public subnets (comma-separated) [$DEFAULT_PUBLIC_SUBNETS]: " EXISTING_PUBLIC_SUBNETS
  EXISTING_PUBLIC_SUBNETS=${EXISTING_PUBLIC_SUBNETS:-$DEFAULT_PUBLIC_SUBNETS}
  read -r -p "Existing private subnets (comma-separated) [$DEFAULT_PRIVATE_SUBNETS]: " EXISTING_PRIVATE_SUBNETS
  EXISTING_PRIVATE_SUBNETS=${EXISTING_PRIVATE_SUBNETS:-$DEFAULT_PRIVATE_SUBNETS}
else
  USE_EXISTING_VPC="false"
  EXISTING_VPC_ID=""
  EXISTING_PUBLIC_SUBNETS=""
  EXISTING_PRIVATE_SUBNETS=""
fi

CF_PARAMS=(
  "Environment=$ENVIRONMENT"
  "ImageTag=latest"
  "AssetBucketName=$ASSET_BUCKET_NAME"
  "UseExistingVpc=$USE_EXISTING_VPC"
  "NextAuthSecretArn=$NEXTAUTH_SECRET_ARN"
  "MeiliMasterKeySecretArn=$MEILI_MASTER_KEY_ARN"
  "OpenAiKeySecretArn=$OPENAI_KEY_ARN"
  "AssetStoreAccessKeySecretArn=$ASSET_STORE_ACCESS_KEY_ARN"
  "AssetStoreSecretKeySecretArn=$ASSET_STORE_SECRET_KEY_ARN"
)

if [ "$USE_EXISTING_VPC" = "true" ]; then
  CF_PARAMS+=(
    "ExistingVpcId=$EXISTING_VPC_ID"
    "ExistingPublicSubnetIds=$EXISTING_PUBLIC_SUBNETS"
    "ExistingPrivateSubnetIds=$EXISTING_PRIVATE_SUBNETS"
  )
fi

aws cloudformation deploy \
  --template-file "$ROOT_DIR/aws/cloudformation-template.yml" \
  --stack-name "$STACK_NAME" \
  --parameter-overrides "${CF_PARAMS[@]}" \
  --capabilities CAPABILITY_NAMED_IAM \
  --region "$REGION" \
  --profile "$PROFILE"

ALB_DNS=$(aws cloudformation describe-stacks \
  --stack-name "$STACK_NAME" \
  --region "$REGION" \
  --profile "$PROFILE" \
  --query 'Stacks[0].Outputs[?OutputKey==`ALBDNSName`].OutputValue' \
  --output text)

echo ""
echo "🎉 Deployment completed successfully!"
echo ""
echo "📋 Deployment Summary:"
echo "   Application URL: http://$ALB_DNS"
echo "   Environment: $ENVIRONMENT"
echo "   Region: $REGION"
echo ""
echo "🔍 To monitor the deployment:"
echo "   aws ecs describe-services --cluster ${ENVIRONMENT}-karakeep-cluster --services ${ENVIRONMENT}-karakeep-service --region $REGION --profile $PROFILE"
echo "   aws logs tail /ecs/${ENVIRONMENT}-karakeep --follow --region $REGION --profile $PROFILE"
echo ""
echo "⚠️  Note: The application may take a few minutes to become fully available."
