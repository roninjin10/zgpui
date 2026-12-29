//! Per-window image residency and paint integration. Zig rewrite under
//! Apache-2.0 of crates/gpui/src/window/image_atlas.rs in zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! ImageSource borrows an image during a paint. Only a weak lifetime token
//! survives the call. Frame records may be replayed without re-running the
//! image builder. Pass the complete replayed key list to finishFrame.

const std = @import("std");
const a = @import("../atlas.zig");
const painting = @import("paint.zig");
const Allocator = std.mem.Allocator;
const ImageId = a.ImageId;
const Params = a.RenderImageParams;
const Size = a.DeviceSize;
const Tile = a.AtlasTile;
const PlatformAtlas = a.PlatformAtlas;

pub const max_inactive_image_atlas_bytes = 64 * 1024 * 1024;

/// A physical raster is indexed in the window by the original image and
/// capped paint size. Its atlas key uses a separate unique image ID.
pub const SvgRasterKey = struct {
    image_id: ImageId,
    size: Size,
};

pub const ImageTileKey = union(enum) {
    frame: Params,
    svg: SvgRasterKey,

    pub fn frameId(self: ImageTileKey) Params {
        return switch (self) {
            .frame => |params| params,
            .svg => |key| .{ .image_id = key.image_id },
        };
    }

    pub fn imageId(self: ImageTileKey) ImageId {
        return self.frameId().image_id;
    }

    pub fn eql(self: ImageTileKey, other: ImageTileKey) bool {
        return std.meta.eql(self, other);
    }
};

/// Embed in a render image and deinit on its final release. For images
/// held by value, clone this token for each additional owning copy. The
/// allocator must be usable on the thread releasing the final reference.
pub const ImageLifetime = struct {
    const Control = struct {
        allocator: Allocator,
        strong: std.atomic.Value(usize) = .init(1),
        // One implicit weak reference remains while there are strong owners.
        weak: std.atomic.Value(usize) = .init(1),

        fn releaseWeak(self: *Control) void {
            if (self.weak.fetchSub(1, .acq_rel) == 1) self.allocator.destroy(self);
        }
    };

    id: ImageId,
    control: *Control,

    pub fn init(allocator: Allocator) !ImageLifetime {
        const control = try allocator.create(Control);
        control.* = .{ .allocator = allocator };
        return .{ .id = .next(), .control = control };
    }

    pub fn clone(self: ImageLifetime) ImageLifetime {
        _ = self.control.strong.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn deinit(self: *ImageLifetime) void {
        if (self.control.strong.fetchSub(1, .acq_rel) == 1) self.control.releaseWeak();
        self.* = undefined;
    }

    fn downgrade(self: ImageLifetime) WeakImage {
        _ = self.control.weak.fetchAdd(1, .monotonic);
        return .{ .control = self.control };
    }
};

const WeakImage = struct {
    control: *ImageLifetime.Control,
    residents: usize = 0,

    fn dropped(self: WeakImage) bool {
        return self.control.strong.load(.acquire) == 0;
    }
};

/// Borrowed adapter for the external RenderImage. init expects a pointer
/// with lifetime, frameCount() and frame(index) !AtlasData. For vector
/// images also provide hasSvg() and rasterizeForPaint(size) !AtlasData.
/// Frame pixels and SVG rasters are straight-alpha BGRA8.
pub const ImageSource = struct {
    lifetime: ImageLifetime,
    frame_count: usize,
    context: *const anyopaque,
    frame_fn: *const fn (*const anyopaque, usize) anyerror!a.AtlasData,
    rasterize_fn: ?*const fn (*const anyopaque, Size) anyerror!a.AtlasData = null,

    pub fn init(image: anytype) ImageSource {
        const T = @TypeOf(image.*);
        const Adapter = struct {
            fn frame(ptr: *const anyopaque, index: usize) anyerror!a.AtlasData {
                const data: *const T = @ptrCast(@alignCast(ptr));
                return data.frame(index);
            }
            fn rasterize(ptr: *const anyopaque, size: Size) anyerror!a.AtlasData {
                const data: *const T = @ptrCast(@alignCast(ptr));
                return data.rasterizeForPaint(size);
            }
        };
        return .{
            .lifetime = image.lifetime,
            .frame_count = image.frameCount(),
            .context = image,
            .frame_fn = Adapter.frame,
            .rasterize_fn = if (@hasDecl(T, "rasterizeForPaint") and image.hasSvg()) Adapter.rasterize else null,
        };
    }

    pub fn id(self: ImageSource) ImageId {
        return self.lifetime.id;
    }

    pub fn hasSvg(self: ImageSource) bool {
        return self.rasterize_fn != null;
    }
};

/// Minimal record buffer for clients without a window frame journal.
/// A journal with pushPaintedImage and containsPaintedImage also works.
pub const PaintRecords = struct {
    allocator: Allocator,
    keys: std.ArrayList(ImageTileKey) = .empty,

    pub fn init(allocator: Allocator) PaintRecords {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *PaintRecords) void {
        self.keys.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn pushPaintedImage(self: *PaintRecords, key: ImageTileKey) !void {
        try self.keys.append(self.allocator, key);
    }

    pub fn containsPaintedImage(self: *const PaintRecords, key: ImageTileKey) bool {
        return painted(self.keys.items, key);
    }

    pub fn clear(self: *PaintRecords) void {
        self.keys.clearRetainingCapacity();
    }
};

fn painted(keys: []const ImageTileKey, target: ImageTileKey) bool {
    for (keys) |key| if (key.eql(target)) return true;
    return false;
}

const Resident = struct {
    params: Params,
    texture_id: a.AtlasTextureId,
    bytes: usize,
    last_used_frame: u64,
    drop_requested: bool,
    animation_over_budget: bool,
};

const TextureGroup = struct {
    has_active: bool = false,
    min_age: u64 = std.math.maxInt(u64),
    inactive_count: usize = 0,
    bytes: usize = 0,
    evict: bool = false,

    fn older(groups: []const TextureGroup, left: usize, right: usize) bool {
        return groups[left].min_age > groups[right].min_age;
    }
};

const PaintTile = struct {
    key: ImageTileKey,
    params: Params,
    tile: Tile,
    inserted: bool,
};

const FrameBuilder = struct {
    image: ImageSource,
    index: usize,
    called: bool = false,

    fn build(self: *FrameBuilder) !?a.AtlasData {
        if (self.index >= self.image.frame_count) return error.InvalidFrameIndex;
        self.called = true;
        return try self.image.frame_fn(self.image.context, self.index);
    }
};

pub const WindowImageAtlasCache = struct {
    allocator: Allocator,
    frame_counter: u64 = 0,
    max_inactive_bytes: usize,
    resident_tiles: std.AutoArrayHashMapUnmanaged(ImageTileKey, Resident) = .empty,
    live_images: std.AutoArrayHashMapUnmanaged(ImageId, WeakImage) = .empty,
    // Retain scratch space between frames. A group stores an eviction bit
    // so we never need a separately allocated list of keys for each texture.
    groups: std.AutoArrayHashMapUnmanaged(a.AtlasTextureId, TextureGroup) = .empty,
    inactive: std.ArrayList(usize) = .empty,

    pub fn init(allocator: Allocator, max_inactive_bytes: usize) WindowImageAtlasCache {
        return .{ .allocator = allocator, .max_inactive_bytes = max_inactive_bytes };
    }

    pub fn deinit(self: *WindowImageAtlasCache) void {
        self.handleDeviceLost();
        self.resident_tiles.deinit(self.allocator);
        self.live_images.deinit(self.allocator);
        self.groups.deinit(self.allocator);
        self.inactive.deinit(self.allocator);
        self.* = undefined;
    }

    /// Pair with AtlasState.handleDeviceLost to discard all old page charges.
    /// A missing individual SVG tile is also repaired lazily at the next paint.
    pub fn handleDeviceLost(self: *WindowImageAtlasCache) void {
        for (self.live_images.values()) |image| image.control.releaseWeak();
        self.live_images.clearRetainingCapacity();
        self.resident_tiles.clearRetainingCapacity();
        self.groups.clearRetainingCapacity();
        self.inactive.clearRetainingCapacity();
    }

    pub fn setMaxInactiveImageAtlasBytes(self: *WindowImageAtlasCache, max_bytes: usize) void {
        self.max_inactive_bytes = max_bytes;
    }

    fn reserveRecord(self: *WindowImageAtlasCache, key: ImageTileKey) !void {
        if (!self.live_images.contains(key.imageId())) try self.live_images.ensureUnusedCapacity(self.allocator, 1);
        if (!self.resident_tiles.contains(key)) try self.resident_tiles.ensureUnusedCapacity(self.allocator, 1);
    }

    fn recordReserved(self: *WindowImageAtlasCache, image: ImageSource, result: PaintTile, atlas: PlatformAtlas) void {
        const tile = result.tile;
        const size = tile.bounds.size.toGeometry();
        const tile_bytes = a.AtlasTextureKind.polychrome.byteCount(size);
        const bytes = if (a.isDedicatedSize(size)) @max(tile_bytes, atlas.textureBytes(tile.texture_id)) else tile_bytes;
        const live = self.live_images.getOrPutAssumeCapacity(image.id());
        if (!live.found_existing) live.value_ptr.* = image.lifetime.downgrade();
        const entry = self.resident_tiles.getOrPutAssumeCapacity(result.key);
        if (!entry.found_existing) live.value_ptr.residents += 1;
        entry.value_ptr.* = .{
            .params = result.params,
            .texture_id = tile.texture_id,
            .bytes = bytes,
            .last_used_frame = self.frame_counter,
            .drop_requested = entry.found_existing and entry.value_ptr.drop_requested,
            .animation_over_budget = image.frame_count > 1 and bytes *| image.frame_count > self.max_inactive_bytes,
        };
    }

    fn forgetAt(self: *WindowImageAtlasCache, index: usize) void {
        const key = self.resident_tiles.keys()[index];
        self.live_images.getPtr(key.imageId()).?.residents -= 1;
        self.resident_tiles.swapRemoveAt(index);
    }

    fn evictAt(self: *WindowImageAtlasCache, index: usize, atlas: PlatformAtlas) void {
        const params = self.resident_tiles.values()[index].params;
        self.forgetAt(index);
        atlas.remove(.{ .image = params });
    }

    fn svgTile(self: *WindowImageAtlasCache, key: ImageTileKey, atlas: PlatformAtlas) !?PaintTile {
        const index = self.resident_tiles.getIndex(key) orelse return null;
        const params = self.resident_tiles.values()[index].params;
        const tile = atlas.getOrInsertWith(.{ .image = params }, .none) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        if (tile) |value| return .{ .key = key, .params = params, .tile = value, .inserted = false };
        self.forgetAt(index);
        return null;
    }

    fn svgRaster(self: *WindowImageAtlasCache, image: ImageSource, requested: Size, atlas: PlatformAtlas) !?PaintTile {
        const size = painting.paintRasterSize(requested, atlas.maxTextureDimension());
        const key = ImageTileKey{ .svg = .{ .image_id = image.id(), .size = size } };
        if (try self.svgTile(key, atlas)) |hit| return hit;
        const rasterize = image.rasterize_fn orelse return null;
        const raster = try rasterize(image.context, size);
        defer raster.deinit();
        const params = Params{ .image_id = .next() };
        const tile = try atlas.getOrInsertWith(.{ .image = params }, .borrowed(&raster)) orelse return null;
        return .{ .key = key, .params = params, .tile = tile, .inserted = true };
    }

    /// Fetch and record one nonempty tile. A failed SVG raster or rejected
    /// upload falls back to the ordinary image frame. Allocation failures
    /// propagate, and a failed journal write rolls back a fresh insertion.
    pub fn imageTileForPaint(self: *WindowImageAtlasCache, image: ImageSource, frame_index: usize, svg_size: ?Size, atlas: PlatformAtlas, records: anytype) !?Tile {
        const raster = if (svg_size) |size| self.svgRaster(image, size, atlas) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        } else null;
        const result = raster orelse blk: {
            const params = Params{ .image_id = image.id(), .frame_index = frame_index };
            var builder: FrameBuilder = .{ .image = image, .index = frame_index };
            const tile = try atlas.getOrInsertWith(.{ .image = params }, .init(&builder, FrameBuilder.build)) orelse return null;
            break :blk PaintTile{ .key = .{ .frame = params }, .params = params, .tile = tile, .inserted = builder.called };
        };
        if (result.tile.bounds.isEmpty()) {
            if (result.inserted and result.key == .svg) atlas.remove(.{ .image = result.params });
            return null;
        }
        errdefer if (result.inserted) atlas.remove(.{ .image = result.params });
        try self.reserveRecord(result.key);
        try records.pushPaintedImage(result.key);
        self.recordReserved(image, result, atlas);
        return result.tile;
    }

    /// Clip before building or recording. The result contains the cropped
    /// source tile and its corresponding destination in scaled pixels.
    pub fn paintImage(self: *WindowImageAtlasCache, image: ImageSource, frame_index: usize, paint: painting.ImagePaint, atlas: PlatformAtlas, records: anytype) !?painting.PaintedImage {
        const layout = paint.layout(image.hasSvg()) orelse return null;
        const tile = try self.imageTileForPaint(image, frame_index, layout.svgSize(), atlas, records) orelse return null;
        return layout.crop(tile);
    }

    /// Keys referenced by either the previous scene or the current journal
    /// must survive until a frame finishes without them, including replays.
    pub fn dropImage(self: *WindowImageAtlasCache, image: ImageSource, atlas: PlatformAtlas, rendered: []const ImageTileKey, records: anytype) void {
        for (0..image.frame_count) |frame_index| {
            const params = Params{ .image_id = image.id(), .frame_index = frame_index };
            const key = ImageTileKey{ .frame = params };
            if (painted(rendered, key) or records.containsPaintedImage(key)) {
                if (self.resident_tiles.getPtr(key)) |tile| tile.drop_requested = true;
            } else {
                if (self.resident_tiles.getIndex(key)) |index| self.forgetAt(index);
                atlas.remove(.{ .image = params });
            }
        }
        if (image.hasSvg()) {
            var i = self.resident_tiles.count();
            while (i != 0) {
                i -= 1;
                const key = self.resident_tiles.keys()[i];
                if (key != .svg or key.svg.image_id != image.id()) continue;
                if (painted(rendered, key) or records.containsPaintedImage(key)) {
                    self.resident_tiles.values()[i].drop_requested = true;
                } else self.evictAt(i, atlas);
            }
        }
        self.pruneDeadLiveImages();
    }

    fn pruneDeadLiveImages(self: *WindowImageAtlasCache) void {
        var i = self.live_images.count();
        while (i != 0) {
            i -= 1;
            const image = self.live_images.values()[i];
            if (image.residents == 0 and image.dropped()) {
                self.live_images.swapRemoveAt(i);
                image.control.releaseWeak();
            }
        }
    }

    pub fn reapDroppedImages(self: *WindowImageAtlasCache, atlas: PlatformAtlas, rendered: []const ImageTileKey, records: anytype) void {
        for (self.live_images.values()) |image| {
            if (image.dropped()) break;
        } else return;
        var i = self.resident_tiles.count();
        while (i != 0) {
            i -= 1;
            const key = self.resident_tiles.keys()[i];
            if (!self.live_images.get(key.imageId()).?.dropped() or painted(rendered, key) or records.containsPaintedImage(key)) continue;
            self.evictAt(i, atlas);
        }
        self.pruneDeadLiveImages();
    }

    /// Advance the wrapping frame counter, honoring cached paints and
    /// outstanding drops. On OOM the caller may retry the same frame.
    pub fn finishFrame(self: *WindowImageAtlasCache, atlas: PlatformAtlas, rendered: []const ImageTileKey) !void {
        const count = self.resident_tiles.count();
        self.groups.clearRetainingCapacity();
        self.inactive.clearRetainingCapacity();
        try self.groups.ensureTotalCapacity(self.allocator, count);
        try self.inactive.ensureTotalCapacity(self.allocator, count);
        self.frame_counter +%= 1;
        for (rendered) |key| {
            if (self.resident_tiles.getPtr(key)) |tile| tile.last_used_frame = self.frame_counter;
        }
        var has_inactive = false;
        var i = count;
        while (i != 0) {
            i -= 1;
            const tile = self.resident_tiles.values()[i];
            if (tile.last_used_frame == self.frame_counter) continue;
            const key = self.resident_tiles.keys()[i];
            if (tile.drop_requested or tile.animation_over_budget or self.live_images.get(key.imageId()).?.dropped()) {
                self.evictAt(i, atlas);
            } else has_inactive = true;
        }
        if (has_inactive) self.evictOverBudget(atlas);
        self.pruneDeadLiveImages();
    }

    fn evictOverBudget(self: *WindowImageAtlasCache, atlas: PlatformAtlas) void {
        for (self.resident_tiles.values()) |tile| {
            const entry = self.groups.getOrPutAssumeCapacity(tile.texture_id);
            if (!entry.found_existing) entry.value_ptr.* = .{};
            const group = entry.value_ptr;
            if (tile.last_used_frame == self.frame_counter) {
                group.has_active = true;
            } else {
                group.inactive_count += 1;
                group.min_age = @min(group.min_age, self.frame_counter -% tile.last_used_frame);
                group.bytes +|= tile.bytes;
            }
        }

        // Completely idle pages retain their full physical allocation.
        // For a mixed page, charge only the tiles that can be evicted.
        var total: usize = 0;
        for (self.groups.keys(), self.groups.values(), 0..) |id, *group, index| {
            if (group.inactive_count == 0) continue;
            if (!group.has_active) {
                const physical = atlas.textureBytes(id);
                if (physical != 0) group.bytes = physical;
            }
            total +|= group.bytes;
            self.inactive.appendAssumeCapacity(index);
        }
        if (total <= self.max_inactive_bytes) return;
        std.mem.sortUnstable(usize, self.inactive.items, @as([]const TextureGroup, self.groups.values()), TextureGroup.older);
        for (self.inactive.items) |index| {
            if (total <= self.max_inactive_bytes) break;
            const group = &self.groups.values()[index];
            group.evict = true;
            total -|= group.bytes;
        }
        var i = self.resident_tiles.count();
        while (i != 0) {
            i -= 1;
            const tile = self.resident_tiles.values()[i];
            if (tile.last_used_frame != self.frame_counter and self.groups.get(tile.texture_id).?.evict) self.evictAt(i, atlas);
        }
    }

    pub fn hasAtlasKey(_: *const WindowImageAtlasCache, atlas: PlatformAtlas, key: a.AtlasKey) bool {
        return atlas.contains(key);
    }

    pub fn hasImageFrameAtlasEntry(self: *const WindowImageAtlasCache, atlas: PlatformAtlas, image_id: ImageId, frame_index: usize) bool {
        if (atlas.contains(.{ .image = .{ .image_id = image_id, .frame_index = frame_index } })) return true;
        if (frame_index != 0) return false;
        for (self.resident_tiles.keys(), self.resident_tiles.values()) |key, tile| {
            if (key == .svg and key.svg.image_id == image_id and atlas.contains(.{ .image = tile.params })) return true;
        }
        return false;
    }

    pub fn hasImageAtlasEntry(self: *const WindowImageAtlasCache, atlas: PlatformAtlas, image: ImageSource) bool {
        if (image.frame_count == 0) return false;
        for (0..image.frame_count) |frame| if (!self.hasImageFrameAtlasEntry(atlas, image.id(), frame)) return false;
        return true;
    }
};

const testing = std.testing;
const g = @import("../geometry.zig");
const dims = a.deviceSize;

fn rect(x: f32, y: f32, w: f32, h: f32) g.Bounds(g.Pixels) {
    return .init(.init(g.px(x), g.px(y)), .init(g.px(w), g.px(h)));
}

const TestImage = struct {
    const sample: [16 * 16 * 4]u8 = @splat(255);
    lifetime: ImageLifetime,
    frames: usize = 1,
    extent: Size = dims(8, 8),
    svg: bool = false,
    raster_calls: ?*usize = null,
    fail_raster: bool = false,
    owned_pixels: ?Allocator = null,

    fn init() !TestImage {
        return .{ .lifetime = try .init(testing.allocator) };
    }

    fn deinit(self: *TestImage) void {
        self.lifetime.deinit();
    }

    fn source(self: *const TestImage) ImageSource {
        return .init(self);
    }

    pub fn frameCount(self: *const TestImage) usize {
        return self.frames;
    }

    pub fn hasSvg(self: *const TestImage) bool {
        return self.svg;
    }

    fn pixels(self: *const TestImage, size: Size) !a.AtlasData {
        if (self.owned_pixels) |allocator| {
            const bytes = try allocator.alloc(u8, a.AtlasTextureKind.polychrome.byteCount(size));
            @memset(bytes, 255);
            return .{ .size = size, .bytes = bytes, .owner = allocator };
        }
        // The headless backend accepts sizes independently of upload length.
        return .{ .size = size, .bytes = &sample };
    }

    pub fn frame(self: *const TestImage, index: usize) !a.AtlasData {
        try testing.expect(index < self.frames);
        return self.pixels(self.extent);
    }

    pub fn rasterizeForPaint(self: *const TestImage, size: Size) !a.AtlasData {
        if (self.raster_calls) |calls| calls.* += 1;
        if (self.fail_raster) return error.InvalidSvg;
        return self.pixels(size);
    }
};

const Window = struct {
    state: a.HeadlessAtlas,
    cache: WindowImageAtlasCache,
    records: PaintRecords,

    fn init(budget: usize) !Window {
        return .{
            .state = try .init(testing.allocator),
            .cache = .init(testing.allocator, budget),
            .records = .init(testing.allocator),
        };
    }

    fn deinit(self: *Window) void {
        self.records.deinit();
        self.cache.deinit();
        self.state.deinit();
    }

    fn atlas(self: *Window) PlatformAtlas {
        return self.state.platform();
    }

    fn paint(self: *Window, image: *const TestImage, index: usize, size: ?Size) !Tile {
        return (try self.cache.imageTileForPaint(image.source(), index, size, self.atlas(), &self.records)) orelse error.MissingTile;
    }

    fn finish(self: *Window) !void {
        try self.cache.finishFrame(self.atlas(), self.records.keys.items);
        self.records.clear();
    }

    fn has(self: *Window, image: *const TestImage, index: usize) bool {
        return self.cache.hasImageFrameAtlasEntry(self.atlas(), image.lifetime.id, index);
    }
};

test "large animated image evicts inactive frames and small animation keeps all frames" {
    for ([_]bool{ true, false }) |large| {
        var window = try Window.init(if (large) 2048 else 4096);
        defer window.deinit();
        var image = try TestImage.init();
        defer image.deinit();
        image.frames = 3;
        image.extent = if (large) dims(16, 16) else dims(4, 4);
        for (0..3) |index| {
            _ = try window.paint(&image, index, null);
            try window.finish();
            for (0..3) |check| try testing.expectEqual(if (large) check == index else check <= index, window.has(&image, check));
        }
        try testing.expectEqual(!large, window.cache.hasImageAtlasEntry(window.atlas(), image.source()));
        try testing.expectError(error.InvalidFrameIndex, window.paint(&image, 3, null));
        image.frames = 0;
        try testing.expect(!window.cache.hasImageAtlasEntry(window.atlas(), image.source()));
    }
}

test "inactive static images evict the least recently painted texture across counter wrap" {
    var window = try Window.init(1024);
    defer window.deinit();
    window.cache.frame_counter = std.math.maxInt(u64) - 1;
    var images: [3]TestImage = undefined;
    for (&images) |*image| {
        image.* = try TestImage.init();
        image.extent = dims(16, 16);
        _ = try window.paint(image, 0, null);
        try window.finish();
        try testing.expect(window.has(image, 0));
    }
    defer for (&images) |*image| image.deinit();
    try testing.expectEqual(1, window.cache.frame_counter);
    try testing.expect(!window.has(&images[0], 0) and window.has(&images[1], 0) and window.has(&images[2], 0));
}

test "dropping the last image owner reaps inactive entries and protects journal and replay keys" {
    var window = try Window.init(max_inactive_image_atlas_bytes);
    defer window.deinit();
    var image = try TestImage.init();
    var other = image.lifetime.clone();
    const id = image.lifetime.id;
    _ = try window.paint(&image, 0, null);
    const key = window.records.keys.items[0];
    try window.finish();
    try window.finish();
    image.deinit();
    window.cache.reapDroppedImages(window.atlas(), &.{}, &window.records);
    try testing.expect(window.cache.hasImageFrameAtlasEntry(window.atlas(), id, 0));
    other.deinit();
    window.cache.reapDroppedImages(window.atlas(), &.{key}, &window.records);
    try testing.expect(window.cache.hasImageFrameAtlasEntry(window.atlas(), id, 0));
    try window.records.pushPaintedImage(key);
    window.cache.reapDroppedImages(window.atlas(), &.{}, &window.records);
    try testing.expect(window.cache.hasImageFrameAtlasEntry(window.atlas(), id, 0));
    window.records.clear();
    window.cache.reapDroppedImages(window.atlas(), &.{}, &window.records);
    try testing.expect(!window.cache.hasImageFrameAtlasEntry(window.atlas(), id, 0));
    try testing.expectEqual(0, window.cache.live_images.count());
}

test "drop survives repaint and cached child replay, then evicts on the first inactive frame" {
    for ([_]bool{ false, true }) |replay| {
        var window = try Window.init(max_inactive_image_atlas_bytes);
        defer window.deinit();
        var image = try TestImage.init();
        defer image.deinit();
        image.frames = 2;
        _ = try window.paint(&image, 1, null);
        try window.finish();
        const tile = try window.paint(&image, 0, null);
        const key = window.records.keys.items[0];
        if (replay) {
            try window.finish();
            window.cache.dropImage(image.source(), window.atlas(), &.{key}, &window.records);
            try window.records.pushPaintedImage(key);
        } else {
            window.cache.dropImage(image.source(), window.atlas(), &.{}, &window.records);
            try window.finish();
            try testing.expectEqual(tile, try window.paint(&image, 0, null));
        }
        try testing.expect(!window.has(&image, 1));
        try window.finish();
        try testing.expect(window.has(&image, 0));
        try window.finish();
        try testing.expect(!window.has(&image, 0));
    }
}

test "empty source and a missing atlas tile produce no painted image or journal record" {
    var window = try Window.init(1024);
    defer window.deinit();
    var image = try TestImage.init();
    defer image.deinit();
    const key = a.AtlasKey{ .image = .{ .image_id = image.lifetime.id } };
    const empty = a.AtlasData{ .size = dims(0, 4), .bytes = &.{} };
    _ = try window.atlas().getOrInsertWith(key, .borrowed(&empty));
    const paint = painting.ImagePaint{ .bounds = rect(0, 0, 2, 2), .image_bounds = rect(0, 0, 4, 4) };
    try testing.expect(try window.cache.paintImage(image.source(), 0, paint, window.atlas(), &window.records) == null);
    window.atlas().remove(key);
    var table = window.atlas().vtable.*;
    table.get = struct {
        fn lookup(ptr: *anyopaque, k: a.AtlasKey, _: a.AtlasBuilder) anyerror!?Tile {
            const atlas: *a.HeadlessAtlas = @ptrCast(@alignCast(ptr));
            return atlas.getOrInsertWith(k, .none);
        }
    }.lookup;
    const lookup_only = PlatformAtlas{ .ptr = &window.state, .vtable = &table };
    try testing.expect(try window.cache.paintImage(image.source(), 0, paint, lookup_only, &window.records) == null);
    try testing.expectEqual(0, window.records.keys.items.len);
    try testing.expectEqual(0, window.cache.resident_tiles.count());
    const data = try image.frame(0);
    _ = try window.atlas().getOrInsertWith(key, .borrowed(&data));
    const sprite = (try window.cache.paintImage(image.source(), 0, paint, lookup_only, &window.records)).?;
    try testing.expectEqual(dims(4, 4), sprite.tile.bounds.size.toGeometry());
    try testing.expectEqual(1, window.records.keys.items.len);
}

test "fully clipped images and SVGs skip requests, recording and active retention" {
    var window = try Window.init(0);
    defer window.deinit();
    for ([_]bool{ false, true }) |svg| {
        var image = try TestImage.init();
        defer image.deinit();
        image.svg = svg;
        var calls: usize = 0;
        image.raster_calls = &calls;
        for ([_]f32{ 16, 12, 16, 20 }) |left| {
            const bounds = rect(left, 0, 8, 8);
            const paint = painting.ImagePaint{ .bounds = bounds, .image_bounds = bounds, .content_mask = rect(0, 0, 16, 16).scale(1) };
            const sprite = try window.cache.paintImage(image.source(), 0, paint, window.atlas(), &window.records);
            try testing.expectEqual(left < 16, sprite != null);
            try testing.expectEqual(@as(usize, @intFromBool(left < 16)), window.records.keys.items.len);
            try window.finish();
            try testing.expectEqual(left < 16, window.has(&image, 0));
        }
        try testing.expectEqual(@as(usize, @intFromBool(svg)), calls);
    }
}

test "exact SVG crop stays inside a fractional image edge and capped crop includes last texel" {
    var window = try Window.init(max_inactive_image_atlas_bytes);
    defer window.deinit();
    var image = try TestImage.init();
    defer image.deinit();
    image.svg = true;
    const Paint = painting.ImagePaint;
    for ([_]bool{ false, true }) |capped| {
        const full = if (capped) rect(-1, -9999, 2, 10000) else rect(0, 0, 10.8, 8);
        var paint = Paint{ .bounds = full, .image_bounds = full, .scale_factor = if (capped) 1 else 1.25 };
        const tile = (try window.cache.paintImage(image.source(), 0, paint, window.atlas(), &window.records)).?.tile;
        try testing.expectEqual(if (capped) dims(1, 8192) else dims(13, 10), tile.bounds.size.toGeometry());
        paint.bounds = if (capped) rect(0, 0, 1, 1) else rect(2.1, 0, 20, 8);
        const crop = (try window.cache.paintImage(image.source(), 0, paint, window.atlas(), &window.records)).?;
        try testing.expectEqual(tile.bounds.bottomRight(), crop.tile.bounds.bottomRight());
        try testing.expectEqual(if (capped) dims(1, 1) else dims(10, 10), crop.tile.bounds.size.toGeometry());
        try testing.expectEqual(if (capped) @as(f32, 0) else 3, crop.bounds.origin.x.value);
        try testing.expectEqual(crop.bounds.size.map(a.DevicePixels.from), crop.tile.bounds.size.toGeometry());
    }
}

test "equivalent capped SVG sizes share one raster and drop releases all unprotected sizes" {
    var window = try Window.init(max_inactive_image_atlas_bytes);
    defer window.deinit();
    var image = try TestImage.init();
    defer image.deinit();
    var calls: usize = 0;
    image.svg = true;
    image.raster_calls = &calls;
    for ([_][3]Size{
        .{ dims(5120, 5120), dims(6144, 6144), dims(4096, 4096) },
        .{ dims(1, 10000), dims(1, 12000), dims(1, 8192) },
    }) |sizes| {
        const first = try window.paint(&image, 0, sizes[0]);
        const next = try window.paint(&image, 0, sizes[1]);
        try testing.expectEqual(first, next);
        try testing.expectEqual(sizes[2], next.bounds.size.toGeometry());
        try testing.expectEqual(image.lifetime.id, window.records.keys.items[0].frameId().image_id);
    }
    try testing.expectEqual(2, calls);
    try testing.expect(window.cache.hasImageAtlasEntry(window.atlas(), image.source()));
    const key = window.records.keys.items[0];
    window.records.clear();
    window.cache.dropImage(image.source(), window.atlas(), &.{key}, &window.records);
    try testing.expectEqual(1, window.cache.resident_tiles.count());
    try testing.expectEqual(1, window.state.tiles_by_key.count());
    try window.cache.finishFrame(window.atlas(), &.{key});
    try testing.expect(window.has(&image, 0));
    try window.finish();
    try testing.expect(!window.has(&image, 0));
}

const LimitedBackend = struct {
    backing: a.HeadlessAtlasBackend,
    uploads: usize = 0,
    reject_next: bool = false,
    limit: a.DevicePixels = .init(32),

    pub fn init(allocator: Allocator) LimitedBackend {
        return .{ .backing = .init(allocator) };
    }
    pub fn deinit(self: *LimitedBackend) void {
        self.backing.deinit();
    }
    pub fn maxTextureDimension(self: *const LimitedBackend) a.DevicePixels {
        return self.limit;
    }
    pub fn insert(self: *LimitedBackend, kind: a.AtlasTextureKind, is_image: bool, size: Size, bytes: []const u8) !Tile {
        self.uploads += 1;
        if (self.reject_next) {
            self.reject_next = false;
            return error.UploadRejected;
        }
        if (@max(size.width.value, size.height.value) > self.limit.value) return error.TextureTooLarge;
        return self.backing.insert(kind, is_image, size, bytes);
    }
    pub fn remove(self: *LimitedBackend, tile: Tile) void {
        self.backing.remove(tile);
    }
    pub fn reset(self: *LimitedBackend) void {
        self.backing.reset();
    }
    pub fn textureBytes(self: *const LimitedBackend, id: a.AtlasTextureId) usize {
        return self.backing.textureBytes(id);
    }
};

test "SVG image respects device limits and retries lost or rejected uploads after frame fallback" {
    var state = try a.AtlasState(LimitedBackend).init(testing.allocator);
    defer state.deinit();
    const atlas = state.platform();
    var cache = WindowImageAtlasCache.init(testing.allocator, max_inactive_image_atlas_bytes);
    defer cache.deinit();
    var records = PaintRecords.init(testing.allocator);
    defer records.deinit();
    var image = try TestImage.init();
    defer image.deinit();
    image.svg = true;
    image.extent = dims(16, 16);
    var calls: usize = 0;
    image.raster_calls = &calls;
    for ([_]f32{ 80, 80, 100 }) |width| {
        const full = rect(0, 0, width, width / 2);
        const sprite = (try cache.paintImage(image.source(), 0, .{ .bounds = full, .image_bounds = full }, atlas, &records)).?;
        try testing.expectEqual(dims(32, 16), sprite.tile.bounds.size.toGeometry());
        try testing.expectEqual(full.scale(1).size, sprite.bounds.size);
        try cache.finishFrame(atlas, records.keys.items);
        records.clear();
    }
    try testing.expectEqual(1, state.backend.uploads);
    try testing.expectEqual(1, calls);
    state.handleDeviceLost();
    state.backend.reject_next = true;
    const fallback = (try cache.imageTileForPaint(image.source(), 0, dims(80, 40), atlas, &records)).?;
    try testing.expectEqual(dims(16, 16), fallback.bounds.size.toGeometry());
    try testing.expectEqual(1, cache.resident_tiles.count());
    const retry = (try cache.imageTileForPaint(image.source(), 0, dims(80, 40), atlas, &records)).?;
    try testing.expectEqual(dims(32, 16), retry.bounds.size.toGeometry());
    try testing.expectEqual(3, calls);
    image.fail_raster = true;
    try testing.expectEqual(fallback, (try cache.imageTileForPaint(image.source(), 0, dims(12, 24), atlas, &records)).?);
    state.handleDeviceLost();
    cache.handleDeviceLost();
    try testing.expectEqual(0, cache.live_images.count());
    try testing.expectEqual(0, cache.resident_tiles.count());
}

test "monochrome portrait respects atlas limit and uses intrinsic dimensions on cache hits" {
    var state = try a.AtlasState(LimitedBackend).init(testing.allocator);
    defer state.deinit();
    state.backend.limit = .init(64);
    const atlas = state.platform();
    const snapped = painting.snapBounds(rect(0, 20, 30, 30), 1);
    const key = a.RenderSvgParams{ .path = "portrait", .size = painting.svgMaskSize(snapped) };
    const intrinsic = g.Size(f32).init(1, 3);
    const size = painting.svgMaskRasterSize(key.size, intrinsic, atlas.maxTextureDimension());
    try testing.expectEqual(dims(21, 64), size);
    const mask = a.SvgAlphaMask{ .size = size, .bytes = &.{}, .intrinsic_size = intrinsic };
    for (0..2) |_| {
        const entry = (try atlas.getOrInsertSvgWith(key, .borrowed(&mask))).?;
        const displayed = painting.svgMaskBounds(snapped, entry.svg_size.?);
        try testing.expectEqual(rect(0, -10, 30, 90).scale(1), displayed);
        try testing.expectEqual(size, entry.tile.bounds.size.toGeometry());
    }
    try testing.expectEqual(1, state.backend.uploads);
    atlas.remove(.{ .svg = key });
    _ = try atlas.getOrInsertSvgWith(key, .borrowed(&mask));
    try testing.expectEqual(2, state.backend.uploads);
}

fn fixedBytes(_: *anyopaque, _: a.AtlasTextureId) usize {
    return 4 * 1024 * 1024;
}

test "inactive budget accounts for retained texture bytes, falling back on unknown byte count" {
    const physical = 4 * 1024 * 1024;
    var window = try Window.init(physical);
    defer window.deinit();
    var table = window.atlas().vtable.*;
    table.texture_bytes = fixedBytes;
    const atlas = PlatformAtlas{ .ptr = &window.state, .vtable = &table };
    var first = try TestImage.init();
    defer first.deinit();
    var second = try TestImage.init();
    defer second.deinit();
    for ([_]*TestImage{ &first, &second }) |image| {
        _ = try window.cache.imageTileForPaint(image.source(), 0, null, atlas, &window.records);
        try window.cache.finishFrame(atlas, window.records.keys.items);
        window.records.clear();
    }
    try testing.expect(window.has(&first, 0) and window.has(&second, 0));
    try window.cache.finishFrame(atlas, &.{});
    try testing.expect(!window.has(&first, 0) and window.has(&second, 0));
    table.texture_bytes = struct {
        fn unknown(_: *anyopaque, _: a.AtlasTextureId) usize {
            return 0;
        }
    }.unknown;
    window.cache.setMaxInactiveImageAtlasBytes(8 * 8 * 4 - 1);
    try window.cache.finishFrame(atlas, &.{});
    try testing.expect(!window.has(&second, 0));
}

test "large animated frames charge the whole texture only above the 512 pixel threshold" {
    for ([_]i32{ 512, 513 }) |width| {
        var window = try Window.init(4 * 1024 * 1024);
        defer window.deinit();
        var table = window.atlas().vtable.*;
        table.texture_bytes = fixedBytes;
        const atlas = PlatformAtlas{ .ptr = &window.state, .vtable = &table };
        var image = try TestImage.init();
        defer image.deinit();
        image.extent = dims(width, 1);
        image.frames = 2;
        _ = try window.cache.imageTileForPaint(image.source(), 0, null, atlas, &window.records);
        try window.cache.finishFrame(atlas, window.records.keys.items);
        try testing.expect(window.has(&image, 0));
        try window.cache.finishFrame(atlas, &.{});
        try testing.expectEqual(width == 512, window.has(&image, 0));
    }
}

test "a partially active packed page charges only inactive pixels and never evicts active keys" {
    var atlas = try a.PackedAtlas.init(testing.allocator);
    defer atlas.deinit();
    atlas.backend.max_dimension = .init(32);
    var cache = WindowImageAtlasCache.init(testing.allocator, 8 * 8 * 4);
    defer cache.deinit();
    var records = PaintRecords.init(testing.allocator);
    defer records.deinit();
    var first = try TestImage.init();
    defer first.deinit();
    var second = try TestImage.init();
    defer second.deinit();
    const one = (try cache.imageTileForPaint(first.source(), 0, null, atlas.platform(), &records)).?;
    const two = (try cache.imageTileForPaint(second.source(), 0, null, atlas.platform(), &records)).?;
    try testing.expectEqual(one.texture_id, two.texture_id);
    try cache.finishFrame(atlas.platform(), records.keys.items);
    try cache.finishFrame(atlas.platform(), records.keys.items[1..]);
    try testing.expect(atlas.backend.isTileLive(one) and atlas.backend.isTileLive(two));
    cache.setMaxInactiveImageAtlasBytes(255);
    try cache.finishFrame(atlas.platform(), records.keys.items[1..]);
    try testing.expect(!atlas.backend.isTileLive(one) and atlas.backend.isTileLive(two));
    try cache.finishFrame(atlas.platform(), &.{});
    try testing.expectEqual(0, atlas.backend.allocated);
}

fn exercisePaintFailures(allocator: Allocator) !void {
    var state = try a.HeadlessAtlas.init(allocator);
    defer state.deinit();
    const atlas = state.platform();
    var cache = WindowImageAtlasCache.init(allocator, 10);
    defer cache.deinit();
    var records = PaintRecords.init(allocator);
    defer records.deinit();
    var image = TestImage{ .lifetime = try .init(allocator), .svg = true, .owned_pixels = allocator };
    defer image.deinit();
    for (0..12) |index| {
        const size: ?Size = if (index == 0) null else dims(@intCast(index), 3);
        const before = state.tiles_by_key.count();
        _ = cache.imageTileForPaint(image.source(), 0, size, atlas, &records) catch |err| {
            try testing.expectEqual(before, state.tiles_by_key.count());
            try testing.expectEqual(before, cache.resident_tiles.count());
            try testing.expectEqual(before, records.keys.items.len);
            return err;
        };
    }
    cache.finishFrame(atlas, records.keys.items) catch |err| {
        try testing.expectEqual(0, cache.frame_counter);
        try testing.expectEqual(12, cache.resident_tiles.count());
        return err;
    };
    try cache.finishFrame(atlas, &.{});
    try testing.expectEqual(0, cache.resident_tiles.count());
    try testing.expectEqual(0, state.tiles_by_key.count());
}

test "paint failures roll back fresh uploads and leave the frame retryable" {
    try testing.checkAllAllocationFailures(testing.allocator, exercisePaintFailures, .{});
}

test "plain image adapter needs no SVG methods and dead ownership is reaped on frame completion" {
    const PlainImage = struct {
        lifetime: ImageLifetime,
        pub fn frameCount(_: *const @This()) usize {
            return 1;
        }
        pub fn frame(_: *const @This(), _: usize) !a.AtlasData {
            return .{ .size = dims(1, 1), .bytes = &.{ 1, 2, 3, 4 } };
        }
    };
    var window = try Window.init(max_inactive_image_atlas_bytes);
    defer window.deinit();
    var image = PlainImage{ .lifetime = try .init(testing.allocator) };
    const id = image.lifetime.id;
    {
        defer image.lifetime.deinit();
        const source = ImageSource.init(&image);
        try testing.expect(!source.hasSvg());
        _ = try window.cache.imageTileForPaint(source, 0, null, window.atlas(), &window.records);
    }
    try window.finish();
    try testing.expect(window.cache.hasAtlasKey(window.atlas(), .{ .image = .{ .image_id = id } }));
    try window.finish();
    try testing.expect(!window.cache.hasImageFrameAtlasEntry(window.atlas(), id, 0));
    try testing.expectEqual(0, window.cache.live_images.count());
}

test "randomized frame replay, drops and inactive LRU match an independent reference model" {
    const capacity = 5;
    var window = try Window.init(capacity * 8 * 8 * 4);
    defer window.deinit();
    var images: [24]TestImage = undefined;
    var initialized: usize = 0;
    defer for (images[0..initialized]) |*image| image.deinit();
    for (&images) |*image| {
        image.* = try TestImage.init();
        initialized += 1;
    }
    var last_use: [images.len]usize = @splat(0);
    var drop: [images.len]bool = @splat(false);
    var rng = std.Random.DefaultPrng.init(0x6a86f42e);
    const random = rng.random();
    for (1..1501) |frame| {
        const active = random.uintLessThan(usize, images.len);
        if (last_use[active] != 0 and random.boolean()) {
            try window.records.pushPaintedImage(.{ .frame = .{ .image_id = images[active].lifetime.id } });
        } else _ = try window.paint(&images[active], 0, null);
        last_use[active] = frame;
        if (random.uintLessThan(u8, 4) == 0) {
            const target = if (random.boolean()) active else random.uintLessThan(usize, images.len);
            window.cache.dropImage(images[target].source(), window.atlas(), &.{}, &window.records);
            if (target == active) drop[target] = true else last_use[target] = 0;
        }
        var oldest = active;
        var inactive_count: usize = 0;
        for (&last_use, 0..) |*last, index| {
            if (index == active) continue;
            if (drop[index]) last.* = 0;
            drop[index] = false;
            if (last.* != 0) {
                inactive_count += 1;
                if (last.* < last_use[oldest]) oldest = index;
            }
        }
        if (inactive_count > capacity) last_use[oldest] = 0;
        try window.finish();
        for (&images, last_use) |*image, last| try testing.expectEqual(last != 0, window.has(image, 0));
    }
}
