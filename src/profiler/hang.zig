//! Post-hoc detection of foreground hangs. Zig rewrite of
//! crates/gpui/src/profiler/hang.rs under Apache-2.0. The detector sees
//! completed work only, once the journal records a semantic boundary.
//! A dedicated native monitor can continue polling while executors stall.
const std = @import("std");
const p = @import("../profiler.zig");
const common = @import("common.zig");
const j = p.journal;
const Event = j.ForegroundEvent;
const Snapshot = j.FrameSnapshot;
const Instant = p.Instant;
const Duration = p.Duration;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const monitor = @import("hang/monitor.zig");
pub const HangMonitor = monitor.HangMonitor;
pub const HangMonitorConfig = monitor.HangMonitorConfig;
pub const HangMonitorError = monitor.HangMonitorError;
pub const HangMonitorPoll = monitor.HangMonitorPoll;
pub const HangMonitorPollReason = monitor.HangMonitorPollReason;
pub const MEASUREMENT_VERSION: u32 = 3;
pub const ACTIVE_USE_WINDOW: Duration = .fromSeconds(60);

const ActiveUse = struct {
    recent_inputs: std.Deque(Instant) = .empty,
    accounted_until: ?Instant = null,
    active_until: ?Instant = null,
    first_input: ?Instant = null,
    last_input: ?Instant = null,
    suspended: bool = false,

    fn deliberate(entry: *const j.ForegroundJournalEntry) bool {
        if (entry.* != .event or entry.event != .input) return false;
        const kind = entry.event.input.kind;
        for ([_][]const u8{ "mouse_move", "mouse_exited", "mouse_pressure" }) |passive|
            if (std.mem.eql(u8, kind, passive)) return false;
        return true;
    }
    fn observe(self: *ActiveUse, entry: *const j.ForegroundJournalEntry) void {
        if (deliberate(entry)) {
            const input = entry.event.input;
            self.recent_inputs.pushBackAssumeCapacity(input.end);
            if (self.first_input == null) self.first_input = input.start;
            self.last_input = common.later(self.last_input orelse input.end, input.end);
        } else if (entry.* == .boundary and entry.boundary == .power_transition) self.suspended = true;
    }
    fn wasActiveDuring(self: *const ActiveUse, start: Instant, end: Instant) bool {
        const since = start.nanoseconds -| ACTIVE_USE_WINDOW.nanoseconds;
        var iter = self.recent_inputs.iterator();
        while (iter.next()) |input| {
            if (input.nanoseconds >= since and input.nanoseconds <= end.nanoseconds) return true;
        }
        return false;
    }
    fn take(self: *ActiveUse, now: Instant, max_elapsed: Duration) Duration {
        const retained_since = now.nanoseconds -| ACTIVE_USE_WINDOW.nanoseconds * 10;
        while (self.recent_inputs.front()) |first| {
            if (first.nanoseconds >= retained_since) break;
            _ = self.recent_inputs.popFront();
        }
        const since = self.accounted_until;
        const previous = self.active_until;
        self.accounted_until = now;
        const first = self.first_input;
        self.first_input = null;
        if (self.last_input) |last| {
            const until: Instant = .fromNanoseconds(last.nanoseconds +| ACTIVE_USE_WINDOW.nanoseconds);
            self.active_until = common.later(previous orelse until, until);
            self.last_input = null;
        }
        const suspended = self.suspended;
        self.suspended = false;
        if (since == null or suspended) return .zero;
        const continued = common.later(since.?, common.earlier(previous orelse since.?, now));
        var active = common.elapsed(since.?, continued);
        if (first) |input| {
            const start = common.later(input, continued);
            active.nanoseconds +|= common.elapsed(start, common.earlier(self.active_until.?, now)).nanoseconds;
        }
        return .fromNanoseconds(@min(active.nanoseconds, @max(0, max_elapsed.nanoseconds)));
    }
};

pub const HangTrigger = enum {
    threshold,
    late_frame,
    blocking_work,

    pub const ALL = [_]HangTrigger{ .threshold, .late_frame, .blocking_work };
    pub fn asStr(self: HangTrigger) []const u8 {
        return @tagName(self);
    }
};

/// The precedence is deliberate. Direct observations survive journal gaps.
/// An on-time measured frame suppresses the unmeasured blocking-work rule.
const Rule = union(HangTrigger) {
    threshold: Duration,
    late_frame: struct { start: Instant, submitted: Instant },
    blocking_work: Duration,

    fn classify(snapshot: *const Snapshot, threshold: Duration, frame_budget: Duration) ?Rule {
        var blocking = false;
        for (snapshot.events) |*event| {
            const ns = event.duration().nanoseconds;
            if (ns >= threshold.nanoseconds) return .{ .threshold = threshold };
            if (ns >= frame_budget.nanoseconds) blocking = true;
        }
        if (snapshot.boundary == .presented) {
            const presented = &snapshot.boundary.presented;
            if (presented.frame.workStart()) |start| {
                const submitted = presented.presentation.present_start;
                if (snapshot.journal_discontinuous or !presented.frame.isLate(submitted).?) return null;
                return .{ .late_frame = .{ .start = start, .submitted = submitted } };
            }
        }
        return if (blocking) .{ .blocking_work = frame_budget } else null;
    }
    fn matches(self: Rule, event: *const Event) bool {
        return switch (self) {
            .threshold, .blocking_work => |floor| event.duration().nanoseconds >= floor.nanoseconds,
            .late_frame => |window| event.endTime().nanoseconds > window.start.nanoseconds and event.startTime().nanoseconds < window.submitted.nanoseconds,
        };
    }
    fn longer(_: void, lhs: Event, rhs: Event) bool {
        return lhs.duration().nanoseconds > rhs.duration().nanoseconds;
    }
    fn contributors(self: Rule, a: Allocator, events: []const Event) ![]Event {
        var count: usize = 0;
        for (events) |*event| count += @intFromBool(self.matches(event));
        const result = try a.alloc(Event, count);
        var n: usize = 0;
        for (events) |*event| {
            if (!self.matches(event)) continue;
            result[n] = event.*;
            n += 1;
        }
        std.mem.sort(Event, result, {}, longer);
        return result;
    }
};

pub const HangIncident = struct {
    snapshot: Snapshot,
    trigger: HangTrigger,
    contributors: []Event,
    during_active_use: bool = false,

    pub fn deinit(self: *HangIncident, a: Allocator) void {
        self.snapshot.deinit(a);
        a.free(self.contributors);
        self.* = undefined;
    }
    pub const Window = struct { start: Instant, end: Instant };
    pub fn activeWindow(self: *const HangIncident) Window {
        var earliest = self.snapshot.boundary.dirtyAt();
        for (self.contributors) |*event| {
            const start = event.startTime();
            earliest = common.earlier(earliest orelse start, start);
        }
        return .{ .start = earliest orelse self.snapshot.interval_start, .end = self.snapshot.intervalEnd() };
    }
    /// Borrows the snapshot. The returned incident owns independent slices.
    pub fn detect(a: Allocator, snapshot: *const Snapshot, threshold: Duration, frame_budget: Duration) !?HangIncident {
        const rule = Rule.classify(snapshot, threshold, frame_budget) orelse return null;
        const contributors = try rule.contributors(a, snapshot.events);
        errdefer a.free(contributors);
        return .{ .snapshot = try snapshot.clone(a), .trigger = rule, .contributors = contributors };
    }
};

pub const HangDetector = struct {
    allocator: Allocator,
    collector: j.ForegroundJournalCollector,
    clock: p.Clock,
    sealer: j.IntervalSealer,
    threshold: Duration,
    frame_budget: Duration,
    first_present_at: ?Instant = null,
    activity: ActiveUse = .{},
    sealed: []Snapshot = &.{},

    pub fn init(a: Allocator, stream: j.ForegroundJournal, threshold: Duration, frame_budget: Duration) HangDetector {
        return .{
            .allocator = a,
            .collector = stream.collector(),
            .clock = stream.clock(),
            .sealer = .init(a, stream.clock().now()),
            .threshold = threshold,
            .frame_budget = frame_budget,
        };
    }
    pub fn deinit(self: *HangDetector) void {
        self.collector.deinit();
        self.sealer.deinit();
        self.activity.recent_inputs.deinit(self.allocator);
        p.deinitSlice(self.allocator, self.sealed);
        self.* = undefined;
    }
    pub fn now(self: *const HangDetector) Instant {
        return self.clock.now();
    }
    pub fn firstPresentAt(self: *const HangDetector) ?Instant {
        return self.first_present_at;
    }
    pub fn takeActiveTime(self: *HangDetector, at: Instant, max_elapsed: Duration) Duration {
        return self.activity.take(at, max_elapsed);
    }
    fn drain(self: *HangDetector) !void {
        const a = self.allocator;
        const cursor = self.collector.cursor;
        errdefer self.collector.cursor = cursor;
        var batch = try self.collector.collectUnseen(a);
        defer batch.deinit(a);
        var additional: usize = 0;
        for (batch.entries) |*entry| additional += @intFromBool(ActiveUse.deliberate(entry));
        try self.activity.recent_inputs.ensureTotalCapacity(a, self.activity.recent_inputs.len + additional);
        self.sealed = try self.sealer.pushEntries(batch.entries);
        for (batch.entries) |*entry| {
            self.activity.observe(entry);
            if (self.first_present_at == null and entry.* == .boundary and entry.boundary == .presented)
                self.first_present_at = entry.boundary.presented.presentation.present_end;
        }
    }
    /// Returns an owned batch. Sealed snapshots stay queued on allocation
    /// failure so that a subsequent poll can retry without duplicating work.
    pub fn poll(self: *HangDetector) ![]HangIncident {
        const a = self.allocator;
        if (self.sealed.len == 0) try self.drain();
        var count: usize = 0;
        for (self.sealed) |*snapshot| count += @intFromBool(Rule.classify(snapshot, self.threshold, self.frame_budget) != null);
        const incidents = try a.alloc(HangIncident, count);
        var n: usize = 0;
        errdefer {
            for (incidents[0..n]) |incident| a.free(incident.contributors);
            a.free(incidents);
        }
        for (self.sealed) |*snapshot| {
            const rule = Rule.classify(snapshot, self.threshold, self.frame_budget) orelse continue;
            const incident = &incidents[n];
            incident.* = .{ .snapshot = snapshot.*, .trigger = rule, .contributors = try rule.contributors(a, snapshot.events) };
            const window = incident.activeWindow();
            incident.during_active_use = self.activity.wasActiveDuring(window.start, window.end);
            n += 1;
        }
        // Only qualifying snapshots have transferred to the output.
        for (self.sealed) |*snapshot| {
            if (Rule.classify(snapshot, self.threshold, self.frame_budget) == null) snapshot.deinit(a);
        }
        a.free(self.sealed);
        self.sealed = &.{};
        return incidents;
    }
};

fn millis(d: Duration) f64 {
    return @as(f64, @floatFromInt(@divTrunc(d.nanoseconds, 1000))) / 1000.0;
}
fn depthOf(event: *const Event, events: []const Event) usize {
    const start = event.startTime().nanoseconds;
    const end = event.endTime().nanoseconds;
    var depth: usize = 0;
    for (events) |*other| {
        const from = other.startTime().nanoseconds;
        const to = other.endTime().nanoseconds;
        if (from <= start and end <= to and (from < start or end < to)) depth += 1;
    }
    return depth;
}

/// Tagged telemetry object. jsonStringify flattens the variant payload into
/// the same object as "kind", retaining nulls such as dirty_to_draw_ms.
pub const SerializedHangContributor = struct {
    start_ms: f64,
    duration_ms: f64,
    depth: usize,
    detail: union(enum) {
        task_poll: struct { location: p.SerializedLocation },
        action: struct { name: []const u8 },
        input: struct { input_kind: []const u8, caused_invalidation: bool },
        draw: struct {
            window_id: u64,
            dirty_to_draw_ms: ?f64,
            invalidations: u64,
            request_layout_ms: f64,
            prepaint_ms: f64,
            paint_ms: f64,
        },
        view: struct { name: []const u8, phase: []const u8, self_ms: f64 },
        present: struct { window_id: u64 },
    },

    pub fn jsonStringify(self: SerializedHangContributor, out: *std.json.Stringify) std.json.Stringify.Error!void {
        try out.beginObject();
        try out.objectField("kind");
        try out.write(@tagName(self.detail));
        inline for (.{ "start_ms", "duration_ms", "depth" }) |field| {
            try out.objectField(field);
            try out.write(@field(self, field));
        }
        switch (self.detail) {
            inline else => |detail| {
                inline for (@typeInfo(@TypeOf(detail)).@"struct".field_names) |field| {
                    try out.objectField(field);
                    try out.write(@field(detail, field));
                }
            },
        }
        try out.endObject();
    }
    fn convert(startup: Instant, event: *const Event, depth: usize) SerializedHangContributor {
        return .{
            .start_ms = millis(common.elapsed(startup, event.startTime())),
            .duration_ms = millis(event.duration()),
            .depth = depth,
            .detail = switch (event.*) {
                .task_poll => |t| .{ .task_poll = .{ .location = t.location } },
                .action => |t| .{ .action = .{ .name = t.name } },
                .input => |t| .{ .input = .{ .input_kind = t.kind, .caused_invalidation = t.caused_invalidation } },
                .draw => |t| .{ .draw = .{
                    .window_id = t.window_id,
                    .dirty_to_draw_ms = if (t.dirtyToDrawDuration()) |d| millis(d) else null,
                    .invalidations = t.invalidations,
                    .request_layout_ms = millis(t.phases.request_layout),
                    .prepaint_ms = millis(t.phases.prepaint),
                    .paint_ms = millis(t.phases.paint),
                } },
                .view => |t| .{ .view = .{ .name = t.name, .phase = t.phase.asStr(), .self_ms = millis(t.self_duration) } },
                .present => |t| .{ .present = .{ .window_id = t.window_id } },
                .small_polls => .{ .task_poll = .{ .location = .{ .file = "<small poll summary>", .line = 0, .column = 0 } } },
            },
        };
    }
};

pub const SerializedHangIncident = struct {
    measurement_version: u32 = MEASUREMENT_VERSION,
    phase: []const u8,
    trigger: HangTrigger,
    during_active_use: bool,
    start_ms: f64,
    active_ms: f64,
    stall_ms: f64,
    dirty_to_present_ms: ?f64,
    sealed_by: []const u8,
    busy_fraction: f64,
    event_count: usize,
    small_poll_count: u64,
    small_poll_total_ms: f64,
    dropped_events: u64,
    journal_discontinuous: bool,
    contributors: []SerializedHangContributor,
    contributors_elided: usize,

    pub fn deinit(self: *SerializedHangIncident, a: Allocator) void {
        a.free(self.contributors);
        self.* = undefined;
    }
    fn earlier(_: void, lhs: Event, rhs: Event) bool {
        return lhs.startTime().nanoseconds < rhs.startTime().nanoseconds;
    }
    /// Keep the longest contributors, restore chronological order and
    /// compute strict nesting against all events, even those elided.
    pub fn convert(a: Allocator, startup: Instant, incident: *const HangIncident, max_contributors: usize, first_present_at: ?Instant) !SerializedHangIncident {
        const snapshot = &incident.snapshot;
        const window = incident.activeWindow();
        const fraction = try snapshot.busyFractionWithin(a, window.start, window.end);
        const summary = snapshot.smallPollSummary();
        const n = @min(max_contributors, incident.contributors.len);
        const kept = try a.dupe(Event, incident.contributors[0..n]);
        defer a.free(kept);
        std.mem.sort(Event, kept, {}, earlier);
        const serialized = try a.alloc(SerializedHangContributor, n);
        for (kept, serialized) |*event, *dest| dest.* = .convert(startup, event, depthOf(event, snapshot.events));
        return .{
            .phase = if (first_present_at != null and window.start.nanoseconds >= first_present_at.?.nanoseconds) "steady" else "startup",
            .trigger = incident.trigger,
            .during_active_use = incident.during_active_use,
            .start_ms = millis(common.elapsed(startup, window.start)),
            .active_ms = millis(common.elapsed(window.start, window.end)),
            .stall_ms = if (incident.contributors.len != 0) millis(incident.contributors[0].duration()) else 0,
            .dirty_to_present_ms = switch (snapshot.boundary) {
                .presented => |t| if (t.dirtyToPresentDuration()) |d| millis(d) else null,
                else => null,
            },
            .sealed_by = if (snapshot.boundary == .presented) "present" else @tagName(snapshot.boundary),
            .busy_fraction = @round(fraction * 1000) / 1000,
            .event_count = snapshot.events.len,
            .small_poll_count = summary.count,
            .small_poll_total_ms = millis(summary.total),
            .dropped_events = snapshot.dropped_events,
            .journal_discontinuous = snapshot.journal_discontinuous,
            .contributors = serialized,
            .contributors_elided = incident.contributors.len - n,
        };
    }
};

fn atMs(n: i64) Instant {
    return Instant.zero.addDuration(.fromMilliseconds(n));
}
fn task(start: i64, end: i64) Event {
    return .{ .task_poll = .{ .location = .from(@src()), .spawned = atMs(start), .start = atMs(start), .end = atMs(end) } };
}
fn testPresentation(signal: ?Instant, submitted: i64) j.IntervalBoundary {
    return .{ .presented = .{
        .presentation = .{ .window_id = 5, .present_start = atMs(submitted), .present_end = atMs(submitted + 2) },
        .frame = .{ .window_id = 5, .draw_start = atMs(submitted - 1), .draw_end = atMs(submitted), .dirty_at = .zero, .signal_at = signal },
    } };
}

test "measured frames use strict overlap, threshold wins over gaps and on-time frames suppress blocking" {
    const a = testing.allocator;
    const threshold: Duration = .fromMilliseconds(20);
    const budget: Duration = .fromMilliseconds(7);
    var snapshot: Snapshot = .{
        .interval_start = .zero,
        .boundary = testPresentation(atMs(10), 30),
        .events = &.{ task(0, 10), task(9, 12), task(12, 19), task(29, 31), task(30, 39) },
    };
    var late = (try HangIncident.detect(a, &snapshot, threshold, budget)).?;
    defer late.deinit(a);
    try testing.expectEqual(HangTrigger.late_frame, late.trigger);
    try testing.expectEqual(3, late.contributors.len);
    try testing.expectEqual(7, late.contributors[0].duration().toMilliseconds());
    try testing.expectEqual(atMs(29), late.contributors[2].startTime());
    snapshot.journal_discontinuous = true;
    try testing.expect(try HangIncident.detect(a, &snapshot, threshold, budget) == null);
    var direct = (try HangIncident.detect(a, &snapshot, .fromMilliseconds(10), budget)).?;
    defer direct.deinit(a);
    try testing.expectEqual(HangTrigger.threshold, direct.trigger);
    try testing.expectEqual(1, direct.contributors.len);
    snapshot.journal_discontinuous = false;
    snapshot.boundary = testPresentation(atMs(29), 30);
    try testing.expect(try HangIncident.detect(a, &snapshot, threshold, budget) == null);
    snapshot.boundary = testPresentation(null, 30);
    var blocking = (try HangIncident.detect(a, &snapshot, threshold, budget)).?;
    defer blocking.deinit(a);
    try testing.expectEqual(HangTrigger.blocking_work, blocking.trigger);
    try testing.expectEqual(3, blocking.contributors.len);
    snapshot.events = &.{};
    snapshot.boundary = testPresentation(.zero, 30);
    var empty = (try HangIncident.detect(a, &snapshot, threshold, budget)).?;
    defer empty.deinit(a);
    try testing.expectEqual(0, empty.contributors.len);
    var record = try SerializedHangIncident.convert(a, .zero, &empty, 8, null);
    defer record.deinit(a);
    try testing.expectEqual(0, record.stall_ms);
    try testing.expectEqual(32, record.dirty_to_present_ms.?);
    try testing.expectEqualStrings("present", record.sealed_by);
}

test "serialization caps longest first then orders by start, nesting excludes identical spans, JSON is internally tagged" {
    const a = testing.allocator;
    const snapshot: Snapshot = .{
        .interval_start = atMs(15),
        .boundary = .{ .idle = .{ .ended_at = atMs(80) } },
        .events = &.{
            task(50, 70),
            .{ .input = .{ .kind = "mouse_move", .start = .zero, .end = atMs(40), .caused_invalidation = true } },
            .{ .draw = .{ .window_id = 9, .invalidations = 3, .draw_start = atMs(1), .draw_end = atMs(39), .dirty_at = .zero, .phases = .{ .request_layout = .fromMicroseconds(1234) } } },
            .{ .view = .{ .name = "Nested", .phase = .request_layout, .start = atMs(3), .end = atMs(24), .self_duration = .fromMicroseconds(998) } },
            .{ .action = .{ .name = "edit", .start = atMs(3), .end = atMs(24) } },
            .{ .present = .{ .window_id = 9, .present_start = atMs(70), .present_end = atMs(73).addDuration(.fromNanoseconds(123_999)) } },
        },
    };
    var incident = (try HangIncident.detect(a, &snapshot, .fromMilliseconds(3), .fromMilliseconds(1))).?;
    defer incident.deinit(a);
    var full = try SerializedHangIncident.convert(a, .zero, &incident, 8, atMs(1));
    defer full.deinit(a);
    try testing.expectEqualStrings("startup", full.phase);
    try testing.expectEqual(3, full.measurement_version);
    try testing.expectEqual(0, full.start_ms);
    try testing.expectEqual(80, full.active_ms);
    try testing.expectEqual(40, full.stall_ms);
    try testing.expectEqualStrings("idle", full.sealed_by);
    try testing.expectEqual(0.789, full.busy_fraction);
    try testing.expectEqualStrings("mouse_move", full.contributors[0].detail.input.input_kind);
    try testing.expectEqual(1, full.contributors[1].depth);
    try testing.expectEqual(1.234, full.contributors[1].detail.draw.request_layout_ms);
    try testing.expectEqual(2, full.contributors[2].depth);
    try testing.expectEqual(0.998, full.contributors[2].detail.view.self_ms);
    try testing.expectEqual(2, full.contributors[3].depth);
    try testing.expectEqual(0, full.contributors[4].depth);
    try testing.expectEqual(3.123, full.contributors[5].duration_ms);
    const json = try std.json.Stringify.valueAlloc(a, full, .{});
    defer a.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "\"kind\":\"task_poll\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"input_kind\":\"mouse_move\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"detail\"") == null);
    var capped = try SerializedHangIncident.convert(a, .zero, &incident, 2, .zero);
    defer capped.deinit(a);
    try testing.expectEqualStrings("steady", capped.phase);
    try testing.expectEqual(4, capped.contributors_elided);
    try testing.expect(capped.contributors[1].detail == .draw);
    var none = try SerializedHangIncident.convert(a, .zero, &incident, 0, null);
    defer none.deinit(a);
    try testing.expectEqual(40, none.stall_ms);
    try testing.expectEqual(6, none.contributors_elided);
}

test "unrelated folded polls outside the active window do not inflate busy fraction" {
    const a = testing.allocator;
    const snapshot: Snapshot = .{
        .interval_start = .zero,
        .boundary = .{ .power_transition = .{ .ended_at = atMs(80) } },
        .events = &.{task(40, 60)},
        .small_polls = &.{.{ .since = .zero, .until = atMs(32), .summary = .{ .count = 400, .total = .fromMilliseconds(24) } }},
    };
    var incident = (try HangIncident.detect(a, &snapshot, .fromMilliseconds(10), .fromMilliseconds(7))).?;
    defer incident.deinit(a);
    var serialized = try SerializedHangIncident.convert(a, atMs(45), &incident, 8, null);
    defer serialized.deinit(a);
    try testing.expectEqual(0, serialized.start_ms);
    try testing.expectEqual(0.5, serialized.busy_fraction);
    try testing.expectEqual(400, serialized.small_poll_count);
    try testing.expectEqual(24, serialized.small_poll_total_ms);
    try testing.expectEqualStrings("power_transition", serialized.sealed_by);
}

test "active use excludes passive mouse input, caps elapsed time and drops suspend intervals" {
    const a = testing.allocator;
    var clock: common.TestClock = .{};
    var stream = try j.installIsolated(a, clock.clock(), 64, 4);
    defer stream.deinit();
    var detector = HangDetector.init(a, stream, .fromSeconds(1), .fromSeconds(1));
    defer detector.deinit();
    const cap: Duration = .fromSeconds(10);
    try testing.expectEqual(Duration.zero, detector.takeActiveTime(.zero, cap));
    for ([_][]const u8{ "mouse_move", "mouse_exited", "mouse_pressure" }) |kind|
        j.recordInput(.{ .kind = kind, .start = atMs(1000), .end = atMs(1000), .caused_invalidation = true });
    p.deinitSlice(a, try detector.poll());
    try testing.expectEqual(Duration.zero, detector.takeActiveTime(atMs(4000), cap));
    j.recordInput(.{ .kind = "key_down", .start = atMs(5000), .end = atMs(5000), .caused_invalidation = false });
    p.deinitSlice(a, try detector.poll());
    try testing.expectEqual(3, detector.takeActiveTime(atMs(8000), cap).toSeconds());
    try testing.expectEqual(8, detector.takeActiveTime(atMs(16_000), cap).toSeconds());
    try testing.expectEqual(cap, detector.takeActiveTime(atMs(64_000), cap));
    try testing.expectEqual(1, detector.takeActiveTime(atMs(70_000), cap).toSeconds());
    try testing.expectEqual(Duration.zero, detector.takeActiveTime(atMs(78_000), cap));
    j.recordInput(.{ .kind = "scroll_wheel", .start = atMs(80_000), .end = atMs(80_000), .caused_invalidation = false });
    clock.time = atMs(81_000);
    j.recordPowerTransition(.suspended);
    j.recordPowerTransition(.awake);
    p.deinitSlice(a, try detector.poll());
    try testing.expectEqual(Duration.zero, detector.takeActiveTime(atMs(84_000), cap));
    try testing.expectEqual(4, detector.takeActiveTime(atMs(88_000), cap).toSeconds());
    try testing.expect(detector.activity.wasActiveDuring(atMs(79_000), atMs(80_000)));
    try testing.expect(detector.activity.wasActiveDuring(atMs(140_000), atMs(141_000)));
    try testing.expect(!detector.activity.wasActiveDuring(atMs(141_000), atMs(142_000)));
    try testing.expect(!detector.activity.wasActiveDuring(atMs(66_000), atMs(70_000)));
    _ = detector.takeActiveTime(atMs(700_000), cap);
    try testing.expectEqual(0, detector.activity.recent_inputs.len);
}

test "random threshold precedence and descending contributor durations match an independent model" {
    const a = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xb0d6e7);
    const random = prng.random();
    for (0..500) |_| {
        var events: [16]Event = undefined;
        const n = random.uintAtMost(usize, events.len);
        const threshold = random.uintAtMost(u8, 60);
        const budget = random.uintAtMost(u8, 60);
        var durations: [16]u8 = undefined;
        var cursor: i64 = 0;
        var direct = false;
        for (events[0..n], durations[0..n]) |*event, *duration| {
            duration.* = random.uintAtMost(u8, 50);
            direct = direct or duration.* >= threshold;
            event.* = task(cursor, cursor + duration.*);
            cursor += duration.* + 1;
        }
        const snapshot: Snapshot = .{
            .interval_start = .zero,
            .boundary = testPresentation(null, cursor),
            .events = events[0..n],
            .small_polls = &.{.{ .since = .zero, .until = atMs(cursor), .summary = .{ .count = 1, .total = .fromMilliseconds(random.uintAtMost(u8, 100)) } }},
        };
        std.mem.sortUnstable(u8, durations[0..n], {}, std.sort.desc(u8));
        const limit = if (direct) threshold else budget;
        var expected: usize = 0;
        while (expected < n and durations[expected] >= limit) expected += 1;
        var result = try HangIncident.detect(a, &snapshot, .fromMilliseconds(threshold), .fromMilliseconds(budget));
        defer if (result) |*incident| incident.deinit(a);
        try testing.expectEqual(expected != 0, result != null);
        if (result) |incident| {
            try testing.expectEqual(if (direct) HangTrigger.threshold else HangTrigger.blocking_work, incident.trigger);
            try testing.expectEqual(expected, incident.contributors.len);
            for (incident.contributors, durations[0..expected]) |*event, expected_ms|
                try testing.expectEqual(@as(i64, expected_ms), event.duration().toMilliseconds());
        }
    }
}

test "detector carries work across drains, completed skips and late frames seal exactly once" {
    const a = testing.allocator;
    var clock: common.TestClock = .{};
    var stream = try j.installIsolated(a, clock.clock(), 64, 4);
    defer stream.deinit();
    var detector = HangDetector.init(a, stream, .fromMilliseconds(10), .fromMilliseconds(7));
    defer detector.deinit();
    var window = try p.WindowProfiler.withClock(a, 9, clock.clock());
    defer window.deinit();
    try window.beginInput("key_down");
    clock.advance(.fromMilliseconds(15));
    window.endInput(true);
    j.recordPlatformSignal(.{ .window_id = 9, .signal_at = .zero, .handled_at = clock.now() });
    j.recordReentrantFrameSkipped(9, clock.now());
    const open = try detector.poll();
    defer p.deinitSlice(a, open);
    try testing.expectEqual(0, open.len);
    j.recordFrameSkipped(9, clock.now(), .inactive_frame_rate_limit);
    const skipped = try detector.poll();
    defer p.deinitSlice(a, skipped);
    try testing.expectEqual(1, skipped.len);
    try testing.expect(skipped[0].during_active_use);
    var report = try SerializedHangIncident.convert(a, .zero, &skipped[0], 8, detector.firstPresentAt());
    defer report.deinit(a);
    try testing.expectEqualStrings("frame_skipped", report.sealed_by);
    try testing.expect(report.dirty_to_present_ms == null);
    try testing.expect(detector.firstPresentAt() == null);
    window.recordFrameSignal(clock.now());
    try window.beginDraw();
    clock.advance(.fromMilliseconds(4));
    _ = try window.endDraw(.zero, 1);
    clock.advance(.fromMilliseconds(20));
    try window.recordPresent(clock.now(), atMs(40), true, true, false);
    const frame = try detector.poll();
    defer p.deinitSlice(a, frame);
    try testing.expectEqual(1, frame.len);
    try testing.expectEqual(HangTrigger.late_frame, frame[0].trigger);
    try testing.expectEqual(atMs(40), detector.firstPresentAt().?);
    clock.time = atMs(42);
    try window.beginDraw();
    clock.advance(.fromSeconds(2));
    _ = try window.endDraw(atMs(42), 1);
    try window.recordPresent(clock.now(), clock.now(), true, false, false);
    const second = try detector.poll();
    defer p.deinitSlice(a, second);
    try testing.expectEqual(atMs(40), detector.firstPresentAt().?);
    try testing.expectEqual(1, second.len);
    try testing.expectEqual(HangTrigger.threshold, second[0].trigger);
    const last = try detector.poll();
    defer p.deinitSlice(a, last);
    try testing.expectEqual(0, last.len);
}

test "random injection across dispatch, action, input and draw paths detects each stall exactly once" {
    const a = testing.allocator;
    var clock: common.TestClock = .{};
    var stream = try j.installIsolated(a, clock.clock(), 2048, 4);
    defer stream.deinit();
    var detector = HangDetector.init(a, stream, .fromMilliseconds(10), .fromMilliseconds(7));
    defer detector.deinit();
    var window = try p.WindowProfiler.withClock(a, 47, clock.clock());
    defer window.deinit();
    try p.initThread(a, "foreground", clock.clock());
    defer p.deinitThread();
    defer _ = p.takeActionStats();
    try window.beginDraw();
    _ = try window.endDraw(null, 0);
    try window.recordPresent(.zero, .zero, true, false, false);

    var prng = std.Random.DefaultPrng.init(0xabc123);
    const random = prng.random();
    const Injection = struct { tag: std.meta.Tag(Event), start: Instant, duration: Duration };
    var injected: [160]Injection = undefined;
    for (&injected) |*injection| {
        const duration: Duration = .fromMilliseconds(random.intRangeAtMost(u8, 10, 35));
        const start = clock.now();
        const kind: std.meta.Tag(Event) = switch (random.uintLessThan(u8, 4)) {
            0 => .draw,
            1 => .input,
            2 => .action,
            else => .task_poll,
        };
        injection.* = .{ .tag = kind, .start = start, .duration = duration };
        switch (kind) {
            .draw => {
                try window.beginDraw();
                clock.advance(duration);
                _ = try window.endDraw(start, 1);
                try window.recordPresent(clock.now(), clock.now(), true, false, false);
            },
            .input => {
                try window.beginInput("mouse_down");
                clock.advance(duration);
                window.endInput(false);
            },
            .action => {
                try window.beginNamedAction("editor::Insert");
                clock.advance(duration);
                window.endActionHandler();
            },
            .task_poll => {
                try p.updateRunningTaskAt(start, .from(@src()), start);
                clock.advance(duration);
                try p.saveTaskTimingAt(clock.now());
            },
            else => unreachable,
        }
        if (random.boolean()) {
            try window.beginInput("mouse_up");
            window.endInput(false);
        }
        if (random.boolean()) {
            try window.beginDraw();
            _ = try window.endDraw(null, 0);
            try window.recordPresent(clock.now(), clock.now(), true, false, false);
        }
    }
    const incidents = try detector.poll();
    defer p.deinitSlice(a, incidents);
    try testing.expectEqual(injected.len, incidents.len);
    for (incidents, injected) |incident, expected| {
        try testing.expectEqual(HangTrigger.threshold, incident.trigger);
        try testing.expectEqual(1, incident.contributors.len);
        const event = incident.contributors[0];
        try testing.expectEqual(expected.tag, std.meta.activeTag(event));
        try testing.expectEqual(expected.start, event.startTime());
        try testing.expectEqual(expected.duration, event.duration());
    }
}

test "every detector allocation can fail and retry without losing or duplicating a sealed incident" {
    const backing = testing.allocator;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(backing, .{ .fail_index = fail_index, .resize_fail_index = 0 });
        const a = failing.allocator();
        var clock: common.TestClock = .{};
        var stream = try j.installIsolated(backing, clock.clock(), 32, 2);
        defer stream.deinit();
        var detector = HangDetector.init(a, stream, .fromMilliseconds(10), .fromMilliseconds(8));
        defer detector.deinit();
        for ([_]i64{ 15, 3, 25 }) |duration| {
            j.beginForegroundTurn();
            const start = clock.now();
            clock.advance(.fromMilliseconds(duration));
            j.recordInput(.{ .kind = "key_down", .start = start, .end = clock.now(), .caused_invalidation = false });
            j.endForegroundTurn();
        }
        const incidents = detector.poll() catch |err| blk: {
            try testing.expectEqual(error.OutOfMemory, err);
            failing.fail_index = std.math.maxInt(usize);
            break :blk try detector.poll();
        };
        defer p.deinitSlice(a, incidents);
        try testing.expectEqual(2, incidents.len);
        try testing.expectEqual(15, incidents[0].contributors[0].duration().toMilliseconds());
        try testing.expectEqual(25, incidents[1].contributors[0].duration().toMilliseconds());
        try testing.expectEqual(3, detector.activity.recent_inputs.len);
        const after = try detector.poll();
        defer p.deinitSlice(a, after);
        try testing.expectEqual(0, after.len);
        if (!failing.has_induced_failure) break;
    }
}

fn reportAllocations(a: Allocator) !void {
    const snapshot: Snapshot = .{
        .interval_start = .zero,
        .boundary = testPresentation(.zero, 30),
        .events = &.{ task(0, 14), task(14, 28) },
        .small_polls = &.{.{ .since = .zero, .until = atMs(10), .summary = .{ .count = 1, .total = .fromMicroseconds(10) } }},
    };
    var incident = (try HangIncident.detect(a, &snapshot, .fromMilliseconds(10), .fromMilliseconds(7))).?;
    defer incident.deinit(a);
    var serialized = try SerializedHangIncident.convert(a, .zero, &incident, 1, .zero);
    defer serialized.deinit(a);
}
test "telemetry conversion cleans up every partial allocation" {
    try testing.checkAllAllocationFailures(testing.allocator, reportAllocations, .{});
}
