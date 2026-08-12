#!/usr/bin/env python3
"""Emit a rail-optimized Mooncake topology (MC_CUSTOM_TOPO_JSON) for this node.

Infera's own default (``infera.engine.rocm_rdma_env.apply_mooncake_topology_default``)
pins EVERY GPU to one NIC as soon as the node's RoCE NICs span more than one subnet,
picking the first NIC of whichever subnet holds the most NICs. On this site that
rule lands on the shared storage storage NIC: the eight compute rails each own a private
``a per-rail /24``, while ``bnxt_re4`` and ``bnxt_re7`` share ``a shared /24`` --
so the storage subnet "wins" 2-to-1 and the whole KV cache would leave the node over
a storage port. Writing MC_CUSTOM_TOPO_JSON ourselves takes precedence (the default
is set-if-unset) and restores the rail-optimized mapping: each GPU registers its KV
on the NIC behind the same PCIe switch, with the other compute rails as fallback.

The mapping is discovered from sysfs rather than tabulated, the same way TransferBench's
topology detection does it: walk both devices' PCI paths and take the NIC that shares the
most of it with the GPU. A fixed table cannot do this job here --

  * Device names are not stable across nodes. node-a and node-b are identical
    machines wired identically, yet ``ionic_0`` is ``0000:06:00.0`` on one and
    ``0000:76:00.0`` on the other: the name follows the driver's probe order, not the slot.
  * The MI300X and MI350X nodes use different providers entirely (``bnxt_re*`` vs ``ionic_*``).

Storage NICs need no exclusion: the rail set is "the NICs that are closest to some GPU",
which they never are (``bnxt_re7`` shares a PCIe root with GPU 5 on the MI300X nodes, but
``bnxt_re6`` sits closer). Override the whole thing with INFERA_KV_RAILS if a node reads
wrong -- a comma-separated device list in visible-GPU order.

Keys are the engine's *logical* device indices. KFD only exposes the topology nodes the
job's cgroup was given, in ROCr agent order, so the n-th readable GPU node is already
this process's ROCr device n -- which is what Slurm's ROCR_VISIBLE_DEVICES indexes into,
and what HIP_VISIBLE_DEVICES then selects within.

Usage:
    mooncake_topo.py [OUT_PATH]        # default: stdout
    HIP_VISIBLE_DEVICES=0,1 mooncake_topo.py /tmp/topo.json
"""

from __future__ import annotations

import json
import os
import re
import sys

IB_PATH = "/sys/class/infiniband"
KFD_NODES = "/sys/class/kfd/kfd/topology/nodes"
AMDGPU_DRIVER = "/sys/bus/pci/drivers/amdgpu"
BDF_RE = re.compile(r"^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9a-f]$")


def _path(p: str) -> list[str]:
    return os.path.realpath(p).split("/")


def _shared(a: list[str], b: list[str]) -> int:
    """How many leading PCI path components two devices have in common."""
    n = 0
    for x, y in zip(a, b):
        if x != y:
            break
        n += 1
    return n


def active_nics() -> list[tuple[str, list[str]]]:
    try:
        names = sorted(os.listdir(IB_PATH))
    except OSError:
        return []
    out = []
    for name in names:
        try:
            with open(f"{IB_PATH}/{name}/ports/1/state") as f:
                if "ACTIVE" not in f.read():
                    continue
        except OSError:
            continue
        out.append((name, _path(f"{IB_PATH}/{name}/device")))
    return out


def node_gpus() -> list[list[str]]:
    """PCI paths of every AMD GPU on this node -- not only the ones this job holds.

    The rail *set* has to be the node's, or a job given a couple of GPUs would decide
    that the node has only a couple of rails and lose the rest as fallback. PCI sysfs is
    not restricted by the job's cgroup (only the KFD topology nodes are), so this sees
    all of them regardless of the allocation.
    """
    try:
        entries = sorted(e for e in os.listdir(AMDGPU_DRIVER) if BDF_RE.match(e))
    except OSError:
        return []
    return [_path(f"{AMDGPU_DRIVER}/{e}") for e in entries]


def _kfd_gpus() -> list[list[str]]:
    """PCI paths of the GPUs this process can reach, in ROCr agent order."""
    try:
        nodes = sorted(os.listdir(KFD_NODES), key=lambda n: int(n))
    except (OSError, ValueError):
        return []
    out = []
    for node in nodes:
        props = {}
        try:
            with open(f"{KFD_NODES}/{node}/properties") as f:
                for line in f:
                    key, _, value = line.partition(" ")
                    props[key] = value.strip()
        except OSError:
            continue  # a GPU this job was not given
        if props.get("simd_count", "0") == "0":
            continue  # a CPU node
        try:
            loc = int(props["location_id"])
            domain = int(props.get("domain", 0))
        except (KeyError, ValueError):
            continue
        bdf = f"{domain:04x}:{loc >> 8:02x}:{(loc >> 3) & 0x1F:02x}.{loc & 7:x}"
        out.append(_path(f"/sys/bus/pci/devices/{bdf}"))
    return out


def _indices(*names: str) -> list[int] | None:
    for name in names:
        raw = os.environ.get(name, "")
        if raw.strip():
            return [int(tok) for tok in raw.split(",") if tok.strip() != ""]
    return None


def visible_gpus() -> list[list[str]]:
    """This process's GPUs in engine (logical) order."""
    gpus = _kfd_gpus()
    # ROCR first, then HIP -- they nest, in that order. CUDA_VISIBLE_DEVICES is an alias of
    # HIP_VISIBLE_DEVICES, not a third layer, so only the first one set is applied.
    for names in (("ROCR_VISIBLE_DEVICES",), ("HIP_VISIBLE_DEVICES", "CUDA_VISIBLE_DEVICES")):
        selected = _indices(*names)
        if selected is None:
            continue
        if any(i >= len(gpus) for i in selected):
            raise ValueError(
                f"{'/'.join(names)} selects a device this process cannot see "
                f"({len(gpus)} GPU(s) visible)"
            )
        gpus = [gpus[i] for i in selected]
    return gpus


def main(argv: list[str]) -> int:
    nics = active_nics()
    if not nics:
        print(
            f"ERROR: no ACTIVE RDMA device on {os.uname().nodename}. Check `rdma link`, "
            "or set INFERA_KV_RAILS.",
            file=sys.stderr,
        )
        return 1

    def closest(gpu: list[str]) -> str:
        return max(nics, key=lambda nic: _shared(gpu, nic[1]))[0]

    try:
        devices = visible_gpus()
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    if not devices:
        print(
            "ERROR: no GPU visible through the KFD topology; cannot map rails. "
            "Set INFERA_KV_RAILS.",
            file=sys.stderr,
        )
        return 1

    override = os.environ.get("INFERA_KV_RAILS", "").strip()
    if override:
        rails = [r.strip() for r in override.split(",") if r.strip()]
        names = {name for name, _ in nics}
        missing = [r for r in rails if r not in names]
        if missing:
            print(
                f"ERROR: INFERA_KV_RAILS names {','.join(missing)}, which are absent or not "
                f"ACTIVE on {os.uname().nodename}.",
                file=sys.stderr,
            )
            return 1
        if len(rails) < len(devices):
            print(
                f"ERROR: INFERA_KV_RAILS has {len(rails)} entr(ies) but {len(devices)} GPU(s) "
                "are visible.",
                file=sys.stderr,
            )
            return 1
        per_device = rails[: len(devices)]
        all_rails = rails
    else:
        # The node's full rail set, so a job holding a subset of the GPUs still gets every
        # rail as fallback. dict.fromkeys keeps PCI order and drops the duplicates a node
        # with more GPUs than NICs would produce.
        all_rails = list(dict.fromkeys(closest(gpu) for gpu in node_gpus()))
        per_device = [closest(gpu) for gpu in devices]
        if not all_rails:
            all_rails = per_device

    topo: dict[str, list[list[str]]] = {}
    for logical, preferred in enumerate(per_device):
        fallback = [r for r in all_rails if r != preferred]
        # Mooncake reads [[preferred...], [fallback...]] per device, and wants the
        # CPU entries too -- a host-memory KV tier registers against those.
        topo[f"cuda:{logical}"] = [[preferred], fallback]
        topo[f"cpu:{logical}"] = [[preferred], fallback]

    out = json.dumps(topo)
    if len(argv) > 1:
        with open(argv[1], "w") as f:
            f.write(out)
        print(argv[1])
    else:
        print(out)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
