//! Zig rewrite under Apache-2.0 of crates/gpui_platform_macos/src/display_link.rs
//! in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! CVDisplayLinkStop does not join the I/O thread. Keep one immortal link per
//! display ID and pass only that ID through CoreVideo. A late tick sees the
//! current subscriber list under an unfair lock. Main-thread mutations never
//! call CoreVideo under that lock, avoiding inversion with its internal locks.
//! Each window genuinely cancels and releases its own dispatch source.

const std = @import("std");
const native = @import("native.zig");
const platform = @import("../platform_types.zig");
const Instant = @import("../interactive.zig").Instant;
const dispatch = std.c.dispatch;
const Allocator = std.mem.Allocator;
const Signal = platform.PlatformFrameSignal(true);
const t = std.testing;

const TimeStamp = extern struct {
    version: u32 = 0,
    video_time_scale: i32 = 0,
    video_time: i64 = 0,
    host_time: u64 = 0,
    rate_scalar: f64 = 0,
    video_refresh_period: i64 = 0,
    smpte_time: extern struct {
        subframes: i16 = 0,
        subframe_divisor: i16 = 0,
        counter: u32 = 0,
        type: u32 = 0,
        flags: u32 = 0,
        hours: i16 = 0,
        minutes: i16 = 0,
        seconds: i16 = 0,
        frames: i16 = 0,
    } = .{},
    flags: u64 = 0,
    reserved: u64 = 0,

    const host_valid = 1 << 1;
};

const LinkRef = *opaque {};
const Output = *const fn (LinkRef, ?*const TimeStamp, *const TimeStamp, u64, *u64, ?*anyopaque) callconv(.c) i32;
extern fn CVDisplayLinkCreateWithActiveCGDisplays(out: *?LinkRef) i32;
extern fn CVDisplayLinkSetOutputCallback(link: LinkRef, callback: Output, context: ?*anyopaque) i32;
extern fn CVDisplayLinkSetCurrentCGDisplay(link: LinkRef, display: u32) i32;
extern fn CVDisplayLinkStart(link: LinkRef) i32;
extern fn CVDisplayLinkStop(link: LinkRef) i32;
extern fn CVDisplayLinkRelease(link: LinkRef) void;
extern fn CVGetCurrentHostTime() u64;
extern fn CVGetHostClockFrequency() f64;
extern fn clock_gettime_nsec_np(clock: std.c.clockid_t) u64;

fn now() Instant {
    // std.Io.Clock.awake on Darwin, including when invoked on a foreign thread.
    return .fromNanoseconds(clock_gettime_nsec_np(.UPTIME_RAW));
}

/// Map current (not predicted output) host time into the input event clock.
/// Round the f64 seconds to nanoseconds, ties to even, like Rust Duration.
fn frameRequestInstant(timestamp: ?*const TimeStamp, current_host: u64, frequency: f64, received: Instant) Instant {
    const stamp = timestamp orelse return received;
    if (stamp.version != 0 or stamp.flags & TimeStamp.host_valid == 0 or
        !std.math.isFinite(frequency) or frequency <= 0 or stamp.host_time > current_host) return received;
    const seconds = @as(f64, @floatFromInt(current_host - stamp.host_time)) / frequency;
    if (seconds >= 0x1p64) return received;
    const exact = @as(f128, seconds) * std.time.ns_per_s;
    const whole: i96 = @intFromFloat(exact);
    const fraction = exact - @as(f128, @floatFromInt(whole));
    const nanos = whole + @as(i96, @intFromBool(fraction > 0.5 or (fraction == 0.5 and whole & 1 != 0)));
    if (nanos > received.nanoseconds) return received;
    return received.subDuration(.fromNanoseconds(nanos));
}

fn output(_: LinkRef, current: ?*const TimeStamp, _: *const TimeStamp, _: u64, _: *u64, context: ?*anyopaque) callconv(.c) i32 {
    const at = if (registry.profiling.load(.acquire) != 0) blk: {
        const host = CVGetCurrentHostTime();
        const received = now();
        break :blk frameRequestInstant(current, host, CVGetHostClockFrequency(), received);
    } else null;
    registry.tick(@truncate(@intFromPtr(context)), at);
    return 0;
}

const NativeLink = struct {
    ref: LinkRef,

    fn check(code: i32, comptime failure: anyerror) !void {
        if (code != 0) {
            std.log.debug("CoreVideo {s} returned {d}", .{ @errorName(failure), code });
            return failure;
        }
    }

    fn init(display_id: u32) !NativeLink {
        var result: ?LinkRef = null;
        try check(CVDisplayLinkCreateWithActiveCGDisplays(&result), error.CreateDisplayLinkFailed);
        const link = NativeLink{ .ref = result orelse return error.CreateDisplayLinkFailed };
        errdefer link.releaseUnstarted();
        try check(CVDisplayLinkSetOutputCallback(link.ref, output, @ptrFromInt(display_id)), error.SetOutputCallbackFailed);
        try check(CVDisplayLinkSetCurrentCGDisplay(link.ref, display_id), error.AssignDisplayFailed);
        return link;
    }

    fn releaseUnstarted(self: NativeLink) void {
        CVDisplayLinkRelease(self.ref);
    }

    fn start(self: NativeLink) !void {
        try check(CVDisplayLinkStart(self.ref), error.StartDisplayLinkFailed);
    }

    fn stop(self: NativeLink) void {
        const code = CVDisplayLinkStop(self.ref);
        if (code != 0) std.log.warn("CVDisplayLinkStop returned {d}", .{code});
    }
};

/// Stable allocation doubles as the subscriber identity. No callback ever
/// keeps this pointer after unlocking, so it can be freed on unsubscribe.
const Subscriber = struct {
    source: dispatch.source_t,
    signal: ?Signal,
    next: ?*Subscriber = null,

    fn takeSignal(self: *Subscriber) ?platform.FrameSignal {
        if (self.signal) |*signal| return signal.take();
        return null;
    }
};

var registry = Registry(NativeLink){ .allocator = std.heap.c_allocator };

fn Registry(comptime Link: type) type {
    return struct {
        const Self = @This();
        const Entry = struct {
            link: Link,
            running: bool = false,
            head: ?*Subscriber = null,
        };

        allocator: Allocator,
        mutex: native.Lock = .{},
        displays: std.AutoHashMapUnmanaged(u32, Entry) = .empty,
        profiling: std.atomic.Value(usize) = .init(0),

        fn tick(self: *Self, display_id: u32, at: ?Instant) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const entry = self.displays.getPtr(display_id) orelse return;
            var next = entry.head;
            while (next) |sub| : (next = sub.next) {
                if (at) |instant| {
                    if (sub.signal) |*signal| signal.record(instant, .native_callback);
                }
                sub.source.merge_data(1);
            }
        }

        fn ensureLink(self: *Self, display_id: u32) !void {
            self.mutex.lock();
            const existing = self.displays.contains(display_id);
            self.mutex.unlock();
            if (existing) return;
            const link = try Link.init(display_id);
            var inserted = false;
            defer if (!inserted) link.releaseUnstarted();
            self.mutex.lock();
            defer self.mutex.unlock();
            const slot = try self.displays.getOrPut(self.allocator, display_id);
            if (!slot.found_existing) {
                slot.value_ptr.* = .{ .link = link };
                inserted = true;
            }
        }

        fn subscribe(self: *Self, display_id: u32, sub: *Subscriber) !void {
            native.mainThread();
            try self.ensureLink(display_id);
            self.mutex.lock();
            const entry = self.displays.getPtr(display_id).?;
            sub.next = entry.head;
            entry.head = sub;
            if (sub.signal != null) _ = self.profiling.fetchAdd(1, .release);
            const start_link = if (!entry.running) entry.link else null;
            entry.running = true;
            self.mutex.unlock();
            if (start_link) |link| {
                link.start() catch |err| {
                    self.mutex.lock();
                    const failed = self.displays.getPtr(display_id).?;
                    failed.running = false;
                    self.unlink(failed, sub);
                    self.mutex.unlock();
                    _ = sub.takeSignal();
                    return err;
                };
            }
        }

        fn unlink(self: *Self, entry: *Entry, sub: *Subscriber) void {
            var cursor = &entry.head;
            while (cursor.*) |node| : (cursor = &node.next) {
                if (node == sub) {
                    cursor.* = node.next;
                    node.next = null;
                    if (node.signal != null) _ = self.profiling.fetchSub(1, .release);
                    return;
                }
            }
        }

        fn unsubscribe(self: *Self, display_id: u32, sub: *Subscriber) void {
            native.mainThread();
            self.mutex.lock();
            var stop_link: ?Link = null;
            if (self.displays.getPtr(display_id)) |entry| {
                self.unlink(entry, sub);
                if (entry.head == null and entry.running) {
                    entry.running = false;
                    stop_link = entry.link;
                }
            }
            self.mutex.unlock();
            if (stop_link) |link| link.stop();
        }
    };
}

pub const WindowFrameDebugState = struct {
    kind: []const u8 = "CVDisplayLink",
    attached: bool,
    display_id: ?u32,
};

/// Main-queue frame requests for a window using the pre-macOS-14 backend.
/// The context is borrowed through deinit. A new start replaces the previous
/// subscription. Set profile to false to skip clock samples and frame signals.
pub const WindowFrameSource = struct {
    allocator: Allocator,
    subscriber: *Subscriber,
    display_id: ?u32 = null,

    pub fn init(allocator: Allocator, context: ?*anyopaque, callback: dispatch.function_t, profile: bool) !WindowFrameSource {
        native.mainThread();
        const sub = try allocator.create(Subscriber);
        errdefer allocator.destroy(sub);
        const source = dispatch.source_create(dispatch.SOURCE_TYPE_DATA_ADD, 0, .none, dispatch.get_main_queue()) orelse return error.CreateDispatchSourceFailed;
        dispatch.set_context(source.as_object(), context);
        source.set_event_handler(callback);
        // Destroying a suspended source is illegal, even on the error path.
        dispatch.@"resume"(source.as_object());
        sub.* = .{ .source = source, .signal = if (profile) Signal.initAt(now()) else null };
        return .{ .allocator = allocator, .subscriber = sub };
    }

    pub fn start(self: *WindowFrameSource, display_id: u32) !void {
        self.stop();
        try registry.subscribe(display_id, self.subscriber);
        self.display_id = display_id;
    }

    pub fn debugState(self: *const WindowFrameSource) WindowFrameDebugState {
        return .{ .attached = self.display_id != null, .display_id = self.display_id };
    }

    pub fn takeSignal(self: *WindowFrameSource) ?platform.FrameSignal {
        return self.subscriber.takeSignal();
    }

    pub fn stop(self: *WindowFrameSource) void {
        native.mainThread();
        if (self.display_id) |id| {
            self.display_id = null;
            registry.unsubscribe(id, self.subscriber);
        }
        _ = self.takeSignal();
    }

    pub fn deinit(self: *WindowFrameSource) void {
        self.stop();
        const source = self.subscriber.source;
        source.cancel();
        dispatch.release(source.as_object());
        self.allocator.destroy(self.subscriber);
        self.* = undefined;
    }
};

test "Apple display paired host clocks preserve age and reject invalid samples" {
    try t.expectEqual(80, @offsetOf(TimeStamp, "reserved") + 8);
    const received = Instant.fromNanoseconds(1_000_000_000);
    var stamp: TimeStamp = .{ .host_time = 4_000_000, .flags = TimeStamp.host_valid };
    try t.expectEqual(received.subDuration(.fromMilliseconds(6)), frameRequestInstant(&stamp, 10_000_000, 1e9, received));
    stamp.host_time = 1_760_000;
    try t.expectEqual(received.subDuration(.fromMilliseconds(10)), frameRequestInstant(&stamp, 2_000_000, 24e6, received));
    stamp.host_time = 1_000;
    try t.expectEqual(received, frameRequestInstant(null, 2_000, 1e9, received));
    try t.expectEqual(received, frameRequestInstant(&stamp, 999, 1e9, received));
    for ([_]f64{ 0, -1, std.math.nan(f64), std.math.inf(f64), std.math.floatMin(f64), 1 }) |frequency| {
        try t.expectEqual(received, frameRequestInstant(&stamp, 2_000, frequency, received));
    }
    stamp.flags = 0;
    try t.expectEqual(received, frameRequestInstant(&stamp, 2_000, 1e9, received));
    stamp.flags = TimeStamp.host_valid;
    stamp.version = 1;
    try t.expectEqual(received, frameRequestInstant(&stamp, 2_000, 1e9, received));
    stamp.version = 0;
    var rng = std.Random.DefaultPrng.init(0x4cea);
    for (0..1000) |_| {
        const age = rng.random().uintLessThan(u32, 1_000_000_000);
        try t.expectEqual(received.subDuration(.fromNanoseconds(age)), frameRequestInstant(&stamp, stamp.host_time + age, 1e9, received));
    }
}

const TestLink = struct {
    id: u32,
    var created: usize = 0;
    var starts: usize = 0;
    var stops: usize = 0;
    var releases: usize = 0;

    fn init(id: u32) !TestLink {
        if (id == 99) return error.CreateDisplayLinkFailed;
        created += 1;
        return .{ .id = id };
    }
    fn releaseUnstarted(_: TestLink) void {
        releases += 1;
    }
    fn start(self: TestLink) !void {
        starts += 1;
        if (self.id == 42) return error.StartDisplayLinkFailed;
    }
    fn stop(_: TestLink) void {
        stops += 1;
    }
};

extern const kCFRunLoopDefaultMode: *const anyopaque;
extern fn CFRunLoopRunInMode(mode: *const anyopaque, seconds: f64, return_after_source: u8) i32;

fn countCall(context: ?*anyopaque) callconv(.c) void {
    native.mainThread();
    const count: *usize = @ptrCast(@alignCast(context.?));
    count.* += 1;
}

test "Apple display CoreVideo registry shares links, coalesces, rolls back and ignores late callbacks" {
    TestLink.created = 0;
    TestLink.starts = 0;
    TestLink.stops = 0;
    TestLink.releases = 0;
    const pool = native.Pool.init();
    defer pool.deinit();
    var reg = Registry(TestLink){ .allocator = t.allocator };
    defer reg.displays.deinit(t.allocator);
    var one: usize = 0;
    var two: usize = 0;
    var a = try WindowFrameSource.init(t.allocator, &one, countCall, true);
    defer a.deinit();
    var b = try WindowFrameSource.init(t.allocator, &two, countCall, false);
    try t.expectError(error.CreateDisplayLinkFailed, reg.subscribe(99, a.subscriber));
    try t.expectError(error.StartDisplayLinkFailed, reg.subscribe(42, a.subscriber));
    reg.tick(42, now());
    try t.expectEqual(null, a.takeSignal());
    try t.expectEqual(0, reg.profiling.load(.acquire));
    try reg.subscribe(1, a.subscriber);
    try reg.subscribe(1, b.subscriber);
    try t.expectEqual(2, TestLink.created);
    try t.expectEqual(2, TestLink.starts);
    const before = now();
    reg.tick(1, before.addDuration(.fromMilliseconds(1)));
    reg.tick(1, before);
    try t.expectEqual(platform.FrameSignal{ .at = before, .source = .native_callback }, a.takeSignal().?);
    try t.expectEqual(null, a.takeSignal());
    try t.expectEqual(null, b.takeSignal());
    try t.expectEqual(0, one);
    reg.unsubscribe(1, b.subscriber);
    b.deinit();
    try t.expectEqual(0, TestLink.stops);
    _ = CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, 0);
    try t.expectEqual(1, one);
    try t.expectEqual(0, two);
    reg.unsubscribe(1, a.subscriber);
    reg.tick(1, now());
    try t.expectEqual(null, a.takeSignal());
    try t.expectEqual(1, TestLink.stops);
    try reg.subscribe(1, a.subscriber);
    reg.unsubscribe(1, a.subscriber);
    try t.expectEqual(2, TestLink.created);
    try t.expectEqual(3, TestLink.starts);
    try t.expectEqual(2, TestLink.stops);
    try t.expectEqual(0, TestLink.releases);
}

test "Apple display native CoreVideo registration and stop clear the signal" {
    const pool = native.Pool.init();
    defer pool.deinit();
    var calls: usize = 0;
    var source = try WindowFrameSource.init(t.allocator, &calls, countCall, true);
    defer source.deinit();
    var active = @import("display.zig").MacDisplay.all();
    const display = active.next();
    const id = if (display) |screen| screen.display_id else 0xffffffff;
    source.start(id) catch |err| {
        if (display != null) return err;
        switch (err) {
            error.CreateDisplayLinkFailed, error.AssignDisplayFailed, error.StartDisplayLinkFailed => {},
            else => return err,
        }
        try t.expect(!source.debugState().attached);
        return;
    };
    try t.expectEqual(id, source.debugState().display_id.?);
    registry.tick(id, now());
    source.stop();
    source.stop();
    try t.expect(!source.debugState().attached);
    try t.expectEqual(null, source.takeSignal());
}

test "Apple display registry allocation failure releases only the never-started link" {
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    var reg = Registry(TestLink){ .allocator = failing.allocator() };
    defer reg.displays.deinit(reg.allocator);
    var calls: usize = 0;
    try t.expectError(error.OutOfMemory, WindowFrameSource.init(failing.allocator(), &calls, countCall, true));
    var source = try WindowFrameSource.init(t.allocator, &calls, countCall, true);
    defer source.deinit();
    const releases = TestLink.releases;
    const starts = TestLink.starts;
    try t.expectError(error.OutOfMemory, reg.subscribe(10, source.subscriber));
    try t.expectEqual(releases + 1, TestLink.releases);
    try t.expectEqual(starts, TestLink.starts);
    try t.expectEqual(0, reg.displays.count());
}

test "Apple display foreign ticks race unsubscribe and disposal of per-window sources" {
    const pool = native.Pool.init();
    defer pool.deinit();
    const Producer = struct {
        reg: Registry(TestLink) = .{ .allocator = t.allocator },
        received: std.Io.Event = .unset,
        done: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            self.reg.tick(13, now());
            self.received.set(t.io);
            while (!self.done.load(.acquire)) {
                self.reg.tick(13, now());
                std.Thread.yield() catch {};
            }
            self.reg.tick(13, now());
        }
    };
    var producer: Producer = .{};
    defer producer.reg.displays.deinit(t.allocator);
    var calls: usize = 0;
    var first = try WindowFrameSource.init(t.allocator, &calls, countCall, true);
    try producer.reg.subscribe(13, first.subscriber);
    {
        const thread = try std.Thread.spawn(.{}, Producer.run, .{&producer});
        defer thread.join();
        defer producer.done.store(true, .release);
        producer.received.waitUncancelable(t.io);
        try t.expect(first.takeSignal() != null);
        producer.reg.unsubscribe(13, first.subscriber);
        first.deinit();
        for (0..100) |i| {
            var next = try WindowFrameSource.init(t.allocator, &calls, countCall, i % 2 == 0);
            defer next.deinit();
            try producer.reg.subscribe(13, next.subscriber);
            producer.reg.unsubscribe(13, next.subscriber);
        }
    }
    _ = CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, 0);
    try t.expectEqual(0, calls);
    try t.expectEqual(0, producer.reg.profiling.load(.acquire));
}
