//! Zig rewrite under Apache-2.0 of the socket and shared-memory paths in
//! crates/gpui_platform_linux/src/linux/wayland/{client,toplevel_icon}.rs.
const std = @import("std");
const posix = @import("../linux_platform/unix.zig").system;
const p = @import("../platform.zig");
const Allocator = std.mem.Allocator;
const w = @import("protocol.zig");
const m = @import("model.zig");
pub const Environment = p.types.GraphicalEnvironmentFor(.linux);

pub fn string(a: Allocator, s: []const u8) ![:0]u8 {
    if (std.mem.findScalar(u8, s, 0) != null) return error.EmbeddedNul;
    return a.dupeSentinel(u8, s, 0);
}
pub fn socketPath(a: Allocator, env: Environment) ![:0]u8 {
    const name = env.wayland_display orelse return error.MissingWaylandDisplay;
    if (name.len == 0) return error.MissingWaylandDisplay;
    if (name[0] == '/') return string(a, name);
    const dir = env.xdg_runtime_dir orelse return error.MissingRuntimeDirectory;
    if (dir.len == 0) return error.MissingRuntimeDirectory;
    if (std.mem.findScalar(u8, name, 0) != null or std.mem.findScalar(u8, dir, 0) != null) return error.EmbeddedNul;
    return std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ std.mem.trimEnd(u8, dir, "/"), name }, 0);
}
pub fn close(fd: i32) void {
    _ = posix.close(fd);
}
pub fn connect(a: Allocator, env: Environment) !i32 {
    const path = try socketPath(a, env);
    defer a.free(path);
    var address: posix.sockaddr.un = .{ .path = @splat(0) };
    if (path.len >= address.path.len) return error.SocketPathTooLong;
    @memcpy(address.path[0..path.len], path);
    const result = posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    if (posix.errno(result) != .SUCCESS) return error.SocketFailed;
    const fd: i32 = @intCast(result);
    errdefer close(fd);
    const length = @offsetOf(posix.sockaddr.un, "path") + path.len + 1;
    if (@hasField(posix.sockaddr.un, "len")) address.len = @intCast(length);
    if (posix.errno(posix.connect(fd, @ptrCast(&address), @intCast(length))) != .SUCCESS) return error.ConnectFailed;
    return fd;
}
pub fn nonblocking(fd: i32) !void {
    const flags = posix.fcntl(fd, posix.F.GETFL, @as(c_int, 0));
    const extra: u32 = @bitCast(posix.O{ .NONBLOCK = true });
    if (posix.errno(flags) != .SUCCESS or posix.errno(posix.fcntl(fd, posix.F.SETFL, flags | @as(@TypeOf(flags), @intCast(extra)))) != .SUCCESS) return error.FcntlFailed;
}
pub fn createBuffer(shm: w.Obj, width: i32, height: i32, pixels: []const u8) !w.Obj {
    if (width <= 0 or height <= 0 or pixels.len > std.math.maxInt(i32) or @as(i64, width) * height != pixels.len / 4 or pixels.len % 4 != 0) return error.InvalidBuffer;
    const result = posix.memfd_create("gpui-wayland", posix.MFD.CLOEXEC);
    if (posix.errno(result) != .SUCCESS) return error.MemfdFailed;
    const fd: i32 = @intCast(result);
    defer close(fd);
    var bytes = pixels;
    while (bytes.len > 0) {
        const n = posix.write(fd, bytes.ptr, bytes.len);
        switch (posix.errno(n)) {
            .INTR => continue,
            .SUCCESS => if (n == 0) return error.ShortWrite,
            else => return error.WriteFailed,
        }
        bytes = bytes[@intCast(n)..];
    }
    const pool = try w.create(shm, 0, &w.wl_shm_pool_interface, &.{ .{ .h = fd }, .{ .i = @intCast(pixels.len) } });
    defer w.release(pool, 1);
    return w.create(pool, 0, &w.wl_buffer_interface, &.{ .{ .i = 0 }, .{ .i = width }, .{ .i = height }, .{ .i = width * 4 }, .{ .u = 0 } });
}
pub fn setIcon(a: Allocator, shm: w.Obj, manager: w.Obj, top: w.Obj, image: p.types.WindowIcon) !void {
    const pixels = try m.argb8888(a, image);
    defer a.free(pixels);
    const buffer = try createBuffer(shm, image.size.width.value, image.size.height.value, pixels);
    defer w.release(buffer, 0);
    const icon = try w.create(manager, 1, &w.icon, &.{});
    defer w.release(icon, 0);
    w.send(icon, 2, &.{ .{ .o = buffer }, .{ .i = 1 } });
    w.send(manager, 2, &.{ .{ .o = top }, .{ .o = icon } });
}
pub fn now() std.Io.Timestamp {
    var ts: posix.timespec = undefined;
    if (posix.clock_gettime(.MONOTONIC, &ts) != 0) return .zero;
    return .fromNanoseconds(@as(i96, ts.sec) * std.time.ns_per_s + ts.nsec);
}
test "Wayland explicitly resolves absolute and relative sockets without environment reads" {
    const a = std.testing.allocator;
    const abs = try socketPath(a, .{ .wayland_display = "/test/wayland-socket" });
    defer a.free(abs);
    const rel = try socketPath(a, .{ .wayland_display = "wayland-socket", .xdg_runtime_dir = "/test/" });
    defer a.free(rel);
    try std.testing.expectEqualStrings(abs, rel);
    try std.testing.expectError(error.MissingRuntimeDirectory, socketPath(a, .{ .wayland_display = "wl" }));
    try std.testing.expectError(error.MissingWaylandDisplay, socketPath(a, .{ .wayland_display = "" }));
    try std.testing.expectError(error.EmbeddedNul, socketPath(a, .{ .wayland_display = "/tmp/\x00bad" }));
}
