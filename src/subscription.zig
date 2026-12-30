//! Zig rewrite of crates/gpui/src/subscription.rs from zed-industries/gpui
//! (8033604e6b36262fd4548998ff5d0091d824ff37), under Apache-2.0.
//!
//! Main-thread only. Handles, activation tokens and removed iterators are
//! move-only. Clone sets explicitly and deinit every owner. Insertions take
//! ownership of callbacks on success. A callback owning resources should
//! expose deinit() or deinit(allocator). Pointer-valued contexts are borrowed.
//!
//! For deferred App observers, move Pending.activation into the deferred
//! effect and return Pending.subscription to the caller. Activate the token
//! when the effect runs, or deinit it if the effect is canceled.

const std = @import("std");
const Allocator = std.mem.Allocator;
const List = std.DoublyLinkedList;
const testing = std.testing;

fn destroyValue(value: anytype, allocator: Allocator) void {
    const T = @TypeOf(value.*);
    if (std.meta.hasFn(T, "deinit")) {
        if (@typeInfo(@TypeOf(T.deinit)).@"fn".param_types.len == 2)
            value.deinit(allocator)
        else
            value.deinit();
    }
}

/// An erased, one-shot cancellation handle. The empty handle is harmless.
pub const Subscription = struct {
    context: ?*anyopaque = null,
    finish_fn: *const fn (*anyopaque, bool) void = undefined,

    /// Owns context on success. Calls unsubscribe(&context) on cancellation,
    /// then drops the context. Detach only drops the context.
    pub fn init(allocator: Allocator, context: anytype, comptime unsubscribe: anytype) Allocator.Error!Subscription {
        const Box = struct {
            allocator: Allocator,
            value: @TypeOf(context),

            fn finish(raw: *anyopaque, cancel: bool) void {
                const box: *@This() = @ptrCast(@alignCast(raw));
                if (cancel) unsubscribe(&box.value);
                destroyValue(&box.value, box.allocator);
                box.allocator.destroy(box);
            }
        };
        const box = try allocator.create(Box);
        box.* = .{ .allocator = allocator, .value = context };
        return .{ .context = box, .finish_fn = Box.finish };
    }

    /// Move this handle out before running any user code.
    pub fn take(self: *Subscription) Subscription {
        const handle = self.*;
        self.* = .{};
        return handle;
    }

    pub fn deinit(self: *Subscription) void {
        const handle = self.take();
        if (handle.context) |ctx| handle.finish_fn(ctx, true);
    }

    /// Leave the callback registered for the remaining life of the emitter.
    pub fn detach(self: *Subscription) void {
        const handle = self.take();
        if (handle.context) |ctx| handle.finish_fn(ctx, false);
    }

    /// Move both handles on success. Cancellation runs left to right and
    /// detaching the result detaches both. Failure leaves both inputs intact.
    pub fn join(allocator: Allocator, a: *Subscription, b: *Subscription) Allocator.Error!Subscription {
        const Pair = struct {
            first: Subscription,
            second: Subscription,

            fn cancel(self: *@This()) void {
                self.first.deinit();
                self.second.deinit();
            }

            pub fn deinit(self: *@This()) void {
                self.first.detach();
                self.second.detach();
            }
        };
        if (a == b) return a.take();
        const joined = try init(allocator, Pair{ .first = a.*, .second = b.* }, Pair.cancel);
        a.* = .{};
        b.* = .{};
        return joined;
    }

    pub fn format(_: Subscription, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll("Subscription");
    }
};

/// Independent one-shot activation, safe even after cancellation, removal or
/// destruction of the registry. Discarding it leaves the callback pending.
pub const Activation = struct {
    context: ?*anyopaque = null,
    finish_fn: *const fn (*anyopaque, bool) void = undefined,

    fn finish(self: *Activation, active: bool) void {
        const ctx = self.context orelse return;
        self.context = null;
        self.finish_fn(ctx, active);
    }

    pub fn activate(self: *Activation) void {
        self.finish(true);
    }

    pub fn deinit(self: *Activation) void {
        self.finish(false);
    }
};

pub const Pending = struct {
    subscription: Subscription,
    activation: Activation,

    pub fn activate(self: *Pending) void {
        self.activation.activate();
    }

    pub fn deinit(self: *Pending) void {
        self.activation.deinit();
        self.subscription.deinit();
    }
};

fn keyOrder(a: anytype, b: @TypeOf(a)) std.math.Order {
    const Key = @TypeOf(a);
    if (Key == []const u8) return std.mem.order(u8, a, b);
    if (std.meta.hasFn(Key, "order")) return Key.order(a, b);
    switch (@typeInfo(Key)) {
        .void => return .eq,
        .@"enum" => return std.math.order(@backingInt(a), @backingInt(b)),
        .pointer => return std.math.order(@intFromPtr(a), @intFromPtr(b)),
        .@"struct" => |info| {
            inline for (info.field_names) |name| {
                const order = keyOrder(@field(a, name), @field(b, name));
                if (order != .eq) return order;
            }
            return .eq;
        },
        .array => {
            for (a, b) |lhs, rhs| {
                const order = keyOrder(lhs, rhs);
                if (order != .eq) return order;
            }
            return .eq;
        },
        .bool => return std.math.order(@intFromBool(a), @intFromBool(b)),
        else => return std.math.order(a, b),
    }
}

/// Keyed observers for entity IDs, type IDs and other ordered keys. Simple
/// keys are copied, []const u8 is duplicated, and owning keys can implement
/// order(a,b), clone([allocator]) and deinit([allocator]).
pub fn SubscriberSet(comptime EmitterKey: type, comptime Callback: type) type {
    return Registry(EmitterKey, Callback, false);
}

/// Observers for a single emitter. As in GPUI, a live subscription holds a
/// strong reference to this registry. Detach releases that reference.
pub fn SingleSubscriberSet(comptime Callback: type) type {
    return struct {
        const Self = @This();
        const Inner = Registry(void, Callback, true);
        pub const Removed = Inner.Removed;
        inner: Inner,

        pub fn init(allocator: Allocator) Allocator.Error!Self {
            return .{ .inner = try Inner.init(allocator) };
        }

        pub fn clone(self: *const Self) Self {
            return .{ .inner = self.inner.clone() };
        }

        pub fn deinit(self: *Self) void {
            self.inner.deinit();
        }

        pub fn insert(self: *const Self, callback: Callback) Allocator.Error!Subscription {
            return self.inner.insert({}, callback);
        }

        pub fn insertPending(self: *const Self, callback: Callback) Allocator.Error!Pending {
            return self.inner.insertPending({}, callback);
        }

        pub fn remove(self: *const Self) Removed {
            return self.inner.remove({});
        }

        pub fn retain(self: *const Self, context: anytype, comptime visit: anytype) !void {
            return self.inner.retain({}, context, visit);
        }
    };
}

fn Registry(comptime Key: type, comptime Callback: type, comptime single: bool) type {
    return struct {
        const Self = @This();
        const Tree = std.Treap(Key, keyOrder);
        state: ?*State,

        const State = struct {
            allocator: Allocator,
            refs: usize = 1,
            tree: Tree = .{},

            fn acquire(self: *State) void {
                self.refs = std.math.add(usize, self.refs, 1) catch @panic("subscriber reference overflow");
            }

            fn release(self: *State) void {
                self.refs -= 1;
                if (self.refs != 0) return;
                // Weak cancellation during teardown can mark other entries
                // dropped, but must not unlink them from the dying registry.
                while (self.tree.getMin()) |node| {
                    const bucket = Bucket.fromNode(node);
                    var removed = bucket.takeBatch();
                    bucket.prune();
                    removed.deinit();
                }
                self.allocator.destroy(self);
            }

            fn find(self: *State, key: Key) ?*Bucket {
                return Bucket.fromNode(self.tree.getEntryFor(key).node orelse return null);
            }

            fn getOrCreate(self: *State, key: Key) Allocator.Error!*Bucket {
                var entry = self.tree.getEntryFor(key);
                if (entry.node) |node| return Bucket.fromNode(node);
                const bucket = try self.allocator.create(Bucket);
                errdefer self.allocator.destroy(bucket);
                if (Key == []const u8) {
                    entry.key = try self.allocator.dupe(u8, key);
                } else if (std.meta.hasFn(Key, "clone")) {
                    const copy = if (@typeInfo(@TypeOf(Key.clone)).@"fn".param_types.len == 2)
                        key.clone(self.allocator)
                    else
                        key.clone();
                    entry.key = if (@typeInfo(@TypeOf(copy)) == .error_union) try copy else copy;
                } else if (std.meta.hasFn(Key, "deinit")) {
                    @compileError("owning emitter keys need clone");
                }
                bucket.* = .{ .owner = self };
                entry.set(&bucket.node);
                return bucket;
            }
        };

        // Keep the emitter node pinned while a batch is out for dispatch.
        // Recursive inserts and removals can then never make restoration fail.
        const Bucket = struct {
            owner: *State,
            node: Tree.Node = undefined,
            list: List = .{},
            dispatch_depth: usize = 0,

            fn fromNode(node: *Tree.Node) *Bucket {
                return @alignCast(@fieldParentPtr("node", node));
            }

            fn prune(self: *Bucket) void {
                if (self.list.first != null or self.dispatch_depth != 0) return;
                const allocator = self.owner.allocator;
                var entry = self.owner.tree.getEntryForExisting(&self.node);
                entry.set(null);
                if (Key == []const u8)
                    allocator.free(self.node.key)
                else
                    destroyValue(&self.node.key, allocator);
                allocator.destroy(self);
            }

            fn takeBatch(self: *Bucket) Removed {
                const list = self.list;
                self.list = .{};
                var link = list.first;
                while (link) |item| : (link = item.next) {
                    Subscriber.fromLink(item).bucket = null;
                }
                return .{ .list = list };
            }

            fn restore(self: *Bucket, batch: *Removed) void {
                // An observer can cancel one already visited. Extract those
                // first, restore the old survivors before recursive additions,
                // then run destructors that can cancel still more observers.
                var canceled: Removed = .{};
                var link = batch.list.first;
                while (link) |item| {
                    link = item.next;
                    const sub = Subscriber.fromLink(item);
                    if (sub.status == .dropped) {
                        batch.list.remove(item);
                        canceled.list.append(item);
                    } else sub.bucket = self;
                }
                batch.list.concatByMoving(&self.list);
                self.list = batch.list;
                batch.list = .{};
                self.dispatch_depth -= 1;
                self.prune();
                canceled.deinit();
            }
        };

        // Each node has at most three owners: a list (or removed iterator),
        // the Subscription, and the deferred Activation. Only the list owns
        // the callback. A missing bucket means cancellation only sets a flag.
        const Subscriber = struct {
            link: List.Node = .{},
            allocator: Allocator,
            bucket: ?*Bucket,
            strong_owner: if (single) *State else void,
            refs: u8 = 3,
            status: enum { pending, active, dropped } = .pending,
            callback: Callback,

            fn fromLink(link: *List.Node) *Subscriber {
                return @alignCast(@fieldParentPtr("link", link));
            }

            fn release(self: *Subscriber) void {
                self.refs -= 1;
                if (self.refs == 0) self.allocator.destroy(self);
            }

            fn discard(self: *Subscriber) void {
                destroyValue(&self.callback, self.allocator);
                self.release();
            }

            fn finishActivation(raw: *anyopaque, activate: bool) void {
                const sub: *Subscriber = @ptrCast(@alignCast(raw));
                if (activate and sub.status == .pending) sub.status = .active;
                sub.release();
            }

            fn finishSubscription(raw: *anyopaque, cancel: bool) void {
                const sub: *Subscriber = @ptrCast(@alignCast(raw));
                if (cancel) {
                    sub.status = .dropped;
                    if (sub.bucket) |bucket| {
                        if (bucket.owner.refs != 0) {
                            bucket.list.remove(&sub.link);
                            sub.bucket = null;
                            bucket.prune();
                            sub.discard();
                        }
                    }
                }
                if (single) sub.strong_owner.release();
                sub.release();
            }
        };

        /// Owning, lazy iterator. Activation/cancellation between next calls
        /// still takes effect. Each returned callback belongs to the caller.
        pub const Removed = struct {
            list: List = .{},

            pub fn next(self: *Removed) ?Callback {
                while (self.list.popFirst()) |link| {
                    const sub = Subscriber.fromLink(link);
                    if (sub.status == .active) {
                        const callback = sub.callback;
                        sub.release();
                        return callback;
                    }
                    sub.discard();
                }
                return null;
            }

            /// Drops all unconsumed callbacks, including pending ones.
            pub fn deinit(self: *Removed) void {
                while (self.list.popFirst()) |link| Subscriber.fromLink(link).discard();
            }
        };

        pub fn init(allocator: Allocator) Allocator.Error!Self {
            const state = try allocator.create(State);
            state.* = .{ .allocator = allocator };
            return .{ .state = state };
        }

        pub fn clone(self: *const Self) Self {
            self.state.?.acquire();
            return self.*;
        }

        pub fn deinit(self: *Self) void {
            const state = self.state orelse return;
            self.state = null;
            state.release();
        }

        /// Register immediately. Allocation failure leaves callback with caller.
        pub fn insert(self: *const Self, key: Key, callback: Callback) Allocator.Error!Subscription {
            var pending = try self.insertPending(key, callback);
            pending.activate();
            return pending.subscription;
        }

        /// Pending callbacks remain invisible until their activation runs.
        pub fn insertPending(self: *const Self, key: Key, callback: Callback) Allocator.Error!Pending {
            const state = self.state.?;
            const sub = try state.allocator.create(Subscriber);
            errdefer state.allocator.destroy(sub);
            const bucket = try state.getOrCreate(key);
            if (single) state.acquire();
            sub.* = .{
                .allocator = state.allocator,
                .bucket = bucket,
                .strong_owner = if (single) state else {},
                .callback = callback,
            };
            bucket.list.append(&sub.link);
            return .{
                .subscription = .{ .context = sub, .finish_fn = Subscriber.finishSubscription },
                .activation = .{ .context = sub, .finish_fn = Subscriber.finishActivation },
            };
        }

        /// Unlink the current registrations immediately and yield active
        /// callbacks in registration order. Always deinit the result.
        pub fn remove(self: *const Self, key: Key) Removed {
            const bucket = self.state.?.find(key) orelse return .{};
            const removed = bucket.takeBatch();
            bucket.prune();
            return removed;
        }

        /// Visit active callbacks as visit(context, *Callback) -> bool or !bool.
        /// False removes a callback. On error, restore all surviving entries,
        /// including the failing callback and those still awaiting dispatch.
        /// Recursive dispatch sees only registrations added since this began.
        pub fn retain(self: *const Self, key: Key, context: anytype, comptime visit: anytype) !void {
            const state = self.state.?;
            const bucket = state.find(key) orelse return;
            state.acquire();
            defer state.release();
            bucket.dispatch_depth += 1;

            // A single infallible visitor needs no batch or restoration
            // scan. Detach exactly as takeBatch does. Recursive dispatch
            // must only see new registrations, and cancellation must defer
            // destruction until the call has returned.
            if (comptime @typeInfo(@TypeOf(visit(context, @as(*Callback, undefined)))) == .bool) {
                if (bucket.list.first) |link| {
                    const sub = Subscriber.fromLink(link);
                    if (link.next == null and sub.status == .active) {
                        bucket.list = .{};
                        sub.bucket = null;
                        if (visit(context, &sub.callback) and sub.status != .dropped) {
                            sub.bucket = bucket;
                            bucket.list.prepend(link);
                        } else sub.discard();
                        bucket.dispatch_depth -= 1;
                        bucket.prune();
                        return;
                    }
                }
            }

            var batch = bucket.takeBatch();
            defer bucket.restore(&batch);

            var link = batch.list.first;
            while (link) |item| {
                link = item.next;
                const sub = Subscriber.fromLink(item);
                switch (sub.status) {
                    .pending => continue,
                    .dropped => {},
                    .active => {
                        const result = visit(context, &sub.callback);
                        const keep = if (@typeInfo(@TypeOf(result)) == .error_union) try result else result;
                        if (keep and sub.status != .dropped) continue;
                    },
                }
                batch.list.remove(item);
                sub.discard();
            }
        }
    };
}

/// Run the same cancellation and ordering scenarios through both public APIs.
fn TestSet(comptime Callback: type, comptime single: bool) type {
    return struct {
        const Self = @This();
        const Set = if (single) SingleSubscriberSet(Callback) else SubscriberSet(u64, Callback);
        set: Set,

        fn init() !Self {
            return .{ .set = try Set.init(testing.allocator) };
        }

        fn deinit(self: *Self) void {
            self.set.deinit();
        }

        fn insert(self: *Self, value: Callback) !Subscription {
            return if (single) self.set.insert(value) else self.set.insert(1, value);
        }

        fn pending(self: *Self, value: Callback) !Pending {
            return if (single) self.set.insertPending(value) else self.set.insertPending(1, value);
        }

        fn remove(self: *Self) Set.Removed {
            return if (single) self.set.remove() else self.set.remove(1);
        }

        fn retain(self: *Self, context: anytype, comptime visit: anytype) !void {
            return if (single) self.set.retain(context, visit) else self.set.retain(1, context, visit);
        }
    };
}

const Observer = struct {
    calls: ?*usize = null,
    drops: ?*usize = null,
    owned: Subscription = .{},
    cancel: ?*Subscription = null,

    fn visit(_: void, self: *Observer) bool {
        if (self.calls) |calls| calls.* += 1;
        if (self.cancel) |sub| sub.deinit();
        return true;
    }

    pub fn deinit(self: *Observer) void {
        if (self.drops) |drops| drops.* += 1;
        self.owned.deinit();
    }
};

test "dropping a nested subscription releases its captures in both registries" {
    inline for (.{ false, true }) |single| {
        var set = try TestSet(Observer, single).init();
        defer set.deinit();
        var drops: usize = 0;
        var first = try set.insert(.{ .drops = &drops });
        errdefer first.deinit();
        var second = try set.insert(.{ .owned = first });
        first = .{};
        second.deinit();
        try testing.expectEqual(1, drops);
    }
}

test "backward cancellation releases nested captures after batch restoration" {
    inline for (.{ false, true }) |single| {
        var set = try TestSet(Observer, single).init();
        defer set.deinit();
        var drops: usize = 0;
        var calls: usize = 0;
        var first = try set.insert(.{ .calls = &calls, .drops = &drops });
        errdefer first.deinit();
        var second = try set.insert(.{ .owned = first });
        first = .{};
        defer second.deinit();
        var last = try set.insert(.{ .cancel = &second });
        last.detach();
        try set.retain({}, Observer.visit);
        try testing.expectEqual(1, calls);
        try testing.expectEqual(1, drops);
        try set.retain({}, Observer.visit);
        try testing.expectEqual(1, calls);
    }
}

test "immediate, pending and recursively added callbacks retain registration order" {
    inline for (.{ false, true }) |single| {
        const Set = TestSet(u32, single);
        var set = try Set.init();
        defer set.deinit();
        var first = try set.insert(10);
        defer first.deinit();
        var second = try set.pending(20);
        defer second.deinit();
        try set.retain(&set, struct {
            fn visit(s: *Set, callback: *u32) !bool {
                try testing.expectEqual(10, callback.*);
                var sub = try s.insert(30);
                sub.detach();
                return true;
            }
        }.visit);
        second.activate();
        var removed = set.remove();
        defer removed.deinit();
        for ([_]u32{ 10, 20, 30 }) |expected| try testing.expectEqual(expected, removed.next().?);
        try testing.expect(removed.next() == null);
        var pending = try set.pending(40);
        defer pending.deinit();
        var skipped = set.remove();
        defer skipped.deinit();
        try testing.expect(skipped.next() == null);
        pending.activate();
    }
}

test "activation after cancellation during retain cannot revive a callback" {
    inline for (.{ false, true }) |single| {
        var set = try TestSet(u32, single).init();
        defer set.deinit();
        var first = try set.pending(10);
        defer first.deinit();
        var second = try set.pending(20);
        defer second.deinit();
        try set.retain({}, struct {
            fn unexpected(_: void, _: *u32) bool {
                @panic("pending subscriber invoked");
            }
        }.unexpected);
        first.activate();
        try set.retain(&second, struct {
            fn visit(other: *Pending, callback: *u32) !bool {
                try testing.expectEqual(10, callback.*);
                other.subscription.deinit();
                other.activate();
                return true;
            }
        }.visit);
        var removed = set.remove();
        defer removed.deinit();
        try testing.expectEqual(10, removed.next().?);
        try testing.expect(removed.next() == null);
    }
}

test "App-style global observers can both cancel themselves while one inserts" {
    const App = struct {
        observers: SubscriberSet(u64, u8),
        handles: [2]Subscription = @splat(.{}),
        counts: [3]usize = @splat(0),

        fn notify(self: *@This(), id: *u8) !bool {
            self.counts[id.*] += 1;
            if (id.* < 2) self.handles[id.*].deinit();
            if (id.* == 0) {
                var next = try self.observers.insert(1, 2);
                next.detach();
            }
            return true;
        }
    };
    var app: App = .{ .observers = try .init(testing.allocator) };
    defer app.observers.deinit();
    defer for (&app.handles) |*sub| sub.deinit();
    for (&app.handles, 0..) |*sub, i| sub.* = try app.observers.insert(1, @intCast(i));
    var copy = app.observers.clone();
    defer copy.deinit();
    try copy.retain(1, &app, App.notify);
    try testing.expectEqual([_]usize{ 1, 1, 0 }, app.counts);
    try app.observers.retain(1, &app, App.notify);
    try testing.expectEqual([_]usize{ 1, 1, 1 }, app.counts);
}

test "earlier cancellation, self drop and drop before notification" {
    inline for (.{ false, true }) |single| {
        var set = try TestSet(Observer, single).init();
        defer set.deinit();
        var counts: [3]usize = @splat(0);
        var later: Subscription = .{};
        var earlier = try set.insert(.{ .cancel = &later });
        earlier.detach();
        later = try set.insert(.{ .calls = &counts[0] });
        defer later.deinit();
        var self: Subscription = .{};
        self = try set.insert(.{ .cancel = &self, .calls = &counts[1] });
        defer self.deinit();
        var dropped = try set.insert(.{ .calls = &counts[2] });
        dropped.deinit();
        try set.retain({}, Observer.visit);
        try set.retain({}, Observer.visit);
        try testing.expectEqual([_]usize{ 0, 1, 0 }, counts);
    }
}

test "remove checks status lazily, transfers ownership, drops its unconsumed tail" {
    inline for (.{ false, true }) |single| {
        var set = try TestSet(Observer, single).init();
        defer set.deinit();
        var drops: usize = 0;
        var canceled = try set.insert(.{ .drops = &drops });
        var pending = try set.pending(.{ .drops = &drops });
        defer pending.deinit();
        var rest = try set.insert(.{ .drops = &drops });
        rest.detach();
        var removed = set.remove();
        set.deinit();
        canceled.deinit();
        pending.activate();
        var value = removed.next().?;
        try testing.expectEqual(1, drops);
        removed.deinit();
        try testing.expectEqual(2, drops);
        value.deinit();
        try testing.expectEqual(3, drops);
    }
}

test "keyed handles are weak and single-emitter handles are strong" {
    inline for (.{ false, true }) |single| {
        var set = try TestSet(Observer, single).init();
        var clone = set.set.clone();
        var drops: usize = 0;
        var pending = try set.pending(.{ .drops = &drops });
        set.deinit();
        try testing.expectEqual(0, drops);
        clone.deinit();
        try testing.expectEqual(@as(usize, if (single) 0 else 1), drops);
        pending.activate();
        pending.subscription.detach();
        try testing.expectEqual(1, drops);
    }
}

test "nested dispatch sees only new inserts, removal and errors restore survivors" {
    const Set = SubscriberSet(u32, u32);
    const Visit = struct {
        fn inner(_: void, value: *u32) !bool {
            try testing.expectEqual(4, value.*);
            value.* += 1;
            return true;
        }

        fn outer(set: *Set, value: *u32) !bool {
            if (value.* == 1) return false;
            try testing.expectEqual(2, value.*);
            var added = try set.insert(7, 4);
            added.detach();
            try set.retain(7, {}, inner);
            var removed = set.remove(7);
            defer removed.deinit();
            try testing.expectEqual(5, removed.next().?);
            try testing.expect(removed.next() == null);
            return error.Canceled;
        }
    };
    var set = try Set.init(testing.allocator);
    defer set.deinit();
    for (1..4) |i| {
        var sub = try set.insert(7, @intCast(i));
        sub.detach();
    }
    try testing.expectError(error.Canceled, set.retain(7, &set, Visit.outer));
    var remaining = set.remove(7);
    defer remaining.deinit();
    try testing.expectEqual(2, remaining.next().?);
    try testing.expectEqual(3, remaining.next().?);
    try testing.expect(remaining.next() == null);
}

test "destroying the last set during dispatch keeps the batch alive" {
    const Set = SubscriberSet(u8, Observer);
    var set = try Set.init(testing.allocator);
    defer set.deinit();
    var drops: usize = 0;
    for (0..2) |_| {
        var sub = try set.insert(0, .{ .drops = &drops });
        sub.detach();
    }
    try set.retain(0, &set, struct {
        fn visit(s: *Set, item: *Observer) !bool {
            s.deinit();
            try testing.expectEqual(0, item.drops.?.*);
            return true;
        }
    }.visit);
    try testing.expectEqual(2, drops);
}

test "custom cancellation and join are one-shot, ordered and detachable" {
    const Capture = struct {
        n: usize,
        result: *usize,
        drops: *usize,
        handle: *Subscription,

        fn cancel(self: *@This()) void {
            self.result.* = self.result.* * 10 + self.n;
            self.handle.deinit();
        }

        pub fn deinit(self: *@This(), _: Allocator) void {
            self.drops.* += 1;
        }
    };
    for ([_]bool{ true, false }) |detach| {
        var result: usize = 0;
        var drops: usize = 0;
        var joined: Subscription = .{};
        var a = try Subscription.init(testing.allocator, Capture{ .n = 1, .result = &result, .drops = &drops, .handle = &joined }, Capture.cancel);
        defer a.deinit();
        var b = try Subscription.init(testing.allocator, Capture{ .n = 2, .result = &result, .drops = &drops, .handle = &joined }, Capture.cancel);
        defer b.deinit();
        joined = try Subscription.join(testing.allocator, &a, &b);
        try testing.expectFmt("Subscription", "{f}", .{joined});
        if (detach) joined.detach();
        joined.deinit();
        joined.deinit();
        try testing.expectEqual(@as(usize, if (detach) 0 else 12), result);
        try testing.expectEqual(2, drops);
    }
}

fn checkOom(allocator: Allocator) !void {
    var set = try SubscriberSet([]const u8, Observer).init(allocator);
    defer set.deinit();
    var drops: usize = 0;
    var registered: usize = 0;
    defer std.debug.assert(drops == registered);
    var key = [_]u8{ 'a', 'b' };
    var a = try set.insert(&key, .{ .drops = &drops });
    registered += 1;
    defer a.deinit();
    key[0] = 'z';
    var b = try set.insertPending("ab", .{ .drops = &drops });
    registered += 1;
    defer b.deinit();
    var joined = try Subscription.join(allocator, &a, &b.subscription);
    defer joined.deinit();
    b.activate();
    var removed = set.remove("ab");
    defer removed.deinit();
    var x = removed.next().?;
    x.deinit();
    var y = removed.next().?;
    y.deinit();
}

test "insertion, owned keys and join are transactional under every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, checkOom, .{});
}

test "failed reentrant insertion cannot lose an in-flight batch" {
    const Set = SubscriberSet(u8, u32);
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var set = try Set.init(failing.allocator());
    defer set.deinit();
    var sub = try set.insert(1, 9);
    defer sub.deinit();
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, set.retain(1, &set, struct {
        fn visit(s: *Set, _: *u32) !bool {
            var inserted = try s.insert(1, 10);
            inserted.detach();
            return true;
        }
    }.visit));
    var removed = set.remove(1);
    defer removed.deinit();
    try testing.expectEqual(9, removed.next().?);
    try testing.expect(removed.next() == null);
}

test "random registration histories match an ordered reference list for each emitter" {
    const Key = struct { id: u8 };
    const Slot = struct {
        key: Key,
        handle: Pending,
        status: enum { active, pending, removed },

        const Scan = struct {
            slots: []Entry,
            key: Key,
            index: usize = 0,

            fn next(self: *@This()) ?usize {
                while (self.index < self.slots.len) {
                    const i = self.index;
                    self.index += 1;
                    const slot = self.slots[i];
                    if (slot.key.id == self.key.id and slot.status == .active) return i;
                }
                return null;
            }

            fn visit(self: *@This(), id: *usize) !bool {
                try testing.expectEqual(self.next(), @as(?usize, id.*));
                if (id.* % 3 != 0) return true;
                self.slots[id.*].status = .removed;
                return false;
            }
        };

        const Entry = @This();
    };
    var set = try SubscriberSet(Key, usize).init(testing.allocator);
    defer set.deinit();
    var slots: [600]Slot = undefined;
    var count: usize = 0;
    defer for (slots[0..count]) |*slot| slot.handle.deinit();
    var prng = std.Random.DefaultPrng.init(4146);
    const random = prng.random();
    for (0..1500) |_| {
        const key = Key{ .id = random.uintLessThan(u8, 9) };
        const op = random.uintLessThan(u8, 6);
        if (count == 0 or (op < 2 and count < slots.len)) {
            slots[count] = .{
                .key = key,
                .handle = try set.insertPending(key, count),
                .status = if (op == 0) .pending else .active,
            };
            if (op != 0) slots[count].handle.activate();
            count += 1;
            continue;
        }
        const slot = &slots[random.uintLessThan(usize, count)];
        var scan = Slot.Scan{ .slots = slots[0..count], .key = key };
        switch (op) {
            2 => {
                slot.handle.subscription.deinit();
                slot.status = .removed;
            },
            3 => {
                slot.handle.activate();
                if (slot.status == .pending) slot.status = .active;
            },
            4 => {
                var removed = set.remove(key);
                defer removed.deinit();
                while (scan.next()) |id| try testing.expectEqual(@as(?usize, id), removed.next());
                try testing.expect(removed.next() == null);
                for (slots[0..count]) |*s| {
                    if (s.key.id == key.id) s.status = .removed;
                }
            },
            else => {
                try set.retain(key, &scan, Slot.Scan.visit);
                try testing.expect(scan.next() == null);
            },
        }
    }
}

test "over-aligned callback captures and ordered owned keys are released once" {
    const Key = struct {
        text: []const u8,
        drops: *usize,

        pub fn order(a: @This(), b: @This()) std.math.Order {
            return std.mem.order(u8, a.text, b.text);
        }

        pub fn clone(self: @This(), allocator: Allocator) !@This() {
            return .{ .text = try allocator.dupe(u8, self.text), .drops = self.drops };
        }

        pub fn deinit(self: *@This(), allocator: Allocator) void {
            allocator.free(self.text);
            self.drops.* += 1;
        }
    };
    const Value = struct {
        id: usize align(64),
        log: *usize,

        pub fn deinit(self: *@This()) void {
            self.log.* = self.log.* * 10 + self.id;
        }
    };
    var drops: usize = 0;
    var log: usize = 0;
    var set = try SubscriberSet(Key, Value).init(testing.allocator);
    defer set.deinit();
    for ([_][]const u8{ "z", "a", "z", "m" }, 1..) |text, i| {
        var sub = try set.insert(.{ .text = text, .drops = &drops }, .{ .id = i, .log = &log });
        sub.detach();
    }
    set.deinit();
    try testing.expectEqual(3, drops);
    try testing.expectEqual(2413, log);
}
