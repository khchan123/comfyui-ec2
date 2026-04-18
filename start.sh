#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
set -a; source "$SCRIPT_DIR/.env"; set +a
export AWS_PROFILE AWS_REGION

PREFIX="${PREFIX:-comfyui}"
INSTANCE_NAME="${PREFIX}-server"

INSTANCE_ID=$(aws --region "$AWS_REGION" ec2 describe-instances \
  --filters "Name=tag:Name,Values=$INSTANCE_NAME" "Name=instance-state-name,Values=stopped" \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)

if [ "$INSTANCE_ID" = "None" ] || [ -z "$INSTANCE_ID" ]; then
  echo "No stopped instance found with name '$INSTANCE_NAME'."
  exit 0
fi

echo "Starting $INSTANCE_ID ($INSTANCE_NAME)..."
aws --region "$AWS_REGION" ec2 start-instances --instance-ids "$INSTANCE_ID" > /dev/null
aws --region "$AWS_REGION" ec2 wait instance-running --instance-ids "$INSTANCE_ID"

# Update security group to current IP
if [ -z "${MY_IP:-}" ]; then
  MY_IP=$(curl -s https://checkip.amazonaws.com)
fi

SG_ID=$(aws --region "$AWS_REGION" ec2 describe-instances --instance-ids "$INSTANCE_ID" \
  --query 'Reservations[0].Instances[0].SecurityGroups[0].GroupId' --output text)
aws --region "$AWS_REGION" ec2 revoke-security-group-ingress --group-id "$SG_ID" \
  --ip-permissions "$(aws --region "$AWS_REGION" ec2 describe-security-groups --group-ids "$SG_ID" \
  --query 'SecurityGroups[0].IpPermissions' --output json)" 2>/dev/null || true
aws --region "$AWS_REGION" ec2 authorize-security-group-ingress --group-id "$SG_ID" \
  --ip-permissions "IpProtocol=-1,IpRanges=[{CidrIp=$MY_IP/32,Description=my-ip}]" > /dev/null

PUBLIC_IP=$(aws --region "$AWS_REGION" ec2 describe-instances --instance-ids "$INSTANCE_ID" \
  --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)

SSH_KEY_PATH="${SSH_KEY_PATH/#\~/$HOME}"
echo ""
echo "=========================================="
echo "  Instance:  $INSTANCE_ID ($INSTANCE_NAME)"
echo "  Public IP: $PUBLIC_IP"
echo "  ComfyUI:   http://$PUBLIC_IP:${COMFYUI_PORT:-8188}"
echo "  SSH:       ssh -i $SSH_KEY_PATH ubuntu@$PUBLIC_IP"
echo "  SG updated to allow $MY_IP"
echo "=========================================="
