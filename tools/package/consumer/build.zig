const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const dep = b.dependency("zgpui", .{ .target = target, .optimize = optimize });
    const consumer = b.createModule(.{
        .root_source_file = b.path("consumer.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zgpui", .module = dep.module("zgpui") }},
    });
    // Resolve the example's files from the installed dependency, including
    // when the consumer directory and dependency cache have different roots.
    consumer.addAnonymousImport("fixture_png", .{ .root_source_file = dep.path("examples/media/app-icon.png") });
    consumer.addAnonymousImport("fixture_jpeg", .{ .root_source_file = dep.path("examples/media/exif-orientation-rotate-180.jpg") });
    const tests = b.addTest(.{ .root_module = consumer });
    b.step("check", "Build the downstream tests for the selected target").dependOn(&tests.step);
    const run = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run the native downstream tests");
    test_step.dependOn(&run.step);
    const hello = b.addExecutable(.{
        .name = "hello",
        .root_module = b.createModule(.{
            .root_source_file = dep.path("examples/hello_world.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    hello.root_module.addImport("zgpui", dep.module("zgpui"));
    const launch = b.addRunArtifact(hello);
    launch.addArg("--headless");
    test_step.dependOn(&launch.step);
}
