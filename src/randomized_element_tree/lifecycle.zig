//! Callback and prepaint rollback properties. Zig rewrite under Apache-2.0
//! of crates/gpui/src/randomized_element_tree/tests/lifecycle.rs at
//! zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const api = @import("../randomized_element_tree.zig");
const action = @import("../action.zig");
const Command = api.RandomizedElementTreeAction;
const entity = @import("../entity.zig");
const Entity = entity.Entity;
const Weak = entity.WeakEntity;
const app = @import("../app.zig");
const App = app.App;
const Context = app.Context;
const W = @import("../window.zig").Window;
const ts = @import("../text_system.zig");
const g = @import("../geometry.zig");
const px = g.px;
const point = g.point;
const Bounds = g.Bounds(g.Pixels);
const Div = @import("../div.zig").Div(W);
const rgb = @import("../color.zig").rgb;
const viewport = g.size(px(1200), px(900));

const Event = union(enum) { deferred, in_window, next_frame, leaf: u8, parent: usize };
const Log = struct {
    events: std.ArrayList(Event) = .empty,
    serial: usize = 0,
    live: [12]bool = @splat(false),
    fn push(self: *Log, event: Event) !void {
        try self.events.append(a, event);
    }
    fn deinit(self: *Log) void {
        self.events.deinit(a);
    }
};
const Leaf = struct {
    revision: u8 = 0,
    focus: @import("../focus.zig").FocusHandle,
    log: *Log,
    pub fn deinit(self: *Leaf) void {
        self.focus.deinit();
    }
    const Listener = struct {
        log: *Log,
        revision: u8,
        serial: usize,
        pub fn call(self: *Listener, _: *const Command, w: *W, _: *App) !void {
            try self.log.push(.{ .leaf = self.revision });
            w.pointer.propagate();
        }
        pub fn deinit(self: *Listener) void {
            self.log.live[self.serial] = false;
        }
    };
    const Next = struct {
        weak: Weak(Leaf),
        pub fn deinit(self: *Next) void {
            self.weak.deinit();
        }
        pub fn call(self: *Next, _: *W, cx: *App) !void {
            try self.weak.update(cx, struct {
                fn next(leaf: *Leaf, context: *Context(Leaf)) !void {
                    try leaf.log.push(.next_frame);
                    leaf.bump(context);
                }
            }.next);
        }
    };
    fn bump(self: *Leaf, cx: *Context(Leaf)) void {
        self.revision += 1;
        cx.notify();
    }
    fn schedule(self: *Leaf, cx: *Context(Leaf)) !void {
        self.bump(cx);
        cx.notify();
        try cx.deferCallback(struct {
            fn deferred(leaf: *Leaf, _: *Context(Leaf)) !void {
                try leaf.log.push(.deferred);
            }
        }.deferred);
        try cx.deferCallback(struct {
            fn inWindow(leaf: *Leaf, context: *Context(Leaf)) !void {
                try leaf.log.push(.in_window);
                leaf.bump(context);
            }
        }.inWindow);
    }
    pub fn render(self: *Leaf, w: *W, cx: *Context(Leaf)) !Div {
        if (self.revision == 2) {
            var job = Next{ .weak = cx.weakEntity() };
            errdefer job.deinit();
            try w.onNextFrame(job);
        }
        const el = (try Div.init(a)).id("leaf").trackFocus(&self.focus).size(px(24)).bg(rgb(0x102030 + @as(u32, self.revision)));
        self.log.serial += 1;
        self.log.live[self.log.serial] = true;
        return el.onAction(Command, Listener{ .log = self.log, .serial = self.log.serial, .revision = self.revision });
    }
};
const Root = struct {
    child: ?Entity(Leaf),
    parent: usize = 0,
    log: *Log,
    const Listener = struct {
        log: *Log,
        index: usize,
        pub fn call(self: *Listener, _: *const Command, _: *W, _: *App) !void {
            try self.log.push(.{ .parent = self.index });
        }
    };
    pub fn deinit(self: *Root) void {
        if (self.child) |*child| child.deinit();
    }
    fn reparent(self: *Root, cx: *Context(Root)) void {
        self.parent = 1;
        cx.notify();
    }
    fn remove(self: *Root, cx: *Context(Root)) void {
        self.child.?.deinit();
        self.child = null;
        cx.notify();
    }
    pub fn render(self: *Root, _: *W, _: *Context(Root)) !Div {
        var parent = (try Div.init(a)).flex();
        errdefer parent.deinit();
        for (0..2) |i| {
            var item = (try Div.init(a)).id(.{ "parent", i }).size(px(50)).opacity(if (i == 0) 1 else 0.5).onAction(Command, Listener{ .log = self.log, .index = i });
            errdefer item.deinit();
            if (self.parent == i) if (self.child) |*leaf| {
                item = item.child(try leaf.clone());
            };
            parent = parent.child(item);
        }
        return parent;
    }
};

const Driver = struct {
    cx: App,
    fonts: ts.NoopTextSystem,
    system: ts.TextSystem,
    w: *W,
    root: Entity(Root),
    child: Weak(Leaf),
    log: Log,
    fn init(self: *Driver) !void {
        self.log = .{};
        errdefer self.log.deinit();
        self.cx = try App.init(a, t.io);
        errdefer self.cx.deinit();
        self.fonts = ts.NoopTextSystem.init();
        self.system = try ts.TextSystem.init(a, t.io, .init(&self.fonts));
        errdefer self.system.deinit();
        var leaf = Leaf{ .focus = try self.cx.focusHandle(), .log = &self.log };
        var handle = self.cx.create(leaf) catch |err| {
            leaf.deinit();
            return err;
        };
        self.child = handle.downgrade();
        errdefer self.child.deinit();
        self.root = self.cx.create(Root{ .child = handle, .log = &self.log }) catch |err| {
            handle.deinit();
            return err;
        };
        errdefer self.root.deinit();
        self.w = try W.create(&self.cx, &self.system, .{ .viewport = viewport, .root_view = self.root.entityId() });
        errdefer self.w.destroy();
        _ = try self.w.draw(try self.root.clone());
    }
    fn deinit(self: *Driver) void {
        self.w.destroy();
        self.root.deinit();
        self.child.deinit();
        self.system.deinit();
        self.cx.deinit();
        self.log.deinit();
    }
    fn schedule(self: *Driver) !void {
        var leaf = (try self.child.upgrade()).?;
        defer leaf.deinit();
        try self.w.focus(&leaf.read(&self.cx).focus, &self.cx);
        self.cx.notify(self.root.entityId());
        try leaf.update(&self.cx, Leaf.schedule);
        try self.cx.flush();
    }
    fn dispatch(self: *Driver) !void {
        try self.w.keyboard.dispatchAction(action.Action.unit(Command.action_name));
        try self.w.keyboard.flushDeferred();
        try self.w.interactions.checkCallbacks();
    }
    fn step(self: *Driver, index: usize, reference: bool) !api.SceneSnapshot {
        const old = self.log.serial;
        try t.expect(self.log.live[old]);
        switch (index) {
            1 => {
                try t.expect(self.w.dirty);
                try t.expectEqual(1, self.w.next_frame.items.len);
                try self.w.runHostedCallbacks();
            },
            2 => try self.root.update(&self.cx, Root.reparent),
            3 => try self.child.update(&self.cx, Leaf.bump),
            4 => try self.root.update(&self.cx, Root.remove),
            else => {},
        }
        if (reference) {
            self.w.engine.clearLayoutCache();
            self.w.refresh();
        }
        if (self.w.dirty) _ = try self.w.draw(try self.root.clone());
        try t.expect(!self.log.live[old]);
        if (index == 4) try t.expect(!self.child.isUpgradable()) else try t.expect(self.w.hasFocus());
        try self.dispatch();
        return api.SceneSnapshot.capture(self.w);
    }
};
test "GPUI tree lifecycle first frame, listener capture and release" {
    var drivers: [2]Driver = undefined;
    try drivers[0].init();
    defer drivers[0].deinit();
    try drivers[1].init();
    defer drivers[1].deinit();
    var expected = Log{};
    defer expected.deinit();
    try expected.push(.deferred);
    try expected.push(.in_window);
    for (&drivers) |*driver| {
        try driver.schedule();
        try t.expectEqualDeep(expected.events.items, driver.log.events.items);
    }
    for (0..5) |i| {
        errdefer std.debug.print("listener lifetime step {d}\n", .{i});
        if (i == 1) try expected.push(.next_frame);
        if (i != 4) {
            try expected.push(.{ .leaf = ([_]u8{ 2, 3, 3, 4 })[i] });
            try expected.push(.{ .parent = @intFromBool(i >= 2) });
        }
        var actual = try drivers[0].step(i, false);
        defer actual.deinit();
        var reference = try drivers[1].step(i, true);
        defer reference.deinit();
        try t.expect(actual.eql(&reference));
        for (&drivers) |*driver| try t.expectEqualDeep(expected.events.items, driver.log.events.items);
    }
}

const Retry = struct {
    reject: bool,
    fn click(_: *const @import("../interactive.zig").ClickEvent, _: *W, _: *App) void {}
    fn attempt(w: *W, id: u64, x: f32) !W.AnyElement {
        const child = (try Div.init(a)).size(px(8)).bg(rgb(0xff0000));
        var content = try @import("../deferred.zig").deferred(W, child);
        const parent = Div.init(a) catch |err| {
            content.deinit();
            return err;
        };
        var el = try W.E.intoAnyElement(parent.id(.{ "randomized-element", id }).size(px(20)).keyContext("Attempt").tabIndex(0).onClick(click).child(content));
        errdefer el.deinit();
        if (try el.prepaintAsRoot(point(px(x), px(0)), W.AvailableSpace.fromSize(g.size(px(20), px(20))), w, w.app)) |handle| {
            var owned = handle;
            owned.deinit();
        }
        return el;
    }
    fn abort(w: *W) !void {
        var aborted = try attempt(w, 1, 80);
        defer aborted.deinit();
        const preview = try w.app.create(@import("render.zig").ControlPreview{});
        var tip = try @import("../div/overlay.zig").tooltip(W, preview, w.app);
        tip.mouse_position = point(px(80), px(0));
        _ = w.pointer.setTooltip(tip) catch |err| {
            if (tip.release) |release| release(tip.context);
            return err;
        };
        _ = try w.insertHitbox(.init(point(px(80), px(0)), g.size(px(10), px(10))), .block_mouse);
        return error.Rejected;
    }
    pub fn call(self: *const Retry, _: Bounds, w: *W, _: *App) !W.AnyElement {
        if (self.reject) try t.expectError(error.Rejected, w.transact(abort));
        return attempt(w, 2, 5);
    }
    fn paint(_: Bounds, value: W.AnyElement, w: *W, cx: *App) !void {
        var item = value;
        defer item.deinit();
        try item.paint(w, cx);
    }
    pub fn render(self: *Retry, _: *W, _: *Context(Retry)) !@import("../canvas.zig").Canvas(W, W.AnyElement) {
        return (try @import("../canvas.zig").canvas(W, a, self.*, paint)).sizeFull();
    }
    fn commit(self: *Retry, cx: *Context(Retry)) void {
        self.reject = false;
        cx.notify();
    }
};
fn retryFrame(reject: bool) !api.SceneSnapshot {
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(a, t.io, .init(&fonts));
    defer system.deinit();
    var root = try cx.create(Retry{ .reject = reject });
    defer root.deinit();
    const w = try W.create(&cx, &system, .{ .viewport = viewport, .root_view = root.entityId() });
    defer w.destroy();
    _ = try w.draw(try root.clone());
    var first = try api.SceneSnapshot.capture(w);
    errdefer first.deinit();
    try root.update(&cx, Retry.commit);
    _ = try w.draw(try root.clone());
    var second = try api.SceneSnapshot.capture(w);
    defer second.deinit();
    try t.expectEqualSlices(u64, &.{2}, second.element_ids);
    return first;
}
test "GPUI tree lifecycle rejected prepaint leaves only committed output" {
    var retry = try retryFrame(true);
    defer retry.deinit();
    var direct = try retryFrame(false);
    defer direct.deinit();
    try t.expect(direct.hitboxes.len != 0 and direct.quads.len != 0);
    try t.expectEqualSlices(u64, &.{2}, direct.element_ids);
    try t.expect(retry.eql(&direct));
}
