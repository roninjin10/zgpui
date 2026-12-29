# Zafi

This directory contains the source and license from [Addonay/zafi at fcc8d7e](https://github.com/Addonay/zafi/tree/fcc8d7e9db3a3c7962f472fe48aa0b64b5f116be). Zafi is a Zig implementation of the Taffy layout engine. The parent build creates the module with optional serialization disabled. The GPUI style conversion, frame cache, measurement callbacks, and layout tests live in [src/layout](../../src/layout).

The only source change is a checked conversion of `calc_value`’s masked pointer to `usize` in `src/style/compact_length.zig`. This keeps the 64-bit packed representation usable on 32-bit WebAssembly. To compare against a local Git checkout of Zafi, set `zafi` to its path and run these commands from the package root.

```sh
revision=fcc8d7e9db3a3c7962f472fe48aa0b64b5f116be
scratch=$(mktemp -d)
git -C "$zafi" archive "$revision" src LICENSE | tar -x -C "$scratch"
diff -u "$scratch/LICENSE" vendor/zafi/LICENSE
diff -ru "$scratch/src" vendor/zafi/src
```

The license should be unchanged and the source diff should show only the conversion above. On upgrade, review the upstream changes, refresh both paths, record the new revision here and in NOTICE, and rerun the layout, application and WebAssembly tests.
