#!/usr/bin/env bash
#
# safety-net.sh — warn once if the pod has been billing for 6+ hours.
#
# The idle auto-stop automation lives on the workstation and is paused during
# the test phase, so nothing else stops the pod. This check is the backstop.
#
# State is kept on the network volume (/workspace/.alert_sent) so repeated runs
# stay quiet without needing repo state.
#
set -uo pipefail

API="https://api.runpod.io/v2"
POD_NAME="qwen-comic-pod"
SIX_HOURS=21600
RESP=/tmp/runpod-sn.json
HTTP=""

: "${RUNPOD_API_KEY:?RUNPOD_API_KEY is required}"
: "${TELEGRAM_BOT_TOKEN:?TELEGRAM_BOT_TOKEN is required}"
: "${TELEGRAM_CHAT_ID:?TELEGRAM_CHAT_ID is required}"

log() { printf '[%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }

tg() {
  curl -sS -o /dev/null -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
    --data-urlencode "parse_mode=HTML" \
    --data-urlencode "text=$1" || log "WARN telegram delivery failed"
}

api() {
  local method="$1" path="$2"
  HTTP=$(curl -sS -o "$RESP" -w '%{http_code}' -X "$method" \
    -H "Authorization: Bearer ${RUNPOD_API_KEY}" "${API}${path}")
}

api GET "/pods"
[ "$HTTP" = "200" ] || { log "list-pods HTTP ${HTTP}"; exit 0; }

POD=$(jq -r --arg n "$POD_NAME" '
  (.pods // .items // .) | if type == "array" then . else [] end
  | map(select((.name // "") == $n)) | .[0] // empty
  | "\(.id // "?")|\(.status // "?")|\(.createdAt // .created_at // "")"' "$RESP" 2>/dev/null)

[ -n "$POD" ] || { log "pod yok"; exit 0; }

ID=${POD%%|*}; REST=${POD#*|}
STATUS=${REST%%|*}; CREATED=${REST#*|}

[ "$STATUS" = "RUNNING" ] || { log "pod ${STATUS}, kontrol gerekmiyor"; exit 0; }

START=$(date -d "$CREATED" +%s 2>/dev/null || echo "")
[ -n "$START" ] || { log "createdAt okunamadi: ${CREATED}"; exit 0; }
AGE=$(( $(date -u +%s) - START ))
[ "$AGE" -ge "$SIX_HOURS" ] || { log "pod ${AGE}s ayakta, esik altinda"; exit 0; }

# One alert per pod lifetime; the marker lives on the volume.
MARKER=$(curl -sS -X POST \
  -H "Authorization: Bearer ${RUNPOD_API_KEY}" \
  -H 'Content-Type: application/json' \
  --data '{"command":["sh","-c","test -f /workspace/.alert_sent && echo ALERTED || echo CLEAR"]}' \
  "${API}/pods/${ID}/exec" 2>/dev/null)

if printf '%s' "$MARKER" | grep -q ALERTED; then
  log "bu pod icin uyari daha once gonderildi"
  exit 0
fi

HOURS=$(( AGE / 3600 ))
tg "🚨 <b>EMNIYET AGI</b>
qwen-comic-pod ${HOURS} saattir RUNNING (<code>${ID}</code>).
Tahmini GPU maliyeti: \$$(awk "BEGIN{printf \"%.2f\", ${HOURS}*0.34}").
comfyui-idle-autostop hala PAUSE durumunda.
Karar gerek: testler bitti mi? Otomatik durdurma acilsin mi, pod durdurulsun mu?"

curl -sS -o /dev/null -X POST \
  -H "Authorization: Bearer ${RUNPOD_API_KEY}" \
  -H 'Content-Type: application/json' \
  --data '{"command":["sh","-c","touch /workspace/.alert_sent"]}' \
  "${API}/pods/${ID}/exec" 2>/dev/null || true

log "uyari gonderildi"
