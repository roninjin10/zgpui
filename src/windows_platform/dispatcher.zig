//! Zig rewrite under Apache-2.0 of crates/gpui_platform_windows/src/dispatcher.rs.
//! The thread-safe allocator and Io must outlive outstanding callbacks. Only
//! the owning thread may drain a queue or release the ForegroundQueue owner.
//! Shutdown joins accepted pool callbacks. A running synchronous job must
//! be able to finish without another turn of the foreground event loop.
const std = @import("std");
const s = @import("../scheduler.zig");
const core = @import("../scheduler/core.zig");
const scheduler = @import("../platform_scheduler.zig");
const exec = @import("../executor.zig");
const profiler = @import("../profiler.zig");
const w = @import("abi.zig");
const SafeHwnd = @import("wrapper.zig").SafeHwnd;
const wake_message = @import("messages.zig").WM_GPUI_TASK_DISPATCHED_ON_MAIN_THREAD;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Runnable = s.Runnable;
const Queue = @import("../queue.zig").PriorityQueue(Runnable, s.Priority);

const PoolEnvironment = extern struct {
    version: u32 = 3,
    pool: usize = 0,
    cleanup_group: usize = 0,
    cleanup_group_cancel: usize = 0,
    race_dll: usize = 0,
    activation_context: usize = 0,
    finalization_callback: usize = 0,
    flags: u32 = 0,
    priority: i32,
    size: u32 = @sizeOf(PoolEnvironment),
};

const WorkCallback = *const fn (usize, *core.Header) callconv(.winapi) void;
const TimerCallback = *const fn (usize, *PendingTimer, usize) callconv(.winapi) void;
extern "kernel32" fn CreateThreadpoolCleanupGroup() callconv(.winapi) usize;
extern "kernel32" fn CloseThreadpoolCleanupGroupMembers(usize, i32, ?*anyopaque) callconv(.winapi) void;
extern "kernel32" fn CloseThreadpoolCleanupGroup(usize) callconv(.winapi) void;
extern "kernel32" fn TrySubmitThreadpoolCallback(WorkCallback, *core.Header, *const PoolEnvironment) callconv(.winapi) i32;
extern "kernel32" fn CreateThreadpoolTimer(TimerCallback, *PendingTimer, ?*const PoolEnvironment) callconv(.winapi) usize;
extern "kernel32" fn SetThreadpoolTimer(usize, ?*const i64, u32, u32) callconv(.winapi) void;
extern "kernel32" fn WaitForThreadpoolTimerCallbacks(usize, i32) callconv(.winapi) void;
extern "kernel32" fn CloseThreadpoolTimer(usize) callconv(.winapi) void;
extern "kernel32" fn GetCurrentThread() callconv(.winapi) usize;
extern "kernel32" fn SetThreadPriority(usize, i32) callconv(.winapi) i32;
extern "winmm" fn timeBeginPeriod(u32) callconv(.winapi) u32;
extern "winmm" fn timeEndPeriod(u32) callconv(.winapi) u32;

fn nativePriority(p: s.Priority) i32 {
    return switch (p) {
        .high => 0,
        .medium => 1,
        .low => 2,
        .realtime_audio => @panic("Realtime work requires a dedicated thread"),
    };
}

fn relativeTime(duration: Io.Duration) i64 {
    return -@as(i64, @intCast(@min(@divTrunc(@max(0, duration.nanoseconds), 100), std.math.maxInt(i64))));
}

fn location(meta: *const s.RunnableMeta) profiler.SerializedLocation {
    return if (meta.location) |src| .from(src) else .{ .file = "<unknown>", .line = 0, .column = 0 };
}

// A UI thread may own multiple queues or an existing application profiler.
// The last queue releases only the registration created here. Windows pool
// threads have no pthread TLS destructor, so bracket their callbacks too.
threadlocal var profile_users: usize = 0;
threadlocal var profile_owned: bool = false;

fn enterProfile(io: Io, name: []const u8) void {
    if (!profiler.enabled) return;
    if (profile_users == 0) {
        profile_owned = if (profiler.initThread(std.heap.page_allocator, name, profiler.systemClock(io))) true else |err| err != error.AlreadyRegistered;
    }
    profile_users += 1;
}

fn leaveProfile() void {
    if (!profiler.enabled) return;
    profile_users -= 1;
    if (profile_users == 0 and profile_owned) profiler.deinitThread();
}

fn work(_: usize, header: *core.Header) callconv(.winapi) void {
    enterProfile(header.io, "Windows thread pool");
    defer leaveProfile();
    const r: Runnable = .{ .header = header };
    profiler.updateRunningTask(r.metadata().spawned.instant, location(r.metadata())) catch return r.run();
    defer profiler.saveTaskTiming() catch {};
    r.run();
}
fn blockingWork(_: usize, header: *core.Header) callconv(.winapi) void {
    enterProfile(header.io, "Windows blocking worker");
    defer leaveProfile();
    const r: Runnable = .{ .header = header };
    var guard = profiler.profileBlockingTask(.{ .spawned = r.metadata().spawned.instant, .location = location(r.metadata()) }) catch return r.run();
    defer guard.deinit();
    r.run();
}
// Keep the timer registered through the last release of the runnable.
// Shutdown takes ownership of all outstanding registrations under mutex,
// then disarms and joins them without holding the dispatch lock.
const PendingTimer = struct {
    node: std.DoublyLinkedList.Node = .{},
    dispatcher: *WindowsDispatcher,
    timer: usize,
    runnable: ?Runnable,
};

fn timerFired(instance: usize, pending: *PendingTimer, timer: usize) callconv(.winapi) void {
    const d = pending.dispatcher;
    d.mutex.lockUncancelable(d.io);
    if (d.closed) {
        d.mutex.unlock(d.io);
        return;
    }
    const job = pending.runnable.?;
    pending.runnable = null;
    d.mutex.unlock(d.io);
    work(instance, job.header);
    d.mutex.lockUncancelable(d.io);
    defer d.mutex.unlock(d.io);
    if (!d.closed) {
        d.timers.remove(&pending.node);
        CloseThreadpoolTimer(timer);
        d.allocator.destroy(pending);
    }
}

fn submit(d: *WindowsDispatcher, callback: WorkCallback, r: Runnable, priority: s.Priority, long_running: bool) void {
    // A successful submission must belong to the group before close can
    // claim it. Both rejection paths can reenter this dispatcher on drop.
    d.mutex.lockUncancelable(d.io);
    if (d.closed) {
        d.mutex.unlock(d.io);
        return r.deinit();
    }
    const env: PoolEnvironment = .{
        .cleanup_group = d.worker_group,
        .priority = nativePriority(priority),
        .flags = @intFromBool(long_running),
    };
    const accepted = TrySubmitThreadpoolCallback(callback, r.header, &env) != 0;
    d.mutex.unlock(d.io);
    if (!accepted) r.fail(error.ThreadpoolSubmitFailed);
}

fn dispatch(ctx: *anyopaque, r: Runnable, priority: s.Priority) void {
    submit(WindowsDispatcher.from(ctx), work, r, priority, false);
}
fn dispatchBlocking(ctx: *anyopaque, r: Runnable) void {
    submit(WindowsDispatcher.from(ctx), blockingWork, r, .medium, true);
}
fn dispatchAfter(ctx: *anyopaque, delay: Io.Duration, r: Runnable) !void {
    const d = WindowsDispatcher.from(ctx);
    d.mutex.lockUncancelable(d.io);
    defer d.mutex.unlock(d.io);
    if (d.closed) return error.DispatcherClosed;
    const pending = try d.allocator.create(PendingTimer);
    errdefer d.allocator.destroy(pending);
    const timer = CreateThreadpoolTimer(timerFired, pending, null);
    if (timer == 0) return error.TimerCreationFailed;
    pending.* = .{ .dispatcher = d, .timer = timer, .runnable = r };
    d.timers.append(&pending.node);
    const due = relativeTime(delay);
    SetThreadpoolTimer(timer, &due, 0, 0);
}

pub fn setThreadDescription(name: [*:0]const u16) void {
    const thread = GetCurrentThread();
    const kernel = w.GetModuleHandleW(w.wide("kernel32.dll"));
    if (w.GetProcAddress(kernel, "SetThreadDescription")) |address| {
        const describe: *const fn (usize, [*:0]const u16) callconv(.winapi) i32 = @ptrCast(@alignCast(address));
        _ = describe(thread, name);
    }
}

fn dedicated(a: Allocator, name: [:0]u16, priority: s.ThreadPriority, body: s.ThreadBody) void {
    setThreadDescription(name);
    a.free(name);
    if (priority == .high and SetThreadPriority(GetCurrentThread(), 15) == 0)
        std.log.warn("Failed to set time-critical thread priority", .{});
    body.run();
}

fn launch(ctx: *anyopaque, name: []const u8, priority: s.ThreadPriority, body: s.ThreadBody) !void {
    const a = WindowsDispatcher.from(ctx).allocator;
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, name);
    errdefer a.free(wide);
    const thread = try std.Thread.spawn(.{}, dedicated, .{ a, wide, priority, body });
    thread.detach();
}

fn resetResolution(_: *anyopaque) void {
    _ = timeEndPeriod(1);
}
var period_marker: u8 = 0;
fn increaseResolution(_: *anyopaque) scheduler.TimerResolutionGuard {
    if (timeBeginPeriod(1) != 0) return .{};
    return .init(&period_marker, resetResolution);
}

fn post(hwnd: SafeHwnd, token: usize) bool {
    return w.PostMessageW(hwnd.asRaw(), wake_message, token, 0) != 0;
}

/// The same lock publishes work, claims the single posted wake and closes
/// the queue. No task destructor, event pump or application code runs locked.
pub const WindowsDispatcher = struct {
    allocator: Allocator,
    io: Io,
    hwnd: SafeHwnd,
    token: usize,
    post_wake: *const fn (SafeHwnd, usize) bool,
    owner: std.Thread.Id,
    refs: std.atomic.Value(usize) = .init(1),
    blocking: Io.Group = .init,
    worker_group: usize = 0,
    mutex: Io.Mutex = .init,
    queue: Queue.Endpoints,
    failed: std.DoublyLinkedList = .{},
    timers: std.DoublyLinkedList = .{},
    wake_posted: bool = false,
    quit_posted: bool = false,
    wake_lost: std.atomic.Value(bool) = .init(false),
    closed: bool = false,
    parked: core.Parked = .{},
    counter: *profiler.journal.ForegroundRunnableCounter,

    fn create(a: Allocator, io: Io, hwnd: usize, token: usize, post_wake: *const fn (SafeHwnd, usize) bool) !*WindowsDispatcher {
        const self = try a.create(WindowsDispatcher);
        errdefer a.destroy(self);
        self.* = .{
            .allocator = a,
            .io = io,
            .hwnd = .init(hwnd),
            .token = token,
            .post_wake = post_wake,
            .owner = std.Thread.getCurrentId(),
            .queue = try Queue.Receiver.init(a, io),
            .counter = profiler.journal.foregroundRunnableCounter(),
        };
        if (comptime @import("builtin").os.tag == .windows) {
            self.worker_group = CreateThreadpoolCleanupGroup();
            if (self.worker_group == 0) {
                self.queue.deinit();
                return error.ThreadpoolCleanupGroupCreationFailed;
            }
        }
        enterProfile(io, "Windows foreground");
        return self;
    }

    fn from(ctx: *anyopaque) *WindowsDispatcher {
        return @ptrCast(@alignCast(ctx));
    }
    fn retain(ctx: *anyopaque) void {
        _ = from(ctx).refs.fetchAdd(1, .monotonic);
    }
    fn release(ctx: *anyopaque) void {
        const self = from(ctx);
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.allocator.destroy(self);
    }
    fn isMain(ctx: *anyopaque) bool {
        return std.Thread.getCurrentId() == from(ctx).owner;
    }
    fn view(self: *WindowsDispatcher) scheduler.PlatformDispatcher {
        return .{
            .allocator = self.allocator,
            .io = self.io,
            .context = self,
            .blocking_group = &self.blocking,
            .lifetime = .{ .retain = retain, .release = release },
            .vtable = &.{
                .is_main_thread = isMain,
                .dispatch_on_main_thread = sendMain,
                .dispatch = dispatch,
                .dispatch_blocking = dispatchBlocking,
                .dispatch_after = dispatchAfter,
                .spawn_dedicated_thread = launch,
                .increase_timer_resolution = increaseResolution,
            },
        };
    }

    fn sendMain(ctx: *anyopaque, r: Runnable, priority: s.Priority) void {
        const self = from(ctx);
        self.mutex.lockUncancelable(self.io);
        if (self.closed) {
            self.mutex.unlock(self.io);
            if (r.header.bound_thread) |owner| r.discardLocal(owner) else r.deinit();
            return;
        }
        defer self.mutex.unlock(self.io);
        self.queue.sender.send(priority, r) catch |err| switch (err) {
            error.Disconnected => unreachable,
            // Never destroy a local capture on a background producer, even on OOM.
            error.OutOfMemory => self.failed.append(&r.header.queue_node),
        };
        if (profiler.enabled) self.counter.queued();
        if (!self.wake_posted and !self.quit_posted) self.postWakeLocked();
    }

    // Retry once while holding the queue lock. If both posts fail because
    // the native queue is full, its next message gives the UI a chance to
    // recover before blocking. A later successful post supersedes the loss.
    fn postWakeLocked(self: *WindowsDispatcher) void {
        self.wake_posted = self.post_wake(self.hwnd, self.token);
        if (!self.wake_posted) {
            // Publish before retrying so the UI cannot miss both the flag and the wake.
            self.wake_lost.store(true, .seq_cst);
            self.wake_posted = self.post_wake(self.hwnd, self.token);
        }
        if (self.wake_posted) self.wake_lost.store(false, .seq_cst);
    }

    fn recoverLostWake(self: *WindowsDispatcher, budget: Io.Duration, pump: anytype) void {
        if (!self.wake_lost.load(.seq_cst)) return;
        self.mutex.lockUncancelable(self.io);
        const lost = self.wake_lost.swap(false, .seq_cst) and !self.closed;
        if (lost) self.wake_posted = true;
        self.mutex.unlock(self.io);
        if (lost) self.handle(budget, pump, NoHook{});
    }

    const Next = struct { runnable: Runnable, failed: bool = false };
    fn pop(self: *WindowsDispatcher, idle: bool) ?Next {
        // Each normal wake pop uses a fresh receiver with the original seed.
        var receiver = self.queue.receiver.clone();
        defer receiver.deinit();
        return self.popFrom(&receiver, idle);
    }

    fn popFrom(self: *WindowsDispatcher, receiver: *Queue.Receiver, idle: bool) ?Next {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return null;
        if (self.failed.popFirst()) |node| return .{ .runnable = .fromNode(node), .failed = true };
        if (receiver.tryPop() catch null) |r| return .{ .runnable = r };
        if (idle) self.wake_posted = false;
        return null;
    }

    fn execute(self: *WindowsDispatcher, next: Next) void {
        const r = next.runnable;
        if (next.failed) {
            if (profiler.enabled) self.counter.finished();
            self.parked.remove(r);
            return r.fail(error.OutOfMemory);
        }
        const started = if (profiler.updateRunningTask(r.metadata().spawned.instant, location(r.metadata()))) true else |_| false;
        defer if (started) profiler.saveTaskTiming() catch {};
        self.parked.run(r, &self.closed) catch {};
    }

    fn drain(self: *WindowsDispatcher, budget: Io.Duration) void {
        std.debug.assert(isMain(self));
        // One receiver per resize drain advances the weighted priority stream.
        var receiver = self.queue.receiver.clone();
        defer receiver.deinit();
        // The size/move timer borrows the queue without consuming its posted wake.
        const start = s.Instant.now(self.io, .awake);
        while (start.durationTo(.now(self.io, .awake)).nanoseconds < budget.nanoseconds) {
            self.execute(self.popFrom(&receiver, false) orelse return);
        }
    }

    fn handle(self: *WindowsDispatcher, budget: Io.Duration, pump: anytype, idle_hook: anytype) void {
        std.debug.assert(isMain(self));
        const start = s.Instant.now(self.io, .awake);
        var checked = false;
        while (start.durationTo(.now(self.io, .awake)).nanoseconds < budget.nanoseconds) {
            const next = self.pop(false) orelse blk: {
                if (!checked) idle_hook.run();
                checked = true;
                // Recheck after the hook. An enqueue that observed the old wake
                // must either be seen here or acquire a new wake after we unlock.
                break :blk self.pop(true) orelse return;
            };
            self.execute(next);
        }
        pump.run();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // WM_QUIT has lower priority than posted messages. A task that
        // wakes itself must not keep a fresh wake ahead of it forever.
        if (!self.closed and !self.quit_posted) self.postWakeLocked();
    }

    fn beginQuit(self: *WindowsDispatcher) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.quit_posted = true;
    }

    fn resumeAfterQuit(self: *WindowsDispatcher) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.quit_posted) return;
        self.quit_posted = false;
        if (self.closed) return;
        // Re-arm once, including cleanup queued by the quit callback.
        self.wake_posted = false;
        if (self.failed.first != null or !self.queue.receiver.isEmpty()) self.postWakeLocked();
    }

    fn close(self: *WindowsDispatcher) void {
        std.debug.assert(isMain(self));
        self.parked.cancelAll();
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        var timers = self.timers;
        self.timers = .{};
        self.mutex.unlock(self.io);
        // The queue and its deterministic tests are portable. Only a
        // native dispatcher can register a Windows timer.
        if (comptime @import("builtin").os.tag == .windows) {
            while (timers.popFirst()) |node| {
                const pending: *PendingTimer = @fieldParentPtr("node", node);
                SetThreadpoolTimer(pending.timer, null, 0, 0);
                WaitForThreadpoolTimerCallbacks(pending.timer, 1);
                CloseThreadpoolTimer(pending.timer);
                if (pending.runnable) |r| r.deinit();
                self.allocator.destroy(pending);
            }
        } else std.debug.assert(timers.first == null);
        while (self.failed.popFirst()) |node| self.cancel(.fromNode(node));
        while (self.queue.receiver.tryPop() catch null) |r| self.cancel(r);
        self.queue.deinit();
        if (comptime @import("builtin").os.tag == .windows) {
            // A task can be consumed while its worker is still dropping
            // the waiter's waker and the last runnable reference. Wait for
            // callback return after releasing foreground captures, outside
            // the mutex. Never cancel a queued callback at the Win32 level:
            // every accepted runnable still needs its poll or cancellation.
            CloseThreadpoolCleanupGroupMembers(self.worker_group, 0, null);
            CloseThreadpoolCleanupGroup(self.worker_group);
        }
        leaveProfile();
        release(self);
    }
    fn cancel(self: *WindowsDispatcher, r: Runnable) void {
        if (profiler.enabled) self.counter.finished();
        self.parked.remove(r);
        r.deinit();
    }
};

const NoHook = struct {
    fn run(_: NoHook) void {}
};

/// UI-thread owner of the task receiver and a retained foreground executor.
pub const ForegroundQueue = struct {
    pub const slice_budget: Io.Duration = .fromMilliseconds(10);
    dispatcher: *WindowsDispatcher,
    foreground: exec.ForegroundExecutor,

    pub fn init(a: Allocator, io: Io, hwnd: usize, validation_number: usize) !ForegroundQueue {
        const d = try WindowsDispatcher.create(a, io, hwnd, validation_number, post);
        errdefer d.close();
        return .{ .dispatcher = d, .foreground = try .init(d.view()) };
    }
    pub fn deinit(self: *ForegroundQueue) void {
        self.foreground.deinit();
        self.dispatcher.close();
        self.* = undefined;
    }
    /// Borrow the executor. Clone it to retain an independent handle.
    pub fn executor(self: ForegroundQueue) exec.ForegroundExecutor {
        return self.foreground;
    }
    pub fn handleWake(self: ForegroundQueue, budget: Io.Duration, pump: anytype) void {
        self.dispatcher.handle(budget, pump, NoHook{});
    }
    pub fn postQuit(self: ForegroundQueue) void {
        self.dispatcher.beginQuit();
        w.PostQuitMessage(0);
    }
    pub fn repeatQuit(self: ForegroundQueue) void {
        // A native modal loop may have removed this thread's only WM_QUIT.
        if (self.dispatcher.quit_posted) w.PostQuitMessage(0);
    }
    pub fn resumeAfterQuit(self: ForegroundQueue) void {
        self.dispatcher.resumeAfterQuit();
    }
    pub fn drainDuringResize(self: ForegroundQueue) void {
        self.dispatcher.drain(slice_budget);
    }
    pub fn recoverLostWake(self: ForegroundQueue, pump: anytype) void {
        self.dispatcher.recoverLostWake(slice_budget, pump);
    }
};

test "windows.dispatcher saturates relative FILETIME and preserves priority order" {
    try std.testing.expectEqual(if (@sizeOf(usize) == 8) @as(usize, 72) else 40, @sizeOf(PoolEnvironment));
    try std.testing.expectEqual(2 * @sizeOf(usize), @offsetOf(PoolEnvironment, "cleanup_group"));
    try std.testing.expectEqual(0, relativeTime(.fromNanoseconds(-1)));
    try std.testing.expectEqual(0, relativeTime(.fromNanoseconds(99)));
    try std.testing.expectEqual(-1, relativeTime(.fromNanoseconds(199)));
    try std.testing.expectEqual(-std.math.maxInt(i64), relativeTime(.fromNanoseconds(std.math.maxInt(i96))));
    try std.testing.expectEqual(0, nativePriority(.high));
    try std.testing.expectEqual(1, nativePriority(.medium));
    try std.testing.expectEqual(2, nativePriority(.low));
}

test "windows.dispatcher wake coalescing, resize, producer at idle, yield and retry" {
    const Probe = struct {
        posts: usize = 0,
        polls: usize = 0,
        drops: usize = 0,
        fail: bool = false,
        d: *WindowsDispatcher = undefined,

        const Self = @This();
        fn postWake(hwnd: SafeHwnd, token: usize) bool {
            const self: *Self = @ptrFromInt(hwnd.raw);
            std.debug.assert(token == 19);
            self.posts += 1;
            return !self.fail;
        }
        fn enqueue(ctx: *anyopaque, r: Runnable, _: s.ScheduleInfo) void {
            WindowsDispatcher.sendMain(ctx, r, .medium);
        }
        pub fn run(self: *Self) void {
            const Future = struct {
                pub const Output = void;
                probe: *Self,
                pub fn poll(f: *@This(), _: s.Waker) s.Poll(void) {
                    f.probe.polls += 1;
                    return .{ .ready = {} };
                }
                pub fn deinit(f: *@This()) void {
                    f.probe.drops += 1;
                }
            };
            var job = s.RunnableBuilder.init(std.testing.allocator, std.testing.io).spawn(Future{ .probe = self }, .{ .context = self.d, .enqueue = enqueue }) catch unreachable;
            job.task.detach();
            job.runnable.schedule();
        }
    };
    var probe: Probe = .{};
    const d = try WindowsDispatcher.create(std.testing.allocator, std.testing.io, @intFromPtr(&probe), 19, Probe.postWake);
    probe.d = d;
    probe.run();
    probe.run();
    d.drain(.max);
    probe.run();
    try std.testing.expectEqual(1, probe.posts);
    try std.testing.expectEqual(2, probe.polls);
    d.handle(.zero, &probe, NoHook{});
    try std.testing.expectEqual(2, probe.posts);
    d.handle(.fromSeconds(10), NoHook{}, &probe);
    try std.testing.expectEqual(5, probe.polls);
    try std.testing.expectEqual(2, probe.posts);
    probe.fail = true;
    probe.run();
    try std.testing.expectEqual(4, probe.posts);
    try std.testing.expect(d.wake_lost.load(.seq_cst));
    probe.fail = false;
    d.recoverLostWake(.max, NoHook{});
    try std.testing.expectEqual(6, probe.polls);
    try std.testing.expect(!d.wake_lost.load(.seq_cst) and !d.wake_posted);
    probe.run();
    try std.testing.expectEqual(5, probe.posts);
    d.recoverLostWake(.max, NoHook{});
    d.close();
    try std.testing.expectEqual(7, probe.drops);
    try std.testing.expectEqual(6, probe.polls);
}

test "windows.dispatcher releases failed submissions and parked captures on the UI thread" {
    const Probe = struct {
        pub const Output = void;
        const Self = @This();
        drops: *usize,
        owner: std.Thread.Id,
        fn postWake(_: SafeHwnd, _: usize) bool {
            return true;
        }
        fn enqueue(ctx: *anyopaque, r: Runnable, _: s.ScheduleInfo) void {
            WindowsDispatcher.sendMain(ctx, r, .medium);
        }
        pub fn poll(_: *Self, _: s.Waker) s.Poll(void) {
            return .pending;
        }
        pub fn deinit(self: *Self) void {
            std.debug.assert(self.owner == std.Thread.getCurrentId());
            self.drops.* += 1;
        }
    };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const d = try WindowsDispatcher.create(failing.allocator(), std.testing.io, 1, 0, Probe.postWake);
    var closed = false;
    defer if (!closed) d.close();
    var builder = s.RunnableBuilder.init(std.testing.allocator, std.testing.io);
    builder.bound_thread = d.owner;
    var drops: usize = 0;
    const future: Probe = .{ .drops = &drops, .owner = d.owner };
    var failed = try builder.spawn(future, .{ .context = d, .enqueue = Probe.enqueue });
    defer failed.task.deinit();
    failing.fail_index = failing.alloc_index;
    const producer = try std.Thread.spawn(.{}, Runnable.schedule, .{failed.runnable});
    producer.join();
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(0, drops);
    d.drain(.max);
    try std.testing.expectEqual(error.OutOfMemory, failed.task.poll(.noop).failed);
    try std.testing.expectEqual(1, drops);
    failing.fail_index = std.math.maxInt(usize);
    var pending = try builder.spawn(future, .{ .context = d, .enqueue = Probe.enqueue });
    defer pending.task.deinit();
    pending.runnable.schedule();
    d.drain(.max);
    try std.testing.expect(!pending.task.isReady());
    d.close();
    closed = true;
    try std.testing.expect(pending.task.poll(.noop) == .cancelled);
    try std.testing.expectEqual(2, drops);
}

test "windows.dispatcher randomized priorities advance during resize and restart on normal wake pops" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Trace = struct {
        items: [96]usize = undefined,
        count: usize = 0,
        fn postWake(_: SafeHwnd, _: usize) bool {
            return true;
        }
        fn enqueue(ctx: *anyopaque, runnable: Runnable, info: s.ScheduleInfo) void {
            WindowsDispatcher.sendMain(ctx, runnable, info.priority);
        }
    };
    const Job = struct {
        pub const Output = void;
        trace: *Trace,
        id: usize,
        pub fn poll(self: *@This(), _: s.Waker) s.Poll(void) {
            self.trace.items[self.trace.count] = self.id;
            self.trace.count += 1;
            return .{ .ready = {} };
        }
    };
    const Reference = @import("../queue.zig").PriorityQueue(usize, s.Priority);
    var rng = std.Random.DefaultPrng.init(0x01a2c372);
    for ([_]bool{ true, false }) |resize| {
        var trace: Trace = .{};
        const d = try WindowsDispatcher.create(a, io, 1, 0, Trace.postWake);
        defer d.close();
        var reference = try Reference.Receiver.init(a, io);
        defer reference.deinit();
        const priorities = [_]s.Priority{ .high, .medium, .low };
        for (0..trace.items.len) |i| {
            const priority = priorities[rng.random().uintLessThan(usize, 3)];
            try reference.sender.send(priority, i);
            var job = try s.RunnableBuilder.init(a, io).spawn(Job{ .trace = &trace, .id = i }, .{
                .context = d,
                .enqueue = Trace.enqueue,
                .info = .{ .priority = priority },
            });
            job.task.detach();
            job.runnable.schedule();
        }
        if (resize) d.drain(.max) else d.handle(.fromSeconds(10), NoHook{}, NoHook{});
        try std.testing.expectEqual(trace.items.len, trace.count);
        for (trace.items) |actual| {
            var fresh = reference.receiver.clone();
            defer fresh.deinit();
            const expected = try (if (resize) &reference.receiver else &fresh).tryPop();
            try std.testing.expectEqual(expected.?, actual);
        }
    }
}

const shutdown_test_timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } };

test "windows.dispatcher shutdown joins racing timers and cancels distant deadlines" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const t = std.testing;
    var queue = try ForegroundQueue.init(t.allocator, t.io, 0, 0);
    var executor = queue.executor().clone();
    defer executor.deinit();
    {
        defer queue.deinit();
        for (0..64) |i| {
            // A zero-duration scheduler timer is already complete. Use a
            // positive duration that converts to an immediate Win32 FILETIME.
            var dropped = try executor.inner.timer(if (i % 2 == 0) .fromNanoseconds(1) else .fromSeconds(3600));
            dropped.deinit();
        }
    }
    try t.expectError(error.DispatcherClosed, executor.inner.timer(.fromMilliseconds(1)));
}

test "windows.dispatcher shutdown joins the waiter release after a result has been consumed" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const t = std.testing;
    const Gate = struct {
        start: Io.Event = .unset,
        signalled: Io.Event = .unset,
        unblock: Io.Event = .unset,
        dropped: std.atomic.Value(bool) = .init(false),
        timed_out: std.atomic.Value(bool) = .init(false),

        fn get(waker: s.Waker) *@This() {
            return @ptrCast(@alignCast(waker.context));
        }
        fn clone(waker: s.Waker) s.Waker {
            return waker;
        }
        fn wake(waker: s.Waker) void {
            const gate = get(waker);
            // Header.run has published .done but still owns our clone
            // and the runnable. Force the consumer to win this race.
            gate.signalled.set(t.io);
            gate.unblock.waitTimeout(t.io, shutdown_test_timeout) catch gate.timed_out.store(true, .release);
        }
        fn drop(waker: s.Waker) void {
            get(waker).dropped.store(true, .release);
        }
    };
    const Work = struct {
        pub const Output = u32;
        gate: *Gate,

        pub fn run(self: *@This()) Output {
            self.gate.start.waitUncancelable(t.io);
            return 17;
        }
        pub fn poll(self: *@This(), _: s.Waker) s.Poll(Output) {
            return .{ .ready = self.run() };
        }
    };
    const ReleaseOnClose = struct {
        pub const Output = void;
        gate: *Gate,

        pub fn poll(_: *@This(), _: s.Waker) s.Poll(void) {
            unreachable;
        }
        pub fn deinit(self: *@This()) void {
            self.gate.unblock.set(t.io);
        }
    };

    for ([_]bool{ false, true }) |blocking| {
        var gate = Gate{};
        var queue = try ForegroundQueue.init(t.allocator, t.io, 0, 0);
        var closed = false;
        defer if (!closed) queue.deinit();
        const bg = queue.executor().backgroundExecutor();
        defer bg.deinit();
        var release_gate = try queue.executor().spawn(ReleaseOnClose{ .gate = &gate });
        release_gate.detach();
        const job = Work{ .gate = &gate };
        var task = if (blocking) try bg.spawnBlocking(job) else try bg.spawn(job);
        defer task.deinit();
        defer gate.start.set(t.io);
        const waiter: s.Waker = .{
            .context = &gate,
            .vtable = &.{ .clone = Gate.clone, .wake = Gate.wake, .drop = Gate.drop },
        };
        try t.expect(task.poll(waiter) == .pending);
        gate.start.set(t.io);
        try gate.signalled.waitTimeout(t.io, shutdown_test_timeout);
        const result = task.poll(.noop);
        try t.expect(result == .ready);
        try t.expectEqual(17, result.ready);
        try t.expect(!gate.dropped.load(.acquire));
        queue.deinit();
        closed = true;
        try t.expect(gate.dropped.load(.acquire));
        try t.expect(!gate.timed_out.load(.acquire));

        // A retained executor cannot enqueue into the released group.
        var late = if (blocking) try bg.spawnBlocking(job) else try bg.spawn(job);
        defer late.deinit();
        try t.expect(late.poll(.noop) == .cancelled);
    }
}

test "windows.dispatcher a worker waking itself across closure is cancelled exactly once" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const t = std.testing;
    const State = struct {
        entered: Io.Event = .unset,
        unblock: Io.Event = .unset,
        polls: std.atomic.Value(usize) = .init(0),
        drops: std.atomic.Value(usize) = .init(0),
    };
    const Future = struct {
        pub const Output = void;
        state: *State,
        pub fn poll(self: *@This(), waker: s.Waker) s.Poll(void) {
            if (self.state.polls.fetchAdd(1, .monotonic) != 0) return .{ .failed = error.UnexpectedPoll };
            waker.wakeByRef();
            self.state.entered.set(t.io);
            self.state.unblock.waitTimeout(t.io, shutdown_test_timeout) catch |err| return .{ .failed = err };
            return .pending;
        }
        pub fn deinit(self: *@This()) void {
            _ = self.state.drops.fetchAdd(1, .release);
        }
    };
    const Release = struct {
        pub const Output = void;
        state: *State,
        pub fn poll(_: *@This(), _: s.Waker) s.Poll(void) {
            unreachable;
        }
        pub fn deinit(self: *@This()) void {
            self.state.unblock.set(t.io);
        }
    };
    var state = State{};
    var queue = try ForegroundQueue.init(t.allocator, t.io, 0, 0);
    var closed = false;
    defer if (!closed) queue.deinit();
    const bg = queue.executor().backgroundExecutor();
    defer bg.deinit();
    var release_gate = try queue.executor().spawn(Release{ .state = &state });
    release_gate.detach();
    var task = try bg.spawn(Future{ .state = &state });
    defer task.deinit();
    try state.entered.waitTimeout(t.io, shutdown_test_timeout);
    queue.deinit();
    closed = true;
    try t.expect(task.poll(.noop) == .cancelled);
    try t.expectEqual(1, state.polls.load(.acquire));
    try t.expectEqual(1, state.drops.load(.acquire));
}

test "Windows resize returns to native messages before a yielding task finishes" {
    const Job = struct {
        pub const Output = void;
        polls: *usize,
        fn postWake(_: SafeHwnd, _: usize) bool {
            return true;
        }
        fn enqueue(ctx: *anyopaque, runnable: Runnable, _: s.ScheduleInfo) void {
            WindowsDispatcher.sendMain(ctx, runnable, .medium);
        }
        pub fn poll(job: *@This(), waker: s.Waker) s.Poll(void) {
            job.polls.* += 1;
            if (job.polls.* == 2) return .{ .ready = {} };
            Io.sleep(std.testing.io, .fromMilliseconds(15), .awake) catch unreachable;
            waker.wakeByRef();
            return .pending;
        }
    };
    const d = try WindowsDispatcher.create(std.testing.allocator, std.testing.io, 1, 0, Job.postWake);
    defer d.close();
    var polls: usize = 0;
    var job = try s.RunnableBuilder.init(std.testing.allocator, std.testing.io).spawn(Job{ .polls = &polls }, .{ .context = d, .enqueue = Job.enqueue });
    defer job.task.deinit();
    job.runnable.schedule();
    d.drain(.zero);
    try std.testing.expectEqual(0, polls);
    d.drain(ForegroundQueue.slice_budget);
    try std.testing.expectEqual(1, polls);
    try std.testing.expect(d.wake_posted and !job.task.isReady());
    d.handle(.max, NoHook{}, NoHook{});
    try std.testing.expect(job.task.isReady() and !d.wake_posted);
}

test "Windows quit holds back foreground reposts and resumes pending cleanup once" {
    const Probe = struct {
        posts: usize = 0,
        polls: usize = 0,
        dispatcher: *WindowsDispatcher = undefined,
        fn postWake(hwnd: SafeHwnd, _: usize) bool {
            const probe: *@This() = @ptrFromInt(hwnd.raw);
            probe.posts += 1;
            return true;
        }
        fn enqueue(ctx: *anyopaque, runnable: Runnable, _: s.ScheduleInfo) void {
            WindowsDispatcher.sendMain(ctx, runnable, .medium);
        }
        pub fn run(self: *@This()) void {
            // Quit can be requested by native input while yielding to the pump.
            self.dispatcher.beginQuit();
        }
    };
    const Job = struct {
        pub const Output = void;
        probe: *Probe,
        pub fn poll(self: *@This(), _: s.Waker) s.Poll(void) {
            self.probe.polls += 1;
            return .{ .ready = {} };
        }
    };
    var probe: Probe = .{};
    const d = try WindowsDispatcher.create(std.testing.allocator, std.testing.io, @intFromPtr(&probe), 0, Probe.postWake);
    defer d.close();
    probe.dispatcher = d;
    var job = try s.RunnableBuilder.init(std.testing.allocator, std.testing.io).spawn(Job{ .probe = &probe }, .{ .context = d, .enqueue = Probe.enqueue });
    defer job.task.deinit();
    job.runnable.schedule();
    d.handle(.zero, &probe, NoHook{});
    try std.testing.expectEqual(1, probe.posts);
    try std.testing.expectEqual(0, probe.polls);
    d.resumeAfterQuit();
    d.resumeAfterQuit();
    try std.testing.expectEqual(2, probe.posts);
    d.handle(.max, NoHook{}, NoHook{});
    try std.testing.expectEqual(1, probe.polls);
    d.beginQuit();
    d.resumeAfterQuit();
    try std.testing.expectEqual(2, probe.posts);
}
