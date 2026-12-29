//! Zig rewrite under Apache-2.0 of crates/gpui/src/platform/deprecated.rs
//! in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! GPUI 0.4 compatibility only. These operations intentionally do nothing
//! on the unsupported targets for which upstream defines them. Supported
//! methods are absent so the actual platform implementation must supply them.
//! All parameters, including menu and path slices, are borrowed for the call.

const std = @import("std");
const geo = @import("../geometry.zig");
const OperatingSystem = @import("../keystroke.zig").OperatingSystem;
const MenuItem = @import("../menu.zig").MenuItem;
const ActivationPolicy = @import("services.zig").ActivationPolicy;
const WindowDecorations = @import("window.zig").WindowDecorations;
const native_os = @import("environment.zig").native_os;

/// One jump-list entry contains one or more native paths.
pub const JumpListEntry = []const []const u8;

/// The unsupported operation completes synchronously with no entries.
/// Scheduler integrations can pass wait() to their ready-task constructor.
pub const ReadyJumpList = struct {
    pub fn wait(_: ReadyJumpList) []const JumpListEntry {
        return &.{};
    }
};

const OutsideMacApp = struct {
    pub fn hide(_: anytype) void {}
    pub fn hideOtherApps(_: anytype) void {}
    pub fn unhideOtherApps(_: anytype) void {}
    pub fn setActivationPolicy(_: anytype, _: ActivationPolicy) void {}
};

const OutsideWindows = struct {
    pub fn performDockMenuAction(_: anytype, _: usize) void {}
    pub fn updateJumpList(_: anytype, _: []const MenuItem, _: []const JumpListEntry) ReadyJumpList {
        return .{};
    }
};

pub const App = AppFor(native_os);

/// Pass the real app as the first argument. For example, on Linux
/// App.hide(app) preserves GPUI 0.4's unconditional-call compatibility.
pub fn AppFor(comptime os: OperatingSystem) type {
    if (os == .mac) return OutsideWindows;
    if (os == .windows) return OutsideMacApp;
    return struct {
        pub const hide = OutsideMacApp.hide;
        pub const hideOtherApps = OutsideMacApp.hideOtherApps;
        pub const unhideOtherApps = OutsideMacApp.unhideOtherApps;
        pub const setActivationPolicy = OutsideMacApp.setActivationPolicy;
        pub const performDockMenuAction = OutsideWindows.performDockMenuAction;
        pub const updateJumpList = OutsideWindows.updateJumpList;
    };
}

const OutsideMacWindow = struct {
    pub fn setWindowEdited(_: anytype, _: bool) void {}
    pub fn setDocumentPath(_: anytype, _: ?[]const u8) void {}
    pub fn toggleSimpleFullscreen(_: anytype) void {}
    pub fn isSimpleFullscreen(_: anytype) bool {
        return false;
    }
    pub fn showCharacterPalette(_: anytype) void {}
    /// Use the app module's SystemWindowTab type when available.
    pub fn tabbedWindows(_: anytype, comptime Tab: type) ?[]const Tab {
        return null;
    }
    pub fn tabBarVisible(_: anytype) bool {
        return false;
    }
    pub fn mergeAllWindows(_: anytype) void {}
    pub fn moveTabToNewWindow(_: anytype) void {}
    pub fn toggleWindowTabOverview(_: anytype) void {}
    pub fn setTabbingIdentifier(_: anytype, _: ?[]const u8) void {}
};

const OutsideLinuxFreebsd = struct {
    pub fn requestDecorations(_: anytype, _: WindowDecorations) void {}
};

const OutsideWayland = struct {
    pub fn setExclusiveZone(_: anytype, _: geo.Pixels) void {}
    pub fn setClientCornerRadii(_: anytype, _: geo.Corners(geo.Pixels)) void {}
};

/// Select the compatibility methods for a native build's Wayland feature.
pub fn Window(comptime wayland: bool) type {
    return WindowFor(native_os, wayland);
}

pub fn WindowFor(comptime os: OperatingSystem, comptime wayland: bool) type {
    if (os == .mac) return struct {
        pub const requestDecorations = OutsideLinuxFreebsd.requestDecorations;
        pub const setExclusiveZone = OutsideWayland.setExclusiveZone;
        pub const setClientCornerRadii = OutsideWayland.setClientCornerRadii;
    };
    const desktop = os == .linux or os == .freebsd;
    if (desktop and wayland) return OutsideMacWindow;
    if (desktop) return struct {
        pub const setWindowEdited = OutsideMacWindow.setWindowEdited;
        pub const setDocumentPath = OutsideMacWindow.setDocumentPath;
        pub const toggleSimpleFullscreen = OutsideMacWindow.toggleSimpleFullscreen;
        pub const isSimpleFullscreen = OutsideMacWindow.isSimpleFullscreen;
        pub const showCharacterPalette = OutsideMacWindow.showCharacterPalette;
        pub const tabbedWindows = OutsideMacWindow.tabbedWindows;
        pub const tabBarVisible = OutsideMacWindow.tabBarVisible;
        pub const mergeAllWindows = OutsideMacWindow.mergeAllWindows;
        pub const moveTabToNewWindow = OutsideMacWindow.moveTabToNewWindow;
        pub const toggleWindowTabOverview = OutsideMacWindow.toggleWindowTabOverview;
        pub const setTabbingIdentifier = OutsideMacWindow.setTabbingIdentifier;
        pub const setExclusiveZone = OutsideWayland.setExclusiveZone;
        pub const setClientCornerRadii = OutsideWayland.setClientCornerRadii;
    };
    return struct {
        pub const setWindowEdited = OutsideMacWindow.setWindowEdited;
        pub const setDocumentPath = OutsideMacWindow.setDocumentPath;
        pub const toggleSimpleFullscreen = OutsideMacWindow.toggleSimpleFullscreen;
        pub const isSimpleFullscreen = OutsideMacWindow.isSimpleFullscreen;
        pub const showCharacterPalette = OutsideMacWindow.showCharacterPalette;
        pub const tabbedWindows = OutsideMacWindow.tabbedWindows;
        pub const tabBarVisible = OutsideMacWindow.tabBarVisible;
        pub const mergeAllWindows = OutsideMacWindow.mergeAllWindows;
        pub const moveTabToNewWindow = OutsideMacWindow.moveTabToNewWindow;
        pub const toggleWindowTabOverview = OutsideMacWindow.toggleWindowTabOverview;
        pub const setTabbingIdentifier = OutsideMacWindow.setTabbingIdentifier;
        pub const setExclusiveZone = OutsideWayland.setExclusiveZone;
        pub const setClientCornerRadii = OutsideWayland.setClientCornerRadii;
        pub const requestDecorations = OutsideLinuxFreebsd.requestDecorations;
    };
}

test "0.4 compatibility does not alter host state, fullscreen, tabs or jump lists" {
    const t = std.testing;
    const LinuxApp = AppFor(.linux);
    const WindowsWindow = WindowFor(.windows, false);
    var host: usize = 1;
    LinuxApp.hide(&host);
    LinuxApp.hideOtherApps(&host);
    LinuxApp.unhideOtherApps(&host);
    LinuxApp.setActivationPolicy(&host, .accessory);
    LinuxApp.performDockMenuAction(&host, 3);
    const task = LinuxApp.updateJumpList(&host, &.{.separator}, &.{&.{"document"}});
    try t.expectEqual(0, task.wait().len);
    WindowsWindow.setWindowEdited(&host, true);
    WindowsWindow.setDocumentPath(&host, "document");
    WindowsWindow.toggleSimpleFullscreen(&host);
    try t.expect(!WindowsWindow.isSimpleFullscreen(&host));
    WindowsWindow.showCharacterPalette(&host);
    try t.expect(WindowsWindow.tabbedWindows(&host, u32) == null);
    try t.expect(!WindowsWindow.tabBarVisible(&host));
    WindowsWindow.mergeAllWindows(&host);
    WindowsWindow.moveTabToNewWindow(&host);
    WindowsWindow.toggleWindowTabOverview(&host);
    WindowsWindow.setTabbingIdentifier(&host, "test");
    WindowsWindow.requestDecorations(&host, .client);
    WindowsWindow.setExclusiveZone(&host, geo.px(50));
    WindowsWindow.setClientCornerRadii(&host, .all(geo.px(5)));
    try t.expectEqual(1, host);
    try t.expect(!@hasDecl(AppFor(.mac), "hide"));
    try t.expect(!@hasDecl(AppFor(.windows), "performDockMenuAction"));
    try t.expect(!@hasDecl(WindowFor(.mac, false), "tabbedWindows"));
    try t.expect(!@hasDecl(WindowFor(.freebsd, true), "setExclusiveZone"));
    try t.expect(@hasDecl(WindowFor(.linux, false), "setExclusiveZone"));
    try t.expect(@hasDecl(WindowFor(.illumos, true), "setClientCornerRadii"));
}
