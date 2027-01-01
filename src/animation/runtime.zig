//! App clock, view notifications, and cancellable wakes. Zig rewrite under
//! Apache-2.0 of crates/gpui/src/elements/animation.rs and the animation
//! hooks in app.rs and window.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const App = @import("../app.zig").App;
const EntityId = @import("../entity.zig").EntityId;
const scheduler = @import("../scheduler.zig");
const time = @import("time.zig");
const Options = @import("timeline.zig").Options;
const Instant = scheduler.Instant;
const List = std.DoublyLinkedList;

/// A private App global owns the registry. ElementStates pins each mount until
/// frame sweep, rollback or window destruction. Clearing globals first is safe.
const Binding = struct {
    runtime: *Runtime,

    pub fn deinit(self: *Binding) void {
        const r = self.runtime;
        while (r.mounts.first) |node| Mount.from(node).deinit();
        if (r.executor) |executor| executor.deinit();
        r.allocator.destroy(r);
    }
};

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    executor: ?scheduler.LocalExecutor,
    options: Options,
    mounts: List = .{},

    pub fn now(self: *const Runtime) Instant {
        return if (self.executor) |local| local.now() else .now(self.io, .awake);
    }

    pub fn get(cx: *const App) ?*Runtime {
        const binding = cx.tryGlobal(Binding) orelse return null;
        return binding.runtime;
    }

    pub fn ensure(cx: *App) !*Runtime {
        if (get(cx)) |runtime| return runtime;
        const r = try cx.allocator.create(Runtime);
        errdefer cx.allocator.destroy(r);
        r.* = .{
            .allocator = cx.allocator,
            .io = cx.io,
            .executor = null,
            .options = .{ .synced_animation_epoch = .now(cx.io, .awake) },
        };
        try cx.setGlobal(Binding{ .runtime = r });
        return r;
    }
};

/// Call once at App startup to capture the common epoch and enable automatic
/// timer delivery. The App retains a clone of this UI-thread executor.
/// Rebinding clocks after mounting invalidates the previous timelines.
pub fn install(cx: *App, executor: scheduler.LocalExecutor) !void {
    const runtime = try Runtime.ensure(cx);
    const next = executor.clone();
    while (runtime.mounts.first) |node| {
        const mount = Mount.from(node);
        mount.refresh(mount.window);
        mount.deinit();
    }
    if (runtime.executor) |old| old.deinit();
    runtime.executor = next;
    runtime.options.synced_animation_epoch = next.now();
}

/// With no executor installed the first use captures the awake clock epoch.
pub fn syncedAnimationEpoch(cx: *App) !Instant {
    return (try Runtime.ensure(cx)).options.synced_animation_epoch;
}

pub fn reduceMotion(cx: *const App) bool {
    const runtime = Runtime.get(cx) orelse return false;
    return runtime.options.reduce_motion;
}

/// Refresh every window containing an animation when the preference changes.
pub fn setReduceMotion(cx: *App, enabled: bool) !void {
    if (reduceMotion(cx) == enabled) return;
    const runtime = try Runtime.ensure(cx);
    runtime.options.reduce_motion = enabled;
    var cursor = runtime.mounts.first;
    while (cursor) |node| : (cursor = node.next) {
        const mount = Mount.from(node);
        mount.refresh(mount.window);
    }
}

/// Advance an already published scene before presentation, including on
/// frames which skip layout and paint. Return its requested presentation rate.
pub fn advanceSceneAnimations(window: anytype) !?std.Io.Duration {
    const frame = &window.rendered_frame;
    const interval = frame.animationFrameInterval() orelse return null;
    const runtime = try Runtime.ensure(window.app);
    frame.scene.advanceAnimations(time.since(runtime.now(), runtime.options.synced_animation_epoch));
    return interval;
}

/// The concrete Window runs onNextFrame callbacks before building the next
/// frame. Invalidate its view and recorded ancestors without requesting yet
/// another frame from inside the callback.
fn invalidate(window: anytype, view: EntityId) !void {
    const W = @TypeOf(window.*);
    if (comptime std.meta.hasFn(W, "invalidateCachedView")) return window.invalidateCachedView(view);
    if (comptime @hasField(W, "rendered_frame") and std.meta.hasFn(@TypeOf(window.rendered_frame), "markViewDirty"))
        try window.rendered_frame.markViewDirty(view);
    if (comptime @hasField(W, "dirty_views")) try window.dirty_views.put(window.allocator, view, {});
}

pub fn requestFrame(window: anytype) !void {
    const W = @TypeOf(window.*);
    if (comptime std.meta.hasFn(W, "onNextFrame")) {
        const Notify = struct {
            view: EntityId,
            pub fn call(self: *@This(), w: *W, cx: *App) !void {
                try invalidate(w, self.view);
                try cx.tryNotify(self.view);
            }
        };
        try window.onNextFrame(Notify{ .view = window.currentView() });
    } else {
        window.requestAnimationFrame();
    }
}

/// A single stable registration per element state, independent of its
/// animator type. Foreground work may borrow the window until cancellation.
pub const Mount = struct {
    runtime: ?*Runtime = null,
    node: List.Node = .{},
    window: *anyopaque = undefined,
    refresh: *const fn (*anyopaque) void = undefined,
    wake: *const fn (*anyopaque, EntityId) anyerror!void = undefined,
    view: EntityId = undefined,
    due: ?Instant = null,
    task: ?scheduler.Task(void) = null,

    fn from(node: *List.Node) *Mount {
        return @alignCast(@fieldParentPtr("node", node));
    }

    pub fn attach(self: *Mount, runtime: *Runtime, window: anytype) void {
        const W = @TypeOf(window.*);
        const Methods = struct {
            fn refresh(ptr: *anyopaque) void {
                const w: *W = @ptrCast(@alignCast(ptr));
                if (comptime std.meta.hasFn(W, "refresh")) w.refresh() else w.requestAnimationFrame();
            }
            fn wake(ptr: *anyopaque, view: EntityId) !void {
                const w: *W = @ptrCast(@alignCast(ptr));
                errdefer refresh(ptr);
                try invalidate(w, view);
                w.requestAnimationFrame();
            }
        };
        std.debug.assert(self.runtime == null);
        self.* = .{ .runtime = runtime, .window = window, .refresh = Methods.refresh, .wake = Methods.wake };
        runtime.mounts.append(&self.node);
    }

    pub fn cancel(self: *Mount) void {
        if (self.task) |*task| task.deinit();
        self.task = null;
        self.due = null;
    }

    pub fn deinit(self: *Mount) void {
        self.cancel();
        if (self.runtime) |r| r.mounts.remove(&self.node);
        self.* = .{};
    }

    fn deliver(self: *Mount, cx: *App) !void {
        self.due = null;
        try self.wake(self.window, self.view);
        try cx.tryNotify(self.view);
    }

    /// Keep an earlier, still-future wake. Spawn a replacement before
    /// releasing the old task so allocation failure leaves it intact.
    pub fn renderAt(self: *Mount, deadline: Instant, window: anytype, cx: *App) !void {
        // User code can clear globals or rebind the clock in an animator.
        const r = self.runtime orelse return error.AnimationClockReset;
        const now = r.now();
        if (self.due) |due| {
            if (now.nanoseconds < due.nanoseconds and due.nanoseconds <= deadline.nanoseconds) return;
        }
        const next = if (r.executor) |executor|
            try executor.spawn(Wake{ .mount = self, .cx = cx, .deadline = deadline })
        else
            null;
        self.cancel();
        self.due = deadline;
        self.view = window.currentView();
        self.task = next;
    }
};

/// Only polled on the UI thread. Cancellation suppresses further polls, and
/// deinit never touches either borrowed pointer. Recheck after early signals.
const Wake = struct {
    pub const Output = void;
    mount: *Mount,
    cx: *App,
    deadline: Instant,
    timer: ?scheduler.Timer = null,

    pub fn deinit(self: *Wake) void {
        if (self.timer) |*timer| timer.deinit();
    }

    pub fn poll(self: *Wake, waker: scheduler.Waker) scheduler.Poll(void) {
        const runtime = self.mount.runtime.?;
        while (true) {
            if (self.timer) |*timer| {
                switch (timer.poll(waker)) {
                    .ready => timer.deinit(),
                    else => |result| return result,
                }
                self.timer = null;
            }
            const delay = time.since(self.deadline, runtime.now());
            if (delay.nanoseconds == 0) break;
            self.timer = runtime.executor.?.timer(delay) catch |err| {
                self.mount.due = null;
                self.mount.refresh(self.mount.window);
                self.cx.recordEffectError(err);
                return .{ .failed = err };
            };
        }
        const cx = self.cx;
        cx.startUpdate();
        defer cx.finishUpdate();
        self.mount.deliver(cx) catch |err| {
            cx.recordEffectError(err);
            return .{ .failed = err };
        };
        return .{ .ready = {} };
    }
};

/// A host without a LocalExecutor can arm one platform timer for the
/// earliest deadline and call pollTimers on its UI thread when it fires.
pub fn nextDeadline(cx: *const App) ?Instant {
    const runtime = Runtime.get(cx) orelse return null;
    var result: ?Instant = null;
    var cursor = runtime.mounts.first;
    while (cursor) |node| : (cursor = node.next) {
        const due = Mount.from(node).due orelse continue;
        if (result == null or result.?.nanoseconds > due.nanoseconds) result = due;
    }
    return result;
}

/// Deliver due wakes to manually driven windows. Executor-backed wakes are
/// delivered by their tasks, so hosts may safely call this unconditionally.
pub fn pollTimers(cx: *App) !usize {
    const runtime = Runtime.get(cx) orelse return 0;
    if (runtime.executor != null) return 0;
    cx.startUpdate();
    defer cx.finishUpdate();
    const now = runtime.now();
    var cursor = runtime.mounts.first;
    var count: usize = 0;
    while (cursor) |node| : (cursor = node.next) {
        const mount = Mount.from(node);
        const due = mount.due orelse continue;
        if (due.nanoseconds <= now.nanoseconds) {
            try mount.deliver(cx);
            count += 1;
        }
    }
    return count;
}

test "animation early timer signals rearm until the absolute deadline" {
    const t = std.testing;
    const W = struct {
        renders: usize = 0,
        pub fn requestAnimationFrame(self: *@This()) void {
            self.renders += 1;
        }
    };
    var rt = try scheduler.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    var cx = try App.init(t.allocator, t.io);
    defer cx.deinit();
    const local = rt.scheduler().foreground();
    defer local.deinit();
    try install(&cx, local);
    var window = W{};
    var mount: Mount = .{};
    mount.attach(try Runtime.ensure(&cx), &window);
    defer mount.deinit();
    const deadline = local.now().addDuration(.fromMilliseconds(100));
    mount.due = deadline;
    mount.view = .fromU64(1);
    const early = try local.timer(.fromMilliseconds(20));
    mount.task = local.spawn(Wake{ .mount = &mount, .cx = &cx, .deadline = deadline, .timer = early }) catch |err| {
        var timer = early;
        timer.deinit();
        return err;
    };
    try rt.scheduler().advanceClock(.fromMilliseconds(99));
    try t.expectEqual(0, window.renders);
    try t.expectEqual(deadline, mount.due.?);
    try rt.scheduler().advanceClock(.fromMilliseconds(1));
    try t.expectEqual(1, window.renders);
    try t.expect(mount.due == null);
}
