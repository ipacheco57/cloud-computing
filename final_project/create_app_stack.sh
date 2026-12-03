#!/bin/bash
set -e
# Read local deployment settings. Keep credentials and private values out of Git.
set -a
source .env
set +a

# Both applications are supplied by the course. This script deploys the AWS services
# they depend on and passes nonsecret configuration to each EC2 instance.
for required in AWS_REGION BUCKET_NAME AMI_ID INSTANCE_TYPE KEY_NAME \
    APP_SECURITY_GROUP_ID AZ_A AZ_B ALB_NAME ALB_SG_NAME \
    UPLOADER_ROLE_NAME UPLOADER_PROFILE_NAME UPLOADER_LT_NAME UPLOADER_TG_NAME \
    UPLOADER_ASG_NAME UPLOADER_LISTENER_PORT VIEWER_ROLE_NAME VIEWER_PROFILE_NAME \
    VIEWER_LT_NAME VIEWER_TG_NAME VIEWER_ASG_NAME VIEWER_LISTENER_PORT \
    GEMINI_KEY_PARAM SNS_TOPIC_ARN; do
  if [[ -z "${!required:-}" ]]; then
    echo "Missing required setting: $required" >&2
    exit 1
  fi
done
GEMINI_MODEL=${GEMINI_MODEL:-gemini-3.1-flash-lite}
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
SSM_PARAM_ARN="arn:aws:ssm:${AWS_REGION}:${ACCOUNT_ID}:parameter${GEMINI_KEY_PARAM}"

# The secret and topic are prepared separately and survive ordinary stack rebuilds.
aws ssm get-parameter --name "$GEMINI_KEY_PARAM" --region "$AWS_REGION" \
    --query 'Parameter.Type' --output text | grep -qx 'SecureString' || {
  echo "Gemini key is missing or is not stored as a SecureString." >&2
  exit 1
}
aws sns get-topic-attributes --topic-arn "$SNS_TOPIC_ARN" \
    --region "$AWS_REGION" >/dev/null


echo "== S3 bucket and one-day retention =="
if aws s3api head-bucket --bucket "$BUCKET_NAME" --region "$AWS_REGION" 2>/dev/null; then
  echo "Bucket already exists; reusing it."
else
  if [[ "$AWS_REGION" == "us-east-1" ]]; then
    aws s3api create-bucket --bucket "$BUCKET_NAME" --region "$AWS_REGION"
  else
    aws s3api create-bucket --bucket "$BUCKET_NAME" --region "$AWS_REGION" \
      --create-bucket-configuration "LocationConstraint=$AWS_REGION"
  fi
fi

# Result files contain resume content. The bucket remains private, and S3 removes
# objects under resumes/ after one day, whether or not the instance survives.
aws s3api put-public-access-block --bucket "$BUCKET_NAME" \
  --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true \
  --region "$AWS_REGION"
cat > resume-lifecycle.json <<'JSON'
{
  "Rules": [
    { "ID": "ExpireResumeResults", "Status": "Enabled",
      "Filter": { "Prefix": "resumes/" }, "Expiration": { "Days": 1 } }
  ]
}
JSON
aws s3api put-bucket-lifecycle-configuration --bucket "$BUCKET_NAME" \
  --lifecycle-configuration file://resume-lifecycle.json --region "$AWS_REGION"

cat > trust-policy.json << 'EOF'
{ "Version": "2012-10-17", "Statement": [
  { "Effect": "Allow", "Principal": { "Service": "ec2.amazonaws.com" }, "Action": "sts:AssumeRole" }
] }
EOF

echo "== Uploader IAM role =="
aws iam create-role --role-name "$UPLOADER_ROLE_NAME" \
  --assume-role-policy-document file://trust-policy.json 2>/dev/null || echo "Role exists, skipping."

# Least privilege: the uploader writes only resume results and reads only its
# Gemini secret. It cannot read or list the S3 bucket or access other parameters.
cat > uploader-policy.json <<EOF
{ "Version": "2012-10-17", "Statement": [
  { "Effect": "Allow", "Action": ["s3:PutObject"],
    "Resource": "arn:aws:s3:::${BUCKET_NAME}/resumes/*" },
  { "Effect": "Allow", "Action": ["ssm:GetParameter"],
    "Resource": "${SSM_PARAM_ARN}" }
] }
EOF
aws iam put-role-policy --role-name "$UPLOADER_ROLE_NAME" \
  --policy-name "${UPLOADER_ROLE_NAME}-policy" --policy-document file://uploader-policy.json

aws iam create-instance-profile --instance-profile-name "$UPLOADER_PROFILE_NAME" 2>/dev/null || echo "Profile exists, skipping."

aws iam add-role-to-instance-profile --instance-profile-name "$UPLOADER_PROFILE_NAME" \
  --role-name "$UPLOADER_ROLE_NAME" 2>/dev/null || true

echo "== Viewer IAM role =="
aws iam create-role --role-name "$VIEWER_ROLE_NAME" \
  --assume-role-policy-document file://trust-policy.json 2>/dev/null || echo "Role exists, skipping."

# The viewer reads exact resume objects, but cannot list the bucket or upload.
# SNS permissions are scoped to the project's existing topic only.
cat > viewer-policy.json <<EOF
{ "Version": "2012-10-17", "Statement": [
  { "Effect": "Allow", "Action": ["s3:GetObject"],
    "Resource": "arn:aws:s3:::${BUCKET_NAME}/resumes/*" },
  { "Effect": "Allow", "Action": [
      "sns:Publish", "sns:Subscribe", "sns:ListSubscriptionsByTopic"
    ], "Resource": "${SNS_TOPIC_ARN}" }
] }
EOF
aws iam put-role-policy --role-name "$VIEWER_ROLE_NAME" \
  --policy-name "${VIEWER_ROLE_NAME}-policy" --policy-document file://viewer-policy.json

aws iam create-instance-profile --instance-profile-name "$VIEWER_PROFILE_NAME" 2>/dev/null || echo "Profile exists, skipping."

aws iam add-role-to-instance-profile --instance-profile-name "$VIEWER_PROFILE_NAME" \
  --role-name "$VIEWER_ROLE_NAME" 2>/dev/null || true

echo "Waiting 15s for IAM propagation..."
sleep 15

echo "== Preparing compressed user-data for each tier =="

# The source is larger than EC2's 16 KiB user-data limit. Compress first,
# then base64-encode. The instance reverses both steps when it starts.
UPLOADER_APP_JS_B64=$(gzip -9 -c uploader-app/app.js | base64 -w0)
UPLOADER_PKG_JSON_B64=$(base64 -w0 uploader-app/package.json)

cat > user-data-uploader.sh << EOF
#!/bin/bash
# Avoid full OS updates on every boot. A maintained AMI keeps the base OS patched.
dnf install -y nodejs22 nodejs22-npm gzip
mkdir -p /opt/app
printf '%s' '$UPLOADER_APP_JS_B64' | base64 -d | gunzip > /opt/app/app.js
echo '$UPLOADER_PKG_JSON_B64' | base64 -d > /opt/app/package.json
cd /opt/app
npm install --omit=dev --no-audit --no-fund

cat > /etc/systemd/system/uploader.service << 'SERVICE'
[Unit]
Description=Uploader App
After=network.target

[Service]
Environment=BUCKET_NAME=$BUCKET_NAME
Environment=AWS_REGION=$AWS_REGION
Environment=PORT=3000
Environment=VIEWER_PORT=$VIEWER_LISTENER_PORT
Environment=GEMINI_KEY_PARAM=$GEMINI_KEY_PARAM
Environment=GEMINI_MODEL=$GEMINI_MODEL
WorkingDirectory=/opt/app
ExecStart=/usr/bin/node /opt/app/app.js
Restart=always
RestartSec=3
User=ec2-user

[Install]
WantedBy=multi-user.target
SERVICE

chown -R ec2-user:ec2-user /opt/app
systemctl daemon-reload
systemctl enable uploader.service
systemctl start uploader.service
EOF

VIEWER_APP_JS_B64=$(gzip -9 -c viewer-app/app.js | base64 -w0)
VIEWER_PKG_JSON_B64=$(base64 -w0 viewer-app/package.json)

cat > user-data-viewer.sh << EOF
#!/bin/bash
# Avoid full OS updates on every boot. A maintained AMI keeps the base OS patched.
dnf install -y nodejs22 nodejs22-npm gzip
mkdir -p /opt/app
printf '%s' '$VIEWER_APP_JS_B64' | base64 -d | gunzip > /opt/app/app.js
echo '$VIEWER_PKG_JSON_B64' | base64 -d > /opt/app/package.json
cd /opt/app
npm install --omit=dev --no-audit --no-fund

cat > /etc/systemd/system/viewer.service << 'SERVICE'
[Unit]
Description=Viewer App
After=network.target

[Service]
Environment=BUCKET_NAME=$BUCKET_NAME
Environment=AWS_REGION=$AWS_REGION
Environment=PORT=3000
Environment=SNS_TOPIC_ARN=$SNS_TOPIC_ARN
WorkingDirectory=/opt/app
ExecStart=/usr/bin/node /opt/app/app.js
Restart=always
RestartSec=3
User=ec2-user

[Install]
WantedBy=multi-user.target
SERVICE

chown -R ec2-user:ec2-user /opt/app
systemctl daemon-reload
systemctl enable viewer.service
systemctl start viewer.service
EOF

# The AWS API accepts at most 16,384 bytes of raw user-data (before base64).
# Fail early instead of creating a launch template that cannot start.
for userdata in user-data-uploader.sh user-data-viewer.sh; do
  size=$(wc -c < "$userdata")
  echo "$userdata: $size bytes (limit: 16384)"
  if (( size > 16384 )); then
    echo "User-data too large: $userdata" >&2
    exit 1
  fi
done

echo "== Building launch template data =="

UPLOADER_USERDATA_B64=$(base64 -w0 user-data-uploader.sh)
VIEWER_USERDATA_B64=$(base64 -w0 user-data-viewer.sh)

cat > uploader-lt-data.json << EOF
{
  "ImageId": "$AMI_ID",
  "InstanceType": "$INSTANCE_TYPE",
  "KeyName": "$KEY_NAME",
  "SecurityGroupIds": [ "$APP_SECURITY_GROUP_ID" ],
  "IamInstanceProfile": { "Name": "$UPLOADER_PROFILE_NAME" },
  "UserData": "$UPLOADER_USERDATA_B64",
  "TagSpecifications": [
    { "ResourceType": "instance", "Tags": [{ "Key": "Name", "Value": "uploader-app" }] }
  ]
}
EOF

cat > viewer-lt-data.json << EOF
{
  "ImageId": "$AMI_ID",
  "InstanceType": "$INSTANCE_TYPE",
  "KeyName": "$KEY_NAME",
  "SecurityGroupIds": [ "$APP_SECURITY_GROUP_ID" ],
  "IamInstanceProfile": { "Name": "$VIEWER_PROFILE_NAME" },
  "UserData": "$VIEWER_USERDATA_B64",
  "TagSpecifications": [
    { "ResourceType": "instance", "Tags": [{ "Key": "Name", "Value": "viewer-app" }] }
  ]
}
EOF

echo "== Creating/updating launch templates =="

if aws ec2 describe-launch-templates \
  --launch-template-names "$UPLOADER_LT_NAME" \
  --region "$AWS_REGION" >/dev/null 2>&1; then

  echo "Template $UPLOADER_LT_NAME exists - publishing a new version"

  aws ec2 create-launch-template-version \
    --launch-template-name "$UPLOADER_LT_NAME" \
    --source-version 1 \
    --launch-template-data file://uploader-lt-data.json \
    --region "$AWS_REGION" > /dev/null
else
  aws ec2 create-launch-template \
    --launch-template-name "$UPLOADER_LT_NAME" \
    --launch-template-data file://uploader-lt-data.json \
    --region "$AWS_REGION" > /dev/null
fi

if aws ec2 describe-launch-templates \
  --launch-template-names "$VIEWER_LT_NAME" \
  --region "$AWS_REGION" >/dev/null 2>&1; then

  echo "Template $VIEWER_LT_NAME exists - publishing a new version"

  aws ec2 create-launch-template-version \
    --launch-template-name "$VIEWER_LT_NAME" \
    --source-version 1 \
    --launch-template-data file://viewer-lt-data.json \
    --region "$AWS_REGION" > /dev/null
else
  aws ec2 create-launch-template \
    --launch-template-name "$VIEWER_LT_NAME" \
    --launch-template-data file://viewer-lt-data.json \
    --region "$AWS_REGION" > /dev/null
fi


echo "== Looking up the default VPC and subnets in both AZs =="

VPC_ID=$(aws ec2 describe-vpcs \
  --filters "Name=isDefault,Values=true" \
  --query "Vpcs[0].VpcId" --output text --region "$AWS_REGION")

SUBNET_A=$(aws ec2 describe-subnets \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=availability-zone,Values=$AZ_A" \
  --query "Subnets[0].SubnetId" --output text --region "$AWS_REGION")

SUBNET_B=$(aws ec2 describe-subnets \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=availability-zone,Values=$AZ_B" \
  --query "Subnets[0].SubnetId" --output text --region "$AWS_REGION")

echo "VPC: $VPC_ID"
echo "Subnet A: $SUBNET_A"
echo "Subnet B: $SUBNET_B"

echo "== ALB security group =="

ALB_SECURITY_GROUP_ID=$(aws ec2 describe-security-groups \
  --filters "Name=group-name,Values=$ALB_SG_NAME" "Name=vpc-id,Values=$VPC_ID" \
  --query "SecurityGroups[0].GroupId" --output text --region "$AWS_REGION" 2>/dev/null)

if [[ -z "$ALB_SECURITY_GROUP_ID" || "$ALB_SECURITY_GROUP_ID" == "None" ]]; then
  ALB_SECURITY_GROUP_ID=$(aws ec2 create-security-group \
    --group-name "$ALB_SG_NAME" \
    --description "Allow inbound to the ALB on the app listener ports" \
    --vpc-id "$VPC_ID" \
    --query "GroupId" --output text --region "$AWS_REGION")

  aws ec2 authorize-security-group-ingress \
    --group-id "$ALB_SECURITY_GROUP_ID" \
    --protocol tcp --port "$UPLOADER_LISTENER_PORT" --cidr 0.0.0.0/0 \
    --region "$AWS_REGION" >/dev/null

  aws ec2 authorize-security-group-ingress \
    --group-id "$ALB_SECURITY_GROUP_ID" \
    --protocol tcp --port "$VIEWER_LISTENER_PORT" --cidr 0.0.0.0/0 \
    --region "$AWS_REGION" >/dev/null
else
  echo "ALB security group already exists, skipping."
fi

echo "ALB SG: $ALB_SECURITY_GROUP_ID"

echo "== Tightening the app security group to accept traffic from the ALB =="

aws ec2 revoke-security-group-ingress \
  --group-id "$APP_SECURITY_GROUP_ID" \
  --protocol tcp --port 3000 --cidr 0.0.0.0/0 \
  --region "$AWS_REGION" >/dev/null 2>&1 || true

aws ec2 authorize-security-group-ingress \
  --group-id "$APP_SECURITY_GROUP_ID" \
  --protocol tcp --port 3000 \
  --source-group "$ALB_SECURITY_GROUP_ID" \
  --region "$AWS_REGION" >/dev/null 2>&1 || true

echo "== Uploader target group =="

UPLOADER_TG_ARN=$(aws elbv2 describe-target-groups \
  --names "$UPLOADER_TG_NAME" \
  --query "TargetGroups[0].TargetGroupArn" \
  --output text --region "$AWS_REGION" 2>/dev/null || true)

if [[ -z "$UPLOADER_TG_ARN" || "$UPLOADER_TG_ARN" == "None" ]]; then
  UPLOADER_TG_ARN=$(aws elbv2 create-target-group \
    --name "$UPLOADER_TG_NAME" \
    --protocol HTTP \
    --port 3000 \
    --vpc-id "$VPC_ID" \
    --target-type instance \
    --health-check-protocol HTTP \
    --health-check-path / \
    --health-check-interval-seconds 10 \
    --health-check-timeout-seconds 5 \
    --healthy-threshold-count 2 \
    --unhealthy-threshold-count 2 \
    --region "$AWS_REGION" \
    --query "TargetGroups[0].TargetGroupArn" --output text)
else
  echo "Uploader target group already exists, skipping."
fi

echo "== Viewer target group =="

VIEWER_TG_ARN=$(aws elbv2 describe-target-groups \
  --names "$VIEWER_TG_NAME" \
  --query "TargetGroups[0].TargetGroupArn" \
  --output text --region "$AWS_REGION" 2>/dev/null || true)

if [[ -z "$VIEWER_TG_ARN" || "$VIEWER_TG_ARN" == "None" ]]; then
  VIEWER_TG_ARN=$(aws elbv2 create-target-group \
    --name "$VIEWER_TG_NAME" \
    --protocol HTTP \
    --port 3000 \
    --vpc-id "$VPC_ID" \
    --target-type instance \
    --health-check-protocol HTTP \
    --health-check-path / \
    --health-check-interval-seconds 10 \
    --health-check-timeout-seconds 5 \
    --healthy-threshold-count 2 \
    --unhealthy-threshold-count 2 \
    --region "$AWS_REGION" \
    --query "TargetGroups[0].TargetGroupArn" --output text)
else
  echo "Viewer target group already exists, skipping."
fi

echo "== Application Load Balancer =="

ALB_ARN=$(aws elbv2 describe-load-balancers \
  --names "$ALB_NAME" \
  --query "LoadBalancers[0].LoadBalancerArn" \
  --output text --region "$AWS_REGION" 2>/dev/null || true)

if [[ -z "$ALB_ARN" || "$ALB_ARN" == "None" ]]; then
  ALB_ARN=$(aws elbv2 create-load-balancer \
    --name "$ALB_NAME" \
    --subnets "$SUBNET_A" "$SUBNET_B" \
    --security-groups "$ALB_SECURITY_GROUP_ID" \
    --scheme internet-facing \
    --type application \
    --ip-address-type ipv4 \
    --region "$AWS_REGION" \
    --query "LoadBalancers[0].LoadBalancerArn" --output text)

  aws elbv2 wait load-balancer-available \
    --load-balancer-arns "$ALB_ARN" \
    --region "$AWS_REGION"
else
  echo "Load balancer already exists, skipping."
fi

echo "== ALB listeners =="

EXISTING_PORTS=$(aws elbv2 describe-listeners \
  --load-balancer-arn "$ALB_ARN" \
  --query "Listeners[].Port" --output text --region "$AWS_REGION")

if ! echo " $EXISTING_PORTS " | grep -qw "$UPLOADER_LISTENER_PORT"; then
  aws elbv2 create-listener \
    --load-balancer-arn "$ALB_ARN" \
    --protocol HTTP \
    --port "$UPLOADER_LISTENER_PORT" \
    --default-actions "Type=forward,TargetGroupArn=$UPLOADER_TG_ARN" \
    --region "$AWS_REGION" >/dev/null
else
  echo "Uploader listener already exists, skipping."
fi

if ! echo " $EXISTING_PORTS " | grep -qw "$VIEWER_LISTENER_PORT"; then
  aws elbv2 create-listener \
    --load-balancer-arn "$ALB_ARN" \
    --protocol HTTP \
    --port "$VIEWER_LISTENER_PORT" \
    --default-actions "Type=forward,TargetGroupArn=$VIEWER_TG_ARN" \
    --region "$AWS_REGION" >/dev/null
else
  echo "Viewer listener already exists, skipping."
fi

echo "== Uploader Auto Scaling Group =="

EXISTING_UPLOADER_ASG=$(aws autoscaling describe-auto-scaling-groups \
  --auto-scaling-group-names "$UPLOADER_ASG_NAME" \
  --query "AutoScalingGroups[0].AutoScalingGroupName" \
  --output text --region "$AWS_REGION" 2>/dev/null)

if [[ -z "$EXISTING_UPLOADER_ASG" || "$EXISTING_UPLOADER_ASG" == "None" ]]; then
  aws autoscaling create-auto-scaling-group \
    --auto-scaling-group-name "$UPLOADER_ASG_NAME" \
    --launch-template "LaunchTemplateName=$UPLOADER_LT_NAME,Version=\$Latest" \
    --min-size 1 --max-size 1 --desired-capacity 1 \
    --vpc-zone-identifier "$SUBNET_A,$SUBNET_B" \
    --target-group-arns "$UPLOADER_TG_ARN" \
    --health-check-type ELB \
    --health-check-grace-period 120 \
    --region "$AWS_REGION"
else
  echo "Uploader Auto Scaling Group already exists, skipping."
fi

echo "== Viewer Auto Scaling Group =="

EXISTING_VIEWER_ASG=$(aws autoscaling describe-auto-scaling-groups \
  --auto-scaling-group-names "$VIEWER_ASG_NAME" \
  --query "AutoScalingGroups[0].AutoScalingGroupName" \
  --output text --region "$AWS_REGION" 2>/dev/null)

if [[ -z "$EXISTING_VIEWER_ASG" || "$EXISTING_VIEWER_ASG" == "None" ]]; then
  aws autoscaling create-auto-scaling-group \
    --auto-scaling-group-name "$VIEWER_ASG_NAME" \
    --launch-template "LaunchTemplateName=$VIEWER_LT_NAME,Version=\$Latest" \
    --min-size 1 --max-size 1 --desired-capacity 1 \
    --vpc-zone-identifier "$SUBNET_A,$SUBNET_B" \
    --target-group-arns "$VIEWER_TG_ARN" \
    --health-check-type ELB \
    --health-check-grace-period 120 \
    --region "$AWS_REGION"
else
  echo "Viewer Auto Scaling Group already exists, skipping."
fi

echo "== Saving stack outputs =="

ALB_DNS_NAME=$(aws elbv2 describe-load-balancers \
  --load-balancer-arns "$ALB_ARN" \
  --query "LoadBalancers[0].DNSName" \
  --output text --region "$AWS_REGION")

cat > stack_outputs.env <<OUTPUTS
VPC_ID=$VPC_ID
SUBNET_A=$SUBNET_A
SUBNET_B=$SUBNET_B
ALB_SECURITY_GROUP_ID=$ALB_SECURITY_GROUP_ID
ALB_ARN=$ALB_ARN
ALB_DNS_NAME=$ALB_DNS_NAME
UPLOADER_TG_ARN=$UPLOADER_TG_ARN
VIEWER_TG_ARN=$VIEWER_TG_ARN
OUTPUTS

echo "== Deployment configuration complete =="
echo "Uploader: http://$ALB_DNS_NAME:$UPLOADER_LISTENER_PORT/"
echo "Viewer:   http://$ALB_DNS_NAME:$VIEWER_LISTENER_PORT/"
echo "Check both target groups for healthy instances before testing."
