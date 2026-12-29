//! Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui/examples/window_movable.rs at 8033604e6b36.
//! Compare native and transparent titlebars with both movement policies.
const std = @import("std");
const gpui = @import("zgpui");
const App = gpui.App;
const Window = gpui.Window;
const Div = gpui.Div(Window);
const px = gpui.px;
const size = gpui.size(px(420), px(280));

const ExampleWindow = struct {
    label: []const u8,
    focus: gpui.FocusHandle,

    pub fn deinit(self: *ExampleWindow) void {
        self.focus.deinit();
    }

    pub fn render(self: *ExampleWindow, _: *Window, cx: *gpui.Context(ExampleWindow)) !Div {
        const a = cx.app.allocator;
        var root = (try gpui.div(Window, a)).trackFocus(&self.focus).flex().flexCol().gap3()
            .bg(gpui.rgb(0x2e2e2e)).sizeFull().justifyCenter().itemsCenter().p8().textLg()
            .textColor(gpui.white()).child(gpui.text(@src(), self.label));
        errdefer root.deinit();
        return root.child((try gpui.div(Window, a)).textSm().textColor(gpui.rgb(0xb0b0b0))
            .child(gpui.text(@src(), "Try to drag the titlebar, and check the Window menu.")));
    }
};

const Build = struct {
    label: []const u8,

    pub fn call(self: *const Build, w: *Window, cx: *App) !gpui.Entity(ExampleWindow) {
        try w.a11y.setWindowTitle(self.label);
        var focus = try cx.focusHandle();
        errdefer focus.deinit();
        try w.focus(&focus, cx);
        return cx.create(ExampleWindow{ .label = self.label, .focus = focus });
    }
};

/// Open the four test windows in the same two-by-two arrangement as GPUI.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    const base: gpui.WindowBounds = if (headless) .{ .windowed = .{ .size = size } } else .centered(null, size, cx.platform().displayContext());
    inline for (.{ "Native titlebar, movable", "Native titlebar, NOT movable", "Custom titlebar, movable", "Custom titlebar, NOT movable" }, 0..) |name, index| {
        const movable = index % 2 == 0;
        const transparent = index >= 2;
        const label = std.fmt.comptimePrint("{s}\nis_movable: {}\nappears_transparent: {}\napp_owns_titlebar_drag: false", .{ name, movable, transparent });
        var bounds = base.windowed;
        if (!movable) bounds.origin.x = bounds.origin.x.add(size.width);
        if (transparent) bounds.origin.y = bounds.origin.y.add(size.height);
        const builder = Build{ .label = label };
        const h = try cx.openWindow(.{
            .window_bounds = .{ .windowed = bounds },
            .is_movable = movable,
            .app_owns_titlebar_drag = false,
            .titlebar = .{ .title = .newStatic(label), .appears_transparent = transparent },
        }, &builder);
        if (headless) {
            const host = try h.erase().resolve(cx);
            const opts = host.windowOptions();
            if (!host.native.bounds().eql(bounds) or !std.mem.eql(u8, host.native.getTitle(), label) or
                opts.is_movable != movable or opts.app_owns_titlebar_drag or opts.titlebar.?.appears_transparent != transparent or
                !host.window.hasFocus() or host.window.scene().quads.items.len == 0) return error.WrongTitlebarPolicy;
        }
    }
    cx.activate(true);
}
