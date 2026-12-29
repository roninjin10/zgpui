//! Main-thread async closures from crates/gpui/src/app/async_context.rs,
//! app/context.rs and window.rs. Native Zig rewrite under Apache-2.0.
const std = @import("std");
const wc = @import("../window_context.zig");
const Context = wc.WindowContext;
const Window = @import("../window.zig").Window;
const s = @import("../scheduler.zig");
const capture = @import("callback.zig").capture;
const common = @import("../element/common.zig");

/// A one-shot prompt answer. A missing sender produces cancellation once.
pub const PromptReceiver = struct {
    pub const Output = usize;
    task: ?s.Task(usize) = null,
    reply: ?*@import("../window/prompt/receiver.zig").Reply = null,
    consumed: bool = false,

    pub fn poll(self: *PromptReceiver, waker: s.Waker) s.Poll(usize) {
        if (self.consumed) return .{ .failed = error.AlreadyConsumed };
        const result: s.Poll(usize) = if (self.task) |*task| task.poll(waker) else if (self.reply) |reply| reply.poll(waker) else .cancelled;
        if (result != .pending) self.consumed = true;
        return result;
    }

    pub fn deinit(self: *PromptReceiver) void {
        if (self.task) |*task| task.deinit();
        if (self.reply) |reply| reply.dropReceiver();
        self.* = .{ .consumed = true };
    }
};

fn Return(comptime Weak: type, comptime Cb: type) type {
    const args = if (Weak == void) .{} else .{@as(*const Weak, undefined)};
    return @TypeOf(@as(*Cb, undefined).runOwned(args ++ .{@as(*Context, undefined)}));
}

/// A closure may compute a value immediately or build a scheduler future.
/// Construction errors become failed polls. A future's declared Output is
/// forwarded intact, including its own fallible payload, if any.
pub fn Output(comptime Weak: type, comptime F: type) type {
    const T = common.Payload(Return(Weak, F));
    return if (std.meta.hasFn(T, "poll")) T.Output else T;
}

/// The closure runs once on first poll, after the executor has pinned the
/// job. Its future may borrow the weak entity and context between polls.
/// Their lifetime extends through future and closure destruction.
pub fn submit(cx: anytype, priority: s.Priority, weak: anytype, f: anytype) !s.Task(Output(@TypeOf(weak), @TypeOf(capture(f)))) {
    const fg = cx.foreground orelse return error.NoApplication;
    const Weak = @TypeOf(weak);
    const F = @TypeOf(capture(f));
    const T = common.Payload(Return(Weak, F));
    const async_result = std.meta.hasFn(T, "poll");
    const cb = capture(f);
    const Job = struct {
        pub const Output = @import("tasks.zig").Output(Weak, F);
        context: Context,
        entity: Weak,
        callback: @TypeOf(cb),
        future: if (async_result) ?T else void = if (async_result) null else {},

        fn start(self: *@This()) anyerror!T {
            const args = if (Weak == void) .{} else .{@as(*const Weak, &self.entity)};
            return self.callback.runOwned(args ++ .{&self.context});
        }

        pub fn poll(self: *@This(), waker: s.Waker) s.Poll(@import("tasks.zig").Output(Weak, F)) {
            if (async_result) {
                if (self.future == null) self.future = self.start() catch |err| return .{ .failed = err };
                return self.future.?.poll(waker);
            }
            return .{ .ready = self.start() catch |err| return .{ .failed = err } };
        }

        pub fn deinit(self: *@This()) void {
            if (async_result) if (self.future) |*future| @import("../scheduler/core.zig").dropValue(future);
            @import("../scheduler/core.zig").dropValue(&self.callback.value);
            if (Weak != void) self.entity.deinit();
            self.context.deinit();
        }
    };
    var context = try cx.toWeak();
    errdefer context.deinit();
    return fg.spawnWithPriority(priority, Job{ .context = context, .entity = weak, .callback = cb });
}

/// As in Context.spawn_in, the closure receives a non-retaining entity.
pub fn spawnIn(context: anytype, window: *const Window, f: anytype) !s.Task(Output(@TypeOf(context.weakEntity()), @TypeOf(capture(f)))) {
    return spawnInWithPriority(context, .medium, window, f);
}

pub fn spawnInWithPriority(context: anytype, priority: s.Priority, window: *const Window, f: anytype) !s.Task(Output(@TypeOf(context.weakEntity()), @TypeOf(capture(f)))) {
    if (window.app != context.app) return error.WrongContext;
    var cx = try wc.toAsync(window);
    defer cx.deinit();
    var weak = context.weakEntity();
    errdefer weak.deinit();
    return submit(&cx, priority, weak, f);
}
