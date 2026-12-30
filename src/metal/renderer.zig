//! Window and offscreen rendering. Zig rewrite under Apache-2.0 of
//! crates/gpui_renderer_metal/src/metal_renderer.rs at GPUI 8033604e.
const std = @import("std");
const a = @import("../atlas.zig");
const color = @import("../color.zig");
const m = @import("native.zig");
const pipelines = @import("pipelines.zig");
const buffers = @import("buffers.zig");
const pass_mod = @import("pass.zig");
const Pass = pass_mod.Pass;
const MetalAtlas = @import("atlas.zig").MetalAtlas;
const Frame = buffers.Frame;
const Allocator = std.mem.Allocator;
const Id = m.Id;
const Size = a.DeviceSize;
const send = m.send;
const CGSize = extern struct { width: f64, height: f64 };
pub const Context = *buffers.InstanceBufferPool;

/// Owned straight-alpha BGRA8 output. intoBytes transfers the allocation,
/// otherwise deinit releases it. size and asBytes match the assets interface.
pub const BgraImage = struct {
    allocator: Allocator,
    extent: Size,
    bytes: []u8,

    pub fn size(self: BgraImage) Size {
        return self.extent;
    }

    pub fn asBytes(self: BgraImage) []const u8 {
        return self.bytes;
    }

    pub fn pixels(self: BgraImage) []const [4]u8 {
        return std.mem.bytesAsSlice([4]u8, self.bytes);
    }

    pub fn intoBytes(self: *BgraImage) []u8 {
        const bytes = self.bytes;
        self.* = undefined;
        return bytes;
    }

    pub fn deinit(self: *BgraImage) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }

    fn read(allocator: Allocator, texture: Id, is_opaque: bool) !BgraImage {
        const extent = m.textureSize(texture);
        try m.checkSize(extent);
        const stride = extent.width.toUsize() * 4;
        const bytes = try allocator.alloc(u8, stride * extent.height.toUsize());
        send(void, texture, "getBytes:bytesPerRow:fromRegion:mipmapLevel:", .{ bytes.ptr, stride, m.Region.init(.{}, extent), 0 });
        if (!is_opaque) {
            for (std.mem.bytesAsSlice([4]u8, bytes)) |*pixel| color.unpremultiply(pixel);
        }
        return .{ .allocator = allocator, .extent = extent, .bytes = bytes };
    }
};

/// Strings are independent of the renderer and the autorelease pool.
pub const GpuSpecs = struct {
    allocator: Allocator,
    is_software_emulated: bool = false,
    device_name: []const u8,
    driver_name: []const u8 = "Metal",
    driver_info: []const u8,

    pub fn deinit(self: *GpuSpecs) void {
        self.allocator.free(self.device_name);
        self.allocator.free(self.driver_info);
        self.* = undefined;
    }
};

fn configureLayer(layer: Id, device: Id, transparent: bool, display_p3: bool) void {
    send(void, layer, "setDevice:", .{device});
    send(void, layer, "setPixelFormat:", .{@backingInt(m.Format.bgra8)});
    if (display_p3) {
        if (m.CGColorSpaceCreateWithName(m.kCGColorSpaceDisplayP3)) |space| {
            defer m.CFRelease(space);
            send(void, layer, "setColorspace:", .{space});
        } else std.log.warn("Display P3 color space unavailable", .{});
    }
    send(void, layer, "setOpaque:", .{!transparent});
    send(void, layer, "setMaximumDrawableCount:", .{3});
    send(void, layer, "setNeedsDisplayOnBoundsChange:", .{true});
    if (!m.ios) send(void, layer, "setAutoresizingMask:", .{@as(u32, (1 << 1) | (1 << 4))});
}

fn layerSize(size: CGSize) !Size {
    if (!(size.width > 0 and size.width <= m.max_dimension and size.height > 0 and size.height <= m.max_dimension))
        return error.InvalidRenderTargetSize;
    return a.deviceSize(@intFromFloat(@ceil(size.width)), @intFromFloat(@ceil(size.height)));
}

fn releaseTexture(slot: *?Id) void {
    if (slot.*) |texture| m.release(texture);
    slot.* = null;
}

/// All methods run on the renderer thread. Scenes are borrowed, finished
/// scene.Scene values. GPU commands retain everything needed after encoding.
pub const MetalRenderer = struct {
    context: Context,
    device: Id,
    metal_layer: ?Id,
    apple_gpu: bool,
    unified_memory: bool,
    transaction: bool = false,
    is_opaque: bool,
    shows_native_views: bool = false,
    display_p3: bool,
    command_queue: Id,
    states: pipelines.Pipelines,
    render_pass: pass_mod.RenderPass,
    atlas: *MetalAtlas,
    video_cache: Id,
    depth_texture: ?Id = null,
    depth_size: Size = .{},
    headless_target: ?Id = null,
    headless_size: Size = .{},

    /// Creates an unattached CAMetalLayer. The caller manages view attachment.
    pub fn init(context: Context, transparent: bool, display_p3: bool) !MetalRenderer {
        const pool = m.objc_autoreleasePoolPush();
        defer m.objc_autoreleasePoolPop(pool);
        const device = try m.createDevice();
        defer m.release(device);
        const layer_obj = try m.new("CAMetalLayer");
        defer m.release(layer_obj);
        return create(context, device, layer_obj, transparent, display_p3);
    }

    /// Retains a platform view's existing CAMetalLayer.
    pub fn fromLayer(context: Context, borrowed: Id, transparent: bool) !MetalRenderer {
        return open(context, borrowed, transparent, false);
    }

    pub fn initHeadless(context: Context) !MetalRenderer {
        return open(context, null, false, false);
    }

    fn open(context: Context, layer_obj: ?Id, transparent: bool, display_p3: bool) !MetalRenderer {
        const pool = m.objc_autoreleasePoolPush();
        defer m.objc_autoreleasePoolPop(pool);
        const device = try m.createDevice();
        defer m.release(device);
        return create(context, device, layer_obj, transparent, display_p3);
    }

    fn create(context: Context, device: Id, layer_obj: ?Id, transparent: bool, display_p3: bool) !MetalRenderer {
        const apple = m.appleGpu(device);
        var states = try pipelines.Pipelines.init(device);
        errdefer states.deinit();
        var render_pass = try pass_mod.RenderPass.init(!transparent);
        errdefer render_pass.deinit();
        const queue = send(?Id, device, "newCommandQueue", .{}) orelse return error.CommandQueueCreationFailed;
        errdefer m.release(queue);
        const atlas = try MetalAtlas.init(context.allocator, device, m.ios or apple);
        errdefer atlas.deinit();
        var cache: ?Id = null;
        if (m.CVMetalTextureCacheCreate(null, null, device, null, &cache) != 0 or cache == null)
            return error.VideoCacheCreationFailed;
        if (layer_obj) |obj| configureLayer(obj, device, transparent, display_p3);
        return .{
            .device = m.retain(device),
            .metal_layer = if (layer_obj) |obj| m.retain(obj) else null,
            .transaction = if (layer_obj) |obj| send(bool, obj, "presentsWithTransaction", .{}) else false,
            .apple_gpu = apple,
            .unified_memory = m.ios or send(bool, device, "hasUnifiedMemory", .{}),
            .context = context.retain(),
            .command_queue = queue,
            .states = states,
            .render_pass = render_pass,
            .atlas = atlas,
            .is_opaque = !transparent,
            .display_p3 = display_p3,
            .video_cache = cache.?,
        };
    }

    /// Pending command buffers, including uncommitted prepared frames,
    /// independently own their resources.
    pub fn deinit(self: *MetalRenderer) void {
        releaseTexture(&self.depth_texture);
        releaseTexture(&self.headless_target);
        m.CFRelease(self.video_cache);
        self.atlas.deinit();
        self.render_pass.deinit();
        self.states.deinit();
        m.release(self.command_queue);
        if (self.metal_layer) |obj| m.release(obj);
        m.release(self.device);
        self.context.deinit();
        self.* = undefined;
    }

    /// Preserve the address and key-invalidation flag of the shared atlas
    /// across a device replacement. Old completions keep the old tracker.
    /// If setup fails the previous renderer remains owned by the caller.
    pub fn recoverDevice(self: *MetalRenderer) !void {
        var replacement = try open(self.context, self.metal_layer, !self.is_opaque, self.display_p3);
        self.atlas.handleDeviceLost();
        replacement.atlas.state.backend.last_tile = self.atlas.state.backend.last_tile;
        std.mem.swap(@TypeOf(self.atlas.state.backend), &self.atlas.state.backend, &replacement.atlas.state.backend);
        std.mem.swap(*MetalAtlas, &self.atlas, &replacement.atlas);
        replacement.shows_native_views = self.shows_native_views;
        replacement.updateTransparency(!self.is_opaque);
        replacement.setPresentsWithTransaction(self.transaction);
        self.context.reset(2 * 1024 * 1024) catch unreachable;
        self.deinit();
        self.* = replacement;
    }

    pub fn deviceLost(self: *const MetalRenderer) bool {
        return self.atlas.deviceLost();
    }

    /// Borrowed CAMetalLayer, null on a headless renderer.
    pub fn layer(self: *const MetalRenderer) ?Id {
        return self.metal_layer;
    }

    pub const layerPtr = layer;

    /// Borrowed. Call retain on the atlas for an independent strong reference.
    pub fn spriteAtlas(self: *const MetalRenderer) *MetalAtlas {
        return self.atlas;
    }

    pub fn gpuSpecs(self: *const MetalRenderer, allocator: Allocator) !GpuSpecs {
        const pool = m.objc_autoreleasePoolPush();
        defer m.objc_autoreleasePoolPop(pool);
        const name = try allocator.dupe(u8, m.utf8(send(Id, self.device, "name", .{})));
        errdefer allocator.free(name);
        return .{ .allocator = allocator, .device_name = name, .driver_info = try allocator.dupe(u8, try m.osVersion()) };
    }

    pub fn presentsWithTransaction(self: *const MetalRenderer) bool {
        return self.transaction;
    }

    pub fn setPresentsWithTransaction(self: *MetalRenderer, enabled: bool) void {
        self.transaction = enabled;
        if (self.metal_layer) |obj| send(void, obj, "setPresentsWithTransaction:", .{enabled});
    }

    pub fn updateDrawableSize(self: *MetalRenderer, size: Size) void {
        if (self.metal_layer) |obj| {
            const cg_size = CGSize{ .width = @floatFromInt(size.width.value), .height = @floatFromInt(size.height.value) };
            send(void, obj, "setDrawableSize:", .{cg_size});
        }
    }

    pub fn updateTransparency(self: *MetalRenderer, transparent: bool) void {
        self.is_opaque = !transparent;
        if (self.metal_layer) |obj| send(void, obj, "setOpaque:", .{self.is_opaque and !self.shows_native_views});
    }

    fn checkSubmission(self: *MetalRenderer, command: Id, require_completion: bool) !void {
        const phase = buffers.commandPhase(command) catch |err| {
            if (err == error.DeviceLost) self.atlas.markDeviceLost();
            return err;
        };
        if (self.deviceLost()) return error.DeviceLost;
        if (phase == .pending or (require_completion and phase != .completed)) return error.CommandBufferIncomplete;
    }

    /// Wait for earlier presentations before joining a resize transaction.
    pub fn flush(self: *MetalRenderer) !void {
        const pool = m.objc_autoreleasePoolPush();
        defer m.objc_autoreleasePoolPop(pool);
        const command = send(?Id, self.command_queue, "commandBuffer", .{}) orelse return error.CommandBufferCreationFailed;
        send(void, command, "commit", .{});
        send(void, command, "waitUntilCompleted", .{});
        try self.checkSubmission(command, true);
    }

    pub fn draw(self: *MetalRenderer, scene: anytype) !void {
        return self.drawWithDrawable(scene, null);
    }

    /// A pre-acquired CAMetalDrawable is borrowed. Its actual dimensions
    /// take precedence over a layer size that may already have changed.
    pub fn drawWithDrawable(self: *MetalRenderer, scene: anytype, acquired: ?Id) !void {
        const obj = self.metal_layer orelse return error.LayerRequired;
        if (self.deviceLost()) return error.DeviceLost;
        const pool = m.objc_autoreleasePoolPush();
        defer m.objc_autoreleasePoolPop(pool);
        const native_views = scene.native_views.items.len != 0;
        const previous_views = self.shows_native_views;
        if (native_views != previous_views) {
            self.shows_native_views = native_views;
            send(void, obj, "setOpaque:", .{self.is_opaque and !native_views});
        }
        // Until a frame is submitted the existing presentation remains on
        // screen. Keep the layer's compositing mode in sync with that frame.
        errdefer if (native_views != previous_views) {
            self.shows_native_views = previous_views;
            send(void, obj, "setOpaque:", .{self.is_opaque and !previous_views});
        };
        if (self.transaction) try self.flush();
        if (acquired) |drawable| {
            if (send(?Id, drawable, "layer", .{}) != obj) return error.WrongDrawableLayer;
        }
        const drawable = acquired orelse send(?Id, obj, "nextDrawable", .{}) orelse return error.DrawableUnavailable;
        const target = send(Id, drawable, "texture", .{});
        var frame = try self.prepareFrame(scene, target);
        defer frame.deinit();
        if (self.transaction) {
            frame.commit();
            send(void, frame.command, "waitUntilScheduled", .{});
            try self.checkSubmission(frame.command, false);
            send(void, drawable, "present", .{});
        } else {
            send(void, frame.command, "presentDrawable:", .{drawable});
            frame.commit();
        }
    }

    fn cachedTexture(self: *MetalRenderer, size: Size, depth: bool) !Id {
        const slot = if (depth) &self.depth_texture else &self.headless_target;
        const cached_size = if (depth) &self.depth_size else &self.headless_size;
        if (slot.*) |texture| {
            if (cached_size.eql(size)) return texture;
        }
        const fresh = if (depth)
            try m.newTexture(self.device, size, .depth32, .target, if (self.apple_gpu) .memoryless else .private)
        else
            try m.newTexture(self.device, size, .bgra8, .read_target, .private);
        releaseTexture(slot);
        slot.* = fresh;
        cached_size.* = size;
        return fresh;
    }

    /// Encode into a borrowed single-sample BGRA8Unorm Metal render target.
    /// The caller commits exactly once or cancels by calling Frame.deinit.
    pub fn prepareFrame(self: *MetalRenderer, scene: anytype, target: Id) !Frame {
        if (self.deviceLost()) return error.DeviceLost;
        const usage = send(usize, target, "usage", .{});
        if (send(Id, target, "device", .{}) != self.device or
            send(usize, target, "pixelFormat", .{}) != @backingInt(m.Format.bgra8) or
            send(usize, target, "textureType", .{}) != 2 or // MTLTextureType2D
            send(usize, target, "storageMode", .{}) == @backingInt(m.Storage.memoryless) or
            (usage != 0 and usage & @backingInt(m.Usage.target) == 0) or
            send(usize, target, "sampleCount", .{}) != 1) return error.InvalidRenderTarget;
        const size = m.textureSize(target);
        try m.checkSize(size);
        const pool = m.objc_autoreleasePoolPush();
        defer m.objc_autoreleasePoolPop(pool);
        return self.prepareValidatedFrame(scene, target, size);
    }

    fn prepareValidatedFrame(self: *MetalRenderer, scene: anytype, target: Id, size: Size) !Frame {
        var writer = try buffers.Writer.init(self.context, self.device, self.unified_memory);
        defer writer.deinit();
        const bindings = try writer.writeInstances(scene);
        const command = send(?Id, self.command_queue, "commandBuffer", .{}) orelse return error.CommandBufferCreationFailed;
        const depth = try self.cachedTexture(size, true);
        var planes: buffers.Planes = .empty;
        defer buffers.releasePlanes(self.context.allocator, &planes);
        const pass = Pass{
            .allocator = self.context.allocator,
            .atlas = self.atlas,
            .cache = self.video_cache,
            .bindings = &bindings,
            .pipelines = &self.states,
            .planes = &planes,
            .render_pass = &self.render_pass,
        };
        try pass.encode(command, target, depth, size, self.is_opaque, scene);
        return Frame.init(command, &writer, self.atlas, &planes);
    }

    /// Asynchronous, no readback. The caller owns the returned command.
    pub fn renderScene(self: *MetalRenderer, scene: anytype, size: Size) !Frame {
        try m.checkSize(size);
        if (self.deviceLost()) return error.DeviceLost;
        const pool = m.objc_autoreleasePoolPush();
        defer m.objc_autoreleasePoolPop(pool);
        const target = try self.cachedTexture(size, false);
        var frame = try self.prepareValidatedFrame(scene, target, size);
        frame.commit();
        return frame;
    }

    /// Snapshot the layer size without using a drawable or presenting.
    pub fn renderToImage(self: *MetalRenderer, scene: anytype) !BgraImage {
        const obj = self.metal_layer orelse return error.LayerRequired;
        const size = try layerSize(send(CGSize, obj, "drawableSize", .{}));
        return self.renderSceneToImage(scene, size);
    }

    /// Synchronous BGRA8 readback. Managed textures need a blit before the
    /// CPU can observe the writes from this command buffer.
    pub fn renderSceneToImage(self: *MetalRenderer, scene: anytype, size: Size) !BgraImage {
        try m.checkSize(size);
        if (self.deviceLost()) return error.DeviceLost;
        const pool = m.objc_autoreleasePoolPush();
        defer m.objc_autoreleasePoolPop(pool);
        const shared = m.ios or self.apple_gpu;
        const target = try m.newTexture(self.device, size, .bgra8, .read_target, if (shared) .shared else .managed);
        defer m.release(target);
        var frame = try self.prepareValidatedFrame(scene, target, size);
        defer frame.deinit();
        if (!shared) try synchronize(frame.command, target);
        frame.commit();
        try frame.wait();
        // The native-view pass punches transparent holes even on an opaque
        // window. Overlays drawn into those holes still need straight alpha.
        return BgraImage.read(self.context.allocator, target, self.is_opaque and scene.native_views.items.len == 0);
    }
};

pub fn synchronize(command: Id, texture: Id) !void {
    const blit = send(?Id, command, "blitCommandEncoder", .{}) orelse return error.BlitEncoderCreationFailed;
    send(void, blit, "synchronizeResource:", .{texture});
    send(void, blit, "endEncoding", .{});
}

test "Metal target validation includes fractional and non-finite layer sizes" {
    for ([_]i32{ -1, 0, 16385, std.math.maxInt(i32) }) |bad| {
        try std.testing.expectError(error.InvalidRenderTargetSize, m.checkSize(a.deviceSize(bad, 1)));
        try std.testing.expectError(error.InvalidRenderTargetSize, m.checkSize(a.deviceSize(1, bad)));
    }
    try m.checkSize(a.deviceSize(16384, 16384));
    for ([_]f64{ -1, 0, std.math.inf(f64), std.math.nan(f64), 16384.01 }) |bad|
        try std.testing.expectError(error.InvalidRenderTargetSize, layerSize(.{ .width = bad, .height = 1 }));
    try std.testing.expectEqual(a.deviceSize(2, 1), try layerSize(.{ .width = 1.125, .height = 0.5 }));
}
