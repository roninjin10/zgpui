# Layout comparison

Compare Zig layouts with [GPUI at 5a09cf5](https://github.com/zed-industries/gpui/tree/aa8d29b82113de65e4460696637b1679405d89bb) from the zgpui repository root. Put Python 3.9+, Zig 0.17.1, Cargo and a Rust compiler supporting let chains in the 2024 edition on `PATH`.

```sh
python3 tools/layout/compare.py --checkout ../gpui
```

Add `--offline` to use only cached crates. The command reads the source tree, verifies Git HEAD when present, checks the repository pin and checks SHA-256 digests of the upstream manifests, lockfile and source files. It accepts a matching source archive. Cargo uses [a separate lockfile](Cargo.lock) for the comparison. The library has no Rust build dependency.

## What runs

The script compiles GPUI’s layout engine from `crates/gpui/src/taffy.rs` with its original layout style projection, node acquisition, cache, measurement, coordinate conversion and snapping. It uses Taffy 0.16.1 with GPUI’s features and extracts the conversion and rounding routines from `style.rs`, `geometry.rs` and `util.rs`. The harness supplies plain scalar and geometry wrappers, standard hash maps, a scale-only window and an empty app. It omits three unused profiling routines and the optional stack wrapper. Both drivers use a deterministic text-like callback with wrapping, known dimensions and first baselines.

The default run pins the complete binary input and output stream by SHA-256. Seven scale factors from 1 to 2.625 exercise snapping at signed half-pixel offsets, wrapped baseline alignment, block margins, three grid track modes, explicit placement and deep nested flex layout. A retained height regression brings the fixed set to 50. Another 1,000 trees use a seeded 64-bit linear congruential generator. They mix flex, grid and block layouts with intrinsic constraints, measured leaves, absolute and hidden descendants, gaps, percentage sizing, rems, min/max constraints, aspect ratios, scrolling and negative margins.

Each tree is requested four times per policy. The first frame builds the tree, the second reuses it, and the third changes the rem size and measurement keys and releases any viewport stretch. The fourth repeats the third on a fresh engine. The check compares x, y, width, height and all four snapped padding edges exactly at every node. The default suite covers 44,260 node layouts and 354,080 scalar comparisons per policy.

## Reproduction and reporting

Failures report the seed, zero-based case and frame, node, property, scale and both values for the first mismatch in up to 30 trees. All mismatches count toward the failing result. Repeat a run with the same seed and count, adding `--case` to print the complete input and run only that case.

```sh
python3 tools/layout/compare.py --checkout ../gpui --offline --case 49
python3 tools/layout/compare.py --checkout ../gpui --offline --seed 0 --count 5000
python3 tools/layout/compare.py --checkout ../gpui --offline --seed 0xabcdef12 --count 10000
python3 tools/layout/compare.py --checkout ../gpui --offline --seed 42 --count 10000 --case 2063
```

## Parent height and cached measurements

By default the library matches Taffy 0.16.1, including its use of parent width alone to identify cached measurements. In case 49 a block grows from 20 to 21 pixels. Its absolutely positioned child has a maximum height of 75%. Retained GPUI reports 15 pixels, while a fresh layout reports 16. Both results are checked directly against unmodified GPUI. Seed 42 cases 618 and 2063 and seed `0xabcdef12` case 6731 also exercise height-sensitive lookups.

To include parent height when matching a measurement, use `.measurement_cache = .include_parent_height` in `WindowOptions` or `WindowConfig`. For standalone layout use `TaffyLayoutEngine.initWithMeasurementCache(allocator, .include_parent_height)`. This setting applies for the life of the tree. Both policies use both dimensions when matching the final layout.

The second comparison runs every tree under this opt-in policy. Its reference uses a temporary copy of Taffy 0.16.1 with one cache lookup changed to compare both parent dimensions. The script verifies the cache source digest before making the change. The original checkout and Cargo registry remain untouched. Both binary streams are independently pinned for the default suite. The Zig reader compares every reported value directly with its corresponding Rust result.
