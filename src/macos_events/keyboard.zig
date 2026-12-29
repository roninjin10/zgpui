//! Keyboard layout snapshots and equivalent shortcuts. Zig rewrite under
//! Apache-2.0 of zed-industries/gpui crates/gpui_platform_macos/src/keyboard.rs
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const ns = @import("native.zig");
const tables = @import("equivalents.zig");
const keys = @import("../keystroke.zig");
const Allocator = std.mem.Allocator;

/// Owns both strings and the equivalent map. Keep the snapshot at a stable
/// address while any asPlatform or mapper view is in use.
pub const MacKeyboardLayout = struct {
    identifier: []const u8,
    localized_name: []const u8,
    keyboard_mapper: MacKeyboardMapper,

    /// Capture the current *layout*, including the layout underlying an IME.
    /// A missing source or missing string property produces an empty string.
    pub fn init(allocator: Allocator) !MacKeyboardLayout {
        if (!ns.onMainThread()) return error.NotMainThread;
        const pool = ns.objc_autoreleasePoolPush();
        defer ns.objc_autoreleasePoolPop(pool);
        const source = ns.TISCopyCurrentKeyboardLayoutInputSource() orelse return initWithName(allocator, "", "");
        defer ns.CFRelease(source);
        return initWithName(
            allocator,
            ns.utf8(ns.TISGetInputSourceProperty(source, ns.kTISPropertyInputSourceID)),
            ns.utf8(ns.TISGetInputSourceProperty(source, ns.kTISPropertyLocalizedName)),
        );
    }

    /// Build an independent snapshot from borrowed UTF-8.
    pub fn initWithName(allocator: Allocator, layout_id: []const u8, layout_name: []const u8) Allocator.Error!MacKeyboardLayout {
        const identifier = try allocator.dupe(u8, layout_id);
        errdefer allocator.free(identifier);
        const localized_name = try allocator.dupe(u8, layout_name);
        errdefer allocator.free(localized_name);
        return .{
            .identifier = identifier,
            .localized_name = localized_name,
            .keyboard_mapper = try .init(allocator, identifier),
        };
    }

    pub fn deinit(self: *MacKeyboardLayout, allocator: Allocator) void {
        self.keyboard_mapper.deinit(allocator);
        allocator.free(self.localized_name);
        allocator.free(self.identifier);
        self.* = undefined;
    }

    pub fn id(self: *const MacKeyboardLayout) []const u8 {
        return self.identifier;
    }

    pub fn name(self: *const MacKeyboardLayout) []const u8 {
        return self.localized_name;
    }

    /// Borrow a mapper for the lifetime of this layout. For a longer-lived
    /// mapper use MacKeyboardMapper.init with this snapshot's id.
    pub fn mapper(self: *const MacKeyboardLayout) keys.PlatformKeyboardMapper {
        return self.keyboard_mapper.asPlatform();
    }

    pub fn asPlatform(self: *const MacKeyboardLayout) keys.PlatformKeyboardLayout {
        return .{ .id = self.id(), .name = self.name(), .mapper = self.mapper() };
    }
};

/// Owns the per-layout shortcut map. Unlisted layouts use identity mapping.
pub const MacKeyboardMapper = struct {
    equivalents: ?keys.KeyEquivalents = null,

    pub fn init(allocator: Allocator, layout_id: []const u8) Allocator.Error!MacKeyboardMapper {
        const pairs = tables.lookup(layout_id) orelse return .{};
        var map: keys.KeyEquivalents = .empty;
        try map.ensureTotalCapacity(allocator, @intCast(pairs.len));
        for (pairs) |pair| map.putAssumeCapacityNoClobber(pair[0], pair[1]);
        return .{ .equivalents = map };
    }

    pub fn deinit(self: *MacKeyboardMapper, allocator: Allocator) void {
        if (self.equivalents) |*map| map.deinit(allocator);
        self.* = undefined;
    }

    pub fn getKeyEquivalents(self: *const MacKeyboardMapper) ?*const keys.KeyEquivalents {
        return if (self.equivalents) |*map| map else null;
    }

    /// The view borrows this mapper. Mapped bindings own their strings.
    pub fn asPlatform(self: *const MacKeyboardMapper) keys.PlatformKeyboardMapper {
        return .{ .context = self, .map_fn = mapBorrowed, .equivalents = self.getKeyEquivalents() };
    }

    fn mapBorrowed(context: ?*const anyopaque, allocator: Allocator, stroke: keys.Keystroke, enabled: bool) Allocator.Error!keys.KeybindingKeystroke {
        const self: *const MacKeyboardMapper = @ptrCast(@alignCast(context.?));
        return self.mapKeyEquivalent(allocator, stroke, enabled);
    }

    /// Remap just one Unicode scalar, preserving all modifiers and key_char.
    pub fn mapKeyEquivalent(self: *const MacKeyboardMapper, allocator: Allocator, stroke: keys.Keystroke, enabled: bool) Allocator.Error!keys.KeybindingKeystroke {
        var mapped = stroke;
        var buffer: [4]u8 = undefined;
        const equivalent = if (enabled) self.lookup(stroke.key) else null;
        if (equivalent) |value| {
            const len = std.unicode.utf8Encode(value, &buffer) catch unreachable;
            mapped.key = buffer[0..len];
        }
        return .fromKeystroke(allocator, mapped);
    }

    fn lookup(self: *const MacKeyboardMapper, text: []const u8) ?u21 {
        const map = self.getKeyEquivalents() orelse return null;
        if (text.len == 0 or text.len > 4) return null;
        var it = (std.unicode.Utf8View.init(text) catch return null).iterator();
        const key = it.nextCodepoint() orelse return null;
        return if (it.nextCodepoint() == null) map.get(key) else null;
    }
};

const testing = std.testing;
const alloc = testing.allocator;

test "all 59 layouts and 1282 localized shortcut pairs through platform adapters" {
    var layouts: usize = 0;
    var entries: usize = 0;
    for (tables.groups) |group| {
        for (group.ids) |id| {
            layouts += 1;
            var owner = try MacKeyboardLayout.initWithName(alloc, id, "Localisé");
            defer owner.deinit(alloc);
            const layout = owner.asPlatform();
            try testing.expectEqualStrings(id, layout.id);
            try testing.expectEqualStrings("Localisé", layout.name);
            const map = layout.mapper.getKeyEquivalents().?;
            try testing.expectEqual(group.pairs.len, map.count());
            for (group.pairs) |pair| {
                entries += 1;
                try testing.expectEqual(pair[1], map.get(pair[0]).?);
                var from: [4]u8 = undefined;
                var to: [4]u8 = undefined;
                const key = from[0..try std.unicode.utf8Encode(pair[0], &from)];
                const expected = to[0..try std.unicode.utf8Encode(pair[1], &to)];
                const stroke: keys.Keystroke = .{ .key = key, .modifiers = @bitCast(@as(u5, @truncate(entries))), .key_char = "𐐀" };
                var result = try keys.KeybindingKeystroke.newWithMapper(alloc, stroke, true, layout.mapper);
                defer result.deinit(alloc);
                try testing.expectEqualStrings(expected, result.display_key);
                try testing.expectEqualStrings(expected, result.inner.key);
                try testing.expectEqualStrings("𐐀", result.inner.key_char.?);
                try testing.expect(stroke.modifiers.eql(result.inner.modifiers));
                try testing.expect(stroke.modifiers.eql(result.display_modifiers));
            }
        }
    }
    try testing.expectEqual(59, layouts);
    try testing.expectEqual(1282, entries);
}

test "optional localization, identity layouts and multi-scalar keys" {
    var mapper = try MacKeyboardMapper.init(alloc, "com.apple.keylayout.German");
    defer mapper.deinit(alloc);
    var disabled = try mapper.mapKeyEquivalent(alloc, .{ .key = "[" }, false);
    defer disabled.deinit(alloc);
    try testing.expectEqualStrings("[", disabled.inner.key);
    for ([_][]const u8{ "", "[]", "[\u{301}", "🧑", "enter", "a", "\xff" }) |key| {
        var result = try mapper.mapKeyEquivalent(alloc, .{ .key = key }, true);
        defer result.deinit(alloc);
        try testing.expectEqualStrings(key, result.inner.key);
    }
    for ([_][]const u8{ "", "com.apple.keylayout.US", "com.apple.keylayout.german", "German" }) |id| {
        var other = try MacKeyboardMapper.init(alloc, id);
        defer other.deinit(alloc);
        try testing.expect(other.asPlatform().getKeyEquivalents() == null);
        var result = try other.mapKeyEquivalent(alloc, .{ .key = "[" }, true);
        defer result.deinit(alloc);
        try testing.expectEqualStrings("[", result.inner.key);
    }
}

fn exerciseLayout(allocator: Allocator) !void {
    var binding = blk: {
        var layout = try MacKeyboardLayout.initWithName(allocator, "com.apple.keylayout.German", "Deutsch");
        defer layout.deinit(allocator);
        break :blk try layout.mapper().mapKeyEquivalent(allocator, .{ .key = "[", .key_char = "[" }, true);
    };
    defer binding.deinit(allocator);
    try testing.expectEqualStrings("ö", binding.inner.key);
    try testing.expectEqualStrings("[", binding.inner.key_char.?);
}

test "mapped bindings outlive snapshots and every failed allocation unwinds" {
    try testing.checkAllAllocationFailures(alloc, exerciseLayout, .{});
}

test "current native layout copies both TIS properties" {
    const pool = ns.objc_autoreleasePoolPush();
    defer ns.objc_autoreleasePoolPop(pool);
    const source = ns.TISCopyCurrentKeyboardLayoutInputSource() orelse return error.MissingSource;
    defer ns.CFRelease(source);
    var layout = try MacKeyboardLayout.init(alloc);
    defer layout.deinit(alloc);
    try testing.expect(layout.id().len != 0 and layout.name().len != 0);
    try testing.expectEqualStrings(ns.utf8(ns.TISGetInputSourceProperty(source, ns.kTISPropertyInputSourceID)), layout.id());
    try testing.expectEqualStrings(ns.utf8(ns.TISGetInputSourceProperty(source, ns.kTISPropertyLocalizedName)), layout.name());
}
