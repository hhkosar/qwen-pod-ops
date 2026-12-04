#!/usr/bin/env bash
#
# pod-state.sh — prints "present" or "absent" for qwen-comic-pod.
# Exits non-zero when the API call fails, so callers never switch schedules
# based on a guess.
#
set -uo pipefail

API="https://api.runpod.io/v2"
: "${RUNPOD_API_KEY:?RUNPOD_API_KEY is required}"

RESP=/tmp/pod-state.json
HTTP=$(curl -sS -o "$RESP" -w '%{http_code}' \
  -H "Authorization: Bearer ${RUNPOD_API_KEY}" "${API}/pods")

[ "$HTTP" = "200" ] || { echo "error: HTTP ${HTTP}"; exit 1; }

if jq -e --arg n "qwen-comic-pod" \
  '[.pods[]? | select((.name // "") == $n)] | length > 0' "$RESP" >/dev/null 2>&1; then
  echo present
else
  echo absent
fi
