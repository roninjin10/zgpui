//! Observe a counter and batch two edits into one application transaction.
const std = @import("std");
const gpui = @import("zgpui");

const Counter = struct {
    value: usize = 0,

    fn increment(self: *Counter, cx: *gpui.Context(Counter)) void {
        self.value += 1;
        cx.notify();
    }
};

const Watch = struct {
    changes: usize = 0,
    latest: usize = 0,

    pub fn call(self: *Watch, target: *const gpui.Entity(Counter), app: *gpui.App) void {
        self.changes += 1;
        self.latest = target.read(app).value;
    }
};

pub fn main(init: std.process.Init) !void {
    var app = try gpui.App.init(init.gpa, init.io);
    defer app.deinit();
    var counter = try app.create(Counter{});
    defer counter.deinit();
    var watch = Watch{};
    var subscription = try app.observe(&counter, &watch);
    defer subscription.deinit();
    {
        app.startUpdate();
        defer app.finishUpdate();
        try counter.update(&app, Counter.increment);
        try counter.update(&app, Counter.increment);
    }
    try app.checkEffects();
    if (watch.changes != 1 or watch.latest != 2) return error.WrongDelivery;
    std.debug.print("count={d} notifications={d}\n", .{ watch.latest, watch.changes });
}
