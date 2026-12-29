//! Single-writer foreground journal and interval sealer. Zig rewrite of
//! crates/gpui/src/profiler/journal.rs under Apache-2.0.
//!
//! The app retains an installForegroundJournal handle on its foreground
//! thread. Multiple installs share the first clock. Release each installation
//! on that thread, after its windows. clone() and collector() independently
//! retain the ring for use on any thread. The allocator and scheduler clock
//! must outlive all readers. Recording elsewhere is inert.
//!
//! Before dispatching an immediately ready foreground runnable, call queued
//! on the creating thread's foregroundRunnableCounter. Dispatchers bracket
//! cooperative work through profiler.updateRunningTaskAt/saveTaskTimingAt.
//! Wrap native callbacks with foregroundTurn and defer guard.deinit(). Report
//! signals, pending dirty frames, completed skips, reentrancy and deferred
//! submissions separately. WindowProfiler handles the actual draw and present.
//! Connect power notifications with observePower and refresh each window's
//! visibility and pending invalidation on wake.
const std = @import("std");
const p = @import("../profiler.zig");
const common = @import("common.zig");
const Allocator = std.mem.Allocator;
const Instant = p.Instant;
const Duration = p.Duration;
const WindowId = p.WindowId;
const Atomic = std.atomic.Value;
const testing = std.testing;
pub const PowerState = enum { awake, suspended };
pub const WindowVisibility = enum { visible, hidden };
pub const FrameRequestSource = enum { native_callback, local_schedule };
pub const TASK_POLL_FLOOR: Duration = .fromMicroseconds(100);
pub const FRAME_DEADLINE: Duration = .fromSeconds(1);
pub const MIN_DETECTED_SUSPEND: Duration = .fromMilliseconds(50);
pub const MAX_INTERVAL_EVENTS = 16 * 1024;
pub const MAX_JOURNAL_ENTRIES = 4 * 1024 * 1024 / @sizeOf(JournalSlot);
pub const MAX_PENDING_JOURNAL_ENTRIES = 64;

pub const InputTiming = struct {
    kind: []const u8,
    start: Instant,
    end: Instant,
    caused_invalidation: bool,
};
pub const PlatformSignal = struct {
    window_id: WindowId,
    signal_at: ?Instant,
    handled_at: Instant,
    source: FrameRequestSource = .native_callback,
};
pub const FrameSkipReason = enum {
    no_render_needed,
    inactive_frame_rate_limit,
    thermal_frame_rate_limit,
    low_power_frame_rate_limit,
    animation_frame_rate_limit,
};
pub const FrameSkipped = struct { window_id: WindowId, at: Instant, reason: FrameSkipReason };
pub const PollSummary = struct {
    count: u64 = 0,
    total: Duration = .zero,

    fn add(self: *PollSummary, other: PollSummary) void {
        self.count +|= other.count;
        self.total.nanoseconds +|= other.total.nanoseconds;
    }
};
pub const SmallPollFlush = struct {
    summary: PollSummary,
    since: Instant,
    until: Instant,

    fn merge(self: *SmallPollFlush, other: SmallPollFlush) void {
        self.summary.add(other.summary);
        self.since = common.earlier(self.since, other.since);
        self.until = common.later(self.until, other.until);
    }
};

/// Completion order is significant. An enclosing event may start before
/// another event, or before a previous interval's boundary.
pub const ForegroundEvent = union(enum) {
    task_poll: p.TaskTiming,
    action: p.ActionTiming,
    input: InputTiming,
    draw: p.FrameTiming,
    view: p.ViewTiming,
    present: p.PresentTiming,
    small_polls: SmallPollFlush,

    pub fn startTime(self: *const ForegroundEvent) Instant {
        return switch (self.*) {
            .draw => |t| t.draw_start,
            .present => |t| t.present_start,
            .small_polls => |t| t.since,
            inline else => |t| t.start,
        };
    }
    pub fn endTime(self: *const ForegroundEvent) Instant {
        return switch (self.*) {
            .draw => |t| t.draw_end,
            .present => |t| t.present_end,
            .small_polls => |t| t.until,
            inline else => |t| t.end,
        };
    }
    pub fn duration(self: *const ForegroundEvent) Duration {
        return common.elapsed(self.startTime(), self.endTime());
    }
};

pub const PresentedFrame = struct {
    frame: p.FrameTiming,
    presentation: p.PresentTiming,

    pub fn dirtyToPresentDuration(self: *const PresentedFrame) ?Duration {
        return common.elapsed(self.frame.dirty_at orelse return null, self.presentation.present_end);
    }
};
const End = struct { ended_at: Instant };
const Point = struct { window_id: WindowId, at: Instant };
pub const IntervalBoundary = union(enum) {
    presented: PresentedFrame,
    frame_skipped: FrameSkipped,
    idle: End,
    power_transition: End,

    pub fn endTime(self: *const IntervalBoundary) Instant {
        return switch (self.*) {
            .presented => |t| t.presentation.present_end,
            .frame_skipped => |s| s.at,
            .idle, .power_transition => |e| e.ended_at,
        };
    }
    pub fn dirtyAt(self: *const IntervalBoundary) ?Instant {
        return if (self.* == .presented) self.presented.frame.dirty_at else null;
    }
};
pub const FrameStateChange = union(enum) {
    pending: struct { window_id: WindowId, dirty_at: Instant },
    closed: Point,
};
pub const ForegroundJournalEntry = union(enum) {
    event: ForegroundEvent,
    boundary: IntervalBoundary,
    frame_state: FrameStateChange,
    platform_signal: PlatformSignal,
    reentrant_frame_skipped: Point,
    presentation_deferred: Point,
    discontinuity: struct { lost: u64 },
};
const Entry = ForegroundJournalEntry;

/// Owns its slices when produced by IntervalSealer. Manually constructed
/// views may borrow slices and must then be cloned before taking ownership.
pub const FrameSnapshot = struct {
    interval_start: Instant,
    boundary: IntervalBoundary,
    events: []const ForegroundEvent = &.{},
    small_polls: []const SmallPollFlush = &.{},
    dropped_events: u64 = 0,
    journal_discontinuous: bool = false,

    pub fn deinit(self: *FrameSnapshot, a: Allocator) void {
        a.free(self.events);
        a.free(self.small_polls);
        self.* = undefined;
    }
    pub fn clone(self: *const FrameSnapshot, a: Allocator) !FrameSnapshot {
        var copy = self.*;
        copy.events = try a.dupe(ForegroundEvent, self.events);
        errdefer a.free(copy.events);
        copy.small_polls = try a.dupe(SmallPollFlush, self.small_polls);
        return copy;
    }
    pub fn intervalEnd(self: *const FrameSnapshot) Instant {
        return self.boundary.endTime();
    }
    pub fn smallPollSummary(self: *const FrameSnapshot) PollSummary {
        var summary: PollSummary = .{};
        for (self.small_polls) |flush| summary.add(flush.summary);
        return summary;
    }
    pub fn occupancy(self: *const FrameSnapshot, a: Allocator) !Duration {
        return self.occupancyWithin(a, self.interval_start, self.intervalEnd());
    }
    const Span = struct {
        start: i96,
        end: i96,
        fn less(_: void, lhs: Span, rhs: Span) bool {
            return lhs.start < rhs.start;
        }
    };

    /// Union of clipped spans plus folded polling time apportioned by
    /// overlap. Point flushes belong to both inclusive endpoints.
    pub fn occupancyWithin(self: *const FrameSnapshot, a: Allocator, start: Instant, end: Instant) !Duration {
        const spans = try a.alloc(Span, self.events.len);
        defer a.free(spans);
        for (self.events, spans) |*event, *span| {
            span.* = .{
                .start = @max(start.nanoseconds, event.startTime().nanoseconds),
                .end = @min(end.nanoseconds, event.endTime().nanoseconds),
            };
        }
        std.mem.sortUnstable(Span, spans, {}, Span.less);
        var occupied: i96 = 0;
        var merged_until = start.nanoseconds;
        for (spans) |span| {
            const from = @max(merged_until, span.start);
            occupied +|= @max(0, span.end -| from);
            merged_until = @max(merged_until, span.end);
        }
        for (self.small_polls) |flush| {
            const span = common.elapsed(flush.since, flush.until).nanoseconds;
            if (span == 0) {
                if (flush.since.nanoseconds >= start.nanoseconds and flush.since.nanoseconds <= end.nanoseconds)
                    occupied +|= flush.summary.total.nanoseconds;
            } else {
                const overlap = common.elapsed(common.later(flush.since, start), common.earlier(flush.until, end)).nanoseconds;
                const ratio = @as(f64, @floatFromInt(overlap)) / @as(f64, @floatFromInt(span));
                occupied +|= std.math.lossyCast(i96, @round(@as(f64, @floatFromInt(flush.summary.total.nanoseconds)) * ratio));
            }
        }
        return .fromNanoseconds(occupied);
    }
    pub fn busyFraction(self: *const FrameSnapshot, a: Allocator) !f64 {
        return self.busyFractionWithin(a, self.interval_start, self.intervalEnd());
    }
    pub fn busyFractionWithin(self: *const FrameSnapshot, a: Allocator, start: Instant, end: Instant) !f64 {
        const interval = common.elapsed(start, end).nanoseconds;
        if (interval == 0) return 1;
        const occupied = (try self.occupancyWithin(a, start, end)).nanoseconds;
        return @min(1, @as(f64, @floatFromInt(occupied)) / @as(f64, @floatFromInt(interval)));
    }
};

const slot_writer: usize = 1 << (@bitSizeOf(usize) - 1);
const JournalSlot = struct {
    users: Atomic(usize) = .init(0),
    sequence: u64 = std.math.maxInt(u64),
    entry: Entry = undefined,

    // sequence and entry are protected by the same exclusive writer bit.
    fn tryPublish(self: *JournalSlot, seq: u64, entry: Entry) bool {
        if (self.users.cmpxchgStrong(0, slot_writer, .acquire, .monotonic) != null) return false;
        self.entry = entry;
        self.sequence = seq;
        self.users.store(0, .release);
        return true;
    }
    fn pin(self: *JournalSlot) bool {
        var users = self.users.load(.monotonic);
        while (users < slot_writer - 1) {
            users = self.users.cmpxchgWeak(users, users + 1, .acquire, .monotonic) orelse return true;
        }
        return false;
    }
    fn unpin(self: *JournalSlot) void {
        const before = self.users.fetchSub(1, .release);
        std.debug.assert(before > 0 and before < slot_writer);
    }
    fn read(self: *JournalSlot, seq: u64) ?Entry {
        if (!self.pin()) return null;
        defer self.unpin();
        if (self.sequence != seq) return null;
        return self.entry;
    }
};

const Ring = struct {
    allocator: Allocator,
    clock: p.Clock,
    slots: []JournalSlot,
    refs: Atomic(usize) = .init(1),
    finalized: common.AtomicU64 = .init(0),
    offered: common.AtomicU64 = .init(0),

    fn init(a: Allocator, clock: p.Clock, capacity: usize) !*Ring {
        const self = try a.create(Ring);
        errdefer a.destroy(self);
        const slots = try a.alloc(JournalSlot, @max(1, capacity));
        for (slots) |*slot_ptr| slot_ptr.* = .{};
        self.* = .{ .allocator = a, .slots = slots, .clock = clock };
        return self;
    }
    fn retain(self: *Ring) *Ring {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }
    fn release(self: *Ring) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            const a = self.allocator;
            a.free(self.slots);
            a.destroy(self);
        }
    }
    fn slot(self: *Ring, seq: u64) *JournalSlot {
        return &self.slots[@intCast(seq % self.slots.len)];
    }
};

const Pending = struct { sequence: u64, entry: Entry };
const Publisher = struct {
    ring: *Ring,
    next_sequence: u64 = 0,
    pending: std.Deque(Pending),
    dropped_after_pending: u64 = 0,

    fn init(a: Allocator, clock: p.Clock, capacity: usize, pending_capacity: usize) !Publisher {
        const ring = try Ring.init(a, clock, capacity);
        errdefer ring.release();
        return .{ .ring = ring, .pending = try .initCapacity(a, pending_capacity) };
    }
    fn deinit(self: *Publisher) void {
        self.flushPending();
        // No future publication can retry a collision after teardown.
        self.ring.finalized.store(self.next_sequence, .release);
        self.pending.deinit(self.ring.allocator);
        self.ring.release();
        self.* = undefined;
    }
    fn publish(self: *Publisher, entries: []const Entry) void {
        for (entries) |entry| {
            self.flushPending();
            const seq = self.next_sequence;
            self.next_sequence += 1;
            self.ring.offered.store(self.next_sequence, .release);
            if (self.pending.len == 0 and self.dropped_after_pending == 0 and self.ring.slot(seq).tryPublish(seq, entry)) {
                self.ring.finalized.store(self.next_sequence, .release);
            } else if (self.dropped_after_pending == 0 and self.pending.len < self.pending.buffer.len) {
                self.pending.pushBackAssumeCapacity(.{ .sequence = seq, .entry = entry });
            } else {
                self.dropped_after_pending += 1;
            }
        }
        self.flushPending();
    }
    fn flushPending(self: *Publisher) void {
        while (self.pending.front()) |item| {
            if (!self.ring.slot(item.sequence).tryPublish(item.sequence, item.entry)) return;
            _ = self.pending.popFront();
            self.ring.finalized.store(item.sequence + 1, .release);
        }
        if (self.dropped_after_pending != 0) {
            self.ring.finalized.store(self.next_sequence, .release);
            self.dropped_after_pending = 0;
        }
    }
};

pub const DrainedEntries = struct {
    entries: []Entry = &.{},
    lost: u64 = 0,

    pub fn deinit(self: *DrainedEntries, a: Allocator) void {
        a.free(self.entries);
        self.* = undefined;
    }
};

pub const ForegroundJournalCollector = struct {
    cursor: u64,
    ring: *Ring,

    pub fn deinit(self: *ForegroundJournalCollector) void {
        self.ring.release();
        self.* = undefined;
    }
    /// Loss markers retain their positions between observed entries. A
    /// failed allocation never commits the cursor.
    pub fn collectUnseen(self: *ForegroundJournalCollector, a: Allocator) !DrainedEntries {
        const end = self.ring.finalized.load(.acquire);
        if (self.cursor >= end) return .{};
        var seq = @max(self.cursor, end -| self.ring.slots.len);
        var lost = seq - self.cursor;
        var entries: std.ArrayList(Entry) = .empty;
        errdefer entries.deinit(a);
        try entries.ensureTotalCapacityPrecise(a, @as(usize, @intCast(end - seq)) + @as(usize, @intFromBool(lost != 0)));
        if (lost != 0) entries.appendAssumeCapacity(.{ .discontinuity = .{ .lost = lost } });
        while (seq < end) : (seq += 1) {
            if (self.ring.slot(seq).read(seq)) |entry| {
                entries.appendAssumeCapacity(entry);
            } else {
                lost += 1;
                if (entries.items.len != 0 and entries.items[entries.items.len - 1] == .discontinuity) {
                    entries.items[entries.items.len - 1].discontinuity.lost += 1;
                } else entries.appendAssumeCapacity(.{ .discontinuity = .{ .lost = 1 } });
            }
        }
        const owned = try entries.toOwnedSlice(a);
        self.cursor = end;
        return .{ .entries = owned, .lost = lost };
    }
};

/// Shared with the platform scheduler. The foreground thread must outlive
/// dispatchers using its counter, including any queued wakeups.
pub const ForegroundRunnableCounter = struct {
    count: Atomic(usize) = .init(0),

    pub fn queued(self: *ForegroundRunnableCounter) void {
        _ = self.count.fetchAdd(1, .release);
    }
    pub fn finished(self: *ForegroundRunnableCounter) void {
        var n = self.count.load(.acquire);
        while (n != 0) n = self.count.cmpxchgWeak(n, n - 1, .acq_rel, .acquire) orelse return;
    }
    pub fn hasRunnables(self: *const ForegroundRunnableCounter) bool {
        return self.count.load(.acquire) > 0;
    }
};
threadlocal var runnables: ForegroundRunnableCounter = .{};
threadlocal var installed: ?*Writer = null;
pub fn foregroundRunnableCounter() *ForegroundRunnableCounter {
    return &runnables;
}

const WindowState = struct {
    visibility: WindowVisibility,
    dirty_at: ?Instant = null,
    visibility_changed_at: ?Instant = null,
};

const Writer = struct {
    publisher: Publisher,
    previous: ?*Writer,
    installations: usize = 1,
    turn_depth: usize = 0,
    windows: std.AutoHashMapUnmanaged(WindowId, WindowState) = .empty,
    power: PowerState = .awake,
    power_changed_at: ?Instant = null,
    suspended_time: ?Duration,
    retained_since_boundary: bool = false,
    small_polls: ?SmallPollFlush = null,

    fn clock(self: *Writer) p.Clock {
        return self.publisher.ring.clock;
    }
    fn allocator(self: *Writer) Allocator {
        return self.publisher.ring.allocator;
    }
    fn endTurn(self: *Writer, at: Instant) void {
        if (self.turn_depth == 0) {
            std.debug.assert(false); // Every end must have a matching begin.
            return;
        }
        self.turn_depth -= 1;
        if (self.turn_depth > 0 or runnables.hasRunnables() or self.hasPending(at)) return;
        if (!self.retained_since_boundary) {
            // Sporadic wakeups consisting solely of small polls must not
            // accumulate across true idle periods or flood the ring.
            self.small_polls = null;
            return;
        }
        self.recordEntry(.{ .boundary = .{ .idle = .{ .ended_at = at } } });
    }
    fn hasPending(self: *Writer, at: Instant) bool {
        var iter = self.windows.valueIterator();
        var any = false;
        while (iter.next()) |window| {
            if (window.dirty_at) |dirty| {
                if (common.elapsed(dirty, at).nanoseconds >= FRAME_DEADLINE.nanoseconds) {
                    window.dirty_at = null;
                } else any = true;
            }
        }
        return self.power == .awake and any;
    }
    fn interrupt(self: *Writer, at: Instant) void {
        self.recordEntry(.{ .boundary = .{ .power_transition = .{ .ended_at = at } } });
        self.power_changed_at = at;
        var iter = self.windows.valueIterator();
        while (iter.next()) |window| window.dirty_at = null;
    }
    fn detectSuspend(self: *Writer, at: Instant) void {
        const suspended = self.clock().suspendedTime() orelse return;
        const old = self.suspended_time;
        self.suspended_time = suspended;
        if (old) |previous| {
            if (suspended.nanoseconds -| previous.nanoseconds >= MIN_DETECTED_SUSPEND.nanoseconds) self.interrupt(at);
        }
    }
    fn interrupted(self: *const Writer, start: Instant) bool {
        if (self.power == .suspended) return true;
        return if (self.power_changed_at) |at| start.nanoseconds <= at.nanoseconds else false;
    }
    fn fold(self: *Writer, timing: p.TaskTiming) void {
        const flush: SmallPollFlush = .{
            .since = timing.start,
            .until = timing.end,
            .summary = .{ .count = 1, .total = timing.pollDuration() },
        };
        if (self.small_polls) |*pending| pending.merge(flush) else self.small_polls = flush;
    }
    fn recordEvent(self: *Writer, event: ForegroundEvent) void {
        self.retained_since_boundary = true;
        self.recordEntry(.{ .event = event });
    }
    fn recordEntry(self: *Writer, entry: Entry) void {
        if (self.small_polls) |flush| {
            self.small_polls = null;
            self.publisher.publish(&.{ .{ .event = .{ .small_polls = flush } }, entry });
        } else self.publisher.publish(&.{entry});
        if (entry == .boundary) self.retained_since_boundary = false;
    }
    fn windowFor(self: *Writer, id: WindowId, visibility: WindowVisibility) !*WindowState {
        const result = try self.windows.getOrPut(self.allocator(), id);
        if (!result.found_existing) result.value_ptr.* = .{ .visibility = visibility };
        return result.value_ptr;
    }
};

pub const ForegroundJournal = struct {
    ring: *Ring,
    installation: ?*Writer = null,

    /// A clone retains only the stream and clock. It can be sent to a
    /// background reader without extending the thread-local writer's life.
    pub fn clone(self: ForegroundJournal) ForegroundJournal {
        return .{ .ring = self.ring.retain() };
    }
    pub fn deinit(self: *ForegroundJournal) void {
        if (self.installation) |writer| {
            std.debug.assert(installed == writer);
            writer.installations -= 1;
            if (writer.installations == 0) {
                installed = writer.previous;
                const a = writer.allocator();
                writer.windows.deinit(a);
                writer.publisher.deinit();
                a.destroy(writer);
            }
        }
        self.ring.release();
        self.* = undefined;
    }
    pub fn clock(self: ForegroundJournal) p.Clock {
        return self.ring.clock;
    }
    pub fn collector(self: ForegroundJournal) ForegroundJournalCollector {
        return .{ .ring = self.ring.retain(), .cursor = self.ring.offered.load(.acquire) };
    }
};

/// Share one writer and the first app's clock on this foreground thread.
pub fn installForegroundJournal(a: Allocator, clock: p.Clock) !ForegroundJournal {
    if (installed) |writer| {
        writer.installations += 1;
        return .{ .ring = writer.publisher.ring.retain(), .installation = writer };
    }
    return installIsolated(a, clock, MAX_JOURNAL_ENTRIES, MAX_PENDING_JOURNAL_ENTRIES);
}
/// A scoped replacement for tests or independent app contexts. Deinitialize
/// in reverse installation order to restore the previous writer exactly.
pub fn installIsolated(a: Allocator, clock: p.Clock, capacity: usize, pending_capacity: usize) !ForegroundJournal {
    const writer = try a.create(Writer);
    errdefer a.destroy(writer);
    writer.* = .{
        .publisher = try .init(a, clock, capacity, pending_capacity),
        .previous = installed,
        .suspended_time = clock.suspendedTime(),
    };
    installed = writer;
    return .{ .ring = writer.publisher.ring.retain(), .installation = writer };
}

/// Adapter contract: subscribe sleep and wake callbacks with the foreground
/// app context. Wake schedules visibility refresh after leaving the callback,
/// so missed native visibility changes and dirty frames are re-evaluated.
pub fn observePower(app: anytype) !void {
    const Adapter = struct {
        fn sleep(_: @TypeOf(app)) void {
            recordPowerTransition(.suspended);
        }
        fn wake(cx: @TypeOf(app)) void {
            recordPowerTransition(.awake);
            cx.scheduleVisibilityRefresh();
        }
    };
    try app.onSystemSleep(Adapter.sleep);
    try app.onSystemWake(Adapter.wake);
}
pub fn recordPowerTransition(state: PowerState) void {
    const writer = installed orelse return;
    if (writer.power == state) return;
    const at = writer.clock().now();
    writer.power = state;
    writer.suspended_time = writer.clock().suspendedTime();
    writer.interrupt(at);
}
pub fn powerInterruptedSince(start: Instant) bool {
    const writer = installed orelse return false;
    writer.detectSuspend(writer.clock().now());
    return writer.interrupted(start);
}
pub fn recordWindowVisibility(id: WindowId, visibility: WindowVisibility) !void {
    const writer = installed orelse return;
    const window = try writer.windowFor(id, visibility);
    if (window.visibility != visibility) {
        window.visibility = visibility;
        window.visibility_changed_at = writer.clock().now();
        window.dirty_at = null;
    }
}
pub fn frameSampleIsValid(id: WindowId, start: Instant) bool {
    const writer = installed orelse return true;
    if (powerInterruptedSince(start)) return false;
    const window = writer.windows.get(id) orelse return true;
    if (window.visibility != .visible) return false;
    return if (window.visibility_changed_at) |at| start.nanoseconds > at.nanoseconds else true;
}
pub const ForegroundTurnGuard = struct {
    active: bool,
    pub fn deinit(self: *ForegroundTurnGuard) void {
        if (self.active) endForegroundTurn();
        self.active = false;
    }
};
pub fn foregroundTurn() ForegroundTurnGuard {
    beginForegroundTurn();
    return .{ .active = installed != null };
}
pub fn beginForegroundTurn() void {
    const writer = installed orelse return;
    writer.detectSuspend(writer.clock().now());
    writer.turn_depth += 1;
}
pub fn endForegroundTurn() void {
    const writer = installed orelse return;
    writer.endTurn(writer.clock().now());
}
pub fn recordTaskPoll(timing: p.TaskTiming) void {
    runnables.finished();
    const writer = installed orelse return;
    defer writer.endTurn(timing.end);
    writer.detectSuspend(timing.end);
    if (writer.interrupted(timing.start)) return;
    if (timing.pollDuration().nanoseconds >= TASK_POLL_FLOOR.nanoseconds) {
        writer.recordEvent(.{ .task_poll = timing });
    } else writer.fold(timing);
}
pub fn recordAction(timing: p.ActionTiming) void {
    if (installed) |writer| writer.recordEvent(.{ .action = timing });
}
pub fn recordInput(timing: InputTiming) void {
    if (installed) |writer| writer.recordEvent(.{ .input = timing });
}
pub fn recordView(timing: p.ViewTiming) void {
    if (installed) |writer| writer.recordEvent(.{ .view = timing });
}
pub fn recordDraw(timing: p.FrameTiming) void {
    if (installed) |writer| writer.recordEvent(.{ .draw = timing });
}
pub fn recordPresent(timing: p.PresentTiming, frame: ?p.FrameTiming) void {
    const writer = installed orelse return;
    if (writer.windows.getPtr(timing.window_id)) |window| window.dirty_at = null;
    if (writer.interrupted(timing.present_start)) return;
    if (frame) |f| {
        writer.recordEntry(.{ .boundary = .{ .presented = .{ .frame = f, .presentation = timing } } });
    } else writer.recordEvent(.{ .present = timing });
}

// Point markers must not flush folded-only polls, which may be discarded
// by the next idle check.
pub fn recordPlatformSignal(signal: PlatformSignal) void {
    if (installed) |writer| writer.publisher.publish(&.{.{ .platform_signal = signal }});
}
pub fn recordReentrantFrameSkipped(id: WindowId, at: Instant) void {
    if (installed) |writer| writer.publisher.publish(&.{.{ .reentrant_frame_skipped = .{ .window_id = id, .at = at } }});
}
pub fn recordPresentationDeferred(id: WindowId, at: Instant) void {
    if (installed) |writer| writer.publisher.publish(&.{.{ .presentation_deferred = .{ .window_id = id, .at = at } }});
}
pub fn recordFrameSkipped(id: WindowId, at: Instant, reason: FrameSkipReason) void {
    const writer = installed orelse return;
    if (writer.retained_since_boundary)
        writer.recordEntry(.{ .boundary = .{ .frame_skipped = .{ .window_id = id, .at = at, .reason = reason } } });
}
pub fn recordFramePending(id: WindowId, dirty_at: Instant) !void {
    const writer = installed orelse return;
    const window = try writer.windowFor(id, .visible);
    if (writer.power == .suspended or window.visibility != .visible) return;
    if (window.dirty_at) |old| {
        if (common.elapsed(old, dirty_at).nanoseconds < FRAME_DEADLINE.nanoseconds) return;
    }
    window.dirty_at = dirty_at;
    writer.recordEntry(.{ .frame_state = .{ .pending = .{ .window_id = id, .dirty_at = dirty_at } } });
}
pub fn recordWindowClosed(id: WindowId) void {
    const writer = installed orelse return;
    _ = writer.windows.remove(id);
    writer.recordEntry(.{ .frame_state = .{ .closed = .{ .window_id = id, .at = writer.clock().now() } } });
}

/// Pure grouping by explicit boundaries. No timer or draw implies a seal.
/// Completed snapshots own their event and summary slices. Release the
/// returned batch with profiler.deinitSlice using this sealer's allocator.
pub const IntervalSealer = struct {
    allocator: Allocator,
    interval_start: Instant,
    events: std.ArrayList(ForegroundEvent) = .empty,
    small_polls: std.ArrayList(SmallPollFlush) = .empty,
    dropped_events: u64 = 0,
    journal_discontinuous: bool = false,

    pub fn init(a: Allocator, start: Instant) IntervalSealer {
        return .{ .allocator = a, .interval_start = start };
    }
    pub fn deinit(self: *IntervalSealer) void {
        self.events.deinit(self.allocator);
        self.small_polls.deinit(self.allocator);
        self.* = undefined;
    }
    pub fn noteLost(self: *IntervalSealer, lost: u64) void {
        self.dropped_events +|= lost;
        self.journal_discontinuous = self.journal_discontinuous or lost != 0;
    }
    fn isEmpty(self: *const IntervalSealer) bool {
        return self.events.items.len == 0 and self.small_polls.items.len == 0 and self.dropped_events == 0 and !self.journal_discontinuous;
    }
    fn pushEvent(self: *IntervalSealer, event: ForegroundEvent) !void {
        if (self.isEmpty()) self.interval_start = common.later(self.interval_start, event.startTime());
        if (event == .small_polls) {
            if (self.small_polls.items.len >= MAX_INTERVAL_EVENTS) {
                self.small_polls.items[MAX_INTERVAL_EVENTS - 1].merge(event.small_polls);
            } else try self.small_polls.append(self.allocator, event.small_polls);
        } else if (self.events.items.len >= MAX_INTERVAL_EVENTS) {
            self.dropped_events +|= 1;
        } else try self.events.append(self.allocator, event);
    }
    fn seal(self: *IntervalSealer, boundary: IntervalBoundary) !FrameSnapshot {
        const a = self.allocator;
        const events = try self.events.toOwnedSlice(a);
        errdefer self.events = .fromOwnedSlice(events);
        const snapshot: FrameSnapshot = .{
            .interval_start = self.interval_start,
            .boundary = boundary,
            .events = events,
            .small_polls = try self.small_polls.toOwnedSlice(a),
            .dropped_events = self.dropped_events,
            .journal_discontinuous = self.journal_discontinuous,
        };
        self.* = .init(a, boundary.endTime());
        return snapshot;
    }
    pub fn pushEntries(self: *IntervalSealer, entries: []const Entry) ![]FrameSnapshot {
        const a = self.allocator;
        var results: std.ArrayList(FrameSnapshot) = .empty;
        // Appends only alter the original prefix when folding at the cap.
        // Recover that prefix from the first seal on allocation failure.
        const previous = self.*;
        const last = self.small_polls.getLastOrNull();
        errdefer {
            if (results.items.len > 0) {
                self.deinit();
                self.events = .fromOwnedSlice(@constCast(results.items[0].events));
                self.small_polls = .fromOwnedSlice(@constCast(results.items[0].small_polls));
                for (results.items[1..]) |*snapshot| snapshot.deinit(a);
            }
            results.deinit(a);
            self.allocator = a;
            self.interval_start = previous.interval_start;
            self.dropped_events = previous.dropped_events;
            self.journal_discontinuous = previous.journal_discontinuous;
            self.events.items.len = previous.events.items.len;
            self.small_polls.items.len = previous.small_polls.items.len;
            if (last) |flush| self.small_polls.items[self.small_polls.items.len - 1] = flush;
        }
        for (entries) |entry| switch (entry) {
            .event => |event| try self.pushEvent(event),
            .boundary => |boundary| {
                if (boundary == .presented) try self.pushEvent(.{ .present = boundary.presented.presentation });
                if (self.isEmpty()) {
                    self.interval_start = common.later(self.interval_start, boundary.endTime());
                } else {
                    try results.ensureUnusedCapacity(a, 1);
                    results.appendAssumeCapacity(try self.seal(boundary));
                }
            },
            .discontinuity => |gap| self.noteLost(gap.lost),
            .frame_state, .platform_signal, .reentrant_frame_skipped, .presentation_deferred => {},
        };
        return results.toOwnedSlice(a);
    }
};

fn testAt(us: i64) Instant {
    return Instant.zero.addDuration(.fromMicroseconds(us));
}
fn pollFor(clock: *common.TestClock, us: i64) void {
    beginForegroundTurn();
    var timing = p.TaskTiming.placeholderAt(clock.now());
    clock.advance(.fromMicroseconds(us));
    timing.end = clock.now();
    recordTaskPoll(timing);
}
fn input(start: i64, end: i64) Entry {
    return .{ .event = .{ .input = .{ .kind = "key_up", .start = testAt(start), .end = testAt(end), .caused_invalidation = false } } };
}
fn idle(us: i64) Entry {
    return .{ .boundary = .{ .idle = .{ .ended_at = testAt(us) } } };
}
fn samplePresent(id: WindowId, end: Instant) p.PresentTiming {
    return .{ .window_id = id, .present_start = end.subDuration(.fromMicroseconds(1)), .present_end = end };
}

test "independent collectors, forced pin collisions, backlog overflow and exact discontinuity position" {
    const a = testing.allocator;
    var clock: common.TestClock = .{};
    var stream = try installIsolated(a, clock.clock(), 8, 2);
    defer stream.deinit();
    var early = stream.collector();
    defer early.deinit();
    const publisher = &installed.?.publisher;
    const slot = stream.ring.slot(1);
    try testing.expect(slot.pin());
    publisher.publish(&.{ idle(0), idle(1), idle(2) });
    var late = stream.collector();
    defer late.deinit();
    publisher.publish(&.{ idle(3), idle(4) });
    try testing.expectEqual(1, stream.ring.finalized.load(.acquire));
    try testing.expectEqual(5, stream.ring.offered.load(.acquire));
    var before = try late.collectUnseen(a);
    defer before.deinit(a);
    try testing.expectEqual(0, before.entries.len);
    slot.unpin();
    publisher.publish(&.{idle(5)});
    var all = try early.collectUnseen(a);
    defer all.deinit(a);
    try testing.expectEqual(2, all.lost);
    try testing.expectEqual(5, all.entries.len);
    try testing.expectEqual(2, all.entries[3].discontinuity.lost);
    try testing.expectEqual(testAt(5), all.entries[4].boundary.endTime());
    var recent = try late.collectUnseen(a);
    defer recent.deinit(a);
    try testing.expectEqual(2, recent.entries.len);
    try testing.expectEqual(2, recent.entries[0].discontinuity.lost);
    for (6..18) |i| publisher.publish(&.{idle(@intCast(i))});
    var wrapped = try late.collectUnseen(a);
    defer wrapped.deinit(a);
    try testing.expectEqual(4, wrapped.lost);
    try testing.expectEqual(4, wrapped.entries[0].discontinuity.lost);
    try testing.expectEqual(testAt(10), wrapped.entries[1].boundary.endTime());
    try testing.expectEqual(testAt(17), wrapped.entries[8].boundary.endTime());
}

test "nested turns and immediate runnables gate idle, folded-only work is discarded" {
    const a = testing.allocator;
    var clock: common.TestClock = .{};
    var stream = try installIsolated(a, clock.clock(), 64, 4);
    defer stream.deinit();
    var reader = stream.collector();
    defer reader.deinit();
    for (0..40) |_| pollFor(&clock, 99);
    var outer = foregroundTurn();
    pollFor(&clock, 30);
    recordPlatformSignal(.{ .window_id = 1, .signal_at = .zero, .handled_at = clock.now() });
    recordFrameSkipped(1, clock.now(), .no_render_needed);
    recordReentrantFrameSkipped(1, clock.now());
    recordPresentationDeferred(1, clock.now());
    try testing.expectEqual(3, stream.ring.offered.load(.acquire));
    pollFor(&clock, 50);
    pollFor(&clock, 100);
    foregroundRunnableCounter().queued();
    foregroundRunnableCounter().queued();
    outer.deinit();
    pollFor(&clock, 160);
    try testing.expectEqual(6, stream.ring.offered.load(.acquire));
    pollFor(&clock, 20);
    var batch = try reader.collectUnseen(a);
    defer batch.deinit(a);
    try testing.expectEqual(8, batch.entries.len);
    try testing.expect(batch.entries[0] == .platform_signal);
    try testing.expect(batch.entries[1] == .reentrant_frame_skipped);
    try testing.expect(batch.entries[2] == .presentation_deferred);
    const summary = batch.entries[3].event.small_polls;
    try testing.expectEqual(2, summary.summary.count);
    try testing.expectEqual(80, summary.summary.total.toMicroseconds());
    try testing.expectEqual(100, batch.entries[4].event.task_poll.pollDuration().toMicroseconds());
    try testing.expectEqual(20, batch.entries[6].event.small_polls.summary.total.toMicroseconds());
    try testing.expect(batch.entries[7].boundary == .idle);
}

test "per-window pending generations, skip versus present, closure and exact deadline" {
    const a = testing.allocator;
    var clock: common.TestClock = .{};
    var stream = try installIsolated(a, clock.clock(), 64, 4);
    defer stream.deinit();
    var reader = stream.collector();
    defer reader.deinit();
    try recordFramePending(1, .zero);
    try recordFramePending(1, testAt(1));
    try recordFramePending(2, .zero);
    pollFor(&clock, 300);
    recordFrameSkipped(1, clock.now(), .thermal_frame_rate_limit);
    pollFor(&clock, 201);
    recordPresent(samplePresent(1, clock.now()), null);
    pollFor(&clock, 110);
    recordWindowClosed(2);
    pollFor(&clock, 115);
    var first = try reader.collectUnseen(a);
    defer first.deinit(a);
    try testing.expectEqual(10, first.entries.len);
    try testing.expectEqual(FrameSkipReason.thermal_frame_rate_limit, first.entries[3].boundary.frame_skipped.reason);
    try testing.expect(first.entries[5].event == .present);
    try testing.expectEqual(2, first.entries[7].frame_state.closed.window_id);
    try testing.expect(first.entries[9].boundary == .idle);
    const dirty = clock.now();
    try recordFramePending(1, dirty);
    pollFor(&clock, 999_900);
    pollFor(&clock, 100);
    var deadline = try reader.collectUnseen(a);
    defer deadline.deinit(a);
    try testing.expectEqual(4, deadline.entries.len);
    try testing.expectEqual(dirty.addDuration(FRAME_DEADLINE), deadline.entries[3].boundary.idle.ended_at);
    try recordFramePending(1, clock.now());
    clock.advance(.fromSeconds(2));
    const frame: p.FrameTiming = .{ .window_id = 1, .draw_start = dirty, .draw_end = clock.now(), .dirty_at = dirty };
    recordDraw(frame);
    recordPresent(samplePresent(1, clock.now()), frame);
    var late = try reader.collectUnseen(a);
    defer late.deinit(a);
    try testing.expectEqual(3, late.entries.len);
    try testing.expectEqual(dirty, late.entries[2].boundary.dirtyAt().?);
}

test "suspend clock filters jitter, drops in-flight work and deduplicates power notifications" {
    const a = testing.allocator;
    var clock: common.TestClock = .{};
    var stream = try installIsolated(a, clock.clock(), 64, 0);
    defer stream.deinit();
    var reader = stream.collector();
    defer reader.deinit();
    try recordFramePending(1, .zero);
    clock.suspended = .fromMilliseconds(49);
    pollFor(&clock, 30);
    beginForegroundTurn();
    var timing = p.TaskTiming.placeholderAt(clock.now());
    clock.advance(.fromSeconds(2));
    clock.suspended = .fromMilliseconds(99);
    timing.end = clock.now();
    recordTaskPoll(timing);
    try testing.expect(!frameSampleIsValid(1, clock.now()));
    try testing.expect(!installed.?.hasPending(clock.now()));
    clock.advance(.fromMicroseconds(1));
    try testing.expect(frameSampleIsValid(1, clock.now()));
    clock.suspended = .fromSeconds(300);
    recordPowerTransition(.suspended);
    recordPowerTransition(.suspended);
    pollFor(&clock, 1000);
    try recordFramePending(1, clock.now());
    recordPowerTransition(.awake);
    clock.advance(.fromMicroseconds(1));
    pollFor(&clock, 100);
    var batch = try reader.collectUnseen(a);
    defer batch.deinit(a);
    try testing.expectEqual(7, batch.entries.len);
    try testing.expectEqual(1, batch.entries[1].event.small_polls.summary.count);
    for (batch.entries[2..5]) |entry| try testing.expect(entry.boundary == .power_transition);
    try testing.expectEqual(100, batch.entries[5].event.duration().toMicroseconds());
    try testing.expect(batch.entries[6].boundary == .idle);
    const system = p.systemClock(testing.io);
    if (@import("builtin").os.tag == .macos) try testing.expect(system.suspendedTime() != null);
}

test "installations share the first clock, scoped overrides restore it and readers survive teardown" {
    const a = testing.allocator;
    var first: common.TestClock = .{ .time = testAt(1) };
    var second: common.TestClock = .{ .time = testAt(2) };
    var app = try installForegroundJournal(a, first.clock());
    var other = try installForegroundJournal(a, second.clock());
    var reader = app.collector();
    defer reader.deinit();
    var shared = app.clone();
    defer shared.deinit();
    app.deinit();
    try testing.expectEqual(first.now(), other.clock().now());
    {
        var nested = try installIsolated(a, second.clock(), 0, 0);
        defer nested.deinit();
        recordWindowClosed(3);
        try testing.expectEqual(1, nested.ring.slots.len);
    }
    recordWindowClosed(4);
    other.deinit();
    try testing.expect(installed == null);
    recordWindowClosed(5);
    var batch = try reader.collectUnseen(a);
    defer batch.deinit(a);
    try testing.expectEqual(1, batch.entries.len);
    try testing.expectEqual(4, batch.entries[0].frame_state.closed.window_id);
    try testing.expectEqual(first.now(), batch.entries[0].frame_state.closed.at);
}

test "power observer schedules native visibility refresh on wake" {
    const App = struct {
        sleep: *const fn (*@This()) void = undefined,
        wake: *const fn (*@This()) void = undefined,
        refreshed: bool = false,
        pub fn onSystemSleep(self: *@This(), callback: *const fn (*@This()) void) !void {
            self.sleep = callback;
        }
        pub fn onSystemWake(self: *@This(), callback: *const fn (*@This()) void) !void {
            self.wake = callback;
        }
        pub fn scheduleVisibilityRefresh(self: *@This()) void {
            self.refreshed = true;
        }
    };
    var app: App = .{};
    var clock: common.TestClock = .{};
    var stream = try installIsolated(testing.allocator, clock.clock(), 8, 1);
    defer stream.deinit();
    try observePower(&app);
    app.sleep(&app);
    try testing.expectEqual(PowerState.suspended, installed.?.power);
    app.wake(&app);
    try testing.expect(app.refreshed and installed.?.power == .awake);
}

test "sealer drops only over-cap events, merges excess folded spans and accounts for gaps exactly once" {
    const a = testing.allocator;
    var sealer = IntervalSealer.init(a, .zero);
    defer sealer.deinit();
    sealer.noteLost(3);
    for (0..MAX_INTERVAL_EVENTS + 2) |i| {
        const t: i64 = @intCast(i);
        try sealer.pushEvent(input(t, t + 1).event);
        try sealer.pushEvent(.{ .small_polls = .{ .since = testAt(t), .until = testAt(t + 1), .summary = .{ .count = 1, .total = .fromMicroseconds(1) } } });
    }
    const snapshots = try sealer.pushEntries(&.{ idle(20_000), idle(20_001), input(21_000, 22_000), idle(23_000), .{ .discontinuity = .{ .lost = 2 } }, idle(24_000) });
    defer p.deinitSlice(a, snapshots);
    try testing.expectEqual(3, snapshots.len);
    try testing.expectEqual(5, snapshots[0].dropped_events);
    try testing.expect(snapshots[0].journal_discontinuous);
    try testing.expectEqual(MAX_INTERVAL_EVENTS, snapshots[0].events.len);
    try testing.expectEqual(MAX_INTERVAL_EVENTS, snapshots[0].small_polls.len);
    try testing.expectEqual(MAX_INTERVAL_EVENTS + 2, snapshots[0].smallPollSummary().count);
    try testing.expectEqual(3, snapshots[0].small_polls[MAX_INTERVAL_EVENTS - 1].summary.count);
    try testing.expectEqual(testAt(21_000), snapshots[1].interval_start);
    try testing.expectEqual(0, snapshots[1].dropped_events);
    try testing.expect(!snapshots[1].journal_discontinuous);
    try testing.expectEqual(0, snapshots[2].events.len);
    try testing.expectEqual(2, snapshots[2].dropped_events);
}

test "random occupancy matches discrete union with clipped, unordered, nested and reversed spans" {
    const a = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xc0111de);
    const random = prng.random();
    var storage: [32]ForegroundEvent = undefined;
    for (0..500) |_| {
        var occupied: [96]bool = @splat(false);
        const events = storage[0..random.uintAtMost(usize, storage.len)];
        for (events) |*event| {
            const from = random.uintAtMost(u8, 96);
            const to = random.uintAtMost(u8, 96);
            event.* = input(from, to).event;
            if (from < to) @memset(occupied[from..to], true);
        }
        const left = random.uintAtMost(u8, 95);
        const right = random.intRangeAtMost(u8, left, 96);
        var expected: i64 = 0;
        for (occupied[left..right]) |busy| expected += @intFromBool(busy);
        const snapshot: FrameSnapshot = .{ .interval_start = testAt(left), .boundary = idle(right).boundary, .events = events };
        try testing.expectEqual(expected, (try snapshot.occupancy(a)).toMicroseconds());
        const ratio: f64 = if (right == left) 1 else @as(f64, @floatFromInt(expected)) / @as(f64, @floatFromInt(right - left));
        try testing.expectApproxEqAbs(ratio, try snapshot.busyFraction(a), 1e-12);
    }
    const folded: FrameSnapshot = .{
        .interval_start = .zero,
        .boundary = idle(10).boundary,
        .small_polls = &.{
            .{ .since = .zero, .until = testAt(20), .summary = .{ .count = 2, .total = .fromMicroseconds(8) } },
            .{ .since = testAt(10), .until = testAt(10), .summary = .{ .count = 1, .total = .fromMicroseconds(2) } },
        },
    };
    try testing.expectEqual(6, (try folded.occupancy(a)).toMicroseconds());
    try testing.expectEqual(2, (try folded.occupancyWithin(a, testAt(10), testAt(10))).toMicroseconds());
    try testing.expectEqual(0, (try folded.occupancyWithin(a, testAt(21), testAt(22))).toMicroseconds());
}

fn verifySequence(reader: *ForegroundJournalCollector) !void {
    const a = testing.allocator;
    var expected = reader.cursor;
    var batch = try reader.collectUnseen(a);
    defer batch.deinit(a);
    var lost: u64 = 0;
    for (batch.entries) |entry| {
        if (entry == .discontinuity) {
            lost += entry.discontinuity.lost;
            expected += entry.discontinuity.lost;
        } else {
            try testing.expectEqual(testAt(@intCast(expected)), entry.boundary.idle.ended_at);
            expected += 1;
        }
    }
    try testing.expectEqual(batch.lost, lost);
    try testing.expectEqual(reader.cursor, expected);
}

test "random wrap, pinned slots and staggered collectors preserve each logical position" {
    const a = testing.allocator;
    var clock: common.TestClock = .{};
    var prng = std.Random.DefaultPrng.init(0x97c241);
    const random = prng.random();
    for (1..9) |capacity| {
        for (0..5) |pending| {
            var stream = try installIsolated(a, clock.clock(), capacity, pending);
            defer stream.deinit();
            const pubr = &installed.?.publisher;
            var readers = [_]ForegroundJournalCollector{ stream.collector(), stream.collector(), stream.collector() };
            defer for (&readers) |*r| r.deinit();
            var pins: [8]bool = @splat(false);
            for (0..256) |_| {
                const i = random.uintLessThan(usize, capacity);
                const r = &readers[random.uintLessThan(usize, readers.len)];
                switch (random.uintLessThan(u8, 10)) {
                    0, 1 => {
                        if (pins[i]) stream.ring.slots[i].unpin() else try testing.expect(stream.ring.slots[i].pin());
                        pins[i] = !pins[i];
                    },
                    2, 3 => try verifySequence(r),
                    4 => {
                        r.deinit();
                        r.* = stream.collector();
                        try testing.expectEqual(pubr.next_sequence, r.cursor);
                    },
                    else => pubr.publish(&.{idle(@intCast(pubr.next_sequence))}),
                }
                try testing.expectEqual(pubr.next_sequence, stream.ring.offered.load(.acquire));
                try testing.expectEqual(pubr.next_sequence, stream.ring.finalized.load(.acquire) + pubr.pending.len + pubr.dropped_after_pending);
                try testing.expect(pubr.pending.len <= pending);
            }
            for (pins[0..capacity], 0..) |pin, i| {
                if (pin) stream.ring.slots[i].unpin();
            }
            pubr.flushPending();
            for (&readers) |*r| {
                try verifySequence(r);
                try testing.expectEqual(pubr.next_sequence, r.cursor);
            }
        }
    }
}

test "two concurrent readers observe ordered events or explicit gaps during wrap" {
    var clock: common.TestClock = .{};
    var stream = try installIsolated(testing.allocator, clock.clock(), 32, 8);
    const Context = struct {
        reader: ForegroundJournalCollector,
        finished: Atomic(bool) = .init(false),
        ready: std.Io.Event = .unset,
        result: anyerror!void = {},
        fn run(self: *@This()) void {
            self.ready.set(testing.io);
            while (!self.finished.load(.acquire)) {
                verifySequence(&self.reader) catch |err| {
                    self.result = err;
                    return;
                };
                std.atomic.spinLoopHint();
            }
            self.result = verifySequence(&self.reader);
        }
    };
    var contexts = [_]Context{ .{ .reader = stream.collector() }, .{ .reader = stream.collector() } };
    defer for (&contexts) |*ctx| ctx.reader.deinit();
    var threads: [2]std.Thread = undefined;
    var count: usize = 0;
    {
        defer {
            stream.deinit();
            for (contexts[0..count]) |*ctx| ctx.finished.store(true, .release);
            for (threads[0..count]) |thread| thread.join();
        }
        for (&contexts, &threads) |*ctx, *thread| {
            thread.* = try std.Thread.spawn(.{}, Context.run, .{ctx});
            count += 1;
            ctx.ready.waitUncancelable(testing.io);
        }
        for (0..25_000) |i| installed.?.publisher.publish(&.{idle(@intCast(i))});
    }
    for (&contexts) |*ctx| {
        try ctx.result;
        try testing.expectEqual(25_000, ctx.reader.cursor);
    }
}

fn sealerAllocations(a: Allocator) !void {
    var sealer = IntervalSealer.init(a, .zero);
    defer sealer.deinit();
    const folded: Entry = .{ .event = .{ .small_polls = .{ .since = testAt(1), .until = testAt(5), .summary = .{ .count = 1, .total = .fromMicroseconds(4) } } } };
    const first = try sealer.pushEntries(&.{ folded, input(5, 10) });
    defer p.deinitSlice(a, first);
    sealer.noteLost(3);
    const result = sealer.pushEntries(&.{
        input(11, 20), idle(23), input(26, 30), idle(34), folded, idle(40), input(44, 47),
    }) catch |err| {
        try testing.expectEqual(1, sealer.events.items.len);
        try testing.expectEqual(1, sealer.small_polls.items.len);
        try testing.expectEqual(3, sealer.dropped_events);
        try testing.expectEqual(testAt(5), sealer.events.items[0].startTime());
        return err;
    };
    defer p.deinitSlice(a, result);
    try testing.expectEqual(3, result.len);
    try testing.expectEqual(1, sealer.events.items.len);
}
test "partial sealer batches roll back after every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, sealerAllocations, .{});
}

test "random batching never changes completion-order seals, metadata or folded work" {
    const a = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5ea1ac);
    const random = prng.random();
    var stream: [512]Entry = undefined;
    for (&stream, 0..) |*entry, i| {
        const end: i64 = @intCast(i * 10 + 10);
        const begin = end - random.uintAtMost(u8, 60);
        entry.* = switch (random.uintLessThan(u8, 12)) {
            0 => .{ .discontinuity = .{ .lost = random.uintAtMost(u8, 8) } },
            1 => .{ .frame_state = .{ .pending = .{ .window_id = 1, .dirty_at = testAt(end) } } },
            2 => .{ .platform_signal = .{ .window_id = 1, .signal_at = testAt(begin), .handled_at = testAt(end) } },
            3 => .{ .event = .{ .small_polls = .{ .since = testAt(begin), .until = testAt(end), .summary = .{ .count = 1, .total = .fromMicroseconds(end - begin) } } } },
            4 => idle(end),
            5 => .{ .boundary = .{ .frame_skipped = .{ .window_id = 1, .at = testAt(end), .reason = .low_power_frame_rate_limit } } },
            6 => .{ .boundary = .{ .presented = .{
                .frame = .{ .window_id = 1, .draw_start = testAt(begin), .draw_end = testAt(end - 1), .dirty_at = .zero },
                .presentation = samplePresent(1, testAt(end)),
            } } },
            else => input(begin, end),
        };
    }
    var all = IntervalSealer.init(a, .zero);
    defer all.deinit();
    const reference = try all.pushEntries(&stream);
    defer p.deinitSlice(a, reference);
    var split = IntervalSealer.init(a, .zero);
    defer split.deinit();
    var pos: usize = 0;
    var seen: usize = 0;
    while (pos < stream.len) {
        const end = @min(pos + random.intRangeAtMost(usize, 1, 22), stream.len);
        const batch = try split.pushEntries(stream[pos..end]);
        defer p.deinitSlice(a, batch);
        for (batch) |*actual| {
            const expected = &reference[seen];
            try testing.expectEqualDeep(expected.*, actual.*);
            seen += 1;
        }
        pos = end;
    }
    try testing.expectEqual(reference.len, seen);
    try testing.expectEqual(all.interval_start, split.interval_start);
    try testing.expectEqualDeep(all.events.items, split.events.items);
    try testing.expectEqualDeep(all.small_polls.items, split.small_polls.items);
    try testing.expectEqual(all.dropped_events, split.dropped_events);
}

test "random writer transitions agree with pending-frame, runnable and outer-turn model" {
    const a = testing.allocator;
    var clock: common.TestClock = .{};
    var stream = try installIsolated(a, clock.clock(), 8192, 0);
    defer stream.deinit();
    var reader = stream.collector();
    defer reader.deinit();
    var prng = std.Random.DefaultPrng.init(0xa15f4e);
    const random = prng.random();
    var pending: [4]?i64 = @splat(null);
    var depth: usize = 0;
    var queued: usize = 0;
    var retained = false;
    var expected: [2048]i64 = undefined;
    var n: usize = 0;
    var time: i64 = 0;
    for (0..2048) |_| {
        time += random.uintAtMost(u32, 250_000);
        clock.time = testAt(time);
        const id = random.uintLessThan(usize, pending.len);
        const op = random.uintLessThan(u8, 12);
        switch (op) {
            0 => {
                if (depth < 4) {
                    beginForegroundTurn();
                    depth += 1;
                }
            },
            1 => {
                if (queued < 2) {
                    foregroundRunnableCounter().queued();
                    queued += 1;
                }
            },
            2, 3 => {
                try recordFramePending(id, clock.now());
                if (pending[id] == null or time - pending[id].? >= 1_000_000) pending[id] = time;
            },
            4 => {
                recordWindowClosed(id);
                pending[id] = null;
            },
            5 => {
                recordPresent(samplePresent(id, clock.now()), null);
                pending[id] = null;
                retained = true;
            },
            6 => {
                recordFrameSkipped(id, clock.now(), .animation_frame_rate_limit);
                retained = false;
            },
            7 => {
                recordInput(input(time - 1, time).event.input);
                retained = true;
            },
            else => {
                if (op == 8 and depth > 0) {
                    depth -= 1;
                    endForegroundTurn();
                } else {
                    const duration: i64 = if (op == 9) 99 else 100;
                    beginForegroundTurn();
                    var timing = p.TaskTiming.placeholderAt(testAt(time - duration));
                    timing.end = clock.now();
                    recordTaskPoll(timing);
                    queued -|= 1;
                    retained = retained or duration >= 100;
                }
                if (queued > 0 or depth > 0) continue;
                var has_pending = false;
                for (&pending) |*dirty| {
                    if (dirty.*) |start| {
                        if (time - start >= 1_000_000) dirty.* = null else has_pending = true;
                    }
                }
                if (retained and !has_pending) {
                    expected[n] = time;
                    n += 1;
                    retained = false;
                }
            },
        }
    }
    var batch = try reader.collectUnseen(a);
    defer batch.deinit(a);
    while (queued != 0) : (queued -= 1) foregroundRunnableCounter().finished();
    while (depth != 0) : (depth -= 1) endForegroundTurn();
    try testing.expectEqual(0, batch.lost);
    var seen: usize = 0;
    for (batch.entries) |entry| {
        if (entry != .boundary or entry.boundary != .idle) continue;
        try testing.expect(seen < n);
        try testing.expectEqual(testAt(expected[seen]), entry.boundary.endTime());
        seen += 1;
    }
    try testing.expect(n > 10);
    try testing.expectEqual(n, seen);
}

fn streamAllocations(a: Allocator) !void {
    var clock: common.TestClock = .{};
    var stream = try installIsolated(a, clock.clock(), 4, 1);
    defer stream.deinit();
    var reader = stream.collector();
    defer reader.deinit();
    try recordWindowVisibility(4, .visible);
    for (0..24) |i| try recordFramePending(i, .zero);
    var batch = try reader.collectUnseen(a);
    defer batch.deinit(a);
    try testing.expectEqual(20, batch.lost);
}
test "journal allocation failures leave no writer installed" {
    try testing.checkAllAllocationFailures(testing.allocator, streamAllocations, .{});
    try testing.expect(installed == null);
}
