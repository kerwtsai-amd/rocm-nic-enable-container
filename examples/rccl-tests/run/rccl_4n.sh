#!/usr/bin/env bash
# Launch a 4-node (32 GPU) rccl-tests run. Submits a Slurm job via run_apptainer.sh.
#   ./rccl_4n.sh                     # all_reduce_perf, 32 GPU
#   BENCH=all_gather_perf ./rccl_4n.sh
#   PARTITION=mi3508x ./rccl_4n.sh   # MI355X
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec env NODES=4 "${SCRIPT_DIR}/../run_apptainer.sh"
