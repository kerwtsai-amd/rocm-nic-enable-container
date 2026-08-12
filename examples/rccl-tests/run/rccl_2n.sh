#!/usr/bin/env bash
# Launch a 2-node (16 GPU) rccl-tests run. Submits a Slurm job via run_apptainer.sh.
#   ./rccl_2n.sh                     # all_reduce_perf, 16 GPU
#   BENCH=all_gather_perf ./rccl_2n.sh
#   PARTITION=<your-partition> ./rccl_2n.sh
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec env NODES=2 "${SCRIPT_DIR}/../run_apptainer.sh"
