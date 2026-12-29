//! Native macOS services. Zig rewrite under Apache-2.0 of
//! crates/gpui_platform_macos/src/{pasteboard,quick_look,system_notifications}.rs
//! in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Link for macOS 11+ with -lc -lobjc -framework Foundation -framework AppKit
//! -framework UniformTypeIdentifiers -framework UserNotifications.
//! QuickLookUI is loaded lazily through NSBundle. libSystem supplies dispatch
//! and the Blocks runtime. No Objective-C source or external wrapper is needed.
//!
//! Integration on the AppKit main thread
//!
//! * Keep one Clipboards.init(allocator) on the platform. It implements
//!   clipboard.zig's readClipboard, writeClipboard and preference hooks.
//!   Readers own returned items. writeClipboard consumes its item.
//! * Call QuickLook.addViewMethods(view_class, parseKeystroke) before
//!   registering GPUIView. The parser takes an allocator and NSEvent pointer
//!   and returns an owned keystroke. For an absolute file URL, filter repeat
//!   key-down opens and schedule QuickLook.show(allocator, view, url, bindings)
//!   on the main run loop after checking window liveness. Release the window
//!   lock first. Call QuickLook.windowWillClose(view) before releasing the view.
//! * Keep one SystemNotificationState.init(thread_safe_allocator). Install
//!   onResponse before app launch finishes to receive launch clicks. send
//!   borrows a .show notification or .dismiss SharedString. Detach the
//!   returned task or use onComplete to resume on the main dispatch queue.
//!   Use shutdown to drain before destroying an allocator, or deinit if it
//!   outlives the detached worker. Both suppress further response delivery.
//!
//! Tests use only synthetic inputs. The three private AppKit fixtures skip
//! when pasteboardWithUniqueName returns nil. They never open either system
//! board. Run zig test src/macos_services.zig -j2 with the link flags above.

const std = @import("std");
const pasteboard = @import("macos_services/pasteboard.zig");
const notifications = @import("macos_services/system_notifications.zig");

pub const Pasteboard = pasteboard.Pasteboard;
pub const Clipboards = pasteboard.Clipboards;
pub const QuickLook = @import("macos_services/quick_look.zig");
pub const SystemNotificationState = notifications.SystemNotificationState;
pub const NotificationTask = notifications.NotificationTask;
pub const NotificationCommand = notifications.NotificationCommand;
pub const ResponseCallback = notifications.ResponseCallback;

test {
    std.testing.refAllDecls(Pasteboard);
    std.testing.refAllDecls(Clipboards);
    std.testing.refAllDecls(QuickLook);
    std.testing.refAllDecls(SystemNotificationState);
    std.testing.refAllDecls(NotificationTask);
}
