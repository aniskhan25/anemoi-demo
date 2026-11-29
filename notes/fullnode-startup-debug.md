# Full-Node Startup Debug

This note is for the 8 -> 16 -> 32 node bring-up of the full-node LUMI-G run.

## Goal

Separate startup problems from steady-state scaling problems.

The first success criterion is not throughput. It is:

- the job reaches the first epoch progress line on all ranks

Only after that should the run be used for throughput comparisons.

## Step 1: Precreate The Graph

Run this once:

```bash
cd /scratch/project_462000131/anisrahm/anemoi-demo
sbatch jobs/precreate_graph.sh
```

Expected artifact:

```bash
/project/project_462000131/${USER}/anemoi-demo/graphs/first_graph_o48.pt
```

## Step 2: Full-Node Startup Sweep

Submit the same startup-debug job at increasing node counts.

The job exports a fixed safe Lightning seed by default:

- `ANEMOI_GLOBAL_SEED=12345`

This avoids a high-rank seed overflow seen at `32` full nodes / `256` ranks.

For the first interactive `8` full-node bring-up, use a reduced startup target:

- `batch_size=2`
- `training.limit_batches=50`
- `validation.limit_batches=2`
- `max_epochs=1`

The interactive helper now defaults to those smoke-test values.

To reduce shared-filesystem pressure after `Seed set`, the interactive full-node
launcher now stages the dataset zip and precreated graph once per node into:

```bash
/tmp/anemoi-demo
```

This behavior is enabled by default for the smoke helper and can be controlled with:

- `ANEMOI_STAGE_DATA=1|0`
- `ANEMOI_STAGE_GRAPH=1|0`

### 8 nodes

```bash
cd /scratch/project_462000131/anisrahm/anemoi-demo
sbatch --nodes=8 --export=ALL,ANEMOI_NODES=8,ANEMOI_BATCH_SIZE=2,ANEMOI_TRAIN_LIMIT=500,ANEMOI_VAL_LIMIT=10 jobs/debug_fullnode_startup.sh
```

### 16 nodes

```bash
cd /scratch/project_462000131/anisrahm/anemoi-demo
sbatch --nodes=16 --export=ALL,ANEMOI_NODES=16,ANEMOI_BATCH_SIZE=2,ANEMOI_TRAIN_LIMIT=500,ANEMOI_VAL_LIMIT=10 jobs/debug_fullnode_startup.sh
```

### 32 nodes

```bash
cd /scratch/project_462000131/anisrahm/anemoi-demo
sbatch --nodes=32 --export=ALL,ANEMOI_NODES=32,ANEMOI_BATCH_SIZE=2,ANEMOI_TRAIN_LIMIT=500,ANEMOI_VAL_LIMIT=10 jobs/debug_fullnode_startup.sh
```

### Distributed debug output

`TORCH_DISTRIBUTED_DEBUG=DETAIL` and `NCCL_DEBUG=INFO` are off by default. DETAIL
checks every collective across all ranks, which costs more with every rank added:
at 32 nodes it more than doubled the step time (1.05 s instead of 0.58 s at batch
size 1). Turn it on only to debug a hang, and never for throughput measurements:

```bash
sbatch --nodes=8 --export=ALL,ANEMOI_NODES=8,ANEMOI_DISTRIBUTED_DEBUG=1 jobs/debug_fullnode_startup.sh
```

## Step 3: Check Progress

Batch log:

```bash
tail -n 80 /scratch/project_462000131/anisrahm/anemoi-demo/logs/slurm-fullnode-startup-<jobid>.out
```

Per-rank logs (only with `ANEMOI_RANK_LOGS=1`; by default only rank 0 writes
`logs/step-<jobid>-0.out`, which keeps startup fast at scale):

```bash
ls /scratch/project_462000131/anisrahm/anemoi-demo/logs/step-<jobid>-*.out | wc -l
grep -n "Seed set\|Normalizing\|Trainable params\|Epoch" /scratch/project_462000131/anisrahm/anemoi-demo/logs/step-<jobid>-*.out | head -n 100
```

## Step 4: Find The Slow Phase

Ranks that never got past seed:

```bash
grep -L "Normalizing:" /scratch/project_462000131/anisrahm/anemoi-demo/logs/step-<jobid>-*.out
```

Ranks that got into preprocessing:

```bash
grep -l "Normalizing:" /scratch/project_462000131/anisrahm/anemoi-demo/logs/step-<jobid>-*.out | head
```

Ranks that reached the model summary:

```bash
grep -l "Trainable params:" /scratch/project_462000131/anisrahm/anemoi-demo/logs/step-<jobid>-*.out
```

Ranks that reached training:

```bash
grep -l "Epoch " /scratch/project_462000131/anisrahm/anemoi-demo/logs/step-<jobid>-*.out
```

## Interpretation

- If most ranks stop before `Seed set`, distributed startup is failing.
- If ranks stop between `Seed set` and `Normalizing`, data/module initialization is slow or blocked.
- If rank 0 reaches `Trainable params` but most ranks stay earlier, startup is progressing unevenly and shared I/O is the likely bottleneck.
- If all ranks reach `Epoch`, startup is no longer the blocker and the next issue is steady-state throughput.
