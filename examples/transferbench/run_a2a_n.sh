#!/bin/bash
#SBATCH -J tb-a2a_n
# Single-node, 8-GPU TransferBench a2a_n (all-to-all over nearest-NIC RDMA).
#SBATCH -N 1
#SBATCH --ntasks-per-node=1
#SBATCH --partition=mi3508x
#SBATCH --cpus-per-task=64
#SBATCH --gres=gpu:8
#SBATCH --mem=0
#SBATCH --exclusive
#SBATCH -t 0:30:00
#
# a2a_n is SINGLE-NODE and needs no MPI: it enumerates every GPU on the node and, for each
# SRC->DST GPU pair, drives an RDMA transfer using the NIC closest to the SRC GPU (read) and the
# NIC closest to the DST GPU (write). TransferBench dlopen()s libibverbs at runtime, so what
# enables the RoCE path is the base image carrying the provider for this host's NIC (see
# ROCM_NIC_PROVIDERS in the image's /etc/rocm-nic.env).
#
# Usage:  ./run_a2a_n.sh            (creates logs/run_<ts>/results/a2a_n.out then submits itself)
#         SIZE=268435456 ./run_a2a_n.sh          # transfer size in bytes (default: TB default)
#         NUM_QUEUE_PAIRS=2 ./run_a2a_n.sh       # queue pairs per NIC transfer (default 1)
#         CLOSEST_NIC=2,3,1,0,8,9,6,5 ./run_a2a_n.sh   # override per-GPU nearest NIC indices

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# REPO resolution (robust to both `./run_a2a_n.sh` and a direct `sbatch run_a2a_n.sh`):
#   1. TB_REPO      — exported by our submit path, so job mode after our own sbatch is pinned.
#   2. SLURM_SUBMIT_DIR — set when launched via `sbatch run_a2a_n.sh` directly; BASH_SOURCE then
#                         points at the Slurm spool copy, not the checkout, so SCRIPT_DIR is wrong.
#   3. SCRIPT_DIR   — normal submit-mode `./run_a2a_n.sh` invocation.
if [[ -n "${TB_REPO:-}" ]]; then
  REPO="${TB_REPO}"
elif [[ -n "${SLURM_JOB_ID:-}" && -n "${SLURM_SUBMIT_DIR:-}" ]]; then
  REPO="${SLURM_SUBMIT_DIR}"
else
  REPO="${SCRIPT_DIR}"
fi
SIF="${TB_SIF:-${REPO}/transferbench.sif}"

# Site-specific placeholder; set PARTITION for your own cluster.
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

# The host's own userspace RDMA provider, bound over the image's when this node has one installed,
# so the provider and the kernel driver it shares a private ABI with cannot disagree (see
# scripts/nic-host-binds.sh). Empty on a host without one, and the image's own provider is then
# used unchanged; ROCM_NIC_BIND=off forces that. Resolved here rather than at submit time because
# the login node usually has no NIC -- and once, on this node, which assumes the homogeneous
# partition a multi-node job needs anyway.
BIND_NIC=()
NIC_BINDS_SH="${NIC_BINDS_SH:-${REPO}/../../scripts/nic-host-binds.sh}"
if [[ -r "${NIC_BINDS_SH}" ]]; then
  read -r -a BIND_NIC <<< "$(bash "${NIC_BINDS_SH}")"
else
  echo "NOTE: ${NIC_BINDS_SH} not found; using the RDMA provider built into the image" >&2
fi

# Pre-flight: is the RDMA provider in play the one this host's kernel driver expects? A mismatch
# hides the NICs from libibverbs, and a2a_n then dies inside ibv_reg_mr with nothing pointing at
# the real cause. Run with the binds above, so it reports what the ranks will actually load.
# Warn and continue; the guard keeps it quiet on older images.
apptainer exec "${BIND_NIC[@]}" "${SIF}" \
  sh -c 'command -v rocm-nic-check >/dev/null && rocm-nic-check' || true

srun --chdir="${RESULTS_DIR}" apptainer exec --rocm \
  --env "${ENV_KV}" \
  "${BIND_LIBDRM[@]}" \
  "${BIND_NIC[@]}" \
  "${SIF}" \
  /opt/transferbench/TransferBench "${TB_ARGS[@]}" 2>&1 | tee "${RESULTS_DIR}/a2a_n.out"

echo "TransferBench a2a_n result: ${RESULTS_DIR}/a2a_n.out"
