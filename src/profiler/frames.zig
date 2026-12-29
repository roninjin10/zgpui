//! Frame timing, pacing and per-window accounting. Zig rewrite of
//! crates/gpui/src/profiler.rs under Apache-2.0.
const std = @import("std");
const p = @import("../profiler.zig");
const journal = p.journal;
const actions = @import("actions.zig");
const common = @import("common.zig");
const Allocator = std.mem.Allocator;
const Instant = p.Instant;
const Duration = p.Duration;
const WindowId = p.WindowId;
const testing = std.testing;
pub const Histogram = @import("histogram.zig").Histogram;
pub const histogramBucketCounts = @import("histogram.zig").histogramBucketCounts;
pub const VIEW_TIMING_FLOOR: Duration = .fromMicroseconds(500);
pub const FRAME_BUDGET_FLOOR: Duration = .fromNanoseconds(8_333_333);
pub const UNKNOWN_REFRESH_FRAME_BUDGET: Duration = .fromNanoseconds(16_666_667);
pub const FRAME_DURATION_BUCKETS_MS = [_]u64{ 1, 2, 4, 8, 16, 33, 50, 100, 250, 500, 1000 };
pub const FRAME_WORK_BUCKETS_PERCENT = [_]u64{ 25, 50, 75, 100, 150, 200, 400 };

pub const DrawPhases = struct {
    request_layout: Duration = .zero,
    prepaint: Duration = .zero,
    paint: Duration = .zero,
};

pub const ViewPhase = enum {
    request_layout,
    prepaint,
    paint,

    pub fn asStr(self: ViewPhase) []const u8 {
        return @tagName(self);
    }
};

pub const ViewTiming = struct {
    name: []const u8,
    phase: ViewPhase,
    start: Instant,
    end: Instant,
    self_duration: Duration,
};

pub const FrameTiming = struct {
    window_id: WindowId,
    dirty_at: ?Instant = null,
    invalidations: u64 = 0,
    draw_start: Instant,
    draw_end: Instant,
    refresh_interval: ?Duration = null,
    signal_at: ?Instant = null,
    phases: DrawPhases = .{},

    /// Exclude waiting for a platform signal, and time before invalidation.
    pub fn workStart(self: FrameTiming) ?Instant {
        const signal = self.signal_at orelse return null;
        return common.later(signal, self.dirty_at orelse signal);
    }
    pub fn work(self: FrameTiming, submitted_at: Instant) ?Duration {
        return common.elapsed(self.workStart() orelse return null, submitted_at);
    }
    pub fn budget(self: FrameTiming) Duration {
        const interval = self.refresh_interval orelse return UNKNOWN_REFRESH_FRAME_BUDGET;
        return .fromNanoseconds(@max(interval.nanoseconds, FRAME_BUDGET_FLOOR.nanoseconds));
    }
    pub fn isLate(self: FrameTiming, submitted_at: Instant) ?bool {
        const d = self.work(submitted_at) orelse return null;
        return d.nanoseconds > self.budget().nanoseconds;
    }
    pub fn missedRefreshes(self: FrameTiming, submitted_at: Instant) ?u64 {
        const interval = self.refresh_interval orelse return null;
        if (interval.nanoseconds <= 0) return null;
        const d = self.work(submitted_at) orelse return null;
        if (d.nanoseconds == 0) return 0;
        return std.math.lossyCast(u64, @divTrunc(d.nanoseconds - 1, interval.nanoseconds));
    }
    pub fn drawDuration(self: FrameTiming) Duration {
        return common.elapsed(self.draw_start, self.draw_end);
    }
    pub fn dirtyToDrawDuration(self: FrameTiming) ?Duration {
        return common.elapsed(self.dirty_at orelse return null, self.draw_end);
    }
};

pub const PresentTiming = struct {
    window_id: WindowId,
    present_start: Instant,
    present_end: Instant,
    animation_interval: ?Duration = null,

    pub fn presentDuration(self: PresentTiming) Duration {
        return common.elapsed(self.present_start, self.present_end);
    }
};

pub const FrameEvent = union(enum) { draw: FrameTiming, present: PresentTiming };
const TaggedEvent = struct { thread: p.ThreadId, event: FrameEvent };
const FrameBuffer = common.TraceBuffer(TaggedEvent, 16 * 1024 * 1024 / @sizeOf(TaggedEvent));
var frame_lock: common.SpinLock = .{};
var frame_buffer: FrameBuffer = .{};
// Process-wide storage cannot borrow a window allocator. Freed on the last
// trace disable, independently of window and collector lifetimes.
const trace_allocator = std.heap.page_allocator;

pub fn clearTrace() void {
    frame_lock.lock();
    defer frame_lock.unlock();
    frame_buffer.clear(trace_allocator);
}
pub fn recordFrameEvent(event: FrameEvent) !void {
    if (!p.traceEnabled()) return;
    frame_lock.lock();
    defer frame_lock.unlock();
    if (p.traceEnabled()) try frame_buffer.push(trace_allocator, .{ .thread = std.Thread.getCurrentId(), .event = event });
}

pub const FrameTimingCollector = struct {
    cursor: u64,
    thread: ?p.ThreadId = null,

    pub fn init() FrameTimingCollector {
        frame_lock.lock();
        defer frame_lock.unlock();
        return .{ .cursor = frame_buffer.total_pushed };
    }
    pub fn forCurrentThread() FrameTimingCollector {
        var result = init();
        result.thread = std.Thread.getCurrentId();
        return result;
    }
    pub fn collectUnseen(self: *FrameTimingCollector, a: Allocator) ![]FrameEvent {
        frame_lock.lock();
        defer frame_lock.unlock();
        const start = frame_buffer.unseenStart(self.cursor);
        var result: std.ArrayList(FrameEvent) = .empty;
        errdefer result.deinit(a);
        try result.ensureTotalCapacityPrecise(a, frame_buffer.len() - start);
        for (start..frame_buffer.len()) |i| {
            const tagged = frame_buffer.at(i);
            if (self.thread == null or self.thread.? == tagged.thread) result.appendAssumeCapacity(tagged.event);
        }
        const events = try result.toOwnedSlice(a);
        self.cursor = frame_buffer.total_pushed;
        return events;
    }
};

pub const RefreshIntervalFrames = struct {
    refresh_interval: ?Duration,
    frames_drawn: u64 = 0,
    draw_duration: Histogram = .{},
    frames_on_time: u64 = 0,
    frames_late: u64 = 0,
    missed_refreshes: u64 = 0,
    frames_unmeasured: u64 = 0,
    work: Histogram = .{},
    input_frames_on_time: u64 = 0,
    input_frames_late: u64 = 0,
    input_work: Histogram = .{},

    pub fn deinit(self: *RefreshIntervalFrames, a: Allocator) void {
        self.draw_duration.deinit(a);
        self.work.deinit(a);
        self.input_work.deinit(a);
        self.* = undefined;
    }
    pub fn since(self: *const RefreshIntervalFrames, a: Allocator, old: *const RefreshIntervalFrames) !RefreshIntervalFrames {
        var result: RefreshIntervalFrames = .{ .refresh_interval = self.refresh_interval };
        errdefer result.deinit(a);
        inline for (.{ "frames_drawn", "frames_on_time", "frames_late", "missed_refreshes", "frames_unmeasured", "input_frames_on_time", "input_frames_late" }) |field|
            @field(result, field) = @field(self, field) -| @field(old, field);
        inline for (.{ "draw_duration", "work", "input_work" }) |field|
            @field(result, field) = try @field(self, field).since(a, @field(old, field));
        return result;
    }
    fn recordPresentedFrame(self: *RefreshIntervalFrames, a: Allocator, frame: FrameTiming, submitted: Instant, input: bool) !void {
        const work = frame.work(submitted) orelse {
            self.frames_unmeasured += 1;
            return;
        };
        const ns = common.nanos(work);
        try self.work.reserve(a, ns);
        if (input) try self.input_work.reserve(a, ns);
        self.work.recordReserved(ns);
        if (input) self.input_work.recordReserved(ns);
        self.missed_refreshes +|= frame.missedRefreshes(submitted) orelse 0;
        if (frame.isLate(submitted).?) {
            self.frames_late += 1;
            self.input_frames_late += @intFromBool(input);
        } else {
            self.frames_on_time += 1;
            self.input_frames_on_time += @intFromBool(input);
        }
    }
};

pub const FrameDurationSnapshot = struct {
    dirty_to_present_histogram: Histogram = .{},
    draw_duration_histogram: Histogram = .{},
    present_interval_histogram: Histogram = .{},
    by_refresh_interval: []RefreshIntervalFrames = &.{},

    pub fn deinit(self: *FrameDurationSnapshot, a: Allocator) void {
        self.dirty_to_present_histogram.deinit(a);
        self.draw_duration_histogram.deinit(a);
        self.present_interval_histogram.deinit(a);
        p.deinitSlice(a, self.by_refresh_interval);
        self.* = undefined;
    }
};
pub const InputLatencySnapshot = struct {
    latency_histogram: Histogram = .{},
    events_per_frame_histogram: Histogram = .{},
    mid_draw_events_dropped: u64,

    pub fn deinit(self: *InputLatencySnapshot, a: Allocator) void {
        self.latency_histogram.deinit(a);
        self.events_per_frame_histogram.deinit(a);
        self.* = undefined;
    }
};

const Activity = union(enum) {
    input: struct { start: Instant, kind: []const u8 },
    draw: Instant,
};

/// Owned by one window on the foreground thread. Call recordFrameSignal
/// with the first signal of a coalesced request. Platform submission can be
/// deferred, and recordPresent consumes at most one pending draw.
pub const WindowProfiler = struct {
    allocator: Allocator,
    window_id: WindowId,
    clock: p.Clock,
    active_activities: std.ArrayList(Activity) = .empty,
    active_actions: std.ArrayList(actions.RunningAction) = .empty,
    dirty_to_present_histogram: Histogram = .{},
    draw_duration_histogram: Histogram = .{},
    present_interval_histogram: Histogram = .{},
    first_input_at: ?Instant = null,
    pending_input_count: u64 = 0,
    input_latency_histogram: Histogram = .{},
    events_per_frame_histogram: Histogram = .{},
    mid_draw_events_dropped: u64 = 0,
    last_present_at: ?Instant = null,
    animating_at_last_present: bool = false,
    throttled_since_present: bool = false,
    pending_frame: ?FrameTiming = null,
    refresh_interval: ?Duration = null,
    frame_signal_at: ?Instant = null,
    by_refresh_interval: std.ArrayList(RefreshIntervalFrames) = .empty,
    draw_phases: DrawPhases = .{},
    nested_view_time: std.ArrayList(Duration) = .empty,

    pub fn init(a: Allocator, id: WindowId, io: std.Io) !WindowProfiler {
        return withClock(a, id, .{ .system = io });
    }
    pub fn withClock(a: Allocator, id: WindowId, clock: p.Clock) !WindowProfiler {
        try journal.recordFramePending(id, clock.now());
        return .{ .allocator = a, .window_id = id, .clock = clock };
    }
    pub fn deinit(self: *WindowProfiler) void {
        journal.recordWindowClosed(self.window_id);
        const a = self.allocator;
        self.active_activities.deinit(a);
        self.active_actions.deinit(a);
        self.nested_view_time.deinit(a);
        for (self.by_refresh_interval.items) |*f| f.deinit(a);
        self.by_refresh_interval.deinit(a);
        self.input_latency_histogram.deinit(a);
        self.events_per_frame_histogram.deinit(a);
        self.dirty_to_present_histogram.deinit(a);
        self.draw_duration_histogram.deinit(a);
        self.present_interval_histogram.deinit(a);
        self.* = undefined;
    }
    pub fn now(self: *const WindowProfiler) Instant {
        return self.clock.now();
    }
    pub fn beginInput(self: *WindowProfiler, kind: []const u8) !void {
        try self.active_activities.ensureUnusedCapacity(self.allocator, 1);
        journal.beginForegroundTurn();
        self.active_activities.appendAssumeCapacity(.{ .input = .{ .start = self.now(), .kind = kind } });
    }
    pub fn endInput(self: *WindowProfiler, invalidated: bool) void {
        const activity = self.active_activities.pop();
        if (activity == null or activity.? != .input) {
            std.debug.assert(false); // Mismatched activity.
            journal.endForegroundTurn();
            return;
        }
        const input = activity.?.input;
        if (!journal.powerInterruptedSince(input.start)) {
            journal.recordInput(.{ .kind = input.kind, .start = input.start, .end = self.now(), .caused_invalidation = invalidated });
        }
        journal.endForegroundTurn();
        if (!invalidated or !journal.frameSampleIsValid(self.window_id, input.start)) return;
        if (self.first_input_at) |at| {
            if (!journal.frameSampleIsValid(self.window_id, at)) {
                self.first_input_at = null;
                self.pending_input_count = 0;
            }
        }
        for (self.active_activities.items) |outer| {
            if (outer == .draw) {
                self.mid_draw_events_dropped += 1;
                return;
            }
        }
        if (self.first_input_at == null) self.first_input_at = input.start;
        self.pending_input_count += 1;
    }
    /// Works with Action and the app's ActionRegistry. A registry lookup
    /// avoids attributing unregistered actions to an arbitrary type name.
    pub fn beginActionHandler(self: *WindowProfiler, action: anytype, cx: anytype) !void {
        const def = cx.actions.lookup(action.name());
        try self.beginNamedAction(if (def) |registered| registered.name else "un-named");
    }
    pub fn beginNamedAction(self: *WindowProfiler, name: []const u8) !void {
        try self.active_actions.ensureUnusedCapacity(self.allocator, 1);
        journal.beginForegroundTurn();
        const start = self.now();
        actions.updateRunningAction(name, start);
        self.active_actions.appendAssumeCapacity(.{ .name = name, .start = start });
    }
    pub fn endActionHandler(self: *WindowProfiler) void {
        defer journal.endForegroundTurn();
        const end = self.now();
        actions.saveActionTiming(end);
        const running = self.active_actions.pop() orelse {
            std.debug.assert(false); // No matching handler.
            return;
        };
        if (!journal.powerInterruptedSince(running.start))
            journal.recordAction(.{ .name = running.name, .start = running.start, .end = end });
    }

    pub fn recordFrameThrottled(self: *WindowProfiler) void {
        self.throttled_since_present = true;
    }
    pub fn recordFrameSignal(self: *WindowProfiler, at: ?Instant) void {
        self.frame_signal_at = at;
    }
    pub fn setRefreshInterval(self: *WindowProfiler, interval: ?Duration) void {
        self.refresh_interval = interval;
    }
    pub fn beginDraw(self: *WindowProfiler) !void {
        try self.active_activities.ensureUnusedCapacity(self.allocator, 1);
        journal.beginForegroundTurn();
        errdefer journal.endForegroundTurn();
        const start = self.now();
        try journal.recordFramePending(self.window_id, start);
        self.active_activities.appendAssumeCapacity(.{ .draw = start });
    }
    pub fn recordDrawPhases(self: *WindowProfiler, phases: DrawPhases) void {
        self.draw_phases = phases;
    }
    pub fn beginView(self: *WindowProfiler) !Instant {
        try self.nested_view_time.append(self.allocator, .zero);
        return self.now();
    }
    pub fn endView(self: *WindowProfiler, start: Instant, name: []const u8, phase: ViewPhase) void {
        const end = self.now();
        const duration = common.elapsed(start, end);
        const nested = self.nested_view_time.pop() orelse Duration.zero;
        const stack = self.nested_view_time.items;
        if (stack.len > 0) stack[stack.len - 1].nanoseconds +|= duration.nanoseconds;
        const own: Duration = .fromNanoseconds(@max(0, duration.nanoseconds - nested.nanoseconds));
        if (own.nanoseconds >= VIEW_TIMING_FLOOR.nanoseconds)
            journal.recordView(.{ .name = name, .phase = phase, .start = start, .end = end, .self_duration = own });
    }
    pub fn endDraw(self: *WindowProfiler, dirty_at: ?Instant, invalidations: u64) !Duration {
        defer journal.endForegroundTurn();
        const activity = self.active_activities.pop();
        if (activity == null or activity.? != .draw) {
            std.debug.assert(false); // Mismatched activity.
            return Duration.zero;
        }
        const start = activity.?.draw;
        const end = self.now();
        const timing: FrameTiming = .{
            .window_id = self.window_id,
            .dirty_at = self.validTime(dirty_at),
            .invalidations = invalidations,
            .draw_start = start,
            .draw_end = end,
            .refresh_interval = self.refresh_interval,
            .signal_at = self.frame_signal_at,
            .phases = self.draw_phases,
        };
        self.frame_signal_at = null;
        self.draw_phases = .{};
        if (!journal.powerInterruptedSince(start)) try self.recordDrawTiming(timing);
        return timing.drawDuration();
    }
    fn validTime(self: *const WindowProfiler, at: ?Instant) ?Instant {
        const t = at orelse return null;
        return if (journal.frameSampleIsValid(self.window_id, t)) t else null;
    }
    fn recordDrawTiming(self: *WindowProfiler, timing: FrameTiming) !void {
        // A lost histogram sample must not strand the journal's open interval.
        self.pending_frame = timing;
        journal.recordDraw(timing);
        try recordFrameEvent(.{ .draw = timing });
        const ns = common.nanos(timing.drawDuration());
        const group = try self.framesFor(timing.refresh_interval);
        try self.draw_duration_histogram.reserve(self.allocator, ns);
        try group.draw_duration.reserve(self.allocator, ns);
        group.frames_drawn += 1;
        group.draw_duration.recordReserved(ns);
        self.draw_duration_histogram.recordReserved(ns);
    }
    fn framesFor(self: *WindowProfiler, interval: ?Duration) !*RefreshIntervalFrames {
        for (self.by_refresh_interval.items) |*group| {
            if (std.meta.eql(group.refresh_interval, interval)) return group;
        }
        const group = try self.by_refresh_interval.addOne(self.allocator);
        group.* = .{ .refresh_interval = interval };
        return group;
    }

    /// Count GPU-only animation presents for pacing, but only trace a
    /// presentation when a freshly drawn, uninterrupted frame exists.
    pub fn recordPresent(self: *WindowProfiler, start: Instant, end: Instant, window_active: bool, next_frame_scheduled: bool, scene_animating: bool) !void {
        const throttled = self.throttled_since_present;
        self.throttled_since_present = false;
        const first = if (throttled) null else self.validTime(self.first_input_at);
        const count = self.pending_input_count;
        self.first_input_at = null;
        self.pending_input_count = 0;

        var frame = self.pending_frame;
        self.pending_frame = null;
        if (frame) |*f| {
            if (!journal.frameSampleIsValid(self.window_id, f.draw_start)) {
                frame = null;
            } else f.dirty_at = if (throttled) null else self.validTime(f.dirty_at);
        }
        const animating = frame != null or scene_animating;
        const last = if (animating and self.animating_at_last_present and window_active) self.validTime(self.last_present_at) else null;
        const timing: PresentTiming = .{
            .window_id = self.window_id,
            .present_start = start,
            .present_end = end,
            .animation_interval = if (last) |at| common.elapsed(at, end) else null,
        };
        journal.recordPresent(timing, frame);
        if (animating) {
            self.last_present_at = end;
            self.animating_at_last_present = next_frame_scheduled and window_active;
        }
        if (frame != null) try recordFrameEvent(.{ .present = timing });
        const a = self.allocator;
        if (first) |at| {
            const latency = common.nanos(common.elapsed(at, end));
            try self.input_latency_histogram.reserve(a, latency);
            if (count > 0) try self.events_per_frame_histogram.record(a, count);
            self.input_latency_histogram.recordReserved(latency);
        }
        if (timing.animation_interval) |d| try self.present_interval_histogram.record(a, common.nanos(d));
        const f = frame orelse return;
        const group = try self.framesFor(f.refresh_interval);
        try group.recordPresentedFrame(a, f, start, first != null);
        if (f.dirty_at) |dirty| try self.dirty_to_present_histogram.record(a, common.nanos(common.elapsed(dirty, end)));
    }

    pub fn inputLatencySnapshot(self: *const WindowProfiler, a: Allocator) !InputLatencySnapshot {
        var result: InputLatencySnapshot = .{ .mid_draw_events_dropped = self.mid_draw_events_dropped };
        errdefer result.deinit(a);
        result.latency_histogram = try self.input_latency_histogram.clone(a);
        result.events_per_frame_histogram = try self.events_per_frame_histogram.clone(a);
        return result;
    }
    pub fn frameDurationSnapshot(self: *const WindowProfiler, a: Allocator) !FrameDurationSnapshot {
        var result: FrameDurationSnapshot = .{};
        errdefer result.deinit(a);
        result.dirty_to_present_histogram = try self.dirty_to_present_histogram.clone(a);
        result.draw_duration_histogram = try self.draw_duration_histogram.clone(a);
        result.present_interval_histogram = try self.present_interval_histogram.clone(a);
        result.by_refresh_interval = try a.alloc(RefreshIntervalFrames, self.by_refresh_interval.items.len);
        @memset(result.by_refresh_interval, .{ .refresh_interval = null });
        for (self.by_refresh_interval.items, result.by_refresh_interval) |*src, *dst|
            dst.* = try src.since(a, &.{ .refresh_interval = src.refresh_interval });
        return result;
    }
};

fn ms(value: i64) Instant {
    return Instant.zero.addDuration(.fromMilliseconds(value));
}
fn sampleFrame(id: WindowId, draw_end: Instant) FrameTiming {
    return .{ .window_id = id, .draw_start = .zero, .draw_end = draw_end, .dirty_at = .zero, .invalidations = 1 };
}

test "work starts after both signal and demand, budget floor and missed-refresh edges" {
    var frame = sampleFrame(1, ms(8));
    try testing.expect(frame.work(ms(4)) == null);
    try testing.expect(frame.isLate(ms(80)) == null);
    frame.signal_at = ms(3);
    try testing.expectEqual(ms(3), frame.workStart().?);
    frame.dirty_at = ms(4);
    try testing.expectEqual(ms(4), frame.workStart().?);
    try testing.expectEqual(Duration.zero, frame.work(ms(3)).?);
    try testing.expectEqual(UNKNOWN_REFRESH_FRAME_BUDGET, frame.budget());
    try testing.expect(frame.missedRefreshes(ms(100)) == null);
    frame.refresh_interval = .fromMilliseconds(2);
    try testing.expectEqual(FRAME_BUDGET_FLOOR, frame.budget());
    try testing.expectEqual(0, frame.missedRefreshes(ms(4)).?);
    try testing.expectEqual(0, frame.missedRefreshes(ms(6)).?);
    try testing.expectEqual(1, frame.missedRefreshes(ms(8)).?);
    try testing.expectEqual(2, frame.missedRefreshes(ms(8).addDuration(.fromNanoseconds(1))).?);
    const limit = ms(4).addDuration(frame.budget());
    try testing.expect(!frame.isLate(limit).?);
    try testing.expect(frame.isLate(limit.addDuration(.fromNanoseconds(1))).?);
    frame.refresh_interval = .zero;
    try testing.expect(frame.missedRefreshes(ms(10)) == null);
    frame.refresh_interval = .fromNanoseconds(1);
    try testing.expectEqual(std.math.maxInt(u64), frame.missedRefreshes(.fromNanoseconds(std.math.maxInt(i96))).?);
}

test "presented frames split by draw refresh interval and input, bucket deltas and unknown refresh" {
    const a = testing.allocator;
    var clock: common.TestClock = .{};
    var w = try WindowProfiler.withClock(a, 12, clock.clock());
    defer w.deinit();
    const Case = struct { hz: ?i96, signal: ?i64, submit: i64, input: bool = false };
    const cases = [_]Case{
        .{ .hz = 60, .signal = 1, .submit = 5, .input = true },
        .{ .hz = 60, .signal = 0, .submit = 40, .input = true },
        .{ .hz = 60, .signal = null, .submit = 5 },
        .{ .hz = 60, .signal = 40, .submit = 42 },
        .{ .hz = 120, .signal = 0, .submit = 12 },
        .{ .hz = 360, .signal = 0, .submit = 6 },
        .{ .hz = 360, .signal = 0, .submit = 9 },
        .{ .hz = null, .signal = 0, .submit = 2 },
    };
    for (cases) |case| {
        var frame = sampleFrame(12, ms(1));
        if (case.hz) |hz| frame.refresh_interval = .fromNanoseconds(@divTrunc(1_000_000_000, hz));
        if (case.signal) |signal| frame.signal_at = ms(signal);
        try w.recordDrawTiming(frame);
        if (case.input) {
            try w.beginInput("key_down");
            w.endInput(true);
        }
        w.setRefreshInterval(.fromMilliseconds(77));
        try w.recordPresent(ms(case.submit), ms(case.submit + 1), true, false, false);
    }
    var snapshot = try w.frameDurationSnapshot(a);
    defer snapshot.deinit(a);
    const groups = snapshot.by_refresh_interval;
    try testing.expectEqual(4, groups.len);
    const sixty = groups[0];
    try testing.expectEqual(4, sixty.frames_drawn);
    try testing.expectEqual(2, sixty.frames_on_time);
    try testing.expectEqual(1, sixty.frames_late);
    try testing.expectEqual(1, sixty.frames_unmeasured);
    try testing.expectEqual(2, sixty.missed_refreshes);
    try testing.expectEqual(1, sixty.input_frames_on_time);
    try testing.expectEqual(1, sixty.input_frames_late);
    var bounds: [FRAME_WORK_BUCKETS_PERCENT.len]u64 = undefined;
    for (&bounds, FRAME_WORK_BUCKETS_PERCENT) |*bound, percent| bound.* = common.nanos(sixty.refresh_interval.?) * percent / 100;
    const work = try histogramBucketCounts(a, sixty.work, &bounds);
    defer a.free(work);
    try testing.expectEqualSlices(u64, &.{ 2, 0, 0, 0, 0, 0, 1, 0 }, work);
    const input = try histogramBucketCounts(a, sixty.input_work, &bounds);
    defer a.free(input);
    try testing.expectEqualSlices(u64, &.{ 1, 0, 0, 0, 0, 0, 1, 0 }, input);
    try testing.expectEqual(1, groups[1].frames_late);
    try testing.expectEqual(1, groups[1].missed_refreshes);
    try testing.expectEqual(1, groups[2].frames_late);
    try testing.expectEqual(1, groups[2].frames_on_time);
    try testing.expectEqual(5, groups[2].missed_refreshes);
    try testing.expectEqual(1, groups[3].frames_on_time);
    try testing.expectEqual(0, groups[3].missed_refreshes);
    var delta = try w.by_refresh_interval.items[0].since(a, &sixty);
    defer delta.deinit(a);
    try testing.expectEqual(0, delta.frames_drawn + delta.frames_late + delta.frames_on_time);
    try testing.expectEqual(0, delta.work.len() + delta.input_work.len() + delta.draw_duration.len());
    try w.recordDrawTiming(sampleFrame(12, ms(50)));
    try testing.expectEqual(8, snapshot.draw_duration_histogram.len());
    try testing.expectEqual(9, w.draw_duration_histogram.len());
}

test "only active scheduled animation frames advance pacing, including GPU-only presents" {
    const a = testing.allocator;
    var w = try WindowProfiler.init(a, 1, testing.io);
    defer w.deinit();
    var scope = p.traceScope();
    defer scope.deinit();
    var collector = FrameTimingCollector.init();
    try w.recordDrawTiming(sampleFrame(1, ms(1)));
    try w.recordPresent(ms(1), ms(2), true, true, false);
    try w.recordPresent(ms(3), ms(4), true, false, false);
    try testing.expect(w.present_interval_histogram.isEmpty());
    try w.recordPresent(ms(32), ms(34), true, true, true);
    try testing.expect(w.present_interval_histogram.max() >= 32_000_000);
    try w.recordPresent(ms(49), ms(50), false, true, true);
    try w.recordPresent(ms(65), ms(66), true, true, true);
    try testing.expectEqual(1, w.present_interval_histogram.len());
    try w.recordDrawTiming(sampleFrame(1, ms(80)));
    try w.recordPresent(ms(81), ms(82), true, false, false);
    try w.recordPresent(ms(97), ms(98), true, true, true);
    try testing.expectEqual(2, w.present_interval_histogram.len());
    const traced = try collector.collectUnseen(a);
    defer a.free(traced);
    try testing.expectEqual(4, traced.len);
    try testing.expect(traced[0] == .draw and traced[1] == .present and traced[2] == .draw);
    try testing.expectEqual(16, traced[3].present.animation_interval.?.toMilliseconds());
    try testing.expectEqual(1, traced[3].present.presentDuration().toMilliseconds());
}

test "coalesced input uses presentation end, excludes mid-draw and throttled samples" {
    const a = testing.allocator;
    var clock: common.TestClock = .{};
    var w = try WindowProfiler.withClock(a, 1, clock.clock());
    defer w.deinit();
    try w.beginInput("key_down");
    w.endInput(false);
    for (0..2) |_| {
        try w.beginInput("key_down");
        clock.advance(.fromMilliseconds(1));
        w.endInput(true);
    }
    try w.beginDraw();
    try w.beginInput("mouse_down");
    w.endInput(true);
    clock.advance(.fromMilliseconds(4));
    try testing.expectEqual(4, (try w.endDraw(.zero, 2)).toMilliseconds());
    clock.advance(.fromSeconds(3));
    try w.recordPresent(ms(9), ms(12), true, false, false);
    try w.beginInput("key_down");
    w.endInput(true);
    w.recordFrameThrottled();
    try w.beginDraw();
    _ = try w.endDraw(clock.now(), 1);
    try w.recordPresent(clock.now(), clock.now(), true, false, false);
    var snapshot = try w.inputLatencySnapshot(a);
    defer snapshot.deinit(a);
    try testing.expectEqual(1, snapshot.latency_histogram.len());
    try testing.expect(snapshot.latency_histogram.max() >= 12_000_000 and snapshot.latency_histogram.max() < 12_100_000);
    try testing.expectEqual(2, snapshot.events_per_frame_histogram.max());
    try testing.expectEqual(1, snapshot.mid_draw_events_dropped);
    try testing.expectEqual(1, w.dirty_to_present_histogram.len());
    try testing.expectEqual(0, w.pending_input_count);
}

test "sleep interrupts draws, hiding only invalidates latency, stale samples cannot cross either" {
    const a = testing.allocator;
    for ([_]bool{ false, true }) |sleep| {
        var clock: common.TestClock = .{};
        var stream = try journal.installIsolated(a, clock.clock(), 64, 4);
        defer stream.deinit();
        var w = try WindowProfiler.withClock(a, 1, clock.clock());
        defer w.deinit();
        try w.beginDraw();
        _ = try w.endDraw(.zero, 1);
        try w.recordPresent(.zero, .zero, true, true, false);
        clock.advance(.fromMilliseconds(4));
        try w.beginInput("key_down");
        w.endInput(true);
        w.recordFrameSignal(clock.now());
        try w.beginDraw();
        w.recordDrawPhases(.{ .paint = .fromMilliseconds(10) });
        if (sleep) {
            journal.recordPowerTransition(.suspended);
            journal.recordPowerTransition(.awake);
        } else {
            try journal.recordWindowVisibility(1, .hidden);
            try journal.recordWindowVisibility(1, .visible);
        }
        _ = try w.endDraw(.zero, 1);
        try w.recordPresent(clock.now(), clock.now(), true, true, false);
        try testing.expectEqual(@as(u64, if (sleep) 1 else 2), w.draw_duration_histogram.len());
        try testing.expectEqual(0, w.input_latency_histogram.len());
        try testing.expectEqual(1, w.dirty_to_present_histogram.len());
        try testing.expectEqual(0, w.present_interval_histogram.len());
        clock.advance(.fromMilliseconds(1));
        try w.beginDraw();
        _ = try w.endDraw(clock.now(), 1);
        try testing.expect(w.pending_frame.?.signal_at == null);
        try testing.expectEqual(Duration.zero, w.pending_frame.?.phases.paint);
        try w.recordPresent(clock.now(), clock.now(), true, true, false);
        try testing.expectEqual(2, w.dirty_to_present_histogram.len());
    }
}

test "nested view self time, exact floor and nested action names in completion order" {
    const a = testing.allocator;
    var clock: common.TestClock = .{};
    var stream = try journal.installIsolated(a, clock.clock(), 64, 4);
    defer stream.deinit();
    var w = try WindowProfiler.withClock(a, 5, clock.clock());
    defer w.deinit();
    var reader = stream.collector();
    defer reader.deinit();
    const Registry = struct {
        const Def = struct { name: []const u8 };
        pub fn lookup(_: @This(), name: []const u8) ?Def {
            return if (std.mem.eql(u8, name, "save")) .{ .name = "file::Save" } else null;
        }
    };
    const Action = struct {
        id: []const u8,
        pub fn name(self: @This()) []const u8 {
            return self.id;
        }
    };
    const cx = .{ .actions = Registry{} };
    try w.beginActionHandler(Action{ .id = "save" }, cx);
    try w.beginActionHandler(Action{ .id = "other" }, cx);
    const fast = try w.beginView();
    clock.advance(.fromMicroseconds(499));
    w.endView(fast, "Fast", .request_layout);
    const parent = try w.beginView();
    clock.advance(.fromMicroseconds(1));
    const child = try w.beginView();
    clock.advance(.fromMilliseconds(1));
    w.endView(child, "Child", .paint);
    w.endView(parent, "Parent", .paint);
    const exact = try w.beginView();
    clock.advance(VIEW_TIMING_FLOOR);
    w.endView(exact, "Exact", .prepaint);
    w.endActionHandler();
    w.endActionHandler();
    var drained = try reader.collectUnseen(a);
    defer drained.deinit(a);
    try testing.expectEqual(4, drained.entries.len);
    try testing.expectEqualStrings("Child", drained.entries[0].event.view.name);
    try testing.expectEqual(VIEW_TIMING_FLOOR, drained.entries[1].event.view.self_duration);
    try testing.expectEqualStrings("un-named", drained.entries[2].event.action.name);
    try testing.expectEqualStrings("file::Save", drained.entries[3].event.action.name);
    try testing.expectEqual(1, p.takeActionStats().count);
}

fn frameAllocations(a: Allocator) !void {
    var clock: common.TestClock = .{};
    var window = try WindowProfiler.withClock(a, 11, clock.clock());
    defer window.deinit();
    try window.beginInput("key_down");
    window.endInput(true);
    try window.beginDraw();
    window.recordFrameSignal(.zero);
    clock.advance(.fromMilliseconds(1));
    _ = try window.endDraw(.zero, 1);
    try window.recordPresent(ms(4), ms(5), true, true, false);
    var input = try window.inputLatencySnapshot(a);
    defer input.deinit(a);
    var frames = try window.frameDurationSnapshot(a);
    defer frames.deinit(a);
}
test "window histograms and both snapshot types unwind allocation failures" {
    try testing.checkAllAllocationFailures(testing.allocator, frameAllocations, .{});
}
