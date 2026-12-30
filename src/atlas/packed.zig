//! Packed texture storage for the GPUI atlas. Zig rewrite under Apache-2.0
//! of the shared storage policies in crates/gpui_renderer_metal/src/metal_atlas.rs
//! and crates/gpui_renderer_wgpu/src/wgpu_atlas.rs at zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37. This backend stores actual
//! tightly packed CPU pixels. It has no dependency on a graphics API.

const std = @import("std");
const a = @import("../atlas.zig");
const Allocator = std.mem.Allocator;
const Size = a.DeviceSize;
const Kind = a.AtlasTextureKind;
const TextureId = a.AtlasTextureId;
const Tile = a.AtlasTile;
const dims = a.deviceSize;

pub const default_atlas_size = 1024;
pub const dedicated_texture_threshold = 512;
pub const max_packed_tiles_per_texture = 16_384;

pub fn isDedicatedSize(size: Size) bool {
    return size.width.value > dedicated_texture_threshold or size.height.value > dedicated_texture_threshold;
}

/// Generation changes when a sparse slot acquires a new page. Renderer
/// caches indexed by texture ID must compare it before reusing a binding.
pub const TextureInfo = struct {
    id: TextureId,
    generation: u64,
    size: Size,
    dedicated: bool,
    is_image: bool,
    byte_size: usize,
};

const Texture = struct {
    info: TextureInfo,
    rectangles: a.AtlasAllocator,
    pixels: []u8,
    live: usize = 0,

    fn init(allocator: Allocator, kind: Kind, is_image: bool, size: Size, dedicated: bool, generation: u64) !Texture {
        const bytes = try checkedByteCount(kind, size);
        const rectangles = try a.AtlasAllocator.init(allocator, size);
        const pixels = try allocator.alloc(u8, bytes);
        @memset(pixels, 0);
        return .{
            .info = .{ .id = .{ .kind = kind, .index = 0 }, .generation = generation, .size = size, .dedicated = dedicated, .is_image = is_image, .byte_size = bytes },
            .rectangles = rectangles,
            .pixels = pixels,
        };
    }

    fn deinit(self: *Texture, allocator: Allocator) void {
        self.rectangles.deinit();
        allocator.free(self.pixels);
        self.* = undefined;
    }

    fn allocate(self: *Texture, size: Size, last_id: u32) !?Tile {
        if (self.rectangles.count() >= max_packed_tiles_per_texture) return null;
        self.rectangles.last_id = last_id;
        const allocation = try self.rectangles.allocate(size) orelse return null;
        self.live += 1;
        return .{ .texture_id = self.info.id, .tile_id = allocation.id, .bounds = .fromGeometry(allocation.rectangle) };
    }

    /// A scene may request a subrectangle of the original allocation.
    fn allocationFor(self: *const Texture, tile: Tile) ?Tile {
        const rect = self.rectangles.lookup(tile.tile_id) orelse return null;
        const bounds = tile.bounds.toGeometry();
        if (bounds.isEmpty() or bounds.left().value < rect.left().value or
            bounds.top().value < rect.top().value or
            bounds.left().value > rect.right().value - bounds.size.width.value or
            bounds.top().value > rect.bottom().value - bounds.size.height.value) return null;
        var allocation = tile;
        allocation.bounds = .fromGeometry(rect);
        return allocation;
    }

    fn copyRows(self: *const Texture, tile: Tile, buffer: anytype, comptime upload: bool) void {
        const bpp = self.info.id.kind.bytesPerPixel();
        const row_bytes = tile.bounds.size.width.toUsize() * bpp;
        const stride = self.info.size.width.toUsize() * bpp;
        const start = tile.bounds.origin.y.toUsize() * stride + tile.bounds.origin.x.toUsize() * bpp;
        for (0..tile.bounds.size.height.toUsize()) |y| {
            const row = self.pixels[start + y * stride ..][0..row_bytes];
            const packed_row = buffer[y * row_bytes ..][0..row_bytes];
            if (upload) @memcpy(row, packed_row) else @memcpy(packed_row, row);
        }
    }
};

fn checkedByteCount(kind: Kind, size: Size) !usize {
    if (size.width.value <= 0 or size.height.value <= 0) return error.InvalidAtlasSize;
    const row = try std.math.mul(usize, size.width.toUsize(), kind.bytesPerPixel());
    return std.math.mul(usize, row, size.height.toUsize());
}

pub const PackedAtlas = a.AtlasState(PackedAtlasBackend);

/// All mutations run on the renderer thread. Complete or cancel each frame
/// via endFrame on that thread. Old completion tokens after a reset are safe.
pub const PackedAtlasBackend = struct {
    const List = a.AtlasTextureList(Texture);
    const Pending = struct { required_frame: u64, texture_id: TextureId, tile_id: a.TileId };

    allocator: Allocator,
    max_dimension: a.DevicePixels = .init(16384),
    pages: [3]List = @splat(.{}),
    last_id: u32 = 0,
    last_frame: u64 = 0,
    in_flight: std.ArrayList(u64) = .empty,
    pending: std.ArrayList(Pending) = .empty,
    allocated: usize = 0,
    dropped_textures: bool = false,

    pub fn init(allocator: Allocator) PackedAtlasBackend {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *PackedAtlasBackend) void {
        self.reset();
        for (&self.pages) |*list| list.deinit(self.allocator);
        self.in_flight.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        self.* = undefined;
    }

    /// Discard all outstanding work when a device is lost. Never recycle
    /// tile IDs or completion tokens across resets.
    pub fn reset(self: *PackedAtlasBackend) void {
        for (&self.pages) |*list| {
            var iter = list.iterMut();
            while (iter.next()) |page| {
                self.dropped_textures = true;
                page.deinit(self.allocator);
            }
            list.textures.clearRetainingCapacity();
            list.free_list.clearRetainingCapacity();
        }
        self.in_flight.clearRetainingCapacity();
        self.pending.clearRetainingCapacity();
        self.allocated = 0;
    }

    pub fn maxTextureDimension(self: *const PackedAtlasBackend) a.DevicePixels {
        return self.max_dimension;
    }

    pub fn takeDroppedTextures(self: *PackedAtlasBackend) bool {
        const dropped = self.dropped_textures;
        self.dropped_textures = false;
        return dropped;
    }

    fn texture(self: *const PackedAtlasBackend, id: TextureId) ?*Texture {
        return self.pages[@backingInt(id.kind)].get(id.index);
    }

    pub fn textureInfo(self: *const PackedAtlasBackend, id: TextureId) ?TextureInfo {
        const page = self.texture(id) orelse return null;
        return if (page.live == 0) null else page.info;
    }

    pub fn textureBytes(self: *const PackedAtlasBackend, id: TextureId) usize {
        return (self.textureInfo(id) orelse return 0).byte_size;
    }

    /// Use this before replaying a cached sprite. ID-only lookup cannot
    /// distinguish a texture slot that was reused after eviction.
    pub fn resolveTile(self: *const PackedAtlasBackend, tile: Tile) ?TextureInfo {
        return (self.resolveForUpload(tile) orelse return null).page;
    }

    /// A cropped sprite keeps the original tile ID. A GPU cache keyed by
    /// that ID must upload the complete allocation on a miss.
    pub fn resolveForUpload(self: *const PackedAtlasBackend, tile: Tile) ?struct { page: TextureInfo, allocation: Tile } {
        const page = self.texture(tile.texture_id) orelse return null;
        return .{ .page = page.info, .allocation = page.allocationFor(tile) orelse return null };
    }

    pub fn isTileLive(self: *const PackedAtlasBackend, tile: Tile) bool {
        return self.resolveTile(tile) != null;
    }

    /// Copy the requested region out as tightly packed rows. No pointer to
    /// storage escapes across eviction, slot reuse or a device reset.
    pub fn readTile(self: *const PackedAtlasBackend, tile: Tile, destination: []u8) !void {
        const page = self.texture(tile.texture_id) orelse return error.StaleTile;
        _ = page.allocationFor(tile) orelse return error.StaleTile;
        if (destination.len < try checkedByteCount(tile.texture_id.kind, tile.bounds.size.toGeometry())) return error.ShortBuffer;
        page.copyRows(tile, destination, false);
    }

    pub fn insert(self: *PackedAtlasBackend, kind: Kind, is_image: bool, size: Size, bytes: []const u8) !Tile {
        if (size.width.value > self.max_dimension.value or size.height.value > self.max_dimension.value) return error.TextureTooLarge;
        if (bytes.len < try checkedByteCount(kind, size)) return error.ShortBuffer;
        if (self.last_id == std.math.maxInt(u32)) return error.AtlasIdExhausted;
        if (self.in_flight.items.len != 0) try self.pending.ensureTotalCapacity(self.allocator, self.allocated + 1);
        const tile = try self.allocate(kind, is_image, size);
        self.texture(tile.texture_id).?.copyRows(tile, bytes, true);
        self.last_id = tile.tile_id.value;
        self.allocated += 1;
        return tile;
    }

    fn allocate(self: *PackedAtlasBackend, kind: Kind, is_image: bool, size: Size) !Tile {
        const dedicated = isDedicatedSize(size);
        const list = &self.pages[@backingInt(kind)];
        if (!dedicated) {
            var iter = list.iterMut();
            while (iter.nextBack()) |page| {
                if (page.live == 0 or page.info.dedicated or page.info.is_image != is_image) continue;
                if (try page.allocate(size, self.last_id)) |tile| return tile;
            }
        }
        const side = @min(default_atlas_size, self.max_dimension.value);
        const extent = if (dedicated) size else dims(side, side);
        var page = try Texture.init(self.allocator, kind, is_image, extent, dedicated, self.last_id);
        errdefer page.deinit(self.allocator);
        var tile = (try page.allocate(size, self.last_id)) orelse return error.InvalidAtlasSize;
        tile.texture_id.index = try list.insert(self.allocator, page);
        list.get(tile.texture_id.index).?.info.id = tile.texture_id;
        return tile;
    }

    pub fn remove(self: *PackedAtlasBackend, tile: Tile) void {
        const page = self.texture(tile.texture_id) orelse return;
        if (!page.rectangles.retire(tile.tile_id)) return;
        page.live -= 1;
        if (page.live == 0) self.dropped_textures = true;
        if (self.in_flight.getLastOrNull()) |frame| {
            self.pending.appendAssumeCapacity(.{ .required_frame = frame, .texture_id = tile.texture_id, .tile_id = tile.tile_id });
        } else self.reclaim(tile.texture_id, tile.tile_id);
    }

    fn reclaim(self: *PackedAtlasBackend, id: TextureId, tile_id: a.TileId) void {
        const page = self.texture(id) orelse return;
        if (!page.rectangles.deallocate(tile_id)) return;
        self.allocated -= 1;
        if (page.rectangles.count() == 0) {
            var released = self.pages[@backingInt(id.kind)].remove(id.index).?;
            released.deinit(self.allocator);
        }
    }

    pub fn beginFrame(self: *PackedAtlasBackend) !u64 {
        if (self.last_frame == std.math.maxInt(u64)) return error.FrameIdExhausted;
        try self.pending.ensureTotalCapacity(self.allocator, self.allocated);
        try self.in_flight.append(self.allocator, self.last_frame + 1);
        self.last_frame += 1;
        return self.last_frame;
    }

    /// Retire in submission order even if completions arrive out of order.
    pub fn endFrame(self: *PackedAtlasBackend, frame: u64) void {
        const index = std.mem.indexOfScalar(u64, self.in_flight.items, frame) orelse return;
        _ = self.in_flight.orderedRemove(index);
        if (index != 0) return;
        var keep: usize = 0;
        for (self.pending.items) |item| {
            if (self.in_flight.items.len == 0 or item.required_frame < self.in_flight.items[0]) {
                self.reclaim(item.texture_id, item.tile_id);
            } else {
                self.pending.items[keep] = item;
                keep += 1;
            }
        }
        self.pending.shrinkRetainingCapacity(keep);
    }
};

const testing = std.testing;

test "packed pages preserve pixel layout, format and separation of emoji and images" {
    var backend = PackedAtlasBackend.init(testing.allocator);
    defer backend.deinit();
    backend.max_dimension = .init(8);
    for ([_]Kind{ .monochrome, .polychrome, .subpixel }) |kind| {
        const bpp = kind.bytesPerPixel();
        const zeros: [96]u8 = @splat(0);
        const header = try backend.insert(kind, true, dims(8, 3), &zeros);
        const left = try backend.insert(kind, true, dims(2, 2), &zeros);
        var pixels: [24]u8 = undefined;
        for (&pixels, 1..) |*byte, i| byte.* = @intCast(i);
        const tile = try backend.insert(kind, true, dims(3, 2), &pixels);
        try testing.expectEqual(header.texture_id, tile.texture_id);
        try testing.expectEqual(left.texture_id, tile.texture_id);
        try testing.expectEqual(2, tile.bounds.origin.x.value);
        try testing.expectEqual(3, tile.bounds.origin.y.value);
        try testing.expectEqual(64 * bpp, backend.textureBytes(tile.texture_id));
        var out: [24]u8 = @splat(0);
        try backend.readTile(tile, &out);
        try testing.expectEqualSlices(u8, pixels[0 .. 6 * bpp], out[0 .. 6 * bpp]);
        try backend.readTile(left, &out);
        try testing.expectEqualSlices(u8, zeros[0 .. 4 * bpp], out[0 .. 4 * bpp]);
        var crop = tile;
        crop.bounds = .init(.init(.init(3), .init(4)), dims(2, 1));
        try backend.readTile(crop, &out);
        try testing.expectEqualSlices(u8, pixels[4 * bpp .. 6 * bpp], out[0 .. 2 * bpp]);
        crop.bounds.origin.x = .init(std.math.maxInt(i32));
        try testing.expectError(error.StaleTile, backend.readTile(crop, &out));
        try testing.expectError(error.ShortBuffer, backend.readTile(tile, out[0..1]));
    }
    const emoji = try backend.insert(.polychrome, false, dims(1, 1), &.{ 1, 2, 3, 4 });
    try testing.expectEqual(1, emoji.texture_id.index);
    try testing.expect(!backend.resolveTile(emoji).?.is_image);
}

test "invalid uploads do not allocate and oversized tiles have a dedicated exact-size texture" {
    var backend = PackedAtlasBackend.init(testing.allocator);
    defer backend.deinit();
    for ([_]Kind{ .monochrome, .polychrome, .subpixel }) |kind| {
        for ([_]Size{ dims(0, 1), dims(1, 0), dims(std.math.minInt(i32), 1), dims(1, -1) }) |invalid|
            try testing.expectError(error.InvalidAtlasSize, backend.insert(kind, true, invalid, &.{}));
        try testing.expectError(error.ShortBuffer, backend.insert(kind, true, dims(1, 1), &.{}));
        try testing.expectError(error.TextureTooLarge, backend.insert(kind, true, dims(16385, 1), &.{}));
        try testing.expectEqual(0, backend.pages[@backingInt(kind)].textures.items.len);
    }
    const pixels: [1400 * 4]u8 = @splat(0);
    const wide = try backend.insert(.polychrome, true, dims(1400, 1), &pixels);
    const small = try backend.insert(.polychrome, true, dims(32, 1), &pixels);
    try testing.expect(!small.texture_id.eql(wide.texture_id));
    const info = backend.resolveTile(wide).?;
    try testing.expect(info.dedicated);
    try testing.expectEqual(dims(1400, 1), info.size);
    try testing.expectEqual(5600, info.byte_size);
    backend.remove(wide);
    try testing.expect(backend.textureInfo(wide.texture_id) == null and backend.isTileLive(small));
}

test "sharing, last-key eviction, reinsertion, device loss and stale scene replay" {
    var atlas = try PackedAtlas.init(testing.allocator);
    defer atlas.deinit();
    atlas.backend.max_dimension = .init(16);
    const data = a.AtlasData{ .size = dims(1, 1), .bytes = &.{ 1, 2, 3, 4 } };
    const keys = [_]a.AtlasKey{ .{ .image = .{ .image_id = .next() } }, .{ .image = .{ .image_id = .next() } }, .{ .image = .{ .image_id = .next() } } };
    var tiles: [3]Tile = undefined;
    for (keys, &tiles) |key, *tile| {
        tile.* = (try atlas.getOrInsertWith(key, .borrowed(&data))).?;
        try testing.expectEqual(tiles[0].texture_id, tile.texture_id);
    }
    const first = tiles[0];
    const generation = atlas.backend.resolveTile(first).?.generation;
    for (keys, tiles) |key, tile| {
        atlas.remove(key);
        try testing.expect(!atlas.contains(key) and !atlas.backend.isTileLive(tile));
    }
    try testing.expect(atlas.backend.takeDroppedTextures() and !atlas.backend.takeDroppedTextures());
    const second = (try atlas.getOrInsertWith(keys[0], .borrowed(&data))).?;
    try testing.expectEqual(first.texture_id, second.texture_id);
    try testing.expect(generation != atlas.backend.resolveTile(second).?.generation);
    atlas.backend.remove(first);
    try testing.expect(!atlas.backend.isTileLive(first) and atlas.backend.isTileLive(second));
    const token = try atlas.backend.beginFrame();
    atlas.remove(keys[0]);
    try testing.expectEqual(1, atlas.backend.pending.items.len);
    _ = try atlas.getOrInsertWith(keys[1], .borrowed(&data));
    atlas.handleDeviceLost();
    try testing.expect(atlas.takeGlyphsInvalidated());
    try testing.expectEqual(0, atlas.backend.allocated);
    try testing.expect(!atlas.contains(keys[1]));
    const fresh = (try atlas.getOrInsertWith(keys[0], .borrowed(&data))).?;
    const new_token = try atlas.backend.beginFrame();
    atlas.backend.endFrame(token);
    try testing.expectEqual(1, atlas.backend.in_flight.items.len);
    try testing.expect(!atlas.backend.isTileLive(second) and atlas.backend.isTileLive(fresh));
    atlas.backend.endFrame(new_token);
}

test "in-flight packed rectangles wait for older frames after cancellation" {
    var backend = PackedAtlasBackend.init(testing.allocator);
    defer backend.deinit();
    backend.max_dimension = .init(16);
    const bytes: [128]u8 = @splat(1);
    const keeper = try backend.insert(.monochrome, false, dims(8, 16), &bytes);
    const old = try backend.insert(.monochrome, false, dims(8, 16), &bytes);
    const first = try backend.beginFrame();
    backend.remove(old);
    backend.remove(old);
    const second = try backend.beginFrame();
    backend.endFrame(second);
    try testing.expect(!backend.isTileLive(old));
    try testing.expectEqual(1, backend.pending.items.len);
    const other = try backend.insert(.monochrome, false, dims(8, 16), &bytes);
    try testing.expect(!keeper.texture_id.eql(other.texture_id));
    backend.remove(other);
    try testing.expect(backend.textureInfo(other.texture_id) == null);
    backend.endFrame(first);
    const fresh = try backend.insert(.monochrome, false, dims(8, 16), &bytes);
    try testing.expectEqual(keeper.texture_id, fresh.texture_id);
    try testing.expectEqual(old.bounds, fresh.bounds);
    try testing.expect(!backend.isTileLive(old) and backend.isTileLive(fresh));
}

fn exercisePacked(allocator: Allocator) !void {
    var atlas = try PackedAtlas.init(allocator);
    defer atlas.deinit();
    atlas.backend.max_dimension = .init(16);
    const token = try atlas.backend.beginFrame();
    var keys: [20]a.AtlasKey = undefined;
    const data = a.AtlasData{ .size = dims(4, 4), .bytes = &@as([64]u8, @splat(1)) };
    for (&keys) |*key| {
        key.* = .{ .image = .{ .image_id = .next() } };
        _ = try atlas.getOrInsertWith(key.*, .borrowed(&data));
    }
    for (keys) |key| atlas.remove(key);
    atlas.backend.endFrame(token);
    try testing.expectEqual(0, atlas.backend.allocated);
}

test "all allocation failures release packed textures, pending frames and cache keys" {
    try testing.checkAllAllocationFailures(testing.allocator, exercisePacked, .{});
}

test "packed page tile limit applies independently of available area" {
    var backend = PackedAtlasBackend.init(testing.allocator);
    defer backend.deinit();
    backend.max_dimension = .init(256);
    const first = try backend.insert(.monochrome, false, dims(1, 1), &.{0});
    for (1..max_packed_tiles_per_texture) |_| {
        const tile = try backend.insert(.monochrome, false, dims(1, 1), &.{1});
        try testing.expectEqual(first.texture_id, tile.texture_id);
    }
    const spill = try backend.insert(.monochrome, false, dims(1, 1), &.{2});
    try testing.expect(!first.texture_id.eql(spill.texture_id));
    backend.remove(spill);
    backend.remove(first);
    const replacement = try backend.insert(.monochrome, false, dims(1, 1), &.{3});
    try testing.expectEqual(first.texture_id, replacement.texture_id);
    try testing.expect(!backend.isTileLive(first));
}

test "transient dedicated and packed tiles leave one page of small keepers" {
    var backend = PackedAtlasBackend.init(testing.allocator);
    defer backend.deinit();
    const bytes = try testing.allocator.alloc(u8, 1000 * 1000 * 4);
    defer testing.allocator.free(bytes);
    @memset(bytes, 0xaa);
    for ([_]i32{ 1000, 500 }) |side| {
        for (0..17) |_| {
            const transient = try backend.insert(.polychrome, true, dims(side, side), bytes);
            _ = try backend.insert(.polychrome, true, dims(8, 8), bytes);
            backend.remove(transient);
        }
    }
    try testing.expectEqual(1, backend.pages[@backingInt(Kind.polychrome)].count());
    try testing.expectEqual(34, backend.allocated);
}

test "independent renderer eviction invalidates a cached glyph without deleting a reused slot" {
    var state = try PackedAtlas.init(testing.allocator);
    defer state.deinit();
    state.backend.max_dimension = .init(8);
    const glyph = a.AtlasKey{ .glyph = .{ .font_id = .{ .value = 1 }, .glyph_id = .{ .value = 42 }, .font_size = .init(14), .scale_factor = 1 } };
    const raster = a.AtlasData{ .size = dims(1, 1), .bytes = &.{0x80} };
    const old = (try state.getOrInsertWith(glyph, .borrowed(&raster))).?;
    state.backend.remove(old);
    const keeper = try state.backend.insert(.monochrome, false, raster.size, raster.bytes);
    try testing.expectEqual(old.texture_id, keeper.texture_id);
    try testing.expect(!state.contains(glyph));
    const fresh = (try state.getOrInsertWith(glyph, .borrowed(&raster))).?;
    try testing.expect(state.takeGlyphsInvalidated() and state.contains(glyph));
    try testing.expect(!state.backend.isTileLive(old) and state.backend.isTileLive(keeper) and state.backend.isTileLive(fresh));
}
