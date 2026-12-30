//! Zig rewrite under Apache-2.0 of crates/gpui_platform/benches/realistic_ui.rs
//! in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const ui = @import("common.zig");
const api = @import("../../assets.zig");
const Icon = struct {
    path: []const u8,
    bytes: []const u8,
    fn init(comptime name: []const u8, comptime data: []const u8) Icon {
        return .{ .path = "icons/" ++ name ++ ".svg", .bytes = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 16 16\" width=\"16\" height=\"16\"><path d=\"" ++ data ++
            "\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.5\" stroke-linecap=\"round\" stroke-linejoin=\"round\"/></svg>" };
    }
};
const icons = [_]Icon{
    .init("file_rust", "M3 2h7l3 3v9H3V2zm6 1v3h3M5 9h6M5 11.5h4"),
    .init("file_code", "M3 2h7l3 3v9H3V2zm3 6l-1.5 1.5L6 11m4-3l1.5 1.5L10 11"),
    .init("folder", "M2 4h4l1.5 2H14v7H2V4z"),
    .init("chevron_right", "M6 4l4 4-4 4"),
    .init("chevron_down", "M4 6l4 4 4-4"),
    .init("close", "M4 4l8 8M12 4l-8 8"),
    .init("git_branch", "M5 3a1.5 1.5 0 1 0 0 3 1.5 1.5 0 0 0 0-3zm6 2a1.5 1.5 0 1 0 0 3 1.5 1.5 0 0 0 0-3zM5 6v7m0-3c0-1.5 6-1 6-2"),
    .init("magnifying_glass", "M7 3a4 4 0 1 0 0 8 4 4 0 0 0 0-8zm3 7l3.5 3.5"),
    .init("settings", "M8 5.5a2.5 2.5 0 1 0 0 5 2.5 2.5 0 0 0 0-5zM8 2v1.5M8 12.5V14M2 8h1.5M12.5 8H14M3.8 3.8l1 1m6.4 6.4l1 1m0-8.4l-1 1m-6.4 6.4l-1 1"),
    .init("bell", "M8 2a4 4 0 0 0-4 4v3l-1.5 2h11L12 9V6a4 4 0 0 0-4-4zm-1.5 11a1.5 1.5 0 0 0 3 0"),
    .init("ai_zed", "M3 4h10L5 12h8"),
    .init("sparkle", "M8 1.5l1.8 4.7 4.7 1.8-4.7 1.8L8 14.5l-1.8-4.7L1.5 8l4.7-1.8z"),
    .init("warning", "M8 2.5L14 13H2L8 2.5zM8 6.5v3m0 2v.5"),
    .init("arrow_up", "M8 13V3M4 7l4-4 4 4"),
    .init("split", "M2.5 3h11v10h-11V3zM8 3v10"),
    .init("ellipsis", "M3.5 8h.5M8 8h.5M12.5 8h.5"),
    .init("plus", "M8 3v10M3 8h10"),
    .init("copy", "M5.5 5.5h7v8h-7v-8zM3.5 10.5V3.5h7"),
    .init("tool_terminal", "M2.5 3h11v10h-11V3zM5 6.5l2 1.5-2 1.5M8.5 10h2.5"),
    .init("check", "M3.5 8.5l3 3 6-6.5"),
    .init("terminal", "M3 4.5l3.5 3.5L3 11.5M8 11.5h5"),
    .init("debug", "M5 6h6v5a3 3 0 0 1-6 0V6zm1-2.5h4M3 8h2m6 0h2M3.5 11l1.5-.5m6 0l1.5.5"),
};

/// Static SVG contents can be borrowed by the loader across frames.
pub const Assets = struct {
    a: std.mem.Allocator,
    pub fn load(_: *const Assets, path: []const u8) !?api.AssetBytes {
        for (icons) |icon| if (std.mem.eql(u8, icon.path, path)) return .{ .borrowed = icon.bytes };
        return null;
    }
    pub fn list(self: *const Assets, prefix: []const u8) !api.AssetList {
        var names: [icons.len]ui.String = undefined;
        var n: usize = 0;
        inline for (icons) |icon| {
            if (std.mem.startsWith(u8, icon.path, prefix)) {
                names[n] = .newStatic(icon.path);
                n += 1;
            }
        }
        return .init(self.a, names[0..n]);
    }
    pub fn install(cx: *ui.Cx) !void {
        var source = try api.AssetSource.initOwned(cx.shared.allocator(), Assets{ .a = cx.shared.allocator() });
        defer source.deinit();
        try cx.setAssetSource(source);
    }
};
test "real benchmark SVG source filters paths and borrows exact inline assets" {
    const t = std.testing;
    const a = Assets{ .a = t.allocator };
    var all = try a.list("icons/");
    defer all.deinit();
    try t.expectEqual(22, all.asRef().len);
    var files = try a.list("icons/file_");
    defer files.deinit();
    try t.expectEqual(2, files.asRef().len);
    for (all.asRef()) |*path| {
        var bytes = (try a.load(path.asStr())).?;
        defer bytes.deinit();
        try t.expect(std.mem.endsWith(u8, bytes.asRef(), "</svg>"));
    }
    try t.expect(try a.load("icons/missing.svg") == null);
}
