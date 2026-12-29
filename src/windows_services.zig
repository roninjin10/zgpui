//! Windows native services. Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui_platform_windows/src/{clipboard,wic,dialog,destination_list,system_notifications}.rs
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! All asynchronous services require a thread-safe allocator and a running
//! GPUI scheduler that outlive outstanding operations and native callbacks.
//!
//! Pass this module to windows_platform.Native alongside windows_window,
//! windows_text and d3d11. The platform supplies its OLE-initialized hidden
//! HWND to Clipboard.init and shares one DialogOwner per window with both
//! path pickers and PlatformWindow.prompt. Call close on the owner and poll whenIdle
//! on the foreground executor before destroying its HWND. Clipboard writes
//! and JumpList.update entries are moved. Menus, image preferences, identities
//! and notifications are borrowed. onResponse takes ownership of its callback.
//!
//! Windows CI can run zig test src/windows_services.zig -j2 with
//! -lkernel32 -luser32 -lshell32 -lole32 -lshlwapi -lwindowscodecs -lpropsys
//! -ladvapi32 -lapi-ms-win-core-winrt-l1-1-0 -lapi-ms-win-core-winrt-string-l1-1-0.
//! TaskDialogIndirect is resolved lazily and needs common-controls v6 in the
//! application manifest. The tests never display UI or use the desktop board,
//! register an identity, post notifications or change shell history.
const std = @import("std");
const p = @import("platform.zig");
pub const system_notifications = @import("windows_services/system_notifications.zig");
pub const SystemNotificationState = system_notifications.SystemNotificationState;
pub const AppIdentity = system_notifications.AppIdentity;
pub const destination_list = @import("windows_services/destination_list.zig");
pub const JumpList = destination_list.JumpList;
pub const dialog = @import("windows_services/dialog.zig");
pub const DialogOwner = dialog.DialogOwner;
pub const promptForPaths = dialog.promptForPaths;
pub const promptForNewPath = dialog.promptForNewPath;
pub const clipboard = @import("windows_services/clipboard.zig");
pub const Clipboard = clipboard.Clipboard;
pub const DropFiles = clipboard.DropFiles;
pub const withFileNames = clipboard.withFileNames;
pub const readFiles = clipboard.readFiles;
pub const readFromClipboard = clipboard.readFromClipboard;
pub const writeToClipboard = clipboard.writeToClipboard;
pub const wic = @import("windows_services/wic.zig");

test {
    _ = @import("windows_services/com.zig");
    _ = @import("windows_services/dialog_native.zig");
    _ = @import("windows_services/toast_native.zig");
    _ = wic;
    _ = dialog;
    std.testing.refAllDecls(SystemNotificationState);
    std.testing.refAllDecls(JumpList);
    std.testing.refAllDecls(Clipboard);
    std.testing.refAllDecls(DropFiles);
}

test "Windows service tasks match Platform and PlatformWindow using AnyInputHandler" {
    const Platform = p.PlatformFor(p.AnyInputHandler);
    const Window = p.PlatformWindowFor(p.AnyInputHandler);
    try std.testing.expect(Platform == p.Platform and Window == p.PlatformWindow);
    const returnType = struct {
        fn get(comptime T: type, comptime name: []const u8) type {
            return @typeInfo(@TypeOf(@field(T, name))).@"fn".return_type.?;
        }
    }.get;
    try std.testing.expect(returnType(Platform, "promptForPaths") == returnType(dialog, "promptForPaths"));
    try std.testing.expect(returnType(Platform, "promptForNewPath") == returnType(dialog, "promptForNewPath"));
    try std.testing.expect(returnType(Window, "prompt") == returnType(DialogOwner, "prompt"));
    try std.testing.expect(returnType(Platform, "readClipboard") == returnType(Clipboard, "readClipboard"));
    try std.testing.expect(returnType(Platform, "dismissSystemNotification") == returnType(SystemNotificationState, "dismiss"));
    try std.testing.expect(returnType(Platform, "updateJumpList") == returnType(JumpList, "update"));
}

test "Windows native service entry points link without running any desktop operations" {
    if (@import("builtin").os.tag != .windows) return;
    const entries = [_]*const anyopaque{
        @ptrCast(&Clipboard.readClipboard),
        @ptrCast(&Clipboard.writeClipboard),
        @ptrCast(&DialogOwner.prompt),
        @ptrCast(&promptForPaths),
        @ptrCast(&promptForNewPath),
        @ptrCast(&JumpList.update),
        @ptrCast(&SystemNotificationState.show),
        @ptrCast(&SystemNotificationState.dismiss),
        @ptrCast(&SystemNotificationState.onResponse),
    };
    std.mem.doNotOptimizeAway(entries);
}
