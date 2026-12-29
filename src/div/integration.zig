//! Exercise the view path through the concrete rendering window. Scene
//! coordinates here are device pixels, while input and tooltip bounds are
//! in logical pixels.
const std = @import("std");
const t = std.testing;
const W = @import("../window.zig").Window;
const d = @import("../div.zig");
const app = @import("../app.zig");
const g = @import("../geometry.zig");
const c = @import("../color.zig");
const entity = @import("../entity.zig");
const ts = @import("../text_system.zig");
const px = g.px;
const Point = g.Point(g.Pixels);

const Preview = struct {
    pub fn render(_: *@This(), _: *W, cx: *app.Context(@This())) !d.Div(W) {
        return (try d.div(W, cx.app.allocator)).w(px(24)).h(px(12)).bg(c.red());
    }
    fn tip(_: *W, cx: *app.App) !W.Views.AnyView {
        return W.Views.AnyView.from(try cx.create(Preview{}));
    }
    fn drag(_: *const u32, _: Point, _: *W, cx: *app.App) !entity.Entity(Preview) {
        return cx.create(Preview{});
    }
};
fn button() !d.Div(W) {
    return (try d.div(W, t.allocator)).size(px(64)).id("owner").tooltip(Preview.tip).tooltipShowDelay(0)
        .onDrag(@as(u32, 42), Preview.drag);
}

test "div concrete window paints erased tooltip and typed drag as independent overlays" {
    var cx = try app.App.init(t.allocator, t.io);
    defer cx.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    const w = try W.create(&cx, &system, .{ .viewport = .init(px(180), px(120)), .scale_factor = 2 });
    defer w.destroy();
    _ = try w.draw(try button());
    const start = Point.init(px(8), px(15));
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = start } });
    const tip = try w.draw(try button());
    try t.expectEqual(1, tip.quads.items.len);
    const expected = g.Bounds(g.Pixels).init(.init(px(9), px(16)), .init(px(24), px(12)));
    try t.expectEqual(expected, w.pointer.tooltip_bounds.?.bounds);
    try t.expectEqual(expected.scale(2), tip.quads.items[0].bounds);
    _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = start } });
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = .init(px(20), px(20)), .pressed_button = .left } });
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = .init(px(25), px(32)), .pressed_button = .left } });
    const drag = try w.draw(W.E.Empty{});
    try t.expectEqual(null, w.pointer.tooltip_bounds);
    try t.expectEqual(1, drag.quads.items.len);
    try t.expectEqual(g.Bounds(g.Pixels).init(.init(px(5), px(12)), expected.size).scale(2), drag.quads.items[0].bounds);
    _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = start } });
    const empty = try w.draw(W.E.Empty{});
    try t.expectEqual(0, empty.quads.items.len);
}
