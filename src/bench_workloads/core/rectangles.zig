//! Deterministic inputs for the Zig rewrite of crates/gpui_platform/benches/primitives.rs
//! under Apache-2.0. Triangle construction and scene binning happen before timing.
const std = @import("std");
const g = @import("../../geometry.zig");
const c = @import("../../color.zig");
const scene = @import("../../scene.zig");
const path = @import("../../path.zig");
const SeededRng = @import("../../scheduler.zig").SeededRng;
const Allocator = std.mem.Allocator;
const Bounds = g.Bounds(g.Pixels);
const px = g.px;

pub const Pattern = enum { grid, stripes, overlap, nested, clusters, overlay, editor, random };
pub const Case = struct {
    pattern: Pattern,
    count: usize,
    seed: u64 = 0,

    pub fn name(self: Case, buffer: []u8, paint: bool) ![]const u8 {
        const prefix: []const u8 = if (paint) "case/" else "";
        if (self.pattern == .random) return std.fmt.bufPrint(buffer, "{s}random-{d}-seed-{d}", .{ prefix, self.count, self.seed });
        return std.fmt.bufPrint(buffer, "{s}{s}-{d}", .{ prefix, @tagName(self.pattern), self.count });
    }
};

const Kind = union(enum) {
    quad,
    shadow,
    underline,
    path: struct { shape: path.Path, painted: scene.PaintedPath },
    text: []const u8,
};

pub const Rectangle = struct {
    bounds: Bounds,
    background: c.Background,
    color: c.Hsla,
    kind: Kind,

    fn init(bounds: Bounds, color: c.Hsla, kind: Kind) Rectangle {
        return .{ .bounds = bounds, .background = .from(color), .color = color, .kind = kind };
    }
    fn deinit(self: *Rectangle) void {
        if (self.kind == .path) {
            self.kind.path.shape.deinit();
            self.kind.path.painted.deinit();
        }
    }
};

pub fn rect(x: f32, y: f32, width: f32, height: f32) Bounds {
    return .init(.init(px(x), px(y)), .init(px(width), px(height)));
}
pub const mask = scene.ContentMask(g.Pixels){ .bounds = rect(0, 0, 1024, 1024) };

fn triangle(a: Allocator, bounds: Bounds, color: c.Hsla) !Kind {
    var builder = path.PathBuilder.fill(a);
    defer builder.deinit();
    try builder.moveTo(bounds.origin);
    try builder.lineTo(bounds.topRight());
    var end = bounds.bottomLeft();
    end.x.value += bounds.size.width.value / 2;
    try builder.lineTo(end);
    try builder.close();
    var shape = builder.build() catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .quad,
    };
    errdefer shape.deinit();
    return .{ .path = .{ .shape = shape, .painted = try .init(a, shape, 1, mask, .from(color)) } };
}

/// rand's UniformFloat<f32> draws the 23 explicit significand bits.
fn uniform(rng: *SeededRng, low: f32, high: f32) f32 {
    const fraction = @as(f32, @floatFromInt(rng.random(u32) >> 9)) * 0x1p-23;
    return fraction * (high - low) + low;
}

fn randomRectangles(a: Allocator, out: []Rectangle, seed: u64, extent: f32) !void {
    var rng = SeededRng.init(seed);
    const smallest = @log(@as(f32, 2));
    const largest = @log(extent * 0.6);
    var built: usize = 0;
    errdefer for (out[0..built]) |*r| r.deinit();
    for (out) |*r| {
        const w = @exp(uniform(&rng, smallest, largest));
        const h = @exp(uniform(&rng, smallest, largest));
        const x = 32 + uniform(&rng, 0, extent - w);
        const y = 32 + uniform(&rng, 0, extent - h);
        const bounds = rect(x, y, w, h);
        const color = c.hsla(uniform(&rng, 0, 1), 0.8, 0.5, 1);
        const kind: Kind = switch (rng.range(0, 19)) {
            0...8 => .quad,
            9...10 => .shadow,
            11...12 => .underline,
            13...15 => try triangle(a, bounds, color),
            else => .{ .text = "Ag3 Wq7 fixture"[0..rng.range(1, 11)] },
        };
        r.* = .init(bounds, color, kind);
        built += 1;
    }
}

pub fn overlayCount(count: usize) usize {
    return switch (count) {
        256 => 1,
        1024 => 2,
        4096 => 3,
        else => unreachable,
    };
}

const Editor = struct {
    out: []Rectangle,
    n: usize = 0,
    const rows = 32;
    const numbers = blk: {
        var result: [rows][2]u8 = undefined;
        for (&result, 0..) |*value, i| value.* = .{ '0' + i / 10, '0' + i % 10 };
        break :blk result;
    };
    const tokens = [_]struct { []const u8, u32 }{
        .{ "let", 0xc678dd }, .{ "item", 0xd5dce7 }, .{ "=", 0x56b6c2 }, .{ "42;", 0xd19a66 },
    };
    const labels = [_][]const u8{ "completion_item", "Documentation", "Go to definition" };

    fn push(self: *Editor, x: f32, y: f32, w: f32, h: f32, rgb: u32, kind: Kind) !void {
        if (self.n == self.out.len) return error.EditorOverflow;
        self.out[self.n] = .init(rect(32 + x, 32 + y, w, h), c.rgb(rgb).toHsla(), kind);
        self.n += 1;
    }
    fn write(self: *Editor, extent: f32) !void {
        const overlays = overlayCount(self.out.len);
        const line = extent / rows;
        const budget = self.out.len - rows * 2 - 16 - overlays * 16;
        for (0..rows) |row| {
            const runs = budget / rows + @as(usize, @intFromBool(row < budget % rows));
            const y = float(row) * line;
            try self.push(0, y, extent, line, if (row == 7) 0x354465 else 0x21252b, .quad);
            try self.push(4, y, 24, line, 0x798392, .{ .text = &numbers[row] });
            const text_runs = @min(runs, 32);
            const width = (extent - 48) / float(text_runs);
            for (0..runs - text_runs) |block| {
                try self.push(36 + float(block % 31) * 12, y + 1 + float(block / 31) * 4, 9, 2, 0x343945, .quad);
            }
            for (0..text_runs) |run| {
                const token, const color = tokens[(row + run) % 4];
                const len = std.math.clamp(@as(usize, @intFromFloat(@floor(width / 8))), 1, token.len);
                try self.push(36 + float(run) * width, y, width, 12, color, .{ .text = token[0..len] });
            }
            if (row < rows / 2) try self.push(36, y + line - 2, 54, 1, 0xed727c, .underline);
        }
        for (labels[0..overlays], 0..) |label, layer| {
            const left = 64 + float(layer) * 84;
            const top = 72 + float(layer) * 48;
            try self.push(left, top, 220, 160, 0x151619, .shadow);
            try self.push(left, top, 220, 160, 0x343945, .quad);
            for (0..7) |row| {
                const y = top + 4 + float(row) * 21;
                try self.push(left + 4, y, 212, 21, if (row == 2) 0x415b80 else 0x343945, .quad);
                try self.push(left + 14, y, 180, 14, 0xe2e7eb, .{ .text = label });
            }
        }
        if (self.n != self.out.len) return error.IncompleteEditor;
    }
};

pub fn float(value: usize) f32 {
    return @floatFromInt(value);
}

fn fixedRectangles(out: []Rectangle, pattern: Pattern, extent: f32) void {
    const columns: usize = @intFromFloat(@ceil(@sqrt(float(out.len))));
    const cell = extent / float(columns);
    const stripes: usize = @intFromFloat(@floor(extent / 4));
    const whole = rect(32, 32, extent, extent);
    for (out, 0..) |*r, i| {
        const grid = rect(32 + float(i % columns) * cell, 32 + float(i / columns) * cell, cell * 0.4, cell * 0.4);
        const bounds = switch (pattern) {
            .grid => grid,
            .stripes => rect(32, 32 + float(i % stripes) * 4, extent, 2),
            .overlap => whole,
            .nested => blk: {
                const inset = extent * 0.3 * float(i) / float(out.len);
                break :blk rect(32 + inset, 32 + inset, extent - 2 * inset, extent - 2 * inset);
            },
            .clusters => blk: {
                const origin = 32 + float(i % 2) * extent * 0.55;
                break :blk rect(origin, origin, extent * 0.4, extent * 0.4);
            },
            .overlay => if (i % 64 == 0) whole else grid,
            .random, .editor => unreachable,
        };
        r.* = .init(bounds, c.hsla(float(i) / float(out.len), 1, 0.5, 1), .quad);
    }
}

pub fn init(a: Allocator, case: Case, extent: f32) ![]Rectangle {
    if (extent < 64 or !std.math.isFinite(extent)) return error.InvalidViewport;
    const out = try a.alloc(Rectangle, case.count);
    errdefer a.free(out);
    switch (case.pattern) {
        .random => try randomRectangles(a, out, case.seed, extent),
        .editor => {
            var editor = Editor{ .out = out };
            try editor.write(extent);
        },
        else => fixedRectangles(out, case.pattern, extent),
    }
    return out;
}

pub fn deinit(a: Allocator, rectangles: []Rectangle) void {
    for (rectangles) |*r| r.deinit();
    a.free(rectangles);
}

test "perfcore random rectangles preserve the seed, all primitive kinds and valid log-uniform bounds" {
    const t = std.testing;
    for ([_]u64{ 0, 1, 42, std.math.maxInt(u64) }) |seed| {
        const case = Case{ .pattern = .random, .count = 256, .seed = seed };
        const left = try init(t.allocator, case, 512);
        defer deinit(t.allocator, left);
        const right = try init(t.allocator, case, 512);
        defer deinit(t.allocator, right);
        var seen: std.EnumSet(std.meta.Tag(Kind)) = .empty;
        for (left, right) |lhs, rhs| {
            try t.expect(lhs.bounds.eql(rhs.bounds) and lhs.color.eql(rhs.color));
            try t.expectEqual(std.meta.activeTag(lhs.kind), std.meta.activeTag(rhs.kind));
            seen.insert(std.meta.activeTag(lhs.kind));
            try t.expect(lhs.bounds.origin.x.value >= 32 and lhs.bounds.origin.y.value >= 32);
            try t.expect(lhs.bounds.size.width.value >= 2 and lhs.bounds.size.height.value >= 2);
            try t.expect(lhs.bounds.right().value <= 544 and lhs.bounds.bottom().value <= 544);
        }
        try t.expectEqual(5, seen.count());
    }
}

test "perfcore releases paths and bins on partial construction failures" {
    const Failure = struct {
        fn build(a: Allocator) !void {
            const bounds = rect(32, 32, 48, 32);
            var first = Rectangle.init(bounds, c.red(), try triangle(a, bounds, c.red()));
            defer first.deinit();
            var second = Rectangle.init(bounds, c.blue(), try triangle(a, bounds, c.blue()));
            defer second.deinit();
            try std.testing.expect(first.kind == .path and second.kind == .path);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Failure.build, .{});
}
