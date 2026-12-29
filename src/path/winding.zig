//! Zig rewrite of crates/gpui/src/path/winding.rs (Apache-2.0).
//! Each tile carries sorted nearby curves and the remaining winding at a
//! reference corner. The shader corrects that winding at shared endpoints.
const std = @import("std");
const g = @import("../geometry.zig");
const curve = @import("curve.zig");
const Vec = curve.Vec;
const PathTile = curve.PathTile;
const PathCurve = curve.PathCurve;
const Allocator = std.mem.Allocator;
const Bounds = g.Bounds(g.ScaledPixels);
const inf = std.math.inf(f32);
const positive = Vec.init(inf, inf);
const negative = Vec.init(-inf, -inf);

/// Half a device pixel plus a rasterizer subpixel.
pub const margin: f32 = 0.5 + 1.0 / 256.0;
pub const BinError = Allocator.Error || error{ InvalidScale, PathTooComplex };

/// Owned device-space upload buffers. Clipping preserves the original bounds
/// and curve offsets, so buffers can be appended to a scene without rebinding.
pub const PathTiles = struct {
    allocator: Allocator,
    device_bounds: Bounds = .{},
    tile_list: std.ArrayList(PathTile) = .empty,
    curve_list: std.ArrayList(PathCurve) = .empty,

    pub fn init(allocator: Allocator) PathTiles {
        return .{ .allocator = allocator };
    }
    pub fn deinit(self: *PathTiles) void {
        self.tile_list.deinit(self.allocator);
        self.curve_list.deinit(self.allocator);
        self.* = undefined;
    }
    pub fn bounds(self: *const PathTiles) Bounds {
        return self.device_bounds;
    }
    pub fn paintedBounds(self: *const PathTiles) Bounds {
        return if (self.tile_list.items.len == 0) self.device_bounds else self.device_bounds.dilate(.init(margin));
    }
    pub fn tiles(self: *const PathTiles) []const PathTile {
        return self.tile_list.items;
    }
    pub fn curves(self: *const PathTiles) []const PathCurve {
        return self.curve_list.items;
    }
    /// Strict intersection excludes edges merely touching the mask.
    pub fn retainVisible(self: *PathTiles, mask: Bounds) void {
        var n: usize = 0;
        const right = mask.right().value;
        const bottom = mask.bottom().value;
        for (self.tile_list.items) |tile| {
            if (tile.top_left.x < right and tile.top_left.y < bottom and
                tile.bottom_right.x > mask.origin.x.value and tile.bottom_right.y > mask.origin.y.value)
            {
                self.tile_list.items[n] = tile;
                n += 1;
            }
        }
        self.tile_list.items.len = n;
    }
};

fn float(n: usize) f32 {
    return @floatFromInt(n);
}
fn gridCells(size: Vec, side: f32) f32 {
    return (@floor(size.x / side) + 1) * (@floor(size.y / side) + 1);
}
/// Cost is measured in one-curve, one-pixel shader evaluations. Keep the
/// upstream 4096-cell budget even for very sparse or offscreen paths.
fn cellSize(count: f32, length: f32, size: Vec) f32 {
    const extent = @max(size.x, size.y);
    var side: f32 = 16;
    while (gridCells(size, side) > 4096) side *= 2;
    var best = side;
    var cost_min: f32 = inf;
    while (true) : (side *= 2) {
        const listings = if (side >= extent) count else count + length / side;
        const area = @min(side, size.x) * @min(side, size.y) / 2;
        const empty = @max(gridCells(size, side) - listings, 0);
        const cost = listings * (320 + area) + empty * 95;
        if (cost < cost_min) {
            cost_min = cost;
            best = side;
        }
        if (side >= extent) return best;
    }
}

fn fills(winding: i32, even_odd: bool) bool {
    return if (even_odd) winding & 1 != 0 else winding != 0;
}
fn orderedBits(x: f32) u32 {
    const bits: u32 = @bitCast(x);
    return if (bits >> 31 == 1) ~bits else bits | (1 << 31);
}
fn clamp(x: f32, low: f32, high: f32) f32 {
    const at_least = if (x > low) x else low;
    return if (at_least < high) at_least else high;
}

const Grid = struct {
    left: f32,
    top: f32,
    side: f32,
    columns: usize,
    rows: usize,

    fn covering(box: Box, count: usize, length: f32) ?Grid {
        const left = @floor(box.min.x - margin);
        const top = @floor(box.min.y - margin);
        const size = Vec.init(box.max.x + margin - left, box.max.y + margin - top);
        if (!size.isFinite()) return null;
        const side = cellSize(float(count), length, size);
        return .{
            .left = left,
            .top = top,
            .side = side,
            .columns = @as(usize, @intFromFloat(size.x / side)) + 1,
            .rows = @as(usize, @intFromFloat(size.y / side)) + 1,
        };
    }
    fn columnOf(self: Grid, x: f32) usize {
        return @intFromFloat(clamp((x - self.left) / self.side, 0, float(self.columns - 1)));
    }
    fn rowOf(self: Grid, y: f32) usize {
        return @intFromFloat(clamp((y - self.top) / self.side, 0, float(self.rows - 1)));
    }
    fn point(self: Grid, col: usize, row: usize) Vec {
        return .init(self.left + float(col) * self.side, self.top + float(row) * self.side);
    }
    fn cell(self: Grid, col: usize, row: usize) Box {
        return .{ .min = self.point(col, row), .max = self.point(col + 1, row + 1) };
    }
};

const Box = struct {
    min: Vec = positive,
    max: Vec = negative,

    fn extend(self: *Box, other: Box) void {
        self.min.x = @min(self.min.x, other.min.x);
        self.min.y = @min(self.min.y, other.min.y);
        self.max.x = @max(self.max.x, other.max.x);
        self.max.y = @max(self.max.y, other.max.y);
    }
    fn include(self: *Box, c: PathCurve, pad: f32) void {
        self.extend(.{ .min = .init(c.minX() - pad, c.p0.y - pad), .max = .init(c.maxX() + pad, c.p1.y + pad) });
    }
};

/// Trim only those sides where winding beyond the nearby curves is unfilled.
fn measure(cell: Box, backdrop: i32, keys: []const u64, input: []const PathCurve, even_odd: bool) ?Box {
    if (keys.len == 0) return if (fills(backdrop, even_odd)) cell else null;
    var extents: Box = .{};
    var right = backdrop;
    var bottom = backdrop;
    for (keys) |key| {
        const c = input[@as(u32, @truncate(key))];
        extents.include(c, 0);
        if (c.crosses(cell.min.y)) right += c.step();
        if (c.p0.x <= cell.min.x and c.p0.y > cell.min.y) bottom -= c.step();
        if (c.p1.x <= cell.min.x and c.p1.y > cell.min.y) bottom += c.step();
    }
    var result = cell;
    if (!fills(backdrop, even_odd)) {
        result.min.x = clamp(extents.min.x - margin, cell.min.x, cell.max.x);
        result.min.y = clamp(extents.min.y - margin, cell.min.y, cell.max.y);
    }
    if (!fills(right, even_odd)) result.max.x = clamp(extents.max.x + margin, cell.min.x, cell.max.x);
    if (!fills(bottom, even_odd)) result.max.y = clamp(extents.max.y + margin, cell.min.y, cell.max.y);
    return if (result.min.x < result.max.x and result.min.y < result.max.y) result else null;
}

const Span = struct { cell: usize, count: usize, key: u64 };
const Run = struct {
    start: usize,
    end: usize,
    backdrop: i32,
    keys: []const u64,
    quad: Box,
    tile: usize = 0,

    fn shadesLike(self: Run, other: Run) bool {
        return self.backdrop == other.backdrop and std.mem.eql(u64, self.keys, other.keys);
    }
};

/// Reusable scratch storage. A renderer can keep one per worker and call bin
/// repeatedly. Returned PathTiles never borrow storage from the binner.
pub const Binner = struct {
    allocator: Allocator,
    input: std.ArrayList(PathCurve) = .empty,
    spans: std.ArrayList(Span) = .empty,
    cell_ends: std.ArrayList(usize) = .empty,
    steps: std.ArrayList(i32) = .empty,
    keys: std.ArrayList(u64) = .empty,
    runs: std.ArrayList(Run) = .empty,
    above: std.ArrayList(Run) = .empty,

    pub fn init(allocator: Allocator) Binner {
        return .{ .allocator = allocator };
    }
    pub fn deinit(self: *Binner) void {
        inline for (.{ "input", "spans", "cell_ends", "steps", "keys", "runs", "above" }) |field|
            @field(self, field).deinit(self.allocator);
        self.* = undefined;
    }
    /// Accepts closed chains of downward xy-monotone pieces from Path.curves().
    /// Overflowing extents yield an empty draw, as in GPUI.
    pub fn bin(self: *Binner, allocator: Allocator, curves: []const PathCurve, even_odd: bool, scale: f32) BinError!PathTiles {
        if (!(scale > 0 and std.math.isFinite(scale))) return error.InvalidScale;
        var output = PathTiles.init(allocator);
        errdefer output.deinit();
        if (curves.len == 0) return output;
        if (curves.len > std.math.maxInt(i32)) return error.PathTooComplex;
        var box: Box = .{};
        var length: f32 = 0;
        try self.input.resize(self.allocator, curves.len);
        for (curves, self.input.items) |src, *dst| {
            const c = src.scaled(scale);
            if (!c.p0.isFinite() or !c.p1.isFinite() or c.p0.y > c.p1.y) return output;
            dst.* = c;
            box.include(c, 0);
            length += c.maxX() - c.minX() + c.p1.y - c.p0.y;
        }
        const grid = Grid.covering(box, curves.len, length) orelse return output;
        try self.findSpans(grid);
        try self.fillCells();
        try self.mergeCells(grid, even_odd, &output);
        output.device_bounds = .fromCorners(box.min.toScaled(), box.max.toScaled());
        return output;
    }

    fn findSpans(self: *Binner, grid: Grid) !void {
        const n = grid.columns * grid.rows;
        self.spans.clearRetainingCapacity();
        try self.cell_ends.resize(self.allocator, n);
        try self.steps.resize(self.allocator, n);
        @memset(self.cell_ends.items, 0);
        @memset(self.steps.items, 0);
        for (self.input.items, 0..) |c, index| {
            // Leftmost x first, then original order. The shader exits early.
            const key = (@as(u64, orderedBits(c.minX())) << 32) | index;
            for (grid.rowOf(c.p0.y - margin)..grid.rowOf(c.p1.y + margin) + 1) |row| {
                const cell = grid.cell(0, row);
                const range = c.xRange(cell.min.y - margin, cell.max.y + margin);
                const first = grid.columnOf(range[0] - margin);
                const last = grid.columnOf(range[1] + margin);
                const start = row * grid.columns + first;
                const end = row * grid.columns + last + 1;
                if (start >= end) continue;
                try self.spans.append(self.allocator, .{ .cell = start, .count = end - start, .key = key });
                for (self.cell_ends.items[start..end]) |*count| count.* += 1;
                if (c.crosses(cell.min.y) and last + 1 < grid.columns) self.steps.items[end] += c.step();
            }
        }
    }

    /// Turn counts into starts, then advance each cursor to its list's end.
    fn fillCells(self: *Binner) BinError!void {
        var total: usize = 0;
        for (self.cell_ends.items) |*end| {
            const count = end.*;
            end.* = total;
            total = std.math.add(usize, total, count) catch return error.PathTooComplex;
        }
        if (total > std.math.maxInt(u32)) return error.PathTooComplex;
        try self.keys.resize(self.allocator, total);
        for (self.spans.items) |span| {
            for (self.cell_ends.items[span.cell..][0..span.count]) |*cursor| {
                self.keys.items[cursor.*] = span.key;
                cursor.* += 1;
            }
        }
        var start: usize = 0;
        for (self.cell_ends.items) |end| {
            std.mem.sortUnstable(u64, self.keys.items[start..end], {}, std.sort.asc(u64));
            start = end;
        }
    }
    fn mergeCells(self: *Binner, grid: Grid, even_odd: bool, out: *PathTiles) !void {
        try out.curve_list.ensureTotalCapacity(out.allocator, self.keys.items.len);
        self.above.clearRetainingCapacity();
        var cursor: usize = 0;
        for (0..grid.rows) |row| {
            self.runs.clearRetainingCapacity();
            var backdrop: i32 = 0;
            for (0..grid.columns) |col| {
                const idx = row * grid.columns + col;
                backdrop += self.steps.items[idx];
                const end = self.cell_ends.items[idx];
                const keys = self.keys.items[cursor..end];
                cursor = end;
                const quad = measure(grid.cell(col, row), backdrop, keys, self.input.items, even_odd) orelse continue;
                const run = Run{ .start = col, .end = col + 1, .backdrop = backdrop, .keys = keys, .quad = quad };
                if (self.runs.items.len != 0) {
                    const last = &self.runs.items[self.runs.items.len - 1];
                    if (last.end == col and last.shadesLike(run)) {
                        last.end = run.end;
                        last.quad.extend(quad);
                        continue;
                    }
                }
                try self.runs.append(self.allocator, run);
            }
            var i: usize = 0;
            const above = self.above.items;
            for (self.runs.items) |*run| {
                while (i < above.len and above[i].start < run.start) i += 1;
                if (i < above.len and above[i].start == run.start and above[i].end == run.end and above[i].shadesLike(run.*)) {
                    run.tile = above[i].tile;
                    const tile = &out.tile_list.items[run.tile];
                    var quad = Box{ .min = tile.top_left, .max = tile.bottom_right };
                    quad.extend(run.quad);
                    tile.top_left = quad.min;
                    tile.bottom_right = quad.max;
                    i += 1;
                    continue;
                }
                const start = out.curve_list.items.len;
                var box: Box = .{};
                for (run.keys) |key| {
                    const c = self.input.items[@as(u32, @truncate(key))];
                    // Include extra padding for the rasterizer snapping an edge.
                    box.include(c, margin + 1.0 / 16.0);
                    out.curve_list.appendAssumeCapacity(c);
                }
                run.tile = out.tile_list.items.len;
                try out.tile_list.append(out.allocator, .{
                    .curve_start = @intCast(start),
                    .curve_count = @intCast(run.keys.len),
                    .backdrop = run.backdrop,
                    .top_left = run.quad.min,
                    .bottom_right = run.quad.max,
                    .reference = grid.point(run.start, row),
                    .curves_top_left = box.min,
                    .curves_bottom_right = box.max,
                });
            }
            std.mem.swap(std.ArrayList(Run), &self.above, &self.runs);
        }
    }
};
