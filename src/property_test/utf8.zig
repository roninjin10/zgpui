//! Valid string arguments for crates/gpui_macros/src/property_test.rs.
//! Zig rewrite under Apache-2.0, zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const strategy = @import("strategy.zig");
const Generator = strategy.Generator;
const Shrinker = strategy.Shrinker;

const Scalar = struct {
    pub const Value = u21;

    pub fn generate(_: Scalar, g: *Generator) !u21 {
        // Exercise text layout boundaries frequently while retaining support
        // for every Unicode scalar, including unassigned code points.
        const special = [_]u21{ 0, '\t', '\r', '\n', 0x301, 0x5d0, 0x627, 0x200d, 0x2028, 0xfe0f, 0x4e00, 0x1f642 };
        return switch (g.rng.range(0, 3)) {
            0 => special[g.rng.range(0, special.len - 1)],
            1 => g.rng.rangeAs(u21, 32, 126),
            else => blk: {
                const rank = g.rng.rangeAs(u21, 0, 0x10f7ff);
                break :blk if (rank < 0xd800) rank else rank + 0x800;
            },
        };
    }

    pub fn shrink(_: Scalar, s: *Shrinker, ptr: *u21) !void {
        try s.reduce(strategy.filter(strategy.arbitrary(u21), std.unicode.utf8ValidCodepoint), ptr);
    }
};

pub const Utf8 = struct {
    pub const Value = []const u8;
    min: usize,
    end: usize,

    fn encode(buffer: []u8, scalars: []const u21) !Value {
        var len: usize = 0;
        for (scalars) |scalar| len += try std.unicode.utf8Encode(scalar, buffer[len..]);
        return buffer[0..len];
    }

    pub fn generate(self: Utf8, g: *Generator) !Value {
        const scalars = try g.draw(strategy.vector(Scalar{}, self.min, self.end));
        const size = std.math.mul(usize, scalars.len, 4) catch return error.OutOfMemory;
        return encode(try g.arena.alloc(u8, size), scalars);
    }

    const Trial = struct {
        scalars: *const []const u21,
        value: *Value,
        scratch: []u8,
        accepted: []u8,
        context: *anyopaque,
        evaluate: *const fn (*anyopaque) anyerror!bool,

        fn check(raw: *anyopaque) anyerror!bool {
            const self: *Trial = @ptrCast(@alignCast(raw));
            const previous = self.value.*;
            self.value.* = try encode(self.scratch, self.scalars.*);
            errdefer self.value.* = previous;
            if (try self.evaluate(self.context)) {
                std.mem.swap([]u8, &self.scratch, &self.accepted);
                return true;
            }
            self.value.* = previous;
            return false;
        }
    };

    pub fn shrink(self: Utf8, s: *Shrinker, ptr: *Value) !void {
        if (ptr.len == 0) return;
        const decoded = try s.arena.alloc(u21, try std.unicode.utf8CountCodepoints(ptr.*));
        var it = std.unicode.Utf8View.initUnchecked(ptr.*).iterator();
        for (decoded) |*scalar| scalar.* = it.nextCodepoint().?;
        var scalars: []const u21 = decoded;
        // Deleting scalars and decreasing their values never increases the
        // encoded length. Reuse two buffers independently of the trial count.
        var trial = Trial{
            .scalars = &scalars,
            .value = ptr,
            .scratch = try s.arena.alloc(u8, ptr.len),
            .accepted = try s.arena.alloc(u8, ptr.len),
            .context = s.context,
            .evaluate = s.evaluate,
        };
        s.context = &trial;
        s.evaluate = Trial.check;
        defer {
            s.context = trial.context;
            s.evaluate = trial.evaluate;
        }
        try s.reduce(strategy.vector(Scalar{}, self.min, self.end), &scalars);
    }
};

/// Generate and shrink valid UTF-8. Length bounds count Unicode scalars.
pub fn utf8(min: usize, end: usize) Utf8 {
    return .{ .min = min, .end = end };
}
