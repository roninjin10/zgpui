//! GPUI examples/shadow.rs at 8033604e6b36, ported under Apache-2.0.
const std = @import("std");
const gpui = @import("zgpui");
const media = @import("media/support.zig");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const div = gpui.div;
const px = gpui.px;
const rgb = gpui.rgb;

const Box = gpui.BoxShadow;
const ink = gpui.black();
const tint = gpui.hsla(0, 0.5, 0.5, 0.3);
const gray = ink.opacity(0.3);
fn layer(x: f32, y: f32, blur: f32, extent: f32, color: gpui.Hsla) Box {
    return Box.init(px(x), px(y), color).blurRadius(px(blur)).spreadRadius(px(extent));
}
const red = &[_]Box{layer(0, 8, 8, 0, tint)};
const multi = &[_]Box{ layer(0, -12, 8, 2, gpui.hsla(0, 1, 0.5, 0.3)), layer(12, 0, 8, 2, gpui.hsla(60.0 / 360.0, 1, 0.5, 0.3)), layer(0, 12, 8, 2, gpui.hsla(120.0 / 360.0, 1, 0.5, 0.3)), layer(-12, 0, 8, 2, gpui.hsla(240.0 / 360.0, 1, 0.5, 0.3)) };
const Shape = enum { square, small, medium, large, circle };
const Example = struct {
    name: []const u8,
    shape: Shape = .circle,
    shadows: []const Box = &.{},
    preset: enum { none, xxs, xs, sm, md, lg, xl, xxl } = .none,
};
fn sample(comptime name: []const u8, shape: Shape, comptime shadows: []const Box) Example {
    return .{ .name = name, .shape = shape, .shadows = shadows };
}
fn spread(comptime prefix: []const u8, shape: Shape, comptime n: usize) Example {
    return sample(std.fmt.comptimePrint("{s}Spread {d}", .{ prefix, n }), shape, &.{layer(0, 8, 8, n, gray)});
}
fn direction(comptime prefix: []const u8, comptime shape: Shape) [4]Example {
    return .{
        sample(prefix ++ "Left", shape, &.{layer(-8, 0, 8, 0, tint)}), sample(prefix ++ "Right", shape, &.{layer(8, 0, 8, 0, tint)}),
        sample(prefix ++ "Top", shape, &.{layer(0, -8, 8, 0, tint)}),  sample(prefix ++ "Bottom", shape, red),
    };
}
const rows = [_][]const Example{
    &.{ sample("Square", .square, red), sample("Rounded 4", .small, red), sample("Rounded 8", .medium, red), sample("Rounded 16", .large, red), sample("Circle", .circle, red) },
    &.{ .{ .name = "None" }, .{ .name = "2X Small", .preset = .xxs }, .{ .name = "Extra Small", .preset = .xs }, .{ .name = "Small", .preset = .sm }, .{ .name = "Medium", .preset = .md }, .{ .name = "Large", .preset = .lg }, .{ .name = "Extra Large", .preset = .xl }, .{ .name = "2X Large", .preset = .xxl } },
    &.{ sample("Blur 0", .circle, &.{layer(0, 8, 0, 0, gray)}), sample("Blur 2", .circle, &.{layer(0, 8, 2, 0, gray)}), sample("Blur 4", .circle, &.{layer(0, 8, 4, 0, gray)}), sample("Blur 8", .circle, &.{layer(0, 8, 8, 0, gray)}), sample("Blur 16", .circle, &.{layer(0, 8, 16, 0, gray)}) },
    &.{ spread("", .circle, 0), spread("", .circle, 2), spread("", .circle, 4), spread("", .circle, 8), spread("", .circle, 16) },
    &.{ spread("Square ", .square, 0), spread("Square ", .square, 8), spread("Square ", .square, 16) },
    &.{ spread("Rounded Large ", .large, 0), spread("Rounded Large ", .large, 8), spread("Rounded Large ", .large, 16) },
    &direction("", .circle),
    &direction("Square ", .square),
    &direction("Rounded Large ", .large),
    &.{ sample("Circle Multiple", .circle, multi), sample("Square Multiple", .square, multi), sample("Rounded Large Multiple", .large, multi) },
    &.{
        sample("Inset basic", .circle, &.{layer(0, 0, 12, 0, ink.opacity(0.5)).withInset()}),
        sample("Inset offset", .circle, &.{layer(6, 6, 8, 0, ink.opacity(0.5)).withInset()}),
        sample("Inset spread", .circle, &.{layer(0, 0, 4, 8, ink.opacity(0.5)).withInset()}),
        sample("Inset rounded", .large, &.{layer(0, 4, 10, 2, ink.opacity(0.5)).withInset()}),
        sample("Inset sharp", .square, &.{layer(0, 0, 0, 6, ink.opacity(0.6)).withInset()}),
    },
    &.{sample("Drop + Inset", .medium, &.{ layer(0, 8, 12, 0, ink.opacity(0.25)), layer(0, 2, 4, 0, ink.opacity(0.4)).withInset() })},
};

fn cell(a: std.mem.Allocator, s: Example) !Div {
    var outer = (try div(Window, a)).flex().flexCol().justifyCenter().itemsCenter()
        .w(gpui.relative(1.0 / 6.0)).borderR1().borderColor(ink);
    errdefer outer.deinit();
    {
        var frame = (try div(Window, a)).flex().itemsCenter().justifyCenter().flex1().py12();
        errdefer frame.deinit();
        const tile = (try div(Window, a)).size16().bg(gpui.white()).border1().borderColor(ink.opacity(0.1));
        const shape = switch (s.shape) {
            .square => tile,
            .small => tile.rounded(px(4)),
            .medium => tile.rounded(px(8)),
            .large => tile.rounded(px(12)),
            .circle => tile.roundedFull(),
        };
        const example = switch (s.preset) {
            .none => shape.shadow(s.shadows),
            .xxs => shape.shadow2xs(),
            .xs => shape.shadowXs(),
            .sm => shape.shadowSm(),
            .md => shape.shadowMd(),
            .lg => shape.shadowLg(),
            .xl => shape.shadowXl(),
            .xxl => shape.shadow2xl(),
        };
        outer = outer.child(frame.child(example));
    }
    return outer.child((try div(Window, a)).wFull().borderT1().borderColor(ink).p1().flex().itemsCenter().child(s.name));
}
const Shadow = struct {
    fn create(_: *Window, cx: *gpui.App) !gpui.Entity(@This()) {
        return cx.create(Shadow{});
    }
    pub fn render(_: *Shadow, _: *Window, cx: *gpui.Context(Shadow)) !Div {
        const a = cx.app.allocator;
        var root = (try div(Window, a)).id("shadow-example").overflowYScroll().bg(gpui.white()).sizeFull().textXs();
        errdefer root.deinit();
        var list = (try div(Window, a)).flex().flexCol().wFull();
        errdefer list.deinit();
        for (rows) |examples| {
            var row = (try div(Window, a)).borderB1().borderColor(ink).flex().wFull();
            errdefer row.deinit();
            for (examples) |s| row = row.child(try cell(a, s));
            list = list.child(row);
        }
        return root.child(list);
    }
};
pub fn launch(cx: *gpui.App, headless: bool) !void {
    const h = try cx.openWindow(media.centered(cx, 1000, 800), Shadow.create);
    if (!headless) return cx.activate(true);
    const host = try h.erase().resolve(cx);
    const w = host.window;
    if (w.scene().shadows.items.len < 5) return error.ExpectedDropShadows;
    const pos = media.point(120, 100);
    w.pointer.setHovered(true);
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = pos } });
    _ = try w.dispatchEvent(&.{ .scroll = .{ .position = pos, .delta = .{ .pixels = media.point(0, -4096) } } });
    try host.draw(true);
    for (w.scene().shadows.items) |v| if (v.inset == .yes) return;
    return error.MissingInsetShadows;
}
