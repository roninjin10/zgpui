//! IME and held-key integration for the event adapter. Zig rewrite under
//! Apache-2.0 of zed-industries/gpui crates/gpui_platform_macos/src/window.rs
//! (is_ime_input_source_active, should_send_key_to_ime_first and the repeat
//! fallback in handle_key_event) at 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const ns = @import("native.zig");
const input = @import("../input.zig");
const Keystroke = @import("../keystroke.zig").Keystroke;
const KeyDownEvent = @import("../interactive.zig").KeyDownEvent;

/// Query the active input source, not its underlying keyboard layout. Plain
/// non-ASCII layouts and ASCII-capable IME modes do not take printable keys
/// ahead of bindings. As in GPUI, a missing main-thread marker yields false.
pub fn isImeInputSourceActive() bool {
    if (!ns.onMainThread()) return false;
    const source = ns.TISCopyCurrentKeyboardInputSource() orelse return false;
    defer ns.CFRelease(source);
    const kind = ns.TISGetInputSourceProperty(source, ns.kTISPropertyInputSourceType);
    const ascii = ns.TISGetInputSourceProperty(source, ns.kTISPropertyInputSourceIsASCIICapable);
    return isComposingMode(kind, ascii);
}

fn isComposingMode(kind: ?ns.Object, ascii: ?ns.Object) bool {
    return kind != null and ns.CFEqual(kind.?, ns.kTISTypeKeyboardInputMode) != 0 and
        (ascii == null or ns.CFBooleanGetValue(ascii.?) == 0);
}

/// Call before dispatching a key down. Pass a borrowed optional pointer to
/// input.PlatformInputHandler. The handler remains responsible for checking
/// focus, pending chords and Option shortcut bindings in its live context.
pub fn shouldSendKeyToImeFirst(stroke: *const Keystroke, handler: anytype) bool {
    return imeFirst(stroke, handler, isImeInputSourceActive);
}

fn imeFirst(stroke: *const Keystroke, handler: anytype, comptime active: fn () bool) bool {
    const marked: ?input.UTF16Range = if (handler) |h| h.markedTextRange() else null;
    if (marked != null) return true;
    const mods = stroke.modifiers;
    if (mods.control or mods.function or mods.platform) return false;
    // A candidate menu can consume arrows or Escape without marked text.
    const text = stroke.key_char orelse return true;
    if (!printable(text)) return false;
    const h = handler orelse return false;
    if (!active()) return false;
    return if (mods.alt) h.queryPrefersImeForKeystroke(stroke) else h.queryPrefersImeForPrintableKeys();
}

pub fn controlOption(mods: @import("../keystroke.zig").Modifiers) bool {
    return mods.control and mods.alt and !mods.platform and !mods.function;
}

pub fn printable(text: []const u8) bool {
    var it = (std.unicode.Utf8View.init(text) catch return false).iterator();
    while (it.nextCodepoint()) |c| {
        if (c <= 0x1f or (c >= 0x7f and c <= 0x9f)) return false;
    }
    return text.len != 0;
}

/// AppKit sends key equivalents before keyDown. Insert unbound text here
/// because the matching keyDown is suppressed as a duplicate.
pub fn insertUnhandledKey(event: *const KeyDownEvent, handler: anytype) std.mem.Allocator.Error!bool {
    if (try insertHeldKey(event, handler)) return true;
    const stroke = event.keystroke;
    if (!controlOption(stroke.modifiers)) return false;
    const text = stroke.key_char orelse return false;
    if (!printable(text)) return false;
    const h = handler orelse return false;
    try h.replaceTextInRange(null, text);
    return true;
}

/// For a held key left unhandled by ordinary dispatch, insert its character
/// when the handler has disabled Apple's accent picker. Call only on the
/// dispatch-first path. A true result consumes the event.
pub fn insertHeldKey(event: *const KeyDownEvent, handler: anytype) std.mem.Allocator.Error!bool {
    if (!event.is_held) return false;
    const text = event.keystroke.key_char orelse return false;
    const h = handler orelse return false;
    if (h.applePressAndHoldEnabled()) return false;
    try h.replaceTextInRange(null, text);
    return true;
}

const testing = std.testing;
extern const kCFBooleanTrue: ns.Object;
extern const kCFBooleanFalse: ns.Object;
extern const kTISTypeKeyboardLayout: ns.Object;

test "native IME source classification distinguishes input modes and plain layouts" {
    const pool = ns.objc_autoreleasePoolPush();
    defer ns.objc_autoreleasePoolPop(pool);
    try testing.expect(!isComposingMode(null, null));
    try testing.expect(!isComposingMode(kTISTypeKeyboardLayout, kCFBooleanFalse));
    try testing.expect(!isComposingMode(ns.kTISTypeKeyboardInputMode, kCFBooleanTrue));
    try testing.expect(isComposingMode(ns.kTISTypeKeyboardInputMode, kCFBooleanFalse));
    try testing.expect(isComposingMode(ns.kTISTypeKeyboardInputMode, null));
    const source = ns.TISCopyCurrentKeyboardInputSource() orelse return error.MissingSource;
    defer ns.CFRelease(source);
    const kind = ns.TISGetInputSourceProperty(source, ns.kTISPropertyInputSourceType);
    const ascii = ns.TISGetInputSourceProperty(source, ns.kTISPropertyInputSourceIsASCIICapable);
    try testing.expectEqual(isComposingMode(kind, ascii), isImeInputSourceActive());
}

const Handler = struct {
    marked: ?input.UTF16Range = null,
    preference: bool = false,
    query: enum { none, printable, option } = .none,
    hold: bool = false,
    inserted: ?[]const u8 = null,
    fail: bool = false,

    fn markedTextRange(self: *Handler) ?input.UTF16Range {
        return self.marked;
    }
    fn queryPrefersImeForPrintableKeys(self: *Handler) bool {
        self.query = .printable;
        return self.preference;
    }
    fn queryPrefersImeForKeystroke(self: *Handler, stroke: *const Keystroke) bool {
        std.debug.assert(stroke.modifiers.alt);
        self.query = .option;
        return self.preference;
    }
    fn applePressAndHoldEnabled(self: *Handler) bool {
        return self.hold;
    }
    fn replaceTextInRange(self: *Handler, range: ?input.UTF16Range, text: []const u8) std.mem.Allocator.Error!void {
        std.debug.assert(range == null);
        if (self.fail) return error.OutOfMemory;
        self.inserted = text;
    }
    fn active() bool {
        return true;
    }
    fn inactive() bool {
        return false;
    }
};

test "IME composition precedes bindings and only printable Option keys query shortcuts" {
    var handler = Handler{};
    const h: ?*Handler = &handler;
    const none: ?*Handler = null;
    try testing.expect(shouldSendKeyToImeFirst(&.{ .key = "left" }, none));
    try testing.expect(!shouldSendKeyToImeFirst(&.{ .key = "a", .key_char = "a" }, none));
    for ([_]struct { []const u8, ?[]const u8, bool, ?bool, bool }{
        .{ "alt-z", "Ω", false, false, false },
        .{ "alt-shift-l", "Ò", false, false, false },
        .{ "alt-shift-l", "Ò", false, true, true },
        .{ "alt-shift-l", "Ò", true, null, true },
        .{ "l", "l", false, true, true },
        .{ "l", "l", false, false, false },
        .{ "left", null, false, null, true },
        .{ "escape", null, false, null, true },
        .{ "cmd-l", null, false, null, false },
        .{ "cmd-l", null, true, null, true },
        .{ "ctrl-a", "a", false, null, false },
        .{ "fn-a", null, false, null, false },
        .{ "enter", "\n", false, null, false },
        .{ "tab", "\t", false, null, false },
        .{ "a", "a\u{85}", false, null, false },
        .{ "a", "あ", false, true, true },
    }) |case| {
        var key = try Keystroke.parse(testing.allocator, case[0]);
        defer key.deinit(testing.allocator);
        var stroke = key;
        stroke.key_char = case[1];
        handler = .{ .marked = if (case[2]) .caret(0) else null, .preference = case[3] orelse false };
        try testing.expectEqual(case[4], imeFirst(&stroke, h, Handler.active));
        if (case[3] == null) {
            try testing.expectEqual(.none, handler.query);
        } else {
            try testing.expectEqual(stroke.modifiers.alt, handler.query == .option);
            try testing.expectEqual(!stroke.modifiers.alt, handler.query == .printable);
            handler.query = .none;
            try testing.expect(!imeFirst(&stroke, h, Handler.inactive));
            try testing.expectEqual(.none, handler.query);
        }
    }
}

test "repeat fallback respects press-and-hold, handler absence and edit failures" {
    var handler = Handler{};
    const h: ?*Handler = &handler;
    var down: KeyDownEvent = .{ .keystroke = .{ .key = "z", .key_char = "Ω" } };
    try testing.expect(!try insertHeldKey(&down, h));
    down.is_held = true;
    try testing.expect(!try insertHeldKey(&down, @as(?*Handler, null)));
    handler.hold = true;
    try testing.expect(!try insertHeldKey(&down, h));
    handler.hold = false;
    handler.fail = true;
    try testing.expectError(error.OutOfMemory, insertHeldKey(&down, h));
    try testing.expect(handler.inserted == null);
    handler.fail = false;
    try testing.expect(try insertHeldKey(&down, h));
    try testing.expectEqualStrings("Ω", handler.inserted.?);
    down.keystroke.key_char = null;
    try testing.expect(!try insertHeldKey(&down, h));
}

test "Control+Option fallback inserts text only for unmodified printable layout output" {
    var handler = Handler{ .hold = true };
    const h: ?*Handler = &handler;
    var down: KeyDownEvent = .{ .keystroke = .{ .key = "a", .key_char = "å", .modifiers = .{ .control = true, .alt = true, .shift = true } } };
    try testing.expect(!try insertUnhandledKey(&down, @as(?*Handler, null)));
    try testing.expect(try insertUnhandledKey(&down, h));
    try testing.expectEqualStrings("å", handler.inserted.?);
    handler.inserted = null;
    for ([_][]const u8{ "", "\r", "\n", "a\x7f", "a\u{85}" }) |text| {
        down.keystroke.key_char = text;
        try testing.expect(!try insertUnhandledKey(&down, h));
    }
    down.keystroke.key_char = ",";
    inline for (.{ "alt", "control", "platform", "function" }) |field| {
        const flag = &@field(down.keystroke.modifiers, field);
        flag.* = !flag.*;
        try testing.expect(!try insertUnhandledKey(&down, h));
        flag.* = !flag.*;
    }
    try testing.expect(handler.inserted == null);
}
