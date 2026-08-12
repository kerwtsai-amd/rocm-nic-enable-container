#!/usr/bin/env bash
#
# One tuned Infera stack, kept as a file instead of as a shell-history line: Qwen3-235B-A22B on
# two nodes, TP8 prefill | TP8 decode over RoCE, serving tool calls. Everything below is a
# default, so a knob can be turned for one run from the caller or, if you keep turning it,
# edited here. MODE and TP are the exception -- they are what makes this a 1P1D 235B run:
#
#   ./run/qwen235b_pd.sh                          # as configured below
#   KEEP_ALIVE=3600 ./run/qwen235b_pd.sh          # a longer benchmark window
#   MAX_NUM_SEQS=128 ./run/qwen235b_pd.sh         # raise the decode batch ceiling
#   ENGINE_ARGS="--enable-auto-tool-choice --tool-call-parser hermes \
#                --max-num-batched-tokens 16384" ./run/qwen235b_pd.sh
#
# Anything this cannot express is a missing knob in run_apptainer.sh, not a reason to fork it.
# For other shapes -- a mixed-worker node, a smaller model -- call the launcher directly.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Local weights, so nothing goes through HF_HOME. Under MODE=pd the directory has to be on a
# filesystem both nodes see, hence $WORK.
: "${MODEL:=${WORK:-${HOME}}/models/Qwen3-235B-A22B-Instruct-2507}"
# Qwen3's chat template emits Hermes-style <tool_call>{json}</tool_call>; without both flags the
# engine rejects the tool_choice="auto" that every agent client sends.
: "${ENGINE_ARGS:=--enable-auto-tool-choice --tool-call-parser hermes}"
# Decode-side batch ceiling, and therefore the benchmark's concurrency ceiling.
: "${MAX_NUM_SEQS:=64}"
# 438 GiB of weights off shared storage into eight GPUs, twice, plus torch.compile: ~15 minutes.
: "${READY_TIMEOUT:=2400}"
: "${TIME:=2:00:00}"
# Room for a real sweep with run/bench_client.sh once the stack is up.
: "${KEEP_ALIVE:=1800}"

export MODEL ENGINE_ARGS MAX_NUM_SEQS READY_TIMEOUT TIME KEEP_ALIVE

# exec, not a subshell: run_apptainer.sh re-submits itself with sbatch "$0", so it has to be the
# process Slurm sees, not this wrapper.
exec env MODE=pd TP=8 "${SCRIPT_DIR}/../run_apptainer.sh"
