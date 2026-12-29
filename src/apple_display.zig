//! Apple display services. Zig rewrite under Apache-2.0 of zed-industries/gpui
//! at 8033604e6b36262fd4548998ff5d0091d824ff37, crates/gpui_platform_apple/src/
//! {display_link,process_info}.rs and crates/gpui_platform_macos/src/
//! {display,display_link,drawable_request,window_appearance}.rs.
//!
//! Link macOS builds with -lc -lobjc -framework Foundation -framework AppKit
//! -framework CoreFoundation -framework CoreGraphics -framework ColorSync
//! -framework QuartzCore -framework CoreVideo -framework Metal.
//! The shared iOS display link and process observers use -lc -lobjc
//! -framework Foundation -framework CoreFoundation -framework QuartzCore.
//!
//! Native objects are borrowed unless explicitly documented. Owning handles
//! are move-only. Use the main thread for AppKit, display links and observers.
//! The scheduler, its thread-safe allocator and Io must outlive pending jobs.

const std = @import("std");
const native = @import("apple_display/native.zig");
const display = @import("apple_display/display.zig");
const appearance = @import("apple_display/window_appearance.zig");
const ca = @import("apple_display/display_link.zig");
const process = @import("apple_display/process_info.zig");
const cv = @import("apple_display/window_frame_source.zig");
const drawable = @import("apple_display/drawable_request.zig");

pub const Object = native.Object;
pub const Selector = native.Selector;
pub const Callback = native.Callback;
pub const MacDisplay = display.MacDisplay;
pub const DisplayIterator = display.DisplayIterator;
pub const windowAppearanceFromNative = appearance.windowAppearanceFromNative;

pub const DisplayLinkFactory = ca.DisplayLinkFactory;
pub const DisplayLink = ca.DisplayLink;
pub const DisplayLinkDebugState = ca.DisplayLinkDebugState;
pub const DisplayLinkFrames = ca.DisplayLinkFrames;

pub const thermalState = process.thermalState;
pub const powerMode = process.powerMode;
pub const observeThermalState = process.observeThermalState;
pub const observePowerMode = process.observePowerMode;
pub const ProcessInfoObserver = process.ProcessInfoObserver;

pub const WindowFrameSource = cv.WindowFrameSource;
pub const WindowFrameDebugState = cv.WindowFrameDebugState;

pub const DrawableRequest = drawable.DrawableRequest;
pub const Acquired = drawable.Acquired;

test {
    if (@import("builtin").os.tag == .ios) {
        std.testing.refAllDecls(ca);
        std.testing.refAllDecls(process);
    } else {
        std.testing.refAllDecls(@This());
    }
}
