#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
set -a; source "$SCRIPT_DIR/.env"; set +a
export AWS_PROFILE AWS_REGION

PREFIX="${PREFIX:-comfyui}"
INSTANCE_NAME="${PREFIX}-server"

INSTANCE_ID=$(aws --region "$AWS_REGION" ec2 describe-instances \
  --filters "Name=tag:Name,Values=$INSTANCE_NAME" "Name=instance-state-name,Values=running" \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)

if [ "$INSTANCE_ID" = "None" ] || [ -z "$INSTANCE_ID" ]; then
  echo "No running instance found with name '$INSTANCE_NAME'."
  exit 0
fi

echo "Stopping $INSTANCE_ID ($INSTANCE_NAME)..."
aws --region "$AWS_REGION" ec2 stop-instances --instance-ids "$INSTANCE_ID" > /dev/null
echo "Instance stopping. (EBS preserved, no charges for compute while stopped.)"
