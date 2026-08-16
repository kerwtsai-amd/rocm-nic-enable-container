#!/bin/bash
#SBATCH -J rochpl-apptainer
# 1-node x 8 GPU (8 ranks) on MI300X. Override with NODES=... ./run_apptainer.sh
#SBATCH -N 1
#SBATCH --partition=mi3008x
#SBATCH --ntasks-per-node=8
#SBATCH --cpus-per-task=8
#SBATCH --gres=gpu:8
#SBATCH --mem=0
#SBATCH --exclusive
#SBATCH -t 4:00:00
#
# Open MPI 5 + Slurm: PMIx for world size (SRUN_MPI=pmix); --mpi=pmi2 alone yields singletons.
# RoCE/UCX: force pml ucx and keep btl to self,vader (intra-node); UCX drives the RoCE NICs for
# multi-node. The per-rank UCX_NET_DEVICES is set by gpu_affinity_wrapper.sh, which discovers each
# rank's closest NIC from sysfs (do NOT force ethernet).
# rocHPL usage: run_rochpl -P <p> -Q <q> {-N <n> --NB <nb> | -i <HPL.dat>}  (P*Q must equal ranks).
#
# Usage: ./run_apptainer.sh   (creates logs/run_<timestamp>/{logs,results} then submits itself)
#   Each run -> logs/run_<YYYYmmdd_HHMMSS>/
#                 logs/     slurm-<jobid>.out / .err
#                 results/  HPL.out (captured stdout+stderr with the WR result lines)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# REPO resolution (robust to both `./run_apptainer.sh` and a direct `sbatch run_apptainer.sh`):
#   1. ROCHPL_REPO     — exported by our submit path, so job mode after our own sbatch is pinned.
#   2. SLURM_SUBMIT_DIR — set when launched via `sbatch run_apptainer.sh` directly; BASH_SOURCE
#                         then points at the Slurm spool copy, not the checkout.
#   3. SCRIPT_DIR      — normal submit-mode `./run_apptainer.sh` invocation.
if [[ -n "${ROCHPL_REPO:-}" ]]; then
  REPO="${ROCHPL_REPO}"
elif [[ -n "${SLURM_JOB_ID:-}" && -n "${SLURM_SUBMIT_DIR:-}" ]]; then
  REPO="${SLURM_SUBMIT_DIR}"
else
  REPO="${SCRIPT_DIR}"
fi
SIF="${ROCHPL_SIF:-${REPO}/rochpl.sif}"

# The only two things you provide: the .dat input file (in run/) and the node count.
#   NODES=2 HPL_INPUT=HPL-mi300x-2N.dat ./run_apptainer.sh
# The .dat carries the full HPL problem (Ns, NBs, Ps, Qs). NODES sizes the Slurm allocation.
HPL_INPUT="${HPL_INPUT:-}"
NODES="${NODES:-1}"

# Which run_rochpl gets measured, and what has to be mounted to provide it. The default is the one
# baked into the image; point ROCHPL_BIN at a host build to iterate on rocHPL source without a
# rebuild of the 8.6 GB image (run/build_host.sh compiles a checkout inside this same image):
#   ROCHPL_EXTRA_BIND="-B ${PWD}/rocHPL:/work" ROCHPL_BIN=/work/build/run_rochpl ./run_apptainer.sh
# The checkout has to land on /work exactly, not on some other path: CMAKE_INSTALL_PREFIX is
# substituted into run_rochpl at configure time, so its rochpl_bin= line is an absolute
# /work/build/rocHPL/bin/rochpl regardless of where the script itself is mounted.
ROCHPL_BIN="${ROCHPL_BIN:-/opt/rochpl-src/build/run_rochpl}"
ROCHPL_EXTRA_BIND="${ROCHPL_EXTRA_BIND:-}"

# Slurm partition -- a placeholder from one site's configuration; set it to your own. Pick one
# whose nodes are homogeneous: a multi-node job that spans two GPU generations crashes PMIx at
# launch, so a mixed-hardware catch-all partition is the wrong choice here.
PARTITION="${PARTITION:-mi3008x}"

if [[ -z "${HPL_INPUT}" ]]; then
  echo "ERROR: HPL_INPUT is required, e.g. NODES=2 HPL_INPUT=HPL-mi300x-2N.dat ./run_apptainer.sh" >&2
  exit 1
fi

# A ROCHPL_BIN outside /opt/ can only be reached through a bind mount. Refuse instead of falling
# back, because the fallback is invisible in the score: the run would quietly measure the image's
# own binary while the caller labelled it as the host build's. That has already produced a set of
# A/B numbers here where both arms were in fact the same binary.
if [[ "${ROCHPL_BIN}" != /opt/* && -z "${ROCHPL_EXTRA_BIND}" ]]; then
  echo "ERROR: ROCHPL_BIN=${ROCHPL_BIN} is not inside the image (/opt/...) and ROCHPL_EXTRA_BIND is empty," >&2
  echo "       so nothing would provide it. Mount the build in as well, e.g." >&2
  echo "       ROCHPL_EXTRA_BIND=\"-B \${PWD}/rocHPL:/work\" ROCHPL_BIN=/work/build/run_rochpl" >&2
  exit 1
fi

# Resolve the .dat on the host (run/ first, repo root as fallback).
HPL_DAT="${REPO}/run/${HPL_INPUT}"
[[ ! -f "${HPL_DAT}" && -f "${REPO}/${HPL_INPUT}" ]] && HPL_DAT="${REPO}/${HPL_INPUT}"
if [[ ! -f "${HPL_DAT}" ]]; then
  echo "ERROR: HPL input not found: ${REPO}/run/${HPL_INPUT} or ${REPO}/${HPL_INPUT}" >&2
  exit 1
fi

# rocHPL's run_rochpl still needs -P/-Q for its CPU/NUMA binding and node-local grid. Default
# them from the .dat (Ps on line 11, Qs on line 12); the caller may override P and/or Q.
P="${P:-$(awk 'NR==11{print $1}' "${HPL_DAT}")}"
Q="${Q:-$(awk 'NR==12{print $1}' "${HPL_DAT}")}"
RANKS=$((NODES * 8))
if [[ -z "${P}" || -z "${Q}" || $((P * Q)) -ne ${RANKS} ]]; then
  echo "ERROR: ${HPL_INPUT} has Ps=${P} Qs=${Q} (P*Q=$((P*Q))) but NODES=${NODES} -> ${RANKS} ranks." >&2
  echo "       Pick the .dat whose node count matches NODES (P*Q must equal NODES*8)." >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Submit mode: not yet inside a Slurm job -> make the run folder and sbatch.
# ---------------------------------------------------------------------------
if [[ -z "${SLURM_JOB_ID:-}" ]]; then
  # Append the submitter PID so a rapid sweep (multiple submits in the same second) does not
  # collide on the 1-second timestamp and share one run dir (which would clobber HPL.out).
  RUN_DIR="${REPO}/logs/run_$(date +%Y%m%d_%H%M%S)_$$"
  mkdir -p "${RUN_DIR}/logs" "${RUN_DIR}/results"
  echo "Run directory: ${RUN_DIR} (nodes=${NODES}, P=${P} Q=${Q}, input=${HPL_INPUT}, partition=${PARTITION})"
  echo "  binary: ${ROCHPL_BIN}   extra binds: ${ROCHPL_EXTRA_BIND:-(none)}"
  # ROCHPL_BIN / ROCHPL_EXTRA_BIND are deliberately *not* named below: --export=ALL already carries
  # them across from this environment, and the --export list is comma-separated, so a bind list like
  # "-B a:b -B c:d" would be chopped at its spaces (and at any comma) if it were passed here.
  exec sbatch \
    --nodes="${NODES}" \
    --partition="${PARTITION}" \
    --output="${RUN_DIR}/logs/slurm-%j.out" \
    --error="${RUN_DIR}/logs/slurm-%j.err" \
    --export=ALL,ROCHPL_REPO="${REPO}",ROCHPL_SIF="${SIF}",RUN_DIR="${RUN_DIR}",P="${P}",Q="${Q}",HPL_INPUT="${HPL_INPUT}" \
    "$0"
fi

# ---------------------------------------------------------------------------
# Job mode: running inside the Slurm allocation.
# ---------------------------------------------------------------------------
RUN_DIR="${RUN_DIR:-${REPO}/logs/run_$(date +%Y%m%d_%H%M%S)}"
RESULTS_DIR="${RUN_DIR}/results"
mkdir -p "${RESULTS_DIR}"
cd "${RESULTS_DIR}"

TPN_RAW="${SLURM_NTASKS_PER_NODE:-8}"
TPN=$(echo "${TPN_RAW}" | sed -r 's/^([^.]+).*$/\1/; s/^[^0-9]*([0-9]+).*$/\1/')

# GPU/NIC affinity wrapper (pins one GPU per rank + its closest RDMA NIC). Bound into container.
AFF_HOST="${REPO}/run/gpu_affinity_wrapper.sh"
AFF="/opt/gpu_affinity_wrapper.sh"

# Bind the .dat into the container and point rocHPL at it (Ns/NBs come from the file; -P/-Q
# drive run_rochpl's binding). HPL_DAT was resolved and validated above.
DAT_IN="/opt/rochpl-src/run/${HPL_INPUT}"
APPTAINER_BIND_DAT=( -B "${HPL_DAT}:${DAT_IN}" )
ROCHPL_ARGS="-P ${P} -Q ${Q} -i ${DAT_IN}"

INNER_CMD=$(cat <<EOF
set -e
export PMIX_MCA_psec=\${PMIX_MCA_psec:-native}
export OMPI_MCA_pml=\${OMPI_MCA_pml:-ucx}
export OMPI_MCA_btl=\${OMPI_MCA_btl:-self,vader}
export OMPI_COMM_WORLD_RANK=\${OMPI_COMM_WORLD_RANK:-\$SLURM_PROCID}
export OMPI_COMM_WORLD_LOCAL_RANK=\${OMPI_COMM_WORLD_LOCAL_RANK:-\$SLURM_LOCALID}
export OMPI_COMM_WORLD_SIZE=\${OMPI_COMM_WORLD_SIZE:-\$SLURM_NTASKS}
export OMPI_COMM_WORLD_LOCAL_SIZE=\${OMPI_COMM_WORLD_LOCAL_SIZE:-${TPN}}
export UCX_WARN_UNUSED_ENV_VARS=n
# Intra-node shm in a container: avoid /proc/<pid>/fd links (blocked by ptrace_scope ->
# mm_posix "Permission denied"); use posix+sysv shm, and let rc handle inter-node.
export UCX_POSIX_USE_PROC_LINK=n
export UCX_TLS=\${UCX_TLS:-sm,self,rc}
exec bash ${AFF} ${ROCHPL_BIN} ${ROCHPL_ARGS}
EOF
)

SRUN_MPI="${SRUN_MPI:-pmix}"

# Silence amdgpu.ids warnings when the host provides libdrm (compute nodes usually do).
APPTAINER_BIND_LIBDRM=()
if [[ -r /usr/share/libdrm/amdgpu.ids ]]; then
  APPTAINER_BIND_LIBDRM=( -B "/usr/share/libdrm:/opt/amdgpu/share/libdrm" )
fi

# Caller-supplied binds (typically a host rocHPL checkout at /work), kept as an array like the one
# above so an empty value expands to nothing under set -u. read -a splits the "-B src:dst ..." list
# on whitespace without the pathname expansion an unquoted ${ROCHPL_EXTRA_BIND} would also invite.
APPTAINER_BIND_EXTRA=()
if [[ -n "${ROCHPL_EXTRA_BIND}" ]]; then
  read -r -a APPTAINER_BIND_EXTRA <<< "${ROCHPL_EXTRA_BIND}"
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
# hides the NICs from libibverbs, so UCX silently falls back to TCP and the score collapses. Run
# with the binds above, so it reports what the ranks will actually load. Warn and continue; the
# guard keeps it quiet on older images.
apptainer exec "${APPTAINER_BIND_NIC[@]}" "${SIF}" \
  sh -c 'command -v rocm-nic-check >/dev/null && rocm-nic-check' || true

# rocHPL prints its results table (WR... lines) to stdout with no auto output file;
# tee the full srun stdout+stderr into results/HPL.out so the score is captured.
# The two provenance lines share that pipeline on purpose: a WR score is worthless six weeks later
# if the file does not also say which run_rochpl produced it and what was mounted to supply it.
{
  echo "rochpl binary: ${ROCHPL_BIN}"
  echo "extra binds:   ${ROCHPL_EXTRA_BIND:-(none)}"
  srun --mpi="${SRUN_MPI}" --chdir="${RESULTS_DIR}" apptainer exec --rocm \
    --pwd "${RESULTS_DIR}" \
    -B "${AFF_HOST}:${AFF}" \
    "${APPTAINER_BIND_DAT[@]}" \
    "${APPTAINER_BIND_LIBDRM[@]}" \
    "${APPTAINER_BIND_NIC[@]}" \
    "${APPTAINER_BIND_EXTRA[@]}" \
    "${SIF}" \
    /bin/bash -c "${INNER_CMD}"
} 2>&1 | tee "${RESULTS_DIR}/HPL.out"

echo "rocHPL result: ${RESULTS_DIR}/HPL.out"
