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
    transparency: ?*const fn (*anyopaque, bool) anyerror!void = null,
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
            fn transparency(ptr: *anyopaque, transparent: bool) !void {
                if (@hasDecl(Backend, "updateTransparency")) {
                    try cast(ptr).updateTransparency(transparent);
                } else if (comptime h.wasm and Backend == @import("../wgpu.zig").WebRenderer) {
                    try cast(ptr).renderer.updateTransparency(transparent);
                }
            }
            fn init(allocator: A, id: u32, size: Size) !Graphics {
                const ptr = try allocator.create(Backend);
                errdefer allocator.destroy(ptr);
                ptr.* = try Backend.init(allocator, id, size);
                return .{ .context = ptr, .drop = drop, .render = draw, .change = resize, .atlas = atlas, .specs = specs, .subpixel = subpixel, .transparency = transparency };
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
        const limit = host.call(.render_info, .{});
        if (limit >= 1024 and limit < 16384) gl.store.backend.max_dimension = .init(@intFromFloat(limit));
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
                gl.seen.deinit(allocator);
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
        var buf: [2048]u8 = @splat(0);
        const n = self.gl.host.call(.render_info, .{ .flags = 1, .out = &buf });
        if (!(n >= 3 and n <= buf.len)) return null;
        const text = buf[0..@as(usize, @intFromFloat(n))];
        const separator = std.mem.indexOfScalar(u8, text, 0) orelse return null;
        if (separator == 0 or separator + 1 == text.len) return null;
        const name = try alloc.dupe(u8, text[0..separator]);
        errdefer alloc.free(name);
        const software = std.ascii.findIgnoreCase(name, "swiftshader") != null or std.ascii.findIgnoreCase(name, "llvmpipe") != null;
        return .{ .allocator = alloc, .is_software_emulated = software, .device_name = name, .driver_name = "WebGL2", .driver_info = try alloc.dupe(u8, text[separator + 1 ..]) };
    }
    pub fn updateTransparency(self: *Renderer, transparent: bool) !void {
        switch (self.*) {
            .gpu => |gpu| if (gpu.transparency) |set| try set(gpu.context, transparent),
            .gl => |*gl| gl.transparent = transparent,
        }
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
    seen: std.AutoHashMapUnmanaged(u32, void) = .empty,
    transparent: bool = false,
    fn resize(self: *WebGL, size: Size) void {
        const limit = self.store.backend.maxTextureDimension().value;
        self.host.send(.render_size, .{ .w = @floatFromInt(@min(limit, size.width.value)), .h = @floatFromInt(@min(limit, size.height.value)) });
    }
    fn draw(self: *WebGL, s: *const p.Scene) !void {
        const gamma = @import("../text_system/platform.zig").getGammaCorrectionRatios(1.8);
        if (self.host.call(.render_begin, .{ .flags = @intFromBool(!self.transparent), .data = std.mem.asBytes(&gamma) }) == 0) return error.GraphicsUnavailable;
        self.seen.clearRetainingCapacity();
        var batches = s.batches();
        while (batches.next()) |batch| {
            const range = batch.range();
            switch (batch) {
                inline .shadows, .quads, .underlines => |_, tag| {
                    const records = @field(s, @tagName(tag)).items[range.start..range.end];
                    try self.submit(switch (tag) {
                        .shadows => .render_shadow,
                        .quads => .render_quad,
                        .underlines => .render_line,
                        else => unreachable,
                    }, .{ .data = std.mem.sliceAsBytes(records) });
                },
                inline .monochrome_sprites, .polychrome_sprites, .subpixel_sprites => |_, tag| {
                    const records = @field(s, @tagName(tag)).items[range.start..range.end];
                    // A retained scene can outlive parts of its atlas. Split at
                    // every stale tile and keep all other instances in order.
                    const flags = @backingInt(records[0].tile.texture_id.kind);
                    var start: usize = 0;
                    for (records, 0..) |*sprite, i| {
                        if (try self.ensureTile(sprite.tile)) continue;
                        if (start < i) try self.submit(.render_sprite, .{ .flags = flags, .text = std.mem.sliceAsBytes(records[start..i]) });
                        start = i + 1;
                    }
                    if (start < records.len) try self.submit(.render_sprite, .{ .flags = flags, .text = std.mem.sliceAsBytes(records[start..]) });
                },
                .paths => for (s.paths.items[range.start..range.end]) |*path| {
                    const tiles = &path.shared.tiles;
                    if (tiles.tiles().len == 0) continue;
                    try self.submit(.render_curves, .{ .data = std.mem.sliceAsBytes(tiles.curves()) });
                    try self.submit(.render_path, .{ .flags = 1, .text = std.mem.asBytes(&path.paint), .data = std.mem.sliceAsBytes(tiles.tiles()) });
                },
                .native_views => for (s.native_views.items[range.start..range.end]) |v| {
                    const quad = scene.Quad{ .bounds = v.bounds, .content_mask = v.content_mask, .background = .{ .solid = v.background } };
                    try self.submit(.render_quad, .{ .data = std.mem.asBytes(&quad) });
                },
                // CVPixelBuffer-backed surfaces have no browser handle.
                .surfaces => {},
            }
        }
        if (self.host.call(.render_end, .{}) == 0) return error.PresentationFailed;
    }

    fn submit(self: *WebGL, op: h.Op, packet: h.Packet) !void {
        if (self.host.call(op, packet) == 0) return error.GraphicsSubmissionFailed;
    }

    // The browser owns the GPU copy and may discard it on context loss.
    // Probe once per distinct immutable tile and only read back a cache miss.
    fn ensureTile(self: *WebGL, tile: a.AtlasTile) !bool {
        const info = self.store.backend.resolveTile(tile) orelse return false;
        if ((try self.seen.getOrPut(self.allocator, tile.tile_id.value)).found_existing) return true;
        var packet = h.Packet{
            .text = std.mem.asBytes(&tile),
            .x = @floatFromInt(info.generation),
            .w = @floatFromInt(info.size.width.value),
            .h = @floatFromInt(info.size.height.value),
        };
        const status = self.host.call(.render_tile, packet);
        if (status == 1) return true;
        if (status != 2) return error.GraphicsSubmissionFailed;
        const len = tile.texture_id.kind.byteCount(tile.bounds.size.toGeometry());
        try self.buffer.resize(self.allocator, len);
        try self.store.backend.readTile(tile, self.buffer.items);
        packet.data = self.buffer.items;
        try self.submit(.render_tile, packet);
        return true;
    }
};

test "web: replay skips retired tiles, batches live runs and uploads each missing tile once" {
    const Probe = struct {
        uploads: usize = 0,
        probes: usize = 0,
        counts: [2]usize = @splat(0),
        draws: usize = 0,
        frames: usize = 0,
        resident: bool = false,
        fail: bool = false,
        fn call(raw: ?*anyopaque, op: h.Op, packet: h.Packet) f64 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            switch (op) {
                .render_info => {
                    if (packet.flags == 0) return 2048;
                    const text = "SwiftShader\x00WebGL 2.0";
                    @memcpy(packet.out[0..text.len], text);
                    return text.len;
                },
                .render_tile => {
                    if (packet.data.len == 0) {
                        self.probes += 1;
                        return if (self.resident) 1 else 2;
                    }
                    if (self.fail or !std.mem.eql(u8, packet.data, &.{127})) return 0;
                    self.uploads += 1;
                },
                .render_sprite => {
                    self.counts[self.draws] = packet.text.len / @sizeOf(scene.MonochromeSprite);
                    self.draws += 1;
                },
                .render_end => self.frames += 1,
                else => {},
            }
            return 1;
        }
    };
    const t = std.testing;
    const alloc = t.allocator;
    var probe = Probe{};
    var renderer = try Renderer.init(alloc, .{ .context = &probe, .invoke = Probe.call }, 1, a.deviceSize(32, 32), .webgl2, null);
    defer renderer.deinit(alloc);
    const atlas = &renderer.gl.store.backend;
    try t.expectEqual(2048, atlas.maxTextureDimension().value);
    var specs = (try renderer.gpuSpecs()).?;
    defer specs.deinit();
    try t.expect(specs.is_software_emulated);
    try t.expectEqualStrings("SwiftShader", specs.device_name);
    try t.expectEqualStrings("WebGL 2.0", specs.driver_info);
    const dead = try atlas.insert(.monochrome, false, a.deviceSize(1, 1), &.{42});
    const live = try atlas.insert(.monochrome, false, a.deviceSize(1, 1), &.{127});
    atlas.remove(dead);
    var frame = p.Scene.init(alloc);
    defer frame.deinit();
    for ([_]a.AtlasTile{ dead, live, live, dead, live, dead }) |tile| {
        try frame.monochrome_sprites.append(alloc, .{ .tile = tile, .bounds = .{}, .content_mask = .{} });
    }
    try renderer.draw(&frame);
    try t.expectEqual([2]usize{ 2, 1 }, probe.counts);
    try t.expectEqual(1, probe.probes);
    try t.expectEqual(1, probe.uploads);
    probe = .{ .resident = true };
    try renderer.draw(&frame);
    try t.expectEqual([2]usize{ 2, 1 }, probe.counts);
    try t.expectEqual(0, probe.uploads);
    probe = .{ .fail = true };
    try t.expectError(error.GraphicsSubmissionFailed, renderer.draw(&frame));
    try t.expectEqual(0, probe.frames);
    atlas.remove(live);
    try renderer.draw(&frame);
    try t.expectEqual(1, probe.frames);
    try t.expectEqual(0, probe.draws);
}
