# Example: TransferBench `a2a_n`

[TransferBench](https://github.com/ROCm/TransferBench) built on top of the repo's `base.sif`
(ROCm + libbnxt_re), demonstrating the **`a2a_n`** preset: all-to-all GPU-to-GPU transfers
over **nearest-NIC RDMA** on the Broadcom `bnxt_re` 400G RoCEv2 fabric.

`a2a_n` is **single-node** and needs no MPI — for every SRC→DST GPU pair it drives an RDMA
transfer using the NIC closest to the SRC GPU (read) and the NIC closest to the DST GPU
(write), then prints a SRC×DST bandwidth matrix with row/column totals and aggregate BW.
TransferBench `dlopen()`s libibverbs at runtime, so the base image's `libbnxt_re` provider is
what enables the `bnxt_re` path.

## Files

| File | Purpose |
| --- | --- |
| `transferbench.def` | `Bootstrap: localimage` / `From: base.sif`; builds TransferBench (`GPU_TARGETS="gfx942 gfx950"`). |
| `run_a2a_n.sh` | Slurm launcher (1 node × 8 GPU); submits itself, then `apptainer exec` the `a2a_n` preset. |

## Build

From the **repo root** (so `From: base.sif` resolves):

```bash
make base && make transferbench      # -> examples/transferbench/transferbench.sif
```

## Run

```bash
cd examples/transferbench

./run_a2a_n.sh                          # 1 node x 8 GPU, default size sweep
SIZE=268435456 ./run_a2a_n.sh           # fixed 256 MiB transfers
NUM_QUEUE_PAIRS=2 ./run_a2a_n.sh        # more queue pairs per NIC transfer
CLOSEST_NIC=2,3,1,0,8,9,6,5 ./run_a2a_n.sh   # override the per-GPU nearest-NIC mapping
PARTITION=mi3508x ./run_a2a_n.sh        # run on MI355X
```

`./run_a2a_n.sh` creates a timestamped `logs/run_<ts>/{logs,results}` folder and submits
itself. A direct `sbatch run_a2a_n.sh` also works (the launcher falls back to
`SLURM_SUBMIT_DIR` to locate the image). For a quick interactive check on a GPU node:

```bash
apptainer exec --rocm transferbench.sif /opt/transferbench/TransferBench a2a_n
```

### Environment variables

| Var | Default | Meaning |
| --- | --- | --- |
| `SIZE` | *(TB default)* | Transfer size in bytes (e.g. `268435456` for 256 MiB). |
| `NUM_QUEUE_PAIRS` | `1` | Queue pairs per NIC transfer. |
| `CLOSEST_NIC` | *(auto)* | Comma-separated per-GPU nearest-NIC indices override. |
| `PARTITION` | `mi3008x` | Slurm partition (`mi3508x` for MI355X). |
| `TB_REPO` / `TB_SIF` | this dir / `transferbench.sif` | Override repo dir / image path. |

## Output

```
logs/run_<YYYYmmdd_HHMMSS>_<pid>/
├── logs/     slurm-<jobid>.out / .err
└── results/  a2a_n.out   (full stdout: the SRC x DST bandwidth matrix + aggregate BW)
```
