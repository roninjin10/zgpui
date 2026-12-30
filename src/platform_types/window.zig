//! Zig rewrite under Apache-2.0 of crates/gpui/src/platform.rs window values,
//! plus placement and frame limit rules from crates/gpui/src/window.rs
//! in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! Options and parameters own their strings and icon handles. Move them or
//! call clone for independent ownership. Neither object owns a native window.

const std = @import("std");
const geo = @import("../geometry.zig");
const SharedString = @import("../shared_string.zig").SharedString;
const display = @import("display.zig");
const services = @import("services.zig");
const RequestFrameOptions = @import("frame.zig").RequestFrameOptions;
const popup = @import("popup.zig");
const layer_shell = @import("layer_shell.zig");
const px = geo.px;
const Pixels = geo.Pixels;
const Bounds = geo.Bounds(Pixels);
const Size = geo.Size(Pixels);
const Point = geo.Point(Pixels);
const DisplayId = display.DisplayId;
const testing = std.testing;

/// Presentation visibility, independent of whether a window was shown.
pub const WindowVisibility = enum {
    visible,
    hidden,

    pub fn isVisible(self: WindowVisibility) bool {
        return self == .visible;
    }
};

pub const ResizeEdge = enum { top, top_right, right, bottom_right, bottom, bottom_left, left, top_left };

/// Decoration preference requested of a compositor.
pub const WindowDecorations = enum {
    server,
    client,

    pub const default: WindowDecorations = .server;
};

/// Decoration configuration actually supplied by the compositor.
pub const Decorations = union(enum) {
    server,
    client: struct { tiling: Tiling },

    pub const default: Decorations = .server;
};

pub const WindowControls = struct {
    fullscreen: bool = true,
    maximize: bool = true,
    minimize: bool = true,
    window_menu: bool = true,
};

pub const Tiling = struct {
    top: bool = false,
    left: bool = false,
    right: bool = false,
    bottom: bool = false,

    pub fn tiled() Tiling {
        return .{ .top = true, .left = true, .right = true, .bottom = true };
    }

    pub fn isTiled(self: Tiling) bool {
        return self.top or self.left or self.right or self.bottom;
    }
};

/// System-reserved areas and the radii of the physical display corners.
pub const WindowInsets = @import("../input.zig").WindowInsets;

pub const WindowAppearance = enum {
    light,
    vibrant_light,
    dark,
    vibrant_dark,

    pub const default: WindowAppearance = .light;
};

pub const WindowBackgroundAppearance = enum {
    @"opaque",
    transparent,
    blurred,
    mica_backdrop,
    mica_alt_backdrop,

    pub const default: WindowBackgroundAppearance = .@"opaque";
};

/// Configuration value for glyph rendering. The text backend resolves
/// platform_default according to the actual font and target.
pub const TextRenderingMode = @import("../font.zig").TextRenderingMode;

pub const TitlebarOptions = struct {
    title: ?SharedString = null,
    /// Hide the system titlebar for custom rendering on macOS and Windows.
    appears_transparent: bool = false,
    traffic_light_position: ?Point = null,

    pub fn clone(self: *const TitlebarOptions) TitlebarOptions {
        var result = self.*;
        if (self.title) |title| result.title = title.clone();
        return result;
    }

    pub fn deinit(self: *TitlebarOptions) void {
        if (self.title) |*title| title.deinit();
        self.* = .{};
    }
};

pub const WindowKind = union(enum) {
    normal,
    /// An always-on-top window without parent-relative placement.
    pop_up,
    anchored_popup: popup.PopupOptions,
    floating,
    layer_shell: layer_shell.LayerShellOptions,
    dialog,

    pub fn clone(self: *const WindowKind) WindowKind {
        return switch (self.*) {
            .layer_shell => |*options| .{ .layer_shell = options.clone() },
            else => self.*,
        };
    }

    pub fn deinit(self: *WindowKind) void {
        if (self.* == .layer_shell) self.layer_shell.deinit();
        self.* = .normal;
    }

    pub fn eql(self: *const WindowKind, other: WindowKind) bool {
        if (std.meta.activeTag(self.*) != std.meta.activeTag(other)) return false;
        return switch (self.*) {
            .layer_shell => |*options| options.eql(other.layer_shell),
            .anchored_popup => |options| options.eql(other.anchored_popup),
            else => true,
        };
    }
};

/// All variants retain the frame used when the window is restored.
pub const WindowBounds = union(enum) {
    windowed: Bounds,
    maximized: Bounds,
    fullscreen: Bounds,

    pub const default: WindowBounds = .{ .windowed = .{} };

    pub fn getBounds(self: WindowBounds) Bounds {
        return switch (self) {
            inline else => |bounds| bounds,
        };
    }

    pub fn centered(display_id: ?DisplayId, size: Size, cx: anytype) WindowBounds {
        return .{ .windowed = display.centered(display_id, size, cx) };
    }

    pub fn eql(self: WindowBounds, other: WindowBounds) bool {
        return std.meta.activeTag(self) == std.meta.activeTag(other) and self.getBounds().eql(other.getBounds());
    }

    fn withOrigin(self: WindowBounds, origin: Point) WindowBounds {
        switch (self) {
            inline else => |bounds, tag| return @unionInit(WindowBounds, @tagName(tag), Bounds.init(origin, bounds.size)),
        }
    }
};

/// Adapter for a shared immutable BGRA8 icon. The asset module may pass a
/// BgraImage through fromImage. Subsequent clones share its pixel allocation.
pub const WindowIcon = struct {
    size: geo.Size(geo.DevicePixels),
    pixels: @import("../arc_cow.zig").Arc([]const u8),

    pub fn init(allocator: std.mem.Allocator, size: geo.Size(geo.DevicePixels), bgra: []const u8) !WindowIcon {
        const w = size.width.value;
        const h = size.height.value;
        if (w <= 0 or h <= 0 or @as(i64, w) * h != bgra.len / 4 or bgra.len % 4 != 0) return error.InvalidBgraBuffer;
        return .{ .size = size, .pixels = try .init(allocator, bgra) };
    }

    pub fn fromImage(allocator: std.mem.Allocator, image: anytype) !WindowIcon {
        return init(allocator, image.size(), image.asBytes());
    }

    pub fn clone(self: WindowIcon) WindowIcon {
        return .{ .size = self.size, .pixels = self.pixels.clone() };
    }

    pub fn deinit(self: *WindowIcon) void {
        self.pixels.deinit();
        self.* = undefined;
    }

    /// Wayland's xdg-toplevel-icon-v1 accepts only square icons.
    pub fn isSquare(self: WindowIcon) bool {
        return self.size.width.eql(self.size.height);
    }
};

/// All platform-specific fields remain available for cross-platform
/// configuration. Backends consume the subset applicable to their target.
pub const WindowOptions = struct {
    /// Use include_parent_height to remeasure percentage-sized descendants
    /// when a parent changes height without changing its width.
    measurement_cache: @import("../layout.zig").MeasurementCache = .gpui,
    /// Null inherits state and position from the active window where possible.
    window_bounds: ?WindowBounds = null,
    titlebar: ?TitlebarOptions = .{},
    focus: bool = true,
    show: bool = true,
    kind: WindowKind = .normal,
    is_movable: bool = true,
    /// AppKit titlebar hit testing, independent of user movability.
    app_owns_titlebar_drag: bool = false,
    /// For non-mandatory frames the longest applicable interval wins.
    /// A null duration disables just that limit.
    inactive_frame_interval: ?std.Io.Duration = .fromMicroseconds(33_333),
    low_power_frame_interval: ?std.Io.Duration = .fromMicroseconds(33_333),
    thermal_frame_interval: ?std.Io.Duration = .fromMicroseconds(16_667),
    is_resizable: bool = true,
    is_minimizable: bool = true,
    display_id: ?DisplayId = null,
    window_background: WindowBackgroundAppearance = .@"opaque",
    app_id: ?SharedString = null,
    window_min_size: ?Size = null,
    window_decorations: ?WindowDecorations = null,
    icon: ?WindowIcon = null,
    tabbing_identifier: ?SharedString = null,
    use_display_p3: bool = false,

    pub fn clone(self: *const WindowOptions) WindowOptions {
        return cloneConfiguration(self.*);
    }

    pub fn deinit(self: *WindowOptions) void {
        releaseConfiguration(self);
        self.* = .{};
    }

    /// Combine the configured window limits. A required presentation or
    /// previously deferred scene bypasses all three. Animation-only demand
    /// is handled separately by the scene owner.
    pub fn minimumFrameInterval(
        self: *const WindowOptions,
        request: RequestFrameOptions,
        needs_present: bool,
        inactive_without_high_rate_input: bool,
        thermal_state: services.ThermalState,
        power_mode: services.PowerMode,
    ) ?std.Io.Duration {
        if (request.require_presentation or needs_present) return null;
        const limits = [_]?std.Io.Duration{
            if (inactive_without_high_rate_input and !request.bypass_inactive_throttling) self.inactive_frame_interval else null,
            if (power_mode == .low_power) self.low_power_frame_interval else null,
            if (thermal_state == .serious or thermal_state == .critical) self.thermal_frame_interval else null,
        };
        var longest: ?std.Io.Duration = null;
        for (limits) |limit| if (limit) |interval| {
            if (longest == null or interval.nanoseconds > longest.?.nanoseconds) longest = interval;
        };
        return longest;
    }

    /// Resolve initial placement and retain independent copies of backend
    /// parameters. cx follows the DisplaySet adapter in display.zig.
    pub fn toParams(self: *const WindowOptions, active: ?ActiveWindow, cx: anytype) WindowParams {
        const inherited = if (self.window_bounds == null) active else null;
        const target = self.display_id orelse if (inherited) |window| window.display_id else null;
        const monitor = display.resolveDisplay(target, cx);
        const id = if (monitor) |found| found.id else target;
        const previous = if (inherited) |window| (if (window.display_id == id) window.window_bounds else null) else null;
        const params: WindowParams = .{
            .window_bounds = self.window_bounds orelse defaultBounds(previous, monitor),
            .titlebar = self.titlebar,
            .kind = self.kind,
            .is_movable = self.is_movable,
            .app_owns_titlebar_drag = self.app_owns_titlebar_drag,
            .is_resizable = self.is_resizable,
            .is_minimizable = self.is_minimizable,
            .focus = self.focus,
            .show = self.show,
            .icon = self.icon,
            .display_id = id,
            .app_id = self.app_id,
            .window_min_size = self.window_min_size,
            .tabbing_identifier = self.tabbing_identifier,
            .use_display_p3 = self.use_display_p3,
        };
        return params.clone();
    }
};

/// Resolved inputs for a backend's openWindow operation. Frame limits,
/// requested decorations and background remain with the window owner.
pub const WindowParams = struct {
    window_bounds: WindowBounds,
    titlebar: ?TitlebarOptions,
    kind: WindowKind,
    is_movable: bool,
    app_owns_titlebar_drag: bool,
    is_resizable: bool,
    is_minimizable: bool,
    focus: bool,
    show: bool,
    icon: ?WindowIcon,
    display_id: ?DisplayId,
    app_id: ?SharedString,
    window_min_size: ?Size,
    tabbing_identifier: ?SharedString,
    use_display_p3: bool,

    pub fn clone(self: *const WindowParams) WindowParams {
        return cloneConfiguration(self.*);
    }

    pub fn deinit(self: *WindowParams) void {
        releaseConfiguration(self);
        self.* = undefined;
    }
};

fn cloneConfiguration(value: anytype) @TypeOf(value) {
    var copy = value;
    copy.kind = value.kind.clone();
    inline for (.{ "titlebar", "icon", "app_id", "tabbing_identifier" }) |field| {
        if (@field(value, field)) |v| @field(copy, field) = v.clone();
    }
    return copy;
}

fn releaseConfiguration(value: anytype) void {
    value.kind.deinit();
    inline for (.{ "titlebar", "icon", "app_id", "tabbing_identifier" }) |field| {
        if (@field(value, field)) |*v| v.deinit();
    }
}

/// Borrow-free subset of the active window used for cascading new windows.
pub const ActiveWindow = struct {
    display_id: ?DisplayId,
    window_bounds: WindowBounds,
};

/// Offset by 25 logical pixels on both axes when possible. On overflow
/// wrap just the affected axes, keeping the other base coordinate fixed.
pub fn defaultBounds(active: ?WindowBounds, monitor: ?display.DisplayInfo) WindowBounds {
    const fallback = Bounds{ .size = display.DEFAULT_WINDOW_SIZE };
    const screen = if (monitor) |m| m.visibleBounds() else fallback;
    const base = active orelse WindowBounds{ .windowed = if (monitor) |m| m.defaultBounds() else fallback };
    const bounds = base.getBounds();
    const proposed = Bounds.init(bounds.origin.add(.init(px(25), px(25))), bounds.size);
    const fits_x = proposed.right().cmp(screen.right()) != .gt;
    const fits_y = proposed.bottom().cmp(screen.bottom()) != .gt;
    return base.withOrigin(if (fits_x and fits_y) proposed.origin else .{
        .x = if (fits_x) bounds.origin.x else screen.origin.x,
        .y = if (fits_y) bounds.origin.y else screen.origin.y,
    });
}

test "window defaults, distinct visibility, decoration state and overlapping insets" {
    const opts: WindowOptions = .{};
    try testing.expect(opts.window_bounds == null and opts.titlebar.?.title == null);
    try testing.expect(opts.show and opts.focus and opts.is_movable and opts.is_resizable and opts.is_minimizable);
    try testing.expect(!opts.app_owns_titlebar_drag and !opts.use_display_p3 and opts.kind == .normal);
    try testing.expect(opts.window_background == .@"opaque" and opts.window_decorations == null);
    try testing.expectEqual(33_333_000, opts.inactive_frame_interval.?.toNanoseconds());
    try testing.expectEqual(33_333_000, opts.low_power_frame_interval.?.toNanoseconds());
    try testing.expectEqual(16_667_000, opts.thermal_frame_interval.?.toNanoseconds());
    try testing.expect(WindowVisibility.visible.isVisible() and !WindowVisibility.hidden.isVisible());
    const controls: WindowControls = .{};
    try testing.expect(controls.fullscreen and controls.maximize and controls.minimize and controls.window_menu);
    try testing.expect(!Tiling.isTiled(.{}));
    const decorations: Decorations = .{ .client = .{ .tiling = .tiled() } };
    try testing.expect(decorations.client.tiling.isTiled());
    try testing.expect(Tiling.isTiled(.{ .bottom = true }));
    const insets: WindowInsets = .{
        .safe_area = .{ .top = px(10), .right = px(20), .bottom = px(10), .left = px(8) },
        .ime = .{ .top = px(5), .right = px(20), .bottom = px(300), .left = px(10) },
        .corner_radii = .all(px(60)),
    };
    try testing.expect(insets.effective().eql(.{ .top = px(10), .right = px(20), .bottom = px(300), .left = px(10) }));
    try testing.expect(insets.eql(insets));
}

test "cascading wraps overflowing axes separately and retains restore mode" {
    const monitor: display.DisplayInfo = .{
        .id = .init(1),
        .bounds = .{ .size = .init(px(200), px(200)) },
        .visible_bounds = .init(.init(px(-10), px(10)), .init(px(110), px(90))),
    };
    for ([_][4]f32{
        .{ 25, 25, 50, 50 }, .{ 26, 25, -10, 25 }, .{ 25, 26, 25, 10 }, .{ 26, 26, -10, 10 },
    }) |coords| {
        const base: WindowBounds = .{ .maximized = .init(.init(px(coords[0]), px(coords[1])), .init(px(50), px(50))) };
        const positioned = defaultBounds(base, monitor);
        try testing.expect(positioned.maximized.origin.eql(.init(px(coords[2]), px(coords[3]))));
        try testing.expect(positioned.getBounds().size.eql(base.getBounds().size));
    }
    try testing.expect(defaultBounds(null, null).windowed.eql(.{ .size = display.DEFAULT_WINDOW_SIZE }));
    try testing.expect(WindowBounds.default.getBounds().eql(.{}));
}

test "explicit bounds ignore the active display and inherited bounds never cross displays" {
    const primary: display.DisplayInfo = .{ .id = .init(1), .bounds = .{ .size = .init(px(800), px(600)) } };
    const second: display.DisplayInfo = .{ .id = .init(2), .bounds = .{ .size = .init(px(900), px(700)) } };
    const cx: display.DisplaySet = .{ .displays = &.{ primary, second }, .primary = primary.id };
    const active: ActiveWindow = .{
        .display_id = second.id,
        .window_bounds = .{ .fullscreen = .{ .size = .init(px(500), px(400)) } },
    };
    var options = WindowOptions{};
    var inherited = options.toParams(active, cx);
    defer inherited.deinit();
    try testing.expectEqual(second.id, inherited.display_id.?);
    try testing.expect(inherited.window_bounds.fullscreen.origin.eql(.init(px(25), px(25))));
    options.display_id = .init(999);
    var fallback = options.toParams(active, cx);
    defer fallback.deinit();
    try testing.expectEqual(primary.id, fallback.display_id.?);
    try testing.expect(fallback.window_bounds.windowed.eql(primary.bounds));
    var unavailable = options.toParams(active, display.DisplaySet{});
    defer unavailable.deinit();
    try testing.expectEqual(options.display_id, unavailable.display_id);
    options.display_id = null;
    options.window_bounds = .centered(second.id, .init(px(200), px(100)), cx);
    var explicit = options.toParams(active, cx);
    defer explicit.deinit();
    try testing.expectEqual(primary.id, explicit.display_id.?);
    try testing.expect(explicit.window_bounds.eql(options.window_bounds.?));
}

test "backend parameters retain shared strings, layer configuration and icon after options release" {
    const allocator = testing.allocator;
    const name = "a heap backed long window title and identifier";
    var options = WindowOptions{};
    defer options.deinit();
    options.titlebar.?.title = try .init(allocator, name);
    options.app_id = options.titlebar.?.title.?.clone();
    options.tabbing_identifier = options.app_id.?.clone();
    options.kind = .{ .layer_shell = .{ .namespace = options.app_id.?.clone() } };
    options.app_owns_titlebar_drag = true;
    options.use_display_p3 = true;
    options.is_movable = false;
    const icon_size = geo.size(geo.DevicePixels.init(1), geo.DevicePixels.init(2));
    try testing.expectError(error.InvalidBgraBuffer, WindowIcon.init(allocator, icon_size, "123456789"));
    try testing.expectError(error.InvalidBgraBuffer, WindowIcon.init(allocator, .{}, ""));
    options.icon = try .init(allocator, icon_size, "12345678");
    var copy = options.clone();
    var params = copy.toParams(null, display.DisplaySet{});
    defer params.deinit();
    try testing.expect(copy.kind.eql(params.kind));
    copy.deinit();
    options.deinit();
    try testing.expect(params.titlebar.?.title.?.eqlStr(name) and params.app_id.?.eqlStr(name));
    try testing.expect(params.kind.layer_shell.namespace.eqlStr(name) and params.tabbing_identifier.?.eqlStr(name));
    try testing.expect(params.use_display_p3 and params.app_owns_titlebar_drag and !params.is_movable);
    try testing.expect(!params.icon.?.isSquare());
    try testing.expectEqualStrings("12345678", params.icon.?.pixels.asRef());
}

test "frame limits respect power, thermal pressure, bypass and disabled intervals" {
    const Duration = std.Io.Duration;
    const normal: WindowOptions = .{};
    for ([_]services.PowerMode{ .unknown, .balanced, .high_power, .low_power }) |mode| {
        const expected: ?Duration = if (mode == .low_power) .fromMicroseconds(33_333) else null;
        try testing.expectEqual(expected, normal.minimumFrameInterval(.{}, false, false, .nominal, mode));
        try testing.expectEqual(expected, normal.minimumFrameInterval(.{ .bypass_inactive_throttling = true }, false, true, .fair, mode));
        try testing.expectEqual(expected orelse Duration.fromMicroseconds(16_667), normal.minimumFrameInterval(.{}, false, false, .serious, mode).?);
    }
    // Exercise every subset of configured limits, including explicit zero.
    for (0..8) |mask| {
        const options = WindowOptions{
            .inactive_frame_interval = if (mask & 1 != 0) .zero else null,
            .thermal_frame_interval = if (mask & 2 != 0) .fromMilliseconds(15) else null,
            .low_power_frame_interval = if (mask & 4 != 0) .fromMilliseconds(30) else null,
        };
        const expected: ?Duration = options.low_power_frame_interval orelse options.thermal_frame_interval orelse options.inactive_frame_interval;
        try testing.expectEqual(expected, options.minimumFrameInterval(.{ .force_render = true }, false, true, .critical, .low_power));
        try testing.expect(options.minimumFrameInterval(.{ .require_presentation = true }, false, true, .critical, .low_power) == null);
        try testing.expect(options.minimumFrameInterval(.{}, true, true, .critical, .low_power) == null);
    }
    const custom: WindowOptions = .{ .inactive_frame_interval = .fromMilliseconds(100) };
    try testing.expectEqual(Duration.fromMilliseconds(100), custom.minimumFrameInterval(.{}, false, true, .serious, .low_power).?);
    try testing.expectEqual(Duration.fromMicroseconds(33_333), custom.minimumFrameInterval(.{ .bypass_inactive_throttling = true }, false, true, .serious, .low_power).?);
}

test "native popup requests retain the parent ID, offset and grab without opening a window" {
    const options = WindowOptions{
        .kind = .{ .anchored_popup = .{
            .parent = @fromBackingInt(0x1_0000_0001),
            .anchor_rect = .init(.init(px(30), px(40)), .init(px(50), px(20))),
            .anchor = .bottom_left,
            .gravity = .bottom_right,
            .offset = .init(px(-5), px(1)),
            .grab = true,
        } },
        .window_bounds = .{ .windowed = .{ .size = .init(px(200), px(120)) } },
        .titlebar = null,
        .focus = false,
        .show = false,
    };
    var params = options.toParams(null, display.DisplaySet{});
    defer params.deinit();
    try testing.expect(params.kind.eql(options.kind));
    try testing.expect(!params.show and !params.focus and params.titlebar == null);
    try testing.expectEqual(0x1_0000_0001, @backingInt(params.kind.anchored_popup.parent));
    try testing.expect(params.window_bounds.getBounds().size.eql(.init(px(200), px(120))));
}

test "BGRA icon adapter copies external image data once and subsequent clones share it" {
    const Image = struct {
        data: [4]u8,
        fn size(_: *const @This()) geo.Size(geo.DevicePixels) {
            return .init(.init(1), .init(1));
        }
        fn asBytes(self: *const @This()) []const u8 {
            return &self.data;
        }
    };
    var image = Image{ .data = .{ 20, 40, 80, 255 } };
    try testing.expectError(error.OutOfMemory, WindowIcon.fromImage(testing.failing_allocator, &image));
    var original = try WindowIcon.fromImage(testing.allocator, &image);
    var copy = original.clone();
    defer copy.deinit();
    const shared = original.pixels.asRef().ptr == copy.pixels.asRef().ptr;
    original.deinit();
    @memset(&image.data, 0);
    try testing.expect(shared and copy.isSquare());
    try testing.expectEqualSlices(u8, &.{ 20, 40, 80, 255 }, copy.pixels.asRef());
}
