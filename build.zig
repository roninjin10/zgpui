const std = @import("std");

fn configure(b: *std.Build, gpui: *std.Build.Module, manifest: ?std.Build.Module.RcSourceFile) void {
    const target = gpui.resolved_target.?;
    @import("build/svg.zig").add(b, gpui);
    @import("build/image_codec.zig").add(b, gpui);
    if (target.result.os.tag == .macos or target.result.os.tag == .ios) {
        gpui.link_libc = true;
        gpui.linkSystemLibrary("objc", .{});
        // These classes are resolved through the Objective-C runtime.
        gpui.linkFramework("Foundation", .{ .needed = true });
        gpui.linkFramework("QuartzCore", .{ .needed = true });
        for ([_][]const u8{ "CoreFoundation", "CoreText", "CoreGraphics", "CoreVideo", "Metal", "Security", "ImageIO", "UniformTypeIdentifiers" }) |framework| {
            gpui.linkFramework(framework, .{});
        }
        if (target.result.os.tag == .ios) {
            gpui.linkFramework("UIKit", .{ .needed = true });
            gpui.linkFramework("SafariServices", .{ .needed = true });
        }
        if (target.result.os.tag == .macos) {
            for ([_][]const u8{ "AppKit", "Carbon", "ColorSync", "UserNotifications" }) |framework| {
                gpui.linkFramework(framework, .{ .needed = true });
            }
        }
    }
    if (target.result.os.tag == .illumos) gpui.link_libc = true;
    if (target.result.os.tag == .linux or target.result.os.tag == .freebsd) {
        gpui.link_libc = true;
        if (target.result.os.tag == .linux) {
            gpui.linkSystemLibrary("dl", .{});
        } else {
            // FreeBSD ports install X11, Wayland and xkbcommon under LOCALBASE.
            // Do not put a host path on a cross target's library search path.
            if (target.query.isNativeOs()) gpui.addLibraryPath(.{ .cwd_relative = "/usr/local/lib" });
            gpui.linkSystemLibrary("pthread", .{});
        }
        for ([_][]const u8{ "X11", "X11-xcb", "xcb", "xcb-dri3", "Xi", "Xext", "Xcursor", "Xrandr", "xkbcommon", "xkbcommon-x11", "wayland-client", "wayland-cursor" }) |lib| {
            gpui.linkSystemLibrary(lib, .{});
        }
    }
    if (target.result.os.tag == .windows) {
        if (manifest) |rc| gpui.addWin32ResourceFile(rc);
        for ([_][]const u8{ "kernel32", "user32", "dwrite", "d3d11", "dxgi", "dcomp", "ole32", "shell32", "shlwapi", "windowscodecs", "propsys", "advapi32", "ntdll", "winmm", "dwmapi", "shcore", "gdi32", "imm32", "oleaut32", "uiautomationcore", "uxtheme", "api-ms-win-core-winrt-l1-1-0", "api-ms-win-core-winrt-string-l1-1-0" }) |lib| {
            gpui.linkSystemLibrary(lib, .{});
        }
    }
}

fn galleryModule(b: *std.Build, gpui: *std.Build.Module) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("examples/gallery.zig"),
        .target = gpui.resolved_target,
        .optimize = gpui.optimize,
        .imports = &.{.{ .name = "zgpui", .module = gpui }},
    });
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // The executable owns RT_MANIFEST (ID 1). Attach it transitively so
    // importers, test runners and tools receive the same activation context.
    const embed_manifest = b.option(bool, "windows-manifest", "Embed GPUI's Windows application manifest") orelse true;
    const manifest: ?std.Build.Module.RcSourceFile = if (target.result.os.tag == .windows and embed_manifest) .{
        .file = b.path("build/windows/gpui.rc"),
        .include_paths = &.{b.path("build/windows")},
    } else null;
    const zafi_options = b.addOptions();
    zafi_options.addOption(bool, "serde", false);
    const zafi = b.createModule(.{
        .root_source_file = b.path("vendor/zafi/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zafi_options", .module = zafi_options.createModule() }},
    });
    const gpui = b.addModule("zgpui", .{
        .root_source_file = b.path("src/root.zig"),
        .imports = &.{.{ .name = "zafi", .module = zafi }},
        .target = target,
        .optimize = optimize,
    });
    const static_headless = b.option(bool, "static-headless", "Build a Linux musl application without desktop libraries") orelse false;
    if (static_headless) {
        if (!target.result.isMuslLibC()) @panic("-Dstatic-headless requires a Linux musl target");
        @import("build/svg.zig").add(b, gpui);
        @import("build/image_codec.zig").add(b, gpui);
        gpui.link_libc = true;
    } else configure(b, gpui, manifest);
    const reference = b.addObject(.{ .name = "zgpui", .root_module = gpui });
    const docs = b.addInstallDirectory(.{
        .source_dir = reference.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    b.step("docs", "Generate a searchable Zig API reference in zig-out/docs").dependOn(&docs.step);
    @import("build/ios.zig").add(b, gpui);
    if (target.result.os.tag == .macos) {
        const appkit = b.createModule(.{
            .root_source_file = b.path("src/appkit_test.zig"),
            .imports = &.{.{ .name = "zafi", .module = zafi }},
            .target = target,
            .optimize = optimize,
        });
        configure(b, appkit, manifest);
        const native = b.addTest(.{ .root_module = appkit, .filters = &.{"AppKit native integration"} });
        b.step("appkit-test", "Check a hidden NSWindow through AppKit, accessibility and Metal").dependOn(&b.addRunArtifact(native).step);
    }
    if (target.result.os.tag == .linux or target.result.os.tag == .freebsd) {
        // Type-check all tests, including real display bindings, without
        // resolving a cross target's system libraries. Only the unlinked
        // check step uses this module. Native applications still link below.
        const semantic = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        for (gpui.import_table.keys(), gpui.import_table.values()) |name, module|
            semantic.addImport(name, module);
        const compile_tests = b.addTest(.{ .root_module = semantic });
        const check_unix = b.step("check-unix", "Type-check Linux or FreeBSD tests and examples without a display SDK");
        check_unix.dependOn(&compile_tests.step);
        const downstream = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("examples/consumer.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zgpui", .module = semantic }},
        }) });
        check_unix.dependOn(&downstream.step);
        const examples = galleryModule(b, semantic);
        check_unix.dependOn(&b.addExecutable(.{ .name = "gallery", .root_module = examples }).step);
        check_unix.dependOn(&b.addTest(.{ .root_module = examples }).step);
    }
    const unit_tests = b.addTest(.{ .root_module = gpui });
    const run_tests = b.addRunArtifact(unit_tests);
    const tests = b.step("test", "Run library and consumer tests");
    tests.dependOn(&run_tests.step);
    const consumer = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("examples/consumer.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zgpui", .module = gpui }},
    }) });
    const run_consumer = b.addRunArtifact(consumer);
    b.step("consumer-test", "Check public interfaces from a downstream module").dependOn(&run_consumer.step);
    tests.dependOn(&run_consumer.step);

    const verify_mod = b.createModule(.{
        .root_source_file = b.path("src/verify_main.zig"),
        .imports = &.{.{ .name = "zafi", .module = zafi }},
        .target = target,
        .optimize = optimize,
    });
    configure(b, verify_mod, manifest);
    const verifier = b.addExecutable(.{ .name = "zgpui-verify", .root_module = verify_mod });
    const verify_run = b.addRunArtifact(verifier);
    verify_run.addPassthruArgs();
    b.step("verify-run", "Compare hit, scene, font, placement, atlas or reflow traces, or replay scroll operations").dependOn(&verify_run.step);
    const campaign = b.addRunArtifact(verifier);
    campaign.addArgs(&.{ "campaign", "0xbed7652", "512" });
    b.step("verify-fuzz", "Exercise 65536 scroll operations against the independent list model").dependOn(&campaign.step);
    const hits = b.addSystemCommand(&.{ "python3", "tools/verify/hits.py" });
    hits.addArtifactArg(verifier);
    b.step("verify-lean", "Prove hit-test, draw-order, font, placement, atlas and reflow invariants and compare Lean with Zig").dependOn(&hits.step);
    const quality = b.step("verify", "Run tests, Lean proofs and the scroll campaign");
    quality.dependOn(tests);
    quality.dependOn(&hits.step);
    quality.dependOn(&campaign.step);

    const runtime_trace = b.addExecutable(.{
        .name = "runtime-trace",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/runtime_trace.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zgpui", .module = gpui }},
        }),
    });
    b.step("runtime-trace", "Record the public GPUI runtime comparison").dependOn(&b.addRunArtifact(runtime_trace).step);

    const shaping_trace = b.addExecutable(.{
        .name = "shaping-trace",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/shaping_trace.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zgpui", .module = gpui }},
        }),
    });
    const run_shaping = b.addRunArtifact(shaping_trace);
    run_shaping.has_side_effects = true;
    b.step("shaping-trace", "Record native glyph and hit-test observations").dependOn(&run_shaping.step);

    @import("build/web.zig").add(b);
    const check = b.step("check", "Check library, examples, and formatting");
    const fmt = b.addFmt(.{ .paths = &.{ b.path("src"), b.path("web/example.zig"), b.path("examples"), b.path("build"), b.path("build.zig"), b.path("build.zig.zon") }, .check = true });
    check.dependOn(&fmt.step);
    check.dependOn(&unit_tests.step);
    b.default_step.dependOn(check);
    const visual = b.createModule(.{
        .root_source_file = b.path("src/visual_tests.zig"),
        .imports = &.{.{ .name = "zafi", .module = zafi }},
        .target = target,
        .optimize = optimize,
    });
    configure(b, visual, manifest);
    @import("build/visual.zig").add(b, visual, manifest);

    const benchmarks = b.createModule(.{
        .root_source_file = b.path("src/bench_main.zig"),
        .imports = &.{.{ .name = "zafi", .module = zafi }},
        .target = target,
        .optimize = optimize,
    });
    const bench_options = b.addOptions();
    bench_options.addOption(bool, "inspector", b.option(bool, "bench-inspector", "Include the inspector in release benchmarks") orelse true);
    benchmarks.addOptions("bench_options", bench_options);
    configure(b, benchmarks, manifest);
    const program = b.addExecutable(.{ .name = "zgpui-bench", .root_module = benchmarks });
    const profile = b.addRunArtifact(program);
    profile.addPassthruArgs();
    b.step("bench", "Run the GPUI workloads. Pass -- --help for usage").dependOn(&profile.step);
    b.step("install-bench", "Install the GPUI benchmark program").dependOn(&b.addInstallArtifact(program, .{}).step);
    const benchmark_tests = b.addTest(.{
        .root_module = benchmarks,
        .filters = &.{ "bench CLI", "perfcore", "tree workload", "real benchmark" },
    });
    b.step("bench-test", "Test sampling, fixtures and benchmark registration").dependOn(&b.addRunArtifact(benchmark_tests).step);

    const gallery = galleryModule(b, gpui);
    const catalog = b.addExecutable(.{ .name = "gallery", .root_module = gallery });
    const browse = b.addRunArtifact(catalog);
    browse.addPassthruArgs();
    b.step("gallery", "List examples or run NAME [--headless]").dependOn(&browse.step);
    b.step("install-gallery", "Install the example runner").dependOn(&b.addInstallArtifact(catalog, .{}).step);
    const example_tests = b.step("examples-test", "Run tests embedded in the example catalog");
    example_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = gallery })).step);
    for (@typeInfo(@import("examples/gallery.zig").Examples).@"struct".decl_names) |entry| {
        if (std.mem.eql(u8, entry, "hello_world")) continue;
        const run = b.addRunArtifact(catalog);
        run.addArg(entry);
        run.addPassthruArgs();
        b.step(entry, b.fmt("Run {s} [--headless]", .{entry})).dependOn(&run.step);
    }

    for ([_][]const u8{ "actions", "keymap", "entities", "hello_world" }) |name| {
        const example = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("examples/{s}.zig", .{name})),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "zgpui", .module = gpui }},
            }),
        });
        check.dependOn(&example.step);
        const run = b.addRunArtifact(example);
        if (std.mem.eql(u8, name, "hello_world")) {
            const capture = b.addRunArtifact(example);
            capture.addPassthruArgs();
            b.step(name, "Render hello_world, with --window or --headless on desktop or a PNG path on macOS").dependOn(&capture.step);
            if (static_headless) {
                const verify = b.step("static-headless", "Install the static application and test the virtual-only mode policy");
                const policy = b.addTest(.{ .root_module = b.createModule(.{
                    .root_source_file = b.path("examples/headless_test.zig"),
                    .target = target,
                    .optimize = optimize,
                    .imports = &.{.{ .name = "zgpui", .module = gpui }},
                }) });
                verify.dependOn(&b.addInstallArtifact(example, .{}).step);
                verify.dependOn(&b.addInstallFile(policy.getEmittedBin(), "bin/headless-test").step);
            }
            if (target.result.os.tag == .illumos) {
                // Zig has no cross libc sysroot for illumos. Cross-compile the
                // complete program and link it against the guest system libc.
                const lib = b.option([]const u8, "illumos-zig-lib", "Private Zig lib tree for the illumos object");
                const verify = b.step("check-unix", "Build headless illumos objects for the native linker");
                const text = b.createModule(.{
                    .root_source_file = b.path("tools/illumos/text.zig"),
                    .target = target,
                    .optimize = optimize,
                    .imports = &.{.{ .name = "zgpui", .module = gpui }},
                });
                inline for (.{ "hello_world", "native_text" }, .{ example.root_module, text }) |object_name, root| {
                    const obj = b.addObject(.{
                        .name = object_name,
                        .root_module = root,
                        .use_llvm = true,
                        .zig_lib_dir = if (lib) |path| .{ .cwd_relative = path } else null,
                    });
                    obj.bundle_compiler_rt = true;
                    verify.dependOn(&b.addInstallFile(obj.getEmittedBin(), object_name ++ ".o").step);
                }
            }
            if (target.result.os.tag == .macos or target.result.os.tag == .windows or target.result.os.tag == .linux or target.result.os.tag == .freebsd or target.result.os.tag == .illumos) {
                const hosted = b.addRunArtifact(example);
                hosted.addArg("--headless");
                tests.dependOn(&hosted.step);
            }
            tests.dependOn(&run.step);
            continue;
        }
        b.step(name, b.fmt("Run the {s} example", .{name})).dependOn(&run.step);
        tests.dependOn(&run.step);
    }
}
