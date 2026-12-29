//! Zig rewrite under Apache-2.0 of the allocator-facing parts of
//! crates/gpui/src/{atlas,platform}.rs at zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37. Native shelf packing replaces
//! etagere. A sorted row of free spans supports arbitrary deallocation, and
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

    fn width(self: Span) i32 {
        return self.right - self.left;
    }
};

const Shelf = struct {
    top: i32,
    height: i32,
    live: usize = 0,
    max_gap: i32 = 0,
    gaps: std.ArrayList(Span) = .empty,

    fn updateMax(self: *Shelf) void {
        self.max_gap = 0;
        for (self.gaps.items) |gap| self.max_gap = @max(self.max_gap, gap.width());
    }

    fn take(self: *Shelf, width: i32) i32 {
        var best: ?usize = null;
        for (self.gaps.items, 0..) |span, i| {
            if (span.width() < width) continue;
            if (best == null or span.width() < self.gaps.items[best.?].width()) best = i;
            if (span.width() == width) break;
        }
        const gap = &self.gaps.items[best.?];
        const x = gap.left;
        const largest = gap.width() == self.max_gap;
        gap.left += width;
        if (gap.left == gap.right) _ = self.gaps.orderedRemove(best.?);
        if (largest) self.updateMax();
        self.live += 1;
        return x;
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
        } else self.gaps.insertAssumeCapacity(index, merged);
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
    allocations: std.AutoHashMapUnmanaged(Id, Record) = .empty,
    allocated_area: u64 = 0,
    last_id: u32 = 0,

    const Record = struct { bounds: Bounds, retired: bool = false };

    pub fn init(allocator: Allocator, size: Size) !AtlasAllocator {
        if (size.width.value <= 0 or size.height.value <= 0) return error.InvalidAtlasSize;
        return .{ .allocator = allocator, .size = size };
    }

    pub fn deinit(self: *AtlasAllocator) void {
        self.clear();
        self.shelves.deinit(self.allocator);
        self.allocations.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn clear(self: *AtlasAllocator) void {
        for (self.shelves.items) |*shelf| shelf.gaps.deinit(self.allocator);
        self.shelves.clearRetainingCapacity();
        self.allocations.clearRetainingCapacity();
        self.allocated_area = 0;
    }

    pub fn count(self: *const AtlasAllocator) usize {
        return self.allocations.count();
    }

    pub fn lookup(self: *const AtlasAllocator, id: Id) ?Bounds {
        const record = self.allocations.get(id) orelse return null;
        return if (record.retired) null else record.bounds;
    }

    /// Invalidate a handle immediately while its pixels remain in flight.
    pub fn retire(self: *AtlasAllocator, id: Id) bool {
        const record = self.allocations.getPtr(id) orelse return false;
        if (record.retired) return false;
        record.retired = true;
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
        const h = size.height.value;
        if (w <= 0 or h <= 0 or w > self.size.width.value or h > self.size.height.value) return null;
        if (self.shelves.items.len == 0) try self.shelves.append(self.allocator, .{ .top = 0, .height = self.size.height.value });
        const index = self.select(w, h) orelse return null;
        if (self.last_id == std.math.maxInt(u32)) return error.AtlasIdExhausted;

        try self.allocations.ensureUnusedCapacity(self.allocator, 1);
        const split = self.shelves.items[index].live == 0 and self.shelves.items[index].height > h;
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
        const left = shelf.take(w);
        const bounds = Bounds.init(.init(.init(left), .init(shelf.top)), size);
        self.last_id += 1;
        const id = Id.deserialize(self.last_id);
        self.allocations.putAssumeCapacityNoClobber(id, .{ .bounds = bounds });
        self.allocated_area += area(size);
        return .{ .id = id, .rectangle = bounds };
    }

    fn area(size: Size) u64 {
        return @as(u64, @intCast(size.width.value)) * @as(u64, @intCast(size.height.value));
    }

    /// Double frees and IDs from an earlier page lifetime are harmless.
    pub fn deallocate(self: *AtlasAllocator, id: Id) bool {
        const record = (self.allocations.fetchRemove(id) orelse return false).value;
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
        shelf.release(.{ .left = bounds.left().value, .right = bounds.right().value });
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
