//! End-to-end tests for the Zig rewrite of crates/gpui/src/window.rs
//! and window/{focus,dispatch}.rs at 8033604e6b36 under Apache-2.0.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const api = @import("../public.zig");
const app = @import("../../app.zig");
const App = app.App;
const Window = @import("../../window.zig").Window;
const Fixture = @import("../../element_primitives/testing.zig").Fixture;
const g = @import("../../geometry.zig");
const px = g.px;
const Bounds = g.Bounds(g.Pixels);
const canvas = @import("../../canvas.zig").canvas;
const input = @import("../../interactive.zig");
const Phase = @import("../../key_dispatch.zig").DispatchPhase;
const actions = @import("../../action.zig");
const focus = @import("../../focus.zig");
const pointer = @import("../../window_pointer.zig");
const tests = @import("../../test_context.zig");
const d = @import("../../div.zig");
const entity = @import("../../entity.zig");
const Subscription = @import("../../subscription.zig").Subscription;
const size = g.size(px(160), px(90));

fn prepare(_: Bounds, _: *Window, _: *App) void {}

test "Window public mouse dispatch preserves registration order, stops and releases on repaint" {
    var f: Fixture = undefined;
    try f.init(size, 1);
    defer f.deinit();
    const w = f.window;
    const Log = struct {
        trace: [12]u8 = undefined,
        n: usize = 0,
        drops: usize = 0,
        stop: bool = false,
        const Listener = struct {
            log: *ThisLog,
            index: u8,
            pub fn call(self: *@This(), e: *const input.MouseDownEvent, phase: Phase, win: *Window, cx: *App) !void {
                try t.expect(e.button == .left and cx == win.app);
                self.log.trace[self.log.n] = self.index + @as(u8, if (phase == .bubble) 10 else 0);
                self.log.n += 1;
                if (self.index == 2 and self.log.stop) {
                    win.preventDefault();
                    cx.stopPropagation();
                }
            }
            pub fn deinit(self: *@This()) void {
                self.log.drops += 1;
            }
        };
        const ThisLog = @This();
        pub fn call(self: *@This(), _: Bounds, _: void, win: *Window, _: *App) !void {
            for (1..4) |index| try win.onMouseEvent(input.MouseDownEvent, Listener{ .log = self, .index = @intCast(index) });
        }
    };
    var log: Log = .{};
    try t.expectError(error.NotPainting, w.onMouseEvent(input.MouseDownEvent, Log.Listener{ .log = &log, .index = 0 }));
    _ = try w.draw(try canvas(Window, a, prepare, &log));
    _ = try w.dispatchEvent(&.{ .mouse_up = .{} });
    const first = try w.dispatchEvent(&.{ .mouse_down = .{} });
    try t.expect(first.propagate and !first.default_prevented);
    try t.expectEqualSlices(u8, &.{ 1, 2, 3, 13, 12, 11 }, log.trace[0..log.n]);
    log.n = 0;
    log.stop = true;
    const second = try w.dispatchEvent(&.{ .mouse_down = .{} });
    try t.expect(!second.propagate and second.default_prevented);
    try t.expectEqualSlices(u8, &.{ 1, 2 }, log.trace[0..log.n]);
    _ = try w.draw(Window.E.Empty{});
    _ = try w.dispatchEvent(&.{ .mouse_down = .{} });
    try t.expectEqual(2, log.n);
    try t.expectEqual(3, log.drops);
}

const maps = @import("../../keymap.zig");
const Command = struct {
    pub const action_name = "test::WindowPublic";
    index: usize,
};
const Keys = struct {
    handle: *const focus.FocusHandle,
    n: usize = 0,
    bytes: [64]u8 = undefined,
    stop_capture: bool = false,
    bubble: bool = false,
    drops: usize = 0,

    fn add(self: *Keys, c: u8) void {
        self.bytes[self.n] = c;
        self.n += 1;
    }
    fn expect(self: *Keys, trace: []const u8) !void {
        defer self.n = 0;
        try t.expectEqualStrings(trace, self.bytes[0..self.n]);
    }
    pub fn call(self: *Keys, _: Bounds, w: *Window, cx: *App) !*Keys {
        try w.setFocusHandle(self.handle, cx);
        return self;
    }
    const Raw = struct {
        log: *Keys,
        pub fn call(self: *@This(), e: anytype, phase: Phase, w: *Window, cx: *App) void {
            self.log.add(if (phase.isCapture()) 'k' else 'K');
            if (@TypeOf(e) == *const input.KeyUpEvent) w.preventDefault();
            if (self.log.stop_capture and phase.isCapture()) cx.stopPropagation();
        }
    };
    const Mods = struct {
        log: *Keys,
        pub fn call(self: *@This(), _: *const input.ModifiersChangedEvent, _: *Window, cx: *App) void {
            self.log.add('m');
            cx.stopPropagation();
        }
    };
    const Act = struct {
        log: *Keys,
        pub fn call(self: *@This(), value: *const Command, phase: Phase, _: *Window, cx: *App) !void {
            try t.expectEqual(17, value.index);
            try t.expectEqual(phase.isCapture(), cx.isPropagating());
            self.log.add(if (phase.isCapture()) 'a' else 'A');
            if (phase.isBubble() and self.log.bubble) cx.propagate();
        }
        pub fn deinit(self: *@This()) void {
            self.log.drops += 1;
        }
    };
    const Erased = struct {
        log: *Keys,
        pub fn call(self: *@This(), value: *const actions.Action, phase: Phase, _: *Window, cx: *App) !void {
            try t.expectEqual(17, value.cast(Command).?.index);
            self.log.add(if (phase.isCapture()) 'b' else 'B');
            cx.propagate();
        }
    };
    const Global = struct {
        log: *Keys,
        pub fn call(self: *@This(), _: *const Command, cx: *App) void {
            self.log.add('g');
            cx.propagate();
        }
    };
    fn paint(_: Bounds, log: *Keys, w: *Window, _: *App) !void {
        var context = try maps.KeyContext.parse(a, "Editor");
        defer context.deinit(a);
        try w.setKeyContext(context);
        try w.onKeyEvent(input.KeyDownEvent, Raw{ .log = log });
        try w.onKeyEvent(input.KeyUpEvent, Raw{ .log = log });
        try w.onKeyEvent(input.ModifiersChangedEvent, Raw{ .log = log });
        try w.onModifiersChanged(Mods{ .log = log });
        try w.onActionWhen(false, Command, Act{ .log = log });
        try w.onAction(Command, Act{ .log = log });
        try w.onActionWhen(true, actions.definitionFor(Command), Erased{ .log = log });
    }
};

test "Window public bound actions, key phases, modifiers, immediate and queued focus routes" {
    var f: Fixture = undefined;
    try f.init(size, 1);
    defer f.deinit();
    const w = f.window;
    const cx = w.app;
    var h = try cx.focusHandle();
    defer h.deinit();
    var other = try cx.focusHandle();
    defer other.deinit();
    var keys = Keys{ .handle = &h };
    const cmd = try actions.Action.init(a, Command{ .index = 17 });
    defer cmd.deinit(a);
    try cx.actions.register(Command);
    try cx.onAction(Command, Keys.Global{ .log = &keys });
    var binding = try maps.KeyBinding.init(a, "x", cmd, "Editor");
    defer binding.deinit(a);
    try cx.keymap.addBindings(&.{binding});
    try w.focus(&h, cx);
    _ = try w.draw((try d.div(Window, a)).sizeFull().child(try canvas(Window, a, &keys, Keys.paint)));
    try t.expectEqual(1, keys.drops);
    try t.expect(w.isActionAvailable(cmd));
    const contexts = try w.contextStack(a);
    defer Window.freeContextStack(a, contexts);
    try t.expectEqual(1, contexts.len);
    const key: input.PlatformInput = .{ .key_down = .{ .keystroke = .{ .key = "x" } } };
    try t.expect(!(try w.dispatchEvent(&key)).propagate);
    try keys.expect("abA");
    keys.bubble = true;
    try t.expect((try w.dispatchEvent(&key)).propagate);
    try keys.expect("abABgkK");
    const mods = try w.dispatchEvent(&.{ .modifiers_changed = .{ .modifiers = .{ .shift = true } } });
    try t.expect(!mods.propagate);
    try keys.expect("kKm");
    keys.stop_capture = true;
    const up = try w.dispatchEvent(&.{ .key_up = .{ .keystroke = .{ .key = "x" } } });
    try t.expect(up.default_prevented and !up.propagate);
    try keys.expect("k");
    try w.dispatchAction(cmd);
    try w.focus(&other, cx);
    try w.keyboard.flushDeferred();
    try keys.expect("abABg");
    try w.dispatchActionIn(&other, cmd);
    try keys.expect("");
    try t.expect(h.isRendered(w) and w.focusableNodeId(h.id) != null);
    try h.dispatchAction(cmd, w);
    try keys.expect("abABg");
    try w.dispatchActionIn(&h, cmd);
    try keys.expect("abABg");
    try t.expect(cx.active_propagation == null);
    try t.expectError(error.InvalidNode, w.dispatchActionOnNode(@as(@import("../../key_dispatch.zig").DispatchNodeId, @fromBackingInt(9999)), cmd));
    _ = try w.draw(Window.E.Empty{});
    try t.expectEqual(2, keys.drops);
    try cx.checkEffects();
}

test "Window public focus follows live handles, subtree transitions, restore scope and deactivation" {
    var f: Fixture = undefined;
    try f.init(size, 1);
    defer f.deinit();
    const w = f.window;
    const cx = w.app;
    var parent = try cx.focusHandle();
    defer parent.deinit();
    var child = try cx.focusHandle();
    defer child.deinit();
    const Events = struct {
        const Self = @This();
        parent: focus.FocusId,
        child: focus.FocusId,
        n: usize = 0,
        bytes: [24]u8 = undefined,
        fn add(self: *@This(), c: u8) void {
            self.bytes[self.n] = c;
            self.n += 1;
        }
        const Named = struct {
            events: *Self,
            name: u8,
            pub fn call(self: *@This(), win: *Window, app_cx: *App) !void {
                self.events.add(self.name);
                if (self.name == 'L') {
                    var target = win.focusLostRestoreTarget() orelse return error.MissingAncestor;
                    defer target.deinit();
                    try t.expectEqual(self.events.parent, target.id);
                    try win.focus(&target, app_cx);
                } else try t.expect(win.focusLostRestoreTarget() == null);
            }
        };
        fn named(self: *@This(), c: u8) Named {
            return .{ .events = self, .name = c };
        }
        pub fn call(self: *@This(), out: *const focus.FocusOutEvent, _: *Window, _: *App) !void {
            try t.expectEqual(self.child, out.blurred.id);
            self.add('O');
        }
        fn paint(win: *Window, root: *const focus.FocusHandle, leaf: ?*const focus.FocusHandle) !void {
            var row = (try d.div(Window, a)).id("root").sizeFull().trackFocus(root);
            if (leaf) |h| row = row.child((try d.div(Window, a)).id("child").sizeFull().trackFocus(h));
            _ = try win.draw(row);
        }
    };
    var log = Events{ .parent = parent.id, .child = child.id };
    var enter = try w.onFocusIn(&parent, log.named('I'));
    defer enter.deinit();
    var leave = try w.onFocusOut(&parent, &log);
    defer leave.deinit();
    var gained = try w.onFocus(&child, log.named('G'));
    defer gained.deinit();
    var blurred = try w.onBlur(&child, log.named('B'));
    defer blurred.deinit();
    var lost = try w.onFocusLost(log.named('L'));
    defer lost.deinit();
    var cancelled = try w.onFocusIn(&parent, log.named('!'));
    cancelled.deinit();
    try cx.flush();
    try parent.focus(w);
    var current = w.focused().?;
    defer current.deinit();
    try t.expect(current.eql(parent) and !w.hasFocus());
    try Events.paint(w, &parent, &child);
    try w.focus(&child, cx);
    try Events.paint(w, &parent, &child);
    try t.expect(w.hasFocusIn(&.{child.id}));
    try t.expect(child.isFocused(w) and child.id.isFocused(w));
    try t.expect(parent.containsFocused(w, cx) and parent.id.containsFocused(w, cx));
    try t.expect(child.withinFocused(w, cx) and !parent.id.withinFocused(w, cx));
    try t.expect(w.isFocusRendered(&child) and w.containsFocused(&parent));
    try t.expect(w.focusContains(parent.id, child.id) and !w.withinFocused(&parent));
    try t.expectEqualStrings("IG", log.bytes[0..log.n]);
    w.pointer.active = false;
    w.keyboard.active = false;
    try Events.paint(w, &parent, &child);
    w.pointer.active = true;
    w.keyboard.active = true;
    try Events.paint(w, &parent, &child);
    try t.expectEqualStrings("IGOBIG", log.bytes[0..log.n]);
    try Events.paint(w, &parent, null);
    try t.expectEqualStrings("IGOBIGLOB", log.bytes[0..log.n]);
    try t.expect(w.focusLostRestoreTarget() == null);
    try t.expectEqual(parent.id, w.focusedId().?);
    try t.expect(!w.isFocusRendered(&child));
    w.disableFocus();
    try w.focus(&child, cx);
    try t.expect(w.focused() == null);
    try cx.checkEffects();
}

const TouchLog = struct {
    drag: bool = false,
    taps: usize = 0,
    drags: usize = 0,
    presses: usize = 0,
    scrolls: usize = 0,
    delta: f32 = 0,

    pub fn call(self: *TouchLog, ev: anytype, phase: Phase, w: *Window, cx: *App) !void {
        if (phase == .capture) return;
        try t.expect(w.lastInputWasTouch());
        switch (@TypeOf(ev)) {
            *const input.TouchDragEvent => {
                if (!self.drag) return;
                self.drags += 1;
                try t.expectEqual(ev.start_position, w.mousePosition());
                if (ev.phase == .started) w.preventDefault();
            },
            *const input.LongPressEvent => {
                self.presses += 1;
                if (ev.phase == .started) {
                    w.captureLongPress(.fromU64(12));
                    w.preventDefault();
                } else try t.expect(w.hasLongPressCapture(.fromU64(12)));
            },
            *const input.ScrollEvent => {
                try t.expectEqual(.touch, ev.source);
                self.scrolls += 1;
                self.delta = ev.delta.pixels.x.value;
            },
            *const input.MouseDownEvent, *const input.MouseUpEvent => self.taps += 1,
            else => unreachable,
        }
        cx.stopPropagation();
    }
    const View = struct {
        log: *TouchLog,
        pub fn render(self: *@This(), _: *Window, _: *app.Context(@This())) !@import("../../canvas.zig").Canvas(Window, *TouchLog) {
            return canvas(Window, a, Prepare{ .log = self.log }, paint);
        }
        const Prepare = struct {
            log: *TouchLog,
            pub fn call(self: *@This(), _: Bounds, _: *Window, _: *App) *TouchLog {
                return self.log;
            }
        };
        fn paint(_: Bounds, log: *TouchLog, w: *Window, _: *App) !void {
            inline for (.{ input.TouchDragEvent, input.LongPressEvent, input.ScrollEvent, input.MouseDownEvent, input.MouseUpEvent }) |E| {
                try w.onMouseEvent(E, log);
            }
        }
    };
    const Build = struct {
        log: *TouchLog,
        pub fn call(self: *const @This(), _: *Window, _: *app.Context(View)) View {
            return .{ .log = self.log };
        }
    };
};

fn touch(phase: input.TouchPhase, x: f32) input.PlatformInput {
    return .{ .touch = .{ .phase = phase, .position = .init(px(x), px(10)) } };
}

test "Window public hosted touch claims, stale timers, long press capture, momentum and teardown" {
    var log = TouchLog{};
    var test_app = try tests.TestAppContext.single(a, t.io);
    defer test_app.deinit();
    const handle = try test_app.openWindow(size, &TouchLog.Build{ .log = &log });
    var native = test_app.platform().window(handle.id).?;
    defer native.deinit();
    const w = test_app.state.application.runtime.lookup(handle.id).?.window;
    log.drag = true;
    try t.expect(native.simulateInput(touch(.started, 5)));
    try t.expect(native.simulateInput(touch(.moved, 60)));
    try t.expect(native.simulateInput(touch(.ended, 70)));
    try t.expectEqual(3, log.drags);
    try t.expect(w.pointer.long_press_timer == null);
    log.drag = false;
    _ = native.simulateInput(touch(.started, 5));
    try t.expect(native.simulateInput(touch(.ended, 5)));
    try t.expectEqual(2, log.taps);
    _ = native.simulateInput(touch(.started, 5));
    try test_app.advanceClock(.fromMilliseconds(250));
    _ = native.simulateInput(touch(.cancelled, 5));
    _ = native.simulateInput(touch(.started, 10));
    try test_app.advanceClock(.fromMilliseconds(499));
    try t.expectEqual(0, log.presses);
    try test_app.advanceClock(.fromMilliseconds(1));
    try t.expectEqual(1, log.presses);
    try t.expect(w.hasLongPressCapture(.fromU64(12)));
    _ = native.simulateInput(touch(.moved, 30));
    _ = native.simulateInput(touch(.ended, 30));
    try t.expectEqual(3, log.presses);
    try t.expect(!w.hasLongPressCapture(.fromU64(12)));
    try t.expect(w.app.active_propagation == null);

    w.setTouchPredictionEnabled(false);
    _ = native.simulateInput(touch(.started, 5));
    for ([_]f32{ 25, 45, 65 }) |x| {
        try test_app.advanceClock(.fromMilliseconds(10));
        var move = touch(.moved, x);
        move.touch.predicted_position = .init(px(x + 10), px(10));
        _ = native.simulateInput(move);
        if (x == 25) try t.expectEqual(12, log.delta);
    }
    try test_app.advanceClock(.fromMilliseconds(5));
    _ = native.simulateInput(touch(.ended, 65));
    try t.expectEqual(4, log.scrolls);
    try t.expect(w.pointer.momentum_requested);
    try test_app.advanceClock(.fromMilliseconds(16));
    native.forceFrame();
    try t.expectEqual(5, log.scrolls);
    try t.expect(log.delta > 0);
    try test_app.advanceClock(.fromSeconds(20));
    native.forceFrame();
    try t.expect(!w.pointer.momentum_requested);
    _ = native.simulateInput(touch(.started, 15));
    try test_app.runUntilParked();
    native.simulateClose();
    try test_app.advanceClock(.fromSeconds(1));
    try t.expectEqual(3, log.presses);
}

test "Window public cross-window platform drag suspends, restores, and consumes only once" {
    const Payload = struct {
        calls: *usize,
        drops: *usize,
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
        fn resolve(value: pointer.DragValue, p: *pointer.WindowPointer) anyerror!?input.ExternalDragPayload {
            value.get(@This()).?.calls.* += 1;
            return .{ .files = try .init(p.allocator, t.io, &.{.{ .path = "relative/file", .is_directory = false }}) };
        }
    };
    var calls: usize = 0;
    var drops: usize = 0;
    var test_app = try tests.TestAppContext.single(a, t.io);
    defer test_app.deinit();
    // A test-created window and an App-created window share the same drag.
    const Root = struct {
        const Empty = @import("../../view.zig").EmptyView;
        fn make(_: *Window, cx: *App) !entity.Entity(Empty) {
            return cx.create(Empty{});
        }
    };
    const rt = test_app.state.application.runtime;
    var visual = try test_app.addEmptyWindow();
    defer visual.deinit();
    const first = visual.windowHandle();
    const second = try rt.appContext().openWindow(.{}, Root.make);
    var native = test_app.platform().window(first.id).?;
    defer native.deinit();
    const source = rt.lookup(first.id).?.window;
    const other = rt.lookup(second.id).?.window;
    var drag = try pointer.AnyDrag.init(a, Payload{ .calls = &calls, .drops = &drops });
    drag.external_payload_source = Payload.resolve;
    source.startLocalDrag(drag);
    try t.expect(other.hasActiveDrag());
    try t.expect(source.setActiveDragCursorStyle(.drag_copy));
    try t.expectEqual(.drag_copy, other.activeDragCursorStyle().?);
    _ = native.simulateInput(.{ .mouse_move = .{ .position = .init(px(8), px(8)), .pressed_button = .left } });
    try t.expectEqual(.drag_copy, test_app.platform().cursorStyle());
    native.setStartExternalDragResult(true);
    const outside: input.PlatformInput = .{ .mouse_move = .{ .position = .init(px(-4), px(8)), .pressed_button = .left } };
    _ = native.simulateInput(outside);
    try t.expectEqual(1, calls);
    try t.expectEqual(1, native.externalDragFiles().len);
    try t.expect(!source.hasActiveDrag());
    const enter: input.PlatformInput = .{ .file_drop = .{ .entered = .{ .position = .{}, .paths = .init(&.{"fallback"}) } } };
    _ = try other.dispatchEvent(&enter);
    try t.expect(other.activeDragValue().?.is(input.ExternalPaths));
    _ = try other.dispatchEvent(&.{ .file_drop = .exited });
    _ = native.simulateInput(enter);
    try t.expect(source.activeDragValue().?.is(Payload));
    _ = native.simulateInput(outside);
    try t.expectEqual(1, calls);
    try t.expect(source.stopActiveDrag());
    try t.expect(!other.stopActiveDrag());
    _ = native.simulateInput(.{ .file_drop = .ended });
    try t.expectEqual(1, drops);
    source.startLocalDrag(try .init(a, @as(u32, 42)));
    _ = try other.dispatchEvent(&.{ .mouse_up = .{} });
    try t.expect(!source.hasActiveDrag());
    try test_app.check();
}

const Panel = struct {
    handle: focus.FocusHandle,
    value: usize = 0,

    pub fn focusHandle(self: *const Panel, _: *const App) focus.FocusHandle {
        return self.handle.clone();
    }
    pub fn render(_: *Panel, _: *Window, _: *app.Context(Panel)) Window.E.Empty {
        return .{};
    }
    pub fn deinit(self: *Panel) void {
        self.handle.deinit();
    }
    fn increment(self: *Panel, number: *const usize, w: *Window, cx: *app.Context(Panel)) !void {
        try t.expect(cx.app == w.app);
        self.value += number.*;
        cx.notify();
    }
    fn dismiss(self: *Panel, _: *Window, cx: *app.Context(Panel)) !void {
        self.value += 10;
        try api.ManagedView(Panel).dismiss(cx);
    }
};

test "Window public managed view, weak callbacks, filtered subscriptions, release and globals" {
    var session = try tests.TestAppContext.single(a, t.io);
    defer session.deinit();
    var visual = try session.addEmptyWindow();
    defer visual.deinit();
    const w = session.state.application.runtime.lookup(visual.window.id).?.window;
    const cx = w.app;
    const Log = struct {
        window: *Window,
        changed: usize = 0,
        dismissed: usize = 0,
        released: usize = 0,
        global: usize = 0,
        later: usize = 0,
        const Global = struct { value: usize };
        const Change = struct {
            log: *LogType,
            pub fn call(self: *@This(), view: *const entity.Entity(Panel), win: *Window, ctx: *App) !void {
                try t.expect(self.log.window == win);
                self.log.changed = view.read(ctx).value;
            }
        };
        const LogType = @This();
        const Dismiss = struct {
            log: *LogType,
            pub fn call(self: *@This(), view: *const entity.Entity(Panel), _: *const api.DismissEvent, win: *Window, ctx: *App) !void {
                try t.expect(self.log.window == win);
                self.log.dismissed = view.read(ctx).value;
            }
        };
        const Release = struct {
            log: *LogType,
            pub fn call(self: *@This(), view: *Panel, win: *Window, _: *App) !void {
                try t.expect(self.log.window == win);
                self.log.released = view.value;
            }
        };
        const Later = struct {
            log: *LogType,
            pub fn call(self: *@This(), win: *Window, _: *App) !void {
                try t.expect(self.log.window == win);
                self.log.later += 1;
            }
        };
        pub fn call(self: *@This(), win: *Window, ctx: *App) !void {
            try t.expect(self.window == win);
            self.global = ctx.global(Global).value;
        }
    };
    var log = Log{ .window = w };
    var panel = try cx.create(Panel{ .handle = try cx.focusHandle() });
    var live = true;
    defer if (live) panel.deinit();
    var direct = try api.ManagedView(Panel).focusHandle(panel.read(cx), cx);
    defer direct.deinit();
    var indirect = try api.Focusable(@TypeOf(panel)).focusHandle(&panel, cx);
    defer indirect.deinit();
    try t.expect(direct.eql(indirect));
    try w.focusView(cx, &panel);
    try t.expectEqual(direct.id, w.focusedId().?);
    var cb = w.listenerFor(&panel, Panel.increment);
    defer cb.deinit();
    var dismiss = w.handlerFor(&panel, Panel.dismiss);
    defer dismiss.deinit();
    var changed = try w.observe(&panel, Log.Change{ .log = &log });
    defer changed.deinit();
    var dismissed = try w.subscribe(&panel, api.DismissEvent, Log.Dismiss{ .log = &log });
    defer dismissed.deinit();
    var released = try w.observeRelease(&panel, Log.Release{ .log = &log });
    defer released.deinit();
    var global = try w.observeGlobal(Log.Global, &log);
    defer global.deinit();
    try w.deferCallback(Log.Later{ .log = &log });
    try t.expectEqual(0, log.later);
    try cx.flush();
    try t.expectEqual(1, log.later);
    const number: usize = 7;
    try cb.call(&number, w, cx);
    try t.expectEqual(7, log.changed);
    try cx.emit(panel.entityId(), number);
    try cx.setGlobal(Log.Global{ .value = 31 });
    try cx.flush();
    try t.expectEqual(0, log.dismissed);
    try t.expectEqual(31, log.global);
    try dismiss.call(w, cx);
    try t.expectEqual(17, log.dismissed);
    changed.deinit();
    try cb.call(&number, w, cx);
    try t.expectEqual(7, log.changed);
    panel.deinit();
    live = false;
    try cx.flush();
    try t.expectEqual(24, log.released);
    try cb.call(&number, w, cx);
    try dismiss.call(w, cx);
    try session.check();
}

test "Window public closed window drops deferred and detached observer captures" {
    var session = try tests.TestAppContext.single(a, t.io);
    defer session.deinit();
    var visual = try session.addEmptyWindow();
    defer visual.deinit();
    const w = session.state.application.runtime.lookup(visual.window.id).?.window;
    const cx = w.app;
    const Job = struct {
        drops: *usize,
        pub fn call(_: *@This(), _: *Window, _: *App) !void {
            return error.UnexpectedDelivery;
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    var drops: usize = 0;
    var observer = try w.observeGlobal(usize, Job{ .drops = &drops });
    observer.detach();
    try w.deferCallback(Job{ .drops = &drops });
    try cx.setGlobal(@as(usize, 1));
    try visual.window.close(cx);
    try cx.flush();
    try t.expectEqual(2, drops);
    try session.check();
}

test "Window public tooltip priority, bounds, hover identity, overlay suppression and debug scope" {
    var f: Fixture = undefined;
    try f.init(size, 1);
    defer f.deinit();
    const w = f.window;
    const Tip = struct {
        visible: bool,
        id: ?pointer.TooltipId = null,
        checks: usize = 0,
        paints: usize = 0,
        drops: usize = 0,
        fn cast(raw: ?*anyopaque) *@This() {
            return @ptrCast(@alignCast(raw.?));
        }
        fn check(raw: ?*anyopaque, _: Bounds, _: *pointer.WindowPointer) bool {
            const self = cast(raw);
            self.checks += 1;
            return self.visible;
        }
        fn paint(raw: ?*anyopaque, _: Bounds, _: *pointer.WindowPointer) void {
            cast(raw).paints += 1;
        }
        fn release(raw: ?*anyopaque) void {
            cast(raw).drops += 1;
        }
        fn tooltip(self: *@This()) pointer.AnyTooltip {
            return .{
                .context = self,
                .mouse_position = .init(px(155), px(85)),
                .size = .init(px(30), px(15)),
                .check_visible_and_update = check,
                .paint = paint,
                .release = release,
            };
        }
        const Prepare = struct {
            tips: *[2]TipType,
            pub fn call(self: *@This(), _: Bounds, win: *Window, _: *App) !void {
                for (self.tips) |*tip| tip.id = try win.setTooltip(tip.tooltip());
            }
        };
        const TipType = @This();
        fn draw(_: Bounds, _: void, win: *Window, _: *App) !void {
            try t.expectEqual(@import("builtin").mode == .debug, api.DebugBelow.isActive(win));
        }
    };
    var tips = [_]Tip{ .{ .visible = true }, .{ .visible = false } };
    try t.expectError(error.NotPrepainting, w.setTooltip(tips[0].tooltip()));
    for (0..2) |index| {
        if (index == 1) w.startLocalDrag(try .init(a, @as(u32, 42)));
        var item = try canvas(Window, a, Tip.Prepare{ .tips = &tips }, Tip.draw);
        item.style().debug_below = true;
        _ = try w.draw(item);
        try t.expect(!api.DebugBelow.isActive(w));
        try t.expectEqual(1, tips[0].checks);
        try t.expectEqual(1, tips[1].checks);
        try t.expectEqual(1, tips[0].paints);
        try t.expectEqual(0, tips[1].paints);
        if (index == 0) {
            try t.expectEqual(g.point(px(124), px(69)), w.pointer.tooltip_bounds.?.bounds.origin);
            _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = .init(px(130), px(71)) } });
            try t.expect(tips[0].id.?.isHovered(w));
            try t.expect(!w.isTooltipHovered(tips[1].id.?));
        } else try t.expect(w.pointer.tooltip_bounds == null);
    }
    try t.expect(w.stopActiveDrag());
    _ = try w.draw(Window.E.Empty{});
    try t.expectEqual(2, tips[0].drops);
    try t.expectEqual(2, tips[1].drops);
}

test "Window public cached mouse record, element hitbox, fallible dispatch and release after teardown" {
    const Log = struct {
        calls: usize = 0,
        drops: usize = 0,
        hit: ?pointer.HitboxId = null,
        const Self = @This();
        const Listener = struct {
            log: *Self,
            pub fn call(self: *@This(), _: *const input.MouseMoveEvent, phase: Phase, hit: *const pointer.Hitbox, w: *Window, cx: *App) !void {
                if (phase != .bubble) return;
                self.log.calls += 1;
                try t.expect(hit.isHovered(w) and hit.shouldHandleScroll(w) and w.shouldHandleScroll(hit.id));
                try t.expect(hit.id.isHoveredIgnoringLastInput(w));
                try t.expect(hit.id.eql(self.log.hit.?));
                if (self.log.calls == 1) return error.ListenerFailure;
                cx.stopPropagation();
            }
            pub fn deinit(self: *@This()) void {
                self.log.drops += 1;
            }
        };
        pub fn call(self: *@This(), rect: Bounds, w: *Window, _: *App) !struct { *Self, pointer.Hitbox } {
            const hit = try w.insertHitbox(rect, .normal);
            self.hit = hit.id;
            return .{ self, hit };
        }
        fn paint(_: Bounds, state: struct { *Self, pointer.Hitbox }, w: *Window, _: *App) !void {
            try w.onElementMouseEvent(state[1], input.MouseMoveEvent, Listener{ .log = state[0] });
        }
    };
    var log = Log{};
    var record: pointer.PointerRecord = .{};
    defer record.deinit(a);
    {
        var f: Fixture = undefined;
        try f.init(size, 1);
        defer f.deinit();
        const w = f.window;
        _ = try w.draw((try canvas(Window, a, &log, Log.paint)).sizeFull());
        record = try w.pointer.frame.recordSince(a, .{});
        const at = g.point(px(10), px(10));
        try t.expectError(error.ListenerFailure, w.dispatchMouseMove(at));
        try t.expect(w.app.active_propagation == null);
        _ = try w.draw(Window.E.Empty{});
        try w.pointer.replayPrepaint(&record);
        try w.pointer.replayPaint(&record);
        try t.expect(!(try w.dispatchEvent(&.{ .mouse_move = .{ .position = at } })).propagate);
        try t.expectEqual(2, log.calls);
    }
    try t.expectEqual(0, log.drops);
    record.deinit(a);
    try t.expectEqual(1, log.drops);
}

test "Window public typed accessibility actions and tab group unwind through a fallible body" {
    const ax = @import("../../a11y.zig");
    const Log = struct {
        value: f64 = 0,
        pub fn call(self: *@This(), data: ?*const ax.ActionData, win: *Window, cx: *App) !void {
            try t.expect(win.app == cx);
            self.value = data.?.numeric_value;
        }
        fn fail(win: *Window) !u32 {
            try t.expectEqual(1, win.tab_groups.items.len);
            return error.BodyFailed;
        }
        fn empty(win: *Window) usize {
            return win.tab_groups.items.len;
        }
        fn draw(_: Bounds, _: void, win: *Window, _: *App) !void {
            try t.expectError(error.BodyFailed, win.withTabGroup(2, fail));
            try t.expectEqual(0, try win.withTabGroup(null, empty));
        }
    };
    var f: Fixture = undefined;
    try f.init(size, 1);
    defer f.deinit();
    const w = f.window;
    var events = w.a11y.callbacks(null).?;
    defer events.deinit();
    var initial = try events.activation();
    defer initial.deinit();
    var log = Log{};
    _ = try w.draw(try canvas(Window, a, prepare, Log.draw));
    try w.onA11yAction(3, .set_value, &log);
    const request = ax.ActionRequest{ .action = .set_value, .target_node = 3, .data = .{ .numeric_value = 12.5 } };
    const args = ax.DispatchContext{ .window = w, .app = w.app };
    try events.action(request);
    _ = w.a11y.drainCallbacks(args);
    try t.expectEqual(12.5, log.value);
    if (try w.debugA11yTreeJson(a)) |json| a.free(json);
    _ = try w.draw(Window.E.Empty{});
    try t.expect(!w.a11y.handleA11yAction(request, args));
    try w.app.checkEffects();
}

test "Window public focus cancellation can outlive its window and cannot target a foreign registry" {
    const State = struct {
        drops: *usize,
        pub fn call(_: *@This(), _: *Window, _: *App) void {
            unreachable;
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    var drops: usize = 0;
    var sub = Subscription{};
    defer sub.deinit();
    {
        var f: Fixture = undefined;
        try f.init(size, 1);
        defer f.deinit();
        const w = f.window;
        var other = try focus.FocusRegistry.init(a, t.io);
        defer other.deinit();
        var h = try w.app.focusHandle();
        defer h.deinit();
        var foreign = try other.allocate();
        defer foreign.deinit();
        try t.expectEqual(h.id, foreign.id);
        try t.expectError(error.ForeignFocusHandle, w.onFocusIn(&foreign, State{ .drops = &drops }));
        try t.expectError(error.ForeignFocusHandle, w.dispatchActionIn(&foreign, .noAction()));
        try t.expectError(error.ForeignFocusHandle, foreign.dispatchAction(.noAction(), w));
        try w.focus(&h, w.app);
        try t.expect(!w.containsFocused(&foreign) and !w.withinFocused(&foreign));
        try t.expect(!foreign.isFocused(w) and !foreign.containsFocused(w, w.app));
        try t.expectError(error.ForeignFocusHandle, foreign.focus(w));
        sub = try w.onFocus(&h, State{ .drops = &drops });
        // A listener registered in this update is invisible until it ends.
        _ = try w.draw((try d.div(Window, a)).id("target").sizeFull().trackFocus(&h));
        try t.expect(h.isRendered(w) and !foreign.isRendered(w));
        try t.expect(!h.contains(foreign, w));
    }
    try t.expectEqual(0, drops);
    sub.deinit();
    try t.expectEqual(1, drops);
}

test "Window public randomized capture, bubble, stop, prevent and repaint match an ordered model" {
    const Trace = struct {
        count: usize = 0,
        stop: usize = 0,
        prevent: usize = 0,
        calls: usize = 0,
        drops: usize = 0,
        actual: [16]u8 = undefined,

        const Self = @This();
        const Entry = struct {
            state: *Self,
            index: u8,
            pub fn call(self: *@This(), _: *const input.MouseDownEvent, phase: Phase, w: *Window, cx: *App) void {
                const s = self.state;
                s.actual[s.calls] = if (phase.isCapture()) self.index else self.index | 0x80;
                if (s.calls == s.stop) cx.stopPropagation();
                if (s.calls == s.prevent) w.preventDefault();
                s.calls += 1;
            }
            pub fn deinit(self: *@This()) void {
                self.state.drops += 1;
            }
        };
        pub fn call(self: *@This(), _: Bounds, _: void, w: *Window, _: *App) !void {
            for (0..self.count) |i| try w.onMouseEvent(input.MouseDownEvent, Entry{ .state = self, .index = @intCast(i) });
        }
    };
    var prng = std.Random.DefaultPrng.init(0x8033604e);
    const random = prng.random();
    var log = Trace{};
    var f: Fixture = undefined;
    try f.init(size, 1);
    defer f.deinit();
    const w = f.window;
    var registered: usize = 0;
    for (0..128) |_| {
        log.calls = 0;
        log.count = random.intRangeAtMost(usize, 0, 8);
        log.stop = random.intRangeAtMost(usize, 0, 2 * log.count + 1);
        log.prevent = random.intRangeAtMost(usize, 0, 2 * log.count + 1);
        _ = try w.draw(try canvas(Window, a, prepare, &log));
        try t.expectEqual(registered, log.drops);
        registered += log.count;
        const result = try w.dispatchEvent(&.{ .mouse_down = .{} });
        const visits = @min(log.stop + 1, log.count * 2);
        try t.expectEqual(visits, log.calls);
        for (0..visits) |i| {
            const expected = if (i < log.count) i else 0x80 | (log.count * 2 - i - 1);
            try t.expectEqual(expected, log.actual[i]);
        }
        try t.expectEqual(log.stop >= log.count * 2, result.propagate);
        try t.expectEqual(log.prevent < visits, result.default_prevented);
        try t.expect(w.app.active_propagation == null);
    }
    _ = try w.draw(Window.E.Empty{});
    try t.expectEqual(registered, log.drops);
}

test "Window public every failed focus and mouse registration leaves ownership with its caller" {
    const text = @import("../../text_system.zig");
    const Probe = struct {
        allocator: *t.FailingAllocator,
        offset: usize,
        success: bool = false,
        drops: usize = 0,
        const Self = @This();
        const Owned = struct {
            probe: *Self,
            pub fn call(_: *@This(), _: *Window, _: *App) void {
                unreachable;
            }
            pub fn deinit(self: *@This()) void {
                self.probe.drops += 1;
            }
        };
        const Mouse = struct {
            probe: *Self,
            pub fn call(_: *@This(), _: *const input.MouseDownEvent, _: Phase, _: *Window, _: *App) void {
                unreachable;
            }
            pub fn deinit(self: *@This()) void {
                self.probe.drops += 1;
            }
        };
        pub fn call(self: *@This(), _: Bounds, _: void, w: *Window, _: *App) !void {
            self.allocator.fail_index = self.allocator.alloc_index + self.offset;
            defer self.allocator.fail_index = std.math.maxInt(usize);
            w.onMouseEvent(input.MouseDownEvent, Mouse{ .probe = self }) catch |err| {
                try t.expectEqual(error.OutOfMemory, err);
                return;
            };
            self.success = true;
        }
    };
    inline for (.{ true, false }) |mouse| {
        for (0..12) |offset| {
            var failing = t.FailingAllocator.init(a, .{});
            var probe = Probe{ .allocator = &failing, .offset = offset };
            {
                const alloc = failing.allocator();
                var cx = try App.init(alloc, t.io);
                defer cx.deinit();
                var fonts = text.NoopTextSystem.init();
                var system = try text.TextSystem.init(alloc, t.io, .init(&fonts));
                defer system.deinit();
                const w = try Window.create(&cx, &system, .{ .viewport = size });
                defer w.destroy();
                if (mouse) {
                    _ = try w.draw(try canvas(Window, alloc, prepare, &probe));
                } else {
                    var h = try cx.focusHandle();
                    defer h.deinit();
                    failing.fail_index = failing.alloc_index + offset;
                    defer failing.fail_index = std.math.maxInt(usize);
                    if (w.onFocusIn(&h, Probe.Owned{ .probe = &probe })) |value| {
                        var sub = value;
                        sub.deinit();
                        probe.success = true;
                    } else |err| try t.expectEqual(error.OutOfMemory, err);
                }
            }
            try t.expectEqual(@as(usize, @intFromBool(probe.success)), probe.drops);
            if (probe.success) {
                try t.expect(offset >= 3);
                break;
            }
        } else return error.RegistrationNeverSucceeded;
    }
}

test "Window public dirty host refreshes key listeners without consuming the next display tick" {
    const State = struct {
        generation: usize = 0,
        observed: usize = 0,
        ticks: usize = 0,
        handle: ?focus.FocusHandle = null,
        const Self = @This();
        const Register = struct {
            state: *Self,
            pub fn call(self: *@This(), _: Bounds, w: *Window, cx: *App) !void {
                try w.setFocusHandle(&self.state.handle.?, cx);
            }
        };
        const View = struct {
            state: *Self,
            pub fn render(self: *@This(), _: *Window, _: *app.Context(@This())) !@import("../../canvas.zig").Canvas(Window, void) {
                self.state.generation += 1;
                return canvas(Window, a, Register{ .state = self.state }, Paint{ .state = self.state, .generation = self.state.generation });
            }
        };
        const Paint = struct {
            state: *Self,
            generation: usize,
            pub fn call(self: *@This(), _: Bounds, _: void, w: *Window, _: *App) !void {
                try w.onKeyEvent(input.KeyDownEvent, Key{ .paint = self.* });
            }
        };
        const Key = struct {
            paint: Paint,
            pub fn call(self: *@This(), e: *const input.KeyDownEvent, phase: Phase, w: *Window, cx: *App) !void {
                if (!phase.isBubble()) return;
                self.paint.state.observed = self.paint.generation;
                cx.stopPropagation();
                if (std.mem.eql(u8, e.keystroke.key, "escape")) try w.windowHandle().?.close(cx);
            }
        };
        const Build = struct {
            state: *Self,
            pub fn call(self: *const @This(), w: *Window, cx: *app.Context(View)) !View {
                self.state.handle = try cx.app.focusHandle();
                try self.state.handle.?.focus(w);
                return .{ .state = self.state };
            }
        };
        pub fn call(self: *@This(), _: *Window, _: *App) void {
            self.ticks += 1;
        }
    };
    var state = State{};
    var session = try tests.TestAppContext.single(a, t.io);
    defer session.deinit();
    defer if (state.handle) |*handle| handle.deinit();
    const h = try session.openWindow(size, &State.Build{ .state = &state });
    var native = session.platform().window(h.id).?;
    defer native.deinit();
    const rt = session.state.application.runtime;
    const w = rt.lookup(h.id).?.window;
    const painted = state.generation;
    try w.onNextFrame(&state);
    w.refresh();
    try t.expect(native.simulateInput(.{ .key_down = .{ .keystroke = .{ .key = "x" } } }));
    try t.expect(state.observed > painted);
    try t.expectEqual(state.generation, state.observed);
    try t.expectEqual(0, state.ticks);
    native.forceFrame();
    try t.expectEqual(1, state.ticks);
    try t.expect(native.simulateInput(.{ .key_down = .{ .keystroke = .{ .key = "escape" } } }));
    try t.expect(rt.lookup(h.id) == null);
    try session.check();
}

test "Window public DebugBelow scopes nest, unwind on paint failure and preserve caller globals" {
    if (@import("builtin").mode != .debug) return;
    const Marker = @import("../../window.zig").DebugBelow;
    const Body = struct {
        fn fail(_: Bounds, _: void, w: *Window, cx: *App) !void {
            try t.expectEqual(2, w.state.debug_depth);
            try t.expect(cx.hasGlobal(Marker));
            return error.PaintFailed;
        }
        fn tree() !d.Div(Window) {
            var inner = try canvas(Window, a, prepare, fail);
            inner.style().debug_below = true;
            return (try d.div(Window, a)).debugBelow().sizeFull().child(inner);
        }
    };
    var f: Fixture = undefined;
    try f.init(size, 1);
    defer f.deinit();
    const w = f.window;
    for ([_]bool{ false, true }) |installed| {
        if (installed) try w.app.setGlobal(Marker{});
        try t.expectError(error.PaintFailed, w.draw(try Body.tree()));
        try t.expectEqual(installed, w.app.hasGlobal(Marker));
        try t.expectEqual(0, w.state.debug_depth);
        _ = try w.draw(Window.E.Empty{});
        try w.app.checkEffects();
    }
}

test "Window public nested dispatch restores propagation, prevention and callback failures" {
    const Log = struct {
        inner: usize = 0,
        outer: usize = 0,
        pub fn call(self: *@This(), event: anytype, phase: Phase, w: *Window, cx: *App) anyerror!void {
            if (@TypeOf(event) == *const input.MouseMoveEvent) {
                self.inner += 1;
                try t.expect(cx.isPropagating() and !w.defaultPrevented());
                if (phase.isBubble()) return error.InnerFailure;
                return;
            }
            self.outer += 1;
            try t.expect(phase.isCapture());
            cx.stopPropagation();
            w.preventDefault();
            try t.expectError(error.InnerFailure, w.simulateMouseMove(.init(px(9), px(7))));
            try t.expect(!cx.isPropagating() and w.defaultPrevented());
        }
        const Paint = struct {
            log: *ThisLog,
            pub fn call(self: *@This(), _: Bounds, _: void, w: *Window, _: *App) !void {
                try w.onMouseEvent(input.MouseMoveEvent, self.log);
                try w.onMouseEvent(input.MouseDownEvent, self.log);
            }
        };
        const ThisLog = @This();
    };
    var f: Fixture = undefined;
    try f.init(size, 1);
    defer f.deinit();
    const w = f.window;
    var log = Log{};
    _ = try w.draw(try canvas(Window, a, prepare, Log.Paint{ .log = &log }));
    const result = try w.dispatchEvent(&.{ .mouse_down = .{} });
    try t.expect(!result.propagate and result.default_prevented);
    try t.expectEqual(2, log.inner);
    try t.expectEqual(1, log.outer);
    try t.expect(w.app.active_propagation == null);
    const next = try w.dispatchEvent(&.{ .mouse_up = .{} });
    try t.expect(next.propagate and !next.default_prevented);
    try w.app.checkEffects();
}

test "Window public dropped focus waits for the host lease and restores a surviving ancestor" {
    const Log = struct {
        parent_id: focus.FocusId,
        retired: focus.FocusId,
        lost: usize = 0,
        left: usize = 0,
        const Self = @This();
        const Leaf = struct {
            handle: *const focus.FocusHandle,
            pub fn call(self: *@This(), _: Bounds, w: *Window, cx: *App) !void {
                // Record only the ID. A tab stop would retain the handle.
                try w.setFocusHandle(self.handle, cx);
            }
            fn paint(_: Bounds, _: void, _: *Window, _: *App) void {}
        };
        const Restore = struct {
            log: *Self,
            pub fn call(self: *@This(), w: *Window, _: *App) !void {
                self.log.lost += 1;
                var target = w.focusLostRestoreTarget() orelse return error.NoRestoreTarget;
                defer target.deinit();
                try t.expectEqual(self.log.parent_id, target.id);
                try target.focus(w);
            }
        };
        pub fn call(self: *@This(), out: *const focus.FocusOutEvent, w: *Window, _: *App) !void {
            self.left += 1;
            try t.expectEqual(1, self.lost);
            try t.expectEqual(self.retired, out.blurred.id);
            try t.expect(out.blurred.upgrade() == null);
            try t.expect(w.focusLostRestoreTarget() == null);
        }
    };
    var session = try tests.TestAppContext.single(a, t.io);
    defer session.deinit();
    var visual = try session.addEmptyWindow();
    defer visual.deinit();
    try session.platform().setActiveWindow(visual.window.id);
    try session.runUntilParked();
    const host = session.state.application.runtime.lookup(visual.window.id).?;
    const w = host.window;
    const cx = w.app;
    var parent = try cx.focusHandle();
    defer parent.deinit();
    var leaf = try cx.focusHandle();
    var live = true;
    defer if (live) leaf.deinit();
    var log = Log{ .parent_id = parent.id, .retired = leaf.id };
    var lost = try w.onFocusLost(Log.Restore{ .log = &log });
    defer lost.deinit();
    var out = try w.onFocusOut(&parent, &log);
    defer out.deinit();
    try cx.flush();
    try leaf.focus(w);
    const child = try canvas(Window, a, Log.Leaf{ .handle = &leaf }, Log.Leaf.paint);
    _ = try w.draw((try d.div(Window, a)).id("parent").sizeFull().trackFocus(&parent).child(child));
    try t.expect(w.hasFocus() and parent.containsFocused(w, cx));
    {
        host.busy = true;
        defer host.leave();
        leaf.deinit();
        live = false;
        try cx.flush();
        try t.expect(host.check_focus_on_leave);
        try t.expectEqual(log.retired, w.focusedId().?);
        try t.expect(w.focused() == null);
    }
    try t.expect(w.focusedId() == null);
    var replacement = try cx.focusHandle();
    defer replacement.deinit();
    try t.expect(replacement.id != log.retired and !replacement.isRendered(w));
    _ = try w.draw((try d.div(Window, a)).id("parent").sizeFull().trackFocus(&parent));
    try t.expectEqual(1, log.lost);
    try t.expectEqual(1, log.left);
    try t.expect(parent.isFocused(w));
    try session.check();
}

test "Window public pending chord timeout resumes on owner release with only its remaining delay" {
    const Short = actions.UnitAction("public::Short");
    const Log = struct {
        calls: usize = 0,
        pub fn call(self: *@This(), _: *const Short, _: *App) void {
            self.calls += 1;
        }
    };
    var log = Log{};
    var session = try tests.TestAppContext.single(a, t.io);
    defer session.deinit();
    var visual = try session.addEmptyWindow();
    defer visual.deinit();
    const w = session.state.application.runtime.lookup(visual.window.id).?.window;
    const cx = w.app;
    try cx.onAction(Short, &log);
    var short = try maps.KeyBinding.init(a, "ctrl-k", actions.Action.unit("public::Short"), null);
    defer short.deinit(a);
    var long = try maps.KeyBinding.init(a, "ctrl-k ctrl-s", actions.Action.unit("public::Long"), null);
    defer long.deinit(a);
    try cx.bindKeys(&.{ short, long });
    var other = try cx.create(@as(u32, 1));
    defer other.deinit();
    var key = try @import("../../keystroke.zig").Keystroke.parse(a, "ctrl-k");
    defer key.deinit(a);
    try t.expect(!try w.setPendingInputTimeoutPaused(other.entityId(), true));
    try t.expect(!try w.setPendingInputTimeoutPausedFor(&other, true));
    try t.expect(try w.dispatchKeystroke(key));
    try t.expect(w.hasPendingKeystrokes());
    try session.advanceClock(.fromMilliseconds(250));
    {
        var owner = try cx.create(@as(u32, 2));
        defer owner.deinit();
        try t.expect(try w.setPendingInputTimeoutPaused(&owner, true));
        try t.expect(!try w.setPendingInputTimeoutPausedFor(&other, false));
        try session.advanceClock(.fromSeconds(2));
        try t.expect(w.pendingInput().?.timeout.?.isPaused());
        try t.expectEqual(0, log.calls);
    }
    try cx.flush();
    try t.expect(!w.pendingInput().?.timeout.?.isPaused());
    try session.advanceClock(.fromMilliseconds(749));
    try t.expectEqual(0, log.calls);
    try session.advanceClock(.fromMilliseconds(1));
    try t.expectEqual(1, log.calls);
    try t.expect(!w.hasPendingKeystrokes());
    try session.check();
}

test "Window public Div drag resolves external payload in the surviving destination window" {
    const Resolve = struct {
        expected: *Window,
        calls: usize = 0,

        fn preview(_: *const u32, _: g.Point(g.Pixels), _: *Window, _: *App) d.DragVisual {
            return .{};
        }
        pub fn call(self: *@This(), value: *const u32, w: *Window, cx: *App) !?input.ExternalDragPayload {
            try t.expect(w == self.expected and w.app == cx);
            try t.expectEqual(42, value.*);
            self.calls += 1;
            return null;
        }
    };
    var session = try tests.TestAppContext.single(a, t.io);
    defer session.deinit();
    var first = try session.addEmptyWindow();
    defer first.deinit();
    var second = try session.addEmptyWindow();
    defer second.deinit();
    const rt = session.state.application.runtime;
    const source = rt.lookup(first.window.id).?.window;
    const destination = rt.lookup(second.window.id).?.window;
    var resolve = Resolve{ .expected = destination };
    _ = try source.draw((try d.div(Window, a)).id("drag").sizeFull()
        .onDrag(@as(u32, 42), Resolve.preview).externalDragPayload(u32, &resolve));
    _ = try source.dispatchEvent(&.{ .mouse_down = .{ .position = .init(px(8), px(8)) } });
    _ = try source.dispatchEvent(&.{ .mouse_move = .{ .position = .init(px(40), px(8)), .pressed_button = .left } });
    try t.expect(destination.hasActiveDrag());
    try first.window.close(destination.app);
    try t.expect(rt.lookup(first.window.id) == null);
    const outside: input.PlatformInput = .{ .mouse_move = .{ .position = .init(px(-1), px(8)), .pressed_button = .left } };
    _ = try destination.dispatchEvent(&outside);
    _ = try destination.dispatchEvent(&outside);
    try t.expectEqual(1, resolve.calls);
    try t.expect(destination.stopActiveDrag());
    try session.check();
}

test "Window public a deferred close at the end of a direct draw invalidates the scene borrow" {
    const Close = struct {
        fn run(w: *Window, cx: *App) !void {
            try w.windowHandle().?.close(cx);
        }
    };
    var session = try tests.TestAppContext.single(a, t.io);
    defer session.deinit();
    var visual = try session.addEmptyWindow();
    defer visual.deinit();
    const rt = session.state.application.runtime;
    const w = rt.lookup(visual.window.id).?.window;
    try w.deferCallback(Close.run);
    try t.expectError(error.WindowClosed, w.draw(Window.E.Empty{}));
    try t.expect(rt.lookup(visual.window.id) == null);
    try session.check();
}

test "Window public typed pointer routing filters pressure, pinch, back, exit and file events" {
    const Log = struct {
        trace: [10]u8 = undefined,
        used: usize = 0,
        const Self = @This();
        const Paint = struct {
            log: *Self,
            pub fn call(self: *@This(), _: Bounds, _: void, w: *Window, _: *App) !void {
                inline for (@typeInfo(input.MouseEvent).@"union".field_names) |name| {
                    const E = std.meta.Child(@FieldType(input.MouseEvent, name));
                    try w.onMouseEvent(E, self.log);
                }
            }
        };
        pub fn call(self: *@This(), event: anytype, phase: Phase, w: *Window, _: *App) !void {
            const code: u8 = switch (@TypeOf(event)) {
                *const input.MousePressureEvent => blk: {
                    try t.expectEqual(0.5, event.pressure);
                    break :blk 'p';
                },
                *const input.PinchEvent => blk: {
                    try t.expectEqual(event.position, w.mousePosition());
                    break :blk 'z';
                },
                *const input.BackGestureEvent => blk: {
                    try t.expectEqual(event.start_position, w.mousePosition());
                    break :blk 'b';
                },
                *const input.MouseExitEvent => 'x',
                *const input.FileDropEvent => blk: {
                    try t.expect(event.* == .ended);
                    break :blk 'f';
                },
                else => return error.UnexpectedPointerEvent,
            };
            try t.expect(self.used < self.trace.len);
            self.trace[self.used] = if (phase.isCapture()) code else std.ascii.toUpper(code);
            self.used += 1;
        }
    };
    var f: Fixture = undefined;
    try f.init(size, 1);
    defer f.deinit();
    const w = f.window;
    var log = Log{};
    _ = try w.draw(try canvas(Window, a, prepare, Log.Paint{ .log = &log }));
    _ = try w.dispatchEvent(&.{ .mouse_pressure = .{ .pressure = 0.5 } });
    _ = try w.dispatchEvent(&.{ .pinch = .{ .position = .init(px(6), px(8)) } });
    _ = try w.dispatchEvent(&.{ .back_gesture = .{ .start_position = .init(px(4), px(12)) } });
    _ = try w.dispatchEvent(&.{ .mouse_exited = .{} });
    _ = try w.dispatchEvent(&.{ .file_drop = .ended });
    try t.expectEqualStrings("pPzZbBxXfF", log.trace[0..log.used]);
    try w.app.checkEffects();
}

test "Window public empty fills preserve child painting, borders and independent shadows" {
    const c = @import("../../color.zig");
    const Shadow = @import("../../style.zig").BoxShadow;
    var f: Fixture = undefined;
    try f.init(size, 1);
    defer f.deinit();
    const w = f.window;
    for ([_]bool{ false, true }) |transparent| {
        var container = (try d.div(Window, a)).sizeFull().border1().borderColor(c.red());
        if (transparent) container = container.bg(c.transparentWhite());
        const scene = try w.draw(container.child((try d.div(Window, a)).size(px(24)).bg(c.blue())));
        // A square border is split into four clipped strips around the child.
        try t.expectEqual(5, scene.quads.items.len);
        var red: usize = 0;
        var blue: usize = 0;
        for (scene.quads.items) |q| {
            if (q.background.solid.eql(c.red())) red += 1;
            if (q.background.solid.eql(c.blue())) blue += 1;
        }
        try t.expectEqual(4, red);
        try t.expectEqual(1, blue);
    }
    const shadows = [_]Shadow{
        .{ .color = c.red(), .offset = .{}, .blur_radius = px(2) },
        .{ .color = c.blue(), .offset = .{}, .blur_radius = px(3), .inset = true },
    };
    const scene = try w.draw((try d.div(Window, a)).sizeFull().rounded(px(10)).shadow(&shadows));
    try t.expectEqual(2, scene.shadows.items.len);
    try t.expectEqual(0, scene.quads.items.len);
}
