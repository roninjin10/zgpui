//! Render-pass setup and instanced draws. Zig rewrite under Apache-2.0 of
//! crates/gpui_renderer_metal/src/metal_renderer.rs at GPUI 8033604e.
const std = @import("std");
const a = @import("../atlas.zig");
const m = @import("native.zig");
const buffers = @import("buffers.zig");
const pipelines = @import("pipelines.zig");
const MetalAtlas = @import("atlas.zig").MetalAtlas;
const Id = m.Id;
const send = m.send;
const Pipeline = pipelines.Pipeline;
const Size = m.Size;
const ClearColor = extern struct { r: f64 = 0, g: f64 = 0, b: f64 = 0, a: f64 };
const Viewport = extern struct { x: f64 = 0, y: f64 = 0, width: f64, height: f64, near: f64, far: f64 };

/// Matches scene.quadDepthScale. The depth step must be an exact power of
/// two, including at the point where successive f32 depths become equal.
pub fn depthScale(count: usize) f32 {
    const last: u32 = @intCast(@min(count, (1 << 24) - 1));
    return 1 / @as(f32, @floatFromInt(std.math.ceilPowerOfTwoAssert(u32, last + 1)));
}

const Range = struct {
    start: usize,
    end: usize,
};

/// Convert path indices to tile indices while assigning all non-quad
/// batches the depth of the next quad. A quad computes its own depth.
pub const Cursor = struct {
    scale: f32,
    quads: usize = 0,
    tiles: usize = 0,

    pub fn advance(self: *Cursor, scene: anytype, batch: anytype) Draw {
        const range = batch.range();
        const depth = @min(@as(f32, @floatFromInt(self.quads + 1)) * self.scale, 1);
        var draw: Draw = .{ .near = depth, .far = depth, .range = .{ .start = range.start, .end = range.end } };
        switch (batch) {
            .quads => {
                draw.near = 0;
                draw.far = 1;
                self.quads += range.len();
            },
            .paths => {
                draw.range.start = self.tiles;
                for (scene.paths.items[range.start..range.end]) |p| self.tiles += p.tileCount();
                draw.range.end = self.tiles;
            },
            else => {},
        }
        return draw;
    }
};

pub const Draw = struct { range: Range, near: f64, far: f64 };

/// A cached scene may contain expired sprites among valid ones, even
/// after a texture slot has been recycled. Preserve baseInstance indices.
pub const SpriteRuns = struct {
    next_index: usize,
    end: usize,

    pub fn next(self: *SpriteRuns, atlas: anytype, sprites: anytype) ?Range {
        while (self.next_index < self.end and !atlas.isTileLive(sprites[self.next_index].tile)) self.next_index += 1;
        if (self.next_index == self.end) return null;
        const start = self.next_index;
        self.next_index += 1;
        while (self.next_index < self.end and atlas.isTileLive(sprites[self.next_index].tile)) self.next_index += 1;
        return .{ .start = start, .end = self.next_index };
    }
};

fn setViewport(encoder: Id, size: Size, near: f64, far: f64) void {
    const v = Viewport{ .width = @floatFromInt(size.width.value), .height = @floatFromInt(size.height.value), .near = near, .far = far };
    send(void, encoder, "setViewport:", .{v});
}

fn newEncoder(command: Id, target: Id, depth: Id, is_opaque: bool) !Id {
    const desc = try m.new("MTLRenderPassDescriptor");
    defer m.release(desc);
    const color = pipelines.colorAttachment(desc);
    send(void, color, "setTexture:", .{target});
    send(void, color, "setStoreAction:", .{1}); // Store
    send(void, color, "setLoadAction:", .{2}); // Clear
    send(void, color, "setClearColor:", .{ClearColor{ .a = if (is_opaque) 1 else 0 }});
    const z = send(Id, desc, "depthAttachment", .{});
    send(void, z, "setTexture:", .{depth});
    send(void, z, "setLoadAction:", .{2});
    send(void, z, "setClearDepth:", .{0.0});
    send(void, z, "setStoreAction:", .{0}); // DontCare, including memoryless textures.
    return send(?Id, command, "renderCommandEncoderWithDescriptor:", .{desc}) orelse error.RenderEncoderCreationFailed;
}

fn vertexBytes(encoder: Id, index: usize, value: anytype) void {
    send(void, encoder, "setVertexBytes:length:atIndex:", .{ &value, @as(usize, @sizeOf(@TypeOf(value))), index });
}

fn strip(encoder: Id, range: Range) void {
    if (range.start == range.end) return;
    send(void, encoder, "drawPrimitives:vertexStart:vertexCount:instanceCount:baseInstance:", .{ 4, 0, 4, range.end - range.start, range.start });
}

fn videoPlane(cache: Id, image: Id, index: usize, format: m.Format) !Id {
    const w = m.CVPixelBufferGetWidthOfPlane(image, index);
    const h = m.CVPixelBufferGetHeightOfPlane(image, index);
    if (w == 0 or h == 0 or w > m.max_dimension or h > m.max_dimension) return error.InvalidSurfacePlane;
    var plane: ?Id = null;
    if (m.CVMetalTextureCacheCreateTextureFromImage(null, cache, image, null, @backingInt(format), w, h, index, &plane) != 0)
        return error.SurfaceTextureCreationFailed;
    return plane orelse error.MissingSurfaceTexture;
}

pub const Pass = struct {
    allocator: std.mem.Allocator,
    pipelines: *const pipelines.Pipelines,
    bindings: *const buffers.Bindings,
    atlas: *MetalAtlas,
    cache: Id,
    planes: *buffers.Planes,

    pub fn encode(self: Pass, command: Id, target: Id, depth: Id, size: Size, is_opaque: bool, scene: anytype) !void {
        const encoder = try newEncoder(command, target, depth, is_opaque);
        defer send(void, encoder, "endEncoding", .{});
        const count: u32 = @intCast(scene.quads.items.len);
        var cursor = Cursor{ .scale = depthScale(count) };
        setViewport(encoder, size, 0, 1);
        vertexBytes(encoder, 0, size);
        vertexBytes(encoder, 1, cursor.scale);

        const b = self.bindings;
        if (count > 0) {
            self.pipelines.bind(encoder, .opaque_quad);
            send(void, encoder, "setDepthStencilState:", .{self.pipelines.depth_write});
            b.quads.vertex(encoder, 2);
            vertexBytes(encoder, 3, count);
            strip(encoder, .{ .start = 0, .end = count });
        }
        send(void, encoder, "setDepthStencilState:", .{self.pipelines.depth_test});
        var batches = scene.batches();
        while (batches.next()) |batch| {
            const draw = cursor.advance(scene, batch);
            const r = draw.range;
            if (r.start == r.end) continue;
            setViewport(encoder, size, draw.near, draw.far);
            switch (batch) {
                .shadows => self.basic(encoder, .shadow, b.shadows, r),
                .quads => self.basic(encoder, .quad, b.quads, r),
                .underlines => self.basic(encoder, .underline, b.underlines, r),
                .paths => {
                    self.pipelines.bind(encoder, .path_tile);
                    b.path_tiles.both(encoder, 2);
                    b.path_curves.fragment(encoder, 3);
                    b.path_paints.both(encoder, 4);
                    strip(encoder, r);
                },
                .monochrome_sprites => |s| self.sprites(encoder, .monochrome_sprite, b.monochrome_sprites, s.texture_id, r, scene.monochrome_sprites.items),
                .polychrome_sprites => |s| self.sprites(encoder, .polychrome_sprite, b.polychrome_sprites, s.texture_id, r, scene.polychrome_sprites.items),
                .subpixel_sprites => return error.UnsupportedSubpixelRendering,
                .surfaces => {
                    self.pipelines.bind(encoder, .surface);
                    b.surfaces.vertex(encoder, 2);
                    for (scene.surfaces.items[r.start..r.end], r.start..) |item, index|
                        try self.surface(encoder, item.image_buffer.ptr, index);
                },
                .native_views => {
                    self.pipelines.bind(encoder, .native_view);
                    b.native_views.vertex(encoder, 2);
                    strip(encoder, r);
                },
            }
        }
    }

    fn basic(self: Pass, encoder: Id, kind: Pipeline, binding: buffers.Binding, r: Range) void {
        self.pipelines.bind(encoder, kind);
        binding.both(encoder, 2);
        strip(encoder, r);
    }

    fn sprites(self: Pass, encoder: Id, kind: Pipeline, binding: buffers.Binding, id: a.AtlasTextureId, r: Range, items: anytype) void {
        const texture = self.atlas.metalTexture(id) orelse return;
        self.pipelines.bind(encoder, kind);
        binding.both(encoder, 2);
        vertexBytes(encoder, 3, m.textureSize(texture));
        send(void, encoder, "setFragmentTexture:atIndex:", .{ texture, 4 });
        var runs = SpriteRuns{ .next_index = r.start, .end = r.end };
        while (runs.next(self.atlas, items)) |run| strip(encoder, run);
    }

    fn surface(self: Pass, encoder: Id, image: Id, index: usize) !void {
        if (m.CVPixelBufferGetPixelFormatType(image) != m.full_range_420) return error.UnsupportedSurfacePixelFormat;
        try self.planes.ensureUnusedCapacity(self.allocator, 2);
        const y = try videoPlane(self.cache, image, 0, .r8);
        self.planes.appendAssumeCapacity(y);
        const chroma = try videoPlane(self.cache, image, 1, .rg8);
        self.planes.appendAssumeCapacity(chroma);
        const luma_texture = m.CVMetalTextureGetTexture(y) orelse return error.MissingSurfaceTexture;
        const chroma_texture = m.CVMetalTextureGetTexture(chroma) orelse return error.MissingSurfaceTexture;
        vertexBytes(encoder, 3, a.deviceSize(@intCast(m.CVPixelBufferGetWidth(image)), @intCast(m.CVPixelBufferGetHeight(image))));
        send(void, encoder, "setFragmentTexture:atIndex:", .{ luma_texture, 4 });
        send(void, encoder, "setFragmentTexture:atIndex:", .{ chroma_texture, 5 });
        strip(encoder, .{ .start = index, .end = index + 1 });
    }
};
