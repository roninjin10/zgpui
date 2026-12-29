//! Monochrome SVG atlas lookup. Zig rewrite under Apache-2.0 of
//! crates/gpui/src/window.rs and svg_renderer.rs in zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const g = @import("../geometry.zig");
const a = @import("../atlas.zig");
const Intrinsic = g.Size(f32);

/// Borrow a parsed document for a synchronous paint. The document supplies
/// intrinsicSize() Size(f32) and renderAlphaMask(size, limit) !SvgAlphaMask.
pub const ParsedSvg = struct {
    ptr: *const anyopaque,
    intrinsic: *const fn (*const anyopaque) Intrinsic,
    render: *const fn (*const anyopaque, a.DeviceSize, g.DevicePixels) anyerror!a.SvgAlphaMask,

    pub fn init(document: anytype) ParsedSvg {
        const Document = @TypeOf(document.*);
        const Adapter = struct {
            fn cast(ptr: *const anyopaque) *const Document {
                return @ptrCast(@alignCast(ptr));
            }
            fn size(ptr: *const anyopaque) Intrinsic {
                return cast(ptr).intrinsicSize();
            }
            fn mask(ptr: *const anyopaque, requested: a.DeviceSize, limit: g.DevicePixels) anyerror!a.SvgAlphaMask {
                return cast(ptr).renderAlphaMask(requested, limit);
            }
        };
        return .{ .ptr = document, .intrinsic = Adapter.size, .render = Adapter.mask };
    }
};

/// Inputs are borrowed through the atlas call. As in GPUI, the caller
/// chooses a unique path for each distinct binary or external document.
pub const SvgContent = union(enum) {
    embedded,
    bytes: []const u8,
    parsed: ParsedSvg,

    fn prefix(self: SvgContent, path: []const u8) []const u8 {
        return switch (self) {
            .embedded => if (std.mem.startsWith(u8, path, "__")) "__embedded_svg__" else "",
            .bytes => if (std.mem.startsWith(u8, path, "__binary_svg__")) "" else "__bytes_svg__",
            .parsed => "",
        };
    }
};

pub const Mask = struct {
    tile: a.AtlasTile,
    intrinsic: Intrinsic,
};

// A parsed SVG always has positive finite intrinsic dimensions. Enforce
// the same precondition at the renderer boundary before caching its mask.
fn validateSize(size: Intrinsic) !void {
    if (!(size.width > 0 and size.height > 0 and std.math.isFinite(size.width) and std.math.isFinite(size.height)))
        return error.InvalidSvgSize;
}

/// Ordinary embedded paths use the borrowed key directly. Any temporary
/// prefix is released once the atlas has taken its own copy on insertion.
pub fn lookup(
    allocator: std.mem.Allocator,
    atlas: a.PlatformAtlas,
    path: []const u8,
    content: SvgContent,
    requested: a.DeviceSize,
    renderer: anytype,
) !?Mask {
    const prefix = content.prefix(path);
    const owned = if (prefix.len != 0) try std.mem.concat(allocator, u8, &.{ prefix, path }) else null;
    defer if (owned) |key| allocator.free(key);
    const Builder = struct {
        renderer: @TypeOf(renderer),
        path: []const u8,
        content: SvgContent,
        size: a.DeviceSize,
        limit: g.DevicePixels,

        fn build(self: *const @This()) anyerror!?a.SvgAlphaMask {
            const mask = switch (self.content) {
                .parsed => |doc| try doc.render(doc.ptr, self.size, self.limit),
                .embedded, .bytes => try self.renderer.renderAlphaMask(self.path, self.bytes(), self.size, self.limit) orelse return null,
            };
            errdefer mask.deinit();
            try validateSize(mask.intrinsic_size);
            return mask;
        }

        fn bytes(self: *const @This()) ?[]const u8 {
            return if (self.content == .bytes) self.content.bytes else null;
        }

        fn intrinsic(self: *const @This()) anyerror!?Intrinsic {
            return switch (self.content) {
                .parsed => |doc| doc.intrinsic(doc.ptr),
                .embedded, .bytes => try self.renderer.intrinsicSize(self.path, self.bytes()),
            };
        }
    };
    // The atlas cannot be re-entered from its builder.
    const builder: Builder = .{
        .renderer = renderer,
        .path = path,
        .content = content,
        .size = requested,
        .limit = atlas.maxTextureDimension(),
    };
    const entry = try atlas.getOrInsertSvgWith(.{ .path = owned orelse path, .size = requested }, .init(&builder, Builder.build)) orelse return null;
    const intrinsic = entry.svg_size orelse blk: {
        const size = try builder.intrinsic() orelse return null;
        try validateSize(size);
        break :blk size;
    };
    return .{ .tile = entry.tile, .intrinsic = intrinsic };
}
