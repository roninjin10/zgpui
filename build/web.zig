//! Optional browser artifact. The host application and its dependencies
//! share one wasm32 target independent of the native library's target.
const std = @import("std");
pub fn add(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const mode: std.builtin.OptimizeMode = .small;
    const opts = b.addOptions();
    opts.addOption(bool, "serde", false);
    const zafi = b.createModule(.{ .root_source_file = b.path("vendor/zafi/src/root.zig"), .target = target, .optimize = mode, .single_threaded = true, .imports = &.{.{ .name = "zafi_options", .module = opts.createModule() }} });
    const core = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = mode, .single_threaded = true, .imports = &.{.{ .name = "zafi", .module = zafi }} });
    @import("svg.zig").add(b, core);
    @import("image_codec.zig").add(b, core);
    const demo = b.addExecutable(.{ .name = "hello_web", .root_module = b.createModule(.{ .root_source_file = b.path("web/example.zig"), .target = target, .optimize = mode, .single_threaded = true, .imports = &.{.{ .name = "zgpui", .module = core }} }) });
    demo.entry = .disabled;
    demo.rdynamic = true;
    demo.export_memory = true;
    demo.stack_size = 4 * 1024 * 1024;
    const build_web = b.step("web", "Build the GPUI browser application in zig-out/web");
    build_web.dependOn(&b.addInstallFile(demo.getEmittedBin(), "web/hello_web.wasm").step);
    for ([_]Str{ "index.html", "host.mjs", "webgl.mjs", "events.mjs", "check.mjs" }) |name| {
        const dest = b.fmt("web/{s}", .{name});
        build_web.dependOn(&b.addInstallFile(b.path(dest), dest).step);
    }
    build_web.dependOn(&b.addInstallFile(b.path("src/wgpu/web.mjs"), "web/wgpu.mjs").step);
    const check = b.step("web-test", "Run browser integration tests with a sandboxed headless Chrome");
    const script = b.addSystemCommand(&.{"python3"});
    script.addFileArg(b.path("web/test.py"));
    script.addFileArg(demo.getEmittedBin());
    script.addPassthruArgs();
    script.step.dependOn(build_web);
    check.dependOn(&script.step);
}
const Str = []const u8;
