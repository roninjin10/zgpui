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
