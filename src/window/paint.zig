//! Logical drawing operations and device-pixel conversion. Zig rewrite of
//! crates/gpui/src/window.rs, zed-industries/gpui 8033604e6b36, Apache-2.0.
const std = @import("std");
const g = @import("../geometry.zig");
const c = @import("../color.zig");
const f = @import("../font.zig");
const style = @import("../style.zig");
const scene = @import("../scene.zig");
const path = @import("../path.zig");
const grid = @import("../layout/rounding.zig");
const P = g.Pixels;
const S = g.ScaledPixels;
const Bounds = g.Bounds(P);
const Rect = g.Bounds(S);
const Point = g.Point(P);
const Mask = style.ContentMask(P);
const px = g.px;

pub const PaintQuad = struct {
    bounds: Bounds,
    corner_radii: g.Corners(P) = .{},
    background: c.Background = .{},
    border_widths: g.Edges(P) = .{},
    border_color: c.Hsla = .{},
    border_style: style.BorderStyle = .solid,

    pub fn cornerRadii(self: PaintQuad, radii: anytype) PaintQuad {
        var result = self;
        result.corner_radii = .from(radii);
        return result;
    }
    pub fn borderWidths(self: PaintQuad, widths: anytype) PaintQuad {
        var result = self;
        result.border_widths = .from(widths);
        return result;
    }
    pub fn borderColor(self: PaintQuad, color: anytype) PaintQuad {
        var result = self;
        result.border_color = .from(color);
        return result;
    }
    pub fn withBackground(self: PaintQuad, background: anytype) PaintQuad {
        var result = self;
        result.background = .from(background);
        return result;
    }
};

pub fn quad(bounds: Bounds, radii: anytype, background: anytype, widths: anytype, color: anytype, border_style: style.BorderStyle) PaintQuad {
    return .{ .bounds = bounds, .corner_radii = .from(radii), .background = .from(background), .border_widths = .from(widths), .border_color = .from(color), .border_style = border_style };
}

pub fn fill(bounds: Bounds, background: anytype) PaintQuad {
    return .{ .bounds = bounds, .background = .from(background) };
}

pub fn outline(bounds: Bounds, color: anytype, border_style: style.BorderStyle) PaintQuad {
    return .{ .bounds = bounds, .border_widths = .from(px(1)), .border_color = .from(color), .border_style = border_style };
}

fn point(x: f32, y: f32) g.Point(S) {
    return .init(.init(x), .init(y));
}

/// Snap both edges independently. Shared edges snap to the same position.
pub fn snapBounds(bounds: Bounds, scale: f32) Rect {
    const left = grid.roundToDevicePixel(bounds.left().value, scale);
    const top = grid.roundToDevicePixel(bounds.top().value, scale);
    const right = @max(left, grid.roundToDevicePixel(bounds.right().value, scale));
    const bottom = @max(top, grid.roundToDevicePixel(bounds.bottom().value, scale));
    return .fromCorners(point(left, top), point(right, bottom));
}

/// Empty clips stay empty even when their origins have fractional coordinates.
pub fn coverBounds(bounds: Bounds, scale: f32) Rect {
    const left = @floor(bounds.left().value * scale);
    const top = @floor(bounds.top().value * scale);
    if (bounds.isEmpty()) return .init(point(left, top), .{});
    const right = @max(left, @ceil(bounds.right().value * scale));
    const bottom = @max(top, @ceil(bounds.bottom().value * scale));
    return .fromCorners(point(left, top), point(right, bottom));
}

fn spreadRadius(radius: P, spread: P) P {
    const r = radius.value;
    const s = spread.value;
    const growth = if (r < s) blk: {
        const d = r / s - 1;
        break :blk 1 + d * d * d;
    } else 1;
    return px(@max(0, r + s * growth));
}

fn spreadRadii(radii: g.Corners(P), spread: P, scale: f32) g.Corners(S) {
    var result: g.Corners(S) = undefined;
    inline for (@typeInfo(g.Corners(P)).@"struct".field_names) |field| {
        @field(result, field) = spreadRadius(@field(radii, field), spread).scale(scale);
    }
    return result;
}

/// Maximal axis-aligned region that does not need the rounded border shader.
/// Leave an extra pixel around the edge for antialiasing.
fn largestBorderInterior(q: scene.Quad) Rect {
    const w = q.bounds.size.width.value;
    const h = q.bounds.size.height.value;
    const diag = @sqrt(w * w + h * h);
    if (diag == 0) return .{};
    const cos = h / diag;
    const sin = w / diag;
    const radii = q.corner_radii;
    const widths = q.border_widths;
    const inset = struct {
        fn along(factor: f32, a: S, b: S, width: S) f32 {
            const radius = @max(a.value, b.value);
            return 1 + @max(width.value, radius - (radius - width.value) * factor);
        }
    }.along;
    return .fromCorners(
        q.bounds.origin.add(point(inset(cos, radii.top_left, radii.bottom_left, widths.left), inset(sin, radii.top_left, radii.top_right, widths.top))),
        q.bounds.bottomRight().sub(point(inset(cos, radii.top_right, radii.bottom_right, widths.right), inset(sin, radii.bottom_left, radii.bottom_right, widths.bottom))),
    );
}

pub const Exclusion = struct {
    start: S,
    end: S,
    fn before(_: void, a: Exclusion, b: Exclusion) bool {
        return a.start.value < b.start.value;
    }
};

/// A borrowed snapshot of the window's paint state. On failure the owner
/// discards the uncommitted frame, including any prior strips of a quad.
pub const Painter = PaintTarget(scene.Scene);

/// Target may be a Scene or a frame record store. Recording goes through the
/// same device conversion and clipping as direct drawing.
pub fn PaintTarget(comptime Target: type) type {
    return struct {
        const Self = @This();
        scene: *Target,
        scale_factor: f32,
        content_mask: Mask,
        opacity: f32 = 1,

        fn mask(self: Self) style.ContentMask(S) {
            return .{ .bounds = coverBounds(self.content_mask.bounds, self.scale_factor) };
        }

        fn stroke(self: Self, x: P) S {
            return .init(grid.roundStrokeToDevicePixel(x.value, self.scale_factor));
        }

        pub fn paintQuad(self: Self, logical: PaintQuad) !void {
            if (self.content_mask.bounds.isEmpty()) return;
            const bounds = snapBounds(logical.bounds, self.scale_factor);
            const clip = self.mask();
            // Test snapped edges against the outward-rounded clip. Testing
            // logical rectangles instead would lose visible edge pixels.
            if (scene.visibleIntersection(bounds, clip.bounds) == null) return;
            const size = logical.bounds.size;
            const max = @min(size.width.value, size.height.value) / 2;
            const snapped_max = @min(bounds.size.width.value, bounds.size.height.value) / 2;
            var q: scene.Quad = .{
                .bounds = bounds,
                .content_mask = clip,
                .background = logical.background.opacity(self.opacity),
                .border_color = logical.border_color.opacity(self.opacity),
                .border_style = logical.border_style,
            };
            inline for (@typeInfo(g.Edges(P)).@"struct".field_names) |field|
                @field(q.border_widths, field) = self.stroke(@field(logical.border_widths, field));
            inline for (@typeInfo(g.Corners(P)).@"struct".field_names) |field| {
                const radius = @field(logical.corner_radii, field).value;
                const scaled = radius * self.scale_factor;
                @field(q.corner_radii, field) = .init(if (radius <= max) @min(scaled, snapped_max) else scaled);
            }
            try self.insertQuad(q);
        }

        fn insertQuad(self: Self, q: scene.Quad) !void {
            const bg = !q.background.isTransparent();
            const no_width = std.meta.eql(q.border_widths, g.Edges(S){});
            if (!bg and (no_width or q.border_color.isTransparent())) return;
            const square = std.meta.eql(q.corner_radii, g.Corners(S){});
            if (square and no_width) return self.scene.insertPrimitive(q);
            const plain = square and q.border_style == .solid and (!bg or q.border_color.isOpaque());
            const outer = q.bounds;
            const inner = if (plain) outer.extend(q.border_widths.mul(-1.0)) else largestBorderInterior(q);
            // Splitting is worthwhile only when the saved fragment work
            // outweighs the additional primitives. A single quad chooses
            // its border edge by half, so thick asymmetric edges must split.
            const saved = if (plain) outer.size else inner.size;
            const midpoint = outer.center();
            if (saved.width.value * saved.height.value < 1024 and (bg or q.background.asSolid() != null) and
                inner.left().value <= midpoint.x.value and midpoint.x.value <= inner.right().value and
                inner.top().value <= midpoint.y.value and midpoint.y.value <= inner.bottom().value)
                return self.scene.insertPrimitive(q);
            var strip = q;
            if (plain) {
                strip.background = .from(q.border_color);
                strip.border_widths = .{};
            }
            if (inner.isEmpty()) return self.scene.insertPrimitive(strip);
            if (bg) {
                var center = q;
                center.content_mask.bounds = q.content_mask.bounds.intersect(inner);
                center.border_widths = .{};
                center.corner_radii = .{};
                try self.scene.insertPrimitive(center);
            }
            // Keep original quad bounds for gradients, corner geometry and dashes.
            const strips = [_]Rect{
                .fromCorners(outer.origin, .init(outer.right(), inner.top())),
                .fromCorners(.init(outer.left(), inner.bottom()), outer.bottomRight()),
                .fromCorners(.init(outer.left(), inner.top()), inner.bottomLeft()),
                .fromCorners(inner.topRight(), .init(outer.right(), inner.bottom())),
            };
            for (strips) |clip| {
                strip.content_mask.bounds = q.content_mask.bounds.intersect(clip);
                try self.scene.insertPrimitive(strip);
            }
        }

        pub fn paintPath(self: Self, shape: path.Path, color: anytype) !void {
            var painted = try scene.PaintedPath.init(self.scene.allocator, shape, self.scale_factor, self.content_mask, c.Background.from(color).opacity(self.opacity));
            defer painted.deinit();
            try self.scene.insertPrimitive(painted);
        }

        pub fn paintDropShadows(self: Self, bounds: Bounds, radii: g.Corners(P), shadows: []const style.BoxShadow) !void {
            try self.paintShadows(bounds, radii, shadows, false);
        }
        pub fn paintInsetShadows(self: Self, bounds: Bounds, radii: g.Corners(P), shadows: []const style.BoxShadow) !void {
            try self.paintShadows(bounds, radii, shadows, true);
        }

        fn paintShadows(self: Self, bounds: Bounds, radii: g.Corners(P), shadows: []const style.BoxShadow, comptime inset: bool) !void {
            const scale = self.scale_factor;
            const clip = self.mask();
            for (shadows) |shadow| {
                if (shadow.inset != inset) continue;
                const spread = if (inset) shadow.spread_radius.neg() else shadow.spread_radius;
                const shape = coverBounds(bounds.add(shadow.offset).dilate(spread), scale);
                if (!inset and shape.isEmpty()) continue;
                const blur = shadow.blur_radius.scale(scale);
                try self.scene.insertPrimitive(scene.Shadow{
                    .blur_radius = blur,
                    .color = shadow.color.opacity(self.opacity),
                    .bounds = if (inset) coverBounds(bounds, scale) else shape.dilate(blur.mul(3)),
                    .content_mask = clip,
                    .corner_radii = if (inset) radii.scale(scale) else .{},
                    .shape_bounds = shape,
                    .shape_corner_radii = spreadRadii(radii, spread, scale),
                    .inset = .from(inset),
                });
            }
        }

        pub fn underlineBounds(self: Self, origin: Point, width: P, line: f.UnderlineStyle) Rect {
            const scale = self.scale_factor;
            const height = if (line.wavy) S.init(@max(line.thickness.value, 0) * scale * 3) else self.stroke(line.thickness);
            return .init(point(grid.roundToDevicePixel(origin.x.value, scale), grid.roundToDevicePixel(origin.y.value, scale)), .init(self.stroke(width), height));
        }

        fn underline(self: Self, origin: Point, width: P, line: f.UnderlineStyle) scene.Underline {
            return .{
                .wave_thickness = .init(@max(line.thickness.value, 0) * self.scale_factor),
                .bounds = self.underlineBounds(origin, width, line),
                .content_mask = self.mask(),
                .color = (line.color orelse c.Hsla{}).opacity(self.opacity),
                .thickness = self.stroke(line.thickness),
                .wavy = .from(line.wavy),
            };
        }

        pub fn paintUnderline(self: Self, origin: Point, width: P, line: f.UnderlineStyle) !void {
            try self.scene.insertPrimitive(self.underline(origin, width, line));
        }

        pub fn paintStrikethrough(self: Self, origin: Point, width: P, line: f.StrikethroughStyle) !void {
            try self.paintUnderline(origin, width, .{ .thickness = line.thickness, .color = line.color });
        }

        /// Clip the stroke instead of restarting its wave after each exclusion.
        pub fn paintUnderlineWithExclusions(self: Self, origin: Point, width: P, line: f.UnderlineStyle, exclusions: []const Exclusion) !void {
            var u = self.underline(origin, width, line);
            if (exclusions.len == 0) return self.scene.insertPrimitive(u);
            const visible = u.bounds.intersect(u.content_mask.bounds);
            if (visible.isEmpty()) return;
            var local: [4]Exclusion = undefined;
            var spans = std.ArrayList(Exclusion).initBuffer(&local);
            const allocator = self.scene.allocator;
            defer if (spans.capacity > local.len) spans.deinit(allocator);
            for (exclusions) |excluded| {
                const start = @max(visible.left().value, excluded.start.value);
                const end = @min(visible.right().value, excluded.end.value);
                if (start >= end) continue;
                if (spans.items.len == local.len) {
                    var heap = try std.ArrayList(Exclusion).initCapacity(allocator, exclusions.len);
                    heap.appendSliceAssumeCapacity(spans.items);
                    spans = heap;
                }
                spans.appendAssumeCapacity(.{ .start = .init(start), .end = .init(end) });
            }
            if (spans.items.len == 0) return self.scene.insertPrimitive(u);
            std.mem.sortUnstable(Exclusion, spans.items, {}, Exclusion.before);
            var start = visible.left();
            for (spans.items) |gap| {
                if (start.value < gap.start.value) {
                    u.content_mask.bounds = .fromCorners(.init(start, visible.top()), .init(gap.start, visible.bottom()));
                    try self.scene.insertPrimitive(u);
                }
                start = .init(@max(start.value, gap.end.value));
            }
            if (start.value < visible.right().value) {
                u.content_mask.bounds = .fromCorners(.init(start, visible.top()), visible.bottomRight());
                try self.scene.insertPrimitive(u);
            }
        }
    };
}

const t = std.testing;
fn box(x: f32, y: f32, w: f32, h: f32) Bounds {
    return .init(.init(px(x), px(y)), .init(px(w), px(h)));
}
fn painter(frame: *scene.Scene, scale: f32) Painter {
    return .{ .scene = frame, .content_mask = .{ .bounds = box(-100, -100, 200, 200) }, .scale_factor = scale };
}

test "painter culls clipped quads before strip generation and preserves outward-rounded edge pixels" {
    const Sink = struct {
        calls: usize = 0,
        pub fn insertPrimitive(self: *@This(), _: scene.Quad) !void {
            self.calls += 1;
        }
    };
    var sink: Sink = .{};
    var p: PaintTarget(Sink) = .{ .scene = &sink, .scale_factor = 1.25, .content_mask = .{ .bounds = box(1.25, 0.25, 20, 0) } };
    const shape = quad(box(0, 0, 32, 32), px(5), c.red(), px(1), c.black(), .solid);
    try p.paintQuad(shape);
    p.content_mask.bounds = box(0, 35, 32, 2);
    try p.paintQuad(shape);
    try t.expectEqual(0, sink.calls);
    // At 1.25x the quad's right edge rounds up to 3 and the mask's left
    // edge rounds down to 2, even though the logical rectangles are apart.
    p.content_mask.bounds = box(2.3, 0, 2, 4);
    try p.paintQuad(fill(box(0, 0, 2.2, 4), c.red()));
    try t.expectEqual(1, sink.calls);
}

test "painter partitions background and opaque borders without overdraw at fractional scales" {
    var frame = scene.Scene.init(t.allocator);
    defer frame.deinit();
    const bounds = box(-3.5, 1.1, 25, 14);
    for ([_]f32{ 0.875, 1, 1.25, 1.5, 2, 2.75 }) |scale| {
        frame.clear();
        const p = painter(&frame, scale);
        try p.paintQuad(quad(bounds, px(0), c.red(), px(0.51), c.black(), .solid));
        const snapped = snapBounds(bounds, scale);
        if (snapped.size.width.value * snapped.size.height.value < 1024) {
            try t.expectEqual(1, frame.quads.items.len);
            try t.expect(frame.quads.items[0].border_widths.left.value > 0);
            continue;
        }
        try t.expectEqual(5, frame.quads.items.len);
        var area: f32 = 0;
        for (frame.quads.items, 0..) |q, i| {
            const clip = q.content_mask.bounds;
            try t.expectEqual(snapped, q.bounds);
            try t.expectEqual(g.Edges(S){}, q.border_widths);
            try t.expectEqual(if (i == 0) c.red() else c.black(), q.background.solid);
            for (frame.quads.items[0..i]) |prev| try t.expect(clip.intersect(prev.content_mask.bounds).isEmpty());
            area += clip.size.width.value * clip.size.height.value;
        }
        try t.expectEqual(snapped.size.width.value * snapped.size.height.value, area);
    }
}

test "painter clips empty and transparent fills, preserves oversized authored radii and opacity" {
    var frame = scene.Scene.init(t.allocator);
    defer frame.deinit();
    var p = painter(&frame, 1);
    p.opacity = 0.5;
    const b = box(0, 0, 7.5, 6.5);
    try p.paintQuad(fill(b, c.Hsla{}));
    try t.expectEqual(0, frame.quads.items.len);
    try p.paintQuad(outline(b, c.black(), .solid).cornerRadii(px(3.25)).borderWidths(px(1.5)));
    const q = frame.quads.items[0];
    try t.expectEqual(3, q.corner_radii.top_left.value);
    try t.expectEqual(1, q.border_widths.top.value);
    try t.expectEqual(0.5, q.border_color.a);
    frame.clear();
    try p.paintQuad(fill(b, c.red()).cornerRadii(px(9)).borderColor(c.black()));
    try t.expectEqual(9, frame.quads.items[0].corner_radii.bottom_right.value);
    try t.expect(coverBounds(box(-0.5, -0.5, 0, 1), 1.25).isEmpty());
}

test "painter handles both shadow passes and retains binned path data" {
    var frame = scene.Scene.init(t.allocator);
    defer frame.deinit();
    const p = painter(&frame, 1.5);
    const b = box(0, 0, 24, 12);
    const shadows = [_]style.BoxShadow{
        .{ .color = c.red(), .offset = .{}, .blur_radius = px(2), .spread_radius = px(4) },
        .{ .color = c.black(), .offset = .{}, .inset = true, .spread_radius = px(3) },
    };
    try p.paintDropShadows(b, .from(px(2)), &shadows);
    try p.paintInsetShadows(b, .from(px(2)), &shadows);
    try t.expectEqual(2, frame.shadows.items.len);
    const drop = frame.shadows.items[0];
    try t.expectEqual(66, drop.bounds.size.width.value);
    try t.expectEqual(8.25, drop.shape_corner_radii.top_left.value);
    const inset = frame.shadows.items[1];
    try t.expect(inset.inset.asBool());
    try t.expectEqual(0, inset.shape_corner_radii.top_left.value);
    {
        var builder = path.PathBuilder.fill(t.allocator);
        defer builder.deinit();
        try builder.moveTo(b.origin);
        try builder.lineTo(b.topRight());
        try builder.lineTo(b.bottomRight());
        try builder.close();
        var shape = try builder.build();
        defer shape.deinit();
        try p.paintPath(shape, c.red());
    }
    try t.expect(frame.paths.items[0].tileCount() > 0);
}

test "painter merges unsorted intersecting exclusions without shifting wave phase" {
    var frame = scene.Scene.init(t.allocator);
    defer frame.deinit();
    const p = painter(&frame, 1.5);
    const line = f.UnderlineStyle{ .thickness = px(0.5), .color = c.black(), .wavy = true };
    const gap = struct {
        fn make(start: f32, end: f32) Exclusion {
            return .{ .start = .init(start), .end = .init(end) };
        }
    }.make;
    try p.paintUnderlineWithExclusions(.{}, px(20), line, &.{ gap(15, 21), gap(-1, 2), gap(10, 14), gap(14, 16), gap(3, 4), gap(10, 11), gap(24, 80) });
    try t.expectEqual(3, frame.underlines.items.len);
    for (frame.underlines.items, [_]f32{ 2, 4, 21 }, [_]f32{ 3, 10, 24 }) |item, x1, x2| {
        try t.expectEqual(0, item.bounds.origin.x.value);
        try t.expectEqual(2.25, item.bounds.size.height.value);
        try t.expectEqual(0.75, item.wave_thickness.value);
        try t.expectEqual(1, item.thickness.value);
        try t.expectEqual(x1, item.content_mask.bounds.left().value);
        try t.expectEqual(x2, item.content_mask.bounds.right().value);
    }
    try p.paintStrikethrough(.{}, px(20), .{ .thickness = px(0.1), .color = c.black() });
    try t.expectEqual(1, frame.underlines.items[3].bounds.size.height.value);
}
