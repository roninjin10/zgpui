//! GPUI sprite atlas. Zig rewrite under Apache-2.0 of zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37, crates/gpui/src/atlas.rs,
//! platform.rs, platform/headless.rs and window/image_atlas.rs.
//!
//! AtlasTile is the C-layout scene value. AtlasState owns a key cache and a
//! backend. Pass its borrowed platform() interface to painting code. A saved
//! tile may have gone away since painting, so validate it before drawing.
//! Use the same ImageId.next() sequence for images and derived SVG rasters.

const std = @import("std");
const g = @import("geometry.zig");
const platform_impl = @import("atlas/platform.zig");
const images = @import("atlas/image_atlas.zig");
const painting = @import("atlas/paint.zig");
pub const ImageLifetime = images.ImageLifetime;
pub const ImageSource = images.ImageSource;
pub const ImageTileKey = images.ImageTileKey;
pub const SvgRasterKey = images.SvgRasterKey;
pub const WindowImageAtlasCache = images.WindowImageAtlasCache;
pub const PaintRecords = images.PaintRecords;
pub const max_inactive_image_atlas_bytes = images.max_inactive_image_atlas_bytes;
pub const ImagePaint = painting.ImagePaint;
pub const PaintedImage = painting.PaintedImage;
pub const paintRasterSize = painting.paintRasterSize;
pub const snapBounds = painting.snapBounds;
pub const svgMaskSize = painting.svgMaskSize;
pub const svgMaskRasterSize = painting.svgMaskRasterSize;
pub const svgMaskBounds = painting.svgMaskBounds;
const packing = @import("atlas/allocator.zig");
const storage = @import("atlas/packed.zig");
pub const PackedAtlas = storage.PackedAtlas;
pub const PackedAtlasBackend = storage.PackedAtlasBackend;
pub const TextureInfo = storage.TextureInfo;
pub const isDedicatedSize = storage.isDedicatedSize;
pub const default_atlas_size = storage.default_atlas_size;
pub const dedicated_texture_threshold = storage.dedicated_texture_threshold;
pub const max_packed_tiles_per_texture = storage.max_packed_tiles_per_texture;
pub const AtlasTextureList = packing.AtlasTextureList;
pub const AtlasAllocator = packing.AtlasAllocator;
pub const Allocation = packing.Allocation;

pub const DevicePixels = g.DevicePixels;
pub const DeviceSize = g.Size(DevicePixels);
pub const DevicePoint = g.Point(DevicePixels);
pub const DeviceBounds = g.Bounds(DevicePixels);

pub const AtlasBackend = platform_impl.AtlasBackend;
pub const AtlasState = platform_impl.AtlasState;
pub const PlatformAtlas = platform_impl.PlatformAtlas;
pub const HeadlessAtlas = platform_impl.HeadlessAtlas;
pub const SharedHeadlessAtlas = platform_impl.SharedHeadlessAtlas;
pub const HeadlessAtlasBackend = platform_impl.HeadlessAtlasBackend;
pub const AtlasInvalidationFlag = platform_impl.AtlasInvalidationFlag;
pub const AtlasData = platform_impl.AtlasData;
pub const AtlasBuilder = platform_impl.AtlasBuilder;
pub const SvgAlphaMask = platform_impl.SvgAlphaMask;
pub const SvgBuilder = platform_impl.SvgBuilder;
pub const AtlasPredicate = platform_impl.AtlasPredicate;

/// Device-pixel dimensions for tile builders and backends.
pub fn deviceSize(width: i32, height: i32) DeviceSize {
    return .init(.init(width), .init(height));
}

/// This discriminant is shared with the shader.
pub const AtlasTextureKind = enum(u32) {
    monochrome = 0,
    polychrome = 1,
    subpixel = 2,

    pub fn bytesPerPixel(self: AtlasTextureKind) usize {
        return if (self == .monochrome) 1 else 4;
    }

    pub fn byteCount(self: AtlasTextureKind, size: DeviceSize) usize {
        const w: usize = @intCast(@max(0, size.width.value));
        const h: usize = @intCast(@max(0, size.height.value));
        return w *| h *| self.bytesPerPixel();
    }
};

/// Texture slots are indexed separately for each format.
pub const AtlasTextureId = extern struct {
    index: u32,
    kind: AtlasTextureKind,

    pub fn eql(self: AtlasTextureId, other: AtlasTextureId) bool {
        return self.index == other.index and self.kind == other.kind;
    }
};

/// The serialized u32 is opaque. Keep all bits when exchanging allocator IDs.
pub const TileId = extern struct {
    value: u32,

    pub fn deserialize(value: u32) TileId {
        return .{ .value = value };
    }

    pub fn serialize(self: TileId) u32 {
        return self.value;
    }

    pub fn order(self: TileId, other: TileId) std.math.Order {
        return std.math.order(self.value, other.value);
    }
};

/// C-layout equivalents of the native geometry containers, in device pixels.
pub const AtlasPoint = extern struct {
    x: DevicePixels = .{},
    y: DevicePixels = .{},

    pub fn toGeometry(self: AtlasPoint) DevicePoint {
        return .init(self.x, self.y);
    }
};

pub const AtlasSize = extern struct {
    width: DevicePixels = .{},
    height: DevicePixels = .{},

    pub fn toGeometry(self: AtlasSize) DeviceSize {
        return .init(self.width, self.height);
    }
};

pub const AtlasBounds = extern struct {
    origin: AtlasPoint = .{},
    size: AtlasSize = .{},

    pub fn init(origin: DevicePoint, size: DeviceSize) AtlasBounds {
        return .{
            .origin = .{ .x = origin.x, .y = origin.y },
            .size = .{ .width = size.width, .height = size.height },
        };
    }

    pub fn fromGeometry(bounds: DeviceBounds) AtlasBounds {
        return .init(bounds.origin, bounds.size);
    }

    pub fn toGeometry(self: AtlasBounds) DeviceBounds {
        return .init(self.origin.toGeometry(), self.size.toGeometry());
    }

    pub fn isEmpty(self: AtlasBounds) bool {
        return self.toGeometry().isEmpty();
    }

    pub fn bottomRight(self: AtlasBounds) DevicePoint {
        return self.toGeometry().bottomRight();
    }
};

/// Scene and shader ABI. Cropping changes only bounds, preserving the ID.
pub const AtlasTile = extern struct {
    texture_id: AtlasTextureId,
    tile_id: TileId,
    padding: u32 = 0,
    bounds: AtlasBounds,

    pub fn eql(self: AtlasTile, other: AtlasTile) bool {
        return std.meta.eql(self, other);
    }
};

comptime {
    if (@sizeOf(AtlasTile) != 32 or @alignOf(AtlasTile) != 4 or
        @sizeOf(AtlasTextureId) != 8 or @offsetOf(AtlasTextureId, "kind") != 4 or
        @offsetOf(AtlasTile, "tile_id") != 8 or @offsetOf(AtlasTile, "padding") != 12 or
        @offsetOf(AtlasTile, "bounds") != 16 or @offsetOf(AtlasBounds, "size") != 8 or
        @offsetOf(AtlasPoint, "y") != 4 or @offsetOf(AtlasSize, "height") != 4)
        @compileError("AtlasTile must match the GPUI shader layout");
}

/// CPU metadata. Intrinsic dimensions are independent of the uploaded mask.
pub const AtlasEntry = struct {
    tile: AtlasTile,
    svg_size: ?g.Size(f32) = null,
};

/// Stable value forms of the keys from text_system.rs, assets.rs and svg_renderer.rs.
pub const RenderGlyphParams = @import("font.zig").RenderGlyphParams;

pub const ImageId = enum(usize) {
    _,

    var counter = std.atomic.Value(usize).init(0);

    pub fn next() ImageId {
        return @fromBackingInt(@intCast(counter.fetchAdd(1, .seq_cst)));
    }
};

pub const RenderImageParams = struct {
    image_id: ImageId,
    frame_index: usize = 0,
};

pub const RenderSvgParams = struct {
    /// The cache duplicates these bytes on insertion.
    path: []const u8,
    size: DeviceSize,
};

pub const AtlasKey = union(enum) {
    glyph: RenderGlyphParams,
    svg: RenderSvgParams,
    image: RenderImageParams,

    pub fn textureKind(self: AtlasKey) AtlasTextureKind {
        return switch (self) {
            .glyph => |p| if (p.is_emoji) .polychrome else if (p.subpixel_rendering) .subpixel else .monochrome,
            .svg => .monochrome,
            .image => .polychrome,
        };
    }

    // Compare short icon paths in two unaligned words, both entirely
    // within each slice. The overlap is intentional and leaves no gap.
    inline fn pathEql(lhs: []const u8, rhs: []const u8) bool {
        if (lhs.len != rhs.len) return false;
        inline for (.{ u64, u128, u32, u16 }) |Word| {
            const width = @sizeOf(Word);
            if (lhs.len -% width <= width) {
                const last = lhs.len - width;
                const head = std.mem.readInt(Word, lhs[0..width], .little) ^ std.mem.readInt(Word, rhs[0..width], .little);
                const tail = std.mem.readInt(Word, lhs[last..][0..width], .little) ^ std.mem.readInt(Word, rhs[last..][0..width], .little);
                return head | tail == 0;
            }
        }
        return std.mem.eql(u8, lhs, rhs);
    }

    pub fn eql(self: AtlasKey, other: AtlasKey) bool {
        if (std.meta.activeTag(self) != std.meta.activeTag(other)) return false;
        return switch (self) {
            .glyph => |p| p.eql(other.glyph),
            .svg => |p| p.size.width.value == other.svg.size.width.value and
                p.size.height.value == other.svg.size.height.value and pathEql(p.path, other.svg.path),
            .image => |p| p.image_id == other.image.image_id and p.frame_index == other.image.frame_index,
        };
    }

    pub fn hash(self: AtlasKey) u64 {
        return switch (self) {
            .glyph => |p| p.hash(),
            .svg => |p| blk: {
                var hasher = std.hash.Wyhash.init(1);
                std.hash.autoHash(&hasher, p.size);
                hasher.update(p.path);
                break :blk hasher.final();
            },
            .image => |p| blk: {
                const words = [2]u64{ @backingInt(p.image_id), @as(u64, p.frame_index) };
                break :blk std.hash.Wyhash.hash(2, std.mem.asBytes(&words));
            },
        };
    }
};

test "shader layout, opaque allocation IDs and geometry conversion" {
    const tile: AtlasTile = .{
        .texture_id = .{ .kind = .subpixel, .index = 7 },
        .tile_id = .deserialize(0xfffeabcd),
        .padding = 2,
        .bounds = .init(.init(.init(10), .init(11)), deviceSize(12, 13)),
    };
    try std.testing.expectEqual([8]u32{ 7, 2, 0xfffeabcd, 2, 10, 11, 12, 13 }, std.mem.bytesAsValue([8]u32, std.mem.asBytes(&tile)).*);
    try std.testing.expectEqual(0xfffeabcd, tile.tile_id.serialize());
    try std.testing.expectEqual(.gt, tile.tile_id.order(.deserialize(5)));
    try std.testing.expectEqual(tile.bounds, AtlasBounds.fromGeometry(tile.bounds.toGeometry()));
}

test "glyph keys canonicalize signed zero, preserve NaN payloads and prefer emoji" {
    var a: AtlasKey = .{ .glyph = .{ .font_id = .{ .value = 2 }, .glyph_id = .{ .value = 4 }, .font_size = g.px(-0.0), .scale_factor = -0.0 } };
    var b = a;
    b.glyph.font_size = g.px(0);
    b.glyph.scale_factor = 0;
    try std.testing.expect(a.eql(b));
    try std.testing.expectEqual(a.hash(), b.hash());
    a.glyph.scale_factor = @bitCast(@as(u32, 0x7fc00001));
    b.glyph.scale_factor = @bitCast(@as(u32, 0x7fc00002));
    try std.testing.expect(a.eql(a) and !a.eql(b));
    try std.testing.expectEqual(.monochrome, a.textureKind());
    a.glyph.subpixel_rendering = true;
    try std.testing.expectEqual(.subpixel, a.textureKind());
    a.glyph.is_emoji = true;
    try std.testing.expectEqual(.polychrome, a.textureKind());
}

test {
    _ = platform_impl;
    _ = packing;
    _ = storage;
    _ = images;
    _ = painting;
}
