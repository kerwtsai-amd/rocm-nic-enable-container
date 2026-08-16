---
name: rocm-nic-infera
description: Run ROCm Infera LLM serving from the ROCm NIC Enabled Container repo on Slurm without Kubernetes — an OpenAI-compatible router over vLLM workers, either single-node mixed workers or 2-node prefill/decode disaggregation with the KV cache moved P to D over RoCE with Mooncake. Use when building infera.sif / etcd.sif, running examples/infera/run_apptainer.sh or run/qwen235b_pd.sh, setting MODE=pd / MODEL / TP / WORKERS / KEEP_ALIVE / ENGINE_ARGS, benchmarking a live stack with run/bench_client.sh or vllm bench serve, enabling tool calling, tuning Mooncake KV transport (MC_GID_INDEX, MC_CUSTOM_TOPO_JSON, INFERA_KV_RAILS), or debugging why the KV fell back to TCP, why torch/vLLM fails to import in the container, or a stale HIP_PATH.
---

# ROCm NIC Container: Infera serving

`examples/infera/` runs [ROCm Infera](https://rocm.docs.amd.com/projects/infera/en/latest/) —
an OpenAI-compatible router in front of vLLM workers, coordinating through etcd. Two topologies:

| `MODE=` | Nodes | What runs |
| --- | --- | --- |
| `mixed` (default) | 1 | etcd + router + *N* workers, each doing its own prefill and decode. |
| `pd` | 2 | Prefill worker on node 0, decode on node 1, **KV cache moved P→D over RoCE** with Mooncake. |

`MODE=pd` is why the example lives in this repo: the KV transfer is GPU Direct RDMA out of VRAM,
so the container needs the vendor provider layer (**rocm-nic-container** skill).

## Build

From the repo root — two images, both landing in `examples/infera/`, ~12 GB of pull:

```bash
make infera APPTAINER_TMPDIR=$WORK/apptainer-build     # infera.sif + etcd.sif
make infera-etcd                                       # just etcd.sif
```

There is no `.def` here: the workload *is* the engine image, so `infera.sif` is built from the
repo's `base.def` provider layer over `INFERA_IMAGE` (`rocm/infera:vllm-v0.1.1`; also
`sglang`/`atom` tags, but only vLLM is driven by this launcher). Deliberately not part of
`make examples`.

## Run

```bash
cd examples/infera
./run_apptainer.sh                        # 1 node, 2 mixed workers, Qwen3-0.6B
MODE=pd ./run_apptainer.sh                # 2 nodes, prefill|decode over RoCE
WORKERS=8 PARTITION=<8-gpu> GPUS=8 ./run_apptainer.sh
KEEP_ALIVE=900 ./run_apptainer.sh         # hold the endpoint open to curl or benchmark
./run/qwen235b_pd.sh                      # preset: 1P1D Qwen3-235B, TP8, tool calling
```

Self-submitting launcher, same convention as the other examples (timestamped
`logs/run_<ts>/{logs,results,cache}`, `sbatch run_apptainer.sh` also works). Ports derive from the
job id (`20000 + jobid % 10000`), so concurrent runs never collide; the router URL is printed at
the top of the job output and the login node routes to it.

| Var | Default | Meaning |
| --- | --- | --- |
| `MODE` | `mixed` | `mixed` or `pd`. |
| `MODEL` | `Qwen/Qwen3-0.6B` | HF id, or a weights directory (resolved, checked for `config.json`, bind-mounted). |
| `WORKERS` / `TP` | `2` / `1` | Mixed workers; TP GPUs per worker (`pd` is always 1P + 1D). |
| `PARTITION` | *(site-specific placeholder)* | `MODE=pd` needs a multi-node partition. |
| `GPUS` | `WORKERS*TP` / `8` | GPUs per node requested. |
| `ROUTER_POLICY` | `kv-aware` / `round-robin` | PD workers publish no KV events, so `pd` defaults to round-robin. |
| `HF_HOME` | `$WORK/hf-cache` | Weight cache shared across runs. |
| `READY_TIMEOUT` / `TIME` | `900` / `1:00:00` | Worker load+register wait; Slurm wall time. |
| `KEEP_ALIVE` | `0` | Seconds to hold the endpoint after the smoke test. |
| `MAX_NUM_SEQS` | `64` | Decode batch ceiling in `pd`; also the benchmark's concurrency ceiling. |
| `ENGINE_ARGS` | *(empty)* | Extra flags appended to every worker (`--max-model-len`, tool-calling flags, …). |
| `INFERA_KV_RAILS` | validated 8-rail map | GPU→NIC mapping for `pd`, in physical GPU order. |
| `INFERA_SIF` / `ETCD_SIF` | this dir | Image paths. Only `pd` needs the RDMA provider layer. |

`MODE=pd` needs **two nodes on the same `bnxt_re` fabric** (an `ionic` node is wired differently),
so set `PARTITION` to one your site lets a job span two nodes on; where such nodes are scarce
expect `PENDING (Resources)`. Under `pd` the weights must be on a filesystem both nodes see (`$WORK` or
`$HOME`, never a node's `/tmp`). Fetch large models with the image's own client, binding all of
`$WORK` so the xet chunk cache under `$HF_HOME` stays inside the bind:

```bash
apptainer exec -B $WORK infera.sif hf download <repo> --local-dir $WORK/models/<name> --max-workers 16
```

For a 235B model think hours, and give the job room for weight loading off shared storage:
`READY_TIMEOUT=2400 TIME=2:00:00`.

## Presets

A configuration worth returning to belongs in `run/<name>.sh`, not shell history: a dozen lines of
`: "${VAR:=…}"` defaults, `export` of the ones the launcher passes through, and
`exec env MODE=pd TP=8 "${SCRIPT_DIR}/../run_apptainer.sh"`. What defines the preset goes on the
`exec env` line; everything else stays overridable per run (`KEEP_ALIVE=3600 ./run/qwen235b_pd.sh`).
It must be `exec`, because the launcher re-submits itself with `sbatch "$0"`. `ENGINE_ARGS` must be
exported — it rides `--export=ALL` since its spaces and commas would be parsed as separators in the
explicit export list. Anything a preset cannot express is a missing knob in the launcher, not a
reason to fork it.

## Benchmark

Benchmarking is a **client**, not a job: hold the stack open once and hit it repeatedly, since the
expensive part is the queue wait plus weight load and `torch.compile`.

```bash
KEEP_ALIVE=1800 ./run_apptainer.sh      # window 1
./run/bench_client.sh --max-concurrency 64        # window 2, runs on the login node
```

The client finds the stack itself (newest `results/stack.env` whose job is still `RUNNING`;
`--run-dir` pins an older one, `--dry-run` prints the command). Flags are forwarded verbatim to
`vllm bench serve` and the last occurrence wins, so they override the defaults: `--backend openai
--endpoint /v1/completions`, `--dataset-name random --random-input-len 1024 --random-output-len
128`, `--num-prompts 256 --max-concurrency 16 --request-rate inf`, `--ignore-eos`, `--num-warmups 8
--seed 0`, TTFT/TPOT/ITL/E2EL percentiles at 50/95/99. `BENCH_ENDPOINT` / `BENCH_BACKEND` /
`BENCH_IGNORE_EOS` switch the chat path and drop `--ignore-eos`. In `MODE=pd`, TTFT is the prefill
node's number and ITL/TPOT the decode node's — read them separately.

Agentic traffic is not the random dataset: an agent step resends the whole transcript, so almost
every input token was prefilled a step earlier. Measure it with `--dataset-name prefix_repetition`
(`--prefix-repetition-{prefix,suffix,output}-len`, `--prefix-repetition-num-prefixes`), where
`num_prompts / num_prefixes` is the turn depth, and quote a warm and a cold run — with
`--num-warmups 0`, or the warmup prefills the prefixes and turns the cold run warm.

Tool calling: schemas reach the prompt regardless, but `tool_choice: "auto"` is rejected unless
both flags are on `ENGINE_ARGS` — `--enable-auto-tool-choice --tool-call-parser hermes`. The parser
must match what the model emits (`hermes` for Qwen3's `<tool_call>` JSON; `qwen3_coder`/`qwen3_xml`
are for Qwen3-**Coder**'s `<function=…>` XML), which is why it is not a launcher default. Real
function-calling traffic can be replayed from BFCL with `--dataset-name hf --dataset-path
gorilla-llm/Berkeley-Function-Calling-Leaderboard --bfcl-categories …` and `BENCH_IGNORE_EOS=0`.

## Fabric notes (all handled by the launcher)

1. **KV registration mode A** is viable and best here: `ib_peer_mem` is loaded with `bnxt_re`
   registered against it, so a device pointer registers directly — nothing pinned, no duplicated KV
   pool, all rails usable. Hence `MC_DISABLE_HIP_TRANSPORT=1 MOONCAKE_DISABLE_HIP_DMABUF=1
   NCCL_IB_DISABLE=1`, and no dma-buf rebuild or KV-pool cap.
2. **`MC_GID_INDEX=3`** — where `bnxt_re` exposes its IPv4-mapped RoCEv2 GID. Infera defaults to 1,
   which is right on an `ionic` fabric and reads back zeros on `bnxt_re`.
3. **`MC_CUSTOM_TOPO_JSON` must be set explicitly.** Infera's default pins every GPU to one NIC when
   the RoCE NICs span multiple subnets, choosing the subnet with the most NICs — so on a node whose
   compute rails each have their own subnet, a couple of storage ports sharing one subnet outvote
   them and the whole KV cache would leave over a storage port.
   `run/mooncake_topo.py` writes the rail-optimized map instead (GPU → closest compute rail, other
   compute rails as fallback, storage excluded); the engine's default is set-if-unset, so providing
   the variable wins. `INFERA_KV_RAILS` overrides the table on a differently wired node.

Re-check a node with the image's own probe:

```bash
srun -p "${PARTITION}" -N1 -n1 --gres=gpu:8 -t 10 apptainer exec infera.sif \
  bash -c 'PYTHONNOUSERSITE=1 python3 -m infera.tools.preflight --network --mooncake'
```

## Container gotchas

| Symptom | Cause and fix |
| --- | --- |
| ``version `GLIBC_2.38' not found`` on `import torch` | The site sets `always use rocm = yes`, so the host's ROCm/libdrm/**libnuma** land in `/.singularity.d/libs` and are searched first. Name `/usr/lib/x86_64-linux-gnu` on `LD_LIBRARY_PATH` to put the image's own libraries back in front. `--rocm` is pointless here; `APPTAINER_ROCM=0` does not stop the site-wide injection. |
| `ImportError: cannot import name 'NamespaceTool'` inside vLLM | `$HOME` is bind-mounted and the host python is also 3.12, so `~/.local/lib/python3.12/site-packages` overrides the image. `PYTHONNOUSERSITE=1`. |
| `ValueError: invalid literal for int() with base 10: ''` in config validation | `rocm/infera:vllm-v0.1.1` ships ROCm 7.2.3 but sets `HIP_PATH=/opt/rocm-7.2.0`; `hipconfig` reports no version and AITER does `int('')`. `base.def` repairs it at build time, the launcher again at run time. |
| The second `srun` step queues behind the first, or a process is pinned to one core | Each process is its own step: `srun --overlap`, and pass `--cpus-per-task` explicitly — weight loading and the vLLM scheduler are CPU-bound. |

Slurm renumbers GPUs per job through `ROCR_VISIBLE_DEVICES`, so `HIP_VISIBLE_DEVICES=0` is the
job's first GPU, not the node's; `run/mooncake_topo.py` composes both to find the physical GPU
behind a rail.

## Verifying the KV really moved over RDMA

Correctness proves nothing — Mooncake delivers KV over TCP just as happily, only slower. The
worker log is the only place they differ, so `MODE=pd` greps for both signatures and fails the run
if either is wrong, writing the verdict to `results/pd_transport.txt`:

| Log line | Meaning |
| --- | --- |
| `installTransport, type=rdma` | RDMA installed. Must be the only transport; a `type=tcp` alongside means part of the KV went over sockets. |
| `Topology discovery complete. Found 0 HCAs` | Mooncake saw no RDMA device — provider missing or the NIC filter matched nothing, so everything fell back to TCP. Check the launcher's `rocm-nic-check` preflight first; it says whether the provider in play came from the image or was bound in from the host (`scripts/nic-host-binds.sh`). |
