//! Hosted app.rs regressions. The deterministic scheduler only drives the
//! local TestPlatform. No system clipboard or desktop UI is accessed.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const app = @import("../app.zig");
const App = app.App;
const gp = @import("../application.zig");
const Test = @import("../test_context.zig").TestAppContext;
const s = @import("../scheduler.zig");
const sim = @import("../test_platform.zig");
const sub = @import("../subscription.zig");
const Glyph = @import("../font.zig").MissingGlyph;
const Channel = @import("../text_system/missing.zig").Channel;

fn publish(channel: *Channel, value: []const u8) !void {
    const batch = try a.alloc(Glyph, 1);
    errdefer a.free(batch);
    batch[0] = try Glyph.init(value, .proportional).clone(a);
    channel.sink().report(a, batch);
}

test "app parity missing glyph waker handles early publication, replacement, cancellation and sender close" {
    const Wake = struct {
        refs: usize = 0,
        wakes: usize = 0,
        fn ctx(w: s.Waker) *@This() {
            return @ptrCast(@alignCast(w.context));
        }
        fn clone(w: s.Waker) s.Waker {
            ctx(w).refs += 1;
            return w;
        }
        fn wake(w: s.Waker) void {
            ctx(w).wakes += 1;
        }
        fn drop(w: s.Waker) void {
            ctx(w).refs -= 1;
        }
        fn token(self: *@This()) s.Waker {
            return .{ .context = self, .vtable = &.{ .clone = clone, .wake = wake, .drop = drop } };
        }
    };
    var first = Wake{};
    var second = Wake{};
    const channel = try Channel.create(a, t.io);
    var receiver = channel.takeReceiver().?;
    defer receiver.deinit();
    try publish(channel, "early");
    const initial = (try receiver.pollRecv(first.token())).?;
    defer receiver.freeBatch(initial);
    try t.expectEqualStrings("early", initial[0].grapheme);
    try t.expectEqual(0, first.refs);
    try t.expect(try receiver.pollRecv(first.token()) == null);
    try t.expect(try receiver.pollRecv(second.token()) == null);
    try t.expectEqual(0, first.refs);
    try t.expectEqual(1, second.refs);
    try publish(channel, "late");
    try t.expectEqual(0, first.wakes);
    try t.expectEqual(1, second.wakes);
    try t.expectEqual(0, second.refs);
    const late = (try receiver.pollRecv(second.token())).?;
    defer receiver.freeBatch(late);
    try t.expectEqualStrings("late", late[0].grapheme);
    try t.expect(try receiver.pollRecv(first.token()) == null);
    receiver.cancelWait();
    try t.expectEqual(0, first.refs);
    try t.expect(try receiver.pollRecv(second.token()) == null);
    channel.closeSender();
    try t.expectEqual(2, second.wakes);
    try t.expectError(error.Closed, receiver.pollRecv(first.token()));
    try t.expectEqual(0, first.refs);
}

test "app parity missing glyph callbacks follow subscriptions and can replace themselves" {
    const Log = struct {
        old_calls: usize = 0,
        new_calls: usize = 0,
        drops: usize = 0,
        next: sub.Subscription = .{},
        pub fn call(self: *@This(), batch: []const Glyph, _: *App) !void {
            try t.expectEqual(1, batch.len);
            try t.expectEqualStrings("β", batch[0].grapheme);
            self.new_calls += 1;
        }
        const Self = @This();
        const Old = struct {
            log: *Self,
            pub fn call(self: *@This(), batch: []const Glyph, cx: *App) !void {
                try t.expectEqualStrings("α", batch[0].grapheme);
                self.log.old_calls += 1;
                self.log.next = try cx.onMissingGlyphs(self.log);
                try t.expectEqual(0, self.log.drops);
            }
            pub fn deinit(self: *@This()) void {
                self.log.drops += 1;
            }
        };
    };
    var log = Log{};
    defer log.next.deinit();
    {
        var session = try Test.single(a, t.io);
        defer session.deinit();
        const cx = session.state.application.runtime.appContext();
        const ts = session.scheduler();
        const channel = cx.textSystem().channel;
        var original = try cx.onMissingGlyphs(Log.Old{ .log = &log });
        defer original.deinit();
        try ts.run();
        try publish(channel, "α");
        try publish(channel, "α");
        try t.expectEqual(0, log.old_calls);
        try ts.run();
        try cx.checkEffects();
        try t.expectEqual(1, log.old_calls);
        try t.expectEqual(1, log.drops);
        original.deinit();
        try publish(channel, "β");
        try ts.run();
        try cx.checkEffects();
        try t.expectEqual(1, log.new_calls);
        try publish(channel, "stale");
        log.next.deinit();
        log.next = try cx.onMissingGlyphs(&log);
        try publish(channel, "β");
        try ts.run();
        try cx.checkEffects();
        try t.expectEqual(2, log.new_calls);
    }
    // A subscription retained beyond application shutdown has no sink.
    log.next.deinit();
}

test "app parity keymap refresh has FIFO effect ordering, async refresh and windowing guard" {
    const Window = @import("../window.zig").Window;
    const Probe = struct {
        w: *Window,
        count: usize = 0,
        before: @FieldType(Window, "update_count"),
        pub fn call(self: *@This(), _: *App) !void {
            try t.expectEqual(self.before + self.count, self.w.update_count);
            self.count += 1;
        }
    };
    var session = try Test.single(a, t.io);
    defer session.deinit();
    const cx = session.state.application.runtime.appContext();
    var visual = try session.addEmptyWindow();
    defer visual.deinit();
    const w = (try visual.windowHandle().resolve(cx)).window;
    var blocked = cx.requestWindowing(.headless);
    defer blocked.deinit();
    try t.expectError(error.WindowsOpen, blocked.poll(.noop).ready);
    const KeyBinding = @import("../keymap.zig").KeyBinding;
    var binding = try KeyBinding.init(a, "ctrl-p", .unit("app::Print"), null);
    defer binding.deinit(a);
    var stroke = try @import("../keystroke.zig").Keystroke.parse(a, "ctrl-p");
    defer stroke.deinit(a);
    var probe = Probe{ .w = w, .before = w.update_count };
    {
        cx.startUpdate();
        defer cx.finishUpdate();
        try cx.deferCallback(&probe);
        try cx.bindKeys(&.{binding});
        try cx.deferCallback(&probe);
        const found = try cx.allBindingsForInput(a, &.{stroke});
        defer a.free(found);
        try t.expectEqual(1, found.len);
        try t.expect(cx.keyBindings() == &cx.keymap);
        cx.clearKeyBindings();
        try cx.deferCallback(&probe);
        try t.expectEqual(probe.before, w.update_count);
    }
    try cx.checkEffects();
    try t.expectEqual(3, probe.count);
    var async_app = cx.toAsync();
    defer async_app.deinit();
    try async_app.refresh();
    try t.expectEqual(probe.before + 3, w.update_count);
}

test "app parity launch arguments are copied and only the newest native callback runs" {
    const Log = struct {
        calls: usize = 0,
        pub fn call(self: *@This(), _: *App) void {
            self.calls += 1;
        }
    };
    var runtime = try s.TestRuntime.init(a, t.io, .{});
    defer runtime.deinit();
    const fg = @import("../executor.zig").ForegroundExecutor.fromLocal(runtime.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var scratch = "--safe".*;
    var application = try gp.Application.initWithOptions(a, t.io, host.platform(), .{ .restart_arguments = &.{&scratch} });
    defer application.deinit();
    @memset(&scratch, 0);
    var old = Log{};
    var current = Log{};
    var first = try application.onReopen(&old);
    defer first.deinit();
    var second = try application.onReopen(&current);
    defer second.deinit();
    host.simulateReopen();
    first.deinit();
    host.simulateReopen();
    second.deinit();
    host.simulateReopen();
    try t.expectEqual(0, old.calls);
    try t.expectEqual(2, current.calls);
    var task = try host.expectRestart();
    defer task.deinit();
    application.runtime.appContext().restart();
    try runtime.scheduler().run();
    var actual = task.poll(.noop).ready;
    defer actual.deinit();
    try t.expectEqual(1, actual.arguments.items.len);
    try t.expectEqualStrings("--safe", actual.arguments.items[0].bytes);
}

test "app parity registry queries include aliases, documentation and unknown schemas" {
    const ar = @import("../action_registry.zig");
    const Paste = ar.deriveAction([]const u8, .{
        .namespace = "app",
        .name = "Paste",
        .deprecated_aliases = &.{"app::Insert"},
        .documentation = "Paste text.",
    });
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    try ar.Inventory(.{Paste}).install(&cx.actions);
    try t.expectEqualStrings("app::Paste", cx.deprecatedActionsToPreferredActions().get("app::Insert").?);
    try t.expectEqualStrings("Paste text.", cx.actionDocumentation().get("app::Paste").?);
    try t.expect(cx.actionDeprecationMessages().get("app::Paste") == null);
    try t.expectError(error.NotFound, cx.actionSchemaByName("app::Unknown"));
    var schemas = try cx.actionSchemas(a);
    defer schemas.deinit();
    try t.expectEqual(cx.allActionNames().len, schemas.items.len);
}

test "app parity diagnostics and windowing see a reserved ID during root construction" {
    const Empty = @import("../test_context.zig").Empty;
    const Window = @import("../window.zig").Window;
    const Build = struct {
        fn expectBusy(cx: *App) !void {
            const json = try cx.debugState(a);
            defer a.free(json);
            try t.expect(std.mem.indexOf(u8, json, "\"updating\":true") != null);
            try t.expect(std.mem.indexOf(u8, json, "\"viewport_size\"") == null);
        }
        fn root(_: *Window, context: *app.Context(Empty)) !Empty {
            var blocked = context.app.requestWindowing(.headless);
            defer blocked.deinit();
            try t.expectError(error.WindowsOpen, blocked.poll(.noop).ready);
            try expectBusy(context.app);
            return .{};
        }
        fn failure(_: *Window, context: *app.Context(Empty)) !Empty {
            try expectBusy(context.app);
            return error.TestBuilderFailed;
        }
    };
    var session = try Test.single(a, t.io);
    defer session.deinit();
    const rt = session.state.application.runtime;
    const cx = rt.appContext();
    try t.expectError(error.TestBuilderFailed, session.addWindow(Build.failure));
    try t.expect(rt.opening == null);
    try t.expectEqual(0, rt.windows.count());
    _ = try session.addWindow(Build.root);
    const json = try cx.debugState(a);
    defer a.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer parsed.deinit();
    try t.expect(parsed.value == .object);
    inline for (.{ "displays", "windows", "power_mode", "viewport_size", "display_id", "cursor_style", "next_frame_callbacks", "gpu", "platform" }) |field| {
        try t.expect(std.mem.indexOf(u8, json, "\"" ++ field ++ "\"") != null);
    }
    const host = rt.windows.values()[0];
    host.busy = true;
    defer host.leave();
    try Build.expectBusy(cx);
}

test "app parity application palette and loader services update every retained copy" {
    const colors = @import("../colors.zig");
    const Svg = @import("../svg.zig").SvgServices;
    var session = try Test.single(a, t.io);
    defer session.deinit();
    const cx = session.state.application.runtime.appContext();
    try cx.setGlobal(colors.GlobalColors{ .colors = colors.Colors.dark() });
    try t.expectEqual(colors.Colors.dark(), cx.defaultColors().*);
    try cx.initColors();
    try t.expectEqual(colors.Colors.light(), cx.defaultColors().*);
    var retained = cx.fileSystem().?.clone();
    defer retained.deinit();
    try cx.setFileSystem(null);
    try t.expect(cx.fileSystem() == null);
    try t.expect(cx.global(Svg).file_system == null);
    try cx.setFileSystem(retained);
    try t.expect(cx.fileSystem() != null);
    try t.expect(cx.global(Svg).file_system != null);
    try cx.setAssetSource(cx.assetSource());
    try cx.setAssetSource(.empty);
    try t.expect(cx.global(@import("../image_loader.zig").Services).svg_renderer != null);
}

test "app parity global destructors can inspect replacements and repopulate a cleared map" {
    const Value = struct {
        count: *usize,
        cx: *App,
        generation: usize,
        pub fn deinit(value: *@This()) void {
            value.count.* += 1;
            if (value.generation == 1) {
                std.debug.assert(value.cx.global(@This()).generation == 2);
            } else {
                std.debug.assert(!value.cx.hasGlobal(@This()));
                value.cx.setGlobal(@as(u16, 314)) catch unreachable;
            }
        }
    };
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    try t.expectError(error.NoApplication, cx.debugState(a));
    var count: usize = 0;
    try cx.setGlobal(Value{ .count = &count, .cx = &cx, .generation = 1 });
    try cx.setGlobal(Value{ .count = &count, .cx = &cx, .generation = 2 });
    try t.expectEqual(1, count);
    cx.clearGlobals();
    try t.expectEqual(2, count);
    try t.expectEqual(314, cx.global(u16).*);
}

test "app parity queued window creation retains options and releases cancelled builders" {
    const Empty = @import("../test_context.zig").Empty;
    const Entity = @import("../entity.zig").Entity;
    const Window = @import("../window.zig").Window;
    const Root = struct {
        built: *usize,
        drops: *usize,
        pub fn call(self: *@This(), _: *Window, cx: *App) !Entity(Empty) {
            self.built.* += 1;
            return cx.create(Empty{});
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    var session = try Test.single(a, t.io);
    defer session.deinit();
    const rt = session.state.application.runtime;
    const cx = rt.appContext();
    var built: usize = 0;
    var drops: usize = 0;
    const root = Root{ .built = &built, .drops = &drops };
    var async_app = cx.toAsync();
    defer async_app.deinit();
    var cancelled = try async_app.openWindowTask(.{}, root);
    cancelled.deinit();
    try session.scheduler().run();
    try t.expectEqual(0, built);
    try t.expectEqual(1, drops);
    var config = @import("../platform_types.zig").WindowOptions{
        .app_id = try @import("../shared_string.zig").SharedString.init(a, "app.test"),
    };
    defer config.deinit();
    var queued = try cx.openWindowTask(config, root);
    defer queued.deinit();
    config.deinit();
    try t.expectEqual(0, rt.windows.count());
    try session.scheduler().run();
    const handle = queued.poll(.noop).ready;
    try t.expect(handle.isOpen(cx));
    try t.expectEqual(1, built);
    try t.expectEqual(2, drops);
    try cx.checkEffects();
}

test "app parity direct window updates retain the old root and guard typed reads" {
    const Window = @import("../window.zig").Window;
    const Empty = @import("../test_context.zig").Empty;
    const Root = struct {
        fn new(w: *Window, context: *app.Context(Empty)) !Empty {
            w.activateWindow();
            const display = context.app.activeDisplay() orelse return error.MissingActiveDisplay;
            try t.expectEqual(w.displayId(), display.id());
            return .{};
        }
        fn replace(view: *const Window.Views.AnyView, w: *Window, cx: *App) !void {
            const handle = w.windowHandle().?.downcast(Empty).?;
            try t.expectError(error.WindowBusy, handle.entity(cx));
            try t.expectError(error.TypeMismatch, w.root(u32));
            var original = try w.root(Empty) orelse return error.MissingRoot;
            defer original.deinit();
            const previous = view.entityId();
            try t.expectEqual(previous, original.entityId());
            var next = try w.replaceRoot(cx, Empty, new);
            defer next.deinit();
            try t.expectEqual(previous, view.entityId());
            try t.expect(!next.entityId().eql(previous));
            try t.expectEqual(w.root_view, next.entityId());
            var current = try w.root(Empty) orelse return error.MissingRoot;
            defer current.deinit();
            try t.expectEqual(next.entityId(), current.entityId());
            try t.expectEqual(previous, original.entityId());
            try t.expectEqual(w.displayId(), cx.activeDisplay().?.id());
        }
    };
    var session = try Test.single(a, t.io);
    defer session.deinit();
    const cx = session.state.application.runtime.appContext();
    const handle = try session.addWindow(Root.new);
    try t.expectEqualStrings(@typeName(Empty), handle.erase().rootEntityTypeName());
    try handle.erase().update(cx, Root.replace);
    try cx.checkEffects();
}

test "app parity embedded handle release keeps scheduler access but rejects queued and later windows" {
    const Empty = @import("../test_context.zig").Empty;
    const Window = @import("../window.zig").Window;
    const Root = struct {
        fn launch(_: *App) void {}
        fn forbidden(_: *Window, _: *App) !@import("../entity.zig").Entity(Empty) {
            return error.UnexpectedBuild;
        }
        fn query(_: *const App) void {}
        fn queue(cx: *App) !s.Task(gp.WindowHandle(Empty)) {
            var weak = cx.toAsync();
            defer weak.deinit();
            try t.expectError(error.Borrowed, weak.openWindowTask(.{}, forbidden));
            return cx.openWindowTask(.{}, forbidden);
        }
    };
    var runtime = try s.TestRuntime.init(a, t.io, .{});
    defer runtime.deinit();
    const fg = @import("../executor.zig").ForegroundExecutor.fromLocal(runtime.scheduler().foreground());
    defer fg.deinit();
    var host = try sim.TestPlatform.init(a, fg);
    defer host.deinit();
    var application = try gp.Application.init(a, t.io, host.platform());
    var strong = application.runEmbedded(Root.launch) catch |err| {
        application.deinit();
        return err;
    };
    defer strong.deinit();
    var weak = strong.toAsync();
    defer weak.deinit();
    var queued = try strong.tryUpdate(Root.queue);
    defer queued.deinit();
    strong.deinit();
    try t.expectError(error.Released, weak.tryRead(Root.query));
    try t.expectError(error.Released, weak.openWindowTask(.{}, Root.forbidden));
    try t.expectError(error.Released, weak.textSystem());
    const executor = try weak.foregroundExecutor();
    defer executor.deinit();
    try t.expectEqual(fg.inner.sessionId(), executor.inner.sessionId());
    try t.expect(weak.isTest());
    try t.expectError(error.Released, runtime.scheduler().run());
    try t.expectEqual(error.Released, queued.poll(.noop).failed);
}

test "app parity default global reads update observers even for initialized values" {
    const Item = struct {
        n: usize = 123,
        fn read(self: *const @This(), _: *const App) usize {
            return self.n;
        }
    };
    const Probe = struct {
        count: usize = 0,
        pub fn call(self: *@This(), _: *App) void {
            self.count += 1;
        }
    };
    var session = try Test.single(a, t.io);
    defer session.deinit();
    const cx = session.state.application.runtime.appContext();
    var weak = cx.toAsync();
    defer weak.deinit();
    var probe: Probe = .{};
    var subsc = try cx.observeGlobal(Item, &probe);
    defer subsc.deinit();
    try cx.flush();
    try t.expectEqual(123, try weak.readDefaultGlobal(Item, Item.read));
    try t.expectEqual(123, try weak.readDefaultGlobal(Item, Item.read));
    try t.expectEqual(2, probe.count);
}
