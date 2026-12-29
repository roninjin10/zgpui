//! Standalone fixture compiled by browser_test.py.
const std = @import("std");
const gpu = @import("wgpu");
const scene = gpu.scene;
var renderer: ?gpu.WebRenderer = null;

fn run() !void {
    const a = std.heap.wasm_allocator;
    renderer = try gpu.WebRenderer.init(a, 1, .{ .width = .init(13), .height = .init(9) });
    try renderer.?.resize(.{ .width = .init(31), .height = .init(21) });
    var s = scene.Scene.init(a);
    defer s.deinit();
    const b = @FieldType(scene.Quad, "bounds").init(.{}, .init(.init(23), .init(21)));
    try s.insertPrimitive(scene.Quad{ .bounds = b, .content_mask = .{ .bounds = b }, .background = .{ .solid = .red() } });
    const atlas = renderer.?.spriteAtlas();
    const tile = (try atlas.getOrInsertWith(.{ .image = .{ .image_id = .next() } }, .borrowed(&.{
        .size = .{ .width = .init(1), .height = .init(1) },
        .bytes = &.{ 0, 255, 0, 255 },
    }))).?;
    const stripe = @FieldType(scene.Quad, "bounds").init(.init(.init(23), .init(0)), .init(.init(4), .init(21)));
    try s.insertPrimitive(scene.PolychromeSprite{ .bounds = stripe, .content_mask = .{ .bounds = stripe }, .tile = tile });
    try s.finish();
    try renderer.?.draw(&s);
}

export fn renderFixture() u32 {
    run() catch |err| return @intFromError(err);
    return 0;
}
export fn closeFixture() void {
    if (renderer) |*r| r.deinit();
    renderer = null;
}
