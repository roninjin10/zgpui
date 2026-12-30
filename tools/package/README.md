# Verify a downstream package

Use Zig 0.17.1, Python 3.9 or newer, Git and the [native build prerequisites](../../README.md). From the repository root, run

```sh
python3 tools/package/check.py
```

The script uses `git archive HEAD`, so include package changes in the commit under test. To check an existing trusted source archive with a single top-level directory, use `--archive path/to/source.tar.gz`. Archive input also works without Git.

The probe creates a temporary consumer with private caches and runs `zig fetch --save=zgpui` against the tarball. It checks the files Zig retained after applying `build.zig.zon` paths, including the Zig declarations for native APIs, shader sources, vendored layout and graphics libraries, fonts, example media, browser files, documentation and verification tools. These tools include Rust reference tests. Building and running the Zig library requires no Rust toolchain. Platform SDK headers and libraries still come from the toolchain or system.

The consumer imports `b.dependency("zgpui", .{ .target = target, .optimize = optimize }).module("zgpui")`. Its test allocator stays alive until both the last weak application handle and all decoded images are released. The tests exercise a weak handle after its owning application closes and use PNG and JPEG images after dropping the decoder. A separate executable runs the packaged Hello World application in a virtual window and checks its first frame.

The starter runs once each in Debug and ReleaseSafe. Each launch gets 30 seconds after compilation. On macOS the harness attempts to sample a stalled child before terminating it. A timeout always fails, even if sampling fails or the child subsequently exits.

### Test an upgrade and rollback

The [macOS workflow](../../.github/workflows/rollback.yml) checks an upgrade from the pinned starter, followed by a rollback in the same consumer directory. To reproduce it locally with two trusted source archives, run

```sh
git archive --prefix=zgpui/ -o previous.tar 3ffc6bcf6914536ad95639953b438a26ccc5fedd
git archive --prefix=zgpui/ -o current.tar HEAD
python3 -B tools/package/rollback.py previous.tar current.tar
```

Choose revisions that build **different starter executables** with Zig 0.17.1. The probe verifies the installed files from each archive and removes the archives from its temporary directory before building. It retains both package installations and build caches. It deletes the installed binary before each build, restores the first manifest byte for byte and checks that the first and last ReleaseSafe binaries have identical SHA-256 hashes. It prints the hashes and launches each starter with the same 30-second deadline as the package check.

### Diagnose a rollback

Keep the old manifest and executable alongside the updated copy. Record their hashes. After restoring the old manifest, run `zig build -Doptimize=ReleaseSafe` in the starter project. Run the following from the package checkout with the actual path to the installed application.

```sh
python3 tools/package/smoke.py /path/to/project/zig-out/bin/consumer
```

The command passes `--headless` to the executable. Exit 124 indicates a launch timeout. Keep the original failure and record any diagnostic launches separately.

With macOS 27.2.1 and the Codex workspace sandbox, a preserved starter blocked during the initial display snapshot before its launch callback. The sampled stack included `MacDisplay.all`, `SLSGetActiveDisplayList`, `os_log_create` and `_os_trace_get_logd_port`. A standalone C process calling `os_log_create` also stalled under that sandbox. Use a supported macOS runner with normal logging services for release checks. A denial message alone cannot establish the cause of an unsampled timeout. A stack in the application event loop warrants a separate investigation.

Run the native command on each CI platform to exercise its system linker. Optional extra targets build the same consumer without executing foreign programs. For example, on macOS run

```sh
python3 tools/package/check.py --target x86_64-windows
```

Repeat `--target` as needed. Cross-building for Linux or FreeBSD requires the target's X11 and Wayland development libraries. The probe opens no windows and uses no network resources.

On Windows the probe links and runs a separate executable twice. It verifies the embedded GPUI process manifest and then the application-owned replacement, using `windows-manifest = false` on the dependency for the second build. Each process checks resource type 24, ID 1 and looks up `TaskDialogIndirect` without showing a dialog. With `--windows-executable path/to/app.exe`, the first process also maps that file as resource data and checks its manifest against the package default. Cross-target Windows checks link both versions without running them.
