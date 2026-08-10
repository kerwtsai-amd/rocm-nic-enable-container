#!/bin/bash
# gpu_affinity_wrapper.sh
# Pin one GPU per rank and select its closest bnxt_re NIC (rail-optimized RoCE).
# NOTE: set only HIP/CUDA_VISIBLE_DEVICES (NOT ROCR_VISIBLE_DEVICES). rocHPL selects the
# device as (local rank % ndevs); with one visible GPU per rank that resolves to the pinned GPU.
export UCX_WARN_UNUSED_ENV_VARS=n
RANK=$OMPI_COMM_WORLD_RANK
NODE_RANK=$OMPI_COMM_WORLD_LOCAL_RANK
echo "Global Rank: $RANK, Node Local Rank: $NODE_RANK"
# GPU-NIC affinity mapping (with port number :1)
case $NODE_RANK in
    0)
        export CUDA_VISIBLE_DEVICES=0
        export HIP_VISIBLE_DEVICES=0
        export UCX_NET_DEVICES=bnxt_re2:1
        echo "Rank $RANK: GPU 0 -> NIC bnxt_re2:1 (NUMA 0)"
        ;;
    1)
        export CUDA_VISIBLE_DEVICES=1
        export HIP_VISIBLE_DEVICES=1
        export UCX_NET_DEVICES=bnxt_re3:1
        echo "Rank $RANK: GPU 1 -> NIC bnxt_re3:1 (NUMA 0)"
        ;;
    2)
        export CUDA_VISIBLE_DEVICES=2
        export HIP_VISIBLE_DEVICES=2
        export UCX_NET_DEVICES=bnxt_re1:1
        echo "Rank $RANK: GPU 2 -> NIC bnxt_re1:1 (NUMA 0)"
        ;;
    3)
        export CUDA_VISIBLE_DEVICES=3
        export HIP_VISIBLE_DEVICES=3
        export UCX_NET_DEVICES=bnxt_re0:1
        echo "Rank $RANK: GPU 3 -> NIC bnxt_re0:1 (NUMA 0)"
        ;;
    4)
        export CUDA_VISIBLE_DEVICES=4
        export HIP_VISIBLE_DEVICES=4
        export UCX_NET_DEVICES=bnxt_re8:1
        echo "Rank $RANK: GPU 4 -> NIC bnxt_re8:1 (NUMA 1)"
        ;;
    5)
        export CUDA_VISIBLE_DEVICES=5
        export HIP_VISIBLE_DEVICES=5
        export UCX_NET_DEVICES=bnxt_re9:1
        echo "Rank $RANK: GPU 5 -> NIC bnxt_re9:1 (NUMA 1)"
        ;;
    6)
        export CUDA_VISIBLE_DEVICES=6
        export HIP_VISIBLE_DEVICES=6
        export UCX_NET_DEVICES=bnxt_re6:1
        echo "Rank $RANK: GPU 6 -> NIC bnxt_re6:1 (NUMA 1)"
        ;;
    7)
        export CUDA_VISIBLE_DEVICES=7
        export HIP_VISIBLE_DEVICES=7
        export UCX_NET_DEVICES=bnxt_re5:1
        echo "Rank $RANK: GPU 7 -> NIC bnxt_re5:1 (NUMA 1)"
        ;;
    *)
        echo "Warning: Unexpected node rank $NODE_RANK"
        ;;
esac
echo "Final config - GPU: $HIP_VISIBLE_DEVICES, NIC: $UCX_NET_DEVICES"
exec "$@"
