//! Pipeline and bind-group layouts for both GPUI instance transports.
const std = @import("std");
const api = @import("api.zig");
const c = api.c;
const Context = @import("context.zig").WgpuContext;
const resources = @import("resources.zig");

const base = @embedFile("shaders.wgsl");
const storage = base ++ @embedFile("shaders_storage.wgsl");
const texture = base ++ @embedFile("shaders_webgl.wgsl");
const dual = "enable dual_source_blending;\n";
const subpixel = @embedFile("shaders_subpixel.wgsl");

pub fn shaderSource(texture_instances: bool, dual_source: bool) []const u8 {
    return if (texture_instances)
        if (dual_source) dual ++ texture ++ subpixel else texture
    else if (dual_source) dual ++ storage ++ subpixel else storage;
}

pub const depth_format = c.WGPUTextureFormat_Depth32Float;
pub const Kind = enum { quad, opaque_quad, shadow, path_tile, underline, mono_sprite, subpixel_sprite, poly_sprite, surface };
pub const Globals = extern struct {
    viewport_size: [2]f32,
    path_paint_base: u32,
    path_curve_base: u32,
    depth_scale: f32,
    quad_count: u32,
    premultiplied_alpha: u32,
    pad: u32 = 0,
};
pub const GammaParams = extern struct {
    gamma_ratios: [4]f32,
    grayscale_enhanced_contrast: f32,
    subpixel_enhanced_contrast: f32,
    is_bgr: u32 = 0,
    pad: u32 = 0,

    fn option(comptime key: [:0]const u8, default: f32) f32 {
        if (@import("builtin").link_libc and !api.is_wasm) {
            const text = std.c.getenv(key) orelse return default;
            const value = std.fmt.parseFloat(f32, std.mem.span(text)) catch return default;
            if (std.math.isFinite(value)) return value;
        }
        return default;
    }
    pub fn init() GammaParams {
        const gamma = std.math.clamp(option("GPUI_FONTS_GAMMA", 1.8), 1, 2.2);
        return .{
            .gamma_ratios = @import("../text_system/platform.zig").getGammaCorrectionRatios(gamma),
            .grayscale_enhanced_contrast = @max(option("GPUI_FONTS_GRAYSCALE_ENHANCED_CONTRAST", 1), 0),
            .subpixel_enhanced_contrast = @max(option("GPUI_FONTS_SUBPIXEL_ENHANCED_CONTRAST", 0.5), 0),
        };
    }
};

const vertex_fragment = c.WGPUShaderStage_Vertex | c.WGPUShaderStage_Fragment;
fn uniform(binding: u32) c.WGPUBindGroupLayoutEntry {
    return .{ .binding = binding, .visibility = vertex_fragment, .buffer = .{ .type = c.WGPUBufferBindingType_Uniform } };
}
fn instance(binding: u32) c.WGPUBindGroupLayoutEntry {
    return .{ .binding = binding, .visibility = vertex_fragment, .buffer = .{ .type = c.WGPUBufferBindingType_ReadOnlyStorage } };
}
fn sampled(binding: u32, integer: bool) c.WGPUBindGroupLayoutEntry {
    return .{ .binding = binding, .visibility = vertex_fragment, .texture = .{
        .sampleType = if (integer) c.WGPUTextureSampleType_Uint else c.WGPUTextureSampleType_Float,
        .viewDimension = c.WGPUTextureViewDimension_2D,
    } };
}
fn sampler(binding: u32) c.WGPUBindGroupLayoutEntry {
    return .{ .binding = binding, .visibility = c.WGPUShaderStage_Fragment, .sampler = .{ .type = c.WGPUSamplerBindingType_Filtering } };
}
fn layout(ctx: *Context, entries: []const c.WGPUBindGroupLayoutEntry) !c.WGPUBindGroupLayout {
    return ctx.api.deviceCreateBindGroupLayout(ctx.device, &.{ .entryCount = entries.len, .entries = entries.ptr }) orelse error.LayoutCreationFailed;
}
pub fn group(ctx: *Context, bgl: c.WGPUBindGroupLayout, entries: []const c.WGPUBindGroupEntry) !c.WGPUBindGroup {
    var generation = ctx.errors.currentGeneration();
    const handle = ctx.api.deviceCreateBindGroup(ctx.device, &.{ .layout = bgl, .entryCount = entries.len, .entries = entries.ptr }) orelse return error.BindGroupCreationFailed;
    errdefer ctx.api.bindGroupRelease(handle);
    try ctx.check(&generation);
    return handle;
}

fn module(ctx: *Context, dual_source: bool) !c.WGPUShaderModule {
    var source = c.WGPUShaderSourceWGSL{ .chain = .{ .sType = c.WGPUSType_ShaderSourceWGSL }, .code = api.string(shaderSource(ctx.texture_instances, dual_source)) };
    return ctx.api.deviceCreateShaderModule(ctx.device, &.{ .nextInChain = &source.chain, .label = api.string(if (dual_source) "gpui_subpixel_shaders" else "gpui_shaders") }) orelse error.ShaderCreationFailed;
}

pub const Pipelines = struct {
    pipelines: [9]c.WGPURenderPipeline = @splat(null),
    globals: c.WGPUBindGroupLayout = null,
    instances: c.WGPUBindGroupLayout = null,
    paths: c.WGPUBindGroupLayout = null,
    sprites: c.WGPUBindGroupLayout = null,
    surfaces: c.WGPUBindGroupLayout = null,
    atlas_sampler: c.WGPUSampler = null,
    globals_buffer: c.WGPUBuffer = null,
    globals_group: c.WGPUBindGroup = null,
    gamma_offset: u64 = 0,
    format: c.WGPUTextureFormat,
    premultiplied_alpha: bool,

    pub fn init(ctx: *Context, format: c.WGPUTextureFormat, premultiplied_alpha: bool) !Pipelines {
        var generation = ctx.errors.currentGeneration();
        var self = Pipelines{ .format = format, .premultiplied_alpha = premultiplied_alpha };
        errdefer self.deinit(ctx);
        const g = &ctx.api;
        self.globals = try layout(ctx, &.{ uniform(0), uniform(1) });
        self.instances = try layout(ctx, &.{if (ctx.texture_instances) sampled(0, true) else instance(0)});
        self.paths = if (ctx.texture_instances) try layout(ctx, &.{sampled(0, true)}) else try layout(ctx, &.{ instance(0), instance(1), instance(2) });
        self.sprites = try layout(ctx, &.{ sampled(0, false), sampler(1) });
        self.surfaces = try layout(ctx, &.{ uniform(0), sampled(1, false), sampled(2, false), sampler(3) });
        self.atlas_sampler = g.deviceCreateSampler(ctx.device, &.{
            .label = api.string("atlas_sampler"),
            .minFilter = c.WGPUFilterMode_Linear,
            .magFilter = c.WGPUFilterMode_Linear,
            .mipmapFilter = c.WGPUMipmapFilterMode_Nearest,
            .addressModeU = c.WGPUAddressMode_ClampToEdge,
            .addressModeV = c.WGPUAddressMode_ClampToEdge,
            .addressModeW = c.WGPUAddressMode_ClampToEdge,
            .maxAnisotropy = 1,
            .lodMaxClamp = 32,
        }) orelse return error.SamplerCreationFailed;
        self.gamma_offset = std.mem.alignForward(u64, @sizeOf(Globals), @max(1, ctx.limits.minUniformBufferOffsetAlignment));
        self.globals_buffer = try resources.buffer(ctx, "gpui_globals", self.gamma_offset + @sizeOf(GammaParams), c.WGPUBufferUsage_Uniform | c.WGPUBufferUsage_CopyDst);
        self.globals_group = try group(ctx, self.globals, &.{
            .{ .binding = 0, .buffer = self.globals_buffer, .size = @sizeOf(Globals) },
            .{ .binding = 1, .buffer = self.globals_buffer, .size = @sizeOf(GammaParams), .offset = self.gamma_offset },
        });
        const shader = try module(ctx, false);
        defer g.shaderModuleRelease(shader);
        try ctx.check(&generation);
        const dual_shader = if (ctx.dual_source) try module(ctx, true) else null;
        defer if (dual_shader != null) g.shaderModuleRelease(dual_shader);
        try ctx.check(&generation);
        inline for (comptime std.meta.tags(Kind)) |kind| {
            if (kind != .subpixel_sprite or ctx.dual_source) {
                self.pipelines[@backingInt(kind)] = try self.makePipeline(ctx, kind, if (kind == .subpixel_sprite) dual_shader else shader);
                try ctx.check(&generation);
            }
        }
        return self;
    }

    pub fn deinit(self: *Pipelines, ctx: *Context) void {
        const g = &ctx.api;
        for (self.pipelines) |pipeline| if (pipeline != null) g.renderPipelineRelease(pipeline);
        if (self.globals_group != null) g.bindGroupRelease(self.globals_group);
        if (self.globals_buffer != null) g.bufferRelease(self.globals_buffer);
        if (self.atlas_sampler != null) g.samplerRelease(self.atlas_sampler);
        for ([_]c.WGPUBindGroupLayout{ self.globals, self.instances, self.paths, self.sprites, self.surfaces }) |bgl| if (bgl != null) g.bindGroupLayoutRelease(bgl);
        self.* = undefined;
    }
    pub fn get(self: *const Pipelines, kind: Kind) c.WGPURenderPipeline {
        return self.pipelines[@backingInt(kind)] orelse self.pipelines[@backingInt(Kind.mono_sprite)];
    }

    fn makePipeline(self: *const Pipelines, ctx: *Context, comptime kind: Kind, shader: c.WGPUShaderModule) !c.WGPURenderPipeline {
        const sprite = kind == .mono_sprite or kind == .poly_sprite or kind == .subpixel_sprite;
        const opaque_quad = kind == .opaque_quad;
        const sub = kind == .subpixel_sprite;
        const data = switch (kind) {
            .path_tile => self.paths,
            .surface => self.surfaces,
            else => self.instances,
        };
        const layouts = [_]c.WGPUBindGroupLayout{ self.globals, data, self.sprites };
        const g = &ctx.api;
        const pipeline_layout = g.deviceCreatePipelineLayout(ctx.device, &.{ .bindGroupLayoutCount = if (sprite) 3 else 2, .bindGroupLayouts = &layouts }) orelse return error.PipelineLayoutCreationFailed;
        defer g.pipelineLayoutRelease(pipeline_layout);
        const blend = c.WGPUBlendState{
            .color = .{ .operation = c.WGPUBlendOperation_Add, .srcFactor = if (sub) c.WGPUBlendFactor_Src1 else if (kind == .poly_sprite or self.premultiplied_alpha) c.WGPUBlendFactor_One else c.WGPUBlendFactor_SrcAlpha, .dstFactor = if (sub) c.WGPUBlendFactor_OneMinusSrc1 else c.WGPUBlendFactor_OneMinusSrcAlpha },
            .alpha = .{ .operation = c.WGPUBlendOperation_Add, .srcFactor = c.WGPUBlendFactor_One, .dstFactor = c.WGPUBlendFactor_OneMinusSrcAlpha },
        };
        const target = c.WGPUColorTargetState{ .format = self.format, .blend = if (opaque_quad) null else &blend, .writeMask = if (sub) 7 else c.WGPUColorWriteMask_All };
        const depth = c.WGPUDepthStencilState{ .format = depth_format, .depthWriteEnabled = @intFromBool(opaque_quad), .depthCompare = c.WGPUCompareFunction_Greater, .stencilReadMask = std.math.maxInt(u32), .stencilWriteMask = std.math.maxInt(u32) };
        const fragment = c.WGPUFragmentState{ .module = shader, .entryPoint = api.string("fs_" ++ @tagName(kind)), .targetCount = 1, .targets = &target };
        return g.deviceCreateRenderPipeline(ctx.device, &.{
            .label = api.string(@tagName(kind)),
            .layout = pipeline_layout,
            .vertex = .{ .module = shader, .entryPoint = api.string(if (sub) "vs_mono_sprite" else "vs_" ++ @tagName(kind)) },
            .primitive = .{ .topology = c.WGPUPrimitiveTopology_TriangleStrip, .frontFace = c.WGPUFrontFace_CCW, .cullMode = c.WGPUCullMode_None },
            .depthStencil = &depth,
            .fragment = &fragment,
            .multisample = .{ .count = 1, .mask = std.math.maxInt(u32) },
        }) orelse error.PipelineCreationFailed;
    }
};
