//! DirectWrite text layout and renderer callbacks. Zig rewrite under
//! Apache-2.0 of crates/gpui_platform_windows/src/direct_write.rs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const l = @import("../line_layout.zig");
const d = @import("native.zig");
const fonts = @import("fonts.zig");
const direction = @import("direction.zig");
const px = g.px;

const TabKey = struct { id: f.FontId, size: u32 };
const Requested = struct { end: u32, id: f.FontId };
const Order = struct {
    left: f32,
    source: usize,

    fn less(_: void, x: Order, y: Order) bool {
        if (x.left != y.left) return x.left < y.left;
        return x.source < y.source;
    }
};

/// Shared under the layout lock. All returned glyphs are independent of
/// this storage and may be used after a subsequent layout.
pub const Scratch = struct {
    tabs: std.AutoHashMapUnmanaged(TabKey, f32) = .empty,
    wide: std.ArrayList(u16) = .empty,
    offsets: std.ArrayList(usize) = .empty,
    byte_len: usize = 0,
    starts: std.ArrayList(usize) = .empty,
    order: std.ArrayList(Order) = .empty,
    requested: std.ArrayList(Requested) = .empty,
    segments: std.ArrayList(l.FontRun) = .empty,

    pub fn deinit(self: *Scratch, a: Allocator) void {
        self.tabs.deinit(a);
        self.wide.deinit(a);
        self.offsets.deinit(a);
        self.starts.deinit(a);
        self.order.deinit(a);
        self.requested.deinit(a);
        self.segments.deinit(a);
        self.* = .{};
    }

    fn encode(self: *Scratch, a: Allocator, text: []const u8) !void {
        if (text.len > std.math.maxInt(u32)) return error.TextTooLong;
        self.byte_len = text.len;
        self.offsets.clearRetainingCapacity();
        try self.wide.resize(a, text.len);
        const len = try std.unicode.utf8ToUtf16Le(self.wide.items, text);
        self.wide.items.len = len;
        if (len == text.len) return;
        // A position between surrogate halves rounds forward to the end
        // of that scalar, just like the original StringIndexConverter.
        try self.offsets.ensureTotalCapacity(a, len + 1);
        self.offsets.appendAssumeCapacity(0);
        var it = std.unicode.Utf8View.initUnchecked(text).iterator();
        while (it.nextCodepointSlice()) |bytes| {
            self.offsets.appendAssumeCapacity(it.i);
            if (bytes.len == 4) self.offsets.appendAssumeCapacity(it.i);
        }
    }

    fn byteIndex(self: *const Scratch, pos: usize) usize {
        if (self.offsets.items.len == 0) return @min(pos, self.byte_len);
        if (pos >= self.offsets.items.len) return self.byte_len;
        return self.offsets.items[pos];
    }

    fn requestedAt(self: *const Scratch, pos: u32) ?f.FontId {
        const spans = self.requested.items;
        var low: usize = 0;
        var high = spans.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (pos < spans[mid].end) high = mid else low = mid + 1;
        }
        return if (low == spans.len) null else spans[low].id;
    }

    fn clusterStarts(self: *Scratch, a: Allocator, clusters: []const u16, count: usize) ![]const usize {
        try self.starts.resize(a, count);
        const unset = std.math.maxInt(usize);
        @memset(self.starts.items, unset);
        for (clusters, 0..) |glyph, i| {
            if (glyph < count) self.starts.items[glyph] = @min(self.starts.items[glyph], i);
        }
        var prev: usize = 0;
        for (self.starts.items) |*value| {
            if (value.* == unset) value.* = prev else prev = value.*;
        }
        return self.starts.items;
    }

    fn tabInterval(self: *Scratch, state: *fonts.State, id: f.FontId, size: g.Pixels) !f32 {
        const key = TabKey{ .id = id, .size = size.bits() };
        if (self.tabs.get(key)) |interval| return interval;
        const base = try state.get(id);
        const space = try fonts.glyphForChar(base.face, ' ');
        const advance: f32 = @floatFromInt((try fonts.glyphMetrics(base.face, space)).width);
        const em: f32 = @floatFromInt(base.metrics.units_per_em);
        const interval = size.value * (4 * advance / em);
        try self.tabs.put(state.allocator, key, interval);
        return interval;
    }
};

fn nullable(comptime T: type, ptr: ?[*]const T, count: usize) ![]const T {
    if (count == 0) return &.{};
    return (ptr orelse return error.InvalidNativeRun)[0..count];
}

fn glyphLess(_: void, lhs: l.ShapedGlyph, rhs: l.ShapedGlyph) bool {
    return lhs.position.x.value < rhs.position.x.value;
}

const Context = struct {
    state: *fonts.State,
    scratch: *Scratch,
    a: Allocator,
    result: *l.LineLayout,
    layout: d.Layout,
    ordered: bool = true,
    failure: ?anyerror = null,

    fn push(self: *Context, left: f32, run: l.ShapedRun) !void {
        const order = &self.scratch.order;
        if (order.last()) |prev| {
            if (prev.left > left) self.ordered = false;
        }
        try self.result.runs.ensureUnusedCapacity(self.a, 1);
        try order.append(self.state.allocator, .{ .left = left, .source = self.result.runs.items.len });
        self.result.runs.appendAssumeCapacity(run);
    }

    fn finish(self: *Context) void {
        if (!self.ordered) sortVisual(self.scratch.order.items, self.result.runs.items);
    }

    fn collect(self: *Context, x: f32, run: *const d.GlyphRun, desc: *const d.Description) !void {
        const face = try d.query(d.Face, run.face orelse return, &d.iid_face);
        defer d.release(face);
        const id = try self.state.drawnFace(face, self.scratch.requestedAt(desc.position));
        var shaped = l.ShapedRun{ .font_id = id };
        errdefer shaped.deinit(self.a);
        if (run.count == 0) {
            const units = try nullable(u16, desc.string, desc.len);
            var left = std.math.inf(f32);
            for (units, 0..) |unit, i| {
                if (unit != '\t') continue;
                const pos = try std.math.add(u32, desc.position, @intCast(i));
                var hit: d.Hit = undefined;
                var hit_x: f32 = 0;
                var hit_y: f32 = 0;
                try d.check(self.layout.v.hit(self.layout, pos, 0, &hit_x, &hit_y, &hit));
                try shaped.glyphs.push(self.a, .{
                    .id = try fonts.glyphForChar(face, ' '),
                    .position = .{ .x = px(hit.left) },
                    .index = self.scratch.byteIndex(pos),
                });
                left = @min(left, hit.left);
                self.result.width.value = @max(self.result.width.value, hit.left + hit.width);
            }
            if (shaped.glyphs.items().len != 0) try self.push(left, shaped);
            return;
        }
        const result = try shapeRun(self.a, self.state.allocator, self.scratch, (try self.state.get(id)).info, x, run, desc);
        shaped.glyphs = result.glyphs;
        self.result.width.value = @max(self.result.width.value, result.right);
        try self.push(result.left, shaped);
    }
};

/// A style boundary can cause the renderer to receive RTL fragments in
/// rightmost-first order. Apply the source permutation in place.
fn sortVisual(order: []Order, runs: []l.ShapedRun) void {
    std.mem.sortUnstable(Order, order, {}, Order.less);
    for (0..order.len) |start| {
        var dest = start;
        while (true) {
            const source = order[dest].source;
            order[dest].source = dest;
            if (source == start) break;
            std.mem.swap(l.ShapedRun, &runs[dest], &runs[source]);
            dest = source;
        }
    }
}

const RunResult = struct { glyphs: l.ShapedGlyphs, left: f32, right: f32 };

fn shapeRun(a: Allocator, scratch_allocator: Allocator, scratch: *Scratch, info: f.FontFaceInfo, origin: f32, run: *const d.GlyphRun, desc: *const d.Description) !RunResult {
    const ids = try nullable(u16, run.indices, run.count);
    const advances = try nullable(f32, run.advances, run.count);
    const offsets = try nullable(d.Offset, run.offsets, run.count);
    const map = try nullable(u16, desc.clusters, desc.len);
    const starts = try scratch.clusterStarts(scratch_allocator, map, run.count);
    const rtl = run.level & 1 != 0;
    var glyphs = try l.ShapedGlyphs.Buffer.initCapacity(a, ids.len);
    errdefer glyphs.deinit(a);
    var advance: f32 = 0;
    for (ids, advances, offsets, starts) |index, width, offset, start| {
        const id = f.GlyphId.init(index);
        const x = if (rtl) origin - advance - width - offset.advance else origin + advance + offset.advance;
        glyphs.appendAssumeCapacity(.{
            .id = id,
            .is_emoji = info.isColorGlyph(id),
            .position = .{ .x = px(x), .y = px(-offset.ascender) },
            .index = scratch.byteIndex(desc.position +| start),
        });
        advance += width;
    }
    if (rtl) std.mem.sort(l.ShapedGlyph, glyphs.items, {}, glyphLess);
    return .{
        .glyphs = .fromVec(glyphs),
        .left = if (rtl) origin - advance else origin,
        .right = if (rtl) origin else origin + advance,
    };
}

/// IDWriteTextRenderer inherits IDWritePixelSnapping. The layout contains
/// only typography and font ranges, so decoration and inline object calls
/// are rejected with E_NOTIMPL as in GPUI.
const Renderer = extern struct {
    v: *const VTable = &vtable,
    refs: u32 = 1,
    const Decoration = *const fn (*Renderer, ?d.Ptr, f32, f32, d.Ptr, ?d.Ptr) callconv(d.cc) d.Hr;
    const VTable = extern struct {
        unknown: d.Unknown,
        disabled: *const fn (*Renderer, ?d.Ptr, *i32) callconv(d.cc) d.Hr,
        transform: *const fn (*Renderer, ?d.Ptr, *d.Matrix) callconv(d.cc) d.Hr,
        pixels: *const fn (*Renderer, ?d.Ptr, *f32) callconv(d.cc) d.Hr,
        draw: *const fn (*Renderer, *Context, f32, f32, u32, ?*const d.GlyphRun, ?*const d.Description, ?d.Ptr) callconv(d.cc) d.Hr,
        underline: Decoration,
        strike: Decoration,
        object: *const fn (*Renderer, ?d.Ptr, f32, f32, d.Ptr, i32, i32, ?d.Ptr) callconv(d.cc) d.Hr,
    };
    const vtable = VTable{
        .unknown = d.callbackUnknown(Renderer, &.{ d.iid_unknown, d.iid_snap, d.iid_renderer }),
        .disabled = disabled,
        .transform = transform,
        .pixels = pixels,
        .draw = draw,
        .underline = decoration,
        .strike = decoration,
        .object = object,
    };
    fn disabled(_: *Renderer, _: ?d.Ptr, value: *i32) callconv(d.cc) d.Hr {
        value.* = 0;
        return 0;
    }
    fn transform(_: *Renderer, _: ?d.Ptr, matrix: *d.Matrix) callconv(d.cc) d.Hr {
        matrix.* = .{};
        return 0;
    }
    fn pixels(_: *Renderer, _: ?d.Ptr, value: *f32) callconv(d.cc) d.Hr {
        value.* = 1;
        return 0;
    }
    fn draw(_: *Renderer, ctx: *Context, x: f32, _: f32, _: u32, run: ?*const d.GlyphRun, desc: ?*const d.Description, _: ?d.Ptr) callconv(d.cc) d.Hr {
        if (ctx.failure != null) return d.failed;
        ctx.collect(x, run orelse return d.invalid_arg, desc orelse return d.invalid_arg) catch |err| {
            ctx.failure = err;
            return d.failed;
        };
        return 0;
    }
    fn decoration(_: *Renderer, _: ?d.Ptr, _: f32, _: f32, _: d.Ptr, _: ?d.Ptr) callconv(d.cc) d.Hr {
        return d.not_implemented;
    }
    fn object(_: *Renderer, _: ?d.Ptr, _: f32, _: f32, _: d.Ptr, _: i32, _: i32, _: ?d.Ptr) callconv(d.cc) d.Hr {
        return d.not_implemented;
    }
};

fn segment(state: *fonts.State, scratch: *Scratch, a: Allocator, text: []const u8, size: g.Pixels, runs: []const l.FontRun, tab: f32) !l.LineLayout {
    var result = l.LineLayout{ .font_size = size, .len = text.len };
    errdefer result.deinit(a);
    if (runs.len == 0) return result;
    try scratch.encode(state.allocator, text);
    const rtl = direction.isRtl(text);
    const initial = try state.get(runs[0].font_id);
    const factory = state.factory;
    const raw = try d.out(d.Ptr, factory.v.format, .{
        factory,                            initial.family.ptr, initial.collection, initial.face.v.weight(initial.face),
        initial.face.v.style(initial.face), 5,                  size.value,         &state.locale,
    });
    defer d.release(raw);
    const format = try d.query(d.Format, raw, &d.iid_format);
    defer d.release(format);
    if (initial.fallback) |fallback| try d.check(format.v.fallback(format, fallback));
    if (tab > 0 and std.math.isFinite(tab)) try d.check(format.v.tab(format, tab));
    if (rtl) {
        try d.check(format.v.direction(format, 1));
        try d.check(format.v.wrap(format, 1));
    }
    // RTL begins at the layout's right edge. Measure with zero width
    // first, then align that edge with the full width including spaces.
    const inf = std.math.inf(f32);
    const width: f32 = if (rtl) 0 else inf;
    const layout = try d.out(d.Layout, factory.v.layout, .{
        factory, scratch.wide.items.ptr, @as(u32, @intCast(scratch.wide.items.len)), format, width, inf,
    });
    defer d.release(layout);
    var byte: usize = 0;
    var unit: u32 = 0;
    var nudge = true;
    scratch.requested.clearRetainingCapacity();
    try scratch.requested.ensureTotalCapacity(state.allocator, runs.len);
    for (runs, 0..) |run, i| {
        const info = try state.get(run.font_id);
        // Measure only the requested fonts. A new fallback glyph must not
        // move the established baseline of an editing line.
        const metrics = info.metrics;
        const scale = size.value / @as(f32, @floatFromInt(metrics.units_per_em));
        result.ascent.value = @max(result.ascent.value, (metrics.ascent + metrics.line_gap) * scale);
        result.descent.value = @max(result.descent.value, -metrics.descent * scale);
        if (run.len == 0) continue;
        const bytes = text[byte..][0..run.len];
        const len: u32 = @intCast(if (scratch.offsets.items.len == 0) bytes.len else try std.unicode.calcUtf16LeLen(bytes));
        const range = d.TextRange{ .start = unit, .len = len };
        byte += run.len;
        unit += len;
        scratch.requested.appendAssumeCapacity(.{ .end = unit, .id = run.font_id });
        if (i != 0) {
            try d.check(layout.v.collection(layout, info.collection, range));
            try d.check(layout.v.family(layout, info.family.ptr, range));
            // Equal adjacent formats otherwise fuse ligatures across runs.
            const actual = if (nudge) std.math.nextAfter(f32, size.value, inf) else size.value;
            try d.check(layout.v.size(layout, actual, range));
            try d.check(layout.v.style(layout, info.face.v.style(info.face), range));
            try d.check(layout.v.weight(layout, info.face.v.weight(info.face), range));
            nudge = !nudge;
        }
        try d.check(layout.v.typography(layout, info.features, range));
    }
    if (rtl) {
        const metrics = try d.out(d.TextMetrics, layout.v.metrics, .{layout});
        try d.check(layout.v.max_width(layout, metrics.full_width));
    }
    scratch.order.clearRetainingCapacity();
    var renderer: Renderer = .{};
    var context = Context{ .state = state, .scratch = scratch, .a = a, .result = &result, .layout = layout };
    const hr = layout.v.draw(layout, &context, &renderer, 0, 0);
    if (context.failure) |err| return err;
    try d.check(hr);
    context.finish();
    return result;
}

fn separator(cp: u21) bool {
    return switch (cp) {
        '\r', 0x0b, 0x0c, 0x85, 0x2028, 0x2029 => true,
        else => false,
    };
}

const Cursor = struct {
    runs: []const l.FontRun,
    used: usize = 0,

    fn take(self: *Cursor, a: Allocator, dest: *std.ArrayList(l.FontRun), length: usize) !void {
        dest.clearRetainingCapacity();
        var remaining = length;
        while (remaining != 0 and self.runs.len != 0) {
            const run = self.runs[0];
            const len = @min(remaining, run.len - self.used);
            if (len > 0) try dest.append(a, .{ .font_id = run.font_id, .len = len });
            self.used += len;
            remaining -= len;
            if (self.used == run.len) {
                self.used = 0;
                self.runs = self.runs[1..];
            }
        }
    }
};

fn appendSegment(a: Allocator, output: *l.LineLayout, input: *l.LineLayout, start: usize) !void {
    for (input.runs.items) |*run| {
        run.glyphs.translate(start, output.width);
        if (output.runs.items.len != 0) {
            const last = &output.runs.items[output.runs.items.len - 1];
            if (last.font_id.eql(run.font_id)) {
                try last.glyphs.append(a, &run.glyphs);
                continue;
            }
        }
        try output.runs.append(a, run.*);
        run.glyphs = .{};
    }
    output.width.value += input.width.value;
    output.ascent.value = @max(output.ascent.value, input.ascent.value);
    output.descent.value = @max(output.descent.value, input.descent.value);
}

fn layoutNative(state: *fonts.State, scratch: *Scratch, a: Allocator, text: []const u8, size: g.Pixels, runs: []const l.FontRun) !l.LineLayout {
    const tab = try scratch.tabInterval(state, runs[0].font_id, size);
    var output = l.LineLayout{ .len = text.len, .font_size = size };
    errdefer output.deinit(a);
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    var cursor = Cursor{ .runs = runs };
    var start: usize = 0;
    // Keep a mandatory break at the end of its segment. The next segment
    // belongs on the same baseline, even though DirectWrite would wrap it.
    while (it.nextCodepoint()) |cp| {
        if (!separator(cp) and it.i != text.len) continue;
        if (start == 0 and it.i == text.len and !separator(cp)) break;
        const bytes = text[start..it.i];
        try cursor.take(state.allocator, &scratch.segments, bytes.len);
        var part = try segment(state, scratch, a, bytes, size, scratch.segments.items, tab);
        defer part.deinit(a);
        try appendSegment(a, &output, &part, start);
        start = it.i;
    }
    if (start == 0) return segment(state, scratch, a, text, size, runs, tab);
    return output;
}

fn report(state: *fonts.State, sink: f.MissingGlyphSink, text: []const u8, runs: []const l.FontRun, line: *const l.LineLayout) !void {
    const a = state.allocator;
    var indices: std.ArrayList(usize) = .empty;
    defer indices.deinit(a);
    for (line.runs.items) |*run| {
        for (run.glyphs.items()) |glyph| {
            if (glyph.id.value == 0) try indices.append(a, glyph.index);
        }
    }
    const batch = try f.MissingGlyph.forTextIndices(a, text, runs, indices.items, state);
    if (batch.len != 0) sink.report(a, batch);
}

fn validate(text: []const u8, runs: []const l.FontRun) !void {
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    var offset: usize = 0;
    for (runs) |run| {
        if (run.len > text.len - offset) return error.InvalidFontRun;
        offset += run.len;
        if (offset < text.len and text[offset] & 0xc0 == 0x80) return error.InvalidFontRun;
    }
}

/// Invalid UTF-8, invalid run boundaries and allocation failures propagate.
/// On native shaping failure preserve the line's byte extent for cursors.
pub fn layoutLine(state: *fonts.State, scratch: *Scratch, sink: ?f.MissingGlyphSink, a: Allocator, text: []const u8, size: g.Pixels, runs: []const l.FontRun) !l.LineLayout {
    try validate(text, runs);
    const empty = l.LineLayout{ .len = text.len, .font_size = size };
    if (runs.len == 0 or !(size.value > 0 and std.math.isFinite(size.value))) return empty;
    for (runs) |run| _ = try state.get(run.font_id);
    var line = layoutNative(state, scratch, a, text, size, runs) catch |err| switch (err) {
        error.OutOfMemory, error.TextTooLong => return err,
        else => {
            std.log.scoped(.direct_write).warn("line shaping failed ({s})", .{@errorName(err)});
            return empty;
        },
    };
    errdefer line.deinit(a);
    if (sink) |receiver| try report(state, receiver, text, runs, &line);
    return line;
}

test "cluster starts, arbitrary UTF-16 lookup and scratch reuse" {
    const t = std.testing;
    const a = t.allocator;
    var scratch: Scratch = .{};
    defer scratch.deinit(a);
    try scratch.encode(a, "a😀ب");
    try t.expectEqualSlices(usize, &.{ 0, 1, 5, 5, 7 }, scratch.offsets.items);
    try t.expectEqual(7, scratch.byteIndex(99));
    try t.expectEqual(5, scratch.byteIndex(2));
    const capacity = scratch.offsets.capacity;
    try scratch.encode(a, "abc");
    try t.expectEqual(2, scratch.byteIndex(2));
    try t.expectEqual(3, scratch.byteIndex(99));
    try scratch.encode(a, "é");
    try t.expectEqual(capacity, scratch.offsets.capacity);
    try t.expectEqualSlices(usize, &.{ 0, 0, 0, 0, 11 }, try scratch.clusterStarts(a, &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 4, 4, 4, 4 }, 5));
    const ptr = scratch.starts.items.ptr;
    try t.expectEqualSlices(usize, &.{ 2, 2, 0 }, try scratch.clusterStarts(a, &.{ 2, 2, 0 }, 3));
    try t.expectEqual(ptr, scratch.starts.items.ptr);
    try t.expectEqualSlices(usize, &.{ 4, 3, 2, 1, 0 }, try scratch.clusterStarts(a, &.{ 4, 3, 2, 1, 0 }, 5));
    try t.expectEqualSlices(usize, &.{ 0, 0 }, try scratch.clusterStarts(a, &.{ 0, 99 }, 2));
    try t.expectError(error.InvalidNativeRun, nullable(u16, null, 2));
    try t.expectEqual(0, (try nullable(u16, null, 0)).len);
}

fn testCollection(a: Allocator) !void {
    var scratch: Scratch = .{};
    defer scratch.deinit(a);
    try scratch.encode(a, "aאב");
    const run = d.GlyphRun{ .face = null, .count = 2, .em = 14, .indices = &.{ 1, 2 }, .advances = &.{ 7, 5 }, .offsets = &.{ .{ .advance = 1, .ascender = 2 }, .{} }, .level = 1 };
    const desc = d.Description{ .position = 1, .len = 2, .clusters = &.{ 0, 1 }, .string = null, .locale = null };
    var result = try shapeRun(a, a, &scratch, .{ .color_glyphs = &.{2} }, 20, &run, &desc);
    defer result.glyphs.deinit(a);
    const glyphs = result.glyphs.items();
    try std.testing.expectEqual(8, result.left);
    try std.testing.expectEqual(20, result.right);
    try std.testing.expect(glyphs[0].index == 3 and glyphs[0].is_emoji and glyphs[0].position.x.value == 8);
    try std.testing.expect(glyphs[1].index == 1 and glyphs[1].position.x.value == 12 and glyphs[1].position.y.value == -2);
    try std.testing.expectEqual(.descending, result.glyphs.order);
}

test "RTL glyph offsets, color and allocation rollback" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, testCollection, .{});
}

test "randomized visual callback order is stable for equal origins" {
    var rng = std.Random.DefaultPrng.init(0x1578);
    var runs: [47]l.ShapedRun = undefined;
    var order: [47]Order = undefined;
    var positions: [47]u8 = undefined;
    for (0..128) |_| {
        for (&order, &runs, &positions, 0..) |*item, *run, *x, i| {
            x.* = rng.random().int(u4);
            item.* = .{ .left = @floatFromInt(x.*), .source = i };
            run.* = .{ .font_id = .init(i) };
        }
        sortVisual(&order, &runs);
        for (runs[1..], runs[0 .. runs.len - 1]) |b, a| {
            const i = a.font_id.value;
            const j = b.font_id.value;
            try std.testing.expect(positions[i] < positions[j] or (positions[i] == positions[j] and i < j));
        }
    }
}

test "split font runs consume zero spans and reject partial UTF-8" {
    const t = std.testing;
    const runs = [_]l.FontRun{
        .{ .len = 0, .font_id = .init(1) },
        .{ .len = 4, .font_id = .init(2) },
        .{ .len = 2, .font_id = .init(3) },
    };
    var cursor = Cursor{ .runs = &runs };
    var list: std.ArrayList(l.FontRun) = .empty;
    defer list.deinit(t.allocator);
    try cursor.take(t.allocator, &list, 3);
    try t.expectEqual(1, list.items.len);
    try t.expectEqual(3, list.items[0].len);
    try cursor.take(t.allocator, &list, 3);
    try t.expectEqual(2, list.items.len);
    try t.expectEqual(1, list.items[0].len);
    try t.expectEqual(2, list.items[1].len);
    try t.expectError(error.InvalidUtf8, validate("\xff", &.{}));
    try t.expectError(error.InvalidFontRun, validate("abcéa", &runs));
    try t.expectError(error.InvalidFontRun, validate("ab", &runs));
}

test "random UTF-16 positions round forward at surrogate boundaries and preserve requested spans" {
    const t = std.testing;
    var scratch = Scratch{};
    defer scratch.deinit(t.allocator);
    var rng = std.Random.DefaultPrng.init(0xcde31a);
    for (0..96) |_| {
        var bytes: [256]u8 = undefined;
        var len: usize = 0;
        var expected: [129]usize = undefined;
        expected[0] = 0;
        var units: usize = 0;
        scratch.requested.clearRetainingCapacity();
        for (0..64) |i| {
            const cp = switch (rng.random().int(u2)) {
                0 => @as(u21, rng.random().int(u7)),
                1 => @as(u21, rng.random().int(u10)) + 0x80,
                2 => @as(u21, rng.random().int(u14)) + 0x1000,
                3 => @as(u21, rng.random().int(u20)) + 0x10000,
            };
            len += try std.unicode.utf8Encode(cp, bytes[len..]);
            const n: usize = if (cp > 0xffff) 2 else 1;
            @memset(expected[units + 1 ..][0..n], len);
            units += n;
            try scratch.requested.append(t.allocator, .{ .end = @intCast(units), .id = .init(i) });
        }
        try scratch.encode(t.allocator, bytes[0..len]);
        try t.expectEqual(units, scratch.wide.items.len);
        try t.expectEqual(null, scratch.requestedAt(@intCast(units)));
        var it = std.unicode.Utf16LeIterator.init(scratch.wide.items);
        for (0..64) |i| {
            const before = it.i / 2;
            try t.expect((try it.nextCodepoint()) != null);
            for (before..it.i / 2) |pos| try t.expectEqual(i, scratch.requestedAt(@intCast(pos)).?.value);
        }
        for (0..units + 1) |i| try t.expectEqual(expected[units - i], scratch.byteIndex(units - i));
    }
}

fn testAppend(a: Allocator) !void {
    var line = l.LineLayout{ .width = px(7), .ascent = px(9), .descent = px(2) };
    defer line.deinit(a);
    var part = l.LineLayout{ .width = px(8), .ascent = px(8), .descent = px(3) };
    defer part.deinit(a);
    try line.runs.append(a, .{ .font_id = .init(0) });
    try line.runs.items[0].glyphs.push(a, .{ .index = 0 });
    for (0..2) |i| {
        try part.runs.append(a, .{ .font_id = .init(i) });
        try part.runs.items[i].glyphs.push(a, .{ .index = i, .position = .{ .x = px(2) } });
    }
    try appendSegment(a, &line, &part, 3);
    try std.testing.expectEqual(2, line.runs.items.len);
    try std.testing.expectEqual(3, line.runs.items[0].glyphs.items()[1].index);
    try std.testing.expectEqual(4, line.runs.items[1].glyphs.items()[0].index);
    try std.testing.expectEqual(9, line.runs.items[1].glyphs.items()[0].position.x.value);
    try std.testing.expectEqual(15, line.width.value);
    try std.testing.expectEqual(9, line.ascent.value);
    try std.testing.expectEqual(3, line.descent.value);
}

test "segment joining transfers buffers, translates runs and releases partial results" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, testAppend, .{});
}
