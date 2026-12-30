# Native GPUI on Linux and FreeBSD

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

## FreeBSD

Use FreeBSD 14 or newer. The public factories keep GPUI's Linux backend
names and report `.freebsd` to the app. The default quit policy exits on
closing the last window. For native builds the build script searches
`/usr/local/lib` and links pthread and libc. The X11 and Wayland libraries
listed below apply on both systems. FreeBSD does not need `-ldl`.

Install X11 and XCB including DRI3, Xi, Xext, Xcursor, Xrandr, xkbcommon
including X11 support, Wayland client and cursor libraries, plus Fontconfig,
FreeType, HarfBuzz and FriBidi. Install DejaVu for the system font tests.
Graphical windows also need a FreeBSD build of the matching
[wgpu-native ABI](../wgpu/README.md) and a Vulkan driver. Pass the absolute
library path in `Options.graphics.library_path` if it is outside the
runtime loader search path. The optional libdrm GPU preference uses DRI3
or Wayland device IDs. Missing PCI metadata leaves adapter selection to
WebGPU. D-Bus, libsecret and XDG portals enable desktop services.
The Linux-only logind sleep listener stays off on FreeBSD.

The Wayland client uses [kqueue](https://github.com/freebsd/freebsd-src/blob/releng/14.0/sys/sys/event.h)
for display and transfer readiness, [descriptor passing](https://github.com/freebsd/freebsd-src/blob/releng/14.3/sys/sys/socket.h)
and thread-local SIGPIPE handling. X11 and AT-SPI wake their workers with
[FreeBSD eventfd](https://github.com/freebsd/freebsd-src/blob/releng/14.3/sys/sys/eventfd.h).
Worker scheduling is best-effort. The dispatcher requests the upstream
FIFO priority for high-priority workers and continues on rejection.

### FreeBSD checks

The following commands analyze the library tests and the public
hello-world, layer-shell and session-switching entry points. They require
no display SDK on the build host and do not link or run target code.

```sh
zig build check-unix -j2 -Dtarget=x86_64-freebsd
zig build check-unix -j2 -Dtarget=aarch64-freebsd
```

On a FreeBSD amd64 host with Zig 0.17.1 and the ports listed in the
[guest provisioning script](../../tools/freebsd/bootstrap.sh), run the
following as an unprivileged user from the repository root.

```sh
export GPUI_HEADLESS=1
zig build hello_world -j2 --summary all -- --headless
zig build check test -j2 --summary all
```

The first command launches the native application, opens a virtual window
and checks its scene on the next frame. The tests exercise the event loop,
virtual window lifetime, thread wakeups, nonblocking transfer pipes,
descriptor passing over a private socket pair and text shaping.

### FreeBSD native CI

The [FreeBSD native workflow](../../.github/workflows/freebsd.yml) runs
on pushes to `main`, `ci/full-*` and `ci/freebsd-01a2c372` and on manual dispatch.
It uses a disposable Ubuntu x86-64 worker with KVM. A new push cancels
the previous run on the same ref. The guest gets two CPUs, 8 GiB of RAM
and up to 35 minutes within the 45-minute job.

[The host script](../../tools/freebsd/run.sh) checks the SHA-256 pins for
the [FreeBSD 15.2 amd64 BASIC-CLOUDINIT UFS image](https://download.freebsd.org/releases/VM-IMAGES/15.2-RELEASE/amd64/Latest/CHECKSUM.SHA256)
and [Zig 0.17.1 for x86_64-freebsd](https://ziglang.org/download/index.json)
before use. Review both the URLs and published digests when updating
those pins. The image boots in QEMU with a read-only NoCloud ISO carrying
a Git archive of the tested commit and the verified compiler. FreeBSD's
[nuageinit](https://github.com/freebsd/freebsd-src/blob/releng/15.2/libexec/nuageinit/nuageinit.7)
runs provisioning on first boot. The guest uses FreeBSD's signed latest
ports repository for [wgpu-native](https://github.com/freebsd/freebsd-ports/blob/main/graphics/wgpu-native/Makefile)
and its other dependencies. Package versions can change between runs.
The WebGPU loader requires version 29.0.1.1.

Provisioning takes the network interface down before starting the
[build and test commands](../../tools/freebsd/test.sh) as a separate user.
The serial log must contain exactly one `ZGPUI_FREEBSD_RESULT=0` and QEMU
must exit successfully. Missing KVM, a failed boot, a timeout or a failing
test fails the job.

After the headless suite, the [X11 check](../../tools/freebsd/display.sh)
starts a private, cookie-protected Xvfb with TCP disabled. It requires
`xorg-vfbserver`, `xauth`, `xdpyinfo`, `mesa-dri`, `vulkan-loader` and
`wgpu-native`. Run `sh tools/freebsd/display.sh` as a regular user in a
disposable FreeBSD amd64 guest with no display or session bus and the X11
socket directory provisioned as in the guest script.

The fixture maps an X11 window, presents at least two frames via Mesa
lavapipe and checks the red quad with an independent XCB connection, as
in [GPUI's display test](https://github.com/zed-industries/gpui/blob/8033604e6b36262fd4548998ff5d0091d824ff37/crates/gpui_platform_linux/src/linux/platform/display_tests.rs).
It separately checks a glyph and the red quad in an offscreen BGRA image,
device sharing and release, and the return to headless mode. Both a zero
exit status and `ZGPUI_FREEBSD_X11_PASS` are required. This exercises the
Vulkan software driver. Hardware acceleration, Wayland sessions and
arm64 execution remain outside the FreeBSD job.

The seeded guest also opts into [X11 interaction tests](../x11/integration.zig)
on that private display. A separate process checks key input, window
title, resize, close handling and clipboard transfers including PRIMARY,
incremental data and image bytes. The fixture verifies both tests ran and
rejects skipped probes. The standalone display command omits these probes.

### Compositor checks

The isolated compositor fixture below also accepts FreeBSD when
`xvfb-run`, Weston with the X11 backend and kiosk shell, and Mesa's
lavapipe ICD are available. It requires a native shared library and
keeps all session directories and X credentials in a temporary directory.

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
