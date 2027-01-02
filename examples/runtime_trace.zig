//! Public API trace for tools/runtime. Keep this consumer independent of
//! private modules so a missing dispatch path cannot be hidden by a fixture.
const std = @import("std");
const ui = @import("zgpui");
const App = ui.App;
const Window = ui.Window;

var output: std.Io = undefined;
fn trace(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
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

fn recordImage(label: []const u8, image: ui.RenderImage) void {
    var owned = image;
    defer owned.deinit();
    for (0..owned.frameCount() + 1) |index| {
        const size = owned.size(index);
        const pixel = if (owned.asBytes(index)) |bytes| blk: {
            if (bytes.len != 4) @panic("expected one tightly packed pixel");
            break :blk std.mem.readInt(u32, bytes[0..4], .big);
        } else 0;
        const n, const d = owned.delay(index).numerDenomMs();
        trace("image {s} {d} {d} {d} {d} {d} {d} {d}", .{
            label, index, size.width.value, size.height.value, pixel, owned.frameDuration(index).nanoseconds, n, d,
        });
    }
}

fn images(a: std.mem.Allocator) !void {
    const buffer = [_]u8{ 255, 32, 0, 128, 99 };
    {
        const data = try a.dupe(u8, &buffer);
        errdefer a.free(data);
        recordImage("still", try ui.RenderImage.fromRgba(a, 1, 1, data));
    }
    {
        const data = try a.dupe(u8, &buffer);
        errdefer a.free(data);
        recordImage("legacy", try ui.RenderImage.fromOwnedLegacyFrames(a, &.{
            .{ .width = 0, .height = 1, .bgra = &.{} },
            .{ .width = 1, .height = 1, .bgra = data, .delay = .fromMilliseconds(17) },
            .{ .width = 1, .height = 0, .bgra = &.{} },
        }));
    }
    const gif = "GIF89a\x01\x00\x01\x00\x80\x00\x00\xff\x00\x00\x00\x00\xff" ++
        "\x2c\x00\x00\x00\x00\x02\x00\x01\x00\x00\x02\x02\x44\x01\x00" ++
        "\x21\xf9\x04\x00\x0d\x00\x00\x00" ++
        "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x4c\x01\x00" ++
        "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x54\x01\x00" ++
        "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x80\x00\xff\x00\xff\xff\xff\x02\x02\x44\x01\x00" ++
        "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x4c\x01\x00\x3b";
    recordImage("gif", (try ui.ImageCodec.init(a).decode(gif, null, .{})).?);
    for ([_]u8{ 2, 3 }, [_]u8{ 1, 8 }, [_][]const u8{ "image/x-targa", "image/x-tga" }) |kind, attributes, mime| {
        var data: [18 + 512]u8 = @splat(0);
        data[2] = kind;
        data[13] = 1;
        data[14] = 1;
        data[16] = 16;
        data[17] = attributes;
        for (0..256) |index| {
            const x: u16 = @intCast(index);
            const sample = if (kind == 2) (x & 31) | ((31 - (x & 31)) << 5) | ((x & 31) << 10) | ((x & 1) << 15) else (255 - x) | (x << 8);
            std.mem.writeInt(u16, data[18 + index * 2 ..][0..2], sample, .little);
        }
        var format = (try ui.ImageFormat.fromMimeType(a, mime)).?;
        defer format.deinit();
        var image = (try ui.ImageCodec.init(a).decode(&data, &format, .{})).?;
        defer image.deinit();
        for (std.mem.bytesAsSlice([4]u8, image.asBytes(0).?), 0..) |pixel, x| {
            trace("tga {d} {d} {d}", .{ kind, x, std.mem.readInt(u32, &pixel, .big) });
        }
    }
    // 256 x 2, one 32-bit DIB with the bottom row masked.
    var ico: [62 + 2048 + 64]u8 = @splat(0);
    ico[2] = 1;
    ico[4] = 1;
    ico[7] = 2;
    ico[10] = 1;
    ico[12] = 32;
    std.mem.writeInt(u32, ico[14..18], ico.len - 22, .little);
    ico[18] = 22;
    ico[22] = 40;
    std.mem.writeInt(u32, ico[26..30], 256, .little);
    ico[30] = 4;
    ico[34] = 1;
    ico[36] = 32;
    for (std.mem.bytesAsSlice([4]u8, ico[62..2110]), 0..) |*pixel, i| pixel.* = .{ 1, 2, 3, @truncate(i) };
    @memset(ico[2110..2142], 255);
    var icon = (try ui.ImageCodec.init(a).decode(&ico, null, .{})).?;
    defer icon.deinit();
    for (std.mem.bytesAsSlice([4]u8, icon.asBytes(0).?), 0..) |pixel, i| {
        trace("ico {d} {d}", .{ i, std.mem.readInt(u32, &pixel, .big) });
    }
    const rasters = [_][]const u8{
        "P1\n# comment\r2 1\n01",
        "P2\n2 1\n255\n35\x0b10",
        "P3\n2 1\n255\n35 32 10 1 2 3",
        "P4\n2 1\n\x40",
        "P5\n2 1\n255\n#\n",
        "P6\n2 1\n255\n# \n\x01\x02\x03",
        "P1\n2 1\n0#bad\n1",
        "P2\n1 1\n255\n4x",
        "P3\n1 1\n255\n3 4 5.5",
    };
    for (rasters, 0..) |bytes, index| {
        const decoded = ui.ImageCodec.init(a).decode(bytes, null, .{}) catch |err| switch (err) {
            error.InvalidImageData => {
                trace("pnm {d} invalid", .{index});
                continue;
            },
            else => return err,
        };
        var image = decoded.?;
        defer image.deinit();
        const pixels = image.asBytes(0).?;
        if (pixels.len != 8) @panic("expected two PNM pixels");
        trace("pnm {d} {d}", .{ index, std.mem.readInt(u64, pixels[0..8], .big) });
    }
    for ([_]u32{ 1, 14, 28, 127, 255, 256, 352, 386, 1023, 65535 }) |max| {
        var data: [160]u8 = undefined;
        var stream = std.Io.Writer.fixed(&data);
        try stream.print("P7\nWIDTH 34\nHEIGHT 1\nDEPTH 1\nMAXVAL {d}\nTUPLTYPE GRAYSCALE\nENDHDR\n", .{max});
        for (0..34) |x| {
            const sample = x * max / 32;
            if (max <= 255) try stream.writeByte(@intCast(@min(255, sample))) else try stream.writeInt(u16, @intCast(@min(65535, sample)), .big);
        }
        var image = (try ui.ImageCodec.init(a).decode(stream.buffered(), null, .{})).?;
        defer image.deinit();
        for (std.mem.bytesAsSlice([4]u8, image.asBytes(0).?), 0..) |pixel, x| {
            trace("pam {d} {d} {d}", .{ max, x, std.mem.readInt(u32, &pixel, .big) });
        }
    }
    var frames: [256]ui.ImageFrame = undefined;
    var initialized: usize = 0;
    errdefer for (frames[0..initialized]) |*item| item.deinit();
    for (&frames, 0..) |*item, index| {
        const i: u64 = index;
        const alpha: u8 = @intCast(i);
        const data = try a.dupe(u8, &.{ alpha, 47, 255 - alpha, alpha });
        errdefer a.free(data);
        item.* = try .fromRgba(a, 1, 1, data, .fromNanoseconds(i * i * i * 245_123_457 + 1));
        initialized += 1;
    }
    recordImage("animation", try ui.RenderImage.fromFrames(a, &frames));
}

pub fn main(init: std.process.Init) !void {
    output = init.io;
    try images(init.gpa);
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
    try accessibility(&cx);
    try scrolling(&cx);
    try clippedButton(&cx);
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

const composed = [_][]const u8{
    "alt-s",
    "ß",
    "alt-s a",
    "ß a",
    "ß a b",
    "ctrl-alt-q x",
    "@ x",
};
const composed_inputs = composed ++ [_][]const u8{
    "",              "@",
    "alt-s->ß",
    "alt-s->ß a",
    "alt-s->ß a b",
    "ctrl-alt-q->@", "ctrl-alt-q->@ x",
};
const composed_predicates = [_]?[]const u8{
    null,     "Workspace",    "Editor",          "Pane>!Modal",        "Editor && mode == full",
    "!Modal", "mode != mini", "Pane>mode!=mini", "Pane>(Pane>Editor)",
};

const Summary = [40 * binding_count]u8;
fn summarize(buffer: *Summary, bindings: []const *const ui.KeyBinding) ![]const u8 {
    var out = std.Io.Writer.fixed(buffer);
    for (bindings) |b| {
        const name = b.action.name();
        try out.print("{c}{d}:", .{ name[std.mem.findScalarLast(u8, name, ':').? + 1], b.meta orelse 9 });
        for (b.keystrokes, 0..) |stroke, i| {
            if (i != 0) try out.writeByte(' ');
            const key = stroke.inner;
            if (key.modifiers.control) try out.writeAll("ctrl-");
            if (key.modifiers.alt) try out.writeAll("alt-");
            if (key.modifiers.shift) try out.writeAll("shift-");
            try out.writeAll(key.key);
        }
        try out.writeByte(';');
    }
    return out.buffered();
}

fn shortcuts(allocator: std.mem.Allocator) !void {
    const alpha: ui.Action = .unit("trace::Alpha");
    const actions = [_]ui.Action{ alpha, .unit("trace::Beta"), .unit("trace::Gamma"), .noAction(), .unbind("trace::Alpha") };

    for ([_][]const u8{ "k ß", "k alt-s" }, 0..) |mask, index| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var map = try ui.Keymap.initWithBindings(a, &.{
            try ui.KeyBinding.init(a, "k alt-s->ß x", alpha, null),
            try ui.KeyBinding.init(a, "k alt-s", actions[1], null),
            try ui.KeyBinding.init(a, mask, .noAction(), null),
        });
        defer map.deinit();
        const typed = [_]ui.Keystroke{ try .parse(a, "k"), try .parse(a, "alt-s->ß") };
        for ([_]ui.KeySequencePrecedence{ .deeper_or_later, .deepest_then_latest }) |policy| {
            map.setKeySequencePrecedence(policy);
            const visible = try map.bindingsForActionInContext(a, alpha, &.{});
            for (0..typed.len + 1) |n| {
                const next = try map.possibleNextBindingsForInput(a, typed[0..n], &.{});
                var buf: Summary = undefined;
                trace("suffix {s} {d} {d} {d} [{s}]", .{ @tagName(policy), index, n, visible.len, try summarize(&buf, next) });
            }
        }
    }

    var pick: Chooser = .{};
    for (0..64) |case| {
        const base = case < 32;
        const pool = if (base) &chords else &composed;
        const conditions = if (base) &predicates else &composed_predicates;
        const inputs: []const []const u8 = if (base) &(chords ++ [_][]const u8{ "", "ctrl-k x", "tab" }) else &composed_inputs;
        const contexts = if (base) [_][]const u8{ "Workspace", "Pane", "Editor mode=full", "Terminal", "Editor mode=mini" } else [_][]const u8{ "Workspace mode=mini", "Pane", "Modal", "Pane", "Editor mode=full" };
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var layers: [contexts.len]ui.KeyContext = undefined;
        for (&layers, contexts) |*ctx, source| ctx.* = try .parse(a, source);
        var map = ui.Keymap.init(a);
        defer map.deinit();
        for (0..binding_count) |_| {
            const keys = pool[pick.choose(pool.len)];
            const when = conditions[pick.choose(conditions.len)];
            var binding = try ui.KeyBinding.init(a, keys, actions[pick.choose(actions.len)], when);
            defer binding.deinit(a);
            const source = pick.choose(4);
            if (source != 3) binding.setMeta(@intCast(source));
            try map.addBindings(&.{binding});
        }
        for ([_]ui.KeySequencePrecedence{ .deeper_or_later, .deepest_then_latest }) |policy| {
            map.setKeySequencePrecedence(policy);
            for (0..layers.len + 1) |depth| {
                const stack = layers[0..depth];
                var left: Summary = undefined;
                var right: Summary = undefined;
                const visible = try map.bindingsForActionInContext(a, alpha, stack);
                trace("visible {s} {d} {d} [{s}]", .{ @tagName(policy), case, depth, try summarize(&left, visible) });
                for (inputs) |keys| {
                    var it = std.mem.tokenizeScalar(u8, keys, ' ');
                    var strokes: std.ArrayList(ui.Keystroke) = .empty;
                    while (it.next()) |key| try strokes.append(a, try .parse(a, key));
                    const matches = try map.bindingsForInput(a, strokes.items, stack);
                    const candidates = try map.possibleNextBindingsForInput(a, strokes.items, stack);
                    trace("shortcut {s} {d} {d} [{s}] {d} [{s}] [{s}]", .{ @tagName(policy), case, depth, keys, @intFromBool(matches.pending), try summarize(&left, matches.bindings), try summarize(&right, candidates) });
                }
            }
        }
    }
}

const Controls = struct {
    value: u32 = 0,
    const Cx = ui.Context(Controls);

    fn build(_: *Window, _: *Cx) Controls {
        return .{};
    }

    fn advance(self: *Controls, _: *const ui.ClickEvent, _: *Window, cx: *Cx) void {
        self.value += 1;
        cx.notify();
    }

    fn increment(_: ?*const ui.a11y.ActionData, _: *Window, _: *App) void {}

    pub fn render(self: *Controls, _: *Window, cx: *Cx) !ui.Div(Window) {
        const a = cx.app.allocator;
        var root = (try ui.div(Window, a)).id("panel").role(.application).ariaLabel("Panel").flex().flexCol().sizeFull();
        errdefer root.deinit();
        root = root.child((try ui.div(Window, a)).id("advance").role(.button).ariaLabel("Advance").focusable().tabStop(true)
            .w(ui.px(80)).h(ui.px(30)).onClick(cx.listener(advance)));
        root = root.child((try ui.div(Window, a)).id("count").role(.spin_button).ariaLabel("Count").ariaNumericValue(@floatFromInt(self.value))
            .ariaMinNumericValue(0).onA11yAction(.increment, increment).w(ui.px(120)).h(ui.px(28)));
        return root.child((try ui.div(Window, a)).id("odd").role(.@"switch").ariaLabel("Odd")
            .ariaToggled(if (self.value % 2 == 1) .true else .false).w(ui.px(62)).h(ui.px(24)));
    }

    fn inspect(w: *Window, _: *App) ![4]ui.a11y.NodeId {
        const tree = w.a11y.lastA11yTreeUpdate() orelse return error.NoTree;
        var ids: [4]ui.a11y.NodeId = undefined;
        var count: usize = 0;
        for (tree.nodes) |entry| {
            const node = entry.node;
            const label = node.label orelse continue;
            const role: []const u8 = switch (node.role) {
                .application => "Application",
                .button => "Button",
                .spin_button => "SpinButton",
                .@"switch" => "Switch",
                else => continue,
            };
            if (count >= ids.len) return error.DuplicateControl;
            ids[count] = entry.id;
            count += 1;
            const rect = node.bounds orelse return error.MissingBounds;
            trace("control {s} {s} {d} {d} {d} {d} {d} {d} {d} {d} {d}", .{
                label,                                     role,                                      rect.x0,                                       rect.y0,                      rect.x1,                                                                  rect.y1,
                @intFromBool(node.supportsAction(.click)), @intFromBool(node.supportsAction(.focus)), @intFromBool(node.supportsAction(.increment)), node.numeric_value orelse -1, if (node.toggled) |t| @as(i8, @intFromBool(t == .true)) else @as(i8, -1),
            });
        }
        if (count != ids.len) return error.MissingControl;
        return ids;
    }
};

fn accessibility(cx: *ui.TestAppContext) !void {
    var win = try cx.addWindowView(Controls.build);
    defer win.deinit();
    try win.cx.simulateAccessibilityActivation();
    var original: ?[4]ui.a11y.NodeId = null;
    for (0..8) |step| {
        try win.cx.simulateResize(.init(ui.px(320 + @as(f32, @floatFromInt(step))), ui.px(240)));
        try win.cx.simulateScaleFactorChange(if (step % 2 == 0) 1 else 2);
        try win.cx.runUntilParkedWithFrame();
        if (step != 0) {
            try win.cx.simulateClick(.init(ui.px(17), ui.px(11)), .{});
            try win.cx.runUntilParkedWithFrame();
        }
        const ids = try win.cx.update(Controls.inspect);
        if (original) |first| {
            if (!std.mem.eql(ui.a11y.NodeId, &ids, &first)) return error.UnstableControl;
        } else original = ids;
    }
    trace("controls close {d}", .{@intFromBool(try win.cx.simulateClose())});
    try cx.runUntilParked();
}

const Scroller = struct {
    handle: ui.ScrollHandle,
    count: u32 = 0,
    const Cx = ui.Context(Scroller);

    fn build(_: *Window, cx: *Cx) !Scroller {
        return .{ .handle = try .init(cx.app.allocator) };
    }

    pub fn deinit(self: *Scroller) void {
        self.handle.deinit();
    }

    fn moved(self: *Scroller, _: *const ui.ScrollEvent, _: *Window, cx: *Cx) void {
        self.count += 1;
        trace("scroll child {d} {d}", .{ self.count, self.handle.offset().y.value });
        if (self.count == 2) cx.app.stopPropagation();
    }

    fn parent(_: *const ui.ScrollEvent, _: *Window, _: *App) void {
        trace("scroll parent", .{});
    }

    pub fn render(self: *Scroller, _: *Window, cx: *Cx) !ui.Div(Window) {
        const a = cx.app.allocator;
        var root = (try ui.div(Window, a)).sizeFull().onScroll(parent);
        errdefer root.deinit();
        var child = (try ui.div(Window, a)).id("scroll").size(ui.px(80)).overflowYScroll()
            .trackScroll(self.handle).onScroll(cx.listener(moved));
        errdefer child.deinit();
        return root.child(child.child((try ui.div(Window, a)).w(ui.px(80)).h(ui.px(200))));
    }
};

fn scrolling(cx: *ui.TestAppContext) !void {
    var win = try cx.addWindowView(Scroller.build);
    defer win.deinit();
    try win.cx.simulateResize(.init(ui.px(320), ui.px(240)));
    try win.cx.runUntilParkedWithFrame();
    for ([_]f32{ -10, -20, -200, -20, 15 }) |dy| {
        try win.cx.simulateScroll(.init(ui.px(20), ui.px(20)), .init(ui.px(0), ui.px(dy)));
        try win.cx.runUntilParkedWithFrame();
    }
    trace("scroll close {d}", .{@intFromBool(try win.cx.simulateClose())});
    try cx.runUntilParked();
}

const ClippedButton = struct {
    const Cx = ui.Context(ClippedButton);

    fn build(_: *Window, _: *Cx) ClippedButton {
        return .{};
    }

    fn down(event: *const ui.MouseDownEvent, _: *Window, _: *App) void {
        trace("clip down {d}", .{event.position.x.value});
    }

    fn downOut(event: *const ui.MouseDownEvent, _: *Window, _: *App) void {
        trace("clip down-out {d}", .{event.position.x.value});
    }

    fn upOut(event: *const ui.MouseUpEvent, _: *Window, _: *App) void {
        trace("clip up-out {d}", .{event.position.x.value});
    }

    fn activate(event: *const ui.ClickEvent, _: *Window, app: *App) void {
        if (event.* != .keyboard) return;
        trace("activate click {s}", .{@tagName(event.keyboard.button)});
        if (event.keyboard.button == .enter) app.stopPropagation();
    }

    fn childUp(event: *const ui.KeyUpEvent, _: *Window, _: *App) void {
        trace("activate child {s}", .{event.keystroke.key});
    }

    fn parentUp(event: *const ui.KeyUpEvent, _: *Window, _: *App) void {
        trace("activate parent {s}", .{event.keystroke.key});
    }

    pub fn render(_: *ClippedButton, _: *Window, cx: *Cx) !ui.Div(Window) {
        const a = cx.app.allocator;
        var root = (try ui.div(Window, a)).w(ui.px(50)).h(ui.px(40)).overflowHidden().onKeyUp(parentUp);
        errdefer root.deinit();
        return root.child((try ui.div(Window, a)).id("button").focusable().w(ui.px(100)).h(ui.px(40))
            .onMouseDown(.left, down).onMouseDownOut(downOut).onMouseUpOut(.left, upOut).onClick(activate).onKeyUp(childUp));
    }
};

fn clippedButton(cx: *ui.TestAppContext) !void {
    var win = try cx.addWindowView(ClippedButton.build);
    defer win.deinit();
    try win.cx.simulateResize(.init(ui.px(320), ui.px(240)));
    try win.cx.runUntilParkedWithFrame();
    for ([_]f32{ 125, 75, 25 }) |x| {
        try win.cx.simulateClick(.init(ui.px(x), ui.px(10)), .{});
        try win.cx.runUntilParkedWithFrame();
    }
    for ([_][]const u8{ "enter", "space" }) |key| {
        try win.cx.simulateEvent(ui.KeyDownEvent{ .keystroke = .{ .key = key } });
        try win.cx.simulateEvent(ui.KeyUpEvent{ .keystroke = .{ .key = key } });
    }
    trace("clip close {d}", .{@intFromBool(try win.cx.simulateClose())});
    try cx.runUntilParked();
}
