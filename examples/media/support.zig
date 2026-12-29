//! Shared view event adapters and checks for the graphics examples.
const std = @import("std");
const gpui = @import("zgpui");
const Window = gpui.Window;
pub const Bounds = gpui.Bounds(gpui.Pixels);
pub const Point = gpui.Point(gpui.Pixels);

/// Every listener keeps a weak reference so a closed view can be collected.
pub fn listen(cx: anytype, comptime callback: anytype) Listener(@TypeOf(cx.handle.*).Value, callback) {
    return .{ .target = cx.weakEntity() };
}
fn Listener(comptime V: type, comptime callback: anytype) type {
    const Event = @typeInfo(@TypeOf(callback)).@"fn".param_types[1].?;
    return struct {
        target: gpui.WeakEntity(V),
        pub fn deinit(self: *@This()) void {
            self.target.deinit();
        }
        pub fn call(self: *@This(), event: Event, w: *Window, cx: *gpui.App) !void {
            const Update = struct {
                event: Event,
                w: *Window,
                pub fn call(u: *@This(), v: *V, ctx: *gpui.Context(V)) !void {
                    try callback(v, u.event, u.w, ctx);
                }
            };
            var update = Update{ .event = event, .w = w };
            self.target.update(cx, &update) catch |err| if (err != error.EntityReleased) return err;
        }
    };
}
pub fn label(a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !gpui.Text {
    var buf: [256]u8 = undefined;
    const value = try std.fmt.bufPrint(&buf, fmt, args);
    return gpui.text(@src(), try gpui.SharedString.init(a, value));
}
pub fn prepare(_: Bounds, _: *Window, _: *gpui.App) void {}
pub fn point(x: f32, y: f32) Point {
    return .init(.init(x), .init(y));
}
pub fn centered(cx: *gpui.App, width: f32, height: f32) gpui.WindowOptions {
    return .{ .window_bounds = .centered(null, gpui.size(gpui.px(width), gpui.px(height)), cx.platform().displayContext()) };
}
/// Locate a painted control in logical pixels without assuming a display scale.
pub fn center(w: *Window, color: gpui.Hsla) !Point {
    for (w.scene().quads.items) |q| {
        if (q.background.tag != .solid or !q.background.solid.eql(color)) continue;
        const c = q.bounds.center();
        return point(c.x.value / w.scaleFactor(), c.y.value / w.scaleFactor());
    }
    return error.ControlMissing;
}
pub fn click(w: *Window, pos: Point) !void {
    w.pointer.setHovered(true);
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = pos } });
    _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = pos } });
    _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = pos } });
}
