#!/usr/bin/env bash
#set -o pipefail
set -e
BEST_WEIGHTS_RANDOM=$1
BEST_WEIGHTS_STRATEGY=$2
STRATEGY_NAME=$3
BENCH_BUDGET=$4

BASELOC=`pwd`
WEIGHTS_ARCHIVE=${BASELOC}/weights_archive
HALIDE_OG_WEIGHTS_FILE=${WEIGHTS_ARCHIVE}/baseline.weights
NAIVE_RANDOM_WEIGHTS_FILE="/home/bhirani2/cosmos/deeptuner/ActiveTuner/activetune/systems/halide/logs/run_20260905_014525/model_snapshots/entering_epoch_035/weights_torchscript.pt"

BENCHMARKS=("stencil_chain" "interpolate" "camera_pipe" "hist" "lens_blur" "bilateral_grid" "harris" "conv_layer" "iir_blur" "bgu" "unsharp" "depthwise_separable_conv" "nl_means" "max_filter" "local_laplacian")  # add yours
#BENCHMARKS=("stencil_chain" "interpolate" "camera_pipe" "lens_blur" "bilateral_grid" "harris" "conv_layer" "iir_blur" "bgu" "unsharp" "depthwise_separable_conv" "nl_means" "max_filter" "local_laplacian")  # add yours
#BENCHMARKS=("lens_blur" "interpolate" "camera_pipe" "local_laplacian")  # add yours
#BENCHMARKS=("interpolate" "camera_pipe" "local_laplacian")  # add yours
#BENCHMARKS=("hist")  # add yours

RESULT_DIR="./results_benchapp_topk"
mkdir -p "$RESULT_DIR"
TIMING_FILE="$RESULT_DIR/benchmark_timings.csv"
echo "benchmark,seconds" > "$TIMING_FILE"

# hh:mm:ss for a count of seconds
fmt_hms() {
    printf '%02d:%02d:%02d' $(($1/3600)) $(($1%3600/60)) $(($1%60))
}

TOTAL_START=$SECONDS
for BENCHMARK in "${BENCHMARKS[@]}"; do
    echo ">>> Running benchmark: $BENCHMARK"
    BENCH_START=$SECONDS
    # for each trial, we importance sample a schedule for each strategy. The run_benchapp_samples_topk script
    # samples using random_dropout seed = trial 5 times so that we get a reliable benchmark number we can 
    # average over using the python script later.
    for ((trial=1; trial<=BENCH_BUDGET; trial++)); do
        DROPOUT=5
        BEAM_SIZE=1
        if [ "${trial}" -eq 1 ]; then
            DROPOUT=100
            BEAM_SIZE=32
        fi
        # No wipe between runs: run_benchapp_samples_topk.sh gives every
        # (benchmark, mode, trial) its own directory under
        # build_benchapp_samples_topk/samples/ and copies the weights in fresh,
        # so runs can't see each other's files. The mode name is passed through
        # as the last argument so the sample tree is named the same way the logs
        # are.
        #MODE=customAdams2019Random
        #bash run_benchapp_samples_topk.sh "$BENCHMARK" custom adams2019  "${BEST_WEIGHTS_RANDOM}"  ${trial} "${DROPOUT}" "${BEAM_SIZE}" "${MODE}" | tee "$RESULT_DIR/${BENCHMARK}_${MODE}_trial${trial}.log"

        MODE=customAdams2019${STRATEGY_NAME}
        bash run_benchapp_samples_topk.sh "$BENCHMARK" custom adams2019  "${BEST_WEIGHTS_STRATEGY}"  ${trial} "${DROPOUT}" "${BEAM_SIZE}" "${MODE}" | tee "$RESULT_DIR/${BENCHMARK}_${MODE}_trial${trial}.log"

        #MODE=halideAdams2019
        #bash run_benchapp_samples_topk.sh "$BENCHMARK" adams2019Halide adams2019Halide "${HALIDE_OG_WEIGHTS_FILE}" "${trial}" "${DROPOUT}" "${BEAM_SIZE}" "${MODE}" | tee "$RESULT_DIR/${BENCHMARK}_${MODE}_trial${trial}.log"

        #MODE=customAdams2019Naive
        #bash run_benchapp_samples_topk.sh "$BENCHMARK" custom adams2019  "${NAIVE_RANDOM_WEIGHTS_FILE}" "${trial}" "${DROPOUT}" "${BEAM_SIZE}" "${MODE}" | tee "$RESULT_DIR/${BENCHMARK}_${MODE}_trial${trial}.log"

        #MODE=manual
        #bash run_benchapp_baseline.sh "$BENCHMARK" manual "${trial}" "${MODE}" | tee "$RESULT_DIR/${BENCHMARK}_manual_trial${trial}.log" 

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
