#!/usr/bin/env bash
#
# retry.sh — bring up qwen-comic-pod and start the installer.
#
# Runs on a GitHub Actions runner, so it keeps working while the workstation is
# off. Designed to be run every 30 minutes and to be safe in every state:
#
#   no pod yet          -> try to create one
#   capacity missing    -> exit 0 (green run, try again next time)
#   pod queued (202)    -> exit 0, a later run picks it up by name
#   pod RUNNING, no setup -> push the installer and start it
#   pod RUNNING, setup started -> nothing to do
#   pod stopped/error   -> nothing to do, log only
#
# Environment:
#   RUNPOD_API_KEY, TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID   required
#   DRY_RUN=true    capacity check + Telegram test, never creates a pod
#
set -uo pipefail

API="https://api.runpod.io/v2"
POD_NAME="qwen-comic-pod"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Capacity is scarce and scattered, so the pod is not pinned to a data centre:
# the scheduler may place it anywhere. Persistence comes from a region-free
# global volume (first 100 GB free) mounted at /models.
GPU_ID="NVIDIA GeForce RTX 4090"
GPU_CUDA='["13.0", "13.1", "13.2", "13.3", "13.4"]'
GPU_PRICE="0.34"
GLOBAL_VOLUME_ID="cmx9fg7za000007jp6m1bfkrp"
MODELS_DIR="/models"
TEMPLATE_ID="wgd3p4n4o6"

# The exec endpoint caps every argv element at 4096 characters, so the
# installer travels as base64 split into fixed-size chunks.
CHUNK=2800

: "${RUNPOD_API_KEY:?RUNPOD_API_KEY is required}"
: "${TELEGRAM_BOT_TOKEN:?TELEGRAM_BOT_TOKEN is required}"
: "${TELEGRAM_CHAT_ID:?TELEGRAM_CHAT_ID is required}"
DRY_RUN="${DRY_RUN:-false}"

RESP=/tmp/runpod-resp.json
HTTP=""

log() { printf '[%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }

tg() {
  curl -sS -o /dev/null -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
    --data-urlencode "parse_mode=HTML" \
    --data-urlencode "text=$1" || log "WARN telegram delivery failed"
}

# api METHOD PATH [JSON_BODY] -> HTTP status in $HTTP, body in $RESP
api() {
  local method="$1" path="$2" body="${3:-}"
  if [ -n "$body" ]; then
    HTTP=$(curl -sS -o "$RESP" -w '%{http_code}' -X "$method" \
      -H "Authorization: Bearer ${RUNPOD_API_KEY}" \
      -H 'Content-Type: application/json' \
      --data "$body" "${API}${path}")
  else
    HTTP=$(curl -sS -o "$RESP" -w '%{http_code}' -X "$method" \
      -H "Authorization: Bearer ${RUNPOD_API_KEY}" "${API}${path}")
  fi
}

err_text() { jq -r '.detail // .message // .title // "?"' "$RESP" 2>/dev/null | head -c 300; }

# exec_pod ID COMMAND -> HTTP status in $HTTP, result JSON in /tmp/exec-out.json
exec_pod() {
  jq -n --arg c "$2" '{command: ["sh", "-c", $c], timeoutSeconds: 25}' > /tmp/exec-req.json
  HTTP=$(curl -sS -o /tmp/exec-out.json -w '%{http_code}' -X POST \
    -H "Authorization: Bearer ${RUNPOD_API_KEY}" \
    -H 'Content-Type: application/json' \
    --data @/tmp/exec-req.json "${API}/pods/$1/exec")
}

exec_stdout() { jq -r '.stdout // ""' /tmp/exec-out.json 2>/dev/null; }
exec_rc()     { jq -r '.exitCode // "null"' /tmp/exec-out.json 2>/dev/null; }

# --------------------------------------------------------------- dry run mode
if [ "$DRY_RUN" = "true" ]; then
  log "DRY RUN: pod olusturulmayacak"
  api GET "/catalog/gpus?product=POD&include=AVAILABILITY"
  log "GET /catalog/gpus -> HTTP ${HTTP}"
  if [ "$HTTP" != "200" ]; then
    tg "🔑 <b>RUNPOD AUTH HATASI</b>
HTTP ${HTTP} — API anahtari gecersiz veya yetkisiz.
Detay: <code>$(err_text)</code>"
    exit 1
  fi
  AVAIL=$(jq -r --arg g "$GPU_ID" '[.gpus[] | select((.id // "") == $g)] | .[0] // {}
    | .availability // "?"' "$RESP" 2>/dev/null)
  STOCK=$(jq -r --arg g "$GPU_ID" '[.gpus[] | select((.id // "") == $g)] | .[0] // {}
    | (.cudaVersions // []) | map(select(.available == true) | .version)
    | if length == 0 then "yok" else join(", ") end' "$RESP" 2>/dev/null)
  tg "🧪 <b>DRY RUN BASARILI</b>
API anahtari gecerli (HTTP 200).
${GPU_ID} durum: <code>${AVAIL:-?}</code>
Musait CUDA: <code>${STOCK:-?}</code>
Pod olusturulmadi, ucret yok."
  log "dry run ok"
  exit 0
fi

# ------------------------------------------------- start the installer in a pod
# The guard runs inside the pod, so two overlapping workflow runs cannot start
# the installer twice.
start_setup() {
  local id="$1" chunks i n b64

  exec_pod "$id" 'if grep -q "=== bitti" /workspace/setup_comfyui.log 2>/dev/null; then
  if [ -f /workspace/.done_notified ]; then echo DONE; else touch /workspace/.done_notified; echo DONE_FIRST; fi
  exit 0
fi
if [ -f /workspace/.setup_started ]; then
  P=$(cat /workspace/.setup_started 2>/dev/null)
  if [ -n "$P" ] && kill -0 "$P" 2>/dev/null; then echo ALREADY; exit 0; fi
fi
echo CLEAR'
  local state
  state=$(exec_stdout)
  log "durum: ${state:-bos} (exec HTTP ${HTTP})"

  if printf '%s' "$state" | grep -q DONE_FIRST; then
    log "kurulum tamamlanmis"
    tg "✅ <b>KURULUM TAMAMLANDI</b>
Pod: <code>${id}</code>
Tum model dosyalari indirildi ve boyut kontrolleri gecti.
ComfyUI henuz baslatilmadi — hazir oldugunda haber verin."
    return 0
  fi
  if printf '%s' "$state" | grep -qE 'DONE|ALREADY'; then
    log "kurulum zaten tamam veya calisiyor"
    return 0
  fi
  if [ "$HTTP" != "200" ]; then
    tg "⚠️ <b>POD'A ERISILEMEDI</b>
Pod: <code>${id}</code> — exec HTTP ${HTTP}
Pod ucretli calisiyor, kurulum baslatilamadi. Sonraki tur tekrar deneyecek."
    return 1
  fi

  # Ship the installer in <=4096-character pieces.
  b64=$(base64 -w0 "$HERE/setup_comfyui.sh")
  n=$(( (${#b64} + CHUNK - 1) / CHUNK ))
  log "script ${#b64} karakter, ${n} parca"
  for i in $(seq 0 $((n - 1))); do
    local part="${b64:$((i * CHUNK)):$CHUNK}"
    local op=">>"
    [ "$i" -eq 0 ] && op=">"
    exec_pod "$id" "printf '%s' '${part}' ${op} /workspace/setup_comfyui.b64"
    if [ "$HTTP" != "200" ] || [ "$(exec_rc)" != "0" ]; then
      tg "⚠️ <b>SCRIPT POD'A YAZILAMADI</b>
Pod: <code>${id}</code> — parca $((i + 1))/${n}, HTTP ${HTTP}, rc $(exec_rc)
Pod ucretli calisiyor. Sonraki tur tekrar deneyecek."
      return 1
    fi
  done

  exec_pod "$id" 'base64 -d /workspace/setup_comfyui.b64 > /workspace/setup_comfyui.sh || { echo DECODE_FAIL; exit 1; }
chmod +x /workspace/setup_comfyui.sh
nohup env MODELS_DIR=${MODELS_DIR} bash /workspace/setup_comfyui.sh > /workspace/setup.out 2>&1 &
echo $! > /workspace/.setup_started
echo STARTED'

  local started
  started=$(exec_stdout)
  if printf '%s' "$started" | grep -q STARTED; then
    log "kurulum baslatildi"
    tg "🚀 <b>KAPASITE YAKALANDI</b>
Pod: <code>${id}</code> — ${POD_NAME}, EU-RO-1, ${GPU_ID}
Kurulum baslatildi (ucretli: \$${GPU_PRICE}/saat).
Log: <code>/workspace/setup_comfyui.log</code>
Tahmini indirme suresi: 1-2 saat."
    return 0
  fi

  tg "⚠️ <b>KURULUM BASLATILAMADI</b>
Pod: <code>${id}</code> — exec HTTP ${HTTP}, rc $(exec_rc)
<code>$(printf '%s' "$started" | head -c 200)</code>"
  return 1
}

# ------------------------------------------------------- 1. is a pod already up?
api GET "/pods"
if [ "$HTTP" != "200" ]; then
  log "list-pods HTTP ${HTTP}"
  tg "⚠️ <b>POD LISTESI ALINAMADI</b>
HTTP ${HTTP} — retry durduruldu.
Detay: <code>$(err_text)</code>"
  exit 1
fi

POD=$(jq -r --arg n "$POD_NAME" '
  [.pods[] | select((.name // "") == $n)] | .[0] // empty
  | "\(.id // "?")|\(.status // "?")"' "$RESP" 2>/dev/null)

if [ -n "$POD" ]; then
  POD_ID=${POD%%|*}
  POD_STATUS=${POD#*|}
  log "pod mevcut: ${POD_ID} (${POD_STATUS})"
  if [ "$POD_STATUS" = "RUNNING" ]; then
    start_setup "$POD_ID"
  fi
  exit 0
fi

# ------------------------------------------------------------ 2. create the pod
read -r -d '' POD_BODY <<JSON || true
{
  "name": "${POD_NAME}",
  "cloud": "COMMUNITY",
  "gpu": { "id": "${GPU_ID}", "count": 1, "allowedCudaVersions": ${GPU_CUDA} },
  "templateId": "${TEMPLATE_ID}",
  "mounts": { "global": [ { "volumeId": "${GLOBAL_VOLUME_ID}", "path": "${MODELS_DIR}" } ] },
  "disk": 50,
  "startSsh": true
}
JSON

api POST "/pods" "$POD_BODY"
log "POST /pods -> HTTP ${HTTP}"

if [ "$HTTP" = "400" ] && grep -qi "no longer any instances" "$RESP"; then
  log "kapasite yok, sonraki tura birakildi"
  exit 0
fi

if [ "$HTTP" = "202" ]; then
  QID=$(jq -r '.id // "?"' "$RESP" 2>/dev/null)
  log "pod kuyruga alindi: ${QID}"
  tg "⏳ <b>KUYRUGA ALINDI</b>
RunPod pod istegini kuyruga aldi (<code>${QID}</code>).
Kapasite acilinca pod olusacak; sonraki turlar pod'u ismiyle bulup kurulumu baslatacak."
  exit 0
fi

if [ "$HTTP" != "201" ] && [ "$HTTP" != "200" ]; then
  log "beklenmeyen cevap: $(head -c 400 "$RESP")"
  tg "❌ <b>POD OLUSTURULAMADI</b>
HTTP ${HTTP} — kapasite hatasi degil, inceleme gerek.
<code>$(err_text)</code>"
  exit 1
fi

POD_ID=$(jq -r '.id // empty' "$RESP" 2>/dev/null)
log "pod olusturuldu: ${POD_ID}"

# --------------------------------------------------- 3. wait for RUNNING, start
POD_STATUS=""
for i in $(seq 1 30); do
  api GET "/pods/${POD_ID}"
  POD_STATUS=$(jq -r '.status // "unknown"' "$RESP" 2>/dev/null)
  log "durum: ${POD_STATUS} (${i}/30)"
  case "$POD_STATUS" in
    RUNNING|ERROR|EXITED|TERMINATED) break ;;
  esac
  sleep 10
done

if [ "$POD_STATUS" = "RUNNING" ]; then
  start_setup "$POD_ID"
else
  tg "⚠️ <b>POD OLUSTU AMA RUNNING OLMADI</b>
Pod: <code>${POD_ID}</code>, son durum: ${POD_STATUS:-?}
Kurulum baslatilmadi. Sonraki tur tekrar deneyecek."
  exit 1
fi
