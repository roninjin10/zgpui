//! Localized family discovery from crates/gpui_platform_windows/src/direct_write.rs.
//! Zig rewrite under Apache-2.0.
const std = @import("std");
const d = @import("native.zig");
const Allocator = std.mem.Allocator;
const english = std.unicode.utf8ToUtf16LeStringLiteral("en-US");
const typographic = 2;
const wws = 1;

/// Decode as Windows does for display names. Preserve valid text on both
/// sides of each unpaired surrogate.
pub fn decode(a: Allocator, units: []const u16) ![]u8 {
    var it = std.unicode.Utf16LeIterator.init(units);
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(a);
    while (it.nextCodepoint() catch 0xfffd) |cp| {
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        try text.appendSlice(a, buf[0..len]);
    }
    return text.toOwnedSlice(a);
}

pub fn systemUi(a: Allocator) ![]u8 {
    var info = std.mem.zeroes(d.LogFont);
    if (d.SystemParametersInfoW(0x001f, @sizeOf(d.LogFont), &info, 0) != 0) {
        const name = std.mem.trim(u16, &info.name, &.{0});
        if (name.len != 0) return decode(a, name);
    }
    return a.dupe(u8, "Segoe UI");
}

pub fn localeName() [85:0]u16 {
    var name: [85:0]u16 = @splat(0);
    if (d.GetUserDefaultLocaleName(&name, name.len) <= 1) @memcpy(name[0..english.len], english);
    return name;
}

fn read(a: Allocator, strings: anytype, index: u32) ![:0]u16 {
    const length = try d.out(u32, strings.v.length, .{ strings, index });
    if (length == std.math.maxInt(u32)) return error.InvalidFontName;
    const result = try a.allocSentinel(u16, length, 0);
    errdefer a.free(result);
    try d.check(strings.v.string(strings, index, result.ptr, length + 1));
    return result;
}

pub fn localized(a: Allocator, strings: d.Localized, locale: d.Wide) ![:0]u16 {
    for ([_]d.Wide{ locale, english }) |candidate| {
        var index: u32 = undefined;
        var exists: i32 = undefined;
        try d.check(strings.v.find(strings, candidate, &index, &exists));
        if (exists != 0) return read(a, strings, index);
    }
    if (strings.v.count(strings) == 0) return error.InvalidFontName;
    return read(a, strings, 0);
}

/// Variable fonts may include additional axis names in the family that
/// DirectWrite uses for matching. Resolve the typographic alias once.
pub fn weightStretchStyle(a: Allocator, set: d.Set, family: d.Wide) !?[:0]u16 {
    const prop = d.Property{ .id = typographic, .value = family };
    const matching = try d.out(d.Set, set.v.by_property, .{ set, &prop, 1 });
    defer d.release(matching);
    const families = try d.out(d.Strings, matching.v.properties, .{ matching, wws });
    defer d.release(families);
    if (families.v.count(families) == 0) return null;
    return try read(a, families, 0);
}

const List = std.ArrayList([]const u8);

fn add(a: Allocator, list: *List, name: [:0]u16) !void {
    defer a.free(name);
    try list.ensureUnusedCapacity(a, 1);
    list.appendAssumeCapacity(try decode(a, name));
}

fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

fn unique(a: Allocator, list: *List) void {
    std.mem.sortUnstable([]const u8, list.items, {}, less);
    var n: usize = 0;
    for (list.items) |item| {
        if (n != 0 and std.mem.eql(u8, list.items[n - 1], item)) {
            a.free(item);
        } else {
            list.items[n] = item;
            n += 1;
        }
    }
    list.items.len = n;
}

pub fn all(a: Allocator, collections: []const d.Collection, locale: d.Wide) ![][]const u8 {
    var result: List = .empty;
    errdefer {
        for (result.items) |name| a.free(name);
        result.deinit(a);
    }
    for (collections) |collection| {
        for (0..collection.v.count(collection)) |i| {
            const family = d.out(d.Family, collection.v.family, .{ collection, @as(u32, @intCast(i)) }) catch |err| {
                if (err == error.OutOfMemory) return err;
                continue;
            };
            defer d.release(family);
            const strings = d.out(d.Localized, family.v.names, .{family}) catch |err| {
                if (err == error.OutOfMemory) return err;
                continue;
            };
            defer d.release(strings);
            try add(a, &result, localized(a, strings, locale) catch |err| {
                if (err == error.OutOfMemory) return err;
                continue;
            });
        }
        const set = try d.out(d.Set, collection.v.set, .{collection});
        defer d.release(set);
        const families = d.out(d.Strings, set.v.localized_properties, .{ set, typographic, locale }) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        defer d.release(families);
        for (0..families.v.count(families)) |i| {
            try add(a, &result, read(a, families, @intCast(i)) catch |err| {
                if (err == error.OutOfMemory) return err;
                continue;
            });
        }
    }
    unique(a, &result);
    return result.toOwnedSlice(a);
}

test "lossy name decoding and duplicate localized aliases" {
    const a = std.testing.allocator;
    const text = try decode(a, &.{ 0xd800, 'A', 0xdc00, 0xd83d, 0xde00, 0xd800 });
    defer a.free(text);
    try std.testing.expectEqualStrings("�A�😀�", text);
    var list: List = .empty;
    defer {
        for (list.items) |name| a.free(name);
        list.deinit(a);
    }
    for ([_][]const u8{ "測試", "Segoe", "測試", "Arial", "Arial" }) |name| try add(a, &list, try std.unicode.utf8ToUtf16LeAllocZ(a, name));
    unique(a, &list);
    try std.testing.expectEqual(3, list.items.len);
    try std.testing.expectEqualStrings("Arial", list.items[0]);
    try std.testing.expectEqualStrings("測試", list.items[2]);
}

test "localized names prefer the user locale, en-US, then the first available string" {
    const t = std.testing;
    const LocalizedFixture = extern struct {
        const Self = @This();
        const VTable = std.meta.Child(@FieldType(std.meta.Child(d.Localized), "v"));
        const zh = std.unicode.utf8ToUtf16LeStringLiteral("zh-TW");
        const missing = std.unicode.utf8ToUtf16LeStringLiteral("zh-CN");
        const entries = [_][:0]const u16{
            std.unicode.utf8ToUtf16LeStringLiteral("測試字型"),
            std.unicode.utf8ToUtf16LeStringLiteral("Test Font"),
        };
        const vtable = VTable{
            .base = undefined,
            .locale = undefined,
            .count = count,
            .find = find,
            .length = length,
            .string = string,
        };
        obj: std.meta.Child(d.Localized) = .{ .v = &vtable },
        n: u32 = 2,
        fn count(ptr: d.Ptr) callconv(d.cc) u32 {
            const self: *Self = @ptrCast(@alignCast(ptr));
            return self.n;
        }
        fn find(ptr: d.Ptr, name: d.Wide, index: *u32, exists: *i32) callconv(d.cc) d.Hr {
            const loc = std.mem.span(name);
            const candidate: u32 = if (std.mem.eql(u16, loc, zh)) 0 else if (std.mem.eql(u16, loc, english)) 1 else 2;
            exists.* = @intFromBool(candidate < count(ptr));
            index.* = if (exists.* != 0) candidate else 0xffffffff;
            return 0;
        }
        fn length(ptr: d.Ptr, i: u32, len: *u32) callconv(d.cc) d.Hr {
            if (i >= count(ptr)) return d.invalid_arg;
            len.* = @intCast(entries[i].len);
            return 0;
        }
        fn string(ptr: d.Ptr, i: u32, dest: [*]u16, capacity: u32) callconv(d.cc) d.Hr {
            if (i >= count(ptr) or capacity <= entries[i].len) return d.invalid_arg;
            @memcpy(dest[0..entries[i].len], entries[i]);
            dest[entries[i].len] = 0;
            return 0;
        }
    };
    var names: LocalizedFixture = .{};
    for ([_]d.Wide{ LocalizedFixture.zh, LocalizedFixture.missing, LocalizedFixture.missing }, [_]u32{ 2, 2, 1 }, [_]usize{ 0, 1, 0 }) |locale, count, i| {
        names.n = count;
        const wide = try localized(t.allocator, &names.obj, locale);
        defer t.allocator.free(wide);
        try t.expectEqualSlices(u16, LocalizedFixture.entries[i], wide);
    }
    names.n = 0;
    try t.expectError(error.InvalidFontName, localized(t.allocator, &names.obj, LocalizedFixture.missing));
}
