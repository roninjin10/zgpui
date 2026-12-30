//! The element state is pinned by Window.element_states. Its animation
//! mount is cancelled on replacement, rollback, window close, or clock reset.
const std = @import("std");
const App = @import("../app.zig").App;
const assets = @import("../assets.zig");
const runtime = @import("../animation/runtime.zig");
const Instant = std.Io.Timestamp;
pub const loading_delay: std.Io.Duration = .fromMilliseconds(200);

pub const ImgState = struct {
    frame_index: usize = 0,
    last_frame_time: ?Instant = null,
    started_loading: ?Instant = null,
    mount: runtime.Mount = .{},

    pub fn deinit(self: *ImgState) void {
        self.mount.deinit();
    }

    fn clock(self: *ImgState, window: anytype, cx: *App) !*runtime.Runtime {
        if (self.mount.runtime) |value| return value;
        const value = try runtime.Runtime.ensure(cx);
        self.last_frame_time = null;
        self.started_loading = null;
        self.mount.attach(value, window);
        return value;
    }
    pub fn clearLoading(self: *ImgState) void {
        self.mount.cancel();
        self.started_loading = null;
    }
    /// A failed or still image has neither a pending deadline nor playback.
    /// Retain the frame index, but discard elapsed time until playback resumes.
    pub fn stop(self: *ImgState) void {
        self.mount.deinit();
        self.started_loading = null;
        self.last_frame_time = null;
    }
    pub fn showLoading(self: *ImgState, window: anytype, cx: *App) !bool {
        const timer = try self.clock(window, cx);
        const now = timer.now();
        const start = self.started_loading orelse now;
        const deadline = start.addDuration(loading_delay);
        if (now.nanoseconds > deadline.nanoseconds) {
            self.mount.cancel();
            return true;
        }
        // GPUI uses a strict comparison. A perfectly punctual wake still
        // needs a later draw to cross the threshold.
        if (now.nanoseconds == deadline.nanoseconds) {
            self.mount.cancel();
            try runtime.requestFrame(window);
        } else if (self.mount.due == null) {
            try self.mount.renderAt(deadline, window, cx);
        }
        // Standalone windows can drive the same delay without a host
        // timer loop. Queued callbacks only retain a view identifier.
        if (timer.executor == null and now.nanoseconds < deadline.nanoseconds)
            try runtime.requestFrame(window);
        self.started_loading = start;
        return false;
    }

    /// Advance at most once per draw and carry excess elapsed time to the
    /// next draw. Resuming activity starts the current frame's clock anew.
    pub fn advance(self: *ImgState, data: *const assets.RenderImage, window: anytype, cx: *App) !void {
        const count = data.frameCount();
        self.frame_index = @min(self.frame_index, count -| 1);
        if (count < 2) return self.stop();
        self.clearLoading();
        const timer = try self.clock(window, cx);
        if (!window.pointer.active or cx.reduceMotion()) {
            self.last_frame_time = null;
            return;
        }
        const now = timer.now();
        if (self.last_frame_time) |last| {
            const duration = data.frameDuration(self.frame_index);
            if (now.nanoseconds < last.nanoseconds) {
                self.last_frame_time = now;
            } else if (last.durationTo(now).nanoseconds >= duration.nanoseconds) {
                self.frame_index = (self.frame_index + 1) % count;
                self.last_frame_time = last.addDuration(duration);
            }
        } else self.last_frame_time = now;
        try runtime.requestFrame(window);
    }
};
