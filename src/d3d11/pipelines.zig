//! D3D11 shader state and scene uploads. Zig rewrite under Apache-2.0 of
//! crates/gpui_renderer_d3d11/src/directx_renderer.rs, GPUI 8033604e.
const std = @import("std");
const n = @import("native.zig");
const devices = @import("devices.zig");
const shaders = @import("shaders.zig");
const s = @import("../scene.zig");
const path = @import("../path.zig");
const Module = shaders.Module;
const Devices = devices.DirectXDevices;
const Obj = *n.Object;
const Allocator = std.mem.Allocator;
const max_buffer_bytes = 256 * 1024 * 1024;

/// Text preferences supplied by the window backend, or fixed for captures.
pub const FontRenderingParams = struct {
    gamma_ratios: [4]f32,
    grayscale_enhanced_contrast: f32,
    subpixel_enhanced_contrast: f32,
    is_bgr: bool,

    pub fn headless() FontRenderingParams {
        return .{
            .gamma_ratios = @import("../text_system/platform.zig").getGammaCorrectionRatios(1.8),
            .grayscale_enhanced_contrast = 1,
            .subpixel_enhanced_contrast = 0.5,
            .is_bgr = false,
        };
    }
};

const GlobalParams = extern struct {
    gamma_ratios: [4]f32,
    viewport_size: [2]f32,
    grayscale_enhanced_contrast: f32,
    subpixel_enhanced_contrast: f32,
    is_bgr: u32,
    depth_scale: f32,
    pad: [2]u32 = @splat(0),
};
const BatchParams = extern struct { start_index: u32, pad: [3]u32 = @splat(0) };

const Stream = enum {
    shadows,
    quads,
    path_tiles,
    path_curves,
    path_paints,
    underlines,
    monochrome_sprites,
    subpixel_sprites,
    polychrome_sprites,

    fn Type(comptime self: Stream) type {
        return switch (self) {
            .shadows => s.Shadow,
            .quads => s.Quad,
            .path_tiles => path.PathTile,
            .path_curves => path.PathCurve,
            .path_paints => s.PathPaint,
            .underlines => s.Underline,
            .monochrome_sprites => s.MonochromeSprite,
            .subpixel_sprites => s.SubpixelSprite,
            .polychrome_sprites => s.PolychromeSprite,
        };
    }

    fn initial(self: Stream) usize {
        return switch (self) {
            .shadows, .underlines => 4,
            .quads, .path_tiles, .path_paints => 64,
            .path_curves => 256,
            .monochrome_sprites, .subpixel_sprites => 512,
            .polychrome_sprites => 16,
        };
    }

    fn instances(module: Module) Stream {
        return switch (module) {
            .shadow => .shadows,
            .quad, .opaque_quad => .quads,
            .path_tile => .path_tiles,
            .underline => .underlines,
            .monochrome_sprite => .monochrome_sprites,
            .subpixel_sprite => .subpixel_sprites,
            .polychrome_sprite => .polychrome_sprites,
        };
    }
};
const streams = std.enums.values(Stream);

comptime {
    if (@sizeOf(GlobalParams) != 48 or @offsetOf(GlobalParams, "is_bgr") != 32 or
        @offsetOf(GlobalParams, "depth_scale") != 36 or @sizeOf(BatchParams) != 16)
        @compileError("shaders.hlsl constant buffer mismatch");
    // scene/paint.zig and path/curve.zig additionally verify field offsets.
    for (streams, .{ 112, 160, 56, 40, 112, 64, 112, 112, 96 }) |kind, stride| {
        if (@sizeOf(kind.Type()) != stride) @compileError("shaders.hlsl stride mismatch: " ++ @tagName(kind));
    }
}

fn capacityFor(stride: usize, length: usize) !usize {
    if (stride == 0 or length > max_buffer_bytes / stride) return error.SceneTooLarge;
    return @min(std.math.ceilPowerOfTwoAssert(usize, @max(1, length)), max_buffer_bytes / stride);
}

fn createBuffer(device: *n.Device, desc: n.BufferDesc) !Obj {
    var out: ?Obj = null;
    return n.created(device.v.create_buffer(device, &desc, null, &out), &out);
}

fn update(context: *n.Context, buffer: Obj, bytes: []const u8) !void {
    if (bytes.len == 0) return;
    var mapped: n.Mapped = undefined;
    try n.check(context.v.map(context, buffer, 0, 4, 0, &mapped)); // WRITE_DISCARD
    defer context.v.unmap(context, buffer, 0);
    @memcpy(mapped.data[0..bytes.len], bytes);
}

const StructuredBuffer = struct {
    buffer: Obj,
    view: Obj,
    capacity: usize,
    written: usize = 0,

    fn init(device: *n.Device, stride: usize, capacity: usize) !StructuredBuffer {
        if (capacity == 0 or stride == 0 or capacity > max_buffer_bytes / stride) return error.SceneTooLarge;
        const buffer = try createBuffer(device, .{
            .byte_width = @intCast(capacity * stride),
            .bind = .shader_resource,
            .misc = 0x40, // BUFFER_STRUCTURED
            .stride = @intCast(stride),
        });
        errdefer buffer.release();
        return .{ .buffer = buffer, .view = try n.view(device, buffer, .shader_resource), .capacity = capacity };
    }

    fn deinit(self: StructuredBuffer) void {
        self.view.release();
        self.buffer.release();
    }

    fn write(self: *StructuredBuffer, d: Devices, comptime T: type, data: []const T) !void {
        if (data.len > self.capacity) {
            const size = @sizeOf(T);
            const replacement = try init(d.device, size, try capacityFor(size, data.len));
            self.deinit();
            self.* = replacement;
        }
        try update(d.device_context, self.buffer, std.mem.sliceAsBytes(data));
        self.written = data.len;
    }
};

fn targetBlend(module: Module) n.TargetBlend {
    return switch (module) {
        .polychrome_sprite => .{ .src = .one },
        .opaque_quad => .{ .enable = 0, .src = .one, .dest = .zero, .dest_alpha = .zero },
        // SRC1 carries RGB coverage. Preserve the target's existing alpha.
        .subpixel_sprite => .{ .src = .src1_color, .dest = .inv_src1_color, .dest_alpha = .zero, .write_mask = 7 },
        else => .{},
    };
}

const Program = struct {
    vertex: Obj,
    fragment: Obj,
    blend: Obj,

    fn init(device: *n.Device, library: shaders.Library, module: Module) !Program {
        const vs = library.shaderBytes(module, .vertex);
        const ps = library.shaderBytes(module, .fragment);
        var vertex: ?Obj = null;
        const v = try n.created(device.v.create_vertex_shader(device, vs.ptr, vs.len, null, &vertex), &vertex);
        errdefer v.release();
        var fragment: ?Obj = null;
        const f = try n.created(device.v.create_pixel_shader(device, ps.ptr, ps.len, null, &fragment), &fragment);
        errdefer f.release();
        var desc: n.BlendDesc = .{};
        desc.targets[0] = targetBlend(module);
        var blend: ?Obj = null;
        return .{ .vertex = v, .fragment = f, .blend = try n.created(device.v.create_blend_state(device, &desc, &blend), &blend) };
    }

    fn deinit(self: Program) void {
        self.vertex.release();
        self.fragment.release();
        self.blend.release();
    }
};

fn depthState(device: *n.Device, write: bool) !Obj {
    var out: ?Obj = null;
    return n.created(device.v.create_depth_stencil_state(device, &.{ .write = @intFromBool(write) }, &out), &out);
}

const GlobalState = struct {
    globals: Obj,
    batch: Obj,
    sampler: Obj,
    rasterizer: Obj,
    depth_test: Obj,
    depth_write: Obj,

    fn init(device: *n.Device) !GlobalState {
        const globals = try createBuffer(device, .{ .bind = .constant, .byte_width = @sizeOf(GlobalParams) });
        errdefer globals.release();
        const batch = try createBuffer(device, .{ .bind = .constant, .byte_width = @sizeOf(BatchParams) });
        errdefer batch.release();
        var sampler: ?Obj = null;
        const linear = try n.created(device.v.create_sampler_state(device, &.{}, &sampler), &sampler);
        errdefer linear.release();
        var rasterizer: ?Obj = null;
        const raster = try n.created(device.v.create_rasterizer_state(device, &.{}, &rasterizer), &rasterizer);
        errdefer raster.release();
        const depth = try depthState(device, false);
        errdefer depth.release();
        return .{
            .globals = globals,
            .batch = batch,
            .sampler = linear,
            .rasterizer = raster,
            .depth_test = depth,
            .depth_write = try depthState(device, true),
        };
    }

    fn deinit(self: GlobalState) void {
        inline for (@typeInfo(GlobalState).@"struct".field_names) |field| @field(self, field).release();
    }
};

/// Scratch space is retained between frames. appendTo rebases both the
/// paint index and the start of each tile's range of curves.
pub const Paths = struct {
    paints: std.ArrayList(s.PathPaint) = .empty,
    curves: std.ArrayList(path.PathCurve) = .empty,
    tiles: std.ArrayList(path.PathTile) = .empty,

    pub fn deinit(self: *Paths, allocator: Allocator) void {
        self.paints.deinit(allocator);
        self.curves.deinit(allocator);
        self.tiles.deinit(allocator);
    }

    pub fn pack(self: *Paths, allocator: Allocator, paths: []const s.PaintedPath) !void {
        self.paints.clearRetainingCapacity();
        self.curves.clearRetainingCapacity();
        self.tiles.clearRetainingCapacity();
        _ = try capacityFor(@sizeOf(s.PathPaint), paths.len);
        try self.paints.ensureTotalCapacity(allocator, paths.len);
        for (paths) |paint| {
            const source = &paint.shared.tiles;
            _ = try capacityFor(@sizeOf(path.PathCurve), self.curves.items.len +| source.curves().len);
            _ = try capacityFor(@sizeOf(path.PathTile), self.tiles.items.len +| paint.tileCount());
            try paint.appendTo(allocator, &self.paints, &self.curves, &self.tiles);
        }
    }
};

pub const Pipelines = struct {
    allocator: Allocator,
    globals: GlobalState,
    programs: [shaders.modules.len]Program,
    buffers: [streams.len]StructuredBuffer,
    paths: Paths = .{},

    pub fn init(allocator: Allocator, device: *n.Device, library: shaders.Library) !Pipelines {
        var state = Pipelines{
            .allocator = allocator,
            .globals = try .init(device),
            .programs = undefined,
            .buffers = undefined,
        };
        errdefer state.globals.deinit();
        var programs: usize = 0;
        errdefer for (state.programs[0..programs]) |p| p.deinit();
        for (shaders.modules) |module| {
            state.programs[programs] = try Program.init(device, library, module);
            programs += 1;
        }
        var buffers: usize = 0;
        errdefer for (state.buffers[0..buffers]) |buffer| buffer.deinit();
        inline for (streams) |kind| {
            state.buffers[buffers] = try StructuredBuffer.init(device, @sizeOf(kind.Type()), kind.initial());
            buffers += 1;
        }
        return state;
    }

    pub fn deinit(self: *Pipelines) void {
        for (self.buffers) |buffer| buffer.deinit();
        for (self.programs) |program| program.deinit();
        self.globals.deinit();
        self.paths.deinit(self.allocator);
        self.* = undefined;
    }

    fn bufferFor(self: *Pipelines, kind: Stream) *StructuredBuffer {
        return &self.buffers[@backingInt(kind)];
    }

    /// Rebind every frame. The immediate context is shared between renderers,
    /// and dropping any renderer clears all of its pipeline state.
    pub fn prepare(self: *Pipelines, d: Devices, scene: *const s.Scene, font: FontRenderingParams, viewport: n.Viewport, scale: f32) !void {
        const ctx = d.device_context;
        const params: GlobalParams = .{
            .gamma_ratios = font.gamma_ratios,
            .viewport_size = .{ viewport.width, viewport.height },
            .grayscale_enhanced_contrast = font.grayscale_enhanced_contrast,
            .subpixel_enhanced_contrast = font.subpixel_enhanced_contrast,
            .is_bgr = @intFromBool(font.is_bgr),
            .depth_scale = scale,
        };
        try update(ctx, self.globals.globals, std.mem.asBytes(&params));
        ctx.v.rs_set_state(ctx, self.globals.rasterizer);
        ctx.v.vs_set_constant_buffers(ctx, 0, 2, &.{ self.globals.globals, self.globals.batch });
        ctx.v.ps_set_constant_buffers(ctx, 0, 1, &.{self.globals.globals});
        try self.paths.pack(self.allocator, scene.paths.items);
        inline for (streams) |kind| {
            const data = switch (kind) {
                .path_tiles => self.paths.tiles.items,
                .path_curves => self.paths.curves.items,
                .path_paints => self.paths.paints.items,
                else => @field(scene, @tagName(kind)).items,
            };
            try self.bufferFor(kind).write(d, kind.Type(), data);
        }
        if (self.paths.tiles.items.len != 0) {
            n.bindResources(ctx, 2, &.{ self.bufferFor(.path_curves).view, self.bufferFor(.path_paints).view });
        }
    }

    /// Draw a contiguous range. The opaque shader walks the shared quad
    /// buffer backwards, writing depth only for solid unshaped rectangles.
    pub fn draw(self: *Pipelines, ctx: *n.Context, module: Module, range: s.Range, texture: ?Obj) !void {
        const instances = self.bufferFor(.instances(module));
        if (range.end > instances.written or range.start > range.end) return error.InvalidInstanceRange;
        if (range.len() == 0) return;
        const reverse = module == .opaque_quad;
        const batch = BatchParams{ .start_index = @intCast(if (reverse) range.end - 1 else range.start) };
        try update(ctx, self.globals.batch, std.mem.asBytes(&batch));
        const program = self.programs[@backingInt(module)];
        n.bindResources(ctx, 1, &.{instances.view});
        ctx.v.ia_set_primitive_topology(ctx, 5); // TRIANGLESTRIP
        ctx.v.vs_set_shader(ctx, program.vertex, null, 0);
        ctx.v.ps_set_shader(ctx, program.fragment, null, 0);
        ctx.v.om_set_blend_state(ctx, program.blend, null, 0xffffffff);
        ctx.v.om_set_depth_stencil_state(ctx, if (reverse) self.globals.depth_write else self.globals.depth_test, 0);
        if (texture) |view| {
            ctx.v.ps_set_samplers(ctx, 0, 1, &.{self.globals.sampler});
            n.bindResources(ctx, 0, &.{view});
        }
        ctx.v.draw_instanced(ctx, 4, @intCast(range.len()), 0, 0);
        if (texture != null) n.bindResources(ctx, 0, &.{null});
    }
};

test "d3d11 capped structured buffer growth, overflow and pipeline blending" {
    const t = std.testing;
    inline for (streams) |kind| {
        const stride = @sizeOf(kind.Type());
        const maximum = max_buffer_bytes / stride;
        try t.expectEqual(maximum, try capacityFor(stride, maximum));
        try t.expectError(error.SceneTooLarge, capacityFor(stride, maximum + 1));
        try t.expectError(error.SceneTooLarge, capacityFor(stride, std.math.maxInt(usize)));
        try t.expectEqual(1024, try capacityFor(stride, 513));
    }
    try t.expectEqual(Stream.quads, Stream.instances(.opaque_quad));
    try t.expectEqual(0, targetBlend(.opaque_quad).enable);
    try t.expectEqual(7, targetBlend(.subpixel_sprite).write_mask);
    try t.expectEqual(n.Blend.src1_color, targetBlend(.subpixel_sprite).src);
    try t.expectEqual(n.Blend.inv_src_alpha, targetBlend(.path_tile).dest_alpha);
    try t.expectEqual(@as(f32, 0.5), FontRenderingParams.headless().subpixel_enhanced_contrast);
}

// Drive the real COM call sites on non-Windows hosts. Each creation call
// returns a reference to the same counting IUnknown. Any skipped release
// or extra release becomes observable, including partial construction.
const FaultDevice = struct {
    const VTable = @typeInfo(@FieldType(n.Device, "v")).pointer.child;
    const Raw = *anyopaque;
    const Out = *?Obj;
    device: n.Device,
    child: n.Object,
    refs: u32 = 0,
    calls: usize = 0,
    fail_at: usize = std.math.maxInt(usize),
    last_buffer: ?n.BufferDesc = null,

    fn init(table: *VTable) FaultDevice {
        table.* = undefined;
        table.create_buffer = createBufferForTest;
        table.create_shader_resource_view = createView;
        table.create_vertex_shader = createShader;
        table.create_pixel_shader = createShader;
        table.create_sampler_state = State(n.SamplerDesc).create;
        table.create_blend_state = State(n.BlendDesc).create;
        table.create_depth_stencil_state = State(n.DepthDesc).create;
        table.create_rasterizer_state = State(n.RasterizerDesc).create;
        return .{
            .device = .{ .v = table },
            .child = .{ .v = &.{ .base = .{ .release = release, .add_ref = undefined, .query_interface = undefined } } },
        };
    }

    fn create(ptr: Raw, out: Out) n.Hr {
        const self = fromDevice(ptr);
        defer self.calls += 1;
        if (self.calls == self.fail_at) return @bitCast(@as(u32, 0x8007000e));
        self.refs += 1;
        out.* = &self.child;
        return 0;
    }

    fn fromDevice(ptr: Raw) *FaultDevice {
        const device: *n.Device = @ptrCast(@alignCast(ptr));
        return @alignCast(@fieldParentPtr("device", device));
    }

    fn release(ptr: Raw) callconv(n.cc) u32 {
        const child: Obj = @ptrCast(@alignCast(ptr));
        const self: *FaultDevice = @alignCast(@fieldParentPtr("child", child));
        self.refs -= 1;
        return self.refs;
    }

    fn State(comptime T: type) type {
        return struct {
            fn create(ptr: Raw, _: *const T, out: Out) callconv(n.cc) n.Hr {
                return FaultDevice.create(ptr, out);
            }
        };
    }

    fn createShader(ptr: Raw, _: [*]const u8, _: usize, _: ?Obj, out: Out) callconv(n.cc) n.Hr {
        return create(ptr, out);
    }
    fn createView(ptr: Raw, _: Obj, _: ?*const anyopaque, out: Out) callconv(n.cc) n.Hr {
        return create(ptr, out);
    }
    fn createBufferForTest(ptr: Raw, desc: *const n.BufferDesc, _: ?*const anyopaque, out: Out) callconv(n.cc) n.Hr {
        fromDevice(ptr).last_buffer = desc.*;
        return create(ptr, out);
    }
};

test "d3d11 every failed pipeline creation releases all preceding COM references" {
    const t = std.testing;
    var library = try shaders.Library.fromBytecode(t.allocator, @splat("DXBCfixture"));
    defer library.deinit();
    var table: FaultDevice.VTable = undefined;
    var counter = FaultDevice.init(&table);
    var pipelines = try Pipelines.init(t.allocator, &counter.device, library);
    const count = counter.calls;
    try t.expectEqual(6 + 3 * shaders.modules.len + 2 * streams.len, count);
    pipelines.deinit();
    try t.expectEqual(0, counter.refs);
    for (0..count) |fail_at| {
        counter.calls = 0;
        counter.fail_at = fail_at;
        try t.expectError(error.OutOfMemory, Pipelines.init(t.allocator, &counter.device, library));
        try t.expectEqual(fail_at + 1, counter.calls);
        try t.expectEqual(0, counter.refs);
    }
}

test "d3d11 failed structured view growth leaves old buffer intact, maps only on success" {
    const t = std.testing;
    const Context = struct {
        var data: [160 * 128]u8 = undefined;
        var maps: usize = 0;
        var unmaps: usize = 0;

        fn map(_: *anyopaque, _: Obj, subresource: u32, mode: u32, flags: u32, out: *n.Mapped) callconv(n.cc) n.Hr {
            std.debug.assert(subresource == 0 and mode == 4 and flags == 0);
            maps += 1;
            if (maps == 1) return @bitCast(@as(u32, 0x887a0005));
            out.* = .{ .data = &data, .row_pitch = data.len, .depth_pitch = data.len };
            return 0;
        }
        fn unmap(_: *anyopaque, _: Obj, _: u32) callconv(n.cc) void {
            unmaps += 1;
        }
    };
    var table: FaultDevice.VTable = undefined;
    var counter = FaultDevice.init(&table);
    var ctx_table: @typeInfo(@FieldType(n.Context, "v")).pointer.child = undefined;
    ctx_table.map = Context.map;
    ctx_table.unmap = Context.unmap;
    var context = n.Context{ .v = &ctx_table };
    const devices_for_test = Devices{
        .device = &counter.device,
        .device_context = &context,
        .feature_level = .d3d11_0,
        .adapter = undefined,
        .dxgi_factory = undefined,
    };
    var buffer = try StructuredBuffer.init(&counter.device, @sizeOf(s.Quad), 64);
    defer buffer.deinit();
    var quads: [65]s.Quad = @splat(.{});
    quads[64].order = 42;
    counter.fail_at = counter.calls + 1;
    try t.expectError(error.OutOfMemory, buffer.write(devices_for_test, s.Quad, &quads));
    try t.expectEqual(64, buffer.capacity);
    try t.expectEqual(2, counter.refs);
    try t.expectEqual(0, Context.maps);
    try t.expectError(error.DeviceLost, buffer.write(devices_for_test, s.Quad, &quads));
    try t.expectEqual(128, buffer.capacity);
    try t.expectEqual(0, Context.unmaps);
    try t.expectEqual(2, counter.refs);
    try buffer.write(devices_for_test, s.Quad, &quads);
    try t.expectEqual(2, Context.maps);
    try t.expectEqual(1, Context.unmaps);
    try t.expectEqual(65, buffer.written);
    try t.expectEqual(128 * 160, counter.last_buffer.?.byte_width);
    try t.expectEqualSlices(u8, std.mem.asBytes(&quads), Context.data[0..@sizeOf(@TypeOf(quads))]);
}

test "d3d11 reverse quad base, absolute sprite range, dual-stage binding and unbinding" {
    const t = std.testing;
    const Commands = struct {
        const Raw = *anyopaque;
        var params: BatchParams = undefined;
        var vs: [2]?Obj = @splat(null);
        var ps: [2]?Obj = @splat(null);
        var sampler: ?Obj = null;
        var depth: ?Obj = null;
        var topology: u32 = 0;
        var mask: u32 = 0;
        var draws: u32 = 0;
        var count: u32 = 0;
        var mapped = false;
        var sampled: ?Obj = null;
        var shaders_bound: u32 = 0;

        fn map(_: Raw, _: Obj, _: u32, mode: u32, _: u32, out: *n.Mapped) callconv(n.cc) n.Hr {
            std.debug.assert(!mapped and mode == 4);
            mapped = true;
            out.* = .{ .data = std.mem.asBytes(&params), .row_pitch = 16, .depth_pitch = 16 };
            return 0;
        }
        fn unmap(_: Raw, _: Obj, _: u32) callconv(n.cc) void {
            std.debug.assert(mapped);
            mapped = false;
        }
        fn setVs(_: Raw, slot: u32, len: u32, views: [*]const ?Obj) callconv(n.cc) void {
            std.debug.assert(len == 1);
            vs[slot] = views[0];
        }
        fn setPs(_: Raw, slot: u32, len: u32, views: [*]const ?Obj) callconv(n.cc) void {
            std.debug.assert(len == 1);
            ps[slot] = views[0];
        }
        fn setSampler(_: Raw, slot: u32, len: u32, items: [*]const ?Obj) callconv(n.cc) void {
            std.debug.assert(slot == 0 and len == 1);
            sampler = items[0];
        }
        fn setTopology(_: Raw, value: u32) callconv(n.cc) void {
            topology = value;
        }
        fn setShader(_: Raw, _: Obj, _: ?[*]const Obj, _: u32) callconv(n.cc) void {
            shaders_bound += 1;
        }
        fn setBlend(_: Raw, _: Obj, _: ?*const [4]f32, value: u32) callconv(n.cc) void {
            mask = value;
        }
        fn setDepth(_: Raw, value: Obj, _: u32) callconv(n.cc) void {
            depth = value;
        }
        fn draw(_: Raw, vertices: u32, instances: u32, first_vertex: u32, first_instance: u32) callconv(n.cc) void {
            std.debug.assert(!mapped and vertices == 4 and first_vertex == 0 and first_instance == 0);
            std.debug.assert(vs[0] == ps[0] and vs[1] == ps[1] and vs[1] != null);
            std.debug.assert(topology == 5 and mask == 0xffffffff);
            sampled = vs[0];
            count = instances;
            draws += 1;
        }
    };
    var library = try shaders.Library.fromBytecode(t.allocator, @splat("DXBCfixture"));
    defer library.deinit();
    var device_table: FaultDevice.VTable = undefined;
    var counter = FaultDevice.init(&device_table);
    var pipelines = try Pipelines.init(t.allocator, &counter.device, library);
    defer pipelines.deinit();
    var table: @typeInfo(@FieldType(n.Context, "v")).pointer.child = undefined;
    table.map = Commands.map;
    table.unmap = Commands.unmap;
    table.vs_set_shader_resources = Commands.setVs;
    table.ps_set_shader_resources = Commands.setPs;
    table.vs_set_shader = Commands.setShader;
    table.ps_set_shader = Commands.setShader;
    table.ia_set_primitive_topology = Commands.setTopology;
    table.ps_set_samplers = Commands.setSampler;
    table.om_set_blend_state = Commands.setBlend;
    table.om_set_depth_stencil_state = Commands.setDepth;
    table.draw_instanced = Commands.draw;
    var ctx = n.Context{ .v = &table };
    var texture: n.Object = undefined;
    var depth_write: n.Object = undefined;
    const original_depth = pipelines.globals.depth_write;
    pipelines.globals.depth_write = &depth_write;
    defer pipelines.globals.depth_write = original_depth;
    pipelines.bufferFor(.quads).written = 9;
    pipelines.bufferFor(.subpixel_sprites).written = 12;
    try pipelines.draw(&ctx, .opaque_quad, .{ .start = 0, .end = 9 }, null);
    try t.expectEqual(8, Commands.params.start_index);
    try t.expectEqual(9, Commands.count);
    try t.expectEqual(&depth_write, Commands.depth.?);
    try pipelines.draw(&ctx, .subpixel_sprite, .{ .start = 7, .end = 10 }, &texture);
    try t.expectEqual(7, Commands.params.start_index);
    try t.expectEqual(3, Commands.count);
    try t.expectEqual(pipelines.globals.depth_test, Commands.depth.?);
    try t.expectEqual(&texture, Commands.sampled.?);
    try t.expectEqual(pipelines.globals.sampler, Commands.sampler.?);
    try t.expect(Commands.vs[0] == null and Commands.ps[0] == null);
    try t.expectError(error.InvalidInstanceRange, pipelines.draw(&ctx, .quad, .{ .start = 1, .end = 10 }, null));
    try t.expectError(error.InvalidInstanceRange, pipelines.draw(&ctx, .quad, .{ .start = 2, .end = 1 }, null));
    try pipelines.draw(&ctx, .quad, .{ .start = 3, .end = 3 }, null);
    try t.expectEqual(2, Commands.draws);
    try t.expectEqual(4, Commands.shaders_bound);
}
