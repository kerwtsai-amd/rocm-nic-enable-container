# Example: ROCm Infera

[ROCm Infera](https://rocm.docs.amd.com/projects/infera/en/latest/) — A lightweight inference-serving layer for AMD ROCm GPUs. Infera (the infera package) puts an OpenAI-compatible endpoint in front of one or many model workers, and routes each request to the best worker — by cache locality, by load, or by splitting prefill and decode across GPUs. It runs vLLM, SGLang, or ATOM underneath, and adds an AMD-native tiered KV cache that spills from GPU memory to RAM, NVMe, and the network.


Two topologies:

| `MODE=` | Nodes | What runs |
| --- | --- | --- |
| `mixed` (default) | 1 | etcd + router + *N* mixed workers, each doing its own prefill and decode. The upstream quickstart, minus Docker. |
| `pd` | 2 | **Prefill/decode disaggregation**: prefill worker on node 0, decode worker on node 1, KV cache moved P→D over the Broadcom `bnxt_re` 400G RoCEv2 fabric with Mooncake. |

`MODE=pd` is why this example lives in this repo: the KV transfer is GPU Direct RDMA out of
VRAM, so the container needs the Broadcom userspace provider that `infera.sif` adds.

## Files

| File | Purpose |
| --- | --- |
| `run_apptainer.sh` | Slurm launcher; submits itself, brings up etcd → router → workers, smoke-tests the endpoint, verifies the KV transport, tears down. |
| `run/qwen235b_pd.sh` | Preset: the 1P1D Qwen3-235B stack with tool calling, as a file rather than eight env vars (see [Presets](#presets)). |
| `run/bench_client.sh` | Attaches to a stack that is already up and runs `vllm bench serve` against it (see [Benchmark](#benchmark)). |
| `run/mooncake_topo.py` | Emits a rail-optimized `MC_CUSTOM_TOPO_JSON` so KV registers on each GPU's closest compute rail (see [Fabric notes](#fabric-notes)). |
| `infera.sif` | The engine image: `rocm/infera:vllm-v0.1.1` + the repo's RDMA provider layer. Not committed. |
| `etcd.sif` | The service registry the router and workers coordinate through (`quay.io/coreos/etcd`). Not committed. |

There is no `.def` here: the workload *is* the engine image, so `infera.sif` is built straight
from the repo's `base.def` provider/rdma layer over `INFERA_IMAGE`, rather than layering
a workload of our own on `EXAMPLE_BASE`.

## Build

From the **repo root** — two images, both landing in this directory:

```bash
make infera        # -> examples/infera/infera.sif  (rocm/infera:vllm-v0.1.1 + RDMA providers)
                   #    examples/infera/etcd.sif    (apptainer pull docker://quay.io/coreos/etcd:v3.5.14, ~20 MB)
```

`make infera-etcd` builds just the etcd image (`ETCD_IMAGE=` for another tag).

`infera.sif` is a ~12 GB pull, so give the build real scratch space:

```bash
make infera APPTAINER_TMPDIR=$WORK/apptainer-build
```

Swap the engine image with `INFERA_IMAGE=` (`rocm/infera:{vllm,sglang,atom}-v0.1.1`; vLLM is
the smallest and the only one this launcher drives today). `make infera` is deliberately not
part of `make examples` — it pulls its own engine image instead of stacking on a base.

## Run

```bash
cd examples/infera

./run_apptainer.sh                       # 1 node, 2 mixed workers, Qwen3-0.6B, on mi3002x
MODE=pd ./run_apptainer.sh               # 2 nodes, prefill|decode over RoCE, on mi3008xl
WORKERS=8 PARTITION=mi3008x GPUS=8 ./run_apptainer.sh    # a full node of mixed workers
MODEL=Qwen/Qwen3-8B TP=2 ./run_apptainer.sh

KEEP_ALIVE=900 ./run_apptainer.sh        # hold the endpoint open 15 min, to curl or benchmark

# 2 nodes × 8 MI300X, TP8 prefill | TP8 decode, a 235B MoE from local weights, tool calls on
./run/qwen235b_pd.sh                     # see Presets -- one file instead of eight env vars
KEEP_ALIVE=3600 ./run/qwen235b_pd.sh     # its defaults still take a caller's override
```

The launcher creates a timestamped run folder and submits itself; a direct
`sbatch run_apptainer.sh` also works (it falls back to `SLURM_SUBMIT_DIR`).

`MODE=pd` needs **two MI300X nodes** — the `bnxt_re` fabric is what the KV path is built on, and
the MI350X nodes are wired differently (see [Fabric notes](#fabric-notes)). Only `mi3008xl` (or
`catchall`) will allocate more than one node, and with a small number of nodes shared cluster-wide the job
often sits in `PENDING (Resources)` for a while: `squeue -u $USER` to watch, `sinfo -p mi3008xl`
to see how many are free before you submit.

Ports are derived from the job id (`20000 + jobid % 10000`), so concurrent runs and other
tenants of a shared node never collide. The router URL is printed at the top of the job output;
with `KEEP_ALIVE` set you can talk to it from the login node:

```bash
curl http://<node0-ip>:<port>/v1/chat/completions -H 'Content-Type: application/json' \
  -d '{"model":"Qwen/Qwen3-0.6B","messages":[{"role":"user","content":"1+1=?"}],"max_tokens":50}'
```

### Local weights

`MODEL` may be a directory instead of a HuggingFace id. The launcher resolves it to an absolute
path, checks it looks like a model (`config.json`), and bind-mounts it into every container, so
nothing has to go through `HF_HOME`:

```bash
MODEL=$WORK/models/Qwen3-235B-A22B-Instruct-2507 TP=8 MODE=pd ./run_apptainer.sh
```

Under `MODE=pd` the directory has to be on a filesystem **both nodes** see — `$WORK` or `$HOME`,
never a node's `/tmp`. Fetching a model into `$WORK` uses the image's own `hf` client:

```bash
apptainer exec -B $WORK infera.sif \
  hf download Qwen/Qwen3-235B-A22B-Instruct-2507 \
      --local-dir $WORK/models/Qwen3-235B-A22B-Instruct-2507 --max-workers 16
```

Bind all of `$WORK`, not just the destination: xet stages chunks through a cache under
`$HF_HOME`, so if that path falls outside the bind the download dies a few gigabytes in with
`OSError: Read-only file system`.

Budget the time: for a model this size think hours, not minutes. The limit is the cluster's
egress path rather than the client, so `--max-workers` and `HF_XET_HIGH_PERFORMANCE=1` change
little. Watch it with `du -sh`, and note that in-flight files are preallocated under
`<local-dir>/.cache/huggingface/download`, so short samples read far faster than the real rate.

Weight loading is the long pole for a large model — hundreds of GB off shared storage into eight GPUs —
so give the job room: `READY_TIMEOUT=2400 TIME=2:00:00`.

### Environment variables

| Var | Default | Meaning |
| --- | --- | --- |
| `MODE` | `mixed` | `mixed` (1 node) or `pd` (2 nodes, prefill/decode disaggregated). |
| `MODEL` | `Qwen/Qwen3-0.6B` | HF id, or a directory of weights (bind-mounted automatically — see [Local weights](#local-weights)). |
| `WORKERS` | `2` | Mixed workers (`MODE=pd` is always 1 prefill + 1 decode). |
| `TP` | `1` | Tensor-parallel GPUs per worker. |
| `PARTITION` | `mi3002x` / `mi3008xl` | Slurm partition. `MODE=pd` needs a multi-node one. |
| `GPUS` | `WORKERS*TP` / `8` | GPUs per node to request. |
| `ROUTER_POLICY` | `kv-aware` / `round-robin` | Worker selection. Defaults to `kv-aware` for `mixed`, `round-robin` for `pd` (PD workers publish no KV events, so kv-aware would have no feed). |
| `HF_HOME` | `$WORK/hf-cache` | Weight cache, shared across runs. |
| `READY_TIMEOUT` | `900` | Seconds to wait for workers to load and register. |
| `KEEP_ALIVE` | `0` | Seconds to hold the endpoint open after the smoke test — the window [`run/bench_client.sh`](#benchmark) works in. |
| `MAX_TOKENS` | `64` | `max_tokens` for the smoke-test completions. |
| `MAX_NUM_SEQS` | `64` | Decode-side batch ceiling in `MODE=pd`. Also a benchmark ceiling: asking for more concurrency than this only lengthens the queue. |
| `ENGINE_ARGS` | *(empty)* | Extra flags appended to every engine worker, e.g. `--enable-expert-parallel --max-model-len 32768`. Also how the tool-calling flags get in (see [Tool calling](#tool-calling)). |
| `TIME` | `1:00:00` | Slurm wall time. |
| `PORT_BASE` | `20000 + jobid % 10000` | First port of the block the stack uses (etcd, router, workers, Mooncake bootstrap). |
| `INFERA_KV_RAILS` | validated 8-rail map | GPU→NIC mapping for `MODE=pd`, in physical GPU order. |
| `INFERA_SIF` / `ETCD_SIF` | this dir | Override image paths. `INFERA_SIF` may point at a stock `apptainer pull docker://rocm/infera:…` image; only `MODE=pd` needs the RDMA provider layer. |

### Presets

A configuration worth returning to does not belong in your shell history. `run_apptainer.sh`
stays the generic launcher — every knob above, no opinions — and a preset under `run/` is a
dozen lines that pin the ones a particular stack needs and `exec` it:

```bash
: "${MODEL:=${WORK:-${HOME}}/models/Qwen3-235B-A22B-Instruct-2507}"
: "${ENGINE_ARGS:=--enable-auto-tool-choice --tool-call-parser hermes}"
# ... one commented default per knob ...
export MODEL ENGINE_ARGS MAX_NUM_SEQS READY_TIMEOUT TIME KEEP_ALIVE
exec env MODE=pd TP=8 "${SCRIPT_DIR}/../run_apptainer.sh"
```

`run/qwen235b_pd.sh` is the 1P1D 235B stack, tool calling included; it is the one to edit when
that configuration changes, and the one to copy for a different model. Two details make the
pattern work. `MODE` and `TP` are set on the `exec env` line because they define the preset,
while everything else is a `: "${VAR:=…}"` default, so `KEEP_ALIVE=3600 ./run/qwen235b_pd.sh`
still wins for one run. And it has to be `exec`, not a subshell: the launcher re-submits itself
with `sbatch "$0"`, so it must be the process Slurm sees rather than the wrapper.

`ENGINE_ARGS` rides along on `sbatch --export=ALL` rather than the explicit `--export` list —
its value contains spaces and commas, which that list would parse as separators — so a preset
has to `export` it, which is why the exports are spelled out above.

Anything a preset cannot express is a missing knob in the launcher, not a reason to fork it.

## Benchmark

Benchmarking is a **client**, not a job. The launcher's smoke test only proves the stack answers;
throughput and latency numbers come from `vllm bench serve`, and the only expensive part of
getting them is what happens *before* the first request — a queue wait, then minutes of weight
load and `torch.compile`. Paying that per data point makes tuning miserable, so hold the stack
open once and hit it as often as you like:

```bash
# window 1: bring the stack up and keep it
KEEP_ALIVE=1800 ./run_apptainer.sh            # or MODE=pd KEEP_ALIVE=1800 …

# window 2: measure, change one thing, measure again
./run/bench_client.sh                                     # the defaults below
./run/bench_client.sh --max-concurrency 64
./run/bench_client.sh --random-input-len 4096 --random-output-len 512 --num-prompts 512
```

The router listens on the node's management address, which the login node routes to, so the
client runs right where you type it — `apptainer exec infera.sif vllm bench serve` against
the live endpoint. No second Slurm job, no `srun`, nothing to queue. It finds the stack itself:
the launcher writes `results/stack.env` the moment the router is servable, and the client picks
the newest one whose job is still `RUNNING` (`--run-dir <dir>` to pin an older one, `--dry-run`
to see the command without sending traffic).

Every flag is forwarded verbatim to `vllm bench serve` and, since the last occurrence of an
option wins, overrides these defaults:

| Default | Why |
| --- | --- |
| `--backend openai --endpoint /v1/completions` | Text completions, no chat template — nothing between the request and the engine. `BENCH_ENDPOINT=/v1/chat/completions BENCH_BACKEND=openai-chat` for the chat path. |
| `--dataset-name random --random-input-len 1024 --random-output-len 128` | Synthetic prompts of an exact token length: the shape of the traffic is the thing you are varying. |
| `--num-prompts 256 --max-concurrency 16 --request-rate inf` | 256 requests, 16 in flight. `--request-rate` caps arrivals if you want a fixed load instead of saturation. |
| `--ignore-eos` | Every request produces exactly `--random-output-len` tokens. Without it a model that stops early inflates throughput and makes two runs incomparable (`BENCH_IGNORE_EOS=0` to drop it). |
| `--num-warmups 8 --seed 0` | Warmups stay out of the percentiles; the seed keeps the prompt set identical between runs. |
| `--percentile-metrics ttft,tpot,itl,e2el --metric-percentiles 50,95,99` | TTFT is the prefill's number, ITL/TPOT the decode's — in `MODE=pd` they live on different nodes, so read them separately. |

Each run appends to the stack's run folder and prints the line worth keeping:

```
<label>  concurrency=32  requests=128/128  isl~1024 osl~128  <duration>
  output tok/s <…>   req/s <…>   total tok/s <…>
  TTFT ms   mean <…>   p50 <…>   p99 <…>
  ITL  ms   mean <…>   p50 <…>   p99 <…>
```

Sizing: a run is `num_prompts / (concurrency × req/s per stream)` plus the client's own startup,
which is a tokenizer load. The examples above are short enough that a 30-minute `KEEP_ALIVE`
holds a real sweep. If a client on the login node ever becomes the bottleneck — a tiny model at
very high concurrency — put the same call inside the allocation with
`srun --overlap --jobid=<jobid> -w <node0>`.

### Agentic traffic

The defaults describe chat: an input and an output of the same order of magnitude, every prompt
unique. An agent step is neither. It carries a system prompt, a dozen-plus tool schemas, a
growing transcript and whatever the last tool returned — 8k to 100k input tokens — and answers
with one tool call, a couple of hundred. And because the loop resends the whole conversation
each step, almost all of those input tokens were already prefilled one step earlier. Measuring
that with `--dataset-name random` prices every request as a cache miss:

```bash
# few sessions, many turns each: prefix is the transcript, suffix the new tool result
./run/bench_client.sh --dataset-name prefix_repetition \
  --prefix-repetition-prefix-len 8192 --prefix-repetition-suffix-len 512 \
  --prefix-repetition-num-prefixes 6 --prefix-repetition-output-len 128 \
  --num-prompts 48 --max-concurrency 8 --num-warmups 0 --label agentic-warm

# same tokens, no reuse at all -- the lower bound the random dataset would have given you
./run/bench_client.sh --dataset-name prefix_repetition \
  --prefix-repetition-prefix-len 8192 --prefix-repetition-suffix-len 512 \
  --prefix-repetition-num-prefixes 48 --prefix-repetition-output-len 128 \
  --num-prompts 48 --max-concurrency 8 --num-warmups 0 --label agentic-cold
```

`num_prompts / num_prefixes` is the turn depth, so the first run is six sessions of eight turns
and the second is forty-eight sessions of one. `--num-warmups 0` matters in both: a warmup would
prefill the prefixes before the clock starts and turn even the cold run warm.

Real traffic sits between them, so quote both. Two more knobs are worth reaching for. The longer
the prefix, the more sharply TTFT splits in two — each session's first turn pays a full prefill
while every later turn is nearly free — so read the percentiles and distrust any mean over them.
And `--request-rate 2 --burstiness 0.3` replaces closed-loop saturation with the bursty arrivals
that parallel subagents actually produce, which is the only setting where
`--goodput ttft:1000 e2el:5000` means anything.

### Tool calling

Tool schemas reach the prompt whether or not the engine can parse a call back out: the router
forwards `tools` and the chat template renders them, so a dozen ordinary function definitions
dwarf the user's own message and the prompt is mostly schema. The prefill cost of carrying tools
is therefore already measurable on a stack started the usual way. What is not is
`tool_choice: "auto"`, which every real agent client sends and which the engine rejects outright:

```
"auto" tool choice requires --enable-auto-tool-choice and --tool-call-parser to be set
```

Both flags, together, on `ENGINE_ARGS` — as in the 235B example under [Run](#run). They are
frontend arguments rather than engine ones, but `infera.engine.vllm` only claims its own options
and forwards the rest to the `vllm serve` it spawns, so nothing else has to change:

```bash
ENGINE_ARGS="--enable-auto-tool-choice --tool-call-parser hermes"
```

The parser has to match what the model emits, so it is deliberately not a launcher default —
`hermes` would break the moment the model changes. Qwen3's own chat template asks for
`<tool_call>\n{"name": …, "arguments": …}\n</tool_call>`, which is the Hermes dialect;
`qwen3_coder` and `qwen3_xml` parse Qwen3-**Coder**'s `<function=…>` XML instead and will find
nothing in this model's output.

With that in place, `vllm bench serve` can replay real function-calling traffic from
[BFCL](https://huggingface.co/datasets/gorilla-llm/Berkeley-Function-Calling-Leaderboard) —
tool schemas translated to OpenAI format and attached per request, so the prompt shape is the
production one rather than synthetic tokens:

```bash
BENCH_IGNORE_EOS=0 BENCH_BACKEND=openai-chat BENCH_ENDPOINT=/v1/chat/completions \
./run/bench_client.sh --dataset-name hf \
  --dataset-path gorilla-llm/Berkeley-Function-Calling-Leaderboard \
  --bfcl-categories simple,live_simple,multiple \
  --num-prompts 128 --max-concurrency 16 --label bfcl-tools
```

`BENCH_IGNORE_EOS=0` is load-bearing here and the one default worth dropping for this dataset:
finishing a tool call *is* the natural stop, and `--ignore-eos` would make the model ramble past
it, replacing the short output an agent step really has with a padded one.

## Fabric notes

Three things about this cluster that the engine's own defaults get wrong, all handled by the
launcher. Infera's node probe ships in the image if you want to re-check a node yourself:

```bash
srun -p mi3008x -N1 -n1 --gres=gpu:8 -t 10 apptainer exec infera.sif \
  bash -c 'PYTHONNOUSERSITE=1 python3 -m infera.tools.preflight --network --mooncake'
```

**1. KV registration mode.** Mode **A** (bare `ibv_reg_mr` against a peer-memory module) is
viable and best here: `ib_peer_mem` is loaded with `bnxt_re` registered against it
(`grep ib_peer_mem /proc/modules` shows it in use), so a device pointer registers directly —
nothing is pinned, the KV pool is not duplicated in VRAM, and all 400G rails can carry KV.
No dma-buf image rebuild, no KV-pool cap:

```
MC_DISABLE_HIP_TRANSPORT=1 MOONCAKE_DISABLE_HIP_DMABUF=1 NCCL_IB_DISABLE=1
```

**2. `MC_GID_INDEX=3`.** `bnxt_re` exposes its IPv4-mapped RoCEv2 GID at index 3 (same index
the rccl-tests example uses for `NCCL_IB_GID_INDEX`). Infera defaults to `1`, the layout of the
ionic fabric it was tuned on — and this cluster has that fabric too, just not on these nodes:
the MI350X nodes (`node-*`) carry 8 `ionic_*` compute rails plus 2 `bnxt_re` storage ports,
and there GID 3 reads back all zeros while GID 1 is the right one. Everything here is for the
MI300X `bnxt_re` nodes; on an ionic node drop `MC_GID_INDEX` and let the default stand.

**3. `MC_CUSTOM_TOPO_JSON` must be set explicitly.** `apply_mooncake_topology_default()` pins
every GPU to a single NIC whenever the node's RoCE NICs span more than one subnet, choosing the
first NIC of whichever subnet holds the *most* NICs. On this site the eight compute rails each
own a private `a per-rail /24` while `bnxt_re4` and `bnxt_re7` share `a shared /24`, so the
**shared storage storage subnet wins 2-to-1** and the whole KV cache would leave the node over a storage
port. `run/mooncake_topo.py` writes the rail-optimized map instead (GPU → closest compute rail,
other compute rails as fallback, storage NICs excluded); because the engine's default is
set-if-unset, providing the variable takes precedence. The GPU→NIC table is the same validated
one the rocHPL example uses; override with `INFERA_KV_RAILS` on a node wired differently.

## Container notes

Four things that have nothing to do with Infera but will stop the engine dead in a container on
this cluster. All are handled by the launcher; they are written down because the failure modes
are unhelpful and expensive to rediscover.

**Host libraries are injected whether you ask or not.** `/etc/apptainer/apptainer.conf` here sets
`always use rocm = yes`, so the host's ROCm, OpenCL, libdrm and **libnuma** are placed in
`/.singularity.d/libs` for every container — with no `--no-rocm` to opt out — and that directory
is searched before the image's own libraries. An Ubuntu 24.04 host's `libnuma.so.1` then shadows
a 22.04-based image's copy and `import torch` fails with
``version `GLIBC_2.38' not found``. The launcher names `/usr/lib/x86_64-linux-gnu` on
`LD_LIBRARY_PATH` to put the image's libraries back in front. (Passing `--rocm` explicitly is
therefore pointless here; `APPTAINER_ROCM=0` disables the flag but not the site-wide injection.)

**Your `$HOME` python packages leak in.** Apptainer bind-mounts `$HOME`, the host python is also
3.12, so `~/.local/lib/python3.12/site-packages` joins the container's `sys.path` and quietly
overrides the image — a host `openai` package produced
`ImportError: cannot import name 'NamespaceTool'` deep inside vLLM's tool parsers. Hence
`PYTHONNOUSERSITE=1`.

**`HIP_PATH` in the engine image is stale.** `rocm/infera:vllm-v0.1.1` ships ROCm 7.2.3 but sets
`HIP_PATH=/opt/rocm-7.2.0`, which does not exist in the image. `hipconfig` reports no version,
AITER (on by default in Infera) does `int('')` on it, and vLLM dies in config validation with
`ValueError: invalid literal for int() with base 10: ''`. `base.def` repairs any
non-resolving `HIP_PATH` at build time and the launcher repeats the fix at runtime, so a stock
`apptainer pull docker://rocm/infera:...` image works too.

**Slurm steps need their resources spelled out.** Each process is its own step via
`srun --overlap` (without `--overlap` the second step queues behind the first), and each must
pass `--cpus-per-task` explicitly or it is confined to a single core — weight loading and the
vLLM scheduler are CPU-bound and the difference is minutes. Note also that Slurm renumbers GPUs
per job through `ROCR_VISIBLE_DEVICES`, so `HIP_VISIBLE_DEVICES=0` is the job's first GPU, not
the node's; `run/mooncake_topo.py` composes both to find the physical GPU behind a rail.

## Verifying the KV really moved over RDMA

Correctness cannot show this — Mooncake delivers the KV over TCP just as happily, only slower.
The worker log is the only place the two differ, so `MODE=pd` greps for both signatures and
fails the run if either is wrong:

| Log line | Meaning |
| --- | --- |
| `installTransport, type=rdma` | RDMA transport installed. Must be the only one; a `type=tcp` alongside it means part of the KV went over sockets. |
| `Topology discovery complete. Found 0 HCAs` | Mooncake saw no RDMA device — the provider is missing or the NIC filter matched nothing. Everything falls back to TCP. |

The verdict lands in `results/pd_transport.txt`.

## Output

```
logs/run_<YYYYmmdd_HHMMSS>_<pid>/
├── logs/      slurm-<jobid>.{out,err}, etcd.log, router.log,
│              worker<N>.log  (mixed)  |  prefill.log, decode.log  (pd)
├── results/   stack.env       what run/bench_client.sh attaches to
│              workers.json, chat1.json, chat2.json, pd_transport.txt
│              bench/bench_<stamp>.{json,log}   one pair per benchmark run
└── cache/     vllm / triton / inductor compile caches, mc_topo_<role>.json
```
