# zgpui

A Zig rewrite of [GPUI](https://gpui.rs/), the GPU-accelerated UI framework from Zed Industries.

Build applications with Zig 0.17.1 on macOS, Windows, Linux and FreeBSD. The application library has no Rust build or link dependency. See the [platform guide](docs/platforms.md) for native dependencies, the [browser host](web/README.md) for Wasm and the [experimental iOS host](examples/ios/README.md) for UIKit.

Pin a commit when you install the package. There is no stable release yet. Check the [changelog](CHANGELOG.md), the [Rust migration guide](docs/rust-api.md) and the [verification matrix](#verification-matrix) when choosing a revision.

## Start a desktop application

Install [Zig 0.17.1](https://ziglang.org/download/). On Linux and FreeBSD, also install the [development libraries](src/linux_native/README.md#build-requirements) and the [WebGPU runtime](src/wgpu/README.md). To try the [Hello World view](examples/hello_world.zig) from a checkout, run `zig build hello_world -- --window`.

For a new project, start in an empty directory. These commands pin the source archive to the current commit on `main`. Keep the URL and content hash saved in `build.zig.zon`.

```sh
zig init
revision=$(git ls-remote https://github.com/roninjin10/zgpui.git refs/heads/main | cut -f1)
zig fetch --save=zgpui "https://github.com/roninjin10/zgpui/archive/$revision.tar.gz"
```

In the generated `build.zig`, add these lines immediately before `b.installArtifact(exe);`.

```zig
const ui = b.dependency("zgpui", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zgpui", ui.module("zgpui"));
```

Windows builds inherit [GPUI’s application manifest](build/windows/gpui.manifest.xml) for per-monitor DPI scaling and native prompt dialogs. If your application already embeds a manifest, [disable the packaged resource](docs/platforms.md#windows) and merge the required settings into yours.

Use `@import("zgpui")` in your executable. In the new project, replace the generated `src/main.zig` with the packaged example. Run it once in a virtual window to check the first frame, then open the native window.

```sh
cp zig-pkg/zgpui-*/examples/hello_world.zig src/main.zig
zig build run -- --headless
zig build run -- --window
```

The headless run checks that the first frame has at least seven quads and exits with status zero. No window or console output is expected. The native run shows **Hello, World!** and six colored blocks. Close that window to exit. If the example copy fails because you have several revisions in `zig-pkg`, use the directory matching the hash in `build.zig.zon`.

The view's `render` method builds the element tree on each update. Change `"World"` in `makeRoot` to update the greeting. The window owns the returned entity and releases it when closed. The [standalone consumer tests](tools/package/README.md) exercise the installed module with private caches.

Continue with [Build an interactive Zig application](docs/application.md) to handle clicks, add a keyboard shortcut, and test the counter in a virtual window.

- [State, views and tasks](docs/runtime.md) covers ownership, subscriptions, async updates and leak checks.
- [Focus, actions and text input](docs/input.md) follows a keystroke through the window and the editor.
- [Make controls accessible](docs/accessibility.md) shows how to expose names, actions and virtual children.
- [Platform setup](docs/platforms.md) covers backend selection, system dependencies and startup problems.

## Update a pinned dependency

Save a clean revision of your app, including `build.zig.zon`. Read the [changelog](CHANGELOG.md) and check the Zig version and platform dependencies for your target revision. During development, an update can require source changes.

To try the latest commit on `main`, run these commands in your **existing application**. To try a specific commit, assign its full SHA to `revision` instead.

```sh
revision=$(git ls-remote https://github.com/roninjin10/zgpui.git refs/heads/main | cut -f1)
zig fetch --save=zgpui "https://github.com/roninjin10/zgpui/archive/$revision.tar.gz"
git diff -- build.zig.zon
zig build
```

Zig warns that it is replacing the dependency named `zgpui`. Verify the archive URL and new content hash. Keep your own `src/main.zig` and the existing import in `build.zig`. Run your app's tests and check the first frame again. With the starter above, `zig build run -- --headless` should still exit with status zero. Commit the updated manifest alongside any application changes.

To roll back, restore the previous manifest and any source changes made for the update from the saved revision. Rebuild and repeat the same checks. Cached packages can coexist in `zig-pkg` because Zig selects the package by its hash.

## Browse the API

From a source checkout, generate a searchable reference and serve it on the loopback interface.

```sh
zig build docs
python3 -m http.server --bind 127.0.0.1 --directory zig-out/docs 8000
```

Open [the package index](http://127.0.0.1:8000/) or jump to [App.openWindow](http://127.0.0.1:8000/#zgpui.App.openWindow). The reference includes declarations, doc comments and links to the Zig source. Press Ctrl+C in the terminal to stop the server.

## Run the checks

Use [Zig 0.17.1](https://ziglang.org/download/). The package includes [Zafi](https://github.com/Addonay/zafi/tree/fcc8d7e9db3a3c7962f472fe48aa0b64b5f116be), a Zig port of the Taffy layout engine. Its [source and license](vendor/zafi) are pinned in the repository so builds work offline. From a clean checkout, run the following commands.

```sh
zig build check test --summary all
zig build test -Doptimize=ReleaseSafe --summary all
zig build actions
zig build keymap
zig build entities
zig build hello_world
zig run tools/style/generate.zig -- check
```

The [actions example](examples/actions.zig) imports the library as a consumer, registers an action with a typed parameter, decodes JSON, and prints `editor::SelectNext replace_newest=true`. It exits with an error if the type or value is wrong. No window or system permissions are needed for this example.

The [keymap example](examples/keymap.zig) checks that a two-stroke shortcut stays pending until the second key arrives and prints `editor::Comment` when it matches the active editor context.

The [entities example](examples/entities.zig) updates a counter twice inside one transaction. Its observer runs after both writes and prints `count=2 notifications=1`.

## Deterministic tests

[`gpuiTest` and `propertyTest`](src/property_test.zig) inject borrowed app or
visual contexts into a test function. Strategies supply the remaining arguments.
Each shrink attempt starts fresh apps with the same scheduler seed. The runner
retries Zig errors and persists failing cases. A panic terminates the process.

```zig
const std = @import("std");
const ui = @import("zgpui");

test "generated coordinates survive an axis query" {
    const Check = struct {
        fn compare(x: i32, y: i32) !void {
            const point = ui.Point(i32).init(x, y);
            try std.testing.expectEqual(x, ui.along(&point, .horizontal));
            try std.testing.expectEqual(y, ui.along(&point, .vertical));
        }
    };
    try ui.propertyTest(std.testing.allocator, std.testing.io, "point axes", .{}, .{}, Check.compare);
}
```

Set `SEED` and `ITERATIONS` for deterministic scheduling. To reproduce a
shrunk failure, pass its printed token as `GPUI_PROPTEST_REPLAY`. The token
belongs to Zig’s generator and replay format.

## Example gallery

List all 47 examples from the pinned GPUI release, then launch one in a native window.
Each example also has a build step named after its Cargo target.

```sh
zig build gallery -- --list
zig build gallery -- view_example
zig build drag_drop -- --headless
zig build examples-test install-gallery -j2
python3 tools/examples.py
```

The [example check](tools/examples.py) matches the installed gallery to the pinned
inventory and runs each entry in its own process with virtual windows. The headless
path uses local fixtures for native controls and external services. For example,
`native_view` uses a virtual attachment for keyboard and occlusion tests. Its
interactive version embeds WebKit on macOS. The `layer_shell` desktop path needs a
Wayland compositor that implements the layer shell protocol. See the
[media credits](examples/media/README.md) for the embedded assets.

## Render a view

The [Hello World example](examples/hello_world.zig) uses an entity that returns a styled column containing text and six blocks. Run `zig build hello_world` to draw it offscreen and check the scene. On a Mac with a Metal device, run `zig build hello_world -- hello.png` to write a 1000 × 1000 PNG using Core Text, Metal and ImageIO. The portable test path uses the no-op text backend on non-Apple hosts, so it checks layout and geometry only.

Create a window with `try Window.create(&app, &text_system, config)`. Both objects and any borrowed atlas must outlive the window and keep stable addresses. Call `window.destroy()` before tearing them down. A root built outside a draw can be transferred to `window.draw(root)`. A function passed to `window.render(builder)` builds the root inside the frame arena. Both calls return a borrowed scene. Read it before the next draw, or use `window.scene()` to recover the last published scene after an error.

Fluent builders consume their receiver. Passing an element or an entity to a parent or window transfers ownership. Clone a handle to keep a separate reference. Use `.id(...)` for containers with persistent interaction state. Borrowed text slices must stay valid through layout. Use `SharedString` for text made in a temporary buffer. Methods that can fail during fluent construction store the failure for `check()` or layout.

## Protocols and ownership

Use `const ui = @import("zgpui").prelude;` for the common adapters.
`ui.IntoElement(Window, T).Element` gives the concrete drawable type.
A component can supply `render(self, window, app)` and use
[`deriveIntoElement`](src/element_traits.zig) to defer rendering to layout.
Passing optional children consumes their contents. A child slice transfers the
entries and leaves the slice storage with the caller.

[`appContext(cx)`](src/app_context.zig) adapts synchronous, asynchronous and
window contexts. Use `DeriveWindowContext` to delegate through named fields
of an application-specific context. Use [`Inventory`](src/action_registry.zig)
to collect actions at compile time. Its iterator exposes schemas and aliases
without building an application.

Wrap a scheduler future with `try withTimeout(future, duration, &background)`.
The returned future owns the timer and cancels the losing operation. Call
`take()` on the result to transfer a completed output or get `error.Timeout`.
[`blockOn`](src/util/block_on.zig) waits for a native future using its waker.
It does not pump a UI dispatcher.

## Application lifetime

Use `App.init(allocator, io)` for synchronous work and `ApplicationHandle.init(allocator, io)` for stable storage shared with callbacks. A strong handle owns the application. `toAsync()` creates a weak, main-thread reference. Its `tryRead` and `tryUpdate` methods report conflicting borrows, shutdown, and release. Call `deinit` on every owned handle and subscription. Call `detach` on a subscription when the app should keep it for the lifetime of the observed object.

Nested entity updates share one queue. Notifications coalesce until dispatch, while typed events keep their order. The outer update delivers callbacks after mutable entity access ends. Use `checkEffects()` to retrieve the first deferred failure. Call `flush()` to process effects and released entities queued outside an update.

## Hosted windows and assets

On macOS, Windows, Linux or FreeBSD, run `zig build hello_world -- --window` to open a centered native window using Metal, Direct3D 11 or WebGPU. Close the window to exit. To exercise the native event loop without a desktop, run `zig build hello_world -- --headless`. That mode checks the first virtual frame and then closes the window. The example selects `.last_window_closed` as its quit policy.

```zig
var app = try gpui.gpui_platform.application(allocator, io);
defer app.deinit();
try app.run(launch);
```

On a Mac with a display server, run `zig build appkit-test` to check a hidden NSWindow. The test verifies the title, borrowed AppKit handles, Metal readback, accessibility activation, a button press and teardown. It queries the application's own accessibility objects directly.

For a headless process use `gpui.headless(allocator, io)`. The native factory owns the platform and keeps its address stable through the last release. The macOS factory uses GPUI’s internet-password Keychain schema for explicit credential operations. To use an app-specific generic-password service, pass `gpui.apple_keychain.store` to `MacPlatform.init` and supply the resulting platform to `Application.init`. Tests use synthetic credentials only.

Call `cx.setMenus(menus)` with borrowed menus. The application copies them, validates commands against the current key context and sends actions to the active window. Opening a menu clears pending shortcuts. Window actions run at the end of the current update. Without an active window, dispatch goes directly to global listeners.

Create an `Application` with `try Application.init(allocator, io, platform)`. The platform supplies the foreground executor and the text system. Keep any borrowed backend at a stable address until after `application.deinit()`. Pass a launch function accepting `*App` to `application.run`. Call `cx.openWindow(options, builder)` in that function. The builder receives `*Window` and `*App` and returns an entity whose `render` method builds the view. A typed `WindowHandle(T)` identifies the window without keeping it open. Closing it invalidates later updates. Use `application.check()` to retrieve failures from deferred callbacks.

Use `Application.initWithOptions` to provide an asset source, file system, image decoder, HTTP client, clipboard format preferences, initial windowing mode or quit policy. Providers must support background use. The app retains shared providers and borrows the resources behind borrowed ones. Use a thread-safe allocator. The default file system reads local paths. URI loading requires an HTTP client. Apple hosts use ImageIO by default. Other hosts use the [portable raster codec](src/image_codec/README.md). Its format support and limits vary by image subtype.

A stable ID lets `img(Window, allocator, source)` retain animation timing and show a delayed placeholder. For an embedded icon use `(try svg(Window, allocator)).path("icon.svg")`. Direct SVG byte input never opens external files. Path-backed SVG may ask the supplied file system for referenced paths, including absolute paths and parent directories. Use a restricted file provider for untrusted documents. See [the pinned SVG dependencies](vendor/svg/README.md) for licenses and rendering constraints.

Linux and FreeBSD text use Fontconfig, FreeType, HarfBuzz and FriBidi. The Linux test suite also uses DejaVu fonts. Windows text uses DirectWrite. The Windows renderer uses Direct3D 11 and compiles HLSL through D3DCompiler 47 unless the caller supplies a shader archive.

On iOS, the [platform module](src/ios.zig) expects a single UIKit scene with `GPUIIosSceneDelegate`. The factory always uses UIKit on iOS, including when called through the headless entry point. Use [the iOS Simulator example](examples/ios/README.md) to exercise UIKit startup, Metal presentation, touch delivery and native text editing. The simulator cannot verify physical touch hardware.

The [WebGPU backend](src/wgpu/README.md) supports offscreen readback, native surfaces and browser canvases. Native use needs the matching wgpu-native shared library. The linked guide includes checksums, ownership rules and optional GPU tests.

On [FreeBSD](src/linux_native/README.md#freebsd) or Linux, install the [X11 and Wayland development packages](src/linux_native/README.md#build-requirements) before building. For a visible window install the matching WebGPU runtime. The native factory selects a display using the process environment. To run without a compositor pass `--headless`. The [isolated desktop test](src/linux_native/README.md#isolated-linux-ci) uses Xvfb and Weston.

Run `zig build web` to create the [browser example](web/README.md). Run `zig build web-test` with Chrome available to exercise both browser renderers. The default build uses single-threaded WebAssembly. For the [shared-memory build](web/README.md#optional-webassembly-threads), use `zig build web-test -Dweb-threads=true` and serve the application with cross-origin isolation. The default browser host uses Canvas to shape text and FontFace to load installed fonts. OpenType feature support depends on the browser. WebGL2 uses grayscale glyph coverage and restores the atlas after context loss.

## Lifecycle and embedding

Use `try cx.openWindowTask(options, builder)` for foreground submission with retained options. A successful submission owns the builder value. Keep pointer builders alive until completion. Dropping the task cancels pending work. Use `try cx.debugState(allocator)` for an owned JSON snapshot and free the returned bytes with the same allocator. Treat the snapshot as private, since it may include window titles.

The application owns the host and its native callback registrations. Keep the subscription returned by `onAppLifecycle`, `observeDisplays`, `onWindowClosed` or another observer, or call `detach()` on it. Callback arguments are borrowed through the call. A window close handler can open a replacement before the last-window quit policy runs. Restart observers can change the path and arguments for one restart. The application copies those strings.

During an event or update callback, call `try window.root(MyView)` to obtain an owned entity for the current root. Release it with `deinit()`. A missing root returns null and a type mismatch returns `error.TypeMismatch`. Outside a callback, use `try handle.read(app)` or `try handle.update(app, callback)`. The handle rejects access while the window is already being updated.

For native interoperation use `window.nativeWindowHandle()` or `window.nativeDisplayHandle()` on the owning thread. These handles are borrowed until surface replacement or teardown. An offscreen window can return `error.HandleUnavailable`. Use `window.windowHandle()` for the GPUI root.

To host GPUI from another event loop, call `try application.runEmbedded(launch)` on a platform that returns after launch. Success transfers ownership to the returned `ApplicationHandle`. Release the handle with `deinit()` and avoid reusing the original application. A handle can open a window between updates. Inside an update use the supplied `App` instead. Weak async handles report `error.Released` after the last owner goes away.

Quit handlers run once and can return a future with `Output = void`. Native teardown closes the windows and polls the futures under one 200 ms deadline. A timeout is reported through `application.check()` or `application.shutdown()`. The web host schedules the futures without blocking its event loop.

Use the [typed context hooks](src/app/context_hooks.zig) to observe focus, window changes, keystrokes, pending input, actions and lifecycle events from an entity. The subscription keeps a weak reference to its target. For work that outlives the current update, `Context(T).spawn` lends a weak entity handle and an async app handle to your closure. App windows share the active drag. Clone a drag value before holding it across an update.

### Replacing views in a development build

Declare `pub const gpui_hot_reload = true;` at the root of the executable. Call `gpui.hot_reload.install` on the UI thread with the build and process IDs. Register typed renderers with `Patch.view` or `Patch.component`. Between frames, pass the table to `publish` with both IDs and a newer revision. A successful publication consumes the table and invalidates cached views. An empty table restores the original renderers. Entity state stays in place.

The [development host](src/hot_reload.zig) supplies already loaded Zig functions with the original state layout and keeps them loaded through shutdown. See [the replacement tests](src/hot_reload/tests.zig) for working examples.

A native application can also subscribe to a local Dioxus development server. Call `gpui.hot_reload.Endpoint.fromEnvironment(env, process_id)` with the process environment map and current PID. It reads `DIOXUS_DEVSERVER_IP`, `DIOXUS_DEVSERVER_PORT` and an optional `DIOXUS_BUILD_ID`. If an endpoint is present, call `try gpui.hot_reload.connect(cx, endpoint, host)` on the foreground thread. The application’s `std.Io` must support concurrent work and outlive the application.

The [client](src/hot_reload/development.zig) filters notifications by build and process, then invokes `Host.prepare` between foreground updates with borrowed metadata and a fresh patch. Use a trusted local registry to select Zig functions. The library never loads paths or calls addresses received from the server. Rust Subsecond binaries are ABI-incompatible. Keep the host context alive through disconnect or application teardown. Call `gpui.hot_reload.disconnect(cx)` before reconnecting. Disconnect joins the worker and preserves the last published patch.

## Upgrading

Run `zig version` if a compiler or build API error occurs. Use the pinned version and a clean project cache. Build products in `.zig-cache` and `zig-out` are disposable. There is no prior stable release or persisted application state managed by the package. Keep the dependency URL and hash together in version control. To update, run the archive fetch command again with the new commit, review the changes to `build.zig.zon`, then run the application’s tests and the headless starter in Debug and ReleaseSafe. Keep local application edits in `src`. To roll back, restore the previous manifest and any corresponding application changes from version control and rebuild. See the [changelog](CHANGELOG.md) for API changes.

## Styling

To check or regenerate the fluent API, run `zig run tools/style/generate.zig -- check` or `zig run tools/style/generate.zig -- update`. The generated methods are ordinary Zig declarations. An element implementing `style(self: *@This()) *StyleRefinement` can use `gpui.styled(element).flex().px4().textSm().finish()`. Keep borrowed font names and shadow slices alive while the style is in use.

## Visual comparisons

The [visual catalog](src/visual_tests/README.md) draws 29 scenes at several scale
factors and across different input states. It produces 174 PNGs with a manifest.
Run `zig build visual-test` for invariants and use `compare_scenes` to compare
independent Rust and Zig captures. A passing invariant run checks repeatability,
translation, cached frames and atlas pressure. Assess pixel parity with a reference
render on the same platform.

## Benchmarks

The benchmark program includes the primitive, text, atlas, focus, tree, dashboard, workspace and inspector workloads. List cases without opening a display, then measure matching cases in an optimized build.

```sh
zig build bench-test
zig build install-bench -Doptimize=ReleaseFast
zig-out/bin/zgpui-bench --suite tree --list
zig-out/bin/zgpui-bench --suite core --cpu --filter Primitives/scene/grid-256
zig-out/bin/zgpui-bench --suite real --require-gpu --smoke
```

Use `--smoke` for a short correctness run. Only calibrated runs supply performance data. CPU scene measurements exclude GPU submission. Native frame workloads require a supported offscreen device. See [the benchmark guide](tools/benchmarks/README.md) for seeds, counters and the paired Rust comparison.

## Parity target

The reference is [zed-industries/gpui at 5a09cf5](https://github.com/zed-industries/gpui/tree/382e75c69b01a2f2b61de72a81195227dd617765). The source inventory includes all directories in the upstream crates tree, its main public exports across conditional builds, the runnable examples, and visual scenes.

```sh
zig build consumer-test
python3 tools/reference.py --missing --require-mapping
# Check the inventory and extract comparison sources using only Python and Git
python3 tools/reference.py --checkout ../gpui --check-sources
python3 tools/methods/check.py --checkout ../gpui
```

The [method inventory](tools/methods/README.md) pairs public Rust methods with callable Zig declarations and typed adapters. The consumer suite checks these from a separate module. For layout, run `python3 tools/layout/compare.py --checkout ../gpui` to compare four frames per tree. See [measurement caching](tools/layout/README.md#parent-height-and-cached-measurements) for the default GPUI behavior and an opt-in height-sensitive policy.

Run the [color and animation comparison](tools/color/README.md) to check packed pixels, palettes, easing and spring motion against Rust. The [keyboard comparison](tools/keyboard/check.py) checks Unicode tables and cross-platform keyboard parsing. Use Python 3.9+, Git, Zig 0.17.1 and Rust 1.100.0 with a clean reference checkout. The [line comparison](tools/line_wrapper/README.md) checks Unicode line breaks, wrapping, and truncation using synthetic glyph advances. Only reference comparisons need Rust.

```sh
python3 tools/color/compare.py --checkout ../gpui
python3 tools/keyboard/check.py ../gpui
python3 tools/line_wrapper/compare.py --checkout ../gpui
```

The [native shaping comparison](tools/shaping/README.md) checks font selection, glyph placement, line metrics, UTF-8 caret positions and hit testing against GPUI on each desktop platform. The two programs use identical bundled fonts, including a separately downloaded CJK font.

The [runtime comparison](tools/runtime/README.md) drives two independent public clients through the same entity transactions and window inputs. Use `python3 tools/runtime/compare.py --checkout ../gpui` to compare the complete callback trace.

The [Rust to Zig guide](docs/rust-api.md) records spelling differences and points to downstream tests. Use the inventory to find an API and the behavioral comparisons to check how it works.

## Verification matrix

Run [the formal and stateful checks](tools/verify/README.md) with `zig build verify`. The [packaged starter harness](tools/package/README.md#diagnose-a-rollback) bounds the first-frame check independently of compilation in Debug and ReleaseSafe.

Open [Actions](https://github.com/roninjin10/zgpui/actions) and select the run for your pinned commit. The workflows exercise different parts of the library.

| Workflow | Coverage |
| --- | --- |
| [Formal checks and stateful testing](.github/workflows/verify.yml) | Lean proofs and Zig comparisons for hit testing, dispatch slot reuse, draw order, glyph substitution and placement, caret lookup, row overflow, atlas counters and retirement, and sprite runs. Seeded campaigns cover scrolling, both atlas lookup paths, retained scenes and reentrant keyboard listeners. |
| [CI](.github/workflows/ci.yml) | Desktop tests, reference fixtures, packaged consumers, examples, API docs, native window and accessibility checks, Chrome with WebGL2 and WebGPU, single-threaded and threaded Wasm |
| [Visual comparison](.github/workflows/visual.yml) | Rendered scenes and native text shaping on macOS, Windows and Linux, plus application and input callback traces on Linux |
| [Benchmark comparison](.github/workflows/performance.yml) | 16 paired Zig and Rust workloads on the same macOS runner. Enable the additional panel for 21 more. Balanced runs test both execution orders. The artifact contains measured times for each workload. |
| [Packaged starter rollback](.github/workflows/rollback.yml) | Install, upgrade and restore a macOS starter with shared caches, executable hash checks and launch deadlines |
| [FreeBSD](.github/workflows/freebsd.yml) | Native FreeBSD tests and X11 with Vulkan in a virtual machine |
| [illumos](.github/workflows/illumos.yml) | Headless applications on OmniOS |
| [iOS](.github/workflows/ios.yml) | UIKit, touch, keyboard and frame capture in the simulator |

Some tests skip when a host lacks a required backend. Check the job logs for the platforms you ship. Run your application on its target hardware and test its [accessibility tree and actions](docs/accessibility.md) with the intended assistive technology. The iOS simulator cannot verify physical device behavior.

## License

Apache-2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
