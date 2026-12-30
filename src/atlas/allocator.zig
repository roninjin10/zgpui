//! Zig rewrite under Apache-2.0 of the allocator-facing parts of
//! crates/gpui/src/{atlas,platform}.rs at zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37. GPU shelf selection and splitting
//! follow etagere 0.3.1 (Nicolas Silva, Apache-2.0). A sorted row of free spans supports arbitrary deallocation, and
//! vertically adjacent vacant shelves merge back into one rectangle.

const std = @import("std");
const a = @import("../atlas.zig");
const Allocator = std.mem.Allocator;
const Size = a.DeviceSize;
const Bounds = a.DeviceBounds;
const Id = a.TileId;

/// Sparse, per-format texture table. An occupied slot owns its value.
/// remove transfers it to the caller. Iterators borrow values until mutation.
pub fn AtlasTextureList(comptime T: type) type {
    return struct {
        const Self = @This();
        textures: std.ArrayList(?T) = .empty,
        free_list: std.ArrayList(usize) = .empty,

        pub fn init() Self {
            return .{};
        }

        /// Release the arrays after destroying owned values or draining the table.
        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.textures.deinit(allocator);
            self.free_list.deinit(allocator);
            self.* = undefined;
        }

        pub fn count(self: *const Self) usize {
            return self.textures.items.len - self.free_list.items.len;
        }

        pub fn get(self: *const Self, index: usize) ?*T {
            if (index >= self.textures.items.len) return null;
            return if (self.textures.items[index]) |*value| value else null;
        }

        /// Reserve free-list capacity at insertion so releasing a texture never fails.
        pub fn insert(self: *Self, allocator: Allocator, texture: T) !u32 {
            if (self.free_list.pop()) |index| {
                self.textures.items[index] = texture;
                return @intCast(index);
            }
            const index = std.math.cast(u32, self.textures.items.len) orelse return error.AtlasIdExhausted;
            try self.free_list.ensureTotalCapacity(allocator, self.textures.items.len + 1);
            try self.textures.append(allocator, texture);
            return index;
        }

        pub fn remove(self: *Self, index: usize) ?T {
            const value = (self.get(index) orelse return null).*;
            self.textures.items[index] = null;
            self.free_list.appendAssumeCapacity(index);
            return value;
        }

        /// Transfer all slots, including holes. Caller destroys the values
        /// and deinitializes the returned list with the insertion allocator.
        pub fn drain(self: *Self) std.ArrayList(?T) {
            self.free_list.clearRetainingCapacity();
            const list = self.textures;
            self.textures = .empty;
            return list;
        }

        pub const Iterator = struct {
            slots: []?T,

            pub fn next(self: *Iterator) ?*T {
                while (self.slots.len != 0) {
                    const slot = &self.slots[0];
                    self.slots = self.slots[1..];
                    if (slot.*) |*texture| return texture;
                }
                return null;
            }

            pub fn nextBack(self: *Iterator) ?*T {
                while (self.slots.len != 0) {
                    self.slots.len -= 1;
                    const slot = &self.slots.ptr[self.slots.len];
                    if (slot.*) |*texture| return texture;
                }
                return null;
            }
        };

        pub fn iterMut(self: *Self) Iterator {
            return .{ .slots = self.textures.items };
        }
    };
}

const Span = struct {
    left: i32,
    right: i32,
    // Free-list position, independent of the x order used for coalescing.
    recency: u32 = 0,

    fn width(self: Span) i32 {
        return self.right - self.left;
    }
};

const Shelf = struct {
    top: i32,
    height: i32,
    live: usize = 0,
    max_gap: i32 = 0,
    releases: u32 = 0,
    gaps: std.ArrayList(Span) = .empty,

    fn updateMax(self: *Shelf) void {
        self.max_gap = 0;
        for (self.gaps.items) |gap| self.max_gap = @max(self.max_gap, gap.width());
    }

    inline fn takeOnly(self: *Shelf, width: i32, gpu: bool) Span {
        const gap = &self.gaps.items[0];
        const x = gap.left;
        const span_w = gap.width();
        const reserved = if (gpu and span_w - width <= 8) span_w else width;
        gap.left += reserved;
        if (gap.left == gap.right) {
            self.gaps.items.len = 0;
            self.max_gap = 0;
        } else {
            self.max_gap = gap.width();
        }
        self.live += 1;
        return .{ .left = x, .right = x + reserved };
    }

    fn take(self: *Shelf, width: i32, gpu: bool) Span {
        if (self.gaps.items.len == 1) return self.takeOnly(width, gpu);
        var best: ?usize = null;
        for (self.gaps.items, 0..) |span, i| {
            if (span.width() < width) continue;
            if (gpu) {
                if (best == null or span.recency > self.gaps.items[best.?].recency) best = i;
            } else {
                if (best == null or span.width() < self.gaps.items[best.?].width()) best = i;
                if (span.width() == width) break;
            }
        }
        const gap = &self.gaps.items[best.?];
        const x = gap.left;
        const largest = gap.width() == self.max_gap;
        // GPUI uploads the requested texels only. Keep any unusably small
        // remainder reserved until the corresponding allocation is freed.
        const reserved = if (gpu and gap.width() - width <= 8) gap.width() else width;
        gap.left += reserved;
        if (gap.left == gap.right) _ = self.gaps.orderedRemove(best.?);
        if (largest) self.updateMax();
        self.live += 1;
        return .{ .left = x, .right = x + reserved };
    }

    fn release(self: *Shelf, span: Span) void {
        self.live -= 1;
        var index: usize = 0;
        while (index < self.gaps.items.len and self.gaps.items[index].left < span.left) index += 1;
        var merged = span;
        if (index < self.gaps.items.len and self.gaps.items[index].left == merged.right) {
            merged.right = self.gaps.orderedRemove(index).right;
        }
        if (index > 0 and self.gaps.items[index - 1].right == merged.left) {
            self.gaps.items[index - 1].right = merged.right;
            merged.left = self.gaps.items[index - 1].left;
        } else {
            self.releases +%= 1;
            merged.recency = self.releases;
            self.gaps.insertAssumeCapacity(index, merged);
        }
        self.max_gap = @max(self.max_gap, merged.width());
    }
};

pub const Allocation = struct {
    id: Id,
    rectangle: Bounds,
};

/// Best-fit shelves with O(1) expected ID lookup. Allocation returns null
/// when there is no fit. Handles stay invalid after a free or reset, even
/// when the same coordinates are immediately reused.
pub const AtlasAllocator = struct {
    allocator: Allocator,
    size: Size,
    shelves: std.ArrayList(Shelf) = .empty,
    allocations: std.HashMapUnmanaged(Id, Record, Identity, 80) = .empty,
    // A new GPU page typically receives a run of consecutive IDs. Keep
    // those records once, indexed by ID, and spill gaps and long-lived
    // churn to allocations. Retired entries still reserve their space.
    dense: std.ArrayList(Record) = .empty,
    dense_first: u32 = 0,
    dense_count: usize = 0,
    last_shelf: ?usize = null,
    last_width: i32 = 0,
    allocated_area: u64 = 0,
    last_id: u32 = 0,

    gpu: bool = false,

    pub const dense_limit = 4096;
    const Record = struct { bounds: Bounds, reserved_right: i32, state: enum { live, retired, free } = .live };

    // IDs are issued sequentially, never chosen by the caller. An odd
    // multiplier permutes all low-bit buckets for a contiguous range and
    // supplies the table with a fingerprint in the high bits.
    const Identity = struct {
        pub inline fn hash(_: Identity, id: Id) u64 {
            return @as(u64, id.value) *% 0x9e3779b97f4a7c15;
        }
        pub inline fn eql(_: Identity, lhs: Id, rhs: Id) bool {
            return lhs.value == rhs.value;
        }
    };

    /// GPU pages use the same tile origins as GPUI's single-column atlas.
    /// Regular init keeps the tight packing used by CPU buffers.
    pub fn initGpu(allocator: Allocator, size: Size) !AtlasAllocator {
        var result = try init(allocator, size);
        result.gpu = true;
        return result;
    }

    fn shelfHeight(self: *const AtlasAllocator, height: i32) i32 {
        if (!self.gpu) return height;
        const quantum: i64 = switch (height) {
            0...31 => 8,
            32...127 => 16,
            128...511 => 32,
            else => 64,
        };
        const rounded = @divTrunc(@as(i64, height) + quantum - 1, quantum) * quantum;
        return if (rounded > self.size.height.value) height else @intCast(rounded);
    }

    fn selectGpu(self: *const AtlasAllocator, width: i32, height: i32) ?usize {
        // The previous exact-height shelf was the first fit. No earlier
        // shelf can have become a fit for an equal or wider request unless
        // space was released, which invalidates this hint.
        if (self.last_shelf) |i| {
            const row = &self.shelves.items[i];
            if (row.height == height and width >= self.last_width and row.max_gap >= width) return i;
        }
        var chosen: ?usize = null;
        var limit: i64 = std.math.maxInt(i64);
        const max_used_height = height +| @divTrunc(height, 2);
        for (self.shelves.items, 0..) |row, i| {
            if (row.height < height or row.height >= limit) continue;
            if (row.live != 0 and row.max_gap < width) continue;
            // Remember the first oversized occupied row only as a last
            // resort. An empty row can be split to fit a shorter glyph.
            if (row.live != 0 and row.height > max_used_height) {
                if (chosen == null) chosen = i;
                continue;
            }
            chosen = i;
            limit = row.height;
            if (limit == height) break;
        }
        return chosen;
    }

    pub fn init(allocator: Allocator, size: Size) !AtlasAllocator {
        if (size.width.value <= 0 or size.height.value <= 0) return error.InvalidAtlasSize;
        return .{ .allocator = allocator, .size = size };
    }

    pub fn deinit(self: *AtlasAllocator) void {
        self.clear();
        self.shelves.deinit(self.allocator);
        self.dense.deinit(self.allocator);
        self.allocations.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn clear(self: *AtlasAllocator) void {
        for (self.shelves.items) |*shelf| shelf.gaps.deinit(self.allocator);
        self.shelves.clearRetainingCapacity();
        self.last_shelf = null;
        self.dense.clearRetainingCapacity();
        self.dense_count = 0;
        self.allocations.clearRetainingCapacity();
        self.allocated_area = 0;
    }

    /// Retain just the dense storage, shelf array and one gap buffer for
    /// the next page. False leaves the allocator untouched. Call only
    /// after retiring the entire page, including its deferred frees.
    pub fn clearWithinBudget(self: *AtlasAllocator, budget: usize) bool {
        if (self.allocations.capacity() != 0 or self.shelves.items.len == 0) return false;
        var spare = self.shelves.items[0].gaps;
        const bytes = self.dense.capacity *| @sizeOf(Record) +|
            self.shelves.capacity *| @sizeOf(Shelf) +| spare.capacity *| @sizeOf(Span);
        if (bytes > budget) return false;
        self.shelves.items[0].gaps = .empty;
        self.clear();
        spare.clearRetainingCapacity();
        self.shelves.appendAssumeCapacity(.{ .top = 0, .height = self.size.height.value, .gaps = spare });
        return true;
    }

    pub fn count(self: *const AtlasAllocator) usize {
        return self.dense_count + self.allocations.count();
    }

    inline fn denseRecord(self: *const AtlasAllocator, id: Id) ?*Record {
        // IDs never wrap, so a subtraction below the start is always
        // outside the allocated range, even when it ends at maxInt(u32).
        const offset = id.value -% self.dense_first;
        return if (offset < self.dense.items.len) &self.dense.items[offset] else null;
    }

    pub inline fn lookup(self: *const AtlasAllocator, id: Id) ?Bounds {
        const record = self.denseRecord(id) orelse (self.allocations.getPtr(id) orelse return null);
        return if (record.state == .live) record.bounds else null;
    }

    /// Invalidate a handle immediately while its pixels remain in flight.
    pub fn retire(self: *AtlasAllocator, id: Id) bool {
        const record = self.denseRecord(id) orelse (self.allocations.getPtr(id) orelse return false);
        if (record.state != .live) return false;
        record.state = .retired;
        return true;
    }

    fn select(self: *const AtlasAllocator, width: i32, height: i32) ?usize {
        var occupied: ?usize = null;
        var vacant: ?usize = null;
        const shelves = self.shelves.items;
        for (shelves, 0..) |shelf, index| {
            if (shelf.height < height) continue;
            if (shelf.live == 0) {
                if (vacant == null or shelf.height < shelves[vacant.?].height) vacant = index;
            } else if (shelf.max_gap >= width) {
                if (shelf.height == height) return index;
                if (occupied == null or shelf.height < shelves[occupied.?].height) occupied = index;
            }
        }
        if (occupied) |index| {
            // Avoid putting small glyphs into a deep image row while there
            // is room to carve a more closely fitting shelf.
            if (vacant == null or shelves[index].height - height <= @max(1, @divTrunc(height, 2))) return index;
        }
        return vacant;
    }

    pub fn allocate(self: *AtlasAllocator, size: Size) !?Allocation {
        const w = size.width.value;
        const h = self.shelfHeight(size.height.value);
        if (w <= 0 or size.height.value <= 0 or w > self.size.width.value or h > self.size.height.value) return null;
        // A run of glyphs normally extends the previous shelf into its
        // only gap. The hint is invalidated on every release. Check room
        // both for the dense record and for a later out-of-order free.
        if (self.last_shelf) |i| {
            const row = &self.shelves.items[i];
            const n = self.dense.items.len;
            if (row.height == h and w >= self.last_width and row.max_gap >= w and
                row.gaps.items.len == 1 and row.gaps.capacity >= row.live + 2 and
                n < @min(dense_limit, self.dense.capacity) and n != 0 and
                self.last_id != std.math.maxInt(u32) and self.last_id + 1 -% self.dense_first == n)
            {
                const span = row.takeOnly(w, true);
                const id = Id.deserialize(self.last_id + 1);
                self.last_width = w;
                return self.commit(size, id, row.top, span, true);
            }
        }
        return self.allocateSlow(size, w, h);
    }

    noinline fn allocateSlow(self: *AtlasAllocator, size: Size, w: i32, h: i32) !?Allocation {
        if (self.shelves.items.len == 0) try self.shelves.append(self.allocator, .{ .top = 0, .height = self.size.height.value });
        const index = (if (self.gpu) self.selectGpu(w, h) else self.select(w, h)) orelse return null;
        if (self.last_id == std.math.maxInt(u32)) return error.AtlasIdExhausted;

        const id = Id.deserialize(self.last_id + 1);
        const consecutive = self.gpu and self.dense.items.len < dense_limit and
            (self.dense.items.len == 0 or id.value -% self.dense_first == self.dense.items.len);
        if (consecutive) {
            try self.dense.ensureUnusedCapacity(self.allocator, 1);
        } else try self.allocations.ensureUnusedCapacity(self.allocator, 1);
        const threshold: i32 = if (self.gpu) 8 else 0;
        const split = self.shelves.items[index].live == 0 and self.shelves.items[index].height - h > threshold;
        if (split) try self.shelves.ensureUnusedCapacity(self.allocator, 1);
        const shelf = &self.shelves.items[index];
        // With n live allocations there are at most n + 1 free spans.
        try shelf.gaps.ensureTotalCapacity(self.allocator, shelf.live + 2);
        if (shelf.live == 0) {
            if (split) {
                const below: Shelf = .{ .top = shelf.top + h, .height = shelf.height - h };
                shelf.height = h;
                self.shelves.insertAssumeCapacity(index + 1, below);
            }
            shelf.gaps.clearRetainingCapacity();
            shelf.gaps.appendAssumeCapacity(.{ .left = 0, .right = self.size.width.value });
            shelf.max_gap = self.size.width.value;
        }
        const span = shelf.take(w, self.gpu);
        if (self.gpu) {
            self.last_shelf = if (shelf.height == h) index else null;
            self.last_width = w;
        }
        return self.commit(size, id, shelf.top, span, consecutive);
    }

    inline fn commit(self: *AtlasAllocator, size: Size, id: Id, top: i32, span: Span, consecutive: bool) Allocation {
        const bounds = Bounds.init(.init(.init(span.left), .init(top)), size);
        self.last_id = id.value;
        const record = Record{ .bounds = bounds, .reserved_right = span.right };
        if (consecutive) {
            if (self.dense.items.len == 0) self.dense_first = id.value;
            self.dense.appendAssumeCapacity(record);
            self.dense_count += 1;
        } else self.allocations.putAssumeCapacityNoClobber(id, record);
        self.allocated_area += area(size);
        return .{ .id = id, .rectangle = bounds };
    }

    fn area(size: Size) u64 {
        return @as(u64, @intCast(size.width.value)) * @as(u64, @intCast(size.height.value));
    }

    /// Double frees and IDs from an earlier page lifetime are harmless.
    pub fn deallocate(self: *AtlasAllocator, id: Id) bool {
        const record = if (self.denseRecord(id)) |slot| blk: {
            if (slot.state == .free) return false;
            const value = slot.*;
            slot.state = .free;
            self.dense_count -= 1;
            if (self.dense_count == 0) self.dense.clearRetainingCapacity();
            break :blk value;
        } else (self.allocations.fetchRemove(id) orelse return false).value;
        self.last_shelf = null;
        const bounds = record.bounds;
        self.allocated_area -= area(bounds.size);
        var lo: usize = 0;
        var hi = self.shelves.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.shelves.items[mid].top < bounds.top().value) lo = mid + 1 else hi = mid;
        }
        const shelf = &self.shelves.items[lo];
        std.debug.assert(shelf.top == bounds.top().value);
        shelf.release(.{ .left = bounds.left().value, .right = record.reserved_right });
        if (shelf.live != 0) return true;
        if (lo + 1 < self.shelves.items.len and self.shelves.items[lo + 1].live == 0) {
            var below = self.shelves.orderedRemove(lo + 1);
            shelf.height += below.height;
            below.gaps.deinit(self.allocator);
        }
        if (lo > 0 and self.shelves.items[lo - 1].live == 0) {
            var empty = self.shelves.orderedRemove(lo);
            self.shelves.items[lo - 1].height += empty.height;
            empty.gaps.deinit(self.allocator);
        }
        return true;
    }
};

const testing = std.testing;
const dims = a.deviceSize;

test "texture list reuses holes, iterates in both directions and transfers a drain" {
    var list = AtlasTextureList(u32).init();
    const gpa = testing.allocator;
    defer list.deinit(gpa);
    for (0..5) |i| try testing.expectEqual(i, try list.insert(gpa, @intCast(i * 2)));
    try testing.expectEqual(2, list.remove(1).?);
    try testing.expect(list.remove(1) == null and list.get(10) == null);
    try testing.expectEqual(4, list.remove(2).?);
    try testing.expectEqual(2, try list.insert(gpa, 99));
    var iter = list.iterMut();
    try testing.expectEqual(8, iter.nextBack().?.*);
    try testing.expectEqual(0, iter.next().?.*);
    iter.next().?.* = 1;
    try testing.expectEqual(6, iter.nextBack().?.*);
    try testing.expect(iter.next() == null);
    var drain = list.drain();
    defer drain.deinit(gpa);
    try testing.expectEqual(0, list.count());
    try testing.expectEqualSlices(?u32, &.{ 0, null, 1, 6, 8 }, drain.items);
    try testing.expectEqual(0, try list.insert(gpa, 5));
}

test "shelf gaps merge in both axes and stale IDs never free replacements" {
    try testing.expectError(error.InvalidAtlasSize, AtlasAllocator.init(testing.allocator, dims(-1, 5)));
    var packer = try AtlasAllocator.init(testing.allocator, dims(12, 8));
    defer packer.deinit();
    for ([_]Size{ dims(0, 2), dims(2, -1), dims(13, 1), dims(1, 9) }) |invalid| try testing.expect(try packer.allocate(invalid) == null);
    var blocks: [6]Allocation = undefined;
    for (&blocks) |*block| block.* = (try packer.allocate(dims(4, 4))).?;
    try testing.expect(try packer.allocate(dims(1, 1)) == null);
    for ([_]usize{ 0, 2, 1 }) |i| try testing.expect(packer.deallocate(blocks[i].id));
    const wide = (try packer.allocate(dims(12, 4))).?;
    try testing.expect(!packer.deallocate(blocks[0].id));
    try testing.expectEqual(wide.rectangle, packer.lookup(wide.id).?);
    try testing.expect(packer.retire(wide.id) and !packer.retire(wide.id));
    try testing.expect(packer.lookup(wide.id) == null and try packer.allocate(dims(1, 1)) == null);
    for (blocks[3..]) |block| try testing.expect(packer.deallocate(block.id));
    try testing.expect(packer.deallocate(wide.id));
    try testing.expectEqual(0, packer.allocated_area);
    const whole = (try packer.allocate(packer.size)).?;
    packer.clear();
    const next = (try packer.allocate(packer.size)).?;
    try testing.expect(!packer.deallocate(whole.id) and packer.deallocate(next.id));
}

test "randomized allocations agree with an independent occupancy bitmap" {
    var rng = std.Random.DefaultPrng.init(0x9ae123dc);
    const random = rng.random();
    var packer = try AtlasAllocator.init(testing.allocator, dims(64, 48));
    defer packer.deinit();
    var bitmap: [64 * 48]u32 = @splat(0);
    var live: std.ArrayList(Allocation) = .empty;
    defer live.deinit(testing.allocator);
    var area: u64 = 0;
    for (0..12000) |_| {
        const add = if (live.items.len == 0 or random.uintLessThan(u8, 100) < 64)
            try packer.allocate(dims(random.intRangeAtMost(i32, 1, 14), random.intRangeAtMost(i32, 1, 12)))
        else
            null;
        const block = add orelse live.swapRemove(random.uintLessThan(usize, live.items.len));
        const rect = block.rectangle;
        try testing.expect(rect.left().value >= 0 and rect.top().value >= 0 and rect.right().value <= 64 and rect.bottom().value <= 48);
        try testing.expectEqual(rect, packer.lookup(block.id).?);
        for (@intCast(rect.top().value)..@intCast(rect.bottom().value)) |y| {
            for (@intCast(rect.left().value)..@intCast(rect.right().value)) |x| {
                const cell = &bitmap[y * 64 + x];
                try testing.expectEqual(if (add != null) 0 else block.id.value, cell.*);
                cell.* = if (add != null) block.id.value else 0;
                if (add != null) area += 1 else area -= 1;
            }
        }
        if (add != null) try live.append(testing.allocator, block) else try testing.expect(packer.deallocate(block.id));
        try testing.expectEqual(area, packer.allocated_area);
    }
    for (live.items) |block| try testing.expect(packer.deallocate(block.id));
    try testing.expect(try packer.allocate(packer.size) != null);
}

test "GPU shelf selection, split tails and hole reuse match the pinned etagere trace" {
    // Generated independently by tools/atlas/reference.rs. Each hash covers
    // every tile origin, allocation failure and deallocation in the trace.
    const Stream = struct {
        state: u32 = 0x9e3779b9,
        fn next(self: *@This()) u32 {
            self.state = self.state *% 1664525 +% 1013904223;
            return self.state;
        }
    };
    var random: Stream = .{};
    const sizes = [_]i32{ 64, 513, 1024, 2048 };
    const totals = [_]usize{ 1, 104, 417, 1653 };
    const digests = [_]u64{ 0x04d71affb2e742bf, 0xbfbc332d5f1a4971, 0xe98655889ba0e29e, 0xc0d498015f4266c1 };
    for (sizes, totals, digests) |side, total, expected| {
        var atlas = try AtlasAllocator.initGpu(testing.allocator, dims(side, side));
        defer atlas.deinit();
        var live: std.ArrayList(Id) = .empty;
        defer live.deinit(testing.allocator);
        var hash: u64 = 0xcbf29ce484222325;
        for (0..32768) |_| {
            const choice = random.next();
            const code: u32 = if (live.items.len != 0 and choice >> 24 < 105) blk: {
                const index = random.next() % live.items.len;
                try testing.expect(atlas.deallocate(live.swapRemove(index)));
                break :blk 0xffffffff;
            } else blk: {
                const width: i32 = @intCast(1 + random.next() % 73);
                const height: i32 = @intCast(1 + random.next() % 137);
                const item = try atlas.allocate(dims(width, height)) orelse break :blk 0xfffffffe;
                try live.append(testing.allocator, item.id);
                try testing.expectEqual(dims(width, height), item.rectangle.size);
                const pos = item.rectangle.origin;
                break :blk (@as(u32, @intCast(pos.x.value)) << 16) | @as(u32, @intCast(pos.y.value));
            };
            hash = (hash ^ code) *% 0x100000001b3;
        }
        try testing.expectEqual(expected, hash);
        try testing.expectEqual(total, live.items.len);
        for (live.items) |id| try testing.expect(atlas.deallocate(id));
        try testing.expectEqual(0, atlas.allocated_area);
        try testing.expect(try atlas.allocate(dims(side, side)) != null);
    }
}

test "dense GPU shelf append preserves gaps, the final ID and allocation-free frees" {
    var failure = testing.FailingAllocator.init(testing.allocator, .{});
    var atlas = try AtlasAllocator.initGpu(failure.allocator(), dims(128, 64));
    defer atlas.deinit();
    atlas.last_id = std.math.maxInt(u32) - 6;
    try atlas.dense.ensureUnusedCapacity(atlas.allocator, 6);
    var blocks: [6]Allocation = undefined;
    blocks[0] = (try atlas.allocate(dims(20, 14))).?;
    try atlas.shelves.items[0].gaps.ensureTotalCapacity(atlas.allocator, 7);
    failure.fail_index = failure.alloc_index;
    failure.resize_fail_index = failure.resize_index;
    // Heights share the same rounded shelf. The last span absorbs exactly
    // eight trailing pixels, leaving a free shelf beneath the full row.
    for (blocks[1..], 1..) |*block, i| {
        block.* = (try atlas.allocate(dims(20, @intCast(9 + i)))).?;
        try testing.expectEqual(i * 20, @as(usize, @intCast(block.rectangle.left().value)));
        try testing.expectEqual(0, block.rectangle.top().value);
    }
    try testing.expectEqual(0, atlas.shelves.items[0].max_gap);
    try testing.expectEqual(std.math.maxInt(u32), blocks[5].id.value);
    try testing.expectError(error.AtlasIdExhausted, atlas.allocate(dims(20, 12)));
    for ([_]usize{ 4, 2, 0, 3, 1, 5 }) |i| {
        const item = blocks[i];
        try testing.expectEqual(item.rectangle, atlas.lookup(item.id).?);
        try testing.expect(atlas.deallocate(item.id));
    }
    try testing.expectEqual(0, atlas.allocated_area);
    try testing.expectEqual(0, atlas.count());
    try testing.expect(!failure.has_induced_failure);
}

test "GPU dense rectangles and shelf hints agree with full scans under interleaved retirement" {
    const Pair = struct { tile: Allocation, other: Id, retired: bool = false };
    var fast = try AtlasAllocator.initGpu(testing.allocator, dims(256, 192));
    defer fast.deinit();
    var scan = try AtlasAllocator.initGpu(testing.allocator, fast.size);
    defer scan.deinit();
    var rows: [256]Pair = undefined;
    var len: usize = 0;
    var rng = std.Random.DefaultPrng.init(0xa108ce ^ @as(u64, testing.random_seed));
    const random = rng.random();
    for (0..12000) |step| {
        if (step % 751 == 0) {
            fast.clear();
            scan.clear();
            len = 0;
        }
        const add = len == 0 or (len < rows.len and random.uintLessThan(u8, 100) < 62);
        if (add) {
            // Alternate runs of equal-height, increasing widths with
            // narrower requests and oversized rows that require a scan.
            const w: i32 = if (step % 23 < 15) @intCast(3 + step % 15) else random.intRangeAtMost(i32, 1, 49);
            const h: i32 = if (step % 23 < 15) 8 else random.intRangeAtMost(i32, 1, 43);
            const size = dims(w, h);
            scan.last_shelf = null;
            // Gaps drive the reference into sparse storage. Vary the
            // optimized allocator's ID stream independently of placement.
            scan.last_id += 1;
            if (step % 347 == 0) fast.last_id += 3;
            const actual = try fast.allocate(size);
            const expected = try scan.allocate(size);
            try testing.expectEqual(expected == null, actual == null);
            if (actual) |block| {
                try testing.expectEqual(expected.?.rectangle, block.rectangle);
                rows[len] = .{ .tile = block, .other = expected.?.id };
                len += 1;
            }
        } else {
            const i = random.uintLessThan(usize, len);
            const item = rows[i];
            if (!item.retired and random.boolean()) {
                try testing.expect(fast.retire(item.tile.id) and scan.retire(item.other));
                try testing.expect(!fast.retire(item.tile.id));
                rows[i].retired = true;
            } else {
                try testing.expect(fast.deallocate(item.tile.id) and scan.deallocate(item.other));
                try testing.expect(!fast.deallocate(item.tile.id));
                len -= 1;
                rows[i] = rows[len];
            }
            try testing.expect(fast.lookup(item.tile.id) == null);
        }
        try testing.expectEqual(len, fast.count());
        try testing.expectEqual(len, scan.count());
        try testing.expectEqual(scan.allocated_area, fast.allocated_area);
        if (len != 0) {
            const probe = rows[random.uintLessThan(usize, len)];
            const expected: ?Bounds = if (probe.retired) null else probe.tile.rectangle;
            try testing.expectEqual(expected, fast.lookup(probe.tile.id));
            try testing.expectEqual(expected, scan.lookup(probe.other));
        }
    }
}

test "GPU dense range restarts beside older sparse IDs and rejects wrapped IDs" {
    var page = try AtlasAllocator.initGpu(testing.allocator, dims(128, 32));
    defer page.deinit();
    const size = dims(7, 7);
    const first = (try page.allocate(size)).?;
    page.last_id += 5;
    const sparse = (try page.allocate(size)).?;
    try testing.expectEqual(1, page.allocations.count());
    try testing.expect(page.deallocate(first.id));
    page.last_id = std.math.maxInt(u32) - 2;
    const high = (try page.allocate(size)).?;
    const last = (try page.allocate(size)).?;
    try testing.expectEqual(2, page.dense.items.len);
    try testing.expectError(error.AtlasIdExhausted, page.allocate(size));
    try testing.expectEqual(sparse.rectangle, page.lookup(sparse.id).?);
    try testing.expect(page.lookup(.deserialize(0)) == null and page.lookup(first.id) == null);
    try testing.expect(page.retire(high.id) and page.retire(sparse.id));
    try testing.expectEqual(3, page.count());
    try testing.expectEqual(last.rectangle, page.lookup(last.id).?);
    try testing.expect(page.deallocate(sparse.id) and page.deallocate(last.id) and page.deallocate(high.id));
    try testing.expectEqual(0, page.count());
    try testing.expectEqual(0, page.allocated_area);
}

test "GPU allocation failures preserve live and retired records across dense and sparse growth" {
    const Exercise = struct {
        fn run(allocator: Allocator) !void {
            var page = try AtlasAllocator.initGpu(allocator, dims(256, 128));
            defer page.deinit();
            var items: [72]Allocation = undefined;
            for (&items, 0..) |*item, i| {
                if (i == items.len / 2) page.last_id += 1;
                const previous = page.last_id;
                item.* = (page.allocate(dims(11, 8)) catch |err| {
                    try testing.expectEqual(previous, page.last_id);
                    try testing.expectEqual(i, page.count());
                    try testing.expectEqual(i * 11 * 8, page.allocated_area);
                    for (items[0..i], 0..) |saved, j| {
                        const want: ?Bounds = if (j % 5 == 0) null else saved.rectangle;
                        try testing.expectEqual(want, page.lookup(saved.id));
                        try testing.expect(page.deallocate(saved.id));
                    }
                    try testing.expectEqual(0, page.count());
                    return err;
                }).?;
                if (i % 5 == 0) try testing.expect(page.retire(item.id));
            }
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Exercise.run, .{});
}
