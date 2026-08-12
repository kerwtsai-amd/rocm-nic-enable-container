# ROCm NIC Enabled Container

Apptainer base images that add a vendor userspace RoCE provider on top of a ROCm image, so
RCCL/UCX/ibverbs workloads inside the container get **GPU Direct RDMA over a 400G RoCEv2 fabric**.
Two vendors are supported, together or separately:

| `PROVIDERS=` | NIC | Kernel driver | Source |
| --- | --- | --- | --- |
| `ionic` (default) | [AMD Pensando Pollara 400 AI NIC](https://www.amd.com/en/products/network-interface-cards/pensando.html) | `ionic` + `ionic_rdma` | fetched from [repo.radeon.com](https://repo.radeon.com/amdainic/pensando/) (prebuilt `.deb`) |
| `bnxt` | Broadcom NetXtreme / Thor2 ([P1400G](https://www.broadcom.com/products/ethernet-connectivity/network-adapters/p1400g) / P2200G) | `bnxt_re` | proprietary, stage by hand |

The base images carry no workload; benchmarks live under `examples/`, each bootstrapping from a base
`.sif`. Built and tested on AMD Instinct **MI300X / MI355X**.

## Why this container

libibverbs `dlopen()`s a per-vendor userspace provider to talk to the kernel RDMA driver. A stock
ROCm image on Ubuntu 24.04 ships rdma-core 50's `ibverbs-providers`, which carries no `ionic`
provider at all — that only landed upstream in rdma-core 59 — and an inbox `bnxt_re` one that is
the upstream build, not the vendor build a host running Broadcom's out-of-tree driver expects. So
inside an unmodified container `ibv_devinfo` / `rdma link` expose no usable device, and RCCL/UCX
either fall back to slow TCP sockets or fail outright. This definition puts the vendor provider(s)
into the container's provider directory (`/usr/lib/x86_64-linux-gnu/libibverbs/`) once — AMD's
prebuilt `libionic1` package, Broadcom's `libbnxt_re` compiled from source, either one displacing an
inbox copy to `*.inbox` — so each example only has to add its workload.

Both providers can live in the same image — libibverbs loads one per device, and the two have no
files in common — so a single base `.sif` can run on either fabric. That is why the NIC is *not* a
dimension of the image name: only the ROCm base image is.

> **The container's provider must match the host's kernel driver.** The two are a matched pair
> sharing a private ABI (doorbell layout, WQE/CQE formats, uverbs commands), released together under
> one version number. When the uverbs ABI itself disagrees, libibverbs rejects every device up front
> —
>
> ```
> libibverbs: Warning: Driver ionic does not support the kernel ABI of 4 (supports 1 to 1) for device /sys/class/infiniband/ionic_0
> ```
>
> — and the NIC is simply absent from `ibv_devinfo`, so the workload fails later and somewhere else.
> A subtler mismatch gives garbled RDMA, degraded bandwidth or crashes. See
> [Matching the host driver version](#matching-the-host-driver-version).

## Prerequisites

- `apptainer` on `$PATH`, GNU `make`, and `curl` + `python3` (for fetching libionic).
- A Slurm cluster with AMD Instinct GPUs and Pensando `ionic` or Broadcom `bnxt_re` RoCE NICs.
- For `bnxt` only: the Broadcom `libbnxt_re` source tarball, placed in **`providers/`** as
  `libbnxt_re-<version>.tar.gz`. It is proprietary and therefore not committed here (nor are built
  `*.sif` images); it ships inside the NetXtreme-E Linux driver package on the adapter's
  [downloads page](https://www.broadcom.com/products/ethernet-connectivity/network-adapters/p1400g),
  or use the copy pre-staged on your cluster. libionic needs no such step — `make` pulls it from
  AMD's public repository into the same directory.

## Build

Run `make` from the repo root — the defs resolve `From:` relative to the working directory.

```bash
make base                                  # -> base.sif, ionic only
make base BNXT=1                           # -> base.sif, ionic + bnxt
make base PROVIDERS=bnxt                   # -> base.sif, bnxt only
make base PROVIDERS=none                   # -> base.sif, whatever the base image already ships
make rccl-tests                            # -> examples/rccl-tests/rccl-tests.sif
make examples                              # every example
make infera                                # -> examples/infera/{infera,etcd}.sif
make help                                  # targets, providers, and which image each will pull
make clean                                 # remove built *.sif
```

Provider versions are pinned with `AINIC_BUNDLE=` (ionic, default `1.117.5-a-147`) and
`BNXT_VERSION=` (bnxt, default `234.0.154.0`). **Both have to track the host**, see
[Matching the host driver version](#matching-the-host-driver-version); the defaults are what
this site's nodes run. `scripts/fetch-libionic.sh --list` shows the AI NIC bundles that exist
upstream, and `AINIC_CODENAME=jammy` takes the 22.04 build of the provider for a 22.04 base image.

### Base images

`base.def` is a template — one swappable `BASE_IMAGE` and one `PROVIDERS` list produce all of them:

| Target | Built | Base image |
| --- | --- | --- |
| `make base` | `base.sif` | `rocm/dev-ubuntu-24.04:7.14.0-full` (ROCm 7.14) |
| `make base-rocm72` | `base-rocm72.sif` | `rocm/dev-ubuntu-24.04:7.2-complete` (ROCm 7.2) |
| `make base-vllm` | `base-vllm.sif` | `rocm/vllm:rocm7.14.0_cdna_ubuntu24.04_py3.14_pytorch_2.11.0_vllm_0.23.0` |
| `make base-sglang` | `base-sglang.sif` | `rocm/sgl-dev:v0.5.13.post1-ubuntu24.04-py3.14-rocm7.14` |

Swap a tag without editing the def via `BASE_IMAGE` / `ROCM72_IMAGE` / `VLLM_IMAGE` /
`SGLANG_IMAGE`, e.g. `make base-vllm VLLM_IMAGE=rocm/vllm:<other-tag>`. Note ROCm 7.14 tags the
image `-full` where the 7.2.x line used `-complete`.

Base builds need a large scratch area — roughly 25 GB for the ROCm-only images, **60 GB+** for the
vLLM/SGLang ones, which are ~24–30 GB compressed:

```bash
make base-vllm APPTAINER_TMPDIR=/path/to/big/fs/apptainer-build
```

### Examples

Each example bootstraps from a base `.sif` chosen with `EXAMPLE_BASE=` (default `base.sif`; `make`
builds that base first if it is missing) and has its own README:

| Example | Runs |
| --- | --- |
| [`examples/rccl-tests/`](examples/rccl-tests/) | RCCL collectives (`all_reduce`, `all_gather`, `alltoall`, …) on 1–6 nodes; UCX 1.18.0 + OpenMPI 5.0.7 + self-built RCCL. |
| [`examples/rochpl/`](examples/rochpl/) | [rocHPL](https://github.com/ROCm/rocHPL) HPL Linpack, single- and multi-node over PMIx. |
| [`examples/transferbench/`](examples/transferbench/) | [TransferBench](https://github.com/ROCm/TransferBench) `a2a_n`, single-node all-to-all over nearest-NIC RDMA. |
| [`examples/infera/`](examples/infera/) | [ROCm Infera](https://rocm.docs.amd.com/projects/infera/en/latest/) LLM serving on Slurm without Kubernetes: an OpenAI-compatible router over vLLM workers, single-node or with prefill/decode **disaggregated across two nodes** (KV cache moved P→D over RoCE with Mooncake). |

They build UCX/OpenMPI/RCCL against `/opt/rocm` explicitly, so stack them on `base.sif` or
`base-rocm72.sif` — not on the vLLM/SGLang bases:

```bash
make rccl-tests EXAMPLE_BASE=base-rocm72.sif
```

`examples/infera/` is the exception: its workload *is* the engine image, so it has no `.def` of
its own. `make infera` builds `examples/infera/infera.sif` from `base.def` over
`INFERA_IMAGE` (`rocm/infera:vllm-v0.1.1` — ROCm 7.2.3 + vLLM + Mooncake) and pulls a small
`examples/infera/etcd.sif` beside it. It is opt-in rather than part of `make examples`, since it
fetches its own ~12 GB engine image instead of stacking on `EXAMPLE_BASE`.

## Matching the host driver version

Two things keep the image and the host in step, and both read the host's `/sys` — no RDMA library
has to work for either, which is the point, since the failure being caught is the one where
libibverbs is already refusing the devices.

**At build time**, `AINIC_BUNDLE` / `BNXT_VERSION` default to what the *building* machine runs, so
building on a compute node needs no flags at all. A login node usually has neither NIC (or only
one), in which case the defaults above apply — `make help` says which of the two it used. To build
for a host you are not on, ask that host and pass the flags:

```bash
srun -N1 scripts/host-nic-versions.sh
# DEVICE       ABI        FW_VER                 LINK
# ionic_0      4          1.117.5-a-147          ACTIVE
# ...
# Build a matching image with:
#     make base AINIC_BUNDLE=1.117.5-a-147 BNXT_VERSION=234.0.154.0
```

**At run time**, every base image carries `rocm-nic-check`, which the example launchers run before
the workload. It compares the recorded provider versions against the host's drivers *and* checks
that libibverbs can open every device the host exposes:

```bash
srun -N1 apptainer exec base.sif rocm-nic-check
# rocm-nic-check: ionic bundle 1.117.5-a-147 (libionic-54.0-197-1) matches the host
# rocm-nic-check: all 8 RDMA device(s) on this host are visible to libibverbs
```

It exits non-zero on a mismatch and names the flag to rebuild with. The two checks catch different
things: a differing uverbs ABI hides the devices (loud, but only in stderr and only much later),
while a same-ABI version drift is completely silent and shows up as degraded bandwidth or garbled
RDMA. Doing it by hand on a compute node:

```bash
rdma link                                # which devices exist: ionic_* and/or bnxt_re*, ACTIVE?
ibv_devinfo -d ionic_0 | grep fw_ver     # -> the AI NIC bundle the host is on, e.g. 1.117.5-a-147

modinfo ionic_rdma | grep -i '^version'  # -> make base AINIC_BUNDLE=<bundle carrying this driver>
modinfo bnxt_re    | grep -i '^version'  # -> make base BNXT_VERSION=<x.y.z.w>

dpkg -l 'libionic*' 'ionic*'             # the exact provider/driver pair the host has installed
```

`scripts/fetch-libionic.sh --list` shows the published AI NIC bundles; each one holds a `libionic`
and an `ionic`/`ionic_rdma` release of the same vintage. Newer is **not** better here: the newest
bundles (1.130.x) publish libionic as source only, and that source targets the upstreamed in-tree
`ionic` driver at kernel ABI 1 — building it against a host running the out-of-tree DKMS driver
(ABI 4) produces a provider libibverbs refuses to load. The bundles that match today's DKMS driver
publish the provider prebuilt instead, which is what `make` takes: the very `libionic1` binary the
host itself runs. `--source` opts into the build-from-source path for a host that wants it.

What the built image ended up with is recorded in `/etc/rocm-nic.env`, which is what
`rocm-nic-check` compares against — the AI NIC bundle is kept alongside the package version because
the host reports the bundle, not the package:

```bash
apptainer exec base.sif bash -lc 'echo $ROCM_NIC_PROVIDERS / $ROCM_NIC_IONIC_BUNDLE'
# libionic-54.0-197-1 libbnxt_re-234.0.154.0 / 1.117.5-a-147
```

## Notes

- **`-rdmav34` is derived, not chosen.** The suffix is libibverbs' provider ABI version, which
  `configure` reads from the vendor tarball's compatibility layer (`src/rc-compat/v<N>/driver.h` for
  bnxt, `compat/v<N>/` for ionic) as `IBV_DEVICE_LIBRARY_EXTENSION`. Every generation from v34 to
  v54 defines it as `rdmav34`, which is why Ubuntu's own providers are `lib*-rdmav34.so` on both
  22.04 and 24.04. What each tarball *does* need is a compat generation for the container's
  `rdma-core`: bnxt `234.0.154.0` ships v14–v54 and libionic ships v17–v62, both covering Ubuntu
  22.04 (rdma-core 39) and 24.04 (rdma-core 50).
- **A source build picks that generation by grepping the installed headers**, and both vendors
  consult `infiniband/{mad,umad}.h` to separate the newest generations from the rest. Those headers
  come from `libibmad-dev` / `libibumad-dev`, which are *not* pulled in by `libibverbs-dev` — and
  when they are missing the grep just returns nothing, so the build silently selects a different
  generation with no warning (libionic on rdma-core 50: `v54` instead of the correct `v45`). Both
  packages are therefore in `base.def`'s apt list, and the ionic source build hard-fails if `mad.h`
  is still absent. Taking ionic prebuilt sidesteps the question entirely.
- **A base image may already ship a provider.** `rocm/infera:vllm-v0.1.1` carries AMD's libionic
  `54.0-187`, for instance. `base.def` moves any such file to `*.inbox` rather than deleting it, so
  `ls /usr/lib/x86_64-linux-gnu/libibverbs/` shows what was displaced. Use `PROVIDERS=none` to keep
  the image's own set untouched.
- **ROCm is not always in `/opt/rocm`.** The vLLM/SGLang images ship it as TheRock python wheels
  under site-packages instead. `base.def` resolves the root once in `%post` — the image's own
  `ROCM_PATH`, then `/opt/rocm`, then `rocm-sdk path --root` — into `/etc/rocm-nic.env`, and
  *appends* to `LD_LIBRARY_PATH`; assigning it would wipe the paths those installs need, since
  `%environment` is sourced after the imported docker env.
- **NIC selection is rail-optimized:** each GPU uses its closest NIC. Check the device names with
  `rdma link` and adjust the mapping if they differ (`run/gpu_affinity_wrapper.sh` for rocHPL,
  `CLOSEST_NIC=` for TransferBench, `run/mooncake_topo.py` for Infera). On the Broadcom fabric
  `bnxt_re4/7` are storage NICs and belong in none of those mappings — a framework that
  auto-discovers NICs will happily pick one, so pin the choice rather than leaving it to the
  default.
- **rocHPL multi-node needs PMIx** (`SRUN_MPI=pmix`); `--mpi=pmi2` alone yields singleton ranks.
  Force `OMPI_MCA_pml=ucx`, keep `OMPI_MCA_btl=self,vader`, and let UCX pick `bnxt_re` rather than
  forcing ethernet with `UCX_NET_DEVICES=ens...`.
- `apptainer exec --rocm` injects the host GPU stack; the launchers bind `/usr/share/libdrm` to
  silence `amdgpu.ids` warnings when the host provides it.

## License

The scripts and container definitions here are released under the [MIT License](LICENSE). That does
not cover the Broadcom `libbnxt_re` or AMD Pensando `libionic` providers, ROCm, rocHPL,
TransferBench or other third-party components built into the images, which remain under their own
licenses.
