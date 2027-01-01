//! Keystroke and menu conversion. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui crates/gpui_platform_macos/src/events.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const ime = @import("ime.zig");
const ns = @import("native.zig");
const keys = @import("../keystroke.zig");
const translation = @import("translation.zig");
const ModifierFlags = @import("modifiers.zig").ModifierFlags;
const Allocator = std.mem.Allocator;
const Keystroke = keys.Keystroke;
const Modifiers = keys.Modifiers;

pub const escape_key: u16 = 0x1b;
const first_function = 0xf700; // NSUpArrowFunctionKey
const last_function = 0xf747; // NSModeSwitchFunctionKey
const f1 = 0xf704;

const Special = struct {
    code: u16,
    key: []const u8,
    key_char: ?[]const u8,
    menu: []const u8,

    fn init(comptime code: u16, comptime key: []const u8, comptime key_char: ?[]const u8) Special {
        // Menu items and key events disagree about forward and backward delete.
        const menu_code = switch (code) {
            0x7f => 0x08,
            0xf728 => 0x7f,
            else => code,
        };
        return .{ .code = code, .key = key, .key_char = key_char, .menu = &std.unicode.utf8EncodeComptime(menu_code) };
    }
};

const named = [_]Special{
    .init(' ', "space", " "),
    .init('\r', "enter", "\n"),
    .init('\t', "tab", "\t"),
    .init(0x7f, "backspace", null),
    .init(escape_key, "escape", null),
    .init(0xf700, "up", null),
    .init(0xf701, "down", null),
    .init(0xf702, "left", null),
    .init(0xf703, "right", null),
    .init(0xf72c, "pageup", null),
    .init(0xf72d, "pagedown", null),
    .init(0xf729, "home", null),
    .init(0xf72b, "end", null),
    .init(0xf728, "delete", null),
    // AppKit sends NSHelpFunctionKey for Insert.
    .init(0xf746, "insert", null),
};
const function_keys = blk: {
    @setEvalBranchQuota(100_000);
    var result: [35]Special = undefined;
    for (&result, 0..) |*entry, i| {
        entry.* = .init(f1 + i, std.fmt.comptimePrint("f{d}", .{i + 1}), null);
    }
    break :blk result;
};

/// Return a static menu equivalent or borrow the unrecognized key unchanged.
pub fn keyToMenuEquivalent(key: []const u8) []const u8 {
    for (named) |entry| {
        if (std.mem.eql(u8, key, entry.key)) return entry.menu;
    }
    if (key.len > 1 and key[0] == 'f') {
        for (function_keys) |entry| {
            if (std.mem.eql(u8, key, entry.key)) return entry.menu;
        }
    }
    return key;
}

fn specialKey(code: u16) ?Special {
    switch (code) {
        0x03 => return .init(0x03, "enter", "\n"), // numeric keypad
        0x19 => return .init(0x19, "tab", null), // backtab
        f1...f1 + 34 => return function_keys[code - f1],
        else => for (named) |entry| {
            if (entry.code == code) return entry;
        },
    }
    return null;
}

/// Read a borrowed key-down or key-up NSEvent on the main thread. The caller
/// owns the result and must deinit it with the same allocator.
pub fn parseKeystroke(allocator: Allocator, event: ns.Object) !Keystroke {
    if (!ns.onMainThread()) return error.NotMainThread;
    const characters = ns.utf8(ns.get(?ns.Object, event, "charactersIgnoringModifiers"));
    var it = std.unicode.Utf8View.initUnchecked(characters).iterator();
    var mods = ModifierFlags.read(event).modifiers();
    if (it.nextCodepoint()) |scalar| {
        // Upstream narrows the first Unicode scalar to u16 before matching.
        const code: u16 = @truncate(scalar);
        if (code >= first_function and code <= last_function) mods.function = false;
        if (specialKey(code)) |special| {
            return (Keystroke{ .key = special.key, .key_char = special.key_char, .modifiers = mods }).clone(allocator);
        }
    }
    var layout = try translation.KeyTranslator.init();
    defer layout.deinit();
    const typed = if (ime.controlOption(mods)) ns.utf8(ns.get(?ns.Object, event, "characters")) else "";
    return parsePrintable(allocator, ns.get(u16, event, "keyCode"), mods, &layout, typed);
}

fn asciiOnly(text: []const u8) bool {
    for (text) |byte| if (!std.ascii.isAscii(byte)) return false;
    return true;
}

fn lowerAsciiOnly(text: []const u8) bool {
    for (text) |byte| if (!std.ascii.isLower(byte)) return false;
    return true;
}

fn alwaysUseCommandLayout(layout: anytype) bool {
    return !asciiOnly(layout.translate(0, .{}).slice()) and
        asciiOnly(layout.translate(0, .command()).slice());
}

fn parsePrintable(allocator: Allocator, code: u16, modifiers: Modifiers, layout: anytype, native_text: []const u8) Allocator.Error!Keystroke {
    var mods = modifiers;
    // Character input comes from the original layout, even when the shortcut
    // uses the ASCII Command layout. Never apply Caps Lock here.
    const plain = layout.translate(code, .{});
    const shifted = if (mods.shift) layout.translate(code, .shiftKey()) else plain;
    const produces_text = !mods.control and !mods.platform and !mods.function;
    const typed = if (produces_text and mods.alt) layout.translate(code, .{ .shift = mods.shift, .alt = true }) else shifted;

    const command_layout = mods.platform or alwaysUseCommandLayout(layout);
    var key = if (command_layout) layout.translate(code, .command()) else plain;
    if (mods.shift and !lowerAsciiOnly(key.slice())) {
        mods.shift = false;
        key = if (command_layout) commandShiftKey(layout, code, key, shifted) else shifted;
    }
    return (Keystroke{
        .key = key.slice(),
        .key_char = if (produces_text) typed.slice() else if (ime.printable(native_text)) native_text else null,
        .modifiers = mods,
    }).clone(allocator);
}

fn commandShiftKey(layout: anytype, code: u16, command: translation.KeyText, shifted: translation.KeyText) translation.KeyText {
    const both = layout.translate(code, .commandShift());
    if (!std.mem.eql(u8, both.slice(), command.slice())) return both;
    // Some layouts return the same text for Cmd and Cmd+Shift. Keep the
    // ordinary shifted symbol when ASCII uppercasing has no effect.
    var upper = command;
    for (upper.bytes[0..upper.len]) |*byte| byte.* = std.ascii.toUpper(byte.*);
    return if (std.mem.eql(u8, upper.slice(), command.slice())) shifted else upper;
}

const testing = std.testing;

test "menu equivalents for Enter, Shift Enter, Control Tab and both delete directions" {
    for ([_]struct { []const u8, []const u8 }{
        .{ "cmd-enter", "\r" },   .{ "cmd-shift-enter", "\r" }, .{ "ctrl-tab", "\t" },
        .{ "backspace", "\x08" }, .{ "delete", "\x7f" },        .{ "insert", "\u{f746}" },
        .{ "escape", "\x1b" },    .{ "space", " " },            .{ "pagedown", "\u{f72d}" },
    }) |case| {
        var stroke = try Keystroke.parse(testing.allocator, case[0]);
        defer stroke.deinit(testing.allocator);
        try testing.expectEqualStrings(case[1], keyToMenuEquivalent(stroke.key));
    }
    for ([_][]const u8{ "", "ß", "f0", "f01", "F1", "f36", "f1x", "return", "tab\x00" }) |unknown| {
        try testing.expectEqualStrings(unknown, keyToMenuEquivalent(unknown));
    }
    for (0..35) |i| {
        var buf: [4]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "f{d}", .{i + 1});
        var encoded: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(@intCast(f1 + i), &encoded);
        try testing.expectEqualStrings(encoded[0..len], keyToMenuEquivalent(name));
    }
}

const fixture = @import("native_test.zig");

test "native special key spellings, characters and implied Fn suppression" {
    const pool = ns.objc_autoreleasePoolPush();
    defer ns.objc_autoreleasePoolPop(pool);
    const flags = ModifierFlags{ .shift = true, .option = true, .command = true, .control = true, .function = true };
    const cases = named ++ function_keys ++ [_]Special{ .init(3, "enter", "\n"), .init(0x19, "tab", null) };
    for (cases) |expected| {
        var bytes: [5]u8 = undefined;
        const len = try std.unicode.utf8Encode(expected.code, &bytes);
        bytes[len] = 0;
        const event = try fixture.key(10, flags.raw(), bytes[0..len :0], false, 0);
        var stroke = try parseKeystroke(testing.allocator, event);
        defer stroke.deinit(testing.allocator);
        try testing.expectEqualStrings(expected.key, stroke.key);
        try testing.expectEqualDeep(expected.key_char, stroke.key_char);
        var mods = flags.modifiers();
        mods.function = expected.code < first_function;
        try testing.expect(mods.eql(stroke.modifiers));
    }
}

test "native key text comes from keyCode and the selected layout, including empty event text" {
    const pool = ns.objc_autoreleasePoolPush();
    defer ns.objc_autoreleasePoolPop(pool);
    var layout = try translation.KeyTranslator.init();
    defer layout.deinit();
    for ([_][:0]const u8{ "j", "", "👩‍🚀", "あ", "a\u{301}", "\u{f727}", "\u{f747}", "\u{f748}" }) |text| {
        const event = try fixture.key(10, 1 << 23, text, false, 0);
        var stroke = try parseKeystroke(testing.allocator, event);
        defer stroke.deinit(testing.allocator);
        const private = std.mem.eql(u8, text, "\u{f727}") or std.mem.eql(u8, text, "\u{f747}");
        try testing.expectEqual(!private, stroke.modifiers.function);
        try testing.expectEqual(private, stroke.key_char != null);
        if (private) try testing.expectEqualStrings(layout.translate(0, .{}).slice(), stroke.key_char.?);
    }
}

// Deterministic translations for layouts that vary with the macOS release.
// A non-ASCII A key with an ASCII Command-A selects the Command layout even
// when Command is up. The tested key has virtual code 1.
const LayoutCase = struct {
    plain: []const u8,
    shifted: []const u8,
    command: []const u8,
    both: []const u8,
    ascii: bool = true,
    option: []const u8 = "Ω",
    shift_option: []const u8 = "Ò",

    fn translate(self: LayoutCase, code: u16, modifiers: Modifiers) translation.KeyText {
        const value = if (code == 0)
            (if (modifiers.platform or self.ascii) "a" else "ф")
        else if (modifiers.platform)
            (if (modifiers.shift) self.both else self.command)
        else if (modifiers.alt)
            (if (modifiers.shift) self.shift_option else self.option)
        else if (modifiers.shift)
            self.shifted
        else
            self.plain;
        var text: translation.KeyText = .{ .len = value.len };
        @memcpy(text.bytes[0..value.len], value);
        return text;
    }

    fn check(self: LayoutCase, mods: Modifiers, key: []const u8, char: ?[]const u8, shift: bool) !void {
        var actual = try parsePrintable(testing.allocator, 1, mods, self, "");
        defer actual.deinit(testing.allocator);
        var expected_mods = mods;
        expected_mods.shift = shift;
        try testing.expectEqualStrings(key, actual.key);
        try testing.expectEqualDeep(char, actual.key_char);
        try testing.expect(expected_mods.eql(actual.modifiers));
    }
};

test "shortcut identity and typed text on non-ASCII, Command-switching and shifted-number layouts" {
    const armenian = LayoutCase{ .plain = "ս", .shifted = "Ս", .command = "s", .both = "S", .ascii = false };
    try armenian.check(.{}, "s", "ս", false);
    try armenian.check(.shiftKey(), "s", "Ս", true);
    try armenian.check(.commandShift(), "s", null, true);
    const dvorak = LayoutCase{ .plain = "o", .shifted = "O", .command = "s", .both = "S" };
    try dvorak.check(.{}, "o", "o", false);
    try dvorak.check(.command(), "s", null, false);
    try dvorak.check(.commandShift(), "s", null, true);
    const ukrainian = LayoutCase{ .plain = "с", .shifted = "С", .command = "s", .both = "s", .ascii = false };
    try ukrainian.check(.commandShift(), "s", null, true);
    const czech = LayoutCase{ .plain = "ý", .shifted = "7", .command = "ý", .both = "7" };
    try czech.check(.command(), "ý", null, false);
    try czech.check(.commandShift(), "7", null, false);
    try czech.check(.shiftKey(), "7", "7", false);
    const norwegian = LayoutCase{ .plain = "7", .shifted = "/", .command = "7", .both = "7" };
    try norwegian.check(.commandShift(), "/", null, false);
    const russian = LayoutCase{ .plain = "7", .shifted = ".", .command = "7", .both = "&", .ascii = false };
    try russian.check(.commandShift(), "&", null, false);
    try russian.check(.shiftKey(), "&", ".", false);
    const german = LayoutCase{ .plain = "ö", .shifted = "Ö", .command = "ö", .both = "Ö" };
    try german.check(.commandShift(), "Ö", null, false);
    try german.check(.shiftKey(), "Ö", "Ö", false);
    const mixed = LayoutCase{ .plain = "ü", .shifted = "Ü", .command = "s1", .both = "s1" };
    try mixed.check(.commandShift(), "S1", null, false);
    const missing = LayoutCase{ .plain = "", .shifted = "", .command = "", .both = "" };
    try missing.check(.shiftKey(), "", "", true);
}

test "all printable modifier combinations retain shortcut bits and gate text correctly" {
    const layout = LayoutCase{ .plain = "l", .shifted = "L", .command = "l", .both = "L" };
    for (0..32) |bits| {
        const mods: Modifiers = @bitCast(@as(u5, @intCast(bits)));
        const char: ?[]const u8 = if (mods.control or mods.platform or mods.function)
            null
        else if (mods.alt)
            (if (mods.shift) "Ò" else "Ω")
        else if (mods.shift)
            "L"
        else
            "l";
        try layout.check(mods, "l", char, mods.shift);
    }
}

test "Control+Option retains printable AppKit characters independently of the shortcut layout" {
    const pool = ns.objc_autoreleasePoolPush();
    defer ns.objc_autoreleasePoolPop(pool);
    const flags = ModifierFlags{ .control = true, .option = true };
    for ([_][:0]const u8{ ",", "å", "á", " ", "1" }) |text| {
        const event = try fixture.key(10, flags.raw(), text, false, 0);
        var stroke = try parseKeystroke(testing.allocator, event);
        defer stroke.deinit(testing.allocator);
        try testing.expectEqualStrings(text, stroke.key_char.?);
    }
}

test "Control+Option rejects the entire AppKit string when it contains a NUL" {
    const pool = ns.objc_autoreleasePoolPush();
    defer ns.objc_autoreleasePoolPop(pool);
    const create: *const fn (ns.Object, ns.Selector, [*]const u16, usize) callconv(.c) ns.Object = @ptrCast(&ns.objc_msgSend);
    const units = [_]u16{ 'a', 0, 'b' };
    const text = create(ns.objc_getClass("NSString").?, ns.sel_registerName("stringWithCharacters:length:"), &units, units.len);
    const flags = ModifierFlags{ .control = true, .option = true };
    const event = try fixture.keyWithText(10, flags.raw(), text, false, 0);
    var stroke = try parseKeystroke(testing.allocator, event);
    defer stroke.deinit(testing.allocator);
    try testing.expect(stroke.key_char == null);
}
