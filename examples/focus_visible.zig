//! GPUI examples/focus_visible.rs at 8033604e6b36, Apache-2.0.
//! The first button always paints a focus ring. The next two also use
//! the input modality tracked by the window.
const std = @import("std");
const gpui = @import("zgpui");
const tabs = @import("tab_stop.zig");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const div = gpui.div;
const px = gpui.px;
const rgb = gpui.rgb;
const Quit = gpui.UnitAction("example::Quit");
const yellow = rgb(0xfbbf24);
const green = rgb(0x10b981);

const hints = [_][]const u8{
    "1. Regular .focus() - always visible:",
    "2. New .focus_visible() - only keyboard:",
    "3. Both .focus() (yellow) and .focus_visible() (green):",
};
const labels = [_][]const u8{
    "Button with .focus() - always shows border when focused",
    "Button with .focus_visible() - only shows border with keyboard",
    "Button with both .focus() and .focus_visible()",
};
const messages = [_][]const u8{
    "Clicked button 1 - focus border is visible!",
    "Clicked button 2 - no border! Try Tab instead.",
    "Clicked button 3 - yellow border. Tab shows green!",
};

const Example = struct {
    const Cx = gpui.Context(Example);
    focus: gpui.FocusHandle,
    items: [3]gpui.FocusHandle,
    message: []const u8 = "Try clicking vs tabbing! Click shows no border, Tab shows border.",
    fn make(w: *Window, cx: *gpui.App) !gpui.Entity(Example) {
        var state = Example{ .focus = try cx.focusHandle(), .items = undefined };
        errdefer state.focus.deinit();
        var n: usize = 0;
        errdefer for (state.items[0..n]) |*h| h.deinit();
        for (&state.items, 1..) |*slot, i| {
            slot.* = (try cx.focusHandle()).tabIndex(@intCast(i)).tabStop(true);
            n += 1;
        }
        try w.focus(&state.focus, cx);
        return cx.create(state);
    }
    pub fn deinit(self: *Example) void {
        for (&self.items) |*h| h.deinit();
        self.focus.deinit();
    }
    fn next(self: *Example, _: *const tabs.Tab, w: *Window, cx: *Cx) !void {
        w.focusNext();
        self.message = "Pressed Tab - focus-visible border should appear!";
        cx.notify();
    }
    fn prev(self: *Example, _: *const tabs.TabPrev, w: *Window, cx: *Cx) !void {
        w.focusPrev();
        self.message = "Pressed Shift-Tab - focus-visible border should appear!";
        cx.notify();
    }
    fn quit(_: *const Quit, _: *Window, cx: *gpui.App) void {
        cx.quit();
    }

    fn click(comptime index: usize) type {
        return struct {
            fn update(self: *Example, _: *const gpui.ClickEvent, _: *Window, cx: *Cx) !void {
                self.message = messages[index];
                cx.notify();
            }
        };
    }
    pub fn render(self: *Example, _: *Window, cx: *Cx) !Div {
        const a = cx.app.allocator;
        var root = (try div(Window, a)).id("app").trackFocus(&self.focus)
            .onAction(tabs.Tab, tabs.listen(cx, next)).onAction(tabs.TabPrev, tabs.listen(cx, prev)).onAction(Quit, quit)
            .sizeFull().flex().flexCol().p8().gap6().bg(rgb(0xf3f4f6));
        errdefer root.deinit();
        root = root.child((try div(Window, a)).text2xl().fontWeight(.BOLD).textColor(rgb(0x111827)).child("CSS focus-visible Demo"));
        root = root.child((try div(Window, a)).p4().roundedMd().bg(rgb(0xdbeafe)).textColor(rgb(0x1e3a8a)).child(self.message));
        var rows = (try div(Window, a)).flex().flexCol().gap4();
        errdefer rows.deinit();
        inline for (&self.items, 0..) |*handle, i| {
            var row = (try div(Window, a)).flex().flexCol().gap2();
            errdefer row.deinit();
            row = row.child((try div(Window, a)).textSm().fontWeight(.BOLD).textColor(rgb(0x374151)).child(hints[i]));
            var button = (try div(Window, a)).id(std.fmt.comptimePrint("button{d}", .{i + 1})).h16().wFull().flex().justifyCenter().itemsCenter()
                .bg(rgb(0x2563eb)).textColor(gpui.white()).roundedMd().cursorPointer()
                .hover(gpui.styled(gpui.StyleRefinement{}).bg(rgb(0x1d4ed8)).finish()).child(labels[i]).trackFocus(handle);
            if (i != 1) button = button.focus(gpui.styled(gpui.StyleRefinement{}).border4().borderColor(yellow).finish());
            if (i != 0) button = button.focusVisible(gpui.styled(gpui.StyleRefinement{}).border4().borderColor(green).finish());
            rows = rows.child(row.child(button.onClick(tabs.listen(cx, click(i).update))));
        }
        return root.child(rows);
    }
};

fn hasBorder(w: *Window, color: gpui.Rgba) bool {
    for (w.scene().quads.items) |q| if (q.border_color.eql(color.toHsla()) and q.border_widths.top.value > 0) return true;
    return false;
}

pub fn launch(cx: *gpui.App, headless: bool) !void {
    try tabs.bindTabs(cx);
    try tabs.bind(cx, "cmd-q", Quit);
    const h = try cx.openWindow(.{ .window_bounds = .centered(null, gpui.size(px(800), px(600)), cx.platform().displayContext()) }, Example.make);
    if (!headless) return cx.activate(true);
    const host = try h.erase().resolve(cx);
    const w = host.window;
    for ([_]gpui.Rgba{ yellow, green, green }, 0..) |color, i| {
        try tabs.press(w, "tab");
        try host.draw(true);
        if (!w.isFocused((try h.read(cx)).items[i].id) or !hasBorder(w, color)) return error.ExpectedKeyboardBorder;
    }
    try tabs.press(w, "shift-tab");
    try host.draw(true);
    // The visible green outline identifies button two independent of DPI.
    for (w.scene().quads.items) |q| {
        if (!q.border_color.eql(green.toHsla())) continue;
        const center = q.bounds.center();
        const point = gpui.point(px(center.x.value / w.scaleFactor()), px(center.y.value / w.scaleFactor()));
        w.pointer.setHovered(true);
        _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = point } });
        _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = point } });
        _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = point } });
        try host.draw(true);
        if (hasBorder(w, green) or !std.mem.eql(u8, (try h.read(cx)).message, messages[1])) return error.PointerFocusVisible;
        return;
    }
    return error.ExpectedKeyboardBorder;
}

test "focus-visible reacts to pointer and keyboard activation" {
    try tabs.testLaunch(launch);
}
