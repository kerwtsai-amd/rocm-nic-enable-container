#!/bin/bash
# gpu_affinity_wrapper.sh
# Pin one GPU per rank and select that GPU's closest RDMA NIC (rail-optimized RoCE).
#
# The GPU->NIC pairing is discovered here rather than tabulated, the same way TransferBench's
# topology detection does it: walk both devices' sysfs PCI paths and take the NIC that shares the
# most of it with the GPU (i.e. sits under the same PCIe switch). Two things on this site make a
# static table the wrong tool:
#
#   * Device names are not stable across nodes. node-a and node-b are identical machines
#     wired identically, yet ionic_0 is 0000:06:00.0 on one and 0000:76:00.0 on the other -- the
#     name follows the driver's probe order, not the slot. Any hardcoded ionic_<n> list is correct
#     on at most one of them.
#   * The two fabrics need different names entirely (bnxt_re* on the MI300X nodes, ionic_* on the
#     MI350X ones), which a table would have to branch on.
#
# Storage NICs need no exclusion: nothing on their PCIe root is a GPU, so they never win the match
# (on the MI300X nodes bnxt_re4/bnxt_re7, on the MI350X ones both bnxt_re*).
#
# NOTE: set only HIP/CUDA_VISIBLE_DEVICES (NOT ROCR_VISIBLE_DEVICES). rocHPL selects the
# device as (local rank % ndevs); with one visible GPU per rank that resolves to the pinned GPU.
#
# GPU_NIC_MAP overrides the detection with a comma-separated device list in local-rank order,
# e.g. GPU_NIC_MAP=bnxt_re0,bnxt_re1,... -- for a node this does not read correctly.

export UCX_WARN_UNUSED_ENV_VARS=n
RANK=$OMPI_COMM_WORLD_RANK
NODE_RANK=$OMPI_COMM_WORLD_LOCAL_RANK
echo "Global Rank: $RANK, Node Local Rank: $NODE_RANK"

export CUDA_VISIBLE_DEVICES=$NODE_RANK
export HIP_VISIBLE_DEVICES=$NODE_RANK

# This rank's GPU, as a PCI address. KFD topology node order is ROCr agent order is HIP device
# order (verified against rocminfo), and KFD only lets a job read the nodes it was allocated, so
# the n-th readable GPU node is HIP device n from this rank's point of view -- which is what
# HIP_VISIBLE_DEVICES above indexes, no ROCR_VISIBLE_DEVICES arithmetic needed.
gpu_pci() {
    local n props domain loc i=0
    for n in $(ls /sys/class/kfd/kfd/topology/nodes 2>/dev/null | sort -n); do
        props="/sys/class/kfd/kfd/topology/nodes/${n}/properties"
        [ -r "${props}" ] || continue
        [ "$(awk '/^simd_count/{print $2; exit}' "${props}" 2>/dev/null)" != "0" ] || continue
        if [ "${i}" = "${NODE_RANK}" ]; then
            domain=$(awk '/^domain/{print $2; exit}' "${props}")
            loc=$(awk '/^location_id/{print $2; exit}' "${props}")
            [ -n "${loc}" ] || return 1
            printf '%04x:%02x:%02x.%x\n' \
                "${domain:-0}" $((loc >> 8)) $(((loc >> 3) & 0x1f)) $((loc & 7))
            return 0
        fi
        i=$((i + 1))
    done
    return 1
}

# The ACTIVE RDMA device sharing the longest PCI path with $1.
closest_nic() {
    local gpu_bdf="$1" dev best="" best_depth=0 depth
    local -a gpath npath
    IFS='/' read -ra gpath <<< "$(readlink -f "/sys/bus/pci/devices/${gpu_bdf}" 2>/dev/null)"
    [ "${#gpath[@]}" -gt 0 ] || return 1
    for dev in /sys/class/infiniband/*; do
        [ -e "${dev}/device" ] || continue
        case "$(cat "${dev}"/ports/1/state 2>/dev/null)" in *ACTIVE*) ;; *) continue ;; esac
        IFS='/' read -ra npath <<< "$(readlink -f "${dev}/device")"
        depth=0
        while [ "${depth}" -lt "${#gpath[@]}" ] && [ "${depth}" -lt "${#npath[@]}" ] \
              && [ "${gpath[$depth]}" = "${npath[$depth]}" ]; do
            depth=$((depth + 1))
        done
        if [ "${depth}" -gt "${best_depth}" ]; then
            best_depth="${depth}"
            best="$(basename "${dev}")"
        fi
    done
    [ -n "${best}" ] || return 1
    echo "${best}"
}

NIC=""
if [ -n "${GPU_NIC_MAP:-}" ]; then
    IFS=',' read -ra MAP <<< "${GPU_NIC_MAP}"
    NIC="${MAP[${NODE_RANK}]:-}"
    [ -n "${NIC}" ] && echo "Rank $RANK: GPU $NODE_RANK -> NIC ${NIC} (from GPU_NIC_MAP)"
fi

if [ -z "${NIC}" ]; then
    if GPU_BDF="$(gpu_pci)" && NIC="$(closest_nic "${GPU_BDF}")"; then
        echo "Rank $RANK: GPU $NODE_RANK (${GPU_BDF}) -> NIC ${NIC} (NUMA $(cat "/sys/bus/pci/devices/${GPU_BDF}/numa_node" 2>/dev/null))"
    else
        # Leaving UCX_NET_DEVICES unset lets UCX use every device it finds. That costs rail
        # optimality, but it is the one safe answer: a guessed NIC can be on the wrong socket, or
        # not exist at all under a name this fabric does not use.
        echo "Warning: rank $RANK could not resolve a NIC for GPU $NODE_RANK; leaving UCX to choose" >&2
    fi
fi

[ -n "${NIC}" ] && export UCX_NET_DEVICES="${NIC}:1"
echo "Final config - GPU: $HIP_VISIBLE_DEVICES, NIC: ${UCX_NET_DEVICES:-<all>}"
exec "$@"
