//! Frame statistics drawn directly into the scene. Zig rewrite under Apache-2.0
//! of crates/gpui/src/debug_overlay.rs and the overlay hooks in window.rs,
//! zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Paint before Frame.finishFrame, then record the completed draw, even while
//! hidden. Only changing mode or resetting stats invalidates the window.
//! No layout, text shaping, view dependencies or timer callbacks are involved.
//!
//! Window owns the overlay when profiling is enabled. Its endDraw pairs with
//! the window profiler and makes the measurement visible on the next frame.
const std = @import("std");
const g = @import("geometry.zig");
const scene_types = @import("scene.zig");
const color = @import("color.zig");
const profiler = @import("profiler.zig");
const Duration = std.Io.Duration;
const Scene = scene_types.Scene;
const Size = g.Size(g.Pixels);
const Rect = g.Bounds(g.ScaledPixels);

pub const DebugFrameOverlayMode = enum {
    hidden,
    minimal,
    full,

    /// Cycle from hidden through current time and detailed statistics.
    pub fn next(self: @This()) @This() {
        return switch (self) {
            .hidden => .minimal,
            .minimal => .full,
            .full => .hidden,
        };
    }
};

const Mode = DebugFrameOverlayMode;
pub const max_samples = 1000;
const glyph_width = 5;
const glyph_height = 7;
const char_advance = glyph_width + 1;
const line_advance = glyph_height + 2;
const padding = 2;
const margin = 4;
const cell_size = 2;

/// Self-contained, movable readout. Even the largest i96 nanosecond count
/// fits in 23 integer digits of milliseconds plus label, decimal and suffix.
pub const Lines = struct {
    buffers: [5][40]u8 = undefined,
    lengths: [5]usize = undefined,
    len: usize = 0,
    longest: usize = 0,

    pub fn get(self: *const Lines, index: usize) []const u8 {
        std.debug.assert(index < self.len);
        return self.buffers[index][0..self.lengths[index]];
    }

    fn append(self: *Lines, comptime fmt: []const u8, args: anytype) void {
        const line = std.fmt.bufPrint(&self.buffers[self.len], fmt, args) catch unreachable;
        self.lengths[self.len] = line.len;
        self.longest = @max(self.longest, line.len);
        self.len += 1;
    }

    fn appendTime(self: *Lines, comptime label: []const u8, sample: ?Duration) void {
        const duration = sample orelse return self.append(label ++ "   -- MS", .{});
        // Match Duration::as_secs_f32 followed by f32 multiplication. Widen
        // before extracting tenths so exact halfway values round to even.
        const ns = duration.nanoseconds;
        const seconds: f32 = @floatFromInt(@divTrunc(ns, std.time.ns_per_s));
        const nanos: f32 = @floatFromInt(@rem(ns, std.time.ns_per_s));
        const ms: f32 = (seconds + nanos / std.time.ns_per_s) * 1000;
        const scaled = @as(f64, ms) * 10;
        const whole: u96 = @intFromFloat(scaled);
        const fraction = scaled - @floor(scaled);
        const tenths = whole + @as(u96, @intFromBool(fraction > 0.5 or (fraction == 0.5 and whole & 1 != 0)));
        self.append(label ++ "{d:>3}.{d} MS", .{ tenths / 10, tenths % 10 });
    }
};

/// A fixed ring keeps recordFrame infallible, including during publication.
/// No allocations are retained and only the initialized prefix is read.
pub const DebugFrameOverlay = struct {
    current_mode: Mode = .hidden,
    draw_durations: [max_samples]Duration = undefined,
    count: usize = 0,
    cursor: usize = 0,
    total_frame_count: u64 = 0,

    pub fn init() DebugFrameOverlay {
        return .{};
    }

    pub fn mode(self: *const DebugFrameOverlay) Mode {
        return self.current_mode;
    }

    pub fn setMode(self: *DebugFrameOverlay, value: Mode) void {
        self.current_mode = value;
    }

    /// Reset the rolling window, retaining the lifetime frame count.
    pub fn resetStats(self: *DebugFrameOverlay) void {
        self.count = 0;
        self.cursor = 0;
    }

    pub fn isEnabled(self: *const DebugFrameOverlay) bool {
        return self.mode() != .hidden;
    }

    pub fn recordFrame(self: *DebugFrameOverlay, duration: Duration) void {
        self.total_frame_count +|= 1;
        // Rust's Duration is unsigned. Treat a reversed clock as zero.
        self.draw_durations[self.cursor] = if (duration.nanoseconds < 0) .zero else duration;
        self.cursor = (self.cursor + 1) % max_samples;
        self.count = @min(max_samples, self.count + 1);
    }

    /// Complete a matching WindowProfiler.beginDraw and use its measured
    /// interval. A profiler failure propagates without adding a bogus sample.
    pub fn endDraw(self: *DebugFrameOverlay, timer: *profiler.WindowProfiler, refresh_interval: ?Duration, dirty_at: ?profiler.Instant, invalidations: u64) !void {
        timer.setRefreshInterval(refresh_interval);
        self.recordFrame(try timer.endDraw(dirty_at, invalidations));
    }

    fn lessThan(_: void, a: Duration, b: Duration) bool {
        return a.nanoseconds < b.nanoseconds;
    }

    /// Read the most recent frame and the floor-indexed 99th/90th percentiles.
    pub fn lines(self: *const DebugFrameOverlay) Lines {
        var result: Lines = .{};
        if (!self.isEnabled()) return result;
        const current = if (self.count == 0) null else self.draw_durations[(self.cursor + max_samples - 1) % max_samples];
        if (self.mode() == .minimal) {
            result.appendTime("", current);
            return result;
        }
        var scratch: [max_samples]Duration = undefined;
        const sorted = scratch[0..self.count];
        @memcpy(sorted, self.draw_durations[0..self.count]);
        std.mem.sortUnstable(Duration, sorted, {}, lessThan);
        result.appendTime("CUR ", current);
        result.appendTime("1%  ", if (sorted.len == 0) null else sorted[(sorted.len - 1) * 99 / 100]);
        result.appendTime("10% ", if (sorted.len == 0) null else sorted[(sorted.len - 1) * 90 / 100]);
        result.appendTime("MAX ", if (sorted.len == 0) null else sorted[sorted.len - 1]);
        if (self.total_frame_count > 99_999)
            result.append("FRAMES  LOTS", .{})
        else
            result.append("FRAMES {d:>5}", .{self.total_frame_count});
        return result;
    }

    /// Draw one panel and one solid quad per horizontal run of lit cells.
    /// Scene insertion errors propagate to the window's failed-frame path.
    pub fn paint(self: *const DebugFrameOverlay, scene: *Scene, viewport_size: Size, scale_factor: f32) !void {
        if (!self.isEnabled()) return;
        const readout = self.lines();
        const cell = @max(cell_size * scale_factor, 1);
        const viewport = viewport_size.scale(scale_factor);
        const width = cell * asFloat(readout.longest * char_advance + 2 * padding);
        const height = cell * asFloat(readout.len * line_advance + 2 * padding);
        const left = viewport.width.value - width - cell * margin;
        const top = cell * margin;
        const clip: Rect = .init(.{}, viewport);
        try solidQuad(scene, clip, left, top, width, height, 0x000000aa);
        for (0..readout.len) |line_index| {
            const line_top = top + cell * asFloat(padding + line_index * line_advance);
            for (readout.get(line_index), 0..) |char, index| {
                const rows = glyph(char) orelse continue;
                const x = left + cell * asFloat(padding + index * char_advance);
                for (rows, 0..) |row, row_index| {
                    var column: usize = 0;
                    while (column < glyph_width) {
                        if (!lit(row, column)) {
                            column += 1;
                            continue;
                        }
                        const start = column;
                        while (column < glyph_width and lit(row, column)) column += 1;
                        try solidQuad(scene, clip, x + cell * asFloat(start), line_top + cell * asFloat(row_index), cell * asFloat(column - start), cell, 0x33ff33ff);
                    }
                }
            }
        }
    }
};

/// Window method aliases for a host with a debug_frame_overlay field.
pub fn WindowMethods(comptime W: type) type {
    return struct {
        pub fn debugFrameOverlayMode(window: *const W) Mode {
            return window.debug_frame_overlay.mode();
        }
        pub fn setDebugFrameOverlayMode(window: *W, value: Mode) void {
            window.debug_frame_overlay.setMode(value);
            window.refresh();
        }
        pub fn cycleDebugFrameOverlayMode(window: *W) void {
            setDebugFrameOverlayMode(window, debugFrameOverlayMode(window).next());
        }
        pub fn resetDebugFrameOverlayStats(window: *W) void {
            window.debug_frame_overlay.resetStats();
            window.refresh();
        }
        pub fn paintDebugFrameOverlay(window: *W) !void {
            try window.debug_frame_overlay.paint(&window.rendered_frame.scene, window.viewportSize(), window.scaleFactor());
        }
    };
}

fn asFloat(x: usize) f32 {
    return @floatFromInt(x);
}

fn solidQuad(scene: *Scene, clip: Rect, x: f32, y: f32, w: f32, h: f32, comptime rgba: u32) !void {
    try scene.insertPrimitive(scene_types.Quad{
        .bounds = .init(.init(.init(x), .init(y)), .init(.init(w), .init(h))),
        .content_mask = .{ .bounds = clip },
        .background = .from(color.rgba(rgba)),
    });
}

fn lit(row: u8, column: usize) bool {
    return row & (@as(u8, 1) << @intCast(glyph_width - 1 - column)) != 0;
}

/// The most significant of the five bits is the leftmost cell.
fn glyph(char: u8) ?[glyph_height]u8 {
    return switch (char) {
        '0' => .{ 0b01110, 0b10001, 0b10011, 0b10101, 0b11001, 0b10001, 0b01110 },
        '1' => .{ 0b00100, 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110 },
        '2' => .{ 0b01110, 0b10001, 0b00001, 0b00010, 0b00100, 0b01000, 0b11111 },
        '3' => .{ 0b11111, 0b00010, 0b00100, 0b00010, 0b00001, 0b10001, 0b01110 },
        '4' => .{ 0b00010, 0b00110, 0b01010, 0b10010, 0b11111, 0b00010, 0b00010 },
        '5' => .{ 0b11111, 0b10000, 0b11110, 0b00001, 0b00001, 0b10001, 0b01110 },
        '6' => .{ 0b00110, 0b01000, 0b10000, 0b11110, 0b10001, 0b10001, 0b01110 },
        '7' => .{ 0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b01000, 0b01000 },
        '8' => .{ 0b01110, 0b10001, 0b10001, 0b01110, 0b10001, 0b10001, 0b01110 },
        '9' => .{ 0b01110, 0b10001, 0b10001, 0b01111, 0b00001, 0b00010, 0b01100 },
        '.' => .{ 0b00000, 0b00000, 0b00000, 0b00000, 0b00000, 0b01100, 0b01100 },
        '-' => .{ 0b00000, 0b00000, 0b00000, 0b11111, 0b00000, 0b00000, 0b00000 },
        '%' => .{ 0b11001, 0b11001, 0b00010, 0b00100, 0b01000, 0b10011, 0b10011 },
        'A' => .{ 0b01110, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001 },
        'C' => .{ 0b01110, 0b10001, 0b10000, 0b10000, 0b10000, 0b10001, 0b01110 },
        'E' => .{ 0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b11111 },
        'F' => .{ 0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b10000 },
        'L' => .{ 0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b11111 },
        'M' => .{ 0b10001, 0b11011, 0b10101, 0b10101, 0b10001, 0b10001, 0b10001 },
        'N' => .{ 0b10001, 0b11001, 0b10101, 0b10011, 0b10001, 0b10001, 0b10001 },
        'O' => .{ 0b01110, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01110 },
        'R' => .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10100, 0b10010, 0b10001 },
        'S' => .{ 0b01111, 0b10000, 0b10000, 0b01110, 0b00001, 0b00001, 0b11110 },
        'T' => .{ 0b11111, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100 },
        'U' => .{ 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01110 },
        'X' => .{ 0b10001, 0b10001, 0b01010, 0b00100, 0b01010, 0b10001, 0b10001 },
        else => null,
    };
}

const t = std.testing;

test "debug overlay previous hidden samples, mode changes, percentiles, reset and count overflow" {
    var overlay = DebugFrameOverlay.init();
    try t.expectEqual(0, overlay.lines().len);
    for (1..101) |ms| overlay.recordFrame(.fromMilliseconds(@intCast(ms)));
    overlay.setMode(.minimal);
    try t.expectEqualStrings("100.0 MS", overlay.lines().get(0));
    overlay.setMode(.full);
    const readout = overlay.lines();
    for ([_][]const u8{ "CUR 100.0 MS", "1%   99.0 MS", "10%  90.0 MS", "MAX 100.0 MS", "FRAMES   100" }, 0..) |line, index|
        try t.expectEqualStrings(line, readout.get(index));
    overlay.resetStats();
    try t.expectEqualStrings("CUR    -- MS", overlay.lines().get(0));
    try t.expectEqualStrings("MAX    -- MS", overlay.lines().get(3));
    try t.expectEqualStrings("FRAMES   100", overlay.lines().get(4));
    overlay.recordFrame(.fromMilliseconds(20));
    try t.expectEqualStrings("CUR  20.0 MS", overlay.lines().get(0));
    try t.expectEqualStrings("FRAMES   101", overlay.lines().get(4));
    overlay.total_frame_count = 99_999;
    try t.expectEqualStrings("FRAMES 99999", overlay.lines().get(4));
    overlay.setMode(.hidden);
    overlay.recordFrame(.zero);
    overlay.setMode(.full);
    try t.expectEqualStrings("FRAMES  LOTS", overlay.lines().get(4));
}

test "debug overlay glyph coverage, ties to even, clamped clock and unbounded width" {
    var overlay: DebugFrameOverlay = .{ .current_mode = .full, .total_frame_count = 100_000 };
    for ([_]?Duration{ null, .zero, .fromNanoseconds(-1), .fromMicroseconds(1), .fromMicroseconds(8_333), .fromMilliseconds(123), .fromSeconds(2), .fromNanoseconds(std.math.maxInt(i96)) }) |duration| {
        if (duration) |sample| overlay.recordFrame(sample);
        const readout = overlay.lines();
        for (0..readout.len) |i| {
            for (readout.get(i)) |char| try t.expect(char == ' ' or glyph(char) != null);
        }
    }
    for ("0123456789%-.") |char| try t.expect(glyph(char) != null);
    overlay.setMode(.minimal);
    overlay.recordFrame(.fromMicroseconds(250));
    try t.expectEqualStrings("  0.2 MS", overlay.lines().get(0));
    overlay.recordFrame(.fromMicroseconds(750));
    try t.expectEqualStrings("  0.8 MS", overlay.lines().get(0));
    overlay.recordFrame(.fromSeconds(2));
    try t.expectEqualStrings("2000.0 MS", overlay.lines().get(0));
}

test "debug overlay randomized ring matches sorted trailing window across wraps" {
    var prng = std.Random.DefaultPrng.init(0x34c24);
    var values: [3400]u16 = undefined;
    var overlay: DebugFrameOverlay = .{ .current_mode = .full };
    for (&values, 0..) |*v, i| {
        v.* = prng.random().uintLessThan(u16, 1500);
        overlay.recordFrame(.fromMilliseconds(v.*));
        if (i % 137 != 0 and i != max_samples and i != values.len - 1) continue;
        var scratch: [max_samples]u16 = undefined;
        const n: usize = @min(i + 1, max_samples);
        const sorted = scratch[0..n];
        @memcpy(sorted, values[i + 1 - n .. i + 1]);
        std.mem.sort(u16, sorted, {}, std.sort.asc(u16));
        const readout = overlay.lines();
        for ([_]u16{ v.*, sorted[(n - 1) * 99 / 100], sorted[(n - 1) * 90 / 100], sorted[n - 1] }, 0..) |expected, row| {
            var buf: [20]u8 = undefined;
            try t.expectEqualStrings(try std.fmt.bufPrint(&buf, "{d:>3}.0 MS", .{expected}), readout.get(row)[4..]);
        }
    }
}

test "debug overlay actual scene clipping, minimum cell and horizontal runs" {
    var scene = Scene.init(t.allocator);
    defer scene.deinit();
    var overlay = DebugFrameOverlay.init();
    const size = g.size(g.px(640), g.px(200));
    try overlay.paint(&scene, size, 1);
    try t.expectEqual(0, scene.quads.items.len);
    overlay.setMode(.minimal);
    try overlay.paint(&scene, size, 0.25);
    const quads = scene.quads.items;
    try t.expectEqual(@as(f32, 104), quads[0].bounds.left().value);
    try t.expectEqual(@as(f32, 4), quads[0].bounds.top().value);
    try t.expectEqual(@as(f32, 52), quads[0].bounds.size.width.value);
    try t.expectEqual(@as(f32, 13), quads[0].bounds.size.height.value);
    try t.expectEqual(color.Background.from(color.rgba(0x000000aa)), quads[0].background);
    // No samples yet. The first two dashes each consist of a single run.
    for (quads[1..3], 0..) |q, index| {
        try t.expectEqual(asFloat(124 + 6 * index), q.bounds.left().value);
        try t.expectEqual(@as(f32, 9), q.bounds.top().value);
        try t.expectEqual(@as(f32, 5), q.bounds.size.width.value);
        try t.expectEqual(@as(f32, 1), q.bounds.size.height.value);
        try t.expectEqual(size.scale(0.25), q.content_mask.bounds.size);
        try t.expectEqual(color.Background.from(color.rgba(0x33ff33ff)), q.background);
    }
    try scene.finish();
    scene.clear();
    try overlay.paint(&scene, .{}, 1);
    try t.expectEqual(0, scene.quads.items.len);
}

test "debug overlay real profiler endDraw and window invalidation boundaries" {
    const Host = struct {
        debug_frame_overlay: DebugFrameOverlay = .{},
        rendered_frame: struct { scene: Scene },
        refreshes: usize = 0,
        pub fn refresh(self: *@This()) void {
            self.refreshes += 1;
        }
        pub fn viewportSize(_: *@This()) Size {
            return g.size(g.px(500), g.px(150));
        }
        pub fn scaleFactor(_: *@This()) f32 {
            return 1.5;
        }
    };
    const Clock = struct {
        ns: i96 = 0,
        pub fn now(self: *const @This()) profiler.Instant {
            return .fromNanoseconds(self.ns);
        }
        pub fn suspendedTime(_: *const @This()) ?Duration {
            return null;
        }
    };
    var clock: Clock = .{};
    var timer = try profiler.WindowProfiler.withClock(t.allocator, 42, .from(&clock));
    defer timer.deinit();
    var window: Host = .{ .rendered_frame = .{ .scene = .init(t.allocator) } };
    defer window.rendered_frame.scene.deinit();
    const Methods = WindowMethods(Host);
    try timer.beginDraw();
    clock.ns += 8_333_333;
    try window.debug_frame_overlay.endDraw(&timer, .fromMilliseconds(16), null, 3);
    try t.expectEqual(0, window.refreshes);
    Methods.cycleDebugFrameOverlayMode(&window);
    try t.expectEqualStrings("  8.3 MS", window.debug_frame_overlay.lines().get(0));
    Methods.cycleDebugFrameOverlayMode(&window);
    try Methods.paintDebugFrameOverlay(&window);
    try t.expect(window.rendered_frame.scene.quads.items.len > 100);
    try t.expectEqual(2, window.refreshes);
    Methods.cycleDebugFrameOverlayMode(&window);
    try t.expectEqual(Mode.hidden, Methods.debugFrameOverlayMode(&window));
    Methods.resetDebugFrameOverlayStats(&window);
    try t.expectEqual(4, window.refreshes);
    try t.expectEqual(0, window.debug_frame_overlay.count);
}

fn sceneFailures(a: std.mem.Allocator) !void {
    var scene = Scene.init(a);
    defer scene.deinit();
    var overlay: DebugFrameOverlay = .{ .current_mode = .full };
    overlay.recordFrame(.fromMilliseconds(17));
    try overlay.paint(&scene, .init(g.px(640), g.px(240)), 1.25);
    try scene.finish();
    try t.expect(scene.quads.items.len > 100);
}

test "debug overlay scene failures propagate and free partial draws" {
    try t.checkAllAllocationFailures(t.allocator, sceneFailures, .{});
}
