//! GPUI examples/gradient.rs at 8033604e6b36, ported under Apache-2.0.
const std = @import("std");
const gpui = @import("zgpui");
const media = @import("media/support.zig");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const div = gpui.div;
const px = gpui.px;
const rgb = gpui.rgb;

const stop = gpui.linearColorStop;
const GradientViewer = struct {
    const Cx = gpui.Context(GradientViewer);
    color_space: gpui.ColorSpace = .srgb,
    fn create(_: *Window, cx: *gpui.App) !gpui.Entity(@This()) {
        return cx.create(GradientViewer{});
    }
    fn toggle(self: *GradientViewer, _: *const gpui.ClickEvent, _: *Window, cx: *Cx) !void {
        self.color_space = if (self.color_space == .oklab) .srgb else .oklab;
        cx.notify();
    }
    const Sample = struct { angle: f32, from: gpui.Hsla, to: gpui.Hsla, start: f32 = 0, end: f32 = 1 };
    fn tile(self: *GradientViewer, a: std.mem.Allocator, s: Sample) !Div {
        return (try div(Window, a)).flex1().roundedXl().bg(gpui.linearGradient(s.angle, stop(s.from, s.start), stop(s.to, s.end)).colorSpace(self.color_space));
    }
    fn row(self: *GradientViewer, a: std.mem.Allocator, list: []const Sample) !Div {
        var tiles = (try div(Window, a)).flex().flex1().gap3().h24().textColor(gpui.white());
        errdefer tiles.deinit();
        for (list) |sample| tiles = tiles.child(try self.tile(a, sample));
        return tiles;
    }
    const Trapezoid = struct {
        space: gpui.ColorSpace,
        pub fn call(self: *@This(), b: media.Bounds, _: void, w: *Window, cx: *gpui.App) !void {
            const left = b.size.width.value * 0.1;
            const right = left + b.size.width.value * 0.8;
            const top = b.origin.y.value;
            var path = gpui.PathBuilder.fill(cx.allocator);
            defer path.deinit();
            try path.moveTo(media.point(left, top + 80));
            try path.lineTo(media.point(left + 80, top + 30));
            try path.lineTo(media.point(right - 80, top + 30));
            try path.lineTo(media.point(right, top + 80));
            try path.close();
            var shape = try path.build();
            defer shape.deinit();
            try w.paintPath(shape, gpui.linearGradient(180, stop(gpui.red(), 0), stop(gpui.blue(), 1)).colorSpace(self.space));
        }
    };
    pub fn render(self: *GradientViewer, _: *Window, cx: *Cx) !Div {
        const a = cx.app.allocator;
        const r = gpui.red();
        const b = gpui.blue();
        const g = gpui.green();
        const y = gpui.yellow();
        const white = gpui.white();
        var root = (try div(Window, a)).bg(white).sizeFull().p4().flex().flexCol().gap3();
        errdefer root.deinit();
        {
            var header = (try div(Window, a)).flex().gap2().justifyBetween().itemsCenter().child("Gradient Examples");
            errdefer header.deinit();
            const button = (try div(Window, a)).id("method").flex().px3().py1().textSm().bg(gpui.black()).textColor(white)
                .child(if (self.color_space == .oklab) @as([]const u8, "Oklab") else "sRGB")
                .active(gpui.styled(gpui.StyleRefinement{}).opacity(0.8).finish()).onClick(media.listen(cx, toggle));
            root = root.child(header.child(button));
        }
        {
            var flat = (try div(Window, a)).flex().flex1().gap3();
            errdefer flat.deinit();
            for ([_]gpui.Hsla{ r, b }) |color| flat = flat.child((try div(Window, a)).sizeFull().roundedXl().flex().itemsCenter()
                .justifyCenter().bg(color).textColor(white).child("Solid Color"));
            root = root.child(flat);
        }
        root = root.child(try self.row(a, &.{ .{ .angle = 45, .from = r, .to = b }, .{ .angle = 135, .from = r, .to = g }, .{ .angle = 225, .from = g, .to = b }, .{ .angle = 315, .from = g, .to = y } }));
        root = root.child(try self.row(a, &.{ .{ .angle = 0, .from = r, .to = white }, .{ .angle = 90, .from = b, .to = white }, .{ .angle = 180, .from = g, .to = white }, .{ .angle = 360, .from = y, .to = white } }));
        root = root.child(try self.tile(a, .{ .angle = 0, .from = g, .to = y, .start = 0.05, .end = 0.95 }));
        root = root.child(try self.tile(a, .{ .angle = 90, .from = b, .to = r, .start = 0.05, .end = 0.95 }));
        root = root.child(try self.row(a, &.{ .{ .angle = 90, .from = b, .to = r, .start = 0.5, .end = 0.5 }, .{ .angle = 180, .from = g, .to = b, .end = 0.5 } }));
        const holder = (try div(Window, a)).h24();
        return root.child(holder.child((try gpui.canvas(Window, a, media.prepare, Trapezoid{ .space = self.color_space })).sizeFull()));
    }
};
fn verify(w: *Window, space: gpui.ColorSpace) !void {
    var count: usize = 0;
    var samples: [12]gpui.Background = undefined;
    for (w.scene().quads.items) |q| {
        if (q.background.tag != .linear_gradient) continue;
        if (q.background.color_space != space) return error.WrongColorSpace;
        for (samples[0..count]) |old| {
            if (q.background.eql(old)) break;
        } else {
            if (count == samples.len) return error.UnexpectedGradient;
            samples[count] = q.background;
            count += 1;
        }
    }
    if (count != 12 or w.scene().paths.items.len != 1 or w.scene().paths.items[0].paint.color.color_space != space) return error.MissingGradients;
}
pub fn launch(cx: *gpui.App, headless: bool) !void {
    const h = try cx.openWindow(if (headless) media.centered(cx, 900, 720) else .{ .focus = true }, GradientViewer.create);
    if (!headless) return cx.activate(true);
    const host = try h.erase().resolve(cx);
    try verify(host.window, .srgb);
    try media.click(host.window, try media.center(host.window, gpui.black()));
    try host.draw(true);
    try verify(host.window, .oklab);
}
