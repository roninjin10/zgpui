//! Public API trace for tools/runtime. Keep this consumer independent of
//! private modules so a missing dispatch path cannot be hidden by a fixture.
const std = @import("std");
const ui = @import("zgpui");
const App = ui.App;
const Window = ui.Window;

var output: std.Io = undefined;
fn trace(comptime fmt: []const u8, args: anytype) void {
    var buf: [320]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch @panic("trace overflow");
    std.Io.File.stdout().writeStreamingAll(output, line) catch @panic("trace write failed");
}

const Counter = struct {
    value: u32 = 0,
    const E = ui.Entity(Counter);

    fn create(cx: *App) !E {
        return cx.create(Counter{});
    }

    fn increment(self: *Counter, cx: *ui.Context(Counter)) !void {
        self.value += 1;
        cx.notify();
        try cx.emit(self.value);
        cx.notify();
    }

    fn observe(value: *const E, cx: *App) void {
        trace("notify {d}", .{value.read(cx).value});
    }

    fn event(value: *const E, number: *const u32, cx: *App) void {
        trace("event {d} {d}", .{ number.*, value.read(cx).value });
    }

    fn release(value: *Counter, _: *App) void {
        trace("release {d}", .{value.value});
    }

    fn deferred(_: *App) void {
        trace("deferred", .{});
    }

    const Install = struct {
        value: *const E,

        pub fn call(self: Install, cx: *App) !ui.Subscription {
            var changes = try cx.observe(self.value, observe);
            changes.detach();
            var on_drop = try cx.observeRelease(self.value, release);
            on_drop.detach();
            return cx.subscribe(self.value, u32, event);
        }
    };

    const Batch = struct {
        value: *const E,
        n: u32,
        pub fn call(self: Batch, cx: *App) !void {
            trace("begin {d}", .{self.n});
            for (0..self.n) |_| try self.value.update(cx, increment);
            try cx.deferCallback(deferred);
            trace("end {d}", .{self.value.read(cx).value});
        }
    };
};

fn input(event: *const ui.KeystrokeEvent, _: *Window, _: *App) void {
    trace("key {s}", .{event.keystroke.key_char orelse event.keystroke.key});
}

fn subscribe(cx: *App) !ui.Subscription {
    return cx.observeKeystrokes(input);
}

fn snapshot(w: *Window, _: *App) void {
    const pos = w.mousePosition();
    const viewport = w.viewportSize();
    trace("window {d} {d} {d} {d} {d} {d} {d}", .{
        viewport.width.value,              viewport.height.value, w.scaleFactor(),
        pos.x.value,                       pos.y.value,           @intFromBool(w.lastInputWasKeyboard()),
        @intFromBool(w.isWindowHovered()),
    });
}

fn tick(_: *App) void {}

pub fn main(init: std.process.Init) !void {
    output = init.io;
    try shortcuts(init.gpa);
    var cx = try ui.TestAppContext.single(init.gpa, init.io);
    defer cx.deinit();
    {
        var value = try cx.update(Counter.create);
        defer value.deinit();
        {
            var events = try cx.update(Counter.Install{ .value = &value });
            defer events.deinit();
            for (0..128) |i| {
                const n: u32 = @intCast((i * 17 + 13) % 9);
                try cx.update(Counter.Batch{ .value = &value, .n = n });
            }
        }
        try cx.update(Counter.Batch{ .value = &value, .n = 2 });
    }
    try cx.update(tick);
    var visual = try cx.addEmptyWindow();
    defer visual.deinit();
    var listener = try cx.update(subscribe);
    defer listener.deinit();
    for (0..12) |i| {
        const n: f32 = @floatFromInt(i);
        try visual.simulateResize(.init(ui.px(300 + 31 * n), ui.px(240 + 17 * n)));
        try visual.simulateScaleFactorChange(if (i % 2 == 0) 1 else 2);
        try visual.simulateMouseMove(.init(ui.px(n + 10), ui.px(n + 15)), null, .{});
        try visual.update(snapshot);
        try visual.simulateInput("A -é界🌍");
        try visual.simulateKeystrokes("  left\t  right   shift-tab  ");
        try visual.update(snapshot);
        try visual.simulateClick(.init(ui.px(13), ui.px(27)), .{});
        try visual.runUntilParkedWithFrame();
        try visual.update(snapshot);
    }
    trace("close {d}", .{@intFromBool(try visual.simulateClose())});
    try cx.runUntilParked();
}

const Chooser = struct {
    state: u32 = 0x76543210,

    fn choose(self: *Chooser, count: usize) usize {
        self.state = self.state *% 1664525 +% 1013904223;
        return (self.state >> 8) % count;
    }
};

const chords = [_][]const u8{
    "ctrl-k", "ctrl-k ctrl-c", "ctrl-k ctrl-x", "ctrl-k ctrl-c x",
    "x",      "x x",           "shift-tab",
};
const predicates = [_]?[]const u8{
    null,                     "Workspace", "Editor",       "Pane > Editor",
    "Editor && mode == full", "!Terminal", "mode != mini", "Workspace > Pane > Editor",
    "Pane || Terminal",
};
const binding_count = 36;

fn summarize(buffer: *[3 * binding_count]u8, bindings: []const *const ui.KeyBinding) []const u8 {
    for (bindings, 0..) |b, i| {
        const name = b.action.name();
        buffer[i * 3] = name[std.mem.findScalarLast(u8, name, ':').? + 1];
        buffer[i * 3 + 1] = '0' + @as(u8, @intCast(b.meta orelse 9));
        buffer[i * 3 + 2] = '0' + @as(u8, @intCast(b.keystrokes.len));
    }
    return buffer[0 .. bindings.len * 3];
}

fn shortcuts(allocator: std.mem.Allocator) !void {
    const alpha: ui.Action = .unit("trace::Alpha");
    const actions = [_]ui.Action{ alpha, .unit("trace::Beta"), .unit("trace::Gamma"), .noAction(), .unbind("trace::Alpha") };
    const contexts = [_][]const u8{ "Workspace", "Pane", "Editor mode=full", "Terminal", "Editor mode=mini" };
    var pick: Chooser = .{};
    for (0..32) |case| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var layers: [contexts.len]ui.KeyContext = undefined;
        for (&layers, contexts) |*ctx, source| ctx.* = try .parse(a, source);
        var map = ui.Keymap.init(a);
        defer map.deinit();
        for (0..binding_count) |_| {
            const keys = chords[pick.choose(chords.len)];
            const when = predicates[pick.choose(predicates.len)];
            var binding = try ui.KeyBinding.init(a, keys, actions[pick.choose(actions.len)], when);
            defer binding.deinit(a);
            const source = pick.choose(4);
            if (source != 3) binding.setMeta(@intCast(source));
            try map.addBindings(&.{binding});
        }
        for (0..layers.len + 1) |depth| {
            const stack = layers[0..depth];
            var left: [3 * binding_count]u8 = undefined;
            var right: [3 * binding_count]u8 = undefined;
            const visible = try map.bindingsForActionInContext(a, alpha, stack);
            trace("visible {d} {d} [{s}]", .{ case, depth, summarize(&left, visible) });
            for (chords ++ [_][]const u8{ "", "ctrl-k x", "tab" }) |keys| {
                var it = std.mem.tokenizeScalar(u8, keys, ' ');
                var strokes: std.ArrayList(ui.Keystroke) = .empty;
                while (it.next()) |key| try strokes.append(a, try .parse(a, key));
                const matches = try map.bindingsForInput(a, strokes.items, stack);
                const candidates = try map.possibleNextBindingsForInput(a, strokes.items, stack);
                trace("shortcut {d} {d} [{s}] {d} [{s}] [{s}]", .{ case, depth, keys, @intFromBool(matches.pending), summarize(&left, matches.bindings), summarize(&right, candidates) });
            }
        }
    }
}
