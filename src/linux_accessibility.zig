//! Linux accessibility via AT-SPI2. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37,
//! crates/gpui_platform_linux/src/linux/x11/window.rs and
//! crates/gpui_platform_linux/src/linux/wayland/window.rs. Uses the portable
//! GPUI tree in a11y.zig and dynamically loads libdbus-1.so.3 on Linux.
//!
//! Link Linux applications with dynamic libc (-lc). Create one Factory with
//! Factory.init(allocator, io, options) and pass factory.x11() to X11 options.
//! In a Wayland factory hook return factory.wayland(Accessibility, id, capture)
//! or set accessibility_context to the factory and accessibility to
//! Factory.waylandHook(Accessibility).
//! The platform thread owns the hooks and destroys all windows before factory
//! deinit. The allocator, Io, and options strings live through deinit. Use a
//! thread-safe allocator. Activation, deactivation and action hooks must be
//! thread-safe, enqueue or wake the UI, and never reenter the window hooks.
//! Callback release runs on the platform thread. The worker joins on deinit.
//!
//! X11 bounds are physical outer and client edges. Wayland provides no
//! global origin. Inactive updates are consumed without retaining their frame.
//! The bus worker watches org.a11y.Status, embeds one application root, and
//! assigns a new path namespace to each window lifetime, including XID reuse.
//!
//! Run isolated tests with zig test src/linux_accessibility.zig -j2.
//! Linux transport instructions and prerequisites are in
//! linux_accessibility/CI.md. Ordinary tests never open a desktop bus.
pub const Factory = @import("linux_accessibility/factory.zig").Factory;
pub const Options = @import("linux_accessibility/service.zig").Options;
pub const Callbacks = @import("linux_accessibility/service.zig").Callbacks;
pub const WindowId = @import("linux_accessibility/service.zig").WindowId;
pub const Signal = @import("linux_accessibility/service.zig").Signal;
pub const Sink = @import("linux_accessibility/service.zig").Sink;
pub const wire = @import("linux_accessibility/wire.zig");
test {
    _ = @import("linux_accessibility/tests.zig");
    _ = @import("linux_accessibility/transport.zig");
}
