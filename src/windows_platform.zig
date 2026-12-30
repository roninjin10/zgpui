//! Native Windows backend. Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui_platform_windows/src/gpui_platform_windows.rs, platform.rs,
//! platform/power.rs, display.rs, dispatcher.rs, messages.rs, system_settings.rs,
//! util.rs and wrapper.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! In the application's module root, pass windows_window.zig, windows_services.zig,
//! windows_text.zig and d3d11.zig as W, S, T and D. Use void for D in a build
//! that only creates headless platforms.
//!
//!     const Windows = wp.Native(W, S, T, D);
//!     const methods = W.InputMethods.forHandler(ApplicationHandler);
//!     const owner = try Windows.init(allocator, io, headless, methods);
//!     defer owner.deinit();
//!     const platform = owner.platform();
//!
//! The pinned owner lends a p.Platform. Create, run and destroy it on the UI
//! thread. Release the application's p.PlatformWindow handles before deinit.
//! The allocator must be thread-safe. Keep it and Io alive through outstanding
//! background work. The platform joins its vsync workers at deinit. For independent
//! DirectWrite use, wp.textSystem(T, allocator, io) returns an owned Backend.
//!
//! Native CI can run zig test src/windows_platform.zig -j2 --test-filter windows.
//! with the following import libraries. The last three lines add the libraries
//! for the full window, graphics, text and services integration.
//!
//!     -ladvapi32 -lkernel32 -lntdll -lole32 -lshell32 -luser32 -lwinmm -ldwmapi -lshcore
//!     -lapi-ms-win-core-winrt-l1-1-0 -lapi-ms-win-core-winrt-string-l1-1-0
//!     -ld3d11 -ldcomp -ldwrite -ldxgi -lgdi32
//!     -limm32 -loleaut32 -lpropsys -lshlwapi
//!     -luiautomationcore -luxtheme -lwindowscodecs
const std = @import("std");
const backend = @import("windows_platform/platform.zig");
const integration = @import("windows_platform/integration.zig");

pub const WindowsPlatform = backend.WindowsPlatform;
pub const Factory = backend.Factory;
pub const Bridge = backend.Bridge;
pub const Identity = backend.Identity;
pub const Native = integration.Native;
pub const textSystem = integration.textSystem;
pub const messages = @import("windows_platform/messages.zig");
pub const util = @import("windows_platform/util.zig");
pub const display = @import("windows_platform/display.zig");
pub const WindowsDisplay = display.WindowsDisplay;
pub const SafeHwnd = @import("windows_platform/wrapper.zig").SafeHwnd;
pub const system_settings = @import("windows_platform/system_settings.zig");
pub const WindowsSystemSettings = system_settings.WindowsSystemSettings;
pub const MouseWheelSettings = system_settings.MouseWheelSettings;
pub const WheelScrollAmount = system_settings.WheelScrollAmount;
pub const dispatcher = @import("windows_platform/dispatcher.zig");
pub const WindowsDispatcher = dispatcher.WindowsDispatcher;
pub const ForegroundQueue = dispatcher.ForegroundQueue;
pub const power = @import("windows_platform/power.zig");
pub const encodeArguments = @import("windows_platform/shell.zig").encodeArguments;

test {
    std.testing.refAllDecls(@This());
    _ = @import("windows_platform/credentials.zig");
}

test "windows.native hidden Application publishes a focusable UIA tree, receives Invoke and closes the HWND" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    try @import("windows_platform/runtime_tests.zig").run();
}
