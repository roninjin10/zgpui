//! Layout-based key code translation. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui crates/gpui_platform_macos/src/events.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const keys = @import("../keystroke.zig");
const ns = @import("native.zig");

const max_units = 4;

/// UTF-8 for at most four UTF-16 code units, including surrogate pairs.
/// The slice borrows this value, never the Carbon layout or an autorelease pool.
pub const KeyText = struct {
    bytes: [max_units * 3]u8 = undefined,
    len: usize = 0,

    fn fromUtf16(units: []const u16) KeyText {
        var result: KeyText = .{};
        result.len = std.unicode.utf16LeToUtf8(&result.bytes, units) catch return .{};
        return result;
    }

    pub fn slice(self: *const KeyText) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// A retained TIS layout and its borrowed Unicode translation data. Use one
/// snapshot per event so every modifier variant uses the same source. Discard
/// a cached snapshot on keyboard selection changes. Main thread only.
pub const KeyTranslator = struct {
    source: ?ns.Object,
    data: ?[*]const u8,
    keyboard_type: u32,

    /// A missing layout translates to empty text, as does a missing property.
    pub fn init() error{NotMainThread}!KeyTranslator {
        if (!ns.onMainThread()) return error.NotMainThread;
        return initOwned(ns.TISCopyCurrentKeyboardLayoutInputSource());
    }

    fn initOwned(source: ?ns.Object) KeyTranslator {
        const data = if (source) |s| ns.TISGetInputSourceProperty(s, ns.kTISPropertyUnicodeKeyLayoutData) else null;
        return .{
            .source = source,
            .data = if (data != null and ns.CFDataGetLength(data.?) > 0) ns.CFDataGetBytePtr(data.?) else null,
            .keyboard_type = ns.LMGetKbdType(),
        };
    }

    pub fn deinit(self: *KeyTranslator) void {
        if (self.source) |source| ns.CFRelease(source);
        self.* = undefined;
    }

    /// The Carbon modifier byte is the high byte of the classic EventRecord
    /// flags. Only Command, Shift and Option participate in key translation.
    pub fn translate(self: *const KeyTranslator, code: u16, modifiers: keys.Modifiers) KeyText {
        const data = self.data orelse return .{};
        const mask: u32 = @as(u32, @intFromBool(modifiers.platform)) |
            (@as(u32, @intFromBool(modifiers.shift)) << 1) |
            (@as(u32, @intFromBool(modifiers.alt)) << 3);
        var state: u32 = 0;
        var buffer: [max_units]u16 = undefined;
        var count: usize = 0;
        // Action down, options zero. Allow dead keys, then resolve a pending
        // accent with Space without modifying the application's IME state.
        if (ns.UCKeyTranslate(data, code, 0, mask, self.keyboard_type, 0, &state, buffer.len, &count, &buffer) != 0) return .{};
        if (state != 0) {
            const space = 49;
            if (ns.UCKeyTranslate(data, space, 0, mask, self.keyboard_type, 0, &state, buffer.len, &count, &buffer) != 0) return .{};
        }
        if (count > buffer.len) return .{};
        return KeyText.fromUtf16(buffer[0..count]);
    }
};

const testing = std.testing;

test "UTF-16 translation handles surrogate pairs, full buffers and invalid sequences" {
    try testing.expectEqualStrings("🦊a\x00", KeyText.fromUtf16(&.{ 0xd83e, 0xdd8a, 'a', 0 }).slice());
    try testing.expectEqualStrings("零壱弐参", KeyText.fromUtf16(&.{ '零', '壱', '弐', '参' }).slice());
    for ([_][]const u16{ &.{0xd800}, &.{0xdfff}, &.{ 0xd800, 'x' } }) |units| {
        try testing.expectEqualStrings("", KeyText.fromUtf16(units).slice());
    }
    var missing = KeyTranslator.initOwned(null);
    defer missing.deinit();
    try testing.expectEqualStrings("", missing.translate(0, .{}).slice());
}

test "real current keyboard translates key codes with independent dead key states" {
    const pool = ns.objc_autoreleasePoolPush();
    defer ns.objc_autoreleasePoolPop(pool);
    var translator = try KeyTranslator.init();
    defer translator.deinit();
    try testing.expect(translator.data != null);
    try testing.expectEqualStrings(" ", translator.translate(49, .{}).slice());
    for (0..128) |code| {
        const key: u16 = @intCast(code);
        const plain = translator.translate(key, .{});
        const option = translator.translate(key, .altKey());
        try testing.expect(std.unicode.utf8ValidateSlice(option.slice()));
        try testing.expectEqualStrings(plain.slice(), translator.translate(key, .{}).slice());
    }
}

extern fn TISCreateInputSourceList(properties: ns.Object, include_all_installed: u8) ?ns.Object;
extern fn CFArrayGetValueAtIndex(array: ns.Object, index: isize) ns.Object;
extern fn CFArrayGetCount(array: ns.Object) isize;
extern fn CFRetain(value: ns.Object) ns.Object;

/// Look up just the requested installed layout. The active source never changes.
fn installedLayout(id: [:0]const u8) !KeyTranslator {
    const fixture = @import("native_test.zig");
    const dict: *const fn (ns.Object, ns.Selector, ns.Object, ns.Object) callconv(.c) ns.Object = @ptrCast(&ns.objc_msgSend);
    const filter = dict(ns.objc_getClass("NSDictionary").?, ns.sel_registerName("dictionaryWithObject:forKey:"), fixture.string(id), ns.kTISPropertyInputSourceID);
    const list = TISCreateInputSourceList(filter, 1) orelse return error.NoInputSourceList;
    defer ns.CFRelease(list);
    if (CFArrayGetCount(list) == 0) return error.MissingLayout;
    return KeyTranslator.initOwned(CFRetain(CFArrayGetValueAtIndex(list, 0)));
}

test "native installed layouts use Carbon Shift, Option, Command and dead-key Space" {
    const pool = ns.objc_autoreleasePoolPush();
    defer ns.objc_autoreleasePoolPop(pool);
    var us = try installedLayout("com.apple.keylayout.US");
    defer us.deinit();
    try testing.expectEqualStrings("a", us.translate(0, .{}).slice());
    try testing.expectEqualStrings("A", us.translate(0, .shiftKey()).slice());
    try testing.expectEqualStrings("å", us.translate(0, .altKey()).slice());
    // Resolving Option-E with the same modifiers sends Option-Space.
    // The US layout emits a spacing accent followed by a nonbreaking space.
    try testing.expectEqualStrings("´\u{a0}", us.translate(14, .altKey()).slice());
    try testing.expectEqualStrings("e", us.translate(14, .{}).slice());
    try testing.expectEqualStrings("a", us.translate(0, .command()).slice());
    var de = try installedLayout("com.apple.keylayout.German");
    defer de.deinit();
    try testing.expectEqualStrings("ö", de.translate(41, .{}).slice());
    try testing.expectEqualStrings("Ö", de.translate(41, .shiftKey()).slice());
    var fr = try installedLayout("com.apple.keylayout.French");
    defer fr.deinit();
    try testing.expectEqualStrings("q", fr.translate(0, .{}).slice());
    try testing.expectEqualStrings("&", fr.translate(18, .{}).slice());
    try testing.expectEqualStrings("1", fr.translate(18, .shiftKey()).slice());
}
