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
SAMPLES = 20


def validate(values, label):
    if len(values) != SAMPLES or any(not math.isfinite(v) or v <= 0 for v in values):
        raise ValueError(f"expected {SAMPLES} finite positive durations for {label}, got {values}")
    return values


def rust_samples(folder, label):
    matches = []
    for path in folder.glob("**/new/benchmark.json"):
        meta = json.loads(path.read_text())
        if meta["full_id"] == label:
            matches.append(path.with_name("sample.json"))
    if len(matches) != 1:
        raise ValueError(f"expected one fresh Criterion sample file for {label}, got {matches}")
    sample = json.loads(matches[0].read_text())
    times, counts = sample["times"], sample["iters"]
    validate(times, label)
    validate(counts, label)
    return validate([time / count for time, count in zip(times, counts)], label)


def zig_samples(log, label):
    key = re.escape(label)
    pattern = rf"^{key}(?:/seed-0)? sample (\d+) ([0-9.]+) ns/iter(?: |$)"
    samples = re.findall(pattern, log, re.M)
    if [int(i) for i, _ in samples] != list(range(SAMPLES)):
        raise ValueError(f"incomplete or repeated sample indices for {label}")
    return validate([float(value) for _, value in samples], label)


def revision(path):
    return subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=path, text=True).strip()


def measure(args, bench, labels, env, folder):
    command = ["cargo", "+1.100.0", "bench", "--locked", "-p", "gpui_platform",
               "--features", "bench-support", "--bench", bench, "--", "--noplot",
               "^(" + "|".join(map(re.escape, labels)) + ")$"]
    with tempfile.TemporaryDirectory(dir=folder) as temporary:
        print("Running Rust", bench, flush=True)
        subprocess.run(command, cwd=args.checkout, check=True, env=dict(env, CRITERION_HOME=temporary))
        rust = {name: rust_samples(Path(temporary), name) for name in labels}
    suite = "core" if bench == "primitives" else "real"
    for name in labels:
        print("Running Zig", name, flush=True)
        renderer = "--cpu" if suite == "core" else "--require-gpu"
        run = subprocess.run([args.exe, "--suite", suite, renderer, "--filter", name],
                             check=True, text=True, stderr=subprocess.PIPE, env=env)
        (folder / (name.replace("/", "_") + ".log")).write_text(run.stderr)
        yield name, {"rust_ns": rust[name], "zig_ns": zig_samples(run.stderr, name)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, required=True)
    parser.add_argument("--out", type=Path, default=Path("target/performance"))
    parser.add_argument("--exe", type=Path, default=Path("zig-out/bin/zgpui-bench"))
    parser.add_argument("--cpu-only", action="store_true")
    args = parser.parse_args()
    if revision(args.checkout) != PIN:
        parser.error("the reference checkout does not match the pinned revision")
    subprocess.run(["git", "diff", "--exit-code", "HEAD", "--"], check=True, cwd=args.checkout)
    folder = args.out.resolve()
    folder.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, BENCH_MEASUREMENT="wall-time", GITHUB_SHA=PIN)
    for key in ("SEED", "ITERATIONS"):
        env.pop(key, None)
    results = {}
    table = ["## Median nanoseconds per iteration", "",
             f"Rust `{PIN[:12]}` and Zig `{revision('.')[:12]}` on {platform.system()} {platform.machine()}.",
             f"Each implementation calibrates independently and contributes {SAMPLES} samples per row.", "",
             "| Workload | Rust | Zig | Zig / Rust |", "|---|---:|---:|---:|"]
    for bench, labels in CASES.items():
        if args.cpu_only and bench != "primitives":
            continue
        for name, row in measure(args, bench, labels, env, folder):
            rust = statistics.median(row["rust_ns"])
            zig = statistics.median(row["zig_ns"])
            results[name] = dict(row, ratio=zig / rust)
            table.append(f"| {name} | {rust:,.2f} | {zig:,.2f} | {zig / rust:.3f} |")
        (folder / "measurements.json").write_text(json.dumps({
            "rust": PIN, "zig": revision("."), "platform": platform.platform(),
            "measurement": "wall-time", "results": results,
        }, indent=2) + "\n")
        (folder / "report.md").write_text("\n".join(table) + "\n")
    print("\n".join(table))


if __name__ == "__main__":
    main()
