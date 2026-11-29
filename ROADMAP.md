# Roadmap

Status of the Anemoi-on-LUMI-G bring-up. Verified runs are recorded here for
future reference so we know which paths are known-good under the current stack.

## Current stack

- Container: `containers/anemoi-lumi.sif` -> `anemoi-lumi-u24r72f21m50t211-20261028-anemoi0.18-patched.sif`,
  built from [Extending-containers-on-LUMI](https://github.com/aniskhan25/Extending-containers-on-LUMI)
  (`feature/anemoi-lumi`) on the LAIF base `lumi-multitorch-u24r72f21m50t211-20261028_090706`
  (PyTorch 2.11 + ROCm 7.2). Venv baked in at `/opt/anemoi-venv`:
  `anemoi-training==0.18.1`, `anemoi-models==0.21.1`, `anemoi-graphs==0.9.10`,
  `anemoi-datasets==0.5.51`, with two patches applied at build time:
  - anemoi-datasets: zip stores are reopened in forked dataloader workers. Without
    it, training on the zip dataset crashes at random with `zipfile.BadZipFile`.
  - anemoi-training: the per-step training loss is not all-reduced across ranks
    (the epoch loss still is). See the scaling section below.
- The configs work unchanged with anemoi-training 0.18.1.
- `env/lumi-env.sh` defaults to the container above; validation jobs run on `dev-g`.

## Verified runs

| Date | Path | Job | Result |
|------|------|-----|--------|
| 2026-06-30 | Container build + smoke test | — | ✅ torch 2.10 ROCm, all anemoi imports OK |
| 2026-06-30 | `validate_minimal` (1 GPU) | 19619611 | ✅ COMPLETED |
| 2026-07-01 | `validate_multigpu` (2 GPU, DDP) | 19640776 | ✅ COMPLETED — 1m43s on `dev-g`, train_loss 0.0925 / val_loss 0.095, checkpoints written |
| 2026-07-01 | `validate_multinode` (2 nodes × 2 GPU, DDP) | 19644704 | ✅ COMPLETED — 2m07s on `dev-g`, train_loss 0.106 / val_loss 0.112, checkpoints written |
| 2026-07-01 | `train_multinode` (2 nodes × 2 GPU, full — 8 batches × 4 epochs) | 19644856 | ✅ COMPLETED — 3m18s on `dev-g`, train_loss 0.0767 / val_loss 0.0735, checkpoints written |
| 2026-07-01 | Full-node multinode (`debug_fullnode_startup`, 2 full nodes × 8 GPU = 16 ranks) | 19645231 | ✅ COMPLETED — 4m03s on `standard-g`, all 16 ranks trained to `max_epochs`, checkpoints written |
| 2026-11-27 | Zip stress run (1 GPU, 4 workers, 15 epochs) on the zip-patched image | 24087988 | ✅ COMPLETED, no `BadZipFile` (stock 0.16 and 0.17.2 both crashed) |
| 2026-11-28 | `validate_minimal` on the current (patched) image | 24101239 | ✅ COMPLETED, 4 epochs |
| 2026-11-28 | Full-node scaling sweep, 1 to 64 nodes (8 to 512 GPUs), batch 1 | see below | ✅ all runs completed |

Multinode on full nodes is proven up to 64 nodes (512 GPUs).

## Scaling (2026-11-28)

`jobs/debug_fullnode_startup.sh`, `training-multinode.yaml`, per-GPU batch 1,
validation limited, checkpointing off. Step time is the median wall time per
training step on rank 0, from epoch 1 on, measured with a Lightning callback
(`reports/scaling/` in Extending-containers-on-LUMI). Efficiency is relative to
1 node.

| Nodes | GPUs | s/step, DETAIL debug on | s/step, debug off | Efficiency, debug off |
|------:|-----:|------:|------:|-----:|
| 1  | 8   | 0.441 | 0.432 | 100% |
| 2  | 16  | 0.448 | 0.437 | 99% |
| 4  | 32  | 0.464 | 0.445 | 97% |
| 8  | 64  | 0.494 | 0.469 | 92% |
| 16 | 128 | 0.632 | 0.505 | 86% |
| 32 | 256 | 1.051 | 0.577 | 75% |
| 64 | 512 | 2.016 | 0.710 | 61% |

With the anemoi-training step-loss patch (current image): 0.492 s/step at 32
nodes (88%) and 0.541 s/step at 64 nodes (80%, 946 samples/s).

What limited scaling, in order of impact:

1. `TORCH_DISTRIBUTED_DEBUG=DETAIL` (previously always on in
   `debug_fullnode_startup.sh`, now opt-in with `ANEMOI_DISTRIBUTED_DEBUG=1`).
   It checks every collective across all ranks, which capped throughput at
   about 250 samples/s from 32 nodes on.
2. anemoi-training all-reduces the training loss on every step (`sync_dist=True`).
   Through PyTorch on this stack, an all-reduce of fewer than 16 float32 values
   takes about 12 ms at 64 ranks and 23 ms at 128, growing with the rank count;
   rccl-tests with the same RCCL needs 0.19 ms. Patched in the container.
3. What remains (about 0.11 s/step at 64 nodes) is mostly gradient all-reduce
   that a batch-1 backward pass is too short to hide, plus data loading. It
   matters less at larger compute per step.

Batch size: 8 runs out of memory with anemoi-training >= 0.17 (about 60 GiB per
GCD at o48), 6 is the most that fits (about 45 GiB), and the launchers default to
2 (the anemoi default). The demo dataset has about 1,460 training samples, so the
global batch (8 x nodes x batch) caps the node count: use batch 1 beyond about
32 nodes. Numbers at o48 understate the compute per step of production
resolutions, which shard one sample over several GPUs (`num_gpus_per_model`).

## Production-like scaling (2026-11-29)

ERA5 1979-2023 6-hourly datasets from the shared LUMI area
`/appl/local/anemoi/datasets` (65,744 dates, 101 variables), anemoi's AIFS-like
`transformer` model on an `encoder_decoder_only` graph, per-model batch 1, one long
epoch (no validation, no checkpoints), median step time from step 5:

- `configs/training-o96-transformer.yaml`: O96 data (40,320 points), o48 hidden
  grid, 231 M parameters, one model per GPU (6.4 GiB peak).
- `configs/training-n320-transformer.yaml`: N320 data (542,080 points), O96
  hidden grid, 253 M parameters, one model sharded over the 8 GPUs of a node
  (6.2 GiB per GPU; unsharded it also fits one GPU at 14.3 GiB, 2.24 s/step).

| Nodes | GPUs | O96 s/step | O96 eff. | O96 samples/s | N320 s/step | N320 eff. | N320 samples/s |
|------:|-----:|------:|-----:|------:|------:|-----:|------:|
| 1   | 8    | 0.522 | 100% | 15    | 0.590 | 100% | 1.7  |
| 8   | 64   | 0.553 | 94%  | 116   | 0.580 | 100% | 13.8 |
| 32  | 256  | 0.614 | 85%  | 417   | 0.688 | 86%  | 46.5 |
| 64  | 512  | 0.679 | 77%  | 754   | 0.734 | 80%  | 87.2 |
| 128 | 1024 | 0.788 | 66%  | 1,299 | 0.843 | 70%  | 152  |
| 256 | 2048 | 0.987 | 53%  | 2,075 | 1.063 | 56%  | 241  |

No hard wall up to 256 nodes: 128 -> 256 nodes still adds about 60% throughput.
The per-step overhead (about 0.27 s at 128 nodes, 0.47 s at 256) is nearly the
same for both setups, which points at the roughly 1 GB gradient all-reduce rather
than the sharded model's own communication. Not yet profiled.

### Startup at scale

Startup, not training, limited the largest runs. Before the changes below, the
256-node runs did not reach their first step within 15 minutes; at 128 nodes the
first step came after about 10 minutes. Rules, now built into
`jobs/debug_fullnode_startup.sh` and `scripts/run_fullnode_interactive.sh`:

1. Keep Lustre paths off `PYTHONPATH`.
2. Run from a node-local copy of the config yaml files.
3. Point `HOME` at a node-local directory.
4. Only rank 0 writes a log (`ANEMOI_RANK_LOGS=1` restores one log per rank).
5. Optionally unpack a slim Triton cache per node (`ANEMOI_TRITON_CACHE_TAR`): a
   tar built once on one node for the config (about 70 MB), instead of copying the
   multi-GB `~/.triton`, which took 13 minutes at 128 nodes. Without a cache,
   kernel compilation adds about 2 minutes.

Measured effect (time from launch to first step): 151 s -> 67 s at 16 nodes;
about 600 s -> 146 s at 128 nodes; about 280 s at 256 nodes (staging 2 to 4 s).
Copying the container image or the graph to `/tmp` made no difference.

### Throughput settings (2026-11-29)

Single node (8 GCDs), median step time. Best = gradient checkpointing off,
`num_chunks: 1` and `flash_attention`, now the defaults in the O96/N320 configs;
`bf16-mixed` gave nothing over the default fp16 mixed precision.

| Setup | s/step | samples/s per node | gain | peak GiB/GCD |
|---|---:|---:|---:|---:|
| O96, batch 1, baseline | 0.523 | 15.3 | - | 6.4 |
| O96, batch 1, best | 0.381 | 21.0 | +37% | 15 |
| O96, batch 2, best | 0.667 | 24.0 | +57% | 26 |
| O96, batch 4, best | 1.218 | 26.3 | +72% | 47 |
| N320, 8 GCDs/model, baseline | 0.579 | 1.73 | - | 6.2 |
| N320, 8 GCDs/model, best | 0.426 | 2.35 | +36% | 14 |
| N320, 4 GCDs/model, best (new default) | 0.652 | 3.07 | +77% | 23 |

Extrapolated scaling (1-node step time plus the per-step overhead measured at each
node count, about 0.27 s at 128 nodes and 0.47 s at 256; 512 and 1024 nodes assume
the overhead grows 1.75x per doubling). Not yet confirmed by runs:

| Nodes | O96 b1 best | O96 b4 best | N320 4 GCDs/model best | measured baseline O96 / N320 |
|---:|---:|---:|---:|---:|
| 64 | 980 (72%) | 1,489 (89%) | 161 (82%) | 754 / 87 |
| 128 | 1,583 (59%) | 2,760 (82%) | 283 (72%) | 1,299 / 152 |
| 256 | 2,421 (45%) | 4,868 (72%) | 455 (58%) | 2,075 / 241 |
| 512 | ~3,400 (32%) | ~8,100 (60%) | ~690 (44%) | - |
| 1024 | ~4,300 (21%) | ~12,400 (46%) | ~975 (31%) | - |

Samples/s (efficiency against 1 node). Because the overhead per step is roughly
fixed at a given node count, more work per step (larger batch, more model replicas
per node) helps far more at scale than a faster step. The price is a larger global
batch (O96 batch 4 at 256 nodes: 8,192), which is a convergence question.

Confirmed at 128 nodes (1,024 GCDs) with the new defaults, within 3% of the
extrapolation:

| Setup | s/step | samples/s | extrapolated | baseline | gain |
|---|---:|---:|---:|---:|---:|
| O96, batch 4 | 1.474 | 2,780 | 2,760 | 1,299 | +114% |
| N320, 4 GCDs/model | 0.933 | 274 | 283 | 152 | +81% |

### Global batch: open question for the modelling side

The largest gains come from more samples per step, which raises the global batch
(samples per optimizer step). With 61,362 training samples (1979-2020, 6-hourly):

| Setup | global batch, 64 / 128 / 256 nodes | steps per epoch at 128 nodes | samples/s at 128 nodes |
|---|---|---:|---:|
| O96, batch 1 per GCD | 512 / 1,024 / 2,048 | 60 | 1,299 (old defaults), ~1,580 (new) |
| O96, batch 4 per GCD | 2,048 / 4,096 / 8,192 | 15 | 2,780 |
| N320, 8 GCDs per model | 64 / 128 / 256 | 479 | 152 (old defaults), ~190 (new) |
| N320, 4 GCDs per model | 128 / 256 / 512 | 240 | 274 |

To decide: the largest global batch that still trains well (with the learning
rate and warmup scaled accordingly). If the target is smaller than what a node
count implies, spend extra GPUs on sharding (more GCDs per model) instead of more
replicas. That keeps the global batch and gives up some throughput: N320 at 8
instead of 4 GCDs per model, or O96 sharded over 2 to 4 GCDs. Gradient
accumulation does the opposite (larger global batch, fewer syncs).

## Next steps
- [ ] `train_multigpu` - full (non-smoke) single-node run
- [x] Production-like scaling, O96 and N320 to 256 nodes (see above)
- [ ] Profile the steady-state overhead at 64 to 256 nodes (gradient all-reduce?)
- [x] Confirm the extrapolated throughput at 128 nodes (within 3%)
- [ ] Agree a target global batch with the modelling side, then pick batch size and GCDs per model
- [ ] (deferred) Experimental sharded / FSDP full-node paths
      (`training-fullnode-sharded.yaml`, `training-fullnode-fsdp.yaml`)
- [ ] Upstream reports: anemoi-datasets zip fix, anemoi-core per-step loss sync,
      PyTorch/ROCm slow tiny all-reduce (drafts in Extending-containers-on-LUMI `reports/`)

## Notes

- The 0.7.0 → 0.14.0 upgrade was a breaking schema change: `hardware` → `system`,
  new `task` group, `training.lr.rate` → `training.optimization.lr`, and
  `diagnostics.log.mlflow.tracking_uri` must be set (null when mlflow is off).
- If a job reports training options `default, diffusion, ensemble, interpolator,
  lam, stretched`, it is running the **old** anemoi (wrong container). The 0.14.0
  container lists `single, multi, transport, …`.
