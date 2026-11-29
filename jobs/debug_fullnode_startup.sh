#!/bin/bash
#SBATCH --job-name=anemoi-fullnode-startup
#SBATCH --account=project_462000131
#SBATCH --partition=standard-g
#SBATCH --nodes=8
#SBATCH --ntasks-per-node=8
#SBATCH --gpus-per-node=8
#SBATCH --cpus-per-task=7
#SBATCH --time=00:20:00
#SBATCH --output=logs/slurm-fullnode-startup-%j.out

set -euo pipefail

ROOT_DIR="${SLURM_SUBMIT_DIR:-$(pwd)}"
source "${ROOT_DIR}/env/lumi-env.sh"

ANEMOI_NODES="${ANEMOI_NODES:-${SLURM_NNODES}}"
ANEMOI_GPUS_PER_NODE="${ANEMOI_GPUS_PER_NODE:-8}"
# Per-GPU batch size. 2 is the anemoi default; 8 needs about 60 GiB per GCD
# with anemoi-training >= 0.17 at o48 and runs out of memory (6 is the most
# that fits, about 45 GiB).
ANEMOI_BATCH_SIZE="${ANEMOI_BATCH_SIZE:-2}"
ANEMOI_TRAIN_LIMIT="${ANEMOI_TRAIN_LIMIT:-500}"
ANEMOI_VAL_LIMIT="${ANEMOI_VAL_LIMIT:-10}"
ANEMOI_MAX_EPOCHS="${ANEMOI_MAX_EPOCHS:-1}"
ANEMOI_GLOBAL_SEED="${ANEMOI_GLOBAL_SEED:-12345}"
# TORCH_DISTRIBUTED_DEBUG=DETAIL checks every collective across all ranks; the
# check grows with the rank count (about 0.5 s per step at 32 nodes) and dominates
# step time at scale. Enable it only to debug hangs, never for throughput runs.
ANEMOI_DISTRIBUTED_DEBUG="${ANEMOI_DISTRIBUTED_DEBUG:-0}"

module purge
module use /appl/local/laifs/modules
module load lumi-aif-singularity-bindings

unset SLURM_MEM_PER_GPU SLURM_MEM_PER_CPU SLURM_MEM_PER_NODE

mkdir -p "${ROOT_DIR}/logs"

echo "Startup debug settings:"
echo "  nodes=${ANEMOI_NODES}"
echo "  gpus_per_node=${ANEMOI_GPUS_PER_NODE}"
echo "  batch_size=${ANEMOI_BATCH_SIZE}"
echo "  train_limit=${ANEMOI_TRAIN_LIMIT}"
echo "  val_limit=${ANEMOI_VAL_LIMIT}"
echo "  max_epochs=${ANEMOI_MAX_EPOCHS}"
echo "  global_seed=${ANEMOI_GLOBAL_SEED}"
echo "  distributed_debug=${ANEMOI_DISTRIBUTED_DEBUG}"
echo "  graph=${ANEMOI_GRAPH_ROOT}/first_graph_o48.pt"
echo "  dataset=${ANEMOI_DATA_ROOT}/era5-o48-2020-2021-6h-v1.zip"

CPU_BIND="mask_cpu:7e000000000000,7e00000000000000"
CPU_BIND="${CPU_BIND},7e0000,7e000000"
CPU_BIND="${CPU_BIND},7e,7e00"
CPU_BIND="${CPU_BIND},7e00000000,7e0000000000"

# Node-local startup paths. With hundreds of ranks, Python and Hydra lookups on
# Lustre (configs, HOME) and one Lustre log file per rank dominated startup: at
# 128 nodes the first step came after about 10 minutes instead of 2.5. Only rank 0
# writes a log unless ANEMOI_RANK_LOGS=1. ANEMOI_TRITON_CACHE_TAR may name a tar
# of a Triton cache (built once on one node) to unpack on every node.
ANEMOI_LOCAL_ROOT="${ANEMOI_LOCAL_ROOT:-/tmp/${USER}-anemoi-${SLURM_JOB_ID}}"
ANEMOI_RANK_LOGS="${ANEMOI_RANK_LOGS:-0}"
ANEMOI_TRITON_CACHE_TAR="${ANEMOI_TRITON_CACHE_TAR:-}"
srun --nodes="${ANEMOI_NODES}" --ntasks="${ANEMOI_NODES}" --ntasks-per-node=1 bash -c "
set -euo pipefail
mkdir -p '${ANEMOI_LOCAL_ROOT}/configs' '${ANEMOI_LOCAL_ROOT}/home' '${ANEMOI_LOCAL_ROOT}/cache'
cp '${ROOT_DIR}'/configs/*.yaml '${ANEMOI_LOCAL_ROOT}/configs/'
if [[ -n '${ANEMOI_TRITON_CACHE_TAR}' ]]; then tar -C '${ANEMOI_LOCAL_ROOT}/cache' -xf '${ANEMOI_TRITON_CACHE_TAR}'; fi
"
if [[ "${ANEMOI_RANK_LOGS}" == "1" ]]; then
  SRUN_OUTPUT="${ROOT_DIR}/logs/step-%j-%t.out"
else
  SRUN_OUTPUT=/dev/null
fi

rc=0
srun \
  --nodes="${ANEMOI_NODES}" \
  --ntasks-per-node="${ANEMOI_GPUS_PER_NODE}" \
  --gpus-per-node="${ANEMOI_GPUS_PER_NODE}" \
  --cpus-per-task="${SLURM_CPUS_PER_TASK}" \
  --cpu-bind="${CPU_BIND}" \
  --output="${SRUN_OUTPUT}" \
  singularity exec "${CONTAINER}" bash -lc "
set -euo pipefail
if [[ '${ANEMOI_RANK_LOGS}' != '1' ]]; then
  if [[ \"\${SLURM_PROCID}\" == 0 ]]; then exec >'${ROOT_DIR}/logs/step-${SLURM_JOB_ID}-0.out' 2>&1; else exec >/dev/null 2>&1; fi
fi
export HOME='${ANEMOI_LOCAL_ROOT}/home'
if [[ -n '${ANEMOI_TRITON_CACHE_TAR}' ]]; then export TRITON_CACHE_DIR='${ANEMOI_LOCAL_ROOT}/cache/triton'; fi
echo \"\$(date -Is) rank=\${SLURM_PROCID} local_rank=\${SLURM_LOCALID} host=\$(hostname) entering container\"
VENV_SITE=\$('${ANEMOI_VENV}/bin/python' -c 'import site; print(site.getsitepackages()[0])')
export PYTHONNOUSERSITE=1
export PYTHONPATH=\"\${VENV_SITE}\${PYTHONPATH:+:\${PYTHONPATH}}\"
if [[ '${ANEMOI_DISTRIBUTED_DEBUG}' == '1' ]]; then
  export TORCH_DISTRIBUTED_DEBUG=DETAIL
  export NCCL_DEBUG=INFO
fi
export PYTORCH_CUDA_ALLOC_CONF=expandable_segments:True
export PL_GLOBAL_SEED=${ANEMOI_GLOBAL_SEED}
cd '${ANEMOI_LOCAL_ROOT}/configs'
echo \"\$(date -Is) rank=\${SLURM_PROCID} starting anemoi-training\"
exec '${ANEMOI_VENV}/bin/anemoi-training' train --config-name=training-multinode.yaml \
  system.hardware.num_nodes=${ANEMOI_NODES} \
  system.hardware.num_gpus_per_node=${ANEMOI_GPUS_PER_NODE} \
  system.hardware.num_gpus_per_model=1 \
  training.max_epochs=${ANEMOI_MAX_EPOCHS} \
  dataloader.limit_batches.training=${ANEMOI_TRAIN_LIMIT} \
  dataloader.limit_batches.validation=${ANEMOI_VAL_LIMIT} \
  dataloader.batch_size.training=${ANEMOI_BATCH_SIZE} \
  dataloader.batch_size.validation=${ANEMOI_BATCH_SIZE}
" || rc=$?
srun --nodes="${ANEMOI_NODES}" --ntasks="${ANEMOI_NODES}" --ntasks-per-node=1 rm -rf "${ANEMOI_LOCAL_ROOT}"
exit "${rc}"
