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
const signals = @import("application/events.zig");
pub const SHUTDOWN_TIMEOUT = signals.SHUTDOWN_TIMEOUT;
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
    /// Arguments are copied, and consumed by the next restart.
    restart_arguments: []const []const u8 = &.{},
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
        if (!fg.scheduler().isMainThread()) return error.NotMainThread;
        const cx = &owner.cell.?.app;
        try app.SystemWindowTabController.init(cx);
        try animation.install(cx, fg.inner);
        try @import("asset_cache.zig").install(cx, fg);
        const epoch = try animation.syncedAnimationEpoch(cx);
        const system = try text.TextSystem.init(a, io, platform.textSystem());
        runtime.* = .{
            .events = signals.Events.init(a, owner, platform) catch |err| {
                var owned = system;
                owned.deinit();
                return err;
            },
            .owner = owner,
            .platform = platform.clone(),
            .foreground = fg,
            .text_system = system,
            .epoch = epoch,
            .quit_mode = options.quit_mode,
            .power_mode = platform.powerMode(),
            .accessibility_force_disabled = options.accessibility_force_disabled,
        };
        errdefer runtime.platform.deinit();
        errdefer runtime.events.deinit(a, platform);
        errdefer runtime.text_system.deinit();
        try runtime.installServices(options);
        var prefs = if (options.clipboard_image_preferences) |formats| try @import("clipboard.zig").ClipboardImagePreferences.init(a, formats) else null;
        defer if (prefs) |*value| value.deinit();
        cx.runtime = runtime;
        owner.cell.?.session = fg.clone();
        errdefer cx.runtime = null;
        if (options.restart_arguments.len != 0) try signals.setRestartArguments(cx, options.restart_arguments);
        try commands.install(cx, platform);
        runtime.events.install(platform);
        if (prefs) |value| platform.setClipboardImagePreferences(value);
        if (options.windowing) |windowing| platform.setInitialWindowing(windowing);
        return .{ .runtime = runtime };
    }

    pub fn deinit(self: *Application) void {
        const rt = self.runtime;
        const cx = rt.appContext();
        const a = cx.allocator;
        std.debug.assert(cx.depth == 0);
        if (!rt.events.shutdown(rt)) @panic("application released during callback");
        rt.owner.cell.?.quitting = true;
        rt.windows.deinit(a);
        commands.uninstall(rt);
        rt.events.deinit(a, rt.platform);
        rt.glyphs.deinit(&rt.text_system);
        rt.menus.deinit(a);
        cx.runtime = null;
        if (cx.tryGlobal(SvgServices)) |services| services.shutdown();
        rt.owner.deinit();
        rt.text_system.deinit();
        rt.foreground.deinit();
        rt.platform.deinit();
        a.destroy(rt);
        self.* = undefined;
    }

    /// Stop accepting windows, invoke shutdown observers once, close windows,
    /// then wait for their futures under one shared deadline.
    pub fn shutdown(self: *Application) !void {
        if (!self.runtime.events.shutdown(self.runtime)) return error.Borrowed;
        try self.check();
    }

    /// The callback receives a borrowed slice of URLs.
    pub fn onOpenUrls(self: *Application, callback: anytype) !@import("subscription.zig").Subscription {
        return signals.listen(self.runtime.appContext(), .urls, callback);
    }
    pub fn onReopen(self: *Application, callback: anytype) !@import("subscription.zig").Subscription {
        return signals.listen(self.runtime.appContext(), .reopen, callback);
    }
    pub fn backgroundExecutor(self: *const Application) executor.BackgroundExecutor {
        return self.runtime.foreground.backgroundExecutor();
    }
    pub fn foregroundExecutor(self: *const Application) executor.ForegroundExecutor {
        return self.runtime.foreground.clone();
    }
    pub fn textSystem(self: *const Application) *text.TextSystem {
        return &self.runtime.text_system;
    }

    pub fn pathForAuxiliaryExecutable(self: *const Application, name: []const u8) anyerror!p.Path {
        return self.runtime.appContext().pathForAuxiliaryExecutable(name);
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

    /// On success, transfer this Application to the returned handle.
    /// Its last strong reference tears down the host and its windows.
    /// On failure, the caller still owns the Application.
    pub fn runEmbedded(self: *Application, callback: anytype) !app.ApplicationHandle {
        try self.run(callback);
        const handle_value = self.runtime.owner;
        handle_value.cell.?.finalize = releaseEmbedded;
        self.* = undefined;
        return handle_value;
    }
    fn releaseEmbedded(cx: *App) void {
        var owner: Application = .{ .runtime = cx.runtime.? };
        owner.deinit();
    }

    /// On success the platform owns the launch callback. Pointer captures
    /// remain borrowed. An asynchronous launch reports errors through check.
    pub fn run(self: *Application, callback: anytype) !void {
        const rt = self.runtime;
        if (rt.shutting_down) return error.Quitting;
        if (rt.started) return error.AlreadyRunning;
        const Raw = @TypeOf(callback);
        const C = if (@typeInfo(Raw) == .@"fn") *const Raw else Raw;
        const Launch = struct {
            weak: app.AsyncApp,
            value: C,

            fn start(job: *@This()) void {
                job.weak.tryUpdate(job) catch |err| {
                    const cell = job.weak.cell orelse return;
                    if (cell.strong > 0) {
                        // There may be no window or frame left to drive shutdown.
                        // Preserve the launch failure before requesting teardown.
                        cell.app.recordEffectError(err);
                        if (cell.app.runtime) |live| live.platform.quitAfterFailedLaunch();
                    }
                };
            }
            pub fn call(job: *@This(), cx: *App) !void {
                try cx.runtime.?.events.changed(cx);
                const cb = if (@typeInfo(C) == .pointer) job.value else &job.value;
                try common.unwrap(entity.invoke(cb, .{cx}));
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
    pub const Opening = struct { id: t.WindowId, previous: ?*const Opening, display_id: ?t.DisplayId = null };

    owner: app.ApplicationHandle,
    platform: p.Platform,
    foreground: executor.ForegroundExecutor,
    text_system: text.TextSystem,
    epoch: std.Io.Timestamp,
    quit_mode: QuitMode = .platform_default,
    accessibility_force_disabled: bool = false,
    started: bool = false,
    shutting_down: bool = false,
    power_mode: t.PowerMode = .unknown,
    // Register the ID before native construction and the root callback.
    // Builders may open further windows in the same app transaction.
    opening: ?*const Opening = null,
    events: signals.Events,
    glyphs: @import("application/glyphs.zig").Registrations = .{},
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
            services.decoder = try @import("apple_image.zig").deferredImageDecoder(a, cx.io);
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
        var registration = Opening{ .id = id, .previous = self.opening };
        self.opening = &registration;
        defer self.opening = registration.previous;
        var params = options.toParams(self.placement(), self.platform.displayContext());
        defer params.deinit();
        const host = try Host.create(self, id, options, params);
        errdefer host.destroy();
        registration.display_id = host.window.displayId();
        const scope = @import("window_context/routes.zig").CreationScope.init(cx, host.id);
        defer scope.deinit();
        const value = try common.unwrap(entity.invoke(builder, .{ host.window, cx }));
        host.root = Window.Views.AnyView.from(value);
        host.window.root_view = host.root.?.entityId();
        try self.windows.putNoClobber(cx.allocator, id, host);
        self.opening = registration.previous;
        errdefer _ = self.windows.orderedRemove(id);
        try host.attach();
        try host.draw(true);
        if (host.closing) return error.WindowClosed;
        // Keep the lease through native scheduling. A synchronous close
        // must leave rollback exclusively to this function.
        host.pacer.needs_present = true;
        try host.native.scheduleFrame();
        if (host.closing) return error.WindowClosed;
        host.busy = false;
        return .{ .id = id };
    }

    pub fn unregister(self: *Runtime, host: *Host) void {
        const removed = self.windows.orderedRemove(host.id);
        std.debug.assert(removed);
        const id = host.id;
        host.destroy();
        if (self.shutting_down) return;
        const cx = self.appContext();
        cx.startUpdate();
        self.events.emit(cx, .{ .closed = id });
        cx.finishUpdate();
        if (self.windows.count() != 0 or self.opening != null) return;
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
