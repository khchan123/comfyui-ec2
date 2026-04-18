#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
set -a; source "$SCRIPT_DIR/.env"; set +a
export AWS_PROFILE AWS_REGION

PREFIX="${PREFIX:-comfyui}"
INSTANCE_NAME="${PREFIX}-server"

INSTANCE_ID=$(aws --region "$AWS_REGION" ec2 describe-instances \
  --filters "Name=tag:Name,Values=$INSTANCE_NAME" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)

if [ "$INSTANCE_ID" = "None" ] || [ -z "$INSTANCE_ID" ]; then
  echo "No instance found with name '$INSTANCE_NAME'."
  exit 0
fi

read -p "Terminate instance $INSTANCE_ID ($INSTANCE_NAME) and delete all data? [y/N] " -r
if [[ ! "$REPLY" =~ ^[Yy]$ ]]; then
  echo "Aborted."
  exit 0
fi

SG_ID=$(aws --region "$AWS_REGION" ec2 describe-instances --instance-ids "$INSTANCE_ID" \
  --query 'Reservations[0].Instances[0].SecurityGroups[0].GroupId' --output text)

echo "Terminating $INSTANCE_ID..."
aws --region "$AWS_REGION" ec2 terminate-instances --instance-ids "$INSTANCE_ID" > /dev/null
aws --region "$AWS_REGION" ec2 wait instance-terminated --instance-ids "$INSTANCE_ID"

if [ -n "$SG_ID" ] && [ "$SG_ID" != "None" ]; then
  echo "Deleting security group $SG_ID..."
  aws --region "$AWS_REGION" ec2 delete-security-group --group-id "$SG_ID" 2>/dev/null || true
fi

ROLE_NAME="${PREFIX}-ec2-role"
PROFILE_NAME="${PREFIX}-ec2-profile"
if aws --region "$AWS_REGION" iam get-instance-profile --instance-profile-name "$PROFILE_NAME" &>/dev/null; then
  echo "Deleting instance profile $PROFILE_NAME..."
  aws --region "$AWS_REGION" iam remove-role-from-instance-profile \
    --instance-profile-name "$PROFILE_NAME" --role-name "$ROLE_NAME" 2>/dev/null || true
  aws --region "$AWS_REGION" iam delete-instance-profile \
    --instance-profile-name "$PROFILE_NAME" 2>/dev/null || true
fi
if aws --region "$AWS_REGION" iam get-role --role-name "$ROLE_NAME" &>/dev/null; then
  echo "Deleting IAM role $ROLE_NAME..."
  aws --region "$AWS_REGION" iam detach-role-policy \
    --role-name "$ROLE_NAME" \
    --policy-arn "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore" 2>/dev/null || true
  aws --region "$AWS_REGION" iam delete-role --role-name "$ROLE_NAME" 2>/dev/null || true
fi

echo "Done. All resources cleaned up."
