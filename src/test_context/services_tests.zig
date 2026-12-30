//! App lifecycle, service simulations and teardown cases from GPUI's
//! app/test_context.rs. Zig rewrite under Apache-2.0.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const app = @import("../app.zig");
const App = app.App;
const p = @import("../platform.zig");
const types = p.types;
const Window = @import("../window.zig").Window;
const ctx = @import("../test_context.zig");
const Test = ctx.TestAppContext;
const s = @import("../scheduler.zig");
const eq = t.expectEqual;
const expect = t.expect;
const strings = t.expectEqualStrings;
const Str = []const u8;

const Quit = struct {
    requested: usize = 0,
    polled: usize = 0,
    const Complete = struct {
        pub const Output = void;
        quit: *Quit,
        pub fn poll(self: *@This(), _: s.Waker) s.Poll(void) {
            self.quit.polled += 1;
            return .{ .ready = {} };
        }
    };
    pub fn call(self: *Quit, _: *App) Complete {
        self.requested += 1;
        return .{ .quit = self };
    }
};

test "context port quit is a platform request, cleanup futures run and windows unregister" {
    for ([_]bool{ false, true }) |from_app| {
        var quit = Quit{};
        var cx = try Test.single(a, t.io);
        defer cx.deinit();
        var visual = try cx.addEmptyWindow();
        defer visual.deinit();
        var sub = try cx.onAppQuit(&quit);
        sub.detach();
        if (from_app) try cx.update(App.quit) else cx.quit();
        try eq(0, quit.requested);
        try cx.runUntilParked();
        try eq(1, quit.requested);
        try eq(1, quit.polled);
        try t.expectError(error.WindowClosed, visual.platformWindow());
        try cx.shutdown();
        try eq(1, quit.requested);
    }
}

test "context port platform decides default quit after last window closes" {
    for ([_]types.OperatingSystem{ .mac, .windows, .linux }) |os| {
        var quit = Quit{};
        var cx = try Test.single(a, t.io);
        defer cx.deinit();
        cx.platform().setPlatformInfo(.{ .os = os, .target = .native });
        cx.state.application.setQuitMode(.platform_default);
        var sub = try cx.onAppQuit(&quit);
        defer sub.deinit();
        var visual = try cx.addEmptyWindow();
        defer visual.deinit();
        try visual.update(struct {
            fn close(w: *Window, _: *App) void {
                w.removeWindow();
            }
        }.close);
        try cx.runUntilParked();
        try eq(os != .mac, quit.polled == 1);
    }
}

test "context port harness seeded async and borrowed app callbacks shut down on every attempt" {
    const Case = struct {
        quit: Quit = .{},
        const Register = struct {
            quit: *Quit,
            pub fn call(self: *@This(), target: *App) !void {
                var registration = try ctx.listen(target, .quit, self.quit);
                registration.detach();
            }
        };
        pub fn call(self: *@This(), cx: *Test, seed: u64) !s.Timer {
            try eq(cx.scheduler().seed, seed);
            try strings("shutdown", cx.testFunctionName().?);
            if (seed == 0) {
                var register = Register{ .quit = &self.quit };
                try cx.update(&register);
            } else {
                var registration = try cx.onAppQuit(&self.quit);
                registration.detach();
            }
            return cx.backgroundExecutor().timer(.fromMilliseconds(2));
        }
    };
    var job = Case{};
    try ctx.runTest(a, t.io, "shutdown", .{ .environment = .{}, .explicit_seeds = &.{ 0, 3085 }, .log_seeds = false }, &job);
    try eq(2, job.quit.polled);
    try ctx.runTest(a, t.io, "shutdown", .{ .environment = .{}, .iterations = 4, .log_seeds = false }, &job);
    try eq(6, job.quit.polled);
}

test "context port display lifecycle and memory subscriptions flush deferred effects and cancel" {
    const Events = struct {
        phases: [5]types.AppLifecyclePhase = undefined,
        count: usize = 0,
        memory: usize = 0,
        displays: [3]types.DisplayEvent = undefined,
        display_count: usize = 0,
        const State = @This();
        const Lifecycle = struct {
            state: *State,
            pub fn call(self: *@This(), phase: types.AppLifecyclePhase, cx: *App) !void {
                self.state.phases[self.state.count] = phase;
                self.state.count += 1;
                try cx.deferCallback(marker);
            }
        };
        const Screen = struct {
            state: *State,
            pub fn call(self: *@This(), event: types.DisplayEvent, cx: *App) !void {
                self.state.displays[self.state.display_count] = event;
                self.state.display_count += 1;
                try cx.deferCallback(marker);
            }
        };
        fn marker(cx: *App) !void {
            try cx.setGlobal(@as(u32, 77));
        }
        pub fn call(self: *State, _: *App) void {
            self.memory += 1;
        }
    };
    var events = Events{};
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    var displays = try cx.observeDisplays(Events.Screen{ .state = &events });
    defer displays.deinit();
    try cx.platform().simulateDisplayAdded(.init(2), null);
    try eq(types.DisplayId.init(2), events.displays[0].added);
    try cx.platform().simulateDisplayRefreshIntervalChange(.init(2), .fromMilliseconds(8));
    try cx.platform().simulateDisplayRefreshIntervalChange(.init(2), .fromMilliseconds(8));
    try eq(2, events.display_count);
    const changed = events.displays[1].changed;
    try eq(types.DisplayId.init(2), changed.id);
    try expect(changed.changes.refresh_interval and !changed.changes.bounds);
    cx.platform().simulateDisplayRemoved(.init(2));
    try eq(types.DisplayId.init(2), events.displays[2].removed);
    try expect(try cx.hasGlobal(u32));
    var phases = try cx.onAppLifecycle(Events.Lifecycle{ .state = &events });
    const requested = [_]types.AppLifecyclePhase{ .foreground, .active, .inactive, .background, .disconnected };
    for (requested) |phase| cx.platform().simulateAppLifecycle(phase);
    try eq(requested, events.phases);
    phases.deinit();
    cx.platform().simulateAppLifecycle(.foreground);
    try eq(5, events.count);
    var pressure = try cx.onMemoryWarning(&events);
    cx.platform().simulateMemoryWarning();
    cx.platform().simulateMemoryWarning();
    pressure.deinit();
    cx.platform().simulateMemoryWarning();
    try eq(2, events.memory);
    try cx.check();
}

test "context port embedded launch installs weak callbacks, receives URLs and replaces reopen" {
    const Receiver = struct {
        opens: usize = 0,
        urls: usize = 0,
        const State = @This();
        const Url = struct {
            state: *State,
            pub fn call(self: *@This(), urls: []const Str, _: *App) !void {
                try strings("example://one", urls[0]);
                self.state.urls += 1;
            }
        };
        const Deferred = struct {
            state: *State,
            pub fn call(self: *@This(), _: *App) void {
                self.state.opens += 1;
            }
        };
        fn replaced(_: *App) void {
            @panic("obsolete callback");
        }
        pub fn call(self: *State, cx: *App) !void {
            try cx.deferCallback(Deferred{ .state = self });
        }
    };
    var receiver = Receiver{};
    var cx = try Test.single(a, t.io);
    var backend = cx.platform().clone();
    defer backend.deinit();
    try expect(backend.state.lifecycle.value != null);
    try cx.onReopen(Receiver.replaced);
    try cx.onReopen(&receiver);
    try cx.onOpenUrls(Receiver.Url{ .state = &receiver });
    backend.simulateReopen();
    backend.simulateOpenUrls(&.{"example://one"});
    try eq(1, receiver.opens);
    try eq(1, receiver.urls);
    try cx.check();
    cx.deinit();
    backend.simulateReopen();
    backend.simulateOpenUrls(&.{"example://one"});
    try eq(1, receiver.opens);
    try eq(1, receiver.urls);
}

test "context port system notifications, identity, tag replacement, body and action responses, deferred dismissal" {
    const Response = types.SystemNotificationResponse;
    const Receiver = struct {
        body: usize = 0,
        actions: usize = 0,
        const Dismiss = struct {
            response: Response,
            pub fn call(self: *@This(), cx: *App) void {
                var task = cx.platform().dismissSystemNotification(self.response.tag.asStr());
                task.detach();
            }
            pub fn deinit(self: *@This()) void {
                self.response.deinit();
            }
        };
        pub fn call(self: *@This(), response: Response, cx: *App) !void {
            try expect(response.tag.eqlStr("thread-1"));
            if (response.action_id) |id| {
                try expect(id.eqlStr("open"));
                self.actions += 1;
                var owned = Dismiss{ .response = response.clone() };
                errdefer owned.deinit();
                try cx.deferCallback(owned);
            } else self.body += 1;
        }
    };
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    const platform = try cx.read(App.platform);
    const host = cx.platform();
    var first = try types.SystemNotification.init(a, "thread-1", "Task started", "Running tests", &.{});
    defer first.deinit(a);
    var last = try types.SystemNotification.init(a, "thread-1", "Task finished", "All tests passed", &.{.{ .id = .newStatic("open"), .label = .newStatic("Open") }});
    defer last.deinit(a);
    platform.showSystemNotification(first);
    try eq(0, host.shownSystemNotifications().len);
    try eq(0, host.deliveredSystemNotifications().len);
    platform.setAppIdentity("com.example.tasks", "Tasks");
    platform.showSystemNotification(first);
    platform.showSystemNotification(last);
    try expect(host.appIdentity().?.identifier.eqlStr("com.example.tasks"));
    try expect(host.appIdentity().?.name.eqlStr("Tasks"));
    try eq(2, host.shownSystemNotifications().len);
    try eq(1, host.deliveredSystemNotifications().len);
    try expect(last.eql(host.deliveredSystemNotifications()[0]));
    var old = Receiver{};
    var current = Receiver{};
    try cx.onSystemNotificationResponse(&old);
    try cx.onSystemNotificationResponse(&current);
    host.simulateSystemNotificationResponse(.{ .tag = .newStatic("thread-1") });
    host.simulateSystemNotificationResponse(.{ .tag = .newStatic("thread-1"), .action_id = .newStatic("open") });
    try cx.check();
    try eq(0, old.body + old.actions);
    try eq(1, current.body);
    try eq(1, current.actions);
    try eq(0, host.deliveredSystemNotifications().len);
    try expect(host.dismissedSystemNotifications()[0].eqlStr("thread-1"));
}

test "context port in-memory fixture credentials overwrite, delete and isolate keys" {
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    const platform = try cx.read(App.platform);
    var missing = platform.readCredentials("one");
    try expect(missing.poll(.noop).ready.success == null);
    for ([_]Str{ "one", "two", "one" }, [_]Str{ "alice", "carol", "bob" }, [_]Str{ "first", "other", "second" }) |key, user, data| {
        var save = platform.writeCredentials(key, user, data);
        try save.poll(.noop).ready;
    }
    var first = platform.readCredentials("one");
    var result = first.poll(.noop).ready;
    defer result.deinit();
    try strings("bob", result.success.?.username);
    try strings("second", result.success.?.password);
    var erase = platform.deleteCredentials("one");
    try erase.poll(.noop).ready;
    var gone = platform.readCredentials("one");
    try expect(gone.poll(.noop).ready.success == null);
    var second = platform.readCredentials("two");
    var other = second.poll(.noop).ready;
    defer other.deinit();
    try strings("carol", other.success.?.username);
    try strings("other", other.success.?.password);
}

test "context port simulated paths, URL registration, selection and cancellation" {
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    const platform = try cx.read(App.platform);
    const host = cx.platform();
    try expect(host.revealedPath() == null);
    platform.revealPath("/fixture");
    platform.openWithSystem("/fixture");
    try strings("/fixture", host.revealedPath().?);
    try strings("/fixture", host.openedPath().?);
    try t.expectError(error.AppPathUnavailable, platform.appPath());
    try t.expectError(error.AuxiliaryExecutableUnavailable, platform.pathForAuxiliaryExecutable("helper"));
    var scheme = platform.registerUrlScheme("gpui-test-platform");
    try scheme.poll(.noop).ready;
    const Options = types.PathPromptOptions;
    const Selection = struct {
        fn multiple(options: *const Options) ?[]const Str {
            std.debug.assert(options.multiple and std.mem.eql(u8, options.starting_directory.?, "/projects"));
            return &.{ "/a", "/b" };
        }
        fn cancel(options: *const Options) ?[]const Str {
            std.debug.assert(options.starting_directory == null);
            return null;
        }
    };
    try expect(!host.didPromptForPaths());
    var paths = platform.promptForPaths(.{ .files = false, .directories = true, .multiple = true, .starting_directory = "/projects" });
    defer paths.deinit();
    try expect(host.didPromptForPaths());
    try host.simulatePathPromptResponse(Selection.multiple);
    try expect(!host.didPromptForPaths());
    try cx.runUntilParked();
    var answer = paths.poll(.noop).ready;
    var selected = (try answer.take()).?;
    defer selected.deinit();
    try eq(2, selected.items.len);
    try strings("/a", selected.items[0].bytes);
    try strings("/b", selected.items[1].bytes);
    var cancelled = platform.promptForPaths(.{ .files = true, .directories = false, .multiple = false });
    defer cancelled.deinit();
    try host.simulatePathPromptResponse(Selection.cancel);
    try cx.runUntilParked();
    var reply = cancelled.poll(.noop).ready;
    try expect(try reply.take() == null);
}

test "context port launch installs platform callbacks, shares the text system and flushes launch effects" {
    var runtime = try @import("../testing.zig").newRuntime(a, t.io, 42);
    defer runtime.deinit();
    const fg = @import("../executor.zig").ForegroundExecutor.fromLocal(runtime.scheduler().foreground());
    defer fg.deinit();
    var platform = try @import("../test_platform.zig").TestPlatform.init(a, fg);
    defer platform.deinit();
    var application = try @import("../application.zig").Application.initWithOptions(a, t.io, platform.platform(), .{
        .accessibility_force_disabled = true,
    });
    defer application.deinit();
    const Launch = struct {
        text: *@import("../text_system.zig").TextSystem,
        launched: bool = false,
        const State = @This();
        const Deferred = struct {
            state: *State,
            pub fn call(self: *@This(), _: *App) void {
                self.state.launched = true;
            }
        };
        pub fn call(self: *State, cx: *App) !void {
            var request = try @import("lifecycle.zig").listen(cx, .reopen, Deferred{ .state = self });
            request.detach();
            try expect(self.text == &cx.runtime.?.text_system);
            try expect(cx.runtime.?.accessibility_force_disabled);
            try cx.deferCallback(Deferred{ .state = self });
        }
    };
    var launch = Launch{ .text = &application.runtime.text_system };
    try expect(platform.state.lifecycle.value != null and platform.state.reopen.value == null);
    try application.run(&launch);
    try expect(launch.launched);
    try expect(platform.state.lifecycle.value != null and platform.state.reopen.value != null);
    launch.launched = false;
    platform.simulateReopen();
    try expect(launch.launched);
    try t.expectError(error.AlreadyRunning, application.run(&launch));
}

test "context port shutdown flushes effects before polling cleanup and excludes async access" {
    const Hook = struct {
        flushed: bool = false,
        polled: bool = false,
        const State = @This();
        const Mark = struct {
            state: *State,
            pub fn call(self: *@This(), cx: *App) !void {
                try eq(0, cx.runtime.?.windows.count());
                self.state.flushed = true;
            }
        };
        const Complete = struct {
            state: *State,
            weak: app.AsyncApp,
            pub const Output = void;
            fn read(_: *const App) void {}
            pub fn poll(self: *@This(), _: s.Waker) s.Poll(void) {
                if (!self.state.flushed) return .{ .failed = error.UnflushedEffects };
                t.expectError(error.Quitting, self.weak.tryRead(read)) catch |err| return .{ .failed = err };
                self.state.polled = true;
                return .{ .ready = {} };
            }
            pub fn deinit(self: *@This()) void {
                self.weak.deinit();
            }
        };
        pub fn call(self: *State, cx: *App) !Complete {
            try cx.deferCallback(Mark{ .state = self });
            return .{ .state = self, .weak = cx.toAsync() };
        }
    };
    var cx = try Test.single(a, t.io);
    defer cx.deinit();
    var visual = try cx.addEmptyWindow();
    defer visual.deinit();
    var hook = Hook{};
    var sub = try cx.onAppQuit(&hook);
    defer sub.deinit();
    try cx.shutdown();
    try expect(hook.flushed and hook.polled);
    try cx.read(Hook.Complete.read);
}

test "context port dropping an app cancels parked and queued tasks without polling its peer" {
    var peer = try Test.single(a, t.io);
    defer peer.deinit();
    var cx = try peer.newApp();
    const Job = struct {
        pub const Output = void;
        polls: *usize,
        drops: *usize,
        pub fn poll(self: *@This(), _: s.Waker) s.Poll(void) {
            self.polls.* += 1;
            return .pending;
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    var polls: usize = 0;
    var drops: usize = 0;
    const job = Job{ .polls = &polls, .drops = &drops };
    var parked = try cx.foregroundExecutor().spawn(job);
    defer parked.deinit();
    try cx.runUntilParked();
    var queued = try cx.foregroundExecutor().spawn(job);
    defer queued.deinit();
    var other = try peer.foregroundExecutor().spawn(job);
    defer other.deinit();
    cx.deinit();
    try eq(1, polls);
    try eq(2, drops);
    try expect(parked.poll(.noop) == .cancelled);
    try expect(queued.poll(.noop) == .cancelled);
    try peer.runUntilParked();
    try eq(2, polls);
}
