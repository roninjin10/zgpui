//! Offscreen captures use the same native libraries and codecs as the application.
const std = @import("std");

pub fn add(b: *std.Build, visual: *std.Build.Module, manifest: ?std.Build.Module.RcSourceFile) void {
    const install = b.step("install-visual", "Install the scene renderer and comparator");
    const tests = b.step("visual-test", "Test scenes, render invariants and image comparison");
    const suite = b.addTest(.{ .root_module = visual, .filters = &.{"visual"} });
    const run_suite = b.addRunArtifact(suite);
    // Re-read local fixtures and exercise the active graphics device on each run.
    run_suite.has_side_effects = true;
    tests.dependOn(&run_suite.step);

    inline for (.{ "render_scenes", "compare_scenes" }) |name| {
        const mod = b.createModule(.{
            .root_source_file = b.path("src/visual_tests/" ++ name ++ ".zig"),
            .target = visual.resolved_target,
            .optimize = visual.optimize,
        });
        if (comptime std.mem.eql(u8, name, "render_scenes")) {
            mod.addImport("visual_tests", visual);
        } else if (manifest) |rc| {
            // The standalone comparator does not import the visual module.
            mod.addWin32ResourceFile(rc);
        }
        const exe = b.addExecutable(.{ .name = name, .root_module = mod });
        install.dependOn(&b.addInstallArtifact(exe, .{}).step);
        const run = b.addRunArtifact(exe);
        run.addPassthruArgs();
        b.step(name, "Run the " ++ name ++ " tool").dependOn(&run.step);
        const cli_tests = b.addTest(.{ .root_module = mod, .filters = &.{"visual"} });
        tests.dependOn(&b.addRunArtifact(cli_tests).step);
    }
}
