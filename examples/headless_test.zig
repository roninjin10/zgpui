//! Downstream policy test with no desktop libraries linked.
const std = @import("std");
const gpui = @import("zgpui");
const platform = gpui.gpui_platform;
const t = std.testing;

test "only permitted display modes can start an app on a static Linux host" {
    try t.expectError(error.NoAllowedDisplay, platform.linux(t.allocator, t.io, .{ .x11 = true }));
    try t.expectError(error.NoAllowedDisplay, gpui.linuxPlatform(t.allocator, t.io, .{ .wayland = true }));
    var session = try gpui.linuxPlatformWithOptions(t.allocator, t.io, .all(), .{
        .dispatcher = .{ .workers = 2 },
        .environment = .{ .wayland_display = "ignored", .x11_display = ":42" },
    });
    defer session.deinit();
    try t.expectEqualStrings("headless", session.compositorName());
    try t.expectEqual(0, session.displays().len);
}
