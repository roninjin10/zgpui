//! Native NSAccessibility bridge. Zig rewrite under Apache-2.0 of the
//! accessibility paths in zed-industries/gpui at
//! 8033604e6b36262fd4548998ff5d0091d824ff37,
//! crates/gpui_platform_macos/src/window.rs and window/native_views.rs.
//! Native adapter behavior is implemented in Zig with a11y.zig. Supplemental
//! references were AccessKit macOS 0.26.3 and consumer 0.38.0 (Apache-2.0,
//! Copyright The AccessKit Authors). No AccessKit library is linked.
//!
//! Link with -lc -lobjc -framework Foundation -framework AppKit.
//! On the main thread, obtain A11y.callbacks(wake) and attach once before
//! first focus with Adapter.forWindow(allocator, ns_window, callbacks, .system)
//! or Adapter.init(allocator, ns_view, callbacks, .system). The adapter clones
//! callbacks. Release the caller's copy. The wake hook schedules UI-thread
//! A11y.drainCallbacks. Initial queries activate lazily and expose the root.
//!
//! Pass each complete frame to updateIfActive, then deinit the caller's update.
//! On window key changes and successful first-responder transitions, call
//! updateViewFocusState(is_key and gpui_is_first_responder). After releasing
//! window locks, consume each returned QueuedEvents with raise, in order.
//! Main-thread geometry queries read AppKit directly. Call refreshGeometry
//! on moves or scale changes to keep background readers current between frames.
//! Call deinit outside window locks before releasing the view or renderer.
//! Deinit detaches the view, deactivates the portable queue, and reports
//! destruction to the chosen delivery target. The thread-safe allocator,
//! Io and wake context must outlive all concurrent requests. Keep the
//! executable code for registered Objective-C methods loaded for process life.
//! Stale native elements are safe after teardown. Only .system posts to AppKit.

const native = @import("apple_accessibility/native.zig");
const events = @import("apple_accessibility/events.zig");
pub const Object = native.Id;
pub const Adapter = @import("apple_accessibility/adapter.zig").Adapter;
pub const Delivery = events.Delivery;
pub const Notification = events.Kind;
pub const Event = events.Event;
pub const QueuedEvents = events.QueuedEvents;

test {
    @import("std").testing.refAllDecls(Adapter);
    _ = native;
    _ = @import("apple_accessibility/tests.zig");
}
