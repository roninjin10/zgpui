//! Zig rewrite under Apache-2.0 of crates/gpui_visual_tests/src/scenes/primitives.rs.
const std = @import("std");
const cells = @import("cells.zig");
const images = @import("images.zig");
const ui = @import("../window.zig");
const App = @import("../app.zig").App;
const g = @import("../geometry.zig");
const c = @import("../color.zig");
const style = @import("../style.zig");
const Kind = @import("catalog.zig").Kind;
const paths = @import("paths.zig");
const V = cells.SceneView;
const W = cells.W;
const Div = cells.Div;
const Str = cells.Str;
const px = g.px;
const point = cells.point;
const extent = cells.extent;
const rgb = @import("scene.zig").rgb;
const Corners = g.Corners(g.Pixels);
const Edges = g.Edges(g.Pixels);
const GridSpec = struct { w: f32, h: f32, columns: []const Str, rows: []const Str };
fn spec(kind: Kind) GridSpec {
    return switch (kind) {
        .quad_corners => .{ .w = 64, .h = 64, .columns = &.{ "0", "0.5", "1", "4", "half", "over", "mixed", "unclamped" }, .rows = &.{ "4×4", "17×17", "48×48", "48×24" } },
        .quad_borders => .{ .w = 64, .h = 64, .columns = &.{ "0.5", "1", "1.5", "3", "1/2/3/4" }, .rows = &.{ "solid", "solid r=8", "solid r=24", "dashed", "dashed r=8", "solid r=8, no fill" } },
        .subpixel_position => .{ .w = 48, .h = 48, .columns = &.{ "+0", "+0.25", "+0.5", "+0.75" }, .rows = &.{ "fill 10×10", "fill 10×10 (x,y)", "fill 10.5×10.5", "hairline 1×20", "border 1, 20×20", "rounded r=4, 20×20" } },
        .gradients => .{ .w = 64, .h = 64, .columns = &.{ "0°", "45°", "90°", "135°", "180°", "225°", "270°", "315°" }, .rows = &.{ "sRGB", "Oklab", "sRGB r=16", "transparent → accent", "translucent red → blue", "narrow", "asymmetric", "inset", "hard", "wide", "tall" } },
        .patterns => .{ .w = 96, .h = 60, .columns = &.{ "plain", "shift 3, 5", "r=12", "50%" }, .rows = &.{ "slash 1 / 3", "slash 2.5 / 4.5", "slash 6 / 2", "checker 2", "checker 4.5", "checker 9" } },
        .shadows => .{ .w = 96, .h = 96, .columns = &.{ "centered", "spread 4", "offset 6,6", "spread −4", "r=12", "mixed corners", "inset", "stacked", "translucent fill" }, .rows = &.{ "blur 0", "blur 2", "blur 8", "blur 32" } },
        .opacity_blend => .{ .w = 72, .h = 72, .columns = &.{ "square", "nested ×3", "overlap", "border + shadow", "text", "image", "cached view" }, .rows = &.{ "opacity 0.5", "opacity 0.2" } },
        .content_masks => .{ .w = 72, .h = 72, .columns = &.{ "overflow", "nested", "fractional", "rounded", "scrolled", "text", "shadow" }, .rows = &.{ "opacity 1", "opacity 0.6" } },
        .underlines => .{ .w = 120, .h = 40, .columns = &.{ "1 px", "1.5 px", "2 px", "3 px" }, .rows = &.{ "underline", "wavy underline", "strikethrough" } },
        .sprites => .{ .w = 80, .h = 80, .columns = &.{ "a", "b", "c", "d" }, .rows = &.{ "icon 12/16/24/48", "color svg 12/16/24/48", "bars 8/16/40/64", "zone plate 64/48/32/16", "hues 0/r=8/full/gray" } },
        .image_fit => .{ .w = 100, .h = 84, .columns = &.{ "fill", "contain", "cover", "scale down", "none" }, .rows = &.{ "48×48", "88×32", "32×72", "88×72" } },
        else => unreachable,
    };
}
pub fn build(v: *V) !Div {
    const kind = v.spec.kind.?;
    switch (kind) {
        .paths, .path_geometry, .draw_order => return paths.build(v),
        else => {},
    }
    const data = spec(kind);
    var grid = try v.grid(data.w, data.h, data.columns);
    for (data.rows, 0..) |label, r| {
        var row = try v.row(label);
        for (0..data.columns.len) |i| row = row.child(try sample(v, grid, r, i));
        grid.append(row);
    }
    var root = (try v.root()).child(grid.content);
    if (kind == .sprites) {
        root = root.child((try v.row("SVG text / fallback")).child((try v.svg(images.text_svg)).w(px(344)).h(px(40)).textColor(v.p.text)));
    }
    if (kind == .gradients) {
        for ([_]Str{ "#101010 → #1c1c1c, sRGB", "#e8e8e8 → #f6f6f6, sRGB", "red → green, sRGB", "red → green, Oklab" }, 0..) |label, i| {
            root = root.child((try v.div()).flex().flexCol().gap1().child(try v.label(label)).child(try v.shape(720, 28, Paint{ .v = v, .r = 11 + i, .i = 2 })));
        }
    }
    return root;
}
fn sample(v: *V, grid: cells.Grid, r: usize, i: usize) !Div {
    const p = v.p;
    const painter = Paint{ .v = v, .r = r, .i = i };
    switch (v.spec.kind.?) {
        .quad_corners => return grid.cell(try v.shape(([_]f32{ 4, 17, 48, 48 })[r], ([_]f32{ 4, 17, 48, 24 })[r], painter)),
        .quad_borders, .subpixel_position => return grid.cell(try v.shape(48, 48, painter)),
        .gradients => return grid.cell(try v.shape(if (r == 10) 24 else 56, if (r == 9) 24 else 56, painter)),
        .underlines => return grid.cell(try v.shape(100, 20, painter)),
        .shadows => return grid.cell(try v.shape(40, 40, painter)),
        .patterns => {
            const bg = if (r < 3) c.patternSlash(p.accent, ([_]f32{ 1, 2.5, 6 })[r], ([_]f32{ 3, 4.5, 2 })[r]) else c.checkerboard(p.accent, ([_]f32{ 2, 4.5, 9 })[r - 3]);
            const el = (try v.box(72, 40)).bg(bg);
            return grid.cell(switch (i) {
                1 => el.relative().left(px(3)).top(px(5)),
                2 => el.rounded(px(12)),
                3 => el.opacity(0.5),
                else => el,
            });
        },
        .opacity_blend => return opacity(v, grid, r, i),
        .content_masks => return grid.cell((try v.div()).opacity(if (r == 0) 1 else 0.6).child(try mask(v, r, i))),
        .image_fit => {
            const el = (try v.img(0)).flexNone().w(px(([_]f32{ 48, 88, 32, 88 })[r])).h(px(([_]f32{ 48, 32, 72, 72 })[r])).bg(p.muted_text);
            return grid.cell(el.objectFit(([_]style.ObjectFit{ .fill, .contain, .cover, .scale_down, .none })[i]));
        },
        .sprites => {
            if (r < 2) return grid.cell((try v.svg(if (r == 0) images.arrow_svg else images.color_svg)).size(px(([_]f32{ 12, 16, 24, 48 })[i])).flexNone().textColor(p.accent));
            const side: f32 = switch (r) {
                2 => ([_]f32{ 8, 16, 40, 64 })[i],
                3 => ([_]f32{ 64, 48, 32, 16 })[i],
                else => 64,
            };
            const el = (try v.img(r - 2)).size(px(side)).flexNone();
            return grid.cell(if (r != 4) el else switch (i) {
                1 => el.roundedLg(),
                2 => el.roundedFull(),
                3 => el.grayscale(true),
                else => el,
            });
        },
        else => unreachable,
    }
}

fn opacity(v: *V, grid: cells.Grid, r: usize, i: usize) !Div {
    const p = v.p;
    const o: f32 = if (r == 0) 0.5 else 0.2;
    switch (i) {
        0 => return grid.cell((try v.box(40, 40)).bg(p.accent).opacity(o)),
        1 => return grid.cell((try v.div()).opacity(o).child((try v.div()).opacity(o).child((try v.div()).opacity(o).child((try v.box(40, 40)).bg(p.accent))))),
        2 => {
            var el = (try v.box(56, 56)).relative();
            for ([_]u32{ 0xff0000, 0x00ff00, 0x0000ff }, [_]f32{ 6, 22, 14 }, [_]f32{ 6, 6, 20 }) |color, x, y| el = el.child((try v.at(x, y)).size(px(28)).roundedFull().bg(rgb(color)).opacity(o));
            return grid.cell(el);
        },
        3 => return grid.cell((try v.box(40, 40)).opacity(o).bg(p.surface).border2().borderColor(p.accent).roundedMd().shadow(try v.shadows(&.{cells.shadow(0, 4, 6, p.shadow)}))),
        4 => return grid.cell((try v.div()).opacity(o).textSize(px(28)).fontWeight(.SEMIBOLD).child("Aa")),
        5 => return if (v.count == 0) grid.cell(try v.label("no image")) else grid.cell((try v.img(0)).size(px(48)).objectFit(.contain).opacity(o)),
        // Both mounts use one entity. Separate their element state so the
        // second row cannot overwrite the first row's recording.
        else => return grid.cell((try v.box(40, 40)).id(if (r == 0) @as(Str, "cached-50") else "cached-20").opacity(o).child(W.Views.cached(try v.square.?.clone(), cells.fullSize()))),
    }
}
fn clipped(v: *V) !Div {
    return (try v.box(40, 40)).relative().overflowHidden().border1().borderColor(v.p.border);
}
fn mask(v: *V, r: usize, i: usize) !Div {
    const p = v.p;
    switch (i) {
        0 => return (try clipped(v)).child((try v.at(-12, 12)).w(px(64)).h(px(16)).bg(p.accent)),
        1 => return (try v.box(56, 56)).relative().child((try v.div()).absolute().size(px(40)).overflowHidden().child((try v.at(16, 16)).size(px(40)).overflowHidden().child((try v.at(-16, -16)).size(px(80)).bg(p.accent)))),
        2 => return (try v.box(48, 48)).relative().child((try v.at(4.5, 4.25)).w(px(40.25)).h(px(40.75)).overflowHidden().child((try v.div()).size(px(64)).bg(p.accent))),
        3 => {
            var el = (try v.box(48, 48)).rounded(px(16)).overflowHidden().flex().flexCol();
            for (0..6) |k| el = el.child((try v.div()).h(px(8)).wFull().bg(if (k % 2 == 0) p.accent else p.text));
            return el;
        },
        4 => {
            var el = (try v.box(48, 48)).id(if (r == 0) @as(Str, "scrolled-0") else "scrolled-1").overflowYScroll().trackScroll(v.scroll[r].?).border1().borderColor(p.border);
            for (0..10) |k| el = el.child((try v.div()).h(px(12)).wFull().flexNone().bg(c.hsla(cells.float(k) / 10, 0.7, 0.5, 1)));
            return el;
        },
        5 => return (try clipped(v)).child((try v.div()).whitespaceNowrap().textSize(px(13)).child("Clipped text")),
        else => return (try clipped(v)).flex().itemsCenter().justifyCenter().child((try v.box(20, 20)).bg(p.accent).shadow(try v.shadows(&.{cells.shadow(8, 8, 8, p.shadow)}))),
    }
}

fn mixed(a: f32, b: f32, d: f32, e: f32) Corners {
    return .{ .top_left = px(a), .top_right = px(b), .bottom_right = px(d), .bottom_left = px(e) };
}
const Paint = struct {
    v: *V,
    r: usize,
    i: usize,
    pub fn call(self: *Paint, b: cells.Bounds, _: void, w: *W, _: *App) !void {
        const p = self.v.p;
        const i = self.i;
        const r = self.r;
        switch (self.v.spec.kind.?) {
            .quad_corners => {
                const side = @min(b.size.width.value, b.size.height.value);
                var radii = if (i == 6) mixed(0, side / 4, side / 2, side / 8) else Corners.all(px(switch (i) {
                    0 => 0,
                    1 => 0.5,
                    2 => 1,
                    3 => 4,
                    4 => side / 2,
                    else => side,
                }));
                if (i != 7) radii = radii.clampRadiiForQuadSize(b.size);
                try w.paintQuad(ui.fill(b, p.accent).cornerRadii(radii));
            },
            .quad_borders => {
                const widths: Edges = if (i == 4) .{ .top = px(1), .right = px(2), .bottom = px(3), .left = px(4) } else .all(px(([_]f32{ 0.5, 1, 1.5, 3 })[i]));
                try w.paintQuad(ui.quad(b, px(([_]f32{ 0, 8, 24, 0, 8, 8 })[r]), if (r == 5) c.transparentBlack() else p.surface, widths, p.accent, if (r == 3 or r == 4) .dashed else .solid));
            },
            .subpixel_position => {
                const offset = cells.float(i) / 4;
                const origin = b.origin.add(point(12 + offset, if (r == 1 or r == 5) 12 + offset else 12));
                const size = extent(([_]f32{ 10, 10, 10.5, 1, 20, 20 })[r], ([_]f32{ 10, 10, 10.5, 20, 20, 20 })[r]);
                const bounds = cells.Bounds.init(origin, size);
                try w.paintQuad(if (r == 4) ui.outline(bounds, p.accent, .solid) else ui.fill(bounds, p.accent).cornerRadii(px(if (r == 5) 4 else 0)));
            },
            .gradients => {
                var from = rgb(0xff0000);
                var to = rgb(0xff);
                var stops = [2]f32{ 0, 1 };
                switch (r) {
                    3 => {
                        from = p.accent.opacity(0);
                        to = p.accent;
                    },
                    4 => {
                        from = from.opacity(0.25);
                        to = to.opacity(0.7);
                    },
                    5 => stops = .{ 0.45, 0.55 },
                    6 => stops = .{ 0.1, 0.6 },
                    7 => stops = .{ 0.25, 0.75 },
                    8 => stops = .{ 0.5, 0.5 },
                    11 => {
                        from = rgb(0x101010);
                        to = rgb(0x1c1c1c);
                    },
                    12 => {
                        from = rgb(0xe8e8e8);
                        to = rgb(0xf6f6f6);
                    },
                    13, 14 => to = rgb(0x00ff00),
                    else => {},
                }
                const bg = c.linearGradient(cells.float(i) * 45, c.linearColorStop(from, stops[0]), c.linearColorStop(to, stops[1])).colorSpace(if (r == 1 or r == 14) .oklab else .srgb);
                try w.paintQuad(ui.fill(b, bg).cornerRadii(px(if (r == 2) 16 else 0)));
            },
            .shadows => {
                const blur = ([_]f32{ 0, 2, 8, 32 })[r];
                var list = [_]style.BoxShadow{ cells.shadow(0, 0, blur, p.shadow), cells.shadow(0, 8, blur, p.shadow.opacity(0.5)) };
                const first = &list[0];
                var radii = Corners{};
                switch (i) {
                    1 => first.spread_radius = px(4),
                    2, 3 => {
                        first.offset = point(6, 6);
                        if (i == 3) first.spread_radius = px(-4);
                    },
                    4, 5, 8 => {
                        first.offset = point(0, 4);
                        if (i == 4) radii = .all(px(12));
                        if (i == 5) radii = mixed(0, 6, 12, 18);
                    },
                    6 => {
                        first.offset = point(2, 2);
                        first.inset = true;
                    },
                    7 => first.* = cells.shadow(0, 1, blur / 4, p.shadow),
                    else => {},
                }
                const shadows = list[0..if (i == 7) @as(usize, 2) else 1];
                try w.paintDropShadows(b, radii, shadows);
                try w.paintQuad(ui.fill(b, if (i == 8) p.accent.opacity(0.3) else p.surface).cornerRadii(radii));
                try w.paintInsetShadows(b, radii, shadows);
            },
            .underlines => {
                const origin = b.origin.add(point(0, 8));
                const thickness = px(([_]f32{ 1, 1.5, 2, 3 })[i]);
                if (r == 2) try w.paintStrikethrough(origin, b.size.width, .{ .thickness = thickness, .color = p.accent }) else try w.paintUnderline(origin, b.size.width, .{ .thickness = thickness, .color = p.accent, .wavy = r == 1 });
            },
            else => unreachable,
        }
    }
};
