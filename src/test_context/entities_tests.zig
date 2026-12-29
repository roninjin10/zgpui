//! Entity, stream and executor cases from GPUI app/test_context.rs and
//! app/test_app_context_tests.rs. Zig rewrite under Apache-2.0.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const app = @import("../app.zig");
const App = app.App;
const e = @import("../entity.zig");
const s = @import("../scheduler.zig");
const lib = @import("../testing.zig");
const Test = @import("../test_context.zig").TestAppContext;
const Context = app.Context(u32);
const Entity = e.Entity(u32);
const expect = t.expect;
const eq = t.expectEqual;

fn make(_: *Context) u32 {
    return 42;
}
fn read(n: *const u32, _: *const App) u32 {
    return n.*;
}
fn increment(n: *u32, cx: *Context) void {
    n.* += 1;
    cx.notify();
}
fn flush(_: *App) void {}
fn emit(_: *u32, cx: *Context) !void {
    cx.notify();
    try cx.emit(@as(u32, 1));
    try cx.emit(@as(u32, 2));
    cx.app.entities.clearAccessed();
}
fn noAccess(cx: *App) !void {
    var accessed = cx.entities.takeAccessed();
    defer accessed.deinit(cx.allocator);
    try eq(0, accessed.count());
}

test "context port typed entities, globals, leak baselines and wrong-app failures" {
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    var snapshot = try cx.leakDetectorSnapshot();
    defer snapshot.deinit();
    var handle = try cx.new(u32, make);
    try eq(1, try cx.newLeakCount(&snapshot));
    try eq(42, try handle.readWith(&cx, read));
    try handle.update(&cx, increment);
    try eq(43, try handle.readWith(&cx, read));
    var peer = try cx.newApp();
    defer peer.deinit();
    try t.expectError(error.WrongContext, peer.events(&handle, u32));
    try t.expectError(error.WrongContext, peer.notifications(&handle));
    try t.expectError(error.WrongContext, handle.readWith(&peer, read));
    handle.deinit();
    try cx.update(flush);
    try cx.assertNoNewLeaks(&snapshot);
    const Global = struct {
        text: []const u8,
        fn get(value: *const @This(), _: *const App) []const u8 {
            return value.text;
        }
        fn change(value: *@This(), _: *App) void {
            value.text = "world";
        }
    };
    try expect(!try cx.hasGlobal(Global));
    try expect(cx.tryReadGlobal(Global, Global.get) == null);
    try cx.setGlobal(Global{ .text = "hello" });
    try expect(try cx.hasGlobal(Global));
    try t.expectEqualStrings("hello", try cx.readGlobal(Global, Global.get));
    try cx.updateGlobal(Global, Global.change);
    try t.expectEqualStrings("world", cx.tryReadGlobal(Global, Global.get).?);
    try expect(!try peer.hasGlobal(Global));
}

test "context port streams do not access emitter, preserve order and drain on release or app drop" {
    for ([_]bool{ false, true }) |drop_app| {
        var cx = try Test.single(a, t.io);
        var handle = try cx.new(u32, make);
        try cx.update(struct {
            fn clear(target: *App) void {
                target.entities.clearAccessed();
            }
        }.clear);
        var pulses = try cx.notifications(&handle);
        defer pulses.deinit();
        var events = try cx.events(&handle, u32);
        defer events.deinit();
        try cx.update(noAccess);
        try expect(events.pollNext(.noop) == .pending);
        try handle.update(&cx, emit);
        try cx.update(noAccess);
        handle.deinit();
        if (drop_app) cx.deinit() else try cx.update(flush);
        defer if (!drop_app) cx.deinit();
        try expect(!events.isTerminated());
        try expect(pulses.pollNext(.noop).ready != null);
        try expect(pulses.pollNext(.noop).ready == null);
        try eq(1, events.pollNext(.noop).ready.?);
        try eq(2, events.pollNext(.noop).ready.?);
        try expect(events.pollNext(.noop).ready == null);
        try expect(events.pollNext(.noop).ready == null);
        try expect(events.isTerminated() and pulses.isTerminated());
    }
}

test "context port event clones transfer ownership and a failed clone ends after its queued prefix" {
    const Item = struct {
        count: *usize,
        fail: bool = false,
        pub fn clone(self: *const @This(), _: std.mem.Allocator) !@This() {
            if (self.fail) return error.CouldNotClone;
            self.count.* += 1;
            return self.*;
        }
        pub fn deinit(self: *@This()) void {
            self.count.* -= 1;
        }
    };
    const Emit = struct {
        count: *usize,
        pub fn call(self: *@This(), _: *u32, context: *Context) !void {
            for ([_]bool{ false, false, true, false }) |fail| {
                self.count.* += 1;
                try context.emit(Item{ .count = self.count, .fail = fail });
            }
        }
    };
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    var handle = try cx.new(u32, make);
    defer handle.deinit();
    var count: usize = 0;
    var output = Emit{ .count = &count };
    var events = try cx.events(&handle, Item);
    defer events.deinit();
    var discard = try cx.events(&handle, Item);
    try handle.update(&cx, &output);
    try eq(4, count);
    discard.deinit();
    try eq(2, count);
    for (0..2) |_| {
        var item = events.poll(.noop).ready.?;
        item.deinit();
    }
    try eq(0, count);
    try eq(error.CouldNotClone, events.poll(.noop).failed);
    try expect(events.isTerminated());
    try expect(events.poll(.noop).ready == null);
}

const CheckEmpty = struct {
    id: e.EntityId,
    pub fn call(self: *const @This(), cx: *const App) !void {
        inline for (.{ "observers", "event_listeners", "release_listeners" }) |name| {
            var removed = @field(cx, name).remove(self.id);
            defer removed.deinit();
            try expect(removed.next() == null);
        }
    }
};
fn never(_: *u32, _: *Context) bool {
    return false;
}

test "context port immediate cancellation unregisters event, notification and condition listeners" {
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    var handle = try cx.new(u32, make);
    defer handle.deinit();
    var pulses = try cx.notifications(&handle);
    var events = try cx.events(&handle, u32);
    pulses.deinit();
    events.deinit();
    const check = CheckEmpty{ .id = handle.entityId() };
    try cx.read(&check);
    var condition = try cx.condition(&handle, never);
    try expect(condition.poll(.noop) == .pending);
    condition.deinit();
    try cx.read(&check);
}

test "context port mutable condition waits for notifications, times out in 3s and fails on release" {
    const Pred = struct {
        calls: usize = 0,
        pub fn call(self: *@This(), value: *u32, _: *Context) bool {
            self.calls += 1;
            value.* += 1;
            return value.* >= 45;
        }
    };
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    var handle = try cx.new(u32, make);
    var pred = Pred{};
    var condition = try cx.condition(&handle, &pred);
    defer condition.deinit();
    try expect(condition.poll(.noop) == .pending);
    try expect(condition.poll(.noop) == .pending);
    try eq(1, pred.calls);
    try handle.update(&cx, increment);
    try expect(condition.poll(.noop) == .ready);
    try eq(2, pred.calls);
    try eq(45, try handle.readWith(&cx, read));
    var timeout = try cx.condition(&handle, never);
    defer timeout.deinit();
    const start = cx.backgroundExecutor().now();
    const ext = lib.TestForegroundExecutorExt.init(cx.foregroundExecutor().*);
    try t.expectError(error.Timeout, ext.blockTest(&timeout));
    try eq(std.Io.Duration.fromSeconds(3), start.durationTo(cx.backgroundExecutor().now()));
    try cx.read(&CheckEmpty{ .id = handle.entityId() });
    var released = try cx.condition(&handle, never);
    defer released.deinit();
    try expect(released.poll(.noop) == .pending);
    handle.deinit();
    try cx.update(flush);
    try eq(error.EntityReleased, released.poll(.noop).failed);
}

test "context port standalone tasks release entities before leak detection, including retained executors" {
    const Park = struct {
        pub const Output = void;
        entity: Entity,
        timer: s.Timer,
        dropped: *bool,
        pub fn poll(self: *@This(), w: s.Waker) s.Poll(void) {
            return self.timer.poll(w);
        }
        pub fn deinit(self: *@This()) void {
            self.timer.deinit();
            self.entity.deinit();
            self.dropped.* = true;
        }
    };
    var cx = try Test.single(a, t.io);
    var dropped = false;
    const bg = cx.executor();
    defer bg.deinit();
    var task = try cx.foregroundExecutor().spawn(Park{ .entity = try cx.new(u32, make), .timer = try bg.timer(.fromSeconds(30)), .dropped = &dropped });
    task.detach();
    try cx.runUntilParked();
    try expect(!dropped);
    cx.deinit();
    try expect(dropped);
}

test "context port clone identity, harness names, fresh sessions, schedule overrides and peer ownership" {
    var rt = try lib.newRuntime(a, t.io, 3085);
    defer rt.deinit();
    var cx = try Test.forTest(a, t.io, rt.scheduler(), "distinct");
    defer cx.deinit();
    var clone = cx.clone();
    defer clone.deinit();
    try expect(cx.foregroundExecutor() == clone.foregroundExecutor());
    try expect(cx.backgroundExecutor() == clone.backgroundExecutor());
    try expect(cx.scheduler() == clone.scheduler());
    try expect(cx.textSystem() == &cx.applicationHandle().cell.?.app.runtime.?.text_system);
    var other = try Test.forTest(a, t.io, rt.scheduler(), "distinct");
    defer other.deinit();
    var peer = try cx.newApp();
    defer peer.deinit();
    try t.expectEqualStrings("distinct", peer.testFunctionName().?);
    var joined = try Test.builder(a, t.io).withSeed(5).withScheduler(cx.scheduler()).build();
    defer joined.deinit();
    try expect(joined.testFunctionName() == null);
    var separate = try cx.newAppBuilder().withSeed(5).build();
    try expect(cx.scheduler() != separate.scheduler());
    try eq(5, separate.scheduler().seed);
    const apps = [_]*Test{ &cx, &other, &peer, &joined };
    for (apps, 0..) |item, i| {
        try expect(item.scheduler() == rt.scheduler());
        for (apps[0..i]) |prev| try expect(item.foregroundExecutor().inner.sessionId() != prev.foregroundExecutor().inner.sessionId());
    }
    const builder = separate.newAppBuilder();
    separate.deinit();
    var survivor = try builder.build();
    defer survivor.deinit();
    try survivor.advanceClock(.fromSeconds(1));
}

test "context port blocking work stays on owner unless explicitly enabled" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const Work = struct {
        pub const Output = std.Thread.Id;
        pub fn run(_: *@This()) std.Thread.Id {
            return std.Thread.getCurrentId();
        }
        pub fn poll(self: *@This(), _: s.Waker) s.Poll(Output) {
            return .{ .ready = self.run() };
        }
    };
    var cx = try Test.single(a, t.io);
    const scheduler = cx.scheduler().clone();
    defer scheduler.deinit();
    defer scheduler.joinBlocking();
    defer cx.deinit();
    const bg = cx.executor();
    defer bg.deinit();
    const ext = lib.TestBackgroundExecutorExt.init(bg);
    const caller = std.Thread.getCurrentId();
    ext.allowBlockingThreads();
    var plain = try bg.spawn(Work{});
    defer plain.deinit();
    try eq(caller, try bg.scheduler().blockOn(&plain));
    var worker = try cx.spawnBlocking(Work{});
    defer worker.deinit();
    ext.forbidBlockingThreads();
    try expect(try bg.scheduler().blockOn(&worker) != caller);
    for ([_]bool{ false, true }) |parking| {
        if (parking) ext.allowParking();
        defer if (parking) ext.forbidParking();
        var local = try cx.spawnBlocking(Work{});
        defer local.deinit();
        try eq(caller, try bg.scheduler().blockOn(&local));
    }
}

test "context port parked task can own an earlier app's last entity until its peer closes" {
    const Park = struct {
        pub const Output = void;
        handle: Entity,
        dropped: *bool,
        waiter: ?s.Waker = null,
        pub fn poll(self: *@This(), w: s.Waker) s.Poll(void) {
            if (self.waiter) |old| old.deinit();
            self.waiter = w.clone();
            return .pending;
        }
        pub fn deinit(self: *@This()) void {
            if (self.waiter) |old| old.deinit();
            self.handle.deinit();
            self.dropped.* = true;
        }
    };
    var cx = try Test.single(a, t.io);
    var peer = try cx.newApp();
    var dropped = false;
    var task = try cx.foregroundExecutor().spawn(Park{
        .handle = try cx.new(u32, make),
        .dropped = &dropped,
    });
    task.detach();
    try peer.runUntilParked();
    cx.deinit();
    try expect(!dropped);
    try peer.runUntilParked();
    try expect(!dropped);
    peer.deinit();
    try expect(dropped);
}

test "context port async subscription activates at the end of the enclosing update" {
    const Register = struct {
        handle: *Entity,
        pub fn call(self: *const @This(), target: *App) !@import("../test_context.zig").Events(u32) {
            return @import("../test_context.zig").Events(u32).init(target, self.handle);
        }
        fn drained(target: *const App) !void {
            try eq(0, target.pending.len);
        }
    };
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    var handle = try cx.new(u32, make);
    defer handle.deinit();
    var weak = cx.toAsync();
    defer weak.deinit();
    var events = try weak.tryUpdate(&Register{ .handle = &handle });
    defer events.deinit();
    try cx.read(Register.drained);
    try handle.update(&cx, emit);
    try eq(1, events.pollNext(.noop).ready.?);
    try eq(2, events.pollNext(.noop).ready.?);
}

test "context port randomized event bursts and polling preserve FIFO across entity release" {
    const Case = struct {
        const Send = struct {
            value: u32,
            pub fn call(self: *const @This(), _: *u32, context: *Context) !void {
                try context.emit(self.value);
            }
        };
        fn run(cx: *Test, _: u64) !void {
            const rng = cx.scheduler().rng();
            var handle = try cx.new(u32, make);
            var events = try cx.events(&handle, u32);
            defer events.deinit();
            var expected: [128]u32 = undefined;
            var consumed: usize = 0;
            for (&expected, 0..) |*value, i| {
                value.* = rng.random(u32);
                try handle.update(cx, &Send{ .value = value.* });
                if (rng.randomRatio(1, 4)) {
                    const end = rng.randomRange(consumed, i + 1);
                    while (consumed < end) : (consumed += 1) try eq(expected[consumed], events.pollNext(.noop).ready.?);
                    if (consumed == i + 1) try expect(events.pollNext(.noop) == .pending);
                }
            }
            handle.deinit();
            try cx.update(flush);
            for (expected[consumed..]) |value| try eq(value, events.pollNext(.noop).ready.?);
            try expect(events.isTerminated());
            try expect(events.pollNext(.noop).ready == null);
        }
    };
    try @import("../test_context.zig").runTest(a, t.io, "bursts", .{ .environment = .{}, .iterations = 12, .log_seeds = false }, Case.run);
}

test "context port opted-in blocking task can wait for the test thread" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const Gate = struct {
        const State = @This();
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        worker: std.Thread.Id = undefined,
        is_main: bool = true,
        const Work = struct {
            pub const Output = u32;
            gate: *State,
            bg: *const @import("../executor.zig").BackgroundExecutor,
            pub fn run(self: *@This()) u32 {
                self.gate.worker = std.Thread.getCurrentId();
                self.gate.is_main = self.bg.isMainThread();
                self.gate.entered.set(t.io);
                self.gate.release.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch return 0;
                return 42;
            }
        };
    };
    var cx = try Test.single(a, t.io);
    const scheduler = cx.scheduler().clone();
    defer scheduler.deinit();
    defer scheduler.joinBlocking();
    defer cx.deinit();
    var gate = Gate{};
    const ext = lib.TestBackgroundExecutorExt.init(cx.backgroundExecutor().*);
    ext.allowBlockingThreads();
    var task = try cx.spawnBlocking(Gate.Work{ .gate = &gate, .bg = cx.backgroundExecutor() });
    defer task.deinit();
    defer gate.release.set(t.io);
    ext.forbidBlockingThreads();
    try gate.entered.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try expect(gate.worker != std.Thread.getCurrentId() and !gate.is_main);
    gate.release.set(t.io);
    try eq(42, try cx.backgroundExecutor().scheduler().blockOn(&task));
}

test "context port releasing the last external context inside an update pins its runtime" {
    const Drop = struct {
        cx: *Test,
        pub fn call(self: *const @This(), target: *App) !void {
            self.cx.deinit();
            try expect(target.runtime != null);
            try target.setGlobal(@as(u32, 12));
        }
    };
    var cx = try Test.single(a, t.io);
    var weak = cx.toAsync();
    defer weak.deinit();
    try cx.update(&Drop{ .cx = &cx });
    try t.expectError(error.Released, weak.tryUpdate(flush));
}

test "context port condition starts its timeout on poll and yields after self notification" {
    const SelfNotify = struct {
        fn again(value: *u32, cx: *Context) bool {
            value.* += 1;
            cx.notify();
            return false;
        }
    };
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    var handle = try cx.new(u32, make);
    defer handle.deinit();
    var future = try cx.condition(&handle, SelfNotify.again);
    defer future.deinit();
    try cx.advanceClock(.fromSeconds(4));
    try expect(future.poll(.noop) == .pending);
    try eq(43, try handle.readWith(&cx, read));
    try cx.advanceClock(.fromSeconds(3));
    try eq(error.Timeout, future.poll(.noop).failed);
    try cx.read(&CheckEmpty{ .id = handle.entityId() });
}

test "context port void events remain distinct and drain after release" {
    const Send = struct {
        fn send(_: *u32, cx: *Context) !void {
            try cx.emit({});
            try cx.emit({});
        }
    };
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    var handle = try cx.new(u32, make);
    var events = try cx.events(&handle, void);
    defer events.deinit();
    try handle.update(&cx, Send.send);
    handle.deinit();
    try cx.update(flush);
    try expect(events.pollNext(.noop).ready != null);
    try expect(events.pollNext(.noop).ready != null);
    try expect(events.pollNext(.noop).ready == null);
    try expect(events.isTerminated());
}
