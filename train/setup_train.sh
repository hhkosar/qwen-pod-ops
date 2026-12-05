#!/usr/bin/env bash
# Pod-side training environment for Qwen-Image 2.1 LoRA work.
#
# Installs ai-toolkit and prefetches the three weight files (~16 GB), so the
# training run does not sit waiting for them afterwards. Training itself is
# started separately, once the dataset has been uploaded over scp.
#
# The caller redirects stdout to /workspace/setup_train.log; the last line is
# "=== hazir".
set -uo pipefail

WORK=${WORK:-/workspace/ai-toolkit}
PY=$(command -v python || command -v python3)
log() { echo "[$(date -u +%H:%M:%S)] $*"; }

log "vram: $(nvidia-smi --query-gpu=memory.total --format=csv,noheader 2>/dev/null | head -1)"

# ---------------------------------------------------------------- ai-toolkit
if [ ! -d "$WORK/.git" ]; then
  log "cloning ai-toolkit"
  git clone --depth 1 https://github.com/ostris/ai-toolkit.git "$WORK" || { log "clone failed"; exit 1; }
fi
cd "$WORK" || exit 1

if [ ! -f .aitk_installed ]; then
  log "installing dependencies"
  TORCH=$("$PY" -c 'import torch;print(torch.__version__.split("+")[0])' 2>/dev/null)
  printf 'torch==%s\ntorchvision\ntorchaudio\n' "$TORCH" > /tmp/constraints.txt
  log "torch kept at ${TORCH:-unknown}"
  if ! "$PY" -m pip install -q --no-input -c /tmp/constraints.txt -r requirements.txt; then
    log "full requirements failed, trying the training subset"
    "$PY" -m pip install -q --no-input -c /tmp/constraints.txt \
      torchao safetensors "transformers==5.5.3" lycoris-lora flatten_json pyyaml oyaml \
      einops accelerate toml "albumentations==1.4.15" "albucore==0.0.16" pydantic \
      omegaconf open_clip_torch "timm==1.0.22" prodigyopt python-dotenv bitsandbytes \
      hf_transfer "optimum-quanto==0.2.4" sentencepiece "huggingface_hub==1.23.0" \
      "peft==0.18.1" kornia pillow numpy \
      "git+https://github.com/huggingface/diffusers.git" || { log "install failed"; exit 1; }
  fi
  touch .aitk_installed
fi

# -------------------------------------------------------------------- weights
log "prefetching weights (~16 GB)"
"$PY" - <<'PY' || { log "prefetch failed"; exit 1; }
from huggingface_hub import snapshot_download

COMFY = "Comfy-Org/Qwen-Image-2.1"
for f in (
    "diffusion_models/qwen_image_2.1_int8_convrot.safetensors",
    "text_encoders/qwen3vl_8b_int8_convrot.safetensors",
    "vae/qwen_image_2.1_vae_bf16.safetensors",
):
    print("fetch", f, flush=True)
    snapshot_download(COMFY, allow_patterns=[f])

print("fetch configs", flush=True)
snapshot_download("Qwen/Qwen-Image-2.1", allow_patterns=[
    "model_index.json",
    "processor/*",
    "transformer/config.json",
    "text_encoder/config.json",
    "vae/config.json",
])
print("weights ready", flush=True)
PY

touch /workspace/.train_env_ready
log "=== hazir"
