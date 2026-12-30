//! Consecutive frames often paint the same geometry with different colors,
//! textures or text. Order depends only on the clipped rectangles and kind
//! pairs in insertion order. Reuse exactly the matching prefix. A miss
//! materializes that prefix in the spatial index before adding anything new.
//! This cache owns no primitives or platform resources.
const std = @import("std");
const geometry = @import("../geometry.zig");
const spatial = @import("../bounds_tree.zig");
const Rect = geometry.Bounds(geometry.ScaledPixels);
const Kind = spatial.PrimitiveKind;
const Tree = spatial.BoundsTree;
const Allocator = std.mem.Allocator;

const Entry = struct {
    bounds: Rect,
    kind: Kind,
    limit: Kind,
    order: u32,

    inline fn matches(self: *const Entry, bounds: *const Rect, kind: Kind, limit: Kind) bool {
        // Exact input bits preserve signed zero and do not trust a hash.
        comptime std.debug.assert(@sizeOf(Rect) == 4 * @sizeOf(f32));
        return self.kind == kind and self.limit == limit and
            std.mem.eql(u8, std.mem.asBytes(&self.bounds), std.mem.asBytes(bounds));
    }
};

/// Bounded to 384 KiB of additional storage per scene on all targets.
pub const Orders = Index(16384);

fn Index(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        pub const InsertError = Tree.InsertError;

        tree: Tree,
        // Small layers should not need another allocation. Move the whole
        // run to contiguous storage when it grows past the inline slots.
        small: [2]Entry = undefined,
        entries: []Entry = &.{},
        known: usize = 0,
        cursor: usize = 0,
        live: usize = 0,

        pub fn init(a: Allocator) Self {
            return .{ .tree = Tree.init(a) };
        }
        pub fn deinit(self: *Self) void {
            self.tree.allocator.free(self.entries);
            self.tree.deinit();
            self.* = undefined;
        }
        pub fn clear(self: *Self) void {
            if (self.live != 0) self.tree.clear();
            self.live = 0;
            self.cursor = 0;
        }
        inline fn buffer(self: *Self) []Entry {
            return if (self.entries.len == 0) &self.small else self.entries;
        }

        noinline fn grow(self: *Self) Allocator.Error!void {
            const next = try self.tree.allocator.alloc(Entry, @min(capacity, @max(16, self.entries.len * 2)));
            @memcpy(next[0..self.known], self.buffer()[0..self.known]);
            self.tree.allocator.free(self.entries);
            self.entries = next;
        }

        /// After any failure, live counts exactly the entries already in
        /// the tree. Retrying resumes there. A clear forgets partial work.
        noinline fn catchUp(self: *Self) InsertError!void {
            const history = self.buffer();
            while (self.live < self.cursor) : (self.live += 1) {
                const prior = &history[self.live];
                const actual = try self.tree.insert(prior.bounds, prior.kind, prior.limit);
                std.debug.assert(actual == prior.order);
            }
        }

        pub fn insert(self: *Self, bounds: Rect, kind: Kind, limit: Kind) InsertError!u32 {
            const n = self.cursor;
            if (n < self.known) {
                const old = &self.buffer()[n];
                if (old.matches(&bounds, kind, limit)) {
                    self.cursor = n + 1;
                    return old.order;
                }
                // Every later result might depend on this change.
                self.known = n;
            }
            return self.append(bounds, kind, limit);
        }

        noinline fn append(self: *Self, bounds: Rect, kind: Kind, limit: Kind) InsertError!u32 {
            const n = self.cursor;
            if (self.live != n) try self.catchUp();
            if (n < capacity and n == self.buffer().len) try self.grow();
            const order = try self.tree.insert(bounds, kind, limit);
            if (n < capacity) {
                self.buffer()[n] = .{ .bounds = bounds, .kind = kind, .limit = limit, .order = order };
                self.known = n + 1;
            }
            self.cursor = n + 1;
            self.live = n + 1;
            return order;
        }
    };
}

const t = std.testing;
fn box(x: f32, y: f32, w: f32, h: f32) Rect {
    return .init(.init(.init(x), .init(y)), .init(.init(w), .init(h)));
}

test "scene orders reuse only a bit-exact common prefix and materialize before divergence" {
    var index = Orders.init(t.allocator);
    defer index.deinit();
    const r = box(0, 1, 16, 17);
    const changed = box(20, 1, 16, 17);
    for (0..2) |pass| {
        index.clear();
        for (0..37) |n| try t.expectEqual(n + 1, try index.insert(r, .quad, .shadow));
        try t.expectEqual(if (pass == 0) @as(usize, 37) else 0, index.live);
    }
    index.clear();
    try t.expectEqual(1, try index.insert(r, .quad, .shadow));
    try t.expectEqual(1, try index.insert(changed, .quad, .shadow));
    try t.expectEqual(2, try index.insert(r, .quad, .shadow));
    try t.expectEqual(3, index.live);
    index.clear();
    try t.expectEqual(1, try index.insert(r, .quad, .shadow));
    try t.expectEqual(1, try index.insert(changed, .quad, .shadow));
    try t.expectEqual(0, index.live);
    try t.expectEqual(1, try index.insert(r, .quad, .quad));
    try t.expectEqual(3, index.live);
    index.clear();
    try t.expectEqual(1, try index.insert(r, .path, .shadow));
    try t.expectEqual(2, try index.insert(r, .quad, .quad));
    index.clear();
    try t.expectEqual(1, try index.insert(box(-0.0, 1, 16, 17), .path, .shadow));
    try t.expectEqual(1, index.live);
}

test "scene orders agree with a fresh spatial tree across changes, shorter frames and the cache limit" {
    const Input = struct { r: Rect, k: Kind, limit: Kind };
    var history: [180]Input = undefined;
    var index = Index(64).init(t.allocator);
    defer index.deinit();
    var fresh = Tree.init(t.allocator);
    defer fresh.deinit();
    var gen = std.Random.DefaultPrng.init(0xbad5ea15);
    const rng = gen.random();
    for (0..256) |frame| {
        const split = if (frame == 0) 0 else rng.uintLessThan(usize, history.len);
        for (history[split..]) |*item| {
            const x: f32 = @floatFromInt(rng.int(i8));
            const y: f32 = @floatFromInt(rng.int(i8));
            item.* = .{
                .r = box(x, y, @floatFromInt(rng.int(u6)), @floatFromInt(rng.int(u6))),
                .k = @fromBackingInt(rng.uintLessThan(u8, 9)),
                .limit = @fromBackingInt(rng.uintLessThan(u8, 9)),
            };
        }
        index.clear();
        if (frame % 5 == 0) index.clear();
        fresh.clear();
        for (history[0..rng.uintLessThan(usize, history.len + 1)]) |item| {
            try t.expectEqual(try fresh.insert(item.r, item.k, item.limit), try index.insert(item.r, item.k, item.limit));
        }
        try t.expect(index.entries.len <= 64 and index.known <= 64);
    }
}

test "scene order cache growth failure after replay preserves the prefix for retry" {
    var failure = t.FailingAllocator.init(t.allocator, .{ .resize_fail_index = 0 });
    var index = Orders.init(failure.allocator());
    defer index.deinit();
    const r = box(-1.5, -2.5, 20, 21);
    for (0..16) |i| try t.expectEqual(i + 1, try index.insert(r, .path, .quad));
    index.clear();
    failure.fail_index = failure.alloc_index;
    for (0..16) |i| try t.expectEqual(i + 1, try index.insert(r, .path, .quad));
    try t.expectEqual(0, index.live);
    try t.expectError(error.OutOfMemory, index.insert(r, .path, .quad));
    try t.expectEqual(16, index.cursor);
    failure.fail_index = std.math.maxInt(usize);
    try t.expectEqual(17, try index.insert(r, .path, .quad));
    try t.expectEqual(18, try index.insert(r, .path, .quad));
}
