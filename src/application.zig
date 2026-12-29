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
const Host = @import("application/host.zig").Host;
pub const AnyWindowHandle = @import("application/handles.zig").AnyWindowHandle;
pub const WindowHandle = @import("application/handles.zig").WindowHandle;
pub const AsyncWindowContext = @import("application/handles.zig").AsyncWindowContext;
pub const QuitMode = enum { platform_default, last_window_closed, explicit };

pub const Application = struct {
    runtime: *Runtime,

    pub fn init(a: Allocator, io: std.Io, platform: p.Platform) !Application {
        const runtime = try a.create(Runtime);
        errdefer a.destroy(runtime);
        var owner = try app.ApplicationHandle.init(a, io);
        errdefer owner.deinit();
        const fg = platform.foregroundExecutor();
        errdefer fg.deinit();
        const cx = &owner.cell.?.app;
        try animation.install(cx, fg.inner);
        try @import("asset_cache.zig").install(cx, fg);
        try cx.setGlobal(@import("image_loader.zig").Services{});
        const epoch = try animation.syncedAnimationEpoch(cx);
        const system = try text.TextSystem.init(a, io, platform.textSystem());
        runtime.* = .{
            .owner = owner,
            .platform = platform.clone(),
            .foreground = fg,
            .text_system = system,
            .epoch = epoch,
        };
        cx.runtime = runtime;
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
        cx.runtime = null;
        rt.owner.beginShutdown() catch |err| switch (err) {
            error.Quitting => {},
            else => unreachable,
        };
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

var next_window_id = std.atomic.Value(u64).init(1);
fn allocateId() !t.WindowId {
    var id = next_window_id.load(.monotonic);
    while (id != std.math.maxInt(u64)) {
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
    started: bool = false,
    shutting_down: bool = false,
    windows: std.AutoArrayHashMapUnmanaged(t.WindowId, *Host) = .empty,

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
