#!/usr/bin/env bash
# One-time setup of the resume project's SNS topic and Gemini secret.
# The key is entered without echoing and never written to a local file.
set -euo pipefail
cd "$(dirname "$0")"
if [[ ! -f .env ]]; then
  echo 'Missing .env in final_project.' >&2
  exit 1
fi
set -a
source .env
set +a
: "${AWS_REGION:?Set AWS_REGION in .env first}"

# The key path is a nonsecret identifier. The value lives only in SSM.
if [[ -z "${GEMINI_KEY_PARAM:-}" ]]; then
  GEMINI_KEY_PARAM='/itmo-444/gemini-api-key'
  printf 'GEMINI_KEY_PARAM=%s\n' "$GEMINI_KEY_PARAM" >> .env
fi
if [[ -z "${GEMINI_MODEL:-}" ]]; then
  GEMINI_MODEL='gemini-3.1-flash-lite'
  printf 'GEMINI_MODEL=%s\n' "$GEMINI_MODEL" >> .env
fi

# A named topic survives normal EC2/ALB rebuilds, retaining confirmations.
if [[ -z "${SNS_TOPIC_NAME:-}" ]]; then
  read -r -p 'SNS topic name (example: resume-mailer-yournetid): ' SNS_TOPIC_NAME
  if [[ ! "$SNS_TOPIC_NAME" =~ ^[A-Za-z0-9_-]{1,256}$ ]]; then
    echo 'Topic name may only contain letters, numbers, hyphens and underscores.' >&2
    exit 1
  fi
  printf 'SNS_TOPIC_NAME=%s\n' "$SNS_TOPIC_NAME" >> .env
fi

SNS_TOPIC_ARN=$(aws sns create-topic --name "$SNS_TOPIC_NAME" \
  --region "$AWS_REGION" --query TopicArn --output text)
if grep -q '^SNS_TOPIC_ARN=' .env; then
  sed -i "s|^SNS_TOPIC_ARN=.*|SNS_TOPIC_ARN=$SNS_TOPIC_ARN|" .env
else
  printf 'SNS_TOPIC_ARN=%s\n' "$SNS_TOPIC_ARN" >> .env
fi
printf 'SNS topic ready: %s\n' "$SNS_TOPIC_ARN"

# Query only the parameter type, never the decrypted value.
if aws ssm get-parameter --name "$GEMINI_KEY_PARAM" --region "$AWS_REGION" \
   --query 'Parameter.Type' --output text 2>/dev/null | grep -qx 'SecureString'; then
  echo 'Gemini secret already exists as SecureString; leaving it in place.'
else
  echo "Create a Gemini API key in Google AI Studio first, then paste it into this hidden prompt."
  read -r -s -p 'Gemini API key (hidden): ' GEMINI_API_KEY
  echo
  if [[ -z "$GEMINI_API_KEY" ]]; then
    echo 'No key entered.' >&2
    exit 1
  fi
  aws ssm put-parameter --name "$GEMINI_KEY_PARAM" \
    --value "$GEMINI_API_KEY" --type SecureString --overwrite \
    --region "$AWS_REGION" >/dev/null
  unset GEMINI_API_KEY
  echo 'Gemini key saved as SecureString. The value was not printed.'
fi
chmod 600 .env
printf 'Configured model: %s\n' "$GEMINI_MODEL"
echo 'One-time service setup complete.'
