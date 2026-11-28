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

## Next steps
- [ ] `train_multigpu` - full (non-smoke) single-node run
- [ ] Production-like scaling: O96 or N320 dataset, `num_gpus_per_model` 4 to 8, batch 1
      per model, to measure real compute per step and the sharded-model communication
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
