//! Scene encoding, presentation and device replacement. Zig rewrite under
//! Apache-2.0 of crates/gpui_renderer_d3d11/src/directx_renderer.rs,
//! zed-industries/gpui 8033604e.
const std = @import("std");
const api = @import("../d3d11.zig");
const n = @import("native.zig");
const devices = @import("devices.zig");
const targets = @import("targets.zig");
const Pipelines = @import("pipelines.zig").Pipelines;
const s = @import("../scene.zig");
const a = @import("../atlas.zig");
const Session = api.D3D11Session;
const Font = api.FontRenderingParams;
const Appearance = api.WindowBackgroundAppearance;
const Scene = s.Scene;
const Module = api.ShaderModule;
const Allocator = std.mem.Allocator;

/// A non-quad batch has a single depth, determined by the next quad. Paths
/// are indexed by painted path in Scene but by tile in the structured buffer.
pub const Cursor = struct {
    scale: f32,
    quads: u32 = 0,
    tiles: usize = 0,

    pub const Draw = struct {
        range: s.Range,
        near: f32,
        far: f32,
    };

    pub fn advance(self: *Cursor, scene: *const Scene, batch: s.PrimitiveBatch) Draw {
        const range = batch.range();
        const depth = s.quadDepth(self.quads, self.scale);
        var draw: Draw = .{ .range = range, .near = depth, .far = depth };
        switch (batch) {
            .quads => {
                draw.near = 0;
                draw.far = 1;
                self.quads += @intCast(range.len());
            },
            .paths => {
                draw.range.start = self.tiles;
                for (scene.paths.items[range.start..range.end]) |paint| self.tiles += paint.tileCount();
                draw.range.end = self.tiles;
            },
            else => {},
        }
        return draw;
    }
};

/// Keep original instance offsets when an eviction leaves a hole in a run.
pub fn nextLiveRange(remaining: *s.Range, atlas: anytype, sprites: anytype) ?s.Range {
    while (remaining.start < remaining.end and !atlas.isTileLive(sprites[remaining.start].tile)) remaining.start += 1;
    if (remaining.start == remaining.end) return null;
    const start = remaining.start;
    remaining.start += 1;
    while (remaining.start < remaining.end and atlas.isTileLive(sprites[remaining.start].tile)) remaining.start += 1;
    return .{ .start = start, .end = remaining.start };
}

fn beginEvent(annotation: ?*n.Annotation, comptime fmt: []const u8, args: anytype) void {
    const handler = annotation orelse return;
    var ascii: [128]u8 = undefined;
    var wide: [129]u16 = undefined;
    const label = std.fmt.bufPrint(&ascii, fmt, args) catch "GPUI";
    for (label, 0..) |c, i| wide[i] = c;
    wide[label.len] = 0;
    _ = handler.v.begin_event(handler, wide[0..label.len :0].ptr);
}

fn endEvent(annotation: ?*n.Annotation) void {
    if (annotation) |handler| _ = handler.v.end_event(handler);
}

const State = struct {
    resources: targets.Resources,
    pipelines: Pipelines,
    context1: ?*n.Context1,
    annotation: ?*n.Annotation,

    fn init(session: Session, kind: targets.Kind, extent: targets.Extent) !State {
        const d = session.devices;
        var resources = try targets.Resources.init(d, kind, extent);
        errdefer resources.deinit();
        const pipelines = try Pipelines.init(session.shared.allocator, d.device, session.shared.library);
        return .{
            .resources = resources,
            .pipelines = pipelines,
            .context1 = d.device_context.query(n.Context1, &n.iid_context1) catch null,
            .annotation = d.device_context.query(n.Annotation, &n.iid_annotation) catch null,
        };
    }

    fn deinit(self: *State, d: devices.DirectXDevices) void {
        n.drop(&self.annotation);
        n.drop(&self.context1);
        self.pipelines.deinit();
        self.resources.deinit();
        // The context retains its bindings and defers their destruction.
        // Release our references first, even if no other window will present.
        const ctx = d.device_context;
        ctx.v.clear_state(ctx);
        ctx.v.flush(ctx);
        self.* = undefined;
    }

    fn sprites(self: *State, ctx: *n.Context, atlas: *api.DirectXAtlas, module: Module, batch: s.SpriteBatch, items: anytype) !void {
        const view = atlas.getTextureView(batch.texture_id) orelse return;
        var rest = batch.range;
        while (nextLiveRange(&rest, atlas, items)) |range|
            try self.pipelines.draw(ctx, module, range, view);
    }

    fn encode(self: *State, d: devices.DirectXDevices, scene: *const Scene, atlas: *api.DirectXAtlas, font: Font, color: [4]f32) !void {
        const ctx = d.device_context;
        const extent = self.resources.extent;
        var cursor = Cursor{ .scale = s.quadDepthScale(scene.quads.items.len) };
        try self.resources.clear(ctx, color);
        try self.pipelines.prepare(d, scene, font, extent.viewport(0, 1), cursor.scale);
        const annotation = if (self.annotation) |handler| (if (handler.v.get_status(handler) != 0) handler else null) else null;
        if (scene.quads.items.len != 0) {
            beginEvent(annotation, "opaque quads ({d})", .{scene.quads.items.len});
            defer endEvent(annotation);
            try self.pipelines.draw(ctx, .opaque_quad, .{ .start = 0, .end = scene.quads.items.len }, null);
        }
        var batches = scene.batches();
        while (batches.next()) |batch| {
            beginEvent(annotation, "{f}", .{batch});
            defer endEvent(annotation);
            const draw = cursor.advance(scene, batch);
            const viewport = extent.viewport(draw.near, draw.far);
            ctx.v.rs_set_viewports(ctx, 1, &viewport);
            switch (batch) {
                .shadows => try self.pipelines.draw(ctx, .shadow, draw.range, null),
                .quads => try self.pipelines.draw(ctx, .quad, draw.range, null),
                .paths => try self.pipelines.draw(ctx, .path_tile, draw.range, null),
                .underlines => try self.pipelines.draw(ctx, .underline, draw.range, null),
                .monochrome_sprites => |b| try self.sprites(ctx, atlas, .monochrome_sprite, b, scene.monochrome_sprites.items),
                .polychrome_sprites => |b| try self.sprites(ctx, atlas, .polychrome_sprite, b, scene.polychrome_sprites.items),
                .subpixel_sprites => |b| try self.sprites(ctx, atlas, .subpixel_sprite, b, scene.subpixel_sprites.items),
                // The upstream Windows renderer ignores Apple surface and
                // native view batches. They still participate in ordering.
                .surfaces, .native_views => {},
            }
        }
        if (self.context1) |extended| extended.v.discard_view(extended, self.resources.attachments.?.depth_view);
    }
};

/// An owning window or offscreen renderer. A failed recovery can be retried
/// without losing the requested extent, session identity or atlas handle.
pub const D3D11Renderer = struct {
    session: Session,
    target: targets.Kind,
    atlas: *api.DirectXAtlas,
    font_rendering_params: Font,
    state: ?State,
    extent: targets.Extent = .{},
    skip_draws: bool = false,

    pub fn init(session: Session, hwnd: n.Hwnd, font: Font) !D3D11Renderer {
        return withTarget(session, .{ .window = .{ .hwnd = hwnd, .composition = session.usesDirectComposition() } }, font);
    }

    pub fn initOffscreen(session: Session, font: Font) !D3D11Renderer {
        return withTarget(session, .offscreen, font);
    }

    fn withTarget(session: Session, kind: targets.Kind, font: Font) !D3D11Renderer {
        const d = session.devices;
        const atlas = try api.DirectXAtlas.init(session.shared.allocator, d.device, d.device_context);
        errdefer atlas.deinit();
        const state = try State.init(session, kind, .{});
        return .{
            .session = session.clone(),
            .target = kind,
            .atlas = atlas,
            .font_rendering_params = font,
            .state = state,
        };
    }

    pub fn deinit(self: *D3D11Renderer) void {
        self.atlas.deinit();
        if (self.state) |*state| state.deinit(self.session.devices);
        self.session.devices.reportLiveObjects();
        self.session.deinit();
        self.* = undefined;
    }

    pub fn spriteAtlas(self: *const D3D11Renderer) *api.DirectXAtlas {
        return self.atlas;
    }

    pub fn gpuSpecs(self: *const D3D11Renderer, allocator: Allocator) !api.GpuSpecs {
        if (self.state == null) return error.DeviceLost;
        return self.session.devices.gpuSpecs(allocator);
    }

    pub fn flush(self: *const D3D11Renderer) void {
        if (self.state != null) {
            const ctx = self.session.devices.device_context;
            ctx.v.flush(ctx);
        }
    }

    pub fn checkDevice(self: *const D3D11Renderer) !void {
        if (self.state == null) return error.DeviceLost;
        try self.session.devices.checkDevice();
    }

    /// Borrowed until resize, recovery or deinit. Release any extra references
    /// before resizing a swap chain.
    pub fn renderTarget(self: *const D3D11Renderer) ?*n.Object {
        if (self.state == null) return null;
        const state = &self.state.?;
        return (state.resources.attachments orelse return null).target;
    }

    /// A window resize failure is reported asynchronously to the frame monitor.
    pub fn resize(self: *D3D11Renderer, size: a.DeviceSize) void {
        self.tryResize(size) catch |err| {
            if (err == error.InvalidTargetSize) return;
            std.log.warn("Direct3D resize failed ({s}), requesting device recovery", .{@errorName(err)});
            self.session.invalidateDevices();
        };
    }

    pub fn tryResize(self: *D3D11Renderer, size: a.DeviceSize) !void {
        const extent = try targets.Extent.init(size, self.target == .offscreen, self.session.devices.feature_level);
        if (self.target == .window) self.extent = extent;
        if (self.state == null) return error.DeviceLost;
        const state = &self.state.?;
        try state.resources.resize(self.session.devices, extent);
        self.extent = extent;
    }

    pub fn handleDeviceLost(self: *D3D11Renderer, session: Session) !void {
        if (!self.session.sameSession(session)) return error.DifferentSession;
        self.skip_draws = true;
        if (self.state) |*state| {
            self.session.devices.reportLiveObjects();
            state.deinit(self.session.devices);
            self.state = null;
            self.session.devices.reportLiveObjects();
        }
        try devices.retry(void, .{ self, session }, rebuild, devices.sleep);
    }

    fn rebuild(self: *D3D11Renderer, session: Session) !void {
        const extent = self.extent.forRecovery(session.devices.feature_level);
        var state = try State.init(session, self.target, extent);
        errdefer state.deinit(session.devices);
        const d = session.devices;
        try state.resources.bind(d.device_context);
        self.atlas.handleDeviceLost(d.device, d.device_context);
        const replacement = session.clone();
        self.session.deinit();
        self.session = replacement;
        self.extent = extent;
        self.state = state;
    }

    /// Resume after repainting the scene with the replacement device's atlas.
    pub fn markDrawable(self: *D3D11Renderer) void {
        if (self.state != null) self.skip_draws = false;
    }

    pub fn draw(self: *D3D11Renderer, scene: *const Scene, background: Appearance) !void {
        if (self.skip_draws) return;
        if (self.target == .offscreen) return error.WindowRequired;
        try self.render(scene, targets.clearColor(background));
        try self.state.?.resources.present();
    }

    /// Shared by presentation, synchronous capture and headless submission.
    pub fn render(self: *D3D11Renderer, scene: *const Scene, color: [4]f32) !void {
        if (self.skip_draws) return error.RecoveringDevice;
        if (self.state == null) return error.DeviceLost;
        const state = &self.state.?;
        try state.encode(self.session.devices, scene, self.atlas, self.font_rendering_params, color);
    }

    pub fn renderToImage(self: *D3D11Renderer, scene: *const Scene, background: Appearance) !api.BgraImage {
        try self.render(scene, targets.clearColor(background));
        return self.readRenderTarget(background);
    }

    pub fn readRenderTarget(self: *const D3D11Renderer, background: Appearance) !api.BgraImage {
        if (self.skip_draws) return error.RecoveringDevice;
        if (self.state == null) return error.DeviceLost;
        const state = &self.state.?;
        return state.resources.read(self.session.shared.allocator, self.session.devices, background);
    }
};

test "d3d11 sprite holes preserve absolute instance offsets" {
    const Live = struct {
        pub fn isTileLive(_: @This(), tile: u8) bool {
            return tile != 0;
        }
    };
    const items = [_]struct { tile: u8 }{ .{ .tile = 1 }, .{ .tile = 0 }, .{ .tile = 1 }, .{ .tile = 0 }, .{ .tile = 1 }, .{ .tile = 1 }, .{ .tile = 0 } };
    var rest = s.Range{ .start = 1, .end = items.len };
    try std.testing.expectEqual(s.Range{ .start = 2, .end = 3 }, nextLiveRange(&rest, Live{}, &items).?);
    try std.testing.expectEqual(s.Range{ .start = 4, .end = 6 }, nextLiveRange(&rest, Live{}, &items).?);
    try std.testing.expect(nextLiveRange(&rest, Live{}, &items) == null);
}
