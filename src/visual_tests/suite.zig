//! Offline image-browser selection and statistics. Zig rewrite under Apache-2.0
//! of crates/gpui_visual_tests/site/suite.js and tests/suite.test.mjs.
//! Supply an arena for the returned lists. Sources and image entries are borrowed.
const std = @import("std");
const ImageEntry = @import("manifest.zig").ImageEntry;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Map = std.json.ArrayHashMap;
const t = std.testing;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
pub const Kind = enum { latest, baseline, against, custom };
pub const Source = struct { kind: Kind, os: Str, id: Str };
pub const Selection = struct {
    source: ?Kind = null,
    hide: []const Str = &.{},
    a: ?Str = null,
    b: ?Str = null,
};
pub const Pair = [2]?*const Source;
pub const Group = []const ?*const Source;
pub const Comparisons = struct {
    kinds: []const Kind,
    kind: Kind,
    platforms: []const Str,
    selected: []const Str,
    groups: []const Group,
    pairs: []const Pair,
};

fn has(names: []const Str, value: Str) bool {
    for (names) |name| if (eq(name, value)) return true;
    return false;
}
fn less(_: void, x: Str, y: Str) bool {
    return std.mem.lessThan(u8, x, y);
}
fn group(a: Allocator, sources: []const Source, selected: []const Str, kind: Kind) !Group {
    const g = try a.alloc(?*const Source, selected.len);
    for (g, selected) |*item, os| {
        item.* = for (sources) |*source| {
            if (source.kind == kind and eq(os, source.os)) break source;
        } else null;
    }
    return g;
}

/// Resolve the selected platforms to unique pairs, preserving absent sources
/// for baseline comparisons. Hiding every platform restores the whole list.
pub fn comparisons(arena: Allocator, sources: []const Source, options: Selection) !Comparisons {
    if (sources.len == 0) return error.NoSources;
    var kinds: std.ArrayList(Kind) = .empty;
    for (sources) |src| {
        if (src.kind == .against or src.kind == .custom) return error.InvalidSource;
        if (std.mem.indexOfScalar(Kind, kinds.items, src.kind) == null) try kinds.append(arena, src.kind);
    }
    if (kinds.items.len > 1) try kinds.append(arena, .against);
    if (sources.len > 1) try kinds.append(arena, .custom);
    const requested = options.source orelse kinds.items[0];
    const kind = if (std.mem.indexOfScalar(Kind, kinds.items, requested) != null) requested else kinds.items[0];
    var platforms: std.ArrayList(Str) = .empty;
    for (sources) |src| {
        if (kind != .against and src.kind != kind) continue;
        if (!has(platforms.items, src.os)) try platforms.append(arena, src.os);
    }
    std.mem.sort(Str, platforms.items, {}, less);
    var enabled: std.ArrayList(Str) = .empty;
    for (platforms.items) |os| if (!has(options.hide, os)) try enabled.append(arena, os);
    const selected = if (enabled.items.len == 0) platforms.items else enabled.items;
    const groups = try arena.alloc(Group, if (kind == .against) 2 else 1);
    var pairs: std.ArrayList(Pair) = .empty;
    switch (kind) {
        .custom => {
            const first = for (sources) |*src| {
                if (options.a != null and eq(options.a.?, src.id)) break src;
            } else &sources[0];
            var any: ?*const Source = null;
            var same_os: ?*const Source = null;
            const second = for (sources) |*src| {
                if (src == first) continue;
                if (options.b != null and eq(options.b.?, src.id)) break src;
                if (any == null) any = src;
                if (same_os == null and eq(src.os, first.os)) same_os = src;
            } else same_os orelse any.?;
            try pairs.append(arena, .{ first, second });
            groups[0] = &pairs.items[0];
        },
        .against => {
            groups[0] = try group(arena, sources, selected, .latest);
            groups[1] = try group(arena, sources, selected, .baseline);
            for (groups[1], groups[0]) |old, now| try pairs.append(arena, .{ old, now });
        },
        else => {
            groups[0] = try group(arena, sources, selected, kind);
            for (groups[0], 0..) |x, i| {
                for (groups[0][i + 1 ..]) |y| try pairs.append(arena, .{ x, y });
            }
        },
    }
    return .{ .kinds = kinds.items, .kind = kind, .platforms = platforms.items, .selected = selected, .groups = groups, .pairs = pairs.items };
}

/// Schema of data/comparisons.json. Each histogram is indexed by the
/// maximum absolute RGBA channel delta, with trailing zeroes omitted.
pub const Data = Map(struct { sizes: Map([2]u32), pairs: Map([]const u64) });
pub const Stats = union(enum) {
    missing_image,
    different_sizes,
    measured: struct { count: u64, max: u8, share: f64 },
};
pub const Query = struct {
    scene: ?Str = null,
    scale: ?f32 = null,
    backdrop: ?Str = null,
    tolerance: u8,
    filter: enum { all, different, identical } = .all,
    sort: enum { scene, count, share, max } = .scene,
};
pub const Row = struct {
    image: *const ImageEntry,
    stats: []const Stats,
    score: f64,
    fn descending(_: void, l: Row, r: Row) bool {
        return l.score > r.score;
    }
};
fn pairKey(a: Allocator, pair: Pair) !?Str {
    const l = (pair[0] orelse return null).id;
    const r = (pair[1] orelse return null).id;
    const sorted = less({}, l, r);
    return try std.fmt.allocPrint(a, "{s}|{s}", .{ if (sorted) l else r, if (sorted) r else l });
}
fn measure(data: *const Data, file: Str, pair: Pair, key: ?Str, tolerance: u8) !Stats {
    const item = data.map.get(file) orelse return .missing_image;
    if (key == null) return .missing_image;
    const size = item.sizes.map.get(pair[0].?.id) orelse return .missing_image;
    if (!item.sizes.map.contains(pair[1].?.id)) return .missing_image;
    const hist = item.pairs.map.get(key.?) orelse return .different_sizes;
    const total = @as(u64, size[0]) * size[1];
    if (hist.len > 256 or total == 0) return error.InvalidHistogram;
    var count: u64 = 0;
    var max: u8 = 0;
    for (hist, 0..) |frequency, delta| {
        if (delta <= tolerance or frequency == 0) continue;
        if (frequency > total - count) return error.InvalidHistogram;
        count += frequency;
        max = @intCast(delta);
    }
    return .{ .measured = .{ .count = count, .max = max, .share = @as(f64, @floatFromInt(count)) / @as(f64, @floatFromInt(total)) } };
}

/// Rank images by their worst selected pair. Ties keep catalog order.
pub fn query(arena: Allocator, images: []const ImageEntry, data: *const Data, pairs: []const Pair, q: Query) ![]const Row {
    const keys = try arena.alloc(?Str, pairs.len);
    for (pairs, keys) |p, *key| key.* = try pairKey(arena, p);
    var rows: std.ArrayList(Row) = .empty;
    for (images) |*image| {
        if (q.scene) |name| if (name.len != 0 and !eq(name, image.scene)) continue;
        if (q.scale) |scale| if (scale != image.scale) continue;
        if (q.backdrop) |backdrop| if (backdrop.len != 0 and !eq(backdrop, image.backdrop)) continue;
        const stats = try arena.alloc(Stats, pairs.len);
        var different = false;
        var score: f64 = if (q.sort == .scene) 0 else -std.math.inf(f64);
        for (stats, pairs, keys) |*stat, p, key| {
            stat.* = try measure(data, image.file, p, key, q.tolerance);
            if (stat.* != .measured) {
                different = true;
                score = @max(score, -1);
                continue;
            }
            const m = stat.measured;
            different = different or m.count > 0;
            const value: f64 = switch (q.sort) {
                .scene => 0,
                .count => @floatFromInt(m.count),
                .max => @floatFromInt(m.max),
                .share => m.share,
            };
            score = @max(score, value);
        }
        if (q.filter == .different and !different or q.filter == .identical and different) continue;
        try rows.append(arena, .{ .image = image, .stats = stats, .score = score });
    }
    std.mem.sort(Row, rows.items, {}, Row.descending);
    return rows.items;
}

const sources_fixture = [_]Source{
    .{ .kind = .latest, .os = "linux", .id = "latest:linux" },
    .{ .kind = .latest, .os = "macos", .id = "latest:macos" },
    .{ .kind = .latest, .os = "windows", .id = "latest:windows" },
    .{ .kind = .baseline, .os = "linux", .id = "baseline:linux" },
    .{ .kind = .baseline, .os = "macos", .id = "baseline:macos" },
    .{ .kind = .baseline, .os = "windows", .id = "baseline:windows" },
};
test "visual suite unique platform pairs, missing baselines, custom fallback and hiding" {
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const s = &sources_fixture;
    try t.expectEqualSlices(Pair, &.{ .{ &s[0], &s[1] }, .{ &s[0], &s[2] }, .{ &s[1], &s[2] } }, (try comparisons(a, s, .{})).pairs);
    try t.expectEqualSlices(Pair, &.{.{ &s[3], &s[5] }}, (try comparisons(a, s, .{ .source = .baseline, .hide = &.{"macos"} })).pairs);
    try t.expectEqualSlices(Pair, &.{ .{ &s[3], &s[0] }, .{ &s[4], &s[1] }, .{ &s[5], &s[2] } }, (try comparisons(a, s, .{ .source = .against })).pairs);
    try t.expectEqualSlices(Pair, &.{.{ &s[2], &s[3] }}, (try comparisons(a, s, .{ .source = .custom, .a = s[2].id, .b = s[3].id })).pairs);
    try t.expectEqualSlices(Pair, &.{.{ &s[2], &s[5] }}, (try comparisons(a, s, .{ .source = .custom, .a = s[2].id, .b = s[2].id })).pairs);
    const partial = try comparisons(a, s[0..4], .{ .source = .against, .hide = &.{ "linux", "windows", "macos" } });
    try t.expectEqual(3, partial.selected.len);
    try t.expectEqual(Pair{ null, &s[2] }, partial.pairs[2]);
    try t.expectError(error.NoSources, comparisons(a, &.{}, .{}));
}
fn entry(file: Str) ImageEntry {
    return .{ .file = file, .scene = "text", .frame = "default", .scale = 2, .backdrop = "dark", .width = 10, .height = 1 };
}
const images_fixture = [_]ImageEntry{ entry("small"), entry("large"), entry("same") };
fn sample(a: Allocator, data: *Data, file: Str, width: u32, hist: []const u64) !void {
    const item = try data.map.getOrPut(a, file);
    item.value_ptr.* = .{ .sizes = .{}, .pairs = .{} };
    for (sources_fixture[0..3]) |src| try item.value_ptr.sizes.map.put(a, src.id, .{ width, 1 });
    const zero = try a.alloc(u64, 1);
    zero[0] = width;
    try item.value_ptr.pairs.map.put(a, "latest:linux|latest:macos", zero);
    try item.value_ptr.pairs.map.put(a, "latest:linux|latest:windows", hist);
    try item.value_ptr.pairs.map.put(a, "latest:macos|latest:windows", hist);
}
test "visual suite strict tolerance, stable score ties and worst selected pair" {
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const pairs = (try comparisons(a, &sources_fixture, .{})).pairs;
    var data = Data{};
    try sample(a, &data, "small", 2, &.{ 1, 0, 0, 1 });
    try sample(a, &data, "large", 10, &.{ 7, 0, 3 });
    try sample(a, &data, "same", 10, &.{10});
    const cases = [_]struct { Query, []const usize }{
        .{ .{ .tolerance = 2, .filter = .different }, &.{0} },
        .{ .{ .tolerance = 2, .filter = .identical }, &.{ 1, 2 } },
        .{ .{ .tolerance = 255, .filter = .identical }, &.{ 0, 1, 2 } },
        .{ .{ .tolerance = 1, .scale = 1 }, &.{} },
        .{ .{ .tolerance = 1, .backdrop = "light" }, &.{} },
        .{ .{ .tolerance = 1, .scene = "other" }, &.{} },
        .{ .{ .tolerance = 1, .sort = .count }, &.{ 1, 0, 2 } },
        .{ .{ .tolerance = 1, .sort = .share }, &.{ 0, 1, 2 } },
        .{ .{ .tolerance = 1, .sort = .max }, &.{ 0, 1, 2 } },
    };
    for (cases) |case| {
        const rows = try query(a, &images_fixture, &data, pairs, case[0]);
        try t.expectEqual(case[1].len, rows.len);
        for (case[1], rows) |i, row| try t.expectEqual(&images_fixture[i], row.image);
    }
}
test "visual suite missing and resized images always differ" {
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const pairs = (try comparisons(a, &sources_fixture, .{})).pairs;
    var data = Data{};
    try sample(a, &data, "same", 10, &.{10});
    try t.expect(data.map.getPtr("same").?.pairs.map.swapRemove("latest:linux|latest:windows"));
    const rows = try query(a, &images_fixture, &data, pairs, .{ .tolerance = 255, .filter = .different });
    try t.expectEqual(3, rows.len);
    try t.expect(rows[0].stats[0] == .missing_image);
    try t.expect(rows[2].stats[1] == .different_sizes);
}
