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
> **So build the container's provider to match the host version.** See
> [Finding the host's current `libbnxt_re` version](#finding-the-hosts-current-libbnxt_re-version)
> to discover the number, then build with `make base BNXT_VERSION=<x.y.z.w>`.
>
> The `-rdmav<N>` filename suffix, on the other hand, is *not* something you pick — see
> [The `-rdmav<N>` suffix](#the--rdmavn-suffix).

## Repository layout

| Path | Purpose |
| --- | --- |
| `base.def` | Clean base image: ROCm + `libbnxt_re` provider + rdma-core/ibverbs + build tooling. |
| `base-therock.def` | Template for the ROCm **7.14** bases — swappable `BASE_IMAGE` builds `base-therock.sif`, `base-vllm.sif` or `base-sglang.sif`. |
| `Makefile` | `make base`, `make base-therock`, `make base-vllm`, `make base-sglang`, `make rochpl`, `make transferbench`, `make examples`, `make all`, `make clean`. |
| `examples/transferbench/` | TransferBench built on `base.sif`; `a2a_n` all-to-all over nearest-NIC RDMA. |
| `examples/rochpl/` | [rocHPL](https://github.com/ROCm/rocHPL) (HPL Linpack) built on `base.sif`; multi-node via MPI/PMIx. |
| `examples/rccl-tests/` | [rccl-tests](https://github.com/ROCm/rccl-tests) collectives on `base.sif`; UCX+OpenMPI (same as rocHPL) + self-built RCCL. |

Large / non-redistributable artifacts are **not** committed (see `.gitignore`): the built
`*.sif` images and the Broadcom `libbnxt_re-*.tar.gz` provider source.

## Component versions

| Component | Version | Where | Notes |
| --- | --- | --- | --- |
| Base image | `rocm/dev-ubuntu-24.04:7.2-complete` | `base.def` | ROCm **7.2** on Ubuntu **24.04**. |
| Base image (alt) | `rocm/dev-ubuntu-24.04:7.14.0-full`, or the ROCm 7.14 vLLM / SGLang images | `base-therock.def` `{{ BASE_IMAGE }}` | ROCm **7.14** on Ubuntu **24.04**; see [Base image variants](#base-image-variants). |
| ROCm | **7.2** | base image | Includes HIP, rocBLAS, and a bundled RCCL. |
| libbnxt_re (Broadcom RoCE provider) | **234.0.154.0** (default) | `base.def` `{{ BNXT_VERSION }}` | Override: `make base BNXT_VERSION=236.1.155.0`. Installs as `libbnxt_re-rdmav34.so`. |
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

## Base image variants

The `libbnxt_re` / rdma-core layer is identical no matter which ROCm image it goes on top of, so
`base-therock.def` is a **template**: `From: {{ BASE_IMAGE }}` with a `%arguments` default, and the
Makefile swaps the image per target. One def, three images:

| Target | Image built | Base image | Contents |
| --- | --- | --- | --- |
| `make base` | `base.sif` | `rocm/dev-ubuntu-24.04:7.2-complete` | ROCm **7.2** (separate `base.def`) |
| `make base-therock` | `base-therock.sif` | `rocm/dev-ubuntu-24.04:7.14.0-full` | ROCm **7.14.0** only |
| `make base-vllm` | `base-vllm.sif` | `rocm/vllm:rocm7.14.0_cdna_ubuntu24.04_py3.14_pytorch_2.11.0_vllm_0.23.0` | + PyTorch 2.11.0 + **vLLM 0.23.0** |
| `make base-sglang` | `base-sglang.sif` | `rocm/sgl-dev:v0.5.13.post1-ubuntu24.04-py3.14-rocm7.14` | + **SGLang v0.5.13.post1** |

Override any of them without editing the def, and check what you are about to build with
`make help`:

```bash
make base-vllm                                          # -> base-vllm.sif
make base-vllm VLLM_IMAGE=rocm/vllm:<other-tag>         # different vLLM build
make base-sglang SGLANG_IMAGE=rocm/sgl-dev:<other-tag>
make base-therock THEROCK_IMAGE=rocm/dev-ubuntu-24.04:latest
```

> The vLLM and SGLang bases are ~24–30 GB compressed. Budget **60 GB+** of scratch and point
> `APPTAINER_TMPDIR` at a big filesystem — `/tmp` will almost certainly not do.

Note the `-full` tag suffix on ROCm 7.14.0: the 7.2.x line used `-complete`.

### How one def can span both ROCm layouts

The only thing that really differs between these base images is **where ROCm lives**, and the
newest images do *not* have `/opt/rocm`:

| Base image | Ubuntu | ROCm location |
| --- | --- | --- |
| `rocm/dev-ubuntu-24.04:7.14.0-full` | 24.04 | apt packages in `/opt/rocm` |
| `rocm/vllm:...py3.14_pytorch_2.11.0_vllm_0.23.0` | 24.04 | TheRock wheel: `.../site-packages/_rocm_sdk_devel` |
| `rocm/sgl-dev:v0.5.13.post1-ubuntu24.04-py3.14-rocm7.14` | 24.04 | TheRock wheel, inside the `/opt/venv` virtualenv |
| `rocm/vllm:rocm7.0.0_vllm_0.11.2_20251210` | 22.04 | `/opt/rocm` |
| `rocm/sgl-dev:v0.5.17-rocm720-mi30x-20260810` | 22.04 | `/opt/rocm` |

So `%post` resolves the root **once at build time** — preferring the base image's own
`ROCM_PATH` (Apptainer applies the imported docker env during `%post`, so it is visible there),
then `/opt/rocm`, then `rocm-sdk path --root` — and writes `/etc/rocm-bnxt.env`, which
`%environment` sources. Two things this avoids:

- **Never clobber `LD_LIBRARY_PATH`.** Apptainer sources the imported docker env from
  `/.singularity.d/env/10-docker2singularity.sh` *before* your `%environment`
  (`90-environment.sh`), so a plain `export LD_LIBRARY_PATH=/opt/rocm/lib` wipes the paths vLLM
  and SGLang need and the image stops working. The generated file appends
  (`${LD_LIBRARY_PATH:+:...}`) instead.
- **Never shell out at container start.** Resolving via `rocm-sdk path --root` on every launch
  would add a Python startup to every `apptainer exec`.

Installing the provider into the system ibverbs directory is what takes effect because TheRock
bundles no `libibverbs` of its own — its private `libnl` / `numactl` / `libdrm` / `elfutils` copies
under `lib/rocm_sysdeps/` have **rewritten SONAMEs** and so do not shadow the system rdma-core
stack.

One more thing:

- **The examples only stack on an `/opt/rocm` base.** They build UCX/OpenMPI/RCCL against
  `/opt/rocm` explicitly, so use `base.sif` or `base-therock.sif` for those:

```bash
make rccl-tests EXAMPLE_BASE=base-therock.sif
```

The examples take the base as a build arg (`{{ BASE_IMAGE }}`, default `base.sif`), so
`EXAMPLE_BASE=` picks which one they bootstrap from — and `make` will build that base first if it
is missing.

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
make base-therock              # ROCm 7.14.0        -> base-therock.sif
make base-vllm                 # ROCm 7.14 + vLLM   -> base-vllm.sif
make base-sglang               # ROCm 7.14 + SGLang -> base-sglang.sif

# 2) Example images (each depends on the base .sif and rebuilds it if needed):
make transferbench             # -> examples/transferbench/transferbench.sif
make rochpl                    # -> examples/rochpl/rochpl.sif
make rccl-tests EXAMPLE_BASE=base-therock.sif   # ... on the ROCm 7.14.0 base

make examples                  # every example
make all                       # base + examples
make clean                     # remove built *.sif
```

ROCm "complete"/"full" images need a large scratch area (~15–25 GB+) during the base build, and
the vLLM/SGLang bases need considerably more (~60 GB+). If `/tmp` is small, point the scratch dir
at a big filesystem:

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

The version is parametrized in `base.def` via the `{{ BNXT_VERSION }}` Apptainer build arg, which
the Makefile passes for you (default **`234.0.154.0`**). To build a different version, place the
matching `libbnxt_re-<x.y.z.w>.tar.gz` next to `base.def` and run:

```bash
make base BNXT_VERSION=<x.y.z.w>
```

Pick the version to match the **host driver** (see
[Important](#important-the-container-and-host-libbnxt_re-should-match)). What you additionally need
from the tarball is a compat layer for the container's `rdma-core` generation: the source carries
`src/rc-compat/v<N>/` headers and `configure` selects the one matching the installed libibverbs.
`234.0.154.0` ships v14 through **v54**, which covers Ubuntu 22.04 (rdma-core 39 → `v39`) and
Ubuntu 24.04 (rdma-core 50 → `v49`). A container with an `rdma-core` newer than the highest
bundled generation is the case to watch for.

### The `-rdmav<N>` suffix

The installed filename is `libbnxt_re-rdmav34.so`, and that suffix is **not a knob** — it is
libibverbs' provider ABI version, which `configure` reads out of
`src/rc-compat/v<N>/driver.h` as `IBV_DEVICE_LIBRARY_EXTENSION` and passes to libtool as
`-release`. Every generation from v34 onward (v34…v54, so every rdma-core in practical use today)
defines it as `rdmav34`, which is why Ubuntu's own providers in
`/usr/lib/x86_64-linux-gnu/libibverbs/` are all `lib*-rdmav34.so` on both 22.04 and 24.04. It
cannot disagree with the libibverbs that will `dlopen()` it, because it is derived from it.

> Earlier revisions of this README said the 236.x line resolves to `rdmav57` for rdma-core 50+.
> That was wrong: `rdmav57` does not appear anywhere in the provider source, and 57 is an
> `rdma-core` *release* number, not a provider ABI version.

## License

The scripts and container definitions in this repository are released under the
[MIT License](LICENSE). This does **not** cover the Broadcom `libbnxt_re` provider, ROCm,
rocHPL, TransferBench, or other third-party components built into the images — those remain
under their respective licenses.
