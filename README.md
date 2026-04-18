# ComfyUI on EC2

Deploy [ComfyUI](https://github.com/comfyanonymous/ComfyUI) on an AWS EC2 GPU instance with pre-installed models and auto-stop idle protection.

## What you get

- **g6e.2xlarge** (NVIDIA L40S, 46 GB VRAM) in Tokyo (`ap-northeast-1`)
- Deep Learning Base AMI (NVIDIA driver + CUDA pre-installed, no reboot needed)
- Security group locked to your public IP (auto-detected)
- IAM role with SSM Session Manager access
- Auto-stop after 60 min idle (configurable)

### Pre-installed models

| Category | Model | Size |
|----------|-------|------|
| Image (T2I) | Z-Image-Turbo | ~5 GB |
| Image (Edit) | Flux.2 Dev + Turbo LoRA | ~69 GB |
| Image (Edit) | Qwen Image Edit 2509 + Lightning LoRA | ~17 GB |
| Video (T2V/I2V/IA2V) | LTX-2.3 22B FP8 | ~30 GB |
| Video (T2V/I2V) | Wan 2.2 14B FP8 + LightX2V LoRAs | ~64 GB |

### Pre-installed plugins

- [ComfyUI-Manager](https://github.com/Comfy-Org/ComfyUI-Manager) (pip, `--enable-manager`)
- [VideoHelperSuite](https://github.com/Kosinkadink/ComfyUI-VideoHelperSuite)
- [rgthree-comfy](https://github.com/rgthree/rgthree-comfy)
- [WAS Node Suite](https://github.com/WASasquatch/was-node-suite-comfyui)
- [Impact Pack](https://github.com/ltdrdata/ComfyUI-Impact-Pack)

## Quick start

```bash
cp .env.example .env    # edit AWS_PROFILE, KEY_NAME, SSH_KEY_PATH
./deploy.sh             # launches instance or starts existing one
```

First boot takes ~15-30 min (pip install + model downloads). Monitor progress:

```bash
ssh -i <key> ubuntu@<ip> tail -f /var/log/comfyui-setup.log
```

## Scripts

| Script | Purpose |
|--------|---------|
| `deploy.sh` | Launch a new instance or start an existing stopped one. Updates SG to your current IP. |
| `start.sh` | Start a stopped instance and update SG. |
| `stop.sh` | Stop the instance (preserves EBS, no compute charges). |
| `destroy.sh` | Terminate instance, delete SG, IAM role, and instance profile. |
| `snapshot.sh` | Create an AMI from the instance for faster future deploys. |

## Configuration

All config lives in `.env` (git-ignored). See `.env.example` for all options.

Toggle individual models on/off:

```bash
INSTALL_Z_IMAGE_TURBO=true
INSTALL_FLUX2_DEV=true
INSTALL_QWEN_EDIT=true
INSTALL_LTX23=true
INSTALL_WAN22_14B=true
```

## Faster re-deploys with AMI snapshots

After initial setup completes, snapshot the instance to skip model downloads next time:

```bash
./snapshot.sh           # creates AMI (takes 5-15 min)
```

## Architecture

```
deploy.sh
  ├── creates SG, IAM role, instance profile
  ├── finds latest Deep Learning AMI
  ├── injects .env values into userdata.sh
  └── launches EC2 with userdata

userdata.sh (runs on EC2 as root)
  ├── Phase 0: verify GPU, install system packages
  ├── Phase 1: clone ComfyUI, create venv, install plugins
  ├── Phase 2: parallel model downloads from HuggingFace
  └── start ComfyUI systemd service + idle timer
```

The phase system (`/var/lib/comfyui-setup-phase`) makes the setup resumable if an instance is rebooted mid-setup.
