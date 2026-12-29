//! Native system interfaces common to GPUI's Linux and FreeBSD desktops.
//! Preserve Linux's direct syscalls. On FreeBSD use libc, including its
//! signed error returns, native descriptor flags and thread-local errno.
const std = @import("std");
const os = @import("builtin").os.tag;

pub const desktop = os == .linux or os == .freebsd;
pub const system = if (os == .linux) std.os.linux else std.c;

/// One non-blocking 64-bit wake counter, shared by the X11 selection
/// thread and the AT-SPI transport. The flag values are OS specific.
pub fn wakeCounter() !i32 {
    const flags = switch (os) {
        .linux => system.EFD.CLOEXEC | system.EFD.NONBLOCK,
        // FreeBSD sys/eventfd.h, EFD_CLOEXEC and EFD_NONBLOCK.
        .freebsd => 0x00100000 | 0x00000004,
        else => return error.UnsupportedPlatform,
    };
    const fd = system.eventfd(0, flags);
    if (system.errno(fd) != .SUCCESS) return error.EventFdUnavailable;
    return @intCast(fd);
}

test "desktop wake counter aggregates writes and never blocks after draining" {
    if (!desktop) return error.SkipZigTest;
    const fd = try wakeCounter();
    defer _ = system.close(fd);
    const one: u64 = 1;
    for (0..3) |_| try std.testing.expectEqual(8, system.write(fd, std.mem.asBytes(&one), 8));
    var value: u64 = 0;
    try std.testing.expectEqual(8, system.read(fd, std.mem.asBytes(&value), 8));
    try std.testing.expectEqual(3, value);
    try std.testing.expectEqual(.AGAIN, system.errno(system.read(fd, std.mem.asBytes(&value), 8)));
    const flags = system.fcntl(fd, system.F.GETFD, @as(c_int, 0));
    try std.testing.expect(system.errno(flags) == .SUCCESS and flags & 1 != 0);
}
