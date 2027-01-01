//! Linux integration tests of the Zig rewrite under Apache-2.0 of
//! crates/gpui_platform_linux/src/linux/wayland/{client,window}.rs.
//! The harness must supply a private Weston socket with wl_seat v5+ via
//! ZGPUI_TEST_WESTON_SOCKET. Never fall back to a desktop's WAYLAND_DISPLAY.
const std = @import("std");
const p = @import("../platform.zig");
const geo = @import("../geometry.zig");
const atlas = @import("../atlas.zig");
const c = @import("client.zig");
const window = @import("window.zig");
const w = @import("protocol.zig");
const n = @import("native.zig");
const sys = @import("../linux_platform/unix.zig").system;
const expect = std.testing.expect;
extern fn getenv([*:0]const u8) ?[*:0]const u8;

/// Present the empty test scene with real ARGB wl_shm buffers. Destroying
/// the proxy after commit leaves the compositor's mapping alive until release.
const TestSurface = struct {
    allocator: std.mem.Allocator,
    config: window.RenderConfig,
    atlas: atlas.HeadlessAtlas,
    bgr: bool = false,
    presents: usize = 0,
    fn create(_: ?*anyopaque, a: std.mem.Allocator, config: window.RenderConfig) !window.Renderer {
        const self = try a.create(TestSurface);
        errdefer a.destroy(self);
        self.* = .{ .allocator = a, .config = config, .atlas = try .init(a) };
        return .{ .context = self, .atlas = self.atlas.platform(), .max_texture_size = 4096, .destroy = destroy, .resize = resize, .transparency = transparency, .subpixel_bgr = subpixel, .draw = draw };
    }
    fn get(raw: *anyopaque) *TestSurface {
        return @ptrCast(@alignCast(raw));
    }
    fn destroy(raw: *anyopaque) void {
        const self = get(raw);
        self.atlas.deinit();
        self.allocator.destroy(self);
    }
    fn resize(raw: *anyopaque, size: p.DeviceSize) void {
        get(raw).config.size = size;
    }
    fn transparency(raw: *anyopaque, value: bool) void {
        get(raw).config.transparent = value;
    }
    fn subpixel(raw: *anyopaque, value: bool) void {
        get(raw).bgr = value;
    }
    fn draw(raw: *anyopaque, scene: *const p.Scene) !bool {
        const self = get(raw);
        try expect(scene.layer_primitives.items.len == 0);
        const size = self.config.size;
        const width = size.width.value;
        const height = size.height.value;
        if (width <= 0 or height <= 0 or width > 4096 or height > 4096) return error.InvalidTestSize;
        const pixels = try self.allocator.alloc(u8, @intCast(width * height * 4));
        defer self.allocator.free(pixels);
        @memset(pixels, if (self.config.transparent) 0 else 255);
        const buffer = try n.createBuffer(@ptrCast(self.config.shm), width, height, pixels);
        defer w.release(buffer, 0);
        const surface: w.Obj = @ptrCast(self.config.surface);
        w.send(surface, 1, &.{ .{ .o = buffer }, .{ .i = 0 }, .{ .i = 0 } });
        w.send(surface, 2, &.{ .{ .i = 0 }, .{ .i = 0 }, .{ .i = width }, .{ .i = height } });
        w.send(surface, 6, &.{});
        self.presents += 1;
        return true;
    }
};
const Capture = struct {
    handle: p.PlatformWindow,
    scene: p.Scene,
    count: usize = 0,
    closed: bool = false,
    fn tick(self: *Capture, request: p.types.RequestFrameOptions) void {
        self.count += 1;
        if (self.count == 1 or request.force_render or request.require_presentation) _ = self.handle.draw(&self.scene);
    }
    fn close(self: *Capture) void {
        self.closed = true;
    }
    fn wait(self: *Capture, client: c.WaylandClient, count: usize) !void {
        return self.waitFor(client, count, null);
    }
    fn waitFor(self: *Capture, client: c.WaylandClient, count: usize, size: ?p.Size) !void {
        const deadline = n.now().addDuration(.fromSeconds(5));
        while (self.count < count or (size != null and !self.handle.contentSize().eql(size.?))) {
            if (n.now().nanoseconds >= deadline.nanoseconds) return error.FrameTimeout;
            const poll = try client.prepare();
            var list = [_]sys.pollfd{.{ .fd = poll.fd, .events = poll.events, .revents = 0 }};
            const ms = if (poll.timeout) |limit| std.math.clamp(limit.toMilliseconds(), 0, 100) else 100;
            const result = sys.poll(&list, 1, @intCast(ms));
            try client.dispatch(if (sys.errno(result) == .SUCCESS) list[0].revents else 0);
        }
    }
};

fn isolatedEnvironment() !n.Environment {
    if (getenv("ZGPUI_TEST_WESTON_SOCKET")) |raw| {
        const socket = std.mem.span(raw);
        if (socket.len == 0 or socket[0] != '/') return error.ExpectedPrivateAbsoluteSocket;
        return .{ .wayland_display = socket };
    }
    const compositor = std.mem.span(getenv("GPUI_TEST_COMPOSITOR") orelse return error.SkipZigTest);
    if (!std.mem.eql(u8, compositor, "Wayland")) return error.SkipZigTest;
    const expected = std.mem.span(getenv("GPUI_TEST_ISOLATED_DISPLAY") orelse return error.SkipZigTest);
    const actual = std.mem.span(getenv("WAYLAND_DISPLAY") orelse return error.MissingDisplay);
    if (expected.len == 0 or !std.mem.eql(u8, actual, expected) or getenv("WAYLAND_SOCKET") != null) return error.NotIsolated;
    return .{ .wayland_display = expected, .xdg_runtime_dir = if (getenv("XDG_RUNTIME_DIR")) |path| std.mem.span(path) else null };
}

test "Wayland headless Weston maps a real toplevel, frame callback and popup" {
    const env = try isolatedEnvironment();
    const a = std.testing.allocator;
    var client = try c.WaylandClient.init(a, .{ .environment = env, .desktop_files = false, .renderer = .{ .create = TestSurface.create } });
    defer client.deinit();
    try expect(!client.hasWindows());
    try expect(client.displays().len > 0);
    const options: p.types.WindowOptions = .{ .window_bounds = .{ .windowed = .{ .size = .init(geo.px(128), geo.px(96)) } }, .app_id = .newStatic("org.gpui.test") };
    var params = options.toParams(null, p.types.DisplaySet{});
    defer params.deinit();
    const parent: p.types.WindowId = @fromBackingInt(10);
    var handle = try client.openWindow(parent, params);
    var capture: Capture = .{ .handle = handle, .scene = .init(a) };
    defer capture.scene.deinit();
    {
        defer handle.deinit();
        try expect(client.hasWindows() and (try handle.windowHandle()) == .wayland and (try handle.displayHandle()) == .wayland);
        handle.onClose(.init(&capture, Capture.close));
        handle.onRequestFrame(.init(&capture, Capture.tick));
        try handle.setTitle("GPUI integration test");
        try capture.wait(client, 2);
        try expect(handle.scaleFactor() > 0 and handle.display() != null);
        const native: *window.WaylandWindow = @ptrCast(@alignCast(handle.impl.context));
        try expect(TestSurface.get(native.renderer.?.context).presents >= 1);
        try handle.scheduleFrame();
        try capture.wait(client, 3);
        handle.setInputRegion(&.{});
        handle.setInputRegion(null);
        params.kind = .{ .anchored_popup = .{ .parent = parent, .anchor_rect = .{ .size = .init(geo.px(1), geo.px(1)) } } };
        params.window_bounds = .{ .windowed = .{ .size = .init(geo.px(32), geo.px(24)) } };
        var popup = try client.openWindow(@fromBackingInt(11), params);
        var child: Capture = .{ .handle = popup, .scene = .init(a) };
        defer child.scene.deinit();
        defer popup.deinit();
        popup.onRequestFrame(.init(&child, Capture.tick));
        try child.wait(client, 2);
        const next = p.Size.init(geo.px(45), geo.px(27));
        try popup.resize(next);
        if (w.wl_proxy_get_version(native.xdg.?) >= 3) try child.waitFor(client, child.count + 1, next);
    }
    try expect(capture.closed and !client.hasWindows());
    try expect(w.wl_display_roundtrip(client.state.display) >= 0);
}

/// Feed native-endian events over a private socketpair. libwayland resolves
/// object IDs and unmarshals arrays and strings before calling the real listener.
const Peer = struct {
    fd: i32,
    fn packet(self: Peer, obj: w.Obj, opcode: u16, words: []const u32) !void {
        return self.packetId(w.wl_proxy_get_id(obj), opcode, words);
    }
    fn packetId(self: Peer, id: u32, opcode: u16, words: []const u32) !void {
        var buf: [128]u32 = undefined;
        const len: u32 = @intCast(8 + words.len * 4);
        buf[0] = id;
        buf[1] = len << 16 | opcode;
        @memcpy(buf[2..][0..words.len], words);
        const bytes = std.mem.sliceAsBytes(buf[0 .. words.len + 2]);
        try std.testing.expect(sys.write(self.fd, bytes.ptr, bytes.len) == bytes.len);
    }
    fn offer(self: Peer, device: w.Obj, id: u32, mime: []const u8) !void {
        try self.packet(device, 0, &.{id});
        var buf: [64]u32 = @splat(0);
        buf[0] = @intCast(mime.len + 1);
        @memcpy(std.mem.sliceAsBytes(buf[1..])[0..mime.len], mime);
        try self.packetId(id, 0, buf[0 .. 1 + (mime.len + 4) / 4]);
    }
    // The private peer has no renderer submissions in this test. The only
    // descriptor crossing the socket is the write end of data_offer.receive.
    fn takePipe(self: Peer, client: c.WaylandClient) !i32 {
        if (w.wl_display_flush(client.state.display) < 0) return error.FlushFailed;
        const Rights = extern struct { header: sys.cmsghdr, fd: i32 align(@sizeOf(usize)) };
        const deadline = n.now().addDuration(.fromSeconds(2));
        var buf: [4096]u8 = undefined;
        var iov = [_]std.posix.iovec{.{ .base = &buf, .len = buf.len }};
        while (true) {
            var rights: Rights = undefined;
            var message: sys.msghdr = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &rights, .controllen = @sizeOf(Rights), .flags = 0 };
            const size = sys.recvmsg(self.fd, &message, sys.MSG.DONTWAIT | sys.MSG.CMSG_CLOEXEC);
            if (sys.errno(size) == .INTR) continue;
            if (sys.errno(size) == .AGAIN) {
                // Async clipboard requests arrive from the blocking pool.
                const ms = n.now().durationTo(deadline).toMilliseconds();
                if (ms <= 0) return error.MissingOfferPipe;
                var fds = [_]sys.pollfd{.{ .fd = self.fd, .events = sys.POLL.IN, .revents = 0 }};
                const ready = sys.poll(&fds, 1, @intCast(ms));
                if (sys.errno(ready) == .INTR) continue;
                if (ready != 1) return error.MissingOfferPipe;
                continue;
            }
            if (size == 0 or sys.errno(size) != .SUCCESS) return error.MissingOfferPipe;
            if (message.controllen == 0) continue;
            try expect(message.controllen >= @offsetOf(Rights, "fd") + @sizeOf(i32));
            try expect(rights.header.level == sys.SOL.SOCKET and rights.header.type == sys.SCM.RIGHTS);
            return rights.fd;
        }
    }
    fn transfer(self: Peer, client: c.WaylandClient, bytes: []const u8) !void {
        const fd = try self.takePipe(client);
        defer n.close(fd);
        try std.testing.expect(sys.write(fd, bytes.ptr, bytes.len) == bytes.len);
    }
    fn announce(self: Peer, registry: w.Obj, id: u32, name: []const u8, version: u32) !void {
        var buf: [64]u32 = @splat(0);
        buf[0] = id;
        buf[1] = @intCast(name.len + 1);
        @memcpy(std.mem.sliceAsBytes(buf[2..])[0..name.len], name);
        const end = 2 + (name.len + 4) / 4;
        buf[end] = version;
        try self.packet(registry, 0, buf[0 .. end + 1]);
    }
    fn deliver(_: Peer, client: c.WaylandClient) !void {
        const poll = try client.prepare();
        var fds = [_]sys.pollfd{.{ .fd = poll.fd, .events = sys.POLL.IN, .revents = 0 }};
        const ready = sys.poll(&fds, 1, 1000);
        try client.dispatch(fds[0].revents);
        try std.testing.expectEqual(1, ready);
    }
};
fn testClient(fd: i32) !c.WaylandClient {
    const a = std.testing.allocator;
    const display = w.wl_display_connect_to_fd(fd) orelse return error.ConnectionFailed;
    errdefer w.wl_display_disconnect(display);
    const state = try a.create(c.State);
    errdefer a.destroy(state);
    state.* = .{ .a = a, .display = display, .environment = .{}, .desktop_files = false, .hooks = .{}, .appearance = .light, .renderer = .{ .create = TestSurface.create }, .bridge = null, .clipboard = try .init(a) };
    errdefer state.clipboard.deinit(a);
    state.registry = try state.create(display, 1, &w.wl_registry_interface, &.{});
    return .{ .state = state };
}
test "Wayland socketpair decodes registry, output, shell, seat, text and pointer messages" {
    var pair: [2]i32 = undefined;
    if (sys.socketpair(sys.AF.UNIX, sys.SOCK.STREAM | sys.SOCK.CLOEXEC, 0, &pair) != 0) return error.SocketPairFailed;
    const peer = Peer{ .fd = pair[1] };
    defer n.close(peer.fd);
    var client = try testClient(pair[0]);
    defer client.deinit();
    const state = client.state;
    const reg = state.registry.?;
    try peer.announce(reg, 1, "wl_compositor", 6);
    try peer.announce(reg, 2, "wl_shm", 1);
    try peer.announce(reg, 11, "wl_data_device_manager", 3);
    try peer.announce(reg, 12, "zwp_primary_selection_device_manager_v1", 1);
    try peer.announce(reg, 4, "xdg_wm_base", 6);
    try peer.announce(reg, 5, "wl_output", 4);
    try peer.announce(reg, 6, "wp_viewporter", 1);
    try peer.announce(reg, 7, "wp_fractional_scale_manager_v1", 1);
    try peer.announce(reg, 8, "wp_cursor_shape_manager_v1", 1);
    try peer.announce(reg, 9, "zwp_text_input_manager_v3", 1);
    try peer.announce(reg, 10, "zwlr_layer_shell_v1", 5);
    try peer.announce(reg, 13, "xdg_wm_dialog_v1", 1);
    try peer.deliver(client);
    state.initialized = true;
    try peer.announce(reg, 3, "wl_seat", 9);
    try peer.deliver(client);
    const output = state.outputs.items[0].proxy;
    try peer.packet(output, 0, &.{ 0, 0, 400, 300, 3, 2, 'M', 2, 'D', 0 });
    try peer.packet(output, 1, &.{ 1, 1920, 1080, 59940 });
    try peer.packet(output, 3, &.{2});
    try peer.packet(output, 2, &.{});
    try peer.packet(state.g.seat.?, 0, &.{3});
    try peer.packet(state.g.wm.?, 0, &.{33});
    try peer.deliver(client);
    try std.testing.expectEqual(960, client.displays()[0].bounds().size.width.value);
    try std.testing.expectEqual(16683, client.displays()[0].refreshInterval().?.toMicroseconds());
    var params = (p.types.WindowOptions{}).toParams(null, p.types.DisplaySet{});
    defer params.deinit();
    var handle = try client.openWindow(@fromBackingInt(77), params);
    defer handle.deinit();
    const win = state.windows.items[0];
    const Events = struct {
        moves: usize = 0,
        presses: usize = 0,
        keys: usize = 0,
        entries: usize = 0,
        entered: ?f32 = null,
        submitted: ?f32 = null,
        pending: ?f32 = null,
        fn input(self: *@This(), event: *const @import("../interactive.zig").PlatformInput) p.DispatchEventResult {
            switch (event.*) {
                .mouse_move => self.moves += 1,
                .mouse_down => self.presses += 1,
                .key_down => |key| if (std.mem.eql(u8, key.keystroke.key, "a")) {
                    self.keys += 1;
                },
                .file_drop => |drop| switch (drop) {
                    .entered => |e| {
                        self.entries += 1;
                        if (e.paths.paths().len == 1 and std.mem.eql(u8, e.paths.paths()[0], "/drag file"))
                            self.entered = e.position.x.value;
                    },
                    .pending => |e| self.pending = e.position.x.value,
                    .submit => |e| self.submitted = e.position.x.value,
                    else => {},
                },
                else => {},
            }
            return .{};
        }
    };
    var events: Events = .{};
    handle.onInput(.init(&events, Events.input));
    try peer.packet(win.top.?, 0, &.{ 640, 480, 8, 1, 9 });
    try peer.packet(win.xdg.?, 0, &.{1});
    try peer.packet(win.surface, 0, &.{w.wl_proxy_get_id(output)});
    try peer.packet(win.fractional.?, 0, &.{180});
    const surface = w.wl_proxy_get_id(win.surface);
    try peer.packet(state.keyboard.proxy.?, 1, &.{ 2, surface, 0 });
    try peer.packet(state.ime.proxy.?, 3, &.{ 2, 'a' });
    try peer.packet(state.pointer_proxy.?, 0, &.{ 3, surface, 384, 512 });
    try peer.packet(state.pointer_proxy.?, 3, &.{ 4, 0, 0x110, 1 });
    try peer.packet(state.pointer_proxy.?, 3, &.{ 5, 1, 0x110, 0 });
    try peer.deliver(client);
    try expect(handle.isMaximized() and handle.visibility() == .hidden);
    try std.testing.expectEqual(1.5, handle.scaleFactor());
    try std.testing.expectEqual(1280, handle.display().?.bounds().size.width.value);
    try std.testing.expectEqual(1.5, handle.mousePosition().x.value);
    try std.testing.expectEqual(4, state.serials.selection.?);
    try expect(events.keys == 1 and events.moves == 1 and events.presses == 1);
    const clip = @import("../clipboard.zig");
    const a = std.testing.allocator;
    const standard = state.clipboard.selections[0].device.?;
    const primary = state.clipboard.selections[1].device.?;
    client.writeClipboard(.standard, try clip.ClipboardItem.newStringWithMetadata(a, "clipboard", "private"));
    client.writeClipboard(.primary, try clip.ClipboardItem.newString(a, "selection"));
    // Server-side objects start at WL_SERVER_ID_START. Interleave another
    // offer before the selection to catch accidental cross-selection reads.
    try peer.offer(standard, 0xff000000, state.clipboard.pid);
    try peer.offer(standard, 0xff000001, "text/uri-list");
    try peer.packet(standard, 5, &.{0xff000000});
    try peer.offer(primary, 0xff000002, state.clipboard.pid);
    try peer.packet(primary, 1, &.{0xff000002});
    try peer.deliver(client);
    var paste = client.readClipboard(.standard, &.{}) orelse return error.NoPaste;
    defer paste.deinit();
    try std.testing.expectEqualStrings("private", paste.metadata().?);
    var selected = client.readClipboard(.primary, &.{}) orelse return error.NoSelection;
    defer selected.deinit();
    const text = (try selected.text(a)).?;
    defer a.free(text);
    try std.testing.expectEqualStrings("selection", text);
    try peer.packet(standard, 5, &.{0});
    try peer.packet(primary, 1, &.{0});
    try peer.deliver(client);
    try expect(client.readClipboard(.standard, &.{}) == null and client.readClipboard(.primary, &.{}) == null);
    try peer.packet(standard, 1, &.{ 6, surface, 256, 512, 0xff000001 });
    try peer.packet(standard, 3, &.{ 2, 1152, 768 });
    try peer.deliver(client);
    try expect(state.clipboard.busy() and events.entered == null and events.pending == null);
    try peer.transfer(client, "file:///drag%20file\r\n");
    try peer.deliver(client);
    try std.testing.expectEqual(4.5, events.entered.?);
    try peer.packet(standard, 3, &.{ 3, 1536, 768 });
    try peer.packet(standard, 4, &.{});
    try peer.deliver(client);
    try expect(events.pending == 6 and events.submitted == 6);
    try expect(!state.clipboard.busy() and state.clipboard.drag == null);
    // A leave cancels a pending read even if the pipe is also ready.
    events.entered = null;
    try peer.offer(standard, 0xff000003, "text/uri-list");
    try peer.packet(standard, 1, &.{ 7, surface, 256, 512, 0xff000003 });
    try peer.deliver(client);
    try peer.transfer(client, "file:///drag%20file\r\n");
    try peer.packet(standard, 2, &.{});
    try peer.deliver(client);
    try expect(events.entered == null and !state.clipboard.busy());
    // Exercise the real offer pipe with a small limit. A complete URI at
    // the boundary is still provisional until EOF, even across dispatches.
    const uri = "file:///drag%20file\r\n";
    const Case = enum { oversized, expired, exact };
    for ([_]Case{ .oversized, .expired, .exact }, 0..) |case, i| {
        const id = 0xff000004 + @as(u32, @intCast(i));
        events.entered = null;
        events.pending = null;
        events.submitted = null;
        const before = events.entries;
        try peer.offer(standard, id, "text/uri-list");
        try peer.packet(standard, 1, &.{ 8 + @as(u32, @intCast(i)), surface, 256, 512, id });
        try peer.deliver(client);
        const reader = &state.clipboard.drag.?.reader.?;
        try std.testing.expectEqual(@import("../linux_platform/dispatcher.zig").max_pipe_read_bytes, reader.limit);
        reader.limit = uri.len;
        {
            const fd = try peer.takePipe(client);
            defer n.close(fd);
            try expect(sys.write(fd, uri.ptr, uri.len) == uri.len);
            try peer.deliver(client);
            try expect(events.entries == before and state.clipboard.busy());
            try std.testing.expectEqual(uri.len, reader.bytes.items.len);
            switch (case) {
                .oversized => try expect(sys.write(fd, "#", 1) == 1),
                .expired => {
                    // The peer keeps the pipe open and silent. The deadline alone
                    // must wake dispatch and cancel the read without waiting for EOF.
                    reader.deadline = .zero;
                    const poll = try client.prepare();
                    try client.dispatch(0);
                    try expect(poll.timeout != null and poll.timeout.?.nanoseconds == 0);
                    try expect(state.clipboard.drag == null);
                },
                .exact => {},
            }
        }
        if (case != .expired) try peer.deliver(client);
        try expect(!state.clipboard.busy() and state.clipboard.deadline() == null);
        try peer.packet(standard, 3, &.{ 4, 1536, 768 });
        try peer.packet(standard, 4, &.{});
        try peer.deliver(client);
        try expect(state.clipboard.drag == null);
        if (case == .exact) {
            try expect(events.entries == before + 1 and events.entered == 1);
            try expect(events.pending == 6 and events.submitted == 6);
        } else {
            try expect(events.entries == before and events.pending == null and events.submitted == null);
        }
    }
    client.hideCursorUntilMouseMoves();
    try expect(!client.isCursorVisible());
    try peer.packet(state.pointer_proxy.?, 2, &.{ 1, 512, 768 });
    try peer.packet(win.top.?, 0, &.{ 0, 0, 0 });
    try peer.packet(win.xdg.?, 0, &.{2});
    try peer.deliver(client);
    try expect(client.isCursorVisible() and !handle.isMaximized() and handle.visibility() == .visible);
    try exerciseIme(peer, client, handle, win);
    const Modal = struct {
        requests: usize = 0,
        closes: usize = 0,
        fn shouldClose(self: *@This()) bool {
            self.requests += 1;
            return self.requests > 1;
        }
        fn close(self: *@This()) void {
            self.closes += 1;
        }
    };
    var modal: Modal = .{};
    {
        params.kind = .dialog;
        var dialog = try client.openWindow(@fromBackingInt(79), params);
        defer dialog.deinit();
        dialog.onShouldClose(.init(&modal, Modal.shouldClose));
        dialog.onClose(.init(&modal, Modal.close));
        const child = state.windows.items[1];
        try expect(child.dialog != null and win.blocked());
        try peer.packet(state.pointer_proxy.?, 2, &.{ 1, 1024, 768 });
        try peer.packet(child.top.?, 1, &.{});
        try peer.deliver(client);
        try expect(win.blocked() and events.moves == 2 and modal.closes == 0);
        try peer.packet(child.top.?, 1, &.{});
        try peer.packet(child.top.?, 1, &.{});
        try peer.deliver(client);
        try expect(!win.blocked() and modal.closes == 1 and modal.requests == 2);
    }
    try expect(modal.closes == 1 and state.windows.items.len == 1);
    params.kind = .{ .layer_shell = .{ .anchor = .{ .left = true, .right = true, .top = true } } };
    params.window_bounds = .{ .windowed = .{ .size = .init(geo.px(0), geo.px(38)) } };
    var layer = try client.openWindow(@fromBackingInt(78), params);
    defer layer.deinit();
    try peer.packet(state.windows.items[1].layer.?, 0, &.{ 3, 1024, 500 });
    try peer.packet(reg, 1, &.{5});
    try peer.deliver(client);
    try expect(layer.contentSize().eql(.init(geo.px(1024), geo.px(38))));
    try expect(client.displays().len == 0 and handle.display() == null);
    _ = try client.prepare();
    try std.testing.expectError(error.ReadAlreadyPrepared, client.prepare());
    try client.dispatch(0);
    try std.testing.expectError(error.ReadNotPrepared, client.dispatch(0));
}

test "Wayland pending clipboard and primary reads leave display dispatch live and preserve the requested contents" {
    const t = std.testing;
    const loop = try @import("../linux_platform/dispatcher.zig").LinuxDispatcher.init(t.allocator, t.io, .{ .workers = 2 });
    defer loop.deinit();
    const fg = try @import("../executor.zig").ForegroundExecutor.init(loop.dispatcher());
    defer fg.deinit();
    var pair: [2]i32 = undefined;
    if (sys.socketpair(sys.AF.UNIX, sys.SOCK.STREAM | sys.SOCK.CLOEXEC, 0, &pair) != 0) return error.SocketPairFailed;
    const peer = Peer{ .fd = pair[1] };
    defer n.close(peer.fd);
    var client = try testClient(pair[0]);
    defer client.deinit();
    const state = client.state;
    state.clipboard.workers = .{ .io = t.io, .foreground = fg };
    const registry = state.registry.?;
    try peer.announce(registry, 1, "wl_data_device_manager", 3);
    try peer.announce(registry, 2, "zwp_primary_selection_device_manager_v1", 1);
    try peer.deliver(client);
    state.initialized = true;
    try peer.announce(registry, 3, "wl_seat", 9);
    try peer.deliver(client);

    for (&state.clipboard.selections, 0..) |*selection, index| {
        const device = selection.device.?;
        const id: u32 = 0xff000000 + @as(u32, @intCast(index));
        const select: u16 = if (index == 0) 5 else 1;
        const kind: @import("../clipboard.zig").ClipboardKind = @fromBackingInt(@intCast(index));
        try peer.offer(device, id, "text/plain;charset=utf-8");
        try peer.packet(device, select, &.{id});
        try peer.deliver(client);
        var task = client.readClipboardAsync(kind, &.{});
        defer task.deinit();
        try expect(task.poll(.noop) == .pending);
        {
            const fd = try peer.takePipe(client);
            defer n.close(fd);
            // The compositor clears the selection while the original
            // owner still has the write end. Process it before sending EOF.
            try peer.packet(device, select, &.{0});
            try peer.deliver(client);
            try expect(selection.current == null);
            try expect(task.poll(.noop) == .pending);
            const payload = "first\r\n二";
            try expect(sys.write(fd, payload.ptr, payload.len) == payload.len);
        }
        var result = try fg.blockWithTimeout(.fromSeconds(2), &task) orelse return error.ReadTimedOut;
        defer result.deinit();
        const item = result.success orelse return error.EmptyPaste;
        const text = (try item.text(t.allocator)) orelse return error.MissingText;
        defer t.allocator.free(text);
        try t.expectEqualStrings("first\n二", text);
        try expect(client.readClipboard(kind, &.{}) == null);
    }
}

// Inspect the actual text-input-v3 requests. Keep each opcode followed by
// its payload, skipping unrelated surface and callback traffic.
fn expectIme(peer: Peer, client: c.WaylandClient, expected: []const u32) !void {
    const state = client.state;
    const id = w.wl_proxy_get_id(state.ime.proxy.?);
    if (w.wl_display_flush(state.display) < 0) return error.FlushFailed;
    var data: [2048]u32 = undefined;
    const bytes = std.mem.sliceAsBytes(&data);
    var used: usize = 0;
    var fds = [_]sys.pollfd{.{ .fd = peer.fd, .events = sys.POLL.IN, .revents = 0 }};
    while (sys.poll(&fds, 1, 0) == 1) {
        const count = sys.read(peer.fd, bytes[used..].ptr, bytes.len - used);
        if (sys.errno(count) != .SUCCESS or count == 0) return error.InvalidPacket;
        used += @intCast(count);
    }
    var index: usize = 0;
    var rest = expected;
    while (index * 4 < used) {
        if ((index + 2) * 4 > used) return error.TruncatedHeader;
        const header = data[index + 1];
        const size = header >> 16;
        if (size < 8 or size % 4 != 0 or index * 4 + size > used) return error.InvalidPacket;
        const next = index + size / 4;
        if (data[index] == id) {
            try expect(rest.len >= next - index - 1);
            try std.testing.expectEqual(rest[0], header & 0xffff);
            try std.testing.expectEqualSlices(u32, rest[1 .. next - index - 1], data[index + 2 .. next]);
            rest = rest[next - index - 1 ..];
        }
        index = next;
    }
    try std.testing.expectEqual(0, rest.len);
}

fn exerciseIme(peer: Peer, client: c.WaylandClient, handle: p.PlatformWindow, win: *window.WaylandWindow) !void {
    const input = @import("input.zig");
    const Field = struct {
        fn accepts(_: p.AnyInputHandler) bool {
            return true;
        }
        fn area(_: p.AnyInputHandler) ?p.Bounds {
            return null;
        }
        fn edit(_: p.AnyInputHandler, _: input.Edit) !void {}
        fn frame(_: *window.WaylandWindow, _: p.types.RequestFrameOptions) void {}
    };
    const state = client.state;
    const ime = state.ime.proxy.?;
    state.bridge = .{ .accepts = Field.accepts, .area = Field.area, .edit = Field.edit };
    defer state.bridge = null;
    handle.setInputHandler(try p.AnyInputHandler.init(std.testing.allocator, Field{}));
    handle.onRequestFrame(.init(win, Field.frame));
    win.focus(true);
    try expectIme(peer, client, &.{});
    handle.setTextInputConfiguration(.{ .autocapitalize = .words, .suggestions = true });
    try peer.packet(ime, 0, &.{w.wl_proxy_get_id(win.surface)});
    try peer.deliver(client);
    // enable, set_content_type(titlecase | spellcheck | completion, normal), commit.
    try expectIme(peer, client, &.{ 1, 5, 35, 0, 7 });
    try peer.packet(ime, 2, &.{ 2, 'x', 0, 1 });
    try peer.packet(ime, 5, &.{1});
    try peer.deliver(client);
    handle.setTextInputConfiguration(.{ .autocapitalize = .sentences });
    win.frame(null, .native_callback);
    try expectIme(peer, client, &.{});

    // Empty preedit ends composition even if done arrives in a later dispatch.
    try peer.packet(ime, 2, &.{ 1, 0, 0, 0 });
    try peer.deliver(client);
    win.frame(null, .native_callback);
    try expectIme(peer, client, &.{ 1, 5, 4, 0, 7 });
    try peer.packet(ime, 5, &.{2});
    try peer.deliver(client);
    handle.setTextInputConfiguration(.{ .autocapitalize = .sentences, .input_action = .send });
    win.frame(null, .native_callback);
    try expectIme(peer, client, &.{});
    var removed = handle.takeInputHandler().?;
    defer removed.deinit();
    win.frame(null, .native_callback);
    try expectIme(peer, client, &.{ 2, 7 });
}
