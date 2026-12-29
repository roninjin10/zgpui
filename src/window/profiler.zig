//! Window accounting and platform frame boundaries. Zig rewrite under
//! Apache-2.0 of crates/gpui/src/window.rs, window/dispatch.rs and profiler.rs
//! at zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const p = @import("../profiler.zig");
const j = p.journal;
const common = @import("../profiler/common.zig");
const Window = @import("../window.zig").Window;
const Allocator = std.mem.Allocator;
const Instant = p.Instant;
const Duration = std.Io.Duration;
const platform = @import("../platform.zig");
const App = @import("../app.zig").App;

/// Time of the first invalidation and count of all invalidations coalesced
/// before this draw. Calls during drawing accumulate for the next frame.
pub const Dirty = struct {
    at: ?Instant = null,
    count: u64 = 0,

    pub fn invalidate(self: *Dirty, w: *Window, became_dirty: bool) void {
        const timer = &w.window_profiler;
        if (self.at == null) self.at = timer.now();
        self.count +|= 1;
        if (became_dirty) j.recordFramePending(timer.window_id, self.at.?) catch |err| w.app.recordEffectError(err);
    }
};

/// A draw consumes the signal once. Unwinding before publication preserves
/// pending input and the last complete frame without emitting a draw sample.
pub const Draw = struct {
    dirty: Dirty,
    layout: Instant = undefined,
    prepaint: Instant = undefined,
    paint: Instant = undefined,
    active: bool = true,

    pub fn begin(w: *Window) !Draw {
        try w.window_profiler.beginDraw();
        if (w.profile_request) |request| {
            request.drew = true;
            w.window_profiler.recordFrameSignal(request.signal_at);
        }
        const dirty = w.frame_dirty;
        w.frame_dirty = .{};
        return .{ .dirty = dirty };
    }

    pub fn abort(self: *Draw, w: *Window) void {
        if (!self.active) return;
        self.active = false;
        const timer = &w.window_profiler;
        // WindowProfiler.endDraw publishes its sample even on histogram
        // failure. Cancel only the still-open activity on earlier failures.
        const activity = timer.active_activities.pop().?;
        std.debug.assert(activity == .draw);
        timer.frame_signal_at = null;
        timer.draw_phases = .{};
        if (self.dirty.at) |at| w.frame_dirty.at = at;
        w.frame_dirty.count +|= self.dirty.count;
        j.endForegroundTurn();
    }

    pub fn finishPhases(self: *const Draw, w: *Window) void {
        w.window_profiler.recordDrawPhases(.{
            .request_layout = common.elapsed(self.layout, self.prepaint),
            .prepaint = common.elapsed(self.prepaint, self.paint),
            .paint = common.elapsed(self.paint, w.window_profiler.now()),
        });
    }

    pub fn end(self: *Draw, w: *Window) !void {
        self.active = false;
        try w.debug_frame_overlay.endDraw(&w.window_profiler, w.refreshInterval(), self.dirty.at, self.dirty.count);
    }
};

// Native IDs grow from one. Standalone IDs descend from the opposite end
// so a recycled window allocation never inherits a previous window's traces.
var next_id = std.atomic.Value(usize).init(std.math.maxInt(usize));

/// The native application supplies its platform ID before the first render.
pub fn init(cx: *App) !p.WindowProfiler {
    const clock = cx.foreground_journal.clock();
    var n = next_id.load(.monotonic);
    while (n != 0) {
        n = next_id.cmpxchgWeak(n, n - 1, .monotonic, .monotonic) orelse break;
    } else return error.TooManyWindows;
    const id = std.math.maxInt(u64) - @as(u64, std.math.maxInt(usize) - n);
    if (cx.runtime == null) return .withClock(cx.allocator, id, clock);
    // Host.create attaches its platform handle after Window.create. A
    // failed open must not leave a synthetic pending frame in the journal.
    return .{ .allocator = cx.allocator, .window_id = id, .clock = clock };
}

pub fn refreshInterval(w: *const Window) ?Duration {
    const host = w.host orelse return if (p.enabled) w.window_profiler.refresh_interval else null;
    return w.app.displayRefreshInterval(host.window.displayId() orelse return null);
}

/// The caller owns the snapshot, including its histogram buffers.
pub fn inputLatencySnapshot(w: *const Window, a: Allocator) !p.InputLatencySnapshot {
    return w.window_profiler.inputLatencySnapshot(a);
}

/// The caller owns the snapshot and its per-refresh-interval data.
pub fn frameDurationSnapshot(w: *const Window, a: Allocator) !p.FrameDurationSnapshot {
    return w.window_profiler.frameDurationSnapshot(a);
}

/// Paired by the view protocol, including failed and nested renders.
pub fn beginViewProfile(w: *Window) !Instant {
    return if (p.enabled) w.window_profiler.beginView() else .zero;
}

pub fn endViewProfile(w: *Window, start: Instant, name: []const u8, phase: p.ViewPhase) void {
    if (p.enabled) w.window_profiler.endView(start, name, phase);
}

/// A profiling allocation failure must still let the command run.
pub fn beginActionProfile(w: *Window, action: @import("../action.zig").Action) bool {
    if (!p.enabled) return false;
    w.window_profiler.beginActionHandler(action, w.app) catch |err| {
        w.app.recordEffectError(err);
        return false;
    };
    return true;
}

pub fn endActionProfile(w: *Window) void {
    if (p.enabled) w.window_profiler.endActionHandler();
}

const Host = @import("../application/host.zig").Host;
const types = platform.types;

/// Per-request state lives on the callback stack. Nested requests leave the
/// outer signal and its pending draw intact.
pub const Request = struct {
    signal_at: ?Instant,
    drew: bool = false,
    callbacks: bool = false,
    outcome: ?types.DrawOutcome = null,
    high_rate: bool = false,
    paced_at: ?Instant = null,

    // The host accepts demand through RequestFrameOptions. High-rate input
    // waives only the inactive limit. For an otherwise idle presentation,
    // check the power limits on a copy before requesting a mandatory present.
    // Preserve any cadence correction made by that check.
    pub fn forHost(self: *Request, host: *Host, original: types.RequestFrameOptions) types.RequestFrameOptions {
        const now = host.now();
        self.high_rate = host.window.pointer.input_rate.isHighRate(now);
        if (!self.high_rate or original.require_presentation or host.pacer.needs_present) return original;
        var request = original;
        request.bypass_inactive_throttling = true;
        if (host.isDirty() or request.force_render or host.pacer.deferred_force_render) return request;
        const minimum = host.options.minimumFrameInterval(request, false, false, host.rt.platform.thermalState(), host.rt.platform.powerMode());
        if (minimum != null) {
            var pacer = host.pacer;
            if (pacer.shouldDefer(now, minimum)) return request;
            self.paced_at = pacer.last_frame;
        }
        request.require_presentation = true;
        return request;
    }

    pub fn complete(self: Request, host: *Host, options: types.RequestFrameOptions) void {
        if (self.paced_at) |at| {
            if (self.outcome != null) host.pacer.last_frame = at;
        }
        if (self.drew or self.outcome == .deferred) return;
        // A power-limited high-rate presentation can be the only demand.
        // An idle host has no other reason to schedule its retry.
        if (self.high_rate and !self.callbacks and self.outcome == null and !host.scheduled and !options.require_presentation) {
            host.scheduleFrame();
            host.wakePlatform();
        }
        const timer = &host.window.window_profiler;
        var reason: j.FrameSkipReason = .no_render_needed;
        // The pacer re-arms without entering callbacks, draw or present
        // exactly when it enforces a cadence limit on outstanding demand.
        if (!self.callbacks and self.outcome == null and host.scheduled) {
            const animation = host.window.sprite_painter.scene_animation_interval;
            const inactive = !host.window.isWindowActive() and !options.bypass_inactive_throttling;
            const power = host.rt.platform.powerMode();
            const minimum = host.options.minimumFrameInterval(options, host.pacer.needs_present, inactive, host.rt.platform.thermalState(), power);
            if (!self.high_rate and animation != null and animation.?.nanoseconds > 0 and
                !host.isDirty() and !host.hasNextFrameCallbacks() and !host.pacer.deferred_force_render and
                (minimum == null or animation.?.nanoseconds >= minimum.?.nanoseconds))
            {
                reason = .animation_frame_rate_limit;
            } else if (minimum != null) {
                timer.recordFrameThrottled();
                reason = if (inactive and std.meta.eql(host.options.inactive_frame_interval, minimum))
                    .inactive_frame_rate_limit
                else if (power == .low_power and std.meta.eql(host.options.low_power_frame_interval, minimum))
                    .low_power_frame_rate_limit
                else
                    .thermal_frame_rate_limit;
            }
        }
        j.recordFrameSkipped(timer.window_id, timer.now(), reason);
    }
};

/// Host holds an application and window lease until the request returns.
/// Record a reentrant signal without interrupting the outer measurement.
pub fn signal(w: *Window, options: types.RequestFrameOptions, reentrant: bool) void {
    const timer = &w.window_profiler;
    j.recordPlatformSignal(.{
        .window_id = timer.window_id,
        .handled_at = timer.now(),
        .signal_at = options.signal_at,
        .source = switch (options.signal_source) {
            .native_callback => .native_callback,
            .local_schedule => .local_schedule,
        },
    });
    if (reentrant) j.recordReentrantFrameSkipped(timer.window_id, timer.now());
}

/// Report the actual device outcome. A deferred submission leaves the
/// completed frame and pending input queued for the next presentation.
pub fn recordPresentation(w: *Window, start: Instant, outcome: types.DrawOutcome) !void {
    const timer = &w.window_profiler;
    const end = timer.now();
    if (outcome == .deferred) return j.recordPresentationDeferred(timer.window_id, end);
    const animating = w.sprite_painter.scene_animation_interval != null;
    try timer.recordPresent(start, end, w.isWindowActive(), w.next_frame.items.len != 0 or animating, animating);
}

pub fn recordVisibility(w: *Window, value: types.WindowVisibility) !void {
    const timer = &w.window_profiler;
    try j.recordWindowVisibility(timer.window_id, if (value.isVisible()) .visible else .hidden);
    if (w.dirty or (w.host != null and w.host.?.pacer.needs_present))
        try j.recordFramePending(timer.window_id, timer.now());
}

/// Resynchronize windows that had outstanding demand before system sleep.
pub fn resync(cx: *App) !void {
    const runtime = cx.runtime orelse return;
    for (runtime.windows.values()) |host| {
        if (!host.closing) try recordVisibility(host.window, host.native.visibility());
    }
}
