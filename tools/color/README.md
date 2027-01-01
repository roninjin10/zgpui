# Color and animation comparison

Install Python 3.9 or newer, Zig 0.17.1 and a Rust compiler that supports the 2024 edition. Put `zig` and `rustc` on `PATH`. From the zgpui repository root, point the command at a local [GPUI checkout at the pinned revision](https://github.com/zed-industries/gpui/tree/5a09cf57d011855eba165537805d8cb2b07238e4).

```sh
python3 tools/color/compare.py --checkout ../gpui
```

The script checks the reference revision and the contents of the four Rust source files before compiling. It reads the supplied tree without changing it, works offline and creates the generated Rust modules, binary test vectors and Zig test in a temporary directory. The compiler can use its normal cache.

The Rust driver runs the upstream color, palette, easing and spring algorithms in isolation. It emits both palettes and 4,096 deterministic cases including primary colors, random pixel values, extrapolation, both sides of the critical damping threshold, moving targets, several frame intervals and undamped motion.

The Zig test checks 12,304 packed pixels and palette entries exactly. For the other 90,112 results it divides the absolute difference by the larger of 1 and the absolute Rust result. Color and easing comparisons allow a scaled error of `1e-6`. Spring comparisons allow `2e-4` to account for floating-point math differences around critical damping. A nonfinite result, mismatched value, wrong input revision or compiler error fails the command.

The ordinary module tests also cover JSON, parsing, renderer data layout, typed units, interpolation ranges and the per-element playback lifecycle. This comparison covers numerical library behavior only. It does not open a window or exercise a GPU.
