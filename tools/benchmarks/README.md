# Measuring zgpui

Run from the repository root with Zig 0.17.1. The benchmark executable is separate from the library. It enables inspection in release mode so the complete inspector matrix is available.

```sh
zig build install-bench -Doptimize=ReleaseFast
zig-out/bin/zgpui-bench --suite core --list
zig-out/bin/zgpui-bench --suite tree --list
zig-out/bin/zgpui-bench --suite real --list
```

With the default seeds these commands print 140 core, 313 tree and 41 workspace, dashboard and inspector cases on macOS. Labels include the group, input and parameters. Match a case-sensitive substring with `--filter` or select a single complete catalog label with `--exact`. No match is an error. Listing never creates a device. The tree suite uses a native text system. The real suite requires native offscreen rendering. Atlas uploads require Metal.

```sh
BENCH_MEASUREMENT=wall-time zig-out/bin/zgpui-bench --suite core --cpu --filter Primitives/scene/grid-256
SEED=42 ITERATIONS=1 zig-out/bin/zgpui-bench --suite tree --filter 'full refresh/tree/any/'
BENCH_MEASUREMENT=allocations zig-out/bin/zgpui-bench --suite real --filter RealisticUi/frame/typing
```

The default mode reports wall time and available process and foreground counters. Select `wall-time` to disable counter sampling. Other choices include `allocations`, `foreground-allocations`, `cycles`, `foreground-cycles`, `instructions` and `foreground-instructions`. Availability depends on the host. Randomized inputs honor `SEED` and `ITERATIONS`. Frame reports also cover warmup and calibration. Compare measured samples separately. Use `--cpu` to omit GPU submission in core or tree workloads. Use `--require-gpu` when missing renderer support should fail the run. Smoke checks exercise short fixed iteration counts and skip calibration.

### Isolated Linux text cases on macOS

The core suite also runs the FreeType, HarfBuzz and FriBidi layout cases on Apple Silicon. For these cases and `zig build bench-test`, install the shared libraries with `brew install freetype harfbuzz fribidi` under `/opt/homebrew`. The macOS application uses Core Text independently of those benchmark dependencies.

## Comparing with GPUI

Use a clean checkout at the pinned revision with Rust 1.100.0 and Python 3.9 or newer. The [paired workflow](../../.github/workflows/performance.yml) builds the two implementations on one macOS runner.

```sh
zig build install-bench -Doptimize=ReleaseFast -Dbench-inspector=false
python3 -B tools/benchmarks/test_compare.py
python3 tools/benchmarks/compare.py --checkout ../gpui --extended
```

The paired runs disable the inspector in both release builds. Use `zig-out/bin/zgpui-bench --build-info` to confirm the Zig configuration. Exact labels keep the 3,000-row hover workload out of the 300-row run. The tool checks the upstream revision, builds with Cargo's locked benchmark profile, and selects matching cases. It disables extra counters in both programs. Rust runs first in each group. For each case, the tool divides each of Criterion's measured times by its iteration count, reads Zig's measured per-iteration samples and compares the medians. A ratio above one means Zig took longer. Arguments, unmatched results and malformed or missing samples cause a failure.

The default covers seven cases with 20 samples per implementation. These exercise scene construction, sorting, line recording, typing and full refresh. The workflow uses `--extended` to run 16 cases. It adds a seeded random scene, editor scrolling and cursor blinking (20 samples), plain and wrapped layout cache hits and cold reflow of combining marks (100 samples), and focus cleanup for 10,000 handles, hover on a 300-row table and scrolling a 3,000-row table (10 samples). Add `--cpu-only` to either mode to omit workspace and dashboard frames.

Use `--panel` for 21 more workloads or `--extended --panel` for all 37. The new workloads use the same upstream inputs and sample counts as their Rust counterparts. The seven CPU workloads are available with `--cpu-only --panel`. The performance workflow runs all 37 when the manual `panel` input is enabled or the branch starts with `ci/bench-panel-`.

Use `--balanced` to repeat each group in reverse program order with fresh calibration. The workflow supports the `balanced` input and `ci/bench-balanced-` branches. Each sample array contains the Rust-first pass followed by the Zig-first pass, with equal sample counts. The report shows pooled medians and each order's Zig/Rust ratio. A tie or win requires an unrounded ratio at most 1 in both passes and overall. The 2× goal uses the same rule at 0.5. Counts are separate for the original and additional workloads. This check detects order sensitivity. It cannot rule out host contention or GPU scheduling noise.

| Workloads | Cases | Samples per implementation |
|---|---:|---:|
| Metal atlas hits and misses with A8 and BGRA8 textures | 4 | 30 |
| Editor scene sorting and striped scene construction | 2 | 20 |
| Combining and CJK reflow, coordinate lookup, glyph bounds, wrapped and clipped frames | 6 | 100 |
| Focus cleanup with ten windows | 1 | 10 |
| Streaming, hover, font zoom and project navigation | 4 | 20 |
| Interactive canvas with 300 rows | 1 | 10 |
| Closed inspector with 500 rows | 1 | 30 |
| Nested scrolling and installed font updates in 32 panels | 2 | 20 |

```sh
python3 tools/benchmarks/compare.py --checkout ../gpui --panel
python3 tools/benchmarks/compare.py --checkout ../gpui --extended --panel
```

Read `target/performance/report.md` for the comparison and `measurements.json` in that directory for the individual observations and iteration counts. Each harness calibrates its own iteration counts, so the proportion of events hitting a scroll boundary can vary between batches. These workloads do not cover every interaction. Repeat on idle machines before drawing conclusions about regressions. Virtualized devices and temperature changes can affect results.

## Shortcut completion

Run the standalone CPU benchmark from the repository root with Zig 0.17.1.

```sh
zig run -j1 -O ReleaseFast --dep keymap -Mroot=tools/benchmarks/shortcuts.zig -O ReleaseFast -Mkeymap=src/keymap.zig
```

Each row reports the number of chords starting with Ctrl-K, whether a later
single-stroke binding blocks the prefix, the number of returned bindings and
nanoseconds per query. The map also contains 256 unrelated shortcuts and
disables every fourth chord. Each query checks both count and order. Setup
and a warm-up pass are excluded. For comparisons, alternate the two builds
on the same machine and compare medians across multiple runs.
