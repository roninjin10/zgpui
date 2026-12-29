# Layout comparison

Compare Zig layouts with [GPUI at 8033604](https://github.com/zed-industries/gpui/tree/8033604e6b36262fd4548998ff5d0091d824ff37) from the zgpui repository root. Put Python 3.9+, Zig 0.17.1, Cargo and a Rust compiler supporting let chains in the 2024 edition on `PATH`.

```sh
python3 tools/layout/compare.py --checkout ../gpui
```

Add `--offline` to use only cached crates. The command reads the source tree, verifies Git HEAD when present, checks the repository pin and checks SHA-256 digests of the upstream manifests, lockfile and source files. It accepts a matching source archive. Cargo uses [a separate lockfile](Cargo.lock) for the comparison. The library has no Rust build dependency.

## What runs

The script compiles GPUI’s layout engine from `crates/gpui/src/taffy.rs` with its original layout style projection, node acquisition, cache, measurement, coordinate conversion and snapping. It uses Taffy 0.16.1 with GPUI’s features and extracts the conversion and rounding routines from `style.rs`, `geometry.rs` and `util.rs`. The harness supplies plain scalar and geometry wrappers, standard hash maps, a scale-only window and an empty app. It omits three unused profiling routines and the optional stack wrapper. Both drivers use a deterministic text-like callback with wrapping, known dimensions and first baselines.

The default run pins the complete binary input and output stream by SHA-256. Seven scale factors from 1 to 2.625 exercise snapping at signed half-pixel offsets, wrapped baseline alignment, block margins, three grid track modes, explicit placement and deep nested flex layout. A retained height regression brings the fixed set to 50. Another 1,000 trees use a seeded 64-bit linear congruential generator. They mix flex, grid and block layouts with intrinsic constraints, measured leaves, absolute and hidden descendants, gaps, percentage sizing, rems, min/max constraints, aspect ratios, scrolling and negative margins.

Each tree is requested three times. The first frame builds the tree, the second reuses it, and the third changes the rem size and measurement keys and releases any viewport stretch. The check compares x, y, width, height and all four snapped padding edges exactly at every node. The default suite covers 33,195 node layouts and 265,560 scalar comparisons.

## Reproduction and reporting

Failures report the seed, zero-based case and frame, node, property, scale and both values for the first mismatch in up to 30 trees. All mismatches count toward the failing result. Repeat a run with the same seed and count, adding `--case` to print the complete input and run only that case.

```sh
python3 tools/layout/compare.py --checkout ../gpui --offline --case 49
python3 tools/layout/compare.py --checkout ../gpui --offline --seed 0 --count 5000
python3 tools/layout/compare.py --checkout ../gpui --offline --seed 0xabcdef12 --count 10000
python3 tools/layout/compare.py --checkout ../gpui --offline --seed 42 --count 10000 --case 2063
```

## Parent height and cached measurements

Taffy 0.16.1 compares only parent width on `ComputeSize` cache hits. Zafi includes height. The suite keeps the more precise key in Zig and checks the following differences explicitly.

- The Rust driver independently recomputes each changed-input frame from scratch. In case 49, a parent grows from 20 to 21 pixels. The absolutely positioned child has a 75% maximum height. Retained GPUI reports 15 pixels, while fresh GPUI and Zig give 16. The driver pins this exact difference and two randomized reproductions in seed 42 case 618 and seed `0xabcdef12` case 6731. It rejects any additional or missing retained-versus-fresh differences. Zig must equal the fresh result for every changed-input frame.
- In seed 42 case 2063 the same width is used at two parent heights during a single flex layout. A fresh tree still encounters the collision. Only for that case, the script also compiles an independent temporary copy of the pinned Taffy source with the measurement lookup comparing both parent dimensions. The script verifies the cache source digest and both full case digests. The reader checks the original case bytes, reports the 12 differing y and height values at nodes 9 and 10 across three frames, and compares every Zig result to the full-key calculation. The original Rust stream, checkout and Cargo registry remain unchanged.

Both exceptions are specific to the pinned reference. Any source, fixture or result change requires review. The [local vendor notes](../../vendor/zafi/README.md) list the engine changes exercised by the suite.
