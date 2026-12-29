//! Parse the two little byte streams written by cases.rs. Each string, offset
//! and boundary count fits in a single byte, checked by the Rust generator.
const std = @import("std");
const testing = std.testing;
const w = @import("line_wrapper.zig");
const geometry = @import("geometry.zig");
const font = @import("font.zig");

const Vectors = struct {
    bytes: []const u8,

    fn read(self: *Vectors) u8 {
        defer self.bytes = self.bytes[1..];
        return self.bytes[0];
    }

    fn take(self: *Vectors, len: usize) []const u8 {
        defer self.bytes = self.bytes[len..];
        return self.bytes[0..len];
    }
};

const System = struct {
    pub fn layoutWidth(_: *@This(), _: font.FontId, _: geometry.Pixels, cp: u21) geometry.Pixels {
        return geometry.px(@as(f32, @floatFromInt(cp % 9 + 1)) * 0.25);
    }
};

test "line differential with ICU4X on 40000 inputs" {
    var vectors = Vectors{ .bytes = @embedFile("breaks.bin") };
    for (0..40000) |case| {
        const len = vectors.read();
        const count = vectors.read();
        const text = vectors.take(len);
        errdefer std.debug.print("case {d}, UTF-8 bytes {x}\n", .{ case, text });
        var iter = try w.LineWrapper.breakIndices(text);
        for (vectors.take(count)) |expected| try testing.expectEqual(expected, iter.next() orelse return error.MissingBoundary);
        try testing.expectEqual(null, iter.next());
    }
    try testing.expectEqual(0, vectors.bytes.len);
}

test "line differential with GPUI wrapping and truncation on 6000 inputs" {
    var vectors = Vectors{ .bytes = @embedFile("wrap.bin") };
    var sys: System = .{};
    var wrapper = w.LineWrapper.init(testing.allocator, .init(1), geometry.px(10), &sys);
    defer wrapper.deinit();
    for (0..6000) |case| {
        const len = vectors.read();
        const width = geometry.px(@as(f32, @floatFromInt(vectors.read())) * 0.25);
        const limit = vectors.read();
        const adjustment: w.IndentAdjustment = switch (vectors.read()) {
            0 => .no_indent,
            1 => .same_indent,
            2 => .{ .extra_columns = 2 },
            else => return error.InvalidFixture,
        };
        const rows = vectors.read();
        const text = vectors.take(len);
        errdefer std.debug.print("case {d}, UTF-8 bytes {x}, width {d}, limit {d}\n", .{ case, text, width.value, limit });
        var iter = try wrapper.wrapLine(&.{.fromText(text)}, width, adjustment);
        for (0..rows) |_| {
            const b = try iter.next() orelse return error.MissingRow;
            try testing.expectEqual(vectors.read(), b.ix);
            try testing.expectEqual(vectors.read(), b.next_indent);
        }
        try testing.expectEqual(null, try iter.next());
        for ([_]w.TruncateFrom{ .start, .end, .middle }) |direction| {
            for ([_]bool{ false, true }) |multi| {
                var result = if (multi)
                    try wrapper.truncateWrappedLine(text, width, limit, "…", &.{}, direction)
                else
                    try wrapper.truncateLine(text, width, "…", &.{}, direction);
                defer result.deinit(testing.allocator);
                const size = vectors.read();
                try testing.expectEqualStrings(vectors.take(size), result.text);
            }
        }
    }
    try testing.expectEqual(0, vectors.bytes.len);
}
