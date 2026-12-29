//! Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui/examples/on_window_close_quit.rs at 8033604e6b36.
//! Each focused root handles Cmd-W. Only the last close quits the app.
const std = @import("std");
const gpui = @import("zgpui");
const App = gpui.App;
const Window = gpui.Window;
const px = gpui.px;
const CloseWindow = gpui.UnitAction("example::CloseWindow");

const ExampleWindow = struct {
    focus: gpui.FocusHandle,

    fn make(w: *Window, cx: *App) !gpui.Entity(ExampleWindow) {
        var focus = try cx.focusHandle();
        errdefer focus.deinit();
        try w.focus(&focus, cx);
        return cx.create(ExampleWindow{ .focus = focus });
    }

    pub fn deinit(self: *ExampleWindow) void {
        self.focus.deinit();
    }

    fn close(_: *const CloseWindow, w: *Window, _: *App) void {
        w.removeWindow();
    }

    pub fn render(self: *ExampleWindow, _: *Window, cx: *gpui.Context(ExampleWindow)) !gpui.Div(Window) {
        return (try gpui.div(Window, cx.app.allocator)).onAction(CloseWindow, close).trackFocus(&self.focus)
            .flex().flexCol().gap3().bg(gpui.rgb(0x505050)).size(px(500)).justifyCenter().itemsCenter()
            .shadowLg().border1().borderColor(gpui.blue()).textXl().textColor(gpui.white())
            .child(gpui.text(@src(), "Closing this window with cmd-w or the traffic lights should quit the application!"));
    }
};

const CloseState = struct {
    closed: usize = 0,
    quit_requested: bool = false,

    fn onClose(cx: *App, _: gpui.WindowId) !void {
        const windows = try cx.windows(cx.allocator);
        defer cx.allocator.free(windows);
        const state = try cx.globalMut(CloseState);
        state.closed += 1;
        if (windows.len == 0) {
            state.quit_requested = true;
            cx.quit();
        }
    }
};

fn pressClose(_: *const Window.Views.AnyView, w: *Window, cx: *App) !void {
    var stroke = try gpui.Keystroke.parse(cx.allocator, "cmd-w");
    defer stroke.deinit(cx.allocator);
    _ = try w.dispatchEvent(&.{ .key_down = .{ .keystroke = stroke } });
}

/// Exercise both a bound key and a window-manager close.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    cx.setQuitMode(.explicit);
    var binding = try gpui.KeyBinding.init(cx.allocator, "cmd-w", .unit(CloseWindow.action_name), null);
    defer binding.deinit(cx.allocator);
    try cx.bindKeys(&.{binding});
    try cx.setGlobal(CloseState{});
    var observer = try cx.onWindowClosed(CloseState.onClose);
    observer.detach();

    const size = gpui.size(px(500), px(500));
    var bounds: gpui.WindowBounds = if (headless) .{ .windowed = .{ .size = size } } else .centered(null, size, cx.platform().displayContext());
    cx.activate(false);
    const first = try cx.openWindow(.{ .window_bounds = bounds }, ExampleWindow.make);
    bounds.windowed.origin.x = bounds.windowed.origin.x.add(bounds.windowed.size.width);
    const second = try cx.openWindow(.{ .window_bounds = bounds }, ExampleWindow.make);
    if (headless) {
        try first.erase().update(cx, pressClose);
        if (first.isOpen(cx) or !second.isOpen(cx) or cx.global(CloseState).closed != 1 or cx.global(CloseState).quit_requested)
            return error.FirstCloseFailed;
        try second.close(cx);
        if (!cx.global(CloseState).quit_requested or cx.global(CloseState).closed != 2) return error.MissingQuit;
    }
}
