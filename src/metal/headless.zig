//! Own a Metal renderer behind GPUI's portable offscreen contract.
//! Image capture moves the native straight-alpha BGRA allocation unchanged.
const std = @import("std");
const platform = @import("../platform.zig");
const metal = @import("../metal.zig");

pub fn create(a: std.mem.Allocator, measure: bool) !platform.PlatformHeadlessRenderer {
    const Renderer = struct {
        renderer: metal.MetalHeadlessRenderer,

        pub fn spriteAtlas(self: *@This()) platform.PlatformAtlas {
            return self.renderer.spriteAtlas();
        }
        pub fn renderScene(self: *@This(), scene: *const platform.Scene, size: platform.DeviceSize) !void {
            return self.renderer.renderScene(scene, size);
        }
        pub fn renderSceneToImage(self: *@This(), scene: *const platform.Scene, size: platform.DeviceSize) !platform.BgraImage {
            var image = try self.renderer.renderSceneToImage(scene, size);
            const alloc = image.allocator;
            const dimensions = image.size();
            return .{ .allocator = alloc, .dimensions = dimensions, .data = image.intoBytes() };
        }
        pub fn takeGpuStats(self: *@This()) !platform.types.GpuStats {
            return self.renderer.takeGpuStats();
        }
        pub fn deinit(self: *@This()) void {
            // An early window close or failed workload may have pending frames.
            if (self.renderer.pending.items.len != 0) self.renderer.renderer.flush() catch |err| {
                std.log.warn("Metal GPU flush failed ({t})", .{err});
            };
            self.renderer.deinit();
        }
    };
    var value = Renderer{ .renderer = try .init(a) };
    errdefer value.deinit();
    value.renderer.measure = measure;
    return try platform.PlatformHeadlessRenderer.initOwned(a, value);
}
