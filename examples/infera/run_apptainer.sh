#!/bin/bash
#SBATCH -J infera
#SBATCH -N 1
#SBATCH --partition=mi3002x
#SBATCH --ntasks-per-node=1
#SBATCH --gres=gpu:2
#SBATCH -t 1:00:00
#
# No --mem / --cpus-per-task here: sites that share nodes between jobs usually size both from the
# requested GPU count, and asking for --mem=0 on a shared partition would claim memory the job has
# no business holding. Add them if your site does not do this.
#
# ROCm Infera (OpenAI-compatible router + vLLM engine workers) under Slurm + Apptainer.
#
# Two topologies, selected with MODE=:
#
#   MODE=mixed (default, 1 node)  etcd + router + N mixed workers, each worker doing its own
#                                 prefill and decode. This is the upstream quickstart, minus
#                                 Docker. No RDMA involved.
#   MODE=pd    (2 nodes)          Prefill/decode disaggregation: prefill worker on node 0,
#                                 decode worker on node 1, KV cache moved P->D over the
#                                 Broadcom bnxt_re 400G RoCEv2 fabric with Mooncake.
#
# Neither mode needs Kubernetes. Infera's production plane (--discovery-backend kubernetes +
# a NATS broker) is one of several backends; here the whole stack coordinates through a
# single-node etcd (--discovery-backend etcd --request-transport http), which is also what
# Infera's own PD e2e suite does on Slurm (tests/e2e/harness/cluster.py upstream).
#
# The PARTITION defaults below are placeholders from one site's Slurm configuration; set
# PARTITION (and the #SBATCH line above) to your own.
#
# Usage: ./run_apptainer.sh                        # 1-node, 2 mixed workers, Qwen3-0.6B
#   MODE=pd PARTITION=<multi-node> ./run_apptainer.sh   # 2-node PD over RoCE
#   WORKERS=8 PARTITION=<8-gpu> GPUS=8 ./run_apptainer.sh
#   MODEL=Qwen/Qwen3-8B TP=2 ./run_apptainer.sh
#   KEEP_ALIVE=600 ./run_apptainer.sh              # leave the endpoint up 10 min after the smoke test

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# REPO resolution, robust to `./run_apptainer.sh` and a direct `sbatch run_apptainer.sh`:
# sbatch re-execs from a spool copy, where BASH_SOURCE no longer points at the checkout, so
# submit mode exports INFERA_REPO to pin it for job mode.
if [[ -n "${INFERA_REPO:-}" ]]; then
  REPO="${INFERA_REPO}"
elif [[ -n "${SLURM_JOB_ID:-}" && -n "${SLURM_SUBMIT_DIR:-}" ]]; then
  REPO="${SLURM_SUBMIT_DIR}"
else
  REPO="${SCRIPT_DIR}"
fi
ROOT="$(cd "${REPO}/../.." && pwd)"

MODE="${MODE:-mixed}"
SIF="${INFERA_SIF:-${REPO}/infera.sif}"
ETCD_SIF="${ETCD_SIF:-${REPO}/etcd.sif}"

MODEL="${MODEL:-Qwen/Qwen3-0.6B}"

# MODEL is either a HuggingFace id (Qwen/Qwen3-8B, downloaded into HF_HOME) or a directory of
# weights you already have. A directory has to be bind-mounted into the container, and under
# MODE=pd it has to live where both nodes can see it -- $WORK or $HOME, not a node's /tmp.
# Resolved here, above the submit/job split, so both the sbatch export and the bind agree.
MODEL_BIND=""
if [[ -d "${MODEL}" ]]; then
  MODEL="$(cd "${MODEL}" && pwd -P)"
  MODEL_BIND="${MODEL}"
  if [[ ! -f "${MODEL}/config.json" ]]; then
    echo "ERROR: ${MODEL} has no config.json -- not a HuggingFace model directory" >&2
    exit 1
  fi
elif [[ "${MODEL}" == /* || "${MODEL}" == .* || "${MODEL}" == "~"* ]]; then
  echo "ERROR: MODEL looks like a path but is not a directory: ${MODEL}" >&2
  exit 1
fi

# Tokenizer the router uses for its prefix hashing. Any small model works; sharing the
# served model's tokenizer keeps the KV-aware prefix hashes consistent with the workers.
ROUTER_TOKENIZER="${ROUTER_TOKENIZER:-${MODEL}}"
TP="${TP:-1}"
MAX_TOKENS="${MAX_TOKENS:-64}"
# Decode-side batch ceiling in MODE=pd. It is also a benchmark ceiling: a client asking for
# more concurrency than this just queues, and the extra requests show up as TTFT.
MAX_NUM_SEQS="${MAX_NUM_SEQS:-64}"
# Appended to every engine worker's command line, last, so it overrides what the launcher sets.
# Where a big MoE wants --enable-expert-parallel, or a long-context model --max-model-len.
# Propagated to the job by sbatch --export=ALL, so it may contain spaces and commas.
ENGINE_ARGS="${ENGINE_ARGS:-}"
# How long to wait for a worker to load weights and register (cold HF download included).
READY_TIMEOUT="${READY_TIMEOUT:-900}"
# Seconds to hold the endpoint open after the smoke test, for poking at it by hand.
KEEP_ALIVE="${KEEP_ALIVE:-0}"

case "${MODE}" in
  mixed)
    WORKERS="${WORKERS:-2}"
    NODES=1
    PARTITION="${PARTITION:-mi3002x}"
    GPUS="${GPUS:-$((WORKERS * TP))}"
    # Mixed workers publish their prefix cache over zmq, so the router can route by cache hit.
    ROUTER_POLICY="${ROUTER_POLICY:-kv-aware}"
    ROUTER_KV_ARGS="--kv-event-transport zmq"
    ;;
  pd)
    # One prefill + one decode worker, one per node -- so PARTITION has to be one your site lets
    # a job span two nodes on, which is not always the default 8-GPU partition.
    WORKERS=2
    NODES=2
    PARTITION="${PARTITION:-mi3008xl}"
    GPUS="${GPUS:-8}"
    # PD workers run --no-enable-kv-events (the KV moves over RDMA, not through the router), so
    # kv-aware would have no feed to route on. Same choice upstream's PD e2e makes.
    ROUTER_POLICY="${ROUTER_POLICY:-round-robin}"
    ROUTER_KV_ARGS=""
    ;;
  *)
    echo "ERROR: MODE must be 'mixed' or 'pd' (got '${MODE}')" >&2
    exit 1
    ;;
esac
TIME="${TIME:-1:00:00}"

# Weights are shared state, not job state: keep them on $WORK so every run reuses one cache.
if [[ -z "${HF_HOME:-}" ]]; then
  HF_HOME="${WORK:-${HOME}}/hf-cache"
fi

if [[ ! -f "${SIF}" ]]; then
  echo "ERROR: image not found: ${SIF} (build it with 'make infera' from the repo root)" >&2
  exit 1
fi
if [[ ! -f "${ETCD_SIF}" ]]; then
  echo "ERROR: etcd image not found: ${ETCD_SIF} (build it with 'make infera-etcd')" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Submit mode: not yet inside a Slurm job -> make the run folder and sbatch.
# ---------------------------------------------------------------------------
if [[ -z "${SLURM_JOB_ID:-}" ]]; then
  RUN_DIR="${REPO}/logs/run_$(date +%Y%m%d_%H%M%S)_$$"
  mkdir -p "${RUN_DIR}/logs" "${RUN_DIR}/results"
  echo "Run directory: ${RUN_DIR}"
  echo "  mode=${MODE} model=${MODEL} workers=${WORKERS} tp=${TP}"
  echo "  nodes=${NODES} partition=${PARTITION} gpus/node=${GPUS} time=${TIME}"
  exec sbatch \
    --nodes="${NODES}" \
    --partition="${PARTITION}" \
    --gres="gpu:${GPUS}" \
    --time="${TIME}" \
    --output="${RUN_DIR}/logs/slurm-%j.out" \
    --error="${RUN_DIR}/logs/slurm-%j.err" \
    --export=ALL,INFERA_REPO="${REPO}",INFERA_SIF="${SIF}",ETCD_SIF="${ETCD_SIF}",RUN_DIR="${RUN_DIR}",MODE="${MODE}",MODEL="${MODEL}",ROUTER_TOKENIZER="${ROUTER_TOKENIZER}",WORKERS="${WORKERS}",TP="${TP}",GPUS="${GPUS}",ROUTER_POLICY="${ROUTER_POLICY}",MAX_TOKENS="${MAX_TOKENS}",MAX_NUM_SEQS="${MAX_NUM_SEQS}",READY_TIMEOUT="${READY_TIMEOUT}",KEEP_ALIVE="${KEEP_ALIVE}",HF_HOME="${HF_HOME}" \
    "$0"
fi

# ---------------------------------------------------------------------------
# Job mode: running inside the Slurm allocation, on the first allocated node.
# ---------------------------------------------------------------------------
RUN_DIR="${RUN_DIR:-${REPO}/logs/run_$(date +%Y%m%d_%H%M%S)}"
LOG_DIR="${RUN_DIR}/logs"
RESULTS_DIR="${RUN_DIR}/results"
CACHE_DIR="${RUN_DIR}/cache"
mkdir -p "${LOG_DIR}" "${RESULTS_DIR}" "${CACHE_DIR}" "${HF_HOME}"

mapfile -t NODE_LIST < <(scontrol show hostnames "${SLURM_JOB_NODELIST}")
NODE0="${NODE_LIST[0]}"
NODE1="${NODE_LIST[1]:-}"
if [[ "${MODE}" == "pd" && -z "${NODE1}" ]]; then
  echo "ERROR: MODE=pd needs 2 nodes; allocation has ${SLURM_JOB_NODELIST}" >&2
  echo "       Set PARTITION to one that allows a 2-node allocation." >&2
  exit 1
fi

# A node's control-plane address: the management NIC, which is what the hostname resolves to
# (the RoCE rails are a separate data plane). Skip 127.* -- a node resolves ITSELF to 127.0.1.1,
# and etcd/router advertised on loopback are invisible to the other node.
# `|| true` because pipefail turns an unresolvable name into a fatal error before the caller
# gets to print a useful message.
node_ip() { getent hosts "$1" | awk '$1 !~ /^127\./ {print $1; exit}' || true; }
IP0="$(node_ip "${NODE0}")"
IP1="${NODE1:+$(node_ip "${NODE1}")}"
if [[ -z "${IP0}" || ( "${MODE}" == "pd" && -z "${IP1}" ) ]]; then
  echo "ERROR: could not resolve a routable IP for ${NODE0} ${NODE1}" >&2
  exit 1
fi

# Ports derived from the job id so two concurrent runs (and any other tenant of a shared
# node) never collide; all overridable.
PORT_BASE="${PORT_BASE:-$((20000 + SLURM_JOB_ID % 10000))}"
ETCD_PORT="${ETCD_PORT:-${PORT_BASE}}"
ETCD_PEER_PORT="${ETCD_PEER_PORT:-$((PORT_BASE + 1))}"
SERVER_PORT="${SERVER_PORT:-$((PORT_BASE + 2))}"
BOOTSTRAP_PORT="${BOOTSTRAP_PORT:-$((PORT_BASE + 8))}"
WORKER_PORT_BASE="${WORKER_PORT_BASE:-$((PORT_BASE + 10))}"
ETCD_ENDPOINT="${IP0}:${ETCD_PORT}"
ETCD_PREFIX="/infera/slurm-${SLURM_JOB_ID}/"
SERVER_URL="http://${IP0}:${SERVER_PORT}"

echo "=== Infera on Slurm + Apptainer ==============================================="
echo "  mode        : ${MODE}"
echo "  job         : ${SLURM_JOB_ID} on ${SLURM_JOB_NODELIST}"
echo "  node0       : ${NODE0} (${IP0})  etcd + router$([[ ${MODE} == pd ]] && echo ' + prefill')"
[[ -n "${NODE1}" ]] && echo "  node1       : ${NODE1} (${IP1})  decode" || true
echo "  model       : ${MODEL}  (TP=${TP})"
echo "  router      : ${SERVER_URL}  policy=${ROUTER_POLICY}"
echo "  etcd        : ${ETCD_ENDPOINT}  prefix=${ETCD_PREFIX}"
echo "  image       : ${SIF}"
echo "  HF_HOME     : ${HF_HOME}"
echo "  logs        : ${LOG_DIR}"
echo "==============================================================================="

# Silence amdgpu.ids warnings when the host provides libdrm (compute nodes usually do).
BINDS=( -B "${ROOT}" -B "${HF_HOME}" )
[[ -n "${MODEL_BIND}" ]] && BINDS+=( -B "${MODEL_BIND}" )
if [[ -r /usr/share/libdrm/amdgpu.ids ]]; then
  BINDS+=( -B "/usr/share/libdrm:/opt/amdgpu/share/libdrm" )
fi

# `--rocm` binds the host's ROCm userspace over the image's own. The engine image ships a
# complete ROCm (7.2.3) matched to its torch build, and /dev/kfd + /dev/dri are visible without
# it, so set APPTAINER_ROCM=0 if the host stack ever shadows something the engine needs.
GPU_ARGS=()
if [[ "${APPTAINER_ROCM:-1}" == "1" ]]; then GPU_ARGS=( --rocm ); fi

# The same idea for the NIC: the host's own userspace RDMA provider, bound over the image's when
# this node has one installed, so the provider and the kernel driver it shares a private ABI with
# cannot disagree (see scripts/nic-host-binds.sh). Empty on a host without one, and the image's own
# provider is used unchanged; ROCM_NIC_BIND=off forces that. Passed to the steps running the engine
# image, not to etcd -- that one is distroless and has no use for RDMA.
NIC_ARGS=()
NIC_BINDS_SH="${NIC_BINDS_SH:-${REPO}/../../scripts/nic-host-binds.sh}"
if [[ -r "${NIC_BINDS_SH}" ]]; then
  read -r -a NIC_ARGS <<< "$(bash "${NIC_BINDS_SH}")"
else
  echo "NOTE: ${NIC_BINDS_SH} not found; using the RDMA provider built into the image" >&2
fi

# Common env for anything running infera inside the container. Caches go to the run dir:
# the image is read-only and --writable-tmpfs is too small for a torch/triton compile cache.
#
# The LD_LIBRARY_PATH line is load-bearing wherever apptainer.conf sets
# `always use rocm = yes`: the host's ROCm/OpenCL/libdrm/libnuma are then injected into
# /.singularity.d/libs for EVERY container whether or not --rocm was passed (there is no
# --no-rocm to opt out). That directory lands in LD_LIBRARY_PATH, which is searched before the
# default path, so the host's libnuma.so.1 (Ubuntu 24.04, GLIBC_2.38) shadows the engine
# image's own (Ubuntu 22.04, GLIBC_2.35) and torch dies at import:
#   ImportError: /lib/x86_64-linux-gnu/libc.so.6: version `GLIBC_2.38' not found
#     (required by /.singularity.d/libs/libnuma.so.1)
# Naming the container's multiarch dir explicitly puts it ahead of the injected set.
#
# PYTHONNOUSERSITE matters for the same reason: apptainer bind-mounts \$HOME, the host's python
# is also 3.12, so ~/.local/lib/python3.12/site-packages lands on the container's sys.path and
# a host-installed package silently overrides the image's own --
#   ImportError: cannot import name 'NamespaceTool' from 'openai.types.responses'
#     (/home/<user>/.local/lib/python3.12/site-packages/openai/...)
#
# HIP_PATH: rocm/infera:vllm-v0.1.1 ships ROCm 7.2.3 but bakes HIP_PATH=/opt/rocm-7.2.0 into
# its environment, a directory that does not exist in the image. hipconfig then reports no
# version, AITER (which infera enables by default) parses that empty string, and the engine
# dies before it ever loads the model:
#   ValueError: invalid literal for int() with base 10: ''   [aiter/jit/utils/cpp_extension.py]
#   pydantic_core.ValidationError: 1 validation error for VllmConfig
# base.def repairs this at build time; repeated here so INFERA_SIF can also point at a
# stock `apptainer pull docker://rocm/infera:...` image.
#
# The Triton and Inductor caches must stay on node-local disk. They are written by every rank of
# a worker at once, and on a shared parallel filesystem a rename is not necessarily atomic as seen
# from another reader, so one rank picks up a half-written kernel object and takes the engine down:
#   InductorError: Failed to run autotuning code block:
#     [Errno 2] No such file or directory: '.../triton_poi_fused_1.hsaco'
# The surviving ranks then wait on it forever ("No available shared memory broadcast block found").
# This is not something per-step directories fix -- at TP=8 the eight ranks of one worker race
# each other. Renames are atomic on node-local /tmp; the job id and step name keep concurrent runs
# apart. vLLM's own cache root can stay on the shared filesystem
# because vLLM gives each rank its own subdirectory under it (rank_<n>_<dp>), and HF_HOME is
# shared safely too -- huggingface_hub locks properly.
common_env() { # <step-name>
  cat <<EOF
export LD_LIBRARY_PATH="/usr/lib/x86_64-linux-gnu\${LD_LIBRARY_PATH:+:\${LD_LIBRARY_PATH}}"
export PYTHONNOUSERSITE=1
[ -f "\${HIP_PATH:-}/share/hip/version" ] || export HIP_PATH="\${ROCM_PATH:-/opt/rocm}"
export HF_HOME='${HF_HOME}'
export HF_HUB_DISABLE_PROGRESS_BARS=1
export VLLM_CACHE_ROOT='${CACHE_DIR}/$1/vllm'
export TRITON_CACHE_DIR='/tmp/infera-${SLURM_JOB_ID}/$1/triton'
export TORCHINDUCTOR_CACHE_DIR='/tmp/infera-${SLURM_JOB_ID}/$1/inductor'
export PYTHONUNBUFFERED=1
EOF
}

# Mooncake KV-registration env for the PD data plane, mode A: bare ibv_reg_mr against a
# peer-memory module. Where `ib_peer_mem` is loaded with bnxt_re registered against it,
# a device pointer registers directly -- nothing is pinned, the KV
# pool is not duplicated, and every 400G rail can carry KV. Confirm on a node with:
#   python3 -m infera.tools.preflight.mooncake_mode
#
# MC_GID_INDEX=3 is the local fabric's IPv4-mapped RoCEv2 GID (bnxt_re puts it at index 3;
# infera defaults to 1, which is the ionic layout and would not resolve here). Same index
# the rccl-tests example uses for NCCL_IB_GID_INDEX.
PD_RDMA_ENV=$(cat <<EOF
export MC_GID_INDEX=3
export MC_DISABLE_HIP_TRANSPORT=1
export MOONCAKE_DISABLE_HIP_DMABUF=1
export NCCL_IB_DISABLE=1
export VLLM_MOONCAKE_BOOTSTRAP_PORT=${BOOTSTRAP_PORT}
EOF
)

# --- process bookkeeping ---------------------------------------------------
# Every process of the stack is its own Slurm step, placed on a named node. --overlap is what
# lets them share the allocation: without it the second step would queue behind the first.
# Each step must ask for the CPUs explicitly too, or it is confined to one core and the engine
# crawls (weight load, tokenizer, the vLLM scheduler are all CPU-bound).
STEP_CPUS="${STEP_CPUS:-${SLURM_CPUS_ON_NODE:-8}}"
PIDS=()
STEP_NAMES=()
launch() { # launch <node> <logfile> <sif> [apptainer args...] -- <argv...>
  local node="$1" log="$2" sif="$3"; shift 3
  local aargs=()
  while [[ $# -gt 0 && "$1" != "--" ]]; do aargs+=("$1"); shift; done
  shift
  srun --overlap --nodes=1 --ntasks=1 --nodelist="${node}" \
    --cpus-per-task="${STEP_CPUS}" --job-name="infera-${SLURM_JOB_ID}" \
    apptainer exec --writable-tmpfs "${aargs[@]}" "${BINDS[@]}" "${sif}" "$@" \
    >"${log}" 2>&1 &
  PIDS+=($!)
  STEP_NAMES+=("$(basename "${log}" .log)")
}

# Find the first launched step that is no longer running, reporting through a global rather
# than stdout because `jobs`/`kill -0` are only reliable in the shell that owns the jobs. A dead
# step is always fatal here, so the waits below can give up immediately instead of polling a
# stack that will never assemble -- a worker that fails to load its weights would otherwise
# burn the whole READY_TIMEOUT in silence.
DEAD_STEP=""
dead_step() {
  local i
  for i in "${!PIDS[@]}"; do
    if ! kill -0 "${PIDS[i]}" 2>/dev/null; then
      DEAD_STEP="${STEP_NAMES[i]}"
      return 0
    fi
  done
  return 1
}

report_dead_step() {
  echo "ERROR: step '${DEAD_STEP}' exited early -- see ${LOG_DIR}/${DEAD_STEP}.log" >&2
  tail -n 15 "${LOG_DIR}/${DEAD_STEP}.log" >&2 || true
}

# A worker whose engine dies is not the same as a step that exits. When one rank of a
# tensor-parallel worker fails, the others sit in a shared-memory barrier waiting for it, so the
# srun step stays alive and every PID still looks healthy -- the whole READY_TIMEOUT then burns
# in silence. These markers are unrecoverable, so treat them as the step being gone.
# Strings vLLM actually emits (v1/executor/multiproc_executor.py, v1/engine/core.py). Kept
# literal and narrow: a fuzzy match like "out of memory" also fires on the benign OOM retries
# hipblaslt logs while autotuning, and aborting a healthy run is worse than waiting for one.
FATAL_MARKERS='InductorError|died unexpectedly|WorkerProc failed|WorkerProc initialization failed|EngineCore failed to start|Executor failed\.|torch\.OutOfMemoryError'
worker_fatal() {
  local log
  for log in "${WORKER_LOGS[@]}"; do
    [[ -f "${log}" ]] || continue
    if grep -aqE "${FATAL_MARKERS}" "${log}"; then
      DEAD_STEP="$(basename "${log}" .log)"
      return 0
    fi
  done
  return 1
}

cleanup() {
  local rc=$?
  echo
  echo "--- tearing down (${#PIDS[@]} steps) ---"
  # Reverse order: workers first so they deregister before the router and etcd go away.
  for ((i = ${#PIDS[@]} - 1; i >= 0; i--)); do
    kill "${PIDS[i]}" 2>/dev/null || true
  done
  for _ in $(seq 20); do
    [[ -z "$(jobs -pr)" ]] && break
    sleep 1
  done
  [[ -n "$(jobs -pr)" ]] && { kill -9 $(jobs -pr) 2>/dev/null || true; } || true
  exit "${rc}"
}
trap cleanup EXIT INT TERM

# This script runs on node 0, where the router and etcd listen, so plain curl reaches them.
# Fall back to the image's curl on a host without one.
if command -v curl >/dev/null 2>&1; then
  api() { curl -sS --max-time 120 "$@"; }
else
  api() { apptainer exec "${SIF}" curl -sS --max-time 120 "$@"; }
fi

wait_http() { # wait_http <url> <timeout> <what>
  local url="$1" timeout="$2" what="$3" waited=0
  while (( waited < timeout )); do
    if api -f -o /dev/null "${url}" 2>/dev/null; then
      echo "[ready] ${what} (${waited}s)"
      return 0
    fi
    if dead_step; then report_dead_step; return 1; fi
    sleep 5; waited=$((waited + 5))
  done
  echo "ERROR: ${what} not ready after ${timeout}s (${url})" >&2
  return 1
}

wait_workers() { # wait_workers <count> <timeout>
  # Count ACTIVE workers, not registry entries: a worker appears in /v1/workers while it is
  # still loading weights, and routing a request to it then fails.
  # grep -o | wc -l, not grep -c: the registry is a single JSON line, so counting matching
  # LINES would report 1 no matter how many workers are up. `|| true` because until the first
  # worker registers there is nothing to match, and pipefail would make that fatal.
  local want="$1" timeout="$2" waited=0 got
  while (( waited < timeout )); do
    got="$(api "${SERVER_URL}/v1/workers" 2>/dev/null | grep -oE '"status": *"active"' | wc -l || true)"
    if [[ "${got}" == "${want}" ]]; then
      echo "[ready] ${got}/${want} workers active (${waited}s)"
      return 0
    fi
    if dead_step || worker_fatal; then report_dead_step; return 1; fi
    sleep 10; waited=$((waited + 10))
    if (( waited % 60 == 0 )); then echo "[wait] ${got:-0}/${want} active workers after ${waited}s"; fi
  done
  echo "ERROR: only ${got:-0}/${want} workers registered after ${timeout}s" >&2
  return 1
}

# Pre-flight: is the RDMA provider in play the one this host's kernel driver expects? A mismatch
# hides the NICs from libibverbs, and Mooncake then cannot move the KV cache P->D over RoCE. Run
# with the binds above, so it reports what the workers will actually load. Warn and continue; the
# guard keeps it quiet on older images.
apptainer exec "${NIC_ARGS[@]}" "${SIF}" \
  sh -c 'command -v rocm-nic-check >/dev/null && rocm-nic-check' || true

# --- 1. etcd (node 0) -----------------------------------------------------
# The registry every server and worker coordinates through. Advertised on the management IP,
# not loopback, so the decode node can reach it.
# The etcd image is distroless -- no shell to wrap the command in, so the binary is exec'd
# directly with its flags.
echo "--- starting etcd on ${NODE0} ---"
launch "${NODE0}" "${LOG_DIR}/etcd.log" "${ETCD_SIF}" -- \
  etcd --name "infera-${SLURM_JOB_ID}" --data-dir "${RUN_DIR}/etcd" \
  --listen-client-urls "http://0.0.0.0:${ETCD_PORT}" \
  --advertise-client-urls "http://${IP0}:${ETCD_PORT}" \
  --listen-peer-urls "http://${IP0}:${ETCD_PEER_PORT}" \
  --initial-advertise-peer-urls "http://${IP0}:${ETCD_PEER_PORT}" \
  --initial-cluster "infera-${SLURM_JOB_ID}=http://${IP0}:${ETCD_PEER_PORT}"
wait_http "http://${ETCD_ENDPOINT}/health" 120 "etcd"

# --- 2. router / OpenAI server (node 0) -----------------------------------
# Holds the router, not the model. The three transport flags are the no-broker path: etcd
# discovery instead of the k8s API, plain HTTP instead of NATS. Every worker repeats them.
echo "--- starting router on ${NODE0} ---"
launch "${NODE0}" "${LOG_DIR}/router.log" "${SIF}" "${NIC_ARGS[@]}" -- /bin/bash -c "$(cat <<EOF
set -e
$(common_env router)
exec python3 -m infera.server \
  --host 0.0.0.0 --port ${SERVER_PORT} \
  --etcd-endpoint '${ETCD_ENDPOINT}' --etcd-prefix '${ETCD_PREFIX}' \
  --router-tokenizer-path '${ROUTER_TOKENIZER}' \
  --router-policy '${ROUTER_POLICY}' \
  --discovery-backend etcd --request-transport http ${ROUTER_KV_ARGS}
EOF
)"
wait_http "${SERVER_URL}/health" 300 "router"

# --- 3. engine workers ----------------------------------------------------
WORKER_LOGS=()
if [[ "${MODE}" == "mixed" ]]; then
  # N mixed workers on one node, TP GPUs each, disjoint HIP_VISIBLE_DEVICES ranges. KV
  # events go to the router over zmq so --router-policy kv-aware can see each worker's
  # prefix cache.
  for ((w = 0; w < WORKERS; w++)); do
    port=$((WORKER_PORT_BASE + w))
    gpus="$(seq -s, $((w * TP)) $(( (w + 1) * TP - 1 )))"
    log="${LOG_DIR}/worker${w}.log"
    WORKER_LOGS+=("${log}")
    echo "--- starting worker ${w} on ${NODE0} (GPU ${gpus}, port ${port}) ---"
    launch "${NODE0}" "${log}" "${SIF}" "${GPU_ARGS[@]}" "${NIC_ARGS[@]}" -- /bin/bash -c "$(cat <<EOF
set -e
$(common_env "worker${w}")
export HIP_VISIBLE_DEVICES='${gpus}'
exec python3 -m infera.engine.vllm \
  --model '${MODEL}' --host 0.0.0.0 --port ${port} --advertise-host '${IP0}' \
  --tensor-parallel-size ${TP} --trust-remote-code \
  --etcd-endpoint '${ETCD_ENDPOINT}' --etcd-prefix '${ETCD_PREFIX}' \
  --discovery-backend etcd --request-transport http --kv-event-transport zmq ${ENGINE_ARGS}
EOF
)"
  done
else
  # PD disaggregation. Prefill (kv_producer) on node 0, decode (kv_consumer) on node 1; the
  # KV cache moves P->D over Mooncake RDMA, so KV events are off (--no-enable-kv-events):
  # the router does not need prefix hashes to place a PD request.
  gpus="$(seq -s, 0 $((TP - 1)))"
  i=0
  for spec in "PREFILL ${NODE0} ${IP0} kv_producer" "DECODE ${NODE1} ${IP1} kv_consumer"; do
    read -r role node ip kv_role <<<"${spec}"
    port=$((WORKER_PORT_BASE + i)); i=$((i + 1))
    role_lc="$(echo "${role}" | tr 'A-Z' 'a-z')"
    log="${LOG_DIR}/${role_lc}.log"
    WORKER_LOGS+=("${log}")
    echo "--- starting ${role} worker on ${node} (${ip}, GPU ${gpus}, port ${port}) ---"
    launch "${node}" "${log}" "${SIF}" "${GPU_ARGS[@]}" "${NIC_ARGS[@]}" -- /bin/bash -c "$(cat <<EOF
set -e
$(common_env "${role_lc}")
${PD_RDMA_ENV}
export HIP_VISIBLE_DEVICES='${gpus}'
# Mooncake must bind this node's own address for its bootstrap handshake; vLLM's default
# picks the default-route NIC, which on a multi-homed node is the wrong one.
export VLLM_HOST_IP='${ip}'
# Rail-optimized KV placement. Without this infera's own default pins every GPU to the
# storage NIC on this fabric -- see run/mooncake_topo.py.
export MC_CUSTOM_TOPO_JSON="\$(python3 '${REPO}/run/mooncake_topo.py' '${CACHE_DIR}/mc_topo_${role_lc}.json')"
echo "[${role}] MC_CUSTOM_TOPO_JSON=\${MC_CUSTOM_TOPO_JSON}"
cat "\${MC_CUSTOM_TOPO_JSON}"
exec python3 -m infera.engine.vllm \
  --model '${MODEL}' --host 0.0.0.0 --port ${port} --advertise-host '${ip}' \
  --tensor-parallel-size ${TP} --trust-remote-code --max-num-seqs ${MAX_NUM_SEQS} \
  --etcd-endpoint '${ETCD_ENDPOINT}' --etcd-prefix '${ETCD_PREFIX}' \
  --discovery-backend etcd --request-transport http \
  --no-enable-kv-events \
  --kv-transfer-config '{"kv_connector":"MooncakeConnector","kv_role":"${kv_role}"}' ${ENGINE_ARGS}
EOF
)"
  done
fi

wait_workers "${WORKERS}" "${READY_TIMEOUT}"
api "${SERVER_URL}/v1/workers" > "${RESULTS_DIR}/workers.json" || true
echo "[info] worker registry -> ${RESULTS_DIR}/workers.json"

# --- 3b. stack handle -----------------------------------------------------
# Everything run/bench_client.sh needs to attach to this live stack, written the moment the
# stack is servable rather than at the end, so a client can start while the smoke test runs.
# Sourceable rather than parsed: the router URL and job id have to survive verbatim.
cat > "${RESULTS_DIR}/stack.env" <<EOF
# Infera stack handle -- source this, or point run/bench_client.sh at ${RUN_DIR}
INFERA_JOBID=${SLURM_JOB_ID}
INFERA_MODE=${MODE}
INFERA_NODE0=${NODE0}
INFERA_NODE1=${NODE1}
INFERA_URL=${SERVER_URL}
INFERA_MODEL=${MODEL}
INFERA_SIF=${SIF}
INFERA_ROOT=${ROOT}
INFERA_HF_HOME=${HF_HOME}
INFERA_RUN_DIR=${RUN_DIR}
EOF
echo "[info] stack handle   -> ${RESULTS_DIR}/stack.env"

# --- 4. smoke test --------------------------------------------------------
echo "--- smoke test ---"
# enable_thinking=false keeps a reasoning model (Qwen3 and friends) from spending the whole
# token budget inside <think>, so the smoke test shows a real answer. Chat templates that do not
# read the flag ignore it.
chat() { # chat <prompt> <outfile>
  api -X POST "${SERVER_URL}/v1/chat/completions" \
    -H 'Content-Type: application/json' \
    -d "{\"model\":\"${MODEL}\",\"messages\":[{\"role\":\"user\",\"content\":\"$1\"}],\"max_tokens\":${MAX_TOKENS},\"temperature\":0,\"chat_template_kwargs\":{\"enable_thinking\":false}}" \
    > "$2" || true
  echo "  Q: $1"
  echo "  A: $(grep -o '"content":"[^"]*"' "$2" | head -1 | sed 's/^"content":"//; s/"$//' || true)"
}
chat "What is 1+1? Answer with just the number." "${RESULTS_DIR}/chat1.json"
# Second request, same prefix: in mixed mode --router-policy kv-aware should send it to the
# worker that already holds the prefix; in PD mode it re-exercises the P->D KV transfer.
chat "What is 1+1? Answer with just the number. Then say why." "${RESULTS_DIR}/chat2.json"

if ! grep -q '"choices"' "${RESULTS_DIR}/chat1.json"; then
  echo "ERROR: chat completion did not return choices; see ${RESULTS_DIR}/chat1.json" >&2
  exit 1
fi
echo "[ok] router served an OpenAI-style completion"

# --- 5. PD transport verification ----------------------------------------
# Correctness alone cannot tell RDMA from a silent TCP fallback: Mooncake still delivers the
# KV either way. The worker log is the only place the two differ.
if [[ "${MODE}" == "pd" ]]; then
  echo "--- KV transport ---"
  rdma_ok=1
  for log in "${WORKER_LOGS[@]}"; do
    name="$(basename "${log}" .log)"
    if grep -q 'Topology discovery complete\. Found 0 HCAs' "${log}"; then
      echo "[FAIL] ${name}: Mooncake found 0 HCAs -> KV went over TCP"
      rdma_ok=0
      continue
    fi
    kinds="$(grep -o 'installTransport, type=[a-z]*' "${log}" | sed 's/.*=//' | sort -u | paste -sd, - || true)"
    if [[ -z "${kinds}" ]]; then
      echo "[warn] ${name}: no Mooncake transport banner in the log (unverified)"
    elif [[ "${kinds}" == "rdma" ]]; then
      echo "[ok]   ${name}: installTransport=rdma"
    else
      echo "[FAIL] ${name}: installTransport=${kinds} (expected rdma alone)"
      rdma_ok=0
    fi
  done
  {
    echo "mode=pd model=${MODEL} nodes=${NODE0},${NODE1}"
    echo "rdma_verified=${rdma_ok}"
  } > "${RESULTS_DIR}/pd_transport.txt"
  (( rdma_ok )) || { echo "ERROR: KV did not move over RDMA alone" >&2; exit 1; }
fi

if (( KEEP_ALIVE > 0 )); then
  # The clients attaching to this stack care about when it goes away, which is this deadline,
  # not the job's walltime.
  date -d "+${KEEP_ALIVE} seconds" +%s > "${RESULTS_DIR}/keep_until"
  cat <<EOF

--- stack live for ${KEEP_ALIVE}s, until $(date -d "+${KEEP_ALIVE} seconds" '+%H:%M:%S') --------------------------------
Benchmark it from the login node, as often as you like, no re-queueing:

  cd ${REPO}
  ./run/bench_client.sh --random-input-len 1024 --random-output-len 128 \\
                        --max-concurrency 16 --num-prompts 256

The router is on the management network, so the login node can also just talk to it:

  curl -s ${SERVER_URL}/v1/models

Finished early? 'scancel ${SLURM_JOB_ID}' releases the nodes; teardown still runs.
-------------------------------------------------------------------------------
EOF
  # Poll instead of one long sleep: if a worker or the router dies while someone is
  # benchmarking against it, say so now rather than at the end of KEEP_ALIVE.
  keep_until=$((SECONDS + KEEP_ALIVE))
  while (( SECONDS < keep_until )); do
    sleep 15
    if dead_step; then
      report_dead_step
      exit 1
    fi
  done
fi

echo
echo "Results: ${RESULTS_DIR}"
