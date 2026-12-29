# Native GPUI on Linux

`src/linux_native.zig` connects the [GPUI Linux platform](https://github.com/zed-industries/gpui/tree/8033604e6b36262fd4548998ff5d0091d824ff37/crates/gpui_platform_linux/src)
to X11, Wayland, Linux text, application input and [WebGPU](../wgpu/README.md).

## Application use

```zig
const native = @import("linux_native.zig");

var platform = try native.currentPlatform(allocator, io, false);
defer platform.deinit();
platform.run(on_launch);
```

Create, run and release platform handles on the UI thread. The allocator and
`std.Io` must be thread safe and outlive all handles and jobs. The platform
owns a pinned backend. Use `clone()` for each additional handle and pair
each handle with `deinit()`. Text, display, and sprite atlas handles are
borrowed. Keep accessibility callbacks and their contexts alive for the
lifetime of their native windows.

* Passing `true` or setting `GPUI_HEADLESS` restricts the platform to
  headless operation. Otherwise it selects Wayland, X11 or headless from
  the process environment. Use `linuxPlatform(allocator, io, allowed_modes)`
  to select the supported modes.
* Use `linuxPlatformWithOptions` for a specific library path, GPU preference,
  desktop services, IME locale or explicit display environment. The platform
  copies the paths and environment. An explicit environment suppresses the
  inherited activation token and Wayland socket. The concrete input bridge
  expects `Window.PlatformInputHandler` in each native input slot.
* `setInitialWindowing` overrides the initial choice before launch.
  `requestWindowing` queues a change on the event loop. Release all window
  handles before switching. To move from one display to another, switch to
  headless first. A failed connection leaves the current mode intact.
* `visualTestPlatform(allocator, io, options)` connects synchronously and
  returns an error when there is no allowed display. For an embedded event
  loop, use `Desktop.create` and pair `backend.connectInitially()` with
  `backend.dispatchOnce(timeout)`. Call `Desktop.deinit()` unless ownership
  has successfully moved to the platform through `intoPlatform()`.

### Window lifetime and recovery

X11 uses the XCB connection, screen and window ID. Wayland uses its native
display and surface and prefers Mailbox presentation when available.
A compositor GPU hint comes from DRI3 or Wayland feedback. Live windows
share a device and own separate surfaces and atlases. The final window drops
the device before closing the display. Device creation is lazy, so headless
mode does not require an installed WebGPU runtime.

Install the frame callback before `mapWindow()`. The X11 refresh timer or
Wayland frame callback drives rendering. Retryable errors request another
frame. After loss, native frames keep the event loop responsive while a
350 ms retry timer gates device creation. The first successful window
publishes the new device and the other windows reconfigure on it.
Recovery rejects software adapters, as in GPUI. On a software-only system,
a persistently lost device requires a new display session. No process-wide
sleep, clipboard selection or synthetic input is needed for recovery.

## Build requirements

Use Zig 0.17.1, the project's module graph and dynamic libc. A Linux
application that includes both clients links the following libraries.

```sh
-lc -ldl -lX11 -lX11-xcb -lxcb -lxcb-dri3 -lXi -lXext -lXcursor \
-lXrandr -lxkbcommon -lxkbcommon-x11 -lwayland-client -lwayland-cursor
```

Install Fontconfig, FreeType, HarfBuzz and FriBidi at runtime. Desktop
services also use D-Bus and libsecret. Install the verified
[wgpu-native v29.0.1.1 shared library](../wgpu/README.md) in the system
loader path or set `Options.graphics.library_path` to an absolute path.
The linked guide lists release archive hashes for x86-64 and AArch64.

## Isolated Linux CI

On a disposable Ubuntu runner with Mesa 24.0.2 or later, install the
following packages in addition to Python 3, Zig and the verified WebGPU
shared library.

```sh
apt-get install -y xvfb xauth weston libx11-dev libx11-xcb-dev libxcb1-dev \
  libxcb-dri3-dev libxi-dev libxext-dev libxcursor-dev libxrandr-dev \
  libxkbcommon-dev libxkbcommon-x11-dev libwayland-dev libfontconfig1 \
  libfreetype6 libharfbuzz0b libfribidi0 fonts-dejavu-core \
  mesa-vulkan-drivers libvulkan1 libgl1-mesa-dri
python3 src/linux_native/test.py "$sdk/lib/libwgpu_native.so"
```

The script expects an absolute library path. It builds a standalone
integration executable, starts private Xvfb with TCP disabled and runs a
nested Weston compositor using the X11 backend to provide a Wayland seat.
It uses Mesa lavapipe, temporary home, runtime, cache and configuration
directories and no existing display, session bus or keyring. Tests avoid
clipboard reads and writes, system settings changes and synthetic events.

The fixture switches through headless, X11, headless, Wayland and headless.
It presents at least two native frames per backend, shapes and rasterizes
the bundled IBM Plex glyph, uploads it to the atlas, then verifies the
glyph and a red quad in an offscreen BGRA capture. It checks input-handler
ownership, per-display device sharing, distinct window atlases, rejection of
a detach while windows are open and a window retained beyond the platform.
The runner requires a success marker in addition to exit status zero, so a
skipped display test fails CI. The policy checks can also run without a
display or SDK. Add the client link flags above on Linux.

```sh
zig test -j2 -lc --test-filter 'linux native policy' \
  --dep zafi -Mroot=src/linux_native.zig --dep zafi_options \
  -Mzafi=vendor/zafi/src/root.zig -Mzafi_options=src/linux_native/zafi_options.zig
```


## Screen readers

With desktop services enabled, X11 and Wayland share an AT-SPI2 bridge.
The bridge follows the session bus screen reader setting and reconnects
when the registry changes. The desktop releases the bridge after closing
the backends. Only graphical modes start the service.

Set `Options.accessibility` to configure application metadata or to `null`
to opt out. Custom backend hooks override the built-in adapter for that
backend. The bridge uses dynamic libdbus. If the library is missing, the
desktop logs a warning and continues. See [the isolated bus checks](../linux_accessibility/CI.md).
