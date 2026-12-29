//! Hosted regressions for GPUI's release_dropped_focus_handles effect pass.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const App = @import("../app.zig").App;
const f = @import("../focus.zig");
const Test = @import("../test_context.zig").TestAppContext;
const Handle = @import("../application.zig").AnyWindowHandle;
const Window = @import("../window.zig").Window;
const KeyContext = @import("../keymap.zig").KeyContext;

fn open(s: *const Test) !Handle {
    var visual = try s.addEmptyWindow();
    defer visual.deinit();
    return visual.windowHandle();
}

fn window(cx: *App, handle: Handle) !*Window {
    return (try handle.resolve(cx)).window;
}

// window.rs::test_dropped_focus_handle_blurs_only_its_windows.
test "focus cleanup blurs only windows sharing the final drops in an outer update" {
    var s = try Test.single(a, t.io);
    defer s.deinit();
    const cx = s.state.application.runtime.appContext();
    var windows: [5]*Window = undefined;
    for (&windows) |*w| w.* = try window(cx, try open(&s));
    var first = try cx.focusHandle();
    var retained = first.clone();
    var weak = first.downgrade();
    defer weak.deinit();
    var second = try cx.focusHandle();
    var survivor = try cx.focusHandle();
    defer survivor.deinit();
    try windows[0].focus(&first, cx);
    try windows[1].focus(&first, cx);
    try windows[2].focus(&second, cx);
    try windows[3].focus(&survivor, cx);
    var before: [5]f.FocusGeneration = undefined;
    for (windows, &before) |w, *g| g.* = w.focusGeneration();

    first.deinit();
    try cx.flush();
    try t.expectEqual(retained.id, windows[0].focusedId().?);
    const stale = retained.id;
    {
        cx.startUpdate();
        defer cx.finishUpdate();
        for (0..1000) |_| {
            var temporary = try cx.focusHandle();
            temporary.deinit();
        }
        retained.deinit();
        second.deinit();
        try cx.flush();
        try t.expectEqual(stale, windows[1].focusedId().?);
        try t.expect(weak.upgrade() == null);
        try t.expect(!cx.focus_registry.isRetired(stale));
    }
    try cx.checkEffects();
    for (windows, before, 0..) |w, g, index| {
        if (index == 3) {
            try t.expectEqual(survivor.id, w.focusedId().?);
        } else {
            try t.expect(w.focusedId() == null);
        }
        try t.expectEqual(@backingInt(g) + @as(u64, @intFromBool(index < 3)), @backingInt(w.focusGeneration()));
    }
    try t.expect(cx.focus_registry.isRetired(stale));
    const remaining = try cx.focus_registry.reclaimDropped();
    defer a.free(remaining);
    try t.expectEqual(0, remaining.len);
}

test "focus cleanup runs after entity destruction and before each successive effect" {
    const Owner = struct {
        handle: f.FocusHandle,
        pub fn deinit(self: *@This()) void {
            self.handle.deinit();
        }
    };
    const Probe = struct {
        first: *Window,
        second: *Window,
        drop: f.FocusHandle,
        calls: usize = 0,
        pub fn call(self: *@This(), _: *App) !void {
            self.calls += 1;
            try t.expect(self.first.focusedId() == null);
            if (self.calls == 1) {
                try t.expectEqual(self.drop.id, self.second.focusedId().?);
                self.drop.deinit();
            } else {
                try t.expect(self.second.focusedId() == null);
            }
        }
    };
    var s = try Test.single(a, t.io);
    defer s.deinit();
    const cx = s.state.application.runtime.appContext();
    var probe = Probe{
        .first = try window(cx, try open(&s)),
        .second = try window(cx, try open(&s)),
        .drop = try cx.focusHandle(),
    };
    const handle = try cx.focusHandle();
    try probe.first.focus(&handle, cx);
    try probe.second.focus(&probe.drop, cx);
    var owner = try cx.create(Owner{ .handle = handle });
    try cx.deferCallback(&probe);
    try cx.deferCallback(&probe);
    owner.deinit();
    try cx.flush();
    try t.expectEqual(2, probe.calls);
}

test "focus cleanup returns keyboard dispatch to the root before repaint" {
    var s = try Test.single(a, t.io);
    defer s.deinit();
    const cx = s.state.application.runtime.appContext();
    const w = try window(cx, try open(&s));
    var held = try cx.focusHandle();
    const id = held.id;
    const tree = &w.rendered_frame.dispatch_tree;
    var root_ctx = try KeyContext.parse(a, "Root");
    defer root_ctx.deinit(a);
    var child_ctx = try KeyContext.parse(a, "Editor");
    defer child_ctx.deinit(a);
    const root = try tree.pushNode();
    try tree.setKeyContext(root_ctx);
    _ = try tree.pushNode();
    try tree.setKeyContext(child_ctx);
    try tree.setFocusId(id);
    tree.popNode();
    tree.popNode();
    try tree.publish(root);
    try w.focus(&held, cx);

    const before = try w.keyboard.contextStack(a);
    defer @TypeOf(w.keyboard).freeContextStack(a, before);
    try t.expect(before.len == 2 and before[1].contains("Editor"));
    held.deinit();
    try cx.flush();
    try t.expect(tree.focusableNodeId(id) != null);
    const after = try w.keyboard.contextStack(a);
    defer @TypeOf(w.keyboard).freeContextStack(a, after);
    try t.expect(after.len == 1 and after[0].contains("Root"));
}

test "focus cleanup safely handles closing hosts, slot reuse and final drops from blur" {
    const Probe = struct {
        cx: *App,
        current: Handle,
        close_other: Handle,
        refocus: Handle,
        extra: f.FocusHandle,
        replacement: ?f.FocusHandle = null,
        calls: usize = 0,

        fn onBlur(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            self.run() catch |err| self.cx.recordEffectError(err);
        }
        fn run(self: *@This()) !void {
            try self.current.close(self.cx);
            try self.close_other.close(self.cx);
            self.replacement = try self.cx.focusHandle();
            try (try window(self.cx, self.refocus)).focus(&self.replacement.?, self.cx);
            self.extra.deinit();
        }
    };
    var s = try Test.single(a, t.io);
    defer s.deinit();
    const cx = s.state.application.runtime.appContext();
    var probe = Probe{
        .cx = cx,
        .current = try open(&s),
        .close_other = try open(&s),
        .refocus = try open(&s),
        .extra = try cx.focusHandle(),
    };
    defer if (probe.replacement) |*h| h.deinit();
    const fourth = try window(cx, try open(&s));
    const fifth = try window(cx, try open(&s));
    var dropped = try cx.focusHandle();
    const old = dropped.id;
    for ([_]Handle{ probe.current, probe.close_other, probe.refocus }) |handle| {
        try (try window(cx, handle)).focus(&dropped, cx);
    }
    try fourth.focus(&dropped, cx);
    try fifth.focus(&probe.extra, cx);
    (try window(cx, probe.current)).focus_state.hooks = .{ .context = &probe, .refresh = Probe.onBlur };

    dropped.deinit();
    try cx.flush();
    try t.expectEqual(1, probe.calls);
    try t.expect(!probe.current.isOpen(cx) and !probe.close_other.isOpen(cx));
    const new = probe.replacement.?.id;
    try t.expect(old != new);
    try t.expectEqual(@as(u32, @truncate(@backingInt(old))), @as(u32, @truncate(@backingInt(new))));
    try t.expectEqual(new, (try window(cx, probe.refocus)).focusedId().?);
    try t.expect(fourth.focusedId() == null and fifth.focusedId() == null);
}

test "focus cleanup defers busy hosts until leave and respects refocus or close" {
    var s = try Test.single(a, t.io);
    defer s.deinit();
    const cx = s.state.application.runtime.appContext();
    var survivor = try cx.focusHandle();
    defer survivor.deinit();
    for (0..3) |mode| {
        const handle = try open(&s);
        const host = try handle.resolve(cx);
        var h = try cx.focusHandle();
        try host.window.focus(&h, cx);
        host.busy = true;
        const old = h.id;
        h.deinit();
        try cx.flush();
        try t.expectEqual(old, host.window.focusedId().?);
        if (mode == 1) try host.window.focus(&survivor, cx);
        if (mode == 2) try handle.close(cx);
        host.leave();
        try cx.checkEffects();
        switch (mode) {
            0 => try t.expect(host.window.focusedId() == null),
            1 => try t.expectEqual(survivor.id, host.window.focusedId().?),
            else => try t.expect(!handle.isOpen(cx)),
        }
    }
}

test "focus cleanup recovers pending slots from a failed ID snapshot without allocating" {
    var failing = std.testing.FailingAllocator.init(a, .{});
    var s = try Test.single(failing.allocator(), t.io);
    defer s.deinit();
    const cx = s.state.application.runtime.appContext();
    const w = try window(cx, try open(&s));
    var held = try cx.focusHandle();
    try w.focus(&held, cx);
    const old = held.id;
    held.deinit();
    failing.fail_index = failing.alloc_index;
    defer failing.fail_index = std.math.maxInt(usize);
    try t.expectError(error.OutOfMemory, cx.focus_registry.reclaimDropped());
    try t.expect(!cx.focus_registry.isRetired(old));
    try cx.flush();
    try t.expect(cx.focus_registry.isRetired(old));
    try t.expect(w.focusedId() == null);
    var replacement = try cx.focusHandle();
    defer replacement.deinit();
    try t.expect(replacement.id != old);
    try t.expectEqual(failing.fail_index, failing.alloc_index);
}

test "focus cleanup cancels a pending chord and its old timer after final release on a worker" {
    const actions = @import("../action.zig");
    const keys = @import("../keystroke.zig");
    const Binding = @import("../keymap.zig").KeyBinding;
    const Worker = struct {
        fn release(owner: f.FocusHandle) void {
            var held = owner;
            held.deinit();
        }
    };
    var s = try Test.single(a, t.io);
    defer s.deinit();
    const cx = s.state.application.runtime.appContext();
    var single = try Binding.init(a, "ctrl-k", actions.Action.unit("focus::First"), null);
    defer single.deinit(a);
    var chord = try Binding.init(a, "ctrl-k ctrl-s", actions.Action.unit("focus::Chord"), null);
    defer chord.deinit(a);
    try cx.bindKeys(&.{ single, chord });
    const handle = try open(&s);
    const w = try window(cx, handle);
    var native = s.platform().expectWindow(handle.id);
    defer native.deinit();
    var stroke = try keys.Keystroke.parse(a, "ctrl-k");
    defer stroke.deinit(a);
    const held = try cx.focusHandle();
    try w.focus(&held, cx);
    try t.expect(native.simulateInput(.{ .key_down = .{ .keystroke = stroke } }));
    const token = w.keyboard.timerTicket().?.token;
    try t.expect(w.hasPendingKeystrokes());

    if (@import("builtin").single_threaded) {
        Worker.release(held);
    } else {
        const thread = try std.Thread.spawn(.{}, Worker.release, .{held});
        thread.join();
    }
    try cx.flush();
    try t.expect(w.focusedId() == null);
    try t.expect(!w.hasPendingKeystrokes());
    try t.expect(w.keyboard.timerTicket() == null);
    try t.expect(!try w.keyboard.timerFired(token));
    try s.scheduler().advanceClock(.fromMilliseconds(1001));
    try cx.checkEffects();
}
