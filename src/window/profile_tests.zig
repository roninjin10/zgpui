//! End-to-end profiler cases. Zig rewrite under Apache-2.0 of the tests in
//! crates/gpui/src/window.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const gp = @import("../application.zig");
const app = @import("../app.zig");
const App = app.App;
const W = @import("../window.zig").Window;
const d = @import("../div.zig");
const g = @import("../geometry.zig");
const px = g.px;
const ts = @import("../text_system.zig");
const p = @import("../profiler.zig");
const j = p.journal;
const sim = @import("../test_platform.zig");
const scheduler = @import("../scheduler.zig");
const executor = @import("../executor.zig");
const events = @import("../interactive.zig");
const entity = @import("../entity.zig");
const Instant = p.Instant;
const Duration = std.Io.Duration;

const Clock = struct {
    at: Instant = .zero,
    pub fn now(self: *const Clock) Instant {
        return self.at;
    }
    pub fn suspendedTime(_: *const Clock) ?Duration {
        return null;
    }
    fn advance(self: *Clock, ms: i64) void {
        self.at = self.at.addDuration(.fromMilliseconds(ms));
    }
};

const View = struct {
    nested: ?*sim.TestPlatform = null,

    fn move(_: *const events.MouseMoveEvent, w: *W, cx: *App) void {
        cx.notify(w.root_view);
    }
    pub fn render(self: *View, w: *W, cx: *app.Context(View)) !d.Div(W) {
        if (self.nested) |platform| {
            self.nested = null;
            var native = platform.expectWindow(w.host.?.id);
            defer native.deinit();
            try t.expect(native.simulateFrameRequest(.{ .force_render = true }));
        }
        return (try d.div(W, cx.app.allocator)).sizeFull().onMouseMove(move);
    }
};

const Hosted = struct {
    rt: scheduler.TestRuntime,
    platform: sim.TestPlatform,
    application: gp.Application,
    native: sim.TestWindow,
    window: *W,
    collector: j.ForegroundJournalCollector,

    fn init(self: *Hosted, nested: bool) !void {
        self.rt = try scheduler.TestRuntime.init(a, t.io, .{});
        errdefer self.rt.deinit();
        const fg = executor.ForegroundExecutor.fromLocal(self.rt.scheduler().foreground());
        defer fg.deinit();
        self.platform = try .init(a, fg);
        errdefer self.platform.deinit();
        self.application = try .init(a, t.io, self.platform.platform());
        errdefer self.application.deinit();
        self.application.setQuitMode(.explicit);
        const cx = self.application.runtime.appContext();
        var stream = cx.foregroundJournal();
        defer stream.deinit();
        self.collector = stream.collector();
        errdefer self.collector.deinit();
        const Builder = struct {
            platform: ?*sim.TestPlatform,
            pub fn call(b: *const @This(), _: *W, context: *App) !entity.Entity(View) {
                return context.create(View{ .nested = b.platform });
            }
        };
        const builder = Builder{ .platform = if (nested) &self.platform else null };
        const handle = try cx.openWindow(.{ .inactive_frame_interval = .fromSeconds(3600) }, &builder);
        self.native = self.platform.expectWindow(handle.id);
        self.window = self.application.runtime.lookup(handle.id).?.window;
        try t.expectEqual(@backingInt(handle.id), self.window.window_profiler.window_id);
        self.native.simulateActiveStatusChange(false);
        try t.expect(self.native.simulateFrameRequest(.{ .require_presentation = true }));
        try self.application.check();
    }
    fn deinit(self: *Hosted) void {
        self.collector.deinit();
        self.native.deinit();
        self.application.deinit();
        self.platform.deinit();
        self.rt.deinit();
    }
    fn drain(self: *Hosted) !j.DrainedEntries {
        return self.collector.collectUnseen(a);
    }
    fn clear(self: *Hosted) !void {
        var batch = try self.drain();
        batch.deinit(a);
    }
    fn move(self: *Hosted, x: f32) void {
        _ = self.native.simulateInput(.{ .mouse_move = .{ .position = .init(px(x), px(8)) } });
    }
};

test "WindowProfile native and scheduled signals precede no-render boundaries" {
    var h: Hosted = undefined;
    try h.init(false);
    defer h.deinit();
    h.native.simulateActiveStatusChange(true);
    // Becoming active may invalidate focus styles. Service that draw before
    // testing presentation-only requests.
    try t.expect(h.native.simulateFrameRequest(.{}));
    try h.clear();
    const at = h.window.window_profiler.now();
    for ([_]?Instant{ at, at, null }, [_]bool{ false, true, false }) |signal, local| {
        try t.expect(h.native.simulateFrameRequest(.{ .signal_at = signal, .signal_source = if (local) .local_schedule else .native_callback, .require_presentation = true }));
        var batch = try h.drain();
        defer batch.deinit(a);
        var signals: usize = 0;
        var skips: usize = 0;
        for (batch.entries) |entry| switch (entry) {
            .platform_signal => |s| {
                try t.expectEqual(signal, s.signal_at);
                try t.expectEqual(h.window.window_profiler.window_id, s.window_id);
                try t.expectEqual(local, s.source == .local_schedule);
                if (signal) |when| try t.expect(s.handled_at.nanoseconds >= when.nanoseconds);
                signals += 1;
            },
            .boundary => |b| if (b == .frame_skipped) {
                try t.expectEqual(1, signals);
                try t.expectEqual(.no_render_needed, b.frame_skipped.reason);
                skips += 1;
            },
            else => {},
        };
        try t.expectEqual(1, skips);
    }
}

test "WindowProfile deferred native presentation retries exactly once without rebuilding" {
    var h: Hosted = undefined;
    try h.init(false);
    defer h.deinit();
    const w = h.window;
    const timer = &w.window_profiler;
    const before = w.generation;
    const submissions = h.native.drawCount();
    const dirty = timer.dirty_to_present_histogram.len();
    w.refresh();
    try h.clear();
    h.native.setNextDrawOutcome(.deferred);
    const at = timer.now();
    try t.expect(h.native.simulateFrameRequest(.{ .require_presentation = true, .signal_at = at }));
    try t.expectEqual(submissions + 1, h.native.drawCount());
    try t.expectEqual(before + 1, w.generation);
    try t.expectEqual(dirty, timer.dirty_to_present_histogram.len());
    try t.expectEqual(at, timer.pending_frame.?.signal_at.?);
    try t.expectEqual(w.refreshInterval(), timer.pending_frame.?.refresh_interval);
    var deferred = try h.drain();
    defer deferred.deinit(a);
    var count: usize = 0;
    for (deferred.entries) |entry| {
        if (entry == .presentation_deferred) count += 1;
        if (entry == .boundary) try t.expect(entry.boundary != .presented and entry.boundary != .frame_skipped);
    }
    try t.expectEqual(1, count);
    try t.expect(h.native.simulateFrameRequest(.{}));
    try t.expectEqual(submissions + 2, h.native.drawCount());
    try t.expectEqual(before + 1, w.generation);
    try t.expectEqual(null, timer.pending_frame);
    var snapshot = try w.frameDurationSnapshot(a);
    defer snapshot.deinit(a);
    try t.expectEqual(dirty + 1, snapshot.dirty_to_present_histogram.len());
    try t.expectEqual(before + 1, snapshot.draw_duration_histogram.len());
    try t.expectEqual(1, snapshot.by_refresh_interval.len);
    var retry = try h.drain();
    defer retry.deinit(a);
    count = 0;
    for (retry.entries) |entry| if (entry == .boundary) {
        try t.expect(entry.boundary != .frame_skipped);
        if (entry.boundary == .presented) count += 1;
    };
    try t.expectEqual(1, count);
    try t.expect(h.native.simulateFrameRequest(.{}));
    try t.expectEqual(submissions + 2, h.native.drawCount());
    try h.application.check();
}

test "WindowProfile throttling preserves demand and callbacks but excludes stalled input latency" {
    var h: Hosted = undefined;
    try h.init(false);
    defer h.deinit();
    const w = h.window;
    const before = w.generation;
    const dirty = w.window_profiler.dirty_to_present_histogram.len();
    const Job = struct {
        called: bool = false,
        pub fn call(self: *@This(), window: *W, _: *App) void {
            self.called = true;
            window.refresh();
        }
    };
    var job: Job = .{};
    try w.onNextFrame(&job);
    h.move(10);
    try t.expect(w.window_profiler.first_input_at != null);
    try h.clear();
    const wakes = h.native.frameWakeCount();
    try t.expect(h.native.simulateFrameRequest(.{}));
    try t.expect(h.native.frameScheduled() and h.native.frameWakeCount() > wakes);
    try t.expect(!job.called and w.dirty);
    try t.expectEqual(before, w.generation);
    var skipped = try h.drain();
    defer skipped.deinit(a);
    for (skipped.entries) |entry| {
        if (entry == .boundary and entry.boundary == .frame_skipped) {
            try t.expectEqual(.inactive_frame_rate_limit, entry.boundary.frame_skipped.reason);
            break;
        }
    } else return error.NoThrottleBoundary;
    h.move(20);
    try t.expect(h.native.simulateFrameRequest(.{ .require_presentation = true }));
    try t.expect(job.called);
    try t.expectEqual(before + 1, w.generation);
    try t.expectEqual(dirty, w.window_profiler.dirty_to_present_histogram.len());
    try t.expectEqual(0, w.window_profiler.input_latency_histogram.len());
    h.native.simulateActiveStatusChange(true);
    h.move(30);
    try t.expect(h.native.simulateFrameRequest(.{}));
    var input = try w.inputLatencySnapshot(a);
    defer input.deinit(a);
    try t.expectEqual(1, input.latency_histogram.len());
    try t.expectEqual(1, input.events_per_frame_histogram.countBetween(1, 1));
    try t.expectEqual(dirty + 1, w.window_profiler.dirty_to_present_histogram.len());
    try h.application.check();
}

test "WindowProfile reentrant force render, visibility gaps and callback closing its own host" {
    var h: Hosted = undefined;
    try h.init(true);
    defer h.deinit();
    const w = h.window;
    var initial = try h.drain();
    defer initial.deinit(a);
    for (initial.entries) |entry| {
        if (entry == .reentrant_frame_skipped) break;
    } else return error.MissingReentrantSkip;
    try t.expectEqual(2, w.generation);
    try t.expectEqual(null, w.profile_request);
    const start = w.window_profiler.now();
    h.native.simulateVisibilityChange(.hidden);
    try t.expect(!j.frameSampleIsValid(w.window_profiler.window_id, start));
    h.native.simulateVisibilityChange(.visible);
    try t.expect(!j.frameSampleIsValid(w.window_profiler.window_id, start));
    const Close = struct {
        fn run(window: *W, _: *App) void {
            window.removeWindow();
        }
    };
    try w.onNextFrame(Close.run);
    try t.expect(h.native.simulateScheduledFrame());
    try t.expectEqual(0, h.application.runtime.windows.count());
    h.native.forceFrame();
    h.native.simulateVisibilityChange(.visible);
    try h.application.check();
}

const TimedView = struct {
    clock: *Clock,
    fail: *bool,
    pub fn render(self: *TimedView, _: *W, _: *app.Context(TimedView)) Leaf {
        return .{ .view = self };
    }
    const Leaf = struct {
        pub const RequestLayoutState = void;
        pub const PrepaintState = void;
        const Global = ?*const @import("../element.zig").GlobalElementId;
        const Inspector = ?*const W.InspectorElementId;
        view: *TimedView,
        pub fn requestLayout(self: *Leaf, _: Global, _: Inspector, w: *W, cx: *App) !W.E.LayoutRequest(void) {
            self.view.clock.advance(2);
            return .{ .layout_id = try w.requestLayout(.{}, &.{}, cx), .state = {} };
        }
        pub fn prepaint(self: *Leaf, _: Global, _: Inspector, _: g.Bounds(g.Pixels), _: *void, w: *W, _: *App) void {
            self.view.clock.advance(3);
            // Ordinary refresh is suppressed inside a draw. Exercise the
            // explicit refresh effect so it participates in failed-frame
            // recovery, without counting the suppressed request.
            w.refresh();
            w.invalidateForRefresh();
        }
        pub fn paint(self: *Leaf, _: Global, _: Inspector, _: g.Bounds(g.Pixels), _: *void, _: *void, _: *W, _: *App) !void {
            self.view.clock.advance(4);
            if (self.view.fail.*) return error.PaintFailed;
        }
    };
};

test "WindowProfile view timing, dirty coalescing and failed paint recovery share one clock" {
    var clock: Clock = .{};
    var stream = try j.installIsolated(a, .from(&clock), 128, 8);
    defer stream.deinit();
    var collector = stream.collector();
    defer collector.deinit();
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(a, t.io, .init(&fonts));
    defer system.deinit();
    const w = try W.create(&cx, &system, .{ .viewport = .init(px(800), px(200)) });
    defer w.destroy();
    var fail = false;
    var root = try cx.create(TimedView{ .clock = &clock, .fail = &fail });
    defer root.deinit();
    clock.advance(7);
    const first = clock.now();
    w.refresh();
    clock.advance(1);
    w.refresh();
    _ = try w.draw(try root.clone());
    const timer = &w.window_profiler;
    const frame = timer.pending_frame.?;
    try t.expectEqual(first, frame.dirty_at.?);
    try t.expectEqual(2, frame.invalidations);
    try t.expectEqual(Duration.fromMilliseconds(2), frame.phases.request_layout);
    try t.expectEqual(Duration.fromMilliseconds(3), frame.phases.prepaint);
    try t.expectEqual(Duration.fromMilliseconds(4), frame.phases.paint);
    try t.expectEqual(Duration.fromMilliseconds(9), frame.drawDuration());
    try t.expectEqual(frame.drawDuration(), w.debug_frame_overlay.draw_durations[0]);
    try t.expectEqual(1, w.frame_dirty.count);
    const next = w.frame_dirty.at.?;
    var batch = try collector.collectUnseen(a);
    defer batch.deinit(a);
    var views: usize = 0;
    for (batch.entries) |entry| {
        if (entry != .event or entry.event != .view) continue;
        const view = entry.event.view;
        try t.expectEqualStrings(@typeName(TimedView), view.name);
        try t.expectEqual(Duration.fromMilliseconds(@intCast(views + 2)), view.self_duration);
        views += 1;
    }
    try t.expectEqual(3, views);
    fail = true;
    try t.expectError(error.PaintFailed, w.draw(try root.clone()));
    try t.expectEqual(0, timer.active_activities.items.len);
    try t.expectEqual(0, timer.nested_view_time.items.len);
    try t.expectEqual(frame, timer.pending_frame.?);
    try t.expectEqual(1, w.debug_frame_overlay.total_frame_count);
    try t.expectEqual(2, w.frame_dirty.count);
    fail = false;
    _ = try w.draw(try root.clone());
    try t.expectEqual(next, timer.pending_frame.?.dirty_at.?);
    try t.expectEqual(2, timer.pending_frame.?.invalidations);
    try t.expectEqual(2, w.debug_frame_overlay.total_frame_count);
    try w.recordPresentation(clock.now(), .presented);
    try t.expectEqual(null, timer.pending_frame);
    try cx.checkEffects();
}

test "WindowProfile times local and global handlers individually and releases their closures" {
    var clock: Clock = .{};
    var stream = try j.installIsolated(a, .from(&clock), 128, 8);
    defer stream.deinit();
    var collector = stream.collector();
    defer collector.deinit();
    const action = @import("../action.zig");
    const name = "test::Profile";
    const Command = action.UnitAction(name);
    const Handler = struct {
        clock: *Clock,
        drops: *usize,
        pub fn call(self: *@This(), _: *const Command, cx: *App) void {
            self.clock.advance(4);
            cx.dispatchAction(.unit("test::Nested"));
        }
        fn local(_: *const Command, w: *W, _: *App) void {
            w.pointer.propagate();
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    var drops: usize = 0;
    {
        var cx = try App.init(a, t.io);
        defer cx.deinit();
        var fonts = ts.NoopTextSystem.init();
        var system = try ts.TextSystem.init(a, t.io, .init(&fonts));
        defer system.deinit();
        const w = try W.create(&cx, &system, .{ .viewport = .init(px(200), px(200)) });
        defer w.destroy();
        try cx.actions.register(Command);
        try cx.onAction(Command, Handler{ .clock = &clock, .drops = &drops });
        _ = try w.draw((try d.div(W, a)).id("root").sizeFull().onAction(Command, Handler.local));
        const tree = &w.rendered_frame.dispatch_tree;
        _ = try tree.dispatchAction(tree.rootNodeId(), .unit(name));
        try t.expect(cx.profile_action == null);
        try t.expectEqual(0, w.window_profiler.active_actions.items.len);
        cx.dispatchAction(.unit(name));
        try cx.checkEffects();
    }
    try t.expectEqual(1, drops);
    try t.expectEqual(Instant.zero.addDuration(.fromMilliseconds(8)), clock.now());
    var batch = try collector.collectUnseen(a);
    defer batch.deinit(a);
    var actions: usize = 0;
    for (batch.entries) |entry| {
        if (entry != .event or entry.event != .action) continue;
        const timing = entry.event.action;
        try t.expectEqualStrings(name, timing.name);
        try t.expectEqual(Duration.fromMilliseconds(if (actions == 0) 0 else 4), timing.start.durationTo(timing.end));
        actions += 1;
    }
    try t.expectEqual(2, actions);
}

test "WindowProfile app shutdown flushes the hang monitor and joins it before releasing the journal" {
    if (comptime @import("builtin").single_threaded or @import("builtin").cpu.arch.isWasm()) return error.SkipZigTest;
    const Monitor = struct {
        flushed: usize = 0,
        fn poll(self: *@This(), report: p.hang.HangMonitorPoll) void {
            if (report.reason == .flush and report.failure == null) self.flushed += 1;
        }
    };
    var monitor: Monitor = .{};
    {
        var cx = try App.init(a, t.io);
        defer cx.deinit();
        var config: p.hang.HangMonitorConfig = .{ .threshold = .fromMilliseconds(100), .frame_budget = .fromMilliseconds(16), .interval = .fromSeconds(-1) };
        try t.expectError(error.InvalidInterval, cx.startHangMonitor(config, &monitor, Monitor.poll));
        config.interval = .fromSeconds(3600);
        try cx.startHangMonitor(config, &monitor, Monitor.poll);
        try t.expectError(error.AlreadyStarted, cx.startHangMonitor(config, &monitor, Monitor.poll));
    }
    try t.expectEqual(1, monitor.flushed);
}

test "WindowProfile six invalidating inputs sustain presentation without redrawing or consuming idle slots" {
    var h: Hosted = undefined;
    try h.init(false);
    defer h.deinit();
    const w = h.window;
    const clock = h.rt.scheduler().clock();
    for (0..5) |i| h.move(@floatFromInt(1 + i));
    try t.expect(!w.pointer.input_rate.isHighRate(clock.now()));
    clock.advance(.fromMilliseconds(100));
    h.move(6);
    try t.expect(w.pointer.input_rate.isHighRate(clock.now()));
    const generation = w.generation;
    const submissions = h.native.drawCount();
    try t.expect(h.native.simulateFrameRequest(.{}));
    try t.expectEqual(generation + 1, w.generation);
    try t.expectEqual(submissions + 1, h.native.drawCount());
    // TestWindow schedules a display tick after each successful submission.
    // High input alone must not request another wake from the host.
    try t.expect(!w.host.?.scheduled);
    clock.advance(.fromMilliseconds(999));
    try t.expect(h.native.simulateFrameRequest(.{}));
    try t.expectEqual(submissions + 2, h.native.drawCount());
    try t.expectEqual(generation + 1, w.generation);
    clock.advance(.fromMilliseconds(1));
    try t.expect(!w.pointer.input_rate.isHighRate(clock.now()));
    try t.expect(h.native.simulateFrameRequest(.{}));
    try t.expectEqual(submissions + 2, h.native.drawCount());
    try t.expect(!h.native.frameScheduled());
    try h.application.check();
}

test "WindowProfile high input obeys power and thermal cadence even for presentation-only ticks" {
    const types = @import("../platform_types.zig");
    const Power = struct {
        fn low(_: *anyopaque, _: std.meta.ArgsTuple(fn () types.PowerMode)) types.PowerMode {
            return .low_power;
        }
        fn hot(_: *anyopaque, _: std.meta.ArgsTuple(fn () types.ThermalState)) types.ThermalState {
            return .critical;
        }
    };
    for ([_]bool{ false, true }) |low| {
        var h: Hosted = undefined;
        try h.init(false);
        defer h.deinit();
        const binding = &h.application.runtime.platform.impl;
        const previous = binding.methods;
        var methods = previous.*;
        if (low) methods.powerMode = Power.low else methods.thermalState = Power.hot;
        binding.methods = &methods;
        defer binding.methods = previous;
        const clock = h.rt.scheduler().clock();
        const before = h.native.drawCount();
        for (0..6) |i| h.move(@floatFromInt(1 + i));
        try t.expect(h.native.simulateFrameRequest(.{}));
        try t.expectEqual(before, h.native.drawCount());
        try t.expect(h.window.window_profiler.throttled_since_present);
        var batch = try h.drain();
        defer batch.deinit(a);
        for (batch.entries) |event| {
            if (event == .boundary and event.boundary == .frame_skipped) {
                try t.expectEqual(if (low) j.FrameSkipReason.low_power_frame_rate_limit else .thermal_frame_rate_limit, event.boundary.frame_skipped.reason);
                break;
            }
        } else return error.MissingThrottle;
        clock.advance(.fromMilliseconds(40));
        try t.expect(h.native.simulateFrameRequest(.{}));
        try t.expectEqual(before + 1, h.native.drawCount());
        const generation = h.window.generation;
        try t.expect(h.native.simulateFrameRequest(.{}));
        try t.expectEqual(before + 1, h.native.drawCount());
        try t.expect(h.native.frameScheduled());
        clock.advance(.fromMilliseconds(40));
        try t.expect(h.native.simulateFrameRequest(.{}));
        try t.expectEqual(before + 2, h.native.drawCount());
        try t.expectEqual(generation, h.window.generation);
        try h.application.check();
    }
}

test "WindowProfile weak power callbacks revalidate pending frames on wake and survive shutdown" {
    var h: Hosted = undefined;
    try h.init(false);
    var live = true;
    defer if (live) h.deinit();
    var platform = h.platform.clone();
    defer platform.deinit();
    const timer = &h.window.window_profiler;
    const at = timer.now();
    h.window.refresh();
    platform.simulateSystemSleep();
    try t.expect(!j.frameSampleIsValid(timer.window_id, at));
    try h.clear();
    platform.simulateSystemWake();
    try t.expect(!j.frameSampleIsValid(timer.window_id, at));
    var batch = try h.drain();
    defer batch.deinit(a);
    for (batch.entries) |entry| {
        if (entry == .frame_state and entry.frame_state == .pending and entry.frame_state.pending.window_id == timer.window_id) break;
    } else return error.MissingWake;
    try h.application.check();
    h.deinit();
    live = false;
    platform.simulateSystemSleep();
    platform.simulateSystemWake();
}

test "WindowProfile animation-only cadence leaves dirty and input samples eligible" {
    var h: Hosted = undefined;
    try h.init(false);
    defer h.deinit();
    const w = h.window;
    const submissions = h.native.drawCount();
    w.sprite_painter.scene_animation_interval = .fromSeconds(4000);
    {
        var turn = j.foregroundTurn();
        defer turn.deinit();
        _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = .init(px(6), px(6)) } });
        try t.expect(!w.dirty);
        try t.expect(h.native.simulateFrameRequest(.{}));
    }
    try t.expect(h.native.frameScheduled());
    try t.expectEqual(submissions, h.native.drawCount());
    try t.expect(!w.window_profiler.throttled_since_present);
    var batch = try h.drain();
    defer batch.deinit(a);
    for (batch.entries) |event| {
        if (event == .boundary and event.boundary == .frame_skipped) {
            try t.expectEqual(.animation_frame_rate_limit, event.boundary.frame_skipped.reason);
            break;
        }
    } else return error.MissingAnimationLimit;
    h.move(20);
    try t.expect(h.native.simulateFrameRequest(.{ .require_presentation = true }));
    try t.expectEqual(1, w.window_profiler.input_latency_histogram.len());
    try h.application.check();
}

test "WindowProfile closing in a nested frame restores the outer update before destruction" {
    var h: Hosted = undefined;
    try h.init(false);
    defer h.deinit();
    const DuringUpdate = struct {
        native: *sim.TestWindow,
        fn close(w: *W, _: *App) void {
            w.removeWindow();
        }
        pub fn call(self: *@This(), _: *const W.Views.AnyView, w: *W, _: *App) !void {
            try w.onNextFrame(close);
            try t.expect(self.native.simulateScheduledFrame());
            try t.expect(w.host.?.closing);
            try t.expect(w.profile_request == null);
        }
    };
    var job = DuringUpdate{ .native = &h.native };
    try h.window.windowHandle().?.update(h.window.app, &job);
    try t.expectEqual(0, h.application.runtime.windows.count());
    h.native.forceFrame();
    try h.application.check();
}
