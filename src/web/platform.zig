//! A document supports one top-level window for its entire lifetime.
//! create returns a pinned backend. Keep it alive until the application,
//! its platform windows, and clients borrowing it have been released.
const std = @import("std");
const p = @import("../platform.zig");
const t = p.types;
const keys = @import("../keystroke.zig");
const clip = @import("../clipboard.zig");
const Cursor = @import("../style.zig").CursorStyle;
const h = @import("host.zig");
const graphics = @import("renderer.zig");
const gestures_api = @import("../gestures.zig");
const dispatcher_api = @import("dispatcher.zig");
const exe = @import("../executor.zig");
const fetch = @import("http_client.zig");
const clipboard = @import("clipboard_image.zig");
const display_api = @import("display.zig");
const W = @import("window.zig").WebWindow;
const A = std.mem.Allocator;
const Str = []const u8;
const T = WebPlatform;
pub const WebWindowLifecycle = enum { pending, available, open, closed, unavailable };
pub const WebWindowError = error{ AlreadyOpen, ReopeningUnsupported, UnsupportedWindowKind, PopupNotSupported, GraphicsInitializationPending, GraphicsUnavailable };
pub const Options = struct {
    canvas_id: u32 = 1,
    allow_threads: bool = true,
    backend: graphics.WebBackendPreference = .auto,
    factory: ?graphics.Graphics.Factory = if (h.wasm) graphics.Graphics.factory(@import("../wgpu.zig").WebRenderer) else null,
    native_text: ?p.PlatformTextSystem = null,
    fallback: @import("canvas_fallback.zig").CanvasFontFallback = .emoji,
    host: h.Host = .{},
};
pub const WebPlatform = struct {
    a: A,
    host: h.Host,
    dispatcher: *dispatcher_api.WebDispatcher,
    executor: exe.ForegroundExecutor,
    hub: @import("pending.zig").Hub,
    display: display_api.WebDisplay,
    monitors: [1]p.PlatformDisplay = undefined,
    system: @import("text_system.zig").WebTextSystem,
    /// Optional borrowed app callback for asynchronously loaded document
    /// faces. Call app.textSystem().addFonts(&.{}) to invalidate layouts.
    on_fonts_changed: ?*const fn () void = null,
    canvas_id: u32,
    preference: graphics.WebBackendPreference,
    factory: ?graphics.Graphics.Factory,
    lifecycle: WebWindowLifecycle = .pending,
    window: ?p.PlatformWindow = null,
    info: t.PlatformInfo,
    prefs: clip.ClipboardImagePreferences = .default(),
    paste: clipboard.Entries = .{},
    active_cursor: Str = "default",
    cursor_visible: bool = true,
    callbacks: struct {
        urls: p.Slot(p.OpenUrlsCallback) = .{},
        quit: p.Slot(p.PredicateCallback) = .{},
        reopen: p.Slot(p.VoidCallback) = .{},
        layout: p.Slot(p.VoidCallback) = .{},
    } = .{},
    pub fn create(a: A, io: std.Io, options: Options) !*T {
        const host = options.host;
        const d = try dispatcher_api.WebDispatcher.initWithOptions(a, io, host, options.allow_threads);
        errdefer d.deinit();
        const fg = try d.foreground();
        errdefer fg.deinit();
        const self = try a.create(T);
        var buf: [1024]u8 = @splat(0);
        const touches = host.call(.environment, .{ .out = &buf });
        var fields = std.mem.splitScalar(u8, &buf, 0);
        const agent = fields.next() orelse "";
        const os_name = fields.next() orelse "";
        self.* = .{ .a = a, .host = host, .dispatcher = d, .executor = fg, .hub = .{ .a = a, .host = host }, .display = .init(host), .system = .{ .allocator = a, .host = host, .policy = options.fallback, .native = options.native_text }, .canvas_id = options.canvas_id, .preference = options.backend, .factory = options.factory, .info = @import("event_translation.zig").platformInfo(agent, os_name, @intFromFloat(touches)) };
        self.monitors[0] = .init(&self.display);
        if (comptime h.wasm) @import("entry.zig").bind(self);
        return self;
    }
    pub const deinit = destroy;
    pub fn destroy(self: *T) void {
        if (comptime h.wasm) @import("entry.zig").bind(null);
        std.debug.assert(self.window == null);
        inline for (@typeInfo(@TypeOf(self.callbacks)).@"struct".field_names) |name| @field(self.callbacks, name).deinit();
        self.executor.deinit();
        self.dispatcher.deinit();
        self.hub.deinit();
        self.system.deinit();
        self.prefs.deinit();
        self.paste.deinit(self.a);
        self.a.destroy(self);
    }
    pub fn platform(self: *T) p.Platform {
        return .init(self);
    }
    pub fn platformInfo(self: *T) t.PlatformInfo {
        return self.info;
    }
    pub fn foregroundExecutor(self: *T) exe.ForegroundExecutor {
        return self.executor.clone();
    }
    pub fn textSystem(self: *T) p.PlatformTextSystem {
        return .init(&self.system);
    }
    pub fn tuning(self: *const T) gestures_api.GestureTuning {
        return .{ .scroll_physics = if (self.info.os == .android) .android() else .ios() };
    }
    pub fn gestures(self: *T) ?p.PlatformGestures {
        return .init(self);
    }
    pub fn fetchHttpClient(self: *T) fetch.FetchHttpClient {
        return .{ .hub = &self.hub, .executor = self.executor };
    }
    pub fn fetchHttpClientWithUserAgent(self: *T, ua: Str) !fetch.FetchHttpClient {
        return self.fetchHttpClient().withUserAgent(ua);
    }
    pub fn run(self: *T, launch: p.VoidCallback) void {
        // Browser bootstrap awaits GPU device creation before entering WASM.
        if (self.lifecycle == .pending) self.lifecycle = .available;
        launch.invokeOnce(.{});
    }
    pub fn quit(_: *T) void {}
    pub fn quitsAfterLastWindowByDefault(_: *T) bool {
        return false;
    }
    pub fn restart(_: *T, _: ?Str, _: []const Str) void {}
    pub fn activate(_: *T, _: bool) void {}
    pub fn displays(self: *T) []const p.PlatformDisplay {
        return &self.monitors;
    }
    pub fn primaryDisplay(self: *T) ?p.PlatformDisplay {
        return self.monitors[0];
    }
    pub fn onDisplaysChanged(_: *T, cb: p.VoidCallback) void {
        p.discard(cb);
    }
    pub fn activeWindow(self: *T) ?t.WindowId {
        const w = W.from(self.window orelse return null);
        return if (w.closed) null else w.id;
    }
    pub fn openWindow(self: *T, id: t.WindowId, params: t.WindowParams) !p.PlatformWindow {
        switch (params.kind) {
            .normal => {},
            .anchored_popup => return error.PopupNotSupported,
            else => return error.UnsupportedWindowKind,
        }
        switch (self.lifecycle) {
            .pending => return error.GraphicsInitializationPending,
            .open => return error.AlreadyOpen,
            .closed => return error.ReopeningUnsupported,
            .unavailable => return error.GraphicsUnavailable,
            .available => {},
        }
        self.lifecycle = .unavailable;
        var window = W.open(self, id) catch |err| {
            self.host.send(.alert, .{ .text = @errorName(err) });
            return err;
        };
        errdefer {
            window.deinit();
            self.lifecycle = .unavailable;
        }
        if (params.titlebar) |bar| if (bar.title) |title| try window.setTitle(title.asStr());
        self.window = window;
        self.lifecycle = .open;
        // A browser can deny this request without user activation. The
        // fullscreenchange event, not this request, owns the observed state.
        switch (params.window_bounds) {
            .fullscreen => window.toggleFullscreen() catch {},
            .maximized => window.zoom() catch {},
            .windowed => {},
        }
        return window;
    }
    pub fn windowAppearance(self: *T) t.WindowAppearance {
        if (self.window) |window| return window.appearance();
        return if (@import("viewport.zig").Snapshot.get(self.host).flags & 4 != 0) .dark else .light;
    }
    pub fn openUrl(self: *T, url: Str) void {
        self.host.send(.url, .{ .text = url });
    }
    pub fn onOpenUrls(self: *T, cb: p.OpenUrlsCallback) void {
        self.callbacks.urls.replace(cb);
    }
    pub fn registerUrlScheme(_: *T, _: Str) p.ResultTask {
        return .ready({});
    }
    pub fn promptForPaths(_: *T, _: t.PathPromptOptions) p.PathsTask {
        return .ready(.{ .failure = error.WebPathsUnavailable });
    }
    pub fn promptForNewPath(_: *T, _: Str, _: ?Str) p.NewPathTask {
        return .ready(.{ .failure = error.WebPathsUnavailable });
    }
    pub fn revealPath(_: *T, _: Str) void {}
    pub fn openWithSystem(_: *T, _: Str) void {}
    pub fn onQuit(self: *T, cb: p.PredicateCallback) void {
        self.callbacks.quit.replace(cb);
    }
    pub fn onReopen(self: *T, cb: p.VoidCallback) void {
        self.callbacks.reopen.replace(cb);
    }
    pub fn preventAppNap(_: *T, _: Str) t.ActivityGuard {
        return .{};
    }
    pub fn preventIdleSleep(_: *T, _: Str) p.ActivityTask {
        return .ready(.{ .failure = error.WebIdleSleepUnsupported });
    }
    pub fn compositorName(_: *T) Str {
        return "Web";
    }
    pub fn appPath(_: *T) !p.Path {
        return error.WebPathsUnavailable;
    }
    pub fn pathForAuxiliaryExecutable(_: *T, _: Str) !p.Path {
        return error.WebPathsUnavailable;
    }
    pub fn setCursorStyle(self: *T, style: Cursor) void {
        self.active_cursor = switch (style) {
            .arrow => "default",
            .i_beam => "text",
            .crosshair => "crosshair",
            .closed_hand => "grabbing",
            .open_hand => "grab",
            .pointing_hand => "pointer",
            .resize_left, .resize_right, .resize_left_right => "ew-resize",
            .resize_up, .resize_down, .resize_up_down => "ns-resize",
            .resize_up_left_down_right => "nesw-resize",
            .resize_up_right_down_left => "nwse-resize",
            .resize_column => "col-resize",
            .resize_row => "row-resize",
            .i_beam_cursor_for_vertical_layout => "vertical-text",
            .operation_not_allowed => "not-allowed",
            .drag_link => "alias",
            .drag_copy => "copy",
            .contextual_menu => "context-menu",
        };
        if (self.cursor_visible) self.host.send(.cursor, .{ .text = self.active_cursor });
    }
    pub fn hideCursorUntilMouseMoves(self: *T) void {
        if (self.cursor_visible) self.host.send(.cursor, .{ .text = "none" });
        self.cursor_visible = false;
    }
    pub fn isCursorVisible(self: *T) bool {
        return self.cursor_visible;
    }
    pub fn shouldAutoHideScrollbars(_: *T) bool {
        return true;
    }
    pub fn readClipboard(_: *T, _: clip.ClipboardKind) ?clip.ClipboardItem {
        return null;
    }
    pub fn setClipboardImagePreferences(self: *T, value: clip.ClipboardImagePreferences) void {
        const copy = value.clone();
        self.prefs.deinit();
        self.prefs = copy;
    }
    pub fn readClipboardAsync(self: *T, kind: clip.ClipboardKind) p.ClipboardTask {
        if (kind != .standard) return .ready(.{ .failure = .unavailable });
        return clipboard.begin(&self.hub, self.executor, &self.prefs) catch .ready(.{ .failure = .unavailable });
    }
    pub fn writeClipboard(self: *T, kind: clip.ClipboardKind, value: clip.ClipboardItem) void {
        var item = value;
        defer item.deinit();
        if (kind != .standard) return;
        const text = (item.text(self.a) catch return) orelse return;
        defer self.a.free(text);
        self.host.send(.clipboard_write, .{ .text = text });
    }
    pub fn writeCredentials(_: *T, _: Str, _: Str, _: Str) p.ResultTask {
        return .ready(error.WebCredentialStorageUnavailable);
    }
    pub fn readCredentials(_: *T, _: Str) p.CredentialsTask {
        return .ready(.{ .success = null });
    }
    pub fn deleteCredentials(_: *T, _: Str) p.ResultTask {
        return .ready(error.WebCredentialStorageUnavailable);
    }
    pub fn keyboardLayout(_: *T) keys.PlatformKeyboardLayout {
        return @import("keyboard.zig").layout;
    }
    pub fn onKeyboardLayoutChange(self: *T, cb: p.VoidCallback) void {
        self.callbacks.layout.replace(cb);
    }

    pub fn deliver(self: *T, op: h.Event, packet: h.Packet) !bool {
        switch (op) {
            .job => return self.dispatcher.deliver(packet.id),
            .fonts_changed => {
                self.system.fontsChanged();
                if (self.on_fonts_changed) |notify| notify();
            },
            .clip_text, .clip_image, .clip_complete, .headers, .chunk, .fetch_end => return self.hub.complete(op, packet),
            .restore_cursor, .motion, .down => if (!self.cursor_visible) {
                self.cursor_visible = true;
                self.host.send(.cursor, .{ .text = self.active_cursor });
            },
            else => {},
        }
        var window = (self.window orelse return false).clone();
        defer window.deinit();
        const w = W.from(window);
        if (op == .paste) {
            if (packet.flags == 0) {
                try self.paste.add(self.a, packet.text, packet.data);
                return true;
            }
            defer self.paste.deinit(self.a);
            if (w.borrowEditor()) |value| {
                var access = value;
                defer access.deinit();
                if (try self.paste.item(self.a)) |item| try access.handler.paste(item);
            }
            return true;
        }
        return w.deliver(if (op == .fonts_changed) .redraw else op, packet);
    }
};
