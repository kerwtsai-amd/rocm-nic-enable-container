#!/bin/bash
#
# Benchmark a live Infera stack from the login node, as often as you like.
#
# The expensive part of a benchmark is not the traffic, it is getting to the traffic: a queue
# wait, then ~5 minutes of weight load and torch.compile before the first token. That part
# belongs to run_apptainer.sh, held open with KEEP_ALIVE. This is only an HTTP client -- it
# reads the run's stack handle for the router URL and runs `vllm bench serve` right here, so a
# parameter sweep costs one stack startup instead of one per data point:
#
#   MODE=pd KEEP_ALIVE=1800 ./run_apptainer.sh       # window 1: bring the stack up, hold it
#   ./run/bench_client.sh --max-concurrency 8        # window 2: measure, adjust, repeat
#   ./run/bench_client.sh --max-concurrency 64
#   ./run/bench_client.sh --random-input-len 4096 --random-output-len 512 --num-prompts 512
#
# Flags are forwarded verbatim to `vllm bench serve`, appended after the defaults below.
# argparse lets the last occurrence of an option win, so anything passed here overrides a
# default. `vllm bench serve --help=all` lists what is available.
#
# Usage: ./run/bench_client.sh [--run-dir DIR] [--dry-run] [vllm bench serve flags...]
#
#   --run-dir DIR   benchmark this run instead of the newest still-running one
#   --dry-run       print the command that would run, then stop
#
# Env: BENCH_BACKEND (openai)  BENCH_ENDPOINT (/v1/completions)  BENCH_IGNORE_EOS (1)
#      BENCH_LABEL (<mode>)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${SCRIPT_DIR}/.." && pwd)"

RUN_DIR=""
DRY_RUN=0
PASSTHRU=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --run-dir) RUN_DIR="$2"; shift 2 ;;
    --run-dir=*) RUN_DIR="${1#*=}"; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) sed -n '2,26p' "${BASH_SOURCE[0]}" | sed 's/^# \?//'; exit 0 ;;
    *) PASSTHRU+=("$1"); shift ;;
  esac
done

job_state() { squeue -h -j "$1" -o '%T' 2>/dev/null | head -1; }
handle_jobid() { awk -F= '$1 == "INFERA_JOBID" { print $2; exit }' "$1"; }

# How long the stack has left. KEEP_ALIVE's deadline is the number that matters -- the job
# usually outlives the stack by design -- but it only exists once the launcher is done with the
# smoke test, so fall back to the job's walltime, which is the ceiling either way.
stack_left() {
  local deadline="${INFERA_RUN_DIR}/results/keep_until" left
  if [[ -r "${deadline}" ]]; then
    left=$(( $(cat "${deadline}") - $(date +%s) ))
    if (( left > 0 )); then
      printf '%dm%02ds of keep-alive' $((left / 60)) $((left % 60))
    else
      printf 'keep-alive expired, tearing down'
    fi
  else
    printf '%s of walltime' "$(squeue -h -j "${INFERA_JOBID}" -o '%L' 2>/dev/null || echo '?')"
  fi
}

# --- 1. find the stack ----------------------------------------------------
# run_apptainer.sh drops results/stack.env once the router is servable. Newest first, and only a
# handle whose job is still RUNNING counts: run directories of finished jobs stay on disk, and
# their URL is a node and port that something else may well be listening on by now.
if [[ -n "${RUN_DIR}" ]]; then
  HANDLE="${RUN_DIR%/}/results/stack.env"
  [[ -f "${HANDLE}" ]] || { echo "ERROR: no stack handle at ${HANDLE}" >&2; exit 1; }
  state="$(job_state "$(handle_jobid "${HANDLE}")")"
  if [[ "${state}" != "RUNNING" ]]; then
    echo "ERROR: job $(handle_jobid "${HANDLE}") for ${RUN_DIR} is ${state:-gone}, not RUNNING" >&2
    exit 1
  fi
else
  HANDLE=""
  while IFS= read -r candidate; do
    [[ "$(job_state "$(handle_jobid "${candidate}")")" == "RUNNING" ]] || continue
    HANDLE="${candidate}"
    break
  done < <(ls -1dt "${REPO}"/logs/run_*/results/stack.env 2>/dev/null || true)
  if [[ -z "${HANDLE}" ]]; then
    echo "ERROR: no live Infera stack found under ${REPO}/logs" >&2
    echo "       Start one and hold it open, then come back:" >&2
    echo "         KEEP_ALIVE=1800 ./run_apptainer.sh          # 1 node, mixed workers" >&2
    echo "         MODE=pd KEEP_ALIVE=1800 ./run_apptainer.sh  # 2 nodes, PD over RoCE" >&2
    exit 1
  fi
fi

# shellcheck source=/dev/null
source "${HANDLE}"

# The router advertises the node's management address, which the login node routes to, so the
# benchmark can just be an HTTP client here -- no Slurm step, nothing to schedule. If the router
# does not answer there is nothing to measure, so this is fatal rather than a warning.
if ! curl -fsS --max-time 5 "${INFERA_URL}/health" >/dev/null 2>&1; then
  echo "ERROR: ${INFERA_URL}/health did not answer" >&2
  echo "       Job ${INFERA_JOBID} is RUNNING, so the stack is probably past KEEP_ALIVE and" >&2
  echo "       tearing down; check ${INFERA_RUN_DIR}/logs/router.log" >&2
  exit 1
fi

# --- 2. compose the benchmark --------------------------------------------
STAMP="$(date +%Y%m%d_%H%M%S)"
BENCH_DIR="${INFERA_RUN_DIR}/results/bench"
mkdir -p "${BENCH_DIR}"
RESULT_JSON="bench_${STAMP}.json"
BENCH_LOG="${BENCH_DIR}/bench_${STAMP}.log"

# Defaults chosen so two runs are comparable: fixed output length (--ignore-eos, or a short
# answer would end the request early and flatter the throughput), a fixed seed, and warmups
# outside the measurement so the first request's cold path is not in the percentiles.
BENCH_ARGS=(
  --backend "${BENCH_BACKEND:-openai}"
  --endpoint "${BENCH_ENDPOINT:-/v1/completions}"
  --base-url "${INFERA_URL}"
  --model "${INFERA_MODEL}"
  --dataset-name random
  --random-input-len 1024
  --random-output-len 128
  --num-prompts 256
  --max-concurrency 16
  --request-rate inf
  --num-warmups 8
  --seed 0
  --ready-check-timeout-sec 60
  --percentile-metrics ttft,tpot,itl,e2el
  --metric-percentiles 50,95,99
  --label "${BENCH_LABEL:-${INFERA_MODE}}"
  --save-result --result-dir "${BENCH_DIR}" --result-filename "${RESULT_JSON}"
)
[[ "${BENCH_IGNORE_EOS:-1}" == "1" ]] && BENCH_ARGS+=( --ignore-eos )
BENCH_ARGS+=( "${PASSTHRU[@]}" )

# Same container hygiene the stack itself needs (see run_apptainer.sh common_env for why
# LD_LIBRARY_PATH and PYTHONNOUSERSITE are load-bearing here). HF_HOME is for the tokenizer:
# the random dataset builds prompts of an exact token length, so the client tokenizes too.
INNER="$(cat <<EOF
export LD_LIBRARY_PATH="/usr/lib/x86_64-linux-gnu\${LD_LIBRARY_PATH:+:\${LD_LIBRARY_PATH}}"
export PYTHONNOUSERSITE=1
export HF_HOME='${INFERA_HF_HOME}'
export HF_HUB_DISABLE_PROGRESS_BARS=1
export VLLM_CACHE_ROOT='${INFERA_RUN_DIR}/cache/bench/vllm'
export PYTHONUNBUFFERED=1
exec vllm bench serve $(printf '%q ' "${BENCH_ARGS[@]}")
EOF
)"

# No --writable-tmpfs: the client writes only to the bound run directory, and the overlay it
# sets up is what makes apptainer complain about fuse-overlayfs on the way out.
#
# When the stack serves local weights, --model is a path, and the client needs the tokenizer
# behind it to build prompts of an exact token length. Without the bind the path does not exist
# in the container, transformers falls back to reading it as a hub id, and the run dies with
#   OSError: Repo id must be in the form 'repo_name' or 'namespace/repo_name'
CMD=( apptainer exec -B "${INFERA_ROOT}" -B "${INFERA_HF_HOME}" )
[[ -d "${INFERA_MODEL}" ]] && CMD+=( -B "${INFERA_MODEL}" )
CMD+=( "${INFERA_SIF}" /bin/bash -c "${INNER}" )

echo "=== Infera benchmark client ===================================================="
echo "  stack   : job ${INFERA_JOBID} (${INFERA_MODE}) on ${INFERA_NODE0}${INFERA_NODE1:+,${INFERA_NODE1}}"
echo "  router  : ${INFERA_URL}"
echo "  model   : ${INFERA_MODEL}"
echo "  window  : $(stack_left)"
echo "  results : ${BENCH_DIR}/${RESULT_JSON}"
echo "  tuning  : ${PASSTHRU[*]:-(defaults)}"
echo "==============================================================================="

if (( DRY_RUN )); then
  printf '%q ' "${CMD[@]}"; echo
  exit 0
fi

# --- 3. drive it -----------------------------------------------------------
# The full command goes in the log, not the banner: it is 20 flags wide, and the point of the
# log is being able to see later exactly what produced a number.
printf 'vllm bench serve %s\n\n' "${BENCH_ARGS[*]}" > "${BENCH_LOG}"
set +e
"${CMD[@]}" 2>&1 | tee -a "${BENCH_LOG}"
rc=${PIPESTATUS[0]}
set -e

echo
if [[ ! -f "${BENCH_DIR}/${RESULT_JSON}" ]]; then
  echo "ERROR: benchmark produced no result file (rc=${rc}); see ${BENCH_LOG}" >&2
  exit 1
fi

# vllm already printed the readable table; this is the one line worth pasting into a
# comparison, read back from the json so the numbers are the saved ones. Input and output
# lengths are the measured averages, not what was asked for -- with --ignore-eos they agree,
# without it the difference is the point.
python3 - "${BENCH_DIR}/${RESULT_JSON}" <<'PY'
import json, sys

r = json.load(open(sys.argv[1]))
done = r.get("completed") or 0


def num(key, fmt="{:.2f}"):
    v = r.get(key)
    return fmt.format(v) if isinstance(v, (int, float)) else "-"


per_req = lambda key: f"{r[key] / done:.0f}" if done and key in r else "?"
failed = r.get("failed") or 0
print(
    f"{r.get('label', '?')}  concurrency={r.get('max_concurrency', 'unlimited')}  "
    f"requests={done}/{r.get('num_prompts', '?')}{f' ({failed} failed)' if failed else ''}  "
    f"isl~{per_req('total_input_tokens')} osl~{per_req('total_output_tokens')}  "
    f"{num('duration', '{:.1f}')}s"
)
print(f"  output tok/s {num('output_throughput')}   req/s {num('request_throughput')}"
      f"   total tok/s {num('total_token_throughput')}")
for name, key in (("TTFT", "ttft"), ("ITL ", "itl"), ("TPOT", "tpot"), ("E2E ", "e2el")):
    print(f"  {name} ms   mean {num(f'mean_{key}_ms')}   p50 {num(f'median_{key}_ms')}"
          f"   p99 {num(f'p99_{key}_ms')}")
PY

echo
echo "json: ${BENCH_DIR}/${RESULT_JSON}"
echo "log : ${BENCH_LOG}"
echo "stack: job ${INFERA_JOBID} has $(stack_left) left -- change a flag and run again"
exit "${rc}"
