RANDOM_WEIGHTS=$1
STRATEGY_WEIGHTS=$2
STRATEGY_NAME=$3

CPU_LIST=$(lscpu -e=CPU,CORE,NODE | \
    awk '$3 == 0 {print $1}' | \
    head -n 28 | \
    paste -sd,)

echo "$CPU_LIST"

numactl --physcpubind="$CPU_LIST" --membind=0 bash generate_test_distribution.sh ${RANDOM_WEIGHTS} ${STRATEGY_WEIGHTS} ${STRATEGY_NAME}
