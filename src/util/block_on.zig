//! Native block_on as exported in zed-industries/gpui crates/gpui/src/gpui.rs
//! at 8033604e6b36262fd4548998ff5d0091d824ff37. Zig rewrite under Apache-2.0
//! using GPUI's scheduler wakers and native parking primitive.

const std = @import("std");
const s = @import("../scheduler.zig");
const future = @import("future.zig");

fn intoFuture(value: anytype) if (std.meta.hasMethod(@TypeOf(value), "intoFuture"))
    @TypeOf(value.intoFuture())
else
    @TypeOf(value) {
    if (comptime std.meta.hasMethod(@TypeOf(value), "intoFuture")) return value.intoFuture();
    return value;
}

/// Poll on the current thread, parking until woken between pending polls.
/// Takes ownership of a future value even on allocation or wait failure.
/// Pass a pointer for a borrowed future, or a value with an infallible
/// intoFuture() conversion. The caller owns the returned output.
/// A cancelled future returns error.TaskCancelled. Cancellation of this
/// thread's Io wait returns error.Canceled, even on repeated self-wakes.
///
/// This does not run a UI queue or advance a virtual clock. Use the relevant
/// executor's blockOn for deterministic scheduling. Waker clones can outlive
/// this call, so the thread-safe allocator and Io must outlive those clones.
pub fn blockOn(allocator: std.mem.Allocator, io: std.Io, value: anytype) anyerror!future.OutputOf(@TypeOf(intoFuture(value))) {
    if (@import("builtin").cpu.arch.isWasm()) @compileError("blockOn requires native thread parking");
    const F = @TypeOf(intoFuture(value));
    const T = future.OutputOf(F);
    const Adapter = struct {
        io: std.Io,
        source: F,
        output: T = undefined,

        fn poll(context: *anyopaque, waker: s.Waker) s.Poll(void) {
            const self: *@This() = @ptrCast(@alignCast(context));
            switch (self.source.poll(waker)) {
                .ready => |result| {
                    self.output = result;
                    return .{ .ready = {} };
                },
                .pending => {
                    // A synchronous wake can make the native event wait
                    // return immediately, bypassing its cancellation point.
                    self.io.checkCancel() catch |err| return .{ .failed = err };
                    return .pending;
                },
                .cancelled => return .cancelled,
                .failed => |err| return .{ .failed = err },
            }
        }
    };
    var adapter: Adapter = .{ .io = io, .source = intoFuture(value) };
    defer future.dropFuture(&adapter.source);
    if (!try s.nativeBlock(allocator, io, .{ .context = &adapter, .poll_fn = Adapter.poll }, null))
        return error.Incomplete;
    return adapter.output;
}

const t = std.testing;

test "blockOn pins the converted future, coalesces early wakes and supports nested waits" {
    const Converted = struct {
        conversions: *usize,
        drops: *usize,

        const Pinned = struct {
            owner: std.Thread.Id,
            drops: *usize,
            address: ?*@This() = null,
            polls: u32 = 0,

            pub const Output = u32;
            pub fn poll(self: *@This(), w: s.Waker) s.Poll(Output) {
                if (std.Thread.getCurrentId() != self.owner) return .{ .failed = error.WrongThread };
                if (self.address == null) self.address = self;
                if (self.address.? != self) return .{ .failed = error.Moved };
                self.polls += 1;
                if (self.polls == 64) return .{ .ready = self.polls };
                w.wakeByRef();
                w.clone().wake();
                blockOn(t.allocator, t.io, s.Yield{}) catch |err| return .{ .failed = err };
                return .pending;
            }
            pub fn deinit(self: *@This()) void {
                self.drops.* += 1;
            }
        };
        pub fn intoFuture(self: @This()) Pinned {
            self.conversions.* += 1;
            return .{ .owner = std.Thread.getCurrentId(), .drops = self.drops };
        }
    };
    var conversions: usize = 0;
    var drops: usize = 0;
    const value = Converted{ .conversions = &conversions, .drops = &drops };
    try t.expectEqual(64, try blockOn(t.allocator, t.io, value));
    try t.expectEqual(1, conversions);
    try t.expectEqual(1, drops);
}

test "blockOn joins native workers and timers without pumping local work" {
    const Id = struct {
        pub const Output = std.Thread.Id;
        pub fn poll(_: *@This(), _: s.Waker) s.Poll(Output) {
            return .{ .ready = std.Thread.getCurrentId() };
        }
    };
    var rt = try s.NativeRuntime.init(t.allocator, t.io, .{ .workers = 1 });
    defer rt.deinit();
    const native = rt.scheduler();
    const fg = native.foreground();
    defer fg.deinit();
    const bg = native.background();
    defer bg.deinit();
    var local = try fg.spawn(Id{});
    defer local.deinit();
    const worker = try bg.spawn(Id{});
    try t.expect(try blockOn(t.allocator, t.io, worker) != std.Thread.getCurrentId());
    try blockOn(t.allocator, t.io, try bg.timer(.fromMilliseconds(1)));

    const pair = try s.Timer.init(t.allocator, t.io);
    defer pair.sender.deinit();
    const timed = try future.FutureExt.withTimeout(pair.timer, .fromMilliseconds(2), bg);
    var result = try blockOn(t.allocator, t.io, timed);
    try t.expectError(error.Timeout, result.take());
    try t.expect(!local.isReady());
    native.run();
    try t.expectEqual(std.Thread.getCurrentId(), try blockOn(t.allocator, t.io, &local));
}

test "blockOn preserves ready error values, poll failures and cancellation and drops only owned inputs" {
    const Probe = struct {
        drops: *usize,
        result: s.Poll(u32),
        pub const Output = u32;
        pub fn poll(self: *@This(), _: s.Waker) s.Poll(Output) {
            return self.result;
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    var drops: usize = 0;
    try t.expectError(error.TaskCancelled, blockOn(t.allocator, t.io, Probe{ .drops = &drops, .result = .cancelled }));
    try t.expectError(error.Aborted, blockOn(t.allocator, t.io, Probe{ .drops = &drops, .result = .{ .failed = error.Aborted } }));
    try t.expectEqual(2, drops);
    var borrowed = Probe{ .drops = &drops, .result = .{ .ready = 17 } };
    try t.expectError(error.OutOfMemory, blockOn(t.failing_allocator, t.io, &borrowed));
    try t.expectEqual(17, try blockOn(t.allocator, t.io, &borrowed));
    try t.expectEqual(2, drops);
    try t.expectError(error.OutOfMemory, blockOn(t.failing_allocator, t.io, borrowed));
    try t.expectEqual(3, drops);
    const Result = error{Aborted}!u32;
    try t.expectError(error.Aborted, try blockOn(t.allocator, t.io, s.Task(Result).ready(error.Aborted)));
    try t.expectEqual(31, try try blockOn(t.allocator, t.io, s.Task(Result).ready(31)));
}

test "blockOn lets retained wakers fire after completion or a cancelled I/O wait" {
    const State = struct {
        started: std.Io.Event = .unset,
        late: ?s.Waker = null,
        drops: usize = 0,

        const Self = @This();
        const Wait = struct {
            state: *Self,
            pending: bool,
            pub const Output = void;
            pub fn poll(self: *@This(), w: s.Waker) s.Poll(void) {
                if (self.state.late != null) return .{ .failed = error.SpuriousPoll };
                self.state.late = w.clone();
                self.state.started.set(t.io);
                return if (self.pending) .pending else .{ .ready = {} };
            }
            pub fn deinit(self: *@This()) void {
                self.state.drops += 1;
            }
        };
        fn run(self: *@This(), pending: bool) anyerror!void {
            return blockOn(t.allocator, t.io, Wait{ .state = self, .pending = pending });
        }
    };
    for ([_]bool{ true, false }) |pending| {
        var state: State = .{};
        defer if (state.late) |w| w.deinit();
        var job = try t.io.concurrent(State.run, .{ &state, pending });
        defer job.cancel(t.io) catch {};
        try state.started.waitTimeout(t.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
        if (pending) {
            try t.expectError(error.Canceled, job.cancel(t.io));
        } else {
            try job.await(t.io);
        }
        try t.expectEqual(1, state.drops);
        state.late.?.wakeByRef();
        state.late.?.clone().wake();
    }
}

test "blockOn observes I/O cancellation between synchronous self-wakes" {
    const Busy = struct {
        started: *std.Io.Event,
        polls: usize = 0,
        pub const Output = void;
        pub fn poll(self: *@This(), w: s.Waker) s.Poll(Output) {
            self.polls += 1;
            if (self.polls == 2) self.started.set(t.io);
            if (self.polls == 10_000_000) return .{ .failed = error.MissedCancellation };
            w.wakeByRef();
            return .pending;
        }
        fn run(self: @This()) anyerror!void {
            return blockOn(t.allocator, t.io, self);
        }
    };
    var started: std.Io.Event = .unset;
    var job = try t.io.concurrent(Busy.run, .{Busy{ .started = &started }});
    defer job.cancel(t.io) catch {};
    try started.waitTimeout(t.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try t.expectError(error.Canceled, job.cancel(t.io));
}
