//! OpenType features and fallback mappings. Zig rewrite under Apache-2.0
//! of crates/gpui_platform_windows/src/direct_write.rs.
const std = @import("std");
const f = @import("../font.zig");
const d = @import("native.zig");
const Allocator = std.mem.Allocator;
const defaults = [_][4]u8{ "liga".*, "clig".*, "calt".*, "kern".*, "curs".*, "abvm".*, "blwm".* };

fn apply(features: f.FontFeatures, target: anytype) !void {
    for (features.items) |item| {
        try target.add(.{ .tag = std.mem.readInt(u32, &item.tag.bytes, .little), .parameter = item.value });
    }
    outer: for (defaults) |tag| {
        for (features.items) |item| if (std.mem.eql(u8, &tag, &item.tag.bytes)) continue :outer;
        try target.add(.{ .tag = std.mem.readInt(u32, &tag, .little), .parameter = 1 });
    }
}

pub fn typography(factory: d.Factory, features: f.FontFeatures) !d.Typography {
    const typ = try d.out(d.Typography, factory.v.typography, .{factory});
    errdefer d.release(typ);
    const Target = struct {
        obj: d.Typography,
        fn add(self: @This(), feature: d.Feature) !void {
            try d.check(self.obj.v.add(self.obj, feature));
        }
    };
    try apply(features, Target{ .obj = typ });
    return typ;
}

const Range = d.UnicodeRange;
fn less(_: void, lhs: Range, rhs: Range) bool {
    return lhs.first < rhs.first;
}

fn merge(ranges: []Range) []Range {
    std.mem.sortUnstable(Range, ranges, {}, less);
    var n: usize = 0;
    for (ranges) |item| {
        if (n > 0 and item.first <= ranges[n - 1].last +| 1) {
            ranges[n - 1].last = @max(item.last, ranges[n - 1].last);
        } else {
            ranges[n] = item;
            n += 1;
        }
    }
    return ranges[0..n];
}

pub fn faceAt(set: d.Set, index: u32) !d.Face {
    const ref = try d.out(d.Reference, set.v.reference, .{ set, index });
    defer d.release(ref);
    return d.out(d.Face, ref.v.face, .{ref});
}

fn addRanges(a: Allocator, list: *std.ArrayList(Range), face: d.Face) !void {
    var count: u32 = 0;
    // The sizing call normally returns ERROR_INSUFFICIENT_BUFFER.
    _ = face.v.ranges(face, 0, null, &count);
    if (count == 0) return;
    try list.ensureUnusedCapacity(a, count);
    const available = count;
    try d.check(face.v.ranges(face, available, list.unusedCapacitySlice().ptr, &count));
    if (count > available) return error.InvalidUnicodeRange;
    list.items.len += count;
}

/// Cover the union of all faces in each family. DirectWrite chooses the
/// appropriate weight and style at mapping time.
pub fn build(a: Allocator, factory: d.Factory, collections: []const d.Collection, families: f.FontFallbacks) !?d.Fallback {
    if (families.fallbackList().len == 0) return null;
    const builder = try d.out(d.FallbackBuilder, factory.v.fallback_builder, .{factory});
    defer d.release(builder);
    var ranges: std.ArrayList(Range) = .empty;
    defer ranges.deinit(a);
    for (families.fallbackList()) |name| {
        if (std.mem.findScalar(u8, name, 0) != null) return error.InvalidFontName;
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, name);
        defer a.free(wide);
        for (collections) |collection| {
            const set = try d.out(d.Set, collection.v.set, .{collection});
            defer d.release(set);
            const matching = d.out(d.Set, set.v.matching, .{ set, wide.ptr, 400, 5, 0 }) catch |err| {
                if (err == error.OutOfMemory) return err;
                continue;
            };
            defer d.release(matching);
            const n = matching.v.count(matching);
            if (n == 0) continue;
            ranges.clearRetainingCapacity();
            for (0..n) |i| {
                const face = faceAt(matching, @intCast(i)) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    continue;
                };
                defer d.release(face);
                addRanges(a, &ranges, face) catch |err| {
                    if (err == error.OutOfMemory) return err;
                };
            }
            const merged = merge(ranges.items);
            const family: d.Wide = wide.ptr;
            if (merged.len != 0) try d.check(builder.v.mapping(builder, merged.ptr, @intCast(merged.len), &family, 1, collection, null, null, 1));
            break;
        }
    }
    const system = try d.out(d.Fallback, factory.v.fallback, .{factory});
    defer d.release(system);
    try d.check(builder.v.mappings(builder, system));
    return try d.out(d.Fallback, builder.v.create, .{builder});
}

/// A single scalar presented as an IDWriteTextAnalysisSource. MapCharacters
/// may request any suffix, including the end of the two-unit surrogate pair.
pub const Source = extern struct {
    v: *const VTable = &vtable,
    refs: u32 = 1,
    text: [2]u16 = .{ 0, 0 },
    len: u32,
    locale: d.Wide,

    const VTable = extern struct {
        unknown: d.Unknown,
        at: *const fn (*Source, u32, ?*?[*]const u16, ?*u32) callconv(d.cc) d.Hr,
        before: *const fn (*Source, u32, ?*?[*]const u16, ?*u32) callconv(d.cc) d.Hr,
        direction: *const fn (*Source) callconv(d.cc) u32,
        locale: *const fn (*Source, u32, ?*u32, ?*?[*]const u16) callconv(d.cc) d.Hr,
        substitution: *const fn (*Source, u32, ?*u32, ?*?d.Ptr) callconv(d.cc) d.Hr,
    };
    const vtable = VTable{
        .unknown = d.callbackUnknown(Source, &.{ d.iid_unknown, d.iid_source }),
        .at = at,
        .before = before,
        .direction = direction,
        .locale = localeAt,
        .substitution = substitution,
    };

    pub fn init(cp: u21, locale: d.Wide) !Source {
        if (!std.unicode.utf8ValidCodepoint(cp)) return error.InvalidCodepoint;
        var result = Source{ .locale = locale, .len = if (cp > 0xffff) 2 else 1 };
        if (result.len == 2) {
            const v = cp - 0x10000;
            result.text = .{ @intCast(0xd800 + (v >> 10)), @intCast(0xdc00 + (v & 1023)) };
        } else result.text[0] = @intCast(cp);
        return result;
    }

    fn write(ptr: ?*?[*]const u16, len: ?*u32, start: ?[*]const u16, count: u32) d.Hr {
        if (ptr == null or len == null) return d.null_pointer;
        ptr.?.* = start;
        len.?.* = count;
        return 0;
    }

    fn at(self: *Source, pos: u32, ptr: ?*?[*]const u16, len: ?*u32) callconv(d.cc) d.Hr {
        return write(ptr, len, if (pos < self.len) self.text[pos..].ptr else null, self.len -| pos);
    }
    fn before(self: *Source, pos: u32, ptr: ?*?[*]const u16, len: ?*u32) callconv(d.cc) d.Hr {
        if (pos == 0 or pos > self.len) return write(ptr, len, null, 0);
        return write(ptr, len, &self.text, pos);
    }
    fn direction(_: *Source) callconv(d.cc) u32 {
        return 0;
    }
    fn localeAt(self: *Source, pos: u32, len: ?*u32, ptr: ?*?[*]const u16) callconv(d.cc) d.Hr {
        return write(ptr, len, self.locale, self.len -| pos);
    }
    fn substitution(self: *Source, pos: u32, len: ?*u32, value: ?*?d.Ptr) callconv(d.cc) d.Hr {
        if (len == null or value == null) return d.null_pointer;
        len.?.* = self.len -| pos;
        value.?.* = null;
        return 0;
    }
};

test "UTF-16 fallback source supports both directions and COM identity" {
    const t = std.testing;
    var src = try Source.init('😀', std.unicode.utf8ToUtf16LeStringLiteral("en-US"));
    var ptr: ?[*]const u16 = null;
    var len: u32 = 0;
    try d.check(src.v.at(&src, 1, &ptr, &len));
    try t.expectEqual(1, len);
    try t.expectEqual(0xde00, ptr.?[0]);
    try d.check(src.v.before(&src, 2, &ptr, &len));
    try t.expectEqualSlices(u16, &.{ 0xd83d, 0xde00 }, ptr.?[0..len]);
    for ([_]u32{ 3, 0xffffffff }) |pos| {
        try d.check(src.v.before(&src, pos, &ptr, &len));
        try t.expect(len == 0 and ptr == null);
        try d.check(src.v.at(&src, pos, &ptr, &len));
        try t.expect(len == 0 and ptr == null);
    }
    try t.expectEqual(d.null_pointer, src.v.at(&src, 0, null, &len));
    try t.expectError(error.InvalidCodepoint, Source.init(0xd800, src.locale));
    const same = try d.query(*Source, &src, &d.iid_source);
    try t.expect(same == &src and src.refs == 2);
    d.release(same);
    try t.expectEqual(1, src.refs);
    try t.expectError(error.UnsupportedDirectWriteInterface, d.query(d.Ptr, &src, &d.iid_renderer));
}

test "explicit OpenType values precede unmentioned defaults" {
    const Recorder = struct {
        items: [10]d.Feature = undefined,
        n: usize = 0,
        fn add(self: *@This(), feature: d.Feature) !void {
            self.items[self.n] = feature;
            self.n += 1;
        }
    };
    var recorder: Recorder = .{};
    try apply(.init(&.{ .{ .tag = .CALT, .value = 0 }, .{ .tag = .expectValid("ss01".*), .value = 3 } }), &recorder);
    try std.testing.expectEqual(8, recorder.n);
    try std.testing.expectEqual(0x746c6163, recorder.items[0].tag);
    try std.testing.expectEqual(0, recorder.items[0].parameter);
    try std.testing.expectEqual(3, recorder.items[1].parameter);
    for (recorder.items[2..recorder.n]) |entry| {
        try std.testing.expect(entry.tag != recorder.items[0].tag and entry.parameter == 1);
    }
}

test "randomized range coalescing preserves coverage and adjacency" {
    var random = std.Random.DefaultPrng.init(0x1947bcee);
    for (0..100) |_| {
        var ranges: [48]Range = undefined;
        var expected: [256]bool = @splat(false);
        for (&ranges) |*item| {
            const first = random.random().int(u8);
            const last = first +| random.random().int(u4);
            item.* = .{ .first = first, .last = last };
            @memset(expected[first..][0 .. @as(usize, last) - first + 1], true);
        }
        var actual: [256]bool = @splat(false);
        const merged = merge(&ranges);
        for (merged, 0..) |r, i| {
            if (i != 0) try std.testing.expect(merged[i - 1].last + 1 < r.first);
            @memset(actual[r.first .. r.last + 1], true);
        }
        try std.testing.expectEqualSlices(bool, &expected, &actual);
    }
}
