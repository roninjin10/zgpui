//! Integration tests for the Apache-2.0 Zig rewrite of
//! crates/gpui_renderer_d3d11/src/{headless,directx_atlas}.rs, GPUI 8033604e.
const std = @import("std");
const api = @import("../d3d11.zig");
const n = @import("native.zig");
const s = @import("../scene.zig");
const a = @import("../atlas.zig");
const t = std.testing;
const dims = a.deviceSize;

test "d3d11 Windows WARP offscreen submission, readback, and platform binding" {
    if (!n.windows) return error.SkipZigTest;
    var backend = try api.D3D11HeadlessRenderer.initWithOptions(t.allocator, .{ .adapter = .warp });
    defer backend.deinit();
    var driver = backend.platform();
    defer driver.deinit();
    var scene = s.Scene.init(t.allocator);
    defer scene.deinit();
    try scene.finish();
    try driver.renderScene(&scene, dims(16, 16));
    var image = try driver.renderSceneToImage(&scene, dims(16, 16));
    defer image.deinit();
    for (image.pixels()) |pixel| try t.expectEqual([4]u8{ 0, 0, 0, 255 }, pixel);
    try t.expectEqual(16384, driver.spriteAtlas().maxTextureDimension().value);
    var stats = try driver.takeGpuStats();
    defer stats.deinit(t.allocator);
    try t.expectEqual(0, stats.vertex_shader_invocations.len);
}

const g = @import("../geometry.zig");
const color = @import("../color.zig");
const path = @import("../path.zig");
const Rect = g.Bounds(g.ScaledPixels);
const Cursor = @import("renderer.zig").Cursor;
const Paths = @import("pipelines.zig").Paths;
const red = [4]u8{ 0, 0, 255, 255 };
const blue = [4]u8{ 255, 0, 0, 255 };
const white = [4]u8{ 255, 255, 255, 255 };
const black = [4]u8{ 0, 0, 0, 255 };

fn rect(x: f32, y: f32, w: f32, h: f32) Rect {
    return .init(.init(.init(x), .init(y)), .init(.init(w), .init(h)));
}

fn solid(bounds: Rect, fill: color.Hsla) s.Quad {
    return .{ .bounds = bounds, .content_mask = .{ .bounds = bounds }, .background = .from(fill) };
}

fn painted(svg: []const u8, fill: color.Hsla) !s.PaintedPath {
    var builder = try path.PathBuilder.fromSvg(t.allocator, svg);
    defer builder.deinit();
    var shape = try builder.build();
    defer shape.deinit();
    const mask: s.ContentMask(g.Pixels) = .{ .bounds = .init(.{}, .init(g.px(256), g.px(256))) };
    return .init(t.allocator, shape, 1, mask, .from(fill));
}

test "d3d11 scene cursor and packed path indices match randomized scene batches" {
    var scene = s.Scene.init(t.allocator);
    defer scene.deinit();
    var ring = try painted("M0 0H96V96H0Z M24 24H72V72H24Z", .blue());
    defer ring.deinit();
    var curve = try painted("M24 10Q40 5 80 18L60 70Z", .white());
    defer curve.deinit();
    try t.expect(ring.tileCount() > 1);
    var rng = std.Random.DefaultPrng.init(0x24343);
    const random = rng.random();
    var packed_paths = Paths{};
    defer packed_paths.deinit(t.allocator);
    const b = rect(0, 0, 96, 96);
    for (0..24) |_| {
        scene.clear();
        for (0..random.intRangeAtMost(usize, 1, 80)) |_| {
            switch (random.uintLessThan(u8, 5)) {
                0 => try scene.insertPrimitive(solid(b, .white())),
                1 => try scene.insertPrimitive(ring),
                2 => try scene.insertPrimitive(curve),
                3 => try scene.insertPrimitive(s.Underline{ .bounds = b, .content_mask = .{ .bounds = b } }),
                else => try scene.insertPrimitive(s.Shadow{ .bounds = b, .content_mask = .{ .bounds = b } }),
            }
        }
        try scene.finish();
        try packed_paths.pack(t.allocator, scene.paths.items);
        try t.expectEqual(scene.paths.items.len, packed_paths.paints.items.len);
        var cursor = Cursor{ .scale = s.quadDepthScale(scene.quads.items.len) };
        var batches = scene.batches();
        var quads: u32 = 0;
        var tiles: usize = 0;
        var curves: usize = 0;
        while (batches.next()) |batch| {
            const draw = cursor.advance(&scene, batch);
            const range = batch.range();
            if (batch == .quads) {
                try t.expectEqual(@as(f32, 0), draw.near);
                try t.expectEqual(@as(f32, 1), draw.far);
                quads += @intCast(range.len());
            } else {
                try t.expectEqual(s.quadDepth(quads, cursor.scale), draw.near);
                try t.expectEqual(draw.near, draw.far);
            }
            if (batch == .paths) {
                try t.expectEqual(tiles, draw.range.start);
                for (range.start..range.end) |i| {
                    const src = &scene.paths.items[i].shared.tiles;
                    for (src.tiles()) |original| {
                        const tile = packed_paths.tiles.items[tiles];
                        try t.expectEqual(i, tile.paint);
                        try t.expectEqual(curves + original.curve_start, tile.curve_start);
                        try t.expectEqual(original.curve_count, tile.curve_count);
                        tiles += 1;
                    }
                    curves += src.curves().len;
                }
                try t.expectEqual(tiles, draw.range.end);
            } else try t.expectEqual(range, draw.range);
        }
        try t.expectEqual(scene.quads.items.len, quads);
        try t.expectEqual(packed_paths.tiles.items.len, tiles);
        try t.expectEqual(packed_paths.curves.items.len, curves);
    }
}

fn warp() !api.D3D11HeadlessRenderer {
    return api.D3D11HeadlessRenderer.initWithOptions(t.allocator, .{ .adapter = .warp });
}

test "d3d11 Windows WARP uses exact dedicated atlas textures and stable references" {
    if (!n.windows) return error.SkipZigTest;
    var devices = try api.DirectXDevices.init(.warp);
    defer devices.deinit();
    const owner = try api.DirectXAtlas.init(t.allocator, devices.device, devices.device_context);
    defer owner.deinit();
    const atlas = owner.platform();
    const big_key = a.AtlasKey{ .image = .{ .image_id = .next() } };
    const small_key = a.AtlasKey{ .image = .{ .image_id = .next() } };
    const pixels = try t.allocator.alloc(u8, 1400 * 300 * 4);
    defer t.allocator.free(pixels);
    @memset(pixels, 75);
    const big = (try atlas.getOrInsertWith(big_key, .borrowed(&.{ .size = dims(1400, 300), .bytes = pixels }))).?;
    const small = (try atlas.getOrInsertWith(small_key, .borrowed(&.{ .size = dims(32, 32), .bytes = pixels }))).?;
    try t.expect(!big.texture_id.eql(small.texture_id));
    try t.expectEqual(pixels.len, atlas.textureBytes(big.texture_id));
    try t.expectEqual(1024 * 1024 * 4, atlas.textureBytes(small.texture_id));
    atlas.remove(big_key);
    try t.expect(owner.getTextureView(big.texture_id) == null);
    try t.expect(owner.getTextureView(small.texture_id) != null);
    try t.expectError(error.ShortBuffer, atlas.getOrInsertWith(big_key, .borrowed(&.{ .size = dims(2, 2), .bytes = &red })));
    try t.expect(!atlas.contains(big_key));
}

test "d3d11 Windows WARP resizes and reuses targets, measures frames and drains query data" {
    if (!n.windows) return error.SkipZigTest;
    var backend = try warp();
    defer backend.deinit();
    var specs = try backend.renderer.gpuSpecs(t.allocator);
    defer specs.deinit();
    try t.expect(specs.is_software_emulated and specs.device_name.len > 0);
    var one = s.Scene.init(t.allocator);
    defer one.deinit();
    try one.insertPrimitive(solid(rect(0, 0, 32, 32), .red()));
    try one.finish();
    var two = s.Scene.init(t.allocator);
    defer two.deinit();
    try two.insertPrimitive(solid(rect(0, 0, 32, 32), .red()));
    try two.insertPrimitive(solid(rect(0, 0, 16, 16), .blue()));
    try two.finish();
    try t.expectError(error.InvalidTargetSize, backend.renderScene(&one, dims(32, 0)));
    try t.expectError(error.InvalidTargetSize, backend.renderSceneToImage(&one, dims(16385, 10)));
    try backend.renderScene(&one, dims(16, 16));
    const target = backend.renderer.renderTarget().?.retain();
    defer target.release();
    try t.expectError(error.InvalidTargetSize, backend.renderer.tryResize(dims(0, 16)));
    try t.expectError(error.InvalidTargetSize, backend.renderer.tryResize(dims(16, 16385)));
    try t.expectEqual(target, backend.renderer.renderTarget().?);
    try backend.renderScene(&one, dims(16, 16));
    try t.expectEqual(target, backend.renderer.renderTarget().?);
    try backend.renderScene(&one, dims(16, 17));
    try t.expect(target != backend.renderer.renderTarget().?);
    backend.measure = true;
    try t.expectError(error.InvalidTargetSize, backend.renderScene(&one, dims(-1, 1)));
    for (0..9) |i| try backend.renderScene(if (i % 2 == 0) &one else &two, dims(32, 32));
    var capture = try backend.renderSceneToImage(&two, dims(32, 32));
    defer capture.deinit();
    try t.expectEqual(blue, capture.pixels()[0]);
    try t.expectEqual(red, capture.pixels()[31]);
    var stats = try backend.takeGpuStats();
    defer stats.deinit(t.allocator);
    try t.expect(stats.frame_times.len <= 9);
    try t.expectEqual(9, stats.vertex_shader_invocations.len);
    try t.expectEqual(9, stats.fragment_shader_invocations.len);
    const vs = stats.vertex_shader_invocations;
    try t.expect(vs[1] > vs[0] and vs[0] > 0);
    for (vs, 0..) |count, i| try t.expectEqual(vs[i % 2], count);
    var empty = try backend.takeGpuStats();
    defer empty.deinit(t.allocator);
    try t.expectEqual(0, empty.vertex_shader_invocations.len);
}

test "d3d11 Windows WARP mixed scene uses depth, rebased paths, shadows and underlines" {
    if (!n.windows) return error.SkipZigTest;
    var backend = try warp();
    defer backend.deinit();
    var scene = s.Scene.init(t.allocator);
    defer scene.deinit();
    const full = rect(0, 0, 64, 32);
    const mask = s.ContentMask(g.ScaledPixels){ .bounds = full };
    for (0..75) |_| try scene.insertPrimitive(solid(full, .red()));
    var ring = try painted("M0 0H32V32H0Z M8 8H24V24H8Z", .blue());
    defer ring.deinit();
    try scene.insertPrimitive(ring);
    try scene.insertPrimitive(solid(rect(0, 0, 8, 8), .white()));
    var arc = try painted("M32 16 Q48 -14 64 16 L64 30H32Z", .white());
    defer arc.deinit();
    try scene.insertPrimitive(arc);
    const shadow = rect(32, 16, 8, 8);
    try scene.insertPrimitive(s.Shadow{ .bounds = shadow, .shape_bounds = shadow, .content_mask = mask, .color = .blue() });
    try scene.insertPrimitive(s.Underline{ .bounds = rect(40, 24, 8, 2), .content_mask = mask, .color = .red(), .thickness = .init(2) });
    try scene.insertPrimitive(s.PaintNativeView{ .bounds = full, .content_mask = mask, .id = .FIRST, .hitbox_id = .FIRST });
    try scene.insertPrimitive(s.PaintSurface{ .bounds = full, .content_mask = mask, .image_buffer = {} });
    try scene.finish();
    var result = try backend.renderSceneToImage(&scene, dims(64, 32));
    defer result.deinit();
    const px = result.pixels();
    try t.expectEqual(white, px[4 * 64 + 4]);
    try t.expectEqual(blue, px[16 * 64 + 4]);
    try t.expectEqual(red, px[16 * 64 + 16]);
    try t.expectEqual(white, px[10 * 64 + 48]);
    try t.expectEqual(blue, px[20 * 64 + 36]);
    try t.expectEqual(red, px[24 * 64 + 44]);
    try t.expectEqual(white, px[20 * 64 + 52]);

    scene.clear();
    try scene.insertPrimitive(solid(rect(0, 0, 4, 4), .{ .l = 1, .a = 0.5 }));
    try scene.finish();
    var alpha = try backend.renderer.renderToImage(&scene, .transparent);
    defer alpha.deinit();
    try t.expectEqual([4]u8{ 255, 255, 255, 128 }, alpha.pixels()[0]);
    try t.expectEqual([4]u8{ 0, 0, 0, 0 }, alpha.pixels()[5]);
}

test "d3d11 Windows WARP samples R8, RGBA and BGRA sprites, BGR coverage and stale replay" {
    if (!n.windows) return error.SkipZigTest;
    var backend = try warp();
    defer backend.deinit();
    var scene = s.Scene.init(t.allocator);
    defer scene.deinit();
    const atlas = backend.spriteAtlas();
    const mono_key = a.AtlasKey{ .glyph = .{ .font_id = .init(1), .glyph_id = .init(2), .font_size = g.px(12), .scale_factor = 1 } };
    var subpixel_key = mono_key;
    subpixel_key.glyph.subpixel_rendering = true;
    const image_key = a.AtlasKey{ .image = .{ .image_id = .next() } };
    const mono = (try atlas.getOrInsertWith(mono_key, .borrowed(&.{ .size = dims(1, 1), .bytes = &.{255} }))).?;
    const rgb = (try atlas.getOrInsertWith(subpixel_key, .borrowed(&.{ .size = dims(1, 1), .bytes = &.{ 255, 0, 0, 0 } }))).?;
    const image = (try atlas.getOrInsertWith(image_key, .borrowed(&.{ .size = dims(1, 1), .bytes = &red }))).?;
    const mask = s.ContentMask(g.ScaledPixels){ .bounds = rect(0, 0, 40, 8) };
    try scene.insertPrimitive(s.MonochromeSprite{ .bounds = rect(0, 0, 8, 8), .tile = mono, .content_mask = mask, .color = .blue(), .transformation = .{ .translation = .{ 4, 0 } } });
    try scene.insertPrimitive(s.SubpixelSprite{ .bounds = rect(12, 0, 8, 8), .tile = rgb, .content_mask = mask, .color = .white() });
    try scene.insertPrimitive(s.PolychromeSprite{ .bounds = rect(20, 0, 12, 8), .tile = image, .content_mask = mask });
    try scene.insertPrimitive(s.PolychromeSprite{ .bounds = rect(32, 0, 8, 8), .tile = image, .content_mask = mask, .grayscale = .yes });
    try scene.finish();
    var capture = try backend.renderSceneToImage(&scene, dims(40, 8));
    defer capture.deinit();
    const px = capture.pixels();
    try t.expectEqual(black, px[0]);
    try t.expectEqual(blue, px[4]);
    try t.expectEqual(red, px[15]);
    try t.expectEqual(red, px[20]);
    try t.expectEqual(red, px[31]);
    try t.expectEqual([4]u8{ 54, 54, 54, 255 }, px[36]);
    backend.renderer.font_rendering_params.is_bgr = true;
    var bgr = try backend.renderSceneToImage(&scene, dims(40, 8));
    defer bgr.deinit();
    try t.expectEqual(blue, bgr.pixels()[15]);
    atlas.remove(mono_key);
    atlas.remove(subpixel_key);
    atlas.remove(image_key);
    try t.expect(atlas.takeGlyphsInvalidated());
    const fresh = (try atlas.getOrInsertWith(image_key, .borrowed(&.{ .size = dims(1, 1), .bytes = &white }))).?;
    try t.expectEqual(image.texture_id, fresh.texture_id);
    var stale = try backend.renderSceneToImage(&scene, dims(40, 8));
    defer stale.deinit();
    for (stale.pixels()) |pixel| try t.expectEqual(black, pixel);
}

fn rasterizer(ctx: *n.Context) ?*n.Object {
    var state: ?*n.Object = null;
    ctx.v.rs_get_state(ctx, &state);
    return state;
}

const DeviceChild = extern struct {
    v: *const extern struct {
        inherited: [6]usize,
        set_private_data_interface: *const fn (*DeviceChild, *const n.Guid, *n.Factory) callconv(n.cc) n.Hr,
    },
};

fn refCount(marker: *n.Factory) u32 {
    _ = marker.retain();
    return marker.v.base.release(marker);
}

test "d3d11 Windows dropping a shared renderer destroys its target and the next draw rebinds state" {
    if (!n.windows) return error.SkipZigTest;
    var session = try api.D3D11Session.initWithOptions(t.allocator, .{ .adapter = .warp });
    defer session.deinit();
    var first = try session.createOffscreen(.headless());
    defer first.deinit();
    var scene = s.Scene.init(t.allocator);
    defer scene.deinit();
    const ctx = session.devices.device_context;
    try first.render(&scene, .{ 0, 0, 0, 1 });
    const expected = rasterizer(ctx) orelse return error.RasterizerNotBound;
    defer expected.release();
    var out: ?*n.Factory = null;
    const marker = try n.created(n.CreateDXGIFactory2(0, &n.iid_factory, &out), &out);
    defer marker.release();
    const initial = refCount(marker);
    {
        var other = try session.createOffscreen(.headless());
        defer other.deinit();
        try other.render(&scene, .{ 0, 0, 0, 1 });
        var bound: ?*n.Object = null;
        ctx.v.om_get_render_targets(ctx, 1, &bound, null);
        const view = bound orelse return error.TargetNotBound;
        defer view.release();
        const child: *DeviceChild = @ptrCast(view);
        const guid = n.Guid.parse("{6d0f4b0e-39d5-4a53-9d0c-0b7f0f6a3920}");
        try n.check(child.v.set_private_data_interface(child, &guid, marker));
        try t.expect(refCount(marker) > initial);
    }
    try t.expectEqual(initial, refCount(marker));
    var cleared = rasterizer(ctx);
    defer n.drop(&cleared);
    try t.expect(cleared == null);
    try first.render(&scene, .{ 0, 0, 0, 1 });
    const rebound = rasterizer(ctx) orelse return error.RasterizerNotRebound;
    defer rebound.release();
    try t.expectEqual(expected, rebound);
}

test "d3d11 Windows recovery replaces the device and invalidates a retained atlas until repaint" {
    if (!n.windows) return error.SkipZigTest;
    var session = try api.D3D11Session.initWithOptions(t.allocator, .{ .adapter = .warp });
    defer session.deinit();
    const Receiver = struct {
        replacement: ?api.D3D11Session = null,
        fn receive(self: *@This(), snapshot: *const api.D3D11Session) void {
            if (self.replacement) |*old| old.deinit();
            self.replacement = snapshot.clone();
        }
    };
    var result = Receiver{};
    defer if (result.replacement) |*snapshot| snapshot.deinit();
    var monitor = session.deviceMonitor(&result, Receiver.receive);
    defer monitor.deinit();
    try monitor.check();
    try t.expect(result.replacement == null);
    var window = try session.createOffscreen(.headless());
    defer window.deinit();
    window.resize(dims(18, 22));
    var scene = s.Scene.init(t.allocator);
    defer scene.deinit();
    const atlas = window.spriteAtlas().retain();
    defer atlas.deinit();
    const platform = atlas.platform();
    const key: a.AtlasKey = .{ .image = .{ .image_id = .next() } };
    const data: a.AtlasData = .{ .size = dims(1, 1), .bytes = &red };
    const old = (try platform.getOrInsertWith(key, .borrowed(&data))).?;
    session.invalidateDevices();
    try monitor.check();
    const snapshot = result.replacement orelse return error.RecoveryNotReported;
    try t.expect(session.sameSession(snapshot));
    try t.expect(session.devices.device != snapshot.devices.device);
    try snapshot.recoverRenderer(&window);
    try t.expectEqual(atlas, window.spriteAtlas());
    try t.expect(platform.takeGlyphsInvalidated() and !platform.contains(key));
    const fresh = (try platform.getOrInsertWith(key, .borrowed(&data))).?;
    try t.expect(atlas.isTileLive(fresh) and !atlas.isTileLive(old));
    try window.draw(&scene, .@"opaque");
    try t.expectError(error.RecoveringDevice, window.renderToImage(&scene, .@"opaque"));
    window.markDrawable();
    var image = try window.renderToImage(&scene, .@"opaque");
    defer image.deinit();
    try t.expectEqual(dims(18, 22), image.size());
    for (image.pixels()) |pixel| try t.expectEqual(white, pixel);
    try t.expectError(error.WindowRequired, window.draw(&scene, .@"opaque"));
}

extern "user32" fn CreateWindowExW(u32, [*:0]const u16, ?[*:0]const u16, u32, i32, i32, i32, i32, ?n.Hwnd, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(n.cc) ?n.Hwnd;
extern "user32" fn DestroyWindow(n.Hwnd) callconv(n.cc) i32;
extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(n.cc) n.Hr;
extern "ole32" fn CoUninitialize() callconv(n.cc) void;

test "d3d11 Windows hidden HWND and DirectComposition flip chains resize, capture and present" {
    if (!n.windows) return error.SkipZigTest;
    const init_hr = CoInitializeEx(null, 2);
    if (@as(u32, @bitCast(init_hr)) != 0x80010106) try n.check(init_hr);
    defer if (init_hr >= 0) CoUninitialize();
    var library = try api.ShaderLibrary.init(t.allocator);
    defer library.deinit();
    var scene = s.Scene.init(t.allocator);
    defer scene.deinit();
    try scene.insertPrimitive(solid(rect(0, 0, 32, 32), .blue()));
    try scene.finish();
    for ([_]bool{ false, true }) |composition| {
        const style: u32 = if (composition) 0x00200000 else 0; // WS_EX_NOREDIRECTIONBITMAP
        const hwnd = CreateWindowExW(style, std.unicode.utf8ToUtf16LeStringLiteral("STATIC"), null, 0x80000000, 0, 0, 32, 32, null, null, null, null) orelse return error.WindowCreationFailed;
        defer _ = DestroyWindow(hwnd);
        var session = try api.D3D11Session.initWithOptions(t.allocator, .{ .disable_direct_composition = !composition, .library = library });
        defer session.deinit();
        try t.expectEqual(composition, session.usesDirectComposition());
        var window = try session.createRenderer(hwnd, .headless());
        defer window.deinit();
        try window.tryResize(dims(32, 32));
        var image = try window.renderToImage(&scene, .@"opaque");
        defer image.deinit();
        for (image.pixels()) |pixel| try t.expectEqual(blue, pixel);
        try window.draw(&scene, .@"opaque");
        try window.tryResize(dims(0, -1));
        var small = try window.renderToImage(&scene, .transparent);
        defer small.deinit();
        try t.expectEqual(dims(1, 1), small.size());
        try t.expectEqual(blue, small.pixels()[0]);
    }
}
