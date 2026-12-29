const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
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
    if (target.result.os.tag == .linux) {
        gpui.link_libc = true;
        for ([_][]const u8{ "dl", "X11", "X11-xcb", "xcb", "xcb-dri3", "Xi", "Xext", "Xcursor", "Xrandr", "xkbcommon", "xkbcommon-x11", "wayland-client", "wayland-cursor" }) |lib| {
            gpui.linkSystemLibrary(lib, .{});
        }
    }
    if (target.result.os.tag == .windows) {
        for ([_][]const u8{ "kernel32", "user32", "dwrite", "d3d11", "dxgi", "dcomp", "ole32", "shell32", "shlwapi", "windowscodecs", "propsys", "advapi32", "ntdll", "winmm", "dwmapi", "shcore", "gdi32", "imm32", "oleaut32", "uiautomationcore", "uxtheme", "api-ms-win-core-winrt-l1-1-0", "api-ms-win-core-winrt-string-l1-1-0" }) |lib| {
            gpui.linkSystemLibrary(lib, .{});
        }
    }
    const unit_tests = b.addTest(.{ .root_module = gpui });
    const run_tests = b.addRunArtifact(unit_tests);
    const tests = b.step("test", "Run library and consumer tests");
    tests.dependOn(&run_tests.step);

    @import("build/web.zig").add(b);
    const check = b.step("check", "Check library, examples, and formatting");
    const fmt = b.addFmt(.{ .paths = &.{ b.path("src"), b.path("web/example.zig"), b.path("examples"), b.path("build"), b.path("build.zig"), b.path("build.zig.zon") }, .check = true });
    check.dependOn(&fmt.step);
    check.dependOn(&unit_tests.step);
    b.default_step.dependOn(check);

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
            if (target.result.os.tag == .macos or target.result.os.tag == .windows or target.result.os.tag == .linux) {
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
