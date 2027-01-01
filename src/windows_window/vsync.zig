//! Zig rewrite under Apache-2.0 of crates/gpui_platform_windows/src/vsync.rs,
//! vsync_worker.rs and window/registry.rs at 8033604e (zed-industries/gpui).
const std = @import("std");
const w = @import("win32.zig");
const t = @import("../platform_types.zig");
const Duration = std.Io.Duration;
const Source = t.FrameRequestSource;
const Instant = std.Io.Timestamp;
const fallback = Duration.fromMicroseconds(16_666);
fn interval(count: u64, frequency: u64) ?Duration {
    if (frequency == 0 or count > frequency) return null;
    const us = @as(u128, count) * 1_000_000 / frequency;
    return if (us >= 1000) .fromMicroseconds(@intCast(us)) else null;
}
pub fn refreshInterval(period: u64, frequency: u64, num: u32, den: u32) Duration {
    return interval(period, frequency) orelse interval(den, num) orelse fallback;
}
// DWM_TIMING_INFO has one-byte packing. Only the first 20 bytes are read.
const Timing = extern struct { size: u32 = 292, num: u32 = 0, den: u32 = 0, period: u64 align(1) = 0, rest: [272]u8 = @splat(0) };
extern "dwmapi" fn DwmGetCompositionTimingInfo(?w.Handle, *Timing) callconv(w.cc) i32;
extern "dwmapi" fn DwmFlush() callconv(w.cc) i32;
extern "kernel32" fn QueryPerformanceFrequency(*i64) callconv(w.cc) i32;
const dxgi = @import("../d3d11/native.zig");

pub const Display = struct {
    handle: w.Handle,
    period: ?Duration,

    pub fn fastest(displays: []const Display) ?Duration {
        var best: ?Duration = null;
        for (displays) |display| {
            const period = display.period orelse continue;
            if (best == null or period.toNanoseconds() < best.?.toNanoseconds()) best = period;
        }
        return best;
    }

    pub fn needsClock(self: Display, best: Duration) bool {
        const period = self.period orelse return false;
        return period.toNanoseconds() * 10 > best.toNanoseconds() * 11;
    }
};

fn findOutput(handle: w.Handle) ?*dxgi.Output {
    var factory: ?*dxgi.Factory = null;
    if (dxgi.CreateDXGIFactory2(0, &dxgi.iid_factory, &factory) < 0) return null;
    defer factory.?.release();
    var i: u32 = 0;
    while (true) : (i += 1) {
        var adapter: ?*dxgi.Adapter = null;
        if (factory.?.v.enum_adapters1(factory.?, i, &adapter) < 0) return null;
        defer adapter.?.release();
        var j: u32 = 0;
        while (true) : (j += 1) {
            var output: ?*dxgi.Output = null;
            if (adapter.?.v.enum_outputs(adapter.?, j, &output) < 0) break;
            var desc: dxgi.OutputDesc = undefined;
            if (output.?.v.get_desc(output.?, &desc) >= 0 and desc.monitor == handle) return output;
            output.?.release();
        }
    }
}

pub const VSyncProvider = struct {
    io: std.Io,
    duration: Duration = fallback,
    dedicated: bool = false,
    output: ?*dxgi.Output = null,

    pub fn forDisplay(io: std.Io, display: Display) VSyncProvider {
        return .{ .io = io, .duration = display.period.?, .dedicated = true, .output = if (w.windows) findOutput(display.handle) else null };
    }
    pub fn deinit(self: VSyncProvider) void {
        if (self.output) |output| output.release();
    }

    pub fn init(io: std.Io) VSyncProvider {
        var self: VSyncProvider = .{ .io = io };
        if (w.windows) {
            var timing: Timing = .{};
            var freq: i64 = 0;
            if (QueryPerformanceFrequency(&freq) == 0) freq = 0;
            if (DwmGetCompositionTimingInfo(null, &timing) >= 0) self.duration = refreshInterval(timing.period, @intCast(@max(0, freq)), timing.num, timing.den);
        }
        return self;
    }
    fn classify(success: bool, elapsed: Duration) Source {
        return if (success and elapsed.toNanoseconds() >= 1_000_000) .native_callback else .local_schedule;
    }
    pub fn waitForVsync(self: VSyncProvider) Source {
        const start = Instant.now(self.io, .awake);
        const ok = if (self.output) |output| output.v.wait_for_vblank(output) >= 0 else w.windows and !self.dedicated and DwmFlush() >= 0;
        const source = classify(ok, start.durationTo(.now(self.io, .awake)));
        if (source == .local_schedule) std.Io.sleep(self.io, self.duration, .awake) catch {};
        return source;
    }
};

/// The platform owns the worker and joins its thread before deinit of the registry.
/// Device checks can call back into the UI. No lock spans the check or a scan.
pub const VsyncWorker = struct {
    io: std.Io,
    stopped: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    generation: u64 = 0,
    pub fn init(io: std.Io) VsyncWorker {
        return .{ .io = io };
    }
    pub fn wake(self: *VsyncWorker) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.generation +%= 1;
        self.changed.broadcast(self.io);
    }
    pub fn stop(self: *VsyncWorker) void {
        self.stopped.store(true, .release);
        self.wake();
    }
    pub fn isStopped(self: *const VsyncWorker) bool {
        return self.stopped.load(.acquire);
    }
    pub fn snapshot(self: *VsyncWorker) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.generation;
    }
    pub fn waitWhileIdle(self: *VsyncWorker, seen: u64, timeout: Duration) bool {
        const limit: std.Io.Timeout = .{ .duration = .{ .raw = timeout, .clock = .awake } };
        const deadline = limit.toDeadline(self.io);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.generation == seen and !self.isStopped()) self.changed.waitTimeout(self.io, &self.mutex, deadline) catch return false;
        return true;
    }
    /// Driver supplies waitForVsync(), checkDevice() !void and
    /// requestFrames(?Timestamp, FrameRequestSource) ?bool. Null ends the loop.
    pub fn run(self: *VsyncWorker, driver: anytype) !void {
        var active = false;
        while (!self.isStopped()) {
            const source: Source = if (active) driver.waitForVsync() else .local_schedule;
            const at = Instant.now(self.io, .awake);
            const seen = self.snapshot();
            if (self.isStopped()) break;
            driver.checkDevice() catch |err| {
                if (self.isStopped()) break;
                return err;
            };
            if (self.isStopped()) break;
            active = driver.requestFrames(at, source) orelse break;
            if (!active) _ = self.waitWhileIdle(seen, .fromMilliseconds(500));
        }
    }
};

/// Only the worker mutates presentable. The UI may request frames concurrently.
pub const FrameState = struct {
    requested: std.atomic.Value(bool) = .init(false),
    presentable: bool = false,
    signal: t.PlatformFrameSignal(true) = .initAt(.zero),
    pub fn request(self: *FrameState) bool {
        return !self.requested.swap(true, .acq_rel);
    }
    pub fn scan(self: *FrameState, shown: bool, cloaked: bool, at: ?Instant, source: Source, notify: anytype) bool {
        const was = self.presentable;
        self.presentable = shown and !cloaked;
        if (was != self.presentable) notify.changed();
        if (!self.presentable) {
            _ = self.signal.take();
            return shown;
        }
        if (!self.requested.swap(false, .acq_rel) and was) return false;
        if (at) |value| self.signal.record(value, source);
        if (!notify.invalidate()) self.requested.store(true, .release);
        return true;
    }
};

test "DWM rational refresh bounds and fast compositor fallback" {
    const expect = std.testing.expectEqual;
    try expect(292, @sizeOf(Timing));
    try expect(12, @offsetOf(Timing, "period"));
    try expect(fallback, refreshInterval(240_000, 14_400_000, 120, 1));
    for ([_]u64{ 60, 10_000_001 }) |period| try expect(Duration.fromMicroseconds(16_683), refreshInterval(period, 10_000_000, 60_000, 1001));
    try expect(Duration.fromSeconds(1), refreshInterval(10, 10, 0, 0));
    try expect(fallback, refreshInterval(0, 0, 0, 0));
    try expect(Source.local_schedule, VSyncProvider.classify(true, .fromMicroseconds(999)));
    try expect(Source.native_callback, VSyncProvider.classify(true, .fromMilliseconds(1)));
    try expect(Source.local_schedule, VSyncProvider.classify(false, .fromSeconds(1)));
}
test "idle snapshot covers recovery and scan, and stop suppresses a recovery failure" {
    var worker = VsyncWorker.init(std.testing.io);
    const Driver = struct {
        worker: *VsyncWorker,
        scan: usize = 0,
        checks: usize = 0,
        pub fn waitForVsync(_: *@This()) Source {
            return .native_callback;
        }
        pub fn checkDevice(self: *@This()) !void {
            self.checks += 1;
            if (self.checks == 2) self.worker.wake();
            if (self.checks == 5) {
                self.worker.stop();
                return error.DeviceLost;
            }
        }
        pub fn requestFrames(self: *@This(), _: ?Instant, source: Source) ?bool {
            std.debug.assert(source == if (self.scan == 1 or self.scan == 3) Source.native_callback else Source.local_schedule);
            self.scan += 1;
            if (self.scan == 4) self.worker.wake();
            return self.scan % 2 == 1;
        }
    };
    const before = worker.snapshot();
    worker.wake();
    worker.wake();
    try std.testing.expect(worker.waitWhileIdle(before, .zero));
    try std.testing.expect(!worker.waitWhileIdle(worker.snapshot(), .zero));
    var driver: Driver = .{ .worker = &worker };
    try worker.run(&driver);
    try std.testing.expectEqual(4, driver.scan);
}
test "hidden frames survive, cloaked windows poll, failed invalidation retries" {
    var state: FrameState = .{};
    var calls = struct {
        changes: usize = 0,
        count: usize = 0,
        fn changed(self: *@This()) void {
            self.changes += 1;
        }
        fn invalidate(self: *@This()) bool {
            self.count += 1;
            return self.count > 1;
        }
    }{};
    try std.testing.expect(state.request() and !state.request());
    try std.testing.expect(!state.scan(false, false, null, .native_callback, &calls));
    try std.testing.expect(state.scan(true, true, null, .native_callback, &calls));
    try std.testing.expect(state.scan(true, false, .fromNanoseconds(5), .local_schedule, &calls));
    try std.testing.expect(state.scan(true, false, .fromNanoseconds(6), .native_callback, &calls));
    try std.testing.expect(!state.scan(true, false, null, .native_callback, &calls));
    try std.testing.expectEqual(Source.local_schedule, state.signal.take().?.source);
    try std.testing.expect(!state.scan(false, false, null, .native_callback, &calls));
    try std.testing.expectEqual(2, calls.changes);
    try std.testing.expectEqual(2, calls.count);
}
test "worker stops during a compositor wait and propagates a live device failure" {
    const Driver = struct {
        worker: *VsyncWorker,
        scans: usize = 0,
        failed: bool = false,
        pub fn waitForVsync(self: *@This()) Source {
            self.worker.stop();
            return .native_callback;
        }
        pub fn checkDevice(self: *@This()) !void {
            if (self.failed) return error.DeviceLost;
        }
        pub fn requestFrames(self: *@This(), _: ?Instant, _: Source) ?bool {
            self.scans += 1;
            return true;
        }
    };
    var worker = VsyncWorker.init(std.testing.io);
    var driver = Driver{ .worker = &worker, .failed = true };
    try std.testing.expectError(error.DeviceLost, worker.run(&driver));
    driver.failed = false;
    try worker.run(&driver);
    try std.testing.expectEqual(1, driver.scans);
}
test "frame request arriving during invalidation survives and coalesces" {
    var state: FrameState = .{};
    const Notify = struct {
        state: *FrameState,
        fn changed(_: @This()) void {}
        fn invalidate(self: @This()) bool {
            _ = self.state.request();
            return true;
        }
    };
    try std.testing.expect(state.scan(true, false, null, .local_schedule, Notify{ .state = &state }));
    try std.testing.expect(!state.request());
    try std.testing.expect(state.requested.load(.acquire));
}

test "Windows display clocks tolerate near-equal rates and skip unknown modes" {
    const displays = [_]Display{
        .{ .handle = @ptrFromInt(1), .period = .fromMicroseconds(16667) },
        .{ .handle = @ptrFromInt(2), .period = .fromMicroseconds(6944) },
        .{ .handle = @ptrFromInt(3), .period = .fromMicroseconds(8333) },
        .{ .handle = @ptrFromInt(4), .period = null },
    };
    const best = Display.fastest(&displays).?;
    for (displays, [_]bool{ true, false, true, false }) |display, expected| try std.testing.expectEqual(expected, display.needsClock(best));
    try std.testing.expect(Display.fastest(displays[3..]) == null);
    try std.testing.expect(!displays[0].needsClock(.fromMicroseconds(16393)));
    var boundary = displays[0];
    boundary.period = .fromMicroseconds(11000);
    try std.testing.expect(!boundary.needsClock(.fromMicroseconds(10000)));
    try std.testing.expect(boundary.needsClock(.fromMicroseconds(9999)));
}
