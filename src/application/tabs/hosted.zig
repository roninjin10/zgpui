//! Extend only the optional tab methods of GPUI's in-memory TestPlatform.
//! The real Runtime, Host, application callbacks, scheduler and renderer
//! still manage each window. No native UI or process-global fixtures.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const p = @import("../../platform.zig");
const gp = @import("../../application.zig");
const scheduler = @import("../../scheduler.zig");
const TestPlatform = @import("../../test_platform.zig").TestPlatform;
const TestWindow = TestPlatform.Window;
const Window = @import("../../window.zig").Window;
const app = @import("../../app.zig");
const App = app.App;
const C = @import("../tabs.zig").SystemWindowTabController;
const Tab = p.SystemWindowTab;
const Id = p.types.WindowId;
const Slot = p.Slot(p.VoidCallback);
const Native = struct {
    const Methods = @typeInfo(@FieldType(@FieldType(p.PlatformWindow, "impl"), "methods")).pointer.child;
    backend: TestWindow = undefined,
    methods: Methods = undefined,
    visible: bool = false,
    report: ?[]const Tab = null,
    initial: Tab = undefined,
    move: Slot = .{},
    merge: Slot = .{},
    next: Slot = .{},
    previous: Slot = .{},
    toggle: Slot = .{},

    fn install(self: *Native, result: *p.PlatformWindow, id: Id) void {
        const original: *TestWindow = @ptrCast(@alignCast(result.impl.context));
        self.backend = original.*;
        self.initial = .{ .id = id, .handle = id, .title = .newStatic("untitled"), .last_active_at = .zero };
        self.report = @as(*const [1]Tab, &self.initial);
        self.methods = result.impl.methods.*;
        self.methods.tabbedWindows = tabbed;
        self.methods.tabBarVisible = barVisible;
        self.methods.onMoveTabToNewWindow = bind("move");
        self.methods.onMergeAllWindows = bind("merge");
        self.methods.onSelectNextTab = bind("next");
        self.methods.onSelectPreviousTab = bind("previous");
        self.methods.onToggleTabBar = bind("toggle");
        // The original reference-counted owner still releases registration.
        // This forwarding value only borrows its TestWindow until then.
        result.impl.context = &self.backend;
        result.impl.methods = &self.methods;
    }
    fn cast(raw: *anyopaque) *Native {
        const ptr: *TestWindow = @ptrCast(@alignCast(raw));
        return @alignCast(@fieldParentPtr("backend", ptr));
    }
    fn tabbed(raw: *anyopaque, _: std.meta.ArgsTuple(fn () void)) ?[]const Tab {
        return cast(raw).report;
    }
    fn barVisible(raw: *anyopaque, _: std.meta.ArgsTuple(fn () void)) bool {
        return cast(raw).visible;
    }
    fn bind(comptime field: []const u8) *const fn (*anyopaque, std.meta.ArgsTuple(fn (p.VoidCallback) void)) void {
        return struct {
            fn register(raw: *anyopaque, args: std.meta.ArgsTuple(fn (p.VoidCallback) void)) void {
                @field(cast(raw), field).replace(args[0]);
            }
        }.register;
    }
    fn deinit(self: *Native) void {
        inline for (.{ "move", "merge", "next", "previous", "toggle" }) |field| @field(self, field).deinit();
    }
};

const Desktop = struct {
    inner: TestPlatform,
    methods: @typeInfo(@FieldType(@FieldType(p.Platform, "impl"), "methods")).pointer.child = undefined,
    windows: [4]Native = @splat(.{}),
    count: usize = 0,

    fn platform(self: *Desktop) p.Platform {
        var backend = self.inner.platform();
        self.methods = backend.impl.methods.*;
        self.methods.openWindow = open;
        backend.impl.methods = &self.methods;
        return backend;
    }
    fn open(raw: *anyopaque, args: std.meta.ArgsTuple(fn (Id, p.types.WindowParams) void)) !p.PlatformWindow {
        const platform_ptr: *TestPlatform = @ptrCast(@alignCast(raw));
        const self: *Desktop = @alignCast(@fieldParentPtr("inner", platform_ptr));
        var result = try platform_ptr.openWindow(args[0], args[1]);
        self.windows[self.count].install(&result, args[0]);
        self.count += 1;
        return result;
    }
    fn deinit(self: *Desktop) void {
        for (&self.windows) |*native| native.deinit();
        self.inner.deinit();
    }
};

const Root = struct {
    const Entity = @import("../../entity.zig").Entity(Root);
    const div = @import("../../div.zig");
    fn build(window: *Window, cx: *App) !Entity {
        try window.setWindowTitle("first edit during window construction");
        return cx.create(Root{});
    }
    fn fail(_: *Window, _: *App) !Entity {
        return error.FailedToCreateRoot;
    }
    pub fn render(_: *Root, _: *Window, cx: *app.Context(Root)) !div.Div(Window) {
        return div.div(Window, cx.app.allocator);
    }
    fn rename(_: *Root, window: *Window, _: *app.Context(Root)) !void {
        try window.setWindowTitle("still open");
    }
};

fn activateWhileBorrowed(desktop: *Desktop, _: *App) void {
    _ = desktop.windows[0].next.invoke(.{});
}

test "system tabs hosted window actions defer through the scheduler and survive stale native delivery" {
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const clock = timer.scheduler();
    const fg = @import("../../executor.zig").ForegroundExecutor.fromLocal(clock.foreground());
    defer fg.deinit();
    var desktop = Desktop{ .inner = try TestPlatform.init(a, fg) };
    defer desktop.deinit();
    const first = &desktop.windows[0];
    const second = &desktop.windows[1];
    const third = &desktop.windows[2];
    first.visible = true;
    {
        var application = try gp.Application.initWithOptions(a, t.io, desktop.platform(), .{ .quit_mode = .explicit });
        defer application.deinit();
        const cx = application.runtime.appContext();
        const one = try cx.openWindow(.{}, Root.build);
        const two = try cx.openWindow(.{}, Root.build);
        const three = try cx.openWindow(.{}, Root.build);
        try t.expectError(error.FailedToCreateRoot, cx.openWindow(.{}, Root.fail));
        const controller = cx.global(C);
        try t.expect(controller.isVisible());
        try t.expectEqual(3, controller.tabGroups().count());
        try t.expect(controller.tab(one.id).?.title.eqlStr("first edit during window construction"));
        try one.update(cx, Root.rename);
        try t.expect(controller.tab(one.id).?.title.eqlStr("still open"));
        try t.expectEqual(two.id, C.getNextTabGroupWindow(cx, one.id).?.id);
        try t.expectEqual(three.id, C.getPrevTabGroupWindow(cx, one.id).?.id);

        // The platform restores two windows as a group outside GPUI.
        const restored = [_]Tab{ first.initial, second.initial };
        first.report = &restored;
        second.report = &restored;
        try clock.advanceClock(.fromMilliseconds(10));
        first.backend.simulateActiveStatusChange(true);
        try t.expectEqual(2, controller.tabGroups().count());
        try t.expectEqual(one.id, C.getNextTabGroupWindow(cx, three.id).?.id);
        try t.expectEqual(fg.inner.now().nanoseconds, controller.tab(one.id).?.last_active_at.nanoseconds);
        try C.updateTabPosition(cx, two.id, 0);
        first.backend.simulateActiveStatusChange(true);
        try t.expectEqual(two.id, controller.tabs(one.id).?[0].id);
        try clock.advanceClock(.fromMilliseconds(5));
        const Request = struct {
            desktop: *Desktop,
            pub fn call(self: *@This(), ctx: *App) void {
                activateWhileBorrowed(self.desktop, ctx);
            }
        };
        var request = Request{ .desktop = &desktop };
        try application.update(&request);
        try t.expect(desktop.inner.activeWindow() == null);
        try clock.run();
        try t.expectEqual(two.id, desktop.inner.activeWindow().?);
        try t.expectEqual(two.id, C.getPrevTabGroupWindow(cx, three.id).?.id);
        _ = second.previous.invoke(.{});
        try clock.run();
        try t.expectEqual(one.id, desktop.inner.activeWindow().?);

        _ = first.move.invoke(.{});
        try clock.run();
        try t.expectEqual(3, controller.tabGroups().count());
        _ = third.merge.invoke(.{});
        try clock.run();
        try t.expectEqual(1, controller.tabGroups().count());
        try t.expectEqual(three.id, controller.tabs(one.id).?[0].id);
        first.visible = false;
        _ = first.toggle.invoke(.{});
        try t.expect(controller.isVisible());
        try clock.run();
        try t.expect(!controller.isVisible());

        _ = first.toggle.invoke(.{});
        first.visible = true;
        var inspection = desktop.inner.expectWindow(one.id);
        defer inspection.deinit();
        inspection.simulateClose();
        try t.expect(!one.isOpen(cx) and controller.tabs(one.id) == null);
        _ = first.merge.invoke(.{});
        try clock.run();
        try t.expect(!controller.isVisible());
        const Nested = struct {
            close: gp.AnyWindowHandle,
            rename: gp.WindowHandle(Root),
            active: *Native,
            pub fn call(self: *const @This(), owner: *C, context: *App) !void {
                self.active.backend.simulateActiveStatusChange(true);
                try self.rename.update(context, Root.rename);
                try self.close.close(context);
                // Delivery waits until updateGlobal has returned the lease.
                try t.expect(owner.tab(self.close.id) != null);
                try t.expect(!owner.tab(self.rename.id).?.title.eqlStr("still open"));
            }
        };
        try cx.updateGlobal(C, &Nested{ .close = two.erase(), .rename = three, .active = third });
        try t.expect(controller.tab(three.id).?.title.eqlStr("still open"));
        try t.expectEqual(fg.inner.now().nanoseconds, controller.tab(three.id).?.last_active_at.nanoseconds);
        try t.expect(controller.tabs(two.id) == null);
        try t.expectEqual(1, controller.tabs(three.id).?.len);
        try application.check();
        _ = third.move.invoke(.{});
    }
    // Both a queued job and a retained native callback outlive the App.
    _ = third.toggle.invoke(.{});
    try clock.run();
    try desktop.inner.check();
}

fn registerRoutes(allocator: std.mem.Allocator, native: *Native, window: p.PlatformWindow) !void {
    var owner = try app.ApplicationHandle.init(allocator, t.io);
    defer owner.deinit();
    const cx = &owner.cell.?.app;
    const tabs = @import("../tabs.zig");
    const id = native.initial.id;
    try tabs.attach(cx, id, window);
    defer native.deinit();
    try t.expect(native.move.value != null and native.merge.value != null and native.next.value != null and native.previous.value != null and native.toggle.value != null);
    _ = native.next.invoke(.{}); // the embedded App has no foreground runtime
}
test "system tabs roll back every partial weak callback installation" {
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = @import("../../executor.zig").ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var desktop = Desktop{ .inner = try TestPlatform.init(a, fg) };
    defer desktop.deinit();
    const platform = desktop.platform();
    const opts = p.types.WindowOptions{};
    var params = opts.toParams(null, platform.displayContext());
    defer params.deinit();
    var window = try platform.openWindow(@fromBackingInt(1), params);
    defer window.deinit();
    const native = &desktop.windows[0];
    try t.checkAllAllocationFailures(a, registerRoutes, .{ native, window });
    try t.expect(native.move.value == null and native.merge.value == null and native.next.value == null and native.previous.value == null and native.toggle.value == null);
}
