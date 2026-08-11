# ROCm bnxt Container

Apptainer base images that add the Broadcom **libbnxt_re** userspace RoCE provider on top of a ROCm
image, so RCCL/UCX/ibverbs workloads inside the container get **GPU Direct RDMA over a 400G RoCEv2
fabric** (Broadcom NetXtreme / Thor2 `bnxt_re` NICs — [P1400G](https://www.broadcom.com/products/ethernet-connectivity/network-adapters/p1400g)
/ P2200G).

The base images carry no workload; benchmarks live under `examples/`, each bootstrapping from a base
`.sif`. Built and tested on AMD Instinct **MI300X / MI355X**.

## Why this container

libibverbs `dlopen()`s a per-vendor userspace provider to talk to the kernel `bnxt_re` driver, and
stock ROCm images ship an `ibverbs-providers` set with no Broadcom provider in it. So inside an
unmodified container `ibv_devinfo` / `rdma link` expose no `bnxt_re` device, and RCCL/UCX either
fall back to slow TCP sockets or fail outright. These definitions compile `libbnxt_re` from
Broadcom's source into the container's provider directory
(`/usr/lib/x86_64-linux-gnu/libibverbs/`) once, so each example only has to add its workload.

> **The container's provider should match the host's kernel driver.** The two are a matched pair
> sharing a private ABI (doorbell layout, WQE/CQE formats, uverbs commands) and Broadcom releases
> them together under one version number. A large mismatch gives device-open failures, garbled RDMA,
> degraded bandwidth or crashes — see [Finding the host `libbnxt_re` version](#finding-the-host-libbnxt_re-version).

## Prerequisites

- `apptainer` on `$PATH` and GNU `make`.
- A Slurm cluster with AMD Instinct GPUs and Broadcom `bnxt_re` RoCE NICs.
- The Broadcom `libbnxt_re` source tarball, placed **next to `base.def`** as
  `libbnxt_re-<version>.tar.gz`. It is proprietary and therefore not committed here (nor are built
  `*.sif` images); it ships inside the NetXtreme-E Linux driver package on the adapter's
  [downloads page](https://www.broadcom.com/products/ethernet-connectivity/network-adapters/p1400g),
  or use the copy pre-staged on your cluster.

## Build

Run `make` from the repo root — the defs resolve `From:` relative to the working directory.

```bash
make base                                  # -> base.sif
make base BNXT_VERSION=236.1.155.0         # default is 234.0.154.0
make rccl-tests                            # -> examples/rccl-tests/rccl-tests.sif
make examples                              # every example
make infera                                # -> examples/infera/{infera,etcd}.sif
make help                                  # targets, and which image each will pull
make clean                                 # remove built *.sif
```

### Base images

`base-therock.def` is a template — one swappable `BASE_IMAGE` produces all three ROCm 7.14 images:

| Target | Built | Base image |
| --- | --- | --- |
| `make base` | `base.sif` | `rocm/dev-ubuntu-24.04:7.2-complete` (ROCm 7.2, from `base.def`) |
| `make base-therock` | `base-therock.sif` | `rocm/dev-ubuntu-24.04:7.14.0-full` |
| `make base-vllm` | `base-vllm.sif` | `rocm/vllm:rocm7.14.0_cdna_ubuntu24.04_py3.14_pytorch_2.11.0_vllm_0.23.0` |
| `make base-sglang` | `base-sglang.sif` | `rocm/sgl-dev:v0.5.13.post1-ubuntu24.04-py3.14-rocm7.14` |

Swap a tag without editing the def via `THEROCK_IMAGE` / `VLLM_IMAGE` / `SGLANG_IMAGE`, e.g.
`make base-vllm VLLM_IMAGE=rocm/vllm:<other-tag>`. Note ROCm 7.14 tags the image `-full` where
the 7.2.x line used `-complete`.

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
`base-therock.sif` — not on the vLLM/SGLang bases:

```bash
make rccl-tests EXAMPLE_BASE=base-therock.sif
```

`examples/infera/` is the exception: its workload *is* the engine image, so it has no `.def` of
its own. `make infera` builds `examples/infera/infera.sif` from `base-therock.def` over
`INFERA_IMAGE` (`rocm/infera:vllm-v0.1.1` — ROCm 7.2.3 + vLLM + Mooncake) and pulls a small
`examples/infera/etcd.sif` beside it. It is opt-in rather than part of `make examples`, since it
fetches its own ~12 GB engine image instead of stacking on `EXAMPLE_BASE`.

## Finding the host `libbnxt_re` version

Run on a **compute node**, then build with `make base BNXT_VERSION=<x.y.z.w>`:

```bash
strings /usr/lib/x86_64-linux-gnu/libibverbs/libbnxt_re-rdmav*.so 2>/dev/null \
  | grep -iE 'libbnxt_re[-_ ]?[0-9]+|version[ :][0-9]+' | head
modinfo bnxt_re | grep -i '^version'     # kernel side, as a cross-check
rdma link                                # expect bnxt_re* links ACTIVE
```

## Notes

- **`-rdmav34` is derived, not chosen.** The suffix is libibverbs' provider ABI version, which
  `configure` reads from the tarball's `src/rc-compat/v<N>/driver.h` as
  `IBV_DEVICE_LIBRARY_EXTENSION`. Every generation from v34 to v54 defines it as `rdmav34`, which is
  why Ubuntu's own providers are `lib*-rdmav34.so` on both 22.04 and 24.04. What the tarball *does*
  need is an rc-compat generation for the container's `rdma-core`: `234.0.154.0` ships v14–v54,
  covering Ubuntu 22.04 (rdma-core 39 → `v39`) and 24.04 (rdma-core 50 → `v49`).
- **ROCm is not always in `/opt/rocm`.** The vLLM/SGLang images ship it as TheRock python wheels
  under site-packages instead. `base-therock.def` resolves the root once in `%post` — the image's own
  `ROCM_PATH`, then `/opt/rocm`, then `rocm-sdk path --root` — into `/etc/rocm-bnxt.env`, and
  *appends* to `LD_LIBRARY_PATH`; assigning it would wipe the paths those installs need, since
  `%environment` is sourced after the imported docker env.
- **NIC selection is rail-optimized:** each GPU uses its closest `bnxt_re` NIC. Check the device
  names with `rdma link` and adjust the mapping if they differ (`run/gpu_affinity_wrapper.sh` for
  rocHPL, `CLOSEST_NIC=` for TransferBench, `run/mooncake_topo.py` for Infera). `bnxt_re4/7` are
  storage NICs and belong in none of those mappings — a framework that auto-discovers NICs will
  happily pick one, so pin the choice rather than leaving it to the default.
- **rocHPL multi-node needs PMIx** (`SRUN_MPI=pmix`); `--mpi=pmi2` alone yields singleton ranks.
  Force `OMPI_MCA_pml=ucx`, keep `OMPI_MCA_btl=self,vader`, and let UCX pick `bnxt_re` rather than
  forcing ethernet with `UCX_NET_DEVICES=ens...`.
- `apptainer exec --rocm` injects the host GPU stack; the launchers bind `/usr/share/libdrm` to
  silence `amdgpu.ids` warnings when the host provides it.

## License

The scripts and container definitions here are released under the [MIT License](LICENSE). That does
not cover the Broadcom `libbnxt_re` provider, ROCm, rocHPL, TransferBench or other third-party
components built into the images, which remain under their own licenses.
