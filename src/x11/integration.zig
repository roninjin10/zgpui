//! Linux CI tests for the Apache-2.0 Zig rewrite of
//! gpui_platform_linux/src/linux/x11/{client,window,clipboard}.rs.
//! Use a disposable Xvfb, for example
//! xvfb-run -a sh -c 'GPUI_TEST_COMPOSITOR=X11 GPUI_TEST_ISOLATED_DISPLAY="$DISPLAY" zig test src/x11.zig -j2 -lc -lX11 -lX11-xcb -lxcb -lxcb-dri3 -lXi -lXext -lXcursor -lXrandr -lxkbcommon -lxkbcommon-x11'
//! The tests never fall back to DISPLAY or read preexisting selections.
const std = @import("std");
const p = @import("../platform.zig");
const t = p.types;
const input = @import("../interactive.zig");
const clip = @import("../clipboard.zig");
const n = @import("native.zig");
const x = @import("../x11.zig");
const a = std.testing.allocator;
const expect = std.testing.expect;
const Field = struct {
    typed: usize = 0,
    pub fn markedTextRange(_: *@This()) ?usize {
        return null;
    }
    pub fn selectedTextRange(_: *@This(), _: bool) ?struct { range: usize } {
        return .{ .range = 0 };
    }
    pub fn boundsForRange(_: *@This(), _: usize) ?p.Bounds {
        return .{};
    }
    pub fn replaceTextInRange(self: *@This(), _: ?usize, text: []const u8) !void {
        self.typed += text.len;
    }
    pub fn commitTextOnPointerPress(self: *@This(), text: []const u8) !void {
        self.typed += text.len;
    }
    pub fn unmarkText(self: *@This()) void {
        self.typed = 0;
    }
    pub fn replaceAndMarkTextInRange(self: *@This(), _: ?usize, text: []const u8, _: ?usize) !void {
        self.typed = text.len;
    }
};
const Fixture = struct {
    atlas: @import("../atlas.zig").HeadlessAtlas,
    size: p.DeviceSize = .{},
    failed: bool = false,
    transparent: bool = false,
    destroyed: usize = 0,
    frames: usize = 0,
    draws: usize = 0,
    recovered: usize = 0,
    keys: usize = 0,
    closed: usize = 0,
    allow_close: bool = false,
    device_lost: bool = false,
    dual_source: bool = true,
    fn get(ptr: *anyopaque) *Fixture {
        return @ptrCast(@alignCast(ptr));
    }
    fn create(ptr: ?*anyopaque, surface: x.Surface) !x.Renderer {
        const self = get(ptr.?);
        if (self.failed) return error.RendererFailed;
        self.size = surface.size;
        return .{ .context = self, .destroy = destroy, .resize = resize, .transparency = transparency, .draw = draw, .atlas = sprites, .max_texture_size = 4096, .dual_source_blending = true, .query_dual_source_blending = dualSource, .device_lost = lost, .recover = recover };
    }
    fn destroy(ptr: *anyopaque) void {
        get(ptr).destroyed += 1;
    }
    fn resize(ptr: *anyopaque, size: p.DeviceSize) void {
        get(ptr).size = size;
    }
    fn transparency(ptr: *anyopaque, on: bool) void {
        get(ptr).transparent = on;
    }
    fn draw(ptr: *anyopaque, _: *const p.Scene) t.DrawOutcome {
        get(ptr).draws += 1;
        return .presented;
    }
    fn sprites(ptr: *anyopaque) p.PlatformAtlas {
        return get(ptr).atlas.platform();
    }
    fn dualSource(ptr: *anyopaque) bool {
        return get(ptr).dual_source;
    }
    fn lost(ptr: *anyopaque) bool {
        return get(ptr).device_lost;
    }
    fn recover(ptr: *anyopaque, _: x.Surface) !void {
        get(ptr).device_lost = false;
        get(ptr).dual_source = false;
        get(ptr).recovered += 1;
    }
    fn frame(self: *Fixture, _: t.RequestFrameOptions) void {
        self.frames += 1;
    }
    fn shouldClose(self: *Fixture) bool {
        return self.allow_close;
    }
    fn onClose(self: *Fixture) void {
        self.closed += 1;
    }
    fn onInput(self: *Fixture, value: *const input.PlatformInput) p.DispatchEventResult {
        if (value.* == .key_down) self.keys += 1;
        return .{};
    }
    fn options(self: *Fixture) x.Options {
        return .{ .input = .forHandler(Field), .renderer = .{ .context = self, .create = create }, .enable_xim = false };
    }
};
fn displayName() ![:0]const u8 {
    const compositor = std.mem.span(n.getenv("GPUI_TEST_COMPOSITOR") orelse return error.SkipZigTest);
    if (!std.mem.eql(u8, compositor, "X11")) return error.SkipZigTest;
    const name = std.mem.span(n.getenv("GPUI_TEST_ISOLATED_DISPLAY") orelse return error.SkipZigTest);
    const display = std.mem.span(n.getenv("DISPLAY") orelse return error.MissingTestDisplay);
    if (!std.mem.eql(u8, name, display)) return error.NotIsolated;
    if (name.len < 2 or name[0] != ':') return error.InvalidTestDisplay;
    for (name[1..]) |ch| if (!std.ascii.isDigit(ch) and ch != '.') return error.InvalidTestDisplay;
    return name;
}
fn flush(client: x.X11Client) !void {
    const poll = try client.prepare();
    var fd = [_]n.Poll{.{ .fd = poll.fd }};
    _ = n.poll(&fd, 1, if (poll.timeout) |d| @intCast(@min(10, d.toMilliseconds())) else 10);
    try client.dispatch(fd[0].revents);
}

test "Xvfb checked window setup, event pump, frame lifecycle and renderer recovery" {
    if (!@import("../linux_platform/unix.zig").desktop) return error.SkipZigTest;
    const name = try displayName();
    var fixture = Fixture{ .atlas = try .init(a) };
    defer fixture.atlas.deinit();
    var client = try x.X11Client.init(a, std.testing.io, name, fixture.options());
    defer client.deinit();
    try expect(client.displays().len != 0);
    const opts = t.WindowOptions{ .window_bounds = .{ .windowed = .{ .size = .init(.init(280), .init(200)) } } };
    var params = opts.toParams(null, t.DisplaySet{});
    defer params.deinit();
    fixture.failed = true;
    try std.testing.expectError(error.RendererFailed, client.openWindow(@fromBackingInt(1), params));
    try expect(!client.hasWindows());
    fixture.failed = false;
    {
        var window = try client.openWindow(@fromBackingInt(2), params);
        defer window.deinit();
        try expect(client.hasWindows());
        try expect(window.visibility() == .hidden);
        window.onRequestFrame(.init(&fixture, Fixture.frame));
        window.onShouldClose(.init(&fixture, Fixture.shouldClose));
        window.onClose(.init(&fixture, Fixture.onClose));
        window.onInput(.init(&fixture, Fixture.onInput));
        window.setInputHandler(try .init(a, Field{}));
        try window.setTitle("test 漢字");
        window.setAppId("gpui-x11-test");
        try window.mapWindow();
        for (0..100) |_| {
            try flush(client);
            if (fixture.frames != 0) break;
        }
        try expect(fixture.frames != 0 and window.visibility() == .visible);
        const id: u32 = @intCast((try window.windowHandle()).x11.window);
        const state = client.state;
        const title = n.property(state.c, id, state.atoms._NET_WM_NAME, state.atoms.UTF8_STRING, false) orelse return error.MissingTitle;
        defer n.free(title);
        try std.testing.expectEqualStrings("test 漢字", title.bytes());
        window.setBackgroundAppearance(.transparent);
        try expect(fixture.transparent);
        try window.resize(.init(.init(360), .init(260)));
        for (0..100) |_| {
            try flush(client);
            if (@abs(window.contentSize().width.value - 360) < 1) break;
        }
        try expect(@abs(window.contentSize().width.value - 360) < 1);
        try expect(fixture.size.eql(window.contentSize().toDevicePixels(window.scaleFactor())));
        var scene = p.Scene.init(a);
        defer scene.deinit();
        try expect(window.isSubpixelRenderingSupported());
        fixture.device_lost = true;
        try expect(window.draw(&scene) == .deferred);
        try expect(fixture.recovered == 1 and fixture.draws == 0);
        try expect(!window.isSubpixelRenderingSupported());
        try expect(window.draw(&scene) == .presented);
        try expect(fixture.recovered == 1 and fixture.draws == 1);
        const key = extern struct {
            kind: u8 = 2,
            code: u8 = 38,
            seq: u16 = 0,
            time: u32 = 1,
            root: u32,
            window: u32,
            child: u32 = 0,
            coords: [4]i16 = @splat(0),
            mask: u16 = 0,
            same: u8 = 1,
            pad: u8 = 0,
        }{ .root = state.screens[state.primary].root, .window = id };
        try n.check(state.c, n.xcb_send_event_checked(state.c, 0, id, 1, &key));
        for (0..50) |_| {
            try flush(client);
            if (fixture.keys > 0) break;
        }
        try expect(fixture.keys == 1);
        var handler = window.takeInputHandler() orelse return error.NoHandler;
        defer handler.deinit();
        try expect(handler.get(Field).?.typed != 0);
        const data = [_]u32{ state.atoms.WM_DELETE_WINDOW, 0, 0, 0, 0 };
        try n.message(state.c, id, id, 0, state.atoms.WM_PROTOCOLS, data);
        try flush(client);
        try expect(fixture.closed == 0);
        fixture.allow_close = true;
        try n.message(state.c, id, id, 0, state.atoms.WM_PROTOCOLS, data);
        for (0..50) |_| {
            try flush(client);
            if (fixture.closed != 0) break;
        }
        try expect(fixture.closed == 1);
    }
    try expect(fixture.closed == 1 and fixture.destroyed == 1 and !client.hasWindows());
}

test "Xvfb external clipboard, INCR, PRIMARY, image and local metadata" {
    if (!@import("../linux_platform/unix.zig").desktop) return error.SkipZigTest;
    const name = try displayName();
    const d = n.XOpenDisplay(name.ptr) orelse return error.ConnectFailed;
    defer _ = n.XCloseDisplay(d);
    const c = n.XGetXCBConnection(d) orelse return error.XcbUnavailable;
    const root: u32 = @intCast(n.XRootWindow(d, n.XDefaultScreen(d)));
    const atoms = try n.Atoms.init(c);
    if (try n.owner(c, atoms.CLIPBOARD) != 0 or try n.owner(c, 1) != 0 or try n.owner(c, atoms.CLIPBOARD_MANAGER) != 0) return error.TestDisplayInUse;
    const owner = try x.Clipboard.init(a, std.testing.io, name, root, atoms);
    defer owner.deinit();
    const other = try x.Clipboard.init(a, std.testing.io, name, root, atoms);
    defer {
        other.startHandover();
        x.waitForClipboardHandovers();
    }
    try owner.set(.standard, try clip.ClipboardItem.newStringWithMetadata(a, "fixture", "meta"), .none);
    try owner.set(.primary, try clip.ClipboardItem.newString(a, "selection"), .none);
    try expect(owner.isOwner(.standard) and owner.isOwner(.primary));
    var local = (try owner.getAny(.standard, &.{})).?;
    defer local.deinit();
    try std.testing.expectEqualStrings("meta", local.metadata().?);
    var external = (try other.getAny(.standard, &.{})).?;
    defer external.deinit();
    try expect(external.metadata() == null);
    try std.testing.expectEqualStrings("fixture", external.entries()[0].string.text());
    var primary = (try other.getAny(.primary, &.{})).?;
    defer primary.deinit();
    try std.testing.expectEqualStrings("selection", primary.entries()[0].string.text());
    const large = try a.alloc(u8, 600000);
    defer a.free(large);
    @memset(large, 'Z');
    try owner.set(.standard, try clip.ClipboardItem.newString(a, large), .none);
    var incremental = (try other.getAny(.standard, &.{})).?;
    defer incremental.deinit();
    try std.testing.expectEqualSlices(u8, large, incremental.entries()[0].string.text());
    var image = try clip.Image.fromBytes(a, .PNG, "\x89PNG\r\n\x1a\n");
    defer image.deinit();
    try other.set(.standard, try clip.ClipboardItem.newImage(a, &image), .none);
    try expect(!owner.isOwner(.standard));
    var received = (try owner.getAny(.standard, &.{})).?;
    defer received.deinit();
    try expect(image.eql(received.entries()[0].image));
}
