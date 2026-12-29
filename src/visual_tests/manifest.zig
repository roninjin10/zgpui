//! Render set metadata from crates/gpui_visual_tests/src/manifest.rs.
//! Zig rewrite under Apache-2.0. Strings borrow the manifest's storage.
const std = @import("std");
const builtin = @import("builtin");
const Str = []const u8;
pub const MANIFEST_FILE = "manifest.json";

pub const Platform = struct {
    os: Str,
    arch: Str,
    renderer: Str,
    text_system: Str,

    pub fn current() Platform {
        const os = builtin.os.tag;
        return .{
            .os = @tagName(os),
            .arch = @tagName(builtin.cpu.arch),
            .renderer = switch (os) {
                .macos => "Metal",
                .windows => "Direct3D 11",
                .linux, .freebsd => "wgpu",
                else => "none",
            },
            .text_system = switch (os) {
                .macos => "Core Text",
                .windows => "DirectWrite",
                .linux, .freebsd => "HarfBuzz / FreeType",
                else => "none",
            },
        };
    }
};

pub const Runner = struct {
    image_os: Str,
    image_version: Str,
    pub fn fromEnv(env: *const std.process.Environ.Map) ?Runner {
        return .{ .image_os = env.get("ImageOS") orelse return null, .image_version = env.get("ImageVersion") orelse return null };
    }
};

pub const SceneEntry = struct {
    name: Str,
    description: Str,
    width: f32,
    height: f32,
    frames: []const Str,
    /// Only the frame name array is allocated. Use an arena or free it separately.
    pub fn describe(a: std.mem.Allocator, scene: anytype) !SceneEntry {
        const names = try a.alloc(Str, scene.frames.len);
        for (names, scene.frames) |*name, frame| name.* = frame.name;
        return .{ .name = scene.name, .description = scene.description, .width = scene.size.width.value, .height = scene.size.height.value, .frames = names };
    }
};
pub const ImageEntry = struct {
    file: Str,
    scene: Str,
    frame: Str,
    scale: f32,
    backdrop: Str,
    width: u32,
    height: u32,
};

pub const Manifest = struct {
    platform: Platform,
    commit: ?Str = null,
    runner: ?Runner = null,
    scenes: []const SceneEntry,
    images: []const ImageEntry,

    /// Returned strings survive directory closure. Call deinit on the parsed result.
    pub fn read(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !std.json.Parsed(Manifest) {
        const bytes = try dir.readFileAlloc(io, MANIFEST_FILE, a, .limited(64 * 1024 * 1024));
        defer a.free(bytes);
        return std.json.parseFromSlice(Manifest, a, bytes, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
    }
    pub fn write(self: Manifest, a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !void {
        const bytes = try std.json.Stringify.valueAlloc(a, self, .{ .whitespace = .indent_2 });
        defer a.free(bytes);
        try dir.writeFile(io, .{ .sub_path = MANIFEST_FILE, .data = bytes });
    }
};

test "visual manifest preserves non-ASCII descriptions, frames, fractions and CI data" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const m = Manifest{ .platform = Platform.current(), .commit = "123", .runner = .{ .image_os = "test", .image_version = "1" }, .scenes = &.{.{ .name = "a", .description = "中文", .width = 1, .height = 2, .frames = &.{"f"} }}, .images = &.{.{ .file = "a.png", .scene = "a", .frame = "f", .scale = 1.25, .backdrop = "dark", .width = 1, .height = 3 }} };
    try m.write(t.allocator, t.io, tmp.dir);
    const parsed = try Manifest.read(t.allocator, t.io, tmp.dir);
    defer parsed.deinit();
    try t.expectEqualDeep(m, parsed.value);
}
