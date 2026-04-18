#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
set -a; source "$SCRIPT_DIR/.env"; set +a
export AWS_PROFILE AWS_REGION

PREFIX="${PREFIX:-comfyui}"
INSTANCE_NAME="${PREFIX}-server"
TAGS="Key=app,Value=comfyui-ec2 Key=app-prefix,Value=$PREFIX"

aws_cmd() { aws --region "$AWS_REGION" "$@"; }

INSTANCE_ID=$(aws_cmd ec2 describe-instances \
  --filters "Name=tag:Name,Values=$INSTANCE_NAME" "Name=instance-state-name,Values=running,stopped" \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)

if [ "$INSTANCE_ID" = "None" ] || [ -z "$INSTANCE_ID" ]; then
  echo "No instance found with name '$INSTANCE_NAME'."
  exit 1
fi

STATE=$(aws_cmd ec2 describe-instances --instance-ids "$INSTANCE_ID" \
  --query 'Reservations[0].Instances[0].State.Name' --output text)

AMI_NAME="${PREFIX}-ami-$(date +%Y%m%d-%H%M%S)"

echo "Instance: $INSTANCE_ID (state: $STATE)"
echo "Creating AMI: $AMI_NAME"

if [ "$STATE" = "running" ]; then
  echo "Instance is running — AMI will be created without reboot (live snapshot)."
  echo "For a fully consistent snapshot, stop the instance first with ./stop.sh"
  NO_REBOOT="--no-reboot"
else
  NO_REBOOT=""
fi

AMI_ID=$(aws_cmd ec2 create-image \
  --instance-id "$INSTANCE_ID" \
  --name "$AMI_NAME" \
  --description "ComfyUI with models pre-installed — created from $INSTANCE_ID" \
  $NO_REBOOT \
  --tag-specifications "ResourceType=image,Tags=[{Key=Name,Value=$AMI_NAME},{Key=app,Value=comfyui-ec2},{Key=app-prefix,Value=$PREFIX}]" \
  --query 'ImageId' --output text)

echo ""
echo "AMI creation started: $AMI_ID"
echo "Name: $AMI_NAME"
echo ""
echo "To check progress:  aws ec2 describe-images --image-ids $AMI_ID --region $AWS_REGION --profile $AWS_PROFILE --query 'Images[0].State' --output text"
echo ""
echo "Once available, set this in .env to skip all setup on next deploy:"
echo "  CUSTOM_AMI=$AMI_ID"
echo ""

read -p "Wait for AMI to become available? (can take 5-15 min) [y/N] " -r
if [[ "$REPLY" =~ ^[Yy]$ ]]; then
  echo "Waiting for AMI $AMI_ID to become available..."
  aws_cmd ec2 wait image-available --image-ids "$AMI_ID"
  echo "AMI $AMI_ID is now available."
fi
