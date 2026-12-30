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

/// Reusable MTLRenderPassDescriptor with fixed load/store actions.
/// Texture attachments are detached immediately after creating the encoder
/// so drawables and transient offscreen targets are never retained past encoding.
pub const RenderPass = struct {
    descriptor: Id,
    color: Id,
    depth: Id,
    is_opaque: bool,

    pub fn init(is_opaque: bool) !RenderPass {
        const desc = try m.new("MTLRenderPassDescriptor");
        errdefer m.release(desc);
        const color = pipelines.colorAttachment(desc);
        send(void, color, "setStoreAction:", .{1}); // Store
        send(void, color, "setLoadAction:", .{2}); // Clear
        send(void, color, "setClearColor:", .{ClearColor{ .a = if (is_opaque) 1 else 0 }});
        const z = send(Id, desc, "depthAttachment", .{});
        send(void, z, "setLoadAction:", .{2});
        send(void, z, "setClearDepth:", .{0.0});
        send(void, z, "setStoreAction:", .{0}); // DontCare, including memoryless textures.
        return .{ .descriptor = desc, .color = color, .depth = z, .is_opaque = is_opaque };
    }

    pub fn deinit(self: *RenderPass) void {
        m.release(self.descriptor);
        self.* = undefined;
    }

    fn newEncoder(self: *RenderPass, command: Id, target: Id, depth: Id, is_opaque: bool) !Id {
        if (self.is_opaque != is_opaque) {
            send(void, self.color, "setClearColor:", .{ClearColor{ .a = if (is_opaque) 1 else 0 }});
            self.is_opaque = is_opaque;
        }
        send(void, self.color, "setTexture:", .{target});
        defer send(void, self.color, "setTexture:", .{null});
        send(void, self.depth, "setTexture:", .{depth});
        defer send(void, self.depth, "setTexture:", .{null});
        return send(?Id, command, "renderCommandEncoderWithDescriptor:", .{self.descriptor}) orelse error.RenderEncoderCreationFailed;
    }
};

const EncoderState = struct {
    encoder: Id,
    pipelines: *const pipelines.Pipelines,
    size: Size,
    near: f64 = 0,
    far: f64 = 1,
    pipeline: ?Pipeline = null,
    vertex2: ?buffers.Binding = null,
    fragment2: ?buffers.Binding = null,
    sprite_size: ?Size = null,
    fragment_tex4: ?Id = null,

    inline fn bindPipeline(self: *EncoderState, kind: Pipeline) void {
        if (self.pipeline == kind) return;
        self.pipelines.bind(self.encoder, kind);
        self.pipeline = kind;
    }

    inline fn setViewportIfNeeded(self: *EncoderState, near: f64, far: f64) void {
        if (self.near == near and self.far == far) return;
        setViewport(self.encoder, self.size, near, far);
        self.near = near;
        self.far = far;
    }

    inline fn bindVertex2(self: *EncoderState, binding: buffers.Binding) void {
        if (self.vertex2) |current| {
            if (current.eql(binding)) return;
        }
        binding.vertex(self.encoder, 2);
        self.vertex2 = binding;
    }

    inline fn bindFragment2(self: *EncoderState, binding: buffers.Binding) void {
        if (self.fragment2) |current| {
            if (current.eql(binding)) return;
        }
        binding.fragment(self.encoder, 2);
        self.fragment2 = binding;
    }

    inline fn bindBoth2(self: *EncoderState, binding: buffers.Binding) void {
        self.bindVertex2(binding);
        self.bindFragment2(binding);
    }
};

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
    render_pass: *RenderPass,

    pub fn encode(self: Pass, command: Id, target: Id, depth: Id, size: Size, is_opaque: bool, scene: anytype) !void {
        const encoder = try self.render_pass.newEncoder(command, target, depth, is_opaque);
        defer send(void, encoder, "endEncoding", .{});
        const count: u32 = @intCast(scene.quads.items.len);
        var cursor = Cursor{ .scale = depthScale(count) };
        setViewport(encoder, size, 0, 1);
        vertexBytes(encoder, 0, size);
        vertexBytes(encoder, 1, cursor.scale);

        var state = EncoderState{ .encoder = encoder, .pipelines = self.pipelines, .size = size };
        const b = self.bindings;
        if (count > 0) {
            state.bindPipeline(.opaque_quad);
            send(void, encoder, "setDepthStencilState:", .{self.pipelines.depth_write});
            state.bindVertex2(b.quads);
            vertexBytes(encoder, 3, count);
            strip(encoder, .{ .start = 0, .end = count });
        }
        send(void, encoder, "setDepthStencilState:", .{self.pipelines.depth_test});
        var batches = scene.batches();
        while (batches.next()) |batch| {
            const draw = cursor.advance(scene, batch);
            const r = draw.range;
            if (r.start == r.end) continue;
            state.setViewportIfNeeded(draw.near, draw.far);
            switch (batch) {
                .shadows => self.basic(&state, .shadow, b.shadows, r),
                .quads => self.basic(&state, .quad, b.quads, r),
                .underlines => self.basic(&state, .underline, b.underlines, r),
                .paths => {
                    state.bindPipeline(.path_tile);
                    state.bindBoth2(b.path_tiles);
                    b.path_curves.fragment(encoder, 3);
                    b.path_paints.both(encoder, 4);
                    strip(encoder, r);
                },
                .monochrome_sprites => |s| self.sprites(&state, .monochrome_sprite, b.monochrome_sprites, s.texture_id, r, scene.monochrome_sprites.items),
                .polychrome_sprites => |s| self.sprites(&state, .polychrome_sprite, b.polychrome_sprites, s.texture_id, r, scene.polychrome_sprites.items),
                .subpixel_sprites => return error.UnsupportedSubpixelRendering,
                .surfaces => {
                    state.bindPipeline(.surface);
                    state.bindVertex2(b.surfaces);
                    state.sprite_size = null;
                    state.fragment_tex4 = null;
                    for (scene.surfaces.items[r.start..r.end], r.start..) |item, index|
                        try self.surface(encoder, item.image_buffer.ptr, index);
                },
                .native_views => {
                    state.bindPipeline(.native_view);
                    state.bindVertex2(b.native_views);
                    strip(encoder, r);
                },
            }
        }
    }

    fn basic(_: Pass, state: *EncoderState, kind: Pipeline, binding: buffers.Binding, r: Range) void {
        state.bindPipeline(kind);
        state.bindBoth2(binding);
        strip(state.encoder, r);
    }

    fn sprites(self: Pass, state: *EncoderState, kind: Pipeline, binding: buffers.Binding, id: a.AtlasTextureId, r: Range, items: anytype) void {
        const page = self.atlas.texturePage(id) orelse return;
        state.bindPipeline(kind);
        state.bindBoth2(binding);
        const tex_size = page.info.size;
        if (state.sprite_size == null or !state.sprite_size.?.eql(tex_size)) {
            vertexBytes(state.encoder, 3, tex_size);
            state.sprite_size = tex_size;
        }
        if (state.fragment_tex4 != page.handle) {
            send(void, state.encoder, "setFragmentTexture:atIndex:", .{ page.handle, 4 });
            state.fragment_tex4 = page.handle;
        }
        const layout = &page.layout;
        var i = r.start;
        while (i < r.end) {
            while (i < r.end and !layout.accepts(items[i].tile)) i += 1;
            if (i == r.end) break;
            const run_start = i;
            i += 1;
            while (i < r.end and layout.accepts(items[i].tile)) i += 1;
            strip(state.encoder, .{ .start = run_start, .end = i });
        }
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
