#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# ── Load config ──────────────────────────────────────────────────────
if [ ! -f "$SCRIPT_DIR/.env" ]; then
  echo "ERROR: .env not found. Copy .env.example to .env and fill in values."
  exit 1
fi
set -a; source "$SCRIPT_DIR/.env"; set +a

AWS_PROFILE="${AWS_PROFILE:?Set AWS_PROFILE in .env}"
AWS_REGION="${AWS_REGION:-ap-northeast-1}"
INSTANCE_TYPE="${INSTANCE_TYPE:-g6e.2xlarge}"
KEY_NAME="${KEY_NAME:?Set KEY_NAME in .env}"
SSH_KEY_PATH="${SSH_KEY_PATH:?Set SSH_KEY_PATH in .env}"
EBS_SIZE_GB="${EBS_SIZE_GB:-500}"
EBS_IOPS="${EBS_IOPS:-3000}"
EBS_THROUGHPUT="${EBS_THROUGHPUT:-500}"
PREFIX="${PREFIX:-comfyui}"
INSTANCE_NAME="${PREFIX}-server"
SG_NAME="${PREFIX}-sg"
COMFYUI_PORT="${COMFYUI_PORT:-8188}"
IDLE_STOP_MINUTES="${IDLE_STOP_MINUTES:-60}"
INSTALL_Z_IMAGE_TURBO="${INSTALL_Z_IMAGE_TURBO:-true}"
INSTALL_FLUX2_DEV="${INSTALL_FLUX2_DEV:-true}"
INSTALL_QWEN_EDIT="${INSTALL_QWEN_EDIT:-true}"
INSTALL_LTX23="${INSTALL_LTX23:-true}"
INSTALL_WAN22_14B="${INSTALL_WAN22_14B:-true}"

SSH_KEY_PATH="${SSH_KEY_PATH/#\~/$HOME}"

export AWS_PROFILE AWS_REGION

TAGS="Key=app,Value=comfyui-ec2 Key=app-prefix,Value=$PREFIX"
TAGS_JSON="[{\"Key\":\"app\",\"Value\":\"comfyui-ec2\"},{\"Key\":\"app-prefix\",\"Value\":\"$PREFIX\"},{\"Key\":\"Name\",\"Value\":\"__NAME__\"}]"

# ── Helpers ──────────────────────────────────────────────────────────
aws_cmd() { aws --region "$AWS_REGION" "$@"; }

tag_filter() {
  aws_cmd ec2 describe-instances \
    --filters "Name=tag:Name,Values=$INSTANCE_NAME" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query 'Reservations[].Instances[0]' --output json
}

# ── Detect public IP ────────────────────────────────────────────────
if [ -z "${MY_IP:-}" ]; then
  MY_IP=$(curl -s https://checkip.amazonaws.com)
  echo "Auto-detected public IP: $MY_IP"
fi

# ── Check for existing instance ─────────────────────────────────────
EXISTING=$(tag_filter)
if [ "$EXISTING" != "[]" ] && [ "$EXISTING" != "null" ]; then
  INSTANCE_ID=$(echo "$EXISTING" | jq -r '.[0].InstanceId // empty')
  STATE=$(echo "$EXISTING" | jq -r '.[0].State.Name // empty')
  if [ -n "$INSTANCE_ID" ]; then
    echo "Found existing instance $INSTANCE_ID (state: $STATE)"
    if [ "$STATE" = "stopped" ]; then
      echo "Starting stopped instance..."
      aws_cmd ec2 start-instances --instance-ids "$INSTANCE_ID" > /dev/null
      aws_cmd ec2 wait instance-running --instance-ids "$INSTANCE_ID"
    fi
    # Update security group to current IP
    SG_ID=$(echo "$EXISTING" | jq -r '.[0].SecurityGroups[0].GroupId // empty')
    if [ -n "$SG_ID" ]; then
      echo "Updating security group $SG_ID to allow $MY_IP..."
      aws_cmd ec2 revoke-security-group-ingress --group-id "$SG_ID" \
        --ip-permissions "$(aws_cmd ec2 describe-security-groups --group-ids "$SG_ID" \
        --query 'SecurityGroups[0].IpPermissions' --output json)" 2>/dev/null || true
      aws_cmd ec2 authorize-security-group-ingress --group-id "$SG_ID" \
        --ip-permissions "IpProtocol=-1,IpRanges=[{CidrIp=$MY_IP/32,Description=my-ip}]" > /dev/null
    fi
    PUBLIC_IP=$(aws_cmd ec2 describe-instances --instance-ids "$INSTANCE_ID" \
      --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
    echo ""
    echo "=========================================="
    echo "  Instance:  $INSTANCE_ID"
    echo "  Public IP: $PUBLIC_IP"
    echo "  ComfyUI:   http://$PUBLIC_IP:$COMFYUI_PORT"
    echo "  SSH:       ssh -i $SSH_KEY_PATH ubuntu@$PUBLIC_IP"
    echo "=========================================="
    exit 0
  fi
fi

# ── Find latest Deep Learning AMI (NVIDIA driver + CUDA pre-installed) ─
echo "Looking up latest Deep Learning Base GPU AMI..."
AMI_ID=$(aws_cmd ec2 describe-images \
  --owners amazon \
  --filters "Name=name,Values=Deep Learning Base OSS Nvidia Driver GPU AMI (Ubuntu 22.04)*" \
            "Name=state,Values=available" \
  --query 'sort_by(Images, &CreationDate)[-1].ImageId' --output text)
echo "AMI: $AMI_ID"

# ── VPC / Subnet ────────────────────────────────────────────────────
echo "Finding default VPC..."
VPC_ID=$(aws_cmd ec2 describe-vpcs --filters "Name=is-default,Values=true" \
  --query 'Vpcs[0].VpcId' --output text)

SUBNET_ID=$(aws_cmd ec2 describe-subnets \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=default-for-az,Values=true" \
  --query 'Subnets[0].SubnetId' --output text)
echo "VPC: $VPC_ID  Subnet: $SUBNET_ID"

# ── Security group ──────────────────────────────────────────────────
SG_ID=$(aws_cmd ec2 describe-security-groups \
  --filters "Name=group-name,Values=$SG_NAME" "Name=vpc-id,Values=$VPC_ID" \
  --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || echo "None")

if [ "$SG_ID" = "None" ] || [ -z "$SG_ID" ]; then
  echo "Creating security group..."
  SG_ID=$(aws_cmd ec2 create-security-group \
    --group-name "$SG_NAME" \
    --description "$PREFIX - allow all from my IP only" \
    --vpc-id "$VPC_ID" \
    --query 'GroupId' --output text)
fi

aws_cmd ec2 create-tags --resources "$SG_ID" \
  --tags "Key=Name,Value=$SG_NAME" $TAGS > /dev/null

# Revoke existing rules, then add current IP (all traffic)
aws_cmd ec2 revoke-security-group-ingress --group-id "$SG_ID" \
  --ip-permissions "$(aws_cmd ec2 describe-security-groups --group-ids "$SG_ID" \
  --query 'SecurityGroups[0].IpPermissions' --output json)" 2>/dev/null || true

aws_cmd ec2 authorize-security-group-ingress --group-id "$SG_ID" \
  --ip-permissions "IpProtocol=-1,IpRanges=[{CidrIp=$MY_IP/32,Description=my-ip}]" > /dev/null
echo "Security group $SG_ID: all ports open to $MY_IP/32 only"

# ── IAM role + instance profile (SSM Session Manager) ───────────────
ROLE_NAME="${PREFIX}-ec2-role"
PROFILE_NAME="${PREFIX}-ec2-profile"

if ! aws_cmd iam get-role --role-name "$ROLE_NAME" &>/dev/null; then
  echo "Creating IAM role $ROLE_NAME..."
  aws_cmd iam create-role \
    --role-name "$ROLE_NAME" \
    --assume-role-policy-document '{
      "Version": "2012-10-17",
      "Statement": [{
        "Effect": "Allow",
        "Principal": {"Service": "ec2.amazonaws.com"},
        "Action": "sts:AssumeRole"
      }]
    }' \
    --tags "Key=Name,Value=$ROLE_NAME" "Key=app,Value=comfyui-ec2" "Key=app-prefix,Value=$PREFIX" > /dev/null
  aws_cmd iam attach-role-policy \
    --role-name "$ROLE_NAME" \
    --policy-arn "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
fi

if ! aws_cmd iam get-instance-profile --instance-profile-name "$PROFILE_NAME" &>/dev/null; then
  echo "Creating instance profile $PROFILE_NAME..."
  aws_cmd iam create-instance-profile --instance-profile-name "$PROFILE_NAME" \
    --tags "Key=Name,Value=$PROFILE_NAME" "Key=app,Value=comfyui-ec2" "Key=app-prefix,Value=$PREFIX" > /dev/null
  aws_cmd iam add-role-to-instance-profile \
    --instance-profile-name "$PROFILE_NAME" \
    --role-name "$ROLE_NAME"
  echo "Waiting for instance profile to propagate..."
  sleep 10
fi
echo "IAM role: $ROLE_NAME (SSM enabled)"

# ── Check key pair exists in AWS ─────────────────────────────────────
if ! aws_cmd ec2 describe-key-pairs --key-names "$KEY_NAME" &>/dev/null; then
  echo "ERROR: Key pair '$KEY_NAME' not found in $AWS_REGION."
  echo "Import it:  aws ec2 import-key-pair --key-name $KEY_NAME --public-key-material fileb://${SSH_KEY_PATH%.pem}.pub --region $AWS_REGION --profile $AWS_PROFILE"
  exit 1
fi

# ── Build userdata ───────────────────────────────────────────────────
USERDATA_FILE=$(mktemp /tmp/comfyui-userdata-XXXX.sh)
trap "rm -f $USERDATA_FILE" EXIT

cat > "$USERDATA_FILE" <<CONF
#!/bin/bash
# Injected config
export INSTALL_Z_IMAGE_TURBO="$INSTALL_Z_IMAGE_TURBO"
export INSTALL_FLUX2_DEV="$INSTALL_FLUX2_DEV"
export INSTALL_QWEN_EDIT="$INSTALL_QWEN_EDIT"
export INSTALL_LTX23="$INSTALL_LTX23"
export INSTALL_WAN22_14B="$INSTALL_WAN22_14B"
export COMFYUI_PORT="$COMFYUI_PORT"
export IDLE_STOP_MINUTES="$IDLE_STOP_MINUTES"

CONF
# Append the main userdata script (skip its shebang)
tail -n +2 "$SCRIPT_DIR/userdata.sh" >> "$USERDATA_FILE"

# ── Launch instance ──────────────────────────────────────────────────
INSTANCE_TAGS="${TAGS_JSON/__NAME__/$INSTANCE_NAME}"
echo "Launching $INSTANCE_TYPE instance..."
INSTANCE_ID=$(aws_cmd ec2 run-instances \
  --image-id "$AMI_ID" \
  --instance-type "$INSTANCE_TYPE" \
  --key-name "$KEY_NAME" \
  --subnet-id "$SUBNET_ID" \
  --security-group-ids "$SG_ID" \
  --associate-public-ip-address \
  --iam-instance-profile "Name=$PROFILE_NAME" \
  --block-device-mappings "[{\"DeviceName\":\"/dev/sda1\",\"Ebs\":{\"VolumeSize\":$EBS_SIZE_GB,\"VolumeType\":\"gp3\",\"Iops\":$EBS_IOPS,\"Throughput\":$EBS_THROUGHPUT,\"DeleteOnTermination\":true}}]" \
  --user-data "file://$USERDATA_FILE" \
  --tag-specifications "ResourceType=instance,Tags=$INSTANCE_TAGS" "ResourceType=volume,Tags=$INSTANCE_TAGS" \
  --query 'Instances[0].InstanceId' --output text)

echo "Instance launched: $INSTANCE_ID"
echo "Waiting for instance to be running..."
aws_cmd ec2 wait instance-running --instance-ids "$INSTANCE_ID"

PUBLIC_IP=$(aws_cmd ec2 describe-instances --instance-ids "$INSTANCE_ID" \
  --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)

echo ""
echo "=========================================="
echo "  Instance:  $INSTANCE_ID"
echo "  Public IP: $PUBLIC_IP"
echo "  ComfyUI:   http://$PUBLIC_IP:$COMFYUI_PORT"
echo "  SSH:       ssh -i $SSH_KEY_PATH ubuntu@$PUBLIC_IP"
echo "  Logs:      ssh -i $SSH_KEY_PATH ubuntu@$PUBLIC_IP tail -f /var/log/comfyui-setup.log"
echo "  SSM:       aws ssm start-session --target $INSTANCE_ID --region $AWS_REGION --profile $AWS_PROFILE"
echo "=========================================="
echo ""
echo "NOTE: First boot takes ~10-20 min (pip install + model downloads)."
echo "      NVIDIA driver is pre-installed — no reboot needed."
echo "      Monitor progress:  ssh -i $SSH_KEY_PATH ubuntu@$PUBLIC_IP tail -f /var/log/comfyui-setup.log"
