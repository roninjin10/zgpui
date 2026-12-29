//! WebGPU adapter plus WebGL2 presentation for browsers without WebGPU.
//! Scene packets use the layout asserted in scene/paint.zig. Each call
//! borrows GPU records or a tightly packed atlas region until it returns.
const std = @import("std");
const p = @import("../platform.zig");
const a = @import("../atlas.zig");
const scene = @import("../scene.zig");
const h = @import("host.zig");
const A = std.mem.Allocator;
const Size = p.DeviceSize;
pub const WebBackendPreference = enum { auto, webgpu, webgl2 };
pub const Graphics = struct {
    context: *anyopaque,
    drop: *const fn (*anyopaque, A) void,
    render: *const fn (*anyopaque, *const p.Scene) anyerror!void,
    change: *const fn (*anyopaque, Size) anyerror!void,
    atlas: *const fn (*anyopaque) p.PlatformAtlas,
    specs: *const fn (*anyopaque) anyerror!?p.GpuSpecs,
    subpixel: *const fn (*anyopaque) bool,
    pub const Factory = *const fn (A, u32, Size) anyerror!Graphics;
    pub fn factory(comptime Backend: type) Factory {
        const Bridge = struct {
            fn cast(ptr: *anyopaque) *Backend {
                return @ptrCast(@alignCast(ptr));
            }
            fn drop(ptr: *anyopaque, allocator: A) void {
                const value = cast(ptr);
                value.deinit();
                allocator.destroy(value);
            }
            fn draw(ptr: *anyopaque, s: *const p.Scene) !void {
                try cast(ptr).draw(s);
            }
            fn resize(ptr: *anyopaque, size: Size) !void {
                try cast(ptr).resize(size);
            }
            fn atlas(ptr: *anyopaque) p.PlatformAtlas {
                return cast(ptr).spriteAtlas();
            }
            fn specs(ptr: *anyopaque) !?p.GpuSpecs {
                return cast(ptr).gpuSpecs();
            }
            fn subpixel(ptr: *anyopaque) bool {
                return if (@hasDecl(Backend, "supportsDualSourceBlending")) cast(ptr).supportsDualSourceBlending() else false;
            }
            fn init(allocator: A, id: u32, size: Size) !Graphics {
                const ptr = try allocator.create(Backend);
                errdefer allocator.destroy(ptr);
                ptr.* = try Backend.init(allocator, id, size);
                return .{ .context = ptr, .drop = drop, .render = draw, .change = resize, .atlas = atlas, .specs = specs, .subpixel = subpixel };
            }
        };
        return Bridge.init;
    }
};
pub const Renderer = union(enum) {
    gpu: Graphics,
    gl: WebGL,
    pub fn init(allocator: A, host: h.Host, id: u32, size: Size, preference: WebBackendPreference, factory: ?Graphics.Factory) !Renderer {
        if (preference != .webgl2) {
            if (factory) |create| {
                if (create(allocator, id, size)) |gpu| return .{ .gpu = gpu } else |err| if (preference == .webgpu) return err;
            } else if (preference == .webgpu) return error.WebGPUUnavailable;
        }
        var gl = WebGL{ .allocator = allocator, .host = host, .store = try .init(allocator) };
        errdefer gl.store.deinit();
        if (host.call(.render_init, .{ .id = id }) == 0) return error.WebGL2Unavailable;
        gl.resize(size);
        return .{ .gl = gl };
    }
    pub fn deinit(self: *Renderer, allocator: A) void {
        switch (self.*) {
            .gpu => |gpu| gpu.drop(gpu.context, allocator),
            .gl => |*gl| {
                gl.host.send(.render_close, .{});
                gl.store.deinit();
                gl.buffer.deinit(allocator);
            },
        }
    }
    pub fn resize(self: *Renderer, size: Size) !void {
        switch (self.*) {
            .gpu => |gpu| try gpu.change(gpu.context, size),
            .gl => |*gl| gl.resize(size),
        }
    }
    pub fn spriteAtlas(self: *Renderer) p.PlatformAtlas {
        return switch (self.*) {
            .gpu => |gpu| gpu.atlas(gpu.context),
            .gl => |*gl| gl.store.platform(),
        };
    }
    pub fn gpuSpecs(self: *Renderer) !?p.GpuSpecs {
        if (self.* == .gpu) return self.gpu.specs(self.gpu.context);
        const alloc = self.gl.allocator;
        const name = try alloc.dupe(u8, "Browser canvas");
        errdefer alloc.free(name);
        return .{ .allocator = alloc, .device_name = name, .driver_name = "WebGL2", .driver_info = try alloc.dupe(u8, "WebGL 2.0") };
    }
    pub fn draw(self: *Renderer, s: *const p.Scene) !void {
        switch (self.*) {
            .gpu => |gpu| try gpu.render(gpu.context, s),
            .gl => |*gl| try gl.draw(s),
        }
    }
};
const WebGL = struct {
    allocator: A,
    host: h.Host,
    store: a.PackedAtlas,
    buffer: std.ArrayList(u8) = .empty,
    fn resize(self: *WebGL, size: Size) void {
        self.host.send(.render_size, .{ .w = @floatFromInt(size.width.value), .h = @floatFromInt(size.height.value) });
    }
    fn draw(self: *WebGL, s: *const p.Scene) !void {
        if (self.host.call(.render_begin, .{}) == 0) return error.GraphicsUnavailable;
        var batches = s.batches();
        while (batches.next()) |batch| {
            const range = batch.range();
            switch (batch) {
                inline .shadows, .quads, .underlines => |_, tag| {
                    const records = @field(s, @tagName(tag)).items[range.start..range.end];
                    self.host.send(switch (tag) {
                        .shadows => .render_shadow,
                        .quads => .render_quad,
                        .underlines => .render_line,
                        else => unreachable,
                    }, .{ .data = std.mem.sliceAsBytes(records) });
                },
                inline .monochrome_sprites, .polychrome_sprites, .subpixel_sprites => |_, tag| {
                    for (@field(s, @tagName(tag)).items[range.start..range.end]) |*sprite| {
                        const tile = sprite.tile;
                        const len = tile.texture_id.kind.byteCount(tile.bounds.size.toGeometry());
                        if (len == 0) continue;
                        try self.buffer.resize(self.allocator, len);
                        try self.store.backend.readTile(tile, self.buffer.items);
                        self.host.send(.render_sprite, .{ .flags = @backingInt(tile.texture_id.kind), .text = std.mem.asBytes(sprite), .data = self.buffer.items });
                    }
                },
                .paths => for (s.paths.items[range.start..range.end]) |*path| {
                    const tiles = &path.shared.tiles;
                    for (tiles.tiles()) |tile| {
                        const left = @floor(tile.top_left.x);
                        const top = @floor(tile.top_left.y);
                        const w = @ceil(tile.bottom_right.x) - left;
                        const height = @ceil(tile.bottom_right.y) - top;
                        if (w <= 0 or height <= 0 or w > 16384 or height > 16384) continue;
                        const width: usize = @intFromFloat(w);
                        try self.buffer.resize(self.allocator, width * @as(usize, @intFromFloat(height)));
                        @import("coverage.zig").fill(tiles, tile, path.paint.even_odd == .yes, @intFromFloat(left), @intFromFloat(top), width, self.buffer.items);
                        self.host.send(.render_path, .{ .text = std.mem.asBytes(&path.paint), .data = self.buffer.items, .x = left, .y = top, .w = w, .h = height });
                    }
                },
                .native_views => for (s.native_views.items[range.start..range.end]) |v| {
                    const quad = scene.Quad{ .bounds = v.bounds, .content_mask = v.content_mask, .background = .{ .solid = v.background } };
                    self.host.send(.render_quad, .{ .data = std.mem.asBytes(&quad) });
                },
                // CVPixelBuffer-backed surfaces have no browser handle.
                .surfaces => {},
            }
        }
        if (self.host.call(.render_end, .{}) == 0) return error.PresentationFailed;
    }
};
