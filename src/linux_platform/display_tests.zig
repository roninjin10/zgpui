//! Linux-only CI checks for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_linux/src/linux/platform/display_tests.rs.
//! Use an already isolated Xvfb or headless Weston. Set GPUI_TEST_COMPOSITOR
//! to X11 or Wayland and GPUI_TEST_ISOLATED_DISPLAY to the private display
//! name. These probes do not synthesize input, read selections, or start a
//! server. Without the two opt-ins the tests skip before loading client DSOs.
const std = @import("std");
const builtin = @import("builtin");
const linux = @import("../linux_platform.zig");
const native = @import("native.zig");
const p = @import("../platform.zig");
const Ptr = *anyopaque;
const Z = [*:0]const u8;

fn isolated(comptime backend: linux.Backend) ![:0]const u8 {
    if (!@import("unix.zig").desktop or !builtin.link_libc) return error.SkipZigTest;
    const expected = std.mem.span(std.c.getenv("GPUI_TEST_ISOLATED_DISPLAY") orelse return error.SkipZigTest);
    const compositor = std.mem.span(std.c.getenv("GPUI_TEST_COMPOSITOR") orelse return error.SkipZigTest);
    if (!std.mem.eql(u8, compositor, if (backend == .x11) "X11" else "Wayland")) return error.SkipZigTest;
    const actual = std.mem.span(std.c.getenv(if (backend == .x11) "DISPLAY" else "WAYLAND_DISPLAY") orelse return error.MissingDisplay);
    if (expected.len == 0 or !std.mem.eql(u8, expected, actual)) return error.NotIsolated;
    if (backend == .x11 and actual[0] != ':') return error.NotLocal;
    if (backend == .wayland and std.c.getenv("WAYLAND_SOCKET") != null) return error.InheritedSocket;
    return actual;
}

const Cookie = extern struct { sequence: u32 };
const Xcb = native.Library(struct {
    connect: *const fn (Z, ?*c_int) callconv(.c) ?Ptr,
    connection_has_error: *const fn (Ptr) callconv(.c) c_int,
    get_file_descriptor: *const fn (Ptr) callconv(.c) c_int,
    intern_atom: *const fn (Ptr, u8, u16, [*]const u8) callconv(.c) Cookie,
    intern_atom_reply: *const fn (Ptr, Cookie, ?*?Ptr) callconv(.c) ?Ptr,
    flush: *const fn (Ptr) callconv(.c) c_int,
    disconnect: *const fn (Ptr) callconv(.c) void,
}, "libxcb.so.1", "xcb_");

test "linux isolated Xvfb reply and foreground wake share one poll" {
    const display = try isolated(.x11);
    if (!builtin.link_libc) return error.SkipZigTest;
    var lib = try Xcb.init();
    defer lib.deinit();
    const api = &lib.api;
    const conn = api.connect(display, null) orelse return error.ConnectFailed;
    defer api.disconnect(conn);
    if (api.connection_has_error(conn) != 0) return error.ConnectFailed;
    const loop = try linux.LinuxDispatcher.init(std.testing.allocator, std.testing.io, .{ .workers = 2 });
    defer loop.deinit();
    const fd = api.get_file_descriptor(conn);
    // only_if_exists avoids changing the server's atom table.
    const cookie = api.intern_atom(conn, 1, 7, "WM_NAME");
    if (api.flush(conn) <= 0) return error.FlushFailed;
    const events = try loop.wait(fd, std.posix.POLL.IN, .fromSeconds(2));
    try std.testing.expect(events & std.posix.POLL.IN != 0);
    const reply = api.intern_atom_reply(conn, cookie, null) orelse return error.NoReply;
    defer std.c.free(reply);
    loop.wakeup();
    _ = try loop.wait(fd, std.posix.POLL.IN, .fromSeconds(1));
}

const Wayland = native.Library(struct {
    connect: *const fn (Z) callconv(.c) ?Ptr,
    disconnect: *const fn (Ptr) callconv(.c) void,
    get_fd: *const fn (Ptr) callconv(.c) c_int,
    roundtrip: *const fn (Ptr) callconv(.c) c_int,
    prepare_read: *const fn (Ptr) callconv(.c) c_int,
    cancel_read: *const fn (Ptr) callconv(.c) void,
    dispatch_pending: *const fn (Ptr) callconv(.c) c_int,
}, "libwayland-client.so.0", "wl_display_");

test "linux isolated headless Weston prepare, foreground wake, cancel and resync" {
    const display = try isolated(.wayland);
    var lib = try Wayland.init();
    defer lib.deinit();
    const api = &lib.api;
    const conn = api.connect(display) orelse return error.ConnectFailed;
    defer api.disconnect(conn);
    if (api.roundtrip(conn) < 0) return error.RoundtripFailed;
    const loop = try linux.LinuxDispatcher.init(std.testing.allocator, std.testing.io, .{ .workers = 2 });
    defer loop.deinit();
    while (api.prepare_read(conn) != 0) {
        if (api.dispatch_pending(conn) < 0) return error.DispatchFailed;
    }
    {
        defer api.cancel_read(conn);
        loop.wakeup();
        const events = try loop.wait(api.get_fd(conn), std.posix.POLL.IN, .fromSeconds(1));
        try std.testing.expect(events & (std.posix.POLL.ERR | std.posix.POLL.HUP) == 0);
    }
    if (api.roundtrip(conn) < 0) return error.RoundtripFailed;
}

/// End-to-end harness for CI builds including the external renderer and
/// client factories. Pass their normal options with desktop services off.
pub fn exerciseDisplay(comptime backend: linux.Backend, options: linux.Options) !void {
    const name = try isolated(backend);
    var opts = options;
    opts.desktop_services = false;
    opts.environment = if (backend == .x11) .{ .x11_display = name } else .{
        .wayland_display = name,
        .xdg_runtime_dir = if (builtin.link_libc) std.mem.span(std.c.getenv("XDG_RUNTIME_DIR") orelse return error.MissingRuntimeDirectory) else null,
    };
    var platform = try linux.LinuxPlatform.init(std.testing.allocator, std.testing.io, .all(), opts);
    defer platform.deinit();
    try platform.connectInitially();
    const handle = platform.platform();
    try std.testing.expectEqualStrings(if (backend == .x11) "X11" else "Wayland", handle.compositorName());
    try std.testing.expect(handle.displays().len != 0);
    {
        const window_options = p.types.WindowOptions{ .window_bounds = .{ .windowed = .{ .size = .{ .width = .init(320), .height = .init(240) } } } };
        var params = window_options.toParams(null, handle.displayContext());
        defer params.deinit();
        var window = try handle.openWindow(@fromBackingInt(@intCast(1)), params);
        defer window.deinit();
        try window.scheduleFrame();
        for (0..3) |_| try platform.dispatchOnce(.fromMilliseconds(40));
        var blocked = handle.requestWindowing(.headless);
        defer blocked.deinit();
        try std.testing.expectError(error.WindowsOpen, blocked.poll(.noop).ready);
    }
    var detach = handle.requestWindowing(.headless);
    defer detach.deinit();
    for (0..4) |_| {
        if (detach.isReady()) break;
        try platform.dispatchOnce(.fromMilliseconds(100));
    }
    try std.testing.expect(detach.isReady());
    try detach.poll(.noop).ready;
    try std.testing.expectEqualStrings("headless", handle.compositorName());
}

test "linux isolated native display harness compiles for both backends" {
    const Wrapper = struct {
        fn run(options: linux.Options) !void {
            try exerciseDisplay(.x11, options);
            try exerciseDisplay(.wayland, options);
        }
    };
    _ = &Wrapper.run;
}
