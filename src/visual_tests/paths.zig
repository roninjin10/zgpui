//! Paths and ordering. Zig rewrite under Apache-2.0 of
//! crates/gpui_visual_tests/src/scenes/{primitives,path_geometry,draw_order}.rs.
const std = @import("std");
const ui = @import("../window.zig");
const cells = @import("cells.zig");
const path = @import("../path.zig");
const c = @import("../color.zig");
const rgb = @import("scene.zig").rgb;
const Builder = path.PathBuilder;
const App = @import("../app.zig").App;
const g = @import("../geometry.zig");
const px = g.px;
const W = cells.W;
const V = cells.SceneView;
const pt = cells.point;
const Point = g.Point(g.Pixels);
const Str = cells.Str;
const Kind = enum { strokes, fills, caps, joins, cubic, rules };
const Spec = struct { kind: Kind, width: f32, height: f32, columns: []const Str, rows: []const Str };
const grids = [_]Spec{
    .{ .kind = .strokes, .width = 96, .height = 96, .columns = &.{ "width 0.5", "width 1", "width 2", "width 4", "width 8" }, .rows = &.{ "solid", "dashed 4,4" } },
    .{ .kind = .fills, .width = 96, .height = 96, .columns = &.{ "star", "circle", "sliver", "overlap", "gradient" }, .rows = &.{"fill"} },
    .{ .kind = .caps, .width = 104, .height = 48, .columns = &.{ "Butt", "Round", "Square" }, .rows = &.{"Stroke caps"} },
    .{ .kind = .joins, .width = 104, .height = 96, .columns = &.{ "Miter", "MiterClip", "Round", "Bevel" }, .rows = &.{ "Miter limit 5", "Miter limit 2" } },
    .{ .kind = .cubic, .width = 104, .height = 72, .columns = &.{ "Solid", "Dash 18,9,5", "Fill" }, .rows = &.{"Cubic Bézier"} },
    .{ .kind = .rules, .width = 104, .height = 80, .columns = &.{ "Star", "Same winding", "Opposite winding" }, .rows = &.{ "EvenOdd", "NonZero" } },
};
pub fn build(v: *V) !cells.Div {
    var root = try v.root();
    if (v.spec.kind.? == .draw_order) return root.child((try v.box(376, 192)).child(try v.painted(Stack{ .v = v })));
    for (if (v.spec.kind.? == .paths) grids[0..2] else grids[2..]) |spec| {
        var grid = try v.grid(spec.width, spec.height, spec.columns);
        for (spec.rows, 0..) |label, r| {
            var row = try v.row(label);
            for (0..spec.columns.len) |i| {
                const painter = Paint{ .kind = spec.kind, .v = v, .i = i, .r = r };
                row = row.child(if (v.spec.kind.? == .paths) try grid.cell(try v.shape(80, 80, painter)) else try grid.cell(try v.painted(painter)));
            }
            grid.append(row);
        }
        root = root.child(grid.content);
    }
    return root;
}

pub fn draw(w: *W, builder: *Builder, color: anytype) !void {
    var shape = try builder.build();
    defer shape.deinit();
    try w.paintPath(shape, color);
}
fn circle(w: *W, origin: Point, x: f32, r: f32, color: c.Hsla) !void {
    var b = Builder.fill(w.allocator);
    defer b.deinit();
    try b.moveTo(origin.add(pt(x + r, 40)));
    try b.arcTo(pt(r, r), px(0), false, false, origin.add(pt(x - r, 40)));
    try b.arcTo(pt(r, r), px(0), false, false, origin.add(pt(x + r, 40)));
    try b.close();
    try draw(w, &b, color);
}

const Paint = struct {
    kind: Kind,
    v: *V,
    i: usize,
    r: usize,
    pub fn call(self: *Paint, bounds: cells.Bounds, _: void, w: *W, _: *App) !void {
        const i = self.i;
        const r = self.r;
        const o = bounds.origin;
        const accent = self.v.p.accent;
        var b = Builder.fill(w.allocator);
        defer b.deinit();
        switch (self.kind) {
            .strokes => {
                b = b.withStyle(.{ .stroke = .{ .line_width = ([_]f32{ 0.5, 1, 2, 4, 8 })[i] } });
                if (r != 0) try b.dashArray(&.{ px(4), px(4) });
                try b.moveTo(o.add(pt(4, 30)));
                for (0..6) |k| try b.lineTo(o.add(pt(16 + 12 * cells.float(k), if (k % 2 == 0) 6 else 30)));
                try b.moveTo(o.add(pt(4, 74)));
                try b.curveTo(o.add(pt(76, 74)), o.add(pt(40, 20)));
            },
            .fills => switch (i) {
                0 => {
                    b = b.withStyle(.{ .fill = .{ .fill_rule = .non_zero } });
                    var pts: [5]Point = undefined;
                    for (&pts, 0..) |*p, k| {
                        const angle = -std.math.pi / 2.0 + cells.float(k) * 4 * std.math.pi / 5;
                        p.* = o.add(pt(40 + 36 * @cos(angle), 42 + 36 * @sin(angle)));
                    }
                    try b.addPolygon(&pts, true);
                },
                1 => return circle(w, o, 40, 34, accent),
                2 => try b.addPolygon(&.{ o.add(pt(2, 70)), o.add(pt(78, 8)), o.add(pt(78, 11)) }, true),
                3 => {
                    for ([_]f32{ 28, 52 }) |x| try circle(w, o, x, 24, accent.opacity(0.5));
                    return;
                },
                else => {
                    try b.moveTo(o.add(pt(4, 76)));
                    try b.curveTo(o.add(pt(40, 4)), o.add(pt(4, 4)));
                    try b.curveTo(o.add(pt(76, 76)), o.add(pt(76, 4)));
                    try b.close();
                    return draw(w, &b, c.linearGradient(180, c.linearColorStop(accent, 0), c.linearColorStop(rgb(0xf59e0b), 1)));
                },
            },
            .caps => {
                b = b.withStyle(.{ .stroke = .{ .line_width = 16, .line_cap = ([_]path.LineCap{ .butt, .round, .square })[i] } });
                try b.moveTo(pt(24, 24));
                try b.lineTo(pt(80, 24));
            },
            .joins => {
                b = b.withStyle(.{ .stroke = .{ .line_width = 16, .line_join = ([_]path.LineJoin{ .miter, .miter_clip, .round, .bevel })[i], .miter_limit = if (r == 0) 5 else 2 } });
                try b.moveTo(pt(40, 84));
                try b.lineTo(pt(52, 42));
                try b.lineTo(pt(64, 84));
            },
            .cubic => {
                if (i != 2) b = b.withStyle(.{ .stroke = .{ .line_width = 6 } });
                if (i == 1) try b.dashArray(&.{ px(18), px(9), px(5) });
                try b.moveTo(pt(10, 36));
                try b.cubicBezierTo(pt(94, 36), pt(34, -12), pt(70, 84));
            },
            .rules => {
                b = b.withStyle(.{ .fill = .{ .fill_rule = if (r == 0) .even_odd else .non_zero } });
                if (i == 0) try b.addPolygon(&.{ pt(52, 8), pt(72, 70), pt(20, 32), pt(84, 32), pt(32, 70) }, true) else {
                    try b.addPolygon(&.{ pt(20, 8), pt(84, 8), pt(84, 72), pt(20, 72) }, true);
                    var inner = [_]Point{ pt(36, 24), pt(68, 24), pt(68, 56), pt(36, 56) };
                    if (i == 2) std.mem.reverse(Point, &inner);
                    try b.addPolygon(&inner, true);
                }
            },
        }
        if (self.kind != .fills and self.kind != .strokes) b.translate(o);
        try draw(w, &b, accent);
    }
};
const Stack = struct {
    v: *V,
    pub fn call(self: *Stack, bounds: cells.Bounds, _: void, w: *W, _: *App) !void {
        var line = try w.textSystem().shapeLine("GPUI", px(48), &.{.{ .len = 4, .font = @import("../font.zig").Font.init("IBM Plex Sans").bold(), .color = rgb(0x231508) }}, null);
        defer line.deinit();
        for (0..2) |i| {
            const o = bounds.origin.add(pt(0, 104 * cells.float(i)));
            const band = ui.fill(.init(o.add(pt(0, 36)), cells.extent(376, 16)), self.v.p.accent);
            if (i == 0) try w.paintQuad(band);
            var b = Builder.fill(w.allocator);
            defer b.deinit();
            try b.addPolygon(&.{ o.add(pt(12, 8)), o.add(pt(144, 8)), o.add(pt(192, 44)), o.add(pt(144, 80)), o.add(pt(12, 80)) }, true);
            try draw(w, &b, rgb(0xfbbf60));
            try line.paint(o.add(pt(24, 12)), px(64), .left, null, w);
            const image = cells.Bounds.init(o.add(pt(216, 12)), cells.extent(128, 64));
            try w.paintImage(image, image, .{}, &self.v.sprites[0], 0, false);
            try w.paintDropShadows(.init(o.add(pt(280, 20)), cells.extent(72, 48)), .all(px(8)), &.{cells.shadow(0, 0, 5, rgb(0).opacity(0.6))});
            if (i == 1) try w.paintQuad(band);
        }
    }
};
