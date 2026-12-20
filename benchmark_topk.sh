#!/usr/bin/env bash
# Benchmark one strategy on the Halide apps, for trials 1..BENCH_BUDGET.
#
#   bash benchmark_topk.sh <WEIGHTS> <STRATEGY_NAME> <BENCH_BUDGET>
#
# Run it through run_pinned_topk_benchmark.sh, which takes the same arguments
# and pins the run to one NUMA node; unpinned, the timings measure thread
# placement as much as the schedule.
#
# STRATEGY_NAME picks what is benchmarked and names the logs
# (results_benchapp_topk/<bench>_<mode>_trial<N>.log):
#
#   halideAdams2019  Halide's shipped Adams2019 weights,
#                    weights_archive/baseline.weights, run through Halide's own
#                    cost model (mode halideAdams2019). WEIGHTS is ignored;
#                    pass "-".
#   manual           the apps' hand-written schedules (mode manual). WEIGHTS
#                    is ignored; pass "-". A manual schedule has no search and
#                    so no randomness, so only trial 1 is run.
#   anything else    TorchScript cost-model weights from a DeepTuner training
#                    run, e.g. model_snapshots/entering_epoch_035/
#                    weights_torchscript.pt (mode customAdams2019<NAME>).
#                    Letters and digits only: log names are split on "_".
#
# Trial 1 is the autoscheduler's normal search (beam 32, random_dropout 100,
# i.e. nothing dropped). Trials 2..BENCH_BUDGET are greedy searches (beam 1,
# random_dropout 5, random_dropout_seed = trial). Each trial's schedule is
# compiled once and timed 5 times; top-k is the fastest of trials 1..k.

#set -o pipefail
set -e

if [[ $# -ne 3 ]]; then
    awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
    exit 1
fi

WEIGHTS=$1
STRATEGY_NAME=$2
BENCH_BUDGET=$3

BASELOC=`pwd`
WEIGHTS_ARCHIVE=${BASELOC}/weights_archive
HALIDE_OG_WEIGHTS_FILE=${WEIGHTS_ARCHIVE}/baseline.weights
# Weights of the naive-random run, kept for reference (was NAIVE_RANDOM_WEIGHTS_FILE):
# /home/bhirani2/cosmos/deeptuner/ActiveTuner/activetune/systems/halide/logs/run_20260905_014525/model_snapshots/entering_epoch_035/weights_torchscript.pt

if ! [[ "${BENCH_BUDGET}" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: BENCH_BUDGET must be a positive integer, got '${BENCH_BUDGET}'" >&2
    exit 1
fi
if ! [[ "${STRATEGY_NAME}" =~ ^[A-Za-z0-9]+$ ]]; then
    echo "ERROR: STRATEGY_NAME must be letters and digits only, got '${STRATEGY_NAME}'" >&2
    exit 1
fi

case "${STRATEGY_NAME}" in
    halideAdams2019)
        MODE=halideAdams2019
        # run_benchapp_samples_topk.sh's adams2019Halide mode always loads
        # weights_archive/baseline.weights, whatever it is passed.
        if [[ "${WEIGHTS}" != "-" && "$(realpath -m "${WEIGHTS}")" != "${HALIDE_OG_WEIGHTS_FILE}" ]]; then
            echo "halideAdams2019 always uses ${HALIDE_OG_WEIGHTS_FILE}; ignoring ${WEIGHTS}"
        fi
        WEIGHTS=${HALIDE_OG_WEIGHTS_FILE}
        ;;
    manual)
        MODE=manual
        if [[ "${BENCH_BUDGET}" -gt 1 ]]; then
            echo "manual schedules have no search: running trial 1 only (BENCH_BUDGET ${BENCH_BUDGET} ignored)"
            BENCH_BUDGET=1
        fi
        ;;
    *)
        MODE=customAdams2019${STRATEGY_NAME}
        ;;
esac

if [[ "${MODE}" != "manual" ]]; then
    if [[ ! -f "${WEIGHTS}" ]]; then
        echo "ERROR: weights file not found: ${WEIGHTS}" >&2
        exit 1
    fi
    WEIGHTS=$(realpath "${WEIGHTS}")
fi

BENCHMARKS=("stencil_chain" "interpolate" "camera_pipe" "hist" "lens_blur" "bilateral_grid" "harris" "conv_layer" "iir_blur" "bgu" "unsharp" "depthwise_separable_conv" "nl_means" "max_filter" "local_laplacian")  # add yours
#BENCHMARKS=("stencil_chain" "interpolate" "camera_pipe" "lens_blur" "bilateral_grid" "harris" "conv_layer" "iir_blur" "bgu" "unsharp" "depthwise_separable_conv" "nl_means" "max_filter" "local_laplacian")  # add yours
#BENCHMARKS=("lens_blur" "interpolate" "camera_pipe" "local_laplacian")  # add yours
#BENCHMARKS=("interpolate" "camera_pipe" "local_laplacian")  # add yours
#BENCHMARKS=("hist")  # add yours

RESULT_DIR="./results_benchapp_topk"
mkdir -p "$RESULT_DIR"
# One timing file per strategy, so benchmarking one strategy doesn't
# overwrite another's timings.
TIMING_FILE="$RESULT_DIR/benchmark_timings_${MODE}.csv"
echo "benchmark,seconds" > "$TIMING_FILE"

echo ">>> Strategy ${STRATEGY_NAME}: mode ${MODE}, trials 1..${BENCH_BUDGET}"
[[ "${MODE}" != "manual" ]] && echo ">>> Weights: ${WEIGHTS}"

# hh:mm:ss for a count of seconds
fmt_hms() {
    printf '%02d:%02d:%02d' $(($1/3600)) $(($1%3600/60)) $(($1%60))
}

TOTAL_START=$SECONDS
for BENCHMARK in "${BENCHMARKS[@]}"; do
    echo ">>> Running benchmark: $BENCHMARK"
    BENCH_START=$SECONDS
    # For each trial, one schedule is searched for with the strategy's
    # weights, and run_benchapp_samples_topk.sh times it 5 times, so the
    # analysis scripts can average over the repeats.
    for ((trial=1; trial<=BENCH_BUDGET; trial++)); do
        DROPOUT=5
        BEAM_SIZE=1
        if [ "${trial}" -eq 1 ]; then
            DROPOUT=100
            BEAM_SIZE=32
        fi
        LOG="$RESULT_DIR/${BENCHMARK}_${MODE}_trial${trial}.log"
        # No wipe between runs: run_benchapp_samples_topk.sh gives every
        # (benchmark, mode, trial) its own directory under
        # build_benchapp_samples_topk/samples/ and copies the weights in fresh,
        # so runs can't see each other's files. The mode name is passed through
        # as the last argument so the sample tree is named the same way the logs
        # are.
        case "${MODE}" in
            halideAdams2019)
                bash run_benchapp_samples_topk.sh "$BENCHMARK" adams2019Halide adams2019Halide "${WEIGHTS}" "${trial}" "${DROPOUT}" "${BEAM_SIZE}" "${MODE}" | tee "$LOG"
                ;;
            manual)
                bash run_benchapp_baseline.sh "$BENCHMARK" manual "${trial}" "${MODE}" | tee "$LOG"
                ;;
            *)
                bash run_benchapp_samples_topk.sh "$BENCHMARK" custom adams2019 "${WEIGHTS}" "${trial}" "${DROPOUT}" "${BEAM_SIZE}" "${MODE}" | tee "$LOG"
                ;;
        esac
    done
    BENCH_ELAPSED=$(( SECONDS - BENCH_START ))
    echo ">>> Finished benchmark: $BENCHMARK in $(fmt_hms "$BENCH_ELAPSED") (${BENCH_ELAPSED}s)"
    echo "${BENCHMARK},${BENCH_ELAPSED}" >> "$TIMING_FILE"
done

TOTAL_ELAPSED=$(( SECONDS - TOTAL_START ))
echo ">>> Total time for ${#BENCHMARKS[@]} benchmarks: $(fmt_hms "$TOTAL_ELAPSED") (${TOTAL_ELAPSED}s)"
echo "TOTAL,${TOTAL_ELAPSED}" >> "$TIMING_FILE"

# random: /home/bhirani2/cosmos/deeptuner/ActiveTuner/activetune/systems/halide/logs/run_20260901_005559/model_snapshots/entering_epoch_031/weights_torchscript.pt
# topkfarthest: /home/bhirani2/cosmos/deeptuner/ActiveTuner/activetune/systems/halide/logs/run_20260902_203230/model_snapshots/entering_epoch_034/weights_torchscript.pt
# naiveRandom /home/bhirani2/cosmos/deeptuner/ActiveTuner/activetune/systems/halide/logs/run_20260905_014525/model_snapshots/entering_epoch_034/weights_torchscript.pt


# bash run_pinned_topk_benchmark.sh /home/bhirani2/cosmos/deeptuner/ActiveTuner/activetune/systems/halide/logs/run_20260901_005559/model_snapshots/entering_epoch_031/weights_torchscript.pt /home/bhirani2/cosmos/deeptuner/ActiveTuner/activetune/systems/halide/logs/run_20260902_203230/model_snapshots/entering_epoch_034/weights_torchscript.pt TopkFarthestRandom 5
# bash run_pinned_topk_benchmark.sh /home/bhirani2/cosmos/deeptuner/ActiveTuner/activetune/systems/halide/logs/run_20260901_005559/model_snapshots/entering_epoch_035/weights_torchscript.pt /home/bhirani2/cosmos/deeptuner/ActiveTuner/activetune/systems/halide/logs/run_20260902_203230/model_snapshots/entering_epoch_035/weights_torchscript.pt TopkFarthestRandom 32
# bash run_pinned_topk_benchmark.sh /home/bhirani2/cosmos/deeptuner/ActiveTuner/activetune/systems/halide/logs/run_20260901_005559/model_snapshots/entering_epoch_035/weights_torchscript.pt /home/bhirani2/cosmos/deeptuner/ActiveTuner/activetune/systems/halide/logs/run_20260907_182245/model_snapshots/entering_epoch_035/weights_torchscript.pt FarthestSampling 32
#bash run_pinned_topk_benchmark.sh /home/bhirani2/cosmos/deeptuner/ActiveTuner/activetune/systems/halide/logs/run_20260901_005559/model_snapshots/entering_epoch_035/weights_torchscript.pt /home/bhirani2/cosmos/deeptuner/ActiveTuner/activetune/systems/halide/logs/run_20260908_224719/model_snapshots/entering_epoch_035/weights_torchscript.pt ModelGuided 32
