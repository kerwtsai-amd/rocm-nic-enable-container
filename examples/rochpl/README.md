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
| `run/build_host.sh` | Compiles a host rocHPL checkout inside `rochpl.sif` (no image rebuild). |
| `run/gpu_affinity_wrapper.sh` | Pins one GPU per rank + its closest RDMA NIC, discovered from sysfs (rail-optimized). |
| `run/HPL-mi300x-{1,2,4,6}N.dat` | MI300X inputs (`NB=640`, sized per node count). |
| `run/HPL-mi355x-{1,2,4,6,8}N.dat` | MI355X inputs (`NB=1024`, sized per node count). |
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
| `PARTITION` | `mi3008x` | Slurm partition. The default is a placeholder from another site and will not exist on your cluster — run `sinfo` and set your own. |
| `P` / `Q` | from `.dat` | Process grid; `P * Q` must equal `NODES*8`. |
| `SRUN_MPI` | `pmix` | `srun --mpi=` value (PMIx; `pmi2` alone yields singleton ranks). |
| `GPU_NIC_MAP` | *(auto)* | Per-rank RDMA device list in local-rank order, overriding the sysfs detection. |
| `ROCHPL_BIN` | `/opt/rochpl-src/build/run_rochpl` | Which `run_rochpl` to measure. Point it at a mounted host build (see below). |
| `ROCHPL_EXTRA_BIND` | *(none)* | Extra `apptainer exec` binds, e.g. `-B /path/to/rocHPL:/work`. |
| `ROCHPL_REPO` / `ROCHPL_SIF` | this dir / `rochpl.sif` | Override repo dir / image path. |

The score is the `WR...` line (last column = GFLOP/s), e.g.:

```
WR10R2R4      888960   640     4     8             254.92              1.837e+06
```

## Host-side rocHPL build

Changing rocHPL C++ does not need an image rebuild. Compile a host checkout *inside* `rochpl.sif`
and mount it over the image's binary at run time — a full rebuild is ~10 s at `-j64`, against
minutes for `make rochpl` and 8.6 GB of image:

```bash
cd examples/rochpl
git clone https://github.com/ROCm/rocHPL.git            # or your own fork/branch

./run/build_host.sh                                     # builds ./rocHPL
CHECKOUT=/path/to/other/rocHPL ./run/build_host.sh      # ... or any other checkout
CLEAN=1 ./run/build_host.sh                             # wipe build/ and reconfigure first

ROCHPL_EXTRA_BIND="-B ${PWD}/rocHPL:/work" ROCHPL_BIN=/work/build/run_rochpl \
  NODES=1 HPL_INPUT=HPL-sanity.dat ./run_apptainer.sh
```

| Var | Default | Meaning |
| --- | --- | --- |
| `CHECKOUT` | `rocHPL` in this dir | rocHPL source tree to build. |
| `CLEAN` | `0` | `1` deletes `build/` first, forcing a fresh configure. |
| `JOBS` | `nproc` | `make -j` parallelism. |
| `CMAKE_EXTRA` | *(none)* | Extra `-D` flags, appended last so they win, e.g. `-DHPL_TRACING=ON`. |

**The checkout has to be bound at `/work`, not at some other path.** CMake substitutes
`CMAKE_INSTALL_PREFIX` into `scripts/run_rochpl.in` at configure time, so the generated
`run_rochpl` carries an absolute `rochpl_bin=/work/build/rocHPL/bin/rochpl`. A build configured
under one mount point cannot be run from another — which is why both `build_host.sh` and the
`ROCHPL_EXTRA_BIND` above use `/work`.

Inside the container the script runs the configure line `install.sh` would have produced:

```bash
cmake -DCMAKE_INSTALL_PREFIX=rocHPL \
      -DHPL_MPI_DIR=/opt/rochpl-src/tpl/openmpi \
      -DROCM_PATH=/opt/rocm -DROCBLAS_PATH=/opt/rocm/rocblas \
      -DCMAKE_BUILD_TYPE=Release \
      -DHPL_VERBOSE_PRINT=ON -DHPL_PROGRESS_REPORT=ON -DHPL_DETAILED_TIMING=ON /work
make -j$(nproc) install
```

`install.sh` itself is deliberately not used: with its default `--with-mpi` it clones and builds
UCX + OpenMPI under `tpl/` first, tens of minutes to reproduce something the image already has.
`HPL_MPI_DIR` points at the image's MPI prefix instead (`/opt/openmpi`, falling back to the
`tpl/openmpi` path older images use), which is why a checkout built this way has no `tpl/` of its
own. The target is `install` rather than `all` because `run_rochpl` execs the *installed*
`${CMAKE_INSTALL_PREFIX}/bin/rochpl`. No GPU is involved — rocHPL's offload architectures come
from a fixed list in its `CMakeLists.txt` — so this works on a login node with no `/dev/kfd`.

On the launcher side, both variables reach the job through `sbatch --export=ALL` rather than the
explicit `--export=` list, because that list is comma-separated and a bind string like
`-B a:b -B c:d` would be chopped at its spaces. A `ROCHPL_BIN` outside `/opt/` with an empty
`ROCHPL_EXTRA_BIND` is refused instead of falling back to the image's binary: the fallback would be
invisible in the score, an A/B where both arms silently ran the same build. Both values are echoed
at submit time and written to the top of `results/HPL.out`, so the result file records which build
produced the number.

## Suggested inputs

rocHPL weak-scales: the matrix must fit in aggregate GPU memory, so pick `N ~ sqrt(total GPU
memory)` (grows ~`sqrt(NODES)`), a multiple of `NB`. The `.dat` values below are sized to
~70–80% of HBM; grow `N` (leaving workspace headroom) for a higher score, keeping
`P*Q == NODES*8` and the grid as square as possible.

### MI300X (192 GB HBM3) — `NB=640`

| Nodes | GPUs | P × Q | Ns | Command |
| --- | --- | --- | --- | --- |
| 1 | 8  | 2×4 | 444160  | `NODES=1 HPL_INPUT=HPL-mi300x-1N.dat ./run_apptainer.sh` |
| 2 | 16 | 4×4 | 628480  | `NODES=2 HPL_INPUT=HPL-mi300x-2N.dat ./run_apptainer.sh` |
| 4 | 32 | 4×8 | 888960  | `NODES=4 HPL_INPUT=HPL-mi300x-4N.dat ./run_apptainer.sh` |
| 6 | 48 | 6×8 | 1088640 | `NODES=6 HPL_INPUT=HPL-mi300x-6N.dat ./run_apptainer.sh` |

### MI355X (288 GB HBM3E) — `NB=1024`

`N=540672` with `NB=1024` is the best measured 1-node point; the multi-node rows scale it by
`sqrt(NODES)` and round to a multiple of `NB`.

| Nodes | GPUs | P × Q | Ns | Command |
| --- | --- | --- | --- | --- |
| 1 | 8  | 2×4 | 540672  | `NODES=1 HPL_INPUT=HPL-mi355x-1N.dat ./run_apptainer.sh` |
| 2 | 16 | 4×4 | 764928  | `NODES=2 HPL_INPUT=HPL-mi355x-2N.dat ./run_apptainer.sh` |
| 4 | 32 | 4×8 | 1081344 | `NODES=4 HPL_INPUT=HPL-mi355x-4N.dat ./run_apptainer.sh` |
| 6 | 48 | 6×8 | 1324032 | `NODES=6 HPL_INPUT=HPL-mi355x-6N.dat ./run_apptainer.sh` |
| 8 | 64 | 8×8 | 1528832 | `NODES=8 HPL_INPUT=HPL-mi355x-8N.dat ./run_apptainer.sh` |

## Output

```
logs/run_<YYYYmmdd_HHMMSS>_<pid>/
├── logs/     slurm-<jobid>.out / .err
└── results/  HPL.out   (captured stdout+stderr, includes the WR result lines)
```

## Notes

- `P * Q` **must** equal the total rank count (`NODES * 8`); a mismatch aborts rocHPL at startup.
- `N` should be a multiple of `NB` for best efficiency; `NB=640` works well on MI300X, `NB=1024`
  on MI355X.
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
