# ROCm bnxt Container

An [Apptainer](https://apptainer.org/) (Singularity) container definition that layers the
Broadcom **libbnxt_re** userspace RoCE provider on top of a ROCm base image, so that
RCCL/UCX inside the container can use **GPU Direct RDMA over a 400G RoCEv2 fabric**
(Broadcom NetXtreme / Thor2 `bnxt_re` NICs). The image also builds and ships
[rocHPL](https://github.com/ROCm/rocHPL) (HPL Linpack) as a ready-to-run multi-node
GPU benchmark, launched via Slurm + Open MPI (PMIx) + UCX.

Built and tested on AMD Instinct **MI300X / MI355X** nodes.

## Repository layout

| Path | Purpose |
| --- | --- |
| `rochpl-bnxt.def` | Apptainer definition: ROCm base + `libbnxt_re` provider + UCX/OpenMPI + rocHPL. |
| `build_apptainer.sh` | Builds `rochpl-bnxt.sif` (sets a large `APPTAINER_TMPDIR` scratch dir). |
| `run_apptainer.sh` | Slurm launcher: submits itself, then `srun --mpi=pmix apptainer exec` per rank. |
| `run/gpu_affinity_wrapper.sh` | Pins one GPU per rank + its closest `bnxt_re` NIC (rail-optimized RoCE). |
| `run/HPL-mi300x-{1,2,4,6}N.dat` | MI300X HPL inputs (`NB=640`, `N`/`P`/`Q` sized per node count). |
| `run/HPL-mi355x-{1,2,4,6}N.dat` | MI355X HPL inputs. |
| `run/HPL-sanity.dat` | Small `N=100000` sanity run (~1–2 min on 1 node / 8 GPUs). |

Large / non-redistributable artifacts are **not** committed (see `.gitignore`):
the built `*.sif` image and the Broadcom `libbnxt_re-*.tar.gz` provider source.

## Prerequisites

- An Apptainer/Singularity install (`apptainer` on `$PATH`).
- A Slurm cluster with AMD Instinct GPUs and Broadcom `bnxt_re` RoCE NICs.
- **The Broadcom `libbnxt_re` provider source tarball.**

### Obtaining the `libbnxt_re` tarball

The container compiles Broadcom's userspace RoCE driver from source. That source is
**proprietary Broadcom software** and is therefore *not* included in this repository.
Obtain it yourself and drop it **next to `rochpl-bnxt.def`** before building:

```
rocm-bnxt-container/
├── rochpl-bnxt.def
└── libbnxt_re-236.1.155.0.tar.gz   <-- you provide this
```

Sources for the tarball:
- Broadcom's NetXtreme driver package (from Broadcom support / your NIC vendor), or
- the copy provided/pre-staged on your cluster by the site administrators.

`rochpl-bnxt.def` references version **`236.1.155.0`** (soname `rdmav57`, for
rdma-core 50+). To use a different version, edit the `%files` line and the
`BNXT_TARBALL` / directory names in `%post`.

## Build

```bash
module load apptainer          # if your site uses Lmod

# Default: scratch in /tmp/apptainer-build-$USER
./build_apptainer.sh

# ROCm "complete" images need ~15–25 GB+ scratch. On nodes with a small /tmp, point
# APPTAINER_TMPDIR at a big filesystem (a small/full scratch truncates the squashfs):
APPTAINER_TMPDIR=/path/to/big/fs/apptainer-build ./build_apptainer.sh
```

This produces `rochpl-bnxt.sif` in the repo directory.

## Run (rocHPL over RoCE)

`run_apptainer.sh` resolves `REPO`/`SIF` from its own location, so it works from any
checkout path. Do **not** `sbatch` it directly — run it as `./run_apptainer.sh`; it
creates a timestamped `logs/run_<ts>/{logs,results}` folder and submits itself.

```bash
NODES=1 HPL_INPUT=HPL-mi300x-1N.dat ./run_apptainer.sh          # 8-GPU MI300X
NODES=4 HPL_INPUT=HPL-mi300x-4N.dat ./run_apptainer.sh          # 32-GPU MI300X
NODES=2 P=8 Q=2 HPL_INPUT=HPL-mi300x-2N.dat ./run_apptainer.sh  # override the grid
NODES=1 HPL_INPUT=HPL-sanity.dat ./run_apptainer.sh             # quick sanity check
```

`HPL_INPUT` (a `.dat` in `run/`) carries the full HPL problem (`Ns`, `NBs`, `Ps`, `Qs`).
`NODES` sizes the Slurm allocation (8 GPUs/ranks each); `P`/`Q` default to the `.dat`'s
`Ps`/`Qs`. The launcher checks `P*Q == NODES*8` and aborts on a mismatch, so pick the
`.dat` whose node count matches `NODES`.

### Environment variables

| Var | Default | Meaning |
| --- | --- | --- |
| `HPL_INPUT` | *(required)* | HPL `.dat` in `run/` (e.g. `HPL-mi300x-4N.dat`). |
| `NODES` | `1` | Number of nodes (8 GPUs / ranks each). |
| `PARTITION` | `mi3008x` | Slurm partition (use an MI300X-only one to avoid mixed-node PMIx crashes). |
| `P` / `Q` | from `.dat` | Process grid; `P * Q` must equal `NODES*8`. |
| `ROCHPL_REPO` | this repo dir | Override the repo directory. |
| `ROCHPL_SIF` | `<repo>/rochpl-bnxt.sif` | Override the container image. |
| `SRUN_MPI` | `pmix` | `srun --mpi=` value (PMIx; `pmi2` alone yields singleton ranks). |

### Output

```
logs/run_<YYYYmmdd_HHMMSS>_<pid>/
├── logs/     slurm-<jobid>.out / .err
└── results/  HPL.out   (captured stdout+stderr, includes the WR result lines)
```

rocHPL prints its results to stdout (no auto output file), so the launcher tees the
whole `srun` stream into `results/HPL.out`. The score is the `WR...` line, e.g.:

```
WR10R2R4      888960   640     4     8             254.92              1.837e+06
```

(last column = GFLOP/s).

## Networking / launch notes

- **PMIx** (`SRUN_MPI=pmix`) is required for correct world size; `--mpi=pmi2` alone gives
  singleton ranks (world size 1 per rank).
- Force `OMPI_MCA_pml=ucx` and keep `OMPI_MCA_btl=self,vader` to avoid TCP BTL peer
  mismatches on multi-node; UCX drives `bnxt_re` for the inter-node transport.
- Per-rank NIC selection lives in `run/gpu_affinity_wrapper.sh` (rail-optimized:
  each GPU → its closest `bnxt_re` NIC). Do **not** force ethernet via `UCX_NET_DEVICES=ens...`.
  Verify the device names on your node with `rdma link` and adjust the wrapper if they differ.
- `apptainer exec --rocm` injects the host GPU stack; the launcher binds
  `/usr/share/libdrm` to silence `amdgpu.ids` warnings when the host provides it.

## Tuning HPL

rocHPL weak-scales: the matrix must fit in aggregate GPU memory, so pick
`N ~ sqrt(total_GPU_memory)` (grows ~`sqrt(NODES)`), a multiple of `NB=640`. The provided
`.dat` files are sized to ~70–80% of HBM; grow `N` (leaving workspace headroom) for a
higher score, keeping `P*Q == NODES*8` and the grid as square as possible.

## License

The scripts and container definition in this repository are released under the
[MIT License](LICENSE). This does **not** cover the Broadcom `libbnxt_re` provider,
ROCm, rocHPL, or other third-party components built into the image — those remain under
their respective licenses.
