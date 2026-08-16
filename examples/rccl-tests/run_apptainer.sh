#!/bin/bash
#SBATCH -J rccl-apptainer
# 1-node x 8 GPU (8 ranks) on MI300X by default.
#SBATCH -N 1
# A placeholder partition name from one site's Slurm configuration; set PARTITION for your own.
# Pick one whose nodes are homogeneous: a multi-node job that spills across two GPU generations
# dies at launch (PMIx UNPACK_READ_PAST_END_OF_BUFFER), so avoid a mixed-hardware catch-all.
#SBATCH --partition=mi3008x
#SBATCH --ntasks-per-node=8
#SBATCH --cpus-per-task=8
#SBATCH --gres=gpu:8
#SBATCH --mem=0
#SBATCH --exclusive
#SBATCH -t 1:00:00
#
# rccl-tests over RoCEv2. Open MPI 5 + Slurm uses PMIx (SRUN_MPI=pmix) for world size;
# --mpi=pmi2 alone yields singletons. The collective traffic goes through RCCL's own IB verbs
# net plugin (NCCL_IB_*), not UCX -- UCX only carries the small MPI bootstrap.
#
# What to run and where lives here (BENCH, NODES, PARTITION, TIME); the sweep and the RCCL/UCX
# tuning live in rccl-tests.env next to this script -- RCCL_ENV_FILE selects another copy.
#
# Usage: ./run_apptainer.sh   (creates logs/run_<timestamp>/{logs,results} then submits itself)
#   NODES=2 ./run_apptainer.sh                       # 2-node all_reduce
#   BENCH=all_gather_perf NODES=4 ./run_apptainer.sh # 4-node all_gather
#   RCCL_ENV_FILE=tuning-b.env ./run_apptainer.sh    # a different tuning profile

set -euo pipefail

# Default REPO/SIF to this repo checkout (the dir holding this script). sbatch re-execs the
# script from a Slurm spool copy, so submit mode exports RCCL_REPO/RCCL_SIF (see below) to pin
# them for job mode; there BASH_SOURCE would point at the spool copy, not the checkout.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# REPO resolution (robust to both `./run_apptainer.sh` and a direct `sbatch run_apptainer.sh`):
#   1. RCCL_REPO       — exported by our submit path, so job mode after our own sbatch is pinned.
#   2. SLURM_SUBMIT_DIR — set when launched via `sbatch run_apptainer.sh` directly; BASH_SOURCE
#                         then points at the Slurm spool copy, not the checkout.
#   3. SCRIPT_DIR      — normal submit-mode `./run_apptainer.sh` invocation.
if [[ -n "${RCCL_REPO:-}" ]]; then
  REPO="${RCCL_REPO}"
elif [[ -n "${SLURM_JOB_ID:-}" && -n "${SLURM_SUBMIT_DIR:-}" ]]; then
  REPO="${SLURM_SUBMIT_DIR}"
else
  REPO="${SCRIPT_DIR}"
fi
SIF="${RCCL_SIF:-${REPO}/rccl-tests.sif}"

# The sweep, the MPI wiring and the whole RCCL/UCX tuning set live in an env file, not in this
# script: those are the settings that get changed and re-changed between runs, and editing or
# commenting out a line there beats patching a launcher. It is sourced inside the container, per
# rank, so it can also hold the things that only make sense there -- the per-rank $SLURM_* wiring,
# and the NIC and bootstrap-interface detection, which read the sysfs and route table of the node
# the rank landed on. Only the path is resolved here, and only to fail early on a typo rather than
# once every rank has started.
RCCL_ENV_FILE="${RCCL_ENV_FILE:-${REPO}/rccl-tests.env}"
if [[ ! -r "${RCCL_ENV_FILE}" ]]; then
  echo "ERROR: env file not readable: ${RCCL_ENV_FILE} (point RCCL_ENV_FILE at one)" >&2
  exit 1
fi
# Absolutised: the container resolves this path itself, from a working directory of our choosing
# rather than the one it was typed in.
RCCL_ENV_FILE="$(cd "$(dirname "${RCCL_ENV_FILE}")" && pwd)/$(basename "${RCCL_ENV_FILE}")"
export RCCL_ENV_FILE

# Which rccl-tests binary to run (all_reduce_perf, all_gather_perf, alltoall_perf,
# broadcast_perf, reduce_scatter_perf, sendrecv_perf, ...).
BENCH="${BENCH:-all_reduce_perf}"

# Number of nodes (8 GPUs / ranks each). Overrides the #SBATCH -N default.
NODES="${NODES:-1}"

# Slurm partition -- site-specific placeholder; override for your cluster.
PARTITION="${PARTITION:-mi3008x}"

# Slurm wall time. rccl-tests finishes fast; 1h is plenty even for a full sweep.
TIME="${TIME:-1:00:00}"

if [[ ! -f "${SIF}" ]]; then
  echo "ERROR: image not found: ${SIF} (build it with 'make rccl-tests' from the repo root)" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Submit mode: not yet inside a Slurm job -> make the run folder and sbatch.
# ---------------------------------------------------------------------------
if [[ -z "${SLURM_JOB_ID:-}" ]]; then
  RUN_DIR="${REPO}/logs/run_$(date +%Y%m%d_%H%M%S)_$$"
  mkdir -p "${RUN_DIR}/logs" "${RUN_DIR}/results"
  # Kept with the results: months later, the numbers in a run folder are only interpretable
  # alongside the tuning that produced them.
  cp -f "${RCCL_ENV_FILE}" "${RUN_DIR}/$(basename "${RCCL_ENV_FILE}")"
  echo "Run directory: ${RUN_DIR} (bench=${BENCH}, nodes=${NODES}, partition=${PARTITION}, time=${TIME})"
  echo "Env file:      ${RCCL_ENV_FILE}"
  exec sbatch \
    --nodes="${NODES}" \
    --partition="${PARTITION}" \
    --time="${TIME}" \
    --output="${RUN_DIR}/logs/slurm-%j.out" \
    --error="${RUN_DIR}/logs/slurm-%j.err" \
    --export=ALL,RCCL_REPO="${REPO}",RCCL_SIF="${SIF}",RCCL_ENV_FILE="${RCCL_ENV_FILE}",RUN_DIR="${RUN_DIR}",BENCH="${BENCH}" \
    "$0"
fi

# ---------------------------------------------------------------------------
# Job mode: running inside the Slurm allocation.
# ---------------------------------------------------------------------------
RUN_DIR="${RUN_DIR:-${REPO}/logs/run_$(date +%Y%m%d_%H%M%S)}"
RESULTS_DIR="${RUN_DIR}/results"
mkdir -p "${RESULTS_DIR}"
cd "${RESULTS_DIR}"

# Run against the run folder's own copy rather than the original: a job can sit in the queue for
# hours, and the file is easy to edit meanwhile. Submit mode makes the copy; a direct
# `sbatch run_apptainer.sh` gets it here. Either way the settings a run used are the ones it kept.
RUN_ENV_FILE="${RUN_DIR}/$(basename "${RCCL_ENV_FILE}")"
[[ -r "${RUN_ENV_FILE}" ]] || cp -f "${RCCL_ENV_FILE}" "${RUN_ENV_FILE}"
RCCL_ENV_FILE="${RUN_ENV_FILE}"

# No GPU/NIC affinity wrapper: RCCL does its own topology detection and rail-optimized NIC
# selection, and rccl-tests -g 1 assigns GPU = node-local rank. It only needs to be handed the
# compute NICs, the RoCEv2 GID index and an interface for its out-of-band bootstrap -- all three
# resolved in the env file (detect_compute_nics, detect_oob_iface), since all three are questions
# about the machine a rank landed on and are answered from that node's sysfs and route table.

# What each rank runs: source the env file, then exec the perf binary with the sweep it defines.
# The env file is read here, inside the container and inside the rank, so $SLURM_PROCID and this
# node's sysfs are both available to it.
INNER_CMD=$(cat <<EOF
set -e
if [ ! -r "${RCCL_ENV_FILE}" ]; then
  echo "ERROR: env file not readable inside the container: ${RCCL_ENV_FILE}" >&2
  echo "       (the repo has to be visible on the compute nodes; apptainer binds \\\$HOME by default)" >&2
  exit 1
fi
. "${RCCL_ENV_FILE}"
BIN="\$(command -v ${BENCH} 2>/dev/null || true)"
[ -z "\$BIN" ] && BIN=/opt/rccl-tests/build/${BENCH}
if [ ! -x "\$BIN" ]; then echo "ERROR: ${BENCH} not found in container" >&2; exit 1; fi
exec "\$BIN" \${BENCH_ARGS}
EOF
)

SRUN_MPI="${SRUN_MPI:-pmix}"

# Silence amdgpu.ids warnings when the host provides libdrm (compute nodes usually do).
APPTAINER_BIND_LIBDRM=()
if [[ -r /usr/share/libdrm/amdgpu.ids ]]; then
  APPTAINER_BIND_LIBDRM=( -B "/usr/share/libdrm:/opt/amdgpu/share/libdrm" )
fi

# The host's own userspace RDMA provider, bound over the image's when this node has one installed,
# so the provider and the kernel driver it shares a private ABI with cannot disagree (see
# scripts/nic-host-binds.sh). Empty on a host without one, and the image's own provider is then
# used unchanged; ROCM_NIC_BIND=off forces that. Resolved here rather than at submit time because
# the login node usually has no NIC -- and once, on this node, which assumes the homogeneous
# partition a multi-node job needs anyway.
APPTAINER_BIND_NIC=()
NIC_BINDS_SH="${NIC_BINDS_SH:-${REPO}/../../scripts/nic-host-binds.sh}"
if [[ -r "${NIC_BINDS_SH}" ]]; then
  read -r -a APPTAINER_BIND_NIC <<< "$(bash "${NIC_BINDS_SH}")"
else
  echo "NOTE: ${NIC_BINDS_SH} not found; using the RDMA provider built into the image" >&2
fi

# Pre-flight: is the RDMA provider in play the one this host's kernel driver expects? A mismatch
# hides the NICs from libibverbs, which surfaces much later as an unrelated-looking failure or as
# RCCL quietly falling back to TCP. Run with the binds above, so it reports what the ranks will
# actually load. Warn and continue; the guard keeps it quiet on older images.
apptainer exec "${APPTAINER_BIND_NIC[@]}" "${SIF}" \
  sh -c 'command -v rocm-nic-check >/dev/null && rocm-nic-check' || true

srun --mpi="${SRUN_MPI}" --chdir="${RESULTS_DIR}" apptainer exec --writable-tmpfs --rocm \
  --pwd "${RESULTS_DIR}" \
  "${APPTAINER_BIND_LIBDRM[@]}" \
  "${APPTAINER_BIND_NIC[@]}" \
  "${SIF}" \
  /bin/bash -c "${INNER_CMD}" 2>&1 | tee "${RESULTS_DIR}/${BENCH}.out"

echo "rccl-tests result: ${RESULTS_DIR}/${BENCH}.out"
