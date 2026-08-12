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
# rccl-tests over bnxt_re RoCEv2. Open MPI 5 + Slurm uses PMIx (SRUN_MPI=pmix) for world size;
# --mpi=pmi2 alone yields singletons. The collective traffic goes through RCCL's own IB verbs
# net plugin (NCCL_IB_*), not UCX -- UCX only carries the small MPI bootstrap.
#
# Usage: ./run_apptainer.sh   (creates logs/run_<timestamp>/{logs,results} then submits itself)
#   NODES=2 ./run_apptainer.sh                       # 2-node all_reduce
#   BENCH=all_gather_perf NODES=4 ./run_apptainer.sh # 4-node all_gather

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

# Which rccl-tests binary to run (all_reduce_perf, all_gather_perf, alltoall_perf,
# broadcast_perf, reduce_scatter_perf, sendrecv_perf, ...).
BENCH="${BENCH:-all_reduce_perf}"

# Message-size sweep and iteration knobs (rccl-tests CLI).
#   -b/-e min/max size, -f factor (doubles), -g GPUs per rank (1), -c correctness, -n iterations,
#   -w warmup iterations.
MINBYTES="${MINBYTES:-8}"
MAXBYTES="${MAXBYTES:-16G}"
STEPFACTOR="${STEPFACTOR:-2}"
NGPUS_PER_RANK="${NGPUS_PER_RANK:-1}"
CHECK="${CHECK:-1}"
ITERS="${ITERS:-100}"
WARMUP="${WARMUP:-20}"
BENCH_ARGS="${BENCH_ARGS:--b ${MINBYTES} -e ${MAXBYTES} -f ${STEPFACTOR} -g ${NGPUS_PER_RANK} -c ${CHECK} -n ${ITERS} -w ${WARMUP}}"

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
  echo "Run directory: ${RUN_DIR} (bench=${BENCH}, nodes=${NODES}, partition=${PARTITION}, time=${TIME})"
  exec sbatch \
    --nodes="${NODES}" \
    --partition="${PARTITION}" \
    --time="${TIME}" \
    --output="${RUN_DIR}/logs/slurm-%j.out" \
    --error="${RUN_DIR}/logs/slurm-%j.err" \
    --export=ALL,RCCL_REPO="${REPO}",RCCL_SIF="${SIF}",RUN_DIR="${RUN_DIR}",BENCH="${BENCH}",BENCH_ARGS="${BENCH_ARGS}" \
    "$0"
fi

# ---------------------------------------------------------------------------
# Job mode: running inside the Slurm allocation.
# ---------------------------------------------------------------------------
RUN_DIR="${RUN_DIR:-${REPO}/logs/run_$(date +%Y%m%d_%H%M%S)}"
RESULTS_DIR="${RUN_DIR}/results"
mkdir -p "${RESULTS_DIR}"
cd "${RESULTS_DIR}"

# No GPU/NIC affinity wrapper: RCCL does its own topology detection and rail-optimized NIC
# selection, and rccl-tests -g 1 assigns GPU = node-local rank. We only give RCCL the 8 compute
# NICs (bnxt_re4/7 are storage NICs -> excluded) and the RoCEv2 GID index; it maps GPU->NIC itself.
INNER_CMD=$(cat <<EOF
set -e
export PMIX_MCA_psec=\${PMIX_MCA_psec:-native}
export OMPI_MCA_pml=\${OMPI_MCA_pml:-ucx}
export OMPI_MCA_btl=\${OMPI_MCA_btl:-self,vader}
export OMPI_COMM_WORLD_RANK=\${OMPI_COMM_WORLD_RANK:-\$SLURM_PROCID}
export OMPI_COMM_WORLD_LOCAL_RANK=\${OMPI_COMM_WORLD_LOCAL_RANK:-\$SLURM_LOCALID}
export OMPI_COMM_WORLD_SIZE=\${OMPI_COMM_WORLD_SIZE:-\$SLURM_NTASKS}
export HSA_ENABLE_SDMA=1
export UCX_POSIX_USE_PROC_LINK=n
# --- RCCL / UCX env (full tuning set) ---
# 8 compute NICs (bnxt_re4/7 are storage NICs -> excluded). UCX carries only the MPI bootstrap;
# the collective traffic goes through RCCL's own IB verbs net plugin (NCCL_IB_*).
export NCCL_IB_HCA=\${NCCL_IB_HCA:-bnxt_re0,bnxt_re1,bnxt_re2,bnxt_re3,bnxt_re5,bnxt_re6,bnxt_re8,bnxt_re9}
export UCX_NET_DEVICES=\${UCX_NET_DEVICES:-bnxt_re0:1,bnxt_re1:1,bnxt_re2:1,bnxt_re3:1,bnxt_re5:1,bnxt_re6:1,bnxt_re8:1,bnxt_re9:1}
export UCX_TLS=\${UCX_TLS:-rc,ud,sm,self}
export UCX_WARN_UNUSED_ENV_VARS=n
export NCCL_IB_GID_INDEX=\${NCCL_IB_GID_INDEX:-3}
export NCCL_IB_DISABLE=\${NCCL_IB_DISABLE:-0}
export NCCL_NET_GDR_LEVEL=\${NCCL_NET_GDR_LEVEL:-SYS}
export NCCL_NET_GDR_READ=\${NCCL_NET_GDR_READ:-1}
export NCCL_P2P_LEVEL=\${NCCL_P2P_LEVEL:-SYS}
export NCCL_SHM_DISABLE=\${NCCL_SHM_DISABLE:-1}
export NCCL_IB_PCI_RELAXED_ORDERING=\${NCCL_IB_PCI_RELAXED_ORDERING:-1}
export HSA_FORCE_FINE_GRAIN_PCIE=\${HSA_FORCE_FINE_GRAIN_PCIE:-1}
export NCCL_DMABUF_ENABLE=\${NCCL_DMABUF_ENABLE:-1}
export NCCL_MIN_NCHANNELS=\${NCCL_MIN_NCHANNELS:-32}
export NCCL_SOCKET_IFNAME=\${NCCL_SOCKET_IFNAME:-^docker,lo}
BIN="\$(command -v ${BENCH} 2>/dev/null || true)"
[ -z "\$BIN" ] && BIN=/opt/rccl-tests/build/${BENCH}
if [ ! -x "\$BIN" ]; then echo "ERROR: ${BENCH} not found in container" >&2; exit 1; fi
exec "\$BIN" ${BENCH_ARGS}
EOF
)

SRUN_MPI="${SRUN_MPI:-pmix}"

# Silence amdgpu.ids warnings when the host provides libdrm (compute nodes usually do).
APPTAINER_BIND_LIBDRM=()
if [[ -r /usr/share/libdrm/amdgpu.ids ]]; then
  APPTAINER_BIND_LIBDRM=( -B "/usr/share/libdrm:/opt/amdgpu/share/libdrm" )
fi

# Pre-flight: is the image's RDMA provider the one this host's kernel driver expects? A mismatch
# hides the NICs from libibverbs, which surfaces much later as an unrelated-looking failure or as
# RCCL quietly falling back to TCP. Warn and continue; the guard keeps it quiet on older images.
apptainer exec "${SIF}" sh -c 'command -v rocm-nic-check >/dev/null && rocm-nic-check' || true

srun --mpi="${SRUN_MPI}" --chdir="${RESULTS_DIR}" apptainer exec --writable-tmpfs --rocm \
  --pwd "${RESULTS_DIR}" \
  "${APPTAINER_BIND_LIBDRM[@]}" \
  "${SIF}" \
  /bin/bash -c "${INNER_CMD}" 2>&1 | tee "${RESULTS_DIR}/${BENCH}.out"

echo "rccl-tests result: ${RESULTS_DIR}/${BENCH}.out"
