#!/usr/bin/env bash
# Launch a 6-node (48 GPU) rccl-tests run. Submits a Slurm job via run_apptainer.sh.
#   ./rccl_6n.sh                     # all_reduce_perf, 48 GPU
#   BENCH=all_gather_perf ./rccl_6n.sh
#   PARTITION=mi3508x ./rccl_6n.sh   # MI355X
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec env NODES=6 "${SCRIPT_DIR}/../run_apptainer.sh"
