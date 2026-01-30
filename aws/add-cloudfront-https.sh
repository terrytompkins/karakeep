#!/usr/bin/env bash

# Karakeep - Add HTTPS support using AWS CloudFront
# Usage: ./add-cloudfront-https.sh [environment] [region] [profile]

set -euo pipefail

ENVIRONMENT=${1:-dev}
REGION=${2:-us-east-2}
PROFILE=${3:-PowerUserAccess-145612473986}

STACK_NAME="karakeep-${ENVIRONMENT}"
CLUSTER_NAME="${ENVIRONMENT}-karakeep-cluster"
SERVICE_NAME="${ENVIRONMENT}-karakeep-service"

if [ -z "${1:-}" ]; then
  echo "Usage: $0 [environment] [region] [profile]"
  echo "Example: $0 dev us-east-2 my-profile"
  exit 1
fi

if ! command -v jq &> /dev/null; then
  echo "❌ jq is not installed. Please install it first."
  exit 1
fi

echo "🌐 Adding HTTPS support using AWS CloudFront"
echo "Environment: $ENVIRONMENT"
echo "Region: $REGION"
echo "Stack: $STACK_NAME"
echo ""

ALB_DNS=$(aws cloudformation describe-stacks \
  --stack-name "$STACK_NAME" \
  --profile "$PROFILE" \
  --region "$REGION" \
  --query 'Stacks[0].Outputs[?OutputKey==`ALBDNSName`].OutputValue' \
  --output text)

if [ -z "$ALB_DNS" ] || [ "$ALB_DNS" == "None" ]; then
  echo "❌ Could not find Application Load Balancer DNS name"
  exit 1
fi

echo "✅ ALB DNS: $ALB_DNS"
echo "🌐 Creating CloudFront distribution..."

DISTRIBUTION_ID=$(aws cloudfront create-distribution \
  --profile "$PROFILE" \
  --distribution-config '{
    "CallerReference": "'"$(date +%s)"'",
    "Comment": "Karakeep HTTPS",
    "DefaultCacheBehavior": {
      "TargetOriginId": "ALB-Origin",
      "ViewerProtocolPolicy": "redirect-to-https",
      "AllowedMethods": {
        "Quantity": 7,
        "Items": ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"],
        "CachedMethods": {
          "Quantity": 2,
          "Items": ["GET", "HEAD"]
        }
      },
      "ForwardedValues": {
        "QueryString": true,
        "Cookies": { "Forward": "all" },
        "Headers": {
          "Quantity": 1,
          "Items": ["*"]
        }
      },
      "MinTTL": 0,
      "DefaultTTL": 0,
      "MaxTTL": 0
    },
    "Origins": {
      "Quantity": 1,
      "Items": [
        {
          "Id": "ALB-Origin",
          "DomainName": "'"$ALB_DNS"'",
          "CustomOriginConfig": {
            "HTTPPort": 80,
            "HTTPSPort": 443,
            "OriginProtocolPolicy": "http-only"
          }
        }
      ]
    },
    "Enabled": true,
    "PriceClass": "PriceClass_100"
  }' \
  --query 'Distribution.Id' \
  --output text)

echo "✅ CloudFront distribution created: $DISTRIBUTION_ID"

CLOUDFRONT_DOMAIN=$(aws cloudfront get-distribution \
  --id "$DISTRIBUTION_ID" \
  --profile "$PROFILE" \
  --query 'Distribution.DomainName' \
  --output text)

echo "✅ CloudFront domain: $CLOUDFRONT_DOMAIN"
echo "⏳ Waiting for CloudFront distribution to be deployed..."

aws cloudfront wait distribution-deployed \
  --id "$DISTRIBUTION_ID" \
  --profile "$PROFILE"

echo "✅ CloudFront distribution is deployed!"
echo "🔄 Updating ECS service with CloudFront URL..."

TASK_DEF_ARN=""
for attempt in {1..10}; do
  TASK_DEF_ARN=$(aws ecs describe-services \
    --cluster "$CLUSTER_NAME" \
    --services "$SERVICE_NAME" \
    --profile "$PROFILE" \
    --region "$REGION" \
    --query 'services[0].taskDefinition' \
    --output text)
  if [ -n "$TASK_DEF_ARN" ] && [ "$TASK_DEF_ARN" != "None" ]; then
    break
  fi
  echo "⏳ Waiting for ECS task definition to be available (attempt $attempt/10)..."
  sleep 5
done

if [ -z "$TASK_DEF_ARN" ] || [ "$TASK_DEF_ARN" = "None" ]; then
  echo "❌ Could not resolve ECS task definition ARN for $SERVICE_NAME"
  exit 1
fi

TASK_DEF_JSON=$(aws ecs describe-task-definition \
  --task-definition "$TASK_DEF_ARN" \
  --profile "$PROFILE" \
  --region "$REGION" \
  --query 'taskDefinition' \
  --output json)

UPDATED_TASK_DEF_JSON=$(echo "$TASK_DEF_JSON" | jq --arg url "https://$CLOUDFRONT_DOMAIN" '
  .containerDefinitions |= map(
    if .name == "karakeep-web" then
      .environment = ([.environment[] | select(.name != "NEXTAUTH_URL")] + [{"name":"NEXTAUTH_URL","value":$url}])
    else
      .
    end
  )
  | . as $td
  | {
      family,
      networkMode,
      requiresCompatibilities,
      cpu,
      memory,
      executionRoleArn,
      taskRoleArn,
      containerDefinitions,
      volumes
    } as $base
  | if $td.runtimePlatform != null then
      $base + {runtimePlatform: $td.runtimePlatform}
    else
      $base
    end')

NEW_TASK_DEF_ARN=$(aws ecs register-task-definition \
  --cli-input-json "$UPDATED_TASK_DEF_JSON" \
  --profile "$PROFILE" \
  --region "$REGION" \
  --query 'taskDefinition.taskDefinitionArn' \
  --output text)

aws ecs update-service \
  --cluster "$CLUSTER_NAME" \
  --service "$SERVICE_NAME" \
  --task-definition "$NEW_TASK_DEF_ARN" \
  --profile "$PROFILE" \
  --region "$REGION"

echo ""
echo "🎉 HTTPS setup completed successfully!"
echo ""
echo "📋 Summary:"
echo "   HTTPS URL: https://$CLOUDFRONT_DOMAIN"
echo "   CloudFront Distribution ID: $DISTRIBUTION_ID"
echo "   Original ALB: http://$ALB_DNS"
echo ""
echo "⚠️  Note: The ECS service is updating to use the new HTTPS URL."
