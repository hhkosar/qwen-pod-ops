#!/usr/bin/env bash
#
# setup_comfyui.sh — RunPod ComfyUI + ComfyUI-GGUF + Qwen-Image 2.1 Turbo (Q4_K_M)
#
# Runs INSIDE the pod. Idempotent: safe to re-run after a partial failure.
#
#   bash setup_comfyui.sh                 # normal run
#   COMFY_DIR=/opt/ComfyUI bash setup_comfyui.sh   # override target dir
#
# Long downloads resume with `wget -c`, so a killed run is not wasted work.
#
set -euo pipefail

COMFY_DIR="${COMFY_DIR:-/workspace/ComfyUI}"
MODELS_DIR="${MODELS_DIR:-}"   # empty -> models live inside $COMFY_DIR
LOG="${LOG:-/workspace/setup_comfyui.log}"
NODE_REPO="https://github.com/leejet/ComfyUI-GGUF"
HF_BASE="https://huggingface.co/abenzerps/Qwen-Image-2.1-Turbo-Quantized/resolve/main"

log() { printf '[%s] %s\n' "$(date -u '+%Y-%m-%d %H:%M:%SZ')" "$*" | tee -a "$LOG"; }
die() { log "HATA: $*"; exit 1; }

log "=== setup_comfyui.sh basladi ==="

# ---------------------------------------------------------------- 1. ComfyUI
# The RunPod template ships ComfyUI, but its location differs between image
# versions. Prefer a copy on the network volume so custom nodes and models
# survive pod restarts; fall back to the image's own copy.
if [ -d "$COMFY_DIR" ] && [ -f "$COMFY_DIR/main.py" ]; then
  log "ComfyUI mevcut: $COMFY_DIR"
elif [ -d /opt/ComfyUI ] && [ -f /opt/ComfyUI/main.py ]; then
  log "/opt/ComfyUI bulundu, $COMFY_DIR konumuna kopyalaniyor (tek seferlik)"
  mkdir -p "$(dirname "$COMFY_DIR")"
  cp -a /opt/ComfyUI "$COMFY_DIR"
else
  log "ComfyUI bulunamadi, git ile klonlaniyor"
  mkdir -p "$(dirname "$COMFY_DIR")"
  git clone --depth 1 https://github.com/comfyanonymous/ComfyUI "$COMFY_DIR"
fi

[ -f "$COMFY_DIR/main.py" ] || die "$COMFY_DIR gecerli bir ComfyUI dizini degil"

mkdir -p "$COMFY_DIR"/custom_nodes

# Models can live outside ComfyUI (global volume, survives pods and data
# centres). ComfyUI still reads them through $COMFY_DIR/models.
if [ -n "$MODELS_DIR" ]; then
  mkdir -p "$MODELS_DIR"/{unet,text_encoders,vae}
  rm -rf "$COMFY_DIR/models"
  ln -sfn "$MODELS_DIR" "$COMFY_DIR/models"
  log "modeller disarida: $MODELS_DIR -> $COMFY_DIR/models"
else
  mkdir -p "$COMFY_DIR"/models/{unet,text_encoders,vae}
fi

# ------------------------------------------------------------------ 2. Node
GGUF_NODE="$COMFY_DIR/custom_nodes/ComfyUI-GGUF"
if [ -d "$GGUF_NODE/.git" ]; then
  log "ComfyUI-GGUF mevcut, guncelleniyor"
  git -C "$GGUF_NODE" pull --ff-only
else
  log "ComfyUI-GGUF klonlaniyor"
  git clone --depth 1 "$NODE_REPO" "$GGUF_NODE"
fi

# ------------------------------------------------------------- 3. gguf paketi
# Use the interpreter that actually runs ComfyUI, not whatever `pip` is first.
PY="python3"
for candidate in "$COMFY_DIR/venv/bin/python" /opt/venv/bin/python; do
  if [ -x "$candidate" ]; then PY="$candidate"; break; fi
done
log "Python: $PY ($("$PY" -V 2>&1))"

log "gguf paketi guncelleniyor"
if ! "$PY" -m pip install --upgrade gguf >>"$LOG" 2>&1; then
  log "pip basarisiz, --break-system-packages ile tekrar deneniyor"
  "$PY" -m pip install --upgrade --break-system-packages gguf >>"$LOG" 2>&1 \
    || die "gguf kurulumu basarisiz (ayrinti: $LOG)"
fi

# ----------------------------------------------------------------- 4. Models
fetch() {
  local url="$1" dest="$2" expected="$3" name
  name="$(basename "$dest")"

  if [ -f "$dest" ] && [ "$(stat -c %s "$dest")" -eq "$expected" ]; then
    log "$name zaten tam ($expected bayt), atlandi"
    return 0
  fi

  log "$name indiriliyor -> $dest"
  wget -c --progress=dot:giga --tries=20 --timeout=60 -O "$dest" "$url" 2>&1 | tee -a "$LOG" \
    || die "$name indirilemedi"

  local actual
  actual="$(stat -c %s "$dest")"
  if [ "$actual" -ne "$expected" ]; then
    die "$name boyut uyusmuyor: beklenen $expected, gelen $actual"
  fi
  log "$name tamam ($actual bayt)"
}

fetch "$HF_BASE/qwen-image-2.1-turbo-Q4_K_M.gguf" \
      "$COMFY_DIR/models/unet/qwen-image-2.1-turbo-Q4_K_M.gguf" 4424021152

fetch "$HF_BASE/text_encoders/qwen3vl_8b_int8_convrot.safetensors" \
      "$COMFY_DIR/models/text_encoders/qwen3vl_8b_int8_convrot.safetensors" 9350798360

fetch "$HF_BASE/vae/qwen_image_2.1_vae_bf16.safetensors" \
      "$COMFY_DIR/models/vae/qwen_image_2.1_vae_bf16.safetensors" 675509688

# ---------------------------------------------------------------- 5. Ozet
log "=== ozet ==="
log "ComfyUI      : $COMFY_DIR"
log "GGUF node    : $GGUF_NODE"
log "gguf paketi  : $("$PY" -m pip show gguf 2>/dev/null | awk '/^Version:/{print $2}')"
du -h --max-depth=1 "$COMFY_DIR/models" 2>/dev/null | tee -a "$LOG" || true
log "=== bitti. ComfyUI'yi baslatmak icin: cd $COMFY_DIR && python main.py --listen 0.0.0.0 --port 8188 ==="
