//! Native iOS backend. Apache-2.0 Zig rewrite of zed-industries/gpui
//! crates/gpui_platform_ios/src/{gpui_platform_ios,ios}.rs and ios/*.rs
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! See examples/ios/README.md for the simulator app and integration check.
//! Start a normal app with gpui.gpui_platform.application(a, io).
//! To supply your own keychain, pass currentPlatform(a, io, false, .from(keychain))
//! to Application.init. Both the caller and application own a platform handle.
//! Release each with deinit. Keep the thread-safe allocator and Io alive
//! until all Apple dispatcher tasks and GPU completions have finished.
//!
//! Link libc, libobjc, UIKit, Foundation, CoreFoundation, CoreGraphics,
//! CoreText, QuartzCore, CoreVideo, Metal, SafariServices and Security
//! (keychain). Keep dynamically looked-up frameworks linked even with dead
//! stripping. Declare a scene manifest with multiple scenes disabled and
//! GPUIIosSceneDelegate for the application role's Default Configuration
//! so that restoration works without a configuration callback (iOS 15+).
//! Set CADisableMinimumFrameDurationOnPhone for ProMotion on iPhone.
//!
//! Filter standalone tests with --test-filter 'ios.' to avoid unrelated
//! native fixtures. iOS builds require the application's zafi dependency.
const std = @import("std");
const p = @import("platform.zig");
const platform = @import("ios/platform.zig");
const window = @import("ios/window.zig");
pub const IosPlatform = platform.IosPlatform;
pub const CredentialStore = platform.CredentialStore;
pub const IosWindow = window.IosWindow;
pub const IosDisplay = @import("ios/display.zig").IosDisplay;
pub const StatusBarContentStyle = window.StatusBarContentStyle;
pub const setStatusBarStyle = window.setStatusBarStyle;

/// Construct an owned platform for Application. As in GPUI, the iOS factory
/// uses UIKit regardless of the cross-platform headless flag.
pub fn currentPlatform(a: std.mem.Allocator, io: std.Io, headless: bool, store: CredentialStore) !p.Platform {
    _ = headless;
    return IosPlatform.init(a, io, store);
}

/// Construct and transfer the platform to the shared GPUI application.
/// Call Application.run on main, then Application.deinit after delivery stops.
pub fn createApplication(a: std.mem.Allocator, io: std.Io, store: CredentialStore) !@import("application.zig").Application {
    var native = try currentPlatform(a, io, false, store);
    defer native.deinit();
    return @import("application.zig").Application.init(a, io, native);
}

test {
    _ = @import("ios/events.zig");
    _ = @import("ios/window.zig");
    _ = @import("ios/application.zig");
    _ = @import("ios/platform.zig");
    _ = @import("ios/text_input.zig");
    _ = @import("ios/document.zig");
    _ = @import("ios/display.zig");
    if (@import("builtin").os.tag == .ios) {
        std.testing.refAllDecls(@This());
        std.testing.refAllDecls(IosPlatform);
        std.testing.refAllDecls(IosWindow);
        std.testing.refAllDecls(IosDisplay);
        std.testing.refAllDecls(@import("ios/text_input.zig"));
    }
}
