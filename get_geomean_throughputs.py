#!/usr/bin/env python3

import argparse
import math
import re

import pandas as pd

# Columns of the top-k runtime table are named "<mode>@top<k>"; anything
# without that suffix is a plain per-mode runtime column (the old table
# format), which is treated as a single unnamed cut.
CUT_COLUMN_RE = re.compile(r"^(?P<mode>.+)@top(?P<k>\d+)$")

# Rows the analysis script appends as summaries, not benchmarks.
SUMMARY_ROWS = ("geomean", "geomean_relative")

# Never a strategy: the benchmark name, and the hand-written schedule.
NON_STRATEGY_COLUMNS = ("Benchmark")


def geometric_mean(values):
    """Compute geometric mean, ignoring NaN values."""
    values = [x for x in values if pd.notna(x)]

    if not values:
        return float("nan")

    return math.exp(sum(math.log(x) for x in values) / len(values))


def split_cuts(df):
    """Group the runtime columns by top-k cut.

    Returns a list of (cut_label, {mode: column_name}) pairs, ordered by k.
    A table without any "@top<k>" columns yields a single group labelled
    "all", so the old single-runtime tables keep working.
    """
    cuts = {}
    for col in df.columns:
        if col in NON_STRATEGY_COLUMNS:
            continue

        match = CUT_COLUMN_RE.match(col)
        if match is None:
            k, mode = None, col
        else:
            k, mode = int(match.group("k")), match.group("mode")

        # if mode == "manual":
            # continue

        cuts.setdefault(k, {})[mode] = col

    ordered = sorted(cuts.items(), key=lambda kv: (kv[0] is None, kv[0]))
    return [
        ("all" if k is None else f"top{k}", modes)
        for k, modes in ordered
    ]


def compute_relative_throughput(df, modes, reference_strategy=None):
    """Relative throughput of every mode within one cut.

    Throughput is proportional to 1 / runtime, so the relative throughput of a
    mode is reference_runtime / mode_runtime: 1.0 for the reference itself and
    below 1.0 for anything slower.
    """
    columns = [modes[mode] for mode in modes]

    if reference_strategy is None:
        best_runtime = df[columns].min(axis=1, skipna=True)
    else:
        if reference_strategy not in modes:
            raise ValueError(
                f"Reference strategy '{reference_strategy}' not found "
                f"among modes {sorted(modes)}."
            )

        best_runtime = df[modes[reference_strategy]]

    relative = pd.DataFrame()
    relative["Benchmark"] = df["Benchmark"]

    for mode, column in modes.items():
        relative[mode] = best_runtime / df[column]

    return relative


def main():
    parser = argparse.ArgumentParser(
        description=(
            "Compute relative throughput and geometric means, separately "
            "for every top-k cut present in the runtime table."
        )
    )
    parser.add_argument(
        "csv",
        help="Input CSV file (e.g. analysis_results_benchapp/runtime_topk_table.csv)"
    )
    parser.add_argument(
        "--output",
        "-o",
        help="Optional output CSV for per-benchmark relative throughputs"
    )

    parser.add_argument(
            "--reference-strategy",
            "-r",
            default=None,
            help=(
                "Strategy whose runtime should be used as the reference"
                "for calculating relative throughput. Default is "
                "the minimum runtime among all strategies. The reference "
                "is taken within each cut, i.e. the top-k reference "
                "runtime is used for the top-k throughputs."
                )
            )

    args = parser.parse_args()

    df = pd.read_csv(args.csv)
    df = df[~df["Benchmark"].isin(SUMMARY_ROWS)].reset_index(drop=True)

    cuts = split_cuts(df)
    if not cuts:
        raise ValueError("No strategy columns found in the input table.")

    if args.reference_strategy is None:
        print("reference is None, using minimum of all strategies")
    else:
        print("reference strategy is ", args.reference_strategy)

    # mode -> {cut_label: geometric mean relative throughput}
    geometric_means = {}
    # The per-benchmark numbers, laid out like the input table.
    combined = pd.DataFrame({"Benchmark": df["Benchmark"]})

    for cut_label, modes in cuts:
        relative = compute_relative_throughput(
            df, modes, reference_strategy=args.reference_strategy
        )

        print(f"\nRelative throughput by benchmark ({cut_label}):")
        print(relative.to_string(index=False))

        for mode in modes:
            geometric_means.setdefault(mode, {})[cut_label] = geometric_mean(
                relative[mode]
            )
            column = mode if cut_label == "all" else f"{mode}@{cut_label}"
            combined[column] = relative[mode]

    cut_labels = [label for label, _ in cuts]

    print("\nGeometric mean relative throughput:")
    name_width = max(len(mode) for mode in geometric_means)
    cell_width = max(max(len(label) for label in cut_labels), 8)
    header = " " * name_width + "".join(
        f"  {label:>{cell_width}}" for label in cut_labels
    )
    print(header)
    for mode, per_cut in geometric_means.items():
        cells = "".join(
            f"  {per_cut.get(label, float('nan')):>{cell_width}.6f}"
            for label in cut_labels
        )
        print(f"{mode:<{name_width}}{cells}")

    if args.output:
        summary = {"Benchmark": "geomean"}
        for mode, per_cut in geometric_means.items():
            for label, value in per_cut.items():
                column = mode if label == "all" else f"{mode}@{label}"
                summary[column] = value

        out = pd.concat(
            [combined, pd.DataFrame([summary])], ignore_index=True
        )
        out.to_csv(args.output, index=False)
        print(f"\nWrote relative throughputs to {args.output}")


if __name__ == "__main__":
    main()
