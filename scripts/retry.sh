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

# --------------------------------------------------------------- dry run mode
if [ "$DRY_RUN" = "true" ]; then
  log "DRY RUN: pod olusturulmayacak"
  api GET "/catalog/gpus?include=AVAILABILITY"
  log "GET /catalog/gpus -> HTTP ${HTTP}"
  if [ "$HTTP" != "200" ]; then
    tg "🔑 <b>RUNPOD AUTH HATASI</b>
HTTP ${HTTP} — API anahtari gecersiz veya yetkisiz.
Detay: <code>$(err_text)</code>"
    exit 1
  fi
  STOCK=$(jq -r '
    [.gpus[] | select((.id // "") | test("4090"))] | .[0] // {}
    | (.cudaVersions // []) | map("\(.version)=\(.availability // .stock // "?")") | join(", ")' "$RESP" 2>/dev/null)
  DC=$(jq -r '
    [.gpus[] | select((.id // "") | test("4090"))] | .[0] // {}
    | (.dataCenters // []) | map("\(.id):\(.availability // .stock // "?")") | join(", ")' "$RESP" 2>/dev/null)
  tg "🧪 <b>DRY RUN BASARILI</b>
API anahtari gecerli (HTTP 200).
4090 CUDA: <code>${STOCK:-bilinmiyor}</code>
DC: <code>${DC:-bilinmiyor}</code>
Pod olusturulmadi, ucret yok."
  log "dry run ok"
  exit 0
fi

# ------------------------------------------------- start the installer in a pod
# $1 = pod id. The decision is made inside the pod so two overlapping runs
# cannot start the installer twice.
start_setup() {
  local id="$1" out code b64
  b64=$(base64 -w0 "$HERE/setup_comfyui.sh")
  jq -n --arg c "if grep -q '=== bitti' /workspace/setup_comfyui.log 2>/dev/null; then
  if [ -f /workspace/.done_notified ]; then echo DONE; else touch /workspace/.done_notified; echo DONE_FIRST; fi
  exit 0
fi
if [ -f /workspace/.setup_started ]; then
  PID=\$(cat /workspace/.setup_started 2>/dev/null)
  if [ -n \"\$PID\" ] && kill -0 \"\$PID\" 2>/dev/null; then echo ALREADY; exit 0; fi
fi
echo ${b64} | base64 -d > /workspace/setup_comfyui.sh
chmod +x /workspace/setup_comfyui.sh
nohup bash /workspace/setup_comfyui.sh > /workspace/setup.out 2>&1 &
echo \$! > /workspace/.setup_started
echo STARTED" '{command: ["sh", "-c", $c]}' > /tmp/exec.json

  out=$(curl -sS -w '\n%{http_code}' -X POST \
    -H "Authorization: Bearer ${RUNPOD_API_KEY}" \
    -H 'Content-Type: application/json' \
    --data @/tmp/exec.json "${API}/pods/${id}/exec")
  code=$(printf '%s' "$out" | tail -n1)
  log "exec -> HTTP ${code}"

  if printf '%s' "$out" | grep -q DONE_FIRST; then
    log "kurulum tamamlanmis, bildirim gonderiliyor"
    tg "✅ <b>KURULUM TAMAMLANDI</b>
Pod: <code>${id}</code>
Tum model dosyalari indirildi ve boyut kontrolleri gecti.
ComfyUI henuz baslatilmadi — hazir oldugunda haber verin."
    return 0
  fi
  if printf '%s' "$out" | grep -q ALREADY; then
    log "kurulum zaten calisiyor"
    return 0
  fi
  if printf '%s' "$out" | grep -q 'DONE'; then
    log "kurulum tamamlanmis"
    return 0
  fi

  if [ "$code" != "200" ] && [ "$code" != "201" ] && [ "$code" != "202" ]; then
    tg "⚠️ <b>POD ACIK AMA KURULUM BASLATILAMADI</b>
Pod: <code>${id}</code>
exec HTTP ${code} — pod ucretli calisiyor, elle mudahale gerek.
<code>$(printf '%s' "$out" | head -c 300)</code>"
    return 1
  fi

  tg "🚀 <b>KAPASITE YAKALANDI</b>
Pod: <code>${id}</code> — qwen-comic-pod, EU-RO-1, RTX 4090
Kurulum baslatildi (ucretli: \$0.34/saat).
Log: <code>/workspace/setup_comfyui.log</code>
Tahmini indirme suresi: 1-2 saat."
  return 0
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
read -r -d '' POD_BODY <<'JSON' || true
{
  "name": "qwen-comic-pod",
  "cloud": "COMMUNITY",
  "dataCenterIds": ["EU-RO-1"],
  "gpu": { "id": "NVIDIA GeForce RTX 4090", "count": 1, "allowedCudaVersions": ["13.2"] },
  "templateId": "wgd3p4n4o6",
  "mounts": { "network": [ { "volumeId": "gj3hldczru", "path": "/workspace" } ] },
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
