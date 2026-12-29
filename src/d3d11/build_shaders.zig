//! Optional offline compiler. Zig rewrite under Apache-2.0 of
//! crates/gpui_renderer_d3d11/build.rs at zed-industries/gpui 8033604e.
//! Run zig run src/d3d11/build_shaders.zig -O small -- OUTPUT_DIR.
//! GPUI_SHADERS_DIR imports a precompiled archive on any host. On Windows
//! GPUI_FXC_PATH overrides SDK discovery. Without fxc the system compiler
//! can still build every stage. Never package empty placeholder objects.
const std = @import("std");
const builtin = @import("builtin");
const sh = @import("shaders.zig");
const n = @import("native.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Environment = std.process.Environ.Map;

fn findCompiler(allocator: Allocator, io: std.Io, environment: *const Environment) !?[]const u8 {
    if (environment.get("GPUI_FXC_PATH")) |file| {
        if (Dir.cwd().access(io, file, .{})) |_| {
            return try Dir.cwd().realPathFileAlloc(io, file, allocator);
        } else |_| {}
    }
    const arch = builtin.cpu.arch;
    const sdk = std.zig.WindowsSdk.find(allocator, io, arch, environment) catch |err| switch (err) {
        error.NotFound, error.PathTooLong => return null,
        error.OutOfMemory => return err,
    };
    defer sdk.free(allocator);
    const host: []const u8 = switch (arch) {
        .x86_64 => "x64",
        .aarch64 => "arm64",
        .x86 => "x86",
        else => return null,
    };
    for ([_]?std.zig.WindowsSdk.Installation{ sdk.windows10sdk, sdk.windows81sdk }) |maybe| {
        const kit = maybe orelse continue;
        for ([_][]const u8{ kit.version, "" }) |version| {
            const file = try std.fs.path.join(allocator, &.{ kit.path, "bin", version, host, "fxc.exe" });
            Dir.cwd().access(io, file, .{}) catch {
                allocator.free(file);
                continue;
            };
            return file;
        }
    }
    return null;
}

fn compileFxc(allocator: Allocator, io: std.Io, compiler: []const u8, output: Dir) !sh.Library {
    // Keep an interrupted compilation separate from an existing archive.
    var random: [12]u8 = undefined;
    io.random(&random);
    const work = ".gpui-fxc-".* ++ std.fmt.bytesToHex(random, .lower);
    try output.createDir(io, &work, .default_dir);
    defer output.deleteTree(io, &work) catch |err| std.log.warn("Could not remove shader scratch directory ({s})", .{@errorName(err)});
    const dir = try output.openDir(io, &work, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "shaders.hlsl", .data = sh.source });
    const source = try dir.realPathFileAlloc(io, "shaders.hlsl", allocator);
    defer allocator.free(source);
    const parent = std.fs.path.dirname(source) orelse return error.InvalidShaderPath;
    const flags: []const []const u8 = if (n.debug) &.{ "/Od", "/Zi" } else &.{"/O3"};
    inline for (sh.modules) |module| {
        inline for (sh.stages) |stage| {
            const entry = sh.entryPoint(module, stage);
            const profile = if (stage == .vertex) "vs_4_1" else "ps_4_1";
            const dest = try std.fs.path.join(allocator, &.{ parent, sh.objectName(module, stage) });
            defer allocator.free(dest);
            const args = [_][]const u8{ compiler, "/nologo", "/T", profile, "/E", entry, "/Fo", dest };
            var argv: [args.len + 3][]const u8 = undefined;
            @memcpy(argv[0..args.len], &args);
            @memcpy(argv[args.len..][0..flags.len], flags);
            argv[args.len + flags.len] = source;
            const result = try std.process.run(allocator, io, .{
                .argv = argv[0 .. args.len + flags.len + 1],
                .stdout_limit = .limited(1024 * 1024),
                .stderr_limit = .limited(1024 * 1024),
            });
            defer allocator.free(result.stdout);
            defer allocator.free(result.stderr);
            if (!result.term.success()) {
                std.log.err("fxc {s} {f}\n{s}{s}", .{ entry, result.term, result.stdout, result.stderr });
                return error.ShaderCompilationFailed;
            }
        }
    }
    return sh.Library.load(allocator, io, dir);
}

/// The input archive is read completely before writing the destination.
pub fn prepare(allocator: Allocator, io: std.Io, environment: *const Environment, output: Dir) !void {
    var library = if (environment.get("GPUI_SHADERS_DIR")) |path| blk: {
        const input = try Dir.cwd().openDir(io, path, .{});
        defer input.close(io);
        break :blk try sh.Library.load(allocator, io, input);
    } else if (n.windows) blk: {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        if (try findCompiler(scratch.allocator(), io, environment)) |compiler| {
            break :blk try compileFxc(allocator, io, compiler, output);
        }
        break :blk try sh.Library.init(allocator);
    } else return error.PrecompiledShadersRequired;
    defer library.deinit();
    try library.write(io, output);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedShaderOutputDirectory;
    const output = try Dir.cwd().createDirPathOpen(init.io, args[1], .{});
    defer output.close(init.io);
    try prepare(init.gpa, init.io, init.environ_map, output);
}

test "d3d11 offline build imports a complete archive without a Windows SDK" {
    const t = std.testing;
    const io = t.io;
    const allocator = t.allocator;
    var input = t.tmpDir(.{});
    defer input.cleanup();
    var output = t.tmpDir(.{});
    defer output.cleanup();
    var env = Environment.init(allocator);
    defer env.deinit();
    if (!n.windows) try t.expectError(error.PrecompiledShadersRequired, prepare(allocator, io, &env, output.dir));
    var library = try sh.Library.fromBytecode(allocator, @splat("DXBC-test-fixture"));
    defer library.deinit();
    try library.write(io, input.dir);
    const path = try input.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(path);
    try env.put("GPUI_SHADERS_DIR", path);
    try env.put("GPUI_FXC_PATH", "not-used-when-importing");
    try prepare(allocator, io, &env, output.dir);
    var imported = try sh.Library.load(allocator, io, output.dir);
    defer imported.deinit();
    for (sh.modules) |module| {
        for (sh.stages) |stage|
            try t.expectEqualSlices(u8, library.shaderBytes(module, stage), imported.shaderBytes(module, stage));
    }
    try input.dir.writeFile(io, .{ .sub_path = "shaders.sha256", .data = "stale" });
    try t.expectError(error.StaleShaders, prepare(allocator, io, &env, output.dir));
}
