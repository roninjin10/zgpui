//! Zig rewrite under Apache-2.0 of crates/gpui/src/platform.rs (atlas types,
//! cache, backend, invalidation and tests) and platform/headless.rs (shared
//! per-window atlas) in zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const a = @import("../atlas.zig");
const g = @import("../geometry.zig");
const Allocator = std.mem.Allocator;
const Key = a.AtlasKey;
const Tile = a.AtlasTile;
const Entry = a.AtlasEntry;
const TextureId = a.AtlasTextureId;
const Kind = a.AtlasTextureKind;
const Size = a.DeviceSize;
const DP = a.DevicePixels;

/// A builder transfers owned bytes by setting owner. Borrowed bytes must
/// remain valid through backend.insert, including after the builder returns.
pub const AtlasData = struct {
    size: Size,
    bytes: []const u8,
    owner: ?Allocator = null,

    pub fn deinit(self: AtlasData) void {
        if (self.owner) |allocator| allocator.free(self.bytes);
    }
};

pub const SvgAlphaMask = struct {
    intrinsic_size: g.Size(f32),
    size: Size,
    bytes: []const u8,
    owner: ?Allocator = null,

    /// Transfer the mask's ownership into an ordinary pixel buffer.
    pub fn data(self: SvgAlphaMask) AtlasData {
        return .{ .size = self.size, .bytes = self.bytes, .owner = self.owner };
    }

    pub fn deinit(self: SvgAlphaMask) void {
        self.data().deinit();
    }
};

/// Synchronous, borrowed closure. Only a cache miss invokes the function.
/// A null result leaves the key vacant and errors are returned to the caller.
fn Builder(comptime Output: type) type {
    return struct {
        const Self = @This();
        context: ?*anyopaque = null,
        callback: ?*const fn (*anyopaque) anyerror!?Output = null,

        pub const none: Self = .{};

        pub fn init(context: anytype, comptime callback: anytype) Self {
            const Adapter = struct {
                fn run(ptr: *anyopaque) anyerror!?Output {
                    const typed: @TypeOf(context) = @ptrCast(@alignCast(ptr));
                    return callback(typed);
                }
            };
            return .{ .context = @ptrCast(@constCast(context)), .callback = Adapter.run };
        }

        /// For an already available raster. Its storage stays with the caller,
        /// on both hits and misses.
        pub fn borrowed(raster: *const Output) Self {
            return init(raster, struct {
                fn run(src: *const Output) !?Output {
                    var result = src.*;
                    result.owner = null;
                    return result;
                }
            }.run);
        }

        pub fn build(self: Self) anyerror!?Output {
            return (self.callback orelse return null)(self.context.?);
        }
    };
}

pub const AtlasBuilder = Builder(AtlasData);
pub const SvgBuilder = Builder(SvgAlphaMask);

pub const AtlasPredicate = struct {
    context: *anyopaque,
    callback: *const fn (*anyopaque, Key) bool,

    pub fn init(context: anytype, comptime callback: anytype) AtlasPredicate {
        const Adapter = struct {
            fn run(ptr: *anyopaque, key: Key) bool {
                const typed: @TypeOf(context) = @ptrCast(@alignCast(ptr));
                return callback(typed, key);
            }
        };
        return .{ .context = @ptrCast(@constCast(context)), .callback = Adapter.run };
    }

    pub fn matches(self: AtlasPredicate, key: Key) bool {
        return self.callback(self.context, key);
    }
};

/// A borrowed type-erased platform atlas, usable by a window or renderer.
/// Keep the concrete object at a stable address while this interface is live.
/// Builders and removal predicates may not re-enter that object.
pub const PlatformAtlas = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        get: *const fn (*anyopaque, Key, AtlasBuilder) anyerror!?Tile,
        svg: ?*const fn (*anyopaque, a.RenderSvgParams, SvgBuilder) anyerror!?Entry = null,
        remove: *const fn (*anyopaque, Key) void,
        remove_where: *const fn (*anyopaque, AtlasPredicate) void,
        texture_bytes: *const fn (*anyopaque, TextureId) usize,
        take_invalidated: *const fn (*anyopaque) bool,
        max_dimension: ?*const fn (*anyopaque) DP = null,
        contains: ?*const fn (*anyopaque, Key) bool = null,
    };

    pub fn init(object: anytype) PlatformAtlas {
        const T = @TypeOf(object.*);
        const Adapter = struct {
            fn cast(ptr: *anyopaque) *T {
                return @ptrCast(@alignCast(ptr));
            }
            fn get(ptr: *anyopaque, key: Key, builder: AtlasBuilder) anyerror!?Tile {
                return cast(ptr).getOrInsertWith(key, builder);
            }
            fn svg(ptr: *anyopaque, key: a.RenderSvgParams, builder: SvgBuilder) anyerror!?Entry {
                return cast(ptr).getOrInsertSvgWith(key, builder);
            }
            fn remove(ptr: *anyopaque, key: Key) void {
                cast(ptr).remove(key);
            }
            fn removeWhere(ptr: *anyopaque, predicate: AtlasPredicate) void {
                cast(ptr).removeWhere(predicate);
            }
            fn textureBytes(ptr: *anyopaque, id: TextureId) usize {
                return cast(ptr).textureBytes(id);
            }
            fn takeInvalidated(ptr: *anyopaque) bool {
                return cast(ptr).takeGlyphsInvalidated();
            }
            fn maxDimension(ptr: *anyopaque) DP {
                return cast(ptr).maxTextureDimension();
            }
            fn contains(ptr: *anyopaque, key: Key) bool {
                return cast(ptr).contains(key);
            }

            const table: VTable = .{
                .get = get,
                .svg = if (@hasDecl(T, "getOrInsertSvgWith")) svg else null,
                .remove = @This().remove,
                .remove_where = @This().removeWhere,
                .texture_bytes = @This().textureBytes,
                .take_invalidated = takeInvalidated,
                .max_dimension = if (@hasDecl(T, "maxTextureDimension")) maxDimension else null,
                .contains = if (@hasDecl(T, "contains")) @This().contains else null,
            };
        };
        return .{ .ptr = object, .vtable = &Adapter.table };
    }

    pub fn maxTextureDimension(self: PlatformAtlas) DP {
        return if (self.vtable.max_dimension) |get| get(self.ptr) else DP.MAX;
    }

    pub fn getOrInsertWith(self: PlatformAtlas, key: Key, builder: AtlasBuilder) !?Tile {
        return self.vtable.get(self.ptr, key, builder);
    }

    /// An implementation without an SVG-specific cache supplies dimensions
    /// only on a miss. A caller can read the document dimensions on a hit.
    pub fn getOrInsertSvgWith(self: PlatformAtlas, key: a.RenderSvgParams, builder: SvgBuilder) !?Entry {
        if (self.vtable.svg) |get| return get(self.ptr, key, builder);
        const Fallback = struct {
            builder: SvgBuilder,
            intrinsic: ?g.Size(f32) = null,

            fn build(ctx: *@This()) !?AtlasData {
                const mask = try ctx.builder.build() orelse return null;
                ctx.intrinsic = mask.intrinsic_size;
                return mask.data();
            }
        };
        var ctx = Fallback{ .builder = builder };
        const tile = try self.getOrInsertWith(.{ .svg = key }, .init(&ctx, Fallback.build)) orelse return null;
        return .{ .tile = tile, .svg_size = ctx.intrinsic };
    }

    pub fn remove(self: PlatformAtlas, key: Key) void {
        self.vtable.remove(self.ptr, key);
    }

    pub fn removeWhere(self: PlatformAtlas, predicate: AtlasPredicate) void {
        self.vtable.remove_where(self.ptr, predicate);
    }

    pub fn textureBytes(self: PlatformAtlas, id: TextureId) usize {
        return self.vtable.texture_bytes(self.ptr, id);
    }

    pub fn takeGlyphsInvalidated(self: PlatformAtlas) bool {
        return self.vtable.take_invalidated(self.ptr);
    }

    pub fn contains(self: PlatformAtlas, key: Key) bool {
        return if (self.vtable.contains) |has| has(self.ptr, key) else false;
    }

    /// Call on a scale-factor change. Raster images remain valid.
    pub fn removeStaleForScale(self: PlatformAtlas, scale_factor: f32) void {
        self.removeWhere(.init(&scale_factor, struct {
            fn stale(scale: *const f32, key: Key) bool {
                return switch (key) {
                    .glyph => |p| p.scale_factor != scale.*,
                    .svg => true,
                    .image => false,
                };
            }
        }.stale));
    }
};

/// The renderer-thread flag can outlive its atlas. Each clone owns one
/// reference, while take consumes the pending event for all observers.
pub const AtlasInvalidationFlag = struct {
    const Shared = struct {
        allocator: Allocator,
        refs: usize = 1,
        marked: bool = false,
    };
    shared: *Shared,

    pub fn init(allocator: Allocator) !AtlasInvalidationFlag {
        const shared = try allocator.create(Shared);
        shared.* = .{ .allocator = allocator };
        return .{ .shared = shared };
    }

    pub fn clone(self: AtlasInvalidationFlag) AtlasInvalidationFlag {
        self.shared.refs += 1;
        return self;
    }

    pub fn deinit(self: *AtlasInvalidationFlag) void {
        self.shared.refs -= 1;
        if (self.shared.refs == 0) self.shared.allocator.destroy(self.shared);
        self.* = undefined;
    }

    pub fn mark(self: AtlasInvalidationFlag) void {
        self.shared.marked = true;
    }

    pub fn take(self: AtlasInvalidationFlag) bool {
        const marked = self.shared.marked;
        self.shared.marked = false;
        return marked;
    }
};

const KeyContext = struct {
    pub inline fn hash(_: KeyContext, key: Key) u32 {
        // The size is fixed-width. Use it as the seed so a path lookup
        // needs one contiguous hash, even for a short icon name.
        return switch (key) {
            .svg => |p| blk: {
                const width: u32 = @bitCast(p.size.width.value);
                const height: u32 = @bitCast(p.size.height.value);
                const seed = (@as(u64, width) << 32) | height;
                break :blk @truncate(std.hash.Wyhash.hash(seed, p.path));
            },
            // Image IDs and animation frames are typically consecutive.
            // Each odd multiplier permutes the low bits for a fixed value
            // of the other component. Full-width equality stays authoritative.
            .image => |p| blk: {
                const id: u64 = @backingInt(p.image_id);
                const frame: u64 = p.frame_index;
                const mixed = id *% 0x9e3779b9 +% frame *% 0x85ebca6b;
                break :blk @truncate(mixed +% (id >> 32) *% 0xc2b2ae35 +% (frame >> 32) *% 0x27d4eb2f);
            },
            .glyph => |p| @truncate(p.hash()),
        };
    }
    pub fn eql(_: KeyContext, lhs: Key, rhs: Key, _: usize) bool {
        return lhs.eql(rhs);
    }
};

const hint_count = 1024;

const Digest = struct {
    value: u32,

    inline fn bucket(self: Digest) usize {
        return self.value & (hint_count - 1);
    }

    pub inline fn hash(self: Digest, _: Key) u32 {
        return self.value;
    }
    pub inline fn eql(_: Digest, lhs: Key, rhs: Key, _: usize) bool {
        return lhs.eql(rhs);
    }
};

// Store short path bytes in reusable blocks. A live path is immutable
// and never points into the relocatable hash table. Only the free blocks
// are linked. The free list retains at most 6 KiB per atlas.
const Paths = struct {
    const Block = extern union { path: [48]u8, next: ?*Block };
    const limit = 128;
    head: ?*Block = null,
    count: usize = 0,

    fn copy(self: *Paths, allocator: Allocator, input: []const u8) ![]const u8 {
        if (input.len == 0 or input.len > @sizeOf(Block)) return allocator.dupe(u8, input);
        const block = if (self.head) |first| blk: {
            self.head = first.next;
            self.count -= 1;
            break :blk first;
        } else try allocator.create(Block);
        // As with SVG key equality, use bounded head and tail words.
        // Overlap writes identical bytes. Neither copy reads past input.
        inline for (.{ 8, 16, 32, 4, 2, 1 }) |width| {
            if (input.len -% width <= width) {
                const last = input.len - width;
                @memcpy(block.path[0..width], input[0..width]);
                @memcpy(block.path[last..][0..width], input[last..][0..width]);
                return block.path[0..input.len];
            }
        }
        unreachable;
    }

    fn release(self: *Paths, allocator: Allocator, path: []const u8) void {
        if (path.len == 0 or path.len > @sizeOf(Block)) return allocator.free(path);
        const block: *Block = @ptrCast(@alignCast(@constCast(path.ptr)));
        if (self.count == limit) return allocator.destroy(block);
        block.next = self.head;
        self.head = block;
        self.count += 1;
    }

    fn clear(self: *Paths, allocator: Allocator) void {
        while (self.head) |block| {
            self.head = block.next;
            allocator.destroy(block);
        }
        self.count = 0;
    }
};

/// Compile-time backend protocol. insert consumes pixels synchronously and
/// must roll back on failure. remove must be infallible and release one tile.
/// Optional methods are init(allocator), deinit(), reset() and maxTextureDimension().
/// Implement isTileLive(tile) if storage can be evicted independently.
/// Backends issuing strictly increasing tile IDs may also expose
/// highestRetiredId(). Every original insertion with an ID above this
/// bound must still be live, including after independent resets.
pub fn AtlasBackend(comptime T: type) type {
    inline for (.{ "insert", "remove", "textureBytes" }) |name| {
        if (!@hasDecl(T, name)) @compileError(@typeName(T) ++ " must implement " ++ name);
    }
    return T;
}

/// Generic owning cache. Atlas keys and the backing store are committed
/// together, with no fallible work after a successful backend insertion.
pub fn AtlasState(comptime Backend: type) type {
    return struct {
        const Self = @This();
        allocator: Allocator,
        tiles_by_key: std.array_hash_map.Custom(Key, Entry, KeyContext, true) = .empty,
        paths: Paths = .{},
        // Hints are indices, never borrowed keys or pointers. A swap-remove
        // can stale any slot. Recheck bounds, the full key and tile liveness.
        recent: [hint_count]u16 = @splat(0),
        // Count keys by low hash bits. A zero rules out any matching key
        // without reading the table. Saturated counts stay conservative
        // until clear. Swap removal changes indices but never the sums.
        population: [hint_count]u8 = @splat(0),
        // Repainting often follows insertion order, or repeats one tile.
        // A cursor is only an index hint, never proof of identity or life.
        previous: usize = std.math.maxInt(usize),
        cursor: usize = 0,
        glyphs_invalidated: AtlasInvalidationFlag,
        backend: AtlasBackend(Backend),
        busy: bool = false,

        pub fn init(allocator: Allocator) !Self {
            const flag = try AtlasInvalidationFlag.init(allocator);
            return .{ .allocator = allocator, .glyphs_invalidated = flag, .backend = Backend.init(allocator) };
        }

        /// Takes ownership of backend only on success.
        pub fn initWithBackend(allocator: Allocator, backend: Backend) !Self {
            return .{ .allocator = allocator, .glyphs_invalidated = try .init(allocator), .backend = backend };
        }

        pub fn deinit(self: *Self) void {
            self.enter();
            for (self.tiles_by_key.keys()) |key| self.releaseKey(key);
            self.paths.clear(self.allocator);
            if (@hasDecl(Backend, "deinit")) {
                self.backend.deinit();
            } else {
                for (self.tiles_by_key.values()) |entry| self.backend.remove(entry.tile);
            }
            self.tiles_by_key.deinit(self.allocator);
            self.glyphs_invalidated.deinit();
            self.* = undefined;
        }

        pub fn platform(self: *Self) PlatformAtlas {
            return .init(self);
        }

        pub fn glyphsInvalidatedFlag(self: *const Self) AtlasInvalidationFlag {
            return self.glyphs_invalidated.clone();
        }

        pub fn takeGlyphsInvalidated(self: *Self) bool {
            return self.glyphs_invalidated.take();
        }

        fn enter(self: *Self) void {
            if (self.busy) @panic("cannot re-enter a borrowed atlas");
            self.busy = true;
        }

        fn releaseKey(self: *Self, key: Key) void {
            if (key == .svg) self.paths.release(self.allocator, key.svg.path);
        }

        pub fn contains(self: *const Self, key: Key) bool {
            if (self.busy) @panic("cannot re-enter a borrowed atlas");
            const entry = self.tiles_by_key.get(key) orelse return false;
            return self.live(entry.tile);
        }

        // Only for unmodified tiles returned by this backend. Draw-time
        // validation of caller-provided IDs and cropped bounds is separate.
        inline fn live(self: *const Self, tile: Tile) bool {
            if (@hasDecl(Backend, "highestRetiredId") and tile.tile_id.value > self.backend.highestRetiredId()) return true;
            return !@hasDecl(Backend, "isTileLive") or self.backend.isTileLive(tile);
        }

        pub fn maxTextureDimension(self: *const Self) DP {
            return if (@hasDecl(Backend, "maxTextureDimension")) self.backend.maxTextureDimension() else DP.MAX;
        }

        pub fn textureBytes(self: *const Self, id: TextureId) usize {
            if (self.busy) @panic("cannot re-enter a borrowed atlas");
            return self.backend.textureBytes(id);
        }

        /// Release the entire backend in one operation, without per-tile removes.
        pub fn clear(self: *Self, reset_backend: anytype) void {
            self.enter();
            defer self.busy = false;
            for (self.tiles_by_key.keys()) |key| self.releaseKey(key);
            self.paths.clear(self.allocator);
            self.tiles_by_key.clearRetainingCapacity();
            @memset(&self.population, 0);
            reset_backend(&self.backend);
            self.glyphs_invalidated.mark();
        }

        /// A reset must preserve identity counters across device replacement.
        pub fn handleDeviceLost(self: *Self) void {
            self.clear(Backend.reset);
        }

        pub fn getOrInsertWith(self: *Self, key: Key, builder: AtlasBuilder) !?Tile {
            const entry = try self.getOrInsertEntry(key, builder) orelse return null;
            return entry.tile;
        }

        pub fn getOrInsertSvgWith(self: *Self, key: a.RenderSvgParams, builder: SvgBuilder) !?Entry {
            const entry = try self.getOrInsertEntry(.{ .svg = key }, builder) orelse return null;
            return entry.*;
        }

        inline fn remember(self: *Self, index: usize) void {
            self.cursor = if (index == self.previous) index else index + 1;
            self.previous = index;
        }

        const borrowed_hits = @hasDecl(Backend, "borrowed_hits") and Backend.borrowed_hits;

        // Only a fully validated, callback-free hit can bypass the regular
        // adapter. Reentrancy and potentially retired IDs take the usual path.
        inline fn residentEntry(self: *Self, key: Key) ?*const Entry {
            if (self.busy) return null;
            const index = self.cursor;
            const map = &self.tiles_by_key;
            if (index >= map.count()) return null;
            const entry = &map.values()[index];
            if (entry.tile.tile_id.value <= self.backend.highestRetiredId()) return null;
            if (!@call(.always_inline, Key.eql, .{ key, map.keys()[index] })) return null;
            self.remember(index);
            return entry;
        }

        // The public wrappers copy the requested value immediately. No
        // borrowed map slot survives another cache operation.
        inline fn getOrInsertEntry(self: *Self, key: Key, builder: anytype) !?*const Entry {
            if (comptime borrowed_hits) {
                // Keep the miss on this same adapter call. The full lookup
                // below still checks retirement and all non-cursor keys.
                if (self.residentEntry(key)) |entry| return entry;
                self.enter();
                defer self.busy = false;
                return self.lookupOrBuild(key, builder);
            }
            self.enter();
            defer self.busy = false;
            const map = &self.tiles_by_key;
            const index = self.cursor;
            if (index < map.count() and @call(.always_inline, Key.eql, .{ key, map.keys()[index] })) {
                const cached = &map.values()[index];
                if (self.live(cached.tile)) {
                    self.remember(index);
                    return cached;
                }
            }
            return self.lookupOrBuild(key, builder);
        }

        noinline fn lookupOrBuild(self: *Self, key: Key, builder: anytype) !?*const Entry {
            const digest = Digest{ .value = KeyContext.hash(.{}, key) };
            const bucket = digest.bucket();
            const map = &self.tiles_by_key;
            const owned_key = snapshot: {
                if (self.population[bucket] != 0) {
                    const i = self.recent[bucket];
                    const hit = i < map.count() and key.eql(map.keys()[i]);
                    const found = if (hit) @as(?usize, i) else map.getIndexAdapted(key, digest);
                    if (found) |index| {
                        const cached = &map.values()[index];
                        if (self.live(cached.tile)) {
                            if (!hit) self.recent[bucket] = @truncate(index);
                            self.remember(index);
                            return cached;
                        }
                        // Reuse the immutable key on independent eviction.
                        // A borrowed path may itself point into this entry.
                        break :snapshot self.detach(index, bucket);
                    }
                }
                // A builder may overwrite its input. Snapshot before calling
                // out, without publishing an uninitialized entry in the map.
                if (key != .svg) break :snapshot key;
                break :snapshot Key{ .svg = .{
                    .size = key.svg.size,
                    .path = try self.paths.copy(self.allocator, key.svg.path),
                } };
            };
            errdefer self.releaseKey(owned_key);
            const result = try builder.build() orelse {
                self.releaseKey(owned_key);
                return null;
            };
            const is_mask = @TypeOf(builder) == SvgBuilder;
            const data = if (is_mask) result.data() else result;
            defer data.deinit();
            try map.ensureUnusedCapacity(self.allocator, 1);
            const tile = try self.backend.insert(owned_key.textureKind(), owned_key == .image, data.size, data.bytes);
            const fresh = map.getOrPutAssumeCapacityAdapted(owned_key, digest);
            std.debug.assert(!fresh.found_existing);
            fresh.key_ptr.* = owned_key;
            fresh.value_ptr.* = .{ .tile = tile, .svg_size = if (is_mask) result.intrinsic_size else null };
            self.population[bucket] +|= 1;
            self.recent[bucket] = @truncate(fresh.index);
            self.remember(fresh.index);
            return fresh.value_ptr;
        }

        // Transfer ownership of the removed key. Rebuilds keep its SVG
        // storage, while explicit eviction releases it immediately.
        fn detach(self: *Self, index: usize, bucket: usize) Key {
            const key = self.tiles_by_key.keys()[index];
            self.tiles_by_key.swapRemoveAt(index);
            const count = &self.population[bucket];
            if (count.* != std.math.maxInt(u8)) count.* -= 1;
            if (key == .glyph) self.glyphs_invalidated.mark();
            return key;
        }

        fn evict(self: *Self, index: usize, bucket: usize) void {
            const tile = self.tiles_by_key.values()[index].tile;
            self.releaseKey(self.detach(index, bucket));
            if (self.live(tile)) self.backend.remove(tile);
        }

        pub fn remove(self: *Self, key: Key) void {
            self.enter();
            defer self.busy = false;
            const digest = Digest{ .value = KeyContext.hash(.{}, key) };
            if (self.population[digest.bucket()] == 0) return;
            if (self.tiles_by_key.getIndexAdapted(key, digest)) |index| self.evict(index, digest.bucket());
        }

        pub fn removeWhere(self: *Self, predicate: AtlasPredicate) void {
            self.enter();
            defer self.busy = false;
            var index: usize = 0;
            while (index < self.tiles_by_key.count()) {
                const key = self.tiles_by_key.keys()[index];
                if (predicate.matches(key)) {
                    const digest = Digest{ .value = KeyContext.hash(.{}, key) };
                    self.evict(index, digest.bucket());
                } else index += 1;
            }
        }
    };
}

/// Each headless window owns one atlas. Copying its borrowed platform()
/// handle shares the same cache for the lifetime of that window.
pub const HeadlessAtlas = AtlasState(HeadlessAtlasBackend);

/// Owning equivalent of a headless window's Rc<HeadlessAtlas>. Each window
/// creates one instance. Return clone() when a caller needs to keep the
/// atlas beyond the window's lifetime. References stay on the UI thread.
pub const SharedHeadlessAtlas = struct {
    const Shared = struct {
        state: HeadlessAtlas,
        refs: usize = 1,
    };
    shared: *Shared,

    pub fn init(allocator: Allocator) !SharedHeadlessAtlas {
        const shared = try allocator.create(Shared);
        errdefer allocator.destroy(shared);
        shared.* = .{ .state = try .init(allocator) };
        return .{ .shared = shared };
    }

    pub fn clone(self: SharedHeadlessAtlas) SharedHeadlessAtlas {
        self.shared.refs += 1;
        return self;
    }

    pub fn deinit(self: *SharedHeadlessAtlas) void {
        self.shared.refs -= 1;
        if (self.shared.refs == 0) {
            const allocator = self.shared.state.allocator;
            self.shared.state.deinit();
            allocator.destroy(self.shared);
        }
        self.* = undefined;
    }

    /// The view borrows the shared allocation while any owner is alive.
    pub fn platform(self: SharedHeadlessAtlas) PlatformAtlas {
        return self.shared.state.platform();
    }
};

pub const HeadlessAtlasBackend = struct {
    allocator: Allocator,
    next_id: u32 = 0,
    texture_bytes: std.AutoHashMapUnmanaged(TextureId, usize) = .empty,

    pub fn init(allocator: Allocator) HeadlessAtlasBackend {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *HeadlessAtlasBackend) void {
        self.texture_bytes.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn reset(self: *HeadlessAtlasBackend) void {
        self.texture_bytes.clearRetainingCapacity();
    }

    /// No pixels are retained. Empty tiles and negative dimensions are
    /// representable so headless painting can exercise its empty-tile path.
    pub fn insert(self: *HeadlessAtlasBackend, kind: Kind, _: bool, size: Size, _: []const u8) !Tile {
        if (self.next_id > std.math.maxInt(u32) - 2) return error.AtlasIdExhausted;
        const id = TextureId{ .index = self.next_id + 1, .kind = kind };
        try self.texture_bytes.putNoClobber(self.allocator, id, kind.byteCount(size));
        self.next_id += 2;
        return .{ .texture_id = id, .tile_id = .deserialize(self.next_id), .bounds = .init(.{}, size) };
    }

    pub fn remove(self: *HeadlessAtlasBackend, tile: Tile) void {
        _ = self.texture_bytes.remove(tile.texture_id);
    }

    pub fn textureBytes(self: *const HeadlessAtlasBackend, id: TextureId) usize {
        return self.texture_bytes.get(id) orelse 0;
    }

    pub fn isTileLive(self: *const HeadlessAtlasBackend, tile: Tile) bool {
        return tile.tile_id.value == tile.texture_id.index +% 1 and self.texture_bytes.contains(tile.texture_id);
    }
};

const testing = std.testing;
const pixel = AtlasData{ .size = a.deviceSize(1, 1), .bytes = &.{ 0, 0, 0, 255 } };

fn imageKey(id: usize) Key {
    return .{ .image = .{ .image_id = @fromBackingInt(@intCast(id)) } };
}

const RecordingBackend = struct {
    insert_calls: u32 = 0,
    resets: usize = 0,
    fail_next: bool = false,
    removed: [4]Tile = undefined,
    remove_calls: usize = 0,

    pub fn insert(self: *@This(), kind: Kind, is_image: bool, size: Size, _: []const u8) !Tile {
        self.insert_calls += 1;
        try testing.expectEqual(kind == .polychrome, is_image);
        if (self.fail_next) {
            self.fail_next = false;
            return error.BackendFailed;
        }
        return .{ .texture_id = .{ .index = 0, .kind = kind }, .tile_id = .deserialize(self.insert_calls), .bounds = .init(.{}, size) };
    }

    pub fn remove(self: *@This(), tile: Tile) void {
        self.removed[self.remove_calls] = tile;
        self.remove_calls += 1;
    }

    pub fn reset(self: *@This()) void {
        self.resets += 1;
    }

    pub fn textureBytes(_: *const @This(), _: TextureId) usize {
        return 0;
    }
};

test "atlas hints survive slot collisions, moved keys, backend eviction and device loss" {
    var state = try HeadlessAtlas.init(testing.allocator);
    defer state.deinit();
    const atlas = state.platform();
    var model: [1700]?Tile = @splat(null);
    var rng = std.Random.DefaultPrng.init(0xcad8092);
    const random = rng.random();
    for (0..18000) |i| {
        const idx = if (i < model.len) i else random.uintLessThan(usize, model.len);
        const key = imageKey(idx);
        const expected = model[idx];
        if (i == 12000) {
            state.handleDeviceLost();
            @memset(&model, null);
        } else if (i >= model.len and random.int(u2) == 0) {
            if (expected != null and random.boolean()) {
                state.backend.remove(expected.?);
            } else {
                atlas.remove(key);
            }
            model[idx] = null;
            try testing.expect(!atlas.contains(key));
            try testing.expect(try atlas.getOrInsertWith(key, .none) == null);
        } else {
            const tile = (try atlas.getOrInsertWith(key, .borrowed(&pixel))).?;
            if (expected) |before| try testing.expectEqual(before, tile);
            try testing.expectEqual(tile, (try atlas.getOrInsertWith(key, .none)).?);
            model[idx] = tile;
        }
    }
}

test "atlas owns SVG input before builder invocation and bounds recycled path storage" {
    var state = try HeadlessAtlas.init(testing.allocator);
    defer state.deinit();
    const Overwrite = struct {
        path: []u8,
        fn run(self: *const @This()) !?AtlasData {
            @memset(self.path, 'z');
            return pixel;
        }
    };
    for ([_]usize{ 0, 1, 47, 48, 49, 128 }) |length| {
        var bytes: [128]u8 = @splat('x');
        const original = bytes;
        const key: Key = .{ .svg = .{ .path = original[0..length], .size = pixel.size } };
        var borrowed = key;
        borrowed.svg.path = bytes[0..length];
        const builder = Overwrite{ .path = bytes[0..length] };
        const tile = (try state.getOrInsertWith(borrowed, .init(&builder, Overwrite.run))).?;
        try testing.expectEqual(tile, (try state.getOrInsertWith(key, .none)).?);
        state.remove(key);
        try testing.expect(!state.contains(key));
    }
    for (0..Paths.limit * 3) |i| {
        const key: Key = .{ .svg = .{ .path = "same.svg", .size = a.deviceSize(@intCast(i + 1), 1) } };
        _ = try state.getOrInsertWith(key, .borrowed(&pixel));
    }
    while (state.tiles_by_key.count() != 0) state.remove(state.tiles_by_key.keys()[0]);
    try testing.expectEqual(Paths.limit, state.paths.count);
    state.handleDeviceLost();
    try testing.expectEqual(0, state.paths.count);
}

test "only successful inserts are cached" {
    var state = try AtlasState(RecordingBackend).initWithBackend(testing.allocator, .{});
    defer state.deinit();
    const key = imageKey(1);
    const fail = AtlasBuilder.init(&pixel, struct {
        fn build(_: *const AtlasData) !?AtlasData {
            return error.BuilderFailed;
        }
    }.build);
    try testing.expect(try state.getOrInsertWith(key, .none) == null);
    try testing.expectError(error.BuilderFailed, state.getOrInsertWith(key, fail));
    try testing.expect(!state.contains(key));
    try testing.expectEqual(0, state.backend.insert_calls);
    state.backend.fail_next = true;
    try testing.expectError(error.BackendFailed, state.getOrInsertWith(key, .borrowed(&pixel)));
    try testing.expect(!state.contains(key));
    try testing.expectEqual(1, state.backend.insert_calls);
    const tile = (try state.getOrInsertWith(key, .borrowed(&pixel))).?;
    try testing.expectEqual(key.textureKind(), tile.texture_id.kind);
    try testing.expectEqual(tile, (try state.getOrInsertWith(key, fail)).?);
    try testing.expect(state.contains(key));
    try testing.expectEqual(2, state.backend.insert_calls);
}

test "remove and clear invalidate keys exactly once" {
    var state = try AtlasState(RecordingBackend).initWithBackend(testing.allocator, .{});
    defer state.deinit();
    const tile = (try state.getOrInsertWith(imageKey(1), .borrowed(&pixel))).?;
    _ = try state.getOrInsertWith(imageKey(2), .borrowed(&pixel));
    state.remove(imageKey(1));
    state.remove(imageKey(1));
    try testing.expect(!state.contains(imageKey(1)) and state.contains(imageKey(2)));
    state.clear(RecordingBackend.reset);
    try testing.expect(!state.contains(imageKey(2)));
    try testing.expectEqual(1, state.backend.resets);
    try testing.expectEqual(1, state.backend.remove_calls);
    try testing.expectEqual(tile, state.backend.removed[0]);
}

test "removeWhere visits matching entries on shared textures" {
    var state = try AtlasState(RecordingBackend).initWithBackend(testing.allocator, .{});
    defer state.deinit();
    const atlas = state.platform();
    for (1..4) |id| _ = try atlas.getOrInsertWith(imageKey(id), .borrowed(&pixel));
    var visited: usize = 0;
    atlas.removeWhere(.init(&visited, struct {
        fn odd(count: *usize, key: Key) bool {
            count.* += 1;
            return @backingInt(key.image.image_id) % 2 == 1;
        }
    }.odd));
    try testing.expectEqual(3, visited);
    try testing.expect(!atlas.contains(imageKey(1)) and atlas.contains(imageKey(2)) and !atlas.contains(imageKey(3)));
    try testing.expectEqual(2, state.backend.remove_calls);
    try testing.expectEqual(1, state.backend.removed[0].tile_id.value);
    try testing.expectEqual(3, state.backend.removed[1].tile_id.value);
}

test "shared flag tracks clears and glyph removals only, including scale changes" {
    var state = try HeadlessAtlas.init(testing.allocator);
    var flag = state.glyphsInvalidatedFlag();
    defer flag.deinit();
    {
        defer state.deinit();
        const atlas = state.platform();
        const glyph: Key = .{ .glyph = .{ .font_id = .{ .value = 1 }, .glyph_id = .{ .value = 42 }, .font_size = g.px(14), .scale_factor = 2 } };
        const svg: Key = .{ .svg = .{ .path = "test.svg", .size = a.deviceSize(32, 32) } };
        const image = imageKey(1);
        _ = try atlas.getOrInsertWith(image, .borrowed(&pixel));
        _ = try atlas.getOrInsertWith(glyph, .borrowed(&pixel));
        atlas.remove(image);
        try testing.expect(!flag.take());
        atlas.remove(glyph);
        try testing.expect(flag.take() and !atlas.takeGlyphsInvalidated());
        atlas.remove(glyph);
        try testing.expect(!flag.take());
        for ([_]Key{ image, glyph, svg }) |key| _ = try atlas.getOrInsertWith(key, .borrowed(&pixel));
        atlas.removeStaleForScale(2);
        try testing.expect(!flag.take() and !atlas.contains(svg) and atlas.contains(glyph));
        atlas.removeStaleForScale(3);
        try testing.expect(flag.take() and !flag.take());
        try testing.expect(!atlas.contains(glyph) and atlas.contains(image));
        state.handleDeviceLost();
    }
    try testing.expect(flag.take() and !flag.take());
}

test "SVG dimensions survive hits and path ownership, generic platform fallback re-reads on hit" {
    var state = try HeadlessAtlas.init(testing.allocator);
    defer state.deinit();
    const atlas = state.platform();
    var path = "icon.svg".*;
    const raster = SvgAlphaMask{ .size = a.deviceSize(2, 3), .intrinsic_size = .init(5, 6), .bytes = &.{ 1, 2, 3, 4, 5, 6 } };
    var key = a.RenderSvgParams{ .path = &path, .size = raster.size };
    const first = (try atlas.getOrInsertSvgWith(key, .borrowed(&raster))).?;
    path[0] = 'x';
    try testing.expect(!atlas.contains(.{ .svg = key }));
    key.path = "icon.svg";
    try testing.expectEqual(first, (try atlas.getOrInsertSvgWith(key, .none)).?);
    try testing.expectEqual(raster.intrinsic_size, first.svg_size.?);
    try testing.expectEqual(6, atlas.textureBytes(first.tile.texture_id));
    var table = atlas.vtable.*;
    table.svg = null;
    table.max_dimension = null;
    table.contains = null;
    const fallback: PlatformAtlas = .{ .ptr = atlas.ptr, .vtable = &table };
    try testing.expectEqual(DP.MAX, fallback.maxTextureDimension());
    try testing.expect(!fallback.contains(.{ .svg = key }));
    fallback.remove(.{ .svg = key });
    try testing.expectEqual(raster.intrinsic_size, (try fallback.getOrInsertSvgWith(key, .borrowed(&raster))).?.svg_size.?);
    try testing.expect((try fallback.getOrInsertSvgWith(key, .none)).?.svg_size == null);
}

test "headless IDs, byte counts, empty bounds, eviction and exhaustion" {
    var backend = HeadlessAtlasBackend.init(testing.allocator);
    defer backend.deinit();
    for ([_]Kind{ .monochrome, .polychrome, .subpixel }, 0..) |kind, index| {
        const tile = try backend.insert(kind, false, a.deviceSize(3, 5), &.{});
        try testing.expectEqual(index * 2 + 1, tile.texture_id.index);
        try testing.expectEqual(index * 2 + 2, tile.tile_id.value);
        try testing.expectEqual(15 * kind.bytesPerPixel(), backend.textureBytes(tile.texture_id));
        try testing.expect(backend.isTileLive(tile));
        backend.remove(tile);
        try testing.expectEqual(0, backend.textureBytes(tile.texture_id));
        try testing.expect(!backend.isTileLive(tile));
    }
    const empty = try backend.insert(.polychrome, true, a.deviceSize(-1, 4), &.{});
    try testing.expect(empty.bounds.isEmpty() and backend.isTileLive(empty));
    try testing.expectEqual(0, backend.textureBytes(empty.texture_id));
    backend.reset();
    try testing.expect(!backend.isTileLive(empty));
    backend.next_id = std.math.maxInt(u32) - 1;
    try testing.expectError(error.AtlasIdExhausted, backend.insert(.monochrome, false, pixel.size, pixel.bytes));
}

fn exerciseOwnedMask(allocator: Allocator) !void {
    var atlas = try HeadlessAtlas.init(allocator);
    defer atlas.deinit();
    const build = struct {
        fn run(gpa: *const Allocator) !?SvgAlphaMask {
            return .{ .size = pixel.size, .intrinsic_size = .init(2, 2), .bytes = try gpa.dupe(u8, &.{255}), .owner = gpa.* };
        }
    }.run;
    const key = a.RenderSvgParams{ .path = "test.svg", .size = pixel.size };
    _ = try atlas.getOrInsertSvgWith(key, .init(&allocator, build));
    atlas.remove(.{ .svg = key });
}

test "owned SVG bytes and keys are released at every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseOwnedMask, .{});
}

fn exerciseShared(allocator: Allocator) !void {
    var owner = try SharedHeadlessAtlas.init(allocator);
    var retained = owner.clone();
    defer retained.deinit();
    const view = owner.platform();
    const key = imageKey(123);
    const tile = blk: {
        defer owner.deinit();
        break :blk (try view.getOrInsertWith(key, .borrowed(&pixel))).?;
    };
    try testing.expectEqual(tile, (try retained.platform().getOrInsertWith(key, .none)).?);
    retained.platform().remove(key);
    try testing.expect(!view.contains(key));
}

test "headless window handles share the cache through final release" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseShared, .{});
}

test "atlas cursor checks the entire key, SVG metadata and independently retired tiles" {
    var state = try HeadlessAtlas.init(testing.allocator);
    defer state.deinit();
    const view = state.platform();
    const key = imageKey(4);
    var frame = key;
    frame.image.frame_index = 1;
    const image = (try view.getOrInsertWith(key, .borrowed(&pixel))).?;
    const second = (try view.getOrInsertWith(frame, .borrowed(&pixel))).?;
    var path = "mask.svg".*;
    var params = a.RenderSvgParams{ .path = &path, .size = pixel.size };
    const mask = SvgAlphaMask{ .intrinsic_size = .init(4, 7), .size = pixel.size, .bytes = &.{255} };
    const svg = (try view.getOrInsertSvgWith(params, .borrowed(&mask))).?;
    for (0..3) |_| {
        try testing.expectEqual(image, (try view.getOrInsertWith(key, .none)).?);
        try testing.expectEqual(second, (try view.getOrInsertWith(frame, .none)).?);
        try testing.expectEqual(svg, (try view.getOrInsertSvgWith(params, .none)).?);
    }
    // The same caller-owned pointer can carry a different path next time.
    try testing.expectEqual(svg, (try view.getOrInsertSvgWith(params, .none)).?);
    path[2] = 'x';
    try testing.expect(try view.getOrInsertSvgWith(params, .none) == null);
    path[2] = 's';
    params.size.width = .init(2);
    try testing.expect(try view.getOrInsertSvgWith(params, .none) == null);
    params.size = pixel.size;
    try testing.expectEqual(svg.tile, (try view.getOrInsertWith(.{ .svg = params }, .none)).?);
    state.backend.remove(svg.tile);
    try testing.expect(try view.getOrInsertSvgWith(params, .none) == null);

    try testing.expectEqual(image, (try view.getOrInsertWith(key, .none)).?);
    try testing.expectEqual(image, (try view.getOrInsertWith(key, .none)).?);
    view.remove(key);
    try testing.expect(try view.getOrInsertWith(key, .none) == null);
    try testing.expectEqual(second, (try view.getOrInsertWith(frame, .none)).?);
}

test "atlas key equality checks each byte of unaligned SVG paths and both dimensions" {
    var rng = std.Random.DefaultPrng.init(0x98babc ^ @as(u64, testing.random_seed));
    var source: [151]u8 = undefined;
    var copy: [151]u8 = undefined;
    rng.random().bytes(&source);
    for (0..130) |len| {
        const left = source[len % 13 ..][0..len];
        const right = copy[len % 17 ..][0..len];
        @memcpy(right, left);
        const first = Key{ .svg = .{ .path = left, .size = a.deviceSize(11, 7) } };
        var other = Key{ .svg = .{ .path = right, .size = first.svg.size } };
        try testing.expect(first.eql(other));
        for (right) |*byte| {
            byte.* ^= 0xff;
            try testing.expect(!first.eql(other));
            byte.* ^= 0xff;
        }
        other.svg.size.width = .init(10);
        try testing.expect(!first.eql(other));
        other.svg.size = a.deviceSize(11, 8);
        try testing.expect(!first.eql(other));
        other.svg.size = first.svg.size;
        other.svg.path = copy[len % 17 ..][0 .. len + 1];
        try testing.expect(!first.eql(other));
    }
}

test "atlas resident view follows map growth, overrides, stale slots and independent retirement" {
    const Backend = struct {
        inner: HeadlessAtlasBackend,
        retired: u32 = 0,

        pub fn deinit(self: *@This()) void {
            self.inner.deinit();
        }
        pub fn reset(self: *@This()) void {
            self.retired = self.inner.next_id;
            self.inner.reset();
        }
        pub fn insert(self: *@This(), kind: Kind, image: bool, size: Size, bytes: []const u8) !Tile {
            return self.inner.insert(kind, image, size, bytes);
        }
        pub fn remove(self: *@This(), tile: Tile) void {
            self.retired = @max(self.retired, tile.tile_id.value);
            self.inner.remove(tile);
        }
        pub fn textureBytes(self: *const @This(), id: TextureId) usize {
            return self.inner.textureBytes(id);
        }
        pub fn isTileLive(self: *const @This(), tile: Tile) bool {
            return self.inner.isTileLive(tile);
        }
        pub fn highestRetiredId(self: *const @This()) u32 {
            return self.retired;
        }
        pub const borrowed_hits = true;
    };
    var state = try AtlasState(Backend).initWithBackend(testing.allocator, .{ .inner = .init(testing.allocator) });
    defer state.deinit();
    const first = state.platform();
    const second = state.platform();
    var path = "icons/arrow-down.svg".*;
    const svg = a.RenderSvgParams{ .path = &path, .size = a.deviceSize(7, 9) };
    const mask = SvgAlphaMask{ .size = pixel.size, .intrinsic_size = .init(11, 3), .bytes = &.{99} };
    const entry = (try first.getOrInsertSvgWith(svg, .borrowed(&mask))).?;
    const key = Key{ .svg = svg };
    for (0..1200) |i| _ = try second.getOrInsertWith(imageKey(i), .borrowed(&pixel));
    try testing.expectEqual(entry, (try first.getOrInsertSvgWith(svg, .none)).?);
    try testing.expectEqual(entry.tile, (try second.getOrInsertWith(key, .none)).?);
    try testing.expect(AtlasState(Backend).borrowed_hits);
    try testing.expect(!state.busy);
    try testing.expectEqual(0, state.cursor);
    try testing.expect(entry.tile.tile_id.value > state.backend.highestRetiredId());
    try testing.expectEqual(entry, (state.residentEntry(key) orelse return error.MissingResidentEntry).*);
    path[7] = 'x';
    try testing.expect(try first.getOrInsertSvgWith(svg, .none) == null);
    path[7] = 'r';
    try testing.expectEqual(entry, (try second.getOrInsertSvgWith(svg, .none)).?);

    state.busy = true;
    const reentrant = state.residentEntry(key);
    state.busy = false;
    try testing.expect(reentrant == null);
    var override = first.vtable.*;
    override.get = struct {
        fn get(_: *anyopaque, _: Key, _: AtlasBuilder) anyerror!?Tile {
            return error.CustomLookup;
        }
    }.get;
    override.svg = null;
    var custom = first;
    custom.vtable = &override;
    try testing.expectError(error.CustomLookup, custom.getOrInsertWith(key, .none));
    try testing.expectError(error.CustomLookup, custom.getOrInsertSvgWith(svg, .none));
    state.backend.remove(entry.tile);
    try testing.expect(state.residentEntry(key) == null);
    try testing.expect(try second.getOrInsertSvgWith(svg, .none) == null);
    const moved = (try first.getOrInsertWith(imageKey(1199), .none)).?;
    var other_frame = imageKey(1199);
    other_frame.image.frame_index = 1;
    try testing.expect(try second.getOrInsertWith(other_frame, .none) == null);
    try testing.expectEqual(moved, (try second.getOrInsertWith(imageKey(1199), .none)).?);
    state.backend.reset();
    try testing.expect(try first.getOrInsertWith(imageKey(1199), .none) == null);
    const fresh = (try second.getOrInsertWith(imageKey(1199), .borrowed(&pixel))).?;
    try testing.expect(!fresh.eql(moved));
}

test "atlas bucket saturation cannot hide live keys during collisions and swap removals" {
    var state = try HeadlessAtlas.init(testing.allocator);
    defer state.deinit();
    const atlas = state.platform();
    const first = imageKey(33);
    const digest = Digest{ .value = KeyContext.hash(.{}, first) };
    var tiles: [300]Tile = undefined;
    for (&tiles, 0..) |*tile, i| {
        const key = imageKey(33 + i * hint_count);
        const other = Digest{ .value = KeyContext.hash(.{}, key) };
        try testing.expectEqual(digest.bucket(), other.bucket());
        tile.* = (try atlas.getOrInsertWith(key, .borrowed(&pixel))).?;
    }
    try testing.expectEqual(std.math.maxInt(u8), state.population[digest.bucket()]);
    var removed: usize = 0;
    atlas.removeWhere(.init(&removed, struct {
        fn even(count: *usize, key: Key) bool {
            if (@backingInt(key.image.image_id) / hint_count % 2 == 1) return false;
            count.* += 1;
            return true;
        }
    }.even));
    try testing.expectEqual(150, removed);
    for (tiles, 0..) |tile, i| {
        const key = imageKey(33 + i * hint_count);
        if (i % 2 == 0) {
            try testing.expect(try atlas.getOrInsertWith(key, .none) == null);
        } else {
            try testing.expectEqual(tile, (try atlas.getOrInsertWith(key, .none)).?);
            atlas.remove(key);
        }
    }
    try testing.expectEqual(0, state.tiles_by_key.count());
    state.handleDeviceLost();
    try testing.expect(std.mem.allEqual(u8, &state.population, 0));
}

test "atlas snapshots every short SVG path and transfers stale owned storage through rebuilds" {
    const Rebuild = struct {
        state: *HeadlessAtlas,
        input: []u8,
        fail: bool = false,

        fn build(ctx: *const @This()) !?AtlasData {
            try testing.expect(ctx.state.busy);
            try testing.expectEqual(0, ctx.state.tiles_by_key.count());
            @memset(ctx.input, 0xee);
            if (ctx.fail) return error.NoRaster;
            return pixel;
        }
    };
    var state = try HeadlessAtlas.init(testing.allocator);
    defer state.deinit();
    var rng = std.Random.DefaultPrng.init(0xaa34ec3);
    for (0..81) |len| {
        var source: [81]u8 = undefined;
        rng.random().bytes(&source);
        const original = source;
        const key = Key{ .svg = .{ .path = source[1..][0..len], .size = a.deviceSize(1, 2) } };
        var ctx = Rebuild{ .state = &state, .input = source[1..][0..len] };
        const builder = AtlasBuilder.init(&ctx, Rebuild.build);
        const first = (try state.getOrInsertWith(key, builder)).?;
        const saved = state.tiles_by_key.keys()[0];
        try testing.expectEqualSlices(u8, original[1..][0..len], saved.svg.path);
        state.backend.remove(first);
        const second = (try state.getOrInsertWith(saved, builder)).?;
        try testing.expect(!first.eql(second));
        try testing.expectEqualSlices(u8, original[1..][0..len], state.tiles_by_key.keys()[0].svg.path);
        state.backend.remove(second);
        const borrowed = state.tiles_by_key.keys()[0];
        ctx.fail = true;
        try testing.expectError(error.NoRaster, state.getOrInsertWith(borrowed, builder));
        try testing.expect(!state.busy);
        try testing.expectEqual(0, state.tiles_by_key.count());
        try testing.expect(std.mem.allEqual(u8, &state.population, 0));
    }
}
