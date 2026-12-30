const std = @import("std");
const api = @import("api.zig");
const c = api.c;
const Context = @import("context.zig").WgpuContext;

/// A view owns a separate reference. Release it before dropping its texture.
pub const Texture = struct {
    texture: c.WGPUTexture,
    view: c.WGPUTextureView,
    width: u32,
    height: u32,
    format: c.WGPUTextureFormat,

    pub fn init(ctx: *Context, label: []const u8, width: u32, height: u32, format: c.WGPUTextureFormat, usage: c.WGPUTextureUsage) !Texture {
        if (width == 0 or height == 0 or @max(width, height) > ctx.limits.maxTextureDimension2D) return error.InvalidTextureSize;
        // A non-null WebGPU handle can still represent an error object. Do
        // not install it in the atlas or persistent render target caches.
        var generation = ctx.errors.currentGeneration();
        const texture = ctx.api.deviceCreateTexture(ctx.device, &.{
            .label = api.string(label),
            .usage = usage,
            .dimension = c.WGPUTextureDimension_2D,
            .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
            .format = format,
            .mipLevelCount = 1,
            .sampleCount = 1,
        }) orelse return error.TextureCreationFailed;
        errdefer ctx.api.textureRelease(texture);
        try ctx.check(&generation);
        const view = ctx.api.textureCreateView(texture, null) orelse return error.TextureViewCreationFailed;
        errdefer ctx.api.textureViewRelease(view);
        try ctx.check(&generation);
        return .{ .texture = texture, .view = view, .width = width, .height = height, .format = format };
    }
    pub fn deinit(self: *Texture, ctx: *Context) void {
        ctx.api.textureViewRelease(self.view);
        ctx.api.textureRelease(self.texture);
        self.* = undefined;
    }
    pub fn write(self: Texture, ctx: *Context, x: u32, y: u32, width: u32, height: u32, pitch: u32, bytes: []const u8) void {
        ctx.api.queueWriteTexture(ctx.queue, &.{
            .texture = self.texture,
            .origin = .{ .x = x, .y = y },
            .aspect = c.WGPUTextureAspect_All,
        }, bytes.ptr, bytes.len, &.{ .bytesPerRow = pitch, .rowsPerImage = height }, &.{ .width = width, .height = height, .depthOrArrayLayers = 1 });
    }
};

pub fn buffer(ctx: *Context, label: []const u8, size: u64, usage: c.WGPUBufferUsage) !c.WGPUBuffer {
    if (size == 0 or size > ctx.limits.maxBufferSize) return error.InvalidBufferSize;
    var generation = ctx.errors.currentGeneration();
    const handle = ctx.api.deviceCreateBuffer(ctx.device, &.{ .label = api.string(label), .size = size, .usage = usage }) orelse return error.BufferCreationFailed;
    errdefer ctx.api.bufferRelease(handle);
    try ctx.check(&generation);
    return handle;
}
