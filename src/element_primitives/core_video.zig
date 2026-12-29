//! Native integration test for the Zig rewrite of crates/gpui/src/elements/surface.rs
//! (zed-industries/gpui, Apache-2.0). Use this file as a separate test root,
//! importing surface.zig as "surface" and linking CoreFoundation and CoreVideo.
//! The ordinary surface test root needs neither framework.
const std = @import("std");
const SurfaceSource = @import("surface").SurfaceSource;
const Id = *anyopaque;
extern fn CVPixelBufferCreate(?Id, usize, usize, u32, ?Id, *?Id) i32;

test "surface adopts an Apple CVPixelBuffer and its clone survives release of the original" {
    var buffer: ?Id = null;
    try std.testing.expectEqual(0, CVPixelBufferCreate(null, 64, 32, 0x42475241, null, &buffer));
    var original = SurfaceSource.from(buffer.?);
    var retained = original.clone();
    defer retained.deinit();
    original.deinit();
    const dimensions = retained.size();
    try std.testing.expectEqual(64, dimensions.width.value);
    try std.testing.expectEqual(32, dimensions.height.value);
}
