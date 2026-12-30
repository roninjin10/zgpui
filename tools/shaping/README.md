# Native text shaping

Run the two clients on the same machine. Each calls the platform text system
directly, with Core Text on macOS, DirectWrite on Windows, and GPUI’s Cosmic Text
and the Zig Linux text backend on Linux. The [visual workflow](../../.github/workflows/visual.yml)
runs this check separately on all three systems.

Use Zig 0.17.1, Rust 1.100.0 and the visual workflow’s platform prerequisites.
From the Zig repository root, with an unmodified checkout of
[GPUI 941d56e](https://github.com/zed-industries/gpui/tree/941d56ef9da5ae21a2b4b3fb03d7d41d0e530c7f)
at `upstream/`, run

```sh
bash upstream/crates/gpui_visual_tests/fonts/fetch-cjk-font.sh
cp upstream/crates/gpui_visual_tests/fonts/noto/NotoSansCJKsc-Regular.otf src/visual_tests/fonts/noto/
python3 -B tools/shaping/test_compare.py
python3 tools/shaping/compare.py --checkout upstream
```

[Zig](../../examples/shaping_trace.zig) reads the [corpus](corpus.json) and
registers its fonts with the native backend. [Rust](shaping_trace.rs) checks
their bytes and registration order against GPUI’s bundled fonts, then registers
the GPUI copies. Each client uses the same fallback families and any per-span
prefix. The script temporarily adds an exclusively created binary source file
to `gpui_visual_tests` and removes it on exit.

On macOS the clients also read [installed font cases](macos.json) after the
shared corpus. These exercise the system UI family at all nine conventional
weights, the 450 and 500 cutoffs, fractional weights, italic runs, Helvetica
Neue and a mix of installed and bundled faces. These cases use native
fallbacks. The selected weights come from GPUI's pinned
[font-kit matcher](https://github.com/zed-industries/font-kit/blob/94b0f28166665e8fd2f53ff6d268a14955c82269/src/matching.rs).
Two different requests can resolve to the same face. Keep the generated
`platform.txt` alongside saved traces to replay the same cases on another OS.

Each JSON line records a case in paint order. A collection index, byte count
and FNV-1a fingerprint identify the font data across processes. Instances of a
variable font can share these bytes even when their advances differ. The traces
include line dimensions, native font metrics per run, glyph IDs and positions,
UTF-8 cluster offsets, emoji flags, and unscaled glyph advances where available.
Each UTF-8 scalar boundary records its selected face, x coordinate and both hit
tests. A separate grid probes negative coordinates, interior points, the line
width and far beyond the text.

The comparator checks every field and sequence length. It rounds floating
point JSON numbers back to the API’s `f32` precision before comparison, treats
either signed zero as zero, and rejects even a one-step difference in a finite
`f32`. IDs, indices, fingerprints and hit results remain exact.

Inspect `target/shaping/{rust.jsonl,zig.jsonl,report.md,differences.txt}` or
the corresponding visual workflow artifact. To repeat comparison of saved
traces, run `python3 tools/shaping/compare.py --compare-only --out target/shaping`.
To capture just the Zig client, run `zig build shaping-trace > zig.jsonl`.
