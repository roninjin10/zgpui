//! Single-owner frame cache with atomically retained layout handles. Lookup
//! keys borrow the caller's bytes. On a miss one shared copy of the text and
//! font runs backs every width variant and any externally held references.
//! Zig rewrite under Apache-2.0 of crates/gpui/src/text_system/line_layout.rs
//! at zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const Allocator = std.mem.Allocator;
const g = @import("../geometry.zig");
const Pixels = g.Pixels;
const api = @import("../line_layout.zig");
const FontRun = api.FontRun;
const Atomic = std.atomic.Value(usize);

const Key = struct {
    text: []const u8,
    size: Pixels,
    runs: []const FontRun,
    wrap_width: ?Pixels = null,
    max_lines: ?usize = null,
    force_width: ?Pixels = null,
    // Width changes and table growth can hash the same long paragraph
    // several times. Cache only its content digest. Equality always reads
    // the bytes, including when the client's buffer address is unchanged.
    text_hash: u64 = 0,
    const hash_threshold = 256;

    fn reuseText(self: *Key, recent: *const Key) bool {
        if (self.text.len < hash_threshold) return true;
        if (!std.mem.eql(u8, self.text, recent.text)) return false;
        // The retained LineRef, not the movable map, owns these bytes.
        self.text = recent.text;
        self.text_hash = recent.text_hash;
        return true;
    }

    fn bits(p: ?Pixels) ?u32 {
        return if (p) |value| g.canonicalFloatBits(value.value) else null;
    }

    // FontRun is two integers. Keep hashing and comparisons independent of
    // padding if its representation changes in the future.
    fn runBytes(runs: []const FontRun) []const u8 {
        comptime std.debug.assert(std.meta.hasUniqueRepresentation(FontRun));
        return std.mem.sliceAsBytes(runs);
    }

    pub fn eql(_: Context, a: Key, b: Key) bool {
        if (bits(a.size) != bits(b.size) or bits(a.wrap_width) != bits(b.wrap_width) or
            a.max_lines != b.max_lines or bits(a.force_width) != bits(b.force_width) or
            a.runs.len != b.runs.len or !std.mem.eql(u8, a.text, b.text)) return false;
        return std.mem.eql(u8, runBytes(a.runs), runBytes(b.runs));
    }

    pub fn hash(_: Context, key: Key) u64 {
        // Hash each borrowed slice in place, including its length. Tag
        // optional constraints separately so zero and absence stay distinct.
        const presence = [4]u8{
            @intFromBool(key.wrap_width != null),
            @intFromBool(key.force_width != null),
            @intFromBool(key.max_lines != null),
            0,
        };
        const dimensions = [4]u32{
            key.size.bits(),
            bits(key.wrap_width) orelse 0,
            bits(key.force_width) orelse 0,
            @bitCast(presence),
        };
        const wyhash = std.hash.Wyhash.hash;
        const seed = wyhash(key.max_lines orelse 0, std.mem.asBytes(&dimensions));
        if (key.text.len < hash_threshold) return wyhash(wyhash(seed, key.text), runBytes(key.runs));
        const digest = if (key.text_hash == 0) wyhash(0, key.text) else key.text_hash;
        return wyhash(wyhash(seed, std.mem.asBytes(&digest)), runBytes(key.runs));
    }

    const Context = struct {
        pub const eql = Key.eql;
        pub const hash = Key.hash;
    };
};

test "layout keys compare borrowed run contents and preserve optional pixel constraints" {
    const t = std.testing;
    const runs = [_]FontRun{ .{ .len = 1, .font_id = .init(7) }, .{ .len = 2, .font_id = .init(11) } };
    const key = Key{ .text = "abc", .size = g.px(12), .runs = &runs, .wrap_width = g.px(-0.0) };
    var entries: std.HashMapUnmanaged(Key, void, Key.Context, 80) = .empty;
    defer entries.deinit(t.allocator);
    try entries.put(t.allocator, key, {});
    var copy = runs;
    var probe = key;
    probe.runs = &copy;
    probe.wrap_width = g.px(0);
    try t.expect(entries.contains(probe));
    copy[1].font_id = .init(7);
    try t.expect(!entries.contains(probe));
    copy = runs;
    copy[0].len += 1;
    copy[1].len -= 1;
    try t.expect(!entries.contains(probe));
    copy = runs;
    probe.max_lines = 0;
    try t.expect(!entries.contains(probe));
    probe.max_lines = null;
    probe.wrap_width = null;
    try t.expect(!entries.contains(probe));
    probe.force_width = g.px(0);
    try t.expect(!entries.contains(probe));
    probe.force_width = null;
    probe.wrap_width = g.px(0);
    try t.expect(entries.contains(probe));
}

/// Treat layout as immutable. Retain when making an additional long-lived
/// reference. The allocator must outlive all handles, including after eviction.
pub const LineRef = struct {
    allocator: Allocator,
    refs: Atomic = .init(1),
    used: bool = false,
    text: []const u8,
    runs: []const FontRun,
    layout: api.LineLayout,
    plan: ?[]const api.Break = null,

    pub fn retain(self: *LineRef) *LineRef {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *LineRef) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const allocator = self.allocator;
        if (self.plan) |plan| allocator.free(plan);
        self.layout.deinit(allocator);
        allocator.free(self.text);
        allocator.free(self.runs);
        allocator.destroy(self);
    }

    fn wrap(self: *LineRef, width: ?Pixels, max_lines: ?usize, scratch: *api.WrapScratch) !api.WrappedLineLayout {
        var result = api.WrappedLineLayout{ .unwrapped_layout = &self.layout, .wrap_width = width };
        const w = width orelse return result;
        if (max_lines == 1 or self.layout.fits(w)) return result;
        if (self.plan == null) self.plan = try self.layout.wrapPlan(self.allocator, self.text, scratch);
        result.wrap_boundaries = try self.layout.wrap(self.allocator, self.plan.?, w, max_lines);
        return result;
    }
};

/// Retains the unwrapped line and owns the width-specific row boundaries.
pub const WrappedRef = struct {
    refs: Atomic = .init(1),
    used: bool = false,
    line: *LineRef,
    layout: api.WrappedLineLayout,

    pub fn retain(self: *WrappedRef) *WrappedRef {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *WrappedRef) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const allocator = self.line.allocator;
        self.layout.deinit(allocator);
        self.line.release();
        allocator.destroy(self);
    }
};

pub const LineLayoutIndex = struct {
    font_generation: usize = 0,
    lines_index: usize = 0,
    wrapped_lines_index: usize = 0,
};

const Platform = struct {
    context: *anyopaque,
    shape: *const fn (*anyopaque, Allocator, []const u8, Pixels, []const FontRun) anyerror!api.LineLayout,

    fn init(platform: anytype) Platform {
        const T = @TypeOf(platform);
        return .{
            .context = @ptrCast(@constCast(platform)),
            .shape = struct {
                fn shape(ctx: *anyopaque, allocator: Allocator, text: []const u8, size: Pixels, runs: []const FontRun) anyerror!api.LineLayout {
                    const system: T = @ptrCast(@alignCast(ctx));
                    return system.layoutLine(allocator, text, size, runs);
                }
            }.shape,
        };
    }
};

// Entries are stable heap allocations. A single map and one current-use
// flag represent the union of the two frames. Each frame separately records
// every access so replay can start after the first use of a duplicate key.
fn Store(comptime Entry: type) type {
    return struct {
        const Self = @This();
        const Map = std.HashMapUnmanaged(Key, *Entry, Key.Context, std.hash_map.default_max_load_percentage);
        entries: Map = .empty,
        // Use only the map's owned key. Client buffers can change between
        // consecutive calls, even when their addresses remain identical.
        recent_entry: ?Map.Entry = null,
        previous: std.ArrayList(*Entry) = .empty,
        current: std.ArrayList(*Entry) = .empty,

        fn deinit(self: *Self, allocator: Allocator) void {
            var it = self.entries.valueIterator();
            while (it.next()) |entry| entry.*.release();
            self.entries.deinit(allocator);
            self.previous.deinit(allocator);
            self.current.deinit(allocator);
            self.* = .{};
        }

        fn record(self: *Self, entry: *Entry) void {
            entry.used = true;
            self.current.appendAssumeCapacity(entry);
        }

        fn hit(self: *Self, allocator: Allocator, entry: *Entry) !?*Entry {
            try self.current.ensureUnusedCapacity(allocator, 1);
            self.record(entry);
            return entry.retain();
        }

        fn lookup(self: *Self, allocator: Allocator, key: *Key) !?*Entry {
            if (self.recent_entry) |entry| {
                if (key.reuseText(entry.key_ptr) and Key.eql(.{}, entry.key_ptr.*, key.*))
                    return self.hit(allocator, entry.value_ptr.*);
            }
            if (key.text.len >= Key.hash_threshold and key.text_hash == 0)
                key.text_hash = std.hash.Wyhash.hash(0, key.text);
            const entry = self.entries.getEntry(key.*) orelse return null;
            self.recent_entry = entry;
            return self.hit(allocator, entry.value_ptr.*);
        }

        fn insert(self: *Self, allocator: Allocator, key: Key, entry: *Entry) !void {
            // Reserve both slots after platform dispatch. Nested layout can
            // grow the table, consume the last use slot or rotate frames.
            try self.current.ensureUnusedCapacity(allocator, 1);
            self.recent_entry = null;
            try self.entries.ensureUnusedCapacity(allocator, 1);
            const slot = self.entries.getOrPutAssumeCapacity(key);
            std.debug.assert(!slot.found_existing);
            slot.value_ptr.* = entry.retain();
            self.recent_entry = .{ .key_ptr = slot.key_ptr, .value_ptr = slot.value_ptr };
            self.record(entry);
        }

        fn finish(self: *Self, allocator: Allocator) void {
            self.recent_entry = null;
            var it = self.entries.iterator();
            while (it.next()) |entry| {
                const value = entry.value_ptr.*;
                if (!value.used and value.refs.load(.acquire) == 1) {
                    self.entries.removeByPtr(entry.key_ptr);
                    value.release();
                } else value.used = false;
            }
            const recent = @max(self.current.items.len, self.previous.items.len);
            std.mem.swap(std.ArrayList(*Entry), &self.current, &self.previous);
            self.current.clearRetainingCapacity();
            if (self.current.capacity > @max(1024, recent *| 4)) {
                self.current.clearAndFree(allocator);
                self.current.ensureTotalCapacityPrecise(allocator, recent) catch {};
            }
            if (self.entries.capacity() > @max(1024, @max(self.entries.count(), recent) *| 4)) {
                // Shrinking is optional. Preserve the map on allocation failure.
                const compact = self.entries.clone(allocator) catch return;
                self.entries.deinit(allocator);
                self.entries = compact;
            }
        }
    };
}

/// The platform and generation counter are borrowed. Platform.layoutLine
/// receives (allocator, text, font_size, runs) and returns an owned LineLayout
/// or an error union containing one. Only retained handles cross threads.
pub const LineLayoutCache = struct {
    allocator: Allocator,
    platform: Platform,
    font_generation: *const Atomic,
    cached_generation: usize,
    lines: Store(LineRef) = .{},
    wrapped_lines: Store(WrappedRef) = .{},
    scratch: api.WrapScratch = .{},
    pending: ?*const Pending = null,

    // Stack links only live during synchronous shaping. The owned key
    // slices stay valid even if a callback replaces both frame stores.
    const Pending = struct {
        parent: ?*const Pending,
        generation: usize,
        key: *const Key,
    };

    pub fn init(allocator: Allocator, platform: anytype, font_generation: *const Atomic) LineLayoutCache {
        return .{
            .allocator = allocator,
            .platform = .init(platform),
            .font_generation = font_generation,
            .cached_generation = font_generation.load(.acquire),
        };
    }

    pub fn deinit(self: *LineLayoutCache) void {
        self.wrapped_lines.deinit(self.allocator);
        self.lines.deinit(self.allocator);
        self.scratch.deinit(self.allocator);
        self.* = undefined;
    }

    fn syncGeneration(self: *LineLayoutCache) void {
        const generation = self.font_generation.load(.acquire);
        if (generation == self.cached_generation) return;
        self.wrapped_lines.deinit(self.allocator);
        self.lines.deinit(self.allocator);
        self.cached_generation = generation;
    }

    pub fn layoutIndex(self: *LineLayoutCache) LineLayoutIndex {
        self.syncGeneration();
        return .{
            .font_generation = self.cached_generation,
            .lines_index = self.lines.current.items.len,
            .wrapped_lines_index = self.wrapped_lines.current.items.len,
        };
    }

    /// Replay a half-open range of the previous frame's uses. Ranges
    /// recorded before a font installation are ignored.
    pub fn reuseLayouts(self: *LineLayoutCache, start: LineLayoutIndex, end: LineLayoutIndex) !void {
        self.syncGeneration();
        if (start.font_generation != self.cached_generation or end.font_generation != self.cached_generation) return;
        if (start.lines_index > end.lines_index or end.lines_index > self.lines.previous.items.len or
            start.wrapped_lines_index > end.wrapped_lines_index or end.wrapped_lines_index > self.wrapped_lines.previous.items.len)
            return error.InvalidLayoutRange;
        const lines = self.lines.previous.items[start.lines_index..end.lines_index];
        const wrapped = self.wrapped_lines.previous.items[start.wrapped_lines_index..end.wrapped_lines_index];
        try self.lines.current.ensureUnusedCapacity(self.allocator, lines.len);
        try self.wrapped_lines.current.ensureUnusedCapacity(self.allocator, wrapped.len);
        for (lines) |line| self.lines.record(line);
        for (wrapped) |line| self.wrapped_lines.record(line);
    }

    pub fn truncateLayouts(self: *LineLayoutCache, index: LineLayoutIndex) void {
        self.syncGeneration();
        if (index.font_generation != self.cached_generation) return;
        self.lines.current.shrinkRetainingCapacity(@min(index.lines_index, self.lines.current.items.len));
        self.wrapped_lines.current.shrinkRetainingCapacity(@min(index.wrapped_lines_index, self.wrapped_lines.current.items.len));
    }

    pub fn finishFrame(self: *LineLayoutCache) void {
        self.syncGeneration();
        // Evict wrapped entries first so unused base layouts can expire too.
        self.wrapped_lines.finish(self.allocator);
        self.lines.finish(self.allocator);
    }

    pub fn lastFrameWrappedLineCount(self: *const LineLayoutCache) usize {
        return self.wrapped_lines.previous.items.len;
    }

    /// Return a retained line. A lookup hit does not copy any text or runs.
    pub fn layoutLine(self: *LineLayoutCache, text: []const u8, size: Pixels, runs: []const FontRun, force_width: ?Pixels) !*LineRef {
        self.syncGeneration();
        return self.base(text, size, runs, force_width);
    }

    fn base(self: *LineLayoutCache, text: []const u8, size: Pixels, runs: []const FontRun, force_width: ?Pixels) !*LineRef {
        var key = Key{ .text = text, .size = size, .runs = runs, .force_width = force_width };
        const a = self.allocator;
        if (try self.lines.lookup(a, &key)) |line| return line;
        var active = self.pending;
        while (active) |other| : (active = other.parent) {
            if (other.generation == self.cached_generation and Key.eql(.{}, key, other.key.*))
                return error.LayoutInProgress;
        }
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        key.text = try a.dupe(u8, text);
        errdefer a.free(key.text);
        key.runs = try a.dupe(FontRun, runs);
        errdefer a.free(key.runs);
        const line = try a.create(LineRef);
        errdefer a.destroy(line);
        const pending = Pending{ .parent = self.pending, .generation = self.cached_generation, .key = &key };
        self.pending = &pending;
        defer self.pending = pending.parent;
        line.* = .{
            .allocator = a,
            .text = key.text,
            .runs = key.runs,
            .layout = try self.platform.shape(self.platform.context, a, key.text, size, key.runs),
        };
        errdefer line.layout.deinit(a);
        if (force_width) |w| line.layout.applyForceWidth(w);
        // The caller still owns its result if nested layout switched font
        // generations. Keep it out of the new generation's cache and replay.
        if (self.cached_generation == pending.generation) try self.lines.insert(a, key, line);
        return line;
    }

    /// Return a retained width-specific layout. Plans are computed lazily
    /// and reused across widths, line limits and frames.
    pub fn layoutWrappedLine(self: *LineLayoutCache, text: []const u8, size: Pixels, runs: []const FontRun, width: ?Pixels, max_lines: ?usize) !*WrappedRef {
        self.syncGeneration();
        var key = Key{ .text = text, .size = size, .runs = runs, .wrap_width = width, .max_lines = max_lines };
        const a = self.allocator;
        if (try self.wrapped_lines.lookup(a, &key)) |entry| return entry;
        const generation = self.cached_generation;
        const line = try self.base(key.text, size, runs, null);
        errdefer line.release();
        key.text = line.text;
        key.runs = line.runs;
        const result = try a.create(WrappedRef);
        errdefer a.destroy(result);
        result.* = .{ .line = line, .layout = try line.wrap(width, max_lines, &self.scratch) };
        errdefer result.layout.deinit(a);
        if (self.cached_generation == generation) try self.wrapped_lines.insert(a, key, result);
        return result;
    }
};

test "nested misses can rotate frames and detect an indirect shaping cycle" {
    const t = std.testing;
    const Backend = struct {
        cache: *LineLayoutCache = undefined,
        calls: usize = 0,

        pub fn layoutLine(self: *@This(), _: Allocator, bytes: []const u8, size: Pixels, runs: []const FontRun) anyerror!api.LineLayout {
            self.calls += 1;
            if (std.mem.eql(u8, bytes, "outer")) {
                const inner = try self.cache.layoutWrappedLine("inner", size, runs, null, null);
                defer inner.release();
                self.cache.finishFrame();
            } else {
                // A different wrap width still recurses into the same base.
                try t.expectError(error.LayoutInProgress, self.cache.layoutWrappedLine("outer", size, runs, g.px(20), null));
            }
            return .{ .len = bytes.len, .font_size = size };
        }
    };
    var generation: Atomic = .init(0);
    var backend: Backend = .{};
    var cache = LineLayoutCache.init(t.allocator, &backend, &generation);
    defer cache.deinit();
    backend.cache = &cache;
    const outer = try cache.layoutWrappedLine("outer", g.px(14), &.{}, null, null);
    defer outer.release();
    try t.expect(cache.pending == null);
    try t.expectEqual(2, backend.calls);
    try t.expectEqual(1, cache.layoutIndex().lines_index);
    try t.expectEqual(1, cache.layoutIndex().wrapped_lines_index);
    try t.expect(cache.wrapped_lines.current.items[0] == outer);
    try cache.reuseLayouts(.{}, cache.layoutIndex());
    try t.expectEqualStrings("inner", cache.lines.current.items[1].text);
    try t.expect(cache.wrapped_lines.current.items[1].line == cache.lines.current.items[1]);
}

test "layout crossing a nested font generation change stays owned and uncached" {
    const t = std.testing;
    const Backend = struct {
        cache: *LineLayoutCache = undefined,
        generation: Atomic = .init(0),
        calls: usize = 0,

        pub fn layoutLine(self: *@This(), _: Allocator, bytes: []const u8, size: Pixels, runs: []const FontRun) anyerror!api.LineLayout {
            self.calls += 1;
            const width = g.px(@floatFromInt(self.calls));
            if (self.calls == 1) {
                self.generation.store(1, .release);
                const fresh = try self.cache.layoutWrappedLine(bytes, size, runs, null, null);
                fresh.release();
            }
            return .{ .len = bytes.len, .font_size = size, .width = width };
        }
    };
    var backend: Backend = .{};
    var cache = LineLayoutCache.init(t.allocator, &backend, &backend.generation);
    defer cache.deinit();
    backend.cache = &cache;
    const old = try cache.layoutWrappedLine("line", g.px(14), &.{}, null, null);
    defer old.release();
    try t.expectEqual(g.px(1), old.line.layout.width);
    try t.expectEqual(1, old.refs.load(.acquire));
    try t.expectEqual(1, old.line.refs.load(.acquire));
    try t.expectEqual(1, cache.layoutIndex().lines_index);
    try t.expectEqual(1, cache.layoutIndex().wrapped_lines_index);
    const current = try cache.layoutWrappedLine("line", g.px(14), &.{}, null, null);
    defer current.release();
    try t.expectEqual(g.px(2), current.line.layout.width);
    try t.expect(current == cache.wrapped_lines.current.items[0]);
    try t.expect(current.line == cache.lines.current.items[0]);
    try t.expectEqual(2, backend.calls);
}

test "long paragraph hashes survive width churn, client edits, font mutations and map growth" {
    const t = std.testing;
    const PlatformStub = struct {
        calls: usize = 0,

        pub fn layoutLine(self: *@This(), _: Allocator, bytes: []const u8, size: Pixels, _: []const FontRun) api.LineLayout {
            self.calls += 1;
            return .{ .len = bytes.len, .font_size = size };
        }
    };
    var generation: Atomic = .init(0);
    var platform: PlatformStub = .{};
    var cache = LineLayoutCache.init(t.allocator, &platform, &generation);
    defer cache.deinit();
    var text: [Key.hash_threshold * 3]u8 = @splat('a');
    var runs = [_]FontRun{.{ .len = text.len, .font_id = .init(1) }};
    const first = try cache.layoutWrappedLine(&text, g.px(14), &runs, g.px(80), null);
    defer first.release();
    for (0..96) |i| {
        const w = g.px(@floatFromInt(i + 81));
        const next = try cache.layoutWrappedLine(&text, g.px(14), &runs, w, if (i % 2 == 0) 2 else null);
        defer next.release();
        try t.expect(next.line == first.line);
        const stored = cache.wrapped_lines.recent_entry.?.key_ptr.*;
        try t.expectEqual(std.hash.Wyhash.hash(0, &text), stored.text_hash);
        var fresh = stored;
        fresh.text_hash = 0;
        try t.expectEqual(Key.hash(.{}, fresh), Key.hash(.{}, stored));
    }
    try t.expectEqual(1, platform.calls);
    text[text.len - 1] = 'b';
    const edited = try cache.layoutWrappedLine(&text, g.px(14), &runs, g.px(80), null);
    defer edited.release();
    try t.expect(edited != first and edited.line != first.line);
    try t.expectEqual('a', first.line.text[text.len - 1]);
    try t.expectEqual('b', edited.line.text[text.len - 1]);
    text[text.len - 1] = 'a';
    const restored = try cache.layoutWrappedLine(&text, g.px(14), &runs, g.px(80), null);
    defer restored.release();
    try t.expect(restored == first);
    runs[0].font_id = .init(2);
    const changed = try cache.layoutWrappedLine(&text, g.px(14), &runs, g.px(80), null);
    defer changed.release();
    try t.expect(changed.line != first.line);
    generation.store(1, .release);
    const reloaded = try cache.layoutWrappedLine(&text, g.px(14), &runs, g.px(80), null);
    defer reloaded.release();
    try t.expect(changed.line != reloaded.line);
    try t.expectEqual(4, platform.calls);
}
