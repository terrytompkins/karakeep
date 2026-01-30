# Karakeep - AWS Deployment Guide

This guide mirrors the Cadenz AWS pattern (ECS Fargate + ALB + CloudFront) and adds EFS for Karakeep persistence plus S3 for asset storage.

## Architecture Overview

```
Internet → CloudFront → ALB → ECS Fargate (Karakeep + Chrome + Meilisearch)
                               ↓
                              EFS (/data, /meili_data)
                               ↓
                              S3 (assets)
```

## Prerequisites

- AWS CLI configured with permissions for CloudFormation, ECS, ECR, EFS, IAM, EC2, ELB, CloudFront, Secrets Manager
- Docker installed and running
- jq installed

## Quick Start

From the repo root:

```bash
cd aws
chmod +x deploy.sh update-deployment.sh add-cloudfront-https.sh
./deploy.sh dev us-east-2 PowerUserAccess-145612473986
```

After the stack completes, you will get the ALB URL. To add HTTPS:

```bash
./add-cloudfront-https.sh dev us-east-2 PowerUserAccess-145612473986
```

## Updating Code

Rebuild and redeploy the application image without changing infra:

```bash
./update-deployment.sh dev us-east-2 PowerUserAccess-145612473986
```

## Secrets

The deploy script creates these Secrets Manager entries:

- `${ENV}-nextauth-secret` (JSON: `{ "secret": "..." }`)
- `${ENV}-meili-master-key` (JSON: `{ "secret": "..." }`)
- `${ENV}-openai-key` (JSON: `{ "secret": "..." }`)

Automatic tagging is enabled by default via `OPENAI_API_KEY`.

## Notes

- The deploy script builds the `aio` Docker target (web + workers).
- The deploy scripts require the corporate CA at `~/IDEXX-NewPKI-SHA2-Chain.cer.pem`.
  - Override with `KARAKEEP_CA_CERT_PATH=/path/to/cert.pem`.
- The deploy script prompts for using an existing VPC and subnets (defaults are the Cadenz VPC).
- The deploy script provisions an IAM user and access keys for the asset bucket.
- Default asset bucket name is `karakeep-tool` unless you override it.
- Karakeep stores its SQLite DB under `/data`; this uses EFS.
- Assets are stored in S3 (`AssetsBucketName` output). The task role grants access to this bucket.
- Meilisearch data is stored under `/meili_data` on the same EFS file system.
- Health checks use `/api/health` on port `3000`.

## Monitoring

```bash
aws ecs describe-services \
  --cluster dev-karakeep-cluster \
  --services dev-karakeep-service \
  --region us-east-2 \
  --profile your-profile

aws logs tail /ecs/dev-karakeep --follow --region us-east-2 --profile your-profile
```
