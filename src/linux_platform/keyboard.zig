//! Zig rewrite under Apache-2.0 of crates/gpui_platform_linux/src/linux/keyboard.rs
//! and the XKB helpers in linux/platform.rs.
const std = @import("std");
const native = @import("native.zig");
const p = @import("../platform.zig");
const k = @import("../keystroke.zig");
const Range = @import("../input.zig").UTF16Range;
const Allocator = std.mem.Allocator;

pub fn keyboardLayout(name: []const u8) k.PlatformKeyboardLayout {
    return .{ .id = name, .name = name };
}

/// Text and UTF-16 selection are borrowed for the duration of dispatch.
pub const ImeInput = union(enum) {
    insert_text: []const u8,
    commit_on_pointer_press: []const u8,
    set_marked_text: struct { text: []const u8, selection: ?Range = null },
    unmark_text,
    delete_text,
    clear_marked_text,

    pub fn fromXimPreedit(text: []const u8) ImeInput {
        return if (text.len == 0) .clear_marked_text else .{ .set_marked_text = .{ .text = text } };
    }

    pub fn dispatch(self: ImeInput, handler: anytype) !void {
        switch (self) {
            .insert_text => |text| try handler.replaceTextInRange(null, text),
            .commit_on_pointer_press => |text| try handler.commitTextOnPointerPress(text),
            .set_marked_text => |m| try handler.replaceAndMarkTextInRange(null, m.text, m.selection),
            .unmark_text => handler.unmarkText(),
            .delete_text => if (handler.markedTextRange()) |range| try handler.replaceTextInRange(range, ""),
            // A late empty XIM preedit must never erase a post-click selection.
            .clear_marked_text => if (handler.markedTextRange() != null) try handler.replaceAndMarkTextInRange(null, "", null),
        }
    }

    pub fn dispatchAny(self: ImeInput, comptime Handler: type, handler: p.AnyInputHandler) !void {
        try self.dispatch(handler.get(Handler) orelse return error.WrongInputHandler);
    }

    /// Temporarily take the app's handler. Keep a replacement installed by
    /// a reentrant edit, releasing the superseded handler on the UI thread.
    pub fn dispatchWindow(self: ImeInput, comptime Handler: type, window: p.PlatformWindow) !void {
        var keep = window.clone();
        defer keep.deinit();
        var handler = keep.takeInputHandler() orelse return;
        defer {
            if (keep.takeInputHandler()) |new| {
                keep.setInputHandler(new);
                handler.deinit();
            } else keep.setInputHandler(handler);
        }
        try self.dispatchAny(Handler, handler);
    }
};

pub fn guessAscii(code: u32, shift: bool) ?u8 {
    return switch (code) {
        24...35 => (if (shift) "qwertyuiop{}" else "qwertyuiop[]")[code - 24],
        38...49 => (if (shift) "asdfghjkl:\"~" else "asdfghjkl;'`")[code - 38],
        51...61 => (if (shift) "|zxcvbnm<>?" else "\\zxcvbnm,./")[code - 51],
        else => null,
    };
}

pub fn keystrokeUnderlyingDeadKey(sym: u32) ?[]const u8 {
    const marks = [_][]const u8{
        "`",
        "´",
        "^",
        "~",
        "¯",
        "˘",
        "˙",
        "¨",
        "˚",
        "˝",
        "ˇ",
        "¸",
        "˛",
        "ͅ",
        "゙",
        "゚",
        "̣̣",
        "̡",
        "̛",
        "̶̶",
        "̓̓",
        "ʽ",
        "̏",
        "˳",
        "̱",
        "ꞈ",
        "̰",
        "̮",
        "̤",
        "̯",
        "̦",
    };
    return switch (sym) {
        0xfe50...0xfe6e => marks[sym - 0xfe50],
        0xfe8a => "ə",
        0xfe8b => "Ə",
        else => null,
    };
}

pub const Key = struct {
    code: u32,
    sym: u32,
    name: []const u8,
    utf32: u32,
    utf8: []const u8,
};

fn mappedKey(key: Key, shift: bool, buf: *[1]u8) []const u8 {
    return switch (key.sym) {
        0xff0d => "enter",
        0xff55, 0xff9a => "pageup",
        0xff56, 0xff9b => "pagedown",
        0xfe20, 0xff09 => "tab",
        0x1008ff26 => "back",
        0x1008ff27 => "forward",
        0x1008ff58 => "cut",
        0x1008ff57 => "copy",
        0x1008ff6d => "paste",
        0x1008ff68 => "new",
        0x1008ff6b => "open",
        0x1008ff77 => "save",
        0x20 => "space",
        0xff08 => "backspace",
        0xffff => "delete",
        0xff1b => "escape",
        0xff51 => "left",
        0xff52 => "up",
        0xff53 => "right",
        0xff54 => "down",
        0xff50 => "home",
        0xff57 => "end",
        0xff63 => "insert",
        0x21...0x2f, 0x3a...0x40, 0x5b...0x60, 0x7b...0x7e => blk: {
            buf[0] = @intCast(key.sym);
            break :blk buf;
        },
        0xff80...0xff99, 0xff9c...0xffbd => if (std.ascii.startsWithIgnoreCase(key.name, "kp_")) key.name[3..] else key.name,
        else => blk: {
            if (key.utf8.len == 1 and key.utf8[0] < 128) {
                if (key.utf8[0] >= 33 and key.utf8[0] < 127) break :blk key.utf8;
                if (key.utf32 <= 31 and (key.name.len == 0 or !std.ascii.isDigit(key.name[0]))) {
                    buf[0] = @intCast(key.utf32 + 64);
                    break :blk buf;
                }
            } else if (guessAscii(key.code, shift)) |byte| {
                buf[0] = byte;
                break :blk buf;
            }
            break :blk key.name;
        },
    };
}

/// Produce an owned shortcut key and, independently, the composed character.
pub fn keystroke(a: Allocator, key: Key, modifiers: k.Modifiers) !k.Keystroke {
    var buf: [1]u8 = undefined;
    const shortcut = try std.ascii.allocLowerString(a, mappedKey(key, modifiers.shift, &buf));
    errdefer a.free(shortcut);
    var mods = modifiers;
    if (shortcut.len == 1 and !std.ascii.isAlphabetic(shortcut[0])) mods.shift = false;
    const typed = !(mods.control and mods.alt) and key.utf32 >= 32 and key.utf32 != 127 and key.utf8.len != 0;
    return .{ .modifiers = mods, .key = shortcut, .key_char = if (typed) try a.dupe(u8, key.utf8) else null };
}

const Ptr = *anyopaque;
const Api = struct {
    context_new: *const fn (u32) callconv(.c) ?Ptr,
    context_unref: *const fn (Ptr) callconv(.c) void,
    compose_table_new_from_locale: *const fn (Ptr, [*:0]const u8, u32) callconv(.c) ?Ptr,
    compose_table_unref: *const fn (Ptr) callconv(.c) void,
    compose_state_new: *const fn (Ptr, u32) callconv(.c) ?Ptr,
    compose_state_unref: *const fn (Ptr) callconv(.c) void,
    state_key_get_one_sym: *const fn (Ptr, u32) callconv(.c) u32,
    state_key_get_utf32: *const fn (Ptr, u32) callconv(.c) u32,
    state_key_get_utf8: *const fn (Ptr, u32, [*]u8, usize) callconv(.c) c_int,
    keysym_get_name: *const fn (u32, [*]u8, usize) callconv(.c) c_int,
    state_mod_name_is_active: *const fn (Ptr, [*:0]const u8, u32) callconv(.c) c_int,
};

/// Keep this library open until all contexts and compose states are unref'd.
pub const Xkb = struct {
    const Lib = native.Library(Api, "libxkbcommon.so.0", "xkb_");
    lib: Lib,
    pub fn init() !Xkb {
        return .{ .lib = try Lib.init() };
    }
    pub fn deinit(self: *Xkb) void {
        self.lib.deinit();
    }
    pub fn newContext(self: *const Xkb) !Ptr {
        // XKB_CONTEXT_NO_DEFAULT_INCLUDES, since the server resolves its map.
        return validateContext(self.lib.api.context_new(1));
    }
    pub fn unrefContext(self: *const Xkb, context: Ptr) void {
        self.lib.api.context_unref(context);
    }
    pub fn unrefComposeState(self: *const Xkb, state: Ptr) void {
        self.lib.api.compose_state_unref(state);
    }
    pub fn validateContext(context: ?Ptr) !Ptr {
        return context orelse error.XkbContextFailed;
    }
    pub fn composeState(self: *const Xkb, context: Ptr, lc_ctype: ?[:0]const u8) ?Ptr {
        for ([_]?[:0]const u8{ lc_ctype, "C" }) |locale| {
            const table = self.lib.api.compose_table_new_from_locale(context, locale orelse continue, 0) orelse continue;
            defer self.lib.api.compose_table_unref(table);
            return self.lib.api.compose_state_new(table, 0);
        }
        return null;
    }
    fn active(self: *const Xkb, state: Ptr, name: [*:0]const u8) bool {
        return self.lib.api.state_mod_name_is_active(state, name, 1 << 3) == 1;
    }
    pub fn modifiers(self: *const Xkb, state: Ptr) k.Modifiers {
        return .{ .control = self.active(state, "Control"), .alt = self.active(state, "Mod1"), .shift = self.active(state, "Shift"), .platform = self.active(state, "Mod4") };
    }
    pub fn capslock(self: *const Xkb, state: Ptr) k.Capslock {
        return .{ .on = self.active(state, "Lock") };
    }
    pub fn keystrokeFromXkb(self: *const Xkb, a: Allocator, state: Ptr, mods: k.Modifiers, code: u32) !k.Keystroke {
        const api = &self.lib.api;
        const sym = api.state_key_get_one_sym(state, code);
        var name: [128]u8 = undefined;
        const n = api.keysym_get_name(sym, &name, name.len);
        if (n >= name.len) return error.InvalidKeysym;
        var bytes: [64]u8 = undefined;
        const len = api.state_key_get_utf8(state, code, &bytes, bytes.len);
        if (len < 0) return error.InvalidKey;
        const text = if (len >= bytes.len) try a.alloc(u8, @as(usize, @intCast(len)) + 1) else &bytes;
        defer if (len >= bytes.len) a.free(text);
        if (len >= bytes.len and api.state_key_get_utf8(state, code, text.ptr, text.len) != len) return error.InvalidKey;
        return keystroke(a, .{ .code = code, .sym = sym, .name = name[0..@intCast(@max(0, n))], .utf32 = api.state_key_get_utf32(state, code), .utf8 = text[0..@intCast(len)] }, mods);
    }
};

test "linux XKB physical shortcuts preserve typed non-Latin characters and filter ctrl-alt" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.XkbContextFailed, Xkb.validateContext(null));
    for ([_]struct { u32, []const u8, []const u8 }{ .{ 59, "Б", "<" }, .{ 60, "Ю", ">" } }) |case| {
        var stroke = try keystroke(a, .{ .code = case[0], .sym = 0x06e2, .name = "Cyrillic", .utf8 = case[1], .utf32 = 0x411 }, .{ .shift = true });
        defer stroke.deinit(a);
        try std.testing.expectEqualStrings(case[2], stroke.key);
        try std.testing.expectEqualStrings(case[1], stroke.key_char.?);
        try std.testing.expect(!stroke.modifiers.shift);
    }
    for ([_]k.Modifiers{ .{ .control = true }, .{ .alt = true }, .{ .control = true, .alt = true } }) |mods| {
        var stroke = try keystroke(a, .{ .code = 47, .sym = 0xf6, .name = "odiaeresis", .utf8 = "ö", .utf32 = 0xf6 }, mods);
        defer stroke.deinit(a);
        try std.testing.expectEqualStrings(";", stroke.key);
        if (mods.control and mods.alt) try std.testing.expect(stroke.key_char == null) else try std.testing.expectEqualStrings("ö", stroke.key_char.?);
    }
}

test "linux XIM clearing is not a document edit and preserves late selections" {
    const Field = struct {
        mark: ?Range = .init(0, 4),
        selected: Range = .caret(4),
        edits: usize = 0,
        marks: usize = 0,
        pub fn markedTextRange(self: *@This()) ?Range {
            return self.mark;
        }
        pub fn replaceTextInRange(self: *@This(), _: ?Range, _: []const u8) !void {
            self.edits += 1;
        }
        pub fn commitTextOnPointerPress(self: *@This(), text: []const u8) !void {
            try self.replaceTextInRange(null, text);
        }
        pub fn unmarkText(self: *@This()) void {
            self.mark = null;
        }
        pub fn replaceAndMarkTextInRange(self: *@This(), _: ?Range, text: []const u8, _: ?Range) !void {
            self.marks += 1;
            self.mark = if (text.len > 0) .init(0, text.len) else null;
            self.selected = .caret(text.len);
        }
    };
    var handler = try p.AnyInputHandler.init(std.testing.allocator, Field{});
    defer handler.deinit();
    const field = handler.get(Field).?;
    try ImeInput.fromXimPreedit("kan").dispatchAny(Field, handler);
    try std.testing.expectEqual(Range.init(0, 3), field.mark.?);
    try ImeInput.fromXimPreedit("").dispatch(field);
    try std.testing.expectEqual(2, field.marks);
    try std.testing.expect(field.mark == null);
    field.* = .{};
    try @as(ImeInput, .unmark_text).dispatch(field);
    field.selected = .init(4, 9);
    try ImeInput.fromXimPreedit("").dispatch(field);
    try std.testing.expectEqual(Range.init(4, 9), field.selected);
    try std.testing.expectEqual(0, field.marks + field.edits);
}

test "linux libxkbcommon resolves a server keymap with no include paths" {
    const builtin = @import("builtin");
    if (!@import("unix.zig").desktop or !builtin.link_libc) return error.SkipZigTest;
    var xkb = try Xkb.init();
    defer xkb.deinit();
    const context = try xkb.newContext();
    defer xkb.unrefContext(context);
    const keymap =
        \\xkb_keymap {
        \\  xkb_keycodes "fixture" { minimum = 8; maximum = 255; <AB08> = 59; <AB09> = 60; };
        \\  xkb_types "fixture" {
        \\    type "TWO_LEVEL" { modifiers = Shift; map[Shift] = Level2; };
        \\  };
        \\  xkb_compatibility "fixture" {};
        \\  xkb_symbols "fixture" {
        \\    key <AB08> { type="TWO_LEVEL", [ Cyrillic_be, Cyrillic_BE ] };
        \\    key <AB09> { type="TWO_LEVEL", [ Cyrillic_yu, Cyrillic_YU ] };
        \\  };
        \\};
    ;
    const extra = struct {
        keymap_new_from_string: *const fn (Ptr, [*:0]const u8, u32, u32) callconv(.c) ?Ptr,
        keymap_unref: *const fn (Ptr) callconv(.c) void,
        state_new: *const fn (Ptr) callconv(.c) ?Ptr,
        state_update_mask: *const fn (Ptr, u32, u32, u32, u32, u32, u32) callconv(.c) u32,
        state_unref: *const fn (Ptr) callconv(.c) void,
    };
    var api: extra = undefined;
    inline for (@typeInfo(extra).@"struct".field_names) |name| @field(api, name) = xkb.lib.handle.lookup(@FieldType(extra, name), "xkb_" ++ name) orelse return error.MissingNativeSymbol;
    const map = api.keymap_new_from_string(context, keymap, 1, 0) orelse return error.InvalidKeymap;
    defer api.keymap_unref(map);
    const state = api.state_new(map) orelse return error.NoState;
    defer api.state_unref(state);
    _ = api.state_update_mask(state, 1, 0, 0, 0, 0, 0);
    try std.testing.expect(xkb.modifiers(state).shift);
    for ([_][]const u8{ "Б", "Ю" }, [_][]const u8{ "<", ">" }, 59..) |text, name, code| {
        var stroke = try xkb.keystrokeFromXkb(std.testing.allocator, state, xkb.modifiers(state), @intCast(code));
        defer stroke.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(text, stroke.key_char.?);
        try std.testing.expectEqualStrings(name, stroke.key);
    }
}

test "linux XKB punctuation, controls, keypad names and dead keys" {
    const cases = [_]struct { u32, u32, []const u8, []const u8, []const u8, bool }{
        .{ 0x61, 1, "a", "\x01", "a", true },
        .{ 0x33, 27, "3", "\x1b", "3", false },
        .{ 0xff8d, 13, "KP_Enter", "\r", "enter", true },
        .{ 0xffb0, 48, "KP_0", "0", "0", false },
        .{ 0xfe20, 9, "ISO_Left_Tab", "\t", "tab", true },
        .{ 0x1008ff57, 0, "XF86Copy", "", "copy", true },
        .{ 0xffff, 127, "Delete", "\x7f", "delete", true },
        .{ 0x21, 33, "exclam", "!", "!", false },
    };
    for (cases) |case| {
        var stroke = try keystroke(std.testing.allocator, .{ .code = 0, .sym = case[0], .utf32 = case[1], .name = case[2], .utf8 = case[3] }, .{ .shift = true });
        defer stroke.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(case[4], stroke.key);
        try std.testing.expectEqual(case[5], stroke.modifiers.shift);
        if (case[1] < 32 or case[1] == 127) try std.testing.expect(stroke.key_char == null);
    }
    try std.testing.expectEqualStrings("´", keystrokeUnderlyingDeadKey(0xfe51).?);
    try std.testing.expectEqualStrings("Ə", keystrokeUnderlyingDeadKey(0xfe8b).?);
    try std.testing.expect(keystrokeUnderlyingDeadKey(0xfe6f) == null);
    for ([_]bool{ false, true }) |shift| {
        for (0..256) |code| {
            const byte = guessAscii(@intCast(code), shift) orelse continue;
            const typed = if (shift) std.ascii.toUpper(byte) else byte;
            var stroke = try keystroke(std.testing.allocator, .{ .code = @intCast(code), .sym = typed, .utf8 = &.{typed}, .name = "key", .utf32 = typed }, .{ .shift = shift });
            defer stroke.deinit(std.testing.allocator);
            try std.testing.expectEqualStrings(&.{byte}, stroke.key);
        }
    }
}
