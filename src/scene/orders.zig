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
    raw: bool = false,

    inline fn matches(self: *const Entry, bounds: *const Rect, kind: Kind, limit: Kind) bool {
        // Exact input bits preserve signed zero and do not trust a hash.
        comptime std.debug.assert(@sizeOf(Rect) == 4 * @sizeOf(f32));
        return !self.raw and self.kind == kind and self.limit == limit and
            std.mem.eql(u8, std.mem.asBytes(&self.bounds), std.mem.asBytes(bounds));
    }
};

/// Bounded to 384 KiB of additional storage per scene on all targets.
pub const Orders = Index(16384);

fn Index(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        pub const InsertError = Tree.InsertError;

        tree: spatial.SceneIndex,
        // Small layers should not need another allocation. Move the whole
        // run to contiguous storage when it grows past the inline slots.
        small: [2]Entry = undefined,
        entries: []Entry = &.{},
        known: usize = 0,
        cursor: usize = 0,
        live: usize = 0,
        // Raw entries share one exact mask until the last raw entry is
        // invalidated. A leading run of clipped entries has no such dependency.
        mask: ?Rect = null,
        first_raw: usize = capacity,

        pub fn init(a: Allocator) Self {
            return .{ .tree = .init(a) };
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
                const clipped = if (prior.raw) prior.bounds.intersect(self.mask.?) else prior.bounds;
                try self.tree.replay(clipped, prior.kind, prior.limit, prior.order);
            }
        }

        /// Reuse clipping and ordering together. A miss consumes nothing,
        /// including when the new input is invisible or reservation fails.
        pub inline fn reuseDirect(self: *Self, bounds: *const Rect, mask: *const Rect, comptime kind: Kind) ?u32 {
            if (self.cursor >= self.known) return null;
            const old = &self.buffer()[self.cursor];
            if (!old.raw or old.kind != kind or
                !std.mem.eql(u8, std.mem.asBytes(&old.bounds), std.mem.asBytes(bounds)) or
                !std.mem.eql(u8, std.mem.asBytes(&self.mask.?), std.mem.asBytes(mask))) return null;
            self.cursor += 1;
            return old.order;
        }

        /// Call only for an instance for which clipping produced a visible
        /// rectangle. Keep just the original inputs for the common mask.
        pub noinline fn insertDirect(self: *Self, clipped: Rect, bounds: Rect, mask: Rect, kind: Kind) InsertError!u32 {
            const n = self.cursor;
            const order = try self.insert(clipped, kind, kind.maxSharedKind());
            if (n >= capacity) return order;
            if (self.mask == null) self.mask = mask;
            if (std.mem.eql(u8, std.mem.asBytes(&self.mask.?), std.mem.asBytes(&mask))) {
                const entry = &self.buffer()[n];
                const expected = bounds.intersect(mask);
                std.debug.assert(std.mem.eql(u8, std.mem.asBytes(&expected), std.mem.asBytes(&clipped)));
                entry.bounds = bounds;
                entry.raw = true;
                self.first_raw = @min(n, self.first_raw);
            }
            return order;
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
                if (n <= self.first_raw) {
                    self.first_raw = capacity;
                    self.mask = null;
                }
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

test "scene orders verify the raw mask and reclip the prefix before any spatial query" {
    try t.expect(@sizeOf(Entry) <= 24);
    var index = Orders.init(t.allocator);
    defer index.deinit();
    const mask = box(0, 0, 9, 12);
    const wide = box(-20, -2, 40, 32);
    const clipped = wide.intersect(mask);
    try t.expectEqual(1, try index.insertDirect(clipped, wide, mask, .underline));
    index.clear();
    // A changed input must not consume the current record, even if it
    // would have produced the same clipped rectangle.
    try t.expectEqual(null, index.reuseDirect(&wide, &mask, .quad));
    try t.expectEqual(null, index.reuseDirect(&wide, &box(-0.0, 0, 9, 12), .underline));
    try t.expectEqual(null, index.reuseDirect(&clipped, &mask, .underline));
    try t.expectEqual(0, index.cursor);
    try t.expectEqual(1, index.reuseDirect(&wide, &mask, .underline).?);
    try t.expectEqual(0, index.live);
    try t.expectEqual(1, try index.insert(box(10, 0, 2, 2), .quad, .quad));
    try t.expectEqual(2, try index.insert(box(8, 0, 2, 2), .quad, .quad));
    // A caller providing only a clipped rect must never match a raw
    // record merely because its bytes equal the unclipped input.
    index.clear();
    try t.expectEqual(1, try index.insert(wide, .underline, .underline));
    try t.expectEqual(2, try index.insert(box(10, 0, 2, 2), .quad, .quad));
}

test "scene orders retain one mask through mixed prefix hits and change it only after invalidation" {
    var index = Index(8).init(t.allocator);
    defer index.deinit();
    const left = box(0, 0, 9, 12);
    const right = box(11, 0, 9, 12);
    const wide = box(-20, -2, 40, 32);
    try t.expectEqual(1, try index.insertDirect(left, wide, left, .underline));
    try t.expectEqual(1, try index.insertDirect(right, wide, right, .quad));
    index.clear();
    try t.expectEqual(1, index.reuseDirect(&wide, &left, .underline).?);
    try t.expectEqual(null, index.reuseDirect(&wide, &right, .quad));
    try t.expectEqual(1, try index.insertDirect(right, wide, right, .quad));
    try t.expectEqual(0, index.live);
    try t.expectEqual(2, try index.insert(left, .quad, .quad));
    index.clear();
    try t.expectEqual(1, try index.insertDirect(right, wide, right, .underline));
    index.clear();
    try t.expectEqual(null, index.reuseDirect(&wide, &left, .underline));
    try t.expectEqual(1, index.reuseDirect(&wide, &right, .underline).?);
    try t.expectEqual(1, try index.insert(left, .quad, .quad));
}

test "raw mask follows the surviving prefix even after a leading clipped draw" {
    var index = Index(8).init(t.allocator);
    defer index.deinit();
    const a = box(0, 0, 9, 12);
    const b = box(11, 0, 9, 12);
    const wide = box(-20, -2, 40, 32);
    const lead = box(40, 0, 2, 2);
    _ = try index.insertDirect(a, wide, a, .underline);
    for ([_]Rect{ b, a, b }) |next| {
        index.clear();
        _ = try index.insert(lead, .quad, .quad);
        _ = try index.insertDirect(next, wide, next, .underline);
        index.clear();
        _ = try index.insert(lead, .quad, .quad);
        try t.expectEqual(1, index.reuseDirect(&wide, &next, .underline).?);
        try t.expectEqual(0, index.live);
        try t.expectEqual(2, try index.insert(next, .quad, .quad));
    }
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

test "scene orders rebuild a clipped prefix across promotion before a changed suffix" {
    var index = Orders.init(t.allocator);
    defer index.deinit();
    var fresh = Tree.init(t.allocator);
    defer fresh.deinit();
    const mask = box(-4, -5, 100, 100);
    const kinds = [_]Kind{ .quad, .shadow, .monochrome_sprite, .path, .subpixel_sprite };
    for ([_]usize{ 0, 1031, 1025, 1024, 1023, 513, 65, 8, 1 }, 0..) |prefix, frame| {
        index.clear();
        fresh.clear();
        for (0..1100) |i| {
            const x: f32 = @floatFromInt(i * 37 % 101);
            const y: f32 = @floatFromInt(i * 53 % 99);
            const raw = if (frame != 0 and i == prefix) box(-8, -8, 120, 120) else box(x - 9, y - 9, 13.25, 15.5);
            const r = raw.intersect(mask);
            const kind = kinds[i % kinds.len];
            const expected = try fresh.insert(r, kind, kind.maxSharedKind());
            const actual = if (i % 2 == 0) switch (kind) {
                inline else => |k| index.reuseDirect(&raw, &mask, k) orelse try index.insertDirect(r, raw, mask, k),
            } else try index.insert(r, kind, kind.maxSharedKind());
            try t.expectEqual(expected, actual);
            try t.expectEqual(if (i < prefix) 0 else i + 1, index.live);
        }
    }
}

test "scene orders retry from the first missing band without duplicating a restored prefix" {
    var failure = t.FailingAllocator.init(t.allocator, .{});
    var index = Orders.init(failure.allocator());
    defer index.deinit();
    const r = box(0, 0, 6, 5);
    for (0..2) |frame| {
        for (0..37) |_| try t.expectEqual(1, try index.insert(r, .quad, .quad));
        for (0..17) |i| try t.expectEqual(i + 1, try index.insert(r, .monochrome_sprite, .underline));
        if (frame == 0) {
            index.clear();
            // Drop only the index storage. Preserve the verified order history.
            index.tree.deinit();
            index.tree = .init(failure.allocator());
        }
    }
    failure.fail_index = failure.alloc_index + 1;
    try t.expectError(error.OutOfMemory, index.insert(r, .quad, .quad));
    try t.expectEqual(37, index.live);
    try t.expectEqual(54, index.cursor);
    failure.fail_index = std.math.maxInt(usize);
    try t.expectEqual(18, try index.insert(r, .quad, .quad));
    try t.expectEqual(55, index.live);
    try t.expectEqual(19, try index.insert(r, .quad, .shadow));
}
