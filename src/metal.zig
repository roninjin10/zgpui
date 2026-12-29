//! Native GPUI Metal renderer for macOS and iOS. Zig rewrite under Apache-2.0
//! of crates/gpui_renderer_metal/src/{gpui_renderer_metal,metal_renderer,
//! metal_atlas}.rs at zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
//! shaders.metal is embedded with the scene ABI and compiled by Metal at runtime.
//!
//! Link with -lc -lobjc -framework Metal -needed_framework Foundation
//! -needed_framework QuartzCore -framework CoreGraphics -framework CoreFoundation
//! -framework CoreVideo. The two required frameworks provide classes by name.
//!
//! Pass a finished *const scene.Scene to draw or renderSceneToImage. A context
//! is a retained InstanceBufferPool shared by one or more renderers. Use a
//! thread-safe allocator that remains valid through the last GPU completion.
//! Call flush before tearing down a short-lived allocator. Release each owned
//! object with deinit, including returned images, frame handles, and contexts.
//!
//! Renderer.init and Renderer.fromLayer retain their context. The layer is
//! borrowed through layerPtr. MetalHeadlessRenderer.init creates its own pool.
//! Obtain a borrowed PlatformAtlas with renderer.spriteAtlas().platform() or
//! headless.spriteAtlas(). NoMetalDevice is an explicit initialization error.
//! After DeviceLost, call renderer.recoverDevice and repaint the scene.
//!
//! The standalone suite needs no scene implementation. To include the full
//! offscreen suite, instantiate the tests in the application's Zig test root.
//!     test { _ = @import("metal.zig").SceneTests(@import("scene.zig")); }
const std = @import("std");
const native = @import("metal/native.zig");
const storage = @import("metal/atlas.zig");
const buffers = @import("metal/buffers.zig");
const renderer = @import("metal/renderer.zig");
const pipelines = @import("metal/pipelines.zig");
const Allocator = std.mem.Allocator;
pub const shader_source = pipelines.shader_source;
pub const SceneTests = @import("metal/tests.zig").SceneTests;
pub const MetalAtlas = storage.MetalAtlas;
pub const MetalAtlasFrameGuard = storage.FrameGuard;
pub const MetalAtlasTextures = storage.MetalAtlasTextures;
pub const InstanceBufferPool = buffers.InstanceBufferPool;
pub const SurfaceBounds = buffers.SurfaceBounds;
pub const Frame = buffers.Frame;
pub const Context = renderer.Context;
pub const MetalRenderer = renderer.MetalRenderer;
pub const Renderer = MetalRenderer;
pub const newRenderer = MetalRenderer.init;
pub const BgraImage = renderer.BgraImage;
pub const GpuSpecs = renderer.GpuSpecs;
pub const GpuStats = @import("platform_types/services.zig").GpuStats;
pub const DeviceSize = @import("atlas.zig").DeviceSize;
pub const max_texture_size = @import("atlas.zig").deviceSize(native.max_dimension, native.max_dimension);

/// Convenience headless driver with optional submission-order timing.
/// Synchronous image captures are excluded from GPU statistics.
pub const MetalHeadlessRenderer = struct {
    renderer: MetalRenderer,
    pending: std.ArrayList(Frame) = .empty,
    times: std.ArrayList(std.Io.Duration) = .empty,
    measure: bool = false,

    pub fn init(allocator: Allocator) !MetalHeadlessRenderer {
        const pool = try InstanceBufferPool.init(allocator);
        defer pool.deinit();
        return .{ .renderer = try MetalRenderer.initHeadless(pool) };
    }

    pub fn deinit(self: *MetalHeadlessRenderer) void {
        const allocator = self.renderer.context.allocator;
        for (self.pending.items) |*frame| frame.deinit();
        self.pending.deinit(allocator);
        self.times.deinit(allocator);
        self.renderer.deinit();
        self.* = undefined;
    }

    pub fn spriteAtlas(self: *MetalHeadlessRenderer) @import("atlas.zig").PlatformAtlas {
        return self.renderer.spriteAtlas().platform();
    }

    pub fn renderSceneToImage(self: *MetalHeadlessRenderer, scene: anytype, size: DeviceSize) !BgraImage {
        return self.renderer.renderSceneToImage(scene, size);
    }

    /// Set measure before submitting the first frame to collect GPU times.
    pub fn renderScene(self: *MetalHeadlessRenderer, scene: anytype, size: DeviceSize) !void {
        const allocator = self.renderer.context.allocator;
        if (self.pending.items.len > 0) try self.collect(false);
        if (self.measure) try self.pending.ensureUnusedCapacity(allocator, 1);
        var frame = try self.renderer.renderScene(scene, size);
        if (self.measure) self.pending.appendAssumeCapacity(frame) else frame.deinit();
    }

    fn collect(self: *MetalHeadlessRenderer, wait: bool) !void {
        var consumed: usize = 0;
        defer {
            const left = self.pending.items[consumed..];
            std.mem.copyForwards(Frame, self.pending.items[0..left.len], left);
            self.pending.shrinkRetainingCapacity(left.len);
        }
        for (self.pending.items) |*frame| {
            if (wait) native.send(void, frame.command, "waitUntilCompleted", .{});
            const done = frame.completed() catch |err| {
                frame.deinit();
                consumed += 1;
                return err;
            };
            if (!done) break;
            if (frame.gpuTime()) |time| try self.times.append(self.renderer.context.allocator, time);
            frame.deinit();
            consumed += 1;
        }
    }

    /// Wait for measured frames. Deinit the result with the init allocator.
    pub fn takeGpuStats(self: *MetalHeadlessRenderer) !GpuStats {
        try self.collect(true);
        return .{ .frame_times = try self.times.toOwnedSlice(self.renderer.context.allocator) };
    }
};

test {
    _ = native;
    _ = pipelines;
    _ = storage;
    _ = buffers;
    _ = renderer;
}
