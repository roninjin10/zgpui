const std = @import("std");
const t = std.testing;
const a = t.allocator;
const app = @import("../app.zig");
const App = app.App;
const Context = app.Context;
const Window = @import("../window.zig").Window;
const Session = @import("../test_context.zig").TestAppContext;
const f = @import("../focus.zig");
const entity = @import("../entity.zig");
const scheduler = @import("../scheduler.zig");
const Subscription = @import("../subscription.zig").Subscription;

test "app parity drag is shared across hosted windows and retained values outlive the app" {
    const Payload = struct {
        count: *usize,
        pub fn deinit(self: *@This()) void {
            self.count.* += 1;
        }
    };
    var releases: usize = 0;
    var held: @import("../window_pointer.zig").DragValue = undefined;
    {
        var session = try Session.single(a, t.io);
        defer session.deinit();
        const cx = session.state.application.runtime.appContext();
        var first = try session.addEmptyWindow();
        defer first.deinit();
        var second = try session.addEmptyWindow();
        defer second.deinit();
        const source = (try first.windowHandle().resolve(cx)).window;
        const target = (try second.windowHandle().resolve(cx)).window;
        try t.expect(source.pointer.dragState() == &cx.drag);
        try t.expect(target.pointer.dragState() == &cx.drag);
        try t.expect(source.pointer.hooks.window_id != target.pointer.hooks.window_id);
        source.pointer.startLocalDrag(try .init(a, Payload{ .count = &releases }));
        try t.expect(cx.hasActiveDrag() and target.pointer.hasActiveDrag());
        try t.expect(cx.setActiveDragCursorStyle(.closed_hand, target));
        try t.expectEqual(@import("../style.zig").CursorStyle.closed_hand, cx.activeDragCursorStyle().?);
        const borrowed = target.pointer.activeDragValue().?;
        try t.expect(borrowed.get(Payload).?.count == &releases);
        held = cx.activeDragValue().?.clone();
        try first.windowHandle().close(cx);
        try t.expect(target.pointer.activeDragValue().?.is(Payload));
        try t.expect(cx.stopActiveDrag(target));
        try t.expect(!target.pointer.hasActiveDrag());
        try t.expectEqual(0, releases);
        cx.startLocalDrag(try .init(a, Payload{ .count = &releases }));
    }
    try t.expectEqual(1, releases);
    try t.expect(held.get(Payload).?.count == &releases);
    held.deinit();
    try t.expectEqual(2, releases);
}

test "app parity hosted long press uses the foreground timer and cancels on close" {
    var session = try Session.single(a, t.io);
    defer session.deinit();
    const cx = session.state.application.runtime.appContext();
    var visual = try session.addEmptyWindow();
    defer visual.deinit();
    const host = try visual.windowHandle().resolve(cx);
    _ = try host.window.dispatchEvent(&.{ .touch = .{ .phase = .started } });
    try t.expect(host.press_timer != null);
    try session.scheduler().advanceClock(.fromMilliseconds(1500));
    try cx.checkEffects();
    try t.expect(host.press_timer == null);
    try t.expect(host.window.pointer.long_press_timer == null);
    _ = try host.window.dispatchEvent(&.{ .touch = .{ .phase = .cancelled } });
    _ = try host.window.dispatchEvent(&.{ .touch = .{ .phase = .started } });
    try t.expect(host.press_timer != null);
    try visual.windowHandle().close(cx);
    try session.scheduler().advanceClock(.fromMilliseconds(1500));
    try cx.checkEffects();
}

const State = struct {
    activation: usize = 0,
    bounds: usize = 0,
    hidden: bool = false,
    appearance: usize = 0,
    gained: usize = 0,
    entered: usize = 0,
    blurred: usize = 0,
    exited: ?f.FocusId = null,
    lost: usize = 0,
    actions: usize = 0,
    quit: usize = 0,
    restarted: usize = 0,

    fn activate(self: *State, _: *Window, _: *Context(State)) void {
        self.activation += 1;
    }
    fn resize(self: *State, _: *Window, _: *Context(State)) void {
        self.bounds += 1;
    }
    fn show(self: *State, value: @import("../platform_types.zig").WindowVisibility, _: *Window, _: *Context(State)) void {
        self.hidden = value == .hidden;
    }
    fn change(self: *State, _: *Window, _: *Context(State)) void {
        self.appearance += 1;
    }
    fn gain(self: *State, _: *Window, _: *Context(State)) void {
        self.gained += 1;
    }
    fn enter(self: *State, _: *Window, _: *Context(State)) void {
        self.entered += 1;
    }
    fn blur(self: *State, _: *Window, _: *Context(State)) void {
        self.blurred += 1;
    }
    fn leave(self: *State, out: *const f.FocusOutEvent, _: *Window, _: *Context(State)) void {
        self.exited = out.blurred.id;
    }
    fn lose(self: *State, _: *Window, _: *Context(State)) void {
        self.lost += 1;
    }
    fn handle(self: *State, _: *const @import("../action.zig").Action, phase: @import("../key_dispatch.zig").DispatchPhase, _: *Window, _: *Context(State)) void {
        if (phase == .bubble) self.actions += 1;
    }
    fn key(_: *State, _: *const @import("../window_keyboard.zig").KeystrokeEvent, _: *Window, _: *Context(State)) void {}
    fn pending(_: *State, _: *Window, _: *Context(State)) void {}
    fn restart(self: *State, _: *Context(State)) void {
        self.restarted += 1;
    }
    fn end(self: *State, _: *Context(State)) scheduler.Task(void) {
        self.quit += 1;
        return .ready({});
    }
};

const Install = struct {
    w: *Window,
    focus: *const f.FocusHandle,
    registrations: [15]Subscription = @splat(.{}),

    fn deinit(self: *Install) void {
        for (&self.registrations) |*registration| registration.deinit();
    }
    pub fn call(self: *Install, state: *State, context: *Context(State)) !void {
        const w = self.w;
        const id = self.focus;
        const items = &self.registrations;
        items[0] = try context.observeWindowActivation(w, State.activate);
        items[1] = try context.observeWindowBounds(w, State.resize);
        items[2] = try context.observeWindowVisibility(w, State.show);
        items[3] = try context.observeWindowAppearance(w, State.change);
        items[4] = try context.onFocus(id, w, State.gain);
        items[5] = try context.onFocusIn(id, w, State.enter);
        items[6] = try context.onBlur(id, w, State.blur);
        items[7] = try context.onFocusOut(id, w, State.leave);
        items[8] = try context.onFocusLost(w, State.lose);
        items[9] = try context.observeWindowDisplay(w, State.pending);
        items[10] = try context.observeButtonLayoutChanged(w, State.pending);
        items[11] = try context.observeKeystrokes(State.key);
        items[12] = try context.observePendingInput(w, State.pending);
        items[13] = try context.onAppRestart(State.restart);
        items[14] = try context.onAppQuit(State.end);
        try context.onAction(@import("../action.zig").Action.unit("hooks::Run").definition, w, State.handle);
        // Pending listeners must not run while their installer is leased.
        _ = try w.focus_state.dispatchFocusEvents(&.{}, true, &.{id.id}, true);
        try t.expectEqual(0, state.gained);
    }
};

test "app parity typed subscriptions use weak owners, deferred focus activation and live action phases" {
    var session = try Session.single(a, t.io);
    defer session.deinit();
    const cx = session.state.application.runtime.appContext();
    var visual = try session.addEmptyWindow();
    defer visual.deinit();
    const handle = visual.windowHandle();
    var native = session.platform().expectWindow(handle.id);
    defer native.deinit();
    const w = (try handle.resolve(cx)).window;
    var model = try cx.create(State{});
    defer model.deinit();
    var focus = try cx.focusHandle();
    defer focus.deinit();
    var install = Install{ .w = w, .focus = &focus };
    defer install.deinit();
    const tree = &w.rendered_frame.dispatch_tree;
    const root = try tree.pushNode();
    try model.update(cx, &install);
    tree.popNode();
    try tree.publish(root);
    try cx.checkEffects();
    _ = try w.keyboard.dispatchActionOnNode(root, .unit("hooks::Run"));
    try t.expectEqual(1, model.read(cx).actions);
    _ = try w.focus_state.dispatchFocusEvents(&.{}, true, &.{focus.id}, true);
    _ = try w.focus_state.dispatchFocusEvents(&.{focus.id}, true, &.{}, true);
    try cx.checkEffects();
    try t.expectEqual(1, model.read(cx).gained);
    try t.expectEqual(1, model.read(cx).entered);
    try t.expectEqual(1, model.read(cx).blurred);
    try t.expectEqual(focus.id, model.read(cx).exited.?);
    try t.expectEqual(1, model.read(cx).lost);
    native.simulateActiveStatusChange(false);
    try t.expectEqual(1, model.read(cx).activation);
    try t.expectEqual(1, model.read(cx).bounds);
    native.simulateResize(native.contentSize());
    try t.expectEqual(2, model.read(cx).bounds);
    native.simulateVisibilityChange(.hidden);
    native.simulateAppearanceChange(.dark);
    try t.expect(model.read(cx).hidden);
    try t.expectEqual(1, model.read(cx).appearance);
    var response = try session.platform().expectRestart();
    defer response.deinit();
    cx.restart();
    try t.expectEqual(1, model.read(cx).restarted);
    try session.shutdown();
    try t.expectEqual(1, model.read(cx).quit);
}

test "app parity release removes window dependencies before the typed observer runs" {
    const Probe = struct {
        called: bool = false,
        id: entity.EntityId,
        target: *Window,
        pub fn call(self: *@This(), data: *u32, w: *Window, cx: *App) !void {
            self.called = true;
            try t.expectEqual(42, data.*);
            try t.expect(self.target == w and !cx.isReadWithoutView(self.id));
            try t.expect(!w.invalidator.tracked.contains(self.id));
        }
    };
    var session = try Session.single(a, t.io);
    defer session.deinit();
    const cx = session.state.application.runtime.appContext();
    var visual = try session.addEmptyWindow();
    defer visual.deinit();
    const w = (try visual.windowHandle().resolve(cx)).window;
    var item = try cx.create(@as(u32, 42));
    var probe = Probe{ .id = item.entityId(), .target = w };
    var next: entity.EntitySet = .empty;
    defer next.deinit(a);
    try next.put(a, probe.id, {});
    try cx.window_dependencies.replace(a, &w.invalidator, &next);
    try t.expect(cx.isReadWithoutView(probe.id));
    var subscription = try cx.observeReleaseIn(&item, w, &probe);
    defer subscription.deinit();
    item.deinit();
    try cx.flush();
    try t.expect(probe.called);
}

test "app parity async factories, defaults and on-drop guards never pin the entity" {
    const Data = struct {
        value: usize = 5,
        fn add(self: *@This(), _: *Context(@This())) void {
            self.value += 1;
        }
        fn read(self: *const @This(), _: *const App) usize {
            return self.value;
        }
        fn start(_: *@This(), context: *Context(@This())) !scheduler.Task(bool) {
            return context.spawn(check);
        }
        fn check(owner: *const entity.WeakEntity(@This()), cx: *app.AsyncApp) bool {
            return owner.isUpgradable() and cx.isTest();
        }
        fn first(cx: *app.AsyncApp) !usize {
            return cx.readDefaultGlobal(@This(), read);
        }
    };
    var session = try Session.single(a, t.io);
    defer session.deinit();
    const cx = session.state.application.runtime.appContext();
    var async_app = cx.toAsync();
    defer async_app.deinit();
    var task = try async_app.spawnWithPriority(.high, Data.first);
    defer task.deinit();
    try session.scheduler().run();
    try t.expectEqual(5, task.poll(.noop).ready);
    try t.expect(try async_app.hasGlobal(Data));
    var item = try cx.create(Data{});
    var weak = item.downgrade();
    defer weak.deinit();
    var release = try async_app.onDrop(&weak, Data.add);
    release.deinit();
    release.deinit();
    try t.expectEqual(6, item.read(cx).value);
    const Drop = struct {
        guard: *@TypeOf(release),
        pub fn call(self: @This(), _: *const App) void {
            self.guard.deinit();
        }
    };
    var during_read = try async_app.onDrop(&weak, Data.add);
    try async_app.tryRead(Drop{ .guard = &during_read });
    try t.expectEqual(6, item.read(cx).value);
    try session.scheduler().run();
    try t.expectEqual(7, item.read(cx).value);
    var during_update = try async_app.onDrop(&weak, Data.add);
    try async_app.tryUpdate(Drop{ .guard = &during_update });
    try t.expectEqual(7, item.read(cx).value);
    try session.scheduler().run();
    try t.expectEqual(8, item.read(cx).value);
    var job = try item.update(cx, Data.start);
    defer job.deinit();
    item.deinit();
    try cx.flush();
    try session.scheduler().run();
    try t.expect(!job.poll(.noop).ready);
    try t.expect(!weak.isUpgradable());
}
