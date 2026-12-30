//! TestPlatform frame loop shared by the Zig rewrite of
//! crates/gpui_platform/benches/{primitives,line_layout}.rs under Apache-2.0.
const app = @import("../../app.zig");
const Window = @import("../../window.zig").Window;
const Entity = @import("../../entity.zig").Entity;
const ctx = @import("../../bench_context.zig");
const g = @import("../../geometry.zig");
const Bounds = g.Bounds(g.Pixels);
const Canvas = @import("../../canvas.zig").Canvas(Window, void);
const App = app.App;

fn refresh(w: *Window, _: *App) void {
    w.refresh();
}

fn remove(w: *Window, _: *App) void {
    w.removeWindow();
}

/// The payload is borrowed until the window closes. Drop the root and
/// its last canvas before returning control to the fixture owner.
pub fn paint(win: *ctx.BenchWindowContext, payload: anytype, comptime force_refresh: bool) !void {
    const Root = struct {
        payload: @TypeOf(payload),
        renders: usize = 0,
        const Self = @This();
        fn prepare(_: Bounds, _: *Window, _: *App) void {}
        const Draw = struct {
            content: @TypeOf(payload),
            pub fn call(self: *const Draw, _: Bounds, _: void, w: *Window, _: *App) !void {
                try self.content.paint(w);
            }
        };
        pub fn render(self: *Self, _: *Window, cx: *app.Context(Self)) !Canvas {
            self.renders += 1;
            return (try Canvas.init(cx.app.allocator, prepare, Draw{ .content = self.payload })).sizeFull();
        }
        pub fn call(self: *const Self, _: *Window, cx: *App) !Entity(Self) {
            return cx.create(self.*);
        }
        fn step(_: *Self, w: *Window, cx: *app.Context(Self)) void {
            if (force_refresh) w.refresh();
            cx.notify();
        }
    };
    const cx = win.cx;
    const current = cx.application.runtime.appContext();
    errdefer win.windowHandle().close(current) catch {};
    var root = try win.replaceRoot(&Root{ .payload = payload });
    defer root.deinit();
    try win.runUntilIdle();
    try win.update(refresh);
    try win.runUntilIdle();
    const before = root.read(current).renders;
    try cx.benchRenderer(&root, Root.step);
    if (root.read(current).renders <= before) return error.NoRenderedFrame;
    const host = try win.windowHandle().resolve(current);
    try payload.validate(host.window.renderedScene());
    try win.update(remove);
    if (!force_refresh) try win.runUntilIdle();
}
