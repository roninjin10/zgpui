//! Retained browser dispatcher with cancellable task IDs. Normal work runs
//! in macrotasks so a self-waking future cannot starve input or animation.
const std = @import("std");
const s = @import("../scheduler.zig");
const ps = @import("../platform_scheduler.zig");
const exe = @import("../executor.zig");
const Host = @import("host.zig").Host;
const A = std.mem.Allocator;
const D = WebDispatcher;
const threads = @import("threads.zig");
pub const WebDispatcher = struct {
    allocator: A,
    io: std.Io,
    host: Host,
    group: std.Io.Group = .init,
    refs: std.atomic.Value(usize) = .init(1),
    mutex: std.Io.Mutex = .init,
    pool: ?*threads.Pool = null,
    closed: bool = false,
    tasks: std.AutoHashMapUnmanaged(u32, s.Runnable) = .empty,
    next: u32 = 1,
    pub fn init(a: A, io: std.Io, host: Host) !*D {
        return initWithOptions(a, io, host, true);
    }
    pub fn initWithOptions(a: A, io: std.Io, host: Host, allow_threads: bool) !*D {
        const self = try a.create(D);
        errdefer a.destroy(self);
        self.* = .{ .allocator = a, .io = io, .host = host, .pool = if (threads.enabled and allow_threads) try threads.Pool.create(a, io, host) else null };
        return self;
    }
    fn get(ctx: *anyopaque) *D {
        return @ptrCast(@alignCast(ctx));
    }
    fn retain(ctx: *anyopaque) void {
        _ = get(ctx).refs.fetchAdd(1, .monotonic);
    }
    fn release(ctx: *anyopaque) void {
        const d = get(ctx);
        if (d.refs.fetchSub(1, .acq_rel) == 1) {
            if (threads.enabled) if (d.pool) |pool| pool.release();
            std.debug.assert(d.tasks.count() == 0);
            d.tasks.deinit(d.allocator);
            d.allocator.destroy(d);
        }
    }
    /// Shutdown breaks cycles between scheduled tasks and executor handles.
    /// Retained executors reject subsequent submissions.
    pub fn deinit(self: *D) void {
        if (threads.enabled) if (self.pool) |pool| pool.close();
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        var jobs = self.tasks;
        self.tasks = .empty;
        self.mutex.unlock(self.io);
        var it = jobs.iterator();
        while (it.next()) |item| {
            self.host.send(.cancel, .{ .id = item.key_ptr.* });
            item.value_ptr.fail(error.DispatcherClosed);
        }
        jobs.deinit(self.allocator);
        release(self);
    }
    pub fn dispatcher(self: *D) ps.PlatformDispatcher {
        return .{ .allocator = self.allocator, .io = self.io, .context = self, .blocking_group = &self.group, .lifetime = .{ .retain = retain, .release = release }, .vtable = &.{ .is_main_thread = main, .dispatch = dispatch, .dispatch_on_main_thread = foregroundJob, .dispatch_after = after, .dispatch_on_main_thread_when_idle = idle, .idle_time_remaining = remaining, .now = clock, .spawn_dedicated_thread = dedicated } };
    }
    pub fn foreground(self: *D) !exe.ForegroundExecutor {
        return .init(self.dispatcher());
    }
    pub fn deliver(self: *D, id: u32) bool {
        self.mutex.lockUncancelable(self.io);
        const entry = self.tasks.fetchRemove(id);
        self.mutex.unlock(self.io);
        (entry orelse return false).value.run();
        return true;
    }
    fn main(_: *anyopaque) bool {
        return threads.onMain();
    }
    fn clock(ctx: *anyopaque) s.Instant {
        return get(ctx).host.now();
    }
    fn remaining(ctx: *anyopaque) ?s.Duration {
        if (!threads.onMain()) return null;
        const result = get(ctx).host.call(.idle_remaining, .{});
        if (result < 0) return null;
        return .{ .nanoseconds = @intFromFloat(@min(result, 1e9) * 1e6) };
    }
    fn submit(d: *D, job: s.Runnable, mode: u32, ms: f64, priority: s.Priority) !void {
        d.mutex.lockUncancelable(d.io);
        defer d.mutex.unlock(d.io);
        if (d.closed) return error.DispatcherClosed;
        if (threads.enabled) if (d.pool) |pool| {
            // A late wake may race worker shutdown. Keep such foreground
            // work queued for deinit on the owner after the final join.
            if (!pool.closing.load(.acquire) and !pool.live.track(job, .backend)) {
                std.debug.assert(pool.closing.load(.acquire));
            }
        };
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
        if (threads.enabled) if (get(ctx).pool) |pool| {
            pool.dispatch(job, priority) catch |err| job.fail(err);
            return;
        };
        foregroundJob(ctx, job, priority);
    }
    fn foregroundJob(ctx: *anyopaque, job: s.Runnable, priority: s.Priority) void {
        submit(get(ctx), job, 0, 0, priority) catch |err| job.fail(err);
    }
    fn after(ctx: *anyopaque, duration: s.Duration, job: s.Runnable) !void {
        return submit(get(ctx), job, 1, @floatFromInt(std.math.clamp(@divTrunc(duration.nanoseconds, 1_000_000), 0, std.math.maxInt(i32))), .high);
    }
    fn idle(ctx: *anyopaque, job: s.Runnable, timeout: ?s.Duration) void {
        const ms: f64 = if (timeout) |duration| @floatFromInt(std.math.clamp(@divTrunc(duration.nanoseconds, 1_000_000), 0, std.math.maxInt(u32))) else -1;
        submit(get(ctx), job, 2, ms, .low) catch |err| job.fail(err);
    }
    fn dedicated(ctx: *anyopaque, name: []const u8, _: s.ThreadPriority, body: s.ThreadBody) !void {
        if (threads.enabled) if (get(ctx).pool) |pool| return pool.dedicated(name, body);
        return error.WebAssemblyThreadsUnavailable;
    }
};
