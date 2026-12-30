# GPUI WebGPU renderer

[The reference implementation](https://github.com/zed-industries/gpui/tree/8033604e6b36262fd4548998ff5d0091d824ff37/crates/gpui_renderer_wgpu/src)
supplies the four unchanged WGSL files under Apache-2.0. The Zig module
`src/wgpu.zig` implements the atlas, device selection, pipelines, surface
lifecycle, scene batching, GPU profiling and readback. Native views and
platform video surfaces stay with the compositor, as in the reference WebGPU pass.

## Native integration

Use Zig 0.17.1. Link libc for native Linux builds. The default system loader
opens `libwgpu_native.so`, `libwgpu_native.dylib` or `wgpu_native.dll`
only when creating a context. Supply a trusted absolute path with
`Options.library_path` for an application bundle. The loader verifies the
runtime version before loading the dispatch table. The module and its pure
tests need no WebGPU runtime.

Use the [official wgpu-native v29.0.1.1 release](https://github.com/gfx-rs/wgpu-native/releases/tag/v29.0.1.1).
The renderer depends on the shared library. The repository contains no binary SDK.
These SHA-256 digests identify the release archives.

| Archive | SHA-256 |
| --- | --- |
| wgpu-linux-x86_64-release.zip | `95a4d90c071005a98d03eab348beaa6b07e16eb00d1dcdb9f8348f75eb97ec5a` |
| wgpu-linux-aarch64-release.zip | `015fcdf1dbae82e614a783cc38017e5399ae0927a889fe9b69c9b664bc61b47a` |
| wgpu-macos-aarch64-release.zip | `a5797a37b1adf720bcd5dcffb291edbbd5b7b14be0a3874c28e6393a655a7a3e` |

For a Linux x86-64 CI runner with Vulkan or Mesa installed, run from the
repository root.

```sh
set -eu
sdk="$(mktemp -d)"
trap 'rm -rf "$sdk"' EXIT
curl -fL https://github.com/gfx-rs/wgpu-native/releases/download/v29.0.1.1/wgpu-linux-x86_64-release.zip -o "$sdk/sdk.zip"
printf '%s  %s\n' 95a4d90c071005a98d03eab348beaa6b07e16eb00d1dcdb9f8348f75eb97ec5a "$sdk/sdk.zip" | sha256sum -c -
unzip -q "$sdk/sdk.zip" lib/libwgpu_native.so -d "$sdk"
ZGPUI_WGPU_LIBRARY="$sdk/lib/libwgpu_native.so" zig test -j2 -lc src/wgpu.zig --test-filter wgpu
```

On Apple Silicon use the macOS archive, `shasum -a 256 -c -` and
`lib/libwgpu_native.dylib`. The opt-in tests fail if a configured runtime
cannot open a device or draw. They compare pixels for both transports,
measure supported GPU counters and use deterministic surface callbacks
around actual WebGPU textures to exercise recovery. Omit `--test-filter wgpu`
to include imported modules' tests.

### Windows and device ownership

```zig
const gpu = @import("wgpu.zig");

const renderer = try gpu.WgpuRenderer.open(allocator, .{}, .{
    .wayland = .{ .display = display, .surface = wl_surface },
}, .{ .size = device_size, .transparent = true });
defer renderer.deinit();

try renderer.updateDrawableSize(device_size);
const presented = try renderer.draw(scene);
```

Use `.xlib = .{ .display = display, .window = xid }` or
`.xcb = .{ .connection = connection, .window = xid }` on X11. Both accept a
screen number. Native objects must outlive their surface. The first window
can create a context and surface together with
`WgpuContext.createWithSurface`. The caller owns one reference of each.
`WgpuRenderer.create` takes the surface on success and retains the context.
Subsequent windows can call `ctx.createSurface` and use that constructor.
Release the caller's context reference with `ctx.release()`.

The device preference order honors an explicit four-digit hexadecimal
`GPUI_DEVICE_ID`, a compositor vendor and device hint, the adapter class and
the backend. Set `reject_software` for hardware-only tests. An optional
`diagnostics` list receives rejection details using the context allocator.
The native C API can abort on an invalid window handle or a failed surface
configuration. Supply valid live handles and call `unconfigureSurface`
before releasing the native window.

Native adapter selection checks that the device can both sample a color
atlas and accept copies into it. It tries BGRA8 first, then RGBA8. Each
probe creates a one-pixel texture inside a validation error scope. If
neither format works, selection proceeds to the next adapter. Pass
`Options.diagnostics` to capture per-adapter failures.

A skipped frame returns false. Handle `needsRedraw()` and device loss on the
window event thread. Suspend with `unconfigureSurface`, then resume with
`replaceSurface`. For a lost device the host schedules a retry after its
recovery delay (350 ms upstream), then calls `recover` or
`recoverWithContext`. The existing atlas handle survives and invalidates
cached glyphs. The pinned native runtime rejects the transient texture usage
bit despite defining it in the header. The renderer reuses the depth texture
and discards depth contents after each pass.

### Headless rendering

```zig
const renderer = try gpu.WgpuHeadlessRenderer.open(allocator, .{});
defer renderer.deinit();
const handle = renderer.platform();
try handle.renderScene(scene, device_size);
var image = try handle.renderSceneToImage(scene, device_size);
defer image.deinit();
```

`platform()` and `spriteAtlas()` return borrowed handles. Use
`intoPlatform()` to transfer ownership of the renderer on success.
`WgpuHeadlessRenderer.create(allocator, ctx)` shares an existing device.
Each measured `renderScene` contributes one sample to `takeGpuStats()`.
The latter drains accumulated samples, or returns `error.GpuStatsUnsupported`
when neither query type is available. Free the statistics with
`stats.deinit(allocator)`. Image captures do not add timing samples.

## Browsers

`src/wgpu/web.mjs` adapts typed WebGPU operations to the browser. It takes
a canvas lookup function and a getter for the current WebAssembly memory.
Use a secure context with WebGPU enabled. The application supplies its
normal WASI imports.

```js
import {createImports} from "./web.mjs";

let instance;
const host = createImports({
    getMemory: () => instance.exports.memory,
    getCanvas: id => canvases.get(id),
});
instance = await WebAssembly.instantiate(module, {
    env: { ...applicationImports, ...host.imports },
    wasi_snapshot_preview1: wasiImports,
});
await host.prepare(canvasId);
```

Then call `WebRenderer.init(allocator, canvas_id, device_size)` in Zig.
The Zig value owns its canvas and device handles. Call `resize`, `draw`
and finally `deinit`. Call `host.discard(id)` on cancellation before Zig
claims the preparation. The browser owns presentation. The synchronous
native buffer readback and GPU profiler are unavailable in this adapter.
An application with its own WebGPU ABI can inject an already prepared
device through `WgpuContext.fromWeb`. The integer texture transport accepts
instances without storage buffers. A separate browser WebGL implementation
is required on machines without WebGPU.

The browser fixture builds a wasm32-wasi module and serves it on loopback.
It starts Chrome with a temporary profile and the sandbox enabled, checks a
resized scene with an uploaded atlas sprite, validates every canvas pixel
and verifies handle release. Use Python 3.9 or newer.

```sh
python3 src/wgpu/browser_test.py /path/to/chrome
```

## Regenerating the ABI

`generate_abi.py` verifies both header hashes, runs Zig 0.17.1
`translate-c`, removes platform declarations and emits `abi.zig`.
The input files are [webgpu.h at 673658bc](https://github.com/webgpu-native/webgpu-headers/tree/673658bc2bd70ec39fc55ebe6bb0173cf6d0a603)
and [wgpu.h at v29.0.1.1](https://github.com/gfx-rs/wgpu-native/blob/v29.0.1.1/ffi/wgpu.h).
Their licenses are in `LICENSE-webgpu-headers` and `LICENSE-wgpu-native`.
Use the SDK's extracted header directory.

```sh
python3 src/wgpu/generate_abi.py /path/to/sdk/include/webgpu
zig fmt --check src/wgpu.zig src/wgpu/*.zig
```
