//! Static provider. The demo has no working directory or network requirements.
const std = @import("std");
const gpui = @import("zgpui");
pub const arrow = @embedFile("arrow_circle.svg");
pub const icon = @embedFile("app-icon.png");
pub const cat = @embedFile("cat.gif");
pub const colors = @embedFile("color.svg");
pub const oriented = @embedFile("exif-orientation-rotate-180.jpg");
pub const dragon = @embedFile("dragon.svg");
const entry_names = [_]gpui.SharedString{
    .newStatic("arrow_circle.svg"), .newStatic("app-icon.png"), .newStatic("cat.gif"), .newStatic("color.svg"), .newStatic("oriented.jpg"), .newStatic("dragon.svg"),
};
const entries = [_][]const u8{ arrow, icon, cat, colors, oriented, dragon };
const Source = struct {
    pub fn load(_: *const Source, path: []const u8) !?gpui.AssetBytes {
        for (&entry_names, entries) |*name, bytes| if (std.mem.eql(u8, path, name.asStr())) return .fromBorrowed(bytes);
        return null;
    }
    pub fn list(_: *const Source, path: []const u8) !gpui.AssetList {
        return .fromBorrowed(if (path.len == 0) &entry_names else &.{});
    }
};
const embedded = Source{};
pub fn options(a: std.mem.Allocator, _: std.Io) !gpui.ApplicationOptions {
    return .{ .asset_source = .init(&embedded), .image_decoder = try gpui.image_codec.initImageDecoder(a) };
}
pub fn decoded(cx: *gpui.App, bytes: []const u8) !gpui.RenderImage {
    const decoder = cx.imageDecoder();
    return try decoder.decode(bytes, null, .{}) orelse error.ImageFixtureUnavailable;
}
