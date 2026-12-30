//! Metal sprite storage. Zig rewrite under Apache-2.0 of
//! crates/gpui_renderer_metal/src/metal_atlas.rs, zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37. Atlas mutations are confined
//! to the renderer thread. A guard may finish on a Metal completion thread.
const std = @import("std");
const a = @import("../atlas.zig");
const m = @import("native.zig");
const Allocator = std.mem.Allocator;
const Size = a.DeviceSize;
const Tile = a.AtlasTile;
const TextureId = a.AtlasTextureId;
const Kind = a.AtlasTextureKind;
const Id = m.Id;
const dims = a.deviceSize;

const Frontier = struct { oldest: ?u64 = null, newest: ?u64 = null };

/// Only this small list is shared with completion handlers. A guard keeps
/// the tracker alive even after renderer, scene and atlas have been dropped.
const Frames = struct {
    allocator: Allocator,
    lock: m.Lock = .{},
    refs: usize = 1,
    last: u64 = 0,
    device_lost: std.atomic.Value(bool) = .init(false),
    active: std.ArrayList(u64) = .empty,

    fn init(allocator: Allocator) !*Frames {
        const frames = try allocator.create(Frames);
        frames.* = .{ .allocator = allocator };
        return frames;
    }

    fn begin(self: *Frames) !FrameGuard {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.last == std.math.maxInt(u64)) return error.FrameIdExhausted;
        try self.active.append(self.allocator, self.last + 1);
        self.last += 1;
        self.refs += 1;
        return .{ .frames = self, .id = self.last };
    }

    fn frontier(self: *Frames) Frontier {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.active.items.len == 0) return .{};
        return .{ .oldest = self.active.items[0], .newest = self.active.getLast() };
    }

    fn reset(self: *Frames) void {
        self.lock.lock();
        defer self.lock.unlock();
        self.active.clearRetainingCapacity();
    }

    fn release(self: *Frames, id: ?u64) void {
        self.lock.lock();
        if (id) |number| {
            if (std.mem.indexOfScalar(u64, self.active.items, number)) |index| _ = self.active.orderedRemove(index);
        }
        self.refs -= 1;
        const done = self.refs == 0;
        self.lock.unlock();
        if (done) {
            self.active.deinit(self.allocator);
            self.allocator.destroy(self);
        }
    }
};

/// Move-only. Drop once on completion or cancellation, in any order.
pub const FrameGuard = struct {
    frames: *Frames,
    id: u64,

    pub fn markDeviceLost(self: FrameGuard) void {
        self.frames.device_lost.store(true, .release);
    }

    pub fn deinit(self: *FrameGuard) void {
        self.frames.release(self.id);
        self.* = undefined;
    }
};

const Upload = struct {
    kind: Kind,
    size: Size,
    bytes: []const u8,
    stride: usize,

    fn init(kind: Kind, size: Size, bytes: []const u8) !Upload {
        if (kind == .subpixel) return error.UnsupportedSubpixelRendering;
        if (size.width.value <= 0 or size.height.value <= 0) return error.InvalidAtlasSize;
        if (size.width.value > m.max_dimension or size.height.value > m.max_dimension) return error.TextureTooLarge;
        const stride = try std.math.mul(usize, size.width.toUsize(), kind.bytesPerPixel());
        const len = try std.math.mul(usize, size.height.toUsize(), stride);
        if (bytes.len < len) return error.ShortBuffer;
        return .{ .kind = kind, .size = size, .bytes = bytes[0..len], .stride = stride };
    }

    fn region(self: Upload, kind: Kind, extent: Size, origin: a.DevicePoint) !m.Region {
        if (kind != self.kind) return error.TextureKindMismatch;
        if (origin.x.value < 0 or origin.y.value < 0 or
            origin.x.value > extent.width.value - self.size.width.value or
            origin.y.value > extent.height.value - self.size.height.value) return error.UploadOutOfBounds;
        return .init(origin, self.size);
    }
};

/// Pending frees belong to a single physical texture. Dropping that page
/// drops its entire queue, so recycled slots cannot inherit old frees.
pub const Layout = struct {
    const Pending = struct { frame: u64, tile: a.TileId };
    rectangles: a.AtlasAllocator,
    pending: std.ArrayList(Pending) = .empty,
    live: usize = 0,

    fn init(allocator: Allocator, size: Size) !Layout {
        return .{ .rectangles = try .initGpu(allocator, size) };
    }

    fn deinit(self: *Layout) void {
        self.pending.deinit(self.rectangles.allocator);
        self.rectangles.deinit();
    }

    fn prepareForReuse(self: *Layout) bool {
        std.debug.assert(self.live == 0);
        const budget = 64 * 1024;
        const reserved = self.pending.capacity *| @sizeOf(Pending);
        if (reserved > budget or !self.rectangles.clearWithinBudget(budget - reserved)) return false;
        self.pending.clearRetainingCapacity();
        return true;
    }

    fn allocate(self: *Layout, size: Size, last: u32) !?a.Allocation {
        const reserved = self.live + self.pending.items.len;
        if (reserved >= a.max_packed_tiles_per_texture) return null;
        // Reserve before mutating the allocator so remove never needs to allocate.
        try self.pending.ensureTotalCapacity(self.rectangles.allocator, reserved + 1);
        self.rectangles.last_id = last;
        const allocation = try self.rectangles.allocate(size) orelse return null;
        self.live += 1;
        return allocation;
    }

    fn remove(self: *Layout, tile: a.TileId, newest: ?u64) void {
        if (!self.rectangles.retire(tile)) return;
        self.live -= 1;
        if (newest) |frame| {
            self.pending.appendAssumeCapacity(.{ .frame = frame, .tile = tile });
        } else {
            _ = self.rectangles.deallocate(tile);
        }
    }

    fn reclaim(self: *Layout, oldest: ?u64) void {
        var count: usize = 0;
        for (self.pending.items) |p| {
            if (oldest == null or p.frame < oldest.?) {
                _ = self.rectangles.deallocate(p.tile);
            } else {
                self.pending.items[count] = p;
                count += 1;
            }
        }
        self.pending.shrinkRetainingCapacity(count);
    }

    inline fn lookup(self: *const Layout, id: a.TileId) ?a.DeviceBounds {
        return self.rectangles.lookup(id);
    }

    // The pass has already selected one page for this batch. Check four
    // exact rectangles together. A gap, crop or retirement sends the
    // group back to accepts, including all the preceding valid lanes.
    pub inline fn acceptsFour(self: *const Layout, sprites: anytype) bool {
        const Lanes = @Vector(4, u32);
        const records = self.rectangles.dense.items;
        var different: Lanes = @splat(0);
        inline for (0..4) |i| {
            const tile = &sprites[i].tile;
            const offset = tile.tile_id.value -% self.rectangles.dense_first;
            if (offset >= records.len) return false;
            const record = &records[offset];
            if (record.state != .live) return false;
            const rect = record.bounds;
            const expected: @Vector(4, i32) = .{ rect.origin.x.value, rect.origin.y.value, rect.size.width.value, rect.size.height.value };
            const bounds = tile.bounds;
            const actual: @Vector(4, i32) = .{ bounds.origin.x.value, bounds.origin.y.value, bounds.size.width.value, bounds.size.height.value };
            different |= @bitCast(expected ^ actual);
        }
        return @reduce(.Or, different) == 0;
    }

    pub const isTileLive = accepts;

    pub inline fn accepts(self: *const Layout, tile: Tile) bool {
        const rect = self.lookup(tile.tile_id) orelse return false;
        const b = tile.bounds;
        if (b.origin.x.value == rect.origin.x.value and
            b.origin.y.value == rect.origin.y.value and
            b.size.width.value == rect.size.width.value and
            b.size.height.value == rect.size.height.value)
        {
            return true;
        }
        const bounds = b.toGeometry();
        return !bounds.isEmpty() and bounds.left().value >= rect.left().value and bounds.top().value >= rect.top().value and
            bounds.left().value <= rect.right().value - bounds.size.width.value and
            bounds.top().value <= rect.bottom().value - bounds.size.height.value;
    }
};

/// One automatic shared heap per packed format, sized for a single page.
/// Reusing the backing allocation avoids faulting in fresh VM pages on each
/// refill. Metal creates a new, non-aliasable buffer and texture every time.
/// Dedicated and overflow pages continue to allocate directly on the device.
const PackedHeap = struct {
    const SizeAndAlign = extern struct { size: usize, alignment: usize };
    // MTLResourceStorageModeShared | MTLResourceCPUCacheModeDefaultCache |
    // MTLResourceHazardTrackingModeTracked. Heaps default to untracked.
    const options: usize = 2 << 8;
    const non_volatile: usize = 2;
    const purgeable: usize = 3;
    handle: ?Id = null,

    fn clear(self: *PackedHeap) void {
        if (self.handle) |heap| m.release(heap);
        self.handle = null;
    }

    fn newBuffer(self: *PackedHeap, device: Id, length: usize) ?Id {
        if (self.handle) |heap| {
            if (m.send(usize, heap, "usedSize", .{}) != 0) return null;
            // Contents may have been discarded. Each tile is fully written
            // before publication and sampling clamps to its texel centers.
            _ = m.send(usize, heap, "setPurgeableState:", .{non_volatile});
        } else {
            const spec = m.send(SizeAndAlign, device, "heapBufferSizeAndAlignWithLength:options:", .{ length, options });
            if (spec.size < length) return null;
            const desc = m.new("MTLHeapDescriptor") catch return null;
            defer m.release(desc);
            m.send(void, desc, "setSize:", .{spec.size});
            m.send(void, desc, "setResourceOptions:", .{options});
            self.handle = m.send(?Id, device, "newHeapWithDescriptor:", .{desc}) orelse return null;
        }
        return m.send(?Id, self.handle.?, "newBufferWithLength:options:", .{ length, options }) orelse {
            self.clear();
            return null;
        };
    }

    /// Called only after releasing both of our native references. A command
    /// or caller can still retain the texture or its buffer beyond retirement.
    /// In that case leave its memory nonvolatile and relinquish the heap.
    fn retire(self: *PackedHeap) void {
        const heap = self.handle.?;
        if (m.send(usize, heap, "usedSize", .{}) != 0) return self.clear();
        _ = m.send(usize, heap, "setPurgeableState:", .{purgeable});
    }
};

/// A packed page exposes one linear CPU mapping on supported devices.
/// Dedicated images keep Metal's native texture layout for repeated reads.
const Mapping = struct {
    buffer: Id,
    contents: []u8,
    stride: usize,
    from_heap: bool = false,

    fn rowStride(width: usize, pixel_bytes: usize, alignment: usize) ?usize {
        if (alignment == 0 or alignment & (alignment - 1) != 0) return null;
        const row = std.math.mul(usize, width, pixel_bytes) catch return null;
        if (row == 0 or row > std.math.maxInt(usize) - (alignment - 1)) return null;
        return std.mem.alignForward(usize, row, alignment);
    }

    const Page = struct { texture: Id, mapping: Mapping };

    fn create(device: Id, size: Size, kind: Kind, format: m.Format, heap: *PackedHeap) ?Page {
        const alignment = m.send(usize, device, "minimumLinearTextureAlignmentForPixelFormat:", .{@backingInt(format)});
        const stride = rowStride(size.width.toUsize(), kind.bytesPerPixel(), alignment) orelse return null;
        const length = std.math.mul(usize, stride, size.height.toUsize()) catch return null;
        if (length > m.send(usize, device, "maxBufferLength", .{})) return null;
        const pooled = heap.newBuffer(device, length);
        const buffer = pooled orelse m.send(?Id, device, "newBufferWithLength:options:", .{ length, 0 }) orelse return null;
        const ptr = m.send(?[*]u8, buffer, "contents", .{}) orelse {
            m.release(buffer);
            if (pooled != null) heap.clear();
            return null;
        };
        const texture = m.newLinearTexture(buffer, size, format, stride) catch {
            m.release(buffer);
            if (pooled != null) heap.clear();
            return null;
        };
        return .{ .texture = texture, .mapping = .{
            .buffer = buffer,
            .contents = ptr[0..length],
            .stride = stride,
            .from_heap = pooled != null,
        } };
    }

    /// The allocator only hands out disjoint regions. Removed tiles remain
    /// reserved until every earlier command completes. Each write finishes
    /// on the renderer thread before encoding a command that uses its tile.
    inline fn write(self: *const Mapping, region: m.Region, data: Upload) void {
        var offset = region.y * self.stride + region.x * data.kind.bytesPerPixel();
        var src = data.bytes;
        // Font and icon rows are often narrower than a cache line. Select
        // the copy width once per upload, avoiding an out-of-line memcpy on
        // every short row. No load or store crosses the rectangle's edges.
        if (data.stride == self.stride) {
            @memcpy(self.contents[offset..][0..src.len], src);
            return;
        }
        if (data.stride <= 128) {
            inline for (.{ 1, 2, 4, 8, 16, 32, 64, 128 }) |width| {
                if (data.stride == width) {
                    while (src.len != 0) {
                        @memcpy(self.contents[offset..][0..width], src[0..width]);
                        offset += self.stride;
                        src = src[width..];
                    }
                    return;
                }
                if (width > 1 and data.stride < width) {
                    // For an intermediate width, first and last half-blocks
                    // may overlap each other, but copy the same source bytes.
                    const half = width / 2;
                    const end = data.stride - half;
                    while (src.len != 0) {
                        @memcpy(self.contents[offset..][0..half], src[0..half]);
                        @memcpy(self.contents[offset + end ..][0..half], src[end..][0..half]);
                        offset += self.stride;
                        src = src[data.stride..];
                    }
                    return;
                }
            }
        }
        while (src.len != 0) {
            @memcpy(self.contents[offset..][0..data.stride], src[0..data.stride]);
            offset += self.stride;
            src = src[data.stride..];
        }
    }
};

pub const Texture = struct {
    info: a.TextureInfo,
    handle: Id,
    layout: Layout,
    mapping: ?Mapping = null,

    fn deinit(self: *Texture) void {
        self.layout.deinit();
        self.releaseNative();
    }

    fn releaseNative(self: *Texture) void {
        m.release(self.handle);
        if (self.mapping) |mapped| m.release(mapped.buffer);
    }

    fn upload(self: *Texture, origin: a.DevicePoint, data: Upload) !void {
        const region = try data.region(self.info.id.kind, self.info.size, origin);
        if (self.mapping) |*mapped| return mapped.write(region, data);
        m.send(void, self.handle, "replaceRegion:mipmapLevel:withBytes:bytesPerRow:", .{ region, 0, data.bytes.ptr, data.stride });
    }
};

/// Native backend for atlas.AtlasState. Slots and tile identities are
/// separate, so even a cropped image from a stale scene can be rejected.
pub const MetalAtlasTextures = struct {
    const List = a.AtlasTextureList(Texture);
    allocator: Allocator,
    device: Id,
    storage: m.Storage,
    pages: [2]List = @splat(.{}),
    packed_heaps: [2]PackedHeap = @splat(.{}),
    // At most 64 KiB of empty CPU bookkeeping. Never pool textures,
    // mappings or in-flight IDs. Both packed formats use the same size.
    spare_layout: ?Layout = null,
    last_tile: u32 = 0,
    highest_retired: u32 = 0,
    frames: *Frames,
    last_oldest: ?u64 = null,
    has_pending: bool = false,

    pub fn init(allocator: Allocator, device: Id, shared: bool) !MetalAtlasTextures {
        const frames = try Frames.init(allocator);
        return .{ .allocator = allocator, .device = m.retain(device), .storage = if (shared) .shared else .managed, .frames = frames };
    }

    pub fn deinit(self: *MetalAtlasTextures) void {
        self.reset();
        for (&self.pages) |*list| list.deinit(self.allocator);
        self.frames.release(null);
        m.release(self.device);
        self.* = undefined;
    }

    pub fn reset(self: *MetalAtlasTextures) void {
        self.highest_retired = self.last_tile;
        if (self.spare_layout) |*spare| spare.deinit();
        self.spare_layout = null;
        for (&self.pages) |*list| {
            var it = list.iterMut();
            while (it.next()) |page| page.deinit();
            list.textures.clearRetainingCapacity();
            list.free_list.clearRetainingCapacity();
        }
        for (&self.packed_heaps) |*heap| heap.clear();
        self.frames.reset();
        self.last_oldest = null;
        self.has_pending = false;
    }

    pub fn maxTextureDimension(_: *const MetalAtlasTextures) a.DevicePixels {
        return .init(m.max_dimension);
    }

    fn texture(self: *const MetalAtlasTextures, id: TextureId) ?*Texture {
        if (id.kind == .subpixel) return null;
        return self.pages[@backingInt(id.kind)].get(id.index);
    }

    pub fn textureBytes(self: *const MetalAtlasTextures, id: TextureId) usize {
        return (self.texture(id) orelse return 0).info.byte_size;
    }

    pub fn isTileLive(self: *const MetalAtlasTextures, tile: Tile) bool {
        return (self.texture(tile.texture_id) orelse return false).layout.accepts(tile);
    }

    /// IDs are monotonic across pages and never wrap. Retirement, including
    /// removal during an active frame, is visible before reclaiming space.
    /// Completion threads only update Frames, never the set of live IDs.
    // This is a renderer-thread field read with no callbacks. A resident
    // atlas entry newer than this watermark can be copied without a lease.
    pub const borrowed_hits = true;

    pub inline fn highestRetiredId(self: *const MetalAtlasTextures) u32 {
        return self.highest_retired;
    }

    fn reclaim(self: *MetalAtlasTextures) void {
        if (!self.has_pending) return;
        const oldest = self.frames.frontier().oldest;
        if (oldest != null and self.last_oldest == oldest) return;
        self.last_oldest = oldest;
        self.has_pending = false;
        for (&self.pages) |*list| {
            var it = list.iterMut();
            while (it.next()) |page| {
                page.layout.reclaim(oldest);
                if (page.layout.pending.items.len != 0) self.has_pending = true;
            }
        }
    }

    /// The slot table cannot change between reservation and upload. Carry
    /// the selected page through that interval instead of resolving its ID
    /// again. No pointer is retained in the tile or across a builder call.
    const Reservation = struct { page: *Texture, allocation: a.Allocation };

    inline fn allocate(self: *MetalAtlasTextures, kind: Kind, image: bool, size: Size) !Reservation {
        const list = &self.pages[@backingInt(kind)];
        const dedicated = a.isDedicatedSize(size);
        if (!dedicated) {
            var it = list.iterMut();
            while (it.nextBack()) |page| {
                if (page.info.dedicated or page.info.is_image != image) continue;
                const allocation = try page.layout.allocate(size, self.last_tile) orelse continue;
                return .{ .page = page, .allocation = allocation };
            }
        }
        return self.newPage(kind, image, size, dedicated);
    }

    noinline fn newPage(self: *MetalAtlasTextures, kind: Kind, image: bool, size: Size, dedicated: bool) !Reservation {
        const list = &self.pages[@backingInt(kind)];
        const extent = if (dedicated) size else dims(a.default_atlas_size, a.default_atlas_size);
        var layout = if (!dedicated and self.spare_layout != null) blk: {
            const spare = self.spare_layout.?;
            self.spare_layout = null;
            break :blk spare;
        } else try Layout.init(self.allocator, extent);
        errdefer layout.deinit();
        const allocation = (try layout.allocate(size, self.last_tile)) orelse return error.InvalidAtlasSize;
        const pool = m.objc_autoreleasePoolPush();
        defer m.objc_autoreleasePoolPop(pool);
        const format: m.Format = if (kind == .monochrome) .a8 else .bgra8;
        const heap = &self.packed_heaps[@backingInt(kind)];
        const linear = if (!m.ios and !dedicated and self.storage == .shared and m.appleGpu(self.device))
            Mapping.create(self.device, extent, kind, format, heap)
        else
            null;
        errdefer if (linear) |page| {
            m.release(page.mapping.buffer);
            if (page.mapping.from_heap) heap.clear();
        };
        const handle = if (linear) |page| page.texture else try m.newTexture(self.device, extent, format, .read, self.storage);
        errdefer m.release(handle);
        // The linear texture aliases its buffer. Count the allocation once,
        // including Metal's padding even if the texture view reports zero.
        const bytes = if (linear) |page|
            @max(m.send(usize, page.mapping.buffer, "allocatedSize", .{}), page.mapping.contents.len)
        else
            @max(m.send(usize, handle, "allocatedSize", .{}), kind.byteCount(extent));
        const index = try list.insert(self.allocator, .{
            .info = .{ .id = .{ .kind = kind, .index = 0 }, .generation = allocation.id.value, .size = extent, .dedicated = dedicated, .is_image = image, .byte_size = bytes },
            .layout = layout,
            .handle = handle,
            .mapping = if (linear) |page| page.mapping else null,
        });
        const page = list.get(index).?;
        page.info.id.index = index;
        return .{ .page = page, .allocation = allocation };
    }

    pub fn insert(self: *MetalAtlasTextures, kind: Kind, image: bool, size: Size, bytes: []const u8) !Tile {
        if (self.frames.device_lost.load(.acquire)) return error.DeviceLost;
        const data = try Upload.init(kind, size, bytes);
        if (self.last_tile == std.math.maxInt(u32)) return error.AtlasIdExhausted;
        self.reclaim();
        const slot = try self.allocate(kind, image, size);
        const tile = Tile{
            .texture_id = slot.page.info.id,
            .tile_id = slot.allocation.id,
            .bounds = .fromGeometry(slot.allocation.rectangle),
        };
        self.last_tile = tile.tile_id.value;
        errdefer self.remove(tile);
        try slot.page.upload(slot.allocation.rectangle.origin, data);
        return tile;
    }

    pub fn remove(self: *MetalAtlasTextures, tile: Tile) void {
        const id = tile.texture_id;
        const page = self.texture(id) orelse return;
        if (tile.tile_id.value <= self.last_tile) self.highest_retired = @max(self.highest_retired, tile.tile_id.value);
        const newest = self.frames.frontier().newest;
        page.layout.remove(tile.tile_id, newest);
        if (page.layout.live == 0) {
            // Encoded commands retain the old texture independently.
            var dropped = self.pages[@backingInt(id.kind)].remove(id.index).?;
            const from_heap = if (dropped.mapping) |mapping| mapping.from_heap else false;
            if (!dropped.info.dedicated and dropped.layout.prepareForReuse()) {
                if (self.spare_layout) |*spare| spare.deinit();
                self.spare_layout = dropped.layout;
                dropped.releaseNative();
            } else dropped.deinit();
            if (from_heap) self.packed_heaps[@backingInt(id.kind)].retire();
        } else if (newest != null) self.has_pending = true;
    }
};

/// Renderer-thread strong reference. The borrowed platform interface is
/// stable until the final deinit. Retain it explicitly to outlive a renderer.
pub const MetalAtlas = struct {
    state: a.AtlasState(MetalAtlasTextures),
    refs: usize = 1,

    pub fn init(allocator: Allocator, device: Id, shared: bool) !*MetalAtlas {
        const self = try allocator.create(MetalAtlas);
        errdefer allocator.destroy(self);
        var backend = try MetalAtlasTextures.init(allocator, device, shared);
        errdefer backend.deinit();
        self.* = .{ .state = try .initWithBackend(allocator, backend) };
        return self;
    }

    pub fn retain(self: *MetalAtlas) *MetalAtlas {
        self.refs += 1;
        return self;
    }

    pub fn deinit(self: *MetalAtlas) void {
        self.refs -= 1;
        if (self.refs == 0) {
            const alloc = self.state.allocator;
            self.state.deinit();
            alloc.destroy(self);
        }
    }

    pub fn platform(self: *MetalAtlas) a.PlatformAtlas {
        return self.state.platform();
    }

    pub fn deviceLost(self: *const MetalAtlas) bool {
        return self.state.backend.frames.device_lost.load(.acquire);
    }

    /// A queue fence has no frame guard. Propagate its device failures
    /// through the same generation-specific tracker as rendered frames.
    pub fn markDeviceLost(self: *MetalAtlas) void {
        self.state.backend.frames.device_lost.store(true, .release);
    }

    pub fn beginFrame(self: *MetalAtlas) !FrameGuard {
        if (self.deviceLost()) return error.DeviceLost;
        const guard = try self.state.backend.frames.begin();
        self.state.backend.reclaim();
        return guard;
    }

    /// Borrowed until the page's last key is removed or the device is lost.
    pub fn metalTexture(self: *const MetalAtlas, id: TextureId) ?Id {
        return (self.state.backend.texture(id) orelse return null).handle;
    }

    /// Borrowed page metadata and tile layout for batched sprite validation.
    pub fn texturePage(self: *const MetalAtlas, id: TextureId) ?*const Texture {
        return self.state.backend.texture(id);
    }

    pub fn isTileLive(self: *const MetalAtlas, tile: Tile) bool {
        return self.state.backend.isTileLive(tile);
    }

    pub fn handleDeviceLost(self: *MetalAtlas) void {
        self.state.handleDeviceLost();
    }
};

const testing = std.testing;

test "Metal upload validation precedes allocation and checks each row and edge" {
    for ([_]Kind{ .monochrome, .polychrome }) |kind| {
        for ([_]Size{ dims(0, 1), dims(1, 0), dims(std.math.minInt(i32), 1), dims(1, -1) }) |size|
            try testing.expectError(error.InvalidAtlasSize, Upload.init(kind, size, &.{}));
        try testing.expectError(error.TextureTooLarge, Upload.init(kind, dims(1, 16385), &.{}));
        try testing.expectError(error.ShortBuffer, Upload.init(kind, dims(1, 1), &.{}));
        const upload = try Upload.init(kind, dims(3, 2), &@as([25]u8, @splat(127)));
        try testing.expectEqual(3 * kind.bytesPerPixel(), upload.stride);
        try testing.expectEqual(2 * upload.stride, upload.bytes.len);
        const region = try upload.region(kind, dims(5, 5), .init(.init(2), .init(3)));
        try testing.expectEqual(m.Region{ .x = 2, .y = 3, .width = 3, .height = 2 }, region);
        for ([_]i32{ -1, 3, std.math.maxInt(i32) }) |x|
            try testing.expectError(error.UploadOutOfBounds, upload.region(kind, dims(5, 5), .init(.init(x), .init(0))));
        try testing.expectError(error.TextureKindMismatch, upload.region(.subpixel, dims(5, 5), .{}));
    }
    try testing.expectError(error.UnsupportedSubpixelRendering, Upload.init(.subpixel, dims(1, 1), &.{}));
}

fn exerciseLayout(allocator: Allocator) !void {
    const frames = try Frames.init(allocator);
    defer frames.release(null);
    var layout = try Layout.init(allocator, dims(1024, 1024));
    defer layout.deinit();
    _ = (try layout.allocate(dims(64, 64), 0)).?;
    const medium = dims(500, 500);
    const removed = (try layout.allocate(medium, 1)).?;
    _ = (try layout.allocate(medium, 2)).?;
    {
        var guard = try frames.begin();
        defer guard.deinit();
        layout.remove(removed.id, frames.frontier().newest);
        layout.remove(removed.id, null);
        try testing.expectEqual(2, layout.live);
        try testing.expect(layout.rectangles.lookup(removed.id) == null);
        var cancelled = try frames.begin();
        cancelled.deinit();
        layout.reclaim(frames.frontier().oldest);
        try testing.expect(try layout.allocate(medium, 3) == null);
    }
    layout.reclaim(frames.frontier().oldest);
    const replacement = (try layout.allocate(medium, 3)).?;
    try testing.expectEqual(removed.rectangle, replacement.rectangle);
    try testing.expect(removed.id.value != replacement.id.value);
}

test "Metal packed tile reuse waits for every earlier frame even under allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseLayout, .{});
}

test "Metal randomized out of order completions, loss and guard lifetime" {
    const frames = try Frames.init(testing.allocator);
    var active: [32]?FrameGuard = @splat(null);
    var rng = std.Random.DefaultPrng.init(0x8033604e);
    const random = rng.random();
    var reset_at: u64 = 0;
    for (0..4000) |_| {
        const index = random.uintLessThan(usize, active.len);
        if (active[index]) |*guard| {
            guard.deinit();
            active[index] = null;
        } else active[index] = try frames.begin();
        if (random.uintLessThan(u8, 100) == 0) {
            frames.reset();
            reset_at = frames.last;
        }
        var expected: Frontier = .{};
        for (active) |slot| {
            const live = slot orelse continue;
            if (live.id <= reset_at) continue;
            expected.oldest = @min(expected.oldest orelse live.id, live.id);
            expected.newest = @max(expected.newest orelse live.id, live.id);
        }
        try testing.expectEqual(expected, frames.frontier());
    }
    frames.release(null);
    for (&active) |*slot| if (slot.*) |*guard| guard.deinit();
}

test "Metal native atlas row layout, dedicated pages, eviction, stale tiles and reset" {
    const pool = m.objc_autoreleasePoolPush();
    defer m.objc_autoreleasePoolPop(pool);
    const device = try m.testDevice();
    defer m.release(device);
    const atlas = try MetalAtlas.init(testing.allocator, device, m.ios or m.appleGpu(device));
    defer atlas.deinit();
    const b = &atlas.state.backend;
    for ([_]Kind{ .monochrome, .polychrome }) |kind| {
        const zeros: [1024 * 3 * 4]u8 = @splat(0);
        const header = try b.insert(kind, true, dims(512, 3), &zeros);
        _ = try b.insert(kind, true, dims(512, 3), &zeros);
        _ = try b.insert(kind, true, dims(2, 2), &zeros);
        var pixels: [24]u8 = undefined;
        for (&pixels, 1..) |*v, i| v.* = @intCast(i);
        const tile = try b.insert(kind, true, dims(3, 2), &pixels);
        try testing.expectEqual(header.texture_id, tile.texture_id);
        try testing.expectEqual(2, tile.bounds.origin.x.value);
        // A 3-pixel glyph uses an 8-pixel etagere shelf.
        try testing.expectEqual(8, tile.bounds.origin.y.value);
        const handle = atlas.metalTexture(tile.texture_id).?;
        var out: [24]u8 = undefined;
        const stride = kind.bytesPerPixel() * 3;
        m.send(void, handle, "getBytes:bytesPerRow:fromRegion:mipmapLevel:", .{ &out, stride, m.Region.init(tile.bounds.origin.toGeometry(), dims(3, 2)), 0 });
        try testing.expectEqualSlices(u8, pixels[0 .. stride * 2], out[0 .. stride * 2]);
        const large = try b.insert(kind, true, dims(1400, 1), &zeros);
        try testing.expect(!large.texture_id.eql(tile.texture_id));
        try testing.expectEqual(dims(1400, 1), m.textureSize(atlas.metalTexture(large.texture_id).?));
        try testing.expect(b.textureBytes(large.texture_id) >= 1400 * kind.bytesPerPixel());
        b.remove(large);
        try testing.expect(atlas.metalTexture(large.texture_id) == null);
        try testing.expect(b.isTileLive(tile));
    }
    atlas.handleDeviceLost();
    const platform = atlas.platform();
    try testing.expect(platform.takeGlyphsInvalidated());
    const key: a.AtlasKey = .{ .image = .{ .image_id = .next() } };
    const data: a.AtlasData = .{ .size = dims(1, 1), .bytes = &.{ 0, 0, 255, 255 } };
    const old = (try platform.getOrInsertWith(key, .borrowed(&data))).?;
    var frame = try atlas.beginFrame();
    defer frame.deinit();
    platform.remove(key);
    try testing.expect(atlas.metalTexture(old.texture_id) == null);
    const fresh = (try platform.getOrInsertWith(key, .borrowed(&data))).?;
    try testing.expectEqual(old.texture_id, fresh.texture_id);
    try testing.expect(!atlas.isTileLive(old) and atlas.isTileLive(fresh));
    atlas.handleDeviceLost();
    try testing.expect(!platform.contains(key) and !atlas.isTileLive(fresh));
}

test "Metal page tile limit is enforced independently of pixel area" {
    var layout = try Layout.init(testing.allocator, dims(1024, 1024));
    defer layout.deinit();
    for (0..a.max_packed_tiles_per_texture) |i| {
        const allocation = (try layout.allocate(dims(1, 1), @intCast(i))).?;
        try testing.expectEqual(i + 1, allocation.id.value);
    }
    const limit = a.max_packed_tiles_per_texture;
    try testing.expect(try layout.allocate(dims(1, 1), limit) == null);
    layout.remove(.deserialize(1), 7);
    layout.reclaim(7);
    try testing.expect(try layout.allocate(dims(1, 1), limit) == null);
    layout.reclaim(8);
    const reused = (try layout.allocate(dims(1, 1), limit)).?;
    try testing.expectEqual(0, reused.rectangle.origin.x.value);
    try testing.expectEqual(limit + 1, reused.id.value);
}

test "Metal frame guards complete on another thread, report loss, and outlive the owner" {
    const Worker = struct {
        fn run(guards: []FrameGuard) void {
            var i = guards.len;
            while (i != 0) {
                i -= 1;
                if (i == 0) guards[i].markDeviceLost();
                guards[i].deinit();
            }
        }
    };
    const frames = try Frames.init(testing.allocator);
    defer frames.release(null);
    var guards: [128]FrameGuard = undefined;
    var initialized: usize = 0;
    defer for (guards[0..initialized]) |*guard| guard.deinit();
    for (&guards) |*guard| {
        guard.* = try frames.begin();
        initialized += 1;
    }
    const thread = try std.Thread.spawn(.{}, Worker.run, .{guards[0..]});
    initialized = 0;
    {
        defer thread.join();
        for (0..128) |_| {
            var other = try frames.begin();
            other.deinit();
        }
    }
    try testing.expect(frames.device_lost.load(.acquire));
    try testing.expectEqual(Frontier{}, frames.frontier());
    const late = try Frames.init(testing.allocator);
    var final = late.begin() catch |err| {
        late.release(null);
        return err;
    };
    late.release(null);
    final.deinit();
}

test "Metal layout bounds the dense prefix on long-lived pages with continuous churn" {
    var layout = try Layout.init(testing.allocator, dims(128, 128));
    defer layout.deinit();
    const persistent = (try layout.allocate(dims(8, 8), 0)).?;
    for (1..a.AtlasAllocator.dense_limit + 32) |last| {
        const fresh = (try layout.allocate(dims(8, 8), @intCast(last))).?;
        try testing.expectEqual(fresh.rectangle, layout.lookup(fresh.id).?);
        layout.remove(fresh.id, null);
        try testing.expect(layout.lookup(fresh.id) == null);
    }
    try testing.expectEqual(a.AtlasAllocator.dense_limit, layout.rectangles.dense.items.len);
    try testing.expectEqual(persistent.rectangle, layout.lookup(persistent.id).?);
}

test "Metal layout direct-index lookup matches hash map across interleaved gaps, crops and retirements" {
    var layout = try Layout.init(testing.allocator, dims(128, 128));
    defer layout.deinit();
    const a1 = (try layout.allocate(dims(8, 8), 10)).?;
    const a2 = (try layout.allocate(dims(8, 8), 11)).?;
    // Introduce a tile ID gap as happens when another texture allocates in between.
    const a3 = (try layout.allocate(dims(8, 8), 20)).?;
    try testing.expectEqual(2, layout.rectangles.dense.items.len);
    try testing.expectEqual(1, layout.rectangles.allocations.count());
    const id = TextureId{ .kind = .monochrome, .index = 0 };
    const t1 = Tile{ .texture_id = id, .tile_id = a1.id, .bounds = .fromGeometry(a1.rectangle) };
    const t2 = Tile{ .texture_id = id, .tile_id = a2.id, .bounds = .fromGeometry(a2.rectangle) };
    const t3 = Tile{ .texture_id = id, .tile_id = a3.id, .bounds = .fromGeometry(a3.rectangle) };
    try testing.expect(layout.accepts(t1) and layout.accepts(t2) and layout.accepts(t3));
    // A stale ID below the dense range and the gap before a3 must be rejected.
    var bogus = t1;
    bogus.tile_id = .deserialize(5);
    try testing.expect(!layout.accepts(bogus));
    bogus.tile_id = .deserialize(15);
    try testing.expect(!layout.accepts(bogus));
    // Valid crop inside a1 is accepted; out-of-bounds crop is rejected.
    var crop = t1;
    crop.bounds.size.width = .init(4);
    try testing.expect(layout.accepts(crop));
    crop.bounds.size.width = .init(9);
    try testing.expect(!layout.accepts(crop));
    // Retirement must hide entries in both dense and sparse storage.
    layout.remove(a1.id, null);
    layout.remove(a3.id, null);
    try testing.expect(!layout.accepts(t1) and layout.accepts(t2) and !layout.accepts(t3));
}

test "Metal sprite batches keep the exact base instances across dense, sparse and invalid tiles" {
    const SpriteRuns = @import("pass.zig").SpriteRuns;
    const Sprite = struct { tile: Tile };
    var layout = try Layout.init(testing.allocator, dims(128, 128));
    defer layout.deinit();
    var sprites: [23]Sprite = undefined;
    for (&sprites, 0..) |*s, i| {
        const last: u32 = @intCast(100 + i + @as(usize, if (i >= 16) 8 else 0));
        const slot = (try layout.allocate(dims(8, 8), last)).?;
        s.tile = .{ .texture_id = .{ .kind = .monochrome, .index = 0 }, .tile_id = slot.id, .bounds = .fromGeometry(slot.rectangle) };
    }
    try testing.expectEqual(16, layout.rectangles.dense.items.len);
    const original = sprites;
    try testing.expect(layout.acceptsFour(sprites[1..5]));
    try testing.expect(!layout.acceptsFour(sprites[14..18]));
    layout.remove(sprites[12].tile.tile_id, 1);
    layout.remove(sprites[18].tile.tile_id, null);

    for (0..4) |lane| {
        for (0..7) |mutation| {
            sprites = original;
            const tile = &sprites[1 + lane].tile;
            switch (mutation) {
                0 => tile.tile_id = .deserialize(99),
                1 => tile.tile_id = .deserialize(std.math.maxInt(u32)),
                2 => tile.bounds.origin.x.value += 1,
                3 => tile.bounds.origin.y.value -= 1,
                4 => tile.bounds.size.width.value = 0,
                5 => tile.bounds.size.height.value -= 1, // valid crop
                6 => tile.* = sprites[12].tile, // retired, still in flight
                else => unreachable,
            }
            try testing.expect(!layout.acceptsFour(sprites[1..5]));
            for (0..sprites.len) |start| {
                for (start..sprites.len + 1) |end| {
                    var runs = SpriteRuns{ .next_index = start, .end = end };
                    var cursor = start;
                    while (runs.next(&layout, &sprites)) |run| {
                        while (cursor < end and !layout.accepts(sprites[cursor].tile)) cursor += 1;
                        try testing.expectEqual(cursor, run.start);
                        try testing.expect(run.end > run.start);
                        while (cursor < end and layout.accepts(sprites[cursor].tile)) cursor += 1;
                        try testing.expectEqual(cursor, run.end);
                    }
                    for (sprites[cursor..end]) |item| try testing.expect(!layout.accepts(item.tile));
                }
            }
        }
    }
}

test "Metal mapped row copies agree with the bytewise oracle at every short width and alignment" {
    var storage: [9 * 544]u8 = undefined;
    var pixels: [5 * 132 * 4]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(0x625878);
    rng.random().bytes(&pixels);
    for ([_]Kind{ .monochrome, .polychrome }) |kind| {
        const bpp = kind.bytesPerPixel();
        for (1..133) |width| {
            const bytes = width * bpp;
            const upload = try Upload.init(kind, dims(@intCast(width), 5), pixels[0 .. bytes * 5]);
            for (0..5) |left| {
                const stride = if (left == 0) bytes else storage.len / 9;
                @memset(&storage, 0xa7);
                var expected = storage;
                const mapping = Mapping{ .buffer = undefined, .contents = storage[0 .. stride * 9], .stride = stride };
                const region = try upload.region(kind, dims(@intCast(stride / bpp), 9), .init(.init(@intCast(left)), .init(4)));
                mapping.write(region, upload);
                for (0..5) |row| {
                    for (0..bytes) |column| expected[(row + 4) * stride + left * bpp + column] = pixels[row * bytes + column];
                }
                try testing.expectEqualSlices(u8, &expected, &storage);
            }
        }
    }
}

test "Metal mapped uploads preserve neighbors and row padding at every edge" {
    try testing.expectEqual(@as(usize, 64), Mapping.rowStride(3, 1, 64).?);
    try testing.expectEqual(@as(usize, 128), Mapping.rowStride(17, 4, 64).?);
    try testing.expectEqual(@as(usize, 128), Mapping.rowStride(32, 4, 64).?);
    for ([_]usize{ 0, 3 }) |alignment| try testing.expect(Mapping.rowStride(1, 1, alignment) == null);
    try testing.expect(Mapping.rowStride(std.math.maxInt(usize), 1, 64) == null);
    try testing.expect(Mapping.rowStride(std.math.maxInt(usize), 4, 1) == null);

    var rng = std.Random.DefaultPrng.init(0xabcdf121);
    const random = rng.random();
    for ([_]Kind{ .monochrome, .polychrome }) |kind| {
        const bpp = kind.bytesPerPixel();
        const stride = Mapping.rowStride(19, bpp, 32).?;
        var actual: [96 * 11]u8 = @splat(0xcd);
        var expected = actual;
        const mapping = Mapping{ .buffer = undefined, .contents = actual[0 .. stride * 11], .stride = stride };
        var pixels: [19 * 11 * 4]u8 = undefined;
        for (0..128) |i| {
            const x = if (i == 0) 0 else if (i == 1) 18 else random.uintLessThan(usize, 19);
            const y = if (i == 0) 0 else if (i == 1) 10 else random.uintLessThan(usize, 11);
            const w = if (i == 0) 19 else 1 + random.uintLessThan(usize, 19 - x);
            const h = if (i == 0) 11 else 1 + random.uintLessThan(usize, 11 - y);
            random.bytes(&pixels);
            const data = try Upload.init(kind, dims(@intCast(w), @intCast(h)), &pixels);
            const region = try data.region(kind, dims(19, 11), .init(.init(@intCast(x)), .init(@intCast(y))));
            mapping.write(region, data);
            for (0..h) |row| {
                for (0..w * bpp) |col| expected[(row + y) * stride + x * bpp + col] = pixels[row * w * bpp + col];
            }
            try testing.expectEqualSlices(u8, &expected, &actual);
        }
    }
}

test "Metal packed heaps refill after a purge and isolate overflow pages" {
    const pool = m.objc_autoreleasePoolPush();
    defer m.objc_autoreleasePoolPop(pool);
    const device = try m.testDevice();
    defer m.release(device);
    if (m.ios or !m.appleGpu(device)) return error.SkipZigTest;
    var b = try MetalAtlasTextures.init(testing.allocator, device, true);
    defer b.deinit();
    for ([_]Kind{ .monochrome, .polychrome }) |kind| {
        const slot = &b.packed_heaps[@backingInt(kind)];
        const size = dims(7, 3);
        const zero: [7 * 3 * 4]u8 = @splat(0);
        const first = try b.insert(kind, false, size, &zero);
        const heap = m.retain(slot.handle orelse return error.MissingPackedHeap);
        defer m.release(heap);
        try testing.expectEqual(2, m.send(usize, heap, "hazardTrackingMode", .{}));
        try testing.expect(b.texture(first.texture_id).?.mapping.?.from_heap);

        // Image and non-image tiles occupy different pages of this format.
        const overflow = try b.insert(kind, true, size, &zero);
        try testing.expect(!b.texture(overflow.texture_id).?.mapping.?.from_heap);
        b.remove(overflow);
        try testing.expect(b.isTileLive(first));
        b.remove(first);
        try testing.expectEqual(0, b.textureBytes(first.texture_id));
        try testing.expect(slot.handle == heap);
        try testing.expectEqual(0, m.send(usize, heap, "usedSize", .{}));
        // Discard any remaining contents before reusing the empty heap.
        _ = m.send(usize, heap, "setPurgeableState:", .{4}); // MTLPurgeableStateEmpty
        var pixels: [zero.len]u8 = undefined;
        for (&pixels, 1..) |*v, i| v.* = @intCast(i);
        const next = try b.insert(kind, true, size, &pixels);
        try testing.expect(!b.isTileLive(first));
        const page = b.texture(next.texture_id).?;
        const mapping = page.mapping.?;
        try testing.expect(mapping.from_heap and slot.handle == heap);
        try testing.expect(m.send(?Id, mapping.buffer, "heap", .{}) == heap);
        try testing.expectEqual(PackedHeap.non_volatile, m.send(usize, heap, "setPurgeableState:", .{1}));
        const stride = 7 * kind.bytesPerPixel();
        var out: [pixels.len]u8 = undefined;
        m.send(void, page.handle, "getBytes:bytesPerRow:fromRegion:mipmapLevel:", .{ &out, stride, m.Region.init(next.bounds.origin.toGeometry(), size), 0 });
        try testing.expectEqualSlices(u8, pixels[0 .. stride * 3], out[0 .. stride * 3]);
        b.reset();
        try testing.expect(slot.handle == null);
    }
}

test "Metal buffers retained without a texture survive page removal, refills and reset" {
    const pool = m.objc_autoreleasePoolPush();
    defer m.objc_autoreleasePoolPop(pool);
    const device = try m.testDevice();
    defer m.release(device);
    if (m.ios or !m.appleGpu(device)) return error.SkipZigTest;
    var b = try MetalAtlasTextures.init(testing.allocator, device, true);
    defer b.deinit();
    for ([_]Kind{ .monochrome, .polychrome }) |kind| {
        const slot = &b.packed_heaps[@backingInt(kind)];
        const size = dims(5, 7);
        const pixels: [5 * 7 * 4]u8 = @splat(0xa5);
        const zero: [pixels.len]u8 = @splat(0);
        const tile = try b.insert(kind, false, size, &pixels);
        const old = b.texture(tile.texture_id).?.mapping.?;
        try testing.expect(old.from_heap);
        const retained = m.retain(old.buffer);
        defer m.release(retained);
        b.remove(tile);
        try testing.expect(slot.handle == null);
        const next = try b.insert(kind, false, size, &zero);
        try testing.expectEqual(tile.texture_id, next.texture_id);
        try testing.expect(b.texture(next.texture_id).?.mapping.?.buffer != retained);
        b.reset();
        const contents = m.send([*]u8, retained, "contents", .{});
        const stride = 5 * kind.bytesPerPixel();
        for (0..7) |y| try testing.expectEqualSlices(u8, pixels[0..stride], contents[y * old.stride ..][0..stride]);
    }
}

test "Metal retained texture keeps mapped bytes across retirement and page slot reuse" {
    const pool = m.objc_autoreleasePoolPush();
    defer m.objc_autoreleasePoolPop(pool);
    const device = try m.testDevice();
    defer m.release(device);
    if (m.ios or !m.appleGpu(device)) return error.SkipZigTest;
    const atlas = try MetalAtlas.init(testing.allocator, device, true);
    defer atlas.deinit();
    const b = &atlas.state.backend;
    for ([_]Kind{ .monochrome, .polychrome }) |kind| {
        const size = dims(3, 5);
        var pixels: [3 * 5 * 4]u8 = undefined;
        for (&pixels, 1..) |*v, i| v.* = @intCast(i);
        const zeros: [1400 * 4]u8 = @splat(0);
        const tile = try b.insert(kind, false, size, &pixels);
        const page = atlas.texturePage(tile.texture_id).?;
        const retained = m.retain(page.handle);
        defer m.release(retained);
        {
            // Drain temporary Objective-C references before dropping the page.
            const inner = m.objc_autoreleasePoolPush();
            defer m.objc_autoreleasePoolPop(inner);
            const mapping = page.mapping orelse return error.MissingMappedPage;
            try testing.expect(m.send(?Id, retained, "buffer", .{}) == mapping.buffer);
            try testing.expectEqual(mapping.stride, m.send(usize, retained, "bufferBytesPerRow", .{}));
            try testing.expectEqual(0, m.send(usize, retained, "bufferOffset", .{}));
            const allocated = m.send(usize, mapping.buffer, "allocatedSize", .{});
            try testing.expectEqual(@max(allocated, mapping.contents.len), b.textureBytes(tile.texture_id));
        }
        const neighbor = try b.insert(kind, false, size, &zeros);
        try testing.expectEqual(tile.texture_id, neighbor.texture_id);
        var frame = try atlas.beginFrame();
        defer frame.deinit();
        b.remove(tile);
        const replacement = try b.insert(kind, false, size, &zeros);
        try testing.expectEqual(tile.texture_id, replacement.texture_id);
        b.remove(neighbor);
        b.remove(replacement);
        try testing.expectEqual(0, b.textureBytes(tile.texture_id));
        const fresh = try b.insert(kind, false, size, &zeros);
        try testing.expectEqual(tile.texture_id, fresh.texture_id);
        try testing.expect(atlas.metalTexture(fresh.texture_id).? != retained);
        var out: [pixels.len]u8 = undefined;
        const stride = kind.bytesPerPixel() * 3;
        m.send(void, retained, "getBytes:bytesPerRow:fromRegion:mipmapLevel:", .{ &out, stride, m.Region.init(tile.bounds.origin.toGeometry(), size), 0 });
        try testing.expectEqualSlices(u8, pixels[0 .. stride * 5], out[0 .. stride * 5]);

        const large = try b.insert(kind, true, dims(1400, 1), &zeros);
        try testing.expect(atlas.texturePage(large.texture_id).?.mapping == null);
    }
}

test "Metal packed page allocation rolls back on allocation failures" {
    const pool = m.objc_autoreleasePoolPush();
    defer m.objc_autoreleasePoolPop(pool);
    const device = try m.testDevice();
    defer m.release(device);
    const Exercise = struct {
        fn run(allocator: Allocator, gpu: Id) !void {
            var b = try MetalAtlasTextures.init(allocator, gpu, m.ios or m.appleGpu(gpu));
            defer b.deinit();
            const tile = try b.insert(.monochrome, false, dims(1, 1), &.{99});
            try testing.expect(b.isTileLive(tile));
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Exercise.run, .{device});
}

test "Metal cache checks retired IDs across out-of-order removals, live frames and resets" {
    const pool = m.objc_autoreleasePoolPush();
    defer m.objc_autoreleasePoolPop(pool);
    const device = try m.testDevice();
    defer m.release(device);
    const atlas = try MetalAtlas.init(testing.allocator, device, m.ios or m.appleGpu(device));
    defer atlas.deinit();
    const cache = atlas.platform();
    const b = &atlas.state.backend;
    const data = a.AtlasData{ .size = dims(1, 1), .bytes = &.{ 0, 1, 2, 255 } };
    var keys: [4]a.AtlasKey = undefined;
    var tiles: [keys.len]Tile = undefined;
    for (&keys, &tiles) |*key, *tile| {
        key.* = .{ .image = .{ .image_id = .next() } };
        tile.* = (try cache.getOrInsertWith(key.*, .borrowed(&data))).?;
    }
    // Even a fresh ID must undergo geometry validation on a draw.
    var forged = tiles[3];
    forged.bounds.size.width = .init(2);
    try testing.expect(!atlas.isTileLive(forged));
    {
        var frame = try atlas.beginFrame();
        defer frame.deinit();
        b.remove(tiles[2]);
        b.remove(tiles[0]);
        try testing.expectEqual(tiles[2].tile_id.value, b.highestRetiredId());
        try testing.expectEqual(tiles[1], (try cache.getOrInsertWith(keys[1], .none)).?);
        try testing.expect(try cache.getOrInsertWith(keys[2], .none) == null);
        try testing.expect(!cache.contains(keys[0]));
        try testing.expectEqual(tiles[3], (try cache.getOrInsertWith(keys[3], .none)).?);
        const replacement = (try cache.getOrInsertWith(keys[2], .borrowed(&data))).?;
        try testing.expect(replacement.tile_id.value > b.highestRetiredId());
    }
    b.reset();
    for (keys) |key| {
        try testing.expect(!cache.contains(key));
        try testing.expect(try cache.getOrInsertWith(key, .none) == null);
    }
    const fresh = (try cache.getOrInsertWith(keys[0], .borrowed(&data))).?;
    try testing.expect(fresh.tile_id.value > b.highestRetiredId());
    try testing.expectEqual(fresh, (try cache.getOrInsertWith(keys[0], .none)).?);
}

test "Metal packed layouts reuse bounded CPU storage without inheriting pending frees" {
    const pool = m.objc_autoreleasePoolPush();
    defer m.objc_autoreleasePoolPop(pool);
    const device = try m.testDevice();
    defer m.release(device);
    const atlas = try MetalAtlas.init(testing.allocator, device, m.ios or m.appleGpu(device));
    defer atlas.deinit();
    const b = &atlas.state.backend;
    const pixels: [32 * 16 * 4]u8 = @splat(0x53);
    var old: [40]Tile = undefined;
    for (&old) |*tile| tile.* = try b.insert(.polychrome, true, dims(32, 16), &pixels);
    const rects = b.texture(old[0].texture_id).?.layout.rectangles.dense.items.ptr;
    var guard = try atlas.beginFrame();
    defer guard.deinit();
    for (old) |tile| b.remove(tile);
    try testing.expectEqual(0, b.textureBytes(old[0].texture_id));
    const spare = &b.spare_layout.?;
    try testing.expectEqual(0, spare.rectangles.count());
    try testing.expectEqual(0, spare.pending.items.len);
    try testing.expectEqual(0, spare.rectangles.allocated_area);
    const fresh = try b.insert(.monochrome, false, dims(23, 11), &pixels);
    try testing.expect(b.spare_layout == null);
    const page = b.texture(fresh.texture_id).?;
    try testing.expect(rects == page.layout.rectangles.dense.items.ptr);
    try testing.expectEqual(a.DevicePoint{}, fresh.bounds.origin.toGeometry());
    try testing.expect(b.isTileLive(fresh) and fresh.tile_id.value > old[old.len - 1].tile_id.value);
    for (old) |tile| try testing.expect(page.layout.lookup(tile.tile_id) == null);
    b.remove(fresh);
    try testing.expect(b.spare_layout != null);
    atlas.handleDeviceLost();
    try testing.expect(b.spare_layout == null);
}

test "Metal spare layout budget refuses a large page without mutating it" {
    var layout = try Layout.init(testing.allocator, dims(1024, 1024));
    defer layout.deinit();
    const old = (try layout.allocate(dims(32, 27), 0)).?;
    try testing.expect(!layout.rectangles.clearWithinBudget(1));
    try testing.expectEqual(old.rectangle, layout.lookup(old.id).?);
    layout.remove(old.id, 8);
    try layout.pending.ensureTotalCapacity(testing.allocator, 8192);
    try testing.expect(!layout.prepareForReuse());
    try testing.expectEqual(1, layout.pending.items.len);
    try testing.expectEqual(1, layout.rectangles.count());
    layout.reclaim(null);
    try testing.expectEqual(0, layout.rectangles.count());
}
