//! Scene and process lifetime. Apache-2.0 Zig rewrite of
//! crates/gpui_platform_ios/src/ios/application.rs at 8033604e6b36.
const std = @import("std");
const p = @import("../platform.zig");
const t = p.types;
const apple = @import("../apple_display.zig");
const Window = @import("window.zig").IosWindow;
const display = @import("display.zig");
const n = @import("native.zig");
const send = n.send;
const Id = n.Id;
const Sel = n.Sel;
const Allocator = std.mem.Allocator;
const testing = std.testing;
extern fn _NSGetArgc() *c_int;
extern fn _NSGetArgv() *[*]?[*:0]u8;
extern fn UIApplicationMain(c_int, [*]?[*:0]u8, ?Id, ?Id) c_int;
extern const NSUserActivityTypeBrowsingWeb: Id;

/// A bounded iteration snapshot without per-frame allocation. Entries removed
/// during traversal become holes until the outermost pass finishes. Appends
/// never reuse these holes, even when a new window reuses the same address.
fn Registry(comptime W: type) type {
    return struct {
        const Self = @This();
        entries: std.ArrayList(?*W) = .empty,
        depth: usize = 0,

        pub fn register(self: *Self, a: Allocator, w: *W) !void {
            try self.entries.append(a, w);
        }
        pub fn unregister(self: *Self, w: *W) void {
            for (self.entries.items, 0..) |entry, i| {
                if (entry != w) continue;
                if (self.depth == 0) {
                    _ = self.entries.orderedRemove(i);
                } else self.entries.items[i] = null;
                return;
            }
        }
        fn visit(self: *Self, comptime callback: anytype, args: anytype) void {
            self.depth += 1;
            defer {
                self.depth -= 1;
                if (self.depth == 0) {
                    var count: usize = 0;
                    for (self.entries.items) |entry| if (entry) |live| {
                        self.entries.items[count] = live;
                        count += 1;
                    };
                    self.entries.shrinkRetainingCapacity(count);
                }
            }
            const count = self.entries.items.len;
            for (0..count) |i| {
                const window = self.entries.items[i] orelse continue;
                // A native callback can release the last external window.
                var guard = window.hold();
                defer guard.deinit();
                @call(.auto, callback, .{window} ++ args);
            }
        }
        fn notify(self: *Self, phase: t.AppLifecyclePhase) void {
            switch (phase) {
                .foreground => self.visit(W.notifyVisibility, .{t.WindowVisibility.visible}),
                .active, .inactive => self.visit(W.notifyActive, .{phase == .active}),
                .background, .disconnected => {
                    self.visit(W.notifyActive, .{false});
                    self.visit(W.notifyVisibility, .{t.WindowVisibility.hidden});
                },
            }
        }
    };
}

const FrameRate = extern struct { minimum: f32, maximum: f32, preferred: f32 };
fn preferredRate(max: f32) FrameRate {
    return .{ .minimum = @min(max, 80), .maximum = max, .preferred = max };
}

pub const Callbacks = struct {
    launch: p.Slot(p.VoidCallback) = .{},
    quit: p.Slot(p.PredicateCallback) = .{},
    memory: p.Slot(p.VoidCallback) = .{},
    urls: p.Slot(p.OpenUrlsCallback) = .{},
    lifecycle: p.Slot(p.LifecycleCallback) = .{},

    fn deinit(self: *Callbacks) void {
        inline for (@typeInfo(Callbacks).@"struct".field_names) |name| @field(self, name).deinit();
    }
    fn browsing(self: *Callbacks, is_web: bool, url: ?[]const u8) void {
        if (is_web) _ = self.urls.invoke(.{&.{url orelse return}});
    }
};

pub const Application = struct {
    allocator: Allocator,
    weak: p.Platform = undefined,
    running: bool = false,
    callbacks: Callbacks = .{},
    scene: ?Id = null,
    link: ?apple.DisplayLink = null,
    windows: Registry(Window) = .{},

    pub fn deinit(self: *Application) void {
        if (current == self) current = null;
        self.disconnect();
        for (self.windows.entries.items) |entry| if (entry) |window| {
            window.application = null;
        };
        self.windows.entries.deinit(self.allocator);
        self.callbacks.deinit();
    }

    pub fn run(self: *Application, launch: p.VoidCallback) !void {
        if (!n.onMain() or current != null or self.running) {
            p.discard(launch);
            return if (!n.onMain()) error.NotMainThread else error.AlreadyRunning;
        }
        self.callbacks.launch.replace(launch);
        defer self.callbacks.launch.deinit();
        try SceneDelegate.register(installScene);
        try AppDelegate.register(installApp);
        const name = try n.string("GPUIIosAppDelegate");
        self.running = true;
        generation += 1;
        current = self;
        defer {
            current = null;
            self.disconnect();
        }
        _ = UIApplicationMain(_NSGetArgc().*, _NSGetArgv().*, null, name);
    }

    pub fn activeWindow(self: *Application) ?t.WindowId {
        for (self.windows.entries.items) |entry| {
            const window = entry orelse continue;
            if (window.isActive()) return window.handle;
        }
        return null;
    }

    fn disconnect(self: *Application) void {
        var old_link = self.link;
        const old_scene = self.scene;
        self.link = null;
        self.scene = null;
        if (old_link) |*link| link.deinit();
        if (old_scene) |scene| n.release(scene);
    }

    fn notify(self: *Application, phase: t.AppLifecyclePhase) void {
        switch (phase) {
            .foreground, .background => if (self.link) |*link| link.setPaused(phase == .background),
            .disconnected => self.disconnect(),
            .active, .inactive => {},
        }
        self.windows.notify(phase);
        _ = self.callbacks.lifecycle.invoke(.{phase});
    }

    fn openContexts(self: *Application, contexts: Id) !void {
        const count = send(usize, contexts, "count", .{});
        if (count == 0) return;
        const urls = try self.allocator.alloc([]const u8, count);
        defer self.allocator.free(urls);
        const iter = n.get(contexts, "objectEnumerator") orelse return;
        var used: usize = 0;
        while (n.get(iter, "nextObject")) |context| {
            const url = n.get(n.get(context, "URL"), "absoluteString") orelse continue;
            urls[used] = n.utf8(url) orelse continue;
            used += 1;
        }
        _ = self.callbacks.urls.invoke(.{urls[0..used]});
    }

    fn activity(self: *Application, obj: Id) void {
        const kind = n.get(obj, "activityType") orelse return;
        const web = send(bool, kind, "isEqualToString:", .{NSUserActivityTypeBrowsingWeb});
        const url = if (web) n.get(n.get(obj, "webpageURL"), "absoluteString") else null;
        self.callbacks.browsing(web, if (url) |str| n.utf8(str) else null);
    }

    fn tick(context: ?Id) void {
        const self: *Application = @ptrCast(@alignCast(context.?));
        var guard = self.weak.clone();
        defer guard.deinit();
        self.windows.visit(Window.requestFrame, .{});
    }

    fn connect(self: *Application, scene: Id, options: ?Id) !void {
        if (self.scene != null) return error.MultipleWindowScenesUnsupported;
        self.scene = n.retain(scene);
        _ = self.callbacks.launch.invokeOnce(.{});
        if (self.scene != scene) return;
        self.windows.visit(Window.attachToScene, .{scene});
        // UIKit can supply nil for both supposedly nonnull launch sets.
        if (n.get(options, "URLContexts")) |contexts| self.openContexts(contexts) catch |err| n.report(err);
        if (n.get(n.get(options, "userActivities"), "objectEnumerator")) |iter| {
            while (n.get(iter, "nextObject")) |obj| self.activity(obj);
        }
        if (self.scene != scene) return;
        if (self.link) |*old| old.deinit();
        self.link = null;
        const screen = n.get(scene, "screen") orelse return error.NoDisplay;
        const max = display.maximumRate(screen);
        const link = try apple.DisplayLink.initPaused(.{ .receiver = n.class("CADisplayLink") }, .{ .context = self, .call = tick });
        if (n.responds(link.link, "setPreferredFrameRateRange:")) {
            send(void, link.link, "setPreferredFrameRateRange:", .{preferredRate(max)});
        } else {
            send(void, link.link, "setPreferredFramesPerSecond:", .{@as(isize, @intFromFloat(max))});
        }
        self.link = link;
    }
};

// UIKit constructs the delegates by class name, including during restoration.
// An old delegate must never route a message to a subsequent application.
var current: ?*Application = null;
var generation: u64 = 0;
const AppDelegate = n.Class(u64, "GPUIIosAppDelegate", "NSObject");
const SceneDelegate = n.Class(u64, "GPUIIosSceneDelegate", "NSObject");

pub fn refreshStatusBar() void {
    if (!n.onMain()) return;
    const app = current orelse return;
    var guard = app.weak.clone();
    defer guard.deinit();
    app.windows.visit(Window.refreshStatusBar, .{});
}

fn appInit(obj: Id, cmd: Sel) callconv(.c) ?Id {
    const delegate = n.super(?Id, obj, "NSObject", cmd, .{}) orelse return null;
    AppDelegate.state(delegate).* = if (current != null) generation else 0;
    return delegate;
}
fn sceneInit(obj: Id, cmd: Sel) callconv(.c) ?Id {
    const delegate = n.super(?Id, obj, "NSObject", cmd, .{}) orelse return null;
    SceneDelegate.state(delegate).* = if (current != null) generation else 0;
    return delegate;
}
fn installApp(cls: Id) !void {
    try n.protocol(cls, "UIApplicationDelegate");
    try n.method(cls, "init", &appInit, "@@:");
    try n.method(cls, "application:didFinishLaunchingWithOptions:", &launched, "B@:@@");
    try n.method(cls, "application:configurationForConnectingSceneSession:options:", &configuration, "@@:@@@");
    try n.method(cls, "applicationDidReceiveMemoryWarning:", &memoryWarning, "v@:@");
    try n.method(cls, "applicationWillTerminate:", &terminate, "v@:@");
}
fn launched(_: Id, _: Sel, _: Id, _: ?Id) callconv(.c) bool {
    return true;
}
fn configuration(_: Id, _: Sel, _: Id, session: Id, _: ?Id) callconv(.c) ?Id {
    const role = n.get(session, "role") orelse return null;
    const name = n.string("Default Configuration") catch return null;
    const config = n.create(n.class("UISceneConfiguration"), "initWithName:sessionRole:", .{ name, role }) catch return null;
    send(void, config, "setDelegateClass:", .{SceneDelegate.cls});
    return n.autorelease(config);
}
fn memoryWarning(obj: Id, _: Sel, _: Id) callconv(.c) void {
    const app = current orelse return;
    if (AppDelegate.state(obj).* != generation) return;
    var guard = app.weak.clone();
    defer guard.deinit();
    _ = app.callbacks.memory.invoke(.{});
}
fn terminate(obj: Id, _: Sel, _: Id) callconv(.c) void {
    const app = current orelse return;
    if (AppDelegate.state(obj).* != generation) return;
    var guard = app.weak.clone();
    defer guard.deinit();
    // UIApplication's termination notification cannot be vetoed.
    _ = app.callbacks.quit.invokeOnce(.{});
}
fn installScene(cls: Id) !void {
    try n.protocol(cls, "UIWindowSceneDelegate");
    try n.method(cls, "init", &sceneInit, "@@:");
    try n.method(cls, "scene:willConnectToSession:options:", &willConnect, "v@:@@@");
    try n.method(cls, "sceneDidDisconnect:", &lifecycle(.disconnected).receive, "v@:@");
    try n.method(cls, "sceneWillEnterForeground:", &lifecycle(.foreground).receive, "v@:@");
    try n.method(cls, "sceneDidBecomeActive:", &lifecycle(.active).receive, "v@:@");
    try n.method(cls, "sceneWillResignActive:", &lifecycle(.inactive).receive, "v@:@");
    try n.method(cls, "sceneDidEnterBackground:", &lifecycle(.background).receive, "v@:@");
    try n.method(cls, "scene:openURLContexts:", &openUrls, "v@:@@");
    try n.method(cls, "scene:continueUserActivity:", &continueActivity, "v@:@@");
}
fn willConnect(obj: Id, _: Sel, scene: Id, _: Id, options: ?Id) callconv(.c) void {
    const app = current orelse return;
    if (SceneDelegate.state(obj).* != generation or !n.isKind(scene, n.class("UIWindowScene"))) return;
    var guard = app.weak.clone();
    defer guard.deinit();
    app.connect(scene, options) catch |err| n.report(err);
}
fn owner(obj: Id, scene: Id) ?*Application {
    const app = current orelse return null;
    return if (SceneDelegate.state(obj).* == generation and app.scene == scene) app else null;
}
fn lifecycle(comptime phase: t.AppLifecyclePhase) type {
    return struct {
        fn receive(obj: Id, _: Sel, scene: Id) callconv(.c) void {
            const app = owner(obj, scene) orelse return;
            var guard = app.weak.clone();
            defer guard.deinit();
            app.notify(phase);
        }
    };
}
fn openUrls(obj: Id, _: Sel, scene: Id, contexts: ?Id) callconv(.c) void {
    const app = owner(obj, scene) orelse return;
    var guard = app.weak.clone();
    defer guard.deinit();
    app.openContexts(contexts orelse return) catch |err| n.report(err);
}
fn continueActivity(obj: Id, _: Sel, scene: Id, activity: ?Id) callconv(.c) void {
    const app = owner(obj, scene) orelse return;
    var guard = app.weak.clone();
    defer guard.deinit();
    app.activity(activity orelse return);
}

test "ios.application display link requests the full screen rate" {
    try testing.expectEqualDeep(FrameRate{ .minimum = 80, .maximum = 120, .preferred = 120 }, preferredRate(120));
    try testing.expectEqualDeep(FrameRate{ .minimum = 60, .maximum = 60, .preferred = 60 }, preferredRate(60));
}

const CallbackProbe = struct {
    callbacks: *Callbacks,
    launches: usize = 0,
    warnings: usize = 0,
    urls: usize = 0,
    phases: [2]t.AppLifecyclePhase = undefined,
    phase_count: usize = 0,
    const url = "https://example.com/thread/123?source=link#selection";
    fn launch(self: *CallbackProbe) void {
        self.launches += 1;
        self.callbacks.memory.replace(.init(self, warning));
    }
    fn warning(self: *CallbackProbe) void {
        self.warnings += 1;
        _ = self.callbacks.memory.invoke(.{});
    }
    fn receive(self: *CallbackProbe, urls: []const []const u8) void {
        if (urls.len == 1 and std.mem.eql(u8, url, urls[0])) self.urls += 1;
    }
    fn phase(self: *CallbackProbe, value: t.AppLifecyclePhase) void {
        self.phases[self.phase_count] = value;
        self.phase_count += 1;
        self.callbacks.lifecycle.replace(.init(self, remove));
    }
    fn remove(self: *CallbackProbe, value: t.AppLifecyclePhase) void {
        self.phases[self.phase_count] = value;
        self.phase_count += 1;
        _ = self.callbacks.lifecycle.take();
        _ = self.callbacks.lifecycle.invoke(.{.inactive});
    }
};

test "ios.application launch once, isolated memory callbacks and lifecycle replacement" {
    var first = Callbacks{};
    defer first.deinit();
    var second = Callbacks{};
    defer second.deinit();
    var probe = CallbackProbe{ .callbacks = &first };
    first.launch.replace(.init(&probe, CallbackProbe.launch));
    _ = first.launch.invokeOnce(.{});
    _ = first.launch.invokeOnce(.{});
    try testing.expectEqual(1, probe.launches);
    _ = second.memory.invoke(.{});
    _ = first.memory.invoke(.{});
    _ = first.memory.invoke(.{});
    try testing.expectEqual(2, probe.warnings);
    first.lifecycle.replace(.init(&probe, CallbackProbe.phase));
    _ = first.lifecycle.invoke(.{.foreground});
    _ = first.lifecycle.invoke(.{.active});
    _ = first.lifecycle.invoke(.{.disconnected});
    try testing.expectEqual(2, probe.phase_count);
    try testing.expectEqualSlices(t.AppLifecyclePhase, &.{ .foreground, .active }, &probe.phases);
}

test "ios.application browsing preserves query and fragment, ignores unrelated and nil activities" {
    var callbacks = Callbacks{};
    defer callbacks.deinit();
    var probe = CallbackProbe{ .callbacks = &callbacks };
    callbacks.urls.replace(.init(&probe, CallbackProbe.receive));
    callbacks.browsing(true, null);
    callbacks.browsing(false, CallbackProbe.url);
    try testing.expectEqual(0, probe.urls);
    callbacks.browsing(true, CallbackProbe.url);
    try testing.expectEqual(1, probe.urls);
}

const SampleWindow = struct {
    registry: *Registry(SampleWindow),
    holds: usize = 0,
    remove: ?*SampleWindow = null,
    add: ?*SampleWindow = null,
    active: usize = 0,
    visible: usize = 0,
    hidden: usize = 0,
    nested: usize = 0,

    fn hold(self: *SampleWindow) *SampleWindow {
        self.holds += 1;
        return self;
    }
    fn deinit(self: *SampleWindow) void {
        self.holds -= 1;
    }
    fn inner(self: *SampleWindow) void {
        self.nested += 1;
    }
    fn notifyActive(self: *SampleWindow, _: bool) void {
        std.debug.assert(self.holds != 0);
        self.active += 1;
        if (self.remove) |old| {
            self.remove = null;
            self.registry.unregister(old);
        }
        if (self.add) |fresh| {
            self.add = null;
            self.registry.register(testing.allocator, fresh) catch unreachable;
            self.registry.visit(inner, .{});
        }
    }
    fn notifyVisibility(self: *SampleWindow, value: t.WindowVisibility) void {
        if (value == .hidden) self.hidden += 1 else self.visible += 1;
    }
};

test "ios.application reentrant registry skips removed entries and revisits visibility separately" {
    var registry = Registry(SampleWindow){};
    defer registry.entries.deinit(testing.allocator);
    var removed = SampleWindow{ .registry = &registry };
    var added = SampleWindow{ .registry = &registry };
    var first = SampleWindow{ .registry = &registry, .remove = &removed, .add = &added };
    try registry.register(testing.allocator, &first);
    try registry.register(testing.allocator, &removed);
    registry.notify(.background);
    try testing.expectEqual(1, first.active);
    try testing.expectEqual(0, removed.active + removed.hidden + removed.nested);
    try testing.expectEqual(0, added.active);
    try testing.expectEqual(1, first.hidden);
    try testing.expectEqual(1, added.hidden);
    try testing.expectEqual(1, first.nested);
    try testing.expectEqual(1, added.nested);
    try testing.expectEqual(2, registry.entries.items.len);
    registry.notify(.foreground);
    registry.notify(.active);
    registry.notify(.inactive);
    registry.notify(.disconnected);
    try testing.expectEqual(3, added.active);
    try testing.expectEqual(2, added.hidden);
    try testing.expectEqual(1, added.visible);
    try testing.expectEqual(0, first.holds + added.holds);
    // Re-register the same address while iterating to exercise the ABA case.
    first.remove = &added;
    first.add = &added;
    registry.notify(.active);
    try testing.expectEqual(3, added.active);
    try testing.expectEqual(2, registry.entries.items.len);
    registry.unregister(&first);
    registry.unregister(&added);
    try testing.expectEqual(0, registry.entries.items.len);
}

fn failedRegistration(a: Allocator) !void {
    var registry = Registry(SampleWindow){};
    defer registry.entries.deinit(a);
    var w = SampleWindow{ .registry = &registry };
    try registry.register(a, &w);
    try testing.expectEqual(&w, registry.entries.items[0].?);
}

test "ios.application registration allocation failure preserves ownership" {
    try testing.checkAllAllocationFailures(testing.allocator, failedRegistration, .{});
}
