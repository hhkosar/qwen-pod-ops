#!/usr/bin/env bash
# Qwen-Image 2.1 character LoRA trainer for one RunPod GPU (24 GB is enough).
#
#   bash train_lora.sh            # every folder under $DATASET_DIR
#   bash train_lora.sh ece        # one character
#
# The dataset is one folder per subject: images plus a .txt caption each
# (see build_dataset.py). Output lands in $OUT_DIR/<name>/ and the log gets
# "=== bitti <char>" per finished subject and "=== hepsi bitti" at the end.
set -uo pipefail

DATASET_DIR=${DATASET_DIR:-/workspace/dataset}
OUT_DIR=${OUT_DIR:-/workspace/lora}
WORK=${WORK:-/workspace/ai-toolkit}
STEPS=${STEPS:-1600}
LR=${LR:-1e-4}
DIM=${DIM:-16}
WANT=${1:-all}

log() { echo "[$(date -u +%H:%M:%S)] $*"; }

mkdir -p "$OUT_DIR" || exit 1

# ---------------------------------------------------------------- vram profile
VRAM=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -1 | tr -d ' ')
VRAM=${VRAM:-0}
# The DiT is 6.75 GB at int8 and the text encoder is unloaded once the captions
# are cached, so 24 GB has room. Offloading only trims the last few GB.
if   [ "$VRAM" -ge 27000 ]; then OFF=0;    RES='[512, 768, 1024]'
elif [ "$VRAM" -ge 20000 ]; then OFF=0.20; RES='[512, 768, 1024]'
else                             OFF=0.50; RES='[512, 768]'
fi
log "gpu ${VRAM} MB -> offload ${OFF}, resolutions ${RES}"

# ------------------------------------------------------------------- toolkit
if [ ! -d "$WORK/.git" ]; then
  log "cloning ai-toolkit"
  git clone --depth 1 https://github.com/ostris/ai-toolkit.git "$WORK" || exit 1
fi
cd "$WORK" || exit 1

if [ ! -f .aitk_installed ]; then
  log "installing dependencies"
  TORCH=$(python -c 'import torch;print(torch.__version__.split("+")[0])' 2>/dev/null)
  printf 'torch==%s\ntorchvision\ntorchaudio\n' "$TORCH" > /tmp/constraints.txt
  log "torch kept at ${TORCH}"
  if ! python -m pip install -q --no-input -c /tmp/constraints.txt -r requirements.txt; then
    log "full requirements failed, trying the training subset"
    python -m pip install -q --no-input -c /tmp/constraints.txt \
      torchao safetensors "transformers==5.5.3" lycoris-lora flatten_json pyyaml oyaml \
      einops accelerate toml "albumentations==1.4.15" "albucore==0.0.16" pydantic \
      omegaconf open_clip_torch "timm==1.0.22" prodigyopt python-dotenv bitsandbytes \
      hf_transfer "optimum-quanto==0.2.4" sentencepiece "huggingface_hub==1.23.0" \
      "peft==0.18.1" kornia pillow numpy \
      "git+https://github.com/huggingface/diffusers.git" || { log "install failed"; exit 1; }
  fi
  touch .aitk_installed
fi

# ---------------------------------------------------------------------- config
mkdir -p config

make_cfg() {
  local char="$1" prompt="$2"
  cat > "config/train_${char}.yaml" <<YAML
---
job: extension
config:
  name: "qwen21_${char}"
  process:
    - type: 'sd_trainer'
      training_folder: "${OUT_DIR}"
      device: cuda:0
      network:
        type: "lora"
        linear: ${DIM}
        linear_alpha: ${DIM}
      save:
        dtype: bf16
        save_every: 200
        max_step_saves_to_keep: 3
      datasets:
        - folder_path: "${DATASET_DIR}/${char}"
          caption_ext: "txt"
          caption_dropout_rate: 0.05
          shuffle_tokens: false
          cache_latents_to_disk: true
          resolution: ${RES}
      train:
        batch_size: 1
        cache_text_embeddings: true
        steps: ${STEPS}
        gradient_accumulation: 2
        train_unet: true
        train_text_encoder: false
        gradient_checkpointing: true
        noise_scheduler: "flowmatch"
        optimizer: "adamw8bit"
        lr: ${LR}
        dtype: bf16
      model:
        name_or_path: "Comfy-Org/Qwen-Image-2.1"
        arch: "qwen_image_2"
        quantize: true
        qtype: "convrot8"
        quantize_te: true
        qtype_te: "convrot8"
        low_vram: false
        layer_offloading: $([ "$OFF" = "0" ] && echo false || echo true)
        layer_offloading_transformer_percent: ${OFF}
        layer_offloading_text_encoder_percent: 0.5
      sample:
        sampler: "flowmatch"
        sample_every: 200
        width: 1024
        height: 1024
        prompts:
          - "${prompt}"
        neg: ""
        seed: 42
        walk_seed: true
        guidance_scale: 4
        sample_steps: 20
meta:
  name: "[name]"
  version: '1.0'
YAML
}

# ----------------------------------------------------------------------- train
export PYTHONUNBUFFERED=1

for d in "$DATASET_DIR"/*/; do
  [ -d "$d" ] || continue
  char=$(basename "$d")
  [ "$WANT" = "all" ] || [ "$WANT" = "$char" ] || continue

  cap=$(ls "$d"/*.txt 2>/dev/null | head -1)
  if [ -z "$cap" ]; then
    log "${char}: no caption file, skipped"
    continue
  fi
  # the caption already carries the trigger, so it doubles as a sample prompt
  prompt=$(head -c 300 "$cap" | tr -d '\n"' | sed 's/[:#]/ /g; s/[[:space:]]*$//')
  prompt="${prompt}, comic book illustration"

  log "${char}: training ${STEPS} steps"
  make_cfg "$char" "$prompt"
  if python run.py "config/train_${char}.yaml"; then
    log "=== bitti ${char}"
  else
    log "=== hata ${char}"
  fi
done

log "=== hepsi bitti"
ls -lh "$OUT_DIR"/*/*.safetensors 2>/dev/null | tail -10
