#!/bin/bash

set -e

BENCHMARK=$1
BENCH_MODE=$2
CUSTOM_TYPE=${3:-}
BEST_WEIGHTS=${4:-}
TOPK_TRIAL=${5:-}
INPUT_DROPOUT=${6:-}
INPUT_BEAM_SIZE=${7:-}
# Names this run's slot in the sample tree. Every (benchmark, mode, trial) gets
# its own directory, so runs never share files and nothing has to be deleted
# between them. Falls back to the mode when the caller doesn't name one.
RUN_LABEL=${8:-${BENCH_MODE}${CUSTOM_TYPE:+_${CUSTOM_TYPE}}}
TRIAL_TAG=trial_${TOPK_TRIAL:-0}

# ====================================================
# Set up environment vars necessary to build generator
# ====================================================
# The following are for Halide installation and changes per user
export HALIDE_ROOT=/home/bhirani2/cosmos/deeptuner/Halide
export HALIDE_INSTALL_ROOT=/home/bhirani2/cosmos/deeptuner/halide-install-all/halide-install-libtorch-mod
# The following are for halide
export HALIDE_BIN=${HALIDE_INSTALL_ROOT}/bin
export AUTOSCHED_TOOLS=${HALIDE_ROOT}/src/autoschedulers/adams2019
export HL_DEBUG_CODEGEN=1
# Default to 1 to use LibTorch cost model. Set to 0 to use original Halide model
export HL_USE_LIBTORCH_COST_MODEL=${HL_USE_LIBTORCH_COST_MODEL:-1}
NUM_THREADS_PER_GENERATED_PROGRAM=28

# =================================================================
# Set up more variables for arguments to compile, bench and retrain
# =================================================================
BASELOC=`pwd`
# No stale-weights sweep is needed here any more: the run directory is unique to
# this (benchmark, mode, trial) and the weights are copied into it fresh below.

#BIN=${BLD_TOP}/${}
PIPELINE="${BENCHMARK}"  # CHANGED: from random_pipeline to benchapp
WEIGHTS_ARCHIVE=${BASELOC}/weights_archive
VALID_CUSTOM_TYPES=("custom0" "adams2019")

if [[ "$BENCH_MODE" == "custom" ]]; then
    if [[ " ${VALID_CUSTOM_TYPES[*]} " == *" ${CUSTOM_TYPE} "* ]] && [[ -f "$BEST_WEIGHTS" ]]; then
        echo "bash: valid custom type '${CUSTOM_TYPE}' and weights file found: ${BEST_WEIGHTS}"
        export HL_USE_LIBTORCH_COST_MODEL=1
        export HL_COST_MODEL_TYPE=custom
        export HL_WEIGHTS_DIR=${BEST_WEIGHTS}
        START_WEIGHTS_FILE=${BEST_WEIGHTS}
        export HL_COST_MODEL_TYPE=custom
        export HL_CUSTOM_MODEL_TYPE=${CUSTOM_TYPE}
        export HL_WEIGHTS_INPUT_FORMAT=torchscript
    else
        echo "bash: ERROR: invalid custom type '${CUSTOM_TYPE}'"
        exit 1
    fi
elif [[ "$BENCH_MODE" == "adams2019Libtorch" ]]; then
	echo "bash: adams2019 libtorch version detected for ${BENCHMARK}"
	export HL_WEIGHTS_DIR=${WEIGHTS_ARCHIVE}/baseline_libtorch.pt
	START_WEIGHTS_FILE=${WEIGHTS_ARCHIVE}/baseline_libtorch.pt
	export HL_COST_MODEL_TYPE=adams2019
	export HL_WEIGHTS_INPUT_FORMAT=archive
elif [[ "$BENCH_MODE" == "adams2019Halide" ]]; then
	echo "bash: adams2019 halide version detected for ${BENCHMARK}"
	export HL_WEIGHTS_DIR=${WEIGHTS_ARCHIVE}/baseline.weights
	START_WEIGHTS_FILE=${WEIGHTS_ARCHIVE}/baseline.weights
	export HL_USE_LIBTORCH_COST_MODEL=0
else 
	echo "Warning: Mode not supported, setting weights to default halide weights"
	START_WEIGHTS_FILE=${WEIGHTS_ARCHIVE}/baseline.weights
	export HL_WEIGHTS_DIR=${WEIGHTS_ARCHIVE}/baseline.weights
	export HL_USE_LIBTORCH_COST_MODEL=0
fi


# Use LibTorch weights if LibTorch is enabled, otherwise use baseline.weights
#if [ "${HL_USE_LIBTORCH_COST_MODEL:-1}" = "1" ]; then
	#if [[ "$BENCH_MODE" == "custom" ]]; then
		#START_WEIGHTS_FILE=${AUTOSCHED_TOOLS}/baseline_custom0.pt
	#else
		#START_WEIGHTS_FILE=${AUTOSCHED_TOOLS}/baseline_libtorch.pt
	#fi
#else
    #START_WEIGHTS_FILE=${AUTOSCHED_TOOLS}/baseline.weights
#fi

# IMPORTANT: Path to your CMake build directory where benchapp was built
# Adjust this to match your actual build location
BENCH_BUILD_DIR=${HALIDE_ROOT}/apps/${BENCHMARK}/build

# Generator and runtime locations from CMake build
GENERATOR=${BENCH_BUILD_DIR}/${BENCHMARK}.generator

if [[ -d "${BENCH_BUILD_DIR}" ]]; then
	if [[ -f "${GENERATOR}" ]]; then
		echo "found generator..."
	else
		echo "build dir exists but generator not found. Compiling..."
        cd ${BENCH_BUILD_DIR}
        cmake .. -DCMAKE_PREFIX_PATH=${HALIDE_INSTALL_ROOT} && make
        if [[ -f "${GENERATOR}" ]]; then
            echo "generator successfully compiled..."
        else
            echo "unable to compile generator, probably because cmake or make failed..."
        fi
    fi
else
	echo "generator does not exist. Compiling..."
	mkdir -p ${BENCH_BUILD_DIR}
	cd ${BENCH_BUILD_DIR}
	cmake .. -DCMAKE_PREFIX_PATH=${HALIDE_INSTALL_ROOT} && make
	if [[ -f "${GENERATOR}" ]]; then
		echo "generator successfully compiled..."
	else
		echo "unable to compile generator, probably because cmake or make failed..."
	fi
fi


# Output directory for samples
BLD_TOP=${BASELOC}/build_benchapp_samples_topk
RUNTIME=${BLD_TOP}/auto_schedule_runtime.a  # Generated on first run

# CHANGED: benchapp specific parameters
# You may need to adjust these based on your benchapp generator's arguments
# One seed per trial means one schedule per trial: every sample in a batch was
# handed the same autoscheduler.random_dropout_seed (=TOPK_TRIAL) and so came
# out byte-identical. Generate the schedule once and re-time it instead.
BATCH_SIZE=1  # Distinct schedules per batch (one per dropout seed, i.e. per trial)
BENCH_REPEATS=5  # Timing repeats of each schedule, to average out measurement noise
NUM_BATCHES=1  # Number of batches to generate

# Lens blur specific generator arguments
# Adjust these based on what your benchapp.cpp accepts
LENS_BLUR_ARGS=""  # Example args - modify as needed

COMPILATION_TIMEOUT=1500s 
BENCHMARKING_TIMEOUT=180s 

# =================
# Utility functions
# =================

# Build a single featurization of the pipeline with a random schedule
make_featurization() {
    D=${1}
    SEED=${2}
    FNAME=${3}
    BATCH_ID=${4}
    EXTRA_GENERATOR_ARGS=${5}
    
    mkdir -p ${D}
    if [ ! -d "${D}" ] || [ ! -w "${D}" ]; then
        echo "ERROR: Cannot create or write to directory ${D}" >&2
        return 1
    fi
    
    # Clear artifacts from any previously benchmarked pipeline in this dir, not
    # just our own: the link step below would otherwise pick up a stale filter
    # and RunGen refuses to run with more than one filter registered.
    rm -f "${D}"/*.a "${D}"/*.h "${D}"/*registration.cpp "${D}"/*.featurization "${D}"/*.sample "${D}"/*.schedule.h

    # According to the Adams2019 paper, we need a 1/20 chance of 
    # acting entirely greedily.
	dropout=${INPUT_DROPOUT}
	beam=${INPUT_BEAM_SIZE}

    echo "Generating schedule for ${D} with seed=${SEED}, dropout=${dropout}, beam=${beam}"

    export HL_PERMIT_FAILED_UNROLL=1
    HL_RANDOM_DROPOUT=${dropout} \
    HL_SEED=${SEED} \
    HL_BEAM_SIZE=${beam} \
    HL_MACHINE_PARAMS=4,24000000,40 \
    HL_PREFETCHING=1 \
    HL_USE_LIBTORCH_COST_MODEL=${HL_USE_LIBTORCH_COST_MODEL:-1} \
    GEN_EXIT=0

	# DEBUGGING =====
	export HL_DEBUG_CODEGEN=1 #${GENERATOR} -g ${PIPELINE} -f ${PIPELINE} \
    #-o /tmp -e static_library,c_header,registration,schedule,featurization target=host 2>&1 | grep "Codegen target" >> "debug.out"
	# ===============
    
    # CHANGED: Modified generator call for benchapp
	echo "using target $TARGET"
    ${TIMEOUT_CMD} -k ${COMPILATION_TIMEOUT} ${COMPILATION_TIMEOUT} \
    ${GENERATOR} -g ${PIPELINE} -o ${D} \
    -e static_library,c_header,registration,schedule,featurization \
    -f ${PIPELINE} target=${TARGET}-no_runtime \
    ${EXTRA_GENERATOR_ARGS} \
	autoscheduler=Adams2019 \
	-p ${AUTOSCHED_BIN}/libautoschedule_adams2019.so \
	autoscheduler.parallelism=${NUM_THREADS_PER_GENERATED_PROGRAM} \
	autoscheduler.beam_size=${beam} \
	autoscheduler.random_dropout=${dropout} \
	autoscheduler.random_dropout_seed=${TOPK_TRIAL} \
	autoscheduler.weights_path=${WEIGHTS} \
    2> ${D}/stderr.txt > ${D}/stdout.txt
    GEN_EXIT=$?
    
    if [ $GEN_EXIT -ne 0 ]; then
        echo "Generator failed with exit code $GEN_EXIT for ${D}" >> ${D}/stderr.txt
        echo "Check ${D}/stderr.txt for details"
        return 1
    fi
    
    A_FILE=$(ls ${D}/*.a 2>/dev/null | head -1)
    REG_FILE=$(ls ${D}/*registration.cpp 2>/dev/null | head -1)
    if [ -z "$A_FILE" ] || [ -z "$REG_FILE" ]; then
        echo "ERROR: Generator did not produce required files (.a or .registration.cpp) in ${D}" >> ${D}/stderr.txt
        echo "Files in ${D}:" >> ${D}/stderr.txt
        ls -la ${D}/ >> ${D}/stderr.txt 2>&1
        return 1
    fi
    
    echo "Compiling benchmark for ${D}..."
    ${CXX_X86} ${CXXFLAGS_X86} \
    -I ${D} -I ${HALIDE_INSTALL_ROOT}/include -I${HALIDE_ROOT}/tools \
    ${HALIDE_INSTALL_ROOT}/share/tools/RunGenMain.cpp ${RUNTIME}\
	-L${HALIDE_INSTALL_ROOT}/lib -lHalide \
	-Wl,-rpath,${HALIDE_INSTALL_ROOT}/lib \
    ${D}/${FNAME}.registration.cpp ${D}/${FNAME}.a -o ${D}/bench ${LDFLAGS_X86} 2>> ${D}/stderr.txt
    COMPILE_EXIT=$?
    
	#rm -f "${D}/${FNAME}.registration.cpp"

    if [ $COMPILE_EXIT -ne 0 ]; then
        echo "Compilation failed with exit code $COMPILE_EXIT for ${D}" >> ${D}/stderr.txt
        echo "Check ${D}/stderr.txt for details"
        return 1
    fi
    
    # Record what the search actually produced, so that two trials landing on
    # the same runtime can be told apart: same hash = the dropout seed changed
    # but the search converged on the same schedule anyway (expected at
    # random_dropout=5, which is the probability of behaving *entirely*
    # greedily over the whole search, not a per-decision drop rate).
    # The sample dirs are wiped between runs, so this has to go to stdout.
    echo "Schedule hash for ${D}: $(md5sum ${D}/${FNAME}.schedule.h | cut -d' ' -f1)"
    grep -E "^Best cost:|^Adams2019.random_dropout_seed:" ${D}/stderr.txt || true

    echo "✓ Successfully generated and compiled ${D}"
}

# run the benchmarking program on the device
run_bench() {
    BIN=${1}
    DEVICE="host"
    mkdir -p ${BIN}/${DEVICE}/
    rm -rf ${BIN}/${DEVICE}/*
    
    echo "Running benchmark for ${BIN}..."
    # HL_NUM_THREADS must be set explicitly. Halide's default is
    # halide_host_cpu_count() -> sysconf(_SC_NPROCESSORS_ONLN), which reports
    # every online CPU and ignores the numactl mask this is pinned under, so
    # the pipeline would spawn a thread pool sized to the whole machine onto
    # our ${NUM_THREADS_PER_GENERATED_PROGRAM} cores. It also has to match
    # autoscheduler.parallelism (the core count the schedule was costed for)
    # and what training measured at.
    HL_NUM_THREADS=${NUM_THREADS_PER_GENERATED_PROGRAM} \
    ${TIMEOUT_CMD} -k ${BENCHMARKING_TIMEOUT} ${BENCHMARKING_TIMEOUT} \
    ${BIN}/bench --name=${PIPELINE} --estimate_all --benchmarks=all 2>&1

    # NB: ${BIN}/bench is deliberately *not* deleted here — benchmark_sample
    # re-runs it BENCH_REPEATS times and removes it once at the end.
}

# Benchmark one sample BENCH_REPEATS times. The schedule is fixed for the whole
# trial, so the repeats measure timing variance only — re-running the generator
# to get them, as this used to, just recompiled the same schedule five times.
benchmark_sample() {
    D=${1}
    S=${2}  # Schedule ID
    P=${3}  # Pipeline ID
    FNAME=${4}

    if [ ! -f ${D}/bench ]; then
        echo "Not benchmarking because compilation failed for ${D}!"
        return 1
    fi

    BEST_R=""
    for ((REP=1;REP<=BENCH_REPEATS;REP++)); do
        sleep 1 # Give CPU clocks a chance to spin back up if we're thermally throttling

        run_bench ${D} | tee ${D}/bench.txt || echo "Benchmarking failed or timed out for ${D}"

        R=$(grep "Benchmark for " ${D}/bench.txt | cut -d' ' -f8)
        if [ -z "$R" ]; then
            echo "ERROR: Could not extract runtime from bench.txt for ${D} (repeat ${REP}/${BENCH_REPEATS})"
            rm -rf ${D}/bench
            return 1
        fi

        # Line format is load-bearing: analyze_benchmarks.py matches
        # /Runtime for .*?: ([\d.]+)/ and checklogs.sh counts '^Runtime for '.
        # The value is seconds despite the old "ms" label; the analyzer scales it.
        echo "Runtime for ${D}: ${R} sec (repeat ${REP}/${BENCH_REPEATS})"

        if [ -z "$BEST_R" ] || awk "BEGIN{exit !($R < $BEST_R)}"; then
            BEST_R=$R
        fi
    done

    rm -rf ${D}/bench

    echo "Best of ${BENCH_REPEATS} repeats for ${D}: ${BEST_R} sec"

    # Add the runtime, pipeline id, and schedule id to the feature file. One
    # schedule, so one .sample; the fastest repeat is the least noise-polluted
    # estimate of what this schedule actually costs.
    ${HALIDE_BIN}/adams2019_featurization_to_sample ${D}/${FNAME}.featurization $BEST_R $P $S ${D}/${FNAME}.sample || echo "featurization_to_sample failed for ${D} (probably because benchmarking failed)"
}


####################
# Main loop begins #
####################

#########################################
# Step 1: Verify benchapp generator exists

echo "======================================================"
echo "Step 1: Checking for benchapp.generator"
echo "======================================================"

# Check if the generator exists
if [ ! -f ${GENERATOR} ]; then
    echo "ERROR: Generator not found at ${GENERATOR}"
    echo ""
    echo "Please build benchapp first using CMake:"
    echo ""
    echo "  cd ${HALIDE_ROOT}/apps/benchapp"
    echo "  mkdir -p build && cd build"
    echo "  cmake .. -DCMAKE_PREFIX_PATH=${HALIDE_INSTALL_ROOT}"
    echo "  make benchapp.generator"
    echo ""
    echo "This will create: build/benchapp.generator"
    echo ""
    echo "Then update BENCH_BUILD_DIR in this script to point to that build directory."
    exit 1
fi

echo "✓ Generator found: ${GENERATOR}"

# Verify it's executable
if [ ! -x ${GENERATOR} ]; then
    echo "ERROR: Generator exists but is not executable"
    echo "Run: chmod +x ${GENERATOR}"
    exit 1
fi

# Test the generator
#echo "Testing generator..."
#${GENERATOR} --help > /dev/null 2>&1
#if [ $? -ne 0 ]; then
    #echo "ERROR: Generator does not run correctly"
    #echo "Try running: ${GENERATOR} --help"
    #exit 1
#fi

#echo "✓ Generator is working"
#echo "✓ Runtime: ${RUNTIME}"

SAMPLES=${BLD_TOP}/samples/${BENCHMARK}/${RUN_LABEL}/${TRIAL_TAG}
mkdir -p ${SAMPLES}
echo "Run directory: ${SAMPLES}"

# Set weights path based on format
if [ "${HL_USE_LIBTORCH_COST_MODEL:-1}" = "1" ]; then
    WEIGHTS=${SAMPLES}/updated.pt
else
    WEIGHTS=${SAMPLES}/updated.weights
fi

# Copy the weights in fresh on every run. This used to reuse whatever ${WEIGHTS}
# already sat in the shared samples directory, which was only safe because the
# caller wiped that directory between runs. Now that runs keep their
# directories, reuse would mean a re-run of a (benchmark, mode, trial) starting
# from its own previous copy instead of from the source file, so the copy is
# unconditional and the source is the single point of truth.
if [[ ! -f ${START_WEIGHTS_FILE} ]]; then
    echo "ERROR: weights file not found: ${START_WEIGHTS_FILE}" >&2
    echo "Refusing to run: the cost model would silently fall back to random weights" >&2
    exit 1
fi

cp -f ${START_WEIGHTS_FILE} ${WEIGHTS}

# Verify the copy so a truncated or failed cp can't pass for a real set of
# weights and quietly produce a run that means nothing.
SRC_SUM=$(md5sum ${START_WEIGHTS_FILE} | cut -d' ' -f1)
DST_SUM=$(md5sum ${WEIGHTS} | cut -d' ' -f1)
if [[ "${SRC_SUM}" != "${DST_SUM}" ]]; then
    echo "ERROR: weights copy mismatch for ${WEIGHTS}" >&2
    echo "  source ${START_WEIGHTS_FILE} md5 ${SRC_SUM}" >&2
    echo "  copy   ${WEIGHTS} md5 ${DST_SUM}" >&2
    exit 1
fi

# The path the generator is actually handed. Set it here, once, rather than
# leaving make_featurization to rebind it as a side effect of an env-assignment
# block, so there is one place that decides which weights this run uses.
export HL_WEIGHTS_DIR=${WEIGHTS}

# Provenance for the run, both in the log and left in the run directory: which
# file these numbers came from, and what it hashed to.
{
    echo "benchmark: ${BENCHMARK}"
    echo "run_label: ${RUN_LABEL}"
    echo "trial:     ${TOPK_TRIAL}"
    echo "source:    ${START_WEIGHTS_FILE}"
    echo "md5:       ${SRC_SUM}"
} > ${SAMPLES}/weights_source.txt

# Line format is load-bearing: checkweights.sh below and any audit of the logs
# match on this prefix.
echo "Weights in use: ${WEIGHTS} (md5 ${SRC_SUM}, from ${START_WEIGHTS_FILE})"

TIMEOUT_CMD="timeout"
if [ $(uname -s) = "Darwin" ] && ! which $TIMEOUT_CMD 2>&1 >/dev/null; then
    TIMEOUT_CMD="gtimeout"
    if ! which $TIMEOUT_CMD 2>&1 >/dev/null; then
        echo "Can't find the command 'gtimeout'. Run 'brew install coreutils' to install it."
        exit 1
    fi
fi

####################################################
# Step 2: Generate and benchmark benchapp schedules

CXX_X86=clang++
CXXFLAGS_X86="-std=c++17 -DHALIDE_NO_PNG -DHALIDE_NO_JPEG"
LDFLAGS_X86="-lpthread -ldl -fPIE -pie"
#TARGET="host"
#TARGET="x86-64-linux-avx-avx2-avx512f-avx512bw-avx512dq-avx512cd-avx512vl-f16c-fma-sse41"
TARGET="x86-64-linux-avx-avx2-avx512-f16c-fma-sse41"

# Generate standalone Halide runtime if it doesn't exist
if [ ! -f ${RUNTIME} ]; then
    echo "Generating Halide runtime..."
    mkdir -p ${BLD_TOP}
    ${GENERATOR} -r auto_schedule_runtime -o ${BLD_TOP} target=${TARGET}
    echo "✓ Generated runtime: ${RUNTIME}"
fi

AUTOSCHED_BIN=${HALIDE_INSTALL_ROOT}/lib

# Batch numbering is per run directory now, not global. A first run starts at
# batch_1; re-running the same (benchmark, mode, trial) appends a new batch
# beside the old one instead of overwriting it, so nothing is lost.
FIRST=$(ls -d ${SAMPLES}/batch_* 2>/dev/null | sed -e "s|.*/batch_||;s|_.*||" | sort -n | tail -n1)
if [[ -n "${FIRST}" ]]; then
	echo "Found existing batches in ${SAMPLES} (last: batch_${FIRST})"
else
    FIRST="0";
	echo "Did not find existing batches in ${SAMPLES}"
fi


if [ $(uname -s) = "Darwin" ]; then
    LOCAL_CORES=`sysctl -n hw.ncpu`
else
    LOCAL_CORES=`nproc`
fi
echo "Local number of cores detected as ${LOCAL_CORES}"

OFFSET=0

echo ""
echo "======================================================"
echo "Step 2: Generating and benchmarking benchapp schedules"
echo "======================================================"
echo "Batch size: ${BATCH_SIZE} schedules per batch"
echo "Timing repeats per schedule: ${BENCH_REPEATS}"
echo "Number of batches: ${NUM_BATCHES}"
echo "Generator args: ${LENS_BLUR_ARGS}"
echo ""

for ((BATCH_ID=$((FIRST+OFFSET+1));BATCH_ID<$((FIRST+OFFSET+1+NUM_BATCHES));BATCH_ID++)); do

    echo ""
    echo "------------------------------------------------------"
    echo "Processing BATCH ${BATCH_ID}"
    echo "------------------------------------------------------"

    # Track time
    COMPILE_SEC=0
    RUN_SEC=0

    # 2a & 2b: Generate and compile samples
    echo "[BATCH $BATCH_ID] Generating and compiling ${BATCH_SIZE} schedules..."

    SECONDS=0
    DIR=${SAMPLES}/batch_${BATCH_ID}

    # Copy the weights being used
    mkdir -p ${DIR}/
    if [[ -f ${WEIGHTS} ]]; then
        if [ "${HL_USE_LIBTORCH_COST_MODEL:-1}" = "1" ]; then
            cp ${WEIGHTS} ${DIR}/used.weights.pt
        else
            cp ${WEIGHTS} ${DIR}/used.weights
        fi
    fi

    echo "${LENS_BLUR_ARGS}" > ${DIR}/generator_args.txt

    # Compile in parallel
    echo -n "Compiling ${BATCH_SIZE} samples: "
    for ((SAMPLE_ID=0;SAMPLE_ID<${BATCH_SIZE};SAMPLE_ID++)); do
        while [[ 1 ]]; do
            RUNNING=$(jobs -r | wc -l)
            if [[ ${RUNNING} -ge ${LOCAL_CORES} ]]; then
                sleep 1
            else
                break
            fi
        done

        # Sample id only. This is NOT the autoscheduler seed: make_featurization
        # passes autoscheduler.random_dropout_seed=${TOPK_TRIAL}, so the seed
        # varies per trial, not per sample.
        S=$((BATCH_ID * 10000 + SAMPLE_ID + 1))
        FNAME=${PIPELINE}
        make_featurization "${DIR}/${SAMPLE_ID}" $S $FNAME $BATCH_ID "$LENS_BLUR_ARGS" &
        echo -n "."
    done
    wait
    echo " done."

    COMPILE_SEC=${SECONDS}

    # 2c: Benchmark each sample serially
    echo "[BATCH $BATCH_ID] Benchmarking ${BATCH_SIZE} schedules x ${BENCH_REPEATS} repeats..."

    SECONDS=0
    SUCCESSFUL=0
    FAILED=0

    for ((SAMPLE_ID=0;SAMPLE_ID<${BATCH_SIZE};SAMPLE_ID++)); do
        S=$(printf "%04d%04d" $BATCH_ID $SAMPLE_ID)
        FNAME=${PIPELINE}

        if benchmark_sample "${DIR}/${SAMPLE_ID}" $S $BATCH_ID $FNAME; then
            SUCCESSFUL=$((SUCCESSFUL + 1))
        else
            FAILED=$((FAILED + 1))
        fi
    done

    RUN_SEC=${SECONDS}

    echo ""
    echo "[BATCH ${BATCH_ID}] Summary:"
    echo "  Compilation time: ${COMPILE_SEC} seconds"
    echo "  Benchmarking time: ${RUN_SEC} seconds"
    echo "  Successful samples: ${SUCCESSFUL}/${BATCH_SIZE} (x ${BENCH_REPEATS} timing repeats each)"
    echo "  Failed samples: ${FAILED}/${BATCH_SIZE}"
    echo ""

    # List the generated .sample files
    echo "[BATCH ${BATCH_ID}] Generated .sample files:"
    find ${DIR} -name "*.sample" -type f | sort
    echo ""

done

echo ""
echo "======================================================"
echo "All batches complete!"
echo "======================================================"
echo ""
echo "Sample files are in: ${SAMPLES}/"
echo ""
echo "To train your cost model with these samples:"
echo "  find ${SAMPLES} -name '*.sample' | \\"
echo "  ${HALIDE_BIN}/adams2019_retrain_cost_model \\"
echo "    --epochs 30 \\"
echo "    --rates '0.001 0.0005 0.00025' \\"
echo "    --initial_weights ${WEIGHTS} \\"
echo "    --weights_out ${SAMPLES}/retrained.pt \\"
echo "    --num_cores ${LOCAL_CORES}"
echo ""
