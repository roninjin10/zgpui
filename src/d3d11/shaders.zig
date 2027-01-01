//! Shader compilation and loading. Zig rewrite under Apache-2.0 of
//! crates/gpui_renderer_d3d11/build.rs and src/directx_renderer.rs,
//! zed-industries/gpui 8033604e. shaders.hlsl is the unmodified Apache-2.0
//! source from crates/gpui_renderer_d3d11/src/shaders.hlsl at that revision.
const std = @import("std");
const n = @import("native.zig");
const Allocator = std.mem.Allocator;
pub const source = @embedFile("shaders.hlsl");
pub const Module = enum { quad, opaque_quad, shadow, path_tile, underline, monochrome_sprite, subpixel_sprite, polychrome_sprite };
pub const Stage = enum { vertex, fragment };
pub const modules = std.enums.values(Module);
pub const stages = std.enums.values(Stage);
const count = modules.len * stages.len;
pub const Bytecode = [count][]const u8;

pub fn index(module: Module, stage: Stage) usize {
    return @as(usize, @backingInt(module)) * stages.len + @as(usize, @backingInt(stage));
}

pub fn objectName(comptime module: Module, comptime stage: Stage) [:0]const u8 {
    return @tagName(module) ++ (if (stage == .vertex) "_vs.cso" else "_ps.cso");
}

pub fn entryPoint(comptime module: Module, comptime stage: Stage) [:0]const u8 {
    return @tagName(module) ++ "_" ++ @tagName(stage);
}

/// Upstream release archives normalize CRLF before hashing the source.
pub fn digest(bytes: []const u8) [64]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var pieces = std.mem.splitScalar(u8, bytes, '\r');
    while (pieces.next()) |piece| hash.update(piece);
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

fn validate(bytes: []const u8) !void {
    if (bytes.len == 0) return error.EmptyShader;
    if (!std.mem.startsWith(u8, bytes, "DXBC")) return error.InvalidShader;
}

const D3DCompile = *const fn (
    [*]const u8,
    usize,
    [*:0]const u8,
    ?*const anyopaque,
    ?*anyopaque,
    [*:0]const u8,
    [*:0]const u8,
    u32,
    u32,
    *?*n.Blob,
    *?*n.Blob,
) callconv(n.cc) n.Hr;
extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?*anyopaque, u32) callconv(n.cc) ?*anyopaque;
extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(n.cc) ?*const anyopaque;
extern "kernel32" fn FreeLibrary(*anyopaque) callconv(n.cc) i32;

fn blobBytes(blob: *n.Blob) []const u8 {
    return blob.v.get_buffer_pointer(blob)[0..blob.v.get_buffer_size(blob)];
}

fn compileOne(allocator: Allocator, compile_fn: D3DCompile, name: [:0]const u8, stage: Stage) ![]const u8 {
    const profile: [*:0]const u8 = if (stage == .vertex) "vs_4_1" else "ps_4_1";
    const flags: u32 = if (n.debug) 1 | 4 else 0x8000; // /Zi /Od or /O3
    var code: ?*n.Blob = null;
    var diagnostics: ?*n.Blob = null;
    defer n.drop(&code);
    defer n.drop(&diagnostics);
    const hr = compile_fn(source.ptr, source.len, "shaders.hlsl", null, null, name.ptr, profile, flags, 0, &code, &diagnostics);
    n.check(hr) catch {
        if (diagnostics) |log| std.log.err("D3DCompile {s}\n{s}", .{ name, blobBytes(log) });
        return error.ShaderCompilationFailed;
    };
    const bytes = blobBytes(code orelse return error.MissingComObject);
    try validate(bytes);
    return allocator.dupe(u8, bytes);
}

/// Immutable set of all sixteen shader objects. Clone to share across windows
/// and recovery attempts. Each owner releases its reference with deinit.
pub const Library = struct {
    const Storage = struct {
        allocator: Allocator,
        refs: std.atomic.Value(usize) = .init(1),
        objects: Bytecode = @splat(&.{}),
    };
    storage: *Storage,

    fn empty(allocator: Allocator) !Library {
        const storage = try allocator.create(Storage);
        storage.* = .{ .allocator = allocator };
        return .{ .storage = storage };
    }

    /// Compile the embedded source once, using only the system compiler DLL.
    /// Precompiled libraries require neither the DLL nor a Windows SDK.
    pub fn init(allocator: Allocator) !Library {
        if (!n.windows) return error.UnsupportedPlatform;
        const dll = LoadLibraryExW(std.unicode.utf8ToUtf16LeStringLiteral("d3dcompiler_47.dll"), null, 0x800) orelse return error.ShaderCompilerUnavailable;
        defer _ = FreeLibrary(dll);
        const entry = GetProcAddress(dll, "D3DCompile") orelse return error.ShaderCompilerUnavailable;
        const compile_fn: D3DCompile = @ptrCast(@alignCast(entry));
        var result = try empty(allocator);
        errdefer result.deinit();
        inline for (modules) |module| {
            inline for (stages) |stage| {
                result.storage.objects[index(module, stage)] = try compileOne(allocator, compile_fn, entryPoint(module, stage), stage);
            }
        }
        return result;
    }

    /// Copy caller-provided DXBC, e.g. objects embedded by an application.
    /// The device validates each program when creating its shader.
    pub fn fromBytecode(allocator: Allocator, objects: Bytecode) !Library {
        var result = try empty(allocator);
        errdefer result.deinit();
        for (objects, &result.storage.objects) |bytes, *slot| {
            try validate(bytes);
            slot.* = try allocator.dupe(u8, bytes);
        }
        return result;
    }

    /// Read the same directory layout as GPUI_SHADERS_DIR. A present
    /// shaders.sha256 must match the embedded source. The directory is borrowed.
    pub fn load(allocator: Allocator, io: std.Io, dir: std.Io.Dir) !Library {
        const marker = dir.readFileAlloc(io, "shaders.sha256", allocator, .limited(4096)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (marker) |bytes| {
            defer allocator.free(bytes);
            if (!std.mem.eql(u8, std.mem.trim(u8, bytes, " \t\r\n"), &digest(source))) return error.StaleShaders;
        }
        var result = try empty(allocator);
        errdefer result.deinit();
        inline for (modules) |module| {
            inline for (stages) |stage| {
                const bytes = try dir.readFileAlloc(io, objectName(module, stage), allocator, .limited(32 * 1024 * 1024));
                result.storage.objects[index(module, stage)] = bytes;
                try validate(bytes);
            }
        }
        return result;
    }

    /// Export for subsequent loads or for a cross-compiled application.
    pub fn write(self: Library, io: std.Io, dir: std.Io.Dir) !void {
        // A partial write must never leave a valid marker on mixed bytecode.
        try dir.writeFile(io, .{ .sub_path = "shaders.sha256", .data = "incomplete" });
        inline for (modules) |module| {
            inline for (stages) |stage| {
                try dir.writeFile(io, .{ .sub_path = objectName(module, stage), .data = self.shaderBytes(module, stage) });
            }
        }
        try dir.writeFile(io, .{ .sub_path = "shaders.sha256", .data = &(digest(source) ++ "\n".*) });
    }

    pub fn shaderBytes(self: Library, module: Module, stage: Stage) []const u8 {
        return self.storage.objects[index(module, stage)];
    }

    pub fn clone(self: Library) Library {
        _ = self.storage.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn deinit(self: *Library) void {
        const s = self.storage;
        if (s.refs.fetchSub(1, .acq_rel) == 1) {
            for (s.objects) |object| s.allocator.free(object);
            s.allocator.destroy(s);
        }
        self.* = undefined;
    }
};

test "d3d11 shader source, release digest, object names and entry points" {
    try std.testing.expectEqualStrings("ec6faff93a4b3416d431c82bbeff65817f14167878b329e9cab68a35d58b9286", &digest(source));
    try std.testing.expectEqual(digest("a\nb"), digest("a\r\nb"));
    var seen: [count]bool = @splat(false);
    inline for (modules) |module| {
        inline for (stages) |stage| {
            try std.testing.expect(std.mem.indexOf(u8, source, comptime " " ++ entryPoint(module, stage) ++ "(") != null);
            try std.testing.expect(!seen[index(module, stage)]);
            seen[index(module, stage)] = true;
        }
    }
    try std.testing.expectEqualStrings("path_tile_ps.cso", objectName(.path_tile, .fragment));
}

fn checkOwnership(allocator: Allocator) !void {
    const objects: Bytecode = @splat("DXBCabcd");
    var result = try Library.fromBytecode(allocator, objects);
    var copy = result.clone();
    result.deinit();
    defer copy.deinit();
    try std.testing.expectEqualStrings("DXBCabcd", copy.shaderBytes(.shadow, .vertex));
}

test "d3d11 shader ownership unwinds every allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkOwnership, .{});
}

test "d3d11 archive roundtrip and rejection of missing, empty, malformed and stale objects" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const dir = temp.dir;
    var objects: Bytecode = undefined;
    inline for (modules) |module| {
        inline for (stages) |stage| objects[index(module, stage)] = comptime "DXBC" ++ objectName(module, stage);
    }
    var src = try Library.fromBytecode(a, objects);
    defer src.deinit();
    try src.write(io, dir);
    var dest = try Library.load(a, io, dir);
    defer dest.deinit();
    for (objects, dest.storage.objects) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    try dir.writeFile(io, .{ .sub_path = "shaders.sha256", .data = "old" });
    try std.testing.expectError(error.StaleShaders, Library.load(a, io, dir));
    try dir.deleteFile(io, "shaders.sha256");
    const name = objectName(.polychrome_sprite, .fragment);
    try dir.deleteFile(io, name);
    try std.testing.expectError(error.FileNotFound, Library.load(a, io, dir));
    try dir.writeFile(io, .{ .sub_path = name, .data = "" });
    try std.testing.expectError(error.EmptyShader, Library.load(a, io, dir));
    try dir.writeFile(io, .{ .sub_path = name, .data = "bad" });
    try std.testing.expectError(error.InvalidShader, Library.load(a, io, dir));
}

test "d3d11 Windows compiles every 4.1 shader" {
    if (!n.windows) return error.SkipZigTest;
    var library = try Library.init(std.testing.allocator);
    defer library.deinit();
    for (library.storage.objects) |program| try std.testing.expect(program.len > 32);
}
