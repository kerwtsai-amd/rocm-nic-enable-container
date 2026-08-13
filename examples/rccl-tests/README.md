# Example: rccl-tests

[rccl-tests](https://github.com/ROCm/rocm-systems/tree/develop/projects/rccl-tests)
collective-communication benchmarks built on top of the repo's `base.sif` (ROCm + userspace RDMA
providers), for multi-node runs over the Broadcom `bnxt_re` 400G RoCEv2 fabric.

The image builds the **same MPI/UCX stack as the rocHPL example** — **UCX v1.18.0 + OpenMPI
v5.0.7** — plus a pinned self-built **RCCL**, then builds rccl-tests against them. UCX only
carries the small MPI bootstrap; the collective traffic goes through RCCL's own IB verbs net
plugin (`NCCL_IB_*`) over `bnxt_re`.

Both RCCL and rccl-tests are taken from the [ROCm/rocm-systems](https://github.com/ROCm/rocm-systems)
super-repo (a blobless sparse checkout of `projects/rccl` and `projects/rccl-tests`), at the tag
named by `ROCM_SYSTEMS_REF`, default `therock-7.14` to match `base.sif`. The standalone
`ROCm/rccl` and `ROCm/rccl-tests` repos are deprecated and their default branch
(`develop_deprecated`) no longer configures against ROCm 7.14 — it looks for the ROCm version in
`/opt/rocm/.info/version`, which TheRock-era images keep at `/opt/rocm/core/.info/version`, and
then falls back to a `rocm_smi` path that needs a `libdrm` the image does not carry.

## Files

| File | Purpose |
| --- | --- |
| `rccl-tests.def` | `From: base.sif`; builds UCX 1.18 + OpenMPI 5.0.7 + RCCL (`gfx942;gfx950`) + rccl-tests. |
| `run_apptainer.sh` | Parametrized Slurm launcher; submits itself, runs the chosen perf binary via `srun --mpi=pmix`. |
| `run/rccl_{1,2,4,6}n.sh` | Thin wrappers that set `NODES=` and call `run_apptainer.sh`. |

## Build

From the **repo root** (so `From: base.sif` resolves):

```bash
make base && make rccl-tests         # -> examples/rccl-tests/rccl-tests.sif

make rccl-tests ROCM_SYSTEMS_REF=develop   # build RCCL/rccl-tests from a different super-repo ref
```

## Run

```bash
cd examples/rccl-tests

./run/rccl_1n.sh                       # 1 node,  8 GPU   all_reduce_perf
./run/rccl_2n.sh                       # 2 nodes, 16 GPU
./run/rccl_4n.sh                       # 4 nodes, 32 GPU
./run/rccl_6n.sh                       # 6 nodes, 48 GPU

BENCH=all_gather_perf ./run/rccl_4n.sh # a different collective
PARTITION=<your-partition> ./run/rccl_2n.sh # pick the Slurm partition
NODES=2 MAXBYTES=8G ITERS=50 ./run_apptainer.sh   # drive run_apptainer.sh directly
```

Each `run/rccl_<n>n.sh` just sets `NODES=` and calls `run_apptainer.sh`, which creates a
timestamped run folder and submits itself — run them as `./run/rccl_2n.sh`. A direct
`sbatch run_apptainer.sh` also works (the launcher falls back to `SLURM_SUBMIT_DIR`).

### Environment variables

| Var | Default | Meaning |
| --- | --- | --- |
| `BENCH` | `all_reduce_perf` | Perf binary: `all_gather_perf`, `alltoall_perf`, `broadcast_perf`, `reduce_scatter_perf`, `sendrecv_perf`, … |
| `NODES` | `1` | Number of nodes (8 GPUs / ranks each). |
| `PARTITION` | *(site-specific placeholder)* | Slurm partition; set it for your cluster. |
| `MINBYTES` / `MAXBYTES` | `8` / `16G` | Message-size sweep range. |
| `STEPFACTOR` | `2` | Size step factor (doubling). |
| `ITERS` / `WARMUP` | `100` / `20` | Timed / warmup iterations. |
| `CHECK` | `1` | rccl-tests correctness check (`-c`). |
| `TIME` | `1:00:00` | Slurm wall time. |
| `RCCL_REPO` / `RCCL_SIF` | this dir / `rccl-tests.sif` | Override repo dir / image path. |

RCCL does its own topology detection and rail-optimized GPU→NIC selection; the launcher only
gives it the 8 compute NICs (`bnxt_re0-3,5,6,8,9`; `bnxt_re4/7` are storage NICs) and the
RoCEv2 GID index, plus a full `NCCL_*` / `UCX_*` tuning set (see `run_apptainer.sh`).

## Output

```
logs/run_<YYYYmmdd_HHMMSS>_<pid>/
├── logs/     slurm-<jobid>.out / .err
└── results/  <bench>.out   (full stdout, e.g. all_reduce_perf.out with the bus-bandwidth table)
```
