#!/usr/bin/env bash
# Benchmark one strategy on the Halide apps, pinned to the first 28 CPUs of
# NUMA node 0 and that node's memory. Same arguments as benchmark_topk.sh:
#
#   bash run_pinned_topk_benchmark.sh <WEIGHTS> <STRATEGY_NAME> <BENCH_BUDGET>
#
# e.g.  bash run_pinned_topk_benchmark.sh <run>/model_snapshots/entering_epoch_035/weights_torchscript.pt FarthestSampling 10
#       bash run_pinned_topk_benchmark.sh - halideAdams2019 10    # the shipped weights
#       bash run_pinned_topk_benchmark.sh - manual 1              # the hand-written schedules
#
# See benchmark_topk.sh for what STRATEGY_NAME selects.

if [[ $# -ne 3 ]]; then
    awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
    exit 1
fi

WEIGHTS=$1
STRATEGY_NAME=$2
BENCH_BUDGET=$3

CPU_LIST=$(lscpu -e=CPU,CORE,NODE | \
    awk '$3 == 0 {print $1}' | \
    head -n 28 | \
    paste -sd,)

echo "$CPU_LIST"

numactl --physcpubind="$CPU_LIST" --membind=0 bash benchmark_topk.sh "${WEIGHTS}" "${STRATEGY_NAME}" "${BENCH_BUDGET}"
