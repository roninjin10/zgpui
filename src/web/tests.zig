const std = @import("std");
const t = std.testing;
const api = @import("../web.zig");
const p = @import("../platform.zig");
const h = api.host;
const Mock = struct {
    apple_keyboard: ?bool = null,
    sample: api.WebViewport = .{},
    job: u32 = 0,
    mode: u32 = 0,
    ms: f64 = 0,
    fail_jobs: bool = false,
    cancelled: usize = 0,
    clipboard_id: u32 = 0,
    fetch_id: u32 = 0,
    frames: usize = 0,
    last_frame: p.types.RequestFrameOptions = .{},
    scheduled: usize = 0,
    inputs: usize = 0,
    draws: usize = 0,
    opaque_canvas: bool = false,
    lost: bool = false,
    gamma_bytes: usize = 0,
    launched: bool = false,
    title_writes: usize = 0,
    title_buffer: [64]u8 = undefined,
    title_len: usize = 0,
    fullscreen_requests: usize = 0,
    reject_fullscreen: bool = false,
    fn invoke(raw: ?*anyopaque, op: h.Op, packet: h.Packet) f64 {
        const self: *Mock = @ptrCast(@alignCast(raw.?));
        switch (op) {
            .attach => self.apple_keyboard = packet.flags & 1 != 0,
            .snapshot => @memcpy(packet.out, std.mem.asBytes(&self.sample.sample)),
            .raf => self.scheduled += 1,
            .title => switch (packet.flags) {
                0 => {
                    self.title_writes += 1;
                    self.title_len = packet.text.len;
                    @memcpy(self.title_buffer[0..self.title_len], packet.text);
                },
                1 => return @floatFromInt(self.title_len),
                2 => @memcpy(packet.out, self.title_buffer[0..self.title_len]),
                else => unreachable,
            },
            .fullscreen => {
                self.fullscreen_requests += 1;
                if (self.reject_fullscreen) return 0;
            },
            .render_begin => {
                if (self.lost) return 0;
                self.opaque_canvas = packet.flags != 0;
                self.gamma_bytes = packet.data.len;
            },
            .render_end => self.draws += 1,
            .render_info => return 4096,
            .now => return 4,
            .idle_remaining => return 2.5,
            .schedule => {
                self.job = packet.id;
                self.mode = packet.flags;
                self.ms = packet.x;
                if (self.fail_jobs) return 0;
            },
            .cancel => self.cancelled += 1,
            .clipboard_read => self.clipboard_id = packet.id,
            .fetch_init => self.fetch_id = packet.id,
            else => {},
        }
        return 1;
    }
    fn backend(self: *Mock) !*api.WebPlatform {
        return .create(t.allocator, t.io, .{ .host = .{ .context = self, .invoke = invoke } });
    }
    fn launch(self: *Mock) void {
        self.launched = true;
    }
    fn frame(self: *Mock, request: p.types.RequestFrameOptions) void {
        self.frames += 1;
        self.last_frame = request;
    }
    fn input(self: *Mock, _: *const @import("../interactive.zig").PlatformInput) p.DispatchEventResult {
        self.inputs += 1;
        return .{ .propagate = false };
    }
};
test "web: typed platform and window own callbacks, coalesce frames and reject a second window" {
    var mock = Mock{};
    const backend = try mock.backend();
    defer backend.destroy();
    const platform = backend.platform();
    const id: p.types.WindowId = @fromBackingInt(1);
    var params = (p.types.WindowOptions{}).toParams(null, p.types.DisplaySet{});
    defer params.deinit();
    try t.expectError(error.GraphicsInitializationPending, platform.openWindow(id, params));
    platform.run(.init(&mock, Mock.launch));
    try t.expect(mock.launched);
    var window = try platform.openWindow(id, params);
    var waker = (try window.frameWaker()).?;
    defer waker.deinit();
    {
        defer window.deinit();
        try t.expectEqual(id, platform.activeWindow().?);
        try t.expectEqual(0, mock.title_writes);
        try t.expectEqual(0, mock.fullscreen_requests);
        try t.expectError(error.AlreadyOpen, platform.openWindow(id, params));
        window.onRequestFrame(.init(&mock, Mock.frame));
        try waker.invoke(.{});
        try waker.invoke(.{});
        try t.expectEqual(1, mock.scheduled);
        _ = try backend.deliver(.frame, .{});
        try t.expectEqual(1, mock.frames);
        window.onInput(.init(&mock, Mock.input));
        _ = try backend.deliver(.key_down, .{ .text = "A", .data = "a", .flags = 132 });
        _ = try backend.deliver(.key_up, .{ .text = "A", .data = "a", .flags = 132 });
        _ = try backend.deliver(.motion, .{ .x = 44, .y = 50 });
        _ = try backend.deliver(.wheel, .{ .x = 2, .y = 3, .w = 3 });
        try t.expectEqual(5, mock.inputs);
        var scene = p.Scene.init(t.allocator);
        defer scene.deinit();
        try t.expectEqual(.presented, window.draw(&scene));
        try t.expectEqual(1, mock.draws);
        try t.expect(mock.opaque_canvas);
        try t.expectEqual(16, mock.gamma_bytes);
        window.setBackgroundAppearance(.transparent);
        try t.expectEqual(.presented, window.draw(&scene));
        try t.expect(!mock.opaque_canvas);
        window.setBackgroundAppearance(.@"opaque");
        try t.expectEqual(.presented, window.draw(&scene));
        try t.expect(mock.opaque_canvas);
        platform.hideCursorUntilMouseMoves();
        try t.expect(!platform.isCursorVisible());
        _ = try backend.deliver(.motion, .{});
        try t.expect(platform.isCursorVisible());
    }
    try waker.invoke(.{});
    try t.expectEqual(1, mock.scheduled);
    try t.expectEqual(null, platform.activeWindow());
    try t.expectError(error.ReopeningUnsupported, platform.openWindow(id, params));
}

test "web: opening applies the document title and waits for a confirmed fullscreen change" {
    for ([_]bool{ false, true }) |reject| {
        var mock = Mock{ .reject_fullscreen = reject };
        const backend = try mock.backend();
        defer backend.destroy();
        const platform = backend.platform();
        platform.run(.init(&mock, Mock.launch));
        const options = p.types.WindowOptions{
            .titlebar = .{ .title = .newStatic("Résumé – GPUI") },
            .window_bounds = .{ .fullscreen = .{} },
        };
        var params = options.toParams(null, p.types.DisplaySet{});
        defer params.deinit();
        var window = try platform.openWindow(@fromBackingInt(1), params);
        defer window.deinit();
        try t.expectEqual(1, mock.title_writes);
        try t.expectEqualStrings("Résumé – GPUI", window.getTitle());
        try t.expectEqual(1, mock.fullscreen_requests);
        try t.expect(!window.isFullscreen());
        if (!reject) {
            _ = try backend.deliver(.fullscreen, .{ .flags = 1 });
            try t.expect(window.isFullscreen());
            _ = try backend.deliver(.fullscreen, .{ .flags = 0 });
            try t.expect(!window.isFullscreen());
        }
    }
}

test "web: browser dispatcher routes ordinary, idle and timer jobs and closes retained executors" {
    const s = @import("../scheduler.zig");
    const Future = struct {
        pub const Output = u32;
        pub fn poll(_: *@This(), _: s.Waker) s.Poll(u32) {
            return .{ .ready = 17 };
        }
    };
    var mock = Mock{};
    const d = try api.WebDispatcher.init(t.allocator, t.io, .{ .context = &mock, .invoke = Mock.invoke });
    const fg = try d.foreground();
    defer fg.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    var run = try fg.spawn(Future{});
    defer run.deinit();
    try t.expectEqual(0, mock.mode);
    try t.expect(d.deliver(mock.job));
    try t.expect(!d.deliver(mock.job));
    try t.expectEqual(17, run.poll(.noop).ready);
    var idle = try fg.spawnWhenIdle(.fromMilliseconds(11), Future{});
    defer idle.deinit();
    try t.expectEqual(2, mock.mode);
    try t.expectEqual(11, mock.ms);
    try t.expectEqual(2_500_000, fg.idleTimeRemaining().?.nanoseconds);
    try t.expect(d.deliver(mock.job));
    try t.expectEqual(17, idle.poll(.noop).ready);
    var timer = try bg.timer(.fromMilliseconds(133));
    defer timer.deinit();
    try t.expectEqual(1, mock.mode);
    try t.expectEqual(133, mock.ms);
    try t.expect(timer.poll(.noop) == .pending);
    try t.expect(d.deliver(mock.job));
    try t.expect(timer.poll(.noop) == .ready);
    mock.fail_jobs = true;
    var rejected = try fg.spawn(Future{});
    defer rejected.deinit();
    try t.expectEqual(error.ScheduleFailed, rejected.poll(.noop).failed);
    try t.expectError(error.ScheduleFailed, bg.timer(.fromMilliseconds(3)));
    mock.fail_jobs = false;
    var abandoned = try fg.spawn(Future{});
    defer abandoned.deinit();
    d.deinit();
    try t.expectEqual(error.DispatcherClosed, abandoned.poll(.noop).failed);
    try t.expectEqual(1, mock.cancelled);
    var late = try fg.spawn(Future{});
    defer late.deinit();
    try t.expectEqual(error.DispatcherClosed, late.poll(.noop).failed);
}
test "web: borrowed clipboard preferences, mixed entries, permission failure and late response" {
    const clip = @import("../clipboard.zig");
    var mock = Mock{};
    const backend = try mock.backend();
    defer backend.destroy();
    {
        var preferences = try clip.ClipboardImagePreferences.init(t.allocator, &.{.JPEG});
        defer preferences.deinit();
        backend.platform().setClipboardImagePreferences(preferences);
    }
    try t.expectEqualStrings("image/jpeg", backend.prefs.formats()[0].mimeType());
    var task = backend.platform().readClipboardAsync(.standard);
    defer task.deinit();
    const id = mock.clipboard_id;
    try t.expect(id != 0);
    try t.expect(try backend.deliver(.job, .{ .id = mock.job }));
    try t.expect(task.poll(.noop) == .pending);
    try t.expect(try backend.deliver(.clip_image, .{ .id = id, .text = "web image/png", .data = "image bytes" }));
    try t.expect(try backend.deliver(.clip_text, .{ .id = id, .text = "שלום" }));
    try t.expect(try backend.deliver(.clip_complete, .{ .id = id }));
    try t.expect(try backend.deliver(.job, .{ .id = mock.job }));
    var output = task.poll(.noop).ready;
    defer output.deinit();
    try t.expectEqual(2, output.success.?.entries().len);
    try t.expectEqualStrings("image/png", output.success.?.entries()[0].image.image_format.mimeType());
    try t.expect(!try backend.deliver(.clip_text, .{ .id = id, .text = "late" }));
    var denied = backend.readClipboardAsync(.standard);
    defer denied.deinit();
    try t.expect(try backend.deliver(.clip_complete, .{ .id = mock.clipboard_id, .flags = 2, .text = "denied" }));
    try t.expect(try backend.deliver(.job, .{ .id = mock.job }));
    var result = denied.poll(.noop).ready;
    defer result.deinit();
    try t.expectEqualStrings("denied", result.failure.denied.asStr());
}
test "web: fetch rejects opaque header values before dispatching to the browser" {
    const http = @import("../http_client.zig");
    var mock = Mock{};
    const backend = try mock.backend();
    defer backend.destroy();
    const client = backend.fetchHttpClient();
    const req = try http.Request.get(t.allocator, "/payload").header("X-Field", "\x80").body(.{});
    if (client.send(req)) |unexpected| {
        unexpected.deinit();
        return error.ExpectedOpaqueHeaderRejection;
    } else |err| try t.expectEqual(error.InvalidHeaderValue, err);
    try t.expectEqual(0, mock.fetch_id);
    const valid = try http.Request.get(t.allocator, "/payload").header("X-Field", "a\tb").body(.{});
    var stream = try client.send(valid);
    defer stream.deinit();
    try t.expect(mock.fetch_id != 0);
}

test "web: pending fetch and clipboard reads end when a platform is released" {
    const http = @import("../http_client.zig");
    var mock = Mock{};
    const backend = try mock.backend();
    const client = try backend.fetchHttpClientWithUserAgent("GPUI test");
    try t.expectEqualStrings("GPUI test", client.userAgent().?);
    try t.expectError(error.InvalidUserAgent, client.withUserAgent("invalid\nagent"));
    const req = try http.Request.get(t.allocator, "/payload").body(.{});
    var task = try client.sendAsync(req);
    defer task.deinit();
    try t.expect(try backend.deliver(.job, .{ .id = mock.job }));
    var paste = backend.readClipboardAsync(.standard);
    defer paste.deinit();
    try t.expect(try backend.deliver(.job, .{ .id = mock.job }));
    try t.expect(task.poll(.noop) == .pending);
    try t.expect(paste.poll(.noop) == .pending);
    backend.destroy();
    try t.expectEqual(error.DispatcherClosed, task.poll(.noop).failed);
    try t.expectEqual(error.DispatcherClosed, paste.poll(.noop).failed);
}

test "web: resize presents before paint, preserves rAF and suspends a zero-sized canvas" {
    var mock = Mock{};
    const backend = try mock.backend();
    defer backend.destroy();
    const platform = backend.platform();
    platform.run(.init(&mock, Mock.launch));
    var params = (p.types.WindowOptions{}).toParams(null, p.types.DisplaySet{});
    defer params.deinit();
    var window = try platform.openWindow(@fromBackingInt(1), params);
    defer window.deinit();
    window.onRequestFrame(.init(&mock, Mock.frame));
    try t.expectEqual(1, mock.scheduled);
    const sample = &mock.sample.sample;
    sample.dpr = 2;
    sample.physical_w = 9999;
    sample.physical_h = 900;
    _ = try backend.deliver(.viewport, .{ .flags = 1 });
    try t.expectEqual(1, mock.frames);
    try t.expect(mock.last_frame.require_presentation and mock.last_frame.force_render);
    try t.expectEqual(2048, window.contentSize().width.value);
    try t.expectEqual(450, window.contentSize().height.value);
    try t.expectEqual(1, mock.scheduled);
    _ = try backend.deliver(.viewport, .{ .flags = 1 });
    try t.expectEqual(1, mock.frames);
    _ = try backend.deliver(.frame, .{});
    try t.expectEqual(2, mock.frames);
    try t.expect(!mock.last_frame.require_presentation);
    sample.physical_h = 0;
    _ = try backend.deliver(.viewport, .{ .flags = 1 });
    try t.expectEqual(p.Size{}, window.contentSize());
    try t.expectEqual(2, mock.frames);
    var frame = p.Scene.init(t.allocator);
    defer frame.deinit();
    try t.expectEqual(.deferred, window.draw(&frame));
    try t.expectEqual(0, mock.draws);
    sample.physical_h = 900;
    _ = try backend.deliver(.viewport, .{ .flags = 1 });
    try t.expectEqual(3, mock.frames);
    try t.expect(mock.last_frame.require_presentation and mock.last_frame.force_render);
    try t.expectEqual(.presented, window.draw(&frame));
}

test "web: application HTTP client owns its metadata and exposes a pollable body through proxy wrappers" {
    const http = @import("../http_client.zig");
    var mock = Mock{};
    const backend = try mock.backend();
    defer backend.destroy();
    var agent = "WebGPUI".*;
    const fetch = try backend.fetchHttpClientWithUserAgent(&agent);
    var proxy = blk: {
        var owned = try fetch.httpClient();
        defer owned.deinit();
        break :blk http.HttpClientWithProxy.initUrl(owned, null);
    };
    defer proxy.deinit();
    @memset(&agent, 'x');
    const client = proxy.httpClient();
    try t.expect(client.supportsStreaming());
    try t.expectEqualStrings("WebGPUI", client.userAgent().?);
    try t.expectError(error.AsyncTransportRequired, client.send(try http.Request.get(t.allocator, "/payload").body(.{})));
    var stream = try client.openStream(try http.Request.get(t.allocator, "/payload").body(.{}));
    defer stream.deinit();
    try t.expect(stream.pollHeaders(.noop) == .pending);
    const id = mock.fetch_id;
    try t.expect(try backend.deliver(.headers, .{ .id = id, .flags = 200, .text = "Content-Length:3\n" }));
    try t.expectEqual(http.StatusCode.ok, stream.pollHeaders(.noop).ready);
    try t.expectEqualStrings("3", stream.header("content-length").?);
    var buf: [2]u8 = undefined;
    try t.expect(stream.pollRead(.noop, &buf) == .pending);
    try t.expect(try backend.deliver(.chunk, .{ .id = id, .data = "abc" }));
    try t.expect(try backend.deliver(.fetch_end, .{ .id = id }));
    try t.expectEqual(2, stream.pollRead(.noop, &buf).ready);
    try t.expectEqualStrings("ab", &buf);
    try t.expectEqual(1, stream.pollRead(.noop, &buf).ready);
    try t.expectEqual('c', buf[0]);
    try t.expectEqual(0, stream.pollRead(.noop, &buf).ready);
}

test "web: device loss stops retries but a restored WebGL context can repaint" {
    const Graphics = @import("renderer.zig").Graphics;
    const Stage = enum { resize, transparency, presentation, webgl };
    inline for (std.enums.values(Stage)) |stage| {
        const preference: api.WebBackendPreference = if (stage == .webgl) .webgl2 else .webgpu;
        const LostDevice = struct {
            pub fn init(_: std.mem.Allocator, _: u32, _: p.DeviceSize) !@This() {
                return .{};
            }
            pub fn deinit(_: *@This()) void {}
            pub fn draw(_: *@This(), _: *const p.Scene) !void {
                if (stage != .presentation) return error.UnexpectedDraw;
                return error.DeviceLost;
            }
            pub fn resize(_: *@This(), _: p.DeviceSize) !void {
                if (stage == .resize) return error.DeviceLost;
            }
            pub fn updateTransparency(_: *@This(), _: bool) !void {
                if (stage == .transparency) return error.DeviceLost;
            }
            pub fn spriteAtlas(_: *@This()) p.PlatformAtlas {
                unreachable;
            }
            pub fn gpuSpecs(_: *@This()) !?p.GpuSpecs {
                return null;
            }
        };
        var mock = Mock{ .lost = true };
        const backend = try api.WebPlatform.create(t.allocator, t.io, .{
            .host = .{ .context = &mock, .invoke = Mock.invoke },
            .backend = preference,
            .factory = Graphics.factory(LostDevice),
        });
        defer backend.destroy();
        const platform = backend.platform();
        platform.run(.init(&mock, Mock.launch));
        var params = (p.types.WindowOptions{}).toParams(null, p.types.DisplaySet{});
        defer params.deinit();
        var window = try platform.openWindow(@fromBackingInt(1), params);
        defer window.deinit();
        window.onRequestFrame(.init(&mock, Mock.frame));
        // Losing a device while resizing or changing the surface alpha
        // mode must stop the same retry loop as failure during draw.
        mock.sample.sample.physical_w = 768;
        mock.sample.sample.physical_h = 580;
        _ = try backend.deliver(.frame, .{});
        var scene = p.Scene.init(t.allocator);
        defer scene.deinit();
        try t.expectEqual(.deferred, window.draw(&scene));
        try window.scheduleFrame();
        try t.expectEqual(1, mock.scheduled);
        mock.lost = false;
        _ = try backend.deliver(.redraw, .{});
        if (preference == .webgl2) {
            try t.expectEqual(2, mock.scheduled);
            _ = try backend.deliver(.frame, .{});
            try t.expect(mock.last_frame.force_render);
            try t.expectEqual(.presented, window.draw(&scene));
        } else {
            try t.expectEqual(1, mock.scheduled);
        }
    }
}

test "web: AltGraph prefers text only with Alt on non-Apple keyboards" {
    const Capture = struct {
        preferred: ?bool = null,
        held: bool = false,
        character: bool = false,

        fn input(self: *@This(), event: *const @import("../interactive.zig").PlatformInput) p.DispatchEventResult {
            if (event.* == .key_down) {
                const down = event.key_down;
                self.preferred = down.prefer_character_input;
                self.held = down.is_held;
                self.character = down.keystroke.key_char != null;
            }
            return .{ .propagate = false };
        }
    };
    inline for (.{ .windows, .linux, .mac, .ios }) |os| {
        var mock = Mock{};
        const backend = try mock.backend();
        defer backend.destroy();
        backend.info.os = os;
        backend.platform().run(.init(&mock, Mock.launch));
        var params = (p.types.WindowOptions{}).toParams(null, p.types.DisplaySet{});
        defer params.deinit();
        var window = try backend.platform().openWindow(@fromBackingInt(1), params);
        defer window.deinit();
        var capture = Capture{};
        window.onInput(.init(&capture, Capture.input));
        const apple = os == .mac or os == .ios;
        try t.expectEqual(apple, mock.apple_keyboard.?);
        for ([_]u32{ 3, 256, 258, 259, 291 }) |flags| {
            capture = .{};
            _ = try backend.deliver(.key_down, .{ .text = "@", .data = "q", .flags = flags });
            try t.expectEqual(!apple and flags & 258 == 258, capture.preferred.?);
            try t.expectEqual(flags & 32 != 0, capture.held);
            try t.expectEqual(!apple or flags & 1 == 0, capture.character);
        }
        _ = try backend.deliver(.key_down, .{ .text = "ą", .data = "a", .flags = 259 });
        try t.expectEqual(!apple, capture.preferred.?);
        try t.expect(!capture.character);
    }
}
