# ROCm NIC Enabled Container

Apptainer base images that add a vendor userspace RoCE provider on top of a ROCm image, so
RCCL/UCX/ibverbs workloads inside the container get **GPU Direct RDMA over a 400G RoCEv2 fabric**.
Two vendors are supported, together or separately — or neither, letting the host supply its own:

| `PROVIDERS=` | NIC | Kernel driver | Source |
| --- | --- | --- | --- |
| `none` (default) | whichever the node has | either | nothing built in; `scripts/nic-host-binds.sh` finds the host's own provider at run time and binds it into the container |
| `ionic` | [AMD Pensando Pollara 400 AI NIC](https://www.amd.com/en/products/network-interface-cards/pensando.html) | `ionic` + `ionic_rdma` | fetched from [repo.radeon.com](https://repo.radeon.com/amdainic/pensando/) (prebuilt `.deb`) |
| `bnxt` | Broadcom NetXtreme / Thor2 ([P1400G](https://www.broadcom.com/products/ethernet-connectivity/network-adapters/p1400g) / P2200G) | `bnxt_re` | proprietary, stage by hand |

`none` is the default because a provider compiled into the image is pinned to one host driver
version, while the host can simply hand over its own: every launcher runs `nic-host-binds.sh`,
which matches the driver by construction and survives a driver update on the host with no rebuild.
See [Binding the host's provider](#binding-the-hosts-provider).

Naming a vendor is for the case that cannot cover — a node that has the NIC but never had the
vendor's userspace package installed, which is common for `ionic`, where `libionic1` ships
separately from the `ionic_rdma` driver. The two compose rather than compete: a bind lands on the
same filename and simply shadows whatever was built in.

The base images carry no workload; benchmarks live under `examples/`, each bootstrapping from a base
`.sif`. Built and tested on AMD Instinct **MI300X / MI355X**.

## Prerequisites

- `apptainer` on `$PATH`, GNU `make`, and `curl` + `python3` (only for fetching libionic).
- A Slurm cluster with AMD Instinct GPUs and Pensando `ionic` or Broadcom `bnxt_re` RoCE NICs.
- Nothing else for the default build. Only `PROVIDERS=bnxt` needs the Broadcom `libbnxt_re` source
  tarball, placed in **`providers/`** as `libbnxt_re-<version>.tar.gz`. It is proprietary and
  therefore not committed here (nor are built `*.sif` images); it ships inside the NetXtreme-E Linux
  driver package on the adapter's
  [downloads page](https://www.broadcom.com/products/ethernet-connectivity/network-adapters/p1400g),
  or use the copy pre-staged on your cluster. libionic needs no such step — `make` pulls it from
  AMD's public repository into the same directory.

## Build

Run `make` from the repo root — the defs resolve `From:` relative to the working directory.

```bash
make base                                  # -> base.sif, no provider built in (the host supplies it)
make base PROVIDERS=ionic                  # -> base.sif, ionic built in as well
make base PROVIDERS=bnxt                   # -> base.sif, bnxt built in as well
make base PROVIDERS="ionic bnxt"           # -> base.sif, both (or: PROVIDERS=ionic BNXT=1)
make rccl-tests                            # -> examples/rccl-tests/rccl-tests.sif
make examples                              # every example
make infera                                # -> examples/infera/{infera,etcd}.sif
make help                                  # targets, providers, and which image each will pull
make clean                                 # remove built *.sif
```

When a provider *is* built in, its version is pinned with `AINIC_BUNDLE=` (ionic, default
`1.117.5-a-147`) or `BNXT_VERSION=` (bnxt, default `234.0.154.0`), and it has to track the host —
see [Matching the host driver version](#matching-the-host-driver-version). The defaults apply only
when the building machine has no such NIC to read the version off, so treat them as a starting
point rather than the right answer for your cluster. A built-in provider matters less than it used
to, since a host that has its own shadows it at run time; it is the fallback for hosts that do not.
`scripts/fetch-libionic.sh --list` shows the AI NIC bundles that exist upstream, and
`AINIC_CODENAME=jammy` takes the 22.04 build of the provider for a 22.04 base image.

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

This section is about the provider a build puts *into* the image, which the default `PROVIDERS=none`
leaves out entirely — with it, the question below does not arise, because the provider comes from
the host it has to agree with. Read on when you build one in.

Two things then keep the image and the host in step, and both read the host's `/sys` — no RDMA
library has to work for either, which is the point, since the failure being caught is the one where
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

### Binding the host's provider

Building a provider in pins the image to one driver version. Taking the host's own instead cannot
disagree with that host, needs no rebuild when the driver moves, and is what happens by default:
every example launcher runs `scripts/nic-host-binds.sh`, which prints the Apptainer flags for
whatever this host has, and a bind mounted onto the same filename simply shadows anything the image
was built with.

```bash
srun -N1 scripts/nic-host-binds.sh --report
# ionic: kernel module ionic_rdma not loaded here; nothing to bind
# bnxt: driver 234.0.154.0 -> /usr/local/lib/libbnxt_re-rdmav34.so
#
# Bind flags:
#     -B /usr/local/lib/libbnxt_re-rdmav34.so:/usr/lib/x86_64-linux-gnu/libibverbs/libbnxt_re-rdmav34.so
#     -B /etc/libibverbs.d/bnxt_re.driver:/etc/libibverbs.d/bnxt_re.driver
#     -B /usr/local/lib/libbnxt_re.so:/usr/local/lib/libbnxt_re.so
```

Nothing selects a vendor: a bind is emitted only where the kernel driver is loaded **and** the host
has that vendor's userspace installed, so the same image picks up ionic on a Pensando host and bnxt
on a Broadcom one. Where the host has neither, nothing is printed and whatever the image carries is
used unchanged — which is why the two mechanisms compose rather than compete:

| Image built with | Host has the vendor userspace | What runs |
| --- | --- | --- |
| `PROVIDERS=none` (default) | yes | the host's, and only the host's |
| a provider, matching or not | yes | the host's, bound over it |
| a provider | no | the image's |
| `PROVIDERS=none` | no | nothing usable — `rocm-nic-check` says so before the workload starts |

The last row is the whole cost of the default, and the reason to build a provider in anyway when an
image has to reach nodes you do not control: a bind needs the vendor userspace present on the node,
which is not a given — `libionic1` ships separately from the `ionic_rdma` DKMS driver, so a host can
run the NIC without ever having the provider installed. The first row is the reason it is the
default, and it is also the only route to a working `bnxt_re` for anyone who cannot get the
proprietary tarball.

For a container you are running by hand, the same list goes into `APPTAINER_BIND`, which Apptainer
reads for every `exec` without a flag anywhere:

```bash
export APPTAINER_BIND="$(scripts/nic-host-binds.sh --env)"
apptainer exec base.sif ibv_devinfo -l
```

`ROCM_NIC_BIND=off` suppresses all of it, for when the question is whether the bind is what broke
something. `rocm-nic-check` reports which provider is actually in play — it detects the bind in
`/proc/self/mountinfo` and skips the version comparison, since a provider taken from the host
cannot disagree with that host's driver:

```
rocm-nic-check: bnxt_re provider bind-mounted from this host (/usr/local/lib/libbnxt_re-rdmav34.so),
                so it matches driver 234.0.154.0 by construction
rocm-nic-check:   the image's own 238.1.138.5 is shadowed for this run
rocm-nic-check: all 2 RDMA device(s) on this host are visible to libibverbs
```

Two caveats. The bind list is built once, on the node running the launcher, so a heterogeneous
partition can hand a node a path its own host does not have; the launchers already require
homogeneous nodes for other reasons. And an image built before this change carries the older
`rocm-nic-check`, which will still print a stale `MISMATCH` line next to a device list that is
perfectly healthy — rebuild it, or read the last line only.

## Why this container

libibverbs `dlopen()`s a per-vendor userspace provider to talk to the kernel RDMA driver. A stock
ROCm image on Ubuntu 24.04 ships rdma-core 50's `ibverbs-providers`, which carries no `ionic`
provider at all — that only landed upstream in rdma-core 59 — and an inbox `bnxt_re` one that is
the upstream build, not the vendor build a host running Broadcom's out-of-tree driver expects. So
inside an unmodified container `ibv_devinfo` / `rdma link` expose no usable device, and RCCL/UCX
either fall back to slow TCP sockets or fail outright. This repo puts a working vendor provider in
the container's provider directory (`/usr/lib/x86_64-linux-gnu/libibverbs/`) — by default the
host's own, bind-mounted there at run time, and optionally one compiled into the image as well
(AMD's prebuilt `libionic1` package, Broadcom's `libbnxt_re` from source, either displacing an inbox
copy to `*.inbox`) — so each example only has to add its workload.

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

## Agent skills

The repo doubles as a skills plugin: `skills/` holds three
[Agent Skills](https://code.claude.com/docs/en/skills) that teach an agent the build targets, the
provider-vs-host version rule, the launcher conventions and the failure modes documented above,
with a `.claude-plugin/` and a `.cursor-plugin/` manifest beside them.

| Skill | Covers |
| --- | --- |
| `rocm-nic-container` | Base images, `PROVIDERS`, pinning the provider to the host driver, `rocm-nic-check`. |
| `rocm-nic-benchmarks` | rccl-tests / rocHPL / TransferBench: building, launching, sizing, the fabric env. |
| `rocm-nic-infera` | Infera serving, `MODE=pd` KV over RoCE, benchmarking, the container gotchas. |

Cursor loads them in this workspace already, through the `.cursor/skills/` symlinks. Elsewhere:

```bash
# Claude Code
/plugin marketplace add kerwtsai-amd/rocm-nic-enable-container
/plugin install rocm-nic-container@rocm-nic-container

# any other agent — copy the folders into its skills directory
cp -r skills/* ~/.cursor/skills/          # or ~/.claude/skills/, ~/.codex/skills/, ...
```

## License

The scripts and container definitions here are released under the [MIT License](LICENSE). That does
not cover the Broadcom `libbnxt_re` or AMD Pensando `libionic` providers, ROCm, rocHPL,
TransferBench or other third-party components built into the images, which remain under their own
licenses.
