//! Interactive counter and deterministic GPUI tests. Zig rewrite under
//! Apache-2.0 of crates/gpui/examples/testing.rs at 8033604e6b36.
//! The two peers in the last tests only exchange in-memory messages.
const std = @import("std");
const gpui = @import("zgpui");
const ui = @import("view_example/support.zig");
const App = gpui.App;
const Window = gpui.Window;
const Div = gpui.Div(Window);
const px = gpui.px;
const rgb = gpui.rgb;
const Increment = gpui.UnitAction("counter::Increment");
const Decrement = gpui.UnitAction("counter::Decrement");
const CounterEvent = struct {};
const t = std.testing;

pub const Counter = struct {
    count: i32 = 0,
    focus_handle: gpui.FocusHandle,
    subscription: gpui.Subscription,
    const Cx = gpui.Context(Counter);

    fn init(cx: *Cx) !Counter {
        var focus = try cx.app.focusHandle();
        errdefer focus.deinit();
        return .{ .focus_handle = focus, .subscription = try cx.subscribeSelf(CounterEvent, onEvent) };
    }
    fn make(w: *Window, cx: *App) !gpui.Entity(Counter) {
        var counter = try cx.new(Counter, init);
        errdefer counter.deinit();
        try w.focus(&counter.read(cx).focus_handle, cx);
        return counter;
    }
    pub fn deinit(self: *Counter) void {
        self.subscription.deinit();
        self.focus_handle.deinit();
    }
    pub fn focusHandle(self: *const Counter, _: *const App) gpui.FocusHandle {
        return self.focus_handle.clone();
    }
    fn read(self: *const Counter, _: *const App) i32 {
        return self.count;
    }
    fn onEvent(self: *Counter, _: *const CounterEvent, cx: *Cx) void {
        self.count = 999;
        cx.notify();
    }
    fn increment(self: *Counter, _: *const Increment, _: *Window, cx: *Cx) !void {
        self.count += 1;
        cx.notify();
    }
    fn decrement(self: *Counter, _: *const Decrement, _: *Window, cx: *Cx) !void {
        self.count -= 1;
        cx.notify();
    }

    const Work = struct {
        pub const Output = void;
        target: gpui.WeakEntity(Counter),
        app: gpui.AsyncApp,
        reload: bool,
        pub fn poll(self: *Work, _: gpui.Waker) gpui.Poll(void) {
            self.target.update(&self.app, self) catch |err| switch (err) {
                error.EntityReleased, error.Released, error.Quitting => {},
                else => return .{ .failed = err },
            };
            return .{ .ready = {} };
        }
        pub fn call(self: *Work, counter: *Counter, cx: *Cx) void {
            counter.count = if (self.reload) counter.count + 50 else 100;
            cx.notify();
        }
        pub fn deinit(self: *Work) void {
            self.target.deinit();
            self.app.deinit();
        }
    };
    fn schedule(cx: *Cx, again: bool) !gpui.Task(void) {
        var work = Work{ .target = cx.weakEntity(), .app = cx.app.toAsync(), .reload = again };
        errdefer work.deinit();
        return cx.app.spawn(work);
    }
    fn load(_: *Counter, cx: *Cx) !gpui.Task(void) {
        return schedule(cx, false);
    }
    fn reload(_: *Counter, cx: *Cx) !void {
        var task = try schedule(cx, true);
        task.detach();
    }

    const Button = enum {
        decrement,
        increment,
        load,
        reload,
        fn handler(comptime button: Button) fn (*Counter, *const gpui.ClickEvent, *Window, *Cx) anyerror!void {
            return struct {
                fn click(self: *Counter, _: *const gpui.ClickEvent, w: *Window, cx: *Cx) !void {
                    switch (button) {
                        .decrement => try self.decrement(&.{}, w, cx),
                        .increment => try self.increment(&.{}, w, cx),
                        .load => {
                            var task = try self.load(cx);
                            task.detach();
                        },
                        .reload => try self.reload(cx),
                    }
                }
            }.click;
        }
        fn build(comptime button: Button, cx: *Cx) !Div {
            const caption = switch (button) {
                .decrement => "−",
                .increment => "+",
                .load => "Load",
                .reload => "Reload",
            };
            const hover = gpui.styled(gpui.StyleRefinement{}).bg(rgb(0x45475a)).finish();
            return (try Div.init(cx.app.allocator)).id(@tagName(button)).role(.button).ariaLabel(@tagName(button))
                .px4().py2().bg(rgb(0x313244)).hover(hover).roundedMd().cursorPointer().textColor(rgb(0xcdd6f4))
                .onClick(ui.listen(cx.handle, gpui.ClickEvent, button.handler())).child(gpui.text(@src(), caption));
        }
    };
    fn row(cx: *Cx, comptime left: Button, comptime right: Button) !Div {
        var result = (try Div.init(cx.app.allocator)).flex().gap2();
        errdefer result.deinit();
        result = result.child(try left.build(cx));
        return result.child(try right.build(cx));
    }
    pub fn render(self: *Counter, _: *Window, cx: *Cx) !Div {
        const a = cx.app.allocator;
        var root = (try Div.init(a)).id("counter").keyContext("Counter").trackFocus(&self.focus_handle)
            .onAction(Increment, ui.listen(cx.handle, Increment, increment))
            .onAction(Decrement, ui.listen(cx.handle, Decrement, decrement))
            .flex().flexCol().gap4().bg(rgb(0x1e1e2e)).sizeFull().justifyCenter().itemsCenter();
        errdefer root.deinit();
        {
            var count = (try Div.init(a)).id("count").role(.status).text3xl().textColor(rgb(0xcdd6f4));
            errdefer count.deinit();
            root = root.child(count.child(try ui.label(a, @src(), "{d}", .{self.count})));
        }
        root = root.child(try row(cx, .decrement, .increment));
        root = root.child(try row(cx, .load, .reload));
        return root.child((try Div.init(a)).textSm().textColor(rgb(0x6c7086)).child(gpui.text(@src(), "Press ↑/↓ or click buttons")));
    }
};

fn bindKeys(cx: *App) !void {
    try ui.bind(cx, "up", Increment, "Counter");
    try ui.bind(cx, "down", Decrement, "Counter");
}

fn buttonCenters(w: *Window, _: *App) ![4]ui.Point {
    var centers: [4]ui.Point = undefined;
    var count: usize = 0;
    for (w.pointer.frame.hitboxes.items) |hit| {
        if (hit.bounds.size.width.value >= w.viewportSize().width.value or hit.bounds.size.height.value < 16) continue;
        if (count == centers.len) return error.UnexpectedButton;
        centers[count] = hit.bounds.center();
        count += 1;
    }
    if (count != centers.len) return error.MissingButton;
    return centers;
}

/// Open the focused counter and exercise both input routes in virtual windows.
pub fn launch(cx: *App, headless: bool) !void {
    try bindKeys(cx);
    const handle = try cx.openWindow(.{ .window_bounds = .centered(null, gpui.size(px(300), px(200)), cx.platform().displayContext()) }, Counter.make);
    if (!headless) return cx.activate(true);
    const w = (try handle.erase().resolve(cx)).window;
    try ui.key(w, "up");
    if ((try handle.read(cx)).count != 1) return error.IncrementFailed;
    try ui.key(w, "down");
    if ((try handle.read(cx)).count != 0) return error.DecrementFailed;
    const centers = try buttonCenters(w, cx);
    try ui.click(w, centers[0]);
    if ((try handle.read(cx)).count != -1) return error.MinusClickFailed;
    try ui.click(w, centers[1]);
    if ((try handle.read(cx)).count != 0) return error.PlusClickFailed;
}

test "events run after the update releases its lease" {
    var cx = try gpui.TestAppContext.single(t.allocator, t.io);
    defer cx.deinit();
    var counter = try cx.new(Counter, Counter.init);
    defer counter.deinit();
    const Edit = struct {
        fn set(model: *Counter, _: *Counter.Cx) void {
            model.count = 42;
        }
        fn emit(model: *Counter, context: *Counter.Cx) !void {
            try context.emit(CounterEvent{});
            try t.expectEqual(42, model.count);
        }
    };
    try counter.update(&cx, Edit.set);
    try t.expectEqual(42, try counter.readWith(&cx, Counter.read));
    try counter.update(&cx, Edit.emit);
    try t.expectEqual(999, try counter.readWith(&cx, Counter.read));
}

test "focus dispatch, contextual keys and all four buttons use the rendered tree" {
    var cx = try gpui.TestAppContext.single(t.allocator, t.io);
    defer cx.deinit();
    try cx.update(bindKeys);
    const h = try cx.openHeadlessWindow(.init(px(300), px(200)), Counter.make);
    var visual = gpui.VisualTestContext.fromWindow(h.erase(), &cx);
    defer visual.deinit();
    const Dispatch = struct {
        fn viaFocus(w: *Window, app: *App) !void {
            var current = try w.root(Counter) orelse return error.MissingRoot;
            defer current.deinit();
            const counter = current.read(app);
            try counter.focus_handle.dispatchAction(.unit("counter::Increment"), w.keyboard.tree);
        }
    };
    try visual.update(Dispatch.viaFocus);
    try t.expectEqual(1, try cx.readWindow(h, Counter.read));
    try visual.simulateKeystrokes("down down");
    try t.expectEqual(-1, try cx.readWindow(h, Counter.read));
    const centers = try visual.update(buttonCenters);
    for (centers, [_]i32{ -2, -1, 100, 150 }) |p, expected| {
        try visual.simulateClick(p, .{});
        try visual.runUntilParked();
        try t.expectEqual(expected, try cx.readWindow(h, Counter.read));
    }
}

test "awaited load and detached reload run only on a scheduler turn" {
    var cx = try gpui.TestAppContext.single(t.allocator, t.io);
    defer cx.deinit();
    var counter = try cx.new(Counter, Counter.init);
    defer counter.deinit();
    var task = try counter.update(&cx, Counter.load);
    defer task.deinit();
    try gpui.TestForegroundExecutorExt.init(cx.foregroundExecutor().*).blockTest(&task);
    try t.expectEqual(100, try counter.readWith(&cx, Counter.read));
    try counter.update(&cx, Counter.reload);
    try t.expectEqual(100, try counter.readWith(&cx, Counter.read));
    try cx.runUntilParked();
    try t.expectEqual(150, try counter.readWith(&cx, Counter.read));
}

test "accessibility advertises all four buttons and dispatches a click to the counter" {
    const Buttons = struct {
        fn clickPlus(w: *Window, _: *App) !void {
            const tree = w.a11y.lastA11yTreeUpdate() orelse return error.MissingTree;
            const names = [_][]const u8{ "decrement", "increment", "load", "reload" };
            var i: usize = 0;
            for (tree.nodes) |entry| {
                if (entry.node.role != .button) continue;
                try t.expect(i < names.len);
                try t.expectEqualStrings(names[i], entry.node.label orelse return error.MissingLabel);
                try t.expect(entry.node.supportsAction(.click));
                if (i == 1) {
                    var cb = w.a11y.callbacks(null) orelse return error.MissingAdapter;
                    defer cb.deinit();
                    try cb.action(.{ .target_node = entry.id, .action = .click });
                    w.refresh();
                }
                i += 1;
            }
            try t.expectEqual(names.len, i);
        }
    };
    var cx = try gpui.TestAppContext.single(t.allocator, t.io);
    defer cx.deinit();
    const h = try cx.openHeadlessWindow(.init(px(300), px(200)), Counter.make);
    var visual = gpui.VisualTestContext.fromWindow(h.erase(), &cx);
    defer visual.deinit();
    try visual.simulateAccessibilityActivation();
    try visual.runUntilParkedWithFrame();
    try visual.update(Buttons.clickPlus);
    try visual.runUntilParkedWithFrame();
    try t.expectEqual(1, try cx.readWindow(h, Counter.read));
}

test "pending load and detached reload let their last counter handle go" {
    var cx = try gpui.TestAppContext.single(t.allocator, t.io);
    defer cx.deinit();
    var task: gpui.Task(void) = undefined;
    var target: gpui.WeakEntity(Counter) = undefined;
    {
        var counter = try cx.new(Counter, Counter.init);
        defer counter.deinit();
        try counter.update(&cx, Counter.reload);
        task = try counter.update(&cx, Counter.load);
        target = counter.downgrade();
    }
    defer target.deinit();
    defer task.deinit();
    try t.expect(!target.isUpgradable());
    try gpui.TestForegroundExecutorExt.init(cx.foregroundExecutor().*).blockTest(&task);
    try cx.runUntilParked();
    try t.expect(!target.isUpgradable());
}

test "allow parking while a one-shot result arrives from another thread" {
    const OneShot = struct {
        pub const Output = u32;
        armed: std.Io.Event = .unset,
        waker: gpui.Waker = .noop,
        result: std.atomic.Value(u32) = .init(0),
        pub fn poll(self: *@This(), waker: gpui.Waker) gpui.Poll(u32) {
            const result = self.result.load(.acquire);
            if (result != 0) return .{ .ready = result };
            if (!self.armed.isSet()) {
                self.waker = waker.clone();
                self.armed.set(t.io);
            }
            return .pending;
        }
        fn send(self: *@This()) void {
            self.armed.waitUncancelable(t.io);
            t.io.sleep(.fromMilliseconds(5), .awake) catch {};
            self.result.store(42, .release);
            self.waker.wake();
        }
    };
    var cx = try gpui.TestAppContext.single(t.allocator, t.io);
    defer cx.deinit();
    cx.scheduler().allowParking();
    var channel = OneShot{};
    const thread = try std.Thread.spawn(.{}, OneShot.send, .{&channel});
    defer {
        channel.armed.set(t.io);
        thread.join();
    }
    try t.expectEqual(42, try cx.foregroundExecutor().blockOn(&channel));
}

test "ten seeded sequences of one hundred window entity updates" {
    for (0..10) |seed| {
        var rng = std.Random.DefaultPrng.init(seed);
        var cx = try gpui.TestAppContext.builder(t.allocator, t.io).withSeed(seed).build();
        defer cx.deinit();
        var visual = try cx.addEmptyWindow();
        defer visual.deinit();
        var counter = try visual.new(Counter, Counter.init);
        defer counter.deinit();
        var expected: i32 = 0;
        const Change = struct {
            up: bool,
            pub fn call(self: *const @This(), model: *Counter, w: *Window, context: *Counter.Cx) !void {
                if (self.up) try model.increment(&.{}, w, context) else try model.decrement(&.{}, w, context);
            }
        };
        for (0..100) |_| {
            const up = rng.random().boolean();
            expected += if (up) @as(i32, 1) else -1;
            try counter.updateIn(&visual, &Change{ .up = up });
        }
        try t.expectEqual(expected, try counter.readWith(&cx, Counter.read));
    }
}

// Each peer has a separate GPUI application, sharing a deterministic
// dispatcher. The simulated background sends can run in either order.
const Network = struct {
    mutex: std.Io.Mutex = .init,
    ordering: std.ArrayList(i32) = .empty,
    inbox: [2]std.ArrayList(i32) = .{ .empty, .empty },
    fn deinit(self: *Network) void {
        self.ordering.deinit(t.allocator);
        for (&self.inbox) |*queue| queue.deinit(t.allocator);
    }
    const Send = struct {
        pub const Output = void;
        net: *Network,
        peer: u1,
        delta: i32,
        pub fn poll(self: *Send, _: gpui.Waker) gpui.Poll(void) {
            const net = self.net;
            net.mutex.lockUncancelable(t.io);
            defer net.mutex.unlock(t.io);
            net.ordering.appendAssumeCapacity(self.delta);
            net.inbox[self.peer].appendAssumeCapacity(self.delta);
            return .{ .ready = {} };
        }
    };
    const Peer = struct {
        count: i32 = 0,
        net: *Network,
        id: u1,
        fn read(self: *const Peer, _: *const App) i32 {
            return self.count;
        }
        fn sync(self: *Peer, _: *gpui.Context(Peer)) void {
            self.net.mutex.lockUncancelable(t.io);
            defer self.net.mutex.unlock(t.io);
            const queue = &self.net.inbox[self.id];
            for (queue.items) |delta| self.count += delta;
            queue.clearRetainingCapacity();
        }
        const IncrementBy = struct {
            delta: i32,
            pub fn call(self: *const @This(), peer: *Peer, cx: *gpui.Context(Peer)) !void {
                const bg = cx.app.backgroundExecutor();
                defer bg.deinit();
                var task = try bg.spawn(Send{ .net = peer.net, .peer = ~peer.id, .delta = self.delta });
                peer.count += self.delta;
                task.detach();
            }
        };
    };

    fn exercise(seed: u64, single: bool) !bool {
        var rng = std.Random.DefaultPrng.init(seed);
        const n = if (single) 1 else rng.random().intRangeLessThan(usize, 3, 8);
        var net = Network{};
        defer net.deinit();
        try net.ordering.ensureTotalCapacity(t.allocator, n);
        for (&net.inbox) |*queue| try queue.ensureTotalCapacity(t.allocator, n);
        var a = try gpui.TestAppContext.builder(t.allocator, t.io).withSeed(seed).build();
        defer a.deinit();
        var b = try a.newApp();
        defer b.deinit();
        var first = try a.create(Peer{ .net = &net, .id = 0 });
        defer first.deinit();
        var second = try b.create(Peer{ .net = &net, .id = 1 });
        defer second.deinit();
        var expected: i32 = 0;
        for (0..n) |i| {
            const op = Peer.IncrementBy{ .delta = if (single) 42 else @intCast(i) };
            expected += op.delta;
            if (single or rng.random().boolean()) try second.update(&b, &op) else try first.update(&a, &op);
        }
        if (single) {
            try t.expectEqual(0, try first.readWith(&a, Peer.read));
            try t.expectEqual(42, try second.readWith(&b, Peer.read));
        }
        try t.expectEqual(0, net.ordering.items.len);
        if (single) try b.runUntilParked() else try a.runUntilParked();
        try first.update(&a, Peer.sync);
        try second.update(&b, Peer.sync);
        try t.expectEqual(expected, try first.readWith(&a, Peer.read));
        try t.expectEqual(expected, try second.readWith(&b, Peer.read));
        try t.expectEqual(n, net.ordering.items.len);
        var reordered = false;
        if (!single) {
            for (net.ordering.items, 0..) |value, i| {
                if (value != i) reordered = true;
                try t.expectEqual(1, std.mem.countScalar(i32, net.ordering.items, @intCast(i)));
            }
        }
        return reordered;
    }
};

test "a background delta crosses apps only when the receiver drains its queue" {
    _ = try Network.exercise(0, true);
}
test "ten shared-dispatcher interleavings preserve every delta once" {
    var changed = false;
    for (0..10) |seed| changed = try Network.exercise(seed, false) or changed;
    try t.expect(changed);
}
