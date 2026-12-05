#!/usr/bin/env bash
# Offline test for the gpu_works decision rule, using the function exactly as
# it ships in scripts/retry.sh with the network and clock stubbed out.
set -uo pipefail

SRC="${SRC:-$(dirname "$0")/retry.sh}"
BODY=$(sed -n '/^gpu_works() {/,/^}/p' "$SRC")
[ -n "$BODY" ] || { echo "FAIL: gpu_works not found"; exit 1; }

RUN=1
fail() { echo "FAIL [$RUN] $*"; exit 1; }

# Stubs: no API, no SSH, no sleeping.
log() { :; }
sleep() { :; }
api() { printf '%s' '{}' > "$RESP"; }
jq() { echo "2020-01-01T00:00:00Z"; }
SSH_KEY_FILE=$(mktemp)
GPU_SETTLE=90
SEQ=(); IDX=0
ssh_check() {
  local r=${SEQ[$IDX]:-3}
  IDX=$((IDX + 1))
  return "$r"
}
RESP=$(mktemp)
eval "$BODY"

run_case() { # name expected sequence...
  RUN="$1"; local want="$2"; shift 2
  SEQ=("$@"); IDX=0
  gpu_works dummy; local rc=$?
  [ "$rc" = "$want" ] || fail "expected rc=$want got rc=$rc (seq: ${SEQ[*]})"
  echo "PASS [$RUN] rc=$rc as expected"
}

# 1. A healthy card that only shows up on the fifth probe (the real bug: the
#    first probes answer "no GPU" while the driver is still loading).
run_case "late GPU is kept" 0 1 1 3 3 0

# 2. One early "no GPU" must not delete the pod.
run_case "single NONE is not a verdict" 0 1 0

# 3. Three NONE answers after the settle window is a verdict.
run_case "three NONE deletes" 1 1 1 1

# 4. Never reachable: keep the pod and report undecided, do not delete.
run_case "silent pod is undecided" 2 $(for i in $(seq 1 32); do echo 3; done)

# 5. NONE answers split by unknown ones still add up (bad is cumulative).
run_case "NONE across unknowns deletes" 1 1 3 1 3 1

rm -f "$RESP"
echo "all cases passed"
