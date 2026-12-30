const std = @import("std");
const api = @import("api.zig");
const c = api.c;
const scene = @import("../scene.zig");
const a = @import("../atlas.zig");
const Atlas = @import("atlas.zig").WgpuAtlas;
const Context = @import("context.zig").WgpuContext;
const pipes = @import("pipelines.zig");
const instances = @import("instances.zig");
const Texture = @import("resources.zig").Texture;
const readback = @import("readback.zig");

const CachedGroup = struct { group: c.WGPUBindGroup, generation: u64 };
const Core = @This();

allocator: std.mem.Allocator,
ctx: *Context,
pipelines: pipes.Pipelines,
depth: ?Texture = null,
groups: std.AutoHashMapUnmanaged(a.AtlasTextureId, CachedGroup) = .empty,
data: instances.Instances = .{},
gamma: pipes.GammaParams,
generation: u64,

pub fn init(allocator: std.mem.Allocator, ctx: *Context, format: c.WGPUTextureFormat, premultiplied: bool) !Core {
    const pipelines = try pipes.Pipelines.init(ctx, format, premultiplied);
    var self = Core{ .allocator = allocator, .ctx = ctx.retain(), .pipelines = pipelines, .gamma = .init(), .generation = ctx.errors.currentGeneration() };
    errdefer self.deinit();
    self.writeGamma(&self.pipelines);
    try ctx.check(&self.generation);
    return self;
}
pub fn deinit(self: *Core) void {
    self.clearGroups();
    self.groups.deinit(self.allocator);
    self.data.deinit(self.ctx);
    if (self.depth) |*d| d.deinit(self.ctx);
    self.pipelines.deinit(self.ctx);
    self.ctx.release();
    self.* = undefined;
}
pub fn setSubpixelLayout(self: *Core, is_bgr: bool) void {
    self.gamma.is_bgr = @intFromBool(is_bgr);
    self.writeGamma(&self.pipelines);
}
fn writeGamma(self: *Core, pipelines: *const pipes.Pipelines) void {
    self.ctx.api.queueWriteBuffer(self.ctx.queue, pipelines.globals_buffer, pipelines.gamma_offset, &self.gamma, @sizeOf(pipes.GammaParams));
}

/// Keep the current pipelines and bind groups live until both the new
/// pipelines and the corresponding surface configuration have succeeded.
pub fn prepareRebuild(self: *Core, format: c.WGPUTextureFormat, premultiplied: bool) !?pipes.Pipelines {
    if (self.pipelines.premultiplied_alpha == premultiplied and self.pipelines.format == format) return null;
    var p = try pipes.Pipelines.init(self.ctx, format, premultiplied);
    errdefer p.deinit(self.ctx);
    var generation = self.ctx.errors.currentGeneration();
    self.writeGamma(&p);
    try self.ctx.check(&generation);
    return p;
}
pub fn installPipelines(self: *Core, p: pipes.Pipelines) void {
    self.clearGroups();
    self.pipelines.deinit(self.ctx);
    self.pipelines = p;
}

fn clearGroups(self: *Core) void {
    var iter = self.groups.valueIterator();
    while (iter.next()) |item| self.ctx.api.bindGroupRelease(item.group);
    self.groups.clearRetainingCapacity();
}

fn prepareSprites(self: *Core, s: *const scene.Scene, atlas: *Atlas) !void {
    if (atlas.takeDroppedTextures()) {
        self.clearGroups();
        atlas.scheduleReclaimPoll();
    }
    var it = s.batches();
    while (it.next()) |batch| {
        const id = switch (batch) {
            .monochrome_sprites, .subpixel_sprites, .polychrome_sprites => |b| b.texture_id,
            else => continue,
        };
        const info = atlas.getTextureInfo(id) orelse continue;
        if (self.groups.get(id)) |cached| {
            if (cached.generation == info.generation) continue;
            _ = self.groups.remove(id);
            self.ctx.api.bindGroupRelease(cached.group);
        }
        const group = try pipes.group(self.ctx, self.pipelines.sprites, &.{
            .{ .binding = 0, .textureView = info.view }, .{ .binding = 1, .sampler = self.pipelines.atlas_sampler },
        });
        errdefer self.ctx.api.bindGroupRelease(group);
        try self.groups.put(self.allocator, id, .{ .group = group, .generation = info.generation });
    }
}

fn ensureDepth(self: *Core, width: u32, height: u32) !void {
    if (self.depth) |t| if (t.width == width and t.height == height) return;
    const usage = c.WGPUTextureUsage_RenderAttachment | if (self.ctx.supportsTransientAttachments()) c.WGPUTextureUsage_TransientAttachment else 0;
    const depth = try Texture.init(self.ctx, "gpui_depth", width, height, pipes.depth_format, usage);
    if (self.depth) |*d| d.deinit(self.ctx);
    self.depth = depth;
}

fn draw(self: *Core, pass: c.WGPURenderPassEncoder, kind: pipes.Kind, b: instances.Binding, range: scene.Range, sprite: c.WGPUBindGroup) void {
    if (range.len() == 0) return;
    const g = &self.ctx.api;
    g.renderPassEncoderSetPipeline(pass, self.pipelines.get(kind));
    g.renderPassEncoderSetBindGroup(pass, 1, b.group, 0, null);
    if (sprite != null) g.renderPassEncoderSetBindGroup(pass, 2, sprite, 0, null);
    g.renderPassEncoderDraw(pass, 4, @intCast(range.len()), 0, b.first + @as(u32, @intCast(range.start)));
}

fn sprites(self: *Core, pass: c.WGPURenderPassEncoder, kind: pipes.Kind, b: instances.Binding, batch: scene.SpriteBatch, atlas: *Atlas, items: anytype) void {
    const cached = self.groups.get(batch.texture_id) orelse return;
    // A cached scene may outlast a page, or a single tile in a live page.
    // Split around stale references so they never sample a replacement tile.
    var start = batch.range.start;
    for (items[start..batch.range.end], start..) |item, i| {
        if (atlas.isTileLive(item.tile)) continue;
        self.draw(pass, kind, b, .{ .start = start, .end = i }, cached.group);
        start = i + 1;
    }
    self.draw(pass, kind, b, .{ .start = start, .end = batch.range.end }, cached.group);
}

pub fn render(self: *Core, atlas: *Atlas, s: *const scene.Scene, view: c.WGPUTextureView, width: u32, height: u32, transparent: bool, queries: ?readback.Queries) !void {
    const ctx = self.ctx;
    const g = &ctx.api;
    try ctx.check(&self.generation);
    atlas.beforeFrame();
    var frame = try self.data.write(self.allocator, ctx, &self.pipelines, s);
    defer frame.deinit(ctx);
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    const scale = scene.quadDepthScale(s.quads.items.len);
    const globals = pipes.Globals{ .viewport_size = .{ w, h }, .path_paint_base = frame.get(.paints).first, .path_curve_base = frame.get(.curves).first, .depth_scale = scale, .quad_count = @intCast(s.quads.items.len), .premultiplied_alpha = @intFromBool(self.pipelines.premultiplied_alpha) };
    g.queueWriteBuffer(ctx.queue, self.pipelines.globals_buffer, 0, &globals, @sizeOf(pipes.Globals));
    try self.prepareSprites(s, atlas);
    try self.ensureDepth(width, height);
    try ctx.check(&self.generation);
    const encoder = g.deviceCreateCommandEncoder(ctx.device, null) orelse return error.CommandCreationFailed;
    defer g.commandEncoderRelease(encoder);
    const color = c.WGPURenderPassColorAttachment{ .view = view, .depthSlice = std.math.maxInt(u32), .loadOp = c.WGPULoadOp_Clear, .storeOp = c.WGPUStoreOp_Store, .clearValue = .{ .a = if (transparent) 0 else 1 } };
    const depth = c.WGPURenderPassDepthStencilAttachment{ .view = self.depth.?.view, .depthLoadOp = c.WGPULoadOp_Clear, .depthStoreOp = c.WGPUStoreOp_Discard, .depthClearValue = 0 };
    const writes = if (queries) |q| q.writes() else null;
    const pass = g.commandEncoderBeginRenderPass(encoder, &.{
        .label = api.string("gpui_main"),
        .colorAttachmentCount = 1,
        .colorAttachments = &color,
        .depthStencilAttachment = &depth,
        .timestampWrites = if (writes) |*ts| ts else null,
    }) orelse return error.RenderPassCreationFailed;
    defer g.renderPassEncoderRelease(pass);
    if (queries) |q| q.begin(ctx, pass);
    g.renderPassEncoderSetBindGroup(pass, 0, self.pipelines.globals_group, 0, null);
    self.draw(pass, .opaque_quad, frame.get(.quads), .{ .start = 0, .end = s.quads.items.len }, null);
    var quad_cursor: u32 = 0;
    var tile_cursor: usize = 0;
    var it = s.batches();
    while (it.next()) |batch| {
        const z = scene.quadDepth(quad_cursor, scale);
        g.renderPassEncoderSetViewport(pass, 0, 0, w, h, if (batch == .quads) 0 else z, if (batch == .quads) 1 else z);
        switch (batch) {
            .quads => |r| {
                quad_cursor += @intCast(r.len());
                self.draw(pass, .quad, frame.get(.quads), r, null);
            },
            .shadows => |r| self.draw(pass, .shadow, frame.get(.shadows), r, null),
            .paths => |r| {
                const start = tile_cursor;
                for (s.paths.items[r.start..r.end]) |item| tile_cursor += item.tileCount();
                self.draw(pass, .path_tile, frame.get(.tiles), .{ .start = start, .end = tile_cursor }, null);
            },
            .underlines => |r| self.draw(pass, .underline, frame.get(.underlines), r, null),
            .monochrome_sprites => |b| self.sprites(pass, .mono_sprite, frame.get(.mono), b, atlas, s.monochrome_sprites.items),
            .subpixel_sprites => |b| self.sprites(pass, .subpixel_sprite, frame.get(.subpixel), b, atlas, s.subpixel_sprites.items),
            .polychrome_sprites => |b| self.sprites(pass, .poly_sprite, frame.get(.poly), b, atlas, s.polychrome_sprites.items),
            // The platform composites native windows and video surfaces.
            .surfaces, .native_views => {},
        }
    }
    if (queries) |q| q.end(ctx, pass);
    g.renderPassEncoderEnd(pass);
    try readback.submit(ctx, encoder);
    try ctx.check(&self.generation);
    if (queries) |q| q.commit();
}
