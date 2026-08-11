# ROCm bnxt Container

A **clean ROCm base container** that adds the Broadcom **libbnxt_re** userspace RoCE
provider on top of a ROCm image, so RCCL/UCX/IBVerbs workloads inside the container can use
**GPU Direct RDMA over a 400G RoCEv2 fabric** (Broadcom NetXtreme / Thor2 `bnxt_re` NICs).

The base image bakes in **no workload** — it is just ROCm + `libbnxt_re` + the rdma-core /
ibverbs stack + build tooling. Runnable benchmarks live under `examples/`, each of which
bootstraps **`From: base.sif`** and adds its workload on top.

It targets the Broadcom 400G RDMA adapters — **P1400G**
([product page](https://www.broadcom.com/products/ethernet-connectivity/network-adapters/p1400g))
and **P2200G** — running the `bnxt_en` / `bnxt_re` driver stack. Built and tested on AMD
Instinct **MI300X / MI355X** nodes.

## Why this container

RDMA over these Broadcom NICs needs a **userspace provider** (`libbnxt_re`) that libibverbs
`dlopen()`s to talk to the kernel `bnxt_re` driver. Stock ROCm images ship a generic
`rdma-core` / `ibverbs-providers` set that **does not include the Broadcom `bnxt_re`
provider**, so inside an unmodified container:

- `ibv_devinfo` / `rdma link` won't expose the `bnxt_re` devices to the app, and
- RCCL/UCX can't open the NIC for GPU Direct RDMA — traffic silently falls back to slow
  TCP sockets, or the job fails outright.

This container fixes that by **compiling `libbnxt_re` from Broadcom's source and installing it
into the container's ibverbs provider directory** (`/usr/lib/x86_64-linux-gnu/libibverbs/`) so
libibverbs can drive the NIC. The work is done **once** in the clean `base.sif`; each example
then bootstraps `From: base.sif` and only adds its workload (rocHPL / rccl-tests /
TransferBench). That keeps the RDMA plumbing in one place, makes example images small and fast
to rebuild, and lets you pin/verify the provider version independently of the benchmarks.

> ### Important: the container and host `libbnxt_re` should match
>
> The userspace provider and the **kernel `bnxt_re` module are a matched pair** — they share a
> private ABI (doorbell layout, WQE/CQE formats, uverbs command structures) and Broadcom
> releases them together under one version number. If the `libbnxt_re` built into the container
> is a very different version from the driver running on the host, you can hit failures to open
> the device, wrong/garbled RDMA behavior, degraded bandwidth, or crashes.
>
> **So build the container's provider to match the host version.** Also mind the `rdma-core`
> generation (the soname: `rdmav57` for rdma-core 50+, which the 236.x line uses). See
> [Finding the host's current `libbnxt_re` version](#finding-the-hosts-current-libbnxt_re-version)
> to discover the number, then build with `make base BNXT_VERSION=<x.y.z.w>`.

## Repository layout

| Path | Purpose |
| --- | --- |
| `base.def` | Clean base image: ROCm + `libbnxt_re` provider + rdma-core/ibverbs + build tooling. |
| `Makefile` | `make base`, `make rochpl`, `make transferbench`, `make examples`, `make all`, `make clean`. |
| `examples/transferbench/` | TransferBench built on `base.sif`; `a2a_n` all-to-all over nearest-NIC RDMA. |
| `examples/rochpl/` | [rocHPL](https://github.com/ROCm/rocHPL) (HPL Linpack) built on `base.sif`; multi-node via MPI/PMIx. |
| `examples/rccl-tests/` | [rccl-tests](https://github.com/ROCm/rccl-tests) collectives on `base.sif`; UCX+OpenMPI (same as rocHPL) + self-built RCCL. |

Large / non-redistributable artifacts are **not** committed (see `.gitignore`): the built
`*.sif` images and the Broadcom `libbnxt_re-*.tar.gz` provider source.

## Component versions

| Component | Version | Where | Notes |
| --- | --- | --- | --- |
| Base image | `rocm/dev-ubuntu-24.04:7.2-complete` | `base.def` | ROCm **7.2** on Ubuntu **24.04**. |
| ROCm | **7.2** | base image | Includes HIP, rocBLAS, and a bundled RCCL. |
| libbnxt_re (Broadcom RoCE provider) | **234.0.154.0** (default) | `base.def` `{{ BNXT_VERSION }}` | Override: `make base BNXT_VERSION=236.1.155.0`. 236.x → soname `rdmav57`. |
| GPU targets | `gfx942` (MI300X), `gfx950` (MI355X) | rccl-tests / transferbench defs | RCCL `--amdgpu_targets`, TransferBench `GPU_TARGETS`. |
| UCX | **v1.18.0** (pinned) | `examples/rccl-tests/rccl-tests.def` | Same MPI/UCX stack as rocHPL. |
| OpenMPI | **v5.0.7** (pinned) | `examples/rccl-tests/rccl-tests.def` | Built `--with-ucx`, `--without-verbs`. |
| RCCL | latest `ROCm/rccl` @ build time | `examples/rccl-tests/rccl-tests.def` | `--depth 1` clone (not pinned); self-built to pin the linked lib. |
| rccl-tests | latest `ROCm/rccl-tests` @ build time | `examples/rccl-tests/rccl-tests.def` | `--depth 1` clone (not pinned). |
| TransferBench | latest `ROCm/TransferBench` @ build time | `examples/transferbench/transferbench.def` | `--depth 1` clone (not pinned). |
| rocHPL | latest [`ROCm/rocHPL`](https://github.com/ROCm/rocHPL.git) @ build time | `examples/rochpl/rochpl.def` | `--depth 1` clone; bundles its own OpenMPI **v5.0.7** + UCX **v1.18.0** under `tpl/`. |

> Components marked "latest @ build time" are cloned with `--depth 1` from their default branch,
> so the exact revision depends on when you build the image. Pin them by editing the
> `git clone` line (add `--branch <tag>`) if you need reproducibility.

## Prerequisites

- An Apptainer/Singularity install (`apptainer` on `$PATH`) and GNU `make`.
- A Slurm cluster with AMD Instinct GPUs and Broadcom `bnxt_re` RoCE NICs.
- **The Broadcom `libbnxt_re` provider source tarball** (only needed to build `base.sif`).

### Obtaining the `libbnxt_re` tarball

The base image compiles Broadcom's userspace RoCE driver (`libbnxt_re`) from source. That
source is **proprietary Broadcom software** and is therefore *not* included in this
repository. Obtain it yourself and drop it **next to `base.def`** before building:

```
rocm-bnxt-container/
├── base.def
└── libbnxt_re-<version>.tar.gz     <-- you provide this
```

**Where to download it.** The userspace RoCE driver ships inside Broadcom's NetXtreme-E
Ethernet driver package. Get it from the adapter's product/downloads page and unpack the
Linux RoCE user-space library source (`libbnxt_re-<version>.tar.gz`):

- **P1400G/P2200G** — <https://www.broadcom.com/products/ethernet-connectivity/network-adapters/p1400g>
  (see the **Documents & Downloads** section → Linux driver package).

Alternatively, use the copy pre-staged on your cluster by the site administrators.

> **Match the host version** (see [Why this container → Important](#important-the-container-and-host-libbnxt_re-should-match)
> for the rationale). First find the host version (below), download that same version, then
> build with `make base BNXT_VERSION=<x.y.z.w>`.

### Finding the host's current `libbnxt_re` version

Run these on a **compute node** (where the `bnxt_re` NICs live) to discover the version to
match:

```bash
# 1) Userspace RoCE provider installed on the host (the number you want to match):
#    e.g. "libbnxt_re-236.1.155.0" or a "version 2xx.x.xxx.x" string.
strings /usr/lib/x86_64-linux-gnu/libibverbs/libbnxt_re-rdmav*.so 2>/dev/null \
  | grep -iE 'libbnxt_re[-_ ]?[0-9]+|version[ :][0-9]+' | head
dpkg -l 2>/dev/null | grep -i bnxt        # Debian/Ubuntu package, if installed that way
rpm -qa 2>/dev/null   | grep -i bnxt      # RHEL/SLES

# 2) Kernel-side bnxt_re / bnxt_en driver + firmware (sanity cross-check):
modinfo bnxt_re 2>/dev/null | grep -i '^version'
cat /sys/module/bnxt_re/version 2>/dev/null
ethtool -i "$(ls /sys/class/infiniband/bnxt_re0/device/net 2>/dev/null | head -1)" \
  2>/dev/null | grep -iE 'driver|version|firmware'

# 3) Confirm the RDMA device is up:
rdma link          # expect bnxt_re* links ACTIVE
ibv_devinfo -v 2>/dev/null | grep -iE 'hca_id|fw_ver'
```

Use the version reported in step (1) as `BNXT_VERSION` when building the base.

## Building

Everything is driven by the `Makefile`. Example images bootstrap `From: base.sif`, and that
path is resolved relative to the build working directory — so **always run `make` from the
repo root** (the Makefile handles this for you).

```bash
module load apptainer          # if your site uses Lmod

# 1) Clean base image (needs libbnxt_re-<BNXT_VERSION>.tar.gz next to base.def):
make base                      # default BNXT_VERSION=234.0.154.0
make base BNXT_VERSION=236.1.155.0

# 2) Example images (each depends on base.sif and rebuilds base if needed):
make transferbench             # -> examples/transferbench/transferbench.sif
make rochpl                    # -> examples/rochpl/rochpl.sif

make examples                  # both examples
make all                       # base + examples
make clean                     # remove built *.sif
```

ROCm "complete" images need a large scratch area (~15–25 GB+) during the base build. If
`/tmp` is small, point the scratch dir at a big filesystem:

```bash
make base APPTAINER_TMPDIR=/path/to/big/fs/apptainer-build
```

## Example: TransferBench `a2a_n` (all-to-all over nearest-NIC RDMA)

`a2a_n` is a **single-node** preset: for every SRC→DST GPU pair it drives an RDMA transfer
using the NIC closest to the SRC GPU to read and the NIC closest to the DST GPU to write,
then prints a SRC×DST bandwidth matrix. TransferBench `dlopen()`s libibverbs at runtime, so
the base image's `libbnxt_re` provider is what enables the `bnxt_re` RoCE path — no MPI needed.

```bash
make base && make transferbench
cd examples/transferbench

./run_a2a_n.sh                          # 1 node x 8 GPU, default size sweep
SIZE=268435456 ./run_a2a_n.sh           # fixed 256 MiB transfers
NUM_QUEUE_PAIRS=2 ./run_a2a_n.sh        # more queue pairs per NIC transfer
CLOSEST_NIC=2,3,1,0,8,9,6,5 ./run_a2a_n.sh   # override the per-GPU nearest-NIC mapping
```

Output lands in `examples/transferbench/logs/run_<ts>/results/a2a_n.out` (the full stdout,
including the bandwidth matrix and aggregate BW). You can also run it directly for a quick
check: `apptainer exec --rocm transferbench.sif /opt/transferbench/TransferBench a2a_n`.

## Example: rocHPL (HPL Linpack, multi-node)

rocHPL builds and bundles its own OpenMPI + UCX (under `tpl/`) linking against the base
image's rdma-core/ibverbs, so multi-node runs use `bnxt_re` RoCE via PMIx.

```bash
make base && make rochpl
cd examples/rochpl

NODES=1 HPL_INPUT=HPL-mi300x-1N.dat ./run_apptainer.sh          # 8-GPU MI300X
NODES=4 HPL_INPUT=HPL-mi300x-4N.dat ./run_apptainer.sh          # 32-GPU MI300X
NODES=1 HPL_INPUT=HPL-sanity.dat    ./run_apptainer.sh          # quick sanity (~1-2 min)
```

Do **not** `sbatch run_apptainer.sh` directly — run it as `./run_apptainer.sh`; it creates a
timestamped `logs/run_<ts>/{logs,results}` folder and submits itself. `HPL_INPUT` (a `.dat`
in `run/`) carries the full HPL problem (`Ns`, `NBs`, `Ps`, `Qs`); `NODES` sizes the Slurm
allocation (8 GPUs/ranks each). The launcher checks `P*Q == NODES*8` and aborts on a mismatch.
The score is the `WR...` line (last column = GFLOP/s); per-rank GPU/NIC pinning lives in
`run/gpu_affinity_wrapper.sh` (rail-optimized RoCE).

## Example: rccl-tests (collective benchmarks, multi-node)

The rccl-tests image builds the **same MPI/UCX stack as rocHPL** (UCX v1.18.0 + OpenMPI
v5.0.7) plus a pinned self-built RCCL, then builds rccl-tests against them. UCX only carries
the MPI bootstrap; the collective traffic goes through RCCL's own IB verbs net plugin
(`NCCL_IB_*`) over `bnxt_re`.

```bash
make base && make rccl-tests
cd examples/rccl-tests

./run/rccl_1n.sh                       # 1 node,  8 GPU   all_reduce_perf
./run/rccl_2n.sh                       # 2 nodes, 16 GPU
./run/rccl_4n.sh                       # 4 nodes, 32 GPU
./run/rccl_6n.sh                       # 6 nodes, 48 GPU

BENCH=all_gather_perf ./run/rccl_4n.sh # a different collective
PARTITION=mi3508x     ./run/rccl_2n.sh # run on MI355X
NODES=2 MAXBYTES=8G ITERS=50 ./run_apptainer.sh   # drive run_apptainer.sh directly
```

Each `run/rccl_<n>n.sh` just sets `NODES=` and calls `run_apptainer.sh`, which creates a
timestamped run folder and submits itself — run them as `./run/rccl_2n.sh`, not via `sbatch`.
Pick the collective with `BENCH=` (`all_reduce_perf`, `all_gather_perf`, `alltoall_perf`,
`broadcast_perf`, `reduce_scatter_perf`, `sendrecv_perf`, …); tune the sweep with `MINBYTES`,
`MAXBYTES`, `STEPFACTOR`, `ITERS`, `WARMUP`. Output lands in
`examples/rccl-tests/logs/run_<ts>/results/<bench>.out`.

## Networking notes (apply to the examples)

- Per-rank NIC selection is rail-optimized: each GPU uses its closest `bnxt_re` NIC. Verify
  the device names on your node with `rdma link` and adjust the mapping if they differ
  (`run/gpu_affinity_wrapper.sh` for rocHPL; `CLOSEST_NIC=` for TransferBench).
- `apptainer exec --rocm` injects the host GPU stack; the launchers bind `/usr/share/libdrm`
  to silence `amdgpu.ids` warnings when the host provides it.
- For rocHPL multi-node: use **PMIx** (`SRUN_MPI=pmix`); `--mpi=pmi2` alone yields singleton
  ranks. Force `OMPI_MCA_pml=ucx` and keep `OMPI_MCA_btl=self,vader`; UCX drives `bnxt_re`
  for the inter-node transport (do not force ethernet via `UCX_NET_DEVICES=ens...`).

## Selecting the `libbnxt_re` version

The version is parametrized in `base.def` via the `{{ BNXT_VERSION }}` Apptainer build arg,
which the Makefile passes for you (default **`234.0.154.0`**; the 236.x line resolves to soname
`rdmav57`, required for rdma-core 50+). To build a different version, place the matching
`libbnxt_re-<x.y.z.w>.tar.gz` next to `base.def` and run:

```bash
make base BNXT_VERSION=<x.y.z.w>
```

## License

The scripts and container definitions in this repository are released under the
[MIT License](LICENSE). This does **not** cover the Broadcom `libbnxt_re` provider, ROCm,
rocHPL, TransferBench, or other third-party components built into the images — those remain
under their respective licenses.
