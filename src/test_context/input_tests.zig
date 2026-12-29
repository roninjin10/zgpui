//! Input simulation, hit testing and hover regression cases ported from
//! crates/gpui/src/app/test_app_context_tests.rs under Apache-2.0.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const app = @import("../app.zig");
const App = app.App;
const Window = @import("../window.zig").Window;
const context = @import("../test_context.zig");
const Test = context.TestAppContext;
const Visual = context.VisualTestContext;
const p = @import("../platform.zig");
const px = @import("../geometry.zig").px;
const key = @import("../keystroke.zig");
const input = @import("../interactive.zig");
const Div = @import("../div.zig").Div(Window);
const expect = t.expect;
const eq = t.expectEqual;
const here = p.Point.init(px(50), px(50));
const outside = p.Point.init(px(-5), px(50));
const away = p.Point.init(px(150), px(150));
const Activate = struct {
    pub const action_name = "context::Activate";
};

const Trace = struct { log: *Log };
const Log = struct {
    keys: [256]u8 = undefined,
    len: usize = 0,
    renders: usize = 0,
    actions: usize = 0,
    clicks: usize = 0,
    downs: usize = 0,
    hover: bool = false,
    exits: usize = 0,
    drag_exits: usize = 0,
    scroll: ?input.ScrollEvent = null,
    fn get(cx: *App) *Log {
        return cx.global(Trace).log;
    }
    fn push(self: *Log, name: []const u8) void {
        @memcpy(self.keys[self.len..][0..name.len], name);
        self.len += name.len;
    }
    fn down(event: *const input.KeyDownEvent, w: *Window, cx: *App) void {
        const log = get(cx);
        log.push("+");
        log.push(event.keystroke.key);
        if (std.mem.eql(u8, event.keystroke.key, "escape")) w.removeWindow();
    }
    fn up(event: *const input.KeyUpEvent, _: *Window, cx: *App) void {
        get(cx).push("-");
        get(cx).push(event.keystroke.key);
    }
    fn click(event: *const input.ClickEvent, _: *Window, cx: *App) void {
        if (event.isKeyboard()) get(cx).push("*") else get(cx).clicks += 1;
    }
    fn mouseDown(event: *const input.MouseDownEvent, _: *Window, cx: *App) !void {
        try eq(1, event.click_count);
        try expect(!event.first_mouse);
        get(cx).downs += 1;
    }
    fn scrolled(event: *const input.ScrollEvent, _: *Window, cx: *App) void {
        get(cx).scroll = event.*;
    }
    fn action(_: *const Activate, _: *Window, cx: *App) void {
        get(cx).actions += 1;
    }
    fn hovered(value: bool, _: *Window, cx: *App) void {
        get(cx).hover = value;
    }
    fn exit(_: *const input.MouseExitEvent, _: *Window, cx: *App) void {
        get(cx).exits += 1;
    }
    fn fileExit(_: *const input.FileDropEvent, _: *Window, cx: *App) void {
        get(cx).drag_exits += 1;
    }
};

const Pad = struct {
    focus: @import("../focus.zig").FocusHandle,
    visible: bool = true,
    fn build(w: *Window, cx: *app.Context(Pad)) !Pad {
        var focus = try cx.app.focusHandle();
        errdefer focus.deinit();
        try w.focus(&focus, cx.app);
        return .{ .focus = focus };
    }
    fn hidden(w: *Window, cx: *app.Context(Pad)) !Pad {
        var pad = try build(w, cx);
        pad.visible = false;
        return pad;
    }
    fn show(self: *Pad, cx: *app.Context(Pad)) void {
        self.visible = true;
        cx.notify();
    }
    pub fn deinit(self: *Pad) void {
        self.focus.deinit();
    }
    pub fn render(self: *Pad, _: *Window, cx: *app.Context(Pad)) !Div {
        Log.get(cx.app).renders += 1;
        const root = (try Div.init(cx.app.allocator)).sizeFull();
        if (!self.visible) return root;
        return root.child((try Div.init(cx.app.allocator)).id("pad").size(px(100)).cursorPointer().trackFocus(&self.focus)
            .onKeyDown(Log.down).onKeyUp(Log.up).onClick(Log.click).onAction(Activate, Log.action)
            .onMouseDown(.left, Log.mouseDown).onHover(Log.hovered).onMouseExit(Log.exit)
            .onFileDropExit(Log.fileExit).onScroll(Log.scrolled));
    }
};
fn repaint(visual: *Visual) !void {
    for (0..2) |_| {
        try visual.update(struct {
            fn refresh(w: *Window, _: *App) void {
                w.refresh();
            }
        }.refresh);
        try visual.runUntilParkedWithFrame();
    }
}
fn exit(position: p.Point) input.MouseExitEvent {
    return .{ .position = position };
}
fn positionOf(w: *Window, _: *App) p.Point {
    return w.mousePosition();
}
fn hovered(w: *Window, _: *App) bool {
    return w.pointer.hovered;
}

test "context port pending frame hit test, click, precise scroll and focused actions" {
    var log = Log{};
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    try cx.setGlobal(Trace{ .log = &log });
    var root = try cx.addWindowView(Pad.hidden);
    defer root.deinit();
    try root.view.update(&cx, Pad.show);
    try root.cx.simulateMouseDown(here, .left, .{});
    try eq(1, log.downs);
    try root.cx.simulateMouseUp(here, .left, .{});
    try eq(1, log.clicks);
    try root.cx.simulateClick(here, .{});
    try eq(2, log.clicks);
    try root.cx.simulateScroll(here, outside);
    try eq(here, log.scroll.?.position);
    try eq(outside, log.scroll.?.delta.pixels);
    try eq(.pointer, log.scroll.?.source);
    try eq(.moved, log.scroll.?.touch_phase);
    try root.cx.dispatchAction(Activate{});
    try eq(1, log.actions);
}

test "context port keyboard press effects precede release, Unicode scalar input and close during press" {
    var log = Log{};
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    try cx.setGlobal(Trace{ .log = &log });
    var root = try cx.addWindowView(Pad.build);
    defer root.deinit();
    try root.cx.simulateKeystrokes("  enter\u{2003}space\n");
    try t.expectEqualStrings("+enter*-enter+space*-space", log.keys[0..log.len]);
    log.len = 0;
    try root.cx.simulateInput("aé𝄞 ");
    try t.expectEqualStrings("+a-a+é-é+𝄞-𝄞+ - ", log.keys[0..log.len]);
    try t.expectError(error.InvalidUtf8, root.cx.simulateInput("\xff"));
    log.len = 0;
    try t.expectError(error.InvalidKeystroke, root.cx.simulateKeystrokes("left ctrl-not-a-key"));
    try t.expectEqualStrings("+left-left", log.keys[0..log.len]);
    log.len = 0;
    try root.cx.simulateKeystrokes("escape");
    try t.expectEqualStrings("+escape", log.keys[0..log.len]);
    const list = try cx.windows(a);
    defer a.free(list);
    try eq(0, list.len);
}

test "context port mouse position, modifiers and caps lock survive platform resynchronization" {
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    var visual = try cx.addEmptyWindow();
    defer visual.deinit();
    const Probe = struct {
        fn activate(w: *Window, _: *App) void {
            w.activateWindow();
        }
        fn mods(w: *Window, _: *App) key.Modifiers {
            return w.keyboard.modifiers;
        }
        fn caps(w: *Window, _: *App) bool {
            return w.keyboard.capslock.on;
        }
    };
    try visual.simulateMouseMove(here, null, .shiftKey());
    try visual.simulateResize(.init(px(500), px(400)));
    try eq(here, try visual.update(positionOf));
    try eq(key.Modifiers.shiftKey(), try visual.update(Probe.mods));
    try visual.simulateModifiersChange(.controlKey());
    try visual.update(Probe.activate);
    try visual.runUntilParked();
    try eq(here, try visual.update(positionOf));
    try eq(key.Modifiers.controlKey(), try visual.update(Probe.mods));
    try visual.simulateEvent(input.FileDropEvent{ .pending = .{ .position = away } });
    try visual.simulateResize(.init(px(600), px(400)));
    try eq(away, try visual.update(positionOf));
    try eq(key.Modifiers.controlKey(), try visual.update(Probe.mods));
    try visual.simulateEvent(input.MouseExitEvent{ .position = outside, .modifiers = .altKey() });
    try visual.simulateResize(.init(px(500), px(400)));
    try eq(outside, try visual.update(positionOf));
    try eq(key.Modifiers.altKey(), try visual.update(Probe.mods));
    try visual.deactivateWindow();
    try visual.simulateCapslockChange(true);
    try visual.update(Probe.activate);
    try visual.runUntilParked();
    try expect(try visual.update(Probe.caps));
}

test "context port mouse motion restores cursor and only hover transitions redraw" {
    var log = Log{};
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    try cx.setGlobal(Trace{ .log = &log });
    var root = try cx.addWindowView(Pad.build);
    defer root.deinit();
    var native = try root.cx.platformWindow();
    defer native.deinit();
    try root.cx.runUntilParkedWithFrame();
    const before = log.renders;
    try expect(!try root.cx.update(hovered));
    try eq(.arrow, cx.platform().cursorStyle());
    cx.platform().hideCursorUntilMouseMoves();
    try expect(!cx.platform().isCursorVisible());
    try root.cx.simulateMouseMove(here, null, .{});
    try expect(try root.cx.update(hovered) and native.isHovered());
    try expect(cx.platform().isCursorVisible());
    try eq(.pointing_hand, cx.platform().cursorStyle());
    _ = try root.cx.runFrame();
    try eq(before + 1, log.renders);
    try root.cx.simulateMouseMove(.init(px(20), px(20)), null, .{});
    _ = try root.cx.runFrame();
    try eq(before + 1, log.renders);
    try root.cx.simulateEvent(exit(here));
    try expect(!try root.cx.update(hovered) and !native.isHovered());
}

test "context port repeated exit, re-entry without a move and file drag exit clear hover through redraws" {
    var log = Log{};
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    try cx.setGlobal(Trace{ .log = &log });
    var root = try cx.addWindowView(Pad.build);
    defer root.deinit();
    const visual = &root.cx;
    var native = try visual.platformWindow();
    defer native.deinit();
    try repaint(visual);
    try expect(!log.hover);
    for ([_]p.Point{ here, outside }) |where| {
        log.exits = 0;
        try visual.simulateMouseMove(here, null, .{});
        try repaint(visual);
        try expect(log.hover);
        try visual.simulateEvent(exit(where));
        try eq(1, log.exits);
        try repaint(visual);
        try expect(!log.hover);
        try visual.simulateResize(.init(px(500), px(400)));
        try repaint(visual);
        try expect(!log.hover);
        try visual.simulateEvent(exit(where));
        try eq(1, log.exits);
    }
    for ([_]p.Point{ away, here }, [_]bool{ false, true }) |position, over| {
        native.simulateMouseEnter(position);
        try repaint(visual);
        try eq(over, log.hover);
        try eq(position, try visual.update(positionOf));
        try visual.simulateEvent(exit(here));
    }
    try visual.simulateEvent(input.FileDropEvent{ .entered = .{ .position = here, .paths = .{} } });
    try visual.simulateEvent(@as(input.FileDropEvent, .exited));
    try eq(1, log.drag_exits);
    try repaint(visual);
    try expect(!log.hover);
}

test "context port direct mouse exit dirties hover styles once" {
    var log = Log{};
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    try cx.setGlobal(Trace{ .log = &log });
    var root = try cx.addWindowView(Pad.build);
    defer root.deinit();
    try root.cx.simulateMouseMove(here, null, .{});
    try repaint(&root.cx);
    const Probe = struct {
        fn send(w: *Window, _: *App) !bool {
            _ = try w.dispatchEvent(&.{ .mouse_exited = exit(here) });
            return w.dirty;
        }
    };
    for ([_]bool{ true, false }) |dirty| {
        try eq(dirty, try root.cx.update(Probe.send));
        try repaint(&root.cx);
    }
}

test "context port draw returns typed states and leaves the element as the next hit target" {
    const Build = struct {
        fn div(_: *Window, cx: *App) !Div {
            return (try Div.init(cx.allocator)).size(px(60)).debugSelector("probe").onMouseDown(.left, Log.mouseDown);
        }
    };
    var log = Log{};
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    try cx.setGlobal(Trace{ .log = &log });
    var visual = try cx.addEmptyWindow();
    defer visual.deinit();
    const origin = p.Point.init(px(10), px(15));
    const size = p.Size.init(px(100), px(200));
    var painted = try visual.draw(origin, size, Build.div);
    defer painted.deinit();
    try eq(0, painted.request.child_layout_ids.len);
    try expect(painted.prepaint != null);
    try eq(p.Bounds.init(origin, .init(px(60), px(60))), (try visual.debugBounds("probe")).?);
    try expect(try visual.debugBounds("missing") == null);
    try visual.simulateMouseDown(here, .left, .{});
    try eq(1, log.downs);
}
