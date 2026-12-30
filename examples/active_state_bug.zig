//! Zig rewrite of crates/gpui/examples/active_state_bug.rs from
//! zed-industries/gpui at 8033604e6b36, under Apache-2.0.
//! Press and release repeatedly to check that the active style clears.
const std = @import("std");
const gpui = @import("zgpui");
const tabs = @import("tab_stop.zig");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const px = gpui.px;

const background = gpui.hsla(215.0 / 360.0, 0.12, 0.15, 1);
const foreground = gpui.hsla(221.0 / 360.0, 0.11, 0.86, 1);
const hover = gpui.hsla(225.0 / 360.0, 0.118, 0.267, 1);
const active = gpui.hsla(220.0 / 360.0, 0.118, 0.20, 1);

const Example = struct {
    clicks: usize = 0,

    fn make(_: *Window, cx: *gpui.App) !gpui.Entity(Example) {
        return cx.create(Example{});
    }

    // Observe completed clicks without notifying or forcing a redraw. The
    // button's own active-state machinery must invalidate both transitions.
    const Click = struct {
        view: gpui.WeakEntity(Example),

        pub fn deinit(self: *Click) void {
            self.view.deinit();
        }

        pub fn call(self: *Click, _: *const gpui.ClickEvent, _: *Window, cx: *gpui.App) !void {
            try self.view.update(cx, record);
        }

        fn record(view: *Example, _: *gpui.Context(Example)) void {
            view.clicks +|= 1;
        }
    };

    pub fn render(_: *Example, _: *Window, cx: *gpui.Context(Example)) !Div {
        const a = cx.app.allocator;
        var root = (try gpui.div(Window, a)).bg(background).sizeFull().p1();
        errdefer root.deinit();
        return root.child((try gpui.div(Window, a)).id("button").role(.button).ariaLabel("Click me")
            .focusable().tabStop(true).px2().py0p5().roundedMd().textSm().textColor(foreground)
            .focusVisible(gpui.styled(gpui.StyleRefinement{}).bg(hover).finish())
            .hover(gpui.styled(gpui.StyleRefinement{}).bg(hover).finish())
            .active(gpui.styled(gpui.StyleRefinement{}).bg(active).finish())
            .onClick(Click{ .view = cx.weakEntity() }).child("Click me"));
    }
};

fn hasColor(w: *Window, color: gpui.Hsla) bool {
    for (w.scene().quads.items) |quad| if (quad.background.solid.eql(color)) return true;
    return false;
}

/// Open the dark-theme active-state regression case.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    try tabs.enableTraversal(cx);
    const handle = try cx.openWindow(.{
        .window_bounds = .centered(null, gpui.size(px(200), px(60)), cx.platform().displayContext()),
    }, Example.make);
    cx.activate(true);
    if (!headless) return;
    const host = try handle.erase().resolve(cx);
    const w = host.window;
    w.pointer.setHovered(true);
    const inside = gpui.point(px(14), px(12));
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = inside } });
    try host.draw(true);
    if (!hasColor(w, hover)) return error.MissingHover;
    for (1..5) |clicks| {
        _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = inside } });
        if (!w.dirty) return error.MissingPressRedraw;
        try host.draw(false);
        if (!hasColor(w, active)) return error.MissingActiveStyle;
        _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = inside } });
        if (!w.dirty) return error.MissingReleaseRedraw;
        try host.draw(false);
        if (!hasColor(w, hover) or hasColor(w, active)) return error.StuckActiveStyle;
        if ((try handle.read(cx)).clicks != clicks) return error.ClickCount;
    }
    const outside = gpui.point(px(2), px(50));
    _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = inside } });
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = outside, .pressed_button = .left } });
    _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = outside } });
    try host.draw(true);
    if ((try handle.read(cx)).clicks != 4) return error.ClickOutside;
    if (hasColor(w, hover) or hasColor(w, active) or !hasColor(w, background)) return error.StuckHover;
    try tabs.press(w, "tab");
    try host.draw(true);
    if (!hasColor(w, hover)) return error.FocusIndicatorMissing;
    try tabs.press(w, "enter");
    if ((try handle.read(cx)).clicks != 5) return error.KeyboardClick;
}

test "repeated presses redraw and outside release cancels the click" {
    const os = @import("builtin").os.tag;
    if (os != .macos and os != .windows) return error.SkipZigTest;
    const t = std.testing;
    try gpui.profiler.initThread(t.allocator, "headless-main", gpui.profiler.systemClock(t.io));
    defer gpui.profiler.deinitThread();
    var app = try gpui.gpui_platform.init(t.allocator, t.io, true, .{ .quit_mode = .last_window_closed });
    defer app.deinit();
    var job = @import("runner.zig").Launch(@This()){ .headless = true };
    try app.run(&job);
    try t.expect(job.started);
    try t.expectEqual(0, app.runtime.windows.count());
}
