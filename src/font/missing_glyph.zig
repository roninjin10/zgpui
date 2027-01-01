//! Missing glyph data and reporting interface. Zig rewrite under Apache-2.0
//! of crates/gpui/src/text_system.rs, through MissingGlyphSink.
const std = @import("std");
const font = @import("../font.zig");
const Allocator = std.mem.Allocator;
const testing = std.testing;

/// Spacing required of the replacement font.
pub const FallbackFontClass = enum {
    proportional,
    monospace,

    pub const default: FallbackFontClass = .proportional;
};

/// One unresolved extended grapheme cluster. Equality includes the run class.
pub const MissingGlyph = struct {
    grapheme: []const u8,
    font_class: FallbackFontClass,

    /// Borrow the UTF-8 cluster for the lifetime of this report.
    pub fn init(grapheme: []const u8, font_class: FallbackFontClass) MissingGlyph {
        return .{ .grapheme = grapheme, .font_class = font_class };
    }

    pub fn clone(self: MissingGlyph, allocator: Allocator) Allocator.Error!MissingGlyph {
        return .init(try allocator.dupe(u8, self.grapheme), self.font_class);
    }

    /// Release a cloned report.
    pub fn deinit(self: *MissingGlyph, allocator: Allocator) void {
        allocator.free(self.grapheme);
        self.* = undefined;
    }

    /// Release the reports and outer slice returned by forTextIndices.
    pub fn deinitMany(allocator: Allocator, reports: []MissingGlyph) void {
        for (reports) |*report| report.deinit(allocator);
        allocator.free(reports);
    }

    pub fn eql(self: MissingGlyph, other: MissingGlyph) bool {
        return self.font_class == other.font_class and std.mem.eql(u8, self.grapheme, other.grapheme);
    }

    pub fn hash(self: MissingGlyph) u64 {
        return std.hash.Wyhash.hash(@backingInt(self.font_class), self.grapheme);
    }

    pub const Context = font.HashContext(MissingGlyph);

    /// Report each affected cluster once in text order. The first missing
    /// byte within a cluster selects the run even if it is a combining mark.
    /// Runs can be any slice of structs with len (bytes) and font_id (FontId).
    /// Pass a function (FontId) -> FallbackFontClass or an object with a
    /// fontClass(id) method. The returned reports own their text.
    pub fn forTextIndices(
        allocator: Allocator,
        text: []const u8,
        font_runs: anytype,
        missing_text_indices: []const usize,
        font_class: anytype,
    ) ![]MissingGlyph {
        if (missing_text_indices.len == 0) return &.{};
        var clusters = try font.GraphemeIterator.init(text);
        const indices = try allocator.dupe(usize, missing_text_indices);
        defer allocator.free(indices);
        std.mem.sortUnstable(usize, indices, {}, std.sort.asc(usize));

        var reports: std.ArrayList(MissingGlyph) = .empty;
        errdefer {
            for (reports.items) |*report| report.deinit(allocator);
            reports.deinit(allocator);
        }
        var run_index: usize = 0;
        var run_end: usize = if (font_runs.len > 0) font_runs[0].len else 0;
        var next: usize = 0;
        while (next < indices.len) {
            const cluster = clusters.next() orelse break;
            const index = indices[next];
            if (index >= clusters.offset()) continue;
            while (run_end <= index and run_index + 1 < font_runs.len) {
                run_index += 1;
                run_end +|= font_runs[run_index].len;
            }
            const class: FallbackFontClass = if (font_runs.len == 0)
                .proportional
            else if (comptime isFunction(@TypeOf(font_class)))
                font_class(font_runs[run_index].font_id)
            else
                font_class.fontClass(font_runs[run_index].font_id);
            try reports.ensureUnusedCapacity(allocator, 1);
            reports.appendAssumeCapacity(try MissingGlyph.init(cluster, class).clone(allocator));
            // This also consumes duplicate and interior UTF-8 byte indices.
            while (next < indices.len and indices[next] < clusters.offset()) next += 1;
        }
        return reports.toOwnedSlice(allocator);
    }

    fn isFunction(comptime T: type) bool {
        return switch (@typeInfo(T)) {
            .@"fn" => true,
            .pointer => |ptr| @typeInfo(ptr.child) == .@"fn",
            else => false,
        };
    }
};

/// A thread-safe receiver supplied by the text system. The context must
/// outlive all calls and synchronize shared access. Each call transfers
/// ownership of the batch, including the strings, to report_fn. The receiver
/// must release even discarded reports using the supplied allocator.
pub const MissingGlyphSink = struct {
    context: *anyopaque,
    report_fn: *const fn (*anyopaque, Allocator, []MissingGlyph) void,
    retain_fn: ?*const fn (*anyopaque) void = null,
    release_fn: ?*const fn (*anyopaque) void = null,

    /// Shaping owns the batches. Transfer them to the consumer only after
    /// releasing the backend lock, since delivery may wake another shaper.
    pub const Pending = struct {
        target: ?MissingGlyphSink = null,
        first: ?Batch = null,
        more: std.ArrayList(Batch) = .empty,
        const Batch = struct { owner: Allocator, items: []MissingGlyph };

        pub fn capture(self: *Pending, receiver: ?MissingGlyphSink) ?MissingGlyphSink {
            const sink = receiver orelse return null;
            self.target = sink;
            if (sink.retain_fn) |retain| retain(sink.context);
            return .{ .context = self, .report_fn = collect };
        }

        fn collect(ptr: *anyopaque, owner: Allocator, items: []MissingGlyph) void {
            const self: *Pending = @ptrCast(@alignCast(ptr));
            const batch = Batch{ .owner = owner, .items = items };
            // Single-paragraph shaping only needs one batch. Use one stable
            // allocator for the queue even if later batches have other owners.
            if (self.first) |first| {
                self.more.append(first.owner, batch) catch MissingGlyph.deinitMany(owner, items);
            } else self.first = batch;
        }

        pub fn flush(self: *Pending) void {
            const sink = self.target orelse return;
            var pending = self.*;
            self.* = .{};
            defer if (sink.release_fn) |release| release(sink.context);
            const first = pending.first orelse return;
            defer pending.more.deinit(first.owner);
            sink.report(first.owner, first.items);
            for (pending.more.items) |batch| sink.report(batch.owner, batch.items);
        }
    };

    /// Compare the registration, including the callback when a context
    /// provides more than one receiver.
    pub fn matches(self: MissingGlyphSink, current: ?MissingGlyphSink) bool {
        const other = current orelse return false;
        return self.context == other.context and self.report_fn == other.report_fn;
    }

    pub fn report(self: MissingGlyphSink, allocator: Allocator, reports: []MissingGlyph) void {
        self.report_fn(self.context, allocator, reports);
    }
};

/// Receiver-side state for one font generation. The set borrows keys from
/// the FIFO ring, which owns each unique grapheme exactly once. A receiver
/// calls reset on generation changes and ignores reports from older fonts.
/// The async channel and its synchronization belong to the text system.
pub const MissingGlyphState = struct {
    reported: std.HashMapUnmanaged(MissingGlyph, void, MissingGlyph.Context, 80) = .empty,
    reported_order: std.ArrayList(MissingGlyph) = .empty,
    oldest: usize = 0,
    generation: usize = 0,

    pub fn deinit(self: *MissingGlyphState, allocator: Allocator) void {
        self.reset(allocator, 0);
        self.reported.deinit(allocator);
        self.reported_order.deinit(allocator);
        self.* = .{};
    }

    pub fn reset(self: *MissingGlyphState, allocator: Allocator, generation: usize) void {
        self.reported.clearRetainingCapacity();
        for (self.reported_order.items) |*report| report.deinit(allocator);
        self.reported_order.clearRetainingCapacity();
        self.oldest = 0;
        self.generation = generation;
    }

    /// Returns true for a new report. Repeats leave FIFO order untouched.
    /// Allocation failure preserves all previous entries and their order.
    pub fn record(self: *MissingGlyphState, allocator: Allocator, report: MissingGlyph) Allocator.Error!bool {
        if (self.reported.contains(report)) return false;
        const full = self.reported_order.items.len == font.MAX_REPORTED_MISSING_GLYPHS;
        if (!full) {
            try self.reported_order.ensureUnusedCapacity(allocator, 1);
            try self.reported.ensureUnusedCapacity(allocator, 1);
        }
        const owned = try report.clone(allocator);
        if (full) {
            const expired = &self.reported_order.items[self.oldest];
            const removed = self.reported.remove(expired.*);
            std.debug.assert(removed);
            expired.deinit(allocator);
            expired.* = owned;
            self.oldest = (self.oldest + 1) % font.MAX_REPORTED_MISSING_GLYPHS;
        } else {
            self.reported_order.appendAssumeCapacity(owned);
        }
        self.reported.putAssumeCapacityNoClobber(owned, {});
        return true;
    }
};

const TestRun = struct { len: usize, font_id: font.FontId };

fn testFontClass(font_id: font.FontId) FallbackFontClass {
    return if (font_id.value == 1) .monospace else .proportional;
}

fn testMissingAllocations(allocator: Allocator) !void {
    const text = "x\u{301}ab\u{301}";
    const runs = [_]TestRun{
        .{ .len = "x\u{301}".len, .font_id = .init(0) },
        .{ .len = "ab\u{301}".len, .font_id = .init(1) },
    };
    const b_mark = "x\u{301}ab".len;
    const missing = try MissingGlyph.forTextIndices(allocator, text, &runs, &.{ b_mark, 0, 1, b_mark }, testFontClass);
    defer MissingGlyph.deinitMany(allocator, missing);
    try testing.expectEqual(2, missing.len);
    try testing.expect(missing[0].eql(.init("x\u{301}", .proportional)));
    try testing.expect(missing[1].eql(.init("b\u{301}", .monospace)));
    try testing.expectEqual(missing[1].hash(), MissingGlyph.init("b\u{301}", .monospace).hash());
}

test "missing glyphs are reported once per cluster with their run class and clean up on failure" {
    try testing.checkAllAllocationFailures(testing.allocator, testMissingAllocations, .{});
}

test "the first missing byte selects the run, short run lists extend and invalid indices are ignored" {
    const runs = [_]TestRun{
        .{ .len = 1, .font_id = .init(0) },
        .{ .len = 0, .font_id = .init(0) },
        .{ .len = 1, .font_id = .init(1) },
    };
    const Resolver = struct {
        calls: usize = 0,
        pub fn fontClass(self: *@This(), id: font.FontId) FallbackFontClass {
            self.calls += 1;
            return testFontClass(id);
        }
    };
    var resolver: Resolver = .{};
    const input = "b\u{301}👩🏽‍💻xx";
    const batch = try MissingGlyph.forTextIndices(testing.allocator, input, &runs, &.{ 2, 5, 8, input.len - 1, input.len - 2, input.len, 999 }, &resolver);
    const Receiver = struct {
        count: usize = 0,
        fn receive(ptr: *anyopaque, allocator: Allocator, reports: []MissingGlyph) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.count += reports.len;
            MissingGlyph.deinitMany(allocator, reports);
        }
    };
    var receiver: Receiver = .{};
    const sink: MissingGlyphSink = .{ .context = &receiver, .report_fn = Receiver.receive };
    errdefer MissingGlyph.deinitMany(testing.allocator, batch);
    try testing.expectEqual(4, batch.len);
    try testing.expectEqual(4, resolver.calls);
    try testing.expect(batch[0].eql(.init("b\u{301}", .monospace)));
    try testing.expect(batch[1].eql(.init("👩🏽‍💻", .monospace)));
    try testing.expect(batch[2].eql(batch[3]));
    sink.report(testing.allocator, batch);
    std.debug.assert(receiver.count == 4);
}

test "no runs default to proportional, empty input and malformed UTF-8" {
    const runs: []const TestRun = &.{};
    const a = testing.allocator;
    const batch = try MissingGlyph.forTextIndices(a, "🇳🇿", &[_]TestRun{}, &.{ 0, 6 }, testFontClass);
    defer MissingGlyph.deinitMany(a, batch);
    try testing.expectEqual(1, batch.len);
    try testing.expect(batch[0].eql(.init("🇳🇿", .proportional)));
    try testing.expectError(error.InvalidUtf8, MissingGlyph.forTextIndices(a, "\xff", runs, &.{0}, testFontClass));
    try testing.expectEqual(0, (try MissingGlyph.forTextIndices(a, "", runs, &.{0}, testFontClass)).len);
    try testing.expectEqual(0, (try MissingGlyph.forTextIndices(a, "abc", runs, &.{}, testFontClass)).len);
}

test "retained reports are bounded, ordered by first appearance and reset by generation" {
    const a = testing.allocator;
    var state: MissingGlyphState = .{};
    defer state.deinit(a);
    var buf: [16]u8 = undefined;
    for (0..font.MAX_REPORTED_MISSING_GLYPHS) |i| {
        try testing.expect(try state.record(a, .init(try std.fmt.bufPrint(&buf, "{d}", .{i}), .proportional)));
    }
    const oldest = MissingGlyph.init("0", .proportional);
    try testing.expect(!try state.record(a, oldest));
    const newest = MissingGlyph.init("newest", .monospace);
    try testing.expect(try state.record(a, newest));
    try testing.expect(!state.reported.contains(oldest));
    try testing.expect(state.reported.contains(newest));
    try testing.expect(try state.record(a, .init("newest", .proportional)));
    try testing.expectEqual(font.MAX_REPORTED_MISSING_GLYPHS, state.reported.count());
    try testing.expectEqual(font.MAX_REPORTED_MISSING_GLYPHS, state.reported_order.items.len);
    state.reset(a, 3);
    try testing.expectEqual(0, state.reported.count());
    try testing.expectEqual(3, state.generation);
    try testing.expect(try state.record(a, newest));
}

fn testStateAllocations(a: Allocator) !void {
    var state: MissingGlyphState = .{};
    defer state.deinit(a);
    try testing.expect(try state.record(a, .init("x", .monospace)));
    try testing.expect(try state.record(a, .init("y", .monospace)));
}

test "missing glyph state releases partial storage on allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, testStateAllocations, .{});
}

test "random byte-index reports agree with a per-cluster reference over split runs" {
    const groups = [_][]const u8{ "a", "b\u{301}", "👩🏿‍🔧", "🇯🇵", "\r\n", "कि", "한", "a" };
    const text = comptime blk: {
        var joined: []const u8 = "";
        for (groups) |group| joined = joined ++ group;
        break :blk joined;
    };
    var prng = std.Random.DefaultPrng.init(0x47524150);
    const random = prng.random();
    for (0..300) |_| {
        var runs: [8]TestRun = undefined;
        for (&runs) |*run| {
            run.* = .{ .len = random.uintLessThan(usize, 10), .font_id = .init(random.uintLessThan(usize, 2)) };
        }
        var indices: [32]usize = undefined;
        for (&indices) |*index| index.* = random.uintLessThan(usize, text.len + 8);
        const selected = indices[0..random.uintLessThan(usize, indices.len + 1)];
        const reports = try MissingGlyph.forTextIndices(testing.allocator, text, &runs, selected, &testFontClass);
        defer MissingGlyph.deinitMany(testing.allocator, reports);
        var count: usize = 0;
        var start: usize = 0;
        for (groups) |group| {
            defer start += group.len;
            var first: usize = text.len;
            for (selected) |index| {
                if (index >= start and index < start + group.len) first = @min(first, index);
            }
            if (first == text.len) continue;
            var end: usize = 0;
            for (runs, 0..) |run, i| {
                end += run.len;
                if (end > first or i == runs.len - 1) {
                    try testing.expect(count < reports.len);
                    try testing.expect(reports[count].eql(.init(group, testFontClass(run.font_id))));
                    count += 1;
                    break;
                }
            }
        }
        try testing.expectEqual(count, reports.len);
    }
}

test "pending reports deliver a single batch without allocating and release the sink once" {
    const Receiver = struct {
        pins: usize = 0,
        deliveries: usize = 0,
        fn pin(ctx: *anyopaque) void {
            const r: *@This() = @ptrCast(@alignCast(ctx));
            r.pins += 1;
        }
        fn unpin(ctx: *anyopaque) void {
            const r: *@This() = @ptrCast(@alignCast(ctx));
            r.pins -= 1;
        }
        fn report(ctx: *anyopaque, a: Allocator, items: []MissingGlyph) void {
            const r: *@This() = @ptrCast(@alignCast(ctx));
            std.debug.assert(r.pins == 1);
            r.deliveries += 1;
            MissingGlyph.deinitMany(a, items);
        }
    };
    var receiver: Receiver = .{};
    var pending: MissingGlyphSink.Pending = .{};
    const sink = MissingGlyphSink{ .context = &receiver, .report_fn = Receiver.report, .retain_fn = Receiver.pin, .release_fn = Receiver.unpin };
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 2 });
    const a = failing.allocator();
    const batch = try a.alloc(MissingGlyph, 1);
    batch[0] = try MissingGlyph.init("x", .proportional).clone(a);
    const output = pending.capture(sink).?;
    output.report(a, batch);
    try testing.expectEqual(0, receiver.deliveries);
    pending.flush();
    try testing.expectEqual(1, receiver.deliveries);
    try testing.expectEqual(0, receiver.pins);
    pending.flush();
    const next = pending.capture(sink).?;
    next.report(testing.allocator, &.{});
    for (0..11) |_| next.report(a, &.{});
    pending.flush();
    try testing.expectEqual(13, receiver.deliveries);
    try testing.expectEqual(0, receiver.pins);
}
