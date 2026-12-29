//! wasm32 browser host. Only scalar handles, UTF-8 text, and fixed-width
//! words cross into JS. All GPUI layouts and draw decisions remain in Zig.
const std = @import("std");
const api = @import("api.zig");
const c = api.c;
const context = @import("context.zig");
const Renderer = @import("renderer.zig");
const atlas = @import("../atlas.zig");
const Scene = @import("../scene.zig").Scene;
const p = @import("../platform.zig");

extern "env" fn zgpuTransient() u32;
extern "env" fn zgpuClaim(canvas: u32, handles: *[5]u32) u32;
extern "env" fn zgpuStatus(device: c.WGPUDevice, text: [*]u8, capacity: u32) i32;
extern "env" fn zgpuInfo(adapter: c.WGPUAdapter, text: [*]u8, capacity: u32) u32;
extern "env" fn zgpuLimits(device: c.WGPUDevice, limits: *[6]u32) void;
extern "env" fn zgpuFormat(surface: c.WGPUSurface) u32;
extern "env" fn zgpuBuffer(device: c.WGPUDevice, usage: u32, size: u32) c.WGPUBuffer;
extern "env" fn zgpuTexture(device: c.WGPUDevice, usage: u32, width: u32, height: u32, format: u32) c.WGPUTexture;
extern "env" fn zgpuView(texture: c.WGPUTexture, format: u32) c.WGPUTextureView;
extern "env" fn zgpuSampler(device: c.WGPUDevice, mag: u32, min: u32) c.WGPUSampler;
extern "env" fn zgpuShader(device: c.WGPUDevice, code: [*c]const u8, len: usize) c.WGPUShaderModule;
extern "env" fn zgpuLayout(device: c.WGPUDevice, entries: [*]const [5]u32, len: usize) c.WGPUBindGroupLayout;
extern "env" fn zgpuGroup(device: c.WGPUDevice, layout: c.WGPUBindGroupLayout, entries: [*]const [5]u32, len: usize) c.WGPUBindGroup;
extern "env" fn zgpuPipelineLayout(device: c.WGPUDevice, layouts: [*c]const c.WGPUBindGroupLayout, count: usize) c.WGPUPipelineLayout;
extern "env" fn zgpuPipeline(device: c.WGPUDevice, layout: c.WGPUPipelineLayout, shader: c.WGPUShaderModule, vs: [*c]const u8, vs_len: usize, fs: [*c]const u8, fs_len: usize, format: u32, write_mask: u32, src: u32, dst: u32, alpha_src: u32, alpha_dst: u32, depth_write: u32) c.WGPURenderPipeline;
extern "env" fn zgpuPass(encoder: c.WGPUCommandEncoder, view: c.WGPUTextureView, depth: c.WGPUTextureView, r: f64, g: f64, b: f64, a: f64) c.WGPURenderPassEncoder;
extern "env" fn zgpuWriteTexture(queue: c.WGPUQueue, texture: c.WGPUTexture, x: u32, y: u32, data: ?*const anyopaque, len: usize, pitch: u32, width: u32, height: u32) void;
extern "env" fn zgpuConfigure(surface: c.WGPUSurface, device: c.WGPUDevice, format: u32, alpha: u32, width: u32, height: u32) void;
extern "env" fn zgpuAcquire(surface: c.WGPUSurface) c.WGPUTexture;

fn buffer(device: c.WGPUDevice, d: [*c]const c.WGPUBufferDescriptor) callconv(.c) c.WGPUBuffer {
    return zgpuBuffer(device, @intCast(d.*.usage), @intCast(d.*.size));
}
fn texture(device: c.WGPUDevice, d: [*c]const c.WGPUTextureDescriptor) callconv(.c) c.WGPUTexture {
    return zgpuTexture(device, @intCast(d.*.usage), d.*.size.width, d.*.size.height, d.*.format);
}
fn view(t: c.WGPUTexture, d: [*c]const c.WGPUTextureViewDescriptor) callconv(.c) c.WGPUTextureView {
    return zgpuView(t, if (d != null) d.*.format else 0);
}
fn sampler(device: c.WGPUDevice, d: [*c]const c.WGPUSamplerDescriptor) callconv(.c) c.WGPUSampler {
    return zgpuSampler(device, d.*.magFilter, d.*.minFilter);
}
fn shader(device: c.WGPUDevice, d: [*c]const c.WGPUShaderModuleDescriptor) callconv(.c) c.WGPUShaderModule {
    const wgsl: *const c.WGPUShaderSourceWGSL = @ptrCast(@alignCast(d.*.nextInChain));
    return zgpuShader(device, wgsl.code.data, wgsl.code.length);
}
fn layout(device: c.WGPUDevice, d: [*c]const c.WGPUBindGroupLayoutDescriptor) callconv(.c) c.WGPUBindGroupLayout {
    var entries: [4][5]u32 = undefined;
    for (d.*.entries[0..d.*.entryCount], 0..) |e, i| {
        entries[i] = .{ e.binding, @intCast(e.visibility), e.buffer.type, e.sampler.type, e.texture.sampleType };
    }
    return zgpuLayout(device, &entries, d.*.entryCount);
}
fn group(device: c.WGPUDevice, d: [*c]const c.WGPUBindGroupDescriptor) callconv(.c) c.WGPUBindGroup {
    var entries: [4][5]u32 = undefined;
    for (d.*.entries[0..d.*.entryCount], 0..) |e, i| {
        entries[i] = if (e.buffer != null)
            .{ e.binding, @intCast(@intFromPtr(e.buffer)), @intCast(e.offset), @intCast(e.size), 0 }
        else
            .{ e.binding, 0, 0, 0, @intCast(if (e.sampler != null) @intFromPtr(e.sampler) else @intFromPtr(e.textureView)) };
    }
    return zgpuGroup(device, d.*.layout, &entries, d.*.entryCount);
}
fn pipelineLayout(device: c.WGPUDevice, d: [*c]const c.WGPUPipelineLayoutDescriptor) callconv(.c) c.WGPUPipelineLayout {
    return zgpuPipelineLayout(device, d.*.bindGroupLayouts, d.*.bindGroupLayoutCount);
}
fn pipeline(device: c.WGPUDevice, d: [*c]const c.WGPURenderPipelineDescriptor) callconv(.c) c.WGPURenderPipeline {
    const vertex = d.*.vertex;
    const frag = d.*.fragment.*;
    const target = frag.targets[0];
    const blend = if (target.blend != null) target.blend.* else c.WGPUBlendState{};
    return zgpuPipeline(device, d.*.layout, vertex.module, vertex.entryPoint.data, vertex.entryPoint.length, frag.entryPoint.data, frag.entryPoint.length, target.format, @intCast(target.writeMask), blend.color.srcFactor, blend.color.dstFactor, blend.alpha.srcFactor, blend.alpha.dstFactor, d.*.depthStencil.*.depthWriteEnabled);
}
fn pass(encoder: c.WGPUCommandEncoder, d: [*c]const c.WGPURenderPassDescriptor) callconv(.c) c.WGPURenderPassEncoder {
    const attachment = d.*.colorAttachments[0];
    const clear = attachment.clearValue;
    return zgpuPass(encoder, attachment.view, d.*.depthStencilAttachment.*.view, clear.r, clear.g, clear.b, clear.a);
}
fn writeTexture(queue: c.WGPUQueue, dest: [*c]const c.WGPUTexelCopyTextureInfo, data: ?*const anyopaque, len: usize, stride: [*c]const c.WGPUTexelCopyBufferLayout, extent: [*c]const c.WGPUExtent3D) callconv(.c) void {
    zgpuWriteTexture(queue, dest.*.texture, dest.*.origin.x, dest.*.origin.y, data, len, stride.*.bytesPerRow, extent.*.width, extent.*.height);
}
fn limits(device: c.WGPUDevice, out: [*c]c.WGPULimits) callconv(.c) c.WGPUStatus {
    var fields: [6]u32 = undefined;
    zgpuLimits(device, &fields);
    out.* = .{ .maxTextureDimension2D = fields[0], .maxStorageBuffersPerShaderStage = fields[1], .minUniformBufferOffsetAlignment = fields[2], .minStorageBufferOffsetAlignment = fields[3], .maxStorageBufferBindingSize = fields[4], .maxBufferSize = fields[5] };
    return c.WGPUStatus_Success;
}
// Synchronous, allocation-free adapter queries. The caller copies the strings
// before returning to the single-threaded WebAssembly host.
var name_buffer: [512]u8 = undefined;
fn info(adapter: c.WGPUAdapter, out: [*c]c.WGPUAdapterInfo) callconv(.c) c.WGPUStatus {
    const len = zgpuInfo(adapter, &name_buffer, name_buffer.len);
    out.* = .{ .device = api.string(name_buffer[0..len]), .description = api.string("Browser WebGPU"), .backendType = c.WGPUBackendType_WebGPU };
    return c.WGPUStatus_Success;
}
fn freeInfo(_: c.WGPUAdapterInfo) callconv(.c) void {}
var formats = [_]u32{0};
var modes = [_]u32{c.WGPUPresentMode_Fifo};
var alphas = [_]u32{ c.WGPUCompositeAlphaMode_Opaque, c.WGPUCompositeAlphaMode_Premultiplied };
fn caps(surface: c.WGPUSurface, _: c.WGPUAdapter, out: [*c]c.WGPUSurfaceCapabilities) callconv(.c) c.WGPUStatus {
    formats[0] = zgpuFormat(surface);
    out.* = .{ .usages = c.WGPUTextureUsage_RenderAttachment, .formats = &formats, .formatCount = 1, .presentModes = &modes, .presentModeCount = 1, .alphaModes = &alphas, .alphaModeCount = 2 };
    return c.WGPUStatus_Success;
}
fn freeCaps(_: c.WGPUSurfaceCapabilities) callconv(.c) void {}
fn configure(surface: c.WGPUSurface, d: [*c]const c.WGPUSurfaceConfiguration) callconv(.c) void {
    zgpuConfigure(surface, d.*.device, d.*.format, d.*.alphaMode, d.*.width, d.*.height);
}
fn acquire(surface: c.WGPUSurface, out: [*c]c.WGPUSurfaceTexture) callconv(.c) void {
    const t = zgpuAcquire(surface);
    out.* = .{ .texture = t, .status = if (t != null) c.WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal else c.WGPUSurfaceGetCurrentTextureStatus_Error };
}

fn dispatch() api.Api {
    var result = api.Api.linked();
    result.deviceCreateBuffer = &buffer;
    result.deviceCreateTexture = &texture;
    result.textureCreateView = &view;
    result.deviceCreateSampler = &sampler;
    result.deviceCreateShaderModule = &shader;
    result.deviceCreateBindGroupLayout = &layout;
    result.deviceCreateBindGroup = &group;
    result.deviceCreatePipelineLayout = &pipelineLayout;
    result.deviceCreateRenderPipeline = &pipeline;
    result.commandEncoderBeginRenderPass = &pass;
    result.queueWriteTexture = &writeTexture;
    result.deviceGetLimits = &limits;
    result.adapterGetInfo = &info;
    result.adapterInfoFreeMembers = &freeInfo;
    result.surfaceGetCapabilities = &caps;
    result.surfaceCapabilitiesFreeMembers = &freeCaps;
    result.surfaceConfigure = &configure;
    result.surfaceGetCurrentTexture = &acquire;
    return result;
}

pub fn prepare(canvas_id: u32) !context.PreparedWebGraphics {
    if (!api.is_wasm) return error.WebAssemblyRequired;
    var handles: [5]u32 = undefined;
    if (zgpuClaim(canvas_id, &handles) == 0) return error.WebGpuNotPrepared;
    return .{ .api = comptime dispatch(), .transient_attachments = zgpuTransient() != 0, .instance = @ptrFromInt(handles[0]), .adapter = @ptrFromInt(handles[1]), .device = @ptrFromInt(handles[2]), .queue = @ptrFromInt(handles[3]), .surface = @ptrFromInt(handles[4]) };
}

pub const WebRenderer = struct {
    renderer: *Renderer,
    pub fn init(allocator: std.mem.Allocator, canvas_id: u32, device_size: atlas.DeviceSize) !WebRenderer {
        const prepared = try prepare(canvas_id);
        const g = &prepared.api;
        const ctx = context.WgpuContext.fromWeb(allocator, prepared) catch |err| {
            g.surfaceRelease(prepared.surface);
            g.queueRelease(prepared.queue);
            g.deviceRelease(prepared.device);
            g.adapterRelease(prepared.adapter);
            g.instanceRelease(prepared.instance);
            return err;
        };
        defer ctx.release();
        errdefer g.surfaceRelease(prepared.surface);
        const renderer = try Renderer.create(allocator, ctx, prepared.surface, .{ .size = device_size });
        return .{ .renderer = renderer };
    }
    pub fn deinit(self: *WebRenderer) void {
        self.renderer.deinit();
        self.* = undefined;
    }
    fn check(self: *WebRenderer) void {
        if (!api.is_wasm or self.renderer.core == null) return;
        const ctx = self.renderer.core.?.ctx;
        var text: [2048]u8 = undefined;
        const len = zgpuStatus(ctx.device, &text, text.len);
        if (len < 0) ctx.errors.markLost("Browser graphics device lost") else if (len > 0) ctx.errors.record(text[0..@intCast(len)]);
    }
    pub fn draw(self: *WebRenderer, s: *const Scene) !void {
        self.check();
        if (!try self.renderer.draw(s)) return if (self.renderer.deviceLost()) error.DeviceLost else error.WebGpuFrameSkipped;
    }
    pub fn resize(self: *WebRenderer, size: atlas.DeviceSize) !void {
        try self.renderer.updateDrawableSize(size);
    }
    pub fn spriteAtlas(self: *WebRenderer) atlas.PlatformAtlas {
        return self.renderer.spriteAtlas();
    }
    pub fn gpuSpecs(self: *WebRenderer) !?p.GpuSpecs {
        return self.renderer.gpuSpecs();
    }
    pub fn supportsDualSourceBlending(self: *WebRenderer) bool {
        return self.renderer.supportsDualSourceBlending();
    }
    pub fn deviceLost(self: *WebRenderer) bool {
        self.check();
        return self.renderer.deviceLost();
    }
};
