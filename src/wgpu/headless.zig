const std = @import("std");
const c = @import("api.zig").c;
const context = @import("context.zig");
const Core = @import("core.zig");
const Atlas = @import("atlas.zig").WgpuAtlas;
const Texture = @import("resources.zig").Texture;
const readback = @import("readback.zig");
const p = @import("../platform.zig");
const GpuStats = @import("../platform_types.zig").GpuStats;
const a = @import("../atlas.zig");
const Scene = @import("../scene.zig").Scene;
const Allocator = std.mem.Allocator;
const Self = @This();

core: Core,
atlas: Atlas,
target: ?Texture = null,
profiler: readback.Profiler,

pub fn open(allocator: Allocator, opts: context.Options) !*Self {
    const ctx = try context.WgpuContext.create(allocator, opts);
    defer ctx.release();
    return create(allocator, ctx);
}
pub fn create(allocator: Allocator, ctx: *context.WgpuContext) !*Self {
    return createWithFormat(allocator, ctx, ctx.color_texture_format);
}
pub fn createWithFormat(allocator: Allocator, ctx: *context.WgpuContext, format: c.WGPUTextureFormat) !*Self {
    if (format != c.WGPUTextureFormat_BGRA8Unorm and format != c.WGPUTextureFormat_RGBA8Unorm) return error.UnsupportedSurfaceFormat;
    const self = try allocator.create(Self);
    errdefer allocator.destroy(self);
    var atlas = try Atlas.init(allocator, ctx);
    errdefer atlas.deinit();
    self.* = .{ .core = try Core.init(allocator, ctx, format, false), .atlas = atlas, .profiler = .init(ctx) };
    return self;
}
pub fn deinit(self: *Self) void {
    const allocator = self.core.allocator;
    self.profiler.deinit(allocator, self.core.ctx);
    if (self.target) |*t| t.deinit(self.core.ctx);
    self.atlas.deinit();
    self.core.deinit();
    allocator.destroy(self);
}
/// Borrowed for the lifetime of this renderer.
pub fn platform(self: *Self) p.PlatformHeadlessRenderer {
    return .init(self);
}

const Owner = struct {
    ptr: *Self,
    pub fn deinit(self: *Owner) void {
        self.ptr.deinit();
    }
    pub fn renderSceneToImage(self: *Owner, s: *const Scene, size: a.DeviceSize) !p.BgraImage {
        return self.ptr.renderSceneToImage(s, size);
    }
    pub fn renderScene(self: *Owner, s: *const Scene, size: a.DeviceSize) !void {
        return self.ptr.renderScene(s, size);
    }
    pub fn spriteAtlas(self: *Owner) a.PlatformAtlas {
        return self.ptr.spriteAtlas();
    }
    pub fn takeGpuStats(self: *Owner) !GpuStats {
        return self.ptr.takeGpuStats();
    }
};
/// Transfers ownership to the shared platform handle on success.
pub fn intoPlatform(self: *Self) !p.PlatformHeadlessRenderer {
    return .initOwned(self.core.allocator, Owner{ .ptr = self });
}

fn ensureTarget(self: *Self, size: a.DeviceSize) !void {
    if (size.width.value <= 0 or size.height.value <= 0) return error.InvalidTextureSize;
    const width: u32 = @intCast(size.width.value);
    const height: u32 = @intCast(size.height.value);
    if (self.target) |target| if (target.width == width and target.height == height) return;
    const next = try Texture.init(self.core.ctx, "gpui_capture", width, height, self.core.pipelines.format, c.WGPUTextureUsage_RenderAttachment | c.WGPUTextureUsage_CopySrc);
    if (self.target) |*old| old.deinit(self.core.ctx);
    self.target = next;
}
pub fn renderSceneToImage(self: *Self, s: *const Scene, size: a.DeviceSize) !p.BgraImage {
    try self.ensureTarget(size);
    const t = self.target.?;
    try self.core.render(&self.atlas, s, t.view, t.width, t.height, false, null);
    var image = try readback.image(self.core.allocator, self.core.ctx, t, false);
    errdefer image.deinit();
    try self.core.ctx.check(&self.core.generation);
    return image;
}
pub fn renderScene(self: *Self, s: *const Scene, size: a.DeviceSize) !void {
    try self.ensureTarget(size);
    const t = self.target.?;
    const queries = try self.profiler.reserve(self.core.allocator, self.core.ctx);
    try self.core.render(&self.atlas, s, t.view, t.width, t.height, false, queries);
}
pub fn takeGpuStats(self: *Self) !GpuStats {
    var stats = try self.profiler.take(self.core.allocator, self.core.ctx);
    errdefer stats.deinit(self.core.allocator);
    try self.core.ctx.check(&self.core.generation);
    return stats;
}
pub fn spriteAtlas(self: *Self) a.PlatformAtlas {
    return self.atlas.platform();
}
