//! Integration tests for the Apache-2.0 Zig rewrite of
//! crates/gpui_renderer_metal/src/metal_renderer.rs at GPUI 8033604e.
const std = @import("std");
const t = std.testing;
const g = @import("../geometry.zig");
const a = @import("../atlas.zig");
const metal = @import("../metal.zig");
const m = @import("native.zig");
const pass = @import("pass.zig");
const dims = a.deviceSize;
const Rect = g.Bounds(g.ScaledPixels);

/// Instantiate with the scene namespace used by the host. This keeps scene
/// imports out of the production Metal renderer and its standalone tests.
pub fn SceneTests(comptime scene: type) type {
    return struct {
        fn rect(x: f32, y: f32, w: f32, h: f32) Rect {
            return .init(.init(.init(x), .init(y)), .init(.init(w), .init(h)));
        }

        fn headless() !metal.MetalHeadlessRenderer {
            return metal.MetalHeadlessRenderer.init(t.allocator) catch |err| {
                if (err != error.NoMetalDevice) return err;
                std.debug.print("No Metal device available, skipping native test. ", .{});
                return error.SkipZigTest;
            };
        }

        test "Metal window painter preserves shared device edges without gaps or blending" {
            const paint = @import("../window/paint.zig");
            const px = g.px;
            var driver = try headless();
            defer driver.deinit();
            var frame = scene.Scene.init(t.allocator);
            defer frame.deinit();
            const bounds = g.Bounds(g.Pixels).init(.{}, .init(px(20), px(10)));
            const painter: paint.Painter = .{ .scene = &frame, .scale_factor = 1.5, .content_mask = .{ .bounds = bounds } };
            // 1 logical pixel at 1.5x rounds toward zero. Shader coverage of
            // each center pixel should come from exactly one primitive.
            try painter.paintQuad(paint.quad(bounds, px(0), color.red(), px(1), color.black(), .solid));
            try frame.finish();
            var image = try driver.renderSceneToImage(&frame, dims(30, 15));
            defer image.deinit();
            for (image.pixels(), 0..) |pixel, i| {
                const edge = i % 30 == 0 or i % 30 == 29 or i / 30 == 0 or i / 30 == 14;
                try t.expectEqual([4]u8{ 0, 0, if (edge) 0 else 255, 255 }, pixel);
            }
        }

        test "Metal native render, stats and transparent readback" {
            var driver = try headless();
            defer driver.deinit();
            var s = scene.Scene.init(t.allocator);
            defer s.deinit();
            const b = rect(0, 0, 32, 32);
            try s.insertPrimitive(scene.Quad{ .bounds = b, .content_mask = .{ .bounds = b }, .background = .{ .solid = .red() } });
            try s.finish();
            var specs = try driver.renderer.gpuSpecs(t.allocator);
            defer specs.deinit();
            try t.expect(specs.device_name.len != 0);
            try t.expectError(error.LayerRequired, driver.renderer.draw(&s));
            try t.expectError(error.LayerRequired, driver.renderer.renderToImage(&s));
            driver.measure = true;
            for (0..3) |_| try driver.renderScene(&s, dims(32, 32));
            var image = try driver.renderSceneToImage(&s, dims(32, 32));
            defer image.deinit();
            for (image.pixels()) |pixel| try t.expectEqual([4]u8{ 0, 0, 255, 255 }, pixel);
            var stats = try driver.takeGpuStats();
            defer stats.deinit(t.allocator);
            try t.expect(stats.frame_times.len == 3 or stats.frame_times.len == 0);
            var empty = try driver.takeGpuStats();
            defer empty.deinit(t.allocator);
            try t.expectEqual(0, empty.frame_times.len);
            driver.renderer.updateTransparency(true);
            s.clear();
            try s.insertPrimitive(scene.Quad{ .bounds = b, .content_mask = .{ .bounds = b }, .background = .{ .solid = .{ .l = 1, .a = 0.5 } } });
            try s.finish();
            var alpha = try driver.renderSceneToImage(&s, dims(35, 32));
            defer alpha.deinit();
            try t.expectEqual([4]u8{ 255, 255, 255, 128 }, alpha.pixels()[0]);
            try t.expectEqual([4]u8{ 0, 0, 0, 0 }, alpha.pixels()[34]);
            // Inject a loss notification on an outstanding guard. Recreate real Metal
            // resources and check that a late notification cannot poison the new device.
            const shared = driver.renderer.spriteAtlas().retain();
            defer shared.deinit();
            const platform = driver.spriteAtlas();
            const key: a.AtlasKey = .{ .image = .{ .image_id = .next() } };
            const data: a.AtlasData = .{ .size = dims(1, 1), .bytes = &.{ 1, 2, 3, 255 } };
            const old = (try platform.getOrInsertWith(key, .borrowed(&data))).?;
            var guard = try shared.beginFrame();
            defer guard.deinit();
            guard.markDeviceLost();
            try t.expectError(error.DeviceLost, driver.renderSceneToImage(&s, dims(32, 32)));
            try driver.renderer.recoverDevice();
            try t.expectEqual(shared, driver.renderer.spriteAtlas());
            try t.expect(platform.takeGlyphsInvalidated() and !platform.contains(key));
            guard.markDeviceLost();
            try t.expect(!driver.renderer.deviceLost());
            const fresh = (try platform.getOrInsertWith(key, .borrowed(&data))).?;
            try t.expect(!shared.isTileLive(old) and shared.isTileLive(fresh));
        }

        const color = @import("../color.zig");
        const path = @import("../path.zig");

        fn painted(svg: []const u8, fill: color.Hsla) !scene.PaintedPath {
            var builder = try path.PathBuilder.fromSvg(t.allocator, svg);
            defer builder.deinit();
            var shape = try builder.build();
            defer shape.deinit();
            const mask: scene.ContentMask(g.Pixels) = .{ .bounds = .init(.{}, .init(g.px(256), g.px(256))) };
            return .init(t.allocator, shape, 1, mask, .from(fill));
        }

        fn solid(bounds: Rect, fill: color.Hsla) scene.Quad {
            return .{ .bounds = bounds, .content_mask = .{ .bounds = bounds }, .background = .from(fill) };
        }

        test "Metal mixed scene batches match the scene depth convention and rebased path tile ranges" {
            var s = scene.Scene.init(t.allocator);
            defer s.deinit();
            const b = rect(0, 0, 100, 100);
            var shape = try painted("M0 0H96V96H0Z M24 24H72V72H24Z", .blue());
            defer shape.deinit();
            try t.expect(shape.tileCount() > 1);
            for (0..7) |_| {
                try s.insertPrimitive(solid(b, .red()));
                try s.insertPrimitive(shape);
                try s.insertPrimitive(scene.Underline{ .bounds = b, .content_mask = .{ .bounds = b } });
            }
            try s.finish();
            var cursor = pass.Cursor{ .scale = pass.depthScale(s.quads.items.len) };
            var iter = s.batches();
            var quads: u32 = 0;
            var tiles: usize = 0;
            var path_batches: usize = 0;
            while (iter.next()) |batch| {
                const draw = cursor.advance(&s, batch);
                if (batch == .quads) {
                    try t.expectEqual(0, draw.near);
                    try t.expectEqual(1, draw.far);
                    quads += @intCast(batch.range().len());
                } else {
                    const z = scene.quadDepth(quads, scene.quadDepthScale(s.quads.items.len));
                    try t.expectEqual(z, draw.near);
                    try t.expectEqual(z, draw.far);
                }
                if (batch == .paths) {
                    path_batches += 1;
                    try t.expectEqual(tiles, draw.range.start);
                    tiles += batch.range().len() * shape.tileCount();
                    try t.expectEqual(tiles, draw.range.end);
                }
            }
            try t.expect(path_batches > 1);
            try t.expectEqual(7, quads);
            try t.expectEqual(7 * shape.tileCount(), tiles);
            for (0..32) |bit| {
                const n = @as(usize, 1) << @intCast(bit);
                for (n - 1..n + 2) |count| try t.expectEqual(scene.quadDepthScale(count), pass.depthScale(count));
            }
        }

        test "Metal sprite runs leave holes for retired tiles, including cropped and recycled handles" {
            var backend = a.PackedAtlasBackend.init(t.allocator);
            defer backend.deinit();
            backend.max_dimension = .init(64);
            const b = rect(0, 0, 2, 2);
            const bytes: [16]u8 = @splat(255);
            var sprites: [32]scene.PolychromeSprite = undefined;
            for (&sprites) |*sprite| {
                const tile = try backend.insert(.polychrome, true, dims(2, 2), &bytes);
                sprite.* = .{ .bounds = b, .content_mask = .{ .bounds = b }, .tile = tile };
            }
            var rng = std.Random.DefaultPrng.init(0xe92455);
            var mask: [sprites.len]bool = @splat(true);
            for (0..200) |_| {
                const i = rng.random().uintLessThan(usize, sprites.len);
                if (mask[i]) {
                    backend.remove(sprites[i].tile);
                } else {
                    sprites[i].tile = try backend.insert(.polychrome, true, dims(2, 2), &bytes);
                    sprites[i].tile.bounds.size.width = .init(1);
                }
                mask[i] = !mask[i];
                var actual: [sprites.len]bool = @splat(false);
                var runs = pass.SpriteRuns{ .next_index = 0, .end = sprites.len };
                while (runs.next(&backend, &sprites)) |run| {
                    try t.expect(run.end > run.start);
                    @memset(actual[run.start..run.end], true);
                }
                try t.expectEqual(mask, actual);
            }
            backend.reset();
            var runs = pass.SpriteRuns{ .next_index = 0, .end = sprites.len };
            try t.expect(runs.next(&backend, &sprites) == null);
        }

        test "Metal native path fill rule, depth prepass, clipping, decorations and native view holes" {
            var driver = try headless();
            defer driver.deinit();
            // Exercise growth across multiple bindings, including a nonzero path base instance.
            try driver.renderer.context.reset(256);
            var s = scene.Scene.init(t.allocator);
            defer s.deinit();
            const full = rect(0, 0, 64, 32);
            const mask = scene.ContentMask(g.ScaledPixels){ .bounds = full };
            try s.insertPrimitive(solid(full, .red()));
            var shape = try painted("M0 0H32V32H0Z M8 8H24V24H8Z", .blue());
            defer shape.deinit();
            try s.insertPrimitive(shape);
            try s.insertPrimitive(solid(rect(0, 0, 8, 8), .white()));
            var curve = try painted("M32 16 Q48 -14 64 16 L64 30H32Z", .white());
            defer curve.deinit();
            try s.insertPrimitive(curve);
            const shadow = rect(32, 16, 8, 8);
            try s.insertPrimitive(scene.Shadow{ .bounds = shadow, .shape_bounds = shadow, .content_mask = mask, .color = .blue() });
            try s.insertPrimitive(scene.Underline{ .bounds = rect(40, 24, 8, 2), .content_mask = mask, .color = .red(), .thickness = .init(2) });
            try s.insertPrimitive(scene.PaintNativeView{ .bounds = rect(48, 16, 16, 16), .content_mask = .{ .bounds = rect(48, 16, 8, 16) }, .id = .FIRST, .hitbox_id = .FIRST });
            try s.insertPrimitive(solid(rect(48, 16, 3, 16), .{ .l = 1, .a = 0.5 }));
            try s.finish();
            var result = try driver.renderSceneToImage(&s, dims(64, 32));
            defer result.deinit();
            const px = result.pixels();
            const white = [4]u8{ 255, 255, 255, 255 };
            const red = [4]u8{ 0, 0, 255, 255 };
            const blue = [4]u8{ 255, 0, 0, 255 };
            try t.expectEqual(white, px[4 * 64 + 4]);
            try t.expectEqual(blue, px[16 * 64 + 4]);
            try t.expectEqual(red, px[16 * 64 + 16]);
            try t.expectEqual(white, px[10 * 64 + 48]);
            try t.expectEqual(blue, px[20 * 64 + 36]);
            try t.expectEqual(red, px[24 * 64 + 44]);
            try t.expectEqual([4]u8{ 255, 255, 255, 128 }, px[20 * 64 + 49]);
            try t.expectEqual([4]u8{ 0, 0, 0, 0 }, px[20 * 64 + 52]);
            try t.expectEqual(white, px[20 * 64 + 60]);
        }

        test "Metal native transformed glyph mask, scaled image, grayscale and stale scene replay" {
            var driver = try headless();
            defer driver.deinit();
            var s = scene.Scene.init(t.allocator);
            defer s.deinit();
            const platform = driver.spriteAtlas();
            const glyph_key: a.AtlasKey = .{ .glyph = .{
                .font_id = .{ .value = 1 },
                .glyph_id = .{ .value = 2 },
                .font_size = g.px(12),
                .scale_factor = 1,
            } };
            const image_key: a.AtlasKey = .{ .image = .{ .image_id = .next() } };
            const glyph = (try platform.getOrInsertWith(glyph_key, .borrowed(&.{ .size = dims(2, 2), .bytes = &.{ 255, 0, 128, 255 } }))).?;
            const image = (try platform.getOrInsertWith(image_key, .borrowed(&.{ .size = dims(1, 1), .bytes = &.{ 0, 0, 255, 255 } }))).?;
            const mask = scene.ContentMask(g.ScaledPixels){ .bounds = rect(0, 0, 32, 8) };
            try s.insertPrimitive(scene.MonochromeSprite{
                .tile = glyph,
                .bounds = rect(0, 0, 8, 8),
                .content_mask = mask,
                .color = .blue(),
                .transformation = .{ .translation = .{ 4, 0 } },
            });
            try s.insertPrimitive(scene.PolychromeSprite{ .tile = image, .bounds = rect(12, 0, 12, 8), .content_mask = mask });
            try s.insertPrimitive(scene.PolychromeSprite{ .tile = image, .bounds = rect(24, 0, 8, 8), .content_mask = mask, .grayscale = .yes });
            try s.finish();
            var result = try driver.renderSceneToImage(&s, dims(32, 8));
            defer result.deinit();
            const px = result.pixels();
            try t.expectEqual([4]u8{ 0, 0, 0, 255 }, px[0]);
            try t.expectEqual([4]u8{ 255, 0, 0, 255 }, px[4]);
            try t.expectEqual([4]u8{ 0, 0, 0, 255 }, px[11]);
            try t.expectEqual([4]u8{ 128, 0, 0, 255 }, px[7 * 32 + 4]);
            try t.expectEqual([4]u8{ 0, 0, 255, 255 }, px[12]);
            try t.expectEqual([4]u8{ 0, 0, 255, 255 }, px[23]);
            try t.expectEqual([4]u8{ 54, 54, 54, 255 }, px[28]);
            platform.remove(image_key);
            platform.remove(glyph_key);
            try t.expect(platform.takeGlyphsInvalidated());
            const fresh = (try platform.getOrInsertWith(image_key, .borrowed(&.{ .size = dims(1, 1), .bytes = &.{ 0, 255, 0, 255 } }))).?;
            try t.expectEqual(image.texture_id, fresh.texture_id);
            var stale = try driver.renderSceneToImage(&s, dims(32, 8));
            defer stale.deinit();
            for (stale.pixels()) |pixel| try t.expectEqual([4]u8{ 0, 0, 0, 255 }, pixel);
        }

        const Id = m.Id;
        extern const kCVPixelBufferIOSurfacePropertiesKey: Id;
        extern const kCVPixelBufferMetalCompatibilityKey: Id;
        extern const kCFBooleanTrue: Id;
        extern const kCFTypeDictionaryKeyCallBacks: [6]usize;
        extern const kCFTypeDictionaryValueCallBacks: [5]usize;
        extern fn CFDictionaryCreate(?Id, ?[*]const Id, ?[*]const Id, isize, ?*const anyopaque, ?*const anyopaque) ?Id;
        extern fn CVPixelBufferCreate(?Id, usize, usize, u32, ?Id, *?Id) i32;
        extern fn CVPixelBufferLockBaseAddress(Id, u64) i32;
        extern fn CVPixelBufferUnlockBaseAddress(Id, u64) i32;
        extern fn CVPixelBufferGetBytesPerRowOfPlane(Id, usize) usize;
        extern fn CVPixelBufferGetBaseAddressOfPlane(Id, usize) ?[*]u8;

        fn createVideoBuffer(compatible: bool) !Id {
            var buffer: ?Id = null;
            // IOSurface copies and populates this dictionary. A dictionary
            // with NULL callbacks does not retain its inserted CF objects.
            const properties = CFDictionaryCreate(null, null, null, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) orelse return error.OutOfMemory;
            defer m.CFRelease(properties);
            const keys = [_]Id{ kCVPixelBufferIOSurfacePropertiesKey, kCVPixelBufferMetalCompatibilityKey };
            const values = [_]Id{ properties, kCFBooleanTrue };
            const options = CFDictionaryCreate(null, &keys, &values, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) orelse return error.OutOfMemory;
            defer m.CFRelease(options);
            if (CVPixelBufferCreate(null, 16, 16, m.full_range_420, if (compatible) options else null, &buffer) != 0)
                return error.PixelBufferCreationFailed;
            const pixels = buffer orelse return error.PixelBufferCreationFailed;
            errdefer m.CFRelease(pixels);
            if (CVPixelBufferLockBaseAddress(pixels, 0) != 0) return error.PixelBufferLockFailed;
            {
                errdefer _ = CVPixelBufferUnlockBaseAddress(pixels, 0);
                for (0..2) |index| {
                    const ptr = CVPixelBufferGetBaseAddressOfPlane(pixels, index) orelse return error.MissingSurfacePlane;
                    const count = CVPixelBufferGetBytesPerRowOfPlane(pixels, index) * m.CVPixelBufferGetHeightOfPlane(pixels, index);
                    @memset(ptr[0..count], 128);
                }
            }
            if (CVPixelBufferUnlockBaseAddress(pixels, 0) != 0) return error.PixelBufferUnlockFailed;
            return pixels;
        }

        fn insertSurface(s: *scene.Scene, image: Id) !void {
            var buffer = scene.ImageBuffer.init(image, m.CFRetain, m.CFRelease);
            defer buffer.deinit();
            const b = rect(0, 0, 16, 16);
            try s.insertPrimitive(scene.PaintSurface{ .bounds = b, .content_mask = .{ .bounds = b }, .image_buffer = buffer });
        }

        test "Metal CoreVideo buffer stays alive through scene ownership transfer without a GPU" {
            const pool = m.objc_autoreleasePoolPush();
            defer m.objc_autoreleasePoolPop(pool);
            var s = scene.Scene.init(t.allocator);
            defer s.deinit();
            try insertSurface(&s, try createVideoBuffer(false));
            try s.finish();
            const image = s.surfaces.items[0].image_buffer.ptr;
            try t.expectEqual(m.full_range_420, m.CVPixelBufferGetPixelFormatType(image));
            try t.expectEqual(16, m.CVPixelBufferGetWidthOfPlane(image, 0));
            try t.expectEqual(8, m.CVPixelBufferGetHeightOfPlane(image, 1));
            try t.expectEqual(0, CVPixelBufferLockBaseAddress(image, 1));
            defer _ = CVPixelBufferUnlockBaseAddress(image, 1);
            for (0..2) |i| try t.expectEqual(128, CVPixelBufferGetBaseAddressOfPlane(image, i).?[0]);
        }

        test "Metal native CoreVideo readback and submission after scene and renderer destruction" {
            const pool = m.objc_autoreleasePoolPush();
            defer m.objc_autoreleasePoolPop(pool);
            var frame: metal.Frame = undefined;
            var target: Id = undefined;
            var expected: metal.BgraImage = undefined;
            {
                var driver = try headless();
                defer driver.deinit();
                var s = scene.Scene.init(t.allocator);
                defer s.deinit();
                try insertSurface(&s, try createVideoBuffer(true));
                try s.finish();
                const size = dims(16, 16);
                expected = try driver.renderSceneToImage(&s, size);
                errdefer expected.deinit();
                for (expected.pixels()) |pixel| {
                    for (pixel[0..3]) |v| try t.expect(v >= 126 and v <= 130);
                    try t.expectEqual(255, pixel[3]);
                }
                const shared = m.ios or driver.renderer.apple_gpu;
                target = try m.newTexture(driver.renderer.device, size, .bgra8, .target, if (shared) .shared else .managed);
                errdefer m.release(target);
                frame = try driver.renderer.prepareFrame(&s, target);
                errdefer frame.deinit();
                if (!shared) try @import("renderer.zig").synchronize(frame.command, target);
                try t.expectError(error.UncommittedFrame, frame.wait());
            }
            defer expected.deinit();
            defer m.release(target);
            defer frame.deinit();
            frame.commit();
            try frame.wait();
            var bytes: [16 * 16 * 4]u8 = undefined;
            m.send(void, target, "getBytes:bytesPerRow:fromRegion:mipmapLevel:", .{ &bytes, 64, m.Region.init(.{}, dims(16, 16)), 0 });
            try t.expectEqualSlices(u8, expected.asBytes(), &bytes);
        }

        test "Metal native layer sizing, snapshot without presenting and borrowed layer retention" {
            const pool = m.objc_autoreleasePoolPush();
            defer m.objc_autoreleasePoolPop(pool);
            const device = try m.testDevice();
            defer m.release(device);
            const context = try metal.InstanceBufferPool.init(t.allocator);
            defer context.deinit();
            var s = scene.Scene.init(t.allocator);
            defer s.deinit();
            try s.finish();
            var second = blk: {
                var first = try metal.newRenderer(context, false, true);
                defer first.deinit();
                for ([_]a.DeviceSize{ dims(0, 0), dims(0, 64), dims(64, 0) }) |size| {
                    first.updateDrawableSize(size);
                    try t.expectError(error.InvalidRenderTargetSize, first.renderToImage(&s));
                }
                first.updateDrawableSize(dims(16, 16));
                first.setPresentsWithTransaction(true);
                break :blk try metal.Renderer.fromLayer(context, first.layerPtr().?, true);
            };
            defer second.deinit();
            try t.expect(second.presentsWithTransaction());
            second.setPresentsWithTransaction(false);
            try t.expect(!m.send(bool, second.layer().?, "presentsWithTransaction", .{}));
            second.setPresentsWithTransaction(true);
            try t.expect(second.presentsWithTransaction());
            try t.expect(m.send(bool, second.layer().?, "presentsWithTransaction", .{}));
            var image = try second.renderToImage(&s);
            defer image.deinit();
            try t.expectEqual(dims(16, 16), image.size());
            for (image.pixels()) |pixel| try t.expectEqual([4]u8{ 0, 0, 0, 0 }, pixel);
        }

        test "Metal native frame cancellation, target reuse and rejected surface format" {
            var driver = try headless();
            defer driver.deinit();
            var s = scene.Scene.init(t.allocator);
            defer s.deinit();
            const renderer = &driver.renderer;
            const size = dims(8, 8);
            try s.finish();
            var first = try renderer.renderScene(&s, size);
            defer first.deinit();
            const target = renderer.headless_target.?;
            const depth = renderer.depth_texture.?;
            var cancelled = try renderer.prepareFrame(&s, target);
            cancelled.deinit();
            var second = try renderer.renderScene(&s, size);
            defer second.deinit();
            try t.expectEqual(target, renderer.headless_target.?);
            try t.expectEqual(depth, renderer.depth_texture.?);
            try first.wait();
            try second.wait();
            try t.expectError(error.InvalidRenderTarget, renderer.prepareFrame(&s, depth));
            var buffer: ?Id = null;
            try t.expectEqual(0, CVPixelBufferCreate(null, 16, 16, 0x42475241, null, &buffer)); // BGRA
            try insertSurface(&s, buffer.?);
            try s.finish();
            try t.expectError(error.UnsupportedSurfacePixelFormat, renderer.prepareFrame(&s, target));
            s.clear();
            try s.finish();
            try renderer.flush();
        }

        test "Metal native gradient, checkerboard, rounded clipping and wavy underline" {
            var driver = try headless();
            defer driver.deinit();
            var s = scene.Scene.init(t.allocator);
            defer s.deinit();
            const mask = scene.ContentMask(g.ScaledPixels){ .bounds = rect(0, 0, 64, 32) };
            const gradient = color.linearGradient(90, color.linearColorStop(color.red(), 0), color.linearColorStop(color.blue(), 1));
            try s.insertPrimitive(scene.Quad{ .bounds = rect(0, 0, 32, 16), .content_mask = mask, .background = gradient.colorSpace(.oklab) });
            try s.insertPrimitive(scene.Quad{ .bounds = rect(32, 0, 32, 16), .content_mask = mask, .background = color.checkerboard(color.red(), 4) });
            try s.insertPrimitive(scene.Quad{ .bounds = rect(0, 16, 16, 16), .content_mask = mask, .background = .{ .solid = .white() }, .corner_radii = .all(.init(8)) });
            try s.insertPrimitive(scene.Underline{
                .bounds = rect(16, 20, 48, 8),
                .content_mask = mask,
                .color = .white(),
                .wave_thickness = .init(2),
                .thickness = .init(2),
                .wavy = .yes,
            });
            try s.finish();
            var result = try driver.renderSceneToImage(&s, dims(64, 32));
            defer result.deinit();
            const px = result.pixels();
            try t.expect(px[0][2] > px[0][0] and px[31][0] > px[31][2]);
            try t.expectEqual(0, px[32][2]);
            try t.expectEqual(255, px[36][2]);
            try t.expectEqual(0, px[16 * 64][0]);
            try t.expectEqual(255, px[24 * 64 + 8][0]);
            var covered: usize = 0;
            for (20..28) |y| {
                for (px[y * 64 + 16 ..][0..48]) |pixel| covered += @intFromBool(pixel[0] > 127);
            }
            try t.expect(covered > 0 and covered < 48 * 8);
        }
    };
}
