---
name: rocm-nic-benchmarks
description: Build and run the benchmark examples of the ROCm NIC Enabled Container repo on Slurm over a 400G RoCEv2 fabric — rccl-tests collectives (all_reduce, all_gather, alltoall), rocHPL HPL Linpack, and TransferBench a2a_n nearest-NIC RDMA. Use when running or tuning these examples, picking NODES / PARTITION / BENCH / HPL_INPUT, sizing an HPL .dat or P x Q grid, reading the bus-bandwidth or WR GFLOP/s numbers, working with the self-submitting run_apptainer.sh launchers and their logs/run_<ts>/ folders, setting NCCL_IB_HCA / UCX_NET_DEVICES / NCCL_IB_GID_INDEX / GPU_NIC_MAP, or adding a new example image to the repo.
---

# ROCm NIC Container: benchmark examples

Three workloads layered on the repo's base image. Building the base and matching its RDMA
provider to the host is the **rocm-nic-container** skill; LLM serving is **rocm-nic-infera**.

| Example | Runs | Nodes |
| --- | --- | --- |
| `examples/rccl-tests/` | RCCL collectives; UCX 1.18.0 + OpenMPI 5.0.7 + self-built RCCL | 1–6 |
| `examples/rochpl/` | rocHPL (HPL Linpack) with its own bundled OpenMPI/UCX under `tpl/` | 1–6 |
| `examples/transferbench/` | TransferBench `a2a_n`, all-to-all over nearest-NIC RDMA, no MPI | 1 |

## Build

From the **repo root**, so `From: base.sif` resolves:

```bash
make base && make rccl-tests           # or rochpl / transferbench / examples (all three)
make rccl-tests EXAMPLE_BASE=base-rocm72.sif    # stack on the ROCm 7.2 base instead
```

Only `base.sif` / `base-rocm72.sif` work as `EXAMPLE_BASE`: these defs build UCX/OpenMPI/RCCL
against `/opt/rocm`, which the vLLM/SGLang bases do not have.

## Launcher convention

Every launcher is one script in two modes: run it plainly and it creates
`logs/run_<YYYYmmdd_HHMMSS>_<pid>/{logs,results}` and `sbatch`es *itself* with the run folder
exported; inside the allocation it runs the workload. A direct `sbatch run_apptainer.sh` also
works — the script falls back to `SLURM_SUBMIT_DIR`, because `BASH_SOURCE` then points at Slurm's
spool copy. All configuration is environment variables, never flags. `rocm-nic-check` runs as a
preflight and warns without aborting. Before it, each launcher calls `scripts/nic-host-binds.sh`
and adds the result to every `apptainer exec`: the host's own RDMA provider bound over the image's
where the node has one, nothing where it does not (`ROCM_NIC_BIND=off` to force the image's).

```bash
cd examples/rccl-tests && ./run/rccl_2n.sh          # wrappers just set NODES= and exec the launcher
NODES=2 MAXBYTES=8G ITERS=50 ./run_apptainer.sh     # or drive the launcher directly
```

The `PARTITION` defaults in the launchers are placeholders from one site's Slurm configuration —
set `PARTITION` for your own. Requests are 8 GPUs and 8 ranks per node. For multi-node jobs pick a
partition whose nodes are homogeneous: a job that spills across two GPU generations dies at launch
with PMIx `UNPACK_READ_PAST_END_OF_BUFFER`.

## rccl-tests

```bash
./run/rccl_{1,2,4,6}n.sh                  # 8 / 16 / 32 / 48 GPUs, all_reduce_perf
BENCH=all_gather_perf ./run/rccl_4n.sh
```

`BENCH` (`all_reduce_perf`, `all_gather_perf`, `alltoall_perf`, `broadcast_perf`,
`reduce_scatter_perf`, `sendrecv_perf`, …), `MINBYTES`/`MAXBYTES` (`8`/`16G`), `STEPFACTOR`,
`ITERS`/`WARMUP` (`100`/`20`), `CHECK`, `TIME`, `RCCL_REPO`/`RCCL_SIF`. The bus-bandwidth table
lands in `results/<bench>.out`.

UCX carries only the MPI bootstrap; the collective traffic goes through RCCL's own IB verbs net
plugin (`NCCL_IB_*`). RCCL does its own topology detection and rail-optimized GPU→NIC selection,
so the launcher only hands it the compute NICs and the GID index.

## rocHPL

```bash
NODES=4 HPL_INPUT=HPL-mi300x-4N.dat ./run_apptainer.sh
NODES=1 HPL_INPUT=HPL-sanity.dat    ./run_apptainer.sh    # ~1-2 min
```

`HPL_INPUT` is required and names a `.dat` in `run/` carrying the real problem (`Ns`, `NBs`,
`Ps`, `Qs`); `NODES` only sizes the allocation. The launcher aborts unless `P*Q == NODES*8`, so
pick the `.dat` matching the node count (`P`/`Q` override it). The score is the last column of the
`WR...` line in `results/HPL.out`.

Sizing: rocHPL weak-scales, the matrix must fit aggregate HBM, so `N ~ sqrt(total GPU memory)`
and a multiple of `NB`. MI300X (192 GB) uses `NB=640` at ~70–80% of HBM: `444160` 1N, `628480` 2N,
`888960` 4N, `1088640` 6N. MI355X (288 GB) uses `NB=1024` off the measured-best 1N point `540672`,
scaled by `sqrt(NODES)`: `764928` 2N, `1081344` 4N, `1324032` 6N, `1528832` 8N. Grow `N` for a
higher score, leaving workspace headroom and keeping the grid as square as possible.

`run/gpu_affinity_wrapper.sh` pins each rank's GPU to the NIC under the same PCIe switch, read
from sysfs at launch, so it works on both fabrics with no table to maintain (device names follow
driver probe order, not slots — `ionic_0` is a different BDF on different nodes — and storage NICs
never win the match because no GPU shares their PCIe root). It prints the map per rank;
`GPU_NIC_MAP=<dev>,<dev>,…` in local-rank order overrides it. Do **not** force ethernet with
`UCX_NET_DEVICES=ens...`.

## TransferBench `a2a_n`

```bash
./run_a2a_n.sh
SIZE=268435456 ./run_a2a_n.sh            # fixed 256 MiB transfers
NUM_QUEUE_PAIRS=2 ./run_a2a_n.sh
CLOSEST_NIC=2,3,1,0,8,9,6,5 ./run_a2a_n.sh
apptainer exec --rocm transferbench.sif /opt/transferbench/TransferBench a2a_n   # interactive
```

Single node, no MPI: for each SRC→DST GPU pair it drives an RDMA transfer through the NIC closest
to each end, printing a SRC×DST matrix with totals into `results/a2a_n.out`. With one executor per
rail, a healthy run puts each near the fabric's line rate; a rail that fell back to a slower path
shows up as one low row. An empty matrix or a death in `ibv_reg_mr` is a provider mismatch, not a
fabric problem.

## Fabric facts the launchers encode

- A node's RDMA devices are not all compute rails; **storage ports have to be excluded** from
  `NCCL_IB_HCA` / `UCX_NET_DEVICES`. The launchers detect the rails from sysfs rather than
  hardcoding names.
- `NCCL_IB_GID_INDEX=3` is where `bnxt_re` exposes its IPv4-mapped RoCEv2 GID. An `ionic` fabric
  wants index 1 instead; there GID 3 reads back zeros.
- Open MPI 5 under Slurm needs **PMIx** (`SRUN_MPI=pmix`); `--mpi=pmi2` alone yields singleton
  ranks with world size 1. `PMIX_MCA_psec=native` helps at some sites.
- Force `OMPI_MCA_pml=ucx` and keep TCP out of the BTL (`OMPI_MCA_btl=self,vader`) to avoid
  `btl_tcp_endpoint` peer mismatches multi-node.
- `apptainer exec --rocm`, plus a bind of `/usr/share/libdrm:/opt/amdgpu/share/libdrm` when the
  host has it, to silence `amdgpu.ids` warnings.

## Adding an example

1. `examples/<name>/<name>.def` with `Bootstrap: localimage` / `From: {{ BASE_IMAGE }}`, building
   the workload into `/opt/<name>`.
2. `Makefile`: a `<NAME>_SIF`/`<NAME>_DEF` pair, a `.PHONY` target passing
   `--build-arg BASE_IMAGE=$(EXAMPLE_BASE)`, and an entry in `examples:` — unless it pulls its own
   large image, which is why `infera` is opt-in.
3. `examples/<name>/run_apptainer.sh` following the convention above: env-var knobs with
   `${VAR:-default}`, the self-submit block, the `nic-host-binds.sh` bind array and the
   `rocm-nic-check` preflight, results teed into `results/`.
4. `examples/<name>/README.md` with the Files / Build / Run / env-var table / Output sections the
   other examples use, and a row in the repo README's example table.
