//! NSApplication and its delegate. Apache-2.0 Zig rewrite of
//! crates/gpui_platform_macos/src/platform.rs at 8033604e.
const std = @import("std");
const t = @import("../platform_types.zig");
const n = @import("native.zig");
const objc = n.objc;
const send = n.send;
const Id = n.Id;
const Sel = n.Sel;
const Bool = objc.Bool;
const b = objc.bool_encoding;
const testing = std.testing;

extern fn objc_allocateClassPair(parent: Id, name: [*:0]const u8, extra: usize) ?Id;
extern fn objc_disposeClassPair(cls: Id) void;
extern fn objc_registerClassPair(cls: Id) void;
extern fn class_addIvar(cls: Id, name: [*:0]const u8, size: usize, alignment: u8, encoding: [*:0]const u8) Bool;
extern fn class_getInstanceVariable(cls: Id, name: [*:0]const u8) ?Id;
extern fn ivar_getOffset(ivar: Id) isize;
extern fn ivar_getTypeEncoding(ivar: Id) [*:0]const u8;
extern fn object_getClass(object: Id) Id;
extern fn CFRunLoopGetMain() Id;
extern fn CFRunLoopRun() void;
extern fn CFRunLoopStop(loop: Id) void;
extern const NSWorkspaceDidWakeNotification: Id;
extern const NSWorkspaceWillSleepNotification: Id;
extern const NSWorkspaceScreensDidWakeNotification: Id;
extern const NSApplicationDidChangeScreenParametersNotification: Id;
extern const NSTextInputContextKeyboardSelectionDidChangeNotification: Id;
extern const NSAppearanceNameAqua: Id;
extern const NSAppearanceNameDarkAqua: Id;
extern const NSAppearanceNameVibrantLight: Id;
extern const NSAppearanceNameVibrantDark: Id;

const Classes = struct { app: Id, delegate: Id };
var registered: ?Classes = null; // only accessed on the main thread

fn addPlatform(cls: Id) !void {
    if (!objc.toBool(class_addIvar(cls, "platform", @sizeOf(?Id), std.math.log2_int(u8, @alignOf(?Id)), "^v")))
        return error.IvarRegistrationFailed;
}

fn classes() !Classes {
    try n.checkMain();
    if (registered) |pair| return pair;
    const app = objc_allocateClassPair(n.class("NSApplication"), "GPUIApplication", 0) orelse return error.ApplicationClassConflict;
    errdefer objc_disposeClassPair(app);
    const delegate = objc_allocateClassPair(n.class("NSResponder"), "GPUIApplicationDelegate", 0) orelse return error.DelegateClassConflict;
    errdefer objc_disposeClassPair(delegate);
    try addPlatform(app);
    try addPlatform(delegate);
    const add = objc.addMethod;
    try add(delegate, "applicationWillFinishLaunching:", &willFinish, "v@:@");
    try add(delegate, "applicationDidFinishLaunching:", &didFinish, "v@:@");
    try add(delegate, "applicationShouldHandleReopen:hasVisibleWindows:", &reopen, b ++ "@:@" ++ b);
    try add(delegate, "applicationWillTerminate:", &direct(.quit), "v@:@");
    try add(delegate, "applicationDidBecomeActive:", &direct(.active), "v@:@");
    try add(delegate, "applicationDidResignActive:", &direct(.inactive), "v@:@");
    try add(delegate, "applicationDidHide:", &direct(.background), "v@:@");
    try add(delegate, "applicationDidUnhide:", &direct(.foreground), "v@:@");
    inline for (.{ "handleGPUIMenuItem:", "cut:", "copy:", "paste:", "selectAll:", "undo:", "redo:" }) |name|
        try add(delegate, name, &command, "v@:@");
    try add(delegate, "validateMenuItem:", &validate, b ++ "@:@");
    try add(delegate, "menuWillOpen:", &direct(.menu_open), "v@:@");
    try add(delegate, "applicationDockMenu:", &dockMenu, "@@:@");
    try add(delegate, "application:openURLs:", &openUrls, "v@:@@");
    try add(delegate, "onKeyboardLayoutChange:", &direct(.keyboard), "v@:@");
    try add(delegate, "onScreenParametersChange:", &deferred(.displays), "v@:@");
    try add(delegate, "onSystemSleep:", &deferred(.sleep), "v@:@");
    try add(delegate, "onSystemWake:", &deferred(.wake), "v@:@");
    objc_registerClassPair(app);
    objc_registerClassPair(delegate);
    registered = .{ .app = app, .delegate = delegate };
    return registered.?;
}

fn slot(obj: Id) *?*Application {
    const ivar = class_getInstanceVariable(object_getClass(obj), "platform") orelse @panic("missing platform ivar");
    std.debug.assert(std.mem.eql(u8, "^v", std.mem.span(ivar_getTypeEncoding(ivar))));
    return @ptrFromInt(@intFromPtr(obj) + @as(usize, @intCast(ivar_getOffset(ivar))));
}

/// Never ask NSApplication directly first. Its process singleton must have
/// been allocated by GPUIApplication so that the platform ivar exists.
pub fn shared() !Id {
    const cls = (try classes()).app;
    const app = n.get(cls, "sharedApplication") orelse return error.ApplicationUnavailable;
    if (!objc.flag(app, "isKindOfClass:", .{cls})) return error.ForeignApplication;
    return app;
}

pub fn policyFor(request: t.WindowingRequest) t.ActivationPolicy {
    return if (request == .headless) .accessory else .regular;
}

pub const Event = union(enum) {
    launch,
    quit,
    reopen,
    keyboard,
    displays,
    sleep,
    wake,
    menu_open,
    active,
    inactive,
    background,
    foreground,
    urls: ?Id,
    command: isize,
    validate: Id,
};

/// Only the main thread walks this stack. A queued quit carries a unique
/// run ID, so it can arrive after the application or its stack frame is gone.
const HeadlessRun = struct {
    var active: ?*HeadlessRun = null;
    var next_id: usize = 1;

    id: usize,
    outer: ?*HeadlessRun,
    stopped: bool = false,
    pumping: bool = false,

    fn run(app: *Application) !void {
        if (next_id == std.math.maxInt(usize)) return error.RunIdExhausted;
        var session = HeadlessRun{ .id = next_id, .outer = active };
        next_id += 1;
        active = &session;
        defer {
            active = session.outer;
            // An outer application's quit must not stop the inner application.
            // Resume its pending stop once it owns the loop again.
            if (session.outer) |outer| {
                if (outer.stopped and outer.pumping) CFRunLoopStop(CFRunLoopGetMain());
            }
        }
        app.headless_run.store(session.id, .release);
        app.emit(.launch);
        // A launch callback may have already pumped the queue and consumed
        // the stop. Latch delivery, not submission, to preserve FIFO ordering.
        if (!session.stopped) {
            session.pumping = true;
            CFRunLoopRun();
            session.pumping = false;
        }
        session.stopped = true;
        app.headless_run.store(0, .release);
        app.emit(.quit);
    }

    fn stop(raw: ?Id) callconv(.c) void {
        const id = @intFromPtr(raw);
        var cursor = active;
        while (cursor) |session| : (cursor = session.outer) {
            if (session.id != id) continue;
            if (session.stopped) return;
            session.stopped = true;
            if (active == session) CFRunLoopStop(CFRunLoopGetMain());
            return;
        }
    }
};

/// Stable while attached. Deferred native work retains only the delegate.
/// Clearing its ivar cuts off all delivery, including already queued work.
pub const Application = struct {
    context: Id,
    handle: *const fn (Id, Event) bool,
    headless: bool,
    policy: t.ActivationPolicy = .regular,
    running: bool = false,
    headless_run: std.atomic.Value(usize) = .init(0),
    app: ?Id = null,
    delegate: ?Id = null,
    dock: ?*const ?Id = null,
    needs_power: bool = false,
    observing_power: bool = false,
    launched: bool = false,

    fn emit(self: *Application, event: Event) void {
        _ = self.handle(self.context, event);
    }

    pub fn getDelegate(self: *Application) !Id {
        if (self.delegate) |delegate| return delegate;
        const delegate = n.get((try classes()).delegate, "new") orelse return error.NativeAllocationFailed;
        self.delegate = delegate;
        slot(delegate).* = self;
        return delegate;
    }

    pub fn deinit(self: *Application) void {
        std.debug.assert(!self.running);
        if (self.delegate) |delegate| {
            slot(delegate).* = null;
            objc.release(delegate);
            self.delegate = null;
        }
    }

    pub fn setPolicy(self: *Application, policy: t.ActivationPolicy) void {
        self.policy = policy;
        if (self.app) |app| _ = objc.flag(app, "setActivationPolicy:", .{@as(isize, if (policy == .regular) 0 else 1)});
    }

    pub fn request(self: *Application, windowing: t.WindowingRequest) !void {
        if (self.headless) return error.NoApplication;
        const policy = policyFor(windowing);
        if (self.policy == policy) return if (policy == .accessory) error.AlreadyHeadless else error.AlreadyWindowed;
        self.setPolicy(policy);
    }

    pub fn ensurePowerObservers(self: *Application) void {
        self.needs_power = true;
        if (self.observing_power or self.app == null) return;
        const delegate = self.delegate orelse return;
        self.observing_power = true;
        const center = workspaceCenter();
        observe(center, delegate, "onSystemSleep:", NSWorkspaceWillSleepNotification);
        observe(center, delegate, "onSystemWake:", NSWorkspaceDidWakeNotification);
    }

    pub fn run(self: *Application) !void {
        try n.checkMain();
        if (self.running) return error.AlreadyRunning;
        self.running = true;
        defer self.running = false;
        const pool = n.Pool.init();
        defer pool.deinit();
        if (self.headless) return HeadlessRun.run(self);
        const app = try shared();
        if (slot(app).* != null) return error.AlreadyRunning;
        const delegate = try self.getDelegate();
        self.app = app;
        slot(app).* = self;
        // Accessory must precede launch to avoid a flash in the Dock. Applying
        // Regular here makes the menu bar of an unbundled app unclickable.
        if (self.policy == .accessory) self.setPolicy(.accessory);
        send(void, app, "setDelegate:", .{delegate});
        defer {
            send(void, defaultCenter(), "removeObserver:", .{delegate});
            send(void, workspaceCenter(), "removeObserver:", .{delegate});
            if (n.get(app, "delegate") == delegate) send(void, app, "setDelegate:", .{n.nil});
            slot(app).* = null;
            slot(delegate).* = null;
            objc.release(delegate);
            self.delegate = null;
            self.app = null;
            self.launched = false;
            self.observing_power = false;
        }
        send(void, app, "run", .{});
    }

    /// Closing windows can synchronously reenter the app. Do this only once
    /// the current app borrow has unwound.
    pub fn quit(self: *const Application) void {
        if (!self.headless) return n.dispatchMain(null, terminate);
        const id = self.headless_run.load(.acquire);
        if (id != 0) n.dispatchMain(@ptrFromInt(id), HeadlessRun.stop);
    }

    fn terminate(_: ?Id) callconv(.c) void {
        const app = shared() catch return;
        send(void, app, "terminate:", .{n.nil});
    }
};

fn defaultCenter() Id {
    return send(Id, n.class("NSNotificationCenter"), "defaultCenter", .{});
}
fn workspaceCenter() Id {
    return send(Id, n.workspace(), "notificationCenter", .{});
}
fn observe(center: Id, delegate: Id, comptime selector: [:0]const u8, name: Id) void {
    send(void, center, "addObserver:selector:name:object:", .{ delegate, n.sel(selector), name, n.nil });
}

fn willFinish(_: Id, _: Sel, _: ?Id) callconv(.c) void {
    const defaults = send(Id, n.class("NSUserDefaults"), "standardUserDefaults", .{});
    const key = n.string("NSAutoFillHeuristicControllerEnabled") catch return;
    if (send(?Id, defaults, "objectForKey:", .{key}) == null) {
        const value = send(Id, n.class("NSNumber"), "numberWithBool:", .{n.boolean(false)});
        send(void, defaults, "setObject:forKey:", .{ value, key });
    }
}

fn didFinish(this: Id, _: Sel, _: ?Id) callconv(.c) void {
    const platform = slot(this).* orelse return;
    if (platform.launched) return;
    platform.launched = true;
    platform.setPolicy(platform.policy);
    observe(defaultCenter(), this, "onKeyboardLayoutChange:", NSTextInputContextKeyboardSelectionDidChangeNotification);
    observe(defaultCenter(), this, "onScreenParametersChange:", NSApplicationDidChangeScreenParametersNotification);
    observe(workspaceCenter(), this, "onScreenParametersChange:", NSWorkspaceScreensDidWakeNotification);
    if (platform.needs_power) platform.ensurePowerObservers();
    platform.emit(.launch);
}

fn reopen(this: Id, _: Sel, _: ?Id, visible: Bool) callconv(.c) Bool {
    if (!objc.toBool(visible)) if (slot(this).*) |platform| platform.emit(.reopen);
    return n.boolean(true);
}
fn openUrls(this: Id, _: Sel, _: ?Id, urls: ?Id) callconv(.c) void {
    if (slot(this).*) |platform| platform.emit(.{ .urls = urls });
}
fn dockMenu(this: Id, _: Sel, _: ?Id) callconv(.c) ?Id {
    const platform = slot(this).* orelse return null;
    return (platform.dock orelse return null).*;
}
fn command(this: Id, _: Sel, sender: ?Id) callconv(.c) void {
    const platform = slot(this).* orelse return;
    const item = sender orelse return;
    if (!objc.flag(item, "respondsToSelector:", .{n.sel("tag")})) return;
    platform.emit(.{ .command = send(isize, item, "tag", .{}) });
}
fn validate(this: Id, _: Sel, sender: ?Id) callconv(.c) Bool {
    const platform = slot(this).* orelse return n.boolean(false);
    return n.boolean(platform.handle(platform.context, .{ .validate = sender orelse return n.boolean(false) }));
}

const Handler = fn (Id, Sel, ?Id) callconv(.c) void;
fn direct(comptime event: Event) Handler {
    return struct {
        fn receive(this: Id, _: Sel, _: ?Id) callconv(.c) void {
            if (slot(this).*) |platform| platform.emit(event);
        }
    }.receive;
}
fn deferred(comptime event: Event) Handler {
    return struct {
        fn receive(this: Id, _: Sel, _: ?Id) callconv(.c) void {
            n.dispatchMain(objc.retain(this), deliver);
        }
        fn deliver(raw: ?Id) callconv(.c) void {
            const this = raw.?;
            defer objc.release(this);
            if (slot(this).*) |platform| platform.emit(event);
        }
    }.receive;
}

pub fn appearance(value: ?t.WindowAppearance) ?Id {
    const name = switch (value orelse return null) {
        .light => NSAppearanceNameAqua,
        .dark => NSAppearanceNameDarkAqua,
        .vibrant_light => NSAppearanceNameVibrantLight,
        .vibrant_dark => NSAppearanceNameVibrantDark,
    };
    return send(?Id, n.class("NSAppearance"), "appearanceNamed:", .{name});
}

const Recorder = struct {
    app: Application = undefined,
    log: [16]std.meta.Tag(Event) = undefined,
    count: usize = 0,

    fn record(raw: Id, event: Event) bool {
        const self: *Recorder = @ptrCast(@alignCast(raw));
        self.log[self.count] = std.meta.activeTag(event);
        self.count += 1;
        if (event == .launch) self.app.quit();
        return event == .validate;
    }
    fn bind(self: *Recorder, headless: bool) void {
        self.app = .{ .context = self, .handle = record, .headless = headless };
    }
};

test "windowing transitions do not instantiate an application before run" {
    var r: Recorder = .{};
    r.bind(false);
    defer r.app.deinit();
    try testing.expectError(error.AlreadyWindowed, r.app.request(.{ .windowed = .{} }));
    try r.app.request(.headless);
    try testing.expectError(error.AlreadyHeadless, r.app.request(.headless));
    try r.app.request(.{ .windowed = .{} });
    try testing.expect(r.app.app == null and r.app.policy == .regular);
    r.app.ensurePowerObservers();
    try testing.expect(r.app.needs_power and !r.app.observing_power);
    r.app.headless = true;
    try testing.expectError(error.NoApplication, r.app.request(.headless));
}

test "real delegate IMPs filter reopen, route editing actions and detach queued callbacks" {
    const pool = n.Pool.init();
    defer pool.deinit();
    var r: Recorder = .{};
    r.bind(false);
    const delegate = try r.app.getDelegate();
    try testing.expect(objc.flag(delegate, "applicationShouldHandleReopen:hasVisibleWindows:", .{ n.nil, n.boolean(true) }));
    try testing.expect(objc.flag(delegate, "applicationShouldHandleReopen:hasVisibleWindows:", .{ n.nil, n.boolean(false) }));
    send(void, delegate, "onKeyboardLayoutChange:", .{n.nil});
    send(void, delegate, "menuWillOpen:", .{n.nil});
    send(void, delegate, "application:openURLs:", .{ n.nil, n.nil });
    send(void, delegate, "copy:", .{n.nil});
    try testing.expect(!objc.flag(delegate, "validateMenuItem:", .{n.nil}));
    const item = send(Id, n.class("NSMenuItem"), "new", .{});
    defer objc.release(item);
    send(void, item, "setTag:", .{@as(isize, 1 << 32)});
    send(void, delegate, "cut:", .{item});
    try testing.expect(objc.flag(delegate, "validateMenuItem:", .{item}));
    send(void, delegate, "onScreenParametersChange:", .{n.nil});
    try testing.expectEqualSlices(std.meta.Tag(Event), &.{ .reopen, .keyboard, .menu_open, .urls, .command, .validate }, r.log[0..r.count]);
    r.app.deinit();
    r.bind(true);
    defer r.app.deinit();
    try r.app.run();
    try testing.expect(!r.app.running);
    try testing.expectEqualSlices(std.meta.Tag(Event), &.{ .launch, .quit }, r.log[6..r.count]);
}

test "headless CFRunLoop defers workspace and screen events before asynchronous quit" {
    const pool = n.Pool.init();
    defer pool.deinit();
    var r: Recorder = .{};
    r.bind(true);
    defer r.app.deinit();
    const delegate = try r.app.getDelegate();
    inline for (.{ "onSystemSleep:", "onSystemWake:", "onScreenParametersChange:" }) |name| send(void, delegate, name, .{n.nil});
    try testing.expectEqual(0, r.count);
    try r.app.run();
    try testing.expectEqualSlices(std.meta.Tag(Event), &.{ .launch, .sleep, .wake, .displays, .quit }, r.log[0..r.count]);
}

const MainRunLoop = @import("../apple_dispatcher/run_loop.zig").MainRunLoop;

const QuitProbe = struct {
    app: Application = undefined,
    quits: usize = 0,
    timed_out: bool = false,
    failure: ?anyerror = null,
    nested: ?MainRunLoop.Result = null,

    fn watchdog(self: *QuitProbe) void {
        self.timed_out = true;
        CFRunLoopStop(CFRunLoopGetMain());
    }

    fn record(raw: Id, event: Event) bool {
        const self: *QuitProbe = @ptrCast(@alignCast(raw));
        switch (event) {
            .launch => {
                const worker = std.Thread.spawn(.{}, Application.quit, .{&self.app}) catch |err| {
                    self.failure = err;
                    self.app.quit();
                    return false;
                };
                worker.join();
                self.nested = MainRunLoop.runInMode(.fromSeconds(1), false);
            },
            .quit => self.quits += 1,
            else => {},
        }
        return true;
    }
};

test "headless launch remembers a worker quit consumed by a nested run loop" {
    var probe: QuitProbe = .{};
    probe.app = .{ .context = &probe, .handle = QuitProbe.record, .headless = true };
    defer probe.app.deinit();
    var guard = try MainRunLoop.Timer.init(.fromSeconds(3), .fromSeconds(3), &probe, QuitProbe.watchdog);
    defer guard.deinit();
    try probe.app.run();
    if (probe.failure) |err| return err;
    try testing.expectEqual(MainRunLoop.Result.stopped, probe.nested.?);
    try testing.expect(!probe.timed_out);
    try testing.expectEqual(1, probe.quits);
}

test "headless stop delivery cannot end a later run at the same address" {
    const Probe = struct {
        app: Application = undefined,
        previous: usize = 0,
        stale_stop: bool = false,
        quits: usize = 0,

        fn record(raw: Id, event: Event) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (event == .launch) {
                if (self.previous != 0) {
                    // Replay a worker submission delayed across teardown.
                    n.dispatchMain(@ptrFromInt(self.previous), HeadlessRun.stop);
                    self.stale_stop = MainRunLoop.runInMode(.fromMilliseconds(25), false) == .stopped;
                }
                self.previous = self.app.headless_run.load(.acquire);
                self.app.quit();
            }
            if (event == .quit) self.quits += 1;
            return true;
        }
    };
    var probe: Probe = .{};
    for (0..2) |_| {
        probe.app = .{ .context = &probe, .handle = Probe.record, .headless = true };
        defer probe.app.deinit();
        try probe.app.run();
        try testing.expect(probe.previous != 0);
        try testing.expectEqual(0, probe.app.headless_run.load(.acquire));
        probe.app.quit();
    }
    try testing.expect(!probe.stale_stop);
    try testing.expectEqual(2, probe.quits);
}
