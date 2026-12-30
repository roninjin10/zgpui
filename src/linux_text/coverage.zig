//! Linux glyph scan conversion. Apache-2.0 Zig rewrite of Zeno 0.3.3
//! src/{geometry,mask,path_builder,raster}.rs (Copyright 2020 Chad Brokaw),
//! Skrifa 0.40.0 src/outline/path.rs and the mask path in Swash
//! src/scale/mod.rs used by crates/gpui_renderer_wgpu/src/cosmic_text_system.rs.
//! The input borrows a positioned FreeType outline until the next glyph load.
//! The output is linear coverage. GPUI applies its color-dependent contrast
//! and gamma correction once, when sampling the atlas in wgpu/shaders.wgsl.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Vector = @import("native.zig").Vector;
pub const Point = @import("../geometry.zig").Point(f32);

/// Positive Y points up. Bounds enclose the control polygon, including
/// off-curve points, just like Zeno's BoundsBuilder.
pub const Box = struct {
    min: Point,
    max: Point,

    pub fn combine(self: Box, other: Box) Box {
        return .{
            .min = .init(@min(self.min.x, other.min.x), @min(self.min.y, other.min.y)),
            .max = .init(@max(self.max.x, other.max.x), @max(self.max.y, other.max.y)),
        };
    }

    /// Swash calls Mask.inspect before render_into. This fixes both the
    /// integer extent and the bottom-left origin before applying the phase.
    pub fn placement(self: Box, offset: Point) !Placement {
        const left = try coordinate(@floor(self.min.x + offset.x));
        const bottom = try coordinate(@floor(self.min.y + offset.y));
        const right = try coordinate(@ceil(self.max.x + offset.x));
        const top = try coordinate(@ceil(self.max.y + offset.y));
        if (right < left or top < bottom) return error.InvalidGlyphBounds;
        return .{
            .left = left,
            .top = top,
            .width = @intCast(right - left),
            .height = @intCast(top - bottom),
        };
    }

    /// The color compositor rounds the union's extent independently of
    /// its origin. Each layer still uses ordinary mask placement.
    pub fn colorPlacement(self: Box, offset: Point) !Placement {
        const width = try coordinate(@ceil(self.max.x - self.min.x));
        const height = try coordinate(@ceil(self.max.y - self.min.y));
        const bottom = try coordinate(@ceil(self.min.y + offset.y));
        if (width < 0 or height < 0) return error.InvalidGlyphBounds;
        return .{
            .left = try coordinate(@floor(self.min.x + offset.x)),
            .top = bottom + height,
            .width = @intCast(width),
            .height = @intCast(height),
        };
    }
};

fn coordinate(value: f32) !i32 {
    // Zeno uses signed 24.8 coordinates. Check before any float-to-int
    // conversion, including offsets produced by tiny display scales.
    if (!std.math.isFinite(value) or value < -8388608 or value >= 8388608) return error.InvalidGlyphBounds;
    return @intFromFloat(value);
}

/// The top bearing is in font space. Negate it once at the GPUI boundary.
pub const Placement = struct {
    left: i32,
    top: i32,
    width: usize,
    height: usize,

    /// Swash's image size is a u32. Also honor the host slice size limit.
    pub fn byteCount(self: Placement, channels: usize) !usize {
        const area = std.math.mul(usize, self.width, self.height) catch return error.InvalidGlyphBounds;
        const len = std.math.mul(usize, area, channels) catch return error.InvalidGlyphBounds;
        if (len > std.math.maxInt(isize) or len > std.math.maxInt(u32)) return error.InvalidGlyphBounds;
        return len;
    }
};

pub const Format = enum { alpha, subpixel, black };

/// Tightly packed, top-down rows. The caller owns data until deinit.
pub const Mask = struct {
    placement: Placement,
    data: []u8,

    pub fn deinit(self: *Mask, a: Allocator) void {
        a.free(self.data);
        self.* = undefined;
    }
};

/// FreeType tags have auxiliary hint bits above the low two curve bits.
/// End indices are inclusive. Points are signed 26.6 for positioned outlines
/// and whole design units for unscaled metrics.
pub const Outline = struct {
    points: []const Vector,
    tags: []const u8,
    ends: []const u16,

    /// Validate every inclusive endpoint before walking the contours.
    pub fn bounds(self: Outline, units_per_pixel: f32) !?Box {
        if (self.tags.len != self.points.len) return error.InvalidOutline;
        var first: usize = 0;
        for (self.ends) |end| {
            if (end < first or end >= self.points.len) return error.InvalidOutline;
            first = @as(usize, end) + 1;
        }
        if (first != self.points.len) return error.InvalidOutline;
        if (first == 0) return null;
        var lo = self.points[0];
        var hi = lo;
        for (self.points[1..]) |v| {
            lo.x = @min(lo.x, v.x);
            lo.y = @min(lo.y, v.y);
            hi.x = @max(hi.x, v.x);
            hi.y = @max(hi.y, v.y);
        }
        return .{ .min = toPoint(lo, units_per_pixel), .max = toPoint(hi, units_per_pixel) };
    }

    fn toPoint(v: Vector, units_per_pixel: f32) Point {
        return .init(@as(f32, @floatFromInt(v.x)) / units_per_pixel, @as(f32, @floatFromInt(v.y)) / units_per_pixel);
    }

    /// Keep the implicit on-curve point on the 26.6 grid, truncating toward
    /// zero even below the baseline. The fractional phase is added later.
    fn midpoint(a: Vector, b: Vector) Vector {
        return .{ .x = @divTrunc(a.x +% b.x, 2), .y = @divTrunc(a.y +% b.y, 2) };
    }

    const Tag = enum { conic, on, cubic };

    fn tag(self: Outline, i: usize) Tag {
        const bits = self.tags[i];
        return if (bits & 1 != 0) .on else if (bits & 2 != 0) .cubic else .conic;
    }

    fn draw(self: Outline, raster: *Raster, shift: Point) !void {
        var first: usize = 0;
        for (self.ends) |last| {
            var i = first;
            var end = @as(usize, last) + 1;
            first = end;
            const start = switch (self.tag(i)) {
                .on => blk: {
                    i += 1;
                    break :blk self.points[i - 1];
                },
                .conic => if (self.tag(last) == .on) blk: {
                    end -= 1;
                    break :blk self.points[last];
                } else midpoint(self.points[last], self.points[i]),
                .cubic => return error.InvalidOutline,
            };
            var from = Fixed.init(start, shift);
            while (i < end) {
                const kind = self.tag(i);
                const v = self.points[i];
                i += 1;
                if (kind == .on) {
                    const to = Fixed.init(v, shift);
                    raster.line(from, to);
                    from = to;
                    continue;
                }
                var control = v;
                if (kind == .cubic) {
                    if (i == end or self.tag(i) != .cubic) return error.InvalidOutline;
                    control = self.points[i];
                    i += 1;
                }
                const target = if (i == end) start else if (self.tag(i) == .on) blk: {
                    i += 1;
                    break :blk self.points[i - 1];
                } else if (self.tag(i) == kind)
                    midpoint(control, self.points[i])
                else
                    return error.InvalidOutline;
                const to = Fixed.init(target, shift);
                if (kind == .conic) {
                    raster.quadratic(from, Fixed.init(v, shift), to);
                } else {
                    raster.cubic(from, Fixed.init(v, shift), Fixed.init(control, shift), to);
                }
                from = to;
            }
            raster.line(from, Fixed.init(start, shift));
        }
    }

    /// Render directly in atlas byte order. Swash's custom offsets are
    /// [+0.3, 0, -0.3], then GPUI exchanges R and B. Alpha stays zero on LCD
    /// masks. A plain alpha outline in the emoji atlas is black with coverage.
    pub fn render(self: Outline, a: Allocator, offset: Point, format: Format) !?Mask {
        const box = try self.bounds(64) orelse return null;
        const place = try box.placement(offset);
        if (place.width == 0 or place.height == 0) return null;
        const channels: usize = if (format == .alpha) 1 else 4;
        const bytes = try a.alloc(u8, try place.byteCount(channels));
        errdefer a.free(bytes);
        if (channels == 4) @memset(bytes, 0);

        // Store row differences instead of sorted linked cells. Ordinary
        // glyphs need only the output allocation. Reuse the same plane for
        // all three LCD passes and bound scratch for large display sizes.
        const area = bytes.len / channels;
        var local: [1024]i32 = undefined;
        const band_rows = @max(1, @min(place.height, 65536 / place.width));
        const cells = if (area <= local.len) local[0..area] else try a.alloc(i32, band_rows * place.width);
        defer if (area > local.len) a.free(cells);
        const bottom = place.top - @as(i32, @intCast(place.height));
        const shift = Point.init(
            offset.x - @as(f32, @floatFromInt(place.left)),
            offset.y - @as(f32, @floatFromInt(bottom)),
        );
        const shifts = [_]f32{ -0.3, 0, 0.3 };
        const passes: usize = if (format == .subpixel) 3 else 1;
        for (0..passes) |pass| {
            const phase = if (format == .subpixel) shifts[pass] else 0;
            const channel = if (format == .black) 3 else pass;
            var row: usize = 0;
            while (row < place.height) : (row += band_rows) {
                const count = @min(band_rows, place.height - row);
                var raster = Raster{
                    .cells = cells[0 .. count * place.width],
                    .width = place.width,
                    .bottom = @intCast(row),
                    .top = @intCast(row + count),
                };
                @memset(raster.cells, 0);
                try self.draw(&raster, .init(shift.x + phase, shift.y));
                for (0..count) |y| {
                    const dst = (place.height - 1 - row - y) * place.width * channels + channel;
                    var sum: i32 = 0;
                    for (raster.cells[y * place.width ..][0..place.width], 0..) |delta, x| {
                        sum +%= delta;
                        bytes[dst + x * channels] = coverage(sum);
                    }
                }
            }
        }
        return .{ .placement = place, .data = bytes };
    }
};

const pixel = 256;

/// Zeno's nonzero fill uses a signed shift followed by one's complement.
/// Reversing the winding can change a fractional sample by one byte.
fn coverage(area: i32) u8 {
    const value = area >> 9;
    return @intCast(@min(255, if (value < 0) ~value else value));
}

// Coordinates have eight fractional bits. Wider intermediates keep products
// and control polygon sums defined for large, valid FreeType outlines.
const Fixed = struct {
    x: i64,
    y: i64,

    fn init(v: Vector, shift: Point) Fixed {
        const point = Outline.toPoint(v, 64);
        return .{
            .x = @intFromFloat((point.x + shift.x) * pixel),
            .y = @intFromFloat((point.y + shift.y) * pixel),
        };
    }

    fn add(a: Fixed, b: Fixed) Fixed {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }

    fn shr(a: Fixed, comptime bits: u6) Fixed {
        return .{ .x = a.x >> bits, .y = a.y >> bits };
    }
};

const Raster = struct {
    cells: []i32,
    width: usize,
    bottom: i64,
    top: i64,

    // A cell contributes (cover * 512 - area) here, then its area is
    // restored at the next pixel. Integrating the row gives Zeno's exact
    // wrapping prefix sums, including winding from cells left of the clip.
    fn cell(self: *Raster, x: i64, y: i64, dy: i64, sum_x: i64) void {
        if (dy == 0 or y < self.bottom or y >= self.top or x >= self.width) return;
        const row = @as(usize, @intCast(y - self.bottom)) * self.width;
        const cover: i32 = @intCast(dy * 2 * pixel);
        if (x < 0) {
            self.cells[row] +%= cover;
            return;
        }
        const col: usize = @intCast(x);
        const area: i32 = @intCast(dy * sum_x);
        self.cells[row + col] +%= cover -% area;
        if (col + 1 < self.width) self.cells[row + col + 1] +%= area;
    }

    fn line(self: *Raster, from: Fixed, to: Fixed) void {
        const dx = to.x - from.x;
        const dy = to.y - from.y;
        if (dy == 0) return;
        var x = from.x >> 8;
        var y = from.y >> 8;
        const end_x = to.x >> 8;
        const end_y = to.y >> 8;
        if (@min(y, end_y) >= self.top or @max(y, end_y) < self.bottom) return;
        var fx = from.x & 255;
        var fy = from.y & 255;
        if (dx == 0) {
            // A vertical stem can span many bands. Its exact intersection
            // with each scanline needs no reciprocal or off-band traversal.
            const sign: i64 = if (dy > 0) 1 else -1;
            var low = @max(@min(from.y, to.y), self.bottom * pixel);
            const high = @min(@max(from.y, to.y), self.top * pixel);
            while (low < high) {
                const row = low >> 8;
                const next = @min(high, (row + 1) * pixel);
                self.cell(x, row, (next - low) * sign, fx * 2);
                low = next;
            }
            return;
        }
        if (x != end_x or y != end_y) {
            // Use truncated 24-bit reciprocals, including for exact corner
            // crossings. Direct division rounds the intersections differently.
            const rx = if (x == end_x) 0 else @divTrunc(0xffffff, dx);
            const ry = if (y == end_y) 0 else @divTrunc(0xffffff, dy);
            var cross = dx * fy - dy * fx;
            while (x != end_x or y != end_y) {
                const above = cross - dx * pixel;
                const right = cross + dy * pixel;
                if (cross <= 0 and above > 0) {
                    const next = (cross * rx) >> 24;
                    self.cell(x, y, next - fy, fx);
                    cross -= dy * pixel;
                    fx = pixel;
                    fy = next;
                    x -= 1;
                } else if (above <= 0 and above + dy * pixel > 0) {
                    cross = above;
                    const next = (-cross * ry) >> 24;
                    self.cell(x, y, pixel - fy, fx + next);
                    fx = next;
                    fy = 0;
                    y += 1;
                } else if (above + dy * pixel <= 0 and right >= 0) {
                    cross = right;
                    const next = (cross * rx) >> 24;
                    self.cell(x, y, next - fy, fx + pixel);
                    fx = 0;
                    fy = next;
                    x += 1;
                } else {
                    const next = (-cross * ry) >> 24;
                    self.cell(x, y, -fy, fx + next);
                    cross += dx * pixel;
                    fx = next;
                    fy = pixel;
                    y -= 1;
                }
            }
        }
        self.cell(x, y, (to.y & 255) - fy, fx + (to.x & 255));
    }

    fn quadratic(self: *Raster, from: Fixed, control: Fixed, to: Fixed) void {
        const dx = @abs(from.x + to.x - 2 * control.x);
        const dy = @abs(from.y + to.y - 2 * control.y);
        var bend = @max(dx, dy);
        var depth: u8 = 0;
        while (bend > pixel / 4) : (bend >>= 2) depth += 1;
        self.quadSplit(from, control, to, depth);
    }

    fn quadSplit(self: *Raster, a: Fixed, b: Fixed, c: Fixed, depth: u8) void {
        if (@min(a.y, b.y, c.y) >> 8 >= self.top or @max(a.y, b.y, c.y) >> 8 < self.bottom) return;
        if (depth == 0) return self.line(a, c);
        const ab = a.add(b);
        const bc = b.add(c);
        const mid = ab.add(bc).shr(2);
        self.quadSplit(a, ab.shr(1), mid, depth - 1);
        self.quadSplit(mid, bc.shr(1), c, depth - 1);
    }

    fn cubic(self: *Raster, a: Fixed, b: Fixed, c: Fixed, d: Fixed) void {
        if (@min(a.y, b.y, c.y, d.y) >> 8 >= self.top or @max(a.y, b.y, c.y, d.y) >> 8 < self.bottom) return;
        const bend = @max(
            @abs(2 * a.x - 3 * b.x + d.x),
            @abs(2 * a.y - 3 * b.y + d.y),
            @abs(a.x - 3 * c.x + 2 * d.x),
            @abs(a.y - 3 * c.y + 2 * d.y),
        );
        if (bend <= pixel / 2) return self.line(a, d);
        const ab = a.add(b);
        const bc = b.add(c);
        const cd = c.add(d);
        const abc = ab.add(bc);
        const bcd = bc.add(cd);
        const mid = abc.add(bcd).shr(3);
        self.cubic(a, ab.shr(1), abc.shr(2), mid);
        self.cubic(mid, bcd.shr(2), cd.shr(1), d);
    }
};

const testing = std.testing;

fn vec(x: c_long, y: c_long) Vector {
    return .{ .x = x, .y = y };
}

fn rectangle(left: c_long, bottom: c_long, right: c_long, top: c_long) [4]Vector {
    return .{ vec(left, bottom), vec(left, top), vec(right, top), vec(right, bottom) };
}

fn polygon(points: *const [4]Vector) Outline {
    return .{ .points = points, .tags = &.{ 1, 1, 1, 1 }, .ends = &.{3} };
}

test "Zeno coverage uses linear signed area, nonzero winding and saturation" {
    try testing.expectEqual(0, coverage(511));
    try testing.expectEqual(1, coverage(512));
    try testing.expectEqual(128, coverage(65536));
    try testing.expectEqual(127, coverage(-65536));
    try testing.expectEqual(255, coverage(-131072));
    try testing.expectEqual(255, coverage(262144));
    try testing.expectEqual(255, coverage(std.math.minInt(i32)));

    const outer = rectangle(0, 0, 192, 192);
    const inner = rectangle(64, 64, 128, 128);
    const reverse = [_]Vector{ inner[3], inner[2], inner[1], inner[0] };
    for ([_][4]Vector{ inner, reverse }, [_]u8{ 255, 0 }) |contour, center| {
        var points: [8]Vector = undefined;
        @memcpy(points[0..4], &outer);
        @memcpy(points[4..8], &contour);
        const path = Outline{ .points = &points, .tags = &@as([8]u8, @splat(1)), .ends = &.{ 3, 7 } };
        var mask = (try path.render(testing.allocator, .{}, .alpha)).?;
        defer mask.deinit(testing.allocator);
        try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255, center, 255, 255, 255, 255 }, mask.data);
    }
}

test "Zeno bottom-left placement, fractional phase, BGRA and black emoji masks" {
    const points = rectangle(-128, -64, -64, 0);
    const path = polygon(&points);
    const offset = Point.init(0.25, 0.25);
    var alpha = (try path.render(testing.allocator, offset, .alpha)).?;
    defer alpha.deinit(testing.allocator);
    try testing.expectEqual(Placement{ .left = -2, .top = 1, .width = 2, .height = 2 }, alpha.placement);
    try testing.expectEqualSlices(u8, &.{ 48, 16, 144, 48 }, alpha.data);
    var black = (try path.render(testing.allocator, offset, .black)).?;
    defer black.deinit(testing.allocator);
    try testing.expectEqual(alpha.placement, black.placement);
    for (std.mem.bytesAsSlice([4]u8, black.data), alpha.data) |pixel_value, byte|
        try testing.expectEqual([4]u8{ 0, 0, 0, byte }, pixel_value);

    var lcd = (try path.render(testing.allocator, .init(0.25, 0), .subpixel)).?;
    defer lcd.deinit(testing.allocator);
    try testing.expectEqual(Placement{ .left = -2, .top = 0, .width = 2, .height = 1 }, lcd.placement);
    try testing.expectEqualSlices(u8, &.{ 243, 192, 116, 0, 0, 64, 140, 0 }, lcd.data);

    // At scale 1.5 a quarter-pixel variant is exactly one sixth. Snapping
    // through a FreeType transform first would produce 212 and 44 instead.
    var third = (try path.render(testing.allocator, .init(1.0 / 6.0, 0), .alpha)).?;
    defer third.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &.{ 214, 42 }, third.data);
}

test "Zeno sloped edges use truncated reciprocals and exact corner crossings" {
    const shallow = Outline{
        .points = &.{ vec(0, 0), vec(0, 64), vec(192, 0) },
        .tags = &.{ 1, 1, 1 },
        .ends = &.{2},
    };
    var row = (try shallow.render(testing.allocator, .{}, .alpha)).?;
    defer row.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &.{ 213, 127, 42 }, row.data);
    var diagonal = shallow;
    diagonal.points = &.{ vec(0, 0), vec(0, 128), vec(128, 0) };
    var square = (try diagonal.render(testing.allocator, .{}, .alpha)).?;
    defer square.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, &.{ 128, 0, 255, 128 }, square.data);
}

test "Zeno quadratic and cubic split thresholds determine single-pixel area" {
    // Both curves span a unit square and close along the baseline. Their
    // four chords enclose 20480 and 35328 square subpixels respectively.
    const quadratic = Outline{
        .points = &.{ vec(0, 0), vec(32, 64), vec(64, 0) },
        .tags = &.{ 0x21, 0x10, 1 },
        .ends = &.{2},
    };
    const cubic = Outline{
        .points = &.{ vec(0, 0), vec(0, 64), vec(64, 64), vec(64, 0) },
        .tags = &.{ 1, 2, 2, 1 },
        .ends = &.{3},
    };
    for ([_]Outline{ quadratic, cubic }, [_]u8{ 80, 138 }) |path, expected| {
        var mask = (try path.render(testing.allocator, .{}, .alpha)).?;
        defer mask.deinit(testing.allocator);
        try testing.expectEqualSlices(u8, &.{expected}, mask.data);
    }
}

test "Skrifa conic start rotation and implied midpoints precede positioning" {
    try testing.expectEqual(vec(-1, 0), Outline.midpoint(vec(-3, 1), vec(0, -2)));
    const implied = Outline{
        .points = &.{ vec(-65, -64), vec(-65, 64), vec(64, 64), vec(64, -64) },
        .tags = &.{ 0, 0, 0, 0 },
        .ends = &.{3},
    };
    const explicit = Outline{
        .points = &.{
            vec(-65, -64), vec(-65, 0), vec(-65, 64), vec(0, 64),
            vec(64, 64),   vec(64, 0),  vec(64, -64), vec(0, -64),
        },
        .tags = &.{ 0, 1, 0, 1, 0, 1, 0, 1 },
        .ends = &.{7},
    };
    const phase = Point.init(1.0 / 6.0, 0.25);
    var a = (try implied.render(testing.allocator, phase, .subpixel)).?;
    defer a.deinit(testing.allocator);
    var b = (try explicit.render(testing.allocator, phase, .subpixel)).?;
    defer b.deinit(testing.allocator);
    try testing.expectEqual(a.placement, b.placement);
    try testing.expectEqualSlices(u8, a.data, b.data);
}

test "Zeno randomized fractional rectangles agree with exact clipped area" {
    var generator = std.Random.DefaultPrng.init(0x8033604e);
    const random = generator.random();
    for (0..256) |_| {
        const x0 = random.intRangeAtMost(i32, -200, 100);
        const y0 = random.intRangeAtMost(i32, -200, 100);
        const x1 = x0 + random.intRangeAtMost(i32, 1, 320);
        const y1 = y0 + random.intRangeAtMost(i32, 1, 320);
        const dx = random.intRangeAtMost(i32, 0, 255);
        const dy = random.intRangeAtMost(i32, 0, 255);
        const points = rectangle(x0, y0, x1, y1);
        const offset = Point.init(@as(f32, @floatFromInt(dx)) / 256, @as(f32, @floatFromInt(dy)) / 256);
        var mask = (try polygon(&points).render(testing.allocator, offset, .alpha)).?;
        defer mask.deinit(testing.allocator);
        const place = mask.placement;
        try testing.expectEqual((4 * x0 + dx) >> 8, place.left);
        try testing.expectEqual((4 * y1 + dy + 255) >> 8, place.top);
        for (mask.data, 0..) |alpha, i| {
            const x = (place.left + @as(i32, @intCast(i % place.width))) * 256;
            const y = (place.top - 1 - @as(i32, @intCast(i / place.width))) * 256;
            const width = @min(x + 256, x1 * 4 + dx) - @max(x, x0 * 4 + dx);
            const height = @min(y + 256, y1 * 4 + dy) - @max(y, y0 * 4 + dy);
            try testing.expectEqual(@as(u8, @intCast(@min(255, (width * height) >> 8))), alpha);
        }
    }
}

test "Zeno rejects malformed contours and invalid extents without leaking" {
    const empty = Outline{ .points = &.{}, .tags = &.{}, .ends = &.{} };
    try testing.expect(try empty.render(testing.allocator, .{}, .alpha) == null);
    const points = rectangle(0, 0, 64, 64);
    var path = polygon(&points);
    path.ends = &.{ 2, 1 };
    try testing.expectError(error.InvalidOutline, path.bounds(64));
    path.ends = &.{4};
    try testing.expectError(error.InvalidOutline, path.bounds(64));
    path.ends = &.{3};
    path.tags = &.{ 1, 1 };
    try testing.expectError(error.InvalidOutline, path.bounds(64));
    path.tags = &.{ 1, 2, 1, 1 };
    try testing.expectError(error.InvalidOutline, path.render(testing.allocator, .{}, .alpha));
    path.tags = &.{ 2, 2, 1, 1 };
    try testing.expectError(error.InvalidOutline, path.render(testing.allocator, .{}, .subpixel));
    try testing.expectError(error.InvalidGlyphBounds, path.render(testing.allocator, .init(std.math.inf(f32), 0), .alpha));
    const huge = Placement{ .left = 0, .top = 0, .width = std.math.maxInt(usize), .height = 2 };
    try testing.expectError(error.InvalidGlyphBounds, huge.byteCount(4));
}

fn exerciseAllocations(a: Allocator) !void {
    const points = rectangle(0, 0, 65 * 64, 17 * 64);
    var mask = (try polygon(&points).render(a, .init(0.25, 0), .subpixel)).?;
    defer mask.deinit(a);
    try testing.expectEqual(66 * 17 * 4, mask.data.len);
}

test "Zeno scratch growth is fallible and row bands preserve winding" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseAllocations, .{});
    const points = rectangle(0, 0, 257 * 64, 257 * 64);
    var mask = (try polygon(&points).render(testing.allocator, .{}, .alpha)).?;
    defer mask.deinit(testing.allocator);
    try testing.expectEqual(257 * 257, mask.data.len);
    try testing.expect(std.mem.indexOfNone(u8, mask.data, &.{255}) == null);
}
