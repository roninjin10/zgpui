//! Deterministic frame tests for the Zig rewrite of crates/gpui/src/elements/animation.rs (Apache-2.0).
const std = @import("std");
const t = std.testing;
const a = @import("../animation.zig");
const Animation = a.Animation;
const g = @import("../geometry.zig");
const px = g.px;
const Window = @import("../window.zig").Window;
const App = @import("../app.zig").App;
const ts = @import("../text_system.zig");
const d = @import("../div.zig");
const Div = d.Div(Window);
const c = @import("../color.zig");
const sched = @import("../scheduler.zig");
const Duration = std.Io.Duration;
const second = Animation.init(.fromSeconds(1));

const Fixture = struct {
    rt: sched.TestRuntime,
    cx: App,
    fonts: ts.NoopTextSystem,
    system: ts.TextSystem,
    w: *Window,

    fn init(self: *Fixture) !void {
        self.rt = try sched.TestRuntime.init(t.allocator, t.io, .{});
        errdefer self.rt.deinit();
        self.cx = try App.init(t.allocator, t.io);
        errdefer self.cx.deinit();
        self.fonts = ts.NoopTextSystem.init();
        self.system = try ts.TextSystem.init(t.allocator, t.io, .init(&self.fonts));
        errdefer self.system.deinit();
        const local = self.rt.scheduler().foreground();
        defer local.deinit();
        try a.install(&self.cx, local);
        self.w = try self.open();
    }
    fn open(self: *Fixture) !*Window {
        return Window.create(&self.cx, &self.system, .{ .viewport = g.size(px(160), px(60)) });
    }
    fn deinit(self: *Fixture) void {
        self.w.destroy();
        self.system.deinit();
        self.cx.deinit();
        self.rt.deinit();
    }
    fn advance(self: *Fixture, ms: i64) !void {
        try self.rt.scheduler().advanceClock(.fromMilliseconds(ms));
        try self.cx.checkEffects();
    }
};

const Trace = struct {
    values: [32]f32 = undefined,
    indices: [32]usize = undefined,
    count: usize = 0,

    fn record(self: *Trace, ix: usize, value: f32) void {
        self.values[self.count] = value;
        self.indices[self.count] = ix;
        self.count += 1;
    }
    fn items(self: *const Trace) []const f32 {
        return self.values[0..self.count];
    }
    pub fn call(self: *Trace, element: Empty, ix: usize, value: f32) Empty {
        self.record(ix, value);
        return element;
    }
    fn draw(self: *Trace, w: *Window, animations: []const Animation) !void {
        _ = try w.draw(try a.withAnimations(Window, t.allocator, Empty{}, "chain", animations, self));
    }
};

const Empty = Window.E.Empty;
test "animation concrete Window drives capped frames using scheduler tasks" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const w = f.w;
    var trace = Trace{};
    const chain = [_]Animation{second.repeatSynced().withMaxFps(10)};
    try trace.draw(w, &chain);
    try t.expect(!w.dirty);
    try t.expectEqual(0, w.next_frame.items.len);
    try f.advance(99);
    try t.expect(!w.dirty);
    try f.advance(6);
    try t.expect(w.dirty and w.isViewDirty(w.root_view));
    try trace.draw(w, &chain);
    try f.advance(105);
    try t.expect(w.dirty);
    try trace.draw(w, &chain);
    try t.expectEqualSlices(f32, &.{ 0, 0.105, 0.21 }, trace.items());
}

test "animation concrete Window forwards transformed Div layout and paint" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const Builder = struct {
        fn change(div: Div, delta: f32) Div {
            return div.w(px(20 + delta * 80));
        }
        fn draw(w: *Window) !void {
            const div = (try d.div(Window, t.allocator)).h(px(30)).bg(c.red());
            _ = try w.draw(a.withAnimation(Window, div, "box", second, change));
        }
    };
    try Builder.draw(f.w);
    try t.expectEqual(20, f.w.scene().quads.items[0].bounds.size.width.value);
    try t.expectEqual(1, f.w.next_frame.items.len);
    try f.advance(500);
    try Builder.draw(f.w);
    try t.expectEqual(60, f.w.scene().quads.items[0].bounds.size.width.value);
    try f.advance(501);
    try Builder.draw(f.w);
    try t.expectEqual(100, f.w.scene().quads.items[0].bounds.size.width.value);
    try t.expect(!f.w.dirty);
}

test "animation repeating frames continue, one-shots hand off once and shorter chains clamp the index" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var trace = Trace{};
    const w = f.w;
    for (0..3) |_| {
        try trace.draw(w, &.{second.repeat()});
        try t.expect(w.dirty);
        try t.expectEqual(1, w.next_frame.items.len);
    }
    try f.advance(1500);
    try trace.draw(w, &.{ second, second });
    try f.advance(250);
    try trace.draw(w, &.{second});
    try t.expectEqualSlices(f32, &.{ 0, 0, 0, 1, 0.25 }, trace.items());
    try t.expectEqual(0, trace.indices[4]);
}

test "animation cap handoff cancels an outstanding wake and starts at the presentation time" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const w = f.w;
    var trace = Trace{};
    const animations = [_]Animation{ second.withMaxFps(0.5), second.withMaxFps(2) };
    try trace.draw(w, &animations);
    try f.advance(1750);
    try t.expect(!w.dirty);
    try trace.draw(w, &animations);
    try t.expect(a.nextDeadline(&f.cx) == null);
    try t.expectEqual(1, w.next_frame.items.len);
    try trace.draw(w, &animations);
    try f.advance(250);
    try t.expect(!w.dirty);
    try f.advance(250);
    try t.expect(w.dirty);
    try trace.draw(w, &animations);
    try t.expectEqualSlices(f32, &.{ 0, 1, 0, 0.5 }, trace.items());
    try t.expectEqualSlices(usize, &.{ 0, 0, 1, 1 }, trace.indices[0..trace.count]);
}

test "animation earlier cap wins, and redundant renders never postpone the deadline" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const w = f.w;
    var trace = Trace{};
    try trace.draw(w, &.{second.withMaxFps(0.1)});
    try f.advance(250);
    const fast = [_]Animation{second.withMaxFps(4)};
    try trace.draw(w, &fast);
    const due = a.nextDeadline(&f.cx).?;
    try f.advance(125);
    try trace.draw(w, &fast);
    try t.expectEqual(due, a.nextDeadline(&f.cx).?);
    try f.advance(125);
    try t.expect(w.dirty);
    try trace.draw(w, &fast);
    try f.advance(125);
    try t.expect(!w.dirty);
    try t.expectEqualSlices(f32, &.{ 0, 0.25, 0.375, 0.5 }, trace.items());
}

test "animation synchronized sevenths after 300 days preserve exact integer deadlines" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.advance(300 * 86_400_000 + 30);
    var trace = Trace{};
    const steps = [_]Animation{second.repeatSynced().withSteps(7)};
    try trace.draw(f.w, &steps);
    try trace.draw(f.w, &steps);
    for (0..7) |_| {
        try t.expect(!f.w.dirty);
        try t.expectEqual(0, f.w.next_frame.items.len);
        try f.rt.scheduler().advanceClock(.fromNanoseconds(142_857_143));
        try t.expect(f.w.dirty);
        try trace.draw(f.w, &steps);
    }
    const expected = [_]f32{ 0, 0, 1, 2, 3, 4, 5, 6, 0 };
    try t.expectEqual(expected.len, trace.count);
    for (expected, trace.items()) |step, delta| try t.expectEqual(step / 7, delta);
}

test "animation steps override frame caps and wrap while a successor waits for its first draw" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const other = try f.open();
    defer other.destroy();
    var chained = Trace{};
    var repeating = Trace{};
    const steps = second.withSteps(4);
    const chain = [_]Animation{ steps.withMaxFps(0.1), second.withMaxFps(0.1) };
    for (0..7) |i| {
        if (i != 0) try f.advance(250);
        if (i <= 4) {
            try t.expect(f.w.dirty);
            try chained.draw(f.w, &chain);
        }
        try t.expect(other.dirty);
        try repeating.draw(other, &.{steps.repeat()});
    }
    try t.expectEqualSlices(f32, &.{ 0, 0.25, 0.5, 0.75, 1 }, chained.items());
    try t.expectEqualSlices(f32, &.{ 0, 0.25, 0.5, 0.75, 0, 0.25, 0.5 }, repeating.items());
    try t.expectEqual(1, f.w.next_frame.items.len);
    try chained.draw(f.w, &chain);
    try t.expectEqual(0.5, chained.values[5]);
    try t.expectEqual(1, chained.indices[5]);
}

test "animation replacing slow steps keeps just one wake and quantizes before easing" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var trace = Trace{};
    try trace.draw(f.w, &.{second.repeat().withSteps(1)});
    try f.advance(100);
    const fast = [_]Animation{second.repeat().withSteps(10)};
    try trace.draw(f.w, &fast);
    try f.advance(100);
    try t.expect(f.w.dirty);
    try trace.draw(f.w, &fast);
    try trace.draw(f.w, &fast);
    const count = f.w.update_count;
    try f.advance(100);
    try t.expectEqual(count + 1, f.w.update_count);
    try trace.draw(f.w, &fast);
    try t.expectEqualSlices(f32, &.{ 0, 0.1, 0.2, 0.2, 0.3 }, trace.items());
    try trace.draw(f.w, &.{second.repeat().withSteps(4).withEasing(a.easing.quadratic)});
    try t.expectEqual(0.0625, trace.values[5]);
}

test "animation synchronized mounts share the App clock while local state restarts after unmount" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const other = try f.open();
    defer other.destroy();
    var first = Trace{};
    var later = Trace{};
    const synced = [_]Animation{second.repeatSynced()};
    try first.draw(f.w, &synced);
    try f.advance(250);
    try first.draw(f.w, &synced);
    try later.draw(other, &synced);
    for ([_]i64{ 250, 2250, 300 * 86_400_000 + 500 }) |elapsed| {
        try f.advance(elapsed);
        try first.draw(f.w, &synced);
        try later.draw(other, &synced);
    }
    try t.expectEqualSlices(f32, &.{ 0, 0.25, 0.5, 0.75, 0.25 }, first.items());
    try t.expectEqualSlices(f32, first.items()[1..], later.items());
    _ = try other.draw(Empty{});
    try t.expectEqual(0, other.element_states.count());
    try f.advance(200);
    try later.draw(other, &.{second});
    try t.expectEqual(0, later.values[4]);
}

test "animation zero duration, reduced motion, static easing and handoff" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var trace = Trace{};
    const w = f.w;
    const instant = Animation.init(.zero);
    for ([_]Animation{ instant, instant.withSteps(4), instant.withMaxFps(10), instant.repeat(), instant.repeatSynced(), instant.repeat().withMaxFps(10) }) |animation| {
        try trace.draw(w, &.{animation});
        try f.advance(105);
        try t.expect(!w.dirty and w.next_frame.items.len == 0 and a.nextDeadline(&f.cx) == null);
    }
    try t.expectEqualSlices(f32, &.{ 1, 1, 1, 0, 0, 0 }, trace.items());
    const chain = [_]Animation{ instant, second };
    try trace.draw(w, &chain);
    try t.expectEqual(1, w.next_frame.items.len);
    try trace.draw(w, &chain);
    try f.advance(500);
    try trace.draw(w, &chain);
    try t.expectEqualSlices(f32, &.{ 1, 0, 0.5 }, trace.items()[6..]);
    try a.setReduceMotion(&f.cx, true);
    try t.expect(a.reduceMotion(&f.cx) and w.refreshing);
    try trace.draw(w, &.{ second, second, second.repeat().withSteps(5) });
    try t.expectEqual(2, trace.indices[9]);
    try t.expectEqual(0, trace.values[9]);
    try t.expect(!w.dirty);
    try trace.draw(w, &.{ second, second, second.withEasing(a.easing.bounce(a.easing.linear)) });
    try t.expectEqual(0, trace.values[10]);
    try t.expect(!w.dirty);
    try a.setReduceMotion(&f.cx, true);
    try t.expect(!w.dirty);
    try a.setReduceMotion(&f.cx, false);
    try t.expect(w.dirty);
    try trace.draw(w, &chain);
    try t.expectEqual(1, trace.indices[11]);
    try t.expectEqual(0.5, trace.values[11]);
}

const SpringTrace = struct {
    last: f32 = 0,
    initial: ?f32 = null,
    target: f32 = 0,
    playback: a.SpringPlayback = .running,
    config: a.SpringConfig = .init(100, 2, 1),
    pub fn call(self: *SpringTrace, e: Empty, value: g.Pixels) Empty {
        self.last = value.value;
        return e;
    }
    fn draw(self: *SpringTrace, w: *Window) !void {
        var motion = a.spring(self.config).to(px(self.target)).withEpsilon(0.01).playback(self.playback);
        if (self.initial) |value| motion = motion.from(px(value));
        _ = try w.draw(a.withSpring(Window, Empty{}, "spring", motion, self));
    }
};

test "animation spring retarget integrates old parameters and keeps velocity" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var spring = SpringTrace{};
    try spring.draw(f.w);
    try t.expectEqual(0, spring.last);
    try t.expect(!f.w.dirty);
    spring.target = 100;
    try spring.draw(f.w);
    try t.expect(f.w.dirty);
    try f.advance(50);
    const expected = spring.config.step(.{}, 100, 0.05);
    spring.target = 0;
    spring.config = .init(80, 5, 1);
    try spring.draw(f.w);
    try t.expectEqual(expected.position, spring.last);
    try t.expect(spring.last > 0 and spring.last < 100);
    try f.advance(5);
    try spring.draw(f.w);
    try t.expect(spring.last > expected.position);
    try t.expectApproxEqAbs(spring.config.step(expected, 0, 0.005).position, spring.last, 1e-5);
    try f.advance(15000);
    try spring.draw(f.w);
    try t.expectEqual(0, spring.last);
    try t.expect(!f.w.dirty);
}

test "animation spring pause retains velocity and stop discards it" {
    for ([_]a.SpringPlayback{ .paused, .stopped }) |mode| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        var spring = SpringTrace{ .target = if (mode == .paused) 100 else 1_000_000, .initial = 0 };
        try spring.draw(f.w);
        try f.advance(50);
        spring.target = 0;
        spring.playback = mode;
        try spring.draw(f.w);
        const held = spring.last;
        try t.expect(held > 0 and !f.w.dirty);
        try f.advance(500);
        try spring.draw(f.w);
        try t.expectEqual(held, spring.last);
        if (mode == .stopped) spring.target = held;
        spring.playback = .running;
        try spring.draw(f.w);
        try t.expectEqual(held, spring.last);
        try t.expectEqual(mode == .paused, f.w.dirty);
        try f.advance(5);
        try spring.draw(f.w);
        if (mode == .paused) try t.expect(spring.last > held) else try t.expectEqual(held, spring.last);
    }
}

test "animation cancelled and completed spring endpoints retain the original initial coordinate" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var spring = SpringTrace{ .initial = 20, .target = 100 };
    try spring.draw(f.w);
    try t.expectEqual(20, spring.last);
    try f.advance(50);
    try spring.draw(f.w);
    try t.expect(spring.last > 20);
    spring.initial = 42;
    spring.playback = .cancelled;
    try spring.draw(f.w);
    try t.expectEqual(20, spring.last);
    try t.expect(!f.w.dirty);
    spring.playback = .completed;
    try spring.draw(f.w);
    try t.expectEqual(100, spring.last);
    try t.expect(!f.w.dirty);
    try a.setReduceMotion(&f.cx, true);
    spring.playback = .running;
    spring.target = 150;
    try spring.draw(f.w);
    try t.expectEqual(150, spring.last);
    try t.expect(!f.w.dirty);
    spring.playback = .paused;
    spring.target = 200;
    try spring.draw(f.w);
    try t.expectEqual(150, spring.last);
    try t.expect(!f.w.dirty);
}

const elements = @import("../element.zig");
const frames = @import("../frame_records.zig");
const entity = @import("../entity.zig");
const GlobalId = elements.GlobalElementId;
const Bounds = g.Bounds(g.Pixels);

test "animation parent extension and mapping forward through duration and spring wrappers" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const Methods = struct {
        fn mapped(parent: Div) Div {
            return parent.h(px(40)).bg(c.black());
        }
        fn resize(parent: Div, amount: f32) Div {
            return parent.w(px(50 + 50 * amount));
        }
    };
    for ([_]bool{ false, true }) |spring| {
        const parent = (try d.div(Window, t.allocator)).id("parent");
        const child = (try d.div(Window, t.allocator)).w(px(15)).h(px(8)).bg(c.red());
        if (spring) {
            var wrapper = a.withSpring(Window, parent, "physical", a.spring(.init(100, 10, 1)).to(1.0), Methods.resize).mapElement(Methods.mapped);
            _ = try wrapper.children(.{ child, Empty{} });
            _ = try f.w.draw(wrapper);
        } else {
            var wrapper = a.withAnimation(Window, parent, "instant", .init(.zero), Methods.resize).mapElement(Methods.mapped);
            _ = try wrapper.child(child);
            _ = try f.w.draw(wrapper);
        }
        const quads = f.w.scene().quads.items;
        try t.expectEqual(2, quads.len);
        try t.expectEqual(100, quads[0].bounds.size.width.value);
        try t.expectEqual(40, quads[0].bounds.size.height.value);
        try t.expectEqual(15, quads[1].bounds.size.width.value);
    }
}

test "animation typed phase, custom spring target and owned animator resolve once" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const Path = struct {
        x: f32,
        drops: *usize,
        pub fn target(self: @This()) f32 {
            return self.x;
        }
        pub fn resolve(_: @This(), position: f32) g.Point(g.Pixels) {
            return .init(px(position), px(position * 2));
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    const Callback = struct {
        drops: *usize,
        hits: *usize,
        pub fn call(self: *@This(), e: Empty, point: g.Point(g.Pixels)) !Empty {
            try t.expectEqual(g.point(px(4), px(8)), point);
            self.hits.* += 1;
            return e;
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
        fn boolean(e: Empty, phase: a.AnimationPhase) !Empty {
            try t.expectEqual(1, phase.value);
            return e;
        }
    };
    var hits: usize = 0;
    var drops: usize = 0;
    const motion = a.spring(.init(100, 2, 1)).to(Path{ .x = 4, .drops = &drops });
    _ = try f.w.draw(a.withSpring(Window, Empty{}, 1, motion, Callback{ .drops = &drops, .hits = &hits }));
    try t.expectEqual(1, hits);
    try t.expectEqual(2, drops);
    _ = try f.w.draw(a.withSpring(Window, Empty{}, 2, a.spring(.init(100, 2, 1)).to(true), Callback.boolean));
    try t.expect(!f.w.dirty);
}

// Test the actual persistent frame API. Draw a nested, independently cached
// root under its own view, retaining the element state on clean frames.
const Cached = struct {
    pub const RequestLayoutState = ?Window.AnyElement;
    pub const PrepaintState = void;
    view: entity.EntityId,
    record: *?frames.FrameRecordId,
    trace: *Trace,
    motion: Animation,

    pub fn requestLayout(_: *@This(), _: ?*const GlobalId, _: ?*const Window.InspectorElementId, w: *Window, cx: *App) !Window.E.LayoutRequest(RequestLayoutState) {
        return .{ .layout_id = try w.requestLayout(.{}, &.{}, cx), .state = null };
    }
    pub fn prepaint(self: *@This(), _: ?*const GlobalId, _: ?*const Window.InspectorElementId, bounds: Bounds, body: *RequestLayoutState, w: *Window, cx: *App) !void {
        const frame = &w.rendered_frame;
        try w.setViewId(self.view);
        if (self.record.*) |id| {
            if (!w.refreshing and !w.isViewDirty(self.view) and !frame.dirty_views.contains(self.view)) {
                try frame.reusePrepaintRecord(id, null);
                return;
            }
        }
        try w.pushRenderedView(self.view);
        defer w.popRenderedView();
        self.record.* = try frame.beginPrepaint();
        var entered = true;
        defer if (entered) frame.leaveRecord();
        body.* = try Window.E.intoAnyElement(try a.withAnimations(Window, t.allocator, Empty{}, "cached", &.{self.motion}, self.trace));
        _ = try body.*.?.layoutAsRoot(Window.AvailableSpace.fromSize(bounds.size), w, cx);
        var focused = try body.*.?.prepaintAt(bounds.origin, w, cx);
        if (focused) |*handle| handle.deinit();
        entered = false;
        try frame.endPrepaint();
    }
    pub fn paint(self: *@This(), _: ?*const GlobalId, _: ?*const Window.InspectorElementId, _: Bounds, body: *RequestLayoutState, _: *void, w: *Window, cx: *App) !void {
        const frame = &w.rendered_frame;
        const id = self.record.*.?;
        if (body.*) |*child| {
            try frame.beginPaint(id);
            child.paint(w, cx) catch |err| {
                frame.leaveRecord();
                return err;
            };
            try frame.endPaint();
        } else {
            var pre: frames.LayoutRange = .{};
            var painted: frames.LayoutRange = .{};
            try frame.reusePaintRecord(id, &pre, &painted, &w.layouts);
        }
    }
};

test "animation record replay retains a pending task and wakes the captured nested view" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const Counter = struct {
        hits: usize = 0,
        pub fn call(self: *@This(), _: *const entity.Entity(u32), _: *App) void {
            self.hits += 1;
        }
    };
    var owner = try f.cx.create(@as(u32, 0));
    defer owner.deinit();
    var counter: Counter = .{};
    var subscription = try f.cx.observe(&owner, &counter);
    defer subscription.deinit();
    var trace = Trace{};
    var record: ?frames.FrameRecordId = null;
    var cached = Cached{ .record = &record, .view = owner.entityId(), .trace = &trace, .motion = second.withSteps(4) };
    const w = f.w;
    _ = try w.draw(cached);
    const first = record;
    try f.advance(100);
    _ = try w.draw(cached);
    try t.expectEqual(first, record);
    try t.expectEqual(1, trace.count);
    try t.expectEqual(1, w.element_states.count());
    try f.advance(150);
    try t.expectEqual(1, counter.hits);
    try t.expect(w.isViewDirty(cached.view));
    try t.expect(w.rendered_frame.dirty_views.contains(cached.view));
    cached.motion = second;
    _ = try w.draw(cached);
    try t.expect(record != first);
    try t.expectEqual(1, w.next_frame.items.len);
    try f.advance(100);
    _ = try w.draw(cached);
    try t.expectEqual(2, counter.hits);
    try t.expectEqualSlices(f32, &.{ 0, 0.25, 0.35 }, trace.items());
}

test "animation scene presentation shares the phase of the transformed element without a second draw" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const Sprite = struct {
        pub const RequestLayoutState = void;
        pub const PrepaintState = void;
        pose: a.transformation.Transformation = .{},
        fn transform(self: @This(), delta: f32) @This() {
            var result = self;
            result.pose = .translate(.init(px(20 * delta), px(0)));
            return result;
        }
        pub fn requestLayout(_: *@This(), _: ?*const GlobalId, _: ?*const Window.InspectorElementId, w: *Window, cx: *App) !Window.E.LayoutRequest(void) {
            return .{ .layout_id = try w.requestLayout(.{}, &.{}, cx), .state = {} };
        }
        pub fn prepaint(_: *@This(), _: ?*const GlobalId, _: ?*const Window.InspectorElementId, _: Bounds, _: *void, _: *Window, _: *App) void {}
        pub fn paint(self: *@This(), _: ?*const GlobalId, _: ?*const Window.InspectorElementId, _: Bounds, _: *void, _: *void, w: *Window, _: *App) !void {
            const rect = g.bounds(g.point(px(0), px(0)), g.size(px(16), px(16))).scale(w.scaleFactor());
            const pose = self.pose;
            const timed = a.transformation.TimedTransformation.init(.fromSeconds(1)).from(pose).to(pose.withAlpha(0)).withMaxFps(20);
            try w.rendered_frame.insertAnimatedSprite(.{
                .tile = .{ .texture_id = .{ .kind = .monochrome, .index = 1 }, .tile_id = .deserialize(3), .bounds = .{} },
                .bounds = rect,
                .content_mask = .{ .bounds = rect },
                .color = c.red(),
            }, .init(timed, .{}, w.scaleFactor()));
        }
    };
    try f.advance(250);
    const scene = try f.w.draw(a.withAnimation(Window, Sprite{}, "sprite", second.repeatSynced(), Sprite.transform));
    try t.expectEqual(Duration.fromMilliseconds(50), (try a.advanceSceneAnimations(f.w)).?);
    try t.expectEqual(5, scene.monochrome_sprites.items[0].transformation.translation[0]);
    try t.expectEqual(0.75, scene.monochrome_sprites.items[0].color.a);
    try f.advance(250);
    _ = try a.advanceSceneAnimations(f.w);
    try t.expectEqual(0.5, scene.monochrome_sprites.items[0].color.a);
    try t.expectEqual(1, f.w.generation);
    _ = try f.w.draw(Empty{});
    try t.expect(try a.advanceSceneAnimations(f.w) == null);
}

// Window already measures and places real Text. Capture the glyph calls its
// platform renderer will receive while delegating layer and decoration work.
const text = @import("../text.zig");
const font = @import("../font.zig");
const Point = g.Point(g.Pixels);
const GlyphRecorder = struct {
    window: *Window,
    count: usize = 0,
    emoji: usize = 0,
    pub fn beginTextLayer(self: *@This()) !void {
        try self.window.beginTextLayer();
    }
    pub fn endTextLayer(self: *@This()) void {
        self.window.endTextLayer();
    }
    pub fn glyphPaintState(self: *@This()) f32 {
        return self.window.scaleFactor();
    }
    pub fn prepareGlyphRun(_: *@This(), scale: *f32, _: font.FontId, size: g.Pixels, _: c.Hsla) !f32 {
        return scale.* * size.value;
    }
    pub fn paintGlyphWithState(self: *@This(), size: *const f32, _: Point, _: font.GlyphId) !void {
        try t.expect(size.* > 0);
        self.count += 1;
    }
    pub fn paintEmojiWithState(self: *@This(), _: *const f32, _: Point, _: font.FontId, _: font.GlyphId, _: g.Pixels) !void {
        self.emoji += 1;
    }
    pub fn paintUnderline(self: *@This(), p: Point, width: g.Pixels, style: font.UnderlineStyle) !void {
        try self.window.paintUnderline(p, width, style);
    }
    pub fn paintStrikethrough(self: *@This(), p: Point, width: g.Pixels, style: font.StrikethroughStyle) !void {
        try self.window.paintStrikethrough(p, width, style);
    }
    pub fn paintTextBackground(self: *@This(), bounds: Bounds, color: c.Hsla) !void {
        try self.window.paintTextBackground(bounds, color);
    }
};
const Label = struct {
    pub const RequestLayoutState = text.TextLayout;
    pub const PrepaintState = void;
    label: text.Text,
    recorder: *GlyphRecorder,

    pub fn deinit(self: *@This()) void {
        self.label.deinit();
    }
    pub fn requestLayout(self: *@This(), key: ?*const GlobalId, inspector: ?*const Window.InspectorElementId, w: *Window, cx: *App) !Window.E.LayoutRequest(text.TextLayout) {
        return self.label.requestLayout(key, inspector, w, cx);
    }
    pub fn prepaint(self: *@This(), key: ?*const GlobalId, inspector: ?*const Window.InspectorElementId, bounds: Bounds, layout: *text.TextLayout, w: *Window, cx: *App) !void {
        try self.label.prepaint(key, inspector, bounds, layout, w, cx);
    }
    pub fn paint(self: *@This(), key: ?*const GlobalId, inspector: ?*const Window.InspectorElementId, bounds: Bounds, layout: *text.TextLayout, state: *void, _: *Window, cx: *App) !void {
        try t.expect(layout.isMeasured() and layout.isPlaced());
        try self.label.paint(key, inspector, bounds, layout, state, self.recorder, cx);
    }
};

test "animation component mixin transforms text before keyed layout, prepaint and glyph emission" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const Component = struct {
        recorder: *GlyphRecorder,
        delta: f32 = 0,
        pub const withAnimation = a.AnimationExt(Window, @This()).withAnimation;
        pub fn render(self: @This(), _: *Window, _: *App) Label {
            return .{ .label = .init("text", if (self.delta >= 0.5) @as([]const u8, "abc🎨") else "a"), .recorder = self.recorder };
        }
        fn transform(self: @This(), delta: f32) @This() {
            return .{ .recorder = self.recorder, .delta = delta };
        }
    };
    var recorder = GlyphRecorder{ .window = f.w };
    const component = Component{ .recorder = &recorder };
    _ = try f.w.draw(component.withAnimation("label", second, Component.transform));
    try t.expectEqual(1, recorder.count);
    try f.advance(500);
    _ = try f.w.draw(component.withAnimation("label", second, Component.transform));
    try t.expectEqual(4, recorder.count);
    try t.expectEqual(1, recorder.emoji);
}

test "animation random step boundaries agree with an independent elapsed-time lattice" {
    var rng = sched.SeededRng.init(0x8033604e);
    for (0..4000) |_| {
        const period = rng.range(1, 8_000_000_000);
        const steps = rng.range(1, 256);
        const elapsed = rng.range(0, 1_000_000_000_000);
        const motion = Animation.init(.fromNanoseconds(period)).repeat().withSteps(steps);
        const origin = std.Io.Timestamp.fromNanoseconds(12345);
        const now = origin.addDuration(.fromNanoseconds(elapsed));
        const frame = motion.frame(origin, now, .{});
        const step = elapsed * steps / period;
        const normalized = @as(f32, @floatFromInt(step % steps)) / @as(f32, @floatFromInt(steps));
        try t.expectEqual(normalized, frame.delta);
        const boundary: usize = @intCast(origin.durationTo(frame.next.at).nanoseconds);
        try t.expect(boundary > elapsed);
        try t.expect((boundary - 1) * steps / period == step);
        try t.expect(boundary * steps / period > step);
    }
    const max = std.math.maxInt(usize);
    const huge = Animation.init(.max).repeat().withSteps(max);
    const at = std.Io.Timestamp.fromNanoseconds(@divFloor(Duration.max.nanoseconds, 2));
    const frame = huge.frame(.zero, at, .{});
    try t.expectEqual(0.5, frame.delta);
    try t.expect(frame.next.at.nanoseconds > at.nanoseconds);
    try t.expectEqual(1, Animation.init(.fromNanoseconds(2)).withSteps(max).frame(.zero, .zero, .{}).next.at.nanoseconds);
}

test "animation invalid caps, fractional seconds, reversed clocks and saturated deadlines" {
    const ts0 = std.Io.Timestamp.zero;
    for ([_]f32{ 0, -1, std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |fps| {
        const animation = second.withMaxFps(1).withMaxFps(fps).withSteps(4).withSteps(0);
        try t.expectEqual(a.NextFrame.immediate, animation.frame(ts0, ts0, .{}).next);
    }
    try t.expectEqual(16_666_668, second.withMaxFps(60).frame(ts0, ts0, .{}).next.at.nanoseconds);
    try t.expectEqual(0, second.withMaxFps(std.math.floatMax(f32)).frame(ts0, ts0, .{}).next.at.nanoseconds);
    try t.expectEqual(Duration.max.nanoseconds, second.withMaxFps(std.math.floatMin(f32)).frame(ts0, ts0, .{}).next.at.nanoseconds);
    try t.expectEqual(0, second.frame(.fromNanoseconds(5), ts0, .{}).delta);
    try t.expectEqual(1, Animation.init(.fromSeconds(-1)).frame(ts0, ts0, .{}).delta);
    const end = std.Io.Timestamp.fromNanoseconds(Duration.max.nanoseconds - 1);
    try t.expectEqual(Duration.max.nanoseconds, second.withSteps(2).frame(end, end, .{}).next.at.nanoseconds);
    for ([_]f32{ 0, 0.25, 0.5, 0.75, 1 }) |delta| {
        try t.expectEqual(a.easing.pulsatingBetween(0.1, 0.8).sample(delta), second.withEasing(a.easing.pulsatingBetween(0.1, 0.8)).easing.sample(delta));
        try t.expectEqual(a.easing.heartbeat(delta), second.withEasing(a.easing.heartbeat).easing.sample(delta));
        try t.expectEqual(a.easing.easeOutQuint(delta), second.withEasing(a.easing.easeOutQuint).easing.sample(delta));
    }
}

test "animation spring propagators compose across all damping regimes and settle conservatively" {
    const time = @import("time.zig");
    var rng = sched.SeededRng.init(1918);
    for ([_]f32{ 4, 19.9999, 20, 20.0001, 40 }) |damping| {
        const config = a.SpringConfig.init(100, damping, 1);
        for (0..120) |_| {
            const state = a.SpringState{ .position = rng.rangeAs(f32, -3, 3), .velocity = rng.rangeAs(f32, -5, 5) };
            const first = rng.rangeAs(f32, 0, 0.1);
            const second_dt = rng.rangeAs(f32, 0, 0.1);
            const stepped = config.step(config.step(state, 7, first), 7, second_dt);
            const direct = config.step(state, 7, first + second_dt);
            try t.expectApproxEqAbs(direct.position, stepped.position, 0.0002);
            try t.expectApproxEqAbs(direct.velocity, stepped.velocity, 0.0002);
        }
        const start = a.SpringState{ .position = -2, .velocity = 4 };
        const duration = config.settleTime(start, 3, 0.001);
        try t.expect(duration.nanoseconds != Duration.max.nanoseconds);
        for ([_]f32{ 0, 0.1, 1 }) |offset| {
            try t.expect(config.isSettled(config.step(start, 3, time.seconds(duration) + offset), 3, 0.001));
        }
    }
    const config: a.SpringConfig = .init(100, 16, 1);
    const lag = @as(f32, -2 * 0.8 * 3 / 10.0);
    const ramp = config.stepRamp(.{ .position = lag, .velocity = 3 }, 0, 3, 0.25);
    try t.expectApproxEqAbs(0.75 + lag, ramp.position, 1e-5);
    try t.expectApproxEqAbs(3, ramp.velocity, 1e-5);
    try t.expect(!config.isSettled(.{ .position = 1, .velocity = 1 }, 1, 0.01));
    try t.expectEqual(Duration.max, a.SpringConfig.init(100, 0, 1).settleTime(.{}, 1, 0.001));
    try t.expectEqual(Duration.zero, config.settleTime(.{}, 0, 0.001));
    for ([_]f32{ -1, std.math.inf(f32), std.math.nan(f32) }) |epsilon| {
        try t.expect(!config.isSettled(.{}, 0, epsilon));
        try t.expectEqual(Duration.max, config.settleTime(.{}, 1, epsilon));
    }
}

test "animation phases map units, colors, reversed coordinates and coincident endpoints" {
    const P = a.AnimationPhase;
    const p = P.init(1.5);
    try t.expectEqual(15, p.interpolateBetween(.{ 1, 2 }, 10.0, 20.0));
    try t.expectEqual(10, p.interpolateBetweenClamped(.{ 2, 3 }, 10.0, 20.0));
    try t.expectEqual(25, p.interpolateBetween(.{ 3, 2 }, 10.0, 20.0));
    try t.expectEqual(10, p.interpolateBetween(.{ 2, 2 }, 10.0, 20.0));
    try t.expectEqual(20, p.interpolateBetween(.{ 1.5, 1.5 }, 10.0, 20.0));
    try t.expectEqual(1, p.clamp(.{ 1, 0 }).value);
    try t.expectEqual(px(25), p.interpolate(px(10), px(20)));
    try t.expectEqual(g.rems(2), p.interpolateClamped(g.rems(1), g.rems(2)));
    try t.expectEqual(g.rems(3), a.SpringTarget(g.Rems).resolve(.init(4), 3));
    try t.expectEqual(1.5, a.SpringTarget(P).target(p));
    try t.expectEqual(1.25, a.SpringTarget(bool).resolve(true, 1.25).value);
    const rgba = p.interpolate(c.Rgba{ .r = 1 }, .{ .b = 1 });
    try t.expectEqual(-0.5, rgba.r);
    try t.expectEqual(1.5, rgba.b);
    const hsla = P.init(0.5).interpolate(c.Hsla{ .h = 0.9, .s = 0.5, .l = 0.5, .a = 1 }, .{ .h = 0.1, .s = 1, .l = 0.75, .a = 0.5 });
    try t.expect(hsla.h < 1e-5 or 1 - hsla.h < 1e-5);
    try t.expect(hsla.s == 0.75 and hsla.l == 0.625 and hsla.a == 0.75);
}

test "animation chain owns curve snapshots, passes through empty input and recovers from allocation failure" {
    const Curve = struct {
        drops: *usize,
        pub fn sample(_: *const @This(), delta: f32) f32 {
            return delta + 1.25;
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var trace = Trace{};
    var drops: usize = 0;
    var fail = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, second.withOwnedEasing(fail.allocator(), Curve{ .drops = &drops }));
    _ = try f.w.draw(try a.withAnimations(Window, t.allocator, Empty{}, "empty", &.{}, &trace));
    try t.expectEqual(0, trace.count);
    var original = try second.withOwnedEasing(t.allocator, Curve{ .drops = &drops });
    try t.expectError(error.OutOfMemory, a.withAnimations(Window, fail.allocator(), Empty{}, "oom", &.{ original, second }, &trace));
    const wrapper = try a.withAnimations(Window, t.allocator, Empty{}, "owned", &.{ original, second }, &trace);
    var replacement = original.clone().withEasing(a.easing.linear);
    replacement.deinit();
    original.deinit();
    try t.expectEqual(0, drops);
    _ = try f.w.draw(wrapper);
    try t.expectEqualSlices(f32, &.{1.25}, trace.items());
    try t.expectEqual(1, drops);
}

test "animation unmount, closed windows, and clearing globals cancel pending foreground tasks" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var trace = Trace{};
    const capped = [_]Animation{second.repeat().withMaxFps(10)};
    try trace.draw(f.w, &capped);
    try f.advance(20);
    _ = try f.w.draw(Empty{});
    try t.expect(a.nextDeadline(&f.cx) == null);
    try f.advance(100);
    try t.expect(!f.w.dirty);
    for ([_]bool{ false, true }) |parked| {
        const other = try f.open();
        try trace.draw(other, &capped);
        if (parked) try f.advance(1);
        other.destroy();
        try f.advance(110);
        try t.expect(a.nextDeadline(&f.cx) == null);
    }
    try trace.draw(f.w, &capped);
    try f.advance(10);
    f.cx.clearGlobals();
    try f.advance(200);
    try t.expect(!f.w.dirty);
    // The default clock also supports hosts with their own platform timers.
    _ = try a.syncedAnimationEpoch(&f.cx);
    try trace.draw(f.w, &.{second.withMaxFps(std.math.floatMax(f32))});
    try t.expect(!f.w.dirty);
    try t.expectEqual(1, try a.pollTimers(&f.cx));
    try t.expect(f.w.dirty);
    try t.expectEqual(0, try a.pollTimers(&f.cx));
}

test "animation failed transformation and non-finite easing unwind state and owned children" {
    const Fault = struct {
        drops: *usize,
        pub fn call(_: *@This(), div: Div, _: f32) !Div {
            var owned = div;
            defer owned.deinit();
            return error.AnimatorFailed;
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
        fn nan(_: f32) f32 {
            return std.math.nan(f32);
        }
    };
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var drops: usize = 0;
    const animator = Fault{ .drops = &drops };
    try t.expectError(error.AnimatorFailed, f.w.draw(a.withAnimation(Window, try d.div(Window, t.allocator), "fault", second, animator)));
    try t.expectEqual(0, f.w.element_states.count());
    try t.expectEqual(1, drops);
    try t.expectError(error.NonFiniteAnimatedValue, f.w.draw(a.withAnimation(Window, try d.div(Window, t.allocator), "nan", second.withEasing(Fault.nan), animator)));
    try t.expectEqual(0, f.w.element_states.count());
    try t.expectEqual(2, drops);
    _ = try f.w.draw(Empty{});
    try t.expect(!f.w.invalid_frame);
}

test "animation request layout consumes once and frame rollback cancels an already scheduled timer" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const BadChild = struct {
        pub fn render(_: @This(), _: *Window, _: *App) error{LayoutFailed}!Empty {
            return error.LayoutFailed;
        }
        fn unchanged(child: @This(), _: f32) @This() {
            return child;
        }
        fn identity(parent: Div, _: f32) Div {
            return parent;
        }
        fn mustNotMap(_: Div) Div {
            @panic("mapper called after the child was consumed");
        }
    };
    const w = f.w;
    const failing = a.withAnimation(Window, BadChild{}, "bad", second.withSteps(2), BadChild.unchanged);
    try t.expectError(error.LayoutFailed, w.draw(failing));
    try t.expectEqual(0, w.element_states.count());
    try t.expect(a.nextDeadline(&f.cx) == null);
    _ = try w.draw(Empty{});
    try f.advance(500);
    try t.expect(!w.dirty);
    var scope = elements.ElementArenaScope.enter(&w.arena);
    defer scope.deinit();
    try w.rendered_frame.beginFrame();
    defer w.element_states.abortFrame() catch unreachable;
    var wrapper = a.withAnimation(Window, try d.div(Window, t.allocator), "once", .init(.zero), BadChild.identity);
    defer wrapper.deinit(t.allocator);
    try t.expectError(error.MissingAnimationId, wrapper.requestLayout(null, null, w, &f.cx));
    try w.element_id_stack.push(wrapper.id().?);
    defer _ = w.element_id_stack.pop();
    var id = try w.element_id_stack.globalId();
    defer id.deinit();
    var requested = try wrapper.requestLayout(&id, null, w, &f.cx);
    defer requested.state.deinit();
    try t.expectError(error.AnimationAlreadyRendered, wrapper.requestLayout(&id, null, w, &f.cx));
    wrapper = wrapper.mapElement(BadChild.mustNotMap);
    _ = try wrapper.child(Empty{});
}
