//! Private display fixtures for linux_native/test.py (Xvfb and Weston) and
//! tools/freebsd/display.sh (Xvfb only). Neither renderer fixture injects
//! input, reads selections or depends on a logged-in user's session.
const std = @import("std");
const builtin = @import("builtin");
const t = std.testing;
const native = @import("../linux_native.zig");
const gpu = @import("../wgpu.zig");
const Window = @import("../window.zig").Window;
const linux = @import("../linux_platform.zig");
const p = @import("../platform.zig");
const g = @import("../geometry.zig");
const scene = @import("../scene.zig");
const font = @import("../font.zig");
const a = t.allocator;

fn env(comptime key: [:0]const u8) ![]const u8 {
    const value = std.c.getenv(key) orelse return error.IncompleteTestEnvironment;
    return std.mem.span(value);
}
const Session = struct {
    display: []const u8,
    runtime: []const u8,
    socket: ?[]const u8,
    library: []const u8,

    fn isolated(comptime with_wayland: bool) !Session {
        if (!@import("../linux_platform/unix.zig").desktop or !builtin.link_libc) return error.SkipZigTest;
        const root = env("ZGPUI_NATIVE_SANDBOX") catch return error.SkipZigTest;
        const runtime = try env("XDG_RUNTIME_DIR");
        const display = try env("DISPLAY");
        const socket: ?[]const u8 = if (with_wayland) try env("WAYLAND_DISPLAY") else null;
        if (socket) |name| {
            if (!std.mem.eql(u8, name, "wayland-zgpui-ci")) return error.NotIsolated;
        } else if (std.c.getenv("WAYLAND_DISPLAY") != null or
            !std.mem.eql(u8, try env("GPUI_TEST_COMPOSITOR"), "X11") or
            !std.mem.eql(u8, try env("GPUI_TEST_ISOLATED_DISPLAY"), display)) return error.NotIsolated;
        const library = try env("ZGPUI_WGPU_LIBRARY");
        const authority = try env("XAUTHORITY");
        if (!std.fs.path.isAbsolute(root) or !std.mem.startsWith(u8, std.fs.path.basename(root), "zgpui-linux-") or
            !std.mem.eql(u8, std.fs.path.dirname(runtime) orelse "", root) or
            !std.mem.eql(u8, std.fs.path.dirname(try env("HOME")) orelse "", root) or
            !std.mem.eql(u8, std.fs.path.dirname(authority) orelse "", root) or !std.mem.eql(u8, std.fs.path.basename(authority), "authority") or
            !std.fs.path.isAbsolute(library) or display.len < 2 or display[0] != ':' or
            std.c.getenv("WAYLAND_SOCKET") != null or std.c.getenv("DBUS_SESSION_BUS_ADDRESS") != null) return error.NotIsolated;
        for (display[1..]) |ch| if (!std.ascii.isDigit(ch)) return error.NotIsolated;
        return .{ .display = display, .runtime = runtime, .socket = socket, .library = library };
    }
    fn environment(self: Session, backend: linux.Backend) linux.Environment {
        return .{ .xdg_runtime_dir = self.runtime, .x11_display = self.display, .wayland_display = if (backend == .wayland) self.socket else null };
    }
    fn options(self: Session) native.Options {
        return .{
            .environment = .{},
            .enable_xim = false,
            .wayland_desktop_files = false,
            .desktop_services = false,
            .keyring = false,
            .dispatcher = .{ .workers = 2 },
            .graphics = .{ .library_path = self.library, .backends = gpu.abi.WGPUInstanceBackend_Vulkan },
        };
    }
};

fn transition(platform: p.Platform, desktop: *native.Desktop, request: p.types.WindowingRequest) !void {
    var result = platform.requestWindowing(request);
    defer result.deinit();
    const deadline = std.Io.Timestamp.now(t.io, .awake).addDuration(.fromSeconds(10));
    while (!result.isReady()) {
        if (std.Io.Timestamp.now(t.io, .awake).toNanoseconds() >= deadline.toNanoseconds()) return error.ModeSwitchTimeout;
        try desktop.backend.dispatchOnce(.fromMilliseconds(50));
    }
    try result.poll(.noop).ready;
}

const Capture = struct {
    handle: p.PlatformWindow,
    scene: *const p.Scene,
    draw_requested: bool = true,
    ticks: usize = 0,
    fn tick(self: *Capture, request: p.types.RequestFrameOptions) void {
        self.ticks += 1;
        if (self.draw_requested or request.require_presentation or request.force_render) {
            self.draw_requested = self.handle.draw(self.scene) == .deferred;
        }
    }
    fn present(self: *Capture, desktop: *native.Desktop) !void {
        const before = desktop.graphics.presented_frames;
        self.draw_requested = true;
        try self.handle.scheduleFrame();
        const deadline = std.Io.Timestamp.now(t.io, .awake).addDuration(.fromSeconds(15));
        while (desktop.graphics.presented_frames == before) {
            if (std.Io.Timestamp.now(t.io, .awake).toNanoseconds() >= deadline.toNanoseconds()) return error.PresentationTimeout;
            try desktop.backend.dispatchOnce(.fromMilliseconds(50));
        }
    }
};

fn glyphForFrame(text: p.PlatformTextSystem, window: p.PlatformWindow, frame: *p.Scene) !void {
    const id = try text.fontId(.{ .family = "IBM Plex Sans" });
    const glyph = (try text.glyphForChar(id, 'A')) orelse return error.TestFontMissing;
    var line = try text.layoutLine(a, "A", g.px(16), &.{.{ .font_id = id, .len = 1 }});
    defer line.deinit(a);
    try t.expect(line.width.value > 0);
    try t.expectEqual(glyph, line.runs.items[0].glyphs.items()[0].id);
    const params = font.RenderGlyphParams{ .font_id = id, .glyph_id = glyph, .font_size = g.px(16), .scale_factor = 1 };
    var raster = try text.rasterizeGlyph(a, params, try text.glyphRasterBounds(params));
    defer raster.deinit(a);
    const atlas = window.spriteAtlas();
    const tile = (try atlas.getOrInsertWith(.{ .glyph = params }, .borrowed(&.{ .size = raster.size, .bytes = raster.data }))) orelse return error.GlyphUploadFailed;
    try t.expect(atlas.contains(.{ .glyph = params }));
    const rect = g.Bounds(g.ScaledPixels).init(.init(.init(40), .init(10)), .init(.init(@floatFromInt(raster.size.width.value)), .init(@floatFromInt(raster.size.height.value))));
    try frame.insertPrimitive(scene.MonochromeSprite{ .tile = tile, .bounds = rect, .content_mask = .{ .bounds = rect }, .color = .white() });
}

// Native callbacks can arrive after an application window closes. The
// platform's real typed handler must consume these edits without forwarding
// them to a dead editor or taking ownership of the application context.
const ClosedEditor = struct {
    const Editor = @This();
    const Range = @import("../input.zig").UTF16Range;
    dropped: *bool,
    pub fn deinit(self: *Editor) void {
        std.debug.assert(!self.dropped.*);
        self.dropped.* = true;
    }
    pub fn selectedTextRange(_: *Editor, _: bool, _: anytype, _: anytype) noreturn {
        unreachable;
    }
    pub fn markedTextRange(_: *Editor, _: anytype, _: anytype) noreturn {
        unreachable;
    }
    pub fn textForRange(_: *Editor, _: std.mem.Allocator, _: Range, _: *?Range, _: anytype, _: anytype) noreturn {
        unreachable;
    }
    pub fn replaceTextInRange(_: *Editor, _: ?Range, _: []const u8, _: anytype, _: anytype) noreturn {
        unreachable;
    }
    pub fn replaceAndMarkTextInRange(_: *Editor, _: ?Range, _: []const u8, _: ?Range, _: anytype, _: anytype) noreturn {
        unreachable;
    }
    pub fn unmarkText(_: *Editor, _: anytype, _: anytype) noreturn {
        unreachable;
    }
    pub fn boundsForRange(_: *Editor, _: Range, _: anytype, _: anytype) noreturn {
        unreachable;
    }
    pub fn characterIndexForPoint(_: *Editor, _: p.Point, _: anytype, _: anytype) noreturn {
        unreachable;
    }
};
fn detachedHandler(dropped: *bool) !p.AnyInputHandler {
    var handler = Window.PlatformInputHandler.init(.{ .owner = null }, try .init(a, ClosedEditor{ .dropped = dropped }));
    errdefer handler.deinit();
    return .init(a, handler);
}

test "linux native policy both input bridges safely ignore late events after the editor closes" {
    var dropped = false;
    {
        var token = try detachedHandler(&dropped);
        defer token.deinit();
        const x = @import("../x11.zig").InputBridge.forHandler(Window.PlatformInputHandler);
        const wl = @import("../wayland.zig").InputBridge.forHandler(Window.PlatformInputHandler);
        try x.edit(token, .{ .insert = "漢" });
        try wl.edit(token, .{ .mark = .{ .text = "字" } });
        try x.edit(token, .unmark);
        try wl.edit(token, .delete);
        try t.expect(x.area(token) == null and wl.area(token) == null);
        try t.expect(!dropped);
    }
    try t.expect(dropped);
}

fn exerciseInput(desktop: *native.Desktop, window: p.PlatformWindow, backend: linux.Backend) !void {
    var dropped = false;
    window.setInputHandler(try detachedHandler(&dropped));
    {
        var token = window.takeInputHandler() orelse return error.MissingInputHandler;
        defer token.deinit();
        try t.expect(window.takeInputHandler() == null);
        try t.expect(token.get(Window.PlatformInputHandler) != null);
        switch (backend) {
            .x11 => {
                try desktop.x_options.input.edit(token, .{ .mark = "composition" });
                try t.expect(desktop.x_options.input.area(token) == null);
            },
            .wayland => {
                try desktop.wl_config.input_bridge.edit(token, .{ .mark = .{ .text = "composition" } });
                try t.expect(desktop.wl_config.input_bridge.area(token) == null);
            },
        }
        try t.expect(!dropped);
    }
    try t.expect(dropped);
}

// As in GPUI's platform/display_tests.rs::check_pixels, read back from the
// server over an independent connection. A successful present and an
// offscreen render alone do not prove that the window contains the scene.
fn verifyXvfbWindow(desktop: *native.Desktop, capture: *Capture, id: u32) !void {
    const x = @import("../x11/native.zig");
    const Image = struct {
        const Reply = opaque {};
        extern fn xcb_get_image(*x.Connection, u8, u32, i16, i16, u16, u16, u32) x.Cookie;
        extern fn xcb_get_image_reply(*x.Connection, x.Cookie, ?*?*anyopaque) ?*Reply;
        extern fn xcb_get_image_data(*const Reply) [*]const u8;
        extern fn xcb_get_image_data_length(*const Reply) c_int;
    };
    const display = std.c.getenv("DISPLAY") orelse return error.NoDisplay;
    const conn = x.xcb_connect(display, null) orelse return error.ConnectionFailed;
    defer x.xcb_disconnect(conn);
    if (x.xcb_connection_has_error(conn) != 0) return error.ConnectionFailed;
    const deadline = std.Io.Timestamp.now(t.io, .awake).addDuration(.fromSeconds(5));
    while (true) {
        // Z_PIXMAP, one pixel inside the red quad on this 24-bit Xvfb.
        const cookie = Image.xcb_get_image(conn, 2, id, 8, 8, 1, 1, 0xffffffff);
        const reply = Image.xcb_get_image_reply(conn, cookie, null) orelse return error.WindowReadbackFailed;
        defer std.c.free(reply);
        if (Image.xcb_get_image_data_length(reply) < 3) return error.ShortPixel;
        const bgr = Image.xcb_get_image_data(reply)[0..3];
        if (std.mem.eql(u8, bgr, &.{ 0, 0, 255 })) return;
        if (std.Io.Timestamp.now(t.io, .awake).toNanoseconds() >= deadline.toNanoseconds()) {
            std.debug.print("Xvfb window pixel BGR {any}\n", .{bgr});
            return error.WindowReadbackTimeout;
        }
        try capture.present(desktop);
    }
}

fn exercise(desktop: *native.Desktop, platform: p.Platform, backend: linux.Backend) !void {
    try t.expectEqualStrings(if (backend == .x11) "X11" else "Wayland", platform.compositorName());
    try t.expect(platform.displays().len > 0);
    var frame = p.Scene.init(a);
    defer frame.deinit();
    const size = g.Size(g.Pixels).init(g.px(160), g.px(96));
    const opts = p.types.WindowOptions{ .window_bounds = .{ .windowed = .{ .size = size } }, .app_id = .newStatic("org.zgpui.IsolatedTest") };
    var params = opts.toParams(null, platform.displayContext());
    defer params.deinit();
    var capture: Capture = undefined;
    var window = try platform.openWindow(@fromBackingInt(1), params);
    defer window.deinit();
    try t.expectEqual(@as(usize, 1), desktop.graphics.windows);
    const current = desktop.graphics.context.?;
    try t.expect(!current.deviceLost());
    const handle = try window.windowHandle();
    try t.expect(if (backend == .x11) handle == .x11 else handle == .wayland);
    var specs = (try window.gpuSpecs()) orelse return error.MissingSpecs;
    defer specs.deinit();
    try t.expect(specs.device_name.len != 0);
    try t.expectEqualStrings("Vulkan", specs.driver_name);
    try t.expect(specs.is_software_emulated);
    const b = g.Bounds(g.ScaledPixels).init(.{}, .init(.init(31), .init(21)));
    try frame.insertPrimitive(scene.Quad{ .bounds = b, .content_mask = .{ .bounds = b }, .background = .{ .solid = .red() } });
    try glyphForFrame(platform.textSystem(), window, &frame);
    try frame.finish();

    try exerciseInput(desktop, window, backend);
    capture = .{ .handle = window, .scene = &frame };
    window.onRequestFrame(.init(&capture, Capture.tick));
    try window.mapWindow();
    try capture.present(desktop);
    try capture.present(desktop);
    try t.expect(capture.ticks >= 2);
    if (builtin.os.tag == .freebsd and backend == .x11) try verifyXvfbWindow(desktop, &capture, @intCast(handle.x11.window));
    var image = try window.renderToImage(&frame);
    defer image.deinit();
    try t.expect(image.dimensions.width.value >= 64 and image.dimensions.height.value >= 32);
    const pixels = std.mem.bytesAsSlice([4]u8, image.data);
    try t.expectEqual([4]u8{ 0, 0, 255, 255 }, pixels[0]);
    const stride = image.dimensions.width.toUsize();
    var has_glyph = false;
    for (10..32) |y| for (pixels[y * stride + 40 ..][0..24]) |pixel| {
        if (pixel[0] > 0 and pixel[1] > 0 and pixel[2] > 0) has_glyph = true;
    };
    try t.expect(has_glyph);
    {
        const count = desktop.graphics.devices_created;
        var other = try platform.openWindow(@fromBackingInt(2), params);
        defer other.deinit();
        try t.expectEqual(count, desktop.graphics.devices_created);
        try t.expectEqual(@as(usize, 2), desktop.graphics.windows);
        try t.expectEqual(current, desktop.graphics.context.?);
        try t.expect(window.spriteAtlas().ptr != other.spriteAtlas().ptr);
    }
    try t.expectEqual(@as(usize, 1), desktop.graphics.windows);
    var denied = platform.requestWindowing(.headless);
    defer denied.deinit();
    try t.expectError(error.WindowsOpen, denied.poll(.noop).ready);
    std.debug.print("{s} {s} {s} on {s}, {d} frames, two windows, text and BGRA readback verified.\n", .{ if (builtin.os.tag == .freebsd) "FreeBSD" else "Linux", platform.compositorName(), specs.driver_name, specs.device_name, capture.ticks });
}

// Capture a native handle, release its platform and then render offscreen.
// Neither backend may destroy GPU objects or disconnect the display early.
fn windowOutlivesPlatform(session: Session, backend: linux.Backend) !void {
    var options = session.options();
    options.environment = session.environment(backend);
    var window = blk: {
        var platform = try native.visualTestPlatform(a, t.io, options);
        defer platform.deinit();
        const opts = p.types.WindowOptions{ .window_bounds = .{ .windowed = .{ .size = .init(g.px(80), g.px(64)) } } };
        var params = opts.toParams(null, platform.displayContext());
        defer params.deinit();
        break :blk try platform.openWindow(@fromBackingInt(3), params);
    };
    defer window.deinit();
    const handle = try window.windowHandle();
    try t.expect(if (backend == .x11) handle == .x11 else handle == .wayland);
    var frame = p.Scene.init(a);
    defer frame.deinit();
    try frame.finish();
    var pixels = try window.renderToImage(&frame);
    defer pixels.deinit();
    try t.expect(pixels.data.len != 0);
}

test "linux native isolated Xvfb and Weston share renderer per display and switch through headless" {
    if (!@import("../linux_platform/unix.zig").desktop or !builtin.link_libc) return error.SkipZigTest;
    try exerciseSession(try Session.isolated(true), &.{ .x11, .wayland });
    std.debug.print("ZGPUI_LINUX_NATIVE_PASS\n", .{});
}

test "FreeBSD isolated Xvfb Vulkan presentation and native window lifetime" {
    if (builtin.os.tag != .freebsd or !builtin.link_libc or std.c.getenv("GPUI_TEST_COMPOSITOR") == null) return error.SkipZigTest;
    try exerciseSession(try Session.isolated(false), &.{.x11});
    std.debug.print("ZGPUI_FREEBSD_X11_PASS\n", .{});
}

fn exerciseSession(session: Session, backends: []const linux.Backend) !void {
    const desktop = try native.Desktop.create(a, t.io, .all(), session.options());
    var owner = desktop.intoPlatform() catch |err| {
        desktop.deinit();
        return err;
    };
    var platform = owner.clone();
    defer platform.deinit();
    owner.deinit();
    try desktop.backend.connectInitially();
    try t.expectEqualStrings("headless", platform.compositorName());
    try platform.textSystem().addFonts(&.{@embedFile("../linux_text/fixtures/plex/IBMPlexSans-Regular.ttf")});
    for (backends) |backend| {
        try transition(platform, desktop, .{ .windowed = session.environment(backend) });
        try exercise(desktop, platform, backend);
        try t.expectEqual(@as(usize, 0), desktop.graphics.windows);
        try t.expect(desktop.graphics.context == null);
        try transition(platform, desktop, .headless);
        try t.expectEqualStrings("headless", platform.compositorName());
    }
    try t.expectEqual(@as(u64, backends.len), desktop.graphics.devices_created);
    try t.expect(desktop.graphics.presented_frames >= backends.len * 2);
    try t.expectError(error.NoAllowedDisplay, native.visualTestPlatform(a, t.io, session.options()));
    for (backends) |backend| try windowOutlivesPlatform(session, backend);
}
