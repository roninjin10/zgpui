//! All instances in a frame share a single growable allocation. Compute
//! offsets before writing, so growing never invalidates an earlier binding.
const std = @import("std");
const Context = @import("context.zig").WgpuContext;
const c = @import("api.zig").c;
const pipes = @import("pipelines.zig");
const resources = @import("resources.zig");
const path = @import("../path.zig");
const scene = @import("../scene.zig");

pub const max_instance_bytes = 256 * 1024 * 1024;
const Kind = enum { quads, shadows, paints, curves, tiles, underlines, mono, subpixel, poly };
const Allocation = struct {
    bytes: []const u8 = &.{},
    offset: usize = 0,
    first: u32 = 0,
    fn entry(self: Allocation, binding: u32, buffer: c.WGPUBuffer) c.WGPUBindGroupEntry {
        return .{ .buffer = buffer, .binding = binding, .offset = self.offset, .size = self.bytes.len };
    }
};

fn ceilMultiple(value: usize, multiple: usize) usize {
    return (value + multiple - 1) / multiple * multiple;
}

const Plan = struct {
    allocations: [9]Allocation = @splat(.{}),
    used: usize = 0,
    fn append(self: *Plan, ctx: *Context, kind: Kind, values: anytype, comptime stride: usize) !void {
        comptime {
            if (@sizeOf(@TypeOf(values[0])) != stride) @compileError("WGSL instance stride mismatch for " ++ @typeName(@TypeOf(values[0])));
        }
        if (values.len == 0) return;
        if (values.len > max_instance_bytes / stride) return error.SceneTooLarge;
        const bytes = std.mem.sliceAsBytes(values);
        const tex = ctx.texture_instances;
        if (!tex and bytes.len > ctx.limits.maxStorageBufferBindingSize) return error.SceneTooLarge;
        const alignment = if (tex) stride * 16 / std.math.gcd(stride, 16) else @max(1, ctx.limits.minStorageBufferOffsetAlignment);
        const start = ceilMultiple(self.used, alignment);
        self.used = start + ceilMultiple(bytes.len, if (tex) 16 else 4);
        if (self.used > max_instance_bytes) return error.SceneTooLarge;
        self.allocations[@backingInt(kind)] = .{ .bytes = bytes, .offset = start, .first = if (tex) @intCast(start / stride) else 0 };
    }
};

pub const Binding = struct {
    group: c.WGPUBindGroup = null,
    first: u32 = 0,
};
pub const Frame = struct {
    bindings: [9]Binding = @splat(.{}),

    pub fn get(self: *const Frame, kind: Kind) Binding {
        return self.bindings[@backingInt(kind)];
    }
    pub fn deinit(self: *Frame, ctx: *Context) void {
        for (self.bindings) |b| if (b.group != null) ctx.api.bindGroupRelease(b.group);
        self.* = undefined;
    }
};

pub const Instances = struct {
    buffer: c.WGPUBuffer = null,
    texture: ?resources.Texture = null,
    capacity: usize = 0,

    pub fn deinit(self: *Instances, ctx: *Context) void {
        if (self.buffer != null) ctx.api.bufferRelease(self.buffer);
        if (self.texture) |*tex| tex.deinit(ctx);
        self.* = .{};
    }

    fn reserve(self: *Instances, ctx: *Context, required: usize) !void {
        if (required <= self.capacity) return;
        const limit = if (ctx.texture_instances)
            @min(max_instance_bytes, @as(usize, ctx.limits.maxTextureDimension2D) *| ctx.limits.maxTextureDimension2D *| 16)
        else
            @min(max_instance_bytes, ctx.limits.maxBufferSize);
        if (required > limit) return error.SceneTooLarge;
        var capacity: usize = 2 * 1024 * 1024;
        while (capacity < required) capacity *= 2;
        capacity = @min(capacity, limit);
        if (ctx.texture_instances) {
            const max = ctx.limits.maxTextureDimension2D;
            const width: u32 = @intCast(@min(max, @max(1024, ceilMultiple(capacity, max * 16) / (max * 16))));
            const height: u32 = @intCast(ceilMultiple(capacity, width * 16) / (width * 16));
            const t = try resources.Texture.init(ctx, "gpui_instances", width, height, c.WGPUTextureFormat_RGBA32Uint, c.WGPUTextureUsage_CopyDst | c.WGPUTextureUsage_TextureBinding);
            self.deinit(ctx);
            self.texture = t;
        } else {
            const b = try resources.buffer(ctx, "gpui_instances", capacity, c.WGPUBufferUsage_CopyDst | c.WGPUBufferUsage_Storage);
            self.deinit(ctx);
            self.buffer = b;
        }
        self.capacity = capacity;
    }

    /// Texture records may start mid-row and end mid-texel. Write a leading
    /// span, complete rows and a trailing span without a CPU-sized shadow.
    fn writeTexture(tex: resources.Texture, ctx: *Context, alloc: Allocation) void {
        var index: u32 = @intCast(alloc.offset / 16);
        var bytes = alloc.bytes;
        while (bytes.len >= 16) {
            const x = index % tex.width;
            const left: u32 = @intCast(bytes.len / 16);
            const width = @min(tex.width - x, left);
            const rows = if (width == tex.width) left / tex.width else 1;
            const n = width * rows * 16;
            tex.write(ctx, x, index / tex.width, width, rows, width * 16, bytes[0..n]);
            index += n / 16;
            bytes = bytes[n..];
        }
        if (bytes.len != 0) {
            var padded: [16]u8 = @splat(0);
            @memcpy(padded[0..bytes.len], bytes);
            tex.write(ctx, index % tex.width, index / tex.width, 1, 1, 16, &padded);
        }
    }

    pub fn write(self: *Instances, a: std.mem.Allocator, ctx: *Context, p: *const pipes.Pipelines, s: *const scene.Scene) !Frame {
        var paints: std.ArrayList(scene.PathPaint) = .empty;
        defer paints.deinit(a);
        var curves: std.ArrayList(path.PathCurve) = .empty;
        defer curves.deinit(a);
        var tiles: std.ArrayList(path.PathTile) = .empty;
        defer tiles.deinit(a);
        if (s.paths.items.len > max_instance_bytes / 112) return error.SceneTooLarge;
        try paints.ensureTotalCapacity(a, s.paths.items.len);
        for (s.paths.items) |item| try item.appendTo(a, &paints, &curves, &tiles);
        if (tiles.items.len != 0 and curves.items.len == 0) try curves.append(a, .line(.{}, .{}));

        var plan = Plan{};
        try plan.append(ctx, .quads, s.quads.items, 160);
        try plan.append(ctx, .shadows, s.shadows.items, 112);
        try plan.append(ctx, .paints, paints.items, 112);
        try plan.append(ctx, .curves, curves.items, 40);
        try plan.append(ctx, .tiles, tiles.items, 56);
        try plan.append(ctx, .underlines, s.underlines.items, 64);
        try plan.append(ctx, .mono, s.monochrome_sprites.items, 112);
        try plan.append(ctx, .subpixel, s.subpixel_sprites.items, 112);
        try plan.append(ctx, .poly, s.polychrome_sprites.items, 96);
        try self.reserve(ctx, plan.used);
        var frame = Frame{};
        errdefer frame.deinit(ctx);
        for (plan.allocations, 0..) |alloc, i| {
            if (alloc.bytes.len == 0) continue;
            if (self.texture) |tex| writeTexture(tex, ctx, alloc) else ctx.api.queueWriteBuffer(ctx.queue, self.buffer, alloc.offset, alloc.bytes.ptr, alloc.bytes.len);
            const kind: Kind = @fromBackingInt(@intCast(i));
            const b = &frame.bindings[i];
            b.first = alloc.first;
            if (kind == .curves or kind == .paints) continue;
            const bgl = if (kind == .tiles) p.paths else p.instances;
            b.group = if (self.texture) |tex|
                try pipes.group(ctx, bgl, &.{.{ .binding = 0, .textureView = tex.view }})
            else if (kind == .tiles)
                try pipes.group(ctx, bgl, &.{
                    alloc.entry(0, self.buffer),
                    plan.allocations[@backingInt(Kind.curves)].entry(1, self.buffer),
                    plan.allocations[@backingInt(Kind.paints)].entry(2, self.buffer),
                })
            else
                try pipes.group(ctx, bgl, &.{alloc.entry(0, self.buffer)});
        }
        return frame;
    }
};
