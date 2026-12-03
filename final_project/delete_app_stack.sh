#!/bin/bash
set -e
set -a
source .env
set +a

# Load resource IDs saved by the deployment script
if [[ -f stack_outputs.env ]]; then
  set -a
  source stack_outputs.env
  set +a
else
  echo "stack_outputs.env missing; looking up resources by name."

  ALB_ARN=$(aws elbv2 describe-load-balancers --names "$ALB_NAME" --query "LoadBalancers[0].LoadBalancerArn" --output text --region "$AWS_REGION" 2>/dev/null || true)
  UPLOADER_TG_ARN=$(aws elbv2 describe-target-groups --names "$UPLOADER_TG_NAME" --query "TargetGroups[0].TargetGroupArn" --output text --region "$AWS_REGION" 2>/dev/null || true)
  VIEWER_TG_ARN=$(aws elbv2 describe-target-groups --names "$VIEWER_TG_NAME" --query "TargetGroups[0].TargetGroupArn" --output text --region "$AWS_REGION" 2>/dev/null || true)
  ALB_SECURITY_GROUP_ID=$(aws ec2 describe-security-groups --filters "Name=group-name,Values=$ALB_SG_NAME" --query "SecurityGroups[0].GroupId" --output text --region "$AWS_REGION" 2>/dev/null || true)
fi



echo "== Deleting Auto Scaling Groups =="

aws autoscaling delete-auto-scaling-group \
  --auto-scaling-group-name "$UPLOADER_ASG_NAME" \
  --force-delete --region "$AWS_REGION" 2>/dev/null || true

aws autoscaling delete-auto-scaling-group \
  --auto-scaling-group-name "$VIEWER_ASG_NAME" \
  --force-delete --region "$AWS_REGION" 2>/dev/null || true

echo "== Waiting for Auto Scaling Groups to be deleted =="

for ASG_NAME in "$UPLOADER_ASG_NAME" "$VIEWER_ASG_NAME"; do
  for i in $(seq 1 60); do
    EXISTING=$(aws autoscaling describe-auto-scaling-groups \
      --auto-scaling-group-names "$ASG_NAME" \
      --query "AutoScalingGroups[0].AutoScalingGroupName" \
      --output text --region "$AWS_REGION")

    if [[ -z "$EXISTING" || "$EXISTING" == "None" ]]; then
      echo "$ASG_NAME deleted."
      break
    fi

    sleep 15
  done
done

echo "== Deleting the Application Load Balancer =="

aws elbv2 delete-load-balancer \
  --load-balancer-arn "$ALB_ARN" \
  --region "$AWS_REGION" 2>/dev/null || true

aws elbv2 wait load-balancers-deleted \
  --load-balancer-arns "$ALB_ARN" \
  --region "$AWS_REGION" 2>/dev/null || true

echo "== Deleting target groups =="

aws elbv2 delete-target-group \
  --target-group-arn "$UPLOADER_TG_ARN" \
  --region "$AWS_REGION" 2>/dev/null || true

aws elbv2 delete-target-group \
  --target-group-arn "$VIEWER_TG_ARN" \
  --region "$AWS_REGION" 2>/dev/null || true

echo "== Restoring the application security group =="

aws ec2 revoke-security-group-ingress \
  --group-id "$APP_SECURITY_GROUP_ID" \
  --protocol tcp --port 3000 \
  --source-group "$ALB_SECURITY_GROUP_ID" \
  --region "$AWS_REGION" 2>/dev/null || true

# Do not reopen port 3000 to the internet after removing the ALB.
# The old lab04 script restored public ingress; this project fails closed.

echo "== Deleting the ALB security group =="

aws ec2 delete-security-group \
  --group-id "$ALB_SECURITY_GROUP_ID" \
  --region "$AWS_REGION" 2>/dev/null || true

echo "== Deleting launch templates =="
aws ec2 delete-launch-template --launch-template-name "$UPLOADER_LT_NAME" --region "$AWS_REGION" 2>/dev/null || true
aws ec2 delete-launch-template --launch-template-name "$VIEWER_LT_NAME" --region "$AWS_REGION" 2>/dev/null || true

echo "== Removing IAM instance profiles and roles =="

aws iam remove-role-from-instance-profile \
    --instance-profile-name "$UPLOADER_PROFILE_NAME" \
    --role-name "$UPLOADER_ROLE_NAME" 2>/dev/null || true

aws iam delete-instance-profile \
    --instance-profile-name "$UPLOADER_PROFILE_NAME" 2>/dev/null || true

aws iam delete-role-policy \
    --role-name "$UPLOADER_ROLE_NAME" \
    --policy-name "${UPLOADER_ROLE_NAME}-policy" 2>/dev/null || true

aws iam delete-role \
    --role-name "$UPLOADER_ROLE_NAME" 2>/dev/null || true

aws iam remove-role-from-instance-profile \
    --instance-profile-name "$VIEWER_PROFILE_NAME" \
    --role-name "$VIEWER_ROLE_NAME" 2>/dev/null || true

aws iam delete-instance-profile \
    --instance-profile-name "$VIEWER_PROFILE_NAME" 2>/dev/null || true

aws iam delete-role-policy \
    --role-name "$VIEWER_ROLE_NAME" \
    --policy-name "${VIEWER_ROLE_NAME}-policy" 2>/dev/null || true

aws iam delete-role \
    --role-name "$VIEWER_ROLE_NAME" 2>/dev/null || true

echo "== Emptying and deleting S3 bucket =="
aws s3 rm "s3://$BUCKET_NAME" --recursive --region "$AWS_REGION" 2>/dev/null || true
aws s3api delete-bucket --bucket "$BUCKET_NAME" --region "$AWS_REGION" 2>/dev/null || true

echo "Cleanup complete."
