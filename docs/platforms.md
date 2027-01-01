# Choose a platform and troubleshoot startup

Use Zig 0.17.1 and run the commands in this guide from a repository checkout. For a new project, start with the [desktop setup](../README.md#start-a-desktop-application). The [platform factory](../src/gpui_platform.zig) selects the host for the build target. The [build script](../build.zig#L3-L47) supplies its native link dependencies.

## Check a desktop build

```sh
zig version
zig build hello_world -j1 -- --headless
zig build hello_world -j1 -- --window
```

The first run opens a virtual window, checks for the blocks in the first scene and exits. A successful run can be silent. The second should show **Hello, World!** and six colored blocks. Close the window to exit.

The [Hello World host](../examples/hello_world.zig#L108-L135) uses the same application code for both runs. Inside `hosted`, `init` is the process initialization value and `headless` is a boolean.

```zig
var application = try gpui.gpui_platform.init(init.gpa, init.io, headless, .{ .quit_mode = .last_window_closed });
defer application.deinit();
```

Create, run and release the application on the main thread. The launch callback receives the `*gpui.App` used to open windows. Keep the allocator and I/O implementation alive through shutdown. The [example runner](../examples/runner.zig#L28-L43) shows how to call `application.run` and report callback failures with `application.check()`.

| Goal | Public Zig API |
|---|---|
| Use the native host with default options | `gpui.gpui_platform.application(allocator, io)` |
| Exercise the desktop event loop without a visible window | `gpui.headless(allocator, io)` |
| Choose options such as quit behavior | `gpui.gpui_platform.init(allocator, io, without_display, options)` |
| Configure a platform before launching | `gpui.currentPlatform(allocator, io, without_display)` returns an owned handle. Pair it with `deinit()`. [`gpui.Application.init`](../src/application.zig) retains its own reference. |
| Drive focus, clicks and timers deterministically | Use [`TestAppContext` and `VisualTestContext`](application.md#go-beyond-buttons) with a test window. |

The headless flag controls display use on desktop. The browser host still uses a canvas and the [iOS host](../src/ios.zig#L33-L39) still uses UIKit. As in the [pinned Rust factory](https://github.com/zed-industries/gpui/blob/42cd2bb47c603cdcc5c2c90ee6d6a86cfab55612/crates/gpui_platform/src/gpui_platform.rs), illumos is headless-only.

### Use one service independently

The following functions live in `gpui.gpui_platform`. Each returned owner needs `deinit()`.

| Function | What it owns |
|---|---|
| `backgroundExecutor(a, io)` | A headless platform and its `.executor`. Submit jobs through that field. Finish or cancel them before releasing the runtime on the creating thread. |
| `linux(a, io, allowed)` | A Unix application restricted to the specified `WindowingModes`. Use `.{ .headless = true }` for virtual windows only. |
| `visualTestPlatform(a, io)` | A platform for tests that drive their own event loop. A missing display on Linux or FreeBSD is an error. |
| `currentTextSystem(a, io)` | An independent text backend. Keep it at a stable address after calling `.platform()`. It can be created off the main thread on macOS. |
| `benchTextSystem(a, io)` | A lease on this thread’s text backend. Keep one for the benchmark suite so nested leases share its fonts. The first allocator must outlive the last lease. |
| `currentHeadlessRenderer(a)` | An optional offscreen renderer. A supported backend can still return a device or driver error. |

## macOS

Use the macOS SDK, AppKit, Core Text and a Metal-capable device for visible windows. To check the active SDK and render an offscreen image on a Mac with Metal, run the following.

```sh
xcode-select --print-path
xcrun --sdk macosx --show-sdk-path
zig build hello_world -j1 -- hello.png
```

Virtual and visible macOS windows read the shared AppKit appearance. Calling `setWindowAppearance` changes the process-wide override. Pass `null` to follow the system again. A virtual window does not start the AppKit event loop.

The [capture path](../examples/hello_world.zig#L49-L78) writes a 1000 × 1000 PNG. With a desktop session, run `zig build appkit-test -j1` to check a hidden AppKit window, Metal readback and accessibility activation.

- **A framework is missing.** Verify the selected developer directory and SDK. If several Xcode installations are available, point `DEVELOPER_DIR` at the intended developer directory for this shell.
- **Metal initialization fails.** Check device availability and the first Metal compiler diagnostic. [The Zig renderer](../src/metal/pipelines.zig#L9-L42) embeds shader source and compiles it at runtime. The Rust guide’s build-time `metal` and `metallib` checks apply to a different build path.
- **Text has bounds but no glyphs.** The native factory supplies [Apple text](../src/apple_text.zig). For a manually constructed window, verify that it has a real text system, the intended font and a renderer atlas. `NoopTextSystem` is useful for geometry checks. There is no Cargo `font-kit` switch in this build.

## Windows

Use a native Windows Zig installation and a driver that supports Direct3D 11. The [native window](../src/windows_window.zig) uses Win32, [DirectWrite](../src/windows_text.zig) provides text and [Direct3D 11](../src/d3d11.zig) renders the scene. The [Windows CI job](../.github/workflows/ci.yml) runs the native suite on x86-64.

On mixed-refresh desktops, windows follow the compositor unless their display’s refresh interval exceeds the fastest known interval by more than 10%. Each slower display uses its own DXGI vertical blank signal, with a timer fallback if the signal is unavailable. Dragging a window between monitors transfers pending frames to the new clock. Windows reports mode and topology changes through `WM_DISPLAYCHANGE`, which rebuilds the display clocks.

### Windows application manifest

Importing the built module on Windows embeds the [pinned GPUI manifest](../build/windows/gpui.manifest.xml) as resource type 24, ID 1. It requests PerMonitorV2 DPI awareness with a legacy per-monitor fallback, Windows 10 compatibility, the segment heap, as-invoker execution and Common Controls v6. The [prompt implementation](../src/windows_services/dialog_native.zig) resolves `TaskDialogIndirect` from that version of Common Controls.

An executable should have a single process manifest. When your application supplies one, turn off the dependency’s resource and include the required settings in your own `.manifest` file. With Zig 0.17.1, use this dependency declaration in place of the starter’s declaration.

```zig
const ui = b.dependency("zgpui", .{
    .target = target,
    .optimize = optimize,
    .@"windows-manifest" = false,
});
```

Keep the existing `exe.root_module.addImport("zgpui", ui.module("zgpui"))` call. If you use Zig’s executable manifest option, add the following field inside `b.addExecutable(.{ ... })`.

```zig
.win32_manifest = if (target.result.os.tag == .windows) b.path("application.manifest") else null,
```

For a custom resource script, embed your merged manifest in that script instead. For a checkout build, `-Dwindows-manifest=false` disables the packaged resource. If a host loads GPUI from a library, supply the manifest on the host executable. A missing v6 dependency can surface as `TaskDialogUnavailable` even if the headless startup check succeeds.

On Windows, verify the default resource in the gallery and test the [standalone consumer’s override](../tools/package/consumer/build.zig) without showing a dialog.

```powershell
zig build install-gallery
python tools/package/check.py --windows-executable zig-out/bin/gallery.exe
```

### Troubleshooting

- **The headless run passes but a window fails to open.** Check the interactive desktop session and graphics initialization. An explicit headless launch can open virtual windows. A failed attempt to attach to a desktop can leave a [saved startup error](../src/windows_platform/platform.zig#L170-L186) that surfaces when opening a window.
- **`ShaderCompilerUnavailable`.** The default renderer loads [`d3dcompiler_47.dll`](../src/d3d11/shaders.zig#L95-L103) from Windows. An SDK or `GPUI_FXC_PATH` setting applies to the [optional offline compiler](../src/d3d11/build_shaders.zig). The ordinary Zig example compiles embedded HLSL at runtime.

## Linux and FreeBSD

Install the [native build dependencies](../src/linux_native/README.md#build-requirements) before the first build. Both X11 and Wayland clients are linked. For graphical windows, install the matching [wgpu-native shared library](../src/wgpu/README.md#native-integration) and a compatible graphics driver. Headless windows do not require the GPU runtime. See the [FreeBSD notes](../src/linux_native/README.md#freebsd) for ports, loader paths and guest tests.

**No visible window.** Check the environment in the same shell that launches the app.

```sh
printenv GPUI_HEADLESS WAYLAND_DISPLAY DISPLAY XDG_RUNTIME_DIR
```

The [default factory](../src/linux_native.zig#L129-L163) selects headless mode if `GPUI_HEADLESS` is present, even with an empty value. Otherwise [display selection](../src/linux_platform/display_connection.zig#L18-L22) prefers a nonempty `WAYLAND_DISPLAY`, then a nonempty `DISPLAY`. With neither, the default factory permits virtual windows. An unreachable Wayland display causes a connection error without a retry on X11. Use a terminal in the intended graphical session. A display name alone does not grant access. In a running app, inspect [`cx.compositorName()` and `cx.graphicalEnvironment()`](../src/app.zig#L523-L537).

**Missing library or service.** For a linker error, install the matching development package. For a runtime text failure, check Fontconfig, FreeType, HarfBuzz, FriBidi and the installed fonts. For file pickers, check the session bus and desktop portal backend. Credential storage uses libsecret and a Secret Service provider. [`gpui.linuxPlatformWithOptions`](../src/linux_native.zig) lets an app set a specific graphics library path or disable keyring integration.

Use the [isolated Linux test](../src/linux_native/README.md#isolated-linux-ci) to exercise Xvfb and Weston. The FreeBSD [cross-target checks](../src/linux_native/README.md#freebsd-checks) analyze the code. Native checks require a FreeBSD guest or host.

### Static Linux without display libraries

For a self-contained virtual window on Linux, build the application with musl. The resulting program uses the timer-driven Unix event loop and fixed-width fallback text. It ignores display variables, and a request that permits only X11 or Wayland returns `error.NoAllowedDisplay`. Use a dynamic desktop build for native text and display support.

```sh
zig build static-headless -Dstatic-headless -Dtarget=x86_64-linux-musl
# Run on x86-64 Linux
zig-out/bin/headless-test
zig-out/bin/hello_world --headless
```

In a consumer build, pass `.@"static-headless" = true` to `b.dependency` alongside the Linux musl target and optimization mode. Use a statically linked executable. The [policy test](../examples/headless_test.zig) exercises the public factory without linking any window server.

## illumos

The illumos host runs the Unix dispatcher and timer-driven windows with fixed-width text by default. It opens no display connection. To run the same program as the [OmniOS check](../.github/workflows/illumos.yml), use a Linux or macOS host with Zig 0.17.1 and Python 3.

```sh
python3 tools/illumos/build.py
```

Zig 0.17.1 does not ship the target libc. Its illumos directory reader also propagates errors outside the declared error set. The [builder](../tools/illumos/build.py) verifies the standard library source, narrows those errors in a temporary copy, supplies [pthread waits](../tools/illumos/parking.zig) for the two missing thread parking operations and compiles the application with compiler-rt. It leaves the installed compiler unchanged. Copy `zig-out/hello_world.o` to x86-64 OmniOS and link against the guest libraries.

```sh
gcc -m64 -o hello_world hello_world.o -lsocket -lnsl -lm -lpthread -ldl
./hello_world --headless
```

The application checks the scene on a later frame and closes its virtual window. The desktop X11 and Wayland features are unavailable on this target.

### Proportional text on illumos

Install the 64-bit Fontconfig, FreeType, HarfBuzz and FriBidi libraries and at least one system font. The native text check uses OmniOS r151060 and [pkgsrc for illumos](https://pkgsrc.smartos.org/install-on-illumos/) with `pkgin install freetype2 fontconfig fribidi harfbuzz dejavu-ttf`. The current pkgsrc GLib needs `strtod_l` from `ILLUMOS_0.57`. On r151054 LTS, use libraries built for that libc or the default fixed-width backend. To select this backend, create the platform before the application.

```zig
var platform = try gpui.linuxPlatformWithOptions(a, io, .{ .headless = true }, .{
    .illumos_text = true,
});
defer platform.deinit();
var app = try gpui.Application.init(a, io, platform);
defer app.deinit();
```

The [text check](../tools/illumos/text.zig) rejects a display-only configuration, opens a virtual session, shapes `Wi` in DejaVu Sans and verifies that the first glyph is wider than the second and produces ink. The backend loads the libraries at runtime. Use the runtime library directory from the installed version of `gcc-libs` if it differs and check the HarfBuzz dependencies with `ldd`.

```sh
export LD_LIBRARY_PATH_64=/opt/local/lib:/opt/local/gcc13/x86_64-sun-solaris2.11/lib/amd64
ldd -r /opt/local/lib/libharfbuzz.so.0
gcc -m64 -o native_text native_text.o -lsocket -lnsl -lm -lpthread -ldl
./native_text
```

## Browser and iOS

- **Browser.** Follow [Build and run](../web/README.md#build-and-run) to serve `zig build web` on loopback. WebGPU is preferred, with WebGL2 as a fallback. Request `?backend=webgl2` to isolate a WebGPU startup problem. The default build is single-threaded. For [optional workers](../web/README.md#optional-webassembly-threads), build with `-Dweb-threads=true`, serve the isolation headers and open `?threads`. Check `window.crossOriginIsolated` and the host’s `app.threaded` flag. The host can fall back to the ordinary module.
- **iOS.** Use the [simulator guide](../examples/ios/README.md#run-the-integration-check) for full Xcode, the runtime and the UIKit scene delegate. The integration check covers presentation, input callbacks and text editing. Test physical touch separately.

Before distributing a build, run `zig build check test -j1` on the target desktop and test a visible window with the fonts, graphics driver and [assistive technology](accessibility.md#test-the-tree-and-the-desktop-adapter) you plan to support. A toolchain or SDK version by itself does not establish the oldest supported OS release.
