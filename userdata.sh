#!/bin/bash
set -euo pipefail
exec > >(tee /var/log/comfyui-setup.log) 2>&1

echo "=== ComfyUI Setup Started at $(date) ==="

# Config — overwritten by deploy.sh when generating userdata
INSTALL_Z_IMAGE_TURBO="${INSTALL_Z_IMAGE_TURBO:-true}"
INSTALL_FLUX2_DEV="${INSTALL_FLUX2_DEV:-true}"
INSTALL_QWEN_EDIT="${INSTALL_QWEN_EDIT:-true}"
INSTALL_LTX23="${INSTALL_LTX23:-true}"
INSTALL_WAN22_14B="${INSTALL_WAN22_14B:-true}"
COMFYUI_PORT="${COMFYUI_PORT:-8188}"
IDLE_STOP_MINUTES="${IDLE_STOP_MINUTES:-60}"

export DEBIAN_FRONTEND=noninteractive
COMFY_DIR=/home/ubuntu/ComfyUI
SETUP_MARKER=/var/lib/comfyui-setup-phase

phase() { cat "$SETUP_MARKER" 2>/dev/null || echo "0"; }
set_phase() { echo "$1" > "$SETUP_MARKER"; }

# ── Phase 0: Verify GPU + install system packages ───────────────────
if [ "$(phase)" -lt 1 ]; then
  echo "Waiting for NVIDIA driver..."
  for i in $(seq 1 30); do
    nvidia-smi &>/dev/null && break
    sleep 5
  done
  echo "GPU: $(nvidia-smi --query-gpu=name,driver_version --format=csv,noheader)"

  apt-get update
  apt-get install -y git wget curl python3.11 python3.11-venv python3.11-dev python3-pip ffmpeg jq sysstat

  set_phase 1
fi

# ── Phase 1: ComfyUI + custom nodes ─────────────────────────────────
if [ "$(phase)" -lt 2 ]; then
  if [ ! -d "$COMFY_DIR" ]; then
    sudo -u ubuntu git clone https://github.com/comfyanonymous/ComfyUI.git "$COMFY_DIR"
  fi

  cd "$COMFY_DIR"
  sudo -u ubuntu python3.11 -m venv venv
  sudo -u ubuntu bash -c "source venv/bin/activate && \
    pip install --upgrade pip && \
    pip install torch torchvision torchaudio --index-url https://download.pytorch.org/whl/cu124 && \
    pip install -r requirements.txt && \
    pip install -U --pre comfyui-manager"

  # Video Helper Suite (video output nodes)
  if [ ! -d "$COMFY_DIR/custom_nodes/ComfyUI-VideoHelperSuite" ]; then
    sudo -u ubuntu git clone https://github.com/Kosinkadink/ComfyUI-VideoHelperSuite.git \
      "$COMFY_DIR/custom_nodes/ComfyUI-VideoHelperSuite"
    sudo -u ubuntu bash -c "source $COMFY_DIR/venv/bin/activate && \
      pip install -r $COMFY_DIR/custom_nodes/ComfyUI-VideoHelperSuite/requirements.txt"
  fi

  # rgthree — workflow UX improvements (reroute, bookmark, mute/bypass groups)
  if [ ! -d "$COMFY_DIR/custom_nodes/rgthree-comfy" ]; then
    sudo -u ubuntu git clone https://github.com/rgthree/rgthree-comfy.git \
      "$COMFY_DIR/custom_nodes/rgthree-comfy"
  fi

  # WAS Node Suite — image processing, text tools, utilities
  if [ ! -d "$COMFY_DIR/custom_nodes/was-node-suite-comfyui" ]; then
    sudo -u ubuntu git clone https://github.com/WASasquatch/was-node-suite-comfyui.git \
      "$COMFY_DIR/custom_nodes/was-node-suite-comfyui"
    sudo -u ubuntu bash -c "source $COMFY_DIR/venv/bin/activate && \
      pip install -r $COMFY_DIR/custom_nodes/was-node-suite-comfyui/requirements.txt"
  fi

  # Impact Pack — detection, segmentation, inpainting helpers
  if [ ! -d "$COMFY_DIR/custom_nodes/ComfyUI-Impact-Pack" ]; then
    sudo -u ubuntu git clone https://github.com/ltdrdata/ComfyUI-Impact-Pack.git \
      "$COMFY_DIR/custom_nodes/ComfyUI-Impact-Pack"
    sudo -u ubuntu bash -c "source $COMFY_DIR/venv/bin/activate && \
      pip install -r $COMFY_DIR/custom_nodes/ComfyUI-Impact-Pack/requirements.txt"
  fi

  set_phase 2
fi

# ── Phase 2: Download models ────────────────────────────────────────
if [ "$(phase)" -lt 3 ]; then
  sudo -u ubuntu mkdir -p "$COMFY_DIR/models"/{diffusion_models,clip,text_encoders,vae,checkpoints,loras,controlnet,upscale_models,clip_vision,latent_upscale_models}

  DL_FAIL_LOG=$(mktemp /tmp/dl-failures-XXXX.log)
  DL_PIDS=()

  dl() {
    local dest="$1" url="$2" rename="${3:-}"
    local fname="${rename:-${url##*/}}"
    if [ -f "$dest/$fname" ]; then
      echo "  Already exists: $dest/$fname"
      return 0
    fi
    echo "  Downloading $fname..."
    (
      local rc=0
      if [ -n "$rename" ]; then
        sudo -u ubuntu wget -q -c -O "$dest/$rename" "$url" || rc=$?
      else
        sudo -u ubuntu wget -q -c -P "$dest" "$url" || rc=$?
      fi
      if [ "$rc" -ne 0 ]; then
        echo "  ERROR: failed to download $fname (exit $rc)"
        rm -f "$dest/$fname"
        echo "$fname" >> "$DL_FAIL_LOG"
      fi
    ) &
    DL_PIDS+=($!)
  }

  dl_wait() {
    local label="$1"
    if [ ${#DL_PIDS[@]} -eq 0 ]; then return 0; fi
    echo "  Waiting for $label downloads (${#DL_PIDS[@]} parallel)..."
    for pid in "${DL_PIDS[@]}"; do wait "$pid" 2>/dev/null || true; done
    DL_PIDS=()
  }

  HF="https://huggingface.co"

  # ── IMAGE: Z-Image-Turbo  (~5GB download) ──────────────────────────
  if [ "$INSTALL_Z_IMAGE_TURBO" = "true" ]; then
    echo "=== Z-Image-Turbo (Text to Image) ==="
    dl "$COMFY_DIR/models/diffusion_models" \
      "$HF/Comfy-Org/z_image_turbo/resolve/main/split_files/diffusion_models/z_image_turbo_bf16.safetensors"
    dl "$COMFY_DIR/models/text_encoders" \
      "$HF/Comfy-Org/z_image_turbo/resolve/main/split_files/text_encoders/qwen_3_4b.safetensors"
    dl "$COMFY_DIR/models/vae" \
      "$HF/Comfy-Org/z_image_turbo/resolve/main/split_files/vae/ae.safetensors"
  fi

  # ── IMAGE: Flux.2 Dev  (~69GB download) ─────────────────────────────
  if [ "$INSTALL_FLUX2_DEV" = "true" ]; then
    echo "=== Flux.2 Dev (Image Edit) ==="
    dl "$COMFY_DIR/models/diffusion_models" \
      "$HF/Comfy-Org/flux2-dev/resolve/main/split_files/diffusion_models/flux2_dev_fp8mixed.safetensors"
    dl "$COMFY_DIR/models/text_encoders" \
      "$HF/Comfy-Org/flux2-dev/resolve/main/split_files/text_encoders/mistral_3_small_flux2_bf16.safetensors"
    dl "$COMFY_DIR/models/vae" \
      "$HF/black-forest-labs/FLUX.2-small-decoder/resolve/main/full_encoder_small_decoder.safetensors"
    dl "$COMFY_DIR/models/loras" \
      "$HF/ByteZSzn/Flux.2-Turbo-ComfyUI/resolve/main/Flux_2-Turbo-LoRA_comfyui.safetensors"
  fi

  # ── IMAGE: Qwen Image Edit 2509  (~17GB download) ──────────────────
  if [ "$INSTALL_QWEN_EDIT" = "true" ]; then
    echo "=== Qwen Image Edit 2509 ==="
    dl "$COMFY_DIR/models/diffusion_models" \
      "$HF/Comfy-Org/Qwen-Image-Edit_ComfyUI/resolve/main/split_files/diffusion_models/qwen_image_edit_2509_fp8_e4m3fn.safetensors"
    dl "$COMFY_DIR/models/text_encoders" \
      "$HF/Comfy-Org/Qwen-Image_ComfyUI/resolve/main/split_files/text_encoders/qwen_2.5_vl_7b_fp8_scaled.safetensors"
    dl "$COMFY_DIR/models/vae" \
      "$HF/Comfy-Org/Qwen-Image_ComfyUI/resolve/main/split_files/vae/qwen_image_vae.safetensors"
    dl "$COMFY_DIR/models/loras" \
      "$HF/lightx2v/Qwen-Image-Lightning/resolve/main/Qwen-Image-Edit-2509/Qwen-Image-Edit-2509-Lightning-4steps-V1.0-bf16.safetensors"
  fi

  dl_wait "image model"

  # ── VIDEO: LTX-2.3 22B  (~30GB download) ───────────────────────────
  if [ "$INSTALL_LTX23" = "true" ]; then
    echo "=== LTX-2.3 22B (T2V / I2V / IA2V) ==="
    dl "$COMFY_DIR/models/checkpoints" \
      "$HF/Lightricks/LTX-2.3-fp8/resolve/main/ltx-2.3-22b-dev-fp8.safetensors"
    dl "$COMFY_DIR/models/loras" \
      "$HF/Lightricks/LTX-2.3/resolve/main/ltx-2.3-22b-distilled-lora-384.safetensors"
    dl "$COMFY_DIR/models/latent_upscale_models" \
      "$HF/Lightricks/LTX-2.3/resolve/main/ltx-2.3-spatial-upscaler-x2-1.1.safetensors"
    dl "$COMFY_DIR/models/text_encoders" \
      "$HF/Comfy-Org/ltx-2/resolve/main/split_files/text_encoders/gemma_3_12B_it_fp4_mixed.safetensors"
    dl "$COMFY_DIR/models/loras" \
      "$HF/Comfy-Org/ltx-2/resolve/main/split_files/loras/gemma-3-12b-it-abliterated_lora_rank64_bf16.safetensors"
  fi

  # ── VIDEO: Wan 2.2 14B T2V + I2V  (~64GB download) ─────────────────
  if [ "$INSTALL_WAN22_14B" = "true" ]; then
    echo "=== Wan 2.2 14B T2V + I2V (Video) ==="
    # T2V diffusion models
    dl "$COMFY_DIR/models/diffusion_models" \
      "$HF/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/diffusion_models/wan2.2_t2v_high_noise_14B_fp8_scaled.safetensors"
    dl "$COMFY_DIR/models/diffusion_models" \
      "$HF/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/diffusion_models/wan2.2_t2v_low_noise_14B_fp8_scaled.safetensors"
    # I2V diffusion models
    dl "$COMFY_DIR/models/diffusion_models" \
      "$HF/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/diffusion_models/wan2.2_i2v_high_noise_14B_fp8_scaled.safetensors"
    dl "$COMFY_DIR/models/diffusion_models" \
      "$HF/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/diffusion_models/wan2.2_i2v_low_noise_14B_fp8_scaled.safetensors"
    # T2V LoRAs (LightX2V 4-step acceleration)
    dl "$COMFY_DIR/models/loras" \
      "$HF/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/loras/wan2.2_t2v_lightx2v_4steps_lora_v1.1_high_noise.safetensors"
    dl "$COMFY_DIR/models/loras" \
      "$HF/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/loras/wan2.2_t2v_lightx2v_4steps_lora_v1.1_low_noise.safetensors"
    # I2V LoRAs (LightX2V 4-step acceleration)
    dl "$COMFY_DIR/models/loras" \
      "$HF/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/loras/wan2.2_i2v_lightx2v_4steps_lora_v1_high_noise.safetensors"
    dl "$COMFY_DIR/models/loras" \
      "$HF/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/loras/wan2.2_i2v_lightx2v_4steps_lora_v1_low_noise.safetensors"
    # Shared text encoder + VAE
    dl "$COMFY_DIR/models/text_encoders" \
      "$HF/Comfy-Org/Wan_2.1_ComfyUI_repackaged/resolve/main/split_files/text_encoders/umt5_xxl_fp8_e4m3fn_scaled.safetensors"
    dl "$COMFY_DIR/models/vae" \
      "$HF/Comfy-Org/Wan_2.2_ComfyUI_Repackaged/resolve/main/split_files/vae/wan_2.1_vae.safetensors"
  fi

  dl_wait "all model"

  DL_FAILURES=$(wc -l < "$DL_FAIL_LOG" 2>/dev/null || echo 0)
  if [ "$DL_FAILURES" -gt 0 ]; then
    echo "WARNING: $DL_FAILURES download(s) failed:"
    cat "$DL_FAIL_LOG"
    echo "Re-run userdata or download manually."
  fi
  rm -f "$DL_FAIL_LOG"

  set_phase 3
fi

# ── ComfyUI systemd service ─────────────────────────────────────────
cat > /etc/systemd/system/comfyui.service <<EOF
[Unit]
Description=ComfyUI Server
After=network.target

[Service]
Type=simple
User=ubuntu
WorkingDirectory=$COMFY_DIR
Environment=PATH=$COMFY_DIR/venv/bin:/usr/local/cuda/bin:/usr/bin:/bin
ExecStart=$COMFY_DIR/venv/bin/python main.py --listen 0.0.0.0 --port $COMFYUI_PORT --preview-method auto --enable-manager
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF

# ── ComfyUI-Manager security config (allow model downloads from UI) ─
sudo -u ubuntu mkdir -p "$COMFY_DIR/user/__manager"
cat > "$COMFY_DIR/user/__manager/config.ini" <<MGRCFG
[default]
security_level = weak
network_mode = public
MGRCFG
chown ubuntu:ubuntu "$COMFY_DIR/user/__manager/config.ini"

systemctl daemon-reload
systemctl enable comfyui
systemctl start comfyui

# ── Idle auto-stop (checks connections + CPU usage) ──────────────────
if [ "$IDLE_STOP_MINUTES" -gt 0 ] 2>/dev/null; then
  cat > /usr/local/bin/idle-shutdown.sh <<IDLEOF
#!/bin/bash
IDLE_LIMIT_SECONDS=$(($IDLE_STOP_MINUTES * 60))
COMFYUI_PORT=$COMFYUI_PORT
COUNTER_FILE=/tmp/idle-counter
CPU_THRESHOLD=15

CPU_IDLE=\$(top -bn1 | grep "Cpu(s)" | awk '{print \$8}' | cut -d. -f1)
CPU_USED=\$((100 - CPU_IDLE))
HAS_CONN=false
ss -tn | grep -q ":\${COMFYUI_PORT}.*ESTAB" && HAS_CONN=true

if [ "\$HAS_CONN" = "false" ] && [ "\$CPU_USED" -lt "\$CPU_THRESHOLD" ]; then
  CURRENT=\$(cat "\$COUNTER_FILE" 2>/dev/null || echo 0)
  CURRENT=\$((CURRENT + 60))
  echo "\$CURRENT" > "\$COUNTER_FILE"
  if [ "\$CURRENT" -ge "\$IDLE_LIMIT_SECONDS" ]; then
    logger "ComfyUI idle for $IDLE_STOP_MINUTES min (no connections, CPU \${CPU_USED}%) — stopping instance"
    shutdown -h now
  fi
else
  echo 0 > "\$COUNTER_FILE"
fi
IDLEOF
  chmod +x /usr/local/bin/idle-shutdown.sh

  cat > /etc/systemd/system/comfyui-idle.service <<EOF
[Unit]
Description=Check ComfyUI idle and auto-stop

[Service]
Type=oneshot
ExecStart=/usr/local/bin/idle-shutdown.sh
EOF

  cat > /etc/systemd/system/comfyui-idle.timer <<EOF
[Unit]
Description=Run idle check every minute

[Timer]
OnBootSec=5min
OnUnitActiveSec=1min

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload
  systemctl enable comfyui-idle.timer
  systemctl start comfyui-idle.timer
fi

rm -f "$SETUP_MARKER"
echo "=== ComfyUI Setup Complete at $(date) ==="
echo "Access at http://<public-ip>:$COMFYUI_PORT"
