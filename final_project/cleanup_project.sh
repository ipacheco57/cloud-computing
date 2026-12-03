#!/usr/bin/env bash
# Final cleanup, including the SNS and SSM resources deliberately kept between rebuilds.
set -euo pipefail
cd "$(dirname "$0")"
set -a
source .env
set +a

# Remove compute, load balancing, IAM instance roles and the results bucket first.
./delete_app_stack.sh

# The topic and encrypted API key are external to regular stack rebuilds.
if [[ -n "${SNS_TOPIC_ARN:-}" ]]; then
  aws sns delete-topic --topic-arn "$SNS_TOPIC_ARN" --region "$AWS_REGION"
fi
if [[ -n "${GEMINI_KEY_PARAM:-}" ]]; then
  aws ssm delete-parameter --name "$GEMINI_KEY_PARAM" --region "$AWS_REGION"
fi

echo 'Requested all project resources for deletion.'
echo 'Verify in AWS that the ALB, ASGs, SNS topic and SSM parameter are gone.'
