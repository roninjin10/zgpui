//! Window integration tests from crates/gpui_macros/tests/derive_context.rs
//! and gpui/src/app/test_context.rs. Zig rewrite under Apache-2.0.
const std = @import("std");
const t = std.testing;
const p = @import("../app_context.zig");
const app = @import("../app.zig");
const App = app.App;
const Context = app.Context;
const e = @import("../entity.zig");
const gp = @import("../application.zig");
const wc = @import("../window_context.zig");
const Window = @import("../window.zig").Window;
const Id = @import("../platform_types.zig").WindowId;
const test_context = @import("../test_context.zig");
const Test = test_context.TestAppContext;
const Empty = test_context.Empty;
const FocusHandle = @import("../focus.zig").FocusHandle;
const scheduler = @import("../scheduler.zig");

const Pair = struct {
    owner: *App,
    surface: *Window,
    pub const gpui_context = p.DeriveWindowContext(@This(), "owner", "surface");
};

const Target = struct {
    focus: FocusHandle,

    fn make(_: *Window, cx: *Context(Target)) !Target {
        return .{ .focus = try cx.app.focusHandle() };
    }
    pub fn focusHandle(self: *const Target, _: *const App) FocusHandle {
        return self.focus.clone();
    }
    pub fn deinit(self: *Target) void {
        self.focus.deinit();
    }
    pub fn render(_: *Target, _: *Window, _: *Context(Target)) Empty {
        return .{};
    }
};

fn windowId(w: *Window, _: *App) Id {
    return w.windowHandle().?.id;
}
fn rootId(view: *const Window.Views.AnyView, _: *Window, _: *App) e.EntityId {
    return view.entityId();
}
fn typedRootId(view: anytype, _: *const App) e.EntityId {
    return view.entityId();
}
fn build(_: *Context(u32)) u32 {
    return 4;
}
fn make(_: *Window, _: *Context(u32)) u32 {
    return 7;
}
fn increment(value: *u32, w: *Window, _: *Context(u32)) Id {
    value.* += 1;
    return w.windowHandle().?.id;
}
fn close(w: *Window, _: *App) void {
    w.removeWindow();
}
fn refuse(_: *Window, _: *App) error{WindowBusy}!void {
    return error.WindowBusy;
}

test "app protocols derived window bypasses reentry and uses its own borrowed window for updateIn" {
    var cx = try Test.single(t.allocator, t.io);
    defer cx.deinit();
    var first = try cx.addEmptyWindow();
    defer first.deinit();
    var second = try cx.addEmptyWindow();
    defer second.deinit();
    var entity = try p.appContext(&first).newWindowEntity(u32, make);
    defer entity.deinit();
    const Job = struct {
        target: *const e.Entity(u32),
        pub fn call(self: *const @This(), w: *Window, a: *App) !void {
            var borrowed = Pair{ .owner = a, .surface = w };
            const pair = p.appContext(&borrowed);
            const handle = pair.windowHandle();
            try t.expect(pair.borrowMut() == a);
            try t.expectEqual(handle.id, pair.updateContextWindow(windowId));
            try t.expectError(error.WindowBusy, pair.readWindow(handle.downcast(Empty).?, typedRootId));
            try t.expectError(error.WindowBusy, pair.updateWindow(handle, rootId));
            try t.expectEqual(handle.id, try self.target.updateIn(&pair, increment));
            var created = try pair.newWindowEntity(u32, make);
            defer created.deinit();
            try t.expectEqual(handle.id, try created.updateIn(&pair, increment));
            try t.expect(pair.withWindow(created.entityId(), windowId) == null);
            var target = try pair.newWindowEntity(Target, Target.make);
            defer target.deinit();
            try pair.focus(&target);
            try t.expectEqual(target.read(a).focus.id, w.focusedId().?);
            var replacement = try pair.replaceRootView(Target, Target.make);
            defer replacement.deinit();
            try t.expectEqual(replacement.entityId(), w.root_view);
            try t.expect(pair.windowHandle().root_type.is(Target));
        }
    };
    try second.update(&Job{ .target = &entity });
    try t.expectEqual(8, try entity.readWith(&cx, struct {
        fn get(value: *const u32, _: *const App) u32 {
            return value.*;
        }
    }.get));
    try t.expectEqual(first.windowHandle().id, p.appContext(&cx).withWindow(entity.entityId(), windowId).?);
    try cx.check();
}

test "app protocols root snapshot survives replacement and stale untyped handles follow ID" {
    var cx = try Test.single(t.allocator, t.io);
    defer cx.deinit();
    var window = try cx.addEmptyWindow();
    defer window.deinit();
    const handle = window.windowHandle();
    const typed = handle.downcast(Empty).?;
    const adapter = p.appContext(&cx);
    const original = try adapter.readWindow(typed, typedRootId);
    const Replace = struct {
        old: e.EntityId,
        calls: u8 = 0,
        pub fn call(self: *@This(), root: *const Window.Views.AnyView, w: *Window, a: *App) !e.EntityId {
            self.calls += 1;
            var pair = Pair{ .owner = a, .surface = w };
            var changed = try p.appContext(&pair).replaceRootView(Target, Target.make);
            defer changed.deinit();
            try t.expectEqual(self.old, root.entityId());
            try t.expect(root.entityType().is(Empty));
            return changed.entityId();
        }
    };
    var replace = Replace{ .old = original };
    const next = try adapter.updateWindow(handle, &replace);
    try t.expectEqual(handle.id, try p.appContext(&window).updateContextWindow(windowId));
    try t.expectEqual(1, replace.calls);
    try t.expectError(error.TypeMismatch, adapter.readWindow(typed, typedRootId));
    try t.expectEqual(next, try adapter.updateWindow(handle, rootId));
    const current = gp.WindowHandle(Target){ .id = handle.id };
    try t.expectEqual(next, try adapter.readWindow(current, typedRootId));
    try adapter.updateWindow(handle, struct {
        fn remove(_: *const Window.Views.AnyView, w: *Window, _: *App) void {
            w.removeWindow();
        }
    }.remove);
    try t.expectError(error.WindowClosed, adapter.readWindow(current, typedRootId));
    try t.expectError(error.WindowClosed, adapter.updateWindow(handle, &replace));
    try t.expectEqual(1, replace.calls);
    try cx.check();
}

const Handles = struct {
    weak: wc.WindowContext,
    strong: wc.StrongWindowContext,
    legacy: gp.AsyncWindowContext,

    fn create(w: *Window, a: *App) Handles {
        const handle = w.windowHandle().?;
        return .{
            .weak = .init(a, handle),
            .strong = .init(a, handle),
            .legacy = .init(a, handle),
        };
    }
    fn deinit(self: *Handles) void {
        self.weak.deinit();
        self.strong.deinit();
        self.legacy.deinit();
    }
};

test "app protocols visual, weak, strong and legacy contexts separate associated and current windows" {
    @setEvalBranchQuota(10000);
    var cx = try Test.single(t.allocator, t.io);
    defer cx.deinit();
    var first = try cx.addEmptyWindow();
    defer first.deinit();
    var second = try cx.addEmptyWindow();
    defer second.deinit();
    const origin = p.appContext(&first);
    const dest = p.appContext(&second);
    var handles = try second.update(Handles.create);
    defer handles.deinit();
    const associated = second.windowHandle().id;
    const current = first.windowHandle().id;
    var entity = try origin.new(u32, build);
    defer entity.deinit();
    var weak_entity = entity.downgrade();
    defer weak_entity.deinit();
    try t.expectEqual(current, try entity.updateIn(&dest, increment));
    try t.expectEqual(current, try weak_entity.updateIn(&dest, increment));
    const typed = first.windowHandle().downcast(Empty).?;
    const root = try origin.readWindow(typed, typedRootId);
    inline for (.{ &handles.weak, &handles.strong, &handles.legacy, &second }) |provider| {
        const adapter = p.appContext(provider);
        try t.expectEqual(associated, adapter.windowHandle().id);
        try t.expectEqual(associated, try adapter.updateContextWindow(windowId));
        try t.expectEqual(current, try entity.updateIn(&adapter, increment));
        try t.expectEqual(current, adapter.withWindow(entity.entityId(), windowId).?);
        try t.expectError(error.WindowBusy, adapter.withWindow(entity.entityId(), refuse).?);
        try t.expectEqual(root, try adapter.readWindow(typed, typedRootId));
        try t.expectEqual(root, try adapter.updateWindow(typed.erase(), rootId));
        var created = try adapter.newWindowEntity(u32, make);
        defer created.deinit();
        try t.expectEqual(associated, try created.updateIn(&origin, increment));
        var reserved = try origin.reserveEntity(u32);
        defer reserved.deinit();
        var inserted = try adapter.insertEntity(&reserved, build);
        defer inserted.deinit();
        try t.expectEqual(associated, adapter.withWindow(inserted.entityId(), windowId).?);
    }
    try dest.updateContextWindow(close);
    try t.expectError(error.WindowClosed, dest.new(u32, build));
    inline for (.{ &handles.weak, &handles.strong, &handles.legacy }) |provider| {
        const adapter = p.appContext(provider);
        try t.expectError(error.WindowClosed, adapter.newWindowEntity(u32, make));
        try t.expectEqual(current, try entity.updateIn(&adapter, increment));
        var late = try adapter.new(u32, build);
        defer late.deinit();
        try t.expect(adapter.withWindow(late.entityId(), windowId) == null);
    }
    try origin.updateContextWindow(close);
    try t.expectError(error.NoCurrentWindow, weak_entity.updateIn(&dest, increment));
    try t.expectError(error.NoCurrentWindow, entity.updateIn(&p.appContext(&handles.weak), increment));
    try t.expect(dest.withWindow(entity.entityId(), windowId) == null);
    handles.legacy.deinit();
    const released = p.appContext(&handles.legacy);
    try t.expectError(error.Released, released.new(u32, build));
    try t.expectError(error.Released, released.updateContextWindow(windowId));
    try t.expectError(error.Released, released.readWindow(typed, typedRootId));
    try t.expect(released.withWindow(entity.entityId(), windowId) == null);
    try cx.check();
}

test "app protocols creation override includes nested builders and restores scope on failure" {
    var cx = try Test.single(t.allocator, t.io);
    defer cx.deinit();
    var window = try cx.addEmptyWindow();
    defer window.deinit();
    const adapter = p.appContext(&window);
    const Job = struct {
        nested: ?e.Entity(u32) = null,
        pub fn call(self: *@This(), context: *Context(u32)) !u32 {
            self.nested = try p.appContext(context).new(u32, build);
            return error.FailedAfterChild;
        }
    };
    var job: Job = .{};
    defer if (job.nested) |*nested| nested.deinit();
    var slot = try adapter.reserveEntity(u32);
    defer slot.deinit();
    try t.expectError(error.FailedAfterChild, adapter.insertEntity(&slot, &job));
    try t.expectEqual(window.windowHandle().id, adapter.withWindow(job.nested.?.entityId(), windowId).?);
    var retry = try p.appContext(&cx).insertEntity(&slot, build);
    defer retry.deinit();
    try t.expect(adapter.withWindow(retry.entityId(), windowId) == null);
}

test "app protocols scoped window works in a mutable app borrow and preserves the outer lease" {
    var cx = try Test.single(t.allocator, t.io);
    defer cx.deinit();
    var window = try cx.addEmptyWindow();
    defer window.deinit();
    const Job = struct {
        handle: gp.AnyWindowHandle,
        pub fn call(self: *const @This(), a: *App) !void {
            var scoped = wc.ScopedWindowContext.init(a, self.handle);
            defer scoped.deinit();
            const adapter = p.appContext(&scoped);
            try t.expect(adapter.borrowMut() == a);
            var item = try adapter.new(u32, build);
            defer item.deinit();
            try t.expectEqual(self.handle.id, try item.updateIn(&adapter, increment));
            try t.expectEqual(1, a.depth);
            try t.expectEqual(self.handle.id, adapter.withWindow(item.entityId(), windowId).?);
        }
    };
    try cx.update(&Job{ .handle = window.windowHandle() });
    try cx.check();
}

const Work = struct {
    pub const Output = u32;
    value: u32,
    pub fn poll(self: *@This(), _: scheduler.Waker) scheduler.Poll(u32) {
        return .{ .ready = self.value };
    }
};

test "app protocols background tasks use real deterministic executors and distinguish missing runtimes" {
    @setEvalBranchQuota(10000);
    var a = try App.init(t.allocator, t.io);
    defer a.deinit();
    try t.expectError(error.NoApplication, p.appContext(&a).backgroundSpawn(Work{ .value = 42 }));
    var cx = try Test.single(t.allocator, t.io);
    defer cx.deinit();
    var win = try cx.addEmptyWindow();
    defer win.deinit();
    var handles = try win.update(Handles.create);
    defer handles.deinit();
    var weak = cx.toAsync();
    defer weak.deinit();
    inline for (.{ &cx, cx.applicationHandle(), &weak, &win, &handles.weak, &handles.strong, &handles.legacy }, 0..) |provider, i| {
        var task = try p.appContext(provider).backgroundSpawn(Work{ .value = 40 + i });
        defer task.deinit();
        try cx.runUntilParked();
        try t.expectEqual(40 + i, task.poll(.noop).ready);
    }
    const Schedule = struct {
        weak: *app.AsyncApp,
        pub fn call(self: *const @This(), _: *App) !@import("../executor.zig").Task(u32) {
            // AsyncApp has direct access to its executor during an update.
            return p.appContext(self.weak).backgroundSpawn(Work{ .value = 123 });
        }
    };
    var task = try cx.update(&Schedule{ .weak = &weak });
    defer task.deinit();
    try cx.runUntilParked();
    try t.expectEqual(123, task.poll(.noop).ready);
    weak.deinit();
    try t.expectError(error.Released, p.appContext(&weak).backgroundSpawn(Work{ .value = 9 }));
}

test "app protocols visual test app uses a simulated backend without a native event loop" {
    const ex = @import("../executor.zig");
    const testing = @import("../testing.zig");
    const Visual = @import("../visual_test_context.zig").VisualTestAppContext;
    var rt = try testing.newRuntime(t.allocator, t.io, 0);
    defer rt.deinit();
    const fg = ex.ForegroundExecutor.fromLocal(rt.scheduler().foreground());
    defer fg.deinit();
    var host = try @import("../test_platform.zig").TestPlatform.init(t.allocator, fg);
    defer host.deinit();
    var visual = try Visual.init(t.allocator, t.io, host.platform());
    defer visual.deinit();
    const adapter = p.appContext(&visual);
    var slot = try adapter.reserveEntity(u32);
    defer slot.deinit();
    var item = try adapter.insertEntity(&slot, build);
    defer item.deinit();
    const handle = try visual.openOffscreenWindowDefault(struct {
        fn empty(_: *Window, a: *App) !e.Entity(Empty) {
            return a.create(Empty{});
        }
    }.empty);
    try t.expect(adapter.withWindow(item.entityId(), windowId) == null);
    try t.expectEqual(try adapter.readWindow(handle, typedRootId), try adapter.updateWindow(handle.erase(), rootId));
    try visual.check();
}

test "app protocols custom provider needs only readApp and updateApp, default creation uses one update" {
    const Custom = struct {
        app_ptr: *App,
        updates: u32 = 0,
        pub fn readApp(self: *const @This(), cb: anytype) @TypeOf(e.invoke(cb, .{@as(*const App, self.app_ptr)})) {
            return e.invoke(cb, .{@as(*const App, self.app_ptr)});
        }
        pub fn updateApp(self: *@This(), cb: anytype) @TypeOf(self.app_ptr.update(cb)) {
            self.updates += 1;
            return self.app_ptr.update(cb);
        }
    };
    var a = try App.init(t.allocator, t.io);
    defer a.deinit();
    var provider = Custom{ .app_ptr = &a };
    const adapter = p.appContext(&provider);
    var item = try adapter.new(u32, build);
    defer item.deinit();
    try t.expectEqual(1, provider.updates);
    const Reader = struct {
        extra: u32,
        pub fn call(self: *const @This(), value: *const u32, _: *const App) u32 {
            return value.* + self.extra;
        }
    };
    try t.expectEqual(13, try adapter.readEntity(&item, &Reader{ .extra = 9 }));
    try t.expectEqual(1, provider.updates);
    try t.expect(adapter.withWindow(item.entityId(), windowId) == null);
    try t.expectEqual(2, provider.updates);
    var slot = try adapter.reserveEntity(u32);
    defer slot.deinit();
    var other = try adapter.insertEntity(&slot, build);
    defer other.deinit();
    try t.expectEqual(4, provider.updates);
}

test "app protocols app and window benchmark contexts accept shared default operations" {
    const bench = @import("../bench_context.zig");
    const metrics = @import("../bench_metrics.zig");
    var host = try bench.BenchPlatform.init(t.allocator, t.io, .{ .workers = 1 });
    defer host.deinit();
    var measurement = try metrics.BenchMeasurement.init(t.allocator, metrics.WallTime.init(t.io));
    defer measurement.deinit();
    var b = bench.Bencher.init(&measurement, 1);
    var cx = try bench.BenchAppContext.init(&host, "protocols", &b);
    defer cx.deinit();
    var win = try cx.addEmptyWindow();
    const adapter = p.appContext(&win);
    const handle = adapter.windowHandle();
    try t.expectEqual(handle.id, try adapter.updateContextWindow(windowId));
    var slot = try p.appContext(&cx).reserveEntity(u32);
    defer slot.deinit();
    var item = try adapter.insertEntity(&slot, build);
    defer item.deinit();
    try t.expectEqual(handle.id, adapter.withWindow(item.entityId(), windowId).?);
    try t.expectEqual(handle.id, try item.updateIn(&adapter, increment));
    const typed = handle.downcast(@import("../view.zig").EmptyView).?;
    try t.expectEqual(try adapter.readWindow(typed, typedRootId), try adapter.updateWindow(handle, rootId));
    try cx.check();
}

test "app protocols retained window access checks quitting, released and borrowed application states" {
    const Snapshot = struct {
        pub const gpui_global: p.Global = .{};
        n: u8 = 3,
        fn get(self: *const @This(), _: *const App) u8 {
            return self.n;
        }
    };
    var cx = try Test.single(t.allocator, t.io);
    var window = try cx.addEmptyWindow();
    var handles = try window.update(Handles.create);
    defer handles.deinit();
    const adapter = p.appContext(&handles.weak);
    const typed = window.windowHandle().downcast(Empty).?;
    const id = try adapter.readWindow(typed, typedRootId);
    const Job = struct {
        weak: *wc.WindowContext,
        root: e.EntityId,
        pub fn call(self: *const @This(), a: *App) !void {
            try p.appContext(a).setGlobal(Snapshot{});
            const nested = p.appContext(self.weak);
            try t.expectError(error.Borrowed, nested.readGlobal(Snapshot, Snapshot.get));
            try t.expectError(error.Borrowed, nested.updateContextWindow(windowId));
            try t.expect(nested.withWindow(self.root, windowId) == null);
        }
    };
    try cx.update(&Job{ .weak = &handles.weak, .root = id });
    try t.expectEqual(3, try adapter.readGlobal(Snapshot, Snapshot.get));
    window.deinit();
    cx.deinit();
    try t.expectError(error.Quitting, adapter.readWindow(typed, typedRootId));
    try t.expectError(error.Quitting, p.appContext(&handles.strong).reserveEntity(u32));
    handles.strong.deinit();
    try t.expectError(error.Released, adapter.updateWindow(typed.erase(), rootId));
    try t.expectError(error.Released, adapter.readGlobal(Snapshot, Snapshot.get));
    try t.expectError(error.Released, p.appContext(&handles.legacy).new(u32, build));
    try t.expect(adapter.withWindow(id, windowId) == null);
}
