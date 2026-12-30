//! Imports only the module exported by a fetched zgpui package.
const std = @import("std");
const ui = @import("zgpui");
const t = std.testing;

const Counter = struct {
    value: u32,
    fn install(cx: *ui.App) !void {
        try cx.setGlobal(Counter{ .value = 42 });
    }
    fn read(cx: *const ui.App) u32 {
        return cx.global(Counter).value;
    }
};

fn createApplication(allocator: std.mem.Allocator, io: std.Io) !ui.ApplicationHandle {
    var application = try ui.ApplicationHandle.init(allocator, io);
    errdefer application.deinit();
    try application.tryUpdate(Counter.install);
    return application;
}

test "a weak application outlives the strong owners but not their allocator" {
    // The caller supplies the allocator. It must outlive the last weak
    // handle as well as the application and any retained media.
    var weak = blk: {
        var owner = try createApplication(t.allocator, t.io);
        defer owner.deinit();
        var observer = owner.toAsync();
        errdefer observer.deinit();
        try t.expectEqual(42, try observer.tryRead(Counter.read));
        break :blk observer;
    };
    defer weak.deinit();
    try t.expectError(error.Released, weak.tryRead(Counter.read));
}

fn decode(allocator: std.mem.Allocator, bytes: []const u8) !ui.RenderImage {
    var decoder = try ui.image_codec.initImageDecoder(allocator);
    defer decoder.deinit();
    return (try decoder.decode(bytes, null, .{})) orelse error.UnsupportedImage;
}

test "the packaged image decoder returns independently owned example media" {
    var icon = try decode(t.allocator, @embedFile("fixture_png"));
    defer icon.deinit();
    try t.expectEqual(512, icon.size(0).width.value);
    try t.expectEqual(512, icon.size(0).height.value);
    var oriented = try decode(t.allocator, @embedFile("fixture_jpeg"));
    defer oriented.deinit();
    try t.expectEqual(16, oriented.size(0).width.value);
    try t.expectEqual(32, oriented.size(0).height.value);
    try t.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, oriented.asBytes(0).?[0..4]);
    try t.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, oriented.asBytes(0).?[2044..]);
}
