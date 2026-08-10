#!/bin/bash
#SBATCH -J tb-a2a_n
# Single-node, 8-GPU TransferBench a2a_n (all-to-all over nearest-NIC RDMA).
#SBATCH -N 1
#SBATCH --ntasks-per-node=1
#SBATCH --cpus-per-task=64
#SBATCH --gres=gpu:8
#SBATCH --mem=0
#SBATCH --exclusive
#SBATCH -t 0:30:00
#
# a2a_n is SINGLE-NODE and needs no MPI: it enumerates every GPU on the node and, for each
# SRC->DST GPU pair, drives an RDMA transfer using the NIC closest to the SRC GPU (read) and the
# NIC closest to the DST GPU (write). TransferBench dlopen()s libibverbs at runtime, so the base
# image's libbnxt_re provider is what enables the bnxt_re RoCE path.
#
# Usage:  ./run_a2a_n.sh            (creates logs/run_<ts>/results/a2a_n.out then submits itself)
#         SIZE=268435456 ./run_a2a_n.sh          # transfer size in bytes (default: TB default)
#         NUM_QUEUE_PAIRS=2 ./run_a2a_n.sh       # queue pairs per NIC transfer (default 1)
#         CLOSEST_NIC=2,3,1,0,8,9,6,5 ./run_a2a_n.sh   # override per-GPU nearest NIC indices

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${TB_REPO:-${SCRIPT_DIR}}"
SIF="${TB_SIF:-${REPO}/transferbench.sif}"

PARTITION="${PARTITION:-mi3008x}"
SIZE="${SIZE:-}"                       # bytes; empty -> TransferBench default size sweep
NUM_QUEUE_PAIRS="${NUM_QUEUE_PAIRS:-1}"

if [[ ! -f "${SIF}" ]]; then
  echo "ERROR: image not found: ${SIF} (build it with 'make transferbench' from the repo root)" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Submit mode: not yet inside a Slurm job -> make the run folder and sbatch.
# ---------------------------------------------------------------------------
if [[ -z "${SLURM_JOB_ID:-}" ]]; then
  RUN_DIR="${REPO}/logs/run_$(date +%Y%m%d_%H%M%S)_$$"
  mkdir -p "${RUN_DIR}/logs" "${RUN_DIR}/results"
  echo "Run directory: ${RUN_DIR} (partition=${PARTITION}, SIZE=${SIZE:-default}, NUM_QUEUE_PAIRS=${NUM_QUEUE_PAIRS})"
  exec sbatch \
    --partition="${PARTITION}" \
    --output="${RUN_DIR}/logs/slurm-%j.out" \
    --error="${RUN_DIR}/logs/slurm-%j.err" \
    --export=ALL,TB_REPO="${REPO}",TB_SIF="${SIF}",RUN_DIR="${RUN_DIR}",SIZE="${SIZE}",NUM_QUEUE_PAIRS="${NUM_QUEUE_PAIRS}" \
    "$0"
fi

# ---------------------------------------------------------------------------
# Job mode: running inside the Slurm allocation (single task, 8 GPUs).
# ---------------------------------------------------------------------------
RUN_DIR="${RUN_DIR:-${REPO}/logs/run_$(date +%Y%m%d_%H%M%S)}"
RESULTS_DIR="${RUN_DIR}/results"
mkdir -p "${RESULTS_DIR}"

# Silence amdgpu.ids warnings when the host provides libdrm.
BIND_LIBDRM=()
if [[ -r /usr/share/libdrm/amdgpu.ids ]]; then
  BIND_LIBDRM=( -B "/usr/share/libdrm:/opt/amdgpu/share/libdrm" )
fi

# a2a_n [numBytes]; env (NUM_QUEUE_PAIRS, CLOSEST_NIC, ...) is passed into the container.
TB_ARGS=( a2a_n )
[[ -n "${SIZE}" ]] && TB_ARGS+=( "${SIZE}" )

ENV_KV="NUM_QUEUE_PAIRS=${NUM_QUEUE_PAIRS}"
[[ -n "${CLOSEST_NIC:-}" ]] && ENV_KV="${ENV_KV},CLOSEST_NIC=${CLOSEST_NIC}"

srun --chdir="${RESULTS_DIR}" apptainer exec --rocm \
  --env "${ENV_KV}" \
  "${BIND_LIBDRM[@]}" \
  "${SIF}" \
  /opt/transferbench/TransferBench "${TB_ARGS[@]}" 2>&1 | tee "${RESULTS_DIR}/a2a_n.out"

echo "TransferBench a2a_n result: ${RESULTS_DIR}/a2a_n.out"
