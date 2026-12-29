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
    if (target.result.os.tag == .macos) {
        gpui.link_libc = true;
        gpui.linkSystemLibrary("objc", .{});
        for ([_][]const u8{ "AppKit", "Foundation", "Carbon", "CoreFoundation", "CoreGraphics", "ColorSync", "QuartzCore", "CoreVideo", "Metal" }) |framework| {
            gpui.linkFramework(framework, .{});
        }
    }
    if (target.result.os.tag == .ios) {
        gpui.link_libc = true;
        gpui.linkSystemLibrary("objc", .{});
        for ([_][]const u8{ "Foundation", "CoreFoundation", "QuartzCore" }) |framework| {
            gpui.linkFramework(framework, .{});
        }
    }
    const unit_tests = b.addTest(.{ .root_module = gpui });
    const run_tests = b.addRunArtifact(unit_tests);
    const tests = b.step("test", "Run library and consumer tests");
    tests.dependOn(&run_tests.step);

    const check = b.step("check", "Check library, examples, and formatting");
    const fmt = b.addFmt(.{ .paths = &.{ b.path("src"), b.path("examples"), b.path("build.zig"), b.path("build.zig.zon") }, .check = true });
    check.dependOn(&fmt.step);
    check.dependOn(&unit_tests.step);
    b.default_step.dependOn(check);

    for ([_][]const u8{ "actions", "keymap", "entities" }) |name| {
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
        b.step(name, b.fmt("Run the {s} example", .{name})).dependOn(&run.step);
        tests.dependOn(&run.step);
    }
}
