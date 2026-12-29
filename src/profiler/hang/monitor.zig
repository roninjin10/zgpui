//! Native monitor thread. Zig rewrite of crates/gpui/src/profiler/hang/monitor.rs
//! under Apache-2.0. The app owns a HangMonitor initialized to .{}, calls
//! start once, requests a flush before shutdown, then calls deinit to join.
//! Allocator, Io, scheduler clock and callback context must outlive the thread.
const std = @import("std");
const hang = @import("../hang.zig");
const p = @import("../../profiler.zig");
const Allocator = std.mem.Allocator;
const Duration = std.Io.Duration;
const Io = std.Io;
const builtin = @import("builtin");

pub const HangMonitorConfig = struct {
    threshold: Duration,
    frame_budget: Duration,
    interval: Duration,
};
pub const HangMonitorError = std.Thread.SpawnError || Allocator.Error || error{ AlreadyStarted, Unsupported, InvalidInterval };
pub const HangMonitorPollReason = enum { interval, flush };

/// Incidents are borrowed for the duration of the callback. Serialize or
/// copy retained data there. An OOM is reported, and the detector retries
/// the batch on the next poll.
pub const HangMonitorPoll = struct {
    incidents: []const hang.HangIncident,
    first_present_at: ?p.Instant,
    active_time: Duration,
    reason: HangMonitorPollReason,
    failure: ?Allocator.Error = null,
};

const Request = struct {
    allocator: Allocator,
    io: Io,
    next: ?*Request = null,
    refs: std.atomic.Value(u8) = .init(2),
    done: Io.Event = .unset,
    failure: ?Allocator.Error = null,

    fn release(self: *Request) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.allocator.destroy(self);
    }
};

/// Independent one-shot completion. Dropping it early does not cancel the
/// flush. Completion is published only after the callback has returned.
pub const Flush = struct {
    request: *Request,
    pub fn isDone(self: Flush) bool {
        return self.request.done.isSet();
    }
    pub fn wait(self: Flush) Allocator.Error!void {
        self.request.done.waitUncancelable(self.request.io);
        if (self.request.failure) |err| return err;
    }
    pub fn deinit(self: *Flush) void {
        self.request.release();
        self.* = undefined;
    }
};

const State = struct {
    allocator: Allocator,
    io: Io,
    detector: hang.HangDetector,
    interval: Duration,
    context: *anyopaque,
    on_poll: *const fn (*anyopaque, HangMonitorPoll) void,
    mutex: Io.Mutex = .init,
    wake: Io.Event = .unset,
    closing: bool = false,
    head: ?*Request = null,
    tail: ?*Request = null,

    fn run(self: *State) void {
        if (comptime builtin.os.tag == .macos) _ = std.c.pthread_setname_np("HangDetection");
        defer self.detector.deinit();
        while (true) {
            self.mutex.lockUncancelable(self.io);
            const request = self.head;
            if (request) |r| {
                self.head = r.next;
                if (self.head == null) self.tail = null;
            } else if (self.closing) {
                self.mutex.unlock(self.io);
                return;
            } else self.wake.reset();
            self.mutex.unlock(self.io);

            if (request == null) {
                const timeout: Io.Timeout = .{ .duration = .{ .raw = self.interval, .clock = .awake } };
                if (self.wake.waitTimeout(self.io, timeout)) |_| {
                    continue;
                } else |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => continue,
                }
            }
            var failure: ?Allocator.Error = null;
            const incidents: []hang.HangIncident = self.detector.poll() catch |err| blk: {
                failure = err;
                break :blk &.{};
            };
            defer p.deinitSlice(self.detector.allocator, incidents);
            const cap: Duration = .fromNanoseconds(self.interval.nanoseconds *| 2);
            self.on_poll(self.context, .{
                .incidents = incidents,
                .first_present_at = self.detector.firstPresentAt(),
                .active_time = self.detector.takeActiveTime(self.detector.now(), cap),
                .reason = if (request == null) .interval else .flush,
                .failure = failure,
            });
            if (request) |r| {
                r.failure = failure;
                r.done.set(self.io);
                r.release();
            }
        }
    }
};

pub const HangMonitor = struct {
    state: ?*State = null,
    thread: std.Thread = undefined,

    /// context is a mutable pointer, on_poll is fn(@TypeOf(context), HangMonitorPoll) void.
    pub fn start(self: *HangMonitor, a: Allocator, io: Io, stream: p.journal.ForegroundJournal, config: HangMonitorConfig, context: anytype, comptime on_poll: fn (@TypeOf(context), HangMonitorPoll) void) HangMonitorError!void {
        if (self.state != null) return error.AlreadyStarted;
        var detector = hang.HangDetector.init(a, stream, config.threshold, config.frame_budget);
        errdefer detector.deinit();
        self.* = try spawn(a, io, detector, config.interval, context, on_poll);
    }
    /// Takes ownership of detector on success. Uses a dedicated native thread
    /// so the scheduler itself need not be making progress.
    pub fn spawn(a: Allocator, io: Io, detector: hang.HangDetector, interval: Duration, context: anytype, comptime on_poll: fn (@TypeOf(context), HangMonitorPoll) void) HangMonitorError!HangMonitor {
        if (comptime builtin.single_threaded or builtin.cpu.arch.isWasm()) return error.Unsupported;
        if (interval.nanoseconds < 0) return error.InvalidInterval;
        const Adapter = struct {
            fn call(ptr: *anyopaque, poll: HangMonitorPoll) void {
                on_poll(@ptrCast(@alignCast(ptr)), poll);
            }
        };
        const state = try a.create(State);
        errdefer a.destroy(state);
        state.* = .{ .allocator = a, .io = io, .detector = detector, .interval = interval, .context = context, .on_poll = Adapter.call };
        const thread = try std.Thread.spawn(.{ .allocator = a }, State.run, .{state});
        if (comptime builtin.os.tag != .macos) thread.setName(io, "HangDetection") catch {};
        return .{ .state = state, .thread = thread };
    }

    /// Thread-safe while the monitor is alive. Serialize deinit with callers.
    pub fn requestFlush(self: *const HangMonitor) !?Flush {
        const state = self.state orelse return null;
        const request = try state.allocator.create(Request);
        request.* = .{ .allocator = state.allocator, .io = state.io };
        state.mutex.lockUncancelable(state.io);
        defer state.mutex.unlock(state.io);
        if (state.closing) {
            state.allocator.destroy(request);
            return null;
        }
        if (state.tail) |tail| tail.next = request else state.head = request;
        state.tail = request;
        state.wake.set(state.io);
        return .{ .request = request };
    }
    pub fn flush(self: *const HangMonitor) !void {
        var receipt = try self.requestFlush() orelse return;
        defer receipt.deinit();
        try receipt.wait();
    }
    /// Finish pending requests and join. Do not join from on_poll.
    pub fn deinit(self: *HangMonitor) void {
        const state = self.state orelse return;
        state.mutex.lockUncancelable(state.io);
        state.closing = true;
        state.wake.set(state.io);
        state.mutex.unlock(state.io);
        self.thread.join();
        state.allocator.destroy(state);
        self.* = .{};
    }
};

test "native monitor polls at interval, flushes in FIFO order and acknowledges only after callback" {
    if (builtin.single_threaded or builtin.cpu.arch.isWasm()) return error.SkipZigTest;
    const testing = std.testing;
    const a = testing.allocator;
    const io = testing.io;
    const Context = struct {
        interval_seen: Io.Event = .unset,
        flush_entered: Io.Event = .unset,
        continue_callback: Io.Event = .unset,
        intervals: usize = 0,
        flushes: usize = 0,
        incidents: usize = 0,
        thread: ?std.Thread.Id = null,
        failed: bool = false,

        fn onPoll(self: *@This(), poll: HangMonitorPoll) void {
            if (poll.failure != null) self.failed = true;
            if (self.thread) |id| {
                if (id != std.Thread.getCurrentId()) self.failed = true;
            } else self.thread = std.Thread.getCurrentId();
            self.incidents += poll.incidents.len;
            switch (poll.reason) {
                .interval => {
                    self.intervals += 1;
                    self.interval_seen.set(testing.io);
                },
                .flush => {
                    if (self.flushes == 0) {
                        self.flush_entered.set(testing.io);
                        self.continue_callback.waitUncancelable(testing.io);
                    }
                    self.flushes += 1;
                },
            }
        }
    };
    var ctx: Context = .{};
    var clock: @import("../common.zig").TestClock = .{ .time = .fromNanoseconds(30_000_000) };
    var stream = try p.journal.installIsolated(a, clock.clock(), 64, 4);
    defer stream.deinit();
    var monitor: HangMonitor = .{};
    defer monitor.deinit();
    defer ctx.continue_callback.set(io);
    const config: HangMonitorConfig = .{ .threshold = .fromMilliseconds(10), .frame_budget = .fromMilliseconds(7), .interval = .fromMilliseconds(3) };
    try monitor.start(a, io, stream, config, &ctx, Context.onPoll);
    try testing.expectError(error.AlreadyStarted, monitor.start(a, io, stream, config, &ctx, Context.onPoll));
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
    try ctx.interval_seen.waitTimeout(io, timeout);
    p.journal.beginForegroundTurn();
    p.journal.recordInput(.{ .kind = "key_down", .start = .zero, .end = clock.now(), .caused_invalidation = false });
    p.journal.endForegroundTurn();
    var first = (try monitor.requestFlush()).?;
    defer first.deinit();
    try ctx.flush_entered.waitTimeout(io, timeout);
    try testing.expect(!first.isDone());
    var dropped = (try monitor.requestFlush()).?;
    dropped.deinit();
    var final = (try monitor.requestFlush()).?;
    defer final.deinit();
    try testing.expect(!final.isDone());
    ctx.continue_callback.set(io);
    try final.wait();
    try testing.expect(first.isDone());
    try first.wait();
    try monitor.flush();
    monitor.deinit();
    try testing.expect(try monitor.requestFlush() == null);
    try testing.expect(!ctx.failed);
    try testing.expect(ctx.thread.? != std.Thread.getCurrentId());
    try testing.expect(ctx.intervals > 0);
    try testing.expectEqual(4, ctx.flushes);
    try testing.expectEqual(1, ctx.incidents);
}
