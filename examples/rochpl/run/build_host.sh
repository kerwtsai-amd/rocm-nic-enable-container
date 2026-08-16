#!/bin/bash
# Build a host-side rocHPL checkout *inside* rochpl.sif, so iterating on rocHPL C++ costs a
# ten-second recompile at -j64 instead of an 8.6 GB image rebuild.
#
#   ./run/build_host.sh                                          # examples/rochpl/rocHPL
#   CHECKOUT=/home/cust_amd/kerwin/rochpl-pristine ./run/build_host.sh
#   CLEAN=1 ./run/build_host.sh                                  # throw the build dir away first
#
# Then measure it with the launcher, from examples/rochpl:
#   ROCHPL_EXTRA_BIND="-B ${PWD}/rocHPL:/work" ROCHPL_BIN=/work/build/run_rochpl \
#     NODES=1 PARTITION=gpu HPL_INPUT=HPL-sanity.dat ./run_apptainer.sh
#
# The checkout is bound at /work and nowhere else, in both scripts. CMake substitutes
# CMAKE_INSTALL_PREFIX into scripts/run_rochpl.in at configure time, so the generated run_rochpl
# carries an absolute rochpl_bin=/work/build/rocHPL/bin/rochpl; a build configured under one mount
# point cannot be run from another.
#
# This deliberately does not call install.sh: with its default --with-mpi it first clones and
# builds UCX + OpenMPI into tpl/ (tens of minutes), which the image already provides. Hence the
# direct cmake below, whose flags are exactly the ones install.sh would have passed -- HPL_MPI_DIR
# simply points into the image instead of into tpl/, which is why the host checkouts here have no
# tpl/ directory at all.
#
# No GPU is needed: the offload architectures come from a fixed list in rocHPL's CMakeLists, not
# from probing the machine, so this runs fine on a login node with no /dev/kfd.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHECKOUT="${CHECKOUT:-${REPO}/rocHPL}"
SIF="${ROCHPL_SIF:-${REPO}/rochpl.sif}"
JOBS="${JOBS:-$(nproc)}"
CLEAN="${CLEAN:-0}"
# Appended to the configure line, e.g. CMAKE_EXTRA="-DHPL_TRACING=ON".
CMAKE_EXTRA="${CMAKE_EXTRA:-}"

for p in "${CHECKOUT}" "${SIF}"; do
  if [[ ! -e "${p}" ]]; then
    echo "ERROR: not found: ${p}" >&2
    exit 1
  fi
done
CHECKOUT="$(cd "${CHECKOUT}" && pwd)"
if [[ ! -f "${CHECKOUT}/CMakeLists.txt" ]]; then
  echo "ERROR: ${CHECKOUT} does not look like a rocHPL checkout (no CMakeLists.txt)." >&2
  exit 1
fi

echo "checkout: ${CHECKOUT}  (mounted at /work)"
echo "image:    ${SIF}"
echo "jobs:     ${JOBS}"

# /opt paths below are the image's, from rochpl.def; they are properties of rochpl.sif rather than
# things to configure, so they are not env knobs.
INNER_CMD=$(cat <<EOF
# pipefail matters here: without it the tee below would hide a cmake or compiler failure.
set -e
set -o pipefail

if [ "${CLEAN}" = 1 ]; then
  echo "CLEAN=1: wiping /work/build"
  rm -rf /work/build
fi
mkdir -p /work/build
cd /work/build

# Where the image keeps its MPI: /opt/openmpi once UCX/OpenMPI are built as standalone prefixes,
# /opt/rochpl-src/tpl/openmpi on the older layout where install.sh bundled them under tpl/ (newer
# images keep that path as a symlink, so an already-configured build directory still resolves).
MPI_DIR=/opt/openmpi
[ -d "\${MPI_DIR}" ] || MPI_DIR=/opt/rochpl-src/tpl/openmpi
echo "mpi:      \${MPI_DIR}"

# Reconfigure when there is no cache, or when the cache came from a different source directory --
# a cache written by a build outside the container names a host path CMake can no longer resolve.
if ! grep -qx 'CMAKE_HOME_DIRECTORY:INTERNAL=/work' CMakeCache.txt 2>/dev/null; then
  echo "configuring /work/build"
  cmake -DCMAKE_INSTALL_PREFIX=rocHPL \\
        -DHPL_MPI_DIR=\${MPI_DIR} \\
        -DROCM_PATH=/opt/rocm \\
        -DROCBLAS_PATH=/opt/rocm/rocblas \\
        -DCMAKE_BUILD_TYPE=Release \\
        -DHPL_VERBOSE_PRINT=ON \\
        -DHPL_PROGRESS_REPORT=ON \\
        -DHPL_DETAILED_TIMING=ON \\
        ${CMAKE_EXTRA} \\
        /work 2>&1 | tee cmake.log
fi

# 'install' rather than 'all': run_rochpl execs \${CMAKE_INSTALL_PREFIX}/bin/rochpl, i.e. the
# installed copy under /work/build/rocHPL, not the bin/rochpl the link step leaves behind.
make -j${JOBS} install 2>&1 | tee make.log
EOF
)

apptainer exec -B "${CHECKOUT}:/work" "${SIF}" /bin/bash -c "${INNER_CMD}"

echo
echo "built: ${CHECKOUT}/build/run_rochpl  ->  ${CHECKOUT}/build/rocHPL/bin/rochpl"
echo "run it with: ROCHPL_EXTRA_BIND=\"-B ${CHECKOUT}:/work\" ROCHPL_BIN=/work/build/run_rochpl \\"
echo "               NODES=1 HPL_INPUT=HPL-sanity.dat ./run_apptainer.sh"
