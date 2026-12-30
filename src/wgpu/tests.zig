const abi = @import("../wgpu.zig").abi;
const scene = @import("../wgpu.zig").scene;
const SurfaceFormats = @import("../wgpu.zig").SurfaceFormats;
const WgpuAtlas = @import("../wgpu.zig").WgpuAtlas;
const WgpuHeadlessRenderer = @import("../wgpu.zig").WgpuHeadlessRenderer;
const WgpuRenderer = @import("../wgpu.zig").WgpuRenderer;
const WgpuContext = @import("../wgpu.zig").WgpuContext;

const std = @import("std");
fn testContext(force_texture_instances: bool) !*WgpuContext {
    if (!@import("builtin").link_libc) return error.SkipZigTest;
    const library = std.c.getenv("ZGPUI_WGPU_LIBRARY") orelse return error.SkipZigTest;
    const a = std.testing.allocator;
    var diagnostics: std.ArrayList(u8) = .empty;
    defer diagnostics.deinit(a);
    return WgpuContext.create(a, .{ .library_path = std.mem.span(library), .force_texture_instances = force_texture_instances, .diagnostics = &diagnostics }) catch |err| {
        std.debug.print("{s}\n", .{diagnostics.items});
        return err;
    };
}
test "wgpu native context" {
    const ctx = try testContext(false);
    defer ctx.release();
    var specs = (try ctx.gpuSpecs(std.testing.allocator)).?;
    defer specs.deinit();
    std.debug.print("{s} on {s}, dual source {}, timestamps {}, statistics {}\n", .{ specs.driver_name, specs.device_name, ctx.dual_source, ctx.timestamps, ctx.statistics });
    try std.testing.expect(ctx.limits.maxTextureDimension2D >= 1024);
    try std.testing.expect(!ctx.deviceLost());
}

test "wgpu native atlas cancels pending uploads and replaces stale pages" {
    const a = @import("../atlas.zig");
    const ctx = try testContext(false);
    defer ctx.release();
    var atlas = try WgpuAtlas.init(std.testing.allocator, ctx);
    defer atlas.deinit();
    const handle = atlas.platform();
    const key = a.AtlasKey{ .image = .{ .image_id = .next() } };
    const data = a.AtlasData{ .size = a.deviceSize(1, 1), .bytes = &.{ 33, 44, 55, 255 } };
    const old = (try handle.getOrInsertWith(key, .borrowed(&data))).?;
    const first = atlas.getTextureInfo(old.texture_id).?;
    try std.testing.expectEqual(@as(usize, 1), atlas.pendingUploads());
    try std.testing.expectEqual(@as(usize, 1024 * 1024 * 4), handle.textureBytes(old.texture_id));
    handle.remove(key);
    try std.testing.expect(atlas.takeDroppedTextures());
    try std.testing.expectEqual(@as(usize, 0), atlas.pendingUploads());
    const fresh = (try handle.getOrInsertWith(key, .borrowed(&data))).?;
    try std.testing.expect(!atlas.isTileLive(old));
    try std.testing.expect(atlas.isTileLive(fresh));
    try std.testing.expect(first.generation != atlas.getTextureInfo(fresh.texture_id).?.generation);
    atlas.beforeFrame();
    atlas.handleDeviceLost(ctx);
    try std.testing.expect(!handle.contains(key));
    try std.testing.expect(handle.takeGlyphsInvalidated());
    var gen: u64 = 0;
    try ctx.check(&gen);
}

test "wgpu native storage and integer texture pipelines" {
    inline for (.{ false, true }) |use_texture| {
        const ctx = try testContext(use_texture);
        defer ctx.release();
        var pipelines = try @import("pipelines.zig").Pipelines.init(ctx, abi.WGPUTextureFormat_BGRA8Unorm, true);
        defer pipelines.deinit(ctx);
        try std.testing.expect(pipelines.get(.quad) != null);
    }
}

const geometry = @import("../geometry.zig");
const dims = @import("../atlas.zig").deviceSize;
fn rect(x: f32, y: f32, w: f32, h: f32) geometry.Bounds(geometry.ScaledPixels) {
    return .init(.init(.init(x), .init(y)), .init(.init(w), .init(h)));
}
test "wgpu native shader readback, unaligned rows, target reuse, profiling" {
    const t = std.testing;
    inline for (.{ false, true }) |tex| {
        const ctx = try testContext(tex);
        defer ctx.release();
        const renderer = try WgpuHeadlessRenderer.createWithFormat(t.allocator, ctx, if (tex) abi.WGPUTextureFormat_RGBA8Unorm else abi.WGPUTextureFormat_BGRA8Unorm);
        var platform = renderer.intoPlatform() catch |err| {
            renderer.deinit();
            return err;
        };
        defer platform.deinit();
        var s = scene.Scene.init(t.allocator);
        defer s.deinit();
        const b = rect(0, 0, 31, 21);
        try s.insertPrimitive(scene.Quad{ .bounds = b, .content_mask = .{ .bounds = b }, .background = .{ .solid = .red() } });
        try s.finish();
        for (0..3) |_| try platform.renderScene(&s, dims(31, 21));
        const target = renderer.target.?.texture;
        var image = try platform.renderSceneToImage(&s, dims(31, 21));
        defer image.deinit();
        try t.expectEqual(target, renderer.target.?.texture);
        for (std.mem.bytesAsSlice([4]u8, image.data)) |pixel| try t.expectEqual([4]u8{ 0, 0, 255, 255 }, pixel);
        if (renderer.profiler.enabled) {
            var stats = try platform.takeGpuStats();
            defer stats.deinit(t.allocator);
            if (ctx.timestamps) try t.expectEqual(@as(usize, 3), stats.frame_times.len);
            if (ctx.statistics) try t.expectEqual(@as(usize, 3), stats.vertex_shader_invocations.len);
            var empty = try platform.takeGpuStats();
            defer empty.deinit(t.allocator);
            try t.expectEqual(@as(usize, 0), empty.frame_times.len);
        } else try t.expectError(error.GpuStatsUnsupported, platform.takeGpuStats());
        try t.expectError(error.InvalidTextureSize, platform.renderScene(&s, dims(0, 12)));
    }
}

test "wgpu renderer public methods" {
    std.testing.refAllDecls(WgpuRenderer);
    std.testing.refAllDecls(WgpuHeadlessRenderer);
    std.testing.refAllDecls(WgpuContext);
}

fn painted(svg: []const u8, fill: @import("../color.zig").Hsla) !scene.PaintedPath {
    var builder = try @import("../path.zig").PathBuilder.fromSvg(std.testing.allocator, svg);
    defer builder.deinit();
    var shape = try builder.build();
    defer shape.deinit();
    return .init(std.testing.allocator, shape, 1, .{ .bounds = .init(.{}, .init(geometry.px(128), geometry.px(128))) }, .from(fill));
}

test "wgpu native depth prepass, path tile bases, shadow, clipping, underline" {
    const t = std.testing;
    const mask = scene.ContentMask(geometry.ScaledPixels){ .bounds = rect(0, 0, 64, 32) };
    var frame = scene.Scene.init(t.allocator);
    defer frame.deinit();
    try frame.insertPrimitive(scene.Quad{ .bounds = mask.bounds, .content_mask = mask, .background = .{ .solid = .red() } });
    var outline = try painted("M0 0H32V32H0Z M8 8H24V24H8Z", .blue());
    defer outline.deinit();
    try frame.insertPrimitive(outline);
    try frame.insertPrimitive(scene.Quad{ .bounds = rect(0, 0, 16, 8), .content_mask = .{ .bounds = rect(0, 0, 8, 8) }, .background = .{ .solid = .white() } });
    var curve = try painted("M32 16 Q48 -14 64 16 L64 30H32Z", .white());
    defer curve.deinit();
    try frame.insertPrimitive(curve);
    const shadow = rect(32, 16, 8, 8);
    try frame.insertPrimitive(scene.Shadow{ .bounds = shadow, .shape_bounds = shadow, .content_mask = mask, .color = .blue() });
    try frame.insertPrimitive(scene.Underline{ .bounds = rect(40, 24, 8, 2), .content_mask = mask, .color = .red(), .thickness = .init(2) });
    try frame.finish();
    var baseline: ?[64 * 32 * 4]u8 = null;
    inline for (.{ false, true }) |tex| {
        const ctx = try testContext(tex);
        defer ctx.release();
        const renderer = try WgpuHeadlessRenderer.create(t.allocator, ctx);
        defer renderer.deinit();
        var image = try renderer.renderSceneToImage(&frame, dims(64, 32));
        defer image.deinit();
        const pixels = std.mem.bytesAsSlice([4]u8, image.data);
        const blue = [4]u8{ 255, 0, 0, 255 };
        const red = [4]u8{ 0, 0, 255, 255 };
        const white = [4]u8{ 255, 255, 255, 255 };
        try t.expectEqual(white, pixels[4 * 64 + 4]);
        try t.expectEqual(blue, pixels[4 * 64 + 12]);
        try t.expectEqual(blue, pixels[16 * 64 + 4]);
        try t.expectEqual(red, pixels[16 * 64 + 16]);
        try t.expectEqual(white, pixels[10 * 64 + 48]);
        try t.expectEqual(blue, pixels[20 * 64 + 36]);
        try t.expectEqual(red, pixels[24 * 64 + 44]);
        if (baseline) |*expected| try t.expectEqualSlices(u8, expected, image.data) else baseline = image.data[0 .. 64 * 32 * 4].*;
    }
}

test "wgpu native glyph, subpixel, color sprite, grayscale and stale tiles" {
    const t = std.testing;
    const a = @import("../atlas.zig");
    inline for (.{ false, true }) |tex| {
        const ctx = try testContext(tex);
        defer ctx.release();
        if (tex) {
            ctx.color_texture_format = abi.WGPUTextureFormat_RGBA8Unorm;
            ctx.dual_source = false;
        }
        const renderer = try WgpuHeadlessRenderer.create(t.allocator, ctx);
        defer renderer.deinit();
        var s = scene.Scene.init(t.allocator);
        defer s.deinit();
        const handle = renderer.spriteAtlas();
        const glyph_key = a.AtlasKey{ .glyph = .{ .font_id = .{ .value = 1 }, .glyph_id = .{ .value = 2 }, .font_size = geometry.px(12), .scale_factor = 1 } };
        var subpixel_key = glyph_key;
        subpixel_key.glyph.subpixel_rendering = true;
        const image_key = a.AtlasKey{ .image = .{ .image_id = .next() } };
        const glyph = (try handle.getOrInsertWith(glyph_key, .borrowed(&.{ .size = dims(2, 2), .bytes = &.{ 255, 0, 128, 255 } }))).?;
        const image = (try handle.getOrInsertWith(image_key, .borrowed(&.{ .size = dims(1, 1), .bytes = &.{ 0, 0, 255, 255 } }))).?;
        const sub = (try handle.getOrInsertWith(subpixel_key, .borrowed(&.{ .size = dims(1, 1), .bytes = &.{ 255, 255, 255, 255 } }))).?;
        const mask = scene.ContentMask(geometry.ScaledPixels){ .bounds = rect(0, 0, 40, 8) };
        try s.insertPrimitive(scene.MonochromeSprite{ .tile = glyph, .bounds = rect(0, 0, 8, 8), .content_mask = mask, .color = .blue(), .transformation = .{ .translation = .{ 4, 0 } } });
        try s.insertPrimitive(scene.PolychromeSprite{ .tile = image, .bounds = rect(12, 0, 12, 8), .content_mask = mask });
        try s.insertPrimitive(scene.PolychromeSprite{ .tile = image, .bounds = rect(24, 0, 8, 8), .content_mask = mask, .grayscale = .yes });
        try s.insertPrimitive(scene.SubpixelSprite{ .tile = sub, .bounds = rect(32, 0, 8, 8), .content_mask = mask, .color = .white() });
        try s.finish();
        var result = try renderer.renderSceneToImage(&s, dims(40, 8));
        defer result.deinit();
        const pixels = std.mem.bytesAsSlice([4]u8, result.data);
        try t.expectEqual([4]u8{ 0, 0, 0, 255 }, pixels[0]);
        try t.expectEqual([4]u8{ 255, 0, 0, 255 }, pixels[4]);
        try t.expectEqual([4]u8{ 0, 0, 0, 255 }, pixels[11]);
        try t.expectEqual([4]u8{ 0, 0, 255, 255 }, pixels[12]);
        try t.expectEqual([4]u8{ 0, 0, 255, 255 }, pixels[23]);
        try t.expectEqual([4]u8{ 54, 54, 54, 255 }, pixels[28]);
        try t.expectEqual([4]u8{ 255, 255, 255, 255 }, pixels[36]);
        handle.remove(image_key);
        handle.remove(glyph_key);
        handle.remove(subpixel_key);
        try t.expect(handle.takeGlyphsInvalidated());
        const replacement = (try handle.getOrInsertWith(image_key, .borrowed(&.{ .size = dims(1, 1), .bytes = &.{ 0, 255, 0, 255 } }))).?;
        try t.expectEqual(image.texture_id, replacement.texture_id);
        var stale = try renderer.renderSceneToImage(&s, dims(40, 8));
        defer stale.deinit();
        for (std.mem.bytesAsSlice([4]u8, stale.data)) |pixel| try t.expectEqual([4]u8{ 0, 0, 0, 255 }, pixel);
    }
}

test "wgpu surface formats prefer non-sRGB and reinterpret sRGB through a view" {
    const t = std.testing;
    const rgba = abi.WGPUTextureFormat_RGBA8Unorm;
    const bgra = abi.WGPUTextureFormat_BGRA8Unorm;
    const srgb = abi.WGPUTextureFormat_BGRA8UnormSrgb;
    try t.expect(SurfaceFormats.choose(&.{}, true) == null);
    try t.expectEqual(SurfaceFormats{ .texture = bgra, .view = bgra }, SurfaceFormats.choose(&.{ srgb, rgba, bgra }, true).?);
    try t.expectEqual(SurfaceFormats{ .texture = rgba, .view = rgba }, SurfaceFormats.choose(&.{ srgb, rgba }, true).?);
    try t.expectEqual(SurfaceFormats{ .texture = srgb, .view = bgra }, SurfaceFormats.choose(&.{srgb}, true).?);
    try t.expectEqual(SurfaceFormats{ .texture = srgb, .view = srgb }, SurfaceFormats.choose(&.{srgb}, false).?);
}

// Drive the window lifecycle against a real device and GPU textures while
// supplying deterministic surface availability and presentation callbacks.
const TestSurface = struct {
    ctx: *WgpuContext,
    width: u32 = 0,
    height: u32 = 0,
    acquired_size: ?[2]u32 = null,
    configured_alpha: u32 = 0,
    fail_configures: usize = 0,
    count: usize = 0,
    presents: usize = 0,
    released: usize = 0,
    status: u32 = abi.WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal,
    formats: [1]u32 = .{abi.WGPUTextureFormat_BGRA8Unorm},
    modes: [1]u32 = .{abi.WGPUPresentMode_Fifo},
    alpha: [2]u32 = .{ abi.WGPUCompositeAlphaMode_Opaque, abi.WGPUCompositeAlphaMode_Premultiplied },
    fn ptr(surface: abi.WGPUSurface) *TestSurface {
        return @ptrCast(@alignCast(surface.?));
    }
    fn handle(self: *TestSurface) abi.WGPUSurface {
        return @ptrCast(self);
    }
    fn install(self: *TestSurface) void {
        const g = &self.ctx.api;
        g.surfaceGetCapabilities = &capabilities;
        g.surfaceCapabilitiesFreeMembers = &free;
        g.surfaceGetCurrentTexture = &acquire;
        g.surfaceConfigure = &configure;
        g.surfaceUnconfigure = &unconfigure;
        g.native.?.surfacePresent = &present;
        g.surfaceRelease = &release;
    }
    fn capabilities(surface: abi.WGPUSurface, _: abi.WGPUAdapter, caps: [*c]abi.WGPUSurfaceCapabilities) callconv(.c) abi.WGPUStatus {
        const self = ptr(surface);
        caps.* = .{ .formatCount = 1, .formats = &self.formats, .presentModeCount = 1, .presentModes = &self.modes, .alphaModeCount = 2, .alphaModes = &self.alpha, .usages = abi.WGPUTextureUsage_RenderAttachment };
        return abi.WGPUStatus_Success;
    }
    fn free(_: abi.WGPUSurfaceCapabilities) callconv(.c) void {}
    fn configure(surface: abi.WGPUSurface, cfg: [*c]const abi.WGPUSurfaceConfiguration) callconv(.c) void {
        const self = ptr(surface);
        self.width = cfg.*.width;
        self.height = cfg.*.height;
        self.configured_alpha = cfg.*.alphaMode;
        self.count += 1;
        if (self.fail_configures > 0) {
            self.fail_configures -= 1;
            self.ctx.errors.record("injected surface validation error");
        }
        std.debug.assert(cfg.*.presentMode == abi.WGPUPresentMode_Fifo);
    }
    fn unconfigure(surface: abi.WGPUSurface) callconv(.c) void {
        ptr(surface).width = 0;
    }
    fn acquire(surface: abi.WGPUSurface, result: [*c]abi.WGPUSurfaceTexture) callconv(.c) void {
        const self = ptr(surface);
        std.debug.assert(self.width > 0);
        result.* = .{ .status = self.status };
        if (self.status == abi.WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal or self.status == abi.WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal) {
            const size = self.acquired_size orelse [2]u32{ self.width, self.height };
            result.*.texture = self.ctx.api.deviceCreateTexture(self.ctx.device, &.{
                .size = .{ .width = size[0], .height = size[1], .depthOrArrayLayers = 1 },
                .format = self.formats[0],
                .usage = abi.WGPUTextureUsage_RenderAttachment,
                .dimension = abi.WGPUTextureDimension_2D,
                .mipLevelCount = 1,
                .sampleCount = 1,
            });
        }
    }
    fn present(surface: abi.WGPUSurface) callconv(.c) abi.WGPUStatus {
        ptr(surface).presents += 1;
        return abi.WGPUStatus_Success;
    }
    fn release(surface: abi.WGPUSurface) callconv(.c) void {
        ptr(surface).released += 1;
    }
};

test "wgpu native surface statuses, transparent captures and recovery retain atlas identity" {
    const t = std.testing;
    const ctx = try testContext(false);
    defer ctx.release();
    const next = try testContext(false);
    defer next.release();
    var first = TestSurface{ .ctx = ctx };
    var second = TestSurface{ .ctx = ctx };
    var last = TestSurface{ .ctx = next };
    first.install();
    last.install();
    const renderer = try WgpuRenderer.create(t.allocator, ctx, first.handle(), .{ .size = dims(0, 0), .preferred_present_mode = abi.WGPUPresentMode_Mailbox });
    defer renderer.deinit();
    const atlas = renderer.spriteAtlas();
    try t.expectEqual(dims(1, 1), renderer.viewportSize());
    try renderer.updateDrawableSize(dims(33, 13));
    try renderer.updateTransparency(true);
    renderer.setSubpixelLayout(true);
    var s = scene.Scene.init(t.allocator);
    defer s.deinit();
    const b = rect(0, 0, 30, 12);
    try s.insertPrimitive(scene.Quad{ .bounds = b, .content_mask = .{ .bounds = b }, .background = .{ .solid = .{ .l = 1, .a = 0.5 } } });
    try s.finish();
    first.acquired_size = .{ 29, 11 };
    try t.expect(try renderer.draw(&s));
    try t.expectEqual(@as(u32, 29), renderer.core.?.depth.?.width);
    try t.expectEqual(@as(u32, 11), renderer.core.?.depth.?.height);
    try t.expectEqual(dims(33, 13), renderer.viewportSize());
    first.acquired_size = null;
    try t.expectEqual(@as(usize, 1), first.presents);
    var capture = try renderer.renderToImage(&s, .transparent);
    defer capture.deinit();
    try t.expectEqualSlices(u8, &.{ 255, 255, 255, 128 }, capture.data[0..4]);
    try t.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, capture.data[capture.data.len - 4 ..]);
    first.status = abi.WGPUSurfaceGetCurrentTextureStatus_Timeout;
    const configure_count = first.count;
    try t.expect(!try renderer.draw(&s));
    try t.expectEqual(configure_count, first.count);
    first.status = abi.WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal;
    try t.expect(!try renderer.draw(&s));
    try t.expectEqual(configure_count + 1, first.count);
    try t.expect(renderer.needsRedraw());
    try t.expect(!renderer.needsRedraw());
    renderer.unconfigureSurface();
    try t.expect(!try renderer.draw(&s));
    try t.expectEqual(@as(usize, 1), first.released);
    try renderer.replaceOwnedSurface(second.handle(), .{ .size = dims(33, 13) });
    try t.expect(try renderer.draw(&s));
    _ = renderer.needsRedraw();
    for (0..6) |_| {
        ctx.errors.record("injected failure");
        try t.expect(!try renderer.draw(&s));
    }
    try t.expect(renderer.needsRedraw());
    ctx.poll(true);
    ctx.errors.markLost("injected loss");
    try t.expect(!try renderer.draw(&s));
    try renderer.recoverWithContext(next, last.handle());
    try t.expectEqual(atlas.ptr, renderer.spriteAtlas().ptr);
    try t.expect(atlas.takeGlyphsInvalidated());
    try t.expect(!renderer.deviceLost());
    try t.expect(try renderer.draw(&s));
    renderer.destroy();
    try t.expectEqual(@as(usize, 1), second.released);
    try t.expectEqual(@as(usize, 1), last.released);
    try t.expectError(error.RendererReleased, renderer.renderToImage(&s, .transparent));
}

test "wgpu native configuration rollback and same-handle recovery" {
    const t = std.testing;
    const ctx = try testContext(false);
    defer ctx.release();
    var surface = TestSurface{ .ctx = ctx };
    surface.install();
    const renderer = try WgpuRenderer.create(t.allocator, ctx, surface.handle(), .{ .size = dims(19, 13) });
    defer renderer.deinit();
    const original = renderer.core.?.pipelines.globals_buffer;
    surface.fail_configures = 1;
    try t.expectError(error.WebGpuError, renderer.updateTransparency(true));
    try t.expectEqual(original, renderer.core.?.pipelines.globals_buffer);
    try t.expect(!renderer.core.?.pipelines.premultiplied_alpha);
    try t.expectEqual(@as(u32, abi.WGPUCompositeAlphaMode_Opaque), surface.configured_alpha);
    try t.expect(!renderer.settings.transparent);

    surface.fail_configures = 1;
    try t.expectError(error.WebGpuError, renderer.replaceOwnedSurface(surface.handle(), .{ .size = dims(7, 5) }));
    try t.expectEqual(@as(u32, 19), surface.width);
    try t.expectEqual(@as(usize, 0), surface.released);

    var other = TestSurface{ .ctx = ctx, .fail_configures = 1 };
    try t.expectError(error.WebGpuError, renderer.replaceOwnedSurface(other.handle(), .{ .size = dims(17, 3) }));
    try t.expectEqual(@as(u32, 0), other.width);
    try t.expectEqual(@as(usize, 0), other.released);
    try t.expectEqual(surface.handle(), renderer.surface);

    surface.fail_configures = 2;
    try t.expectError(error.WebGpuError, renderer.updateDrawableSize(dims(8, 12)));
    try t.expectEqual(dims(19, 13), renderer.viewportSize());
    try t.expect(renderer.reconfigure_pending);
    var s = scene.Scene.init(t.allocator);
    defer s.deinit();
    try s.finish();
    // First draw observes the device-wide error generation. The next retries
    // the known-good configuration before acquiring a texture.
    try t.expect(!try renderer.draw(&s));
    try t.expect(renderer.needsRedraw());
    try t.expect(try renderer.draw(&s));
    try t.expect(!renderer.reconfigure_pending);
    try t.expectEqual(@as(u32, 19), surface.width);
    try renderer.recoverWithContext(ctx, surface.handle());
    try t.expectEqual(@as(usize, 0), surface.released);
    try t.expect(try renderer.draw(&s));
    renderer.destroy();
    try t.expectEqual(@as(usize, 1), surface.released);
}

// Non-null error objects are legal WebGPU return values. These dispatch
// callbacks inject synchronous validation errors without requiring a GPU.
const ErrorObjects = struct {
    const Self = @This();
    ctx: *WgpuContext,
    fail_texture: bool = false,
    textures: usize = 0,
    views: usize = 0,
    buffers: usize = 0,
    groups: usize = 0,

    fn owner(handle: anytype) *Self {
        return @ptrCast(@alignCast(handle.?));
    }
    fn texture(device: abi.WGPUDevice, _: [*c]const abi.WGPUTextureDescriptor) callconv(.c) abi.WGPUTexture {
        const self = owner(device);
        if (self.fail_texture) self.ctx.errors.record("invalid texture");
        return @ptrCast(self);
    }
    fn view(handle: abi.WGPUTexture, _: [*c]const abi.WGPUTextureViewDescriptor) callconv(.c) abi.WGPUTextureView {
        const self = owner(handle);
        self.ctx.errors.record("invalid view");
        return @ptrCast(self);
    }
    fn buffer(device: abi.WGPUDevice, _: [*c]const abi.WGPUBufferDescriptor) callconv(.c) abi.WGPUBuffer {
        const self = owner(device);
        self.ctx.errors.record("invalid buffer");
        return @ptrCast(self);
    }
    fn group(device: abi.WGPUDevice, _: [*c]const abi.WGPUBindGroupDescriptor) callconv(.c) abi.WGPUBindGroup {
        const self = owner(device);
        self.ctx.errors.record("invalid bind group");
        return @ptrCast(self);
    }
    fn releaseTexture(handle: abi.WGPUTexture) callconv(.c) void {
        owner(handle).textures += 1;
    }
    fn releaseView(handle: abi.WGPUTextureView) callconv(.c) void {
        owner(handle).views += 1;
    }
    fn releaseBuffer(handle: abi.WGPUBuffer) callconv(.c) void {
        owner(handle).buffers += 1;
    }
    fn releaseGroup(handle: abi.WGPUBindGroup) callconv(.c) void {
        owner(handle).groups += 1;
    }
};

test "wgpu validation errors release non-null resource handles before caching" {
    const t = std.testing;
    const resources = @import("resources.zig");
    var ctx = WgpuContext{ .allocator = t.allocator, .api = undefined, .limits = .{ .maxTextureDimension2D = 256, .maxBufferSize = 4096 } };
    var mock = ErrorObjects{ .ctx = &ctx };
    ctx.device = @ptrCast(&mock);
    ctx.api.deviceCreateTexture = &ErrorObjects.texture;
    ctx.api.textureCreateView = &ErrorObjects.view;
    ctx.api.deviceCreateBuffer = &ErrorObjects.buffer;
    ctx.api.deviceCreateBindGroup = &ErrorObjects.group;
    ctx.api.textureRelease = &ErrorObjects.releaseTexture;
    ctx.api.textureViewRelease = &ErrorObjects.releaseView;
    ctx.api.bufferRelease = &ErrorObjects.releaseBuffer;
    ctx.api.bindGroupRelease = &ErrorObjects.releaseGroup;
    try t.expectError(error.WebGpuError, resources.Texture.init(&ctx, "view", 16, 16, abi.WGPUTextureFormat_BGRA8Unorm, abi.WGPUTextureUsage_RenderAttachment));
    mock.fail_texture = true;
    try t.expectError(error.WebGpuError, resources.Texture.init(&ctx, "texture", 16, 16, abi.WGPUTextureFormat_BGRA8Unorm, abi.WGPUTextureUsage_RenderAttachment));
    try t.expectError(error.WebGpuError, resources.buffer(&ctx, "buffer", 64, abi.WGPUBufferUsage_CopyDst));
    try t.expectError(error.WebGpuError, @import("pipelines.zig").group(&ctx, null, &.{}));
    try t.expectEqual(@as(usize, 2), mock.textures);
    try t.expectEqual(@as(usize, 1), mock.views);
    try t.expectEqual(@as(usize, 1), mock.buffers);
    try t.expectEqual(@as(usize, 1), mock.groups);
}
