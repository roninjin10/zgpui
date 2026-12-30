//! Window and offscreen render targets. Zig rewrite under Apache-2.0 of
//! crates/gpui_renderer_d3d11/src/directx_renderer.rs, GPUI 8033604e.
const std = @import("std");
const n = @import("native.zig");
const Devices = @import("devices.zig").DirectXDevices;
const FeatureLevel = @import("devices.zig").FeatureLevel;
const textureLimit = @import("devices.zig").textureLimit;
const BgraImage = @import("../assets.zig").BgraImage;
const Appearance = @import("../platform_types/window.zig").WindowBackgroundAppearance;
const a = @import("../atlas.zig");
const Allocator = std.mem.Allocator;
pub const max_dimension = @import("atlas.zig").max_dimension;
pub const Kind = union(enum) {
    offscreen,
    window: struct { hwnd: n.Hwnd, composition: bool },
};

pub const Extent = struct {
    width: u32 = 1,
    height: u32 = 1,

    /// Reject invalid offscreen reads before any GPU state changes. Clamp
    /// visible windows to a legal drawable size, including while minimized.
    pub fn init(size: a.DeviceSize, headless: bool, level: FeatureLevel) !Extent {
        const w = size.width.value;
        const h = size.height.value;
        const limit = textureLimit(@backingInt(level));
        if (headless and (w < 1 or h < 1 or w > limit or h > limit)) return error.InvalidTargetSize;
        return .{ .width = @intCast(std.math.clamp(w, 1, limit)), .height = @intCast(std.math.clamp(h, 1, limit)) };
    }

    /// The replacement adapter may have a lower feature level. Never feed
    /// dimensions from a higher-capability adapter into device recreation.
    pub fn forRecovery(self: Extent, level: FeatureLevel) Extent {
        const limit: u32 = @intCast(textureLimit(@backingInt(level)));
        return .{ .width = @min(self.width, limit), .height = @min(self.height, limit) };
    }

    fn swapDesc(self: Extent, composition: bool) n.SwapDesc {
        return .{
            .width = self.width,
            .height = self.height,
            .scaling = if (composition) 0 else 1, // STRETCH or NONE
            .alpha_mode = if (composition) 1 else 3, // PREMULTIPLIED or IGNORE
        };
    }

    pub fn viewport(self: Extent, min: f32, max: f32) n.Viewport {
        return .{ .width = @floatFromInt(self.width), .height = @floatFromInt(self.height), .min_depth = min, .max_depth = max };
    }
};

pub fn clearColor(background: Appearance) [4]f32 {
    return if (background == .@"opaque") @splat(1) else @splat(0);
}

const Composition = struct {
    device: *n.CompositionDevice,
    target: *n.Target,
    visual: *n.Visual,

    fn init(device: *n.Device, hwnd: n.Hwnd, chain: *n.Chain) !Composition {
        const dxgi = try device.query(n.Object, &n.iid_dxgi_device);
        defer dxgi.release();
        var dev: ?*n.CompositionDevice = null;
        const d = try n.created(n.DCompositionCreateDevice(dxgi, &n.iid_composition, &dev), &dev);
        errdefer d.release();
        var target: ?*n.Target = null;
        const t = try n.created(d.v.create_target_for_hwnd(d, hwnd, 0, &target), &target);
        errdefer t.release();
        var visual: ?*n.Visual = null;
        const v = try n.created(d.v.create_visual(d, &visual), &visual);
        errdefer v.release();
        try n.check(v.v.set_content(v, chain));
        try n.check(t.v.set_root(t, v));
        try n.check(d.v.commit(d));
        return .{ .device = d, .target = t, .visual = v };
    }

    fn deinit(self: Composition) void {
        self.visual.release();
        self.target.release();
        self.device.release();
    }
};

const Attachments = struct {
    target: *n.Object,
    color_view: *n.Object,
    depth_view: *n.Object,

    fn init(device: *n.Device, chain: ?*n.Chain, extent: Extent) !Attachments {
        var out: ?*n.Object = null;
        const target = if (chain) |swap|
            try n.created(swap.v.get_buffer(swap, 0, &n.iid_texture, &out), &out)
        else
            try n.texture(device, .{ .width = extent.width, .height = extent.height, .format = .bgra8, .bind = .render_target });
        errdefer target.release();
        const color_view = try n.view(device, target, .render_target);
        errdefer color_view.release();
        const depth = try n.texture(device, .{ .width = extent.width, .height = extent.height, .format = .depth32, .bind = .depth_stencil });
        defer depth.release(); // Its view retains the resource.
        return .{ .target = target, .color_view = color_view, .depth_view = try n.view(device, depth, .depth_stencil) };
    }

    fn deinit(self: Attachments) void {
        self.depth_view.release();
        self.color_view.release();
        self.target.release();
    }

    fn bind(self: Attachments, context: *n.Context) void {
        context.v.om_set_render_targets(context, 1, &.{self.color_view}, self.depth_view);
    }
};

pub const Resources = struct {
    chain: ?*n.Chain = null,
    composition: ?Composition = null,
    attachments: ?Attachments = null,
    extent: Extent,

    pub fn init(devices: Devices, kind: Kind, extent: Extent) !Resources {
        var self: Resources = .{ .extent = extent };
        errdefer self.deinit();
        if (kind == .window) {
            const w = kind.window;
            const dxgi = devices.dxgi_factory;
            const desc = extent.swapDesc(w.composition);
            var out: ?*n.Chain = null;
            if (w.composition) {
                self.chain = try n.created(dxgi.v.create_swap_chain_for_composition(dxgi, devices.device, &desc, null, &out), &out);
            } else {
                self.chain = try n.created(dxgi.v.create_swap_chain_for_hwnd(dxgi, devices.device, w.hwnd, &desc, null, null, &out), &out);
                try n.check(dxgi.v.make_window_association(dxgi, w.hwnd, 2)); // NO_ALT_ENTER
            }
        }
        self.attachments = try Attachments.init(devices.device, self.chain, extent);
        if (kind == .window and kind.window.composition)
            self.composition = try Composition.init(devices.device, kind.window.hwnd, self.chain.?);
        return self;
    }

    pub fn deinit(self: *Resources) void {
        if (self.composition) |composition| composition.deinit();
        if (self.attachments) |targets| targets.deinit();
        n.drop(&self.chain);
        self.* = undefined;
    }

    pub fn present(self: Resources) !void {
        const chain = self.chain orelse return error.WindowRequired;
        try n.check(chain.v.present(chain, 0, 0));
    }

    pub fn bind(self: Resources, context: *n.Context) !void {
        const attachments = self.attachments orelse return error.MissingRenderTarget;
        attachments.bind(context);
        context.v.rs_set_viewports(context, 1, &self.extent.viewport(0, 1));
    }

    pub fn clear(self: Resources, context: *n.Context, color: [4]f32) !void {
        const targets = self.attachments orelse return error.MissingRenderTarget;
        context.v.clear_render_target_view(context, targets.color_view, &color);
        context.v.clear_depth_stencil_view(context, targets.depth_view, 1, 0, 0);
        try self.bind(context);
    }

    pub fn resize(self: *Resources, devices: Devices, extent: Extent) !void {
        if (self.attachments != null and std.meta.eql(self.extent, extent)) return;
        const context = devices.device_context;
        if (self.chain) |chain| {
            // DXGI requires every reference to buffer zero gone before resize.
            context.v.om_set_render_targets(context, 0, null, null);
            if (self.attachments) |old| old.deinit();
            self.attachments = null;
            try n.check(chain.v.resize_buffers(chain, 3, extent.width, extent.height, .bgra8, 0));
        }
        // An offscreen allocation failure leaves the old target usable.
        const targets = try Attachments.init(devices.device, self.chain, extent);
        if (self.attachments) |old| old.deinit();
        self.attachments = targets;
        self.extent = extent;
        try self.bind(context);
    }

    pub fn read(self: Resources, allocator: Allocator, devices: Devices, background: Appearance) !BgraImage {
        const targets = self.attachments orelse return error.MissingRenderTarget;
        const staging = try n.texture(devices.device, .{
            .width = self.extent.width,
            .height = self.extent.height,
            .format = .bgra8,
            .usage = .staging,
            .bind = .none,
            .cpu_access = 0x20000, // READ
        });
        defer staging.release();
        const context = devices.device_context;
        context.v.copy_resource(context, staging, targets.target);
        var mapped: n.Mapped = undefined;
        try n.check(context.v.map(context, staging, 0, 1, 0, &mapped));
        defer context.v.unmap(context, staging, 0);
        return copyRows(allocator, mapped, self.extent, background);
    }
};

fn copyRows(allocator: Allocator, mapped: n.Mapped, extent: Extent, background: Appearance) !BgraImage {
    const row = try std.math.mul(usize, extent.width, 4);
    if (mapped.row_pitch < row) return error.InvalidRowPitch;
    const pixels = try allocator.alloc(u8, try std.math.mul(usize, row, extent.height));
    errdefer allocator.free(pixels);
    for (0..extent.height) |y| {
        @memcpy(pixels[y * row ..][0..row], mapped.data[y * mapped.row_pitch ..][0..row]);
    }
    return if (background == .@"opaque")
        try BgraImage.fromBgra(allocator, extent.width, extent.height, pixels)
    else
        try BgraImage.fromPremultipliedBgra(allocator, extent.width, extent.height, pixels);
}

test "d3d11 window clamping, headless size bounds and flip chain modes" {
    const t = std.testing;
    try t.expectEqual(Extent{}, try Extent.init(a.deviceSize(-5, 0), false, .d3d11_0));
    try t.expectError(error.InvalidTargetSize, Extent.init(a.deviceSize(-1, 5), true, .d3d11_0));
    try t.expectError(error.InvalidTargetSize, Extent.init(a.deviceSize(16385, 5), true, .d3d11_0));
    const extent = try Extent.init(a.deviceSize(16384, 50), true, .d3d11_1);
    try t.expectEqual(extent, try Extent.init(a.deviceSize(std.math.maxInt(i32), 50), false, .d3d11_0));
    try t.expectError(error.InvalidTargetSize, Extent.init(a.deviceSize(1, 8193), true, .d3d10_1));
    const smaller = try Extent.init(a.deviceSize(16384, 50), false, .d3d10_1);
    try t.expectEqual(Extent{ .width = 8192, .height = 50 }, smaller);
    try t.expectEqual(smaller, extent.forRecovery(.d3d10_1));
    try t.expectEqual(extent, extent.forRecovery(.d3d11_0));
    const comp = extent.swapDesc(true);
    const hwnd = extent.swapDesc(false);
    try t.expectEqual(3, hwnd.buffer_count);
    try t.expect(comp.scaling == 0 and comp.alpha_mode == 1);
    try t.expect(hwnd.scaling == 1 and hwnd.alpha_mode == 3);
    inline for (std.enums.values(Appearance)) |bg| {
        try t.expectEqual(@as([4]f32, @splat(if (bg == .@"opaque") 1 else 0)), clearColor(bg));
    }
}

test "d3d11 readback omits row pitch padding and unpremultiplies transparent BGRA only" {
    var src = [_]u8{ 0, 64, 128, 128, 0xaa, 0xbb, 0xcc, 0xdd, 3, 2, 1, 255 };
    var mapped = n.Mapped{ .data = &src, .row_pitch = 8, .depth_pitch = 0 };
    const extent = Extent{ .height = 2 };
    var raw = try copyRows(std.testing.allocator, mapped, extent, .@"opaque");
    defer raw.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0, 64, 128, 128, 3, 2, 1, 255 }, raw.asBytes());
    var alpha = try copyRows(std.testing.allocator, mapped, extent, .transparent);
    defer alpha.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0, 127, 255, 128, 3, 2, 1, 255 }, alpha.asBytes());
    mapped.row_pitch = 3;
    try std.testing.expectError(error.InvalidRowPitch, copyRows(std.testing.allocator, mapped, extent, .transparent));
}
