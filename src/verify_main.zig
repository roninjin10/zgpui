//! Production-mode differential checks. In particular SumTree uses its
//! shipping fan-out here, in addition to the smaller fan-out in zig test.
const std = @import("std");
const g = @import("geometry.zig");
const p = @import("window_pointer.zig");
const native = @import("native_view.zig");
const scroll = @import("verification/scroll.zig");
const atlas_trace = @import("verification/atlas.zig");
const scene_trace = @import("verification/scene.zig");
const dispatch_trace = @import("verification/dispatch.zig");

fn verifyHits(init: std.process.Init) !void {
    const cursor = g.point(g.px(5), g.px(5));
    const inside = g.Bounds(g.Pixels).init(.{}, g.size(g.px(10), g.px(10)));
    const outside = g.Bounds(g.Pixels).init(g.point(g.px(20), g.px(20)), inside.size);
    var buffer: [16384]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try out.interface.writeAll("length,pattern,ids,hover\n");
    var record: p.PointerRecord = .{};
    defer record.hitboxes.deinit(init.gpa);
    var test_hits: p.HitTest = .{};
    defer test_hits.deinit(init.gpa);
    var scratch: [5]p.HitboxId = undefined;
    var count: usize = 1;
    for (0..6) |n| {
        try record.hitboxes.resize(init.gpa, n);
        for (0..count) |pattern| {
            var rest = pattern;
            for (0..n) |i| {
                const digit = rest % 6;
                rest /= 6;
                // Exercise both a clipped hit and a geometric miss.
                record.hitboxes.items[n - i - 1] = .{
                    .id = .{ .value = i + 1 },
                    .bounds = if (digit < 3 and i % 2 == 0) outside else inside,
                    .content_mask = .{ .bounds = if (digit < 3 and i % 2 == 1) outside else inside },
                    .behavior = switch (digit % 3) {
                        0 => .normal,
                        1 => .block_mouse,
                        else => .block_mouse_except_scroll,
                    },
                };
            }
            try test_hits.update(init.gpa, record.hitboxes.items, cursor);
            // Frame.hitTest borrows only the recorded hitboxes and scratch.
            const frame: native.Frame = .{ .window = undefined, .hitboxes = record.hitboxes };
            const from_frame = frame.hitTest(cursor, &scratch);
            if (!test_hits.eql(&from_frame)) return error.NativeCutoffMismatch;
            for (record.hitboxes.items) |hit| {
                if (record.isHoveredAt(hit.id, cursor) != test_hits.isHovered(hit.id, null, false))
                    return error.DirectHoverMismatch;
                if (test_hits.isHovered(hit.id, null, true) or !test_hits.isHovered(hit.id, hit.id, true))
                    return error.CaptureMismatch;
            }
            var ids: u64 = 0;
            for (test_hits.ids) |id| ids = ids * 10 + id.value;
            try out.interface.print("{d},{d},{d},{d}\n", .{ n, pattern, ids, test_hits.hover_hitbox_count });
            try test_hits.update(init.gpa, record.hitboxes.items, null);
            if (test_hits.ids.len != 0 or test_hits.hover_hitbox_count != 0) return error.MissingPointerMismatch;
        }
        count *= 6;
    }
    try out.interface.flush();
}

/// Read each complete frame from the independent Lean specification.
/// Integer quarter pixels keep every endpoint exactly representable.
fn verifyOrders(init: std.process.Init) !void {
    const bounds = @import("bounds_tree.zig");
    var tree = bounds.BoundsTree.init(init.gpa);
    defer tree.deinit();
    var retained = @import("scene/orders.zig").Orders.init(init.gpa);
    defer retained.deinit();
    const Input = struct {
        rect: g.Bounds(g.ScaledPixels),
        kind: bounds.PrimitiveKind,
        limit: bounds.PrimitiveKind,
        order: u32,

        fn shareable(self: @This()) bool {
            return self.kind == self.limit and !self.rect.isEmpty() and switch (self.kind) {
                .quad, .shadow, .underline => true,
                else => false,
            };
        }
    };
    // A single mask strictly contains the entire quarter-pixel corpus.
    const mask = g.Bounds(g.ScaledPixels).init(.init(.init(-16384), .init(-16384)), .init(.init(32768), .init(32768)));
    var repeated: usize = 0;
    var rebuilds: usize = 0;
    var frame: [256]Input = undefined;
    var buffer: [4096]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &buffer);
    var rows: usize = 0;
    while (try input.interface.takeDelimiter('\n')) |line| : (rows += 1) {
        var fields = std.mem.splitScalar(u8, std.mem.trimEnd(u8, line, "\r"), ',');
        var v: [9]i32 = undefined;
        for (&v) |*value| value.* = try std.fmt.parseInt(i32, fields.next() orelse return error.ShortRow, 10);
        if (fields.next() != null or v[0] != rows / 256 or v[1] != rows % 256 or rows >= 4096)
            return error.InvalidOrderTrace;
        if (v[1] == 0) {
            tree.clear();
            retained.clear();
        }
        var coords: [4]g.ScaledPixels = undefined;
        for (&coords, v[2..6]) |*to, from| {
            if (from < -32768 or from > 32768) return error.InvalidCoordinate;
            to.* = .init(@as(f32, @floatFromInt(from)) * 0.25);
        }
        if (v[6] < 0 or v[6] > 8 or v[7] < 0 or v[7] > 8) return error.InvalidKind;
        const item = &frame[rows % frame.len];
        item.* = .{
            .rect = .init(.init(coords[0], coords[1]), .init(coords[2], coords[3])),
            .kind = @fromBackingInt(@intCast(v[6])),
            .limit = @fromBackingInt(@intCast(v[7])),
            .order = std.math.cast(u32, v[8]) orelse return error.InvalidOrder,
        };
        const order = try tree.insert(item.rect, item.kind, item.limit);
        if (order != v[8]) {
            std.debug.print("frame {d}, insertion {d}, Lean {d}, Zig {d}\n", .{ v[0], v[1], v[8], order });
            return error.DrawOrderMismatch;
        }
        if (item.shareable()) {
            // Insert the extra draw only in the spatial tree. The remaining
            // Lean orders and unmodified prefix cache must still agree.
            if (try tree.insert(item.rect, item.kind, item.limit) != order) return error.RepeatedDrawMismatch;
            if (try retained.insertDirect(item.rect.intersect(mask), item.rect, mask, item.kind) != order)
                return error.DirectDrawMismatch;
            repeated += 1;
        } else if (try retained.insert(item.rect, item.kind, item.limit) != order) return error.ChangedFrameMismatch;
        // End a shorter frame, reuse it in full and force the very
        // next insertion to rebuild that exact prefix. Exercise both
        // sides of a block/group boundary and a late divergence.
        const n = rows % frame.len + 1;
        if (n > 1 and retained.live != n) return error.OrderHistoryNotRestored;
        if (n == 1 or n == 7 or n == 8 or n == 9 or n == 63 or n == 64 or n == 65 or n == 255 or n == 256) {
            retained.clear();
            for (frame[0..n]) |*prior| {
                if (prior.shareable()) {
                    const reused = switch (prior.kind) {
                        inline .quad, .underline, .shadow => |kind| retained.reuseDirect(&prior.rect, &mask, kind),
                        else => unreachable,
                    };
                    if (reused != prior.order) return error.DirectReplayMismatch;
                } else if (try retained.insert(prior.rect, prior.kind, prior.limit) != prior.order) return error.RepeatedFrameMismatch;
            }
            if (retained.live != 0 or retained.cursor != n) return error.OrderPrefixMiss;
            if (n != frame.len) rebuilds += 1;
        }
    }
    if (rows != 4096 or repeated != 153 or rebuilds != 128) return error.IncompleteOrderTrace;
}

/// Feed the two matrices in each Lean row through the production AAT
/// decoder. Five states and seven columns include both initial states,
/// both terminal classes, three explicit letter classes and a default.
fn verifyFixedLatin(init: std.process.Init) !void {
    const Alphabet = @import("apple_text/fixed_latin.zig").Alphabet;
    var bytes: [344]u8 = @splat(0);
    const header = [_]u32{ 7, 28, 56, 126, 336, 340, 342 };
    for (header, 0..) |word, i| std.mem.writeInt(u32, bytes[4 * i ..][0..4], word, .big);
    const lookup = [_]u16{ 6, 4, 3, 8, 1, 4, 'A', 4, 'B', 5, 'C', 6, 0xffff, 0xffff };
    for (lookup, 0..) |word, i| std.mem.writeInt(u16, bytes[28 + 2 * i ..][0..2], word, .big);
    var buffer: [4096]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &buffer);
    var rows: usize = 0;
    while (try input.interface.takeDelimiter('\n')) |line| : (rows += 1) {
        var fields = std.mem.splitScalar(u8, std.mem.trimEnd(u8, line, "\r"), ',');
        var values: [5 + 2 * 35]u64 = undefined;
        for (&values) |*v| v.* = try std.fmt.parseInt(u64, fields.next() orelse return error.ShortRow, 10);
        if (fields.next() != null or values[0] != rows or rows >= 272 or values[1] > 9)
            return error.InvalidLatinTrace;
        var letters: Alphabet = .{};
        for (0x20..0x7f) |ch| letters.symbols[ch].nominal = @intCast(ch);
        for (0xc0..0x100) |ch| letters.symbols[ch].nominal = @intCast(ch);
        var valid = true;
        for (0..2) |table| {
            for (values[5 + table * 35 ..][0..35], 0..) |value, i| {
                const word = std.math.cast(u32, value) orelse return error.InvalidTransition;
                // An invalid entry index models a missing transition.
                const entry: u16 = if (word == 0xffffffff) 0xffff else @intCast(i);
                std.mem.writeInt(u16, bytes[56 + i * 2 ..][0..2], entry, .big);
                std.mem.writeInt(u32, bytes[126 + i * 6 ..][0..4], word, .big);
            }
            if (valid) valid = letters.inspect(&bytes);
        }
        const blocked: u8 = if (valid) letters.blocked else 9;
        if (blocked != values[1]) {
            std.debug.print("AAT row {d}, Lean {d}, Zig {d}\n", .{ rows, values[1], blocked });
            return error.LatinInspectionMismatch;
        }
        var sample: Alphabet.Sample = undefined;
        var text: [3]u16 = undefined;
        var count: usize = 4;
        for (values[2..5], 1..) |expected, length| {
            var actual: u64 = 0;
            if (valid) {
                for (0..count) |pattern| {
                    var rest = pattern;
                    for (text[0..length]) |*ch| {
                        ch.* = @intCast('A' + rest % 4);
                        rest /= 4;
                    }
                    if (letters.collect(text[0..length], &sample) != null)
                        actual |= @as(u64, 1) << @intCast(pattern);
                }
            }
            if (actual != expected) {
                std.debug.print("AAT row {d}, length {d}, first differing pattern {d}\n", .{ rows, length, @ctz(actual ^ expected) });
                return error.LatinAdmissionMismatch;
            }
            count *= 4;
        }
    }
    if (rows != 272) return error.IncompleteLatinTrace;
}

// Interpret the same suffix and threshold first as quarter-pixel advances,
// then as repeated logical byte indices. Keep unique source offsets for
// the two paint-order queries so an off-by-one hit is observable.
fn verifyCaret(glyphs: []@import("line_layout.zig").ShapedGlyph, start: usize, stride: usize, gate: usize, first: usize) !void {
    const layout = @import("line_layout.zig");
    const suffix = glyphs[start..];
    for (suffix, start..) |*glyph, i| {
        glyph.* = .{ .index = i - start, .position = .init(g.px(@as(f32, @floatFromInt(i / stride)) * 0.25), g.px(0)) };
    }
    var runs = [_]layout.ShapedRun{.{ .font_id = .init(1), .glyphs = .fromVec(.fromOwnedSlice(suffix)) }};
    const width = if (suffix.len == 0) 0 else suffix[suffix.len - 1].position.x.value + 0.25;
    const line = layout.LineLayout{ .len = suffix.len, .width = g.px(width), .runs = .fromOwnedSlice(&runs) };
    const row = layout.PlacedRow.unwrapped(&line, .{});
    const edge = @as(f32, @floatFromInt(gate)) * 0.25;
    const cut = first - start;
    if (row.indexForX(g.px(edge - 0.25)) != cut -| 1) return error.GlyphHitMismatch;
    if (row.closestIndexForX(g.px(edge)) != cut) return error.NearestCaretMismatch;
    for (suffix, start..) |*glyph, i| glyph.index = i / stride;
    runs[0].glyphs = .fromVec(.fromOwnedSlice(suffix));
    const found = line.glyphForIndex(gate);
    if (found) |at| {
        if (at.run_ix != 0 or at.glyph_ix != cut) return error.GlyphOffsetMismatch;
    } else if (cut != suffix.len) return error.MissingGlyphOffset;
}

/// A repeating cluster-start mask assigns one byte label to contiguous
/// glyphs. Odd rows query a half step before the gate to exercise ties.
/// The separate Lean walk visits every cluster in paint order.
fn verifyClusterCaret(glyphs: []@import("line_layout.zig").ShapedGlyph, row: usize, stride: usize, gate: usize, mask: usize, expected: usize) !void {
    const layout = @import("line_layout.zig");
    var label: usize = 0;
    for (glyphs, 0..) |*glyph, i| {
        if (mask >> @intCast(i % 8) & 1 != 0) label = i;
        glyph.* = .{ .index = label, .position = .init(g.px(@as(f32, @floatFromInt(i / stride)) * 0.25), g.px(0)) };
    }
    var runs = [_]layout.ShapedRun{.{ .font_id = .init(1), .glyphs = .fromVec(.fromOwnedSlice(glyphs)) }};
    const width = if (glyphs.len == 0) 0 else glyphs[glyphs.len - 1].position.x.value + 0.25;
    const line = layout.LineLayout{ .len = glyphs.len, .width = g.px(width), .runs = .fromOwnedSlice(&runs) };
    const wrapped = layout.WrappedLineLayout{ .unwrapped_layout = &line };
    const x = @as(f32, @floatFromInt(2 * gate -| (row % 2))) * 0.125;
    const hit = wrapped.closestIndexForPosition(.init(g.px(x), g.px(0)), g.px(14));
    if (hit.index() != expected or (hit == .outside) != (x >= width)) {
        std.debug.print("Nearest cluster at row {d}, expected {d}, got {d}\n", .{ row, expected, hit.index() });
        return error.ClusterCaretMismatch;
    }
}

/// Compare the first overflow and the first overflowing cluster start
/// independently. An all-start plan makes the second step an identity.
fn verifyReflow(init: std.process.Init) !void {
    const layout = @import("line_layout.zig");
    const overflow = @import("line_layout/overflow.zig");
    var storage: [257]layout.ShapedGlyph = undefined;
    var choices: [storage.len]layout.Break = undefined;
    var buffer: [4096]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &buffer);
    var rows: usize = 0;
    while (try input.interface.takeDelimiter('\n')) |line| : (rows += 1) {
        var fields = std.mem.splitScalar(u8, std.mem.trimEnd(u8, line, "\r"), ',');
        var v: [10]usize = undefined;
        for (&v) |*value| value.* = try std.fmt.parseInt(usize, fields.next() orelse return error.ShortRow, 10);
        const row, const n, const start, const hint, const stride, const gate, const mask, const first, const cluster, const nearest = v;
        if (fields.next() != null or row != rows or n > storage.len or start > n or hint > n + 1 or
            stride == 0 or stride > 4 or gate > n + 1 or mask > 255 or first < start or cluster < first or cluster > n or nearest > n)
            return error.InvalidReflowTrace;
        const glyphs = storage[0..n];
        const plan = choices[0..n];
        try verifyCaret(glyphs, start, stride, gate, first);
        try verifyClusterCaret(glyphs, row, stride, gate, mask, nearest);
        for (0..2) |mode| {
            // In quarter pixels, (x - origin > width) iff i / stride >= gate.
            // The second realization detects reassociation. In f32, 0.3 - 0.1
            // exceeds 0.2 even though 0.3 equals the rounded sum 0.1 + 0.2.
            const origin: f32 = if (mode == 0) (@as(f32, @floatFromInt(row % 17)) - 8) * 0.25 else 0.1;
            const width: f32 = if (mode == 0) (@as(f32, @floatFromInt(gate)) - 1) * 0.25 else 0.2;
            for (glyphs, 0..) |*glyph, i| {
                const q = i / stride;
                const x: f32 = if (mode == 0) origin + @as(f32, @floatFromInt(q)) * 0.25 else if (q < gate) 0.1 else 0.3;
                glyph.* = .{ .index = i, .position = .init(g.px(x), g.px(0)) };
            }
            @memset(plan, .emergency);
            const raw = overflow.firstClusterPast(glyphs, plan, start, hint, origin, width);
            for (plan, 0..) |*choice, i| {
                choice.* = if ((mask >> @intCast(i % 8)) & 1 == 0) .continuation else .preferred;
            }
            const end = overflow.firstClusterPast(glyphs, plan, start, hint, origin, width);
            if (raw != first or end != cluster) {
                std.debug.print("Reflow row {d} mode {d}, Lean ({d}, {d}), Zig ({d}, {d})\n", .{ row, mode, first, cluster, raw, end });
                return error.ReflowMismatch;
            }
        }
    }
    if (rows != 15370) return error.IncompleteReflowTrace;
}

fn verifyDispatch(init: std.process.Init) !void {
    // Release either root, acquire the next slot, recursively release
    // root 0, immediately reuse root 1, or recursively release root 1.
    const commands = [_]u8{ 2, 10, 3, 4, 14, 12 };
    var bytes: [5]u8 = undefined;
    var buffer: [4096]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &buffer);
    var patterns: usize = 1;
    for (0..bytes.len + 1) |len| {
        for (0..patterns) |pattern| {
            const line = try input.interface.takeDelimiter('\n') orelse return error.IncompleteDispatchTrace;
            var fields = std.mem.splitScalar(u8, std.mem.trimEnd(u8, line, "\r"), ',');
            var row: [5]usize = undefined;
            for (&row) |*field| field.* = try std.fmt.parseInt(usize, fields.next() orelse return error.ShortRow, 10);
            if (fields.next() != null or row[0] != len or row[1] != pattern) return error.InvalidDispatchTrace;
            var digits = pattern;
            for (bytes[0..len]) |*byte| {
                byte.* = commands[digits % commands.len];
                digits /= commands.len;
            }
            const actual = try dispatch_trace.run(bytes[0..len]);
            if (actual.free_code != row[2] or actual.generation[0] != row[3] or actual.generation[1] != row[4])
                return error.DispatchStateMismatch;
        }
        patterns *= commands.len;
    }
    if (try input.interface.takeDelimiter('\n') != null) return error.InvalidDispatchTrace;
}

fn campaign(seed: u64, traces: usize) !void {
    if (traces == 0) return error.EmptyCampaign;
    var random = std.Random.DefaultPrng.init(seed);
    var coverage: u16 = 0;
    var bytes: [scroll.trace_limit]u8 = undefined;
    for (0..traces) |i| {
        random.random().bytes(&bytes);
        for (0..(bytes.len - 1) / 4) |j| coverage |= @as(u16, 1) << @truncate(bytes[1 + j * 4]);
        errdefer std.debug.print("seed {d}, trace {d}, replay with zig build verify-run -- replay {x}\n", .{ seed, i, &bytes });
        try scroll.replay(&bytes);
    }
    if (coverage != 0xffff) return error.IncompleteOpcodeCoverage;
    std.debug.print("scroll seed {d}, {d} traces, {d} transitions, all 16 opcodes\n", .{ seed, traces, traces * ((bytes.len - 1) / 4) });

    // Use a separate stream so the original list sequence remains stable.
    var atlas_random = std.Random.DefaultPrng.init(seed ^ 0x4d6c_9aa6);
    var seen: u8 = 0;
    var actions: [atlas_trace.trace_limit]u8 = undefined;
    for (0..traces) |i| {
        atlas_random.random().bytes(&actions);
        for (actions) |action| seen |= @as(u8, 1) << @intCast(action >> 5);
        errdefer std.debug.print("atlas seed {d}, trace {d}\n", .{ seed, i });
        try atlas_trace.replay(&actions);
    }
    if (seen != 0xff) return error.IncompleteAtlasCoverage;
    std.debug.print("atlas seed {d}, {d} traces, {d} transitions per atlas backend, all 8 opcodes\n", .{ seed, traces, traces * actions.len });

    var scene_random = std.Random.DefaultPrng.init(seed ^ 0xe712_55b8);
    var edited: u8 = 0;
    var edits: [scene_trace.trace_limit]u8 = undefined;
    for (0..traces) |i| {
        scene_random.random().bytes(&edits);
        for (edits) |edit| edited |= @as(u8, 1) << @truncate(edit);
        errdefer std.debug.print("scene seed {d}, trace {d}\n", .{ seed, i });
        try scene_trace.replay(&edits);
    }
    if (edited != 0xff) return error.IncompleteSceneCoverage;
    std.debug.print("scene seed {d}, {d} traces, {d} frame edits, all 8 opcodes\n", .{ seed, traces, traces * edits.len });

    var dispatch_random = std.Random.DefaultPrng.init(seed ^ 0x879b_f0c6);
    var dispatched: u8 = 0;
    var events: [dispatch_trace.trace_limit]u8 = undefined;
    for (0..traces) |i| {
        dispatch_random.random().bytes(&events);
        for (events) |event| dispatched |= @as(u8, 1) << @truncate(event);
        errdefer std.debug.print("dispatch seed {d}, trace {d}\n", .{ seed, i });
        try dispatch_trace.replay(&events);
    }
    if (dispatched != 0xff) return error.IncompleteDispatchCoverage;
    std.debug.print("dispatch seed {d}, {d} traces, {d} slot operations, all 8 opcodes\n", .{ seed, traces, traces * events.len });
}

/// Compare a single collision bucket with the Lean counter after every
/// operation, including hits, duplicate removal and device reset.
// No GPU is required. Use the production rectangle store and scan an
// interior range so that compacting holes or rebasing a draw both fail.
fn verifySprites(init: std.process.Init) !void {
    const a = @import("atlas.zig");
    const Layout = @import("metal/atlas.zig").Layout;
    const SpriteRuns = @import("metal/pass.zig").SpriteRuns;
    var page = Layout{ .rectangles = try .initGpu(init.gpa, a.deviceSize(64, 64)) };
    defer page.rectangles.deinit();
    var sprites: [11]struct { tile: a.AtlasTile } = undefined;
    for (&sprites) |*sprite| {
        const slot = try page.rectangles.allocate(a.deviceSize(8, 8)) orelse return error.MissingAtlasTile;
        sprite.tile = .{
            .texture_id = .{ .kind = .monochrome, .index = 0 },
            .tile_id = slot.id,
            .bounds = .fromGeometry(slot.rectangle),
        };
    }
    const expired = try page.rectangles.allocate(a.deviceSize(8, 8)) orelse return error.MissingAtlasTile;
    if (!page.rectangles.retire(expired.id) or !page.acceptsFour(sprites[1..5])) return error.InvalidSpriteFixture;
    const original = sprites;
    var buffer: [4096]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &buffer);
    var patterns: usize = 1;
    for (0..10) |length| {
        for (0..patterns) |pattern| {
            const line = try input.interface.takeDelimiter('\n') orelse return error.MissingSpritePattern;
            var fields = std.mem.splitScalar(u8, std.mem.trimEnd(u8, line, "\r"), ',');
            var row: [4]usize = undefined;
            for (&row) |*value| value.* = try std.fmt.parseInt(usize, fields.next() orelse return error.ShortRow, 10);
            if (fields.next() != null or row[0] != length or row[1] != pattern) return error.InvalidSpritePattern;

            sprites = original;
            var digits = pattern;
            for (sprites[1..][0..length], 0..) |*sprite, i| {
                const tile = &sprite.tile;
                switch (digits % 3) {
                    0 => switch (i % 3) {
                        0 => tile.tile_id = expired.id,
                        1 => tile.bounds.origin.x.value += 1,
                        2 => tile.tile_id = .deserialize(std.math.maxInt(u32)),
                        else => unreachable,
                    },
                    1 => {},
                    2 => tile.bounds.size.width.value -= 1,
                    else => unreachable,
                }
                digits /= 3;
            }
            var runs = SpriteRuns{ .next_index = 1, .end = 1 + length };
            var starts: usize = 0;
            var ends: usize = 0;
            var previous: usize = 0;
            while (runs.next(&page, &sprites)) |run| {
                if (run.start <= previous or run.start >= run.end or run.end > 1 + length) return error.InvalidSpriteRange;
                starts |= @as(usize, 1) << @intCast(run.start);
                ends |= @as(usize, 1) << @intCast(run.end);
                previous = run.end;
            }
            if (starts != row[2] or ends != row[3]) return error.SpriteRangeMismatch;
        }
        patterns *= 3;
    }
    if (try input.interface.takeDelimiter('\n') != null) return error.ExtraSpritePattern;
}

fn verifyAtlas(init: std.process.Init) !void {
    const a = @import("atlas.zig");
    var state = try a.HeadlessAtlas.init(init.gpa);
    defer state.deinit();
    var retiring = try atlas_trace.RetiringAtlas.init(init.gpa);
    defer retiring.deinit();
    var buffer: [4096]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &buffer);
    var rows: usize = 0;
    var resets: usize = 0;
    var bucket: ?usize = null;
    while (try input.interface.takeDelimiter('\n')) |line| : (rows += 1) {
        var fields = std.mem.splitScalar(u8, std.mem.trimEnd(u8, line, "\r"), ',');
        var v: [4]usize = undefined;
        for (&v) |*value| value.* = try std.fmt.parseInt(usize, fields.next() orelse return error.ShortRow, 10);
        const retired = try std.fmt.parseInt(u32, fields.next() orelse return error.ShortRow, 10);
        const op, const id, const count, const hint = v;
        if (fields.next() != null or id >= 511 or count > 511 or hint > 255) return error.InvalidAtlasTrace;
        if (op == 0) resets += 1;
        try checkAtlasRow(&state, &bucket, v);
        try checkAtlasRow(&retiring, &bucket, v);
        if (retiring.backend.highestRetiredId() != retired) return error.AtlasRetirementMismatch;
    }
    if (rows != 2564 or resets != 4) return error.IncompleteAtlasTrace;
}

fn checkAtlasRow(state: anytype, bucket: *?usize, row: [4]usize) !void {
    const a = @import("atlas.zig");
    const op, const id, const count, const hint = row;
    const atlas = state.platform();
    const pixel = a.AtlasData{ .size = a.deviceSize(1, 1), .bytes = &.{ 0, 0, 0, 255 } };
    const key: a.AtlasKey = .{ .image = .{ .image_id = @fromBackingInt(@intCast(33 + id * state.population.len)) } };
    switch (op) {
        0 => {
            state.handleDeviceLost();
            if (!std.mem.allEqual(u8, &state.population, 0)) return error.IncompleteAtlasReset;
        },
        1 => {
            if (atlas.contains(key)) return error.DuplicateAtlasKey;
            const tile = try atlas.getOrInsertWith(key, .borrowed(&pixel)) orelse return error.MissingAtlasTile;
            const cached = try atlas.getOrInsertWith(key, .none) orelse return error.MissingCachedTile;
            // Insertion advances the cursor. A second lookup of the same
            // tile primes it for a direct hit on the third lookup.
            const repeated = try atlas.getOrInsertWith(key, .none) orelse return error.MissingCachedTile;
            if (!tile.eql(cached) or !tile.eql(repeated)) return error.ChangedAtlasTile;
            if (bucket.* == null) {
                for (state.population, 0..) |n, j| {
                    if (n != 0) bucket.* = j;
                }
            }
        },
        2 => {
            if (!atlas.contains(key)) return error.MissingRemovalTarget;
            atlas.remove(key);
            atlas.remove(key);
            if (atlas.contains(key)) return error.StaleAtlasTile;
        },
        else => return error.InvalidAtlasTrace,
    }
    if (state.tiles_by_key.count() != count or atlas_trace.liveCount(state) != count)
        return error.AtlasCountMismatch;
    for (state.population, 0..) |observed, j| {
        if (observed != (if (bucket.* == j) hint else 0)) return error.AtlasBucketMismatch;
    }
}

fn verifyGrid(init: std.process.Init) !void {
    const Baseline = @import("window_sprites/glyph.zig").Baseline;
    var buffer: [4096]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &buffer);
    var x: i32 = -8192;
    while (try input.interface.takeDelimiter('\n')) |line| : (x += 1) {
        var fields = std.mem.splitScalar(u8, std.mem.trimEnd(u8, line, "\r"), ',');
        const coord = try std.fmt.parseInt(i32, fields.next() orelse return error.ShortRow, 10);
        const pixel = try std.fmt.parseInt(i32, fields.next() orelse return error.ShortRow, 10);
        const shift = try std.fmt.parseInt(u8, fields.next() orelse return error.ShortRow, 10);
        if (fields.next() != null or coord != x or x > 8192 or shift >= 4) return error.InvalidGridTrace;
        const point, const variant = Baseline.axisX(@as(f32, @floatFromInt(x)) / 16);
        if (point.value != @as(f32, @floatFromInt(pixel)) or shift != variant) {
            std.debug.print("x = {d}/16, Lean ({d}, {d}), Zig ({d}, {d})\n", .{ x, pixel, shift, point.value, variant });
            return error.GridMismatch;
        }
    }
    if (x != 8193) return error.IncompleteGridTrace;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "hits")) return verifyHits(init);
    if (args.len == 2 and std.mem.eql(u8, args[1], "orders")) return verifyOrders(init);
    if (args.len == 2 and std.mem.eql(u8, args[1], "dispatch")) return verifyDispatch(init);
    if (args.len == 2 and std.mem.eql(u8, args[1], "fixed-latin")) return verifyFixedLatin(init);
    if (args.len == 2 and std.mem.eql(u8, args[1], "reflow")) return verifyReflow(init);
    if (args.len == 2 and std.mem.eql(u8, args[1], "grid")) return verifyGrid(init);
    if (args.len == 2 and std.mem.eql(u8, args[1], "atlas")) return verifyAtlas(init);
    if (args.len == 2 and std.mem.eql(u8, args[1], "sprites")) return verifySprites(init);
    if (args.len == 4 and std.mem.eql(u8, args[1], "campaign"))
        return campaign(try std.fmt.parseInt(u64, args[2], 0), try std.fmt.parseInt(usize, args[3], 0));
    if (args.len == 3 and std.mem.eql(u8, args[1], "replay")) {
        var bytes: [scroll.trace_limit]u8 = undefined;
        if (args[2].len > 2 * bytes.len) return error.TraceTooLong;
        return scroll.replay(try std.fmt.hexToBytes(&bytes, args[2]));
    }
    if (args.len == 3 and std.mem.eql(u8, args[1], "atlas-replay")) {
        var bytes: [atlas_trace.trace_limit]u8 = undefined;
        if (args[2].len > 2 * bytes.len) return error.TraceTooLong;
        return atlas_trace.replay(try std.fmt.hexToBytes(&bytes, args[2]));
    }
    if (args.len == 3 and std.mem.eql(u8, args[1], "scene-replay")) {
        var bytes: [scene_trace.trace_limit]u8 = undefined;
        if (args[2].len > 2 * bytes.len) return error.TraceTooLong;
        return scene_trace.replay(try std.fmt.hexToBytes(&bytes, args[2]));
    }
    if (args.len == 3 and std.mem.eql(u8, args[1], "dispatch-replay")) {
        var bytes: [dispatch_trace.trace_limit]u8 = undefined;
        if (args[2].len > 2 * bytes.len) return error.TraceTooLong;
        return dispatch_trace.replay(try std.fmt.hexToBytes(&bytes, args[2]));
    }
    return error.ExpectedHitsOrdersFixedLatinReflowGridAtlasSpritesCampaignOrReplay;
}
