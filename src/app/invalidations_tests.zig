//! Headless regressions for gpui app.rs notify and window.rs frame demand.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const app = @import("../app.zig");
const App = app.App;
const gp = @import("../application.zig");
const Window = @import("../window.zig").Window;
const e = @import("../entity.zig");
const p = @import("../platform.zig");
const context = @import("../test_context.zig");
const Test = context.TestAppContext;
const Empty = context.Empty;

test "app invalidation drawing records a view without a wake or notification" {
    const Root = struct {
        const Self = @This();
        draws: usize = 0,
        recorded: bool = false,
        fn build(_: *Window, _: *app.Context(Self)) Self {
            return .{};
        }
        pub fn render(self: *Self, w: *Window, cx: *app.Context(Self)) Empty {
            self.draws += 1;
            if (self.draws == 2) {
                w.refresh();
                cx.notify();
            } else if (self.draws == 3) self.recorded = w.isViewDirty(cx.entityId());
            return .{};
        }
    };
    const Watch = struct {
        calls: usize = 0,
        pub fn call(self: *@This(), _: *const e.Entity(Root), _: *App) void {
            self.calls += 1;
        }
    };
    var session = try Test.single(a, t.io);
    defer session.deinit();
    const cx = session.state.application.runtime.appContext();
    const handle = try session.addWindow(Root.build);
    const host = try handle.erase().resolve(cx);
    const w = host.window;
    var root = try handle.entity(cx);
    defer root.deinit();
    var watch: Watch = .{};
    var subscription = try cx.observe(&root, &watch);
    defer subscription.deinit();
    try cx.flush();
    var native = session.platform().expectWindow(handle.id);
    defer native.deinit();
    try t.expect(native.simulateScheduledFrame());
    try t.expect(w.invalidator.tracked.contains(root.entityId()));
    w.refresh();
    const wakes = native.frameWakeCount();
    const before = w.update_count;
    try t.expect(native.simulateScheduledFrame());
    try t.expectEqual(2, root.read(cx).draws);
    try t.expectEqual(0, watch.calls);
    try t.expectEqual(before + 1, w.update_count);
    try t.expectEqual(wakes, native.frameWakeCount());
    try t.expect(!w.dirty and !w.refreshing);
    try t.expect(w.invalidated_during_draw.contains(root.entityId()));
    try host.draw(false);
    try t.expect(root.read(cx).recorded);
    try t.expectEqual(0, w.invalidated_during_draw.count());
    try t.expect(host.pacer.needs_present);
    try t.expect(native.frameScheduled() and native.frameWakeCount() > wakes);
    cx.notify(root.entityId());
    try cx.flush();
    try t.expectEqual(1, watch.calls);
    try t.expect(w.dirty);
}

test "app invalidation multiple mounted readers coalesce once whenever at least one is idle" {
    const Watch = struct {
        calls: usize = 0,
        pub fn call(self: *@This(), _: *const e.Entity(u32), _: *App) void {
            self.calls += 1;
        }
    };
    var session = try Test.single(a, t.io);
    defer session.deinit();
    const cx = session.state.application.runtime.appContext();
    var left = try session.addEmptyWindow();
    defer left.deinit();
    var right = try session.addEmptyWindow();
    defer right.deinit();
    const first = (try left.windowHandle().resolve(cx)).window;
    const second = (try right.windowHandle().resolve(cx)).window;
    var item = try cx.create(@as(u32, 42));
    defer item.deinit();
    var watch: Watch = .{};
    var sub = try cx.observe(&item, &watch);
    defer sub.deinit();
    try cx.flush();
    const id = item.entityId();
    for ([_]*Window{ first, second }) |w| {
        var set: e.EntitySet = .empty;
        defer set.deinit(a);
        try set.put(a, id, {});
        try cx.window_dependencies.replace(a, &w.invalidator, &set);
    }
    inline for (.{ Window.DrawPhase.layout, Window.DrawPhase.prepaint, Window.DrawPhase.paint, Window.DrawPhase.publishing }, 0..) |phase, i| {
        first.phase = phase;
        defer first.phase = .idle;
        second.phase = phase;
        defer second.phase = .idle;
        cx.notify(id);
        try cx.flush();
        try t.expectEqual(i, watch.calls);
        try t.expect(first.invalidated_during_draw.contains(id));
        try t.expect(second.invalidated_during_draw.contains(id));
        second.phase = .idle;
        cx.notify(id);
        cx.notify(id);
        try cx.flush();
        try t.expectEqual(i + 1, watch.calls);
        try t.expect(!first.dirty and second.dirty);
    }
}

test "app invalidation callback-only demand wakes the host and animation requests notify on the next frame" {
    const Job = struct {
        calls: usize = 0,
        pub fn call(self: *@This(), w: *Window, _: *App) !void {
            self.calls += 1;
            if (self.calls == 1) try w.onNextFrame(self);
        }
    };
    var session = try Test.single(a, t.io);
    defer session.deinit();
    var visual = try session.addEmptyWindow();
    defer visual.deinit();
    const cx = session.state.application.runtime.appContext();
    const host = try visual.windowHandle().resolve(cx);
    const w = host.window;
    var native = session.platform().expectWindow(host.id);
    defer native.deinit();
    try t.expect(native.frameWakeCount() > 0);
    try t.expect(native.simulateScheduledFrame());
    try t.expect(native.simulateScheduledFrame());
    try t.expect(!native.frameScheduled());
    const draws = native.drawCount();
    const wakes = native.frameWakeCount();
    var job: Job = .{};
    try w.onNextFrame(&job);
    try t.expect(!w.dirty and native.frameWakeCount() > wakes);
    try t.expect(native.simulateScheduledFrame());
    try t.expectEqual(1, job.calls);
    try t.expect(native.simulateScheduledFrame());
    try t.expectEqual(2, job.calls);
    try t.expectEqual(draws, native.drawCount());
    try t.expect(!native.frameScheduled());
    w.requestAnimationFrame();
    try t.expect(!w.dirty and native.frameScheduled());
    try t.expect(native.simulateScheduledFrame());
    try t.expectEqual(draws + 1, native.drawCount());
    try cx.checkEffects();
}

test "app invalidation focus redirection during publication requests one follow-up" {
    const focus = @import("../focus.zig");
    const ts = @import("../text_system.zig");
    const div = @import("../div.zig").div;
    const px = @import("../geometry.zig").px;
    const Redirect = struct {
        fn call(raw: ?*anyopaque, state: *focus.WindowFocus) void {
            const next: *focus.FocusHandle = @ptrCast(@alignCast(raw.?));
            state.focus(next.*);
        }
    };
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(a, t.io, .init(&fonts));
    defer system.deinit();
    const w = try Window.create(&cx, &system, .{ .viewport = .init(px(100), px(60)) });
    defer w.destroy();
    var first = try cx.focusHandle();
    defer first.deinit();
    var next = try cx.focusHandle();
    defer next.deinit();
    var sub = try w.focus_state.onFocusIn(first, &next, Redirect.call);
    defer sub.deinit();
    w.focus_state.activatePending();
    try w.focus(&first, &cx);
    const before = w.update_count;
    _ = try w.draw((try div(Window, a)).id("one").trackFocus(&first).sizeFull());
    try t.expectEqual(next.id, w.focusedId().?);
    try t.expectEqual(before + 1, w.update_count);
    try t.expect(w.dirty and w.refreshing);
    _ = try w.draw((try div(Window, a)).id("two").trackFocus(&next).sizeFull());
    try t.expect(!w.dirty and !w.refreshing);
}

test "app invalidation native power replacement, reentry, teardown and polling fallback" {
    const Mode = p.types.PowerMode;
    const Power = struct {
        var slot: p.Slot(p.VoidCallback) = .{};
        var mode: Mode = .balanced;
        calls: usize = 0,

        fn read(_: *anyopaque, _: std.meta.ArgsTuple(fn () Mode)) Mode {
            return mode;
        }
        fn install(_: *anyopaque, args: std.meta.ArgsTuple(fn (p.VoidCallback) void)) void {
            slot.replace(args[0]);
        }
        fn inside(cx: *App) !void {
            mode = .low_power;
            _ = slot.invoke(.{});
            _ = slot.invoke(.{});
            try t.expectEqual(.balanced, cx.powerMode());
        }
        pub fn call(self: *@This(), cx: *App) !void {
            self.calls += 1;
            try t.expectEqual(mode, cx.powerMode());
        }
    };
    defer Power.slot.deinit();
    var runtime = try @import("../scheduler.zig").TestRuntime.init(a, t.io, .{});
    defer runtime.deinit();
    const fg = @import("../executor.zig").ForegroundExecutor.fromLocal(runtime.scheduler().foreground());
    defer fg.deinit();
    var backend = try @import("../test_platform.zig").TestPlatform.init(a, fg);
    defer backend.deinit();
    var platform = backend.platform();
    var methods = platform.impl.methods.*;
    methods.powerMode = Power.read;
    methods.onPowerModeChange = Power.install;
    platform.impl.methods = &methods;
    var probe: Power = .{};
    {
        var application = try gp.Application.init(a, t.io, platform);
        defer application.deinit();
        const cx = application.runtime.appContext();
        var sub = try cx.onPowerModeChange(&probe);
        defer sub.deinit();
        try application.update(Power.inside);
        try t.expectEqual(1, probe.calls);
        try t.expectEqual(.low_power, cx.powerMode());
        Power.mode = .high_power;
        _ = Power.slot.invoke(.{});
        try t.expectEqual(2, probe.calls);
        try t.expectEqual(.high_power, cx.powerMode());
        try application.check();
    }
    try t.expect(Power.slot.value.?.release == null);
    _ = Power.slot.invoke(.{});
    try t.expectEqual(2, probe.calls);
    methods.onPowerModeChange = null;
    var application = try gp.Application.init(a, t.io, platform);
    defer application.deinit();
    Power.mode = .low_power;
    try t.expectEqual(.low_power, application.runtime.appContext().powerMode());
}

test "app invalidation native scheduling can remove and replace dependency readers" {
    const deps = @import("invalidations.zig");
    const Reader = struct {
        table: *deps.Dependencies,
        self: *deps.WindowInvalidator,
        added: *deps.WindowInvalidator,
        calls: [3]usize = @splat(0),
        fn from(raw: *anyopaque) *@This() {
            return @ptrCast(@alignCast(raw));
        }
        fn first(raw: *anyopaque, id: e.EntityId) void {
            const r = from(raw);
            r.calls[0] += 1;
            r.table.detach(a, r.self);
            subscribe(r.table, r.added, id) catch unreachable;
        }
        fn second(raw: *anyopaque, _: e.EntityId) void {
            from(raw).calls[1] += 1;
        }
        fn late(raw: *anyopaque, _: e.EntityId) void {
            from(raw).calls[2] += 1;
        }
        fn subscribe(table: *deps.Dependencies, target: *deps.WindowInvalidator, id: e.EntityId) !void {
            var set: e.EntitySet = .empty;
            defer set.deinit(a);
            try set.put(a, id, {});
            try table.replace(a, target, &set);
        }
    };
    var table: deps.Dependencies = .{};
    defer table.deinit(a);
    const id = e.EntityId.fromU64(1);
    var r: Reader = undefined;
    var first: deps.WindowInvalidator = .{ .context = &r, .invalidate = Reader.first };
    var second: deps.WindowInvalidator = .{ .context = &r, .invalidate = Reader.second };
    var late: deps.WindowInvalidator = .{ .context = &r, .invalidate = Reader.late };
    r = .{ .table = &table, .self = &first, .added = &late };
    defer table.detach(a, &first);
    defer table.detach(a, &second);
    defer table.detach(a, &late);
    try Reader.subscribe(&table, &first, id);
    try Reader.subscribe(&table, &second, id);
    table.notify(id);
    try t.expectEqual([3]usize{ 1, 1, 0 }, r.calls);
    table.notify(id);
    try t.expectEqual([3]usize{ 1, 2, 1 }, r.calls);
}

test "app invalidation shutdown destructors can inspect power after disabling native callbacks" {
    const Observer = struct {
        cx: *App,
        seen: *?p.types.PowerMode,
        pub fn call(_: *@This(), _: *App) void {}
        pub fn deinit(self: *@This()) void {
            self.seen.* = self.cx.powerMode();
        }
    };
    var seen: ?p.types.PowerMode = null;
    var expected: p.types.PowerMode = undefined;
    {
        var session = try Test.single(a, t.io);
        defer session.deinit();
        const cx = session.state.application.runtime.appContext();
        expected = cx.platform().powerMode();
        var sub = try cx.onPowerModeChange(Observer{ .cx = cx, .seen = &seen });
        sub.detach();
    }
    try t.expectEqual(expected, seen.?);
}
