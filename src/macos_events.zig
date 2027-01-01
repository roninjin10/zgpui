//! Native macOS input. Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui_platform_macos/src/events.rs and keyboard.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37. Keyboard selection observation
//! and optional window policies follow the adjacent platform.rs and window.rs.
//!
//! Link with -lc -lobjc -framework AppKit -framework Foundation
//! -framework Carbon -framework CoreFoundation. The native event tests also
//! use -framework CoreGraphics. Import this module for macOS targets only.
//!
//! Convert borrowed NSEvent pointers on the AppKit main thread inside the
//! event's autorelease pool. The resulting interactive.PlatformInput owns its
//! strings. After dispatch call deinit(allocator), or move it into a queue.
//! Use normalizeClick separately when the window tracks first mouse. For a
//! key down, shouldSendKeyToImeFirst and insertHeldKey accept a borrowed
//! optional pointer to input.PlatformInputHandler.
//!
//! MacKeyboardLayout.init(allocator) captures the layout underlying the active
//! input method. Its asPlatform() and mapper() views borrow the snapshot.
//! Refresh them on KeyboardSourceObserver callbacks. Unregister with deinit()
//! before destroying the callback's context. Layouts, mappers and translations
//! are independent owners and must each be released exactly once.

const std = @import("std");
const events = @import("macos_events/events.zig");
const ime = @import("macos_events/ime.zig");
const keyboard = @import("macos_events/keyboard.zig");
const strokes = @import("macos_events/keystrokes.zig");
const translation = @import("macos_events/translation.zig");

pub const ModifierFlags = @import("macos_events/modifiers.zig").ModifierFlags;
pub const KeyboardSourceObserver = @import("macos_events/observer.zig").KeyboardSourceObserver;
pub const MacKeyboardLayout = keyboard.MacKeyboardLayout;
pub const MacKeyboardMapper = keyboard.MacKeyboardMapper;
pub const KeyTranslator = translation.KeyTranslator;
pub const KeyText = translation.KeyText;
pub const escape_key = strokes.escape_key;
pub const keyToMenuEquivalent = strokes.keyToMenuEquivalent;
pub const parseKeystroke = strokes.parseKeystroke;
pub const platformInputFromNative = events.platformInputFromNative;
pub const normalizeClick = events.normalizeClick;
pub const isImeInputSourceActive = ime.isImeInputSourceActive;
pub const shouldSendKeyToImeFirst = ime.shouldSendKeyToImeFirst;
pub const insertUnhandledKey = ime.insertUnhandledKey;
pub const insertHeldKey = ime.insertHeldKey;

test {
    std.testing.refAllDecls(@This());
}

test "background attempts fail before touching AppKit or Text Input Sources" {
    const Worker = struct {
        fn ignore(_: ?*anyopaque) void {}
        fn run(ok: *bool) void {
            verify() catch return;
            ok.* = true;
        }
        fn verify() !void {
            const alloc = std.testing.failing_allocator;
            try std.testing.expectError(error.NotMainThread, KeyTranslator.init());
            try std.testing.expectError(error.NotMainThread, MacKeyboardLayout.init(alloc));
            try std.testing.expectError(error.NotMainThread, KeyboardSourceObserver.init(alloc, .{ .call = ignore }));
            try std.testing.expect(!isImeInputSourceActive());
        }
    };
    var ok = false;
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&ok});
    thread.join();
    try std.testing.expect(ok);
}
