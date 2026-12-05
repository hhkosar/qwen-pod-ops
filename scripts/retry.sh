#!/usr/bin/env bash
#
# retry.sh — hunt for a working community GPU and start the installer.
#
# Capacity appears in windows of seconds, so this is a loop, not a single
# attempt: every INTERVAL seconds it tries RTX 4090, then RTX 5090, until a
# pod is up and verified or MAX_RUNTIME runs out.
#
# Community hosts routinely hand out pods whose container never receives the
# GPU (NVIDIA_VISIBLE_DEVICES=void, cuInit() fails). Such a pod is useless and
# bills by the hour, so every new pod is verified before it is kept; a dead one
# is deleted immediately and the hunt continues.
#
# Environment:
#   RUNPOD_API_KEY, TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID   required
#   DRY_RUN=true    capacity check + Telegram test, never creates a pod
#   MAX_RUNTIME     seconds to keep hunting (default 19800 = 5h30m)
#   INTERVAL        seconds between attempts (default 30)
#
set -uo pipefail
# GitHub runs `bash -e`, which would kill the hunt on the first non-zero exit
# (a 400 from the API is normal). Errors are handled explicitly below.
set +e

API="https://api.runpod.io/v2"
POD_NAME="qwen-comic-pod"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Capacity is scarce and scattered, so the pod is not pinned to a data centre:
# the scheduler may place it anywhere. Persistence comes from a region-free
# global volume (first 100 GB free) mounted at /models.
GPU_IDS=("NVIDIA GeForce RTX 4090" "NVIDIA GeForce RTX 5090")
GPU_PRICES=("0.34" "0.69")
# CLOUD=SECURE is a one-off: capacity is there, the price is not.
CLOUD="${CLOUD:-COMMUNITY}"
# GPU_ONLY=4090 narrows the list to one card, so a failed 4090 cannot quietly
# turn into a 5090 at twice the price.
if [ -n "${GPU_ONLY:-}" ]; then
  _IDS=(); _PRICES=()
  for _i in "${!GPU_IDS[@]}"; do
    case "${GPU_IDS[$_i]}" in
      *"$GPU_ONLY"*) _IDS+=("${GPU_IDS[$_i]}"); _PRICES+=("${GPU_PRICES[$_i]}") ;;
    esac
  done
  GPU_IDS=("${_IDS[@]}"); GPU_PRICES=("${_PRICES[@]}")
  [ "${#GPU_IDS[@]}" -gt 0 ] || { echo "GPU_ONLY=${GPU_ONLY} matched nothing"; exit 2; }
fi
GPU_CUDA='["13.0", "13.1", "13.2", "13.3", "13.4"]'
GLOBAL_VOLUME_ID="cmx9fg7za000007jp6m1bfkrp"
MODELS_DIR="/models"
TEMPLATE_ID="wgd3p4n4o6"

MAX_RUNTIME="${MAX_RUNTIME:-19800}"
INTERVAL="${INTERVAL:-30}"

# A pod that never reaches RUNNING must not block the hunt forever.
STARTUP_GRACE=900

# A container's first minute is not evidence: the driver is still loading and
# NVIDIA_VISIBLE_DEVICES still reads "void" on a perfectly good card. Nothing
# said before this many seconds counts against the pod.
GPU_SETTLE=90

# The exec endpoint caps every argv element at 4096 characters, so the
# installer travels as base64 split into fixed-size chunks.
CHUNK=2800

: "${RUNPOD_API_KEY:?RUNPOD_API_KEY is required}"
: "${TELEGRAM_BOT_TOKEN:?TELEGRAM_BOT_TOKEN is required}"
: "${TELEGRAM_CHAT_ID:?TELEGRAM_CHAT_ID is required}"
DRY_RUN="${DRY_RUN:-false}"

# GPU verification goes over SSH because the exec endpoint reports "container
# is starting" even while the container is up. Without a key the script falls
# back to exec.
SSH_KEY_FILE=""
if [ -n "${SSH_KEY:-}" ]; then
  SSH_KEY_FILE=/tmp/pod_ssh_key
  printf '%s\n' "$SSH_KEY" > "$SSH_KEY_FILE"
  chmod 600 "$SSH_KEY_FILE"
fi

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

# gpu_works ID -> 0 CUDA works, 1 no GPU, 2 could not tell
#
# exec is not trustworthy here: on a running container it answers 409
# "container is starting" for ten minutes straight. SSH through RunPod's proxy
# reaches the container as soon as it exists, so that is the primary probe and
# exec is only a fallback when no key is configured.
ssh_check() {
  local id="$1" host
  api GET "/pods/${id}"
  host=$(jq -r '.ssh.proxy.command // empty' "$RESP" 2>/dev/null | awk '{print $2}')
  [ -n "$host" ] || return 3

  # nvidia-smi is the only trustworthy answer. NVIDIA_VISIBLE_DEVICES reads
  # "void" for the first minute of a container's life, and torch may not be
  # installed at all, so neither one proves the GPU is missing.
  local probe='if ! command -v nvidia-smi >/dev/null 2>&1; then echo PROBE_UNKNOWN; exit; fi
if [ -n "$(nvidia-smi -L 2>/dev/null | head -3)" ]; then echo PROBE_GPU; else echo PROBE_NONE; fi'
  local out
  out=$(printf '%s\nexit\n' "$probe" | ssh -tt -i "$SSH_KEY_FILE" -o BatchMode=yes \
          -o StrictHostKeyChecking=no -o ConnectTimeout=15 -o LogLevel=ERROR "$host" 2>/dev/null \
        | tr -d '\r' | grep -oE 'PROBE_GPU|PROBE_NONE' | head -1)
  case "$out" in
    PROBE_GPU)  return 0 ;;
    PROBE_NONE) return 1 ;;
    *)          return 3 ;;
  esac
}

exec_check() {
  local id="$1"
  local check='if ! command -v nvidia-smi >/dev/null 2>&1; then echo UNKNOWN; exit 3; fi
if [ -n "$(nvidia-smi -L 2>/dev/null | head -3)" ]; then exit 0; fi
exit 1'
  exec_pod "$id" "$check"
  [ "$HTTP" = "200" ] || return 3
  case "$(exec_rc)" in
    0) return 0 ;;
    1) return 1 ;;
    *) return 3 ;;
  esac
}

gpu_works() {
  local id="$1" i rc bad=0 created age started podage
  api GET "/pods/${id}"
  created=$(jq -r '.createdAt // empty' "$RESP" 2>/dev/null)
  started=$(date +%s)

  # One "no GPU" answer means nothing; three definite answers after the
  # container has settled do. Without that, a healthy pod deleted itself in
  # eight seconds and the hunt reported capacity as broken.
  for i in $(seq 1 32); do
    if [ -n "$SSH_KEY_FILE" ] && [ -f "$SSH_KEY_FILE" ]; then
      ssh_check "$id"; rc=$?
    else
      exec_check "$id"; rc=$?
    fi
    case "$rc" in
      0)
        log "GPU gorunur (${i}. deneme)"
        return 0
        ;;
      1)
        bad=$((bad + 1))
        age=$(( $(date +%s) - started ))
        if [ -n "$created" ]; then
          podage=$(( $(date +%s) - $(date -d "$created" +%s 2>/dev/null || echo 0) ))
          [ "$podage" -gt "$age" ] && age=$podage
        fi
        if [ "$age" -gt "$GPU_SETTLE" ] && [ "$bad" -ge 3 ]; then
          log "GPU yok: ${bad} net cevap, pod ${age}s"
          return 1
        fi
        ;;
    esac
    [ $((i % 4)) -eq 0 ] && log "GPU bekleniyor (${i}/32, net cevapsiz=${bad})"
    sleep 15
  done
  return 2
}

pod_by_name() {
  api GET "/pods"
  # Command substitution runs in a subshell, so the HTTP status must travel
  # inside the output; $HTTP would be empty in the caller.
  if [ "$HTTP" != "200" ]; then
    printf '%s|||' "$HTTP"
    return 0
  fi
  local row
  row=$(jq -r --arg n "$POD_NAME" '
    [ (.pods // .items // [])[] | select((.name // "") == $n) ] | .[0] // empty
    | "\(.id // "?")|\(.status // "?")|\(.createdAt // "")|\(.gpu.id // "?")"' "$RESP" 2>/dev/null)
  printf '%s|%s' "$HTTP" "$row"
}

terminate() {
  api DELETE "/pods/$1"
  log "silindi: $1 (HTTP ${HTTP})"
}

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
  LINES=""
  for g in "${GPU_IDS[@]}"; do
    AVAIL=$(jq -r --arg g "$g" '[.gpus[] | select((.id // "") == $g)] | .[0] // {}
      | .availability // "?"' "$RESP" 2>/dev/null)
    STOCK=$(jq -r --arg g "$g" '[.gpus[] | select((.id // "") == $g)] | .[0] // {}
      | (.cudaVersions // []) | map(select(.available == true) | .version)
      | if length == 0 then "yok" else join(", ") end' "$RESP" 2>/dev/null)
    LINES="${LINES}${g}: <code>${AVAIL:-?}</code> (CUDA ${STOCK:-?})
"
  done
  tg "🧪 <b>DRY RUN BASARILI</b>
API anahtari gecerli (HTTP 200).
${LINES}Pod olusturulmadi, ucret yok."
  log "dry run ok"
  exit 0
fi

# ------------------------------------------------- pod-side environment setup
# ssh_info ID -> "host|port|user|command"
#
# The direct endpoint is the only one that carries scp/rsync: RunPod's proxy
# answers an interactive shell and nothing else. direct appears a few seconds
# after RUNNING, so it is polled before falling back to the proxy.
ssh_info() {
  local id="$1" i h p u c
  for i in 1 2 3 4 5 6; do
    api GET "/pods/${id}"
    h=$(jq -r '.ssh.direct.host // empty' "$RESP" 2>/dev/null)
    p=$(jq -r '.ssh.direct.port // empty' "$RESP" 2>/dev/null)
    u=$(jq -r '.ssh.direct.username // empty' "$RESP" 2>/dev/null)
    c=$(jq -r '.ssh.direct.command // empty' "$RESP" 2>/dev/null)
    if [ -n "$h" ]; then printf '%s|%s|%s|%s' "$h" "$p" "$u" "$c"; return 0; fi
    sleep 5
  done
  api GET "/pods/${id}"
  printf '%s|%s|%s|%s' \
    "$(jq -r '.ssh.proxy.host // empty' "$RESP" 2>/dev/null)" \
    "$(jq -r '.ssh.proxy.port // empty' "$RESP" 2>/dev/null)" \
    "$(jq -r '.ssh.proxy.username // empty' "$RESP" 2>/dev/null)" \
    "$(jq -r '.ssh.proxy.command // empty' "$RESP" 2>/dev/null)"
}

# ship POD_ID LOCAL REMOTE -> 0 when REMOTE exists and is executable
#
# The exec endpoint caps every argv element at 4096 characters, so the file
# travels as base64 split into fixed-size chunks.
ship() {
  local id="$1" local_file="$2" remote="$3" b64 n i part op
  b64=$(base64 -w0 "$local_file")
  n=$(( (${#b64} + CHUNK - 1) / CHUNK ))
  log "ship $(basename "$local_file"): ${#b64} chars, ${n} chunks"
  for i in $(seq 0 $((n - 1))); do
    part="${b64:$((i * CHUNK)):$CHUNK}"
    op=">>"; [ "$i" -eq 0 ] && op=">"
    exec_pod "$id" "printf '%s' '${part}' ${op} ${remote}.b64"
    if [ "$HTTP" != "200" ] || [ "$(exec_rc)" != "0" ]; then
      log "chunk $((i + 1))/${n} failed (HTTP ${HTTP})"
      return 1
    fi
  done
  exec_pod "$id" "base64 -d ${remote}.b64 > ${remote} && rm -f ${remote}.b64 && chmod +x ${remote} && echo DECODED"
  [ "$(exec_stdout)" = "DECODED" ]
}

# start_setup ID GPU PRICE
#
# Ships the two trainer files, starts the environment installer and reports the
# SSH details the operator needs to upload the dataset. Training is started
# separately, once the dataset is there.
start_setup() {
  local id="$1" gpu="$2" price="$3" state info host port user rest

  # already prepared (a second workflow run found the pod): say so and stop
  exec_pod "$id" 'if grep -q "=== hazir" /workspace/setup_train.log 2>/dev/null; then
  if [ -f /workspace/.train_notified ]; then echo DONE; else touch /workspace/.train_notified; echo DONE_FIRST; fi
  exit 0
fi
if [ -f /workspace/.train_setup_started ]; then
  P=$(cat /workspace/.train_setup_started 2>/dev/null)
  if [ -n "$P" ] && kill -0 "$P" 2>/dev/null; then echo ALREADY; exit 0; fi
fi
echo CLEAR'
  state=$(exec_stdout)
  log "durum: ${state:-bos} (exec HTTP ${HTTP})"

  if printf '%s' "$state" | grep -q DONE_FIRST; then
    log "ortam zaten hazir"
    tg "✅ <b>ORTAM HAZIR</b>
Pod: <code>${id}</code> (${gpu})
ai-toolkit kurulu, 16 GB model indirildi."
    return 0
  fi
  if printf '%s' "$state" | grep -qE 'DONE|ALREADY'; then
    log "ortam hazir veya kurulum suruyor"
    return 0
  fi
  if [ "$HTTP" != "200" ]; then
    tg "⚠️ <b>POD'A ERISILEMEDI</b>
Pod: <code>${id}</code> — exec HTTP ${HTTP}
Pod ucretli calisiyor, ortam kurulumu baslatilamadi."
    return 1
  fi

  if ! ship "$id" "$HERE/train/setup_train.sh" /workspace/setup_train.sh ||
     ! ship "$id" "$HERE/train/train_lora.sh" /workspace/train_lora.sh; then
    tg "⚠️ <b>SCRIPT POD'A YAZILAMADI</b>
Pod: <code>${id}</code> — HTTP ${HTTP}, rc $(exec_rc)"
    return 1
  fi

  exec_pod "$id" 'nohup bash /workspace/setup_train.sh > /workspace/setup_train.log 2>&1 &
echo $! > /workspace/.train_setup_started
echo STARTED'
  if [ "$(exec_stdout)" != "STARTED" ]; then
    tg "⚠️ <b>KURULUM BASLATILAMADI</b>
Pod: <code>${id}</code> — exec HTTP ${HTTP}, rc $(exec_rc)"
    return 1
  fi

  info=$(ssh_info "$id")
  host=${info%%|*}; rest=${info#*|}
  port=${rest%%|*}; rest=${rest#*|}
  user=${rest%%|*}; rest=${rest#*|}
  log "ssh: ${user}@${host}:${port}"

  tg "🚀 <b>POD HAZIR</b>
Pod: <code>${id}</code> — ${gpu}, \$${price}/saat
Eğitim ortamı kuruluyor: ai-toolkit + 16 GB model (~15 dk).

<b>Veri seti yükleme</b>
<code>scp -P ${port} -i ~/.ssh/id_ed25519_runpod \\
  lora-datasets.zip ${user}@${host}:/workspace/</code>

Zip yüklenince haber ver, eğitimi başlatayım."
  return 0
}

# ------------------------------------------------------------------ the hunt
END=$(( $(date +%s) + MAX_RUNTIME ))
ATTEMPT=0

log "av basliyor: ${MAX_RUNTIME}s, ${INTERVAL}s aralik, GPU: ${GPU_IDS[*]}"

while [ "$(date +%s)" -lt "$END" ]; do
  ATTEMPT=$((ATTEMPT + 1))

  POD_ROW=$(pod_by_name)
  POD_HTTP=${POD_ROW%%|*}
  POD=${POD_ROW#*|}
  if [ "$POD_HTTP" != "200" ]; then
    log "list-pods HTTP ${POD_HTTP} — ${INTERVAL}s sonra tekrar"
    sleep "$INTERVAL"
    continue
  fi

  if [ -n "$POD" ]; then
    POD_ID=${POD%%|*}; REST=${POD#*|}
    POD_STATUS=${REST%%|*}; REST=${REST#*|}
    POD_CREATED=${REST%%|*}; POD_GPU=${REST#*|}
    log "pod var: ${POD_ID} (${POD_STATUS}, ${POD_GPU})"

    case "$POD_STATUS" in
      RUNNING)
        gpu_works "$POD_ID"
        case $? in
          0)
            log "GPU dogrulandi: ${POD_GPU}"
            start_setup "$POD_ID" "$POD_GPU" "?"
            exit 0
            ;;
          1)
            log "GPU YOK (3 net cevap) — pod siliniyor"
            # No Telegram: a rejected pod is routine, not an event the user
            # asked to hear about.
            terminate "$POD_ID"
            sleep "$INTERVAL"
            continue
            ;;
          *)
            log "GPU durumu okunamadi — pod korunuyor"
            tg "⚠️ <b>GPU DOGRULANAMADI</b>
Pod: <code>${POD_ID}</code> — ${POD_GPU}
Konteynere erisilemedi, pod silinmedi. Elle bakin."
            exit 1
            ;;
        esac
        ;;
      EXITED|ERROR|TERMINATED)
        log "olu pod (${POD_STATUS}) — siliniyor"
        terminate "$POD_ID"
        sleep "$INTERVAL"
        continue
        ;;
      *)
        # still provisioning: give it STARTUP_GRACE, then drop it
        if [ -n "$POD_CREATED" ]; then
          AGE=$(( $(date +%s) - $(date -d "$POD_CREATED" +%s 2>/dev/null || echo 0) ))
          if [ "$AGE" -gt "$STARTUP_GRACE" ]; then
            log "pod ${AGE}s dir acilmadi — siliniyor"
            terminate "$POD_ID"
            sleep "$INTERVAL"
            continue
          fi
        fi
        sleep "$INTERVAL"
        continue
        ;;
    esac
  fi

  # ---- no pod: try each GPU once
  for idx in "${!GPU_IDS[@]}"; do
    gpu="${GPU_IDS[$idx]}"
    price="${GPU_PRICES[$idx]}"
    BODY=$(jq -n --arg n "$POD_NAME" --arg g "$gpu" --arg t "$TEMPLATE_ID" \
      --argjson c "$GPU_CUDA" --arg cl "$CLOUD" '{
        name: $n, cloud: $cl,
        gpu: { id: $g, count: 1, allowedCudaVersions: $c },
        templateId: $t,
        disk: 50, startSsh: true }')
    api POST "/pods" "$BODY"
    log "deneme ${ATTEMPT}: ${gpu} -> HTTP ${HTTP}"

    if [ "$HTTP" = "201" ] || [ "$HTTP" = "202" ]; then
      NEW_ID=$(jq -r '.id // empty' "$RESP" 2>/dev/null)
      log "pod olustu: ${NEW_ID} (${gpu}) — GPU dogrulanacak"
      # No Telegram yet: an unverified pod is not news. The user hears about it
      # only once the GPU is confirmed and the installer starts.

      ST=""
      for i in $(seq 1 30); do
        api GET "/pods/${NEW_ID}"
        ST=$(jq -r '.status // "unknown"' "$RESP" 2>/dev/null)
        [ "$ST" = "RUNNING" ] && break
        case "$ST" in ERROR|EXITED|TERMINATED) break ;; esac
        sleep 10
      done

      if [ "$ST" = "RUNNING" ]; then
        gpu_works "$NEW_ID"
        case $? in
          0)
            log "GPU dogrulandi: ${gpu}"
            start_setup "$NEW_ID" "$gpu" "$price"
            exit 0
            ;;
          1)
            log "GPU YOK (3 net cevap) — siliniyor"
            # No Telegram: a rejected pod is routine, not an event the user
            # asked to hear about.
            terminate "$NEW_ID"
            ;;
          *)
            tg "⚠️ <b>GPU DOGRULANAMADI</b>
Pod: <code>${NEW_ID}</code> — ${gpu}
Konteynere erisilemedi, pod silinmedi. Elle bakin."
            exit 1
            ;;
        esac
      else
        log "pod RUNNING olmadi (${ST}) — siliniyor"
        terminate "$NEW_ID"
      fi
    elif [ "$HTTP" = "400" ] && grep -qi "no longer any instances" "$RESP"; then
      :
    else
      log "beklenmeyen cevap: $(head -c 200 "$RESP")"
    fi
  done

  sleep "$INTERVAL"
done

log "sure doldu, av bitti"
# Routine end of a run: the cron restarts it. No Telegram, the user asked for
# messages only when something actually happens.
exit 0
