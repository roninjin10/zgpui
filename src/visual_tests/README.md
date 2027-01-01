# GPUI visual tests

This directory is a Zig rewrite of `crates/gpui_visual_tests` in
zed-industries/gpui at `5a09cf57d011855eba165537805d8cb2b07238e4`.
See [LICENSE-APACHE](LICENSE-APACHE). The rendered catalog has 29 scenes,
47 named or default frames and 174 images across the selected scales and
backdrops. The atlas filler is a separate diagnostic scene.

## Local verification

Run from the repository root with Zig 0.17.1. The first command downloads the
[optional CJK fixture](fonts/noto/README.md) and checks its digest. The renderer
never accesses the network. On Linux and FreeBSD supply the path to the
[pinned wgpu-native library](../wgpu/README.md) in `ZGPUI_WGPU_LIBRARY`.

```sh
bash src/visual_tests/fonts/fetch-cjk-font.sh
zig build visual-test -j2 --summary all
zig build install-visual -j2
```

The shader tests use Metal, Direct3D 11 or WebGPU. The catalog invariants
and full script coverage require the CJK file. Check the test
summary for skips. The smoke test uses only the 15 embedded fonts. Invariant
failures save expected, actual and, for equal sizes, difference images in
`target/tmp/visual_invariants`. Translation allows a maximum channel delta
of two. All other comparisons require exact pixels, including redraws after
changes to window size, scale or rem size. The 38 style cases use embedded
fonts and compare input-triggered styles against explicitly styled controls
in cached and uncached views.

Offline tests drive the actual App, Window, layout, text, element and input
systems. They check the catalog and inspect paint records and packed atlas
texels without requiring a GPU. The embedded subset deliberately leaves CJK
to the final crossed-box fallback. Production rendering requires all fonts.

## Integration

Run these commands from the same working directory as the font setup.
The current and baseline directories each contain one subdirectory per
platform. Use captures made on the same machine for a language comparison.

```sh
zig build render_scenes -- --out target/current/macos
zig build render_scenes -- --scene states --scale 1.5x --backdrop light --out target/sample/macos
zig build compare_scenes -- --baseline target/baseline --current target/current --out target/report --exact-images 174
```

For a direct comparison with the pinned checkout, run the following in its
root after setting `OUT` to the absolute path to the desired platform directory
such as `target/baseline/macos` in zgpui. Then run the comparison above.

```sh
bash crates/gpui_visual_tests/fonts/fetch-cjk-font.sh
cargo run --locked -p gpui_visual_tests --features test-support --bin render_scenes -- --out "$OUT"
```

The [visual workflow](../../.github/workflows/visual.yml) runs both renderers
in each desktop job and saves captures, metadata, diffs and invariant failures.
Pushes to `main`, `ci/visual-*` and `ci/full-*` require 174 distinct
images per platform, matching filenames and identical decoded RGBA values
for every pixel. Omit `--exact-images` for the default upstream comparison,
which tolerates a same-platform channel delta of two and reports added or
removed images as notices. Manual runs use the exact checks by default.
For investigation, select `report_only` on a manual run. It records image
differences and keeps build, rendering and invariant errors fatal.

The render filters may repeat. Each platform directory contains PNGs and
`manifest.json`. The comparator reads the platform name from each manifest.
It writes `report.json`, `report.md` and images for failures. For the installed comparator the exit codes are
0 for success, 1 for differences and 2 for a comparison error. The `suite`
module handles offline source selection and queries over comparison histograms.

Use `SceneRenderer.init(allocator, io)` and `defer renderer.deinit()`. Iterate
`catalog()` and `spec.variants.iter()`, then call `renderer.render(spec, variant)`.
Release each result with `freeImages(allocator, result)`. Frame names borrow
the scene specification. The file stem and pixel storage are owned. The same
release helper handles the images from `renderInSequence`. Use `renderWith`
to set the offset, caching mode, redraw policy or initial window state. For inspection with the embedded fonts,
call `SceneRenderer.initWithFonts(allocator, io, EMBEDDED_FONTS)` followed by
`inspect`. Its callback borrows the window and scene for one frame.

## Fixtures

[fixtures.sha256](fixtures.sha256) covers unmodified files from
`assets/fonts/{ibm-plex-sans,lilex}`, `crates/gpui/test_fonts`,
`crates/gpui_visual_tests/fonts` and `crates/gpui/examples/image`, plus the two
inline SVG literals in `crates/gpui_visual_tests/src/scenes/images.rs`.
The generated GPUI test fonts and example artwork accompany the Apache-2.0
sources. The IBM Plex, Lilex and Noto families have their own SIL Open Font
License notices in their respective subdirectories. All fixture loading is local.
