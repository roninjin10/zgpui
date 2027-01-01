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

PIN = "42cd2bb47c603cdcc5c2c90ee6d6a86cfab55612"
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
           "focus_cleanup": 10, "dashboard_table": 10, "atlas_upload": 30,
           "inspector_render": 30, "randomized_element_tree": 20}
EXTENDED = {
    "primitives": ("Primitives/scene/random-1024-seed-1",),
    "realistic_ui": ("RealisticUi/frame/editor-scroll", "RealisticUi/frame/cursor-blink"),
    "line_layout": ("LineLayout/hits/plain", "LineLayout/hits/wrapped",
                    "LineLayout/reflow/cold-combining"),
    "focus_cleanup": ("focus_cleanup_final_drops_10000_effects/handles/10000",),
    "dashboard_table": ("DashboardTable/frame/hover-300", "DashboardTable/frame/scroll-3000"),
}
# Additional opt-in matched upstream workloads beyond the original 16.
# Selected with --panel (standalone) or combined with --extended --panel.
PANEL = {
    "atlas_upload": (
        "atlas_upload/hit_a8/16x16_128",
        "atlas_upload/miss_a8/16x16_128",
        "atlas_upload/hit_bgra8/16x16_128",
        "atlas_upload/miss_bgra8/16x16_128",
    ),
    "primitives": (
        "Primitives/finish/editor-4096",
        "Primitives/scene/stripes-1024",
    ),
    "line_layout": (
        "LineLayout/reflow/combining",
        "LineLayout/reflow/cjk",
        "LineLayout/query/case/combined-10240",
        "LineLayout/bounds/warm",
        "LineLayout/frame/wrapped",
        "LineLayout/frame/clipped",
    ),
    "focus_cleanup": (
        "focus_cleanup_final_drops_with_windows_10000_handles_10000_effects/windows/10",
    ),
    "realistic_ui": (
        "RealisticUi/frame/agent-streaming",
        "RealisticUi/frame/hover",
        "RealisticUi/frame/font-zoom",
        "RealisticUi/frame/project-panel-navigation",
    ),
    "dashboard_table": (
        "InteractiveRows/rows/300",
    ),
    "inspector_render": (
        "closed_inspector_panel/case/500-rows-0-cycles",
    ),
    "randomized_element_tree": (
        "Scroll/workload/pane-with-static-siblings",
        "TextPanels/installed font two updates/panels/32",
    ),
}
REAL = {"realistic_ui", "dashboard_table", "inspector_render"}
SUITE = {
    "realistic_ui": "real",
    "dashboard_table": "real",
    "inspector_render": "real",
    "randomized_element_tree": "tree",
}
GPU_BENCHES = REAL | {"atlas_upload", "randomized_element_tree"}
GPU_LABEL_PREFIXES = ("LineLayout/frame/", "Primitives/paint/")


def zig_suite(bench):
    return SUITE.get(bench, "core")


def requires_gpu(bench, label):
    return bench in GPU_BENCHES or label.startswith(GPU_LABEL_PREFIXES)


def regex_escape(label):
    # Escape regex metacharacters without escaping spaces (which Rust regex rejects).
    return re.sub(r"([.^$*+?{}\[\]\\|()])", r"\\\1", label)


def log_name(label):
    return label.replace("/", "_").replace(" ", "_") + ".log"


def cases(extended, cpu_only, panel=False):
    groups = {} if (panel and not extended) else dict(CASES)
    if extended:
        for name, extra in EXTENDED.items():
            groups[name] = groups.get(name, ()) + extra
    if panel:
        for name, extra in PANEL.items():
            groups[name] = groups.get(name, ()) + extra
    for name, labels in groups.items():
        selected = tuple(label for label in labels if not (cpu_only and requires_gpu(name, label)))
        if selected:
            yield name, selected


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


def measure_rust(args, bench, labels, env, folder):
    command = ["cargo", "+1.100.0", "bench", "--locked", "-p", "gpui_platform",
               "--features", "bench-support", "--bench", bench, "--", "--noplot",
               "^(" + "|".join(map(regex_escape, labels)) + ")$"]
    with tempfile.TemporaryDirectory(dir=folder) as temporary:
        print("Running Rust", bench, flush=True)
        subprocess.run(command, cwd=args.checkout, check=True, env=dict(env, CRITERION_HOME=temporary))
        return {name: rust_samples(Path(temporary), name, SAMPLES[bench]) for name in labels}


def measure_zig(args, bench, labels, env, folder):
    samples = {}
    suite = zig_suite(bench)
    for name in labels:
        print("Running Zig", name, flush=True)
        renderer = "--require-gpu" if requires_gpu(bench, name) else "--cpu"
        run = subprocess.run([args.exe, "--suite", suite, renderer, "--exact", name],
                             check=True, text=True, stderr=subprocess.PIPE, env=env)
        (folder / log_name(name)).write_text(run.stderr)
        samples[name] = zig_samples(run.stderr, name, SAMPLES[bench])
    return samples


def measure(args, bench, labels, env, folder):
    # Keep the original Rust-first pass intact. A second independent
    # calibration reverses the two programs, preserving each group's inputs.
    passes = []
    for order in (("rust", "zig"), ("zig", "rust"))[:2 if args.balanced else 1]:
        destination = folder / (order[0] + "-first") if args.balanced else folder
        destination.mkdir(exist_ok=True)
        batch = {}
        for language in order:
            runner = measure_rust if language == "rust" else measure_zig
            batch[language] = runner(args, bench, labels, env, destination)
        passes.append(batch)
    for name in labels:
        row = {}
        ratios = []
        for batch in passes:
            for language in ("rust", "zig"):
                times, counts = batch[language][name]
                row.setdefault(language + "_ns", []).extend(times)
                row.setdefault(language + "_iterations", []).extend(counts)
            ratios.append(statistics.median(batch["zig"][name][0]) / statistics.median(batch["rust"][name][0]))
        if args.balanced:
            row.update(rust_first_ratio=ratios[0], zig_first_ratio=ratios[1])
        yield name, row


def score(row, threshold):
    # Check unrounded values. Never let a pooled median erase a slower leg.
    return max(row["ratio"], row.get("rust_first_ratio", 0), row.get("zig_first_ratio", 0)) <= threshold


def summary(results):
    groups = {"Original": set(), "Additional": set()}
    for _, labels in cases(True, False):
        groups["Original"].update(labels)
    for _, labels in cases(False, False, panel=True):
        groups["Additional"].update(labels)
    lines = []
    for panel, labels in groups.items():
        rows = [row for name, row in results.items() if name in labels]
        if rows:
            lines.append(f"{panel} workloads measured — {len(rows)}. "
                         f"Zig matched or beat Rust on {sum(score(r, 1) for r in rows)} "
                         f"and took at most half the time on {sum(score(r, 0.5) for r in rows)}.")
    return lines


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, required=True)
    parser.add_argument("--out", type=Path, default=Path("target/performance"))
    parser.add_argument("--exe", type=Path, default=Path("zig-out/bin/zgpui-bench"))
    parser.add_argument("--cpu-only", action="store_true")
    parser.add_argument("--balanced", action="store_true", help="run every group in both orders with fresh calibrations")
    parser.add_argument("--extended", action="store_true", help="also measure layout, focus, scroll and dashboard cases")
    parser.add_argument("--panel", action="store_true", help="measure the opt-in 21-case panel of additional upstream workloads (combine with --extended for all 37)")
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
    if args.balanced:
        table.insert(-3, "Pooled medians include both run orders. Each threshold must hold in both orders and overall.")
        table[-2] += " Rust first | Zig first |"
        table[-1] += "---:|---:|"
    for bench, labels in cases(args.extended, args.cpu_only, panel=args.panel):
        for name, row in measure(args, bench, labels, env, folder):
            rust = statistics.median(row["rust_ns"])
            zig = statistics.median(row["zig_ns"])
            results[name] = dict(row, ratio=zig / rust)
            line = f"| {name} | {len(row['zig_ns'])} | {rust:,.2f} | {zig:,.2f} | {zig / rust:.3f} |"
            if args.balanced:
                line += f" {row['rust_first_ratio']:.3f} | {row['zig_first_ratio']:.3f} |"
            table.append(line)
        report = "\n".join(table + [""] + summary(results))
        (folder / "measurements.json").write_text(json.dumps({
            "rust": PIN, "zig": revision("."), "platform": platform.platform(),
            "orders": ["rust-first", "zig-first"] if args.balanced else ["rust-first"],
            "measurement": "wall-time", "zig_build": info, "results": results,
        }, indent=2) + "\n")
        (folder / "report.md").write_text(report + "\n")
    print(report)


if __name__ == "__main__":
    main()
