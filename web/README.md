# GPUI in a browser

This is the Zig port of [gpui_platform_web at 8033604](https://github.com/zed-industries/gpui/tree/8033604e6b36262fd4548998ff5d0091d824ff37/crates/gpui_platform_web). The example opens an ordinary GPUI Application and Window. A Div renders the text, a click listener invalidates the view and a focused input handler accepts composition and text edits. The example field demonstrates the platform callbacks and uses the field bounds for candidate placement.

## Build and run

Use Zig 0.17.1 at the repository root. Python is only needed for the local server and browser tests.

```sh
zig build web -j2
python3 -m http.server 8000 --bind 127.0.0.1 --directory zig-out/web
```

Open [the local example](http://127.0.0.1:8000/). It prefers WebGPU and falls back to WebGL2 if the browser cannot prepare a GPU device. Use `?backend=webgl2` or `?backend=webgpu` to require one backend. Use HTTPS or a loopback address for browser APIs that require a secure context.

The tests use an installed Chromium or Chrome with WebGL2 and WebGPU. The default lookup includes Chromium and Google Chrome on PATH and the conventional macOS Chrome application. To select a different installation, pass its executable path after `--`.

```sh
zig build test -j2
zig build web-test -j2
zig build web-test -j2 -- '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
```

The browser test starts a temporary profile with browser sandboxing enabled. A loopback server serves the compiled module, host files and synthetic HTTP responses. It checks rendered text and backgrounds, click invalidation, resizing, event delivery, pointer predictions, clipboard format order, fetch and timeout, and teardown with a request outstanding. On both backends it drives a real GPUI input field through marking, replacing, committing, cancelling and selecting UTF-16 text. It compares shaped advances and raster coverage to Canvas at 1×, 1.5× and 2×, checks UTF-8 byte offsets for mixed Arabic, Hebrew, Latin and emoji samples, and loads the repository’s regular and bold font fixtures. It separately checks WebGL2 gradients, shadows, clipping, underlines, path masks and BGRA sprites. It uses synthetic clipboard items and never reads or writes the system clipboard. Native Zig tests run with an injectable host and cover dispatch, cancellation, viewport calculations, editing in UTF-16 units, font and glyph caches, and all 3,840 small replacement plans from the upstream test.

## Embedding

`build/web.zig` defines `add(b)`. It builds a single-threaded `wasm32-wasi` executable with no process entry point, exports linear memory and installs the module, JavaScript files and page in `zig-out/web`. For a custom executable, change the entry file to your application and keep the module imports from that build step. `web/example.zig` shows the exported functions, allocator, panic handler and logging options.

```js
import {start} from "./host.mjs";

const app = await start({
    canvas: document.querySelector("canvas"),
    wasm: new URL("./hello_web.wasm", import.meta.url),
    backend: "auto",
});
// When unmounting the application
app.stop();
```

Set a CSS width and height for the canvas. Its drawing buffer follows the measured device-pixel content box. The host awaits GPU preparation before calling `gpui_start(preference)`. Preference 1 selects WebGPU and 2 selects WebGL2. Return zero on success. `gpui_stop()` releases the application's resources. Call `web.entry.exportHost()` at comptime for the allocation, release and event exports. The host supports one canvas and one top-level window per instance. Reopening a closed window requires a fresh instance. The canvas retains its browser context type, so use a fresh canvas when switching backends.

`WebPlatform.create(allocator, web.entry.io(), options)` returns a pinned backend. Its `platform()` method borrows it. Destroy the backend after the application and all window owners release it. A platform produced with `Platform.initPinned` takes over that lifetime on success. Window callbacks and retained frame wakers can outlive individual dispatches. The host aborts listeners, timers and pending reads on shutdown. Browser promise callbacks reference numbered operations. All packet byte slices are borrowed for a single call.

## Services and constraints

* The browser scheduler runs on the main event loop using foreground tasks, timers and idle callbacks. Dedicated worker threads are unavailable in this single-threaded build. `web.entry.io()` supplies clocks and randomness. The WASI adapter exposes no local files, environment variables or blocking network calls.
* `fetchHttpClient().send(request)` consumes the request and returns an owned stream. Poll its headers and body with a scheduler waker, then release the stream with `deinit()`. The queue pauses at eight chunks. `sendAsync(request)` collects a response in a scheduler task. Timeout and cancellation abort the underlying Fetch request. Browser credentials, redirect handling and CORS apply. The browser controls the wire User-Agent. This API cannot implement synchronous network I/O on the browser main thread.
* The hidden textarea mirrors a bounded UTF-16 range around the live editor selection, supports composition and accounts for changing visual viewport and safe-area insets. Clipboard reads must begin in a user gesture. The browser controls paste permissions.
* The default text engine uses browser shaping, font fallback and bidi layout. A hidden, isolated DOM row provides grapheme positions in visual order. Zig keeps UTF-8 byte indices and sends UTF-16 offsets to DOM ranges. Canvas 2D measures ink and font extents and paints the shaped text into atlas masks. Custom hosts without the DOM shape operation fall back to measuring individual graphemes.
* Mask generation shares a word across neighboring graphemes and crops at interior pixel boundaries. Context ends at font or direction changes, spaces, standalone emoji and CJK cells, or 64 graphemes. Very long joining sequences can differ at these boundaries. Browser layout and Canvas may round fractional coordinates differently. Lines use a left-to-right paragraph base. The browser backend has no access to native glyph IDs or arbitrary OpenType feature controls.
* A borrowed `Options.native_text` shaper must outlive the platform. It gets the first shaping pass. `Options.fallback` controls replacement of eligible missing emoji and CJK clusters with Canvas masks. The default policy is emoji. Native baseline, metrics and existing color glyphs are preserved.
* Browser font installation reads the first face of each SFNT file and distinguishes weight and style using OpenType metadata. Use the application's `textSystem().addFonts` to invalidate cached layouts. When document fonts finish loading asynchronously, the platform invalidates browser metrics and requests a redraw. Assign `WebPlatform.on_fonts_changed` as in `example.zig` to refresh the application's text caches as well.
* WebGPU uses the shared GPUI renderer. The WebGL2 fallback consumes the same scene records, uses dual-ray path coverage in Zig and renders quads, shadows, underlines and atlas tiles through GLSL. Shadow blur, dashed borders and subpixel coverage are approximations on WebGL2. Native video surfaces have no browser handle. Browser-owned features such as OS path prompts, program restart, credential storage and idle-sleep prevention have the upstream web limitations.

The Unicode 16 emoji property ranges are checked in. To regenerate them from a local copy of GPUI's pinned `unicode-properties` 0.1.3 tables, run `python3 web/generate_emoji.py path/to/unicode-properties-0.1.3/src/tables.rs` and `zig fmt src/web/emoji.zig`. The library has no Rust runtime or build dependency.
