import re
import numpy as np
import matplotlib.pyplot as plt
from pathlib import Path
import csv

RESULT_DIR = Path("results_benchapp_topk")
# MODES = ["halideAdams2019", "customAdams2019Random", "customAdams2019TopkFarthest", "customAdams2019TopkFarthestRandom"]
MODES = ["manual", "halideAdams2019", "customAdams2019Random", "customAdams2019TopkFarthestRandom", "customAdams2019FarthestSampling", "customAdams2019Naive", "customAdams2019ModelGuided"]

# Best-of-K search budgets to report. top-K keeps the fastest trial among
# trials 1..K, so top1 is a single-run budget and larger K is a best-of-K one.
# A cut is reported only if the logs actually reach it; if the highest trial
# number present is not one of these, it is appended so no trial goes unread
# (5 trials -> top1, top5; 7 -> top1, top5, top7; 3 -> top1, top3).
TOP_K_CUTS = (1, 5, 10)

# Which cut the plots and the single-value tables use. None = the widest
# applicable cut, i.e. the historical behaviour of taking the min over every
# trial present.
PLOT_CUT = None

RUNTIME_RE = re.compile(r"Runtime for .*?: ([\d.]+)")
COMPILE_RE = re.compile(r"Compilation time: (\d+)")
BENCH_RE = re.compile(r"Benchmarking time: (\d+)")

def parse_log(filepath):
    """Return list of runtimes (converted from sec → ms)."""
    with open(filepath) as f:
        text = f.read()
    runtimes = [float(x) * 1000 for x in RUNTIME_RE.findall(text)]
    compile_times = [float(x) for x in COMPILE_RE.findall(text)]
    bench_times = [float(x) for x in BENCH_RE.findall(text)]

    total_compile = np.sum(compile_times)
    total_bench = np.sum(bench_times)

    return runtimes, total_compile, total_bench

TRIAL_RE = re.compile(r"^trial(\d+)$", re.IGNORECASE)

def split_log_name(stem):
    """Split a log file stem into (benchmark, mode, trial).

    Accepts both "<bench>_<mode>.log" and "<bench>_<mode>_trial<N>.log";
    trial is None for the former.
    """
    parts = stem.split("_")
    trial = None
    m = TRIAL_RE.match(parts[-1])
    if m is not None and len(parts) > 2:
        trial = int(m.group(1))
        parts = parts[:-1]
    bench = "_".join(parts[:-1])
    mode = parts[-1]
    return bench, mode, trial

def _fmt(v):
    """Render one table cell: 3dp for floats, NaN as '-', everything else str."""
    if isinstance(v, (float, np.floating)):
        return "-" if np.isnan(v) else f"{v:.3f}"
    return str(v)


def _print_table(title, header, rows):
    print(f"\n{title}")
    table = [[str(c) for c in header]] + [[_fmt(c) for c in r] for r in rows]
    widths = [max(len(r[i]) for r in table) for i in range(len(header))]
    fmt = "  ".join(f"{{:<{w}}}" for w in widths)
    for r in table:
        print(fmt.format(*r))


def _write_csv(filename, header, rows):
    path = Path("analysis_results_benchapp") / filename
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "w", newline="") as f:
        writer = csv.writer(f)
        writer.writerow(header)
        writer.writerows(rows)
    return path


def _cut_stats(mode_trials, k):
    """Best-of-K: the minimum-mean trial among trials 1..k, or None if empty.

    Alongside the winning trial's own stats it carries the cost of *earning*
    it — compile and bench seconds summed over every trial the cut considered,
    not just the one that won — since a best-of-K number is only meaningful
    against the budget it took.
    """
    eligible = [t for t in mode_trials if t["trial_num"] <= k]
    if not eligible:
        return None
    best = min(eligible, key=lambda s: s["mean"])
    return {
        **best,
        "cut": k,
        "n_considered": len(eligible),
        "compile_total": float(np.sum([t["compile_time"] for t in eligible])),
        "bench_total": float(np.sum([t["bench_time"] for t in eligible])),
    }


def collect_data():
    """Collect runtime stats per benchmark and mode.

    Returns (data, cuts). A (benchmark, mode) pair may have several trial logs;
    each trial's runtimes are averaged, and data[bench][mode]["cuts"][k] holds
    the best-of-k result for every applicable k. The top level of
    data[bench][mode] mirrors the cut named by PLOT_CUT so the plots and the
    single-value tables keep working unchanged.
    """
    trials = {}
    for log_file in RESULT_DIR.glob("*.log"):
        bench, mode, trial = split_log_name(log_file.stem)
        if mode not in MODES:
            continue
        runtimes, compile_time, bench_time = parse_log(log_file)
        if not runtimes:
            continue
        trials.setdefault(bench, {}).setdefault(mode, []).append({
            "mean": np.mean(runtimes),
            "std": np.std(runtimes),
            "count": len(runtimes),
            "compile_time": compile_time,
            "bench_time": bench_time,
            "trial": trial,
            # An un-numbered "<bench>_<mode>.log" is the only run there is,
            # so it counts as trial 1 and lands in every cut.
            "trial_num": 1 if trial is None else trial,
        })

    max_trial = max(
        (t["trial_num"] for modes in trials.values()
         for ts in modes.values() for t in ts),
        default=1,
    )
    cuts = [k for k in TOP_K_CUTS if k <= max_trial]
    if max_trial not in cuts:
        cuts.append(max_trial)
    cuts = tuple(sorted(cuts))

    plot_k = max_trial if PLOT_CUT is None else PLOT_CUT

    data = {}
    for bench, modes in trials.items():
        for mode, mode_trials in modes.items():
            mode_trials.sort(key=lambda s: s["trial_num"])
            per_cut = {k: _cut_stats(mode_trials, k) for k in cuts}
            per_cut = {k: v for k, v in per_cut.items() if v is not None}
            headline = _cut_stats(mode_trials, plot_k) or _cut_stats(mode_trials, max_trial)
            data.setdefault(bench, {})[mode] = {
                **headline,
                "n_trials": len(mode_trials),
                "trials": mode_trials,
                "cuts": per_cut,
            }
    return data, cuts

def normalize_data_to_max(data):
    """Normalize each benchmark’s runtimes relative to its slowest (max) mean runtime."""
    norm_data = {}
    for bench, modes in data.items():
        vals = [v["mean"] for v in modes.values() if not np.isnan(v["mean"])]
        compile_times = [v["compile_time"] for v in modes.values() if not np.isnan(v["compile_time"])]
        bench_times = [v["bench_time"] for v in modes.values() if not np.isnan(v["bench_time"])]

        if not vals:
            continue
        max_val = max(vals)
        max_c = max(compile_times)
        max_b = max(bench_times)
        norm_data[bench] = {
            m: {
                "mean": v["mean"] / max_val,
                "std": v["std"] / max_val,
                "count": v["count"],
                "compile_time": v["compile_time"]/max_c,
                "bench_time": v["bench_time"]/max_b,
            }
            for m, v in modes.items()
        }
    return norm_data

def generate_trial_table(data, cuts):
    """Report every (benchmark, strategy, trial) runtime, before any cut is taken.

    The last column names the cuts each trial wins, so it is visible at a
    glance whether top1 and top5 rest on the same trial (they do whenever
    trial 1 happens to be the fastest of the five).
    """
    header = [
        "Benchmark", "Strategy", "Trial", "Avg Runtime (ms)", "Std (ms)",
        "Samples", "Compile Time (s)", "Bench Time (s)", "Best@",
    ]
    rows = []
    for bench in sorted(data.keys()):
        for mode in MODES:
            stats = data[bench].get(mode)
            if stats is None:
                continue
            winners = {}
            for k in cuts:
                c = stats["cuts"].get(k)
                if c is not None:
                    winners.setdefault(c["trial_num"], []).append(f"top{k}")
            for t in stats["trials"]:
                rows.append([
                    bench,
                    mode,
                    "-" if t["trial"] is None else t["trial"],
                    t["mean"],
                    t["std"],
                    t["count"],
                    t["compile_time"],
                    t["bench_time"],
                    ",".join(winners.get(t["trial_num"], [])),
                ])

    _write_csv("runtime_trials_table.csv", header, rows)
    _print_table(
        "=== Per-Trial Runtime Table (ms, Best@ = cuts this trial wins) ===",
        header, rows,
    )


def generate_topk_tables(data, cuts):
    """Report the best-of-K runtime for every applicable K.

    Two views of the same numbers: a long table carrying which trial won each
    cut and what the cut cost to run, and a wide table laid out for reading
    strategies against each other, with a geometric mean across benchmarks.
    """
    benchmarks = sorted(data.keys())

    long_header = [
        "Benchmark", "Strategy", "Cut", "Best Runtime (ms)", "Std (ms)",
        "Samples", "Winning Trial", "Trials Considered",
        "Compile Total (s)", "Bench Total (s)",
    ]
    long_rows = []
    for bench in benchmarks:
        for mode in MODES:
            stats = data[bench].get(mode)
            if stats is None:
                continue
            for k in cuts:
                c = stats["cuts"].get(k)
                if c is None:
                    continue
                long_rows.append([
                    bench, mode, f"top{k}",
                    c["mean"], c["std"], c["count"],
                    c["trial_num"], c["n_considered"],
                    c["compile_total"], c["bench_total"],
                ])

    _write_csv("runtime_topk_long.csv", long_header, long_rows)
    _print_table("=== Top-K Runtime Detail (ms) ===", long_header, long_rows)

    wide_header = ["Benchmark"] + [f"{m}@top{k}" for m in MODES for k in cuts]
    wide_rows = []
    for bench in benchmarks:
        row = [bench]
        for mode in MODES:
            for k in cuts:
                stats = data[bench].get(mode) or {}
                c = stats.get("cuts", {}).get(k)
                row.append(c["mean"] if c is not None else np.nan)
        wide_rows.append(row)

    # Geometric mean, because these are runtimes compared as ratios and one
    # slow benchmark should not decide the summary.
    geo = ["geomean"]
    for col in range(1, len(wide_header)):
        vals = [r[col] for r in wide_rows
                if isinstance(r[col], (float, np.floating))
                and not np.isnan(r[col]) and r[col] > 0]
        geo.append(float(np.exp(np.mean(np.log(vals)))) if vals else np.nan)
    wide_rows.append(geo)

    _write_csv("runtime_topk_table.csv", wide_header, wide_rows)
    _print_table("=== Top-K Runtime Table (ms) ===", wide_header, wide_rows)

def generate_tables(data):
    """Generate tables of un-normalized values for runtimes, compile time, and bench time."""
    benchmarks = sorted(data.keys())

    runtime_rows = []
    compile_rows = []
    bench_rows = []

    header = ["Benchmark"] + MODES

    for bench in benchmarks:
        runtime_row = [bench]
        compile_row = [bench]
        bench_row = [bench]

        for mode in MODES:
            stats = data[bench].get(mode, {})
            runtime_row.append(stats.get("mean", np.nan))
            compile_row.append(stats.get("compile_time", np.nan))
            bench_row.append(stats.get("bench_time", np.nan))

        runtime_rows.append(runtime_row)
        compile_rows.append(compile_row)
        bench_rows.append(bench_row)

    tables = {
        "runtime_table.csv": runtime_rows,
        "compile_table.csv": compile_rows,
        "bench_table.csv": bench_rows,
    }

    for filename, rows in tables.items():
        path = Path("analysis_results_benchapp") / filename
        with open(path, "w", newline="") as f:
            writer = csv.writer(f)
            writer.writerow(header)
            writer.writerows(rows)

    # Also print nicely in terminal
    print("\n=== Runtime Table (ms) ===")
    print(header)
    for r in runtime_rows:
        print(r)

    print("\n=== Compile Time Table (s) ===")
    print(header)
    for r in compile_rows:
        print(r)

    print("\n=== Benchmark Time Table (s) ===")
    print(header)
    for r in bench_rows:
        print(r)

def plot_runtimes(data, normalized=False):
    """Plot grouped bar chart with error bars for std deviation."""
    benchmarks = sorted(data.keys())
    x = np.arange(len(benchmarks))

    fig, ax = plt.subplots(figsize=(10, 6))
    # colors = ["#f5c518", "#1d3557", "#2a9d8f"]
    colors = ["#f5c518", "#2a9d8f", "#abcdef", "#bb8899", "#88cc77", "#1d3557", "#4d3855"]
    n_modes = len(MODES)
    group_width = 0.8          # total width reserved for one benchmark group
    width = group_width/n_modes
    # bar_width = group_width / n_modes

    for i, mode in enumerate(MODES):
        offset = (i - (n_modes - 1) / 2) * width
        means = [data[b].get(mode, {}).get("mean", np.nan) for b in benchmarks]
        stds = [data[b].get(mode, {}).get("std", 0) for b in benchmarks]
        ax.bar(
            x + offset,
            means,
            width,
            label=mode,
            color=colors[i],
            yerr=stds,
            capsize=5,
            alpha=0.9,
        )

    ylabel = "Runtime (normalized to max = 1)" if normalized else "Average Runtime (ms)"
    title = "Benchmark Runtime Comparison" + (" (Normalized to Max)" if normalized else "")
    ax.set_ylabel(ylabel)
    ax.set_title(title)
    ax.set_xticks(x)
    ax.set_xticklabels(benchmarks, rotation=20, ha="right")
    ax.legend()
    ax.grid(axis="y", linestyle="--", alpha=0.6)

    plt.tight_layout()
    suffix = "_normalized_max" if normalized else ""
    plt.savefig(f"analysis_results_benchapp/avg_runtime{suffix}.png", dpi=200)
    # plt.show()

def plot_compile_times(data, normalized=False):
    """Plot grouped bar chart with error bars for std deviation."""
    benchmarks = sorted(data.keys())
    x = np.arange(len(benchmarks))

    fig, ax = plt.subplots(figsize=(10, 6))
    colors = ["#f5c518", "#2a9d8f", "#abcdef", "#bb8899", "#88cc77", "#1d3557", "#4d3855"]
    # colors = ["#f5c518", "#1d3557", "#2a9d8f", "#abcdef", "#bb8899"]

    n_modes = len(MODES)
    group_width = 0.8          # total width reserved for one benchmark group
    width = group_width/n_modes 

    for i, mode in enumerate(MODES):
        offset = (i - (n_modes - 1) / 2) * width
        compile_times = [data[b].get(mode, {}).get("compile_time", np.nan) for b in benchmarks]
        # stds = [data[b].get(mode, {}).get("std", 0) for b in benchmarks]
        ax.bar(
            x + offset,
            compile_times,
            width,
            label=mode,
            color=colors[i],
            capsize=5,
            alpha=0.9,
        )

    ylabel = "Total Compilation times (normalized to max = 1)" if normalized else "Total Compile time (s)"
    title = "Benchmark Compile Time Comparison" + (" (Normalized to Max)" if normalized else "")
    ax.set_ylabel(ylabel)
    ax.set_title(title)
    ax.set_xticks(x)
    ax.set_xticklabels(benchmarks, rotation=20, ha="right")
    ax.legend()
    ax.grid(axis="y", linestyle="--", alpha=0.6)

    plt.tight_layout()
    suffix = "_normalized_max" if normalized else ""
    plt.savefig(f"analysis_results_benchapp/total_compile{suffix}.png", dpi=200)
    # plt.show()

def plot_bench_times(data, normalized=False):
    """Plot grouped bar chart with error bars for std deviation."""
    benchmarks = sorted(data.keys())
    x = np.arange(len(benchmarks))

    fig, ax = plt.subplots(figsize=(10, 6))
    # colors = ["#f5c518", "#1d3557", "#2a9d8f"]
    # colors = ["#f5c518", "#1d3557", "#2a9d8f", "#abcdef", "#bb8899"]
    colors = ["#f5c518", "#2a9d8f", "#abcdef", "#bb8899", "#88cc77", "#1d3557","#4d3855"]
    n_modes = len(MODES)
    group_width = 0.8          # total width reserved for one benchmark group
    width = group_width / n_modes 

    for i, mode in enumerate(MODES):
        offset = (i - (n_modes - 1) / 2) * width
        bench_times = [data[b].get(mode, {}).get("bench_time", np.nan) for b in benchmarks]
        ax.bar(
            x + offset,
            bench_times,
            width,
            label=mode,
            color=colors[i],
            capsize=5,
            alpha=0.9,
        )

    ylabel = "Total benchmarking time (normalized to max = 1)" if normalized else "Total Benchmarking time (s)"
    title = "Total Benchmark time Comparison" + (" (Normalized to Max)" if normalized else "")
    ax.set_ylabel(ylabel)
    ax.set_title(title)
    ax.set_xticks(x)
    ax.set_xticklabels(benchmarks, rotation=20, ha="right")
    ax.legend()
    ax.grid(axis="y", linestyle="--", alpha=0.6)

    plt.tight_layout()
    suffix = "_normalized_max" if normalized else ""
    plt.savefig(f"analysis_results_benchapp/total_bench{suffix}.png", dpi=200)
    # plt.show()

if __name__ == "__main__":
    data, cuts = collect_data()

    print("=== Benchmark Summary (best-of-K per cut, in ms) ===")
    print("Cuts reported: " + ", ".join(f"top{k}" for k in cuts))
    for bench in sorted(data.keys()):
        print(f"\n{bench}:")
        for mode in MODES:
            stats = data[bench].get(mode)
            if stats is None:
                continue
            print(f"  {mode}:")
            for k in cuts:
                c = stats["cuts"].get(k)
                if c is None:
                    continue
                print(
                    f"    top{k:<3d}: {c['mean']:.3f} ± {c['std']:.3f} ms "
                    f"({c['count']} samples, won by trial {c['trial_num']} "
                    f"of {c['n_considered']} considered)"
                )

    # Plot absolute runtimes with variance
    # plot_data(data, normalized=False)

    # Normalized (max=1) runtimes with variance
    norm_data = normalize_data_to_max(data)
    plot_runtimes(norm_data, normalized=True)
    # plot_compile_times(norm_data, normalized=True)
    # plot_bench_times(norm_data, normalized=True)

    plot_runtimes(data, normalized=False)
    # plot_compile_times(data, normalized=False)
    # plot_bench_times(data, normalized=False)

    generate_trial_table(data, cuts)
    generate_tables(data)
    generate_topk_tables(data, cuts)
