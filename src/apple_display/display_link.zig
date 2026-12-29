//! Zig rewrite under Apache-2.0 of crates/gpui_platform_apple/src/display_link.rs
//! in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! CADisplayLink paces the main run loop. It does not acquire or queue Metal
//! drawables. All handles in this file are main-thread only.

const std = @import("std");
const native = @import("native.zig");
const Object = native.Object;
const Selector = native.Selector;
const Callback = native.Callback;
const send = native.send;
const t = std.testing;

extern const NSRunLoopCommonModes: Object;
extern fn objc_allocateClassPair(superclass: Object, name: [*:0]const u8, extra: usize) ?Object;
extern fn objc_registerClassPair(cls: Object) void;
extern fn objc_disposeClassPair(cls: Object) void;
extern fn class_addMethod(cls: Object, selector: Selector, imp: *const fn () callconv(.c) void, encoding: [*:0]const u8) native.Bool;
extern fn class_createInstance(cls: Object, extra: usize) ?Object;
extern fn object_getIndexedIvars(object: Object) *anyopaque;

/// The Objective-C target has stable, runtime-allocated tail storage even if
/// the Zig link moves or the callback destroys its owning window.
const Target = struct {
    callback: Callback,
    sender: ?Object = null,
    depth: usize = 0,
    closed: bool = false,

    var registered: ?Object = null;
    const selector_name = "displayLinkFired:";

    fn init(callback: Callback) !Object {
        if (registered == null) {
            const cls = objc_allocateClassPair(native.class("NSObject"), "ZGPUIAppleDisplayLinkTarget", 0) orelse return error.TargetClassUnavailable;
            errdefer objc_disposeClassPair(cls);
            if (class_addMethod(cls, native.sel(selector_name), @ptrCast(&fired), "v@:@") == native.boolean(false))
                return error.TargetMethodUnavailable;
            objc_registerClassPair(cls);
            registered = cls;
        }
        const instance = class_createInstance(registered.?, @sizeOf(Target)) orelse return error.OutOfMemory;
        const target = send(?Object, instance, "init", .{}) orelse return error.TargetUnavailable;
        data(target).* = .{ .callback = callback };
        return target;
    }

    fn data(target: Object) *Target {
        return @ptrCast(@alignCast(object_getIndexedIvars(target)));
    }

    fn fired(target: Object, _: Selector, sender: Object) callconv(.c) void {
        native.mainThread();
        _ = native.retain(target);
        defer native.release(target);
        const self = data(target);
        if (self.sender != sender or self.closed) return;
        self.depth += 1;
        defer {
            self.depth -= 1;
            if (self.depth == 0 and self.closed) self.callback.deinit();
        }
        self.callback.call(self.callback.context);
    }

    fn close(self: *Target) void {
        self.closed = true;
        if (self.depth == 0) self.callback.deinit();
    }
};

/// Supply a borrowed NSView, NSWindow or NSScreen as receiver on macOS 14+.
/// A custom create function must return a new retained (+1) CADisplayLink
/// targeting the given object and selector. The factory is never stored.
pub const DisplayLinkFactory = struct {
    receiver: Object,
    create: *const fn (Object, Object, Selector) anyerror!Object = createNative,

    fn createNative(receiver: Object, target: Object, selector: Selector) !Object {
        const method = "displayLinkWithTarget:selector:";
        if (!native.responds(receiver, method)) return error.DisplayLinkUnsupported;
        const link = send(?Object, receiver, method, .{ target, selector }) orelse return error.DisplayLinkUnavailable;
        return native.retain(link);
    }
};

pub const DisplayLink = struct {
    link: Object,
    target: Object,
    invalidated: bool = false,

    /// Start delivering ticks in common modes on the main run loop.
    pub fn init(factory: DisplayLinkFactory, callback: Callback) !DisplayLink {
        return build(factory, callback, false);
    }

    pub fn initPaused(factory: DisplayLinkFactory, callback: Callback) !DisplayLink {
        return build(factory, callback, true);
    }

    /// iOS and iPadOS use CADisplayLink's main-display class factory.
    pub fn forMainDisplay(callback: Callback) !DisplayLink {
        if (@import("builtin").os.tag != .ios) return error.DisplayLinkUnsupported;
        return init(.{ .receiver = native.class("CADisplayLink") }, callback);
    }

    fn build(factory: DisplayLinkFactory, callback: Callback, paused: bool) !DisplayLink {
        native.mainThread();
        const pool = native.Pool.init();
        defer pool.deinit();
        const target = try Target.init(callback);
        errdefer native.release(target);
        const link = try factory.create(factory.receiver, target, native.sel(Target.selector_name));
        var self = DisplayLink{ .link = link, .target = target };
        self.attach(paused);
        return self;
    }

    fn attach(self: *DisplayLink, paused: bool) void {
        Target.data(self.target).sender = self.link;
        self.setPaused(paused);
        const loop = send(Object, native.class("NSRunLoop"), "mainRunLoop", .{});
        send(void, self.link, "addToRunLoop:forMode:", .{ loop, NSRunLoopCommonModes });
    }

    /// Retain the callback and pause state. Create before detaching so a
    /// failed factory leaves the original link usable. Never reattach a
    /// permanently invalidated link.
    pub fn recreate(self: *DisplayLink, factory: DisplayLinkFactory) !void {
        native.mainThread();
        if (self.invalidated) return;
        const pool = native.Pool.init();
        defer pool.deinit();
        const paused = self.isPaused();
        const replacement = try factory.create(factory.receiver, self.target, native.sel(Target.selector_name));
        Target.data(self.target).sender = null;
        send(void, self.link, "invalidate", .{});
        native.release(self.link);
        self.link = replacement;
        self.attach(paused);
    }

    pub fn setPaused(self: *const DisplayLink, paused: bool) void {
        native.mainThread();
        send(void, self.link, "setPaused:", .{native.boolean(paused)});
    }

    pub fn isPaused(self: *const DisplayLink) bool {
        native.mainThread();
        return send(native.Bool, self.link, "isPaused", .{}) != native.boolean(false);
    }

    pub fn isInvalidated(self: *const DisplayLink) bool {
        native.mainThread();
        return self.invalidated;
    }

    pub fn invalidate(self: *DisplayLink) void {
        native.mainThread();
        if (self.invalidated) return;
        self.invalidated = true;
        Target.data(self.target).sender = null;
        send(void, self.link, "invalidate", .{});
    }

    pub fn deinit(self: *DisplayLink) void {
        self.invalidate();
        const target = self.target;
        native.release(self.link);
        self.* = undefined;
        defer native.release(target);
        Target.data(target).close();
    }
};

pub const DisplayLinkDebugState = struct {
    attached: bool,
    active: bool,
    paused: bool,
    woken: bool,
};

/// Share this by pointer with the window and its waker. A tick serves the
/// previous wake. Only demand or a presentation *during* it keeps it running.
pub const DisplayLinkFrames = struct {
    link: DisplayLink,
    active: bool = false,
    woken: bool = false,
    presented: bool = false,

    pub fn init(factory: DisplayLinkFactory, callback: Callback) !DisplayLinkFrames {
        return .{ .link = try .initPaused(factory, callback) };
    }

    pub fn deinit(self: *DisplayLinkFrames) void {
        self.link.deinit();
    }

    pub fn @"resume"(self: *DisplayLinkFrames) void {
        self.active = true;
        self.link.setPaused(false);
    }

    fn stopDemand(self: *DisplayLinkFrames) void {
        self.active = false;
        self.presented = false;
    }

    pub fn stop(self: *DisplayLinkFrames) void {
        self.stopDemand();
        self.link.setPaused(true);
    }

    pub fn invalidate(self: *DisplayLinkFrames) void {
        self.stopDemand();
        self.link.invalidate();
    }

    pub fn rebuild(self: *DisplayLinkFrames, factory: DisplayLinkFactory) !void {
        try self.link.recreate(factory);
    }

    pub fn wake(self: *DisplayLinkFrames) void {
        self.woken = true;
        if (self.active) self.link.setPaused(false);
    }

    pub fn hasPendingWake(self: *const DisplayLinkFrames) bool {
        return self.woken;
    }

    pub fn clearPendingWake(self: *DisplayLinkFrames) void {
        self.woken = false;
    }

    pub fn didPresent(self: *DisplayLinkFrames) void {
        self.presented = true;
    }

    /// Allow at most one input-driven presentation per refresh interval.
    pub fn canDrawEarly(self: *const DisplayLinkFrames) bool {
        return self.active and !self.presented;
    }

    pub fn beginFrame(self: *DisplayLinkFrames) void {
        self.woken = false;
        self.presented = false;
    }

    pub fn endFrame(self: *DisplayLinkFrames) bool {
        const pause = !self.presented and !self.woken;
        if (pause) self.link.setPaused(true);
        return pause;
    }

    pub fn debugState(self: *const DisplayLinkFrames) DisplayLinkDebugState {
        return .{ .attached = !self.link.isInvalidated(), .active = self.active, .paused = self.link.isPaused(), .woken = self.woken };
    }
};

fn screenFactory() !DisplayLinkFactory {
    if (@import("builtin").os.tag == .ios) return .{ .receiver = native.class("CADisplayLink") };
    const screens = send(Object, native.class("NSScreen"), "screens", .{});
    // Exercise the real run-loop registration even without a window server.
    const receiver = send(?Object, screens, "firstObject", .{}) orelse blk: {
        const view = send(Object, native.class("NSView"), "new", .{});
        break :blk send(Object, view, "autorelease", .{});
    };
    if (!native.responds(receiver, "displayLinkWithTarget:selector:")) return error.SkipZigTest;
    return .{ .receiver = receiver };
}

test "Apple display CADisplayLink frame demand, rebuild, pause and invalidation" {
    const pool = native.Pool.init();
    defer pool.deinit();
    const factory = try screenFactory();
    const Counter = struct {
        fn tick(raw: ?*anyopaque) void {
            const value: *usize = @ptrCast(@alignCast(raw.?));
            value.* += 1;
        }
    };
    var calls: usize = 0;
    var frames = try DisplayLinkFrames.init(factory, .{ .context = &calls, .call = Counter.tick });
    defer frames.deinit();
    try t.expectEqual(DisplayLinkDebugState{ .attached = true, .paused = true, .active = false, .woken = false }, frames.debugState());
    try t.expect(!frames.canDrawEarly());
    frames.wake();
    try t.expect(frames.hasPendingWake() and frames.link.isPaused());
    frames.clearPendingWake();
    frames.@"resume"();
    try t.expect(frames.canDrawEarly() and !frames.link.isPaused());
    frames.didPresent();
    try t.expect(!frames.canDrawEarly());
    frames.wake();
    const old = native.retain(frames.link.link);
    defer native.release(old);
    try frames.rebuild(factory);
    try t.expect(old != frames.link.link);
    try t.expect(frames.hasPendingWake() and !frames.canDrawEarly() and !frames.link.isPaused());
    send(void, frames.link.target, Target.selector_name, .{old});
    send(void, frames.link.target, Target.selector_name, .{frames.link.link});
    try t.expectEqual(1, calls);
    frames.beginFrame();
    try t.expect(frames.canDrawEarly() and frames.endFrame());
    try frames.rebuild(factory);
    try t.expect(frames.link.isPaused());
    frames.wake();
    try t.expect(!frames.link.isPaused());
    frames.beginFrame();
    frames.wake();
    try t.expect(!frames.endFrame());
    frames.beginFrame();
    frames.didPresent();
    try t.expect(!frames.endFrame());
    frames.stop();
    frames.@"resume"();
    try t.expect(frames.canDrawEarly());
    const invalid = DisplayLinkFactory{ .receiver = native.class("NSObject") };
    try t.expectError(error.DisplayLinkUnsupported, frames.rebuild(invalid));
    try t.expect(frames.debugState().attached);
    frames.invalidate();
    frames.invalidate();
    try frames.rebuild(invalid);
    try t.expect(!frames.debugState().attached and !frames.debugState().active);
    send(void, frames.link.target, Target.selector_name, .{frames.link.link});
    try t.expectEqual(1, calls);
}

test "Apple display callback can destroy its own CADisplayLink and context" {
    const pool = native.Pool.init();
    defer pool.deinit();
    const State = struct {
        link: DisplayLink = undefined,
        stage: usize = 0,
        fn tick(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.stage = 1;
            self.link.deinit();
            std.debug.assert(self.stage == 1);
            self.stage = 2;
        }
        fn destroy(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            std.debug.assert(self.stage == 2);
            self.stage = 3;
        }
    };
    var state: State = .{};
    const cb = Callback{ .context = &state, .call = State.tick, .destroy = State.destroy };
    try t.expectError(error.DisplayLinkUnsupported, DisplayLink.init(.{ .receiver = native.class("NSObject") }, cb));
    state.link = if (@import("builtin").os.tag == .ios)
        try DisplayLink.forMainDisplay(cb)
    else
        try DisplayLink.init(try screenFactory(), cb);
    try t.expect(!state.link.isPaused());
    send(void, state.link.target, Target.selector_name, .{state.link.link});
    try t.expectEqual(3, state.stage);
}
