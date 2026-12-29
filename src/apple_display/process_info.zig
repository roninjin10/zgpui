//! Zig rewrite under Apache-2.0 of crates/gpui_platform_apple/src/process_info.rs
//! in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! Foundation posts synchronously and may use any thread. The notification
//! block only queues a count and wakes a single GPUI foreground task.

const std = @import("std");
const platform = @import("../platform_types.zig");
const scheduler = @import("../scheduler.zig");
const native = @import("native.zig");
const Callback = native.Callback;
const Object = native.Object;
const send = native.send;
const Allocator = std.mem.Allocator;
const t = std.testing;

extern const NSProcessInfoPowerStateDidChangeNotification: Object;
extern const NSProcessInfoThermalStateDidChangeNotification: Object;

fn processInfo() Object {
    return send(Object, native.class("NSProcessInfo"), "processInfo", .{});
}

fn thermalFromNative(state: isize) platform.ThermalState {
    return switch (state) {
        1 => .fair,
        2 => .serious,
        3 => .critical,
        else => .nominal,
    };
}

pub fn thermalState() platform.ThermalState {
    const pool = native.Pool.init();
    defer pool.deinit();
    return thermalFromNative(send(isize, processInfo(), "thermalState", .{}));
}

/// Foundation does not distinguish high power from automatic mode here.
pub fn powerMode() platform.PowerMode {
    const pool = native.Pool.init();
    defer pool.deinit();
    return if (send(native.Bool, processInfo(), "isLowPowerModeEnabled", .{}) != native.boolean(false)) .low_power else .unknown;
}

pub fn observeThermalState(allocator: Allocator, executor: scheduler.LocalExecutor, callback: Callback) !ProcessInfoObserver {
    // Foundation starts generating thermal notifications only after this read.
    _ = thermalState();
    return ProcessInfoObserver.init(allocator, NSProcessInfoThermalStateDidChangeNotification, executor, callback);
}

pub fn observePowerMode(allocator: Allocator, executor: scheduler.LocalExecutor, callback: Callback) !ProcessInfoObserver {
    return ProcessInfoObserver.init(allocator, NSProcessInfoPowerStateDidChangeNotification, executor, callback);
}

/// An unbounded channel of unit values needs no per-notification allocation.
/// Observer, native block and future own independent references. In-flight
/// posts can outlive removeObserver without accessing the application context.
const Channel = struct {
    allocator: Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    mutex: native.Lock = .{},
    closed: bool = false,
    pending: usize = 0,
    sleeping: ?scheduler.Waker = null,

    fn retain(self: *Channel) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }
    fn release(self: *Channel) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.allocator.destroy(self);
    }

    fn notify(self: *Channel) void {
        self.mutex.lock();
        if (!self.closed) self.pending += 1;
        const sleeping = self.sleeping;
        self.sleeping = null;
        self.mutex.unlock();
        if (sleeping) |waker| waker.wake();
    }

    fn close(self: *Channel) void {
        self.mutex.lock();
        self.closed = true;
        self.pending = 0;
        const sleeping = self.sleeping;
        self.sleeping = null;
        self.mutex.unlock();
        if (sleeping) |waker| waker.deinit();
    }
};

/// Clang Blocks ABI. Foundation copies the stack literal to the heap at
/// registration. The copy/dispose helpers own the captured channel, including
/// through a concurrent post which has retained the block past removal.
extern const _NSConcreteStackBlock: [32]*anyopaque;
const Block = extern struct {
    isa: *const anyopaque = &_NSConcreteStackBlock,
    flags: u32 = (1 << 25) | (1 << 30), // BLOCK_HAS_COPY_DISPOSE | BLOCK_HAS_SIGNATURE
    reserved: u32 = 0,
    invoke_fn: *const fn (*const Block, Object) callconv(.c) void = invoke,
    descriptor: *const Descriptor = &description,
    channel: *Channel,

    const Descriptor = extern struct {
        reserved: usize = 0,
        size: usize = @sizeOf(Block),
        copy_fn: *const fn (*Block, *const Block) callconv(.c) void = copy,
        dispose_fn: *const fn (*const Block) callconv(.c) void = dispose,
        signature: [*:0]const u8 = "v16@?0@8",
    };
    const description: Descriptor = .{};

    fn copy(_: *Block, src: *const Block) callconv(.c) void {
        src.channel.retain();
    }
    fn dispose(block: *const Block) callconv(.c) void {
        block.channel.release();
    }
    fn invoke(block: *const Block, _: Object) callconv(.c) void {
        block.channel.notify();
    }
};

const Delivery = struct {
    channel: *Channel,
    callback: Callback,
    first_poll: bool = true,

    pub const Output = void;
    pub fn poll(self: *Delivery, waker: scheduler.Waker) scheduler.Poll(void) {
        const channel = self.channel;
        // Arm the receiver synchronously so observers installed and then
        // removed without starting the host run loop own no queued work.
        // Always defer callbacks, even a post racing with registration.
        if (self.first_poll) {
            self.first_poll = false;
            channel.mutex.lock();
            const pending = channel.pending != 0;
            if (!pending) channel.sleeping = waker.clone();
            channel.mutex.unlock();
            if (pending) waker.wakeByRef();
            return .pending;
        }
        while (true) {
            channel.mutex.lock();
            if (channel.closed) {
                channel.mutex.unlock();
                return .{ .ready = {} };
            }
            if (channel.pending == 0) {
                if (channel.sleeping == null) channel.sleeping = waker.clone();
                channel.mutex.unlock();
                return .pending;
            }
            channel.pending -= 1;
            channel.mutex.unlock();
            // May post recursively or destroy the observer during this call.
            self.callback.call(self.callback.context);
        }
    }
    pub fn deinit(self: *Delivery) void {
        self.channel.close();
        self.channel.release();
        self.callback.deinit();
    }
};

/// Cancel on the foreground thread. Queued notifications are dropped
/// immediately. The task releases its callback on foreground cleanup.
pub const ProcessInfoObserver = struct {
    center: Object,
    token: Object,
    channel: *Channel,
    task: scheduler.Task(void),

    fn init(allocator: Allocator, name: Object, executor: scheduler.LocalExecutor, callback: Callback) !ProcessInfoObserver {
        const pool = native.Pool.init();
        defer pool.deinit();
        const center = send(Object, native.class("NSNotificationCenter"), "defaultCenter", .{});
        return withCenter(allocator, center, name, executor, callback);
    }

    fn withCenter(allocator: Allocator, center: Object, name: Object, executor: scheduler.LocalExecutor, callback: Callback) !ProcessInfoObserver {
        native.mainThread();
        const pool = native.Pool.init();
        defer pool.deinit();
        const channel = try allocator.create(Channel);
        channel.* = .{ .allocator = allocator };
        errdefer channel.release();
        const block = Block{ .channel = channel };
        const token = send(?Object, center, "addObserverForName:object:queue:usingBlock:", .{ name, processInfo(), @as(?Object, null), &block }) orelse return error.RegistrationFailed;
        errdefer send(void, center, "removeObserver:", .{token});
        channel.retain();
        errdefer channel.release();
        const backend = executor.scheduler();
        var builder = scheduler.RunnableBuilder.init(backend.allocator, backend.io);
        builder.bound_thread = executor.owner;
        const pair = try builder.spawn(Delivery{ .channel = channel, .callback = callback }, executor.destination);
        pair.runnable.run();
        const task = pair.task;
        return .{ .center = native.retain(center), .token = native.retain(token), .channel = channel, .task = task };
    }

    pub fn deinit(self: *ProcessInfoObserver) void {
        native.mainThread();
        const pool = native.Pool.init();
        defer pool.deinit();
        self.channel.close();
        send(void, self.center, "removeObserver:", .{self.token});
        native.release(self.token);
        native.release(self.center);
        self.channel.release();
        self.task.deinitOnOwner();
        self.* = undefined;
    }
};

fn post(center: Object, name: Object) void {
    const pool = native.Pool.init();
    defer pool.deinit();
    send(void, center, "postNotificationName:object:", .{ name, processInfo() });
}

const Count = struct {
    calls: usize = 0,
    destroyed: bool = false,
    cancel: ?*ProcessInfoObserver = null,

    fn increment(raw: ?*anyopaque) void {
        native.mainThread();
        const self: *Count = @ptrCast(@alignCast(raw.?));
        std.debug.assert(!self.destroyed);
        self.calls += 1;
        if (self.cancel) |observer| observer.deinit();
        std.debug.assert(!self.destroyed);
    }
    fn destroy(raw: ?*anyopaque) void {
        const self: *Count = @ptrCast(@alignCast(raw.?));
        std.debug.assert(!self.destroyed);
        self.destroyed = true;
    }
    fn callback(self: *Count) Callback {
        return .{ .context = self, .call = increment, .destroy = destroy };
    }
};

test "Apple display thermal mapping, native process reads and default center registration" {
    const states = [_]platform.ThermalState{ .nominal, .fair, .serious, .critical, .nominal };
    for (states, 0..) |expected, i| try t.expectEqual(expected, thermalFromNative(@intCast(i)));
    try t.expectEqual(platform.ThermalState.nominal, thermalFromNative(-1));
    _ = thermalState();
    const mode = powerMode();
    try t.expect(mode == .low_power or mode == .unknown);
    var rt = try scheduler.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    const fg = rt.scheduler().foreground();
    defer fg.deinit();
    var thermal: Count = .{};
    var power: Count = .{};
    var a = try observeThermalState(t.allocator, fg, thermal.callback());
    var b = try observePowerMode(t.allocator, fg, power.callback());
    a.deinit();
    b.deinit();
    try t.expect(thermal.destroyed and power.destroyed);
    try rt.scheduler().run();
}

test "Apple display notifications defer, filter, count bursts and cancel on observer teardown" {
    const pool = native.Pool.init();
    defer pool.deinit();
    const center = send(Object, native.class("NSNotificationCenter"), "new", .{});
    defer native.release(center);
    var rt = try scheduler.NativeRuntime.init(t.allocator, t.io, .{ .workers = 1 });
    defer rt.deinit();
    const fg = rt.scheduler().foreground();
    defer fg.deinit();
    for ([_]Object{ NSProcessInfoPowerStateDidChangeNotification, NSProcessInfoThermalStateDidChangeNotification }) |name| {
        var count: Count = .{};
        var observer = try ProcessInfoObserver.withCenter(t.allocator, center, name, fg, count.callback());
        post(center, name);
        send(void, center, "postNotificationName:object:", .{ name, center });
        try t.expectEqual(0, count.calls);
        rt.scheduler().run();
        try t.expectEqual(1, count.calls);
        const thread = try std.Thread.spawn(.{}, post, .{ center, name });
        thread.join();
        try t.expectEqual(1, count.calls);
        rt.scheduler().run();
        try t.expectEqual(2, count.calls);
        for (0..20) |_| post(center, name);
        rt.scheduler().run();
        try t.expectEqual(22, count.calls);
        post(center, name);
        observer.deinit();
        post(center, name);
        rt.scheduler().run();
        try t.expectEqual(22, count.calls);
        try t.expect(count.destroyed);

        var once: Count = .{};
        var second = try ProcessInfoObserver.withCenter(t.allocator, center, name, fg, once.callback());
        once.cancel = &second;
        post(center, name);
        post(center, name);
        rt.scheduler().run();
        try t.expectEqual(1, once.calls);
        try t.expect(once.destroyed);
    }
}

fn allocationScenario(allocator: Allocator) !void {
    const pool = native.Pool.init();
    defer pool.deinit();
    const center = send(Object, native.class("NSNotificationCenter"), "new", .{});
    defer native.release(center);
    const name = NSProcessInfoPowerStateDidChangeNotification;
    var rt = try scheduler.TestRuntime.init(allocator, t.io, .{ .capture_pending_traces = false });
    defer rt.deinit();
    const fg = rt.scheduler().foreground();
    defer fg.deinit();
    var count: Count = .{};
    var observer = ProcessInfoObserver.withCenter(allocator, center, name, fg, count.callback()) catch |err| {
        // A failure to spawn after registration must also unregister, leaving
        // ownership of the callback with the caller.
        post(center, name);
        try t.expect(!count.destroyed and count.calls == 0);
        return err;
    };
    post(center, name);
    observer.deinit();
    try rt.scheduler().run();
    try t.expect(count.destroyed and count.calls == 0);
}

test "Apple display observer registration unwinds every allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, allocationScenario, .{});
}

test "Apple display a notification in flight during removal cannot reach the window" {
    const pool = native.Pool.init();
    defer pool.deinit();
    const center = send(Object, native.class("NSNotificationCenter"), "new", .{});
    defer native.release(center);
    var rt = try scheduler.NativeRuntime.init(t.allocator, t.io, .{ .workers = 1 });
    defer rt.deinit();
    const fg = rt.scheduler().foreground();
    defer fg.deinit();
    const Producer = struct {
        started: std.Io.Event = .unset,
        center: Object,
        name: Object,

        fn run(self: *@This()) void {
            post(self.center, self.name);
            self.started.set(t.io);
            for (0..128) |_| post(self.center, self.name);
        }
    };
    var producer = Producer{ .center = center, .name = NSProcessInfoThermalStateDidChangeNotification };
    var count: Count = .{};
    var observer = try ProcessInfoObserver.withCenter(t.allocator, center, producer.name, fg, count.callback());
    rt.scheduler().run();
    const worker = try std.Thread.spawn(.{}, Producer.run, .{&producer});
    producer.started.waitUncancelable(t.io);
    observer.deinit();
    rt.scheduler().run();
    worker.join();
    rt.scheduler().run();
    try t.expectEqual(0, count.calls);
    try t.expect(count.destroyed);
}
