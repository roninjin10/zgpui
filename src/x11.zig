//! X11 backend. Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui_platform_linux/src/linux/x11.rs and x11/*.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Link Linux and FreeBSD applications with -lc -lX11 -lX11-xcb -lxcb -lxcb-dri3
//! -lXi -lXcursor -lXext -lXrandr -lxkbcommon -lxkbcommon-x11.
//! Pass factory(linux_platform, &options) as LinuxPlatform's X11 factory,
//! or drive X11Client directly on the platform thread. prepare returns
//! the fd and timer deadline, dispatch processes poll results, and
//! afterRunnable drains events buffered by synchronous X requests.
//! The client borrows callbacks and creates a renderer for each window.
//! Options.input must match the application type stored in AnyInputHandler.
//! PlatformWindow handles own their native windows. Display and keyboard
//! handles and stack slices are borrowed. Writes consume clipboard items.
const std = @import("std");
const client = @import("x11/client.zig");
const window = @import("x11/window.zig");
const clipboard = @import("x11/clipboard.zig");
pub const event = @import("x11/event.zig");
pub const X11Client = client.X11Client;
pub const Options = client.Options;
pub const Poll = client.Poll;
pub const factory = client.factory;
pub const X11Window = window.X11Window;
pub const Renderer = window.Renderer;
pub const RendererFactory = window.RendererFactory;
pub const Surface = window.Surface;
pub const Accessibility = window.Accessibility;
pub const X11Display = @import("x11/display.zig").X11Display;
pub const XimHandler = @import("x11/xim_handler.zig").XimHandler;
pub const InputBridge = @import("x11/xim_handler.zig").InputBridge;
pub const Edit = @import("x11/xim_handler.zig").Edit;
pub const Clipboard = clipboard.Clipboard;
pub const waitForClipboardHandovers = clipboard.waitForClipboardHandovers;
pub const modeRefreshRate = @import("x11/display.zig").modeRefreshRate;

test {
    _ = event;
    _ = @import("x11/integration.zig");
    _ = client;
    _ = window;
    _ = clipboard;
    _ = @import("x11/keyboard.zig");
    _ = @import("x11/xim_handler.zig");
    _ = @import("x11/display.zig");
    if (@import("linux_platform/unix.zig").desktop) {
        std.testing.refAllDecls(X11Client);
        std.testing.refAllDecls(X11Window);
        std.testing.refAllDecls(Clipboard);
    }
}
