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
| `rccl-tests.env` | The sweep, the MPI wiring and the `NCCL_*` / `UCX_*` tuning; sourced per rank inside the container. |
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
| `TIME` | `1:00:00` | Slurm wall time. |
| `RCCL_REPO` / `RCCL_SIF` | this dir / `rccl-tests.sif` | Override repo dir / image path. |
| `RCCL_ENV_FILE` | `rccl-tests.env` | Which tuning file to load (see below). |

## Tuning: `rccl-tests.env`

Everything that gets adjusted between runs — the message-size sweep, iteration counts, the MPI/PMIx
wiring and the whole `NCCL_*` / `UCX_*` / `HSA_*` set — lives in `rccl-tests.env`. The launcher
sources it **inside the container, once per rank**, immediately before it execs the perf binary,
and does nothing with the contents itself.

That is what lets the file hold all of it rather than just the constants: at that point `$SLURM_*`
is defined (so `OMPI_COMM_WORLD_RANK=$SLURM_PROCID` and friends belong there) and the sysfs and
route table of the node the rank actually landed on are in reach (so `detect_compute_nics` and
`detect_oob_iface` belong there too). `run_apptainer.sh` is left with Slurm plumbing only, and the
two detection rules can be read and changed next to the variables they set.

Two rules when editing it:

- Every line is written `${VAR:-value}`, so an inline override still wins:
  `MAXBYTES=256M ./run/rccl_2n.sh`.
- **Commenting a line out does not restore the value shown** — the variable is then simply not
  set, and RCCL or UCX applies its own default. That is the point: comment out
  `NCCL_MIN_NCHANNELS` to see what RCCL picks by itself, uncomment `NCCL_DEBUG=INFO` to get its
  topology decisions.

Keep several profiles side by side with `RCCL_ENV_FILE=tuning-b.env ./run/rccl_4n.sh`. Whichever
file is used is copied into the run folder at submit time and the job sources **that copy**, so a
result carries the settings that produced it even if the original is edited while the job queues.

| Var | Default | Meaning |
| --- | --- | --- |
| `MINBYTES` / `MAXBYTES` | `8` / `16G` | Message-size sweep range. |
| `STEPFACTOR` | `2` | Size step factor (doubling). |
| `NGPUS_PER_RANK` | `1` | GPUs per rank (`-g`). |
| `ITERS` / `WARMUP` | `100` / `20` | Timed / warmup iterations. |
| `CHECK` | `1` | rccl-tests correctness check (`-c`). |
| `NCCL_IB_HCA` / `UCX_NET_DEVICES` | *(`detect_compute_nics`)* | Set to name the RDMA devices yourself. |
| `NCCL_SOCKET_IFNAME` | *(`detect_oob_iface`)* | Set to name the bootstrap interface yourself. |
| `NCCL_IB_GID_INDEX` | `3` | RoCEv2 GID entry. |
| `OMPI_*` / `PMIX_*` | see file | Open MPI 5 world and transport selection, read per rank from `$SLURM_*`. |
| *(the rest)* | | GDR, channels, shared memory — see the file. |

RCCL does its own topology detection and rail-optimized GPU→NIC selection; it only has to be handed
the compute NICs, the RoCEv2 GID index and an interface for its bootstrap.

Which devices those are is **detected from sysfs on each node**, not tabulated: a NIC counts as a
compute NIC when it shares the longest PCIe path with one of the GPUs, so frontend and storage
NICs (no GPU under their switch) and non-`ACTIVE` ports drop out on their own. This has to be
discovered because RDMA device names are not portable between sites — the same Broadcom hardware
appears as `bnxt_re0…9` in driver probe order on one cluster and as `rocep6s0`, `rocep22s0`,
`rocep102s0`, … under systemd's persistent RDMA naming on another. A hardcoded list names nothing
on the latter, and the job then dies at MPI init with

```
UCX  WARN  network devices 'bnxt_re0:1',... are not available, please use one or more of: ...
```

Note that a site's interface labels are not a substitute for this: on a host presenting
`be0-gpu3`, `be1-gpu2`, … the `-gpu<N>` suffix follows the site's own GPU numbering, which is
**not** HIP/KFD device order. Read the pairing from PCIe topology (as `detect_compute_nics` and
rocHPL's `gpu_affinity_wrapper.sh` do), not from the name.

`NCCL_SOCKET_IFNAME` is asked of the route table for the same kind of reason: RCCL's out-of-band
bootstrap is plain TCP, and given only an exclusion list it will take a rail port. Where the rails
are per-node point-to-point links (`11.<node>.<rail>.2/30`, a /30 with no room for the peer), that
address is not in the other node's subnet, the bootstrap ring never connects, and the job **hangs
with no error at all** — every rank parked in `ncclCommInitRankConfig … Init START` while the size
sweep never starts.

`detect_oob_iface` takes the address Slurm gives every rank for the node the job was launched from
(`SLURM_SRUN_COMM_HOST`), which sits on the management network that also carries inter-node traffic,
and names the interface that reaches it. On the launch node itself — a batch job's `srun` starts on
the first node of the allocation — that address is local and routes to `lo`, so there it names the
interface holding the address instead; both paths land on the same frontend interface, and no Slurm
binaries are needed inside the container.

## Output

```
logs/run_<YYYYmmdd_HHMMSS>_<pid>/
├── rccl-tests.env   the tuning this run sourced
├── logs/     slurm-<jobid>.out / .err
└── results/  <bench>.out   (full stdout, e.g. all_reduce_perf.out with the bus-bandwidth table)
```
