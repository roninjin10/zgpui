//! GPU atlas. Zig rewrite under Apache-2.0 of crates/gpui_renderer_d3d11/
//! src/directx_atlas.rs, zed-industries/gpui 8033604e. The immediate context
//! orders texture updates after earlier draws, so removal needs no fence.
const std = @import("std");
const a = @import("../atlas.zig");
const n = @import("native.zig");
const devices = @import("devices.zig");
const Allocator = std.mem.Allocator;
const Kind = a.AtlasTextureKind;
const Id = a.AtlasTextureId;
const Tile = a.AtlasTile;
const Size = a.DeviceSize;
const dims = a.deviceSize;
pub const max_dimension = devices.textureLimit(@backingInt(devices.FeatureLevel.d3d11_1));

fn format(kind: Kind) n.Format {
    return switch (kind) {
        .monochrome => .r8,
        .subpixel => .rgba8,
        .polychrome => .bgra8,
    };
}

const Gpu = struct {
    device: *n.Device,
    context: *n.Context,
    limit: i32,

    const Texture = struct {
        resource: *n.Object,
        view: *n.Object,
    };

    fn init(device: *n.Device, context: *n.Context) Gpu {
        return .{ .device = device.retain(), .context = context.retain(), .limit = devices.textureLimit(device.v.get_feature_level(device)) };
    }

    fn deinit(self: Gpu) void {
        self.context.release();
        self.device.release();
    }

    fn create(self: Gpu, kind: Kind, size: Size) !Texture {
        const texture = try n.texture(self.device, .{
            .width = @intCast(size.width.value),
            .height = @intCast(size.height.value),
            .format = format(kind),
            .bind = .shader_resource,
        });
        errdefer texture.release();
        return .{ .resource = texture, .view = try n.view(self.device, texture, .shader_resource) };
    }

    fn destroy(_: Gpu, texture: Texture) void {
        texture.view.release();
        texture.resource.release();
    }

    fn upload(self: Gpu, texture: Texture, box: n.Box, bytes: []const u8, pitch: u32) void {
        self.context.v.update_subresource(self.context, texture.resource, 0, &box, bytes.ptr, pitch, 0);
    }
};

/// One sparse texture list per pixel format. A recycled slot gets fresh
/// tile IDs, including after a device reset. Images never share glyph pages.
fn Backend(comptime Store: type) type {
    return struct {
        const Self = @This();
        const List = a.AtlasTextureList(Page);
        const Page = struct {
            id: Id,
            is_image: bool,
            dedicated: bool,
            rectangles: a.AtlasAllocator,
            texture: Store.Texture,

            fn allocate(page: *Page, size: Size, last_id: u32) !?Tile {
                if (page.rectangles.count() >= a.max_packed_tiles_per_texture) return null;
                page.rectangles.last_id = last_id;
                const region = try page.rectangles.allocate(size) orelse return null;
                return .{ .texture_id = page.id, .tile_id = region.id, .bounds = .fromGeometry(region.rectangle) };
            }

            fn deinit(page: *Page, store: Store) void {
                page.rectangles.deinit();
                store.destroy(page.texture);
            }
        };
        allocator: Allocator,
        store: Store,
        pages: [3]List = @splat(.{}),
        last_id: u32 = 0,

        pub fn deinit(self: *Self) void {
            self.reset();
            self.store.deinit();
            self.* = undefined;
        }

        pub fn reset(self: *Self) void {
            for (&self.pages) |*list| {
                var iter = list.iterMut();
                while (iter.next()) |page| page.deinit(self.store);
                list.deinit(self.allocator);
                list.* = .{};
            }
        }

        pub fn maxTextureDimension(self: *const Self) a.DevicePixels {
            return .init(self.store.limit);
        }

        fn get(self: *const Self, id: Id) ?*Page {
            return self.pages[@backingInt(id.kind)].get(id.index);
        }

        pub fn textureBytes(self: *const Self, id: Id) usize {
            const page = self.get(id) orelse return 0;
            return id.kind.byteCount(page.rectangles.size);
        }

        pub fn isTileLive(self: *const Self, tile: Tile) bool {
            const page = self.get(tile.texture_id) orelse return false;
            const original = page.rectangles.lookup(tile.tile_id) orelse return false;
            const r = tile.bounds.toGeometry();
            // A clipped SVG/image may refer to a subrectangle of a live tile.
            return !r.isEmpty() and r.left().value >= original.left().value and r.top().value >= original.top().value and
                r.left().value <= original.right().value - r.size.width.value and
                r.top().value <= original.bottom().value - r.size.height.value;
        }

        pub fn insert(self: *Self, kind: Kind, is_image: bool, size: Size, bytes: []const u8) !Tile {
            if (size.width.value <= 0 or size.height.value <= 0) return error.InvalidAtlasSize;
            if (size.width.value > self.store.limit or size.height.value > self.store.limit) return error.TextureTooLarge;
            // Never give UpdateSubresource an undersized source or cache a
            // tile with uninitialized pixels. No fallible steps after packing.
            if (bytes.len < kind.byteCount(size)) return error.ShortBuffer;
            if (self.last_id == std.math.maxInt(u32)) return error.AtlasIdExhausted;
            const tile = try self.allocate(kind, is_image, size);
            self.last_id = tile.tile_id.value;
            const r = tile.bounds.toGeometry();
            self.store.upload(self.get(tile.texture_id).?.texture, .{
                .left = @intCast(r.left().value),
                .top = @intCast(r.top().value),
                .right = @intCast(r.right().value),
                .bottom = @intCast(r.bottom().value),
            }, bytes, @intCast(size.width.toUsize() * kind.bytesPerPixel()));
            return tile;
        }

        fn allocate(self: *Self, kind: Kind, is_image: bool, size: Size) !Tile {
            const list = &self.pages[@backingInt(kind)];
            const dedicated = a.isDedicatedSize(size);
            if (!dedicated) {
                var iter = list.iterMut();
                while (iter.nextBack()) |page| {
                    if (page.dedicated or page.is_image != is_image) continue;
                    if (try page.allocate(size, self.last_id)) |tile| return tile;
                }
            }
            const extent = if (dedicated) size else dims(a.default_atlas_size, a.default_atlas_size);
            var rectangles = try a.AtlasAllocator.initGpu(self.allocator, extent);
            errdefer rectangles.deinit();
            rectangles.last_id = self.last_id;
            const region = try rectangles.allocate(size) orelse return error.InvalidAtlasSize;
            const texture = try self.store.create(kind, extent);
            errdefer self.store.destroy(texture);
            const index = try list.insert(self.allocator, .{
                .id = undefined,
                .rectangles = rectangles,
                .texture = texture,
                .dedicated = dedicated,
                .is_image = is_image,
            });
            const id = Id{ .kind = kind, .index = index };
            list.get(index).?.id = id;
            return .{ .texture_id = id, .tile_id = region.id, .bounds = .fromGeometry(region.rectangle) };
        }

        pub fn remove(self: *Self, tile: Tile) void {
            const id = tile.texture_id;
            const page = self.get(id) orelse return;
            if (!page.rectangles.deallocate(tile.tile_id)) return;
            if (page.rectangles.count() == 0) {
                var released = self.pages[@backingInt(id.kind)].remove(id.index).?;
                released.deinit(self.store);
            }
        }
    };
}

pub const DirectXAtlasTextures = Backend(Gpu);

/// Stable, renderer-thread reference. platform() and getTextureView() borrow
/// this allocation. Call retain to outlive a renderer, deinit once per owner.
pub const DirectXAtlas = struct {
    state: a.AtlasState(DirectXAtlasTextures),
    refs: usize = 1,

    pub fn init(allocator: Allocator, device: *n.Device, context: *n.Context) !*DirectXAtlas {
        const self = try allocator.create(DirectXAtlas);
        errdefer allocator.destroy(self);
        const store = Gpu.init(device, context);
        errdefer store.deinit();
        self.* = .{ .state = try .initWithBackend(allocator, .{ .allocator = allocator, .store = store }) };
        return self;
    }

    pub fn retain(self: *DirectXAtlas) *DirectXAtlas {
        self.refs += 1;
        return self;
    }

    pub fn deinit(self: *DirectXAtlas) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        const allocator = self.state.allocator;
        self.state.deinit();
        allocator.destroy(self);
    }

    pub fn platform(self: *DirectXAtlas) a.PlatformAtlas {
        return self.state.platform();
    }

    pub fn isTileLive(self: *const DirectXAtlas, tile: Tile) bool {
        return self.state.backend.isTileLive(tile);
    }

    pub fn getTextureView(self: *const DirectXAtlas, id: Id) ?*n.Object {
        const page = self.state.backend.get(id) orelse return null;
        return page.texture.view;
    }

    pub fn handleDeviceLost(self: *DirectXAtlas, device: *n.Device, context: *n.Context) void {
        const replacement = Gpu.init(device, context);
        self.state.handleDeviceLost();
        self.state.backend.store.deinit();
        self.state.backend.store = replacement;
    }
};

// Exercise real page allocation and cache invalidation without a GPU. Record
// the UpdateSubresource footprint and every live texture independently.
const Recorder = struct {
    const Texture = struct { kind: Kind, size: Size };
    live: *usize,
    limit: i32 = max_dimension,

    fn create(self: Recorder, kind: Kind, size: Size) !Texture {
        self.live.* += 1;
        return .{ .kind = kind, .size = size };
    }
    fn destroy(self: Recorder, _: Texture) void {
        self.live.* -= 1;
    }
    fn deinit(self: Recorder) void {
        std.debug.assert(self.live.* == 0);
    }
    fn upload(_: Recorder, texture: Texture, box: n.Box, bytes: []const u8, pitch: u32) void {
        std.debug.assert(box.right <= texture.size.width.toUsize() and box.bottom <= texture.size.height.toUsize());
        std.debug.assert(pitch == (box.right - box.left) * texture.kind.bytesPerPixel());
        std.debug.assert(bytes.len >= pitch * (box.bottom - box.top));
    }
};
const Recorded = Backend(Recorder);
const testing = std.testing;
fn checkInsert(allocator: Allocator) !void {
    var live: usize = 0;
    var data = Recorded{ .allocator = allocator, .store = .{ .live = &live } };
    defer data.deinit();
    const pixels: [4096]u8 = @splat(0);
    const small = try data.insert(.polychrome, true, dims(16, 16), &pixels);
    const sharing = try data.insert(.polychrome, true, dims(32, 32), &pixels);
    const emoji = try data.insert(.polychrome, false, dims(1, 1), &pixels);
    const dedicated = try data.insert(.polychrome, true, dims(513, 1), &pixels);
    try testing.expectEqual(small.texture_id, sharing.texture_id);
    try testing.expect(!small.texture_id.eql(emoji.texture_id));
    try testing.expectEqual(3, live);
    try testing.expectEqual(513 * 4, data.textureBytes(dedicated.texture_id));
    data.remove(dedicated);
    data.remove(small);
    try testing.expect(!data.isTileLive(small) and data.isTileLive(sharing));
    data.remove(sharing);
    const reused = try data.insert(.polychrome, true, dims(16, 16), &pixels);
    try testing.expectEqual(small.texture_id, reused.texture_id);
    data.remove(small);
    try testing.expect(data.isTileLive(reused) and !data.isTileLive(small));
    var clip = reused;
    clip.bounds.size.width = .init(5);
    try testing.expect(data.isTileLive(clip));
    clip.bounds.origin.x = .init(std.math.maxInt(i32));
    try testing.expect(!data.isTileLive(clip));
}

test "d3d11 atlas page isolation, eviction, recycling and failure rollback" {
    try testing.checkAllAllocationFailures(testing.allocator, checkInsert, .{});
}

test "d3d11 atlas follows the device texture limit across recovery" {
    var live: usize = 0;
    var data = Recorded{ .allocator = testing.allocator, .store = .{ .live = &live, .limit = devices.textureLimit(@backingInt(devices.FeatureLevel.d3d10_1)) } };
    defer data.deinit();
    try testing.expectEqual(8192, data.maxTextureDimension().value);
    try testing.expectError(error.TextureTooLarge, data.insert(.monochrome, false, dims(8193, 1), &.{}));
    try testing.expectError(error.TextureTooLarge, data.insert(.monochrome, false, dims(1, 8193), &.{}));
    try testing.expectEqual(0, live);
    const bytes: [8193]u8 = @splat(0);
    const old = try data.insert(.monochrome, false, dims(8192, 1), &bytes);
    data.reset();
    data.store.limit = devices.textureLimit(@backingInt(devices.FeatureLevel.d3d11_0));
    try testing.expectEqual(16384, data.maxTextureDimension().value);
    const new = try data.insert(.monochrome, false, dims(8193, 1), &bytes);
    try testing.expect(!data.isTileLive(old) and data.isTileLive(new));
}

test "d3d11 atlas format, dimension and upload guards" {
    var live: usize = 0;
    var data = Recorded{ .allocator = testing.allocator, .store = .{ .live = &live } };
    defer data.deinit();
    try testing.expectEqual(n.Format.bgra8, format(.polychrome));
    try testing.expectEqual(n.Format.rgba8, format(.subpixel));
    try testing.expectEqual(n.Format.r8, format(.monochrome));
    try testing.expectError(error.InvalidAtlasSize, data.insert(.monochrome, false, dims(-1, 4), &.{}));
    try testing.expectError(error.TextureTooLarge, data.insert(.subpixel, false, dims(1, 16385), &.{}));
    try testing.expectError(error.ShortBuffer, data.insert(.polychrome, true, dims(1, 2), &.{ 1, 2, 3, 4, 5, 6, 7 }));
    try testing.expectEqual(0, live);
    const bytes: [16384]u8 = @splat(0);
    const last = try data.insert(.monochrome, false, dims(16384, 1), &bytes);
    try testing.expectEqual(16384, data.textureBytes(last.texture_id));
    data.last_id = std.math.maxInt(u32);
    try testing.expectError(error.AtlasIdExhausted, data.insert(.monochrome, false, dims(1, 1), &bytes));
}

test "d3d11 randomized atlas churn across formats, resets and stale references" {
    var live: usize = 0;
    var data = Recorded{ .allocator = testing.allocator, .store = .{ .live = &live } };
    defer data.deinit();
    var prng = std.Random.DefaultPrng.init(0x3557da11);
    const random = prng.random();
    const bytes: [(4 * 680 * 4)]u8 = @splat(0);
    var tiles: [96]?Tile = @splat(null);
    for (0..2048) |i| {
        if (i % 509 == 0) {
            data.reset();
            for (tiles) |entry| if (entry) |tile| try testing.expect(!data.isTileLive(tile));
            tiles = @splat(null);
        }
        const entry = &tiles[random.uintLessThan(usize, tiles.len)];
        const old = entry.*;
        if (old) |tile| data.remove(tile);
        const kind = random.enumValue(Kind);
        const size = dims(random.intRangeAtMost(i32, 1, 680), random.intRangeAtMost(i32, 1, 4));
        entry.* = try data.insert(kind, random.boolean(), size, &bytes);
        if (old) |tile| try testing.expect(!data.isTileLive(tile));
        try testing.expect(data.isTileLive(entry.*.?));
        if (a.isDedicatedSize(size)) try testing.expectEqual(kind.byteCount(size), data.textureBytes(entry.*.?.texture_id));
    }
}

test "d3d11 packed page limit, newest-first reuse and reset invalidate all handles" {
    var live: usize = 0;
    var data = Recorded{ .allocator = testing.allocator, .store = .{ .live = &live } };
    defer data.deinit();
    const size = dims(1, 1);
    const first = try data.insert(.monochrome, false, size, &.{1});
    for (1..a.max_packed_tiles_per_texture) |_| {
        const tile = try data.insert(.monochrome, false, size, &.{1});
        try testing.expectEqual(first.texture_id, tile.texture_id);
    }
    const next = try data.insert(.monochrome, false, size, &.{1});
    try testing.expect(!first.texture_id.eql(next.texture_id));
    data.remove(first);
    const recent = try data.insert(.monochrome, false, size, &.{1});
    try testing.expectEqual(next.texture_id, recent.texture_id);
    data.reset();
    try testing.expectEqual(0, live);
    const fresh = try data.insert(.monochrome, false, size, &.{1});
    try testing.expectEqual(first.texture_id, fresh.texture_id);
    try testing.expect(data.isTileLive(fresh) and !data.isTileLive(first) and !data.isTileLive(next));
}
