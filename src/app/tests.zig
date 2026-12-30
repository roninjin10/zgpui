const std = @import("std");
const testing = std.testing;
const App = @import("../app.zig").App;
const Context = @import("../app.zig").Context;
const Entity = @import("../entity.zig").Entity;

test "outermost updates deduplicate notifications and end leases before delivery" {
    const Counter = struct {
        hits: usize = 0,
        pub fn call(self: *@This(), target: *const Entity(u32), app: *App) !void {
            self.hits += 1;
            if (self.hits == 1) try target.write(app, 2);
            try testing.expectEqual(@as(u32, 2), target.read(app).*);
        }
    };
    var app = try App.init(testing.allocator, testing.io);
    defer app.deinit();
    var counter: Counter = .{};
    var item = try app.create(@as(u32, 0));
    defer item.deinit();
    var observer = try app.observe(&item, &counter);
    defer observer.deinit();
    app.startUpdate();
    try item.write(&app, 1);
    try item.write(&app, 1);
    try testing.expectEqual(0, counter.hits);
    app.finishUpdate();
    try app.checkEffects();
    try testing.expectEqual(2, counter.hits);
}

const Trace = struct {
    data: [64]u8 = undefined,
    n: usize = 0,

    fn add(self: *Trace, ch: u8) void {
        self.data[self.n] = ch;
        self.n += 1;
    }

    fn expect(self: *const Trace, result: []const u8) !void {
        try testing.expectEqualStrings(result, self.data[0..self.n]);
    }
};

test "pending subscriptions never see earlier events and dispatch can cancel the next listener" {
    const Hooks = struct {
        trace: *Trace,
        next: *@import("../subscription.zig").Subscription,
        pub fn call(self: *@This(), _: *const Entity(u32), n: *const u8, _: *App) void {
            self.trace.add(n.*);
            self.next.deinit();
        }
        fn canceled(_: *const Entity(u32), _: *const u8, _: *App) void {
            @panic("canceled handler reached");
        }
    };
    var trace: Trace = .{};
    var app = try App.init(testing.allocator, testing.io);
    defer app.deinit();
    var item = try app.create(@as(u32, 0));
    defer item.deinit();
    const id = item.entityId();
    try app.emit(id, @as(u8, 'a'));
    var next: @import("../subscription.zig").Subscription = .{};
    var first = try app.subscribe(&item, u8, Hooks{ .trace = &trace, .next = &next });
    defer first.deinit();
    next = try app.subscribe(&item, u8, Hooks.canceled);
    defer next.deinit();
    try app.emit(id, @as(u8, 'b'));
    try app.emit(id, @as(u32, 'x'));
    try app.emit(id, @as(u8, 'c'));
    try app.flush();
    try trace.expect("bc");
}

test "construction is reserved, creation is retained, and release precedes destruction" {
    const Value = struct {
        trace: *Trace,
        const Self = @This();
        pub fn deinit(self: *Self) void {
            self.trace.add('D');
        }
        fn created(self: *Self, _: ?*anyopaque, cx: *Context(Self)) !void {
            self.trace.add('C');
            var s = try cx.onRelease(released);
            s.detach();
        }
        fn released(self: *Self, _: *App) void {
            self.trace.add('R');
        }
    };
    const Build = struct {
        trace: *Trace,
        id: @import("../entity.zig").EntityId,
        pub fn call(self: *@This(), cx: *Context(Value)) !Value {
            try testing.expect(cx.entityId().eql(self.id));
            var handle = try cx.entity();
            defer handle.deinit();
            try testing.expectError(error.NotInserted, cx.app.entities.tryRead(&handle));
            self.trace.add('B');
            return .{ .trace = self.trace };
        }
    };
    var trace: Trace = .{};
    var app = try App.init(testing.allocator, testing.io);
    defer app.deinit();
    var slot = try app.reserveEntity(Value);
    defer slot.deinit();
    var build = Build{ .trace = &trace, .id = slot.entityId() };
    app.startUpdate();
    var item = try app.insertEntity(&slot, &build);
    item.deinit();
    var observer = try app.observeNew(Value, Value.created);
    defer observer.deinit();
    try trace.expect("B");
    app.finishUpdate();
    try app.checkEffects();
    try trace.expect("BCRD");
}

test "typed event payloads survive nested writes and expire after all effects" {
    const Event = struct {
        trace: *Trace,
        ch: u8,
        pub fn deinit(self: *@This()) void {
            self.trace.add('D');
        }
        fn receive(handle: *const Entity(u8), event: *const @This(), app: *App) !void {
            event.trace.add(event.ch);
            if (event.ch == 'a') {
                try handle.write(app, 'b');
                try app.emit(handle.entityId(), @This(){ .trace = event.trace, .ch = 'b' });
            }
            try testing.expectEqual(@as(u8, 'b'), handle.read(app).*);
            event.trace.add(event.ch);
        }
    };
    var app = try App.init(testing.allocator, testing.io);
    defer app.deinit();
    var trace: Trace = .{};
    var handle = try app.create(@as(u8, 0));
    defer handle.deinit();
    var s = try app.subscribe(&handle, Event, Event.receive);
    defer s.deinit();
    try app.emit(handle.entityId(), Event{ .trace = &trace, .ch = 'a' });
    try app.flush();
    try trace.expect("aabbDD");
}

test "global writes are coalesced, update restores the global after error and removal transfers ownership" {
    const State = struct {
        count: u32 = 0,
        fn change(self: *@This(), app: *App) anyerror!void {
            try testing.expect(!app.hasGlobal(@This()));
            try testing.expectError(error.AlreadyLeased, app.globalMut(@This()));
            try testing.expectError(error.AlreadyLeased, app.setGlobal(@This(){}));
            self.count += 1;
            try app.setGlobal(@as(i8, 1));
            return error.Abort;
        }
    };
    const Watch = struct {
        trace: *Trace,
        pub fn call(self: *@This(), app: *App) void {
            self.trace.add(if (app.tryGlobal(State)) |s| @intCast('0' + s.count) else '-');
        }
    };
    var trace: Trace = .{};
    var app = try App.init(testing.allocator, testing.io);
    defer app.deinit();
    var s = try app.observeGlobal(State, Watch{ .trace = &trace });
    defer s.deinit();
    const state = try app.defaultGlobal(State);
    state.count = 1;
    try app.setGlobal(State{ .count = 2 });
    try app.flush();
    try testing.expectError(error.Abort, app.updateGlobal(State, State.change));
    try testing.expectEqual(3, app.global(State).count);
    const result = try app.removeGlobal(State);
    try testing.expectEqual(3, result.count);
    try testing.expectError(error.MissingGlobal, app.removeGlobal(State));
    try app.flush();
    try trace.expect("23-");
}

const Model = struct {
    trace: *Trace,
    const Self = @This();
    const Cx = Context(Self);
    const State = struct { ready: bool = true };

    fn onGlobal(self: *Self, cx: *Cx) void {
        if (cx.app.global(State).ready) self.trace.add('G');
    }
    fn onObserved(self: *Self, observed: *const Entity(u8), cx: *Cx) void {
        self.trace.add(observed.read(cx.app).*);
    }
    fn onEvent(self: *Self, _: *const Entity(u8), payload: *const u8, _: *Cx) void {
        self.trace.add(payload.*);
    }
    fn onReleased(self: *Self, value: *u8, _: *Cx) void {
        self.trace.add(value.* + 1);
    }
    fn onSelf(self: *Self, _: *Cx) void {
        self.trace.add('S');
    }
    fn onSelfEvent(self: *Self, event: *const u16, _: *Cx) void {
        self.trace.add(@intCast(event.*));
    }

    fn install(target: *const Entity(u8), trace: *Trace) Install {
        return .{ .target = target, .trace = trace };
    }
    const Install = struct {
        target: *const Entity(u8),
        trace: *Trace,
        pub fn call(self: *const @This(), cx: *Cx) !Self {
            var a = try cx.observe(self.target, onObserved);
            a.detach();
            var b = try cx.subscribe(self.target, u8, onEvent);
            b.detach();
            var c = try cx.observeGlobal(State, onGlobal);
            c.detach();
            var d = try cx.observeRelease(self.target, onReleased);
            d.detach();
            var g = try cx.observeSelf(onSelf);
            g.detach();
            var h = try cx.subscribeSelf(u16, onSelfEvent);
            h.detach();
            cx.notify();
            try cx.emit(@as(u16, 'E'));
            return .{ .trace = self.trace };
        }
    };
};

test "entity-bound observations hold weak references and run updates on their owning entity" {
    var trace: Trace = .{};
    var app = try App.init(testing.allocator, testing.io);
    defer app.deinit();
    var target = try app.create(@as(u8, 'a'));
    var install = Model.install(&target, &trace);
    var model = try app.new(Model, &install);
    try app.checkEffects();
    try trace.expect("SE");
    try app.emit(target.entityId(), @as(u8, 'F'));
    try app.setGlobal(Model.State{});
    try target.write(&app, 'b');
    try app.checkEffects();
    try trace.expect("SEFGb");
    target.deinit();
    try app.flush();
    try trace.expect("SEFGbc");
    var weak = model.downgrade();
    defer weak.deinit();
    model.deinit();
    try app.setGlobal(Model.State{});
    try app.flush();
    try testing.expect(try weak.upgrade() == null);
    try trace.expect("SEFGbc");
}

test "borrows are exclusive and failed updates still flush pending work" {
    const Hooks = struct {
        fn fail(_: *u8, cx: *Context(u8)) anyerror!void {
            try cx.deferCallback(later);
            return error.Failed;
        }
        fn later(value: *u8, _: *Context(u8)) void {
            value.* = 42;
        }
        fn read(value: *const u8, _: *const App) u8 {
            return value.*;
        }
    };
    var app = try App.init(testing.allocator, testing.io);
    defer app.deinit();
    var handle = try app.create(@as(u8, 0));
    defer handle.deinit();
    {
        var borrow = try handle.asMut(&app);
        defer borrow.deinit();
        borrow.getMut().* = 3;
        try testing.expectError(error.AlreadyLeased, handle.readWith(&app, Hooks.read));
        try testing.expectError(error.AlreadyLeased, handle.write(&app, 0));
    }
    try testing.expectEqual(3, try handle.readWith(&app, Hooks.read));
    try testing.expectError(error.Failed, handle.update(&app, Hooks.fail));
    try app.checkEffects();
    try testing.expectEqual(42, handle.read(&app).*);
    var second = try App.init(testing.allocator, testing.io);
    defer second.deinit();
    try testing.expectError(error.WrongContext, handle.readWith(&second, Hooks.read));
    try testing.expectError(error.WrongContext, second.observe(&handle, struct {
        fn notify(_: *const Entity(u8), _: *App) void {}
    }.notify));
}

test "observer failure never strands the queue or turns a canceled callback into a leak" {
    const Owned = struct {
        trace: *Trace,
        pub fn call(self: *@This(), _: *App) !void {
            self.trace.add('X');
            return error.Observer;
        }
        pub fn deinit(self: *@This()) void {
            self.trace.add('D');
        }
    };
    var trace: Trace = .{};
    var app = try App.init(testing.allocator, testing.io);
    defer app.deinit();
    inline for (0..2) |_| try app.deferCallback(Owned{ .trace = &trace });
    try testing.expectError(error.Observer, app.flush());
    try app.checkEffects();
    try trace.expect("XDXD");
}

fn exercise(allocator: std.mem.Allocator) !void {
    var trace: Trace = .{};
    var app = try App.init(allocator, testing.io);
    defer app.deinit();
    var target = try app.create(@as(u8, 1));
    defer target.deinit();
    var install = Model.install(&target, &trace);
    var handle = try app.new(Model, &install);
    defer handle.deinit();
    try app.checkEffects();
    try app.setGlobal(Model.State{});
    try app.emit(target.entityId(), @as(u8, 1));
    try target.write(&app, 'a');
    try app.checkEffects();
    target.deinit();
    try app.flush();
}

test "allocation failures unwind queued and detached handlers and arena payloads" {
    try testing.checkAllAllocationFailures(testing.allocator, exercise, .{});
}

test "global action dispatch uses newest first and explicit propagation only with a window" {
    const action = @import("../action.zig");
    const dispatch = @import("../key_dispatch.zig");
    const Action = action.UnitAction("test::Go");
    const Handler = struct {
        trace: *Trace,
        ch: u8,
        action: enum { stop, pass, keep, install } = .keep,

        pub fn call(self: *@This(), _: *const Action, app: *App) !void {
            self.trace.add(self.ch);
            switch (self.action) {
                .pass => app.propagate(),
                .stop => app.stopPropagation(),
                .keep => {},
                .install => {
                    try app.onAction(Action, @This(){ .trace = self.trace, .ch = 'n', .action = .stop });
                    self.action = .pass;
                    app.propagate();
                },
            }
        }
    };
    var trace = Trace{};
    var app = try App.init(testing.allocator, testing.io);
    defer app.deinit();
    var tree = dispatch.DispatchTree.init(testing.allocator, &app.keymap, &app.actions);
    defer tree.deinit();
    tree.global_action = app.globalActionListener();
    try app.actions.register(Action);
    const command = try app.buildAction("test::Go", null);
    defer command.deinit(testing.allocator);
    try testing.expect(!app.isActionAvailable(command));
    try app.onAction(Action, Handler{ .trace = &trace, .ch = 'a' });
    try app.onAction(Action, Handler{ .trace = &trace, .ch = 'b' });
    try testing.expect(app.isActionAvailable(command));
    app.dispatchAction(command);
    try trace.expect("ba");
    try testing.expect(!try tree.dispatchAction(null, command));
    try trace.expect("bab");
    try app.onAction(Action, Handler{ .trace = &trace, .ch = 'c', .action = .install });
    try testing.expect(!try tree.dispatchAction(null, command));
    try trace.expect("babcb");
    app.dispatchAction(command);
    try app.checkEffects();
    try trace.expect("babcbn");
}

test "lifetime parity: an abandoned reservation drops its listeners without delivering a value" {
    const Hook = struct {
        drops: *usize,
        pub fn call(_: *@This(), _: *u32, _: anytype) void {
            @panic("a reservation has no value to deliver");
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    const EventHook = struct {
        drops: *usize,
        pub fn call(_: *@This(), _: *u32, _: *const u8, _: *Context(u32)) void {
            @panic("a reservation has no value to deliver");
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    const Build = struct {
        drops: *usize,
        pub fn call(self: *@This(), cx: *Context(u32)) !u32 {
            var release = try cx.onRelease(Hook{ .drops = self.drops });
            release.detach();
            var observer = try cx.observeSelf(Hook{ .drops = self.drops });
            observer.detach();
            var events = try cx.subscribeSelf(u8, EventHook{ .drops = self.drops });
            events.detach();
            return error.ConstructionFailed;
        }
    };
    var drops: usize = 0;
    var app = try App.init(testing.allocator, testing.io);
    defer app.deinit();
    var build = Build{ .drops = &drops };
    app.startUpdate();
    for (0..40) |_| try testing.expectError(error.ConstructionFailed, app.new(u32, &build));
    app.finishUpdate();
    try app.checkEffects();
    try testing.expectEqual(120, drops);
}

test "lifetime parity: a reserved listener survives a retry and retires at final release" {
    const Hook = struct {
        trace: *Trace,
        pub fn call(self: *@This(), n: *u32, _: *App) !void {
            try testing.expectEqual(17, n.*);
            self.trace.add('R');
        }
        pub fn deinit(self: *@This()) void {
            self.trace.add('D');
        }
    };
    const Build = struct {
        trace: *Trace,
        pub fn call(self: *@This(), cx: *Context(u32)) !u32 {
            var release = try cx.onRelease(Hook{ .trace = self.trace });
            release.detach();
            return error.TryAgain;
        }
        fn retry(_: *Context(u32)) u32 {
            return 17;
        }
    };
    var trace = Trace{};
    var app = try App.init(testing.allocator, testing.io);
    defer app.deinit();
    var build = Build{ .trace = &trace };
    var slot = try app.reserveEntity(u32);
    defer slot.deinit();
    try testing.expectError(error.TryAgain, app.insertEntity(&slot, &build));
    var item = try app.insertEntity(&slot, Build.retry);
    defer item.deinit();
    try trace.expect("");
    item.deinit();
    try app.flush();
    try trace.expect("RD");

    var abandoned = try app.reserveEntity(u32);
    defer abandoned.deinit();
    try testing.expectError(error.TryAgain, app.insertEntity(&abandoned, &build));
    var owner = try abandoned.clone();
    defer owner.deinit();
    abandoned.deinit();
    try app.flush();
    try trace.expect("RD");
    owner.deinit();
    try app.flush();
    try trace.expect("RDD");
}
