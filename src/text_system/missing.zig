//! Bounded producer queue and single-consumer deduplication for missing glyphs.
const std = @import("std");
const f = @import("../font.zig");
const Allocator = std.mem.Allocator;
const Waker = @import("../scheduler.zig").Waker;
const Glyph = f.MissingGlyph;
const limit = f.MAX_REPORTED_MISSING_GLYPHS;
const Queued = struct { generation: usize, glyph: Glyph };

/// One reference for the producer plus one if a receiver has been taken.
pub const Channel = struct {
    allocator: Allocator,
    io: std.Io,
    queue: std.Io.Queue(Queued),
    storage: [limit]Queued = undefined,
    refs: std.atomic.Value(usize) = .init(1),
    taken: std.atomic.Value(bool) = .init(false),
    generation: std.atomic.Value(usize) = .init(0),
    waiter_lock: std.Io.Mutex = .init,
    waiter: ?Waker = null,

    fn exchangeWaiter(self: *Channel, next: ?Waker) ?Waker {
        self.waiter_lock.lockUncancelable(self.io);
        defer self.waiter_lock.unlock(self.io);
        const old = self.waiter;
        self.waiter = next;
        return old;
    }

    fn signal(self: *Channel) void {
        // Scheduling may run cleanup. Never invoke a waker or release its
        // last reference with the channel or queue mutex held.
        if (self.exchangeWaiter(null)) |w| w.wake();
    }

    pub fn create(a: Allocator, io: std.Io) !*Channel {
        const self = try a.create(Channel);
        self.* = .{ .allocator = a, .io = io, .queue = .init(&self.storage) };
        return self;
    }

    pub fn takeReceiver(self: *Channel) ?MissingGlyphReceiver {
        if (self.taken.swap(true, .acq_rel)) return null;
        _ = self.refs.fetchAdd(1, .monotonic);
        return .{ .channel = self };
    }

    pub fn closeSender(self: *Channel) void {
        self.queue.close(self.io);
        self.signal();
        self.release();
    }

    fn drain(self: *Channel) void {
        while (self.queue.getOneUncancelable(self.io)) |record| {
            var glyph = record.glyph;
            glyph.deinit(self.allocator);
        } else |_| {}
    }

    fn release(self: *Channel) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.drain();
        self.allocator.destroy(self);
    }

    pub fn reset(self: *Channel) void {
        _ = self.generation.fetchAdd(1, .acq_rel);
    }

    fn pin(ptr: *anyopaque) void {
        const channel: *Channel = @ptrCast(@alignCast(ptr));
        _ = channel.refs.fetchAdd(1, .monotonic);
    }

    fn unpin(ptr: *anyopaque) void {
        const channel: *Channel = @ptrCast(@alignCast(ptr));
        channel.release();
    }

    pub fn sink(self: *Channel) f.MissingGlyphSink {
        return .{ .context = self, .report_fn = report, .retain_fn = pin, .release_fn = unpin };
    }

    // A platform may use a short-lived allocator. Copy into channel storage
    // before returning. Never wait for capacity, or run client code here.
    fn report(context: *anyopaque, source: Allocator, reports: []Glyph) void {
        const self: *Channel = @ptrCast(@alignCast(context));
        defer Glyph.deinitMany(source, reports);
        const generation = self.generation.load(.acquire);
        var published = false;
        defer if (published) self.signal();
        var seen: std.HashMapUnmanaged(Glyph, void, Glyph.Context, 80) = .empty;
        defer seen.deinit(self.allocator);
        for (reports) |glyph| {
            if ((seen.getOrPut(self.allocator, glyph) catch break).found_existing) continue;
            var queued: Queued = .{ .generation = generation, .glyph = glyph.clone(self.allocator) catch break };
            if ((self.queue.putUncancelable(self.io, &.{queued}, 0) catch 0) == 0) {
                queued.glyph.deinit(self.allocator);
                break;
            }
            published = true;
        }
    }
};

/// A move-only endpoint. Calls to recv and tryRecv require exclusive access.
/// Free each returned batch with freeBatch, including the grapheme strings.
/// It is safe for the receiver to outlive the text system.
pub const MissingGlyphReceiver = struct {
    channel: *Channel,
    state: f.MissingGlyphState = .{},

    pub fn deinit(self: *MissingGlyphReceiver) void {
        const c = self.channel;
        self.cancelWait();
        c.queue.close(c.io);
        c.drain();
        self.state.deinit(c.allocator);
        c.release();
        self.* = undefined;
    }

    pub fn freeBatch(self: *MissingGlyphReceiver, batch: []Glyph) void {
        Glyph.deinitMany(self.channel.allocator, batch);
    }

    /// Wait for at least one new cluster, cancellation, or channel closure.
    pub fn recv(self: *MissingGlyphReceiver) ![]Glyph {
        while (true) {
            if (try self.poll(true)) |batch| return batch;
            // Do not indefinitely starve cancellation on a queue full of duplicates.
            try self.channel.io.checkCancel();
            if (!@import("builtin").single_threaded) std.Thread.yield() catch {};
        }
    }

    /// Consume up to one queue's worth of reports without waiting.
    pub fn tryRecv(self: *MissingGlyphReceiver) !?[]Glyph {
        return self.poll(false);
    }

    /// Single-consumer async receive. Arm before inspecting the queue:
    /// a racing producer either finds the waker or has already enqueued.
    /// Null means pending. Close, failure and successful reads disarm it.
    pub fn pollRecv(self: *MissingGlyphReceiver, waker: Waker) !?[]Glyph {
        if (self.channel.exchangeWaiter(waker.clone())) |old| old.deinit();
        errdefer self.cancelWait();
        var exhausted = false;
        const result = try self.pollBatch(false, &exhausted) orelse {
            if (exhausted) {
                // The bounded batch consisted only of stale or duplicate
                // glyphs. A sender that closed before we armed the waiter
                // can no longer wake us. Yield once and probe for closure.
                self.cancelWait();
                waker.wakeByRef();
            }
            return null;
        };
        self.cancelWait();
        return result;
    }

    pub fn cancelWait(self: *MissingGlyphReceiver) void {
        if (self.channel.exchangeWaiter(null)) |old| old.deinit();
    }

    fn poll(self: *MissingGlyphReceiver, wait: bool) !?[]Glyph {
        var exhausted = false;
        return self.pollBatch(wait, &exhausted);
    }

    fn pollBatch(self: *MissingGlyphReceiver, wait: bool, exhausted: *bool) !?[]Glyph {
        const c = self.channel;
        const a = c.allocator;
        var batch: std.ArrayList(Glyph) = .empty;
        defer {
            for (batch.items) |*glyph| glyph.deinit(a);
            batch.deinit(a);
        }
        for (0..limit) |i| {
            var slot: [1]Queued = undefined;
            const count = if (wait and i == 0)
                try c.queue.get(c.io, &slot, 1)
            else
                c.queue.getUncancelable(c.io, &slot, 0) catch {
                    if (batch.items.len == 0) return error.Closed;
                    break;
                };
            if (count == 0) break;
            const generation = c.generation.load(.acquire);
            if (self.state.generation != generation) {
                self.state.reset(a, generation);
                for (batch.items) |*glyph| glyph.deinit(a);
                batch.clearRetainingCapacity();
            }
            const record = &slot[0];
            errdefer record.glyph.deinit(a);
            if (record.generation == generation and try self.state.record(a, record.glyph)) {
                try batch.append(a, record.glyph);
            } else record.glyph.deinit(a);
        } else exhausted.* = true;
        if (batch.items.len == 0) return null;
        return try batch.toOwnedSlice(a);
    }
};

test "app parity full stale glyph batch rechecks a sender closed before waiter registration" {
    const Probe = struct {
        wakes: usize = 0,
        fn clone(w: Waker) Waker {
            return w;
        }
        fn wake(w: Waker) void {
            const self: *@This() = @ptrCast(@alignCast(w.context));
            self.wakes += 1;
        }
        fn drop(_: Waker) void {}
    };
    const a = std.testing.allocator;
    var probe: Probe = .{};
    const waker: Waker = .{ .context = &probe, .vtable = &.{ .clone = Probe.clone, .wake = Probe.wake, .drop = Probe.drop } };
    const channel = try Channel.create(a, std.testing.io);
    var receiver = channel.takeReceiver().?;
    defer receiver.deinit();
    {
        defer channel.closeSender();
        for (0..limit) |_| {
            var entry = Queued{ .generation = 0, .glyph = try Glyph.init("a", .proportional).clone(a) };
            errdefer entry.glyph.deinit(a);
            try std.testing.expectEqual(1, try channel.queue.putUncancelable(channel.io, &.{entry}, 0));
        }
        channel.reset();
    }
    try std.testing.expect(try receiver.pollRecv(waker) == null);
    try std.testing.expectEqual(1, probe.wakes);
    try std.testing.expect(channel.waiter == null);
    try std.testing.expectError(error.Closed, receiver.pollRecv(waker));
}
