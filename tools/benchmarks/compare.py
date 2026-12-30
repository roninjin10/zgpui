"""Run paired, independently calibrated GPUI and zgpui measurements on one host."""
import argparse
import json
import math
import os
from pathlib import Path
import platform
import re
import statistics
import subprocess
import tempfile

PIN = "8033604e6b36262fd4548998ff5d0091d824ff37"
CASES = {
    "primitives": (
        "Primitives/scene/grid-256",
        "Primitives/scene/overlap-1024",
        "Primitives/scene/editor-4096",
        "Primitives/finish/stripes-1024",
        "Primitives/lines/record-64",
    ),
    "realistic_ui": ("RealisticUi/frame/typing", "RealisticUi/frame/full-refresh"),
}
# Criterion's configured sample counts in the pinned Cargo targets. The
# line_layout bench uses Criterion's default. Keep both drivers unchanged.
SAMPLES = {"primitives": 20, "realistic_ui": 20, "line_layout": 100,
           "focus_cleanup": 10, "dashboard_table": 10}
EXTENDED = {
    "primitives": ("Primitives/scene/random-1024-seed-1",),
    "realistic_ui": ("RealisticUi/frame/editor-scroll", "RealisticUi/frame/cursor-blink"),
    "line_layout": ("LineLayout/hits/plain", "LineLayout/hits/wrapped",
                    "LineLayout/reflow/cold-combining"),
    "focus_cleanup": ("focus_cleanup_final_drops_10000_effects/handles/10000",),
    "dashboard_table": ("DashboardTable/frame/hover-300", "DashboardTable/frame/scroll-3000"),
}
REAL = {"realistic_ui", "dashboard_table"}


def cases(extended, cpu_only):
    groups = dict(CASES)
    if extended:
        for name, extra in EXTENDED.items():
            groups[name] = groups.get(name, ()) + extra
    for name, labels in groups.items():
        if not (cpu_only and name in REAL):
            yield name, labels


def validate(values, label, count):
    if len(values) != count or any(not math.isfinite(v) or v <= 0 for v in values):
        raise ValueError(f"expected {count} finite positive durations for {label}, got {values}")
    return values


def rust_samples(folder, label, count):
    matches = []
    for path in folder.glob("**/new/benchmark.json"):
        meta = json.loads(path.read_text())
        if meta["full_id"] == label:
            matches.append(path.with_name("sample.json"))
    if len(matches) != 1:
        raise ValueError(f"expected one fresh Criterion sample file for {label}, got {matches}")
    sample = json.loads(matches[0].read_text())
    times, counts = sample["times"], sample["iters"]
    validate(times, label, count)
    validate(counts, label, count)
    return validate([time / count for time, count in zip(times, counts)], label, count), counts


def zig_samples(log, label, count):
    pattern = r"^(.+?) sample (\d+) ([0-9.]+) ns/iter (\d+) iterations(?: |$)"
    samples = re.findall(pattern, log, re.M)
    if any(name not in (label, label + "/seed-0") for name, *_ in samples):
        raise ValueError(f"unexpected workload while measuring {label}")
    if [int(i) for _, i, _, _ in samples] != list(range(count)):
        raise ValueError(f"incomplete or repeated sample indices for {label}")
    times = validate([float(value) for _, _, value, _ in samples], label, count)
    counts = validate([int(n) for _, _, _, n in samples], label, count)
    return times, counts


def revision(path):
    return subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=path, text=True).strip()


def measure(args, bench, labels, env, folder):
    command = ["cargo", "+1.100.0", "bench", "--locked", "-p", "gpui_platform",
               "--features", "bench-support", "--bench", bench, "--", "--noplot",
               "^(" + "|".join(map(re.escape, labels)) + ")$"]
    with tempfile.TemporaryDirectory(dir=folder) as temporary:
        print("Running Rust", bench, flush=True)
        subprocess.run(command, cwd=args.checkout, check=True, env=dict(env, CRITERION_HOME=temporary))
        rust = {name: rust_samples(Path(temporary), name, SAMPLES[bench]) for name in labels}
    suite = "real" if bench in REAL else "core"
    for name in labels:
        print("Running Zig", name, flush=True)
        renderer = "--cpu" if suite == "core" else "--require-gpu"
        run = subprocess.run([args.exe, "--suite", suite, renderer, "--exact", name],
                             check=True, text=True, stderr=subprocess.PIPE, env=env)
        (folder / (name.replace("/", "_") + ".log")).write_text(run.stderr)
        zig_times, zig_counts = zig_samples(run.stderr, name, SAMPLES[bench])
        rust_times, rust_counts = rust[name]
        yield name, {"rust_ns": rust_times, "zig_ns": zig_times,
                     "rust_iterations": rust_counts, "zig_iterations": zig_counts}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, required=True)
    parser.add_argument("--out", type=Path, default=Path("target/performance"))
    parser.add_argument("--exe", type=Path, default=Path("zig-out/bin/zgpui-bench"))
    parser.add_argument("--cpu-only", action="store_true")
    parser.add_argument("--extended", action="store_true", help="also measure layout, focus, scroll and dashboard cases")
    args = parser.parse_args()
    if revision(args.checkout) != PIN:
        parser.error("the reference checkout does not match the pinned revision")
    subprocess.run(["git", "diff", "--exit-code", "HEAD", "--"], check=True, cwd=args.checkout)
    info = subprocess.check_output([args.exe, "--build-info"], text=True).strip()
    if info != "mode=fast inspector=false":
        parser.error(f"expected ReleaseFast with -Dbench-inspector=false, got {info}")
    folder = args.out.resolve()
    folder.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, BENCH_MEASUREMENT="wall-time", GITHUB_SHA=PIN)
    for key in ("SEED", "ITERATIONS"):
        env.pop(key, None)
    results = {}
    table = ["## Median nanoseconds per iteration", "",
             f"Rust `{PIN[:12]}` and Zig `{revision('.')[:12]}` on {platform.system()} {platform.machine()}.",
             "Each implementation calibrates independently. Samples are per implementation.", "",
             "| Workload | Samples | Rust | Zig | Zig / Rust |", "|---|---:|---:|---:|---:|"]
    for bench, labels in cases(args.extended, args.cpu_only):
        for name, row in measure(args, bench, labels, env, folder):
            rust = statistics.median(row["rust_ns"])
            zig = statistics.median(row["zig_ns"])
            results[name] = dict(row, ratio=zig / rust)
            table.append(f"| {name} | {SAMPLES[bench]} | {rust:,.2f} | {zig:,.2f} | {zig / rust:.3f} |")
        (folder / "measurements.json").write_text(json.dumps({
            "rust": PIN, "zig": revision("."), "platform": platform.platform(),
            "measurement": "wall-time", "zig_build": info, "results": results,
        }, indent=2) + "\n")
        (folder / "report.md").write_text("\n".join(table) + "\n")
    print("\n".join(table))


if __name__ == "__main__":
    main()
