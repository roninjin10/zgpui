//! Entity ownership and detached subscriptions. Zig rewrite under Apache-2.0
//! of crates/gpui/examples/ownership_post.rs at 8033604e6b36.
//! A small readout keeps both entities alive for the shared window runner.
const std = @import("std");
const gpui = @import("zgpui");
const ui = @import("view_example/support.zig");
const App = gpui.App;
const Window = gpui.Window;
const CounterEntity = gpui.Entity(Counter);
const Change = struct { increment: usize };

const Counter = struct {
    count: usize,
    const Cx = gpui.Context(Counter);

    fn receive(self: *Counter, _: *const CounterEntity, event: *const Change, cx: *Cx) void {
        self.count += event.increment * 2;
        cx.notify();
    }

    fn increment(self: *Counter, cx: *Cx) !void {
        self.count += 2;
        cx.notify();
        try cx.emit(Change{ .increment = 2 });
    }

    const Subscribe = struct {
        counter: *const CounterEntity,
        pub fn call(job: *const Subscribe, cx: *Cx) !Counter {
            var subscription = try cx.subscribe(job.counter, Change, receive);
            subscription.detach();
            return .{ .count = job.counter.read(cx.app).count * 2 };
        }
    };
};

const Pair = struct {
    counter: CounterEntity,
    subscriber: CounterEntity,

    fn init(cx: *App, initial: usize) !Pair {
        var counter = try cx.create(Counter{ .count = initial });
        errdefer counter.deinit();
        const subscriber = try cx.new(Counter, &Counter.Subscribe{ .counter = &counter });
        return .{ .counter = counter, .subscriber = subscriber };
    }
    pub fn deinit(self: *Pair) void {
        self.subscriber.deinit();
        self.counter.deinit();
    }
    fn make(_: *Window, cx: *App) !gpui.Entity(Pair) {
        var pair = try init(cx, 0);
        errdefer pair.deinit();
        try pair.counter.update(cx, Counter.increment);
        return cx.create(pair);
    }
    pub fn render(self: *Pair, _: *Window, cx: *gpui.Context(Pair)) !gpui.Div(Window) {
        const a = cx.app.allocator;
        var root = (try gpui.div(Window, a)).sizeFull().bg(gpui.white()).flex().flexCol().gap2().itemsCenter().justifyCenter();
        errdefer root.deinit();
        root = root.child(try ui.label(a, @src(), "Counter {d}", .{self.counter.read(cx.app).count}));
        return root.child(try ui.label(a, @src(), "Subscriber {d}", .{self.subscriber.read(cx.app).count}));
    }

    fn verify(w: *Window, cx: *App) !void {
        var current = try w.root(Pair) orelse return error.MissingRoot;
        defer current.deinit();
        const pair = current.read(cx);
        if (pair.counter.read(cx).count != 2 or pair.subscriber.read(cx).count != 4) return error.ChangeNotDelivered;
    }
};

/// The outer application update delivers Change before the next frame.
pub fn launch(cx: *App, headless: bool) !void {
    const handle = try cx.openWindow(.{ .window_bounds = .centered(null, gpui.size(gpui.px(260), gpui.px(140)), cx.platform().displayContext()) }, Pair.make);
    const w = (try handle.erase().resolve(cx)).window;
    try w.onNextFrame(Pair.verify);
    if (!headless) cx.activate(true);
}

test "detached subscription doubles existing state and each change until subscriber release" {
    var app = try App.init(std.testing.allocator, std.testing.io);
    defer app.deinit();
    var counter = try app.create(Counter{ .count = 3 });
    defer counter.deinit();
    {
        var subscriber = try app.new(Counter, &Counter.Subscribe{ .counter = &counter });
        defer subscriber.deinit();
        try std.testing.expectEqual(6, subscriber.read(&app).count);
        try counter.update(&app, Counter.increment);
        try counter.update(&app, Counter.increment);
        try std.testing.expectEqual(14, subscriber.read(&app).count);
    }
    try app.flush();
    try counter.update(&app, Counter.increment);
    try app.flush();
    try std.testing.expectEqual(9, counter.read(&app).count);
}
