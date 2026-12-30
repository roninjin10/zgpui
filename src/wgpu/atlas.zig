//! GPU-resident atlas with cancellable tile uploads. The main thread owns
//! packing and mutation. Queue ordering protects tiles reused in later frames.
const std = @import("std");
const a = @import("../atlas.zig");
const Context = @import("context.zig").WgpuContext;
const Texture = @import("resources.zig").Texture;
const c = @import("api.zig").c;
const Allocator = std.mem.Allocator;
const Tile = a.AtlasTile;
const Id = a.AtlasTextureId;
const Size = a.DeviceSize;
const Kind = a.AtlasTextureKind;

pub const WgpuTextureInfo = struct {
    generation: u64,
    view: c.WGPUTextureView,
    texture: c.WGPUTexture,
    size: Size,
};

const Page = struct {
    texture: Texture,
    generation: u64,
    dedicated: bool,
    is_image: bool,
    rectangles: a.AtlasAllocator,
    id: Id,

    fn deinit(self: *Page, ctx: *Context) void {
        self.texture.deinit(ctx);
        self.rectangles.deinit();
        self.* = undefined;
    }
    fn allocate(self: *Page, size: Size, last_id: u32) !?Tile {
        if (self.rectangles.count() >= a.max_packed_tiles_per_texture) return null;
        self.rectangles.last_id = last_id;
        const rect = try self.rectangles.allocate(size) orelse return null;
        return .{ .texture_id = self.id, .tile_id = rect.id, .bounds = .fromGeometry(rect.rectangle) };
    }
};

const Backend = struct {
    const List = a.AtlasTextureList(Page);
    const Upload = struct { tile: Tile, bytes: []u8 };

    allocator: Allocator,
    ctx: *Context,
    pages: [3]List = @splat(.{}),
    pending: std.ArrayList(Upload) = .empty,
    last_id: u32 = 0,
    next_generation: u64 = 1,
    dropped: bool = false,

    pub fn reset(self: *Backend) void {
        for (&self.pages) |*list| {
            var it = list.iterMut();
            while (it.next()) |p| {
                p.deinit(self.ctx);
                self.dropped = true;
            }
            list.textures.clearRetainingCapacity();
            list.free_list.clearRetainingCapacity();
        }
        for (self.pending.items) |item| self.allocator.free(item.bytes);
        self.pending.clearRetainingCapacity();
    }
    pub fn deinit(self: *Backend) void {
        self.reset();
        for (&self.pages) |*list| list.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        self.ctx.release();
        self.* = undefined;
    }
    pub fn maxTextureDimension(self: *const Backend) a.DevicePixels {
        return .init(@intCast(self.ctx.limits.maxTextureDimension2D));
    }
    fn page(self: *const Backend, id: Id) ?*Page {
        return self.pages[@backingInt(id.kind)].get(id.index);
    }
    pub fn textureBytes(self: *const Backend, id: Id) usize {
        const p = self.page(id) orelse return 0;
        return @as(usize, p.texture.width) *| p.texture.height *| id.kind.bytesPerPixel();
    }
    pub fn isTileLive(self: *const Backend, tile: Tile) bool {
        const p = self.page(tile.texture_id) orelse return false;
        const actual = p.rectangles.lookup(tile.tile_id) orelse return false;
        const r = tile.bounds.toGeometry();
        return !r.isEmpty() and r.left().value >= actual.left().value and r.top().value >= actual.top().value and r.left().value <= actual.right().value - r.size.width.value and r.top().value <= actual.bottom().value - r.size.height.value;
    }

    fn allocate(self: *Backend, kind: Kind, is_image: bool, size: Size) !Tile {
        const dedicated = a.isDedicatedSize(size);
        const list = &self.pages[@backingInt(kind)];
        if (!dedicated) {
            var it = list.iterMut();
            while (it.nextBack()) |p| {
                if (p.dedicated or p.is_image != is_image) continue;
                if (try p.allocate(size, self.last_id)) |tile| return tile;
            }
        }
        const side = @min(a.default_atlas_size, self.maxTextureDimension().value);
        const extent = if (dedicated) size else a.deviceSize(side, side);
        const format = if (kind == .monochrome) @as(u32, c.WGPUTextureFormat_R8Unorm) else self.ctx.color_texture_format;
        var texture = try Texture.init(self.ctx, "gpui atlas", @intCast(extent.width.value), @intCast(extent.height.value), format, c.WGPUTextureUsage_TextureBinding | c.WGPUTextureUsage_CopyDst);
        errdefer texture.deinit(self.ctx);
        var p = Page{ .id = .{ .kind = kind, .index = 0 }, .generation = self.next_generation, .texture = texture, .dedicated = dedicated, .is_image = is_image, .rectangles = try .initGpu(self.allocator, extent) };
        errdefer p.rectangles.deinit();
        var result = (try p.allocate(size, self.last_id)) orelse return error.InvalidAtlasSize;
        result.texture_id.index = try list.insert(self.allocator, p);
        list.get(result.texture_id.index).?.id = result.texture_id;
        self.next_generation +%= 1;
        return result;
    }

    pub fn insert(self: *Backend, kind: Kind, is_image: bool, size: Size, bytes: []const u8) !Tile {
        if (size.width.value <= 0 or size.height.value <= 0) return error.InvalidAtlasSize;
        if (@max(size.width.value, size.height.value) > self.maxTextureDimension().value) return error.TextureTooLarge;
        if (self.last_id == std.math.maxInt(u32)) return error.AtlasIdExhausted;
        const count = kind.byteCount(size);
        if (count > bytes.len) return error.ShortBuffer;
        try self.pending.ensureUnusedCapacity(self.allocator, 1);
        const pixels = try self.allocator.dupe(u8, bytes[0..count]);
        errdefer self.allocator.free(pixels);
        if (kind != .monochrome and self.ctx.color_texture_format == c.WGPUTextureFormat_RGBA8Unorm) {
            for (std.mem.bytesAsSlice([4]u8, pixels)) |*pixel| std.mem.swap(u8, &pixel[0], &pixel[2]);
        }
        const tile = try self.allocate(kind, is_image, size);
        self.last_id = tile.tile_id.value;
        self.pending.appendAssumeCapacity(.{ .tile = tile, .bytes = pixels });
        return tile;
    }

    pub fn remove(self: *Backend, tile: Tile) void {
        const p = self.page(tile.texture_id) orelse return;
        if (!p.rectangles.deallocate(tile.tile_id)) return;
        for (self.pending.items, 0..) |item, i| {
            if (item.tile.tile_id.value == tile.tile_id.value) {
                self.allocator.free(self.pending.swapRemove(i).bytes);
                break;
            }
        }
        if (p.rectangles.count() == 0) {
            var removed = self.pages[@backingInt(tile.texture_id.kind)].remove(tile.texture_id.index).?;
            removed.deinit(self.ctx);
            self.ctx.scheduleReclaim();
            self.dropped = true;
        }
    }

    fn flush(self: *Backend) void {
        for (self.pending.items) |item| {
            defer self.allocator.free(item.bytes);
            const tile = item.tile;
            if (!self.isTileLive(tile)) continue;
            const p = self.page(tile.texture_id).?;
            const b = tile.bounds;
            const pitch = b.size.width.toUsize() * tile.texture_id.kind.bytesPerPixel();
            p.texture.write(self.ctx, @intCast(b.origin.x.value), @intCast(b.origin.y.value), @intCast(b.size.width.value), @intCast(b.size.height.value), @intCast(pitch), item.bytes);
        }
        self.pending.clearRetainingCapacity();
    }
};

pub const WgpuAtlas = struct {
    state: a.AtlasState(Backend),

    pub fn init(allocator: Allocator, ctx: *Context) !WgpuAtlas {
        const owned = ctx.retain();
        errdefer owned.release();
        return .{ .state = try .initWithBackend(allocator, .{ .allocator = allocator, .ctx = owned }) };
    }
    pub fn platform(self: *WgpuAtlas) a.PlatformAtlas {
        return self.state.platform();
    }
    pub fn deinit(self: *WgpuAtlas) void {
        self.state.deinit();
        self.* = undefined;
    }
    pub fn clear(self: *WgpuAtlas) void {
        self.state.clear(Backend.reset);
    }
    pub fn handleDeviceLost(self: *WgpuAtlas, ctx: *Context) void {
        const old = self.state.backend.ctx;
        self.clear();
        self.state.backend.ctx = ctx.retain();
        old.release();
    }
    pub fn beforeFrame(self: *WgpuAtlas) void {
        self.state.backend.flush();
    }
    pub fn takeDroppedTextures(self: *WgpuAtlas) bool {
        const dropped = self.state.backend.dropped;
        self.state.backend.dropped = false;
        return dropped;
    }
    /// wgpu-native progresses deferred releases when polled. A nonblocking
    /// poll here also covers atlas eviction while no frames are submitted.
    pub fn scheduleReclaimPoll(self: *WgpuAtlas) void {
        self.state.backend.ctx.scheduleReclaim();
    }
    pub fn getTextureInfo(self: *const WgpuAtlas, id: Id) ?WgpuTextureInfo {
        const p = self.state.backend.page(id) orelse return null;
        return .{ .texture = p.texture.texture, .view = p.texture.view, .size = a.deviceSize(@intCast(p.texture.width), @intCast(p.texture.height)), .generation = p.generation };
    }
    pub fn isTileLive(self: *const WgpuAtlas, tile: Tile) bool {
        return self.state.backend.isTileLive(tile);
    }
    pub fn pendingUploads(self: *const WgpuAtlas) usize {
        return self.state.backend.pending.items.len;
    }
};
