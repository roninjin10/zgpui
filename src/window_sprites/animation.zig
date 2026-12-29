//! Window animation scheduling. Zig rewrite under Apache-2.0 of
//! crates/gpui/src/window.rs (FramePacer, on_request_frame, on_next_frame,
//! request_animation_frame and present) from zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const platform = @import("../platform_types.zig");
const SpritePainter = @import("../window_sprites.zig").SpritePainter;
const Timestamp = std.Io.Timestamp;
const Duration = std.Io.Duration;

fn schedule(host: anytype) void {
    host.scheduleFrame();
    host.wakePlatform();
}

/// Capture the current view by value, before the render stack unwinds.
/// enqueueNextFrame(view, callback) takes a copy and calls callback(view, cx)
/// once on the next serviced frame. Only a successful enqueue creates demand.
pub fn requestAnimationFrame(host: anytype) !void {
    const view = host.currentView();
    const Notify = struct {
        fn run(id: @TypeOf(view), cx: anytype) void {
            cx.notify(id);
        }
    };
    try host.enqueueNextFrame(view, Notify.run);
    schedule(host);
}

/// Snapshot from the host before running next-frame callbacks. High-rate
/// input keeps the display active, but does not itself request another tick.
pub const FrameDemand = struct {
    dirty: bool = false,
    has_next_frame_callbacks: bool = false,
    high_rate_input: bool = false,
    active: bool = true,
    thermal_state: platform.ThermalState = .nominal,
    power_mode: platform.PowerMode = .unknown,
};

/// Keep one pacer per platform frame source. Only frames with real demand
/// consume a slot. Throttled and re-entrant requests preserve forced refreshes.
pub const FramePacer = struct {
    last_frame: ?Timestamp = null,
    deferred_force_render: bool = false,
    needs_present: bool = false,

    pub const Result = enum {
        idle,
        reentrant,
        throttled,
        animation_throttled,
        callbacks_only,
        presented,
        deferred,
    };

    /// Tolerate 1 ms of dispatch jitter. Keep the old cadence for delays
    /// up to a quarter period, then restart without a catch-up burst.
    pub fn shouldDefer(self: *FramePacer, now: Timestamp, minimum: ?Duration) bool {
        if (minimum) |interval| {
            if (self.last_frame) |last| {
                const ns = @max(0, interval.nanoseconds);
                const deadline = last.nanoseconds +| ns;
                if (now.nanoseconds +| std.time.ns_per_ms < deadline) return true;
                const delay = now.nanoseconds -| deadline;
                self.last_frame = if (delay <= @divTrunc(ns, 4)) .fromNanoseconds(deadline) else now;
                return false;
            }
        }
        self.last_frame = now;
        return false;
    }

    /// Optional frame-loop adapter. host supplies drawInProgress(), now(),
    /// frameDemand(now), windowOptions(), runNextFrameCallbacks() !void,
    /// isDirty(), hasNextFrameCallbacks(), draw(force_refresh) !void,
    /// syncedAnimationEpoch(), present() !DrawOutcome, scheduleFrame() and
    /// wakePlatform(). draw must finish the painter's frame before returning.
    /// Refreshing on force_render prevents replay of invalid device resources.
    pub fn onRequestFrame(self: *FramePacer, painter: *SpritePainter, request: platform.RequestFrameOptions, host: anytype) !Result {
        if (host.drawInProgress()) {
            self.deferred_force_render = self.deferred_force_render or request.force_render;
            host.wakePlatform();
            return .reentrant;
        }
        const force = self.deferred_force_render or request.force_render;
        self.deferred_force_render = false;
        const now: Timestamp = host.now();
        const demand: FrameDemand = host.frameDemand(now);
        const present = request.require_presentation or self.needs_present or demand.high_rate_input;
        const other = demand.dirty or force or demand.has_next_frame_callbacks or present;
        const interval = painter.scene_animation_interval;
        if (!other and interval == null) return .idle;

        const options: *const platform.WindowOptions = host.windowOptions();
        var minimum = options.minimumFrameInterval(request, self.needs_present, !demand.active and !demand.high_rate_input, demand.thermal_state, demand.power_mode);
        const animation_limited = !other and interval.?.nanoseconds > 0 and
            (minimum == null or interval.?.nanoseconds >= minimum.?.nanoseconds);
        if (animation_limited) minimum = interval;
        if (self.shouldDefer(now, minimum)) {
            self.deferred_force_render = force;
            schedule(host);
            return if (animation_limited) .animation_throttled else .throttled;
        }

        // Callbacks can invalidate the window or enqueue another callback.
        // Only run the batch that was pending at dispatch. A failed draw
        // leaves an incomplete scene, so rebuild before presenting again.
        const redraw = draw: {
            errdefer {
                self.deferred_force_render = true;
                schedule(host);
            }
            if (demand.has_next_frame_callbacks) try host.runNextFrameCallbacks();
            if (!force and !host.isDirty()) break :draw false;
            try host.draw(force);
            break :draw true;
        };
        var result: Result = .callbacks_only;
        if (redraw or present or painter.scene_animation_interval != null) {
            painter.advanceSceneAnimations(host.now(), host.syncedAnimationEpoch());
            const outcome: platform.DrawOutcome = host.present() catch |err| {
                self.needs_present = true;
                schedule(host);
                return err;
            };
            self.needs_present = outcome == .deferred;
            result = if (self.needs_present) .deferred else .presented;
        }
        if (host.isDirty() or host.hasNextFrameCallbacks() or painter.scene_animation_interval != null or self.needs_present)
            schedule(host);
        return result;
    }
};

test "frame cadence tolerates rounded refresh periods and restarts after a stall" {
    const t = std.testing;
    for ([_]i64{ 16_667, 33_333 }) |micros| {
        var pacer: FramePacer = .{};
        const step = Duration.fromMicroseconds(micros);
        const ns = step.nanoseconds;
        try t.expect(!pacer.shouldDefer(.zero, step));
        try t.expect(pacer.shouldDefer(.fromNanoseconds(@divTrunc(ns, 2)), step));
        try t.expect(!pacer.shouldDefer(.fromNanoseconds(ns - 1000), step));
        try t.expectEqual(ns, pacer.last_frame.?.nanoseconds);
        try t.expect(!pacer.shouldDefer(.fromNanoseconds(ns * 2 + @divTrunc(ns, 4)), step));
        try t.expectEqual(ns * 2, pacer.last_frame.?.nanoseconds);
        const stall = Timestamp.fromNanoseconds(ns * 4 - std.time.ns_per_ms);
        try t.expect(!pacer.shouldDefer(stall, step));
        try t.expectEqual(stall, pacer.last_frame.?);
        try t.expect(pacer.shouldDefer(.fromNanoseconds(ns * 4), step));
        try t.expect(!pacer.shouldDefer(.fromNanoseconds(ns * 4), null));
        try t.expectEqual(ns * 4, pacer.last_frame.?.nanoseconds);
    }
}
