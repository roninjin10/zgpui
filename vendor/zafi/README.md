# Zafi

This directory contains the source and license from [Addonay/zafi at fcc8d7e](https://github.com/Addonay/zafi/tree/fcc8d7e9db3a3c7962f472fe48aa0b64b5f116be). Zafi is a Zig implementation of the Taffy layout engine. The parent build creates the module with optional serialization disabled. The GPUI style conversion, frame cache, measurement callbacks, and layout tests live in [src/layout](../../src/layout).

To verify the vendor files, give `zafi` the path to a local Git checkout of that project and run these commands from the package root.

```sh
revision=fcc8d7e9db3a3c7962f472fe48aa0b64b5f116be
git -C "$zafi" rev-parse "$revision:src"
git rev-parse HEAD:vendor/zafi/src
git -C "$zafi" rev-parse "$revision:LICENSE"
git rev-parse HEAD:vendor/zafi/LICENSE
```

The two source tree hashes and the two license hashes should each agree. On upgrade, review the upstream changes, refresh both paths, record the new revision here and in NOTICE, and rerun the layout and application tests.
