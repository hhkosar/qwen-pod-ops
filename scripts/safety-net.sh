#!/usr/bin/env bash
#
# safety-net.sh — warn once if the pod has been billing for 6+ hours.
#
# The idle auto-stop automation lives on the workstation and is paused during
# the test phase, so nothing else stops the pod. This check is the backstop.
#
# State is kept on the network volume (/workspace/.alert_sent) so repeated runs
# stay quiet without needing repository state.
#
set -uo pipefail

API="https://api.runpod.io/v2"
POD_NAME="qwen-comic-pod"
GPU_PRICE="0.34"
# a full six-subject training run takes ~6 h, so the first alert must not
# interrupt it; 10 h means something is genuinely stuck or forgotten.
ALERT_AFTER=36000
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

exec_pod() {
  jq -n --arg c "$2" '{command: ["sh", "-c", $c], timeoutSeconds: 25}' > /tmp/sn-exec-req.json
  HTTP=$(curl -sS -o /tmp/sn-exec-out.json -w '%{http_code}' -X POST \
    -H "Authorization: Bearer ${RUNPOD_API_KEY}" \
    -H 'Content-Type: application/json' \
    --data @/tmp/sn-exec-req.json "${API}/pods/$1/exec")
}

api() {
  HTTP=$(curl -sS -o "$RESP" -w '%{http_code}' -X GET \
    -H "Authorization: Bearer ${RUNPOD_API_KEY}" "${API}$1")
}

api "/pods"
[ "$HTTP" = "200" ] || { log "list-pods HTTP ${HTTP}"; exit 0; }

POD=$(jq -r --arg n "$POD_NAME" '
  [.pods[] | select((.name // "") == $n)] | .[0] // empty
  | "\(.id // "?")|\(.status // "?")|\(.createdAt // "")"' "$RESP" 2>/dev/null)

[ -n "$POD" ] || { log "pod yok"; exit 0; }

ID=${POD%%|*}; REST=${POD#*|}
STATUS=${REST%%|*}; CREATED=${REST#*|}

[ "$STATUS" = "RUNNING" ] || { log "pod ${STATUS}, kontrol gerekmiyor"; exit 0; }

START=$(date -d "$CREATED" +%s 2>/dev/null || echo "")
[ -n "$START" ] || { log "createdAt okunamadi: ${CREATED}"; exit 0; }
AGE=$(( $(date -u +%s) - START ))
[ "$AGE" -ge "$ALERT_AFTER" ] || { log "pod ${AGE}s ayakta, esik altinda"; exit 0; }

# One alert per pod lifetime; the marker lives on the volume.
exec_pod "$ID" 'test -f /workspace/.alert_sent && echo ALERTED || echo CLEAR'
if [ "$HTTP" != "200" ]; then
  log "marker kontrolu basarisiz (HTTP ${HTTP}), uyari gonderilmedi"
  exit 0
fi
if jq -r '.stdout // ""' /tmp/sn-exec-out.json 2>/dev/null | grep -q ALERTED; then
  log "bu pod icin uyari daha once gonderildi"
  exit 0
fi

HOURS=$(( AGE / 3600 ))
COST=$(awk "BEGIN{printf \"%.2f\", ${HOURS}*${GPU_PRICE}}")
tg "🚨 <b>EMNIYET AGI</b>
qwen-comic-pod ${HOURS} saattir RUNNING (<code>${ID}</code>).
Tahmini GPU maliyeti: \$${COST}.
Pod hala ucretli. Egitim bittiyse LoRA'lari indirip pod'u kapat."

exec_pod "$ID" 'touch /workspace/.alert_sent'
[ "$HTTP" = "200" ] || log "uyari isareti yazilamadi (HTTP ${HTTP}) — tekrar uyarabilir"

log "uyari gonderildi"
