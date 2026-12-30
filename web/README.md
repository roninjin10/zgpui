# GPUI in a browser

This is the Zig port of [gpui_platform_web at 8033604](https://github.com/zed-industries/gpui/tree/8033604e6b36262fd4548998ff5d0091d824ff37/crates/gpui_platform_web). The example opens an ordinary GPUI Application and Window. A Div renders the text, a click listener invalidates the view and a focused input handler accepts composition and text edits. The example field demonstrates the platform callbacks and uses the field bounds for candidate placement.

## Build and run

Use Zig 0.17.1 at the repository root. Python is only needed for the local server and browser tests.

```sh
zig build web -j2
python3 -m http.server 8000 --bind 127.0.0.1 --directory zig-out/web
```

Open [the local example](http://127.0.0.1:8000/). It prefers WebGPU and falls back to WebGL2 if the browser cannot prepare a GPU device. Use `?backend=webgl2` or `?backend=webgpu` to require one backend. Use HTTPS or a loopback address for browser APIs that require a secure context.

Set `WindowOptions.titlebar.title` when opening the window to change the document title. Omitting it keeps the existing title. Opening in fullscreen requests a browser transition. Browsers may deny it without user activation. Read `isFullscreen()` after the browser confirms the transition.

The tests use an installed Chromium or Chrome with WebGL2 and WebGPU. The default lookup includes Chromium and Google Chrome on PATH and the conventional macOS Chrome application. To select a different installation, pass its executable path after `--`.

```sh
zig build test -j2
zig build web-test -j2
zig build web-test -j2 -- '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
```

The browser test starts a temporary profile with browser sandboxing enabled. A loopback server serves the compiled module, host files and synthetic HTTP responses. It checks rendered text and backgrounds, click invalidation, resizing, event delivery, pointer predictions, clipboard format order, fetch and timeout, and teardown with a request outstanding. On both backends it drives a real GPUI input field through marking, replacing, committing, cancelling and selecting UTF-16 text. It compares shaped advances and raster coverage to Canvas at 1×, 1.5× and 2×, checks UTF-8 byte offsets for mixed Arabic, Hebrew, Latin and emoji samples, and loads the repository’s regular and bold font fixtures. WebGL2 readback tests cover gradients, Gaussian and inset shadows, translucent and dashed borders, clipping, underlines, paths with both winding rules, glyph contrast, atlas reuse, and BGRA sprites. It uses synthetic clipboard items and never reads or writes the system clipboard. Native Zig tests run with an injectable host and cover dispatch, cancellation, viewport calculations, editing in UTF-16 units, font and glyph caches, and all 3,840 small replacement plans from the upstream test.

## Optional WebAssembly threads

Build both modules with `zig build web -Dweb-threads=true -j2`. The default build and default page use `hello_web.wasm`. To run the shared module, serve all files from a secure, cross-origin-isolated origin with `Cross-Origin-Opener-Policy: same-origin` and `Cross-Origin-Embedder-Policy: require-corp` on responses. The site's content security policy must allow the worker scripts. Cross-origin assets require CORS or an appropriate resource policy. This example serves the installed directory on loopback.

```sh
cd zig-out/web
python3 - <<'PYCODE'
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

class Isolated(SimpleHTTPRequestHandler):
    def end_headers(self):
        self.send_header("Cross-Origin-Opener-Policy", "same-origin")
        self.send_header("Cross-Origin-Embedder-Policy", "require-corp")
        super().end_headers()

ThreadingHTTPServer(("127.0.0.1", 8000), Isolated).serve_forever()
PYCODE
```

Open [the threaded example](http://127.0.0.1:8000/?threads). The host checks cross-origin isolation, workers, shared memory and `Atomics.waitAsync`, matching GPUI's capability requirements. If those checks fail or a worker cannot initialize, it loads the ordinary module. Read `app.threaded` to see which dispatcher started.

```js
const app = await start({
    threads: true,
    threadedWasm: new URL("./hello_web_threads.wasm", import.meta.url),
    workerCount: 2,
});
// Unmount before replacing the canvas or disposing application state.
await app.stop();
```

The default pool uses the browser's reported hardware concurrency with a minimum of two and a cap of 256. An explicit `workerCount` may select 1–256. Set the `allow_threads` option in `WebPlatform.create` to false to disable workers in the shared artifact. The host releases unused prepared workers after startup.

Each worker instantiates the same compiled module with imported shared linear memory. GPUI schedules background and blocking work through its priority queue. A dedicated executor starts a separate module worker. Zig's WASI thread entry initializes thread-local storage and the worker stack. Use `web.entry.allocator` and the root `os.heap.page_allocator` override from `example.zig` throughout a threaded application. Zig 0.17.1's standard Wasm allocator only supports single-threaded builds. The shared module starts at 16 MiB and grows to at most 2 GiB. Custom builds must keep the memory limits in `build/web.zig` and `threads.mjs` consistent.

DOM and graphics operations stay on the document thread. Create a sendable foreground handle with `executor.toSend()` there before handing it to a worker. Worker messages schedule foreground work, timers, idle callbacks and Fetch operations. The document suspends this mailbox on `pagehide` and drains it on `pageshow`. The worker may consume an owned Fetch stream or await `sendAsync`. Avoid synchronous waits on the document thread.

`await app.stop()` closes submissions, cancels pending work, wakes parked threads and waits for every started worker to return before disposing the guest. A running poll or blocking function must return cooperatively. Repeated calls share the same shutdown. If a worker traps, the host terminates the pool and releases browser bindings without reentering a potentially locked guest.

Run `zig build web-test -Dweb-threads=true -j2` to exercise both modules on WebGL2 and WebGPU. The threaded checks cover concurrent execution, TLS and stack isolation, worker startup failure, mailbox suspension, timer and idle work, dedicated executors, eight simultaneous 98,304-byte responses, timeout before and after headers, early abandonment and shutdown with running, sleeping and queued work.

## Embedding

`build/web.zig` defines `add(b)`. By default it builds a single-threaded `wasm32-wasi` executable with no process entry point, exports linear memory and installs the module, JavaScript files and page in `zig-out/web`. For a custom executable, change the entry file to your application and keep the module imports from that build step. `web/example.zig` shows the exported functions, allocator, panic handler and logging options.

```js
import {start} from "./host.mjs";

const app = await start({
    canvas: document.querySelector("canvas"),
    wasm: new URL("./hello_web.wasm", import.meta.url),
    backend: "auto",
});
// When unmounting the application
await app.stop();
```

Set a CSS width and height for the canvas. Its drawing buffer follows the measured device-pixel content box or rounded CSS dimensions times device scale. A ResizeObserver callback requests presentation before the browser paints the new size. Zero-size canvases retain their previous backing store and defer drawing until visible. If an axis exceeds the device texture limit the host clamps its physical dimension and adjusts logical bounds so the device scale remains correct. The host awaits GPU preparation before calling `gpui_start(preference)`. Preference 1 selects WebGPU and 2 selects WebGL2. Return zero on success. The host calls `gpui_stop()` to release resources after any returned startup status, including a nonzero result. Allow partial cleanup on startup failure. Call `web.entry.exportHost()` at comptime for the allocation, release and event exports. The host supports one canvas and one top-level window per instance. Reopening a closed window requires a fresh instance. The canvas retains its browser context type, so use a fresh canvas when switching backends.

[The example](example.zig) calls `gpui.gpui_platform.webInit()` with the executable’s logging and panic hooks installed, then `applicationWithWebBackend(allocator, web.entry.io(), preference)`. The returned application owns its platform. Use `singleThreadedWeb(allocator, web.entry.io())` to opt out of workers with automatic renderer selection. `web.entry.current()` borrows the active host until shutdown.

For direct configuration, `WebPlatform.create(allocator, web.entry.io(), options)` returns a pinned backend. Its `platform()` method borrows it. Destroy the backend after the application and all window owners release it. A platform produced with `Platform.initPinned` takes over that lifetime on success. Window callbacks and retained frame wakers can outlive individual dispatches. The host aborts listeners, timers and pending reads on shutdown. Browser promise callbacks reference numbered operations. All packet byte slices are borrowed for a single call.

## Remote images

The Fetch transport requires ASCII header values. For duplicate names, including names that differ only in case, the browser receives the last value. Other HTTP transports can preserve repeated fields.

Install the platform’s Fetch transport during launch to use HTTP images with
the ordinary image element, cache and decoder. The platform must outlive
the application and any outstanding requests.

```zig
var client = try platform.fetchHttpClient().httpClient();
defer client.deinit();
try cx.setHttpClient(client);
```

An explicit `gpui.SharedUri.newStatic("/badge.png")` also accepts a relative
same-origin URL. The [browser example](example.zig) shows the complete setup.
The loader streams up to 32 MiB, rejects oversized successful responses and
keeps at most the first KiB of an error body for diagnostics. Dropping a
pending load cancels Fetch. A streaming client exposes `openStream` and
returns `error.AsyncTransportRequired` from synchronous `send`.

## Services and constraints

* The default browser scheduler uses foreground tasks, timers and idle callbacks on the main event loop. Dedicated threads require the optional threaded build. `web.entry.io()` supplies clocks and randomness. The WASI adapter exposes no local files, environment variables or blocking network calls.
* `fetchHttpClient().send(request)` consumes the request and returns an owned stream. Poll its headers and body with a scheduler waker, then release the stream with `deinit()`. The queue pauses at eight chunks. `sendAsync(request)` collects a response in a scheduler task. Timeout and cancellation abort the underlying Fetch request. Browser credentials, redirect handling and CORS apply. The browser controls the wire User-Agent. This API cannot implement synchronous network I/O on the browser main thread.
* The hidden textarea mirrors a bounded UTF-16 range around the live editor selection, supports composition and accounts for changing visual viewport and safe-area insets. Clipboard reads must begin in a user gesture. The browser controls paste permissions.
* The default text engine uses browser shaping, font fallback and bidi layout. A hidden, isolated DOM row provides grapheme positions in visual order. Zig keeps UTF-8 byte indices and sends UTF-16 offsets to DOM ranges. Canvas 2D measures ink and font extents and paints the shaped text into atlas masks. Custom hosts without the DOM shape operation fall back to measuring individual graphemes.
* Mask generation shares a word across neighboring graphemes and crops at interior pixel boundaries. Context ends at font or direction changes, spaces, standalone emoji and CJK cells. A long sequence uses windows of up to 64 graphemes with four neighboring graphemes of context on each interior edge. Each visible cell has one owner. Lines use a left-to-right paragraph base, with distinct right-to-left masks for reversed runs. Very long contextual substitutions and fractional coordinates can differ between DOM layout and Canvas. Browser-managed fonts do not expose native glyph IDs.
* A borrowed `Options.native_text` shaper must outlive the platform. It gets the first shaping pass. `Options.fallback` controls replacement of eligible missing emoji and CJK clusters with Canvas masks. The default policy is emoji. Native baseline, metrics and existing color glyphs are preserved.
* For registered fonts the browser backend checks the OpenType character map of each candidate face. It can report unresolved graphemes through `App.onMissingGlyphs`, apply `Options.fallback` and pick up added fonts on a subsequent layout. A character map describes nominal coverage and cannot predict every shaping substitution. CSS-only fonts expose no character map to the browser backend, so the browser selects those fallbacks and exact missing-glyph reports are unavailable for them.
* Browser font installation reads the first face of each SFNT file and distinguishes weight and style using OpenType metadata. Use the application's `textSystem().addFonts` to invalidate cached layouts. When document fonts finish loading asynchronously, the platform invalidates browser metrics and requests a redraw. Assign `WebPlatform.on_fonts_changed` as in `example.zig` to refresh the application's text caches as well.
* WebGPU uses the shared GPUI renderer. WebGL2 uses the same packed records and draw order. It decodes each scene batch from instanced integer attributes. The vertex shader clips axis-aligned geometry before rasterization, preserving original texture coordinates. Transformed glyphs use a device-space clip after sampling. Binned paths use a floating-point curve texture, with dual-ray winding and endpoint correction in the fragment shader. Premultiplied source-over blending supports opaque and transparent windows, translucent borders, and inset shadows. WebGL2 requests grayscale text because it lacks dual-source blending. As on WebGPU, the WebGL2 renderer skips native view and video records because there is no browser handle for them. Browser-owned features such as OS path prompts, program restart, credential storage and idle-sleep prevention have the upstream web limitations.

The Unicode 16 emoji property ranges are checked in. To regenerate them from a local copy of GPUI's pinned `unicode-properties` 0.1.3 tables, run `python3 web/generate_emoji.py path/to/unicode-properties-0.1.3/src/tables.rs` and `zig fmt src/web/emoji.zig`. The library has no Rust runtime or build dependency.

## WebGL2 host protocol

The browser host and Wasm module must come from the same build. Data views are borrowed for the duration of one host call. The method numbers are in \`src/web/host.zig\`, and the binary layouts are asserted in \`src/scene/paint.zig\` and \`src/path/curve.zig\`.

* Begin (63) carries an opaque-window flag and four gamma correction ratios. End (64) checks submission errors and drops unused atlas pages. The JavaScript renderer exposes cumulative draw and tile upload counts, plus the current page count, in \`stats\`.
* Occlusion (75) sends pre-clipped solid rectangles front to back. Each record carries four bounds values, HSLA color, and the original quad depth. The ordinary pass blends all other content in scene order, using a strict greater-depth test without depth writes. Surfaces with insufficient depth precision use the ordered pass alone. Browser tests compare every pixel of a clipped, overlapping scene with and without the depth pass.
* Quads (65), shadows (68), and underlines (69) carry contiguous records. Paths upload a curve array (72) and then a paint record and tile array (66 with flag 1). Hosts can also submit individual coverage masks using 66 with flag 0.
* Probe (73) carries an atlas tile, its page generation and dimensions. A return value of 2 requests the tile bytes in a second call. The page generation prevents stale reads after eviction. Sprite batches (67) refer to resident tiles. The packed CPU atlas stays available for reupload after WebGL context restoration. A failed upload or submission defers the frame.

### Installed browser fonts

GPUI enumerates sorted, unique family names from files registered by the application. Browser-managed system fonts remain available through CSS. For installed SFNT faces the adapter reads Unicode coverage, spacing, color tables, vertical metrics, font units and bounds from the selected file. Explicit fallback families take priority, excluded faces are skipped, and an alternative style can supply a missing character. The browser still handles shaping and final device-scale ink extents. The CSS system family uses IBM Plex Sans when registered, matching the upstream web default.

Feature settings are applied to DOM shaping spans. Canvas uses its kerning and caps properties, and registered fonts get private, style-matched FontFace instances on browsers supporting \`FontFace.featureSettings\`. Arbitrary feature toggles for browser-managed fonts depend on Canvas support. The host releases private instances when a face changes or the application stops.

Custom text hosts receive a CSS font shorthand followed, when needed, by a tab and CSS feature settings. Shape packets (38) contain one such descriptor per line. Measure (34) and raster (35) use flag bit 2 for right-to-left masks. The low two raster bits continue to select alpha, BGRA color, or replicated coverage.

Adapter query (74) reports the browser's maximum texture dimension, or its public renderer and WebGL version strings when flag 1 is set. The host respects the browser's masking of device information. WebGL2 suspends frame requests on context loss and repaints from retained tiles on restoration. A GPU cache miss uploads the full image allocation so all cropped sprites sharing its ID have valid pixels. WebGPU device loss stops frame requests and emits one warning. Reload the page to create a new device. The browser suite checks shared crops and WebGPU device loss, and exercises WebGL2 restoration where the context loss extension is available.
