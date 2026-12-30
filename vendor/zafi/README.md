# Zafi

This directory contains the source and license from [Addonay/zafi at fcc8d7e](https://github.com/Addonay/zafi/tree/fcc8d7e9db3a3c7962f472fe48aa0b64b5f116be). Zafi is a Zig implementation of the Taffy layout engine. The parent build creates the module with optional serialization disabled. The GPUI style conversion, frame cache, measurement callbacks, and layout tests live in [src/layout](../../src/layout).

## Local changes

- `src/util/scratch_stack.zig` checks the start of the latest allocation so adjacent chunks cannot make a free or resize underflow the current cursor.
- `src/style/compact_length.zig` checks the conversion of `calc_value`’s masked pointer to `usize`. This keeps the 64-bit packed representation usable on 32-bit WebAssembly.
- `src/tree/tree.zig` and `src/tree/interfaces.zig` add the `TreeConfig.taffy_0_16_1` option. The GPUI layout engine enables it at initialization. Zafi’s standalone defaults and original tests remain unchanged.
- `src/tree/cache.zig` implements width-only measurement lookup for GPUI. The tree exposes this independently as `measure_by_parent_width_only`. Standalone Zafi still compares the full parent size.
- `src/compute/root.zig` preserves indefinite widths on auto flex roots, transfers aspect ratios to block maximums, and sums padding and borders per edge.
- `src/compute/flexbox.zig` aligns column minimums, intrinsic and cross sizing, negative auto margins, and floating-point accumulation order with Taffy 0.16.1. Adding gaps after summing item sizes matters at half-pixel boundaries.
- `src/compute/grid/root.zig` and `src/compute/grid/track_sizing.zig` match that release’s track expansion, sizing retries, inset sums and baseline margins at indefinite widths.
- `src/compute/oof.zig` measures both automatic axes of an absolutely positioned box together.

The five compute files select GPUI’s pinned Taffy 0.16.1 behavior only when this option is enabled. Reconsider these changes together when updating the GPUI reference. The [layout comparison](../../tools/layout/README.md) verifies both measurement policies.

To compare against a local Git checkout of Zafi, set `zafi` to its path and run these commands from the package root.

```sh
revision=fcc8d7e9db3a3c7962f472fe48aa0b64b5f116be
scratch=$(mktemp -d)
git -C "$zafi" archive "$revision" src LICENSE | tar -x -C "$scratch"
diff -u "$scratch/LICENSE" vendor/zafi/LICENSE
diff -ru "$scratch/src" vendor/zafi/src
```

The license should be unchanged and the source diff should show only the ten files listed above. On upgrade, review the upstream changes, refresh both paths, record the new revision here and in NOTICE, and rerun the layout comparison, application and WebAssembly tests.
