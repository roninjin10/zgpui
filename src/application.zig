//! Application lifetime and platform event delivery. Zig rewrite of GPUI's
//! app.rs and window.rs at 8033604e6b36, under Apache-2.0.
//!
//! Application.init retains the platform and owns the text system, platform
//! windows and strong application handle. Borrowed backends must outlive it.
//! Launch callbacks receive *App. An application may outlive run on platforms
//! where launch returns immediately. Call deinit after event delivery stops.
const std = @import("std");
const Allocator = std.mem.Allocator;
const app = @import("app.zig");
const App = app.App;
const entity = @import("entity.zig");
const p = @import("platform.zig");
const t = p.types;
const animation = @import("animation.zig");
const text = @import("text_system.zig");
const executor = @import("executor.zig");
const common = @import("element/common.zig");
const Window = @import("window.zig").Window;
const assets = @import("assets.zig");
const SvgServices = @import("svg.zig").SvgServices;
const images = @import("image_loader.zig");
const http = @import("http_client.zig");
const fs = @import("file_system.zig");
const commands = @import("application/commands.zig");
const Host = @import("application/host.zig").Host;
pub const AnyWindowHandle = @import("application/handles.zig").AnyWindowHandle;
pub const WindowHandle = @import("application/handles.zig").WindowHandle;
pub const AsyncWindowContext = @import("application/handles.zig").AsyncWindowContext;
pub const QuitMode = enum { platform_default, last_window_closed, explicit };

/// All providers are retained. With a borrowed provider its underlying
/// resource must remain alive until the last background task finishes.
pub const ApplicationOptions = struct {
    asset_source: assets.AssetSource = .empty,
    file_system: ?fs.FileSystem = null,
    image_decoder: ?assets.ImageDecoder = null,
    http_client: ?http.HttpClient = null,
    clipboard_image_preferences: ?[]const assets.ImageFormat = null,
    quit_mode: QuitMode = .platform_default,
    windowing: ?t.WindowingRequest = null,
    accessibility_force_disabled: bool = false,
};

pub const Application = struct {
    runtime: *Runtime,

    pub fn init(a: Allocator, io: std.Io, platform: p.Platform) !Application {
        return initWithOptions(a, io, platform, .{});
    }

    pub fn initWithOptions(a: Allocator, io: std.Io, platform: p.Platform, options: ApplicationOptions) !Application {
        const runtime = try a.create(Runtime);
        errdefer a.destroy(runtime);
        var owner = try app.ApplicationHandle.init(a, io);
        errdefer owner.deinit();
        const fg = platform.foregroundExecutor();
        errdefer fg.deinit();
        const cx = &owner.cell.?.app;
        try animation.install(cx, fg.inner);
        try @import("asset_cache.zig").install(cx, fg);
        const epoch = try animation.syncedAnimationEpoch(cx);
        const system = try text.TextSystem.init(a, io, platform.textSystem());
        runtime.* = .{
            .owner = owner,
            .platform = platform.clone(),
            .foreground = fg,
            .text_system = system,
            .epoch = epoch,
            .quit_mode = options.quit_mode,
            .accessibility_force_disabled = options.accessibility_force_disabled,
        };
        errdefer runtime.platform.deinit();
        errdefer runtime.text_system.deinit();
        try runtime.installServices(options);
        var prefs = if (options.clipboard_image_preferences) |formats| try @import("clipboard.zig").ClipboardImagePreferences.init(a, formats) else null;
        defer if (prefs) |*value| value.deinit();
        cx.runtime = runtime;
        errdefer cx.runtime = null;
        try commands.install(cx, platform);
        if (prefs) |value| platform.setClipboardImagePreferences(value);
        if (options.windowing) |windowing| platform.setInitialWindowing(windowing);
        return .{ .runtime = runtime };
    }

    pub fn deinit(self: *Application) void {
        const rt = self.runtime;
        const cx = rt.appContext();
        const a = cx.allocator;
        std.debug.assert(cx.depth == 0);
        rt.shutting_down = true;
        while (rt.windows.count() > 0) {
            const host = rt.windows.values()[rt.windows.count() - 1];
            std.debug.assert(!host.busy);
            host.close();
        }
        rt.windows.deinit(a);
        commands.uninstall(rt);
        rt.menus.deinit(a);
        cx.runtime = null;
        rt.owner.beginShutdown() catch |err| switch (err) {
            error.Quitting => {},
            else => unreachable,
        };
        if (cx.tryGlobal(SvgServices)) |services| services.shutdown();
        rt.owner.deinit();
        rt.text_system.deinit();
        rt.foreground.deinit();
        rt.platform.deinit();
        a.destroy(rt);
        self.* = undefined;
    }

    pub fn handle(self: *const Application) app.ApplicationHandle {
        return self.runtime.owner.clone();
    }

    pub fn setQuitMode(self: *Application, mode: QuitMode) void {
        self.runtime.quit_mode = mode;
    }

    pub fn update(self: *Application, callback: anytype) @TypeOf(self.runtime.owner.tryUpdate(callback)) {
        return self.runtime.owner.tryUpdate(callback);
    }

    /// On success the platform owns the launch callback. Pointer captures
    /// remain borrowed. An asynchronous launch reports errors through check.
    pub fn run(self: *Application, callback: anytype) !void {
        const rt = self.runtime;
        if (rt.started) return error.AlreadyRunning;
        const Raw = @TypeOf(callback);
        const C = if (@typeInfo(Raw) == .@"fn") *const Raw else Raw;
        const Launch = struct {
            weak: app.AsyncApp,
            value: C,

            fn start(job: *@This()) void {
                const cb = if (@typeInfo(C) == .pointer) job.value else &job.value;
                job.weak.tryUpdate(cb) catch |err| {
                    const cell = job.weak.cell orelse return;
                    if (cell.strong > 0) cell.app.recordEffectError(err);
                };
            }
            pub fn deinit(job: *@This(), a: Allocator) void {
                common.drop(a, &job.value);
                job.weak.deinit();
            }
        };
        const a = rt.appContext().allocator;
        var weak = rt.owner.toAsync();
        const launch = p.VoidCallback.initOwned(a, Launch{ .weak = weak, .value = callback }, Launch.start) catch |err| {
            weak.deinit();
            return err;
        };
        rt.started = true;
        rt.platform.run(launch);
        try self.check();
    }

    pub fn check(self: *const Application) !void {
        try self.runtime.appContext().checkEffects();
    }
};

// Some 32-bit targets, including wasm32, cannot issue 64-bit atomics.
// Keep the ABI width and reject exhaustion rather than recycling a live ID.
var next_window_id = std.atomic.Value(usize).init(1);
fn allocateId() !t.WindowId {
    var id = next_window_id.load(.monotonic);
    while (id != std.math.maxInt(usize)) {
        id = next_window_id.cmpxchgWeak(id, id + 1, .monotonic, .monotonic) orelse return @fromBackingInt(id);
    }
    return error.TooManyWindows;
}

pub fn RootType(comptime B: type) type {
    const C = if (@typeInfo(B) == .pointer) @typeInfo(B).pointer.child else B;
    const F = if (@typeInfo(C) == .@"fn") C else @TypeOf(C.call);
    const Result = @typeInfo(F).@"fn".return_type orelse @compileError("a window builder must return an Entity(T) or !Entity(T)");
    return common.Payload(Result).Value;
}

/// Stable storage borrowed by the App and by its registered windows.
pub const Runtime = struct {
    owner: app.ApplicationHandle,
    platform: p.Platform,
    foreground: executor.ForegroundExecutor,
    text_system: text.TextSystem,
    epoch: std.Io.Timestamp,
    quit_mode: QuitMode = .platform_default,
    accessibility_force_disabled: bool = false,
    started: bool = false,
    shutting_down: bool = false,
    menus: commands.Menus = .{},
    windows: std.AutoArrayHashMapUnmanaged(t.WindowId, *Host) = .empty,

    fn installServices(self: *Runtime, options: ApplicationOptions) !void {
        const cx = self.appContext();
        const a = cx.allocator;
        var services = images.Services{};
        errdefer services.deinit();
        services.asset_source = options.asset_source.clone();
        if (options.http_client) |client| services.http_client = client.clone();
        services.file_system = if (options.file_system) |provider| provider.clone() else try fs.FileSystem.initOwned(a, fs.LocalFileSystem.init(cx.io));
        if (options.image_decoder) |decoder| {
            services.decoder = decoder.clone();
        } else if (comptime @import("builtin").os.tag == .macos or @import("builtin").os.tag == .ios) {
            services.decoder = try @import("apple_image.zig").initImageDecoder(a);
        } else {
            services.decoder = try @import("image_codec.zig").initImageDecoder(a);
        }
        try SvgServices.register(cx, services.asset_source, services.file_system, &self.text_system);
        services.svg_renderer = try cx.global(SvgServices).imageRenderer();
        try cx.setGlobal(services);
    }

    pub fn appContext(self: *const Runtime) *App {
        return &self.owner.cell.?.app;
    }

    pub fn lookup(self: *const Runtime, id: t.WindowId) ?*Host {
        const host = self.windows.get(id) orelse return null;
        return if (host.closing) null else host;
    }

    pub fn active(self: *const Runtime) ?*Host {
        return self.lookup(self.platform.activeWindow() orelse return null);
    }

    fn placement(self: *const Runtime) ?t.ActiveWindow {
        const host = self.active() orelse return null;
        return .{
            .display_id = if (host.native.display()) |screen| screen.id() else null,
            .window_bounds = host.native.windowBounds(),
        };
    }

    pub fn open(self: *Runtime, options: t.WindowOptions, builder: anytype) anyerror!WindowHandle(RootType(@TypeOf(builder))) {
        if (self.shutting_down) return error.Quitting;
        const cx = self.appContext();
        cx.startUpdate();
        defer cx.finishUpdate();
        const id = try allocateId();
        var params = options.toParams(self.placement(), self.platform.displayContext());
        defer params.deinit();
        const host = try Host.create(self, id, options, params);
        errdefer host.destroy();
        const value = try common.unwrap(entity.invoke(builder, .{ host.window, cx }));
        host.root = Window.Views.AnyView.from(value);
        host.window.root_view = host.root.?.entityId();
        try self.windows.putNoClobber(cx.allocator, id, host);
        errdefer _ = self.windows.orderedRemove(id);
        try host.attach();
        try host.draw(true);
        if (host.closing) return error.WindowClosed;
        host.busy = false;
        host.pacer.needs_present = true;
        try host.native.scheduleFrame();
        return .{ .id = id };
    }

    pub fn unregister(self: *Runtime, host: *Host) void {
        const removed = self.windows.orderedRemove(host.id);
        std.debug.assert(removed);
        host.destroy();
        if (self.shutting_down or self.windows.count() != 0) return;
        const should_quit = switch (self.quit_mode) {
            .platform_default => self.platform.quitsAfterLastWindowByDefault(),
            .last_window_closed => true,
            .explicit => false,
        };
        if (should_quit) self.platform.quit();
    }
};

test {
    _ = @import("application/tests.zig");
}
