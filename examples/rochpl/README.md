# Example: rocHPL

[rocHPL](https://github.com/ROCm/rocHPL) (HPL Linpack) built on top of the repo's `base.sif`
(ROCm + userspace RDMA providers), for multi-node GPU runs over the Broadcom `bnxt_re` 400G RoCEv2 fabric.

rocHPL's `install.sh` builds and bundles its own **OpenMPI + UCX** (under `tpl/`) linking
against the base image's rdma-core/ibverbs, so multi-node runs use `bnxt_re` RoCE via PMIx.

## Files

| File | Purpose |
| --- | --- |
| `rochpl.def` | `From: base.sif`; clones + builds rocHPL (self-contained MPI/UCX under `tpl/`). |
| `run_apptainer.sh` | Slurm launcher; submits itself, runs `run_rochpl` via `srun --mpi=pmix`. |
| `run/gpu_affinity_wrapper.sh` | Pins one GPU per rank + its closest RDMA NIC, discovered from sysfs (rail-optimized). |
| `run/HPL-mi300x-{1,2,4,6}N.dat` | MI300X inputs (`NB=640`, sized per node count). |
| `run/HPL-mi355x-{1,2,4,6}N.dat` | MI355X inputs. |
| `run/HPL-sanity.dat` | Small `N=100000` run (~1–2 min on 1 node / 8 GPU). |

## Build

From the **repo root** (so `From: base.sif` resolves):

```bash
make base && make rochpl             # -> examples/rochpl/rochpl.sif
```

## Run

```bash
cd examples/rochpl

NODES=1 HPL_INPUT=HPL-mi300x-1N.dat ./run_apptainer.sh          # 8-GPU MI300X
NODES=4 HPL_INPUT=HPL-mi300x-4N.dat ./run_apptainer.sh          # 32-GPU MI300X
NODES=2 P=8 Q=2 HPL_INPUT=HPL-mi300x-2N.dat ./run_apptainer.sh  # override the grid
NODES=1 HPL_INPUT=HPL-sanity.dat    ./run_apptainer.sh          # quick sanity (~1-2 min)
```

`./run_apptainer.sh` creates a timestamped `logs/run_<ts>/{logs,results}` folder and submits
itself. A direct `sbatch run_apptainer.sh` also works (the launcher falls back to
`SLURM_SUBMIT_DIR`). `HPL_INPUT` (a `.dat` in `run/`) carries the full HPL problem (`Ns`,
`NBs`, `Ps`, `Qs`); `NODES` sizes the Slurm allocation (8 GPUs/ranks each). The launcher
checks `P*Q == NODES*8` and aborts on a mismatch, so pick the `.dat` whose node count matches.

### Environment variables

| Var | Default | Meaning |
| --- | --- | --- |
| `HPL_INPUT` | *(required)* | HPL `.dat` in `run/` (e.g. `HPL-mi300x-4N.dat`). |
| `NODES` | `1` | Number of nodes (8 GPUs / ranks each). |
| `PARTITION` | *(site-specific placeholder)* | Slurm partition; set it for your cluster. |
| `P` / `Q` | from `.dat` | Process grid; `P * Q` must equal `NODES*8`. |
| `SRUN_MPI` | `pmix` | `srun --mpi=` value (PMIx; `pmi2` alone yields singleton ranks). |
| `GPU_NIC_MAP` | *(auto)* | Per-rank RDMA device list in local-rank order, overriding the sysfs detection. |
| `ROCHPL_REPO` / `ROCHPL_SIF` | this dir / `rochpl.sif` | Override repo dir / image path. |

The score is the `WR...` line (last column = GFLOP/s), e.g.:

```
WR10R2R4      888960   640     4     8             254.92              1.837e+06
```

## Suggested inputs

rocHPL weak-scales: the matrix must fit in aggregate GPU memory, so pick `N ~ sqrt(total GPU
memory)` (grows ~`sqrt(NODES)`), a multiple of `NB=640`. The `.dat` values below are sized to
~70–80% of HBM; grow `N` (leaving workspace headroom) for a higher score, keeping
`P*Q == NODES*8` and the grid as square as possible.

### MI300X (192 GB HBM3) — `NB=640`

| Nodes | GPUs | P × Q | Ns | Command |
| --- | --- | --- | --- | --- |
| 1 | 8  | 2×4 | 444160  | `NODES=1 HPL_INPUT=HPL-mi300x-1N.dat ./run_apptainer.sh` |
| 2 | 16 | 4×4 | 628480  | `NODES=2 HPL_INPUT=HPL-mi300x-2N.dat ./run_apptainer.sh` |
| 4 | 32 | 4×8 | 888960  | `NODES=4 HPL_INPUT=HPL-mi300x-4N.dat ./run_apptainer.sh` |
| 6 | 48 | 6×8 | 1088640 | `NODES=6 HPL_INPUT=HPL-mi300x-6N.dat ./run_apptainer.sh` |

### MI355X (288 GB HBM3E) — `NB=640`

| Nodes | GPUs | P × Q | Ns | Command |
| --- | --- | --- | --- | --- |
| 1 | 8  | 2×4 | 544000  | `NODES=1 HPL_INPUT=HPL-mi355x-1N.dat ./run_apptainer.sh` |
| 2 | 16 | 4×4 | 769920  | `NODES=2 HPL_INPUT=HPL-mi355x-2N.dat ./run_apptainer.sh` |
| 4 | 32 | 4×8 | 1088640 | `NODES=4 HPL_INPUT=HPL-mi355x-4N.dat ./run_apptainer.sh` |
| 6 | 48 | 6×8 | 1333120 | `NODES=6 HPL_INPUT=HPL-mi355x-6N.dat ./run_apptainer.sh` |

## Output

```
logs/run_<YYYYmmdd_HHMMSS>_<pid>/
├── logs/     slurm-<jobid>.out / .err
└── results/  HPL.out   (captured stdout+stderr, includes the WR result lines)
```

## Notes

- `P * Q` **must** equal the total rank count (`NODES * 8`); a mismatch aborts rocHPL at startup.
- `N` should be a multiple of `NB` for best efficiency; `NB=640` works well on MI300X/MI355X.
- Per-rank NIC selection lives in `run/gpu_affinity_wrapper.sh` (rail-optimized RoCE). It pairs
  each rank's GPU with the NIC under the same PCIe switch, read from sysfs at launch the way
  TransferBench's topology detection does — so it works on both fabrics (`bnxt_re*` and `ionic_*`)
  with no table to keep. That matters more than it sounds: two identically wired nodes can put
  `ionic_0` at a different PCI address each, because the names follow driver probe order rather
  than the slot, so no fixed list is right on both. Storage NICs are excluded for free — no GPU
  sits on their PCIe root, so they never win the match.
- The map is printed per rank (`Rank 3: GPU 3 (0000:25:00.0) -> NIC bnxt_re3`); pass
  `GPU_NIC_MAP=<dev>,<dev>,…` in local-rank order to override it. Do **not** force ethernet
  (`UCX_NET_DEVICES=ens...`).
