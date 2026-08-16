---
name: rocm-nic-container
description: Build the Apptainer base images of the ROCm NIC Enabled Container repo, which add a vendor userspace RoCE provider (AMD Pensando libionic, Broadcom libbnxt_re) on top of a ROCm image so RCCL/UCX/ibverbs get GPU Direct RDMA over a 400G RoCEv2 fabric, and keep that provider matched to the host's kernel driver. Use when building base.sif / base-rocm72.sif / base-vllm.sif / base-sglang.sif, choosing PROVIDERS / BNXT=1, staging libbnxt_re or fetching libionic, pinning AINIC_BUNDLE / BNXT_VERSION, running rocm-nic-check or scripts/host-nic-versions.sh, binding the host's own provider into the container instead of rebuilding (scripts/nic-host-binds.sh, ROCM_NIC_BIND), sizing APPTAINER_TMPDIR, or debugging why ibv_devinfo / rdma link shows no device inside a container ("Driver ionic does not support the kernel ABI of 4").
---

# ROCm NIC Container: base images and provider matching

Repo layout (paths relative to the repo root; every `make` target must be run from there,
because the defs resolve `From:` against the working directory):

| Path | Purpose |
| --- | --- |
| `Makefile` | Every build target; `make help` prints the resolved providers, versions and images. |
| `base.def` | One template for all base images: swappable `BASE_IMAGE` + a `PROVIDERS` list. |
| `scripts/fetch-libionic.sh` | Pulls the prebuilt libionic `.deb` for an AI NIC bundle from repo.radeon.com. |
| `scripts/host-nic-versions.sh` | Reads the host's RDMA driver versions out of sysfs; prints the make flags. |
| `scripts/nic-host-binds.sh` | Prints the bind flags that shadow the image's provider with the host's. |
| `scripts/rocm-nic-check` | Baked into every image; compares image provider vs. host driver at run time. |
| `providers/` | Where provider sources/`.deb`s are staged. Contents are gitignored. |
| `examples/*/` | Workloads layered on a base `.sif` — see **rocm-nic-benchmarks** and **rocm-nic-infera**. |

## Build

```bash
make base                        # base.sif, PROVIDERS=none (default): the host supplies the provider
make base PROVIDERS=ionic        # ionic compiled in as a fallback as well
make base PROVIDERS=bnxt         # bnxt compiled in as well
make base PROVIDERS="ionic bnxt" # both (PROVIDERS=ionic BNXT=1 is the same thing)
make help                        # targets, providers, versions, and the image each target pulls
make clean                       # remove built *.sif
```

| Target | Built | Base image (override with) |
| --- | --- | --- |
| `base` | `base.sif` | `rocm/dev-ubuntu-24.04:7.14.0-full` (`BASE_IMAGE=`) |
| `base-rocm72` | `base-rocm72.sif` | `rocm/dev-ubuntu-24.04:7.2-complete` (`ROCM72_IMAGE=`) |
| `base-vllm` | `base-vllm.sif` | `rocm/vllm:rocm7.14.0_...` (`VLLM_IMAGE=`) |
| `base-sglang` | `base-sglang.sif` | `rocm/sgl-dev:...-rocm7.14` (`SGLANG_IMAGE=`) |

Scratch space is the usual build failure: ~25 GB for the ROCm-only images, **60 GB+** for
vLLM/SGLang. `APPTAINER_TMPDIR` defaults to `/tmp/apptainer-build-$USER`; point it at a big
filesystem when `/tmp` is small.

```bash
make base-vllm APPTAINER_TMPDIR=$WORK/apptainer-build
```

The examples build UCX/OpenMPI/RCCL against `/opt/rocm` explicitly, so they only stack on
`base.sif` / `base-rocm72.sif` — never on the vLLM/SGLang bases.

## Providers

`PROVIDERS` names vendors, not images: both can live in one `.sif` (libibverbs `dlopen()`s one
provider per device, and the two share no files), so a single base image runs on either fabric.
That is why the NIC is not part of the image name — only the ROCm base is.

The default is `none`, because a compiled-in provider is pinned to one host driver version while
the host can hand over its own at run time (see below). Name a vendor to add a fallback for nodes
that have the NIC but not the vendor's userspace package — `libionic1` in particular ships
separately from the `ionic_rdma` driver. Building one in never conflicts with the bind: the bind
lands on the same filename and shadows it.

| `PROVIDERS=` | NIC | Host kernel driver | How the source is obtained |
| --- | --- | --- | --- |
| `none` (default) | either | either | not built in at all; bound from the host by the launchers |
| `ionic` | AMD Pensando Pollara 400 AI NIC | `ionic` + `ionic_rdma` | `make` fetches a prebuilt `.deb` into `providers/<bundle>/` |
| `bnxt` | Broadcom NetXtreme / Thor2 | `bnxt_re` | proprietary: drop `providers/libbnxt_re-<version>.tar.gz` in by hand |

Prefer ionic's prebuilt `.deb` over `--source`: the newest bundles (1.130.x) publish source that
targets the upstreamed in-tree `ionic` driver at kernel ABI 1, which libibverbs refuses on a host
running the out-of-tree DKMS driver (ABI 4). `scripts/fetch-libionic.sh --list` shows the
published bundles; `AINIC_CODENAME=jammy` takes the 22.04 build.

## Matching the host driver version

Only applies to a provider compiled *into* the image, i.e. not to the default `PROVIDERS=none` —
there the provider comes from the host it has to agree with, so the question does not arise.

The container's provider and the host's kernel driver are a matched pair sharing a private ABI
released under one version number. Two guards enforce it, both reading `/sys` so neither needs a
working RDMA library — which is the point, since the failure being caught is the one where
libibverbs already refuses the devices.

**Build time.** `AINIC_BUNDLE` / `BNXT_VERSION` default to what the *building* machine runs, so
building on a compute node needs no flags. A login node usually has neither NIC and falls back to
published versions that are only a starting point (`1.117.5-a-147`, `234.0.154.0`); `make help`
says which it used. To build for another host, ask that host:

```bash
srun -N1 scripts/host-nic-versions.sh     # report + "make base AINIC_BUNDLE=... BNXT_VERSION=..."
```

**Run time.** `rocm-nic-check` is in every image and every example launcher runs it before the
workload. It compares the recorded versions against the host's drivers *and* checks that
libibverbs can open every device the host exposes, exiting non-zero with the flag to rebuild with:

```bash
srun -N1 apptainer exec base.sif rocm-nic-check
apptainer exec base.sif bash -lc 'echo $ROCM_NIC_PROVIDERS / $ROCM_NIC_IONIC_BUNDLE'
```

## Binding the host's provider

Where the provider comes from by default: bind the host's own onto the same filename in the
container, shadowing anything the image carries. Every example launcher does this automatically via
`scripts/nic-host-binds.sh`, which emits binds only for a vendor whose kernel driver is loaded
*and* whose userspace is installed on the host — so one image picks up ionic on a Pensando node,
bnxt on a Broadcom node, and falls back to a compiled-in provider (if any) where the host has
neither. Per vendor it binds the provider into
`/usr/lib/x86_64-linux-gnu/libibverbs/`, the `/etc/libibverbs.d/<vendor>.driver` that makes
libibverbs load it at all, and the direct-verbs library (`libionic.so.1`, `libbnxt_re.so`).

```bash
srun -N1 scripts/nic-host-binds.sh --report          # what this host offers, and where
export APPTAINER_BIND="$(scripts/nic-host-binds.sh --env)"   # by hand, applies to every exec
ROCM_NIC_BIND=off ./run_apptainer.sh                 # force the image's own provider
```

`rocm-nic-check` detects the bind in `/proc/self/mountinfo` and skips the version comparison for
that vendor, since a provider taken from the host cannot disagree with that host's driver. Images
built before this existed carry the older check and still print a stale `MISMATCH` line; only the
device-visibility line at the end is trustworthy there.

The one thing it cannot do is cover a node that has the NIC but not the vendor's userspace package
— `libionic1` ships separately from the `ionic_rdma` DKMS driver. That is what `PROVIDERS=ionic` /
`PROVIDERS=bnxt` are still for; on such a node a `none` image reaches `rocm-nic-check`'s
"libibverbs cannot open" warning, and then runs on TCP.

What the build produced is recorded in `/etc/rocm-nic.env` (also `ROCM_ROOT`, `PATH`,
`LD_LIBRARY_PATH`, a repaired `HIP_PATH`), sourced by `%environment` after the imported docker env
so it appends rather than clobbers.

By hand on a compute node:

```bash
rdma link                                # ionic_* and/or bnxt_re*, ACTIVE?
ibv_devinfo -d ionic_0 | grep fw_ver     # -> the AI NIC bundle the host is on
modinfo ionic_rdma | grep -i '^version'  # -> AINIC_BUNDLE carrying this driver
modinfo bnxt_re    | grep -i '^version'  # -> BNXT_VERSION=<x.y.z.w>
```

## Troubleshooting

| Symptom | Cause |
| --- | --- |
| `libibverbs: Warning: Driver ionic does not support the kernel ABI of 4 (supports 1 to 1)`, NIC absent from `ibv_devinfo` | Provider/driver ABI mismatch. Rebuild with the version `host-nic-versions.sh` reports, or bind the host's in (`nic-host-binds.sh --report`). |
| Same ABI, but degraded bandwidth or garbled RDMA | Silent version drift. Same fix; only `rocm-nic-check` catches it. |
| `rocm-nic-check` reports a MISMATCH but every device is visible | Either a host bind already fixed it and the image predates the bind-aware check, or the provider really is wrong. `nic-host-binds.sh --report` says which. |
| RCCL/UCX quietly on TCP sockets, or TransferBench dies in `ibv_reg_mr` | No usable provider in play. `nic-host-binds.sh --report` on the node, then `$ROCM_NIC_PROVIDERS` and the job's stderr. |
| `no space left on device` mid-build | `APPTAINER_TMPDIR` too small. |
| `make base PROVIDERS=bnxt` errors that the tarball is missing | Stage `providers/libbnxt_re-<BNXT_VERSION>.tar.gz`, or pick another `BNXT_VERSION=`. |
| `apt could not satisfy the full package set` warning during `%post` | Expected on images with a hand-built rdma-core (e.g. `rocm/infera`); the hard requirements are asserted right after. |

## Why the layer exists

A stock ROCm image on Ubuntu 24.04 ships rdma-core 50's `ibverbs-providers`: no `ionic` provider
at all (that landed in rdma-core 59), and an inbox `bnxt_re` that is the upstream build rather
than the vendor build an out-of-tree host driver expects. A working vendor provider has to end up
in `/usr/lib/x86_64-linux-gnu/libibverbs/` — bound there from the host at run time, or put there by
`base.def` (which keeps any displaced inbox copy as `*.inbox`) — so each example only has to add
its workload.

## Extending

- **Another ROCm base image**: add a `<NAME>_IMAGE` variable, a `.sif` variable and a target that
  calls `build_base` in the `Makefile`. `base.def` needs no change — it resolves ROCm itself
  (apt `/opt/rocm` vs. TheRock wheels) and repairs a non-resolving `HIP_PATH`.
- **Another vendor provider**: add a case to the `PROVIDERS` loop in `base.def` with the library
  name; both vendors share the same autotools shape (`autogen.sh`, header-sniffing `configure`,
  a `make install` dropping `lib<vendor>-rdmav<N>.so` and `/etc/libibverbs.d/<vendor>.driver`).
- Keep the comment density of the existing files: they explain *why* a workaround exists, and the
  failure modes are expensive to rediscover.
