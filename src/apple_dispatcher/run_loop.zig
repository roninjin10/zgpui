//! Headless main loop for the Zig rewrite under Apache-2.0 of
//! crates/gpui_platform_macos/src/platform.rs (run and quit), alongside
//! crates/gpui_platform_apple/src/dispatcher.rs in zed-industries/gpui
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! No NSApplication, application delegate or window is required.

const std = @import("std");
const objc = @import("../apple_display/native.zig");
const gcd = std.c.dispatch;
const Duration = std.Io.Duration;
const Loop = *opaque {};
const TimerRef = *opaque {};
const Mode = *const anyopaque;
extern const kCFRunLoopDefaultMode: Mode;
extern fn CFRunLoopGetMain() Loop;
extern fn CFRunLoopRun() void;
extern fn CFRunLoopStop(loop: Loop) void;
extern fn CFRunLoopRunInMode(mode: Mode, seconds: f64, return_after_source: u8) MainRunLoop.Result;
extern "c" fn pthread_main_np() c_int;

pub fn isMainThread() bool {
    return pthread_main_np() != 0;
}

fn checkMain() void {
    if (!isMainThread()) @panic("The Apple main run loop must be driven on the main thread");
}

fn seconds(duration: Duration) f64 {
    return @as(f64, @floatFromInt(@max(0, duration.nanoseconds))) / std.time.ns_per_s;
}

/// Driver for a headless host. A windowed application can leave the main
/// queue to AppKit or UIKit. Blocking executor waits never enter this loop.
pub const MainRunLoop = struct {
    pub const Result = enum(i32) { finished = 1, stopped = 2, timed_out = 3, handled_source = 4 };

    /// Run the main CFRunLoop in its default mode until stopped.
    pub fn run() void {
        checkMain();
        const pool = objc.Pool.init();
        defer pool.deinit();
        CFRunLoopRun();
    }

    /// Process one source, or run until the timeout when single_source is
    /// false. A nonpositive timeout performs a nonblocking poll.
    pub fn runInMode(timeout: Duration, single_source: bool) Result {
        checkMain();
        const pool = objc.Pool.init();
        defer pool.deinit();
        return CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds(timeout), @intFromBool(single_source));
    }

    /// Request a stop from any thread. Enqueue even on main so a quit
    /// requested during launch runs after the loop has actually started.
    pub fn stop() void {
        gcd.async_f(gcd.get_main_queue(), null, stopOnMain);
    }

    fn stopOnMain(_: ?*anyopaque) callconv(.c) void {
        CFRunLoopStop(CFRunLoopGetMain());
    }

    /// Move-only native timer for a host that needs a main-loop callback.
    /// GPUI executor timers use GCD and also fire when main is blocked.
    pub const Timer = struct {
        ref: ?TimerRef,

        const Context = extern struct {
            version: isize = 0,
            info: *anyopaque,
            retain: ?*const fn (*anyopaque) callconv(.c) *anyopaque = null,
            release: ?*const fn (*anyopaque) callconv(.c) void = null,
            copy_description: ?*const fn (*anyopaque) callconv(.c) Mode = null,
        };
        const Callback = *const fn (TimerRef, *anyopaque) callconv(.c) void;
        extern fn CFAbsoluteTimeGetCurrent() f64;
        extern fn CFRunLoopTimerCreate(allocator: ?*anyopaque, fire_date: f64, interval: f64, flags: usize, order: isize, call: Callback, ctx: *Context) ?TimerRef;
        extern fn CFRunLoopAddTimer(loop: Loop, timer: TimerRef, mode: Mode) void;
        extern fn CFRunLoopTimerInvalidate(timer: TimerRef) void;
        extern fn CFRelease(value: *anyopaque) void;

        /// Borrow a mutable context pointer until deinit. A zero interval
        /// fires once. The callback can deinit its own timer. Create and
        /// destroy on main to serialize invalidation with callback delivery.
        pub fn init(delay: Duration, interval: Duration, context: anytype, comptime callback: fn (@TypeOf(context)) void) !Timer {
            checkMain();
            if (interval.nanoseconds < 0) return error.InvalidInterval;
            const Adapter = struct {
                fn fire(_: TimerRef, ctx: *anyopaque) callconv(.c) void {
                    const pool = objc.Pool.init();
                    defer pool.deinit();
                    callback(@ptrCast(@alignCast(ctx)));
                }
            };
            var ctx: Context = .{ .info = context };
            const ref = CFRunLoopTimerCreate(null, CFAbsoluteTimeGetCurrent() + seconds(delay), seconds(interval), 0, 0, Adapter.fire, &ctx) orelse return error.CreateTimerFailed;
            CFRunLoopAddTimer(CFRunLoopGetMain(), ref, kCFRunLoopDefaultMode);
            return .{ .ref = ref };
        }

        pub fn deinit(self: *Timer) void {
            const ref = self.ref orelse return;
            checkMain();
            self.ref = null;
            CFRunLoopTimerInvalidate(ref);
            CFRelease(ref);
        }
    };
};

test "CFRunLoop timers support cancellation, one-shot delivery and reentrant invalidation" {
    const State = struct {
        repeating: MainRunLoop.Timer = .{ .ref = null },
        count: usize = 0,
        once: usize = 0,
        cancelled: bool = false,
        fn tick(self: *@This()) void {
            self.count += 1;
            if (self.count == 3) {
                self.repeating.deinit();
                MainRunLoop.stop();
            }
        }
        fn oneShot(self: *@This()) void {
            self.once += 1;
        }
        fn cancelledTick(self: *@This()) void {
            self.cancelled = true;
        }
    };
    const t = std.testing;
    var state: State = .{};
    try t.expectError(error.InvalidInterval, MainRunLoop.Timer.init(.zero, .fromNanoseconds(-1), &state, State.tick));
    var cancelled = try MainRunLoop.Timer.init(.zero, .zero, &state, State.cancelledTick);
    cancelled.deinit();
    cancelled.deinit();
    var once = try MainRunLoop.Timer.init(.zero, .zero, &state, State.oneShot);
    defer once.deinit();
    state.repeating = try MainRunLoop.Timer.init(.fromMilliseconds(2), .fromMilliseconds(2), &state, State.tick);
    defer state.repeating.deinit();
    try t.expectEqual(MainRunLoop.Result.stopped, MainRunLoop.runInMode(.fromSeconds(3), false));
    _ = MainRunLoop.runInMode(.fromMilliseconds(5), false);
    try t.expectEqual(3, state.count);
    try t.expectEqual(1, state.once);
    try t.expect(!state.cancelled);
}
