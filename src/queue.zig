//! Zig rewrite of crates/gpui/src/queue.rs from zed-industries/gpui
//! (8033604e6b36262fd4548998ff5d0091d824ff37), under Apache-2.0.
//!
//! One shareable sender, independently seeded receiver clones and a FIFO per
//! priority. Endpoints are move-only. Borrow the sender across threads, and
//! give each worker its own receiver. Never deinit a handle while borrowed.
//! Keep the allocator and std.Io alive until all endpoints are released.
//! Successful sends transfer ownership. Failed sends leave it with the caller.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

/// Mirrors crates/gpui_scheduler/src/gpui_scheduler.rs. A dispatcher with its
/// own Priority type can instantiate PriorityQueue(T, SchedulerPriority).
pub const Priority = enum {
    realtime_audio,
    high,
    medium,
    low,

    pub fn weight(self: Priority) u32 {
        return switch (self) {
            .realtime_audio => 0,
            .high => 60,
            .medium => 30,
            .low => 10,
        };
    }
};

pub const SendError = Allocator.Error || error{Disconnected};
pub const RecvError = error{Disconnected};
pub const PopError = RecvError || Io.Cancelable;

pub fn PriorityQueueSender(comptime T: type) type {
    return PriorityQueue(T, Priority).Sender;
}

pub fn PriorityQueueReceiver(comptime T: type) type {
    return PriorityQueue(T, Priority).Receiver;
}

pub fn Iter(comptime T: type) type {
    return PriorityQueue(T, Priority).BlockingIterator;
}

pub fn TryIter(comptime T: type) type {
    return PriorityQueue(T, Priority).NonBlockingIterator;
}

// SmallRng uses xoshiro256++ on 64-bit hosts and xoshiro128++ on 32-bit
// hosts. Both use SplitMix64 to expand the seed. Each receiver starts at 0.
const SmallRng = if (@bitSizeOf(usize) == 64) std.Random.Xoshiro256 else Xoshiro128;

const Xoshiro128 = struct {
    s: [4]u32,

    fn init(seed: u64) Xoshiro128 {
        var gen = std.Random.SplitMix64.init(seed);
        const a = gen.next();
        const b = gen.next();
        return .{ .s = .{ @truncate(a), @truncate(a >> 32), @truncate(b), @truncate(b >> 32) } };
    }

    fn next32(self: *Xoshiro128) u32 {
        const result = std.math.rotl(u32, self.s[0] +% self.s[3], 7) +% self.s[0];
        const t = self.s[1] << 9;
        self.s[2] ^= self.s[0];
        self.s[3] ^= self.s[1];
        self.s[1] ^= self.s[2];
        self.s[0] ^= self.s[3];
        self.s[2] ^= t;
        self.s[3] = std.math.rotl(u32, self.s[3], 11);
        return result;
    }

    fn next(self: *Xoshiro128) u64 {
        const low = self.next32();
        return low | (@as(u64, self.next32()) << 32);
    }
};

/// P supplies high, medium, low, realtime_audio and weight() -> u32.
/// Only the positive weights of currently nonempty queues contribute.
pub fn PriorityQueue(comptime T: type, comptime P: type) type {
    return struct {
        const weights = [_]u32{ P.high.weight(), P.medium.weight(), P.low.weight() };
        comptime {
            for (weights) |weight| {
                if (weight == 0) @compileError("queued priorities require positive weights");
            }
        }

        const State = struct {
            allocator: Allocator,
            io: Io,
            // Exactly one reference per live endpoint. While the sender is
            // borrowed, a count of one means every receiver has gone away.
            refs: std.atomic.Value(usize) = .init(2),
            mutex: Io.Mutex = .init,
            ready: Io.Condition = .init,
            sender_open: bool = true,
            queues: [3]std.Deque(T) = @splat(.empty),

            fn release(self: *State) void {
                if (self.refs.fetchSub(1, .acq_rel) != 1) return;
                // Nothing can acquire another reference. Drop queued captures
                // outside the lock, even if they run application callbacks.
                for (&self.queues) |*queue| {
                    if (std.meta.hasFn(T, "deinit")) {
                        while (queue.popFront()) |value| {
                            var item = value;
                            if (@typeInfo(@TypeOf(T.deinit)).@"fn".param_types.len == 2)
                                item.deinit(self.allocator)
                            else
                                item.deinit();
                        }
                    }
                    queue.deinit(self.allocator);
                }
                self.allocator.destroy(self);
            }

            fn lock(self: *State, comptime spin: bool) void {
                if (spin) {
                    while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
                } else self.mutex.lockUncancelable(self.io);
            }

            fn lengthLocked(self: *const State) usize {
                return self.queues[0].len + self.queues[1].len + self.queues[2].len;
            }

            fn push(self: *State, priority: P, item: T, comptime spin: bool) SendError!void {
                if (self.refs.load(.acquire) == 1) return error.Disconnected;
                const index: usize = switch (priority) {
                    .high => 0,
                    .medium => 1,
                    .low => 2,
                    .realtime_audio => @panic("Realtime audio priority runs on a dedicated thread and is never queued"),
                };
                self.lock(spin);
                defer self.mutex.unlock(self.io);
                try self.queues[index].pushBack(self.allocator, item);
                self.ready.signal(self.io);
            }
        };

        pub const Endpoints = struct {
            sender: Sender,
            receiver: Receiver,

            pub fn deinit(self: *Endpoints) void {
                self.sender.deinit();
                self.receiver.deinit();
            }
        };

        pub const Sender = struct {
            state: ?*State,

            /// Wake every blocked receiver. Taking the predicate lock closes
            /// the gap between checking for a sender and entering the wait.
            pub fn deinit(self: *Sender) void {
                const state = self.state orelse return;
                self.state = null;
                state.mutex.lockUncancelable(state.io);
                state.sender_open = false;
                state.ready.broadcast(state.io);
                state.mutex.unlock(state.io);
                state.release();
            }

            /// Wait for the lock. On error the caller still owns item.
            pub fn send(self: *const Sender, priority: P, item: T) SendError!void {
                const state = self.state orelse return error.Disconnected;
                return state.push(priority, item, false);
            }

            /// Spin for the lock. Realtime audio requires a dedicated thread.
            pub fn spinSend(self: *const Sender, priority: P, item: T) SendError!void {
                const state = self.state orelse return error.Disconnected;
                return state.push(priority, item, true);
            }
        };

        pub const Receiver = struct {
            state: ?*State,
            rng: SmallRng = SmallRng.init(0),

            pub fn init(allocator: Allocator, io: Io) Allocator.Error!Endpoints {
                const state = try allocator.create(State);
                state.* = .{ .allocator = allocator, .io = io };
                return .{ .sender = .{ .state = state }, .receiver = .{ .state = state } };
            }

            /// Share work but restart this receiver's random stream.
            pub fn clone(self: *const Receiver) Receiver {
                const state = self.state.?;
                if (state.refs.fetchAdd(1, .monotonic) >= std.math.maxInt(isize))
                    @panic("queue reference count overflow");
                return .{ .state = state };
            }

            pub fn deinit(self: *Receiver) void {
                const state = self.state orelse return;
                self.state = null;
                state.release();
            }

            pub fn len(self: *const Receiver) usize {
                const state = self.state orelse return 0;
                state.lock(false);
                defer state.mutex.unlock(state.io);
                return state.lengthLocked();
            }

            pub fn isEmpty(self: *const Receiver) bool {
                return self.len() == 0;
            }

            /// Wait for work or sender shutdown. Cancellation never consumes
            /// an item and leaves the receiver available for another pop.
            pub fn pop(self: *Receiver) PopError!T {
                const state = self.state orelse return error.Disconnected;
                try state.mutex.lock(state.io);
                defer state.mutex.unlock(state.io);
                while (state.lengthLocked() == 0) {
                    if (!state.sender_open) return error.Disconnected;
                    state.ready.wait(state.io, &state.mutex) catch |err| {
                        if (state.lengthLocked() != 0) state.ready.signal(state.io);
                        return err;
                    };
                }
                return self.selectLocked(state);
            }

            /// Null means temporarily empty. Disconnected means fully drained.
            pub fn tryPop(self: *Receiver) RecvError!?T {
                return self.poll(false);
            }

            /// Spin only for the lock, never for new work.
            pub fn spinTryPop(self: *Receiver) RecvError!?T {
                return self.poll(true);
            }

            fn poll(self: *Receiver, comptime spin: bool) RecvError!?T {
                const state = self.state orelse return error.Disconnected;
                state.lock(spin);
                defer state.mutex.unlock(state.io);
                if (state.lengthLocked() != 0) return self.selectLocked(state);
                if (!state.sender_open) return error.Disconnected;
                return null;
            }

            // A sequence of biased coin flips, matching random_ratio. A
            // certain outcome consumes no random bits, including when there
            // is only one populated queue.
            fn selectLocked(self: *Receiver, state: *State) T {
                var mass: u64 = 0;
                inline for (weights, 0..) |weight, i| {
                    if (state.queues[i].len != 0) mass += weight;
                }
                inline for (weights, 0..) |weight, i| {
                    const queue = &state.queues[i];
                    if (queue.len != 0) {
                        if (mass == weight or self.flip(weight, mass)) return queue.popFront().?;
                        mass -= weight;
                    }
                }
                unreachable;
            }

            fn flip(self: *Receiver, weight: u32, mass: u64) bool {
                const ratio = @as(f64, @floatFromInt(weight)) / @as(f64, @floatFromInt(mass));
                const threshold: u64 = @intFromFloat(ratio * 0x1p64);
                return self.rng.next() < threshold;
            }

            fn take(self: *Receiver) Receiver {
                const receiver = self.*;
                self.state = null;
                return receiver;
            }

            /// Move this endpoint into a blocking iterator. Deinit it on exit.
            pub fn iter(self: *Receiver) BlockingIterator {
                return .{ .receiver = self.take() };
            }

            /// Move this endpoint into a nonblocking iterator.
            pub fn tryIter(self: *Receiver) NonBlockingIterator {
                return .{ .receiver = self.take() };
            }
        };

        pub const BlockingIterator = struct {
            receiver: Receiver,
            ended: bool = false,

            /// Ends permanently at disconnection or task cancellation.
            pub fn next(self: *BlockingIterator) ?T {
                if (self.ended) return null;
                return self.receiver.pop() catch {
                    self.ended = true;
                    return null;
                };
            }

            pub fn deinit(self: *BlockingIterator) void {
                self.receiver.deinit();
            }
        };

        pub const NonBlockingIterator = struct {
            receiver: Receiver,
            ended: bool = false,

            /// Source semantics allow polling after a temporarily empty null.
            /// A disconnect error is yielded once, then next always returns null.
            pub fn next(self: *NonBlockingIterator) RecvError!?T {
                if (self.ended) return null;
                return self.receiver.tryPop() catch |err| {
                    self.ended = true;
                    return err;
                };
            }

            pub fn deinit(self: *NonBlockingIterator) void {
                self.receiver.deinit();
            }
        };
    };
}

const test_timeout: Io.Timeout = .{ .duration = .{ .raw = Io.Duration.fromSeconds(5), .clock = .awake } };

test "blocked receivers stay alive for more work and all end when sender drops" {
    const Rx = PriorityQueueReceiver(u32);
    const Worker = struct {
        received: *[2]Io.Event,
        done: Io.Event = .unset,
        count: usize = 0,
        sum: u32 = 0,

        fn run(self: *@This(), receiver: Rx) void {
            var rx = receiver;
            var it = rx.iter();
            defer self.done.set(testing.io);
            defer it.deinit();
            while (it.next()) |item| {
                self.count += 1;
                self.sum += item;
                self.received[item - 7].set(testing.io);
            }
        }
    };
    var pair = try Rx.init(testing.allocator, testing.io);
    defer pair.deinit();
    var received: [2]Io.Event = @splat(.unset);
    var workers: [2]Worker = @splat(.{ .received = &received });
    var jobs: [2]Io.Future(void) = undefined;
    var started: usize = 0;
    defer {
        pair.sender.deinit();
        for (jobs[0..started]) |*job| job.cancel(testing.io);
    }
    for (&workers, &jobs) |*worker, *job| {
        var rx = pair.receiver.clone();
        errdefer rx.deinit();
        job.* = try testing.io.concurrent(Worker.run, .{ worker, rx });
        started += 1;
    }
    pair.receiver.deinit();
    for (&received, 7..) |*event, i| {
        try pair.sender.send(.medium, @intCast(i));
        try event.waitTimeout(testing.io, test_timeout);
        for (&workers) |*worker| try testing.expect(!worker.done.isSet());
    }
    pair.sender.deinit();
    for (&workers, &jobs) |*worker, *job| {
        try worker.done.waitTimeout(testing.io, test_timeout);
        job.await(testing.io);
    }
    try testing.expectEqual(2, workers[0].count + workers[1].count);
    try testing.expectEqual(15, workers[0].sum + workers[1].sum);
}

test "all tasks drain in per-priority FIFO order after disconnect" {
    var pair = try PriorityQueueReceiver(u8).init(testing.allocator, testing.io);
    defer pair.deinit();
    try testing.expect(pair.receiver.isEmpty());
    try pair.sender.send(.medium, 20);
    try pair.sender.send(.high, 30);
    try pair.sender.send(.low, 10);
    try pair.sender.spinSend(.medium, 21);
    try pair.sender.spinSend(.high, 31);
    try testing.expectEqual(5, pair.receiver.len());
    pair.sender.deinit();
    var it: Iter(u8) = pair.receiver.iter();
    defer it.deinit();
    var expected = [_]u8{ 10, 20, 30 };
    while (it.next()) |item| {
        const index = item / 10 - 1;
        try testing.expectEqual(expected[index], item);
        expected[index] += 1;
    }
    try testing.expectEqual([_]u8{ 11, 22, 32 }, expected);
    try testing.expect(it.next() == null);
}

test "new high priority task is scheduled ahead of a low backlog" {
    var pair = try PriorityQueueReceiver(u32).init(testing.allocator, testing.io);
    defer pair.deinit();
    for (0..100) |_| try pair.sender.send(.low, 1);
    try testing.expectEqual(1, try pair.receiver.pop());
    try pair.sender.send(.high, 3);
    try testing.expectEqual(3, try pair.receiver.pop());
    try testing.expectEqual(1, try pair.receiver.pop());
}

test "empty polling, clone lifetime and disconnect precedence over invalid priority" {
    var pair = try PriorityQueueReceiver(u32).init(testing.allocator, testing.io);
    defer pair.deinit();
    var rx = pair.receiver.clone();
    defer rx.deinit();
    pair.receiver.deinit();
    try testing.expect(try rx.tryPop() == null);
    try testing.expect(try rx.spinTryPop() == null);
    try pair.sender.spinSend(.low, 4);
    try testing.expectEqual(4, (try rx.spinTryPop()).?);
    rx.deinit();
    try testing.expectError(error.Disconnected, pair.sender.spinSend(.high, 7));
    try testing.expectError(error.Disconnected, pair.sender.send(.realtime_audio, 8));
}

test "nonblocking iterator can resume after empty and reports disconnect once" {
    var pair = try PriorityQueueReceiver(?u32).init(testing.allocator, testing.io);
    defer pair.deinit();
    var it: TryIter(?u32) = pair.receiver.tryIter();
    defer it.deinit();
    try testing.expect(try it.next() == null);
    try pair.sender.send(.low, null);
    try pair.sender.spinSend(.low, 13);
    pair.sender.deinit();
    try testing.expect((try it.next()).? == null);
    try testing.expectEqual(13, (try it.next()).?.?);
    try testing.expectError(error.Disconnected, it.next());
    try testing.expect(try it.next() == null);
    try testing.expect(try it.next() == null);
}

test "all pop paths distinguish drained from temporarily empty" {
    var pair = try PriorityQueueReceiver(u8).init(testing.allocator, testing.io);
    defer pair.deinit();
    try pair.sender.send(.medium, 23);
    pair.sender.deinit();
    try testing.expectEqual(23, (try pair.receiver.tryPop()).?);
    try testing.expectError(error.Disconnected, pair.receiver.tryPop());
    try testing.expectError(error.Disconnected, pair.receiver.spinTryPop());
    try testing.expectError(error.Disconnected, pair.receiver.pop());
}

test "canceling a blocked pop releases the lock and does not consume later work" {
    const Rx = PriorityQueueReceiver(u16);
    var pair = try Rx.init(testing.allocator, testing.io);
    defer pair.deinit();
    var job = try testing.io.concurrent(Rx.pop, .{&pair.receiver});
    try testing.expectError(error.Canceled, job.cancel(testing.io));
    try pair.sender.send(.medium, 123);
    try testing.expectEqual(123, try pair.receiver.pop());
}

test "weighted selection uses nonempty priorities only, independent of backlog" {
    const priorities = [_]Priority{ .high, .medium, .low };
    var pair = try PriorityQueueReceiver(u8).init(testing.allocator, testing.io);
    defer pair.deinit();
    for (priorities, 0..) |priority, i| {
        for (0..if (i == 2) @as(usize, 100) else 1) |_| try pair.sender.send(priority, @intCast(i));
    }
    var counts: [3]usize = @splat(0);
    for (0..30000) |i| {
        const index = switch (i % 3) {
            0 => try pair.receiver.pop(),
            1 => (try pair.receiver.tryPop()).?,
            else => (try pair.receiver.spinTryPop()).?,
        };
        counts[index] += 1;
        try pair.sender.spinSend(priorities[index], index);
    }
    for (counts, priorities) |count, priority| {
        const expected = priority.weight() * 300;
        try testing.expect(count > expected - 450 and count < expected + 450);
    }
    try testing.expectEqual(102, pair.receiver.len());
}

test "fresh clones restart the random stream, all receive modes use the same sequence" {
    var pair = try PriorityQueueReceiver(Priority).init(testing.allocator, testing.io);
    defer pair.deinit();
    for ([_]Priority{ .high, .medium, .low }) |p| try pair.sender.send(p, p);
    var sequence: [128]Priority = undefined;
    for (&sequence) |*slot| {
        slot.* = try pair.receiver.pop();
        try pair.sender.send(slot.*, slot.*);
    }
    var clone = pair.receiver.clone();
    defer clone.deinit();
    for (sequence) |p| {
        try testing.expectEqual(p, (try clone.spinTryPop()).?);
        try pair.sender.send(p, p);
    }
}

const OwnedTask = struct {
    drops: *usize,

    pub fn deinit(self: *OwnedTask, _: Allocator) void {
        self.drops.* += 1;
    }
};

test "queued items live to last endpoint while disconnected sends retain caller ownership" {
    var pair = try PriorityQueueReceiver(OwnedTask).init(testing.allocator, testing.io);
    defer pair.deinit();
    var drops: usize = 0;
    try pair.sender.send(.low, .{ .drops = &drops });
    try pair.sender.spinSend(.medium, .{ .drops = &drops });
    var consumed = try pair.receiver.pop();
    pair.receiver.deinit();
    var unsent: OwnedTask = .{ .drops = &drops };
    try testing.expectError(error.Disconnected, pair.sender.send(.high, unsent));
    try testing.expectEqual(0, drops);
    pair.sender.deinit();
    try testing.expectEqual(1, drops);
    consumed.deinit(testing.allocator);
    unsent.deinit(testing.allocator);
    try testing.expectEqual(3, drops);
}

fn checkOom(allocator: Allocator) !void {
    var pair = try PriorityQueueReceiver(OwnedTask).init(allocator, testing.io);
    var drops: usize = 0;
    var accepted: usize = 0;
    defer {
        std.debug.assert(pair.receiver.len() == accepted);
        pair.deinit();
        std.debug.assert(drops == accepted);
    }
    for (0..128) |i| {
        const priority = ([_]Priority{ .high, .medium, .low })[i % 3];
        if (i % 2 == 0)
            try pair.sender.send(priority, .{ .drops = &drops })
        else
            try pair.sender.spinSend(priority, .{ .drops = &drops });
        accepted += 1;
    }
}

test "every queue allocation failure leaves old items intact and the lock released" {
    try testing.checkAllAllocationFailures(testing.allocator, checkOom, .{});
}

test "concurrent shared sends and cloned receivers deliver every item exactly once" {
    const n = 4096;
    const Count = std.atomic.Value(u32);
    const Tx = PriorityQueueSender(usize);
    const Rx = PriorityQueueReceiver(usize);
    const Stress = struct {
        fn produce(sender: *const Tx, parity: usize) SendError!void {
            var i = parity;
            while (i < n) : (i += 2) {
                const p = ([_]Priority{ .low, .high, .medium })[i % 3];
                if (parity == 0) try sender.send(p, i) else try sender.spinSend(p, i);
            }
        }

        fn consume(rx: Rx, seen: *[n]Count) void {
            var receiver = rx;
            defer receiver.deinit();
            while (true) {
                const polled = receiver.spinTryPop() catch break;
                const id = polled orelse (receiver.pop() catch break);
                _ = seen[id].fetchAdd(1, .monotonic);
            }
        }
    };

    var pair = try Rx.init(testing.allocator, testing.io);
    defer pair.deinit();
    var seen: [n]Count = @splat(.init(0));
    var jobs: [3]Io.Future(void) = undefined;
    var started: usize = 0;
    defer {
        pair.sender.deinit();
        for (jobs[0..started]) |*job| job.cancel(testing.io);
    }
    for (&jobs) |*job| {
        var clone = pair.receiver.clone();
        errdefer clone.deinit();
        job.* = try testing.io.concurrent(Stress.consume, .{ clone, &seen });
        started += 1;
    }
    pair.receiver.deinit();
    var producer = try testing.io.concurrent(Stress.produce, .{ &pair.sender, 0 });
    defer producer.await(testing.io) catch {};
    try Stress.produce(&pair.sender, 1);
    try producer.await(testing.io);
    pair.sender.deinit();
    for (&jobs) |*job| job.await(testing.io);
    for (&seen) |*count| try testing.expectEqual(1, count.load(.acquire));
}

test "randomized interleaved growth and wraparound with a scheduler priority type" {
    const P = enum {
        low,
        high,
        medium,
        realtime_audio,

        pub fn weight(self: @This()) u32 {
            return switch (self) {
                .high => 6,
                .medium => 3,
                .low => 1,
                .realtime_audio => 0,
            };
        }
    };
    const Work = struct { index: usize, sequence: usize };
    const Queue = PriorityQueue(Work, P);
    var pair = try Queue.Receiver.init(testing.allocator, testing.io);
    defer pair.deinit();
    var sent: [3]usize = @splat(0);
    var received: [3]usize = @splat(0);
    var prng = std.Random.DefaultPrng.init(0x4de1);
    const random = prng.random();
    for (0..5000) |_| {
        if (random.uintLessThan(u8, 100) < 56) {
            const i = random.uintLessThan(usize, 3);
            try pair.sender.send(([_]P{ .low, .medium, .high })[i], .{ .index = i, .sequence = sent[i] });
            sent[i] += 1;
        } else if (try pair.receiver.tryPop()) |work| {
            try testing.expectEqual(received[work.index], work.sequence);
            received[work.index] += 1;
        }
    }
    pair.sender.deinit();
    var it = pair.receiver.iter();
    defer it.deinit();
    while (it.next()) |work| {
        try testing.expectEqual(received[work.index], work.sequence);
        received[work.index] += 1;
    }
    try testing.expectEqual(sent, received);
}

test "32-bit generator combines successive low and high words" {
    var words = Xoshiro128.init(0);
    var wide = Xoshiro128.init(0);
    for (0..16) |_| {
        const value = wide.next();
        try testing.expectEqual(words.next32(), @as(u32, @truncate(value)));
        try testing.expectEqual(words.next32(), @as(u32, @truncate(value >> 32)));
    }
}
