//! Build the example's Zig entry point for an Xcode host. Package the
//! archive with examples/ios/build-simulator.sh using the selected SDK.
const std = @import("std");

pub fn add(b: *std.Build, gpui: *std.Build.Module) void {
    const target = gpui.resolved_target.?;
    if (target.result.os.tag != .ios) return;
    // Clang links the final app and resolves SDK frameworks. Compile the
    // same source and dependencies without feeding those frameworks to ar.
    const core = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = gpui.optimize,
        .link_libc = true,
    });
    for (gpui.import_table.keys(), gpui.import_table.values()) |name, module| core.addImport(name, module);
    const editor = b.createModule(.{
        .root_source_file = b.path("examples/input.zig"),
        .target = target,
        .optimize = gpui.optimize,
        .imports = &.{.{ .name = "zgpui", .module = core }},
    });
    const example = b.addLibrary(.{
        .name = "zgpui_ios_example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/ios/main.zig"),
            .target = target,
            .optimize = gpui.optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "zgpui", .module = core },
                .{ .name = "editor", .module = editor },
            },
        }),
    });
    example.bundle_compiler_rt = true;
    const step = b.step("ios-example", "Install the static iOS example for the selected Apple SDK");
    step.dependOn(&b.addInstallArtifact(example, .{}).step);
}
