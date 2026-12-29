//! Retained browser dispatcher with cancellable task IDs. Normal work runs
//! in macrotasks so a self-waking future cannot starve input or animation.
const std = @import("std");
const s = @import("../scheduler.zig");
const ps = @import("../platform_scheduler.zig");
const exe = @import("../executor.zig");
const Host = @import("host.zig").Host;
const A = std.mem.Allocator;
const D = WebDispatcher;
pub const WebDispatcher = struct {
    allocator: A,
    io: std.Io,
    host: Host,
    group: std.Io.Group = .init,
    refs: usize = 1,
    closed: bool = false,
    tasks: std.AutoHashMapUnmanaged(u32, s.Runnable) = .empty,
    next: u32 = 1,
    pub fn init(a: A, io: std.Io, host: Host) !*D {
        const self = try a.create(D);
        self.* = .{ .allocator = a, .io = io, .host = host };
        return self;
    }
    fn get(ctx: *anyopaque) *D {
        return @ptrCast(@alignCast(ctx));
    }
    fn retain(ctx: *anyopaque) void {
        get(ctx).refs += 1;
    }
    fn release(ctx: *anyopaque) void {
        const d = get(ctx);
        d.refs -= 1;
        if (d.refs == 0) {
            std.debug.assert(d.tasks.count() == 0);
            d.tasks.deinit(d.allocator);
            d.allocator.destroy(d);
        }
    }
    /// Shutdown breaks cycles between scheduled tasks and executor handles.
    /// Retained executors reject subsequent submissions.
    pub fn deinit(self: *D) void {
        self.closed = true;
        var jobs = self.tasks;
        self.tasks = .empty;
        var it = jobs.iterator();
        while (it.next()) |item| {
            self.host.send(.cancel, .{ .id = item.key_ptr.* });
            item.value_ptr.fail(error.DispatcherClosed);
        }
        jobs.deinit(self.allocator);
        release(self);
    }
    pub fn dispatcher(self: *D) ps.PlatformDispatcher {
        return .{ .allocator = self.allocator, .io = self.io, .context = self, .blocking_group = &self.group, .lifetime = .{ .retain = retain, .release = release }, .vtable = &.{ .is_main_thread = main, .dispatch = dispatch, .dispatch_on_main_thread = dispatch, .dispatch_after = after, .dispatch_on_main_thread_when_idle = idle, .idle_time_remaining = remaining, .now = clock, .spawn_dedicated_thread = dedicated } };
    }
    pub fn foreground(self: *D) !exe.ForegroundExecutor {
        return .init(self.dispatcher());
    }
    pub fn deliver(self: *D, id: u32) bool {
        const entry = self.tasks.fetchRemove(id) orelse return false;
        entry.value.run();
        return true;
    }
    fn main(_: *anyopaque) bool {
        return true;
    }
    fn clock(ctx: *anyopaque) s.Instant {
        return get(ctx).host.now();
    }
    fn remaining(ctx: *anyopaque) ?s.Duration {
        const result = get(ctx).host.call(.idle_remaining, .{});
        if (result < 0) return null;
        return .{ .nanoseconds = @intFromFloat(@min(result, 1e9) * 1e6) };
    }
    fn submit(d: *D, job: s.Runnable, mode: u32, ms: f64, priority: s.Priority) !void {
        if (d.closed) return error.DispatcherClosed;
        var id = d.next;
        while (id == 0 or d.tasks.contains(id)) id +%= 1;
        d.next = id +% 1;
        try d.tasks.put(d.allocator, id, job);
        if (d.host.call(.schedule, .{ .id = id, .flags = mode, .x = ms, .y = @floatFromInt(@backingInt(priority)) }) == 0) {
            _ = d.tasks.remove(id);
            return error.ScheduleFailed;
        }
    }
    fn dispatch(ctx: *anyopaque, job: s.Runnable, priority: s.Priority) void {
        submit(get(ctx), job, 0, 0, priority) catch |err| job.fail(err);
    }
    fn after(ctx: *anyopaque, duration: s.Duration, job: s.Runnable) !void {
        return submit(get(ctx), job, 1, @floatFromInt(std.math.clamp(@divTrunc(duration.nanoseconds, 1_000_000), 0, std.math.maxInt(i32))), .high);
    }
    fn idle(ctx: *anyopaque, job: s.Runnable, timeout: ?s.Duration) void {
        const ms: f64 = if (timeout) |duration| @floatFromInt(std.math.clamp(@divTrunc(duration.nanoseconds, 1_000_000), 0, std.math.maxInt(u32))) else -1;
        submit(get(ctx), job, 2, ms, .low) catch |err| job.fail(err);
    }
    fn dedicated(_: *anyopaque, _: []const u8, _: s.ThreadPriority, _: s.ThreadBody) !void {
        return error.WebAssemblyThreadsUnavailable;
    }
};
