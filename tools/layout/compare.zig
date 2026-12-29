//! Replay the trees produced by cases.rs through the public layout API.
const std = @import("std");
const g = @import("src/geometry.zig");
const l = @import("src/layout.zig");

const Node = struct {
    parent: u8,
    text: u8,
    style: l.LayoutStyle,
};

const Stream = struct {
    bytes: []const u8,

    fn take(self: *Stream, n: usize) []const u8 {
        defer self.bytes = self.bytes[n..];
        return self.bytes[0..n];
    }

    fn read(self: *Stream, comptime T: type) T {
        if (T == f32) return @bitCast(self.read(u32));
        if (T == g.Pixels) return g.px(self.read(f32));
        if (T == g.AbsoluteLength) return switch (self.read(u8)) {
            0 => .{ .pixels = self.read(g.Pixels) },
            1 => .{ .rems = g.rems(self.read(f32)) },
            else => unreachable,
        };
        if (T == g.DefiniteLength) return if (self.bytes[0] == 2) blk: {
            _ = self.read(u8);
            break :blk .{ .fraction = self.read(f32) };
        } else .{ .absolute = self.read(g.AbsoluteLength) };
        if (T == g.Length) return if (self.bytes[0] == 3) blk: {
            _ = self.read(u8);
            break :blk .auto;
        } else .{ .definite = self.read(g.DefiniteLength) };
        if (T == l.GridTemplate) return .{ .repeat = self.read(u8), .min_size = self.read(l.GridTemplateMinSize) };
        if (T == g.GridPlacement) return switch (self.read(u8)) {
            0 => .auto,
            1 => .{ .line = self.read(i16) },
            2 => .{ .span = self.read(u16) },
            else => unreachable,
        };
        if (T == l.AvailableSpace) return switch (self.read(u8)) {
            0 => .min_content,
            1 => .max_content,
            2 => .{ .definite = self.read(g.Pixels) },
            else => unreachable,
        };
        return switch (@typeInfo(T)) {
            .int => std.mem.readInt(T, self.take(@sizeOf(T))[0..@sizeOf(T)], .little),
            .@"enum" => @fromBackingInt(@intCast(self.read(u8))),
            .optional => |o| if (self.read(u8) == 1) self.read(o.child) else null,
            .@"struct" => |s| blk: {
                var record: T = undefined;
                inline for (s.field_names) |name| {
                    @field(record, name) = self.read(@FieldType(T, name));
                }
                break :blk record;
            },
            else => @compileError("unexpected wire type " ++ @typeName(T)),
        };
    }
};

fn reuse(a: *u8, b: *u8) bool {
    return a.* == b.*;
}

fn measure(key: *const u8, known: l.KnownDimensions, space: l.Constraints, _: bool, _: void) l.LeafMeasurement {
    const cell = 2.25 + @as(f32, @floatFromInt(key.* % 7));
    const natural = cell * @as(f32, @floatFromInt(key.*));
    const width = known.width orelse switch (space.width) {
        .min_content => g.px(cell),
        .max_content => g.px(natural),
        .definite => |w| g.px(@min(w.value, natural)),
    };
    const lines = @max(1, @ceil(natural / @max(width.value, cell)));
    return .{
        .size = .init(width, known.height orelse g.px(lines * (cell + 6.5))),
        .first_baseline = g.px(cell + 2.5),
    };
}

test "layout differential against pinned GPUI" {
    const alloc = std.testing.allocator;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "cases.bin", alloc, .limited(512 * 1024 * 1024));
    defer alloc.free(bytes);
    var reader = Stream{ .bytes = bytes };
    const seed = reader.read(u64);
    var trees: usize = 0;
    var nodes: usize = 0;
    var failed: usize = 0;
    var errors: usize = 0;
    while (reader.bytes.len != 0) {
        const case_start = reader.bytes;
        const case = reader.read(u32);
        const family = reader.take(reader.read(u8));
        const scale = reader.read(f32);
        const rem = reader.read(g.Pixels);
        const available = reader.read(l.Constraints);
        const stretch = reader.read(?g.Size(g.Pixels));
        const count = reader.read(u8);
        errdefer std.debug.print("seed {d} case {d} {s} scale {d}\n", .{ seed, case, family, scale });
        var items: [255]Node = undefined;
        for (items[0..count]) |*item| item.* = reader.read(Node);
        // This exact tree hits the parent-height cache collision even on a
        // cold pass. Check the original bytes and the independent probe, each
        // pinned by SHA-256 in compare.py. Other cases use only GPUI.
        const probe = if (seed == 42 and case == 2063)
            try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "probe.bin", alloc, .limited(64 * 1024))
        else
            null;
        defer if (probe) |data| alloc.free(data);
        var witness: ?Stream = null;
        var collisions: usize = 0;
        if (probe) |data| {
            const metadata = case_start.len - reader.bytes.len;
            const record = metadata + @as(usize, count) * 3 * 8 * @sizeOf(f32);
            const length = @sizeOf(u64) + record;
            try std.testing.expectEqual(length * 2, data.len);
            try std.testing.expectEqualSlices(u8, case_start[0..record], data[8..length]);
            try std.testing.expectEqualSlices(u8, case_start[0..metadata], data[length + 8 ..][0..metadata]);
            witness = .{ .bytes = data[length + 8 + metadata ..] };
        }
        var ids: [255]l.LayoutId = undefined;
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var engine = l.TaffyLayoutEngine.init(arena.allocator());
        defer engine.deinit();
        const previous = errors;
        for (0..3) |frame| {
            if (frame != 0) engine.clear();
            engine.clearIfScaleFactorChanged(scale);
            const current_rem = if (frame == 2) g.px(rem.value + 1.25) else rem;
            var remaining: usize = count;
            while (remaining > 0) {
                remaining -= 1;
                const i = remaining;
                const node = items[i];
                var children: [255]l.LayoutId = undefined;
                var n: usize = 0;
                for (items[i + 1 .. count], i + 1..) |candidate, j| {
                    if (candidate.parent == i) {
                        children[n] = ids[j];
                        n += 1;
                    }
                }
                ids[i] = if (node.text == 0)
                    try engine.requestLayout(i, node.style, current_rem, scale, children[0..n])
                else
                    try engine.requestKeyedMeasure(i, node.style, current_rem, scale, node.text + @as(u8, @intFromBool(frame == 2)), reuse, measure);
            }
            if (stretch) |viewport| {
                if (frame != 2) try engine.stretchAutoSizeToFill(ids[0], viewport, scale);
            }
            try engine.computeLayout(ids[0], available, scale, {});
            for (ids[0..count], 0..) |id, i| {
                const b = try engine.layoutBounds(id, scale);
                const p = try engine.snappedPadding(id, scale);
                const values = [_]g.Pixels{ b.origin.x, b.origin.y, b.size.width, b.size.height, p.top, p.right, p.bottom, p.left };
                const names = [_][]const u8{ "x", "y", "width", "height", "padding.top", "padding.right", "padding.bottom", "padding.left" };
                for (values, names) |value, name| {
                    const original = reader.read(f32);
                    const expected = if (witness) |*other| other.read(f32) else original;
                    if (original != expected) {
                        collisions += 1;
                        std.debug.print("GPUI height cache collision in frame {d}, node {d}, {s}: original {d}, full parent key {d}\n", .{ frame, i, name, original, expected });
                    }
                    if (expected != value.value) {
                        if (errors == previous and failed < 30)
                            std.debug.print("seed {d} case {d} {s} scale {d} frame {d} node {d} ({s}) {s}: reference {d}, Zig {d}\n", .{ seed, case, family, scale, frame, i, @tagName(items[i].style.display), name, expected, value.value });
                        errors += 1;
                    }
                }
            }
            nodes += count;
        }
        if (probe != null) try std.testing.expectEqual(12, collisions);
        trees += 1;
        if (errors != previous) failed += 1;
    }
    std.debug.print("seed {d}, {d} trees, {d} frame-nodes, {d} failed trees, {d} mismatched values\n", .{ seed, trees, nodes, failed, errors });
    if (trees == 0 or errors != 0) return error.LayoutMismatch;
}
