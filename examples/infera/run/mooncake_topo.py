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

The mapping is per-cluster and cannot be derived reliably from sysfs, so it is the
same validated GPU->NIC table the rocHPL example uses (examples/rochpl/run/
gpu_affinity_wrapper.sh). Override with INFERA_KV_RAILS if your node differs.

Keys are the engine's *logical* device indices, which take two remappings to reach a
physical GPU (and therefore a rail). Slurm hands the job a subset of the node's GPUs
as ROCR_VISIBLE_DEVICES, renumbered from 0; the launcher then picks within that subset
with HIP_VISIBLE_DEVICES. So a worker with ROCR_VISIBLE_DEVICES=2,3 HIP_VISIBLE_DEVICES=1
is driving physical GPU 3 and must register KV on GPU 3's rail. Ignoring the ROCR layer
still works -- every rail routes -- but silently gives up rail optimality on any node the
job does not hold outright.

Usage:
    mooncake_topo.py [OUT_PATH]        # default: stdout
    HIP_VISIBLE_DEVICES=0,1 mooncake_topo.py /tmp/topo.json
"""

from __future__ import annotations

import json
import os
import sys

IB_PATH = "/sys/class/infiniband"

# Physical GPU index -> closest bnxt_re rail (same PCIe switch). bnxt_re4/bnxt_re7
# are storage ports and appear nowhere, not even as fallback.
# You should update this list if you build a new base image with a different bnxt_re version and different rail indices.
DEFAULT_RAILS = [
    "bnxt_re2",  # GPU 0
    "bnxt_re3",  # GPU 1
    "bnxt_re1",  # GPU 2
    "bnxt_re0",  # GPU 3
    "bnxt_re8",  # GPU 4
    "bnxt_re9",  # GPU 5
    "bnxt_re6",  # GPU 6
    "bnxt_re5",  # GPU 7
]


def rails() -> list[str]:
    override = os.environ.get("INFERA_KV_RAILS", "").strip()
    if override:
        return [r.strip() for r in override.split(",") if r.strip()]
    return list(DEFAULT_RAILS)


def _indices(*names: str) -> list[int] | None:
    for name in names:
        raw = os.environ.get(name, "")
        if raw.strip():
            return [int(tok) for tok in raw.split(",") if tok.strip() != ""]
    return None


def visible_devices(n_rails: int) -> list[int]:
    """Physical GPU indices this process can see, in engine (logical) order."""
    allocated = _indices("ROCR_VISIBLE_DEVICES") or list(range(n_rails))
    selected = _indices("HIP_VISIBLE_DEVICES", "CUDA_VISIBLE_DEVICES")
    if selected is None:
        return list(allocated)
    out = []
    for i in selected:
        if i >= len(allocated):
            raise ValueError(
                f"HIP_VISIBLE_DEVICES selects device {i}, but this job was only given "
                f"{len(allocated)} GPU(s) (ROCR_VISIBLE_DEVICES={allocated})"
            )
        out.append(allocated[i])
    return out


def active(dev: str) -> bool:
    try:
        with open(f"{IB_PATH}/{dev}/ports/1/state") as f:
            return "ACTIVE" in f.read()
    except OSError:
        return False


def main(argv: list[str]) -> int:
    rail_list = rails()
    missing = [d for d in rail_list if not active(d)]
    if missing:
        print(
            f"ERROR: rail(s) {','.join(missing)} are absent or not ACTIVE on "
            f"{os.uname().nodename}. Check `rdma link` and set INFERA_KV_RAILS.",
            file=sys.stderr,
        )
        return 1

    try:
        devices = visible_devices(len(rail_list))
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    topo: dict[str, list[list[str]]] = {}
    for logical, physical in enumerate(devices):
        if physical >= len(rail_list):
            print(
                f"ERROR: GPU {physical} has no rail in the mapping "
                f"({len(rail_list)} entries). Set INFERA_KV_RAILS.",
                file=sys.stderr,
            )
            return 1
        preferred = rail_list[physical]
        fallback = [r for r in rail_list if r != preferred]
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
