//! Zig rewrite under Apache-2.0 of crates/gpui_platform_linux/src/linux/display_connection.rs.
//! Attach builds an owned client transactionally. Its deinit removes event
//! sources, releases GPU objects, and starts any clipboard handover. A client
//! may retain common, but must copy the environment and token if needed.
const std = @import("std");
const p = @import("../platform.zig");
const t = p.types;
const keys = @import("../keystroke.zig");
const clip = @import("../clipboard.zig");
const binding = @import("../platform/binding.zig");
const linux = @import("../linux_platform.zig");
const Allocator = std.mem.Allocator;
const desktop_os: t.OperatingSystem = if (@import("builtin").os.tag == .freebsd) .freebsd else .linux;
pub const Environment = t.GraphicalEnvironmentFor(desktop_os);
pub const Request = t.WindowingRequestFor(desktop_os);
pub const Backend = enum { wayland, x11 };

pub fn selectBackend(modes: t.WindowingModes, env: Environment) ?Backend {
    if (modes.wayland and (env.wayland_display orelse @as([]const u8, "")).len != 0) return .wayland;
    if (modes.x11 and (env.x11_display orelse @as([]const u8, "")).len != 0) return .x11;
    return null;
}

/// A poll can time out for key repeat or frame delivery. A Wayland client
/// may prepare_read here and must finish/cancel it in dispatch, even when
/// another fd woke the loop. X11 drains queued events in afterRunnable.
pub const Poll = struct {
    fd: i32 = -1,
    events: i16 = std.posix.POLL.IN,
    timeout: ?std.Io.Duration = null,
};

pub const Attach = struct {
    allocator: Allocator,
    io: std.Io,
    common: *linux.LinuxCommon,
    environment: Environment,
    activation_token: ?[]const u8,
    /// A factory calling takeSocket takes ownership even if attach fails.
    socket: *?i32,
    pub fn takeSocket(self: Attach) ?i32 {
        defer self.socket.* = null;
        return self.socket.*;
    }
};

pub const Factory = struct {
    context: ?*anyopaque = null,
    attach: *const fn (?*anyopaque, Attach) anyerror!Client,
    wait_for_clipboard_handovers: ?*const fn (?*anyopaque) void = null,
};

/// Client.initOwned moves a concrete connection on success. All returned
/// slices are borrowed. writeClipboard consumes the item, read returns an
/// owner. openWindow uses p.PlatformWindowFor(p.AnyInputHandler).
pub const Client = binding.Binding(struct {
    hasWindows: fn () bool,
    displays: fn () []const p.PlatformDisplay,
    primaryDisplay: fn () ?p.PlatformDisplay,
    keyboardLayout: fn () keys.PlatformKeyboardLayout,
    openWindow: fn (t.WindowId, t.WindowParams) anyerror!p.PlatformWindow,
    activeWindow: fn () ?t.WindowId,
    windowStack: ?fn () ?[]const t.WindowId,
    setCursorStyle: fn (@import("../style.zig").CursorStyle) void,
    hideCursorUntilMouseMoves: fn () void,
    isCursorVisible: fn () bool,
    writeClipboard: fn (clip.ClipboardKind, clip.ClipboardItem) void,
    readClipboardAsync: ?fn (clip.ClipboardKind, *const clip.ClipboardImagePreferences) p.ClipboardTask,
    readClipboard: fn (clip.ClipboardKind, *const clip.ClipboardImagePreferences) ?clip.ClipboardItem,
    invalidateClipboardReads: ?fn () void,
    windowIdentifier: ?fn () ?[]const u8,
    openUri: ?fn ([]const u8) void,
    revealPath: ?fn ([]const u8) void,
    prepare: fn () anyerror!Poll,
    dispatch: fn (i16) anyerror!void,
    afterRunnable: ?fn () void,
    onSetting: ?fn (linux.portal.Event) void,
});

pub const DisplayConnection = struct {
    backend: Backend,
    environment: Environment,
    client: Client,

    pub fn deinit(self: *DisplayConnection, a: Allocator) void {
        self.client.deinit();
        self.environment.deinit(a);
    }
};

test "linux selection respects mode mask, empty names and Wayland priority" {
    const expect = std.testing.expectEqual;
    const both: Environment = .{ .wayland_display = "wayland-0", .x11_display = ":1" };
    try expect(Backend.wayland, selectBackend(.{ .wayland = true, .x11 = true }, both));
    try expect(Backend.x11, selectBackend(.{ .x11 = true }, both));
    try expect(null, selectBackend(.{ .headless = true }, both));
    try expect(Backend.x11, selectBackend(.{ .wayland = true, .x11 = true }, .{ .wayland_display = "", .x11_display = "\xff" }));
    try expect(null, selectBackend(.{ .wayland = true, .x11 = true }, .{ .wayland_display = "", .x11_display = "" }));
}
