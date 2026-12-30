# Verify a downstream package

Use Zig 0.17.1, Python 3.9 or newer, Git and the [native build prerequisites](../../README.md). From the repository root, run

```sh
python3 tools/package/check.py
```

The script uses `git archive HEAD`, so include package changes in the commit under test. To check an existing trusted source archive with a single top-level directory, use `--archive path/to/source.tar.gz`. Archive input also works without Git.

The probe creates a temporary consumer with private caches and runs `zig fetch --save=zgpui` against the tarball. It checks the files Zig retained after applying `build.zig.zon` paths, including the Zig declarations for native APIs, shader sources, vendored layout and graphics libraries, fonts, example media, browser files, documentation and verification tools. These tools include Rust reference tests. Building and running the Zig library requires no Rust toolchain. Platform SDK headers and libraries still come from the toolchain or system.

The consumer imports `b.dependency("zgpui", .{ .target = target, .optimize = optimize }).module("zgpui")`. Its test allocator stays alive until both the last weak application handle and all decoded images are released. The tests exercise a weak handle after its owning application closes and use PNG and JPEG images after dropping the decoder. A separate executable runs the packaged Hello World application in a virtual window and checks its first frame.

Run the native command on each CI platform to exercise its system linker. Optional extra targets build the same consumer without executing foreign programs. For example, on macOS run

```sh
python3 tools/package/check.py --target x86_64-windows
```

Repeat `--target` as needed. Cross-building for Linux or FreeBSD requires the target's X11 and Wayland development libraries. The probe opens no windows and uses no network resources.

On Windows the probe links and runs a separate executable twice. It verifies the embedded GPUI process manifest and then the application-owned replacement, using `windows-manifest = false` on the dependency for the second build. Each process checks resource type 24, ID 1 and looks up `TaskDialogIndirect` without showing a dialog. With `--windows-executable path/to/app.exe`, the first process also maps that file as resource data and checks its manifest against the package default. Cross-target Windows checks link both versions without running them.
