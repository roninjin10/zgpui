//! Integration tests for the Apache-2.0 Zig rewrite of gpui.rs, global.rs
//! and crates/gpui_macros/tests/derive_context.rs.
const std = @import("std");
const t = std.testing;
const p = @import("../app_context.zig");
const app = @import("../app.zig");
const App = app.App;
const Context = app.Context;
const e = @import("../entity.zig");
const gp = @import("../application.zig");
const wc = @import("../window_context.zig");
const Window = @import("../window.zig").Window;
const test_context = @import("../test_context.zig");
const visual = @import("../visual_test_context.zig");
const bench = @import("../bench_context.zig");

const Counter = struct {
    pub const gpui_global: p.Global = .{};
    value: u32 = 1,
    fn read(self: *const Counter, _: *const App) u32 {
        return self.value;
    }
};

fn build(_: *Context(u32)) u32 {
    return 1;
}

fn read(value: *const u32, _: *const App) u32 {
    return value.*;
}

fn increment(value: *u32, _: *Context(u32)) u32 {
    value.* += 1;
    return value.*;
}

test "app protocols check built-in context types" {
    @setEvalBranchQuota(10000);
    inline for (.{ App, Context(u8), app.ApplicationHandle, app.AsyncApp, wc.WindowContext, wc.StrongWindowContext, wc.ScopedWindowContext, gp.AsyncWindowContext, test_context.TestAppContext, test_context.VisualTestContext, visual.VisualTestAppContext, bench.BenchAppContext, bench.BenchWindowContext }) |C| {
        try t.expect(comptime p.isAppContext(C));
        _ = p.AppContext(C);
    }
}

test "app protocols basic direct entity and global access" {
    var a = try App.init(t.allocator, t.io);
    defer a.deinit();
    const cx = p.appContext(&a);
    var entity = try cx.new(u32, build);
    defer entity.deinit();
    try t.expectEqual(2, try entity.update(&cx, increment));
    try t.expectEqual(2, try entity.readWith(&cx, read));
    try p.GlobalContext(App).setGlobal(&a, Counter{});
    try t.expectEqual(1, try cx.readGlobal(Counter, Counter.read));
}

fn Borrowed(comptime T: type) type {
    return struct {
        owner: *App,
        extra: T,
        pub const gpui_context = p.DeriveAppContext(@This(), "owner");
        pub const borrowMut = gpui_context.borrowMut;
    };
}

const Pair = struct {
    owner: *App,
    surface: *Window,
    pub const gpui_context = p.DeriveWindowContext(@This(), "owner", "surface");
};

test "app protocols reject invalid receivers, delegates and marker declarations" {
    @setEvalBranchQuota(10000);
    const Missing = struct { owner: *App };
    const Bad = struct {
        owner: *const App,
        surface: ?*Window,
        pub const gpui_global = true;
        pub const gpui_events = .{ u32, 12 };
        pub fn borrowMut(_: *@This()) *const App {
            unreachable;
        }
        pub fn readApp(_: *@This(), _: anytype) void {}
        pub fn updateApp(_: *@This(), _: anytype) void {}
    };
    const IgnoresCallback = struct {
        pub fn readApp(_: *const @This(), _: anytype) void {}
        pub fn updateApp(_: *@This(), _: anytype) void {}
    };
    inline for (.{ u32, void, []App, *allowzero App, *volatile App, Missing, Bad, IgnoresCallback }) |C| {
        try t.expect(comptime !p.isAppContext(C));
        try t.expect(comptime !p.isGlobalContext(C));
        try t.expect(comptime !p.isWindowContext(C));
    }
    inline for (.{ app.ApplicationHandle, app.AsyncApp, wc.WindowContext, gp.AsyncWindowContext, wc.StrongWindowContext, test_context.TestAppContext, test_context.VisualTestContext, visual.VisualTestAppContext, *const App }) |C|
        try t.expect(comptime !p.isGlobalContext(C));
    inline for (.{ App, Context(u32), wc.ScopedWindowContext, Borrowed(u8), Pair }) |C|
        try t.expect(comptime p.isGlobalContext(C));
    inline for (.{ Pair, wc.WindowContext, gp.AsyncWindowContext, wc.StrongWindowContext, wc.ScopedWindowContext, test_context.VisualTestContext, bench.BenchWindowContext }) |C|
        try t.expect(comptime p.isWindowContext(C));
    try t.expect(comptime !p.isWindowContext(App));
    try t.expect(comptime !p.isGlobal(Bad));
    try t.expect(comptime !p.isEventEmitter(Bad, u32));
    try t.expect(comptime !p.isGlobal(u8));
    try t.expect(comptime !p.isEventEmitter(u8, u8));
    try t.expect(comptime p.isGlobal(Counter));
    try t.expect(comptime p.isGlobal(@import("../colors.zig").GlobalColors));
    try t.expect(comptime !p.canDeriveAppContext(Bad, "owner"));
    try t.expect(comptime !p.canDeriveAppContext(Missing, "other"));
    try t.expect(comptime !p.canDeriveWindowContext(Missing, "owner", "surface"));
    try t.expect(comptime !p.canDeriveWindowContext(Pair, "other", "surface"));
    try t.expect(comptime !p.canDeriveWindowContext(Pair, "owner", "owner"));
    try t.expect(comptime !p.canDeriveWindowContext(struct { owner: *App, surface: *const Window }, "owner", "surface"));
    try t.expect(comptime p.canDeriveWindowContext(Pair, "owner", "surface"));
    try t.expect(comptime p.DeriveVisualContext(Pair, "owner", "surface") == Pair.gpui_context);
    try t.expect(comptime p.BorrowAppContext(App) == p.GlobalContext(App));
    try t.expect(comptime !std.meta.hasFn(p.AppContext(app.AsyncApp), "borrowMut"));
    try t.expect(comptime !std.meta.hasFn(p.AppContext(*const App), "borrowMut"));
    try t.expect(comptime !std.meta.hasFn(p.AppContext(App), "windowHandle"));
}

test "app protocols derived app permits direct leases and nested scoped access" {
    const B = Borrowed(u32);
    var a = try App.init(t.allocator, t.io);
    defer a.deinit();
    var provider = B{ .owner = &a, .extra = 3 };
    const cx = p.appContext(&provider);
    try t.expect(cx.borrow() == &a and cx.borrowMut() == &a);
    var entity = try cx.new(u32, build);
    defer entity.deinit();
    {
        var direct = try entity.asMut(&provider);
        defer direct.deinit();
        direct.getMut().* += 1;
        try t.expectError(error.AlreadyLeased, cx.readEntity(&entity, read));
        try t.expectError(error.AlreadyLeased, cx.updateEntity(&entity, increment));
    }
    const Add = struct {
        target: *const e.Entity(u32),
        pub fn call(self: *const @This(), owner: *App) !u32 {
            try t.expectEqual(1, owner.depth);
            return self.target.update(owner, increment);
        }
    };
    try t.expectEqual(3, try cx.updateApp(&Add{ .target = &entity }));
    const shared = p.appContext(@as(*const B, &provider));
    try t.expectEqual(3, try shared.readEntity(&entity, read));
    try t.expectEqual(0, shared.readApp(depth));
    {
        var direct = try entity.asMut(&cx);
        defer direct.deinit();
        direct.getMut().* += 1;
    }
    try t.expectEqual(4, entity.read(&a).*);
    try a.checkEffects();
}

fn depth(cx: *const App) usize {
    return cx.depth;
}

test "app protocols read does not flush, outer update flushes FIFO even on callback error" {
    var a = try App.init(t.allocator, t.io);
    defer a.deinit();
    const Job = struct {
        log: *u32,
        pub fn call(self: *const @This(), target: *App) void {
            std.debug.assert(target.depth != 0);
            self.log.* = self.log.* * 10 + 1;
        }
        fn fail(target: *App) !void {
            try t.expectEqual(1, target.depth);
            return error.Rejected;
        }
    };
    var log: u32 = 0;
    try a.deferCallback(Job{ .log = &log });
    const cx = p.appContext(&a);
    try t.expectEqual(0, cx.readApp(depth));
    try t.expectEqual(0, log);
    try t.expectError(error.Rejected, cx.updateApp(Job.fail));
    try t.expectEqual(1, log);
    a.startUpdate();
    try a.deferCallback(Job{ .log = &log });
    var slot = try cx.reserveEntity(u32);
    defer slot.deinit();
    try t.expectEqual(1, cx.readApp(depth));
    try t.expectEqual(1, log);
    a.finishUpdate();
    try t.expectEqual(11, log);
    try a.checkEffects();
}

test "app protocols reserve, wrong app, retry failed build, consume exactly once and release" {
    var first = try app.ApplicationHandle.init(t.allocator, t.io);
    defer first.deinit();
    var second = try app.ApplicationHandle.init(t.allocator, t.io);
    defer second.deinit();
    var weak = first.toAsync();
    defer weak.deinit();
    const owner = p.appContext(&first);
    const peer = p.appContext(&second);
    const cx = p.appContext(&weak);
    var slot = try cx.reserveEntity(u32);
    defer slot.deinit();
    const id = slot.entityId();
    var before = try slot.clone();
    defer before.deinit();
    try t.expectError(error.NotInserted, owner.readEntity(&before, read));
    const Builder = struct {
        expected: e.EntityId,
        calls: usize = 0,
        pub fn call(self: *@This(), context: *Context(u32)) !u32 {
            self.calls += 1;
            try t.expect(self.expected.eql(context.entityId()));
            const inner = p.appContext(context);
            try t.expect(inner.borrow() == context.app and inner.borrowMut() == context.app);
            try t.expectError(error.NotInserted, inner.readEntity(context.handle, read));
            if (self.calls == 1) return error.BuildRejected;
            return 17;
        }
    };
    var builder = Builder{ .expected = id };
    try t.expectError(error.WrongContext, peer.insertEntity(&slot, &builder));
    try t.expectEqual(0, builder.calls);
    try t.expectError(error.BuildRejected, owner.insertEntity(&slot, &builder));
    try t.expect(slot.entityId().eql(id));
    var entity = try cx.insertEntity(&slot, &builder);
    defer entity.deinit();
    try t.expectError(error.SlotConsumed, owner.insertEntity(&slot, &builder));
    try t.expectEqual(2, builder.calls);
    try t.expectEqual(17, try before.readWith(&cx, read));
    try t.expectError(error.WrongContext, peer.readEntity(&entity, read));
    try t.expectError(error.WrongContext, peer.updateEntity(&entity, increment));
    var weak_entity = entity.downgrade();
    defer weak_entity.deinit();
    try t.expectEqual(18, try weak_entity.update(&owner, increment));
    before.deinit();
    entity.deinit();
    try t.expectError(error.EntityReleased, cx.readEntity(&entity, read));
    try t.expectError(error.EntityReleased, weak_entity.readWith(&cx, read));
}

test "app protocols checked lifetimes, nested reads, exclusive updates, shutdown and released handles" {
    var owner = try app.ApplicationHandle.init(t.allocator, t.io);
    defer owner.deinit();
    var weak = owner.toAsync();
    defer weak.deinit();
    const cx = p.appContext(&weak);
    const Probe = struct {
        weak: *app.AsyncApp,
        calls: u32 = 0,

        pub fn call(self: *@This(), _: *const App) !usize {
            self.calls += 1;
            const scoped = p.appContext(self.weak);
            try t.expectError(error.Borrowed, scoped.new(u32, build));
            return scoped.readApp(depth);
        }

        fn exclusive(target: *App) !void {
            var handle = target.toAsync();
            defer handle.deinit();
            const nested = p.appContext(&handle);
            try t.expectError(error.Borrowed, nested.readApp(depth));
            try t.expectError(error.Borrowed, nested.reserveEntity(u32));
            return error.Expected;
        }
    };
    var probe = Probe{ .weak = &weak };
    const strong = p.appContext(@as(*const app.ApplicationHandle, &owner));
    try t.expectEqual(0, try strong.readApp(&probe));
    try t.expectError(error.Expected, cx.updateApp(Probe.exclusive));
    try t.expectEqual(0, try cx.readApp(depth));
    try t.expect(weak.lastConflict() != null);
    try owner.beginShutdown();
    try t.expectError(error.Quitting, cx.readApp(&probe));
    try t.expectError(error.Quitting, strong.new(u32, build));
    try t.expectError(error.Quitting, cx.readGlobal(Counter, Counter.read));
    owner.deinit();
    try t.expectError(error.Released, cx.readApp(&probe));
    try t.expectError(error.Released, strong.readApp(&probe));
    try t.expectError(error.Released, cx.reserveEntity(u32));
    try t.expectEqual(1, probe.calls);
}

test "app protocols checked callback may drop the last strong owner" {
    var owner = try app.ApplicationHandle.init(t.allocator, t.io);
    defer owner.deinit();
    var weak = owner.toAsync();
    defer weak.deinit();
    const Release = struct {
        handle: *app.ApplicationHandle,
        pub fn call(self: *const @This(), target: *App) !u32 {
            self.handle.deinit();
            var entity = try p.appContext(target).new(u32, build);
            defer entity.deinit();
            return entity.read(target).*;
        }
    };
    const cx = p.appContext(&weak);
    try t.expectEqual(1, try cx.updateApp(&Release{ .handle = &owner }));
    try t.expectError(error.Released, cx.readApp(depth));
}

test "app protocols global helpers preserve user context, nested leases, failure and observer ordering" {
    const B = Borrowed(u32);
    const Hooks = struct {
        seen: u32 = 0,
        value: u32 = 0,
        pub fn call(self: *@This(), cx: *App) void {
            self.seen += 1;
            self.value = p.ReadGlobal(Counter).global(cx).value;
        }
        fn add(counter: *Counter, cx: *B) u32 {
            counter.value += cx.extra;
            return counter.value;
        }
        fn fail(counter: *Counter, cx: *B) anyerror!void {
            cx.extra = 5;
            counter.value += 10;
            try t.expectError(error.AlreadyLeased, p.UpdateGlobal(Counter).setGlobal(cx, .{}));
            try t.expectError(error.AlreadyLeased, p.UpdateGlobal(Counter).updateGlobal(cx, add));
            try t.expectError(error.AlreadyLeased, p.GlobalContext(B).updateDefaultGlobal(cx, Counter, add));
            try t.expectError(error.MissingGlobal, p.appContext(cx).readGlobal(Counter, Counter.read));
            // Grow the backing table while Counter is checked out.
            inline for (1..21) |n| try cx.owner.setGlobal(@as([n]u8, @splat(1)));
            return error.ChangeFailed;
        }
    };
    var a = try App.init(t.allocator, t.io);
    defer a.deinit();
    var cx = B{ .owner = &a, .extra = 2 };
    var hooks: Hooks = .{};
    var sub = try a.observeGlobal(Counter, &hooks);
    defer sub.deinit();
    try t.expectError(error.MissingGlobal, p.UpdateGlobal(Counter).updateGlobal(&cx, Hooks.add));
    try t.expectEqual(3, try p.BorrowAppContext(B).updateDefaultGlobal(&cx, Counter, Hooks.add));
    try t.expectEqual(1, hooks.seen);
    try t.expectEqual(3, hooks.value);
    try t.expectError(error.ChangeFailed, p.UpdateGlobal(Counter).updateGlobal(&cx, Hooks.fail));
    try t.expectEqual(5, cx.extra);
    try t.expectEqual(2, hooks.seen);
    try t.expectEqual(13, hooks.value);
    try t.expectEqual(18, try p.GlobalContext(B).updateDefaultGlobal(&cx, Counter, Hooks.add));
    try p.UpdateGlobal(Counter).setGlobal(&cx, .{ .value = 99 });
    try t.expectEqual(99, p.ReadGlobal(Counter).global(&a).value);
    try a.flush();
    try t.expectEqual(4, hooks.seen);
    try t.expectEqual(99, hooks.value);
}

test "app protocols update global inside a real entity context and a borrow-only owner" {
    const Owner = struct {
        target: *App,
        pub fn borrowMut(self: *@This()) *App {
            return self.target;
        }
        fn seed(g: *Counter, self: *@This()) !void {
            try t.expect(!self.target.hasGlobal(Counter));
            g.value = 6;
        }
        fn update(value: *u32, cx: *Context(u32)) !void {
            value.* = try p.UpdateGlobal(Counter).updateGlobal(cx, change);
        }
        fn change(g: *Counter, cx: *Context(u32)) !u32 {
            try t.expectError(error.AlreadyLeased, cx.app.entities.tryRead(cx.handle));
            cx.notify();
            g.value += 1;
            return g.value;
        }
    };
    try t.expect(comptime p.isGlobalContext(Owner) and !p.isAppContext(Owner));
    var a = try App.init(t.allocator, t.io);
    defer a.deinit();
    var owner = Owner{ .target = &a };
    try p.GlobalContext(Owner).updateDefaultGlobal(&owner, Counter, Owner.seed);
    var value = try a.create(@as(u32, 0));
    defer value.deinit();
    try p.appContext(&a).updateEntity(&value, Owner.update);
    try t.expectEqual(7, value.read(&a).*);
    try t.expectEqual(7, p.ReadGlobal(Counter).global(&a).value);
    try a.checkEffects();
}

test "app protocols failed global replacement leaves ownership with caller, successful replacement drops once" {
    const Resource = struct {
        pub const gpui_global: p.Global = .{};
        drops: *u8,
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var drops: u8 = 0;
    {
        var a = try App.init(failing.allocator(), t.io);
        defer a.deinit();
        const R = p.UpdateGlobal(Resource);
        try R.setGlobal(&a, .{ .drops = &drops });
        const first = p.ReadGlobal(Resource).global(&a);
        var second = Resource{ .drops = &drops };
        {
            failing.fail_index = failing.alloc_index;
            defer failing.fail_index = std.math.maxInt(usize);
            try t.expectError(error.OutOfMemory, R.setGlobal(&a, second));
            try t.expect(p.ReadGlobal(Resource).global(&a) == first);
            try t.expectEqual(0, drops);
        }
        second.deinit();
        try R.setGlobal(&a, .{ .drops = &drops });
        try t.expectEqual(2, drops);
    }
    try t.expectEqual(3, drops);
}

test "app protocols allocation failure after building destroys unpublished entity and permits retry" {
    const Item = struct {
        drops: *usize,
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
        pub fn call(self: *const @This(), _: *Context(@This())) @This() {
            return self.*;
        }
    };
    var drops: usize = 0;
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var a = try App.init(failing.allocator(), t.io);
    defer a.deinit();
    const cx = p.appContext(&a);
    var slot = try cx.reserveEntity(Item);
    defer slot.deinit();
    const id = slot.entityId();
    const builder = Item{ .drops = &drops };
    {
        failing.fail_index = failing.alloc_index;
        defer failing.fail_index = std.math.maxInt(usize);
        try t.expectError(error.OutOfMemory, cx.insertEntity(&slot, &builder));
        try t.expectEqual(1, drops);
        try t.expectEqual(0, a.depth);
    }
    var item = try cx.insertEntity(&slot, &builder);
    try t.expect(id.eql(item.entityId()));
    item.deinit();
    try a.flush();
    try t.expectEqual(2, drops);
}

test "app protocols multiple event associations, typed delivery, cancellation and callback errors" {
    const Changed = struct {
        value: u32,
        drops: *u32,
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    const Source = struct {
        pub const gpui_events = .{ Changed, u16 };
        drops: *u32,
        fn send(self: *@This(), cx: *Context(@This())) !void {
            try p.EventEmitter(@This(), Changed).emit(cx, .{ .value = 23, .drops = self.drops });
            try p.EventEmitter(@This(), u16).emit(cx, 2);
        }
    };
    const Listener = struct {
        total: u32 = 0,
        pub fn call(self: *@This(), source: *const e.Entity(Source), event: *const Changed, cx: *App) !void {
            try t.expect(source.read(cx).drops == event.drops);
            self.total += event.value;
            return error.CallbackFailed;
        }
        fn small(_: *const e.Entity(Source), event: *const u16, cx: *App) !void {
            (try cx.globalMut(Counter)).value += event.*;
        }
    };
    try t.expect(comptime p.isEventEmitter(Source, Changed));
    try t.expect(comptime p.isEventEmitter(Source, u16));
    try t.expect(comptime !p.isEventEmitter(Source, u32));
    var a = try App.init(t.allocator, t.io);
    defer a.deinit();
    var drops: u32 = 0;
    var item = try a.create(Source{ .drops = &drops });
    defer item.deinit();
    const cx = p.appContext(&a);
    try p.UpdateGlobal(Counter).setGlobal(&a, .{});
    var listener: Listener = .{};
    var first = try p.EventEmitter(Source, Changed).subscribe(&cx, &item, &listener);
    defer first.deinit();
    var second = try cx.subscribe(&item, u16, Listener.small);
    defer second.deinit();
    try cx.updateEntity(&item, Source.send);
    try t.expectError(error.CallbackFailed, a.checkEffects());
    try t.expectEqual(23, listener.total);
    try t.expectEqual(3, try cx.readGlobal(Counter, Counter.read));
    try t.expectEqual(1, drops);
    first.deinit();
    try cx.updateEntity(&item, Source.send);
    try a.checkEffects();
    try t.expectEqual(23, listener.total);
    try t.expectEqual(5, try cx.readGlobal(Counter, Counter.read));
    try t.expectEqual(2, drops);
}

test "app protocols randomized mixed providers agree after success, callback errors and global replacement" {
    const B = Borrowed(u32);
    const Change = struct {
        delta: u32,
        fail: bool,
        calls: u32 = 0,
        pub fn call(self: *@This(), g: *Counter, cx: *B) !u32 {
            self.calls += 1;
            try t.expectEqual(self.delta, cx.extra);
            g.value += self.delta;
            if (self.fail) return error.Intentional;
            return g.value;
        }
        fn next(g: *Counter, cx: *B) u32 {
            g.value += cx.extra;
            return g.value;
        }
        fn apply(self: *@This(), a: *App) !u32 {
            var provider = B{ .owner = a, .extra = self.delta };
            const direct = p.appContext(&provider);
            return direct.updateDefaultGlobal(Counter, self);
        }
    };
    var rng = std.Random.DefaultPrng.init(0x8033604e6b36262f ^ @as(u64, t.random_seed));
    const random = rng.random();
    var strong = try app.ApplicationHandle.init(t.allocator, t.io);
    defer strong.deinit();
    var weak = strong.toAsync();
    defer weak.deinit();
    const owner = p.appContext(&strong);
    const asynchronous = p.appContext(&weak);
    var entity = try owner.new(u32, build);
    defer entity.deinit();
    var expected: u32 = 1;
    var count: u32 = 1;
    for (0..256) |i| {
        const delta = random.uintLessThan(u32, 100);
        var change = Change{ .delta = delta, .fail = random.boolean() };
        if (i > 0 and random.uintLessThan(u8, 5) == 0) {
            const Replace = struct {
                value: u32,
                pub fn call(self: @This(), a: *App) !u32 {
                    var provider = B{ .owner = a, .extra = 1 };
                    const direct = p.appContext(&provider);
                    try direct.setGlobal(Counter{ .value = self.value });
                    return direct.updateGlobal(Counter, Change.next);
                }
            };
            expected = delta + 1;
            try t.expectEqual(expected, try owner.updateApp(Replace{ .value = delta }));
        } else {
            expected += delta;
            const Job = struct {
                change: *Change,
                pub fn call(self: @This(), a: *App) !u32 {
                    return self.change.apply(a);
                }
            };
            const job = Job{ .change = &change };
            if (if (random.boolean()) owner.updateApp(job) else asynchronous.updateApp(job)) |result| {
                try t.expect(!change.fail);
                try t.expectEqual(expected, result);
            } else |err| {
                try t.expect(change.fail);
                try t.expectEqual(error.Intentional, err);
            }
            try t.expectEqual(1, change.calls);
        }
        if (random.boolean()) {
            count += 1;
            try t.expectEqual(count, try asynchronous.updateEntity(&entity, increment));
        } else {
            count = random.uintLessThan(u32, 1000);
            try entity.write(&owner, count);
        }
        try t.expectEqual(count, try entity.readWith(&asynchronous, read));
        try t.expectEqual(expected, try asynchronous.readGlobal(Counter, Counter.read));
        try t.expectEqual(expected, try owner.readGlobal(Counter, Counter.read));
        try t.expectEqual(0, try owner.readApp(depth));
    }
}

test "app protocols failed subscription keeps the capture and successful cancellation releases it" {
    const Source = struct {
        pub const gpui_events = .{void};
        fn send(_: *@This(), context: *Context(@This())) !void {
            try p.EventEmitter(@This(), void).emit(context, {});
        }
    };
    const Capture = struct {
        delivered: *u32,
        dropped: *u32,
        pub fn call(self: *@This(), _: *const e.Entity(Source), _: *const void, _: *App) void {
            self.delivered.* += 1;
        }
        pub fn deinit(self: *@This()) void {
            self.dropped.* += 1;
        }
    };
    var delivered: u32 = 0;
    var dropped: u32 = 0;
    const capture = Capture{ .delivered = &delivered, .dropped = &dropped };
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var a = try app.ApplicationHandle.init(failing.allocator(), t.io);
    defer a.deinit();
    const cx = p.appContext(&a);
    var entity = try cx.new(Source, struct {
        fn init(_: *Context(Source)) Source {
            return .{};
        }
    }.init);
    defer entity.deinit();
    {
        failing.fail_index = failing.alloc_index;
        defer failing.fail_index = std.math.maxInt(usize);
        try t.expectError(error.OutOfMemory, cx.subscribe(&entity, void, capture));
        try t.expectEqual(0, dropped);
    }
    var subscription = try cx.subscribe(&entity, void, capture);
    defer subscription.deinit();
    try entity.update(&cx, Source.send);
    try t.expectEqual(1, delivered);
    subscription.deinit();
    try entity.update(&cx, Source.send);
    try t.expectEqual(1, delivered);
    try t.expectEqual(1, dropped);
}
