//! Edit a retained sequence and check every visible order in every frame
//! against a fresh integer scan, with no cache or spatial index.
const std = @import("std");
const builtin = @import("builtin");
const Kind = @import("../bounds_tree.zig").PrimitiveKind;
const Orders = @import("../scene/orders.zig").Orders;
const g = @import("../geometry.zig");
const Rect = g.Bounds(g.ScaledPixels);

pub const trace_limit = 128;
const capacity = 16;
const Action = enum(u3) { repeat, resize, move, change_kind, change_limit, clip, toggle, copy };

/// Signed coordinates in quarter pixels, with exclusive right/bottom edges.
const Box = struct {
    l: i16,
    t: i16,
    r: i16,
    b: i16,

    fn pixels(x: i16) g.ScaledPixels {
        return .init(@as(f32, @floatFromInt(x)) / 4);
    }
    fn rect(self: Box) Rect {
        return .init(.init(pixels(self.l), pixels(self.t)), .init(pixels(self.r - self.l), pixels(self.b - self.t)));
    }
    fn intersection(self: Box, mask: Box) ?Box {
        const part: Box = .{
            .l = @max(self.l, mask.l),
            .t = @max(self.t, mask.t),
            .r = @min(self.r, mask.r),
            .b = @min(self.b, mask.b),
        };
        if (part.l >= part.r or part.t >= part.b) return null;
        return part;
    }
};

const Draw = struct {
    box: Box,
    mask: Box = .{ .l = -12, .t = -6, .r = 16, .b = 12 },
    kind: u8,
    limit: u8,
    raw: bool,

    fn sharing(self: Draw) u8 {
        if (!self.raw) return self.limit;
        // The three sprite kinds cannot share an order with themselves.
        return switch (self.kind) {
            4, 5, 6 => self.kind - 1,
            else => self.kind,
        };
    }
};

const Record = struct { visible: Box, kind: u8, order: u32 };

fn check(cache: *Orders, draws: []const Draw) !void {
    cache.clear();
    var records: [capacity]Record = undefined;
    var count: usize = 0;
    for (draws) |draw| {
        const kind: Kind = @fromBackingInt(draw.kind);
        const box = draw.box.rect();
        const mask = draw.mask.rect();
        const reused = if (draw.raw) switch (kind) {
            inline else => |k| cache.reuseDirect(&box, &mask, k),
        } else null;
        const part = draw.box.intersection(draw.mask) orelse {
            if (reused != null) return error.InvisibleCacheHit;
            continue;
        };
        var expected: u32 = 1;
        for (records[0..count]) |prior| {
            if (part.intersection(prior.visible) != null) {
                const blocked = prior.kind > draw.sharing();
                expected = @max(expected, prior.order + @as(u32, @intFromBool(blocked)));
            }
        }
        const clipped = box.intersect(mask);
        const actual = if (draw.raw)
            reused orelse try cache.insertDirect(clipped, box, mask, kind)
        else
            try cache.insert(clipped, kind, @fromBackingInt(draw.limit));
        if (actual != expected) return error.WrongCachedOrder;
        records[count] = .{ .visible = part, .kind = draw.kind, .order = expected };
        count += 1;
    }
    if (cache.cursor != count) return error.WrongVisibleCount;
}

pub fn replay(bytes: []const u8) !void {
    if (bytes.len > trace_limit) return error.TraceTooLong;
    const allocator = if (builtin.is_test) std.testing.allocator else if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator;
    var cache = Orders.init(allocator);
    defer cache.deinit();
    var draws: [capacity]Draw = undefined;
    for (&draws, 0..) |*d, i| {
        const x: i16 = @as(i16, @intCast(i % 4)) * 5 - 9;
        const y: i16 = @as(i16, @intCast(i / 4)) * 3 - 5;
        d.* = .{
            .box = .{ .l = x, .t = y, .r = x + 10, .b = y + 6 },
            .kind = @intCast(i % 9),
            .limit = @intCast((8 + i * 5) % 9),
            .raw = i % 3 != 0,
        };
    }
    var len: usize = capacity;
    try check(&cache, &draws);
    for (bytes, 0..) |byte, i| {
        errdefer if (!builtin.is_test) std.debug.print("replay with zig build verify-run -- scene-replay {x}\n", .{bytes[0 .. i + 1]});
        const op: Action = @fromBackingInt(@truncate(byte));
        const arg = byte >> 3;
        const slot = arg % capacity;
        const d = &draws[slot];
        const reverse = arg >= capacity;
        switch (op) {
            .repeat => {},
            .resize => len = arg % (capacity + 1),
            .move => {
                const step: i16 = if (reverse) -5 else 5;
                d.box.l += step;
                d.box.r += step;
            },
            .change_kind => d.kind = (d.kind + @as(u8, if (reverse) 8 else 1)) % 9,
            .change_limit => d.limit = (d.limit + @as(u8, if (reverse) 8 else 1)) % 9,
            .clip => {
                d.mask.l += if (reverse) @as(i16, -5) else 5;
                d.mask.r = d.mask.l + 28;
            },
            .toggle => d.raw = !d.raw,
            .copy => d.* = draws[if (reverse) (slot + 1) % capacity else (slot + capacity - 1) % capacity],
        }
        try check(&cache, draws[0..len]);
    }
}

fn fuzzScene(_: void, smith: *std.testing.Smith) !void {
    var bytes: [trace_limit]u8 = undefined;
    const len = smith.slice(&bytes);
    try replay(bytes[0..len]);
}

test "scene replay skips a cached raw draw when its mask moves past the edge" {
    // Slot one spans [-4, 6). Moving the mask four times takes its
    // left edge from -12 to 8. Restore the mask and repeat the frame.
    try replay("\x0d\x0d\x0d\x0d\x00\x8d\x8d\x8d\x8d\x00");
    try replay("");
    try std.testing.expectError(error.TraceTooLong, replay(&@as([trace_limit + 1]u8, @splat(0))));
}

test "verification scene fuzz with changing masks, hidden slots and duplicate draws" {
    const all = "\xff\xff\xff\xff";
    try std.testing.fuzz({}, fuzzScene, .{ .corpus = &.{
        all ++ "\x00\x19\x0d\x0d\x0d\x81\x1e\x10\x1c\x8d",
        all ++ "\x07\x0f\x17\x9f\x21\x01\x81\x00\x02\x82",
        all ++ "\x05\x06\x05\x03\x04\x00\x86\x85\x85\x00",
    } });
}
