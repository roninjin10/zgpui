//! Exercise erased elements through Zafi, accessibility, real pointer dispatch,
//! per-element state, and the shared tooltip scheduler.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const g = @import("../geometry.zig");
const f = @import("../font.zig");
const api = @import("../text.zig");
const lay = @import("../layout.zig");
const key = @import("../key_dispatch.zig");
const elem = @import("../element.zig");
const accessible = @import("../a11y.zig");
const App = @import("../app.zig").App;
const style = @import("../style.zig");
const sys = @import("../text_system.zig");
const ptr = @import("../window_pointer.zig");
const div = @import("../div.zig");
const inputs = @import("../interactive.zig");
const Pixels = g.Pixels;
const Bounds = g.Bounds(Pixels);
const Point = g.Point(Pixels);
const px = g.px;
const eq = t.expectEqual;
const expect = t.expect;
const viewport = g.size(px(200), px(150));

fn pos(x: f32, y: f32) Point {
    return g.point(px(x), px(y));
}

const Clock = struct {
    ns: u64 = 0,
    refreshes: usize = 0,
    fn read(raw: ?*anyopaque) u64 {
        const self: *Clock = @ptrCast(@alignCast(raw.?));
        return self.ns;
    }
    fn refresh(raw: ?*anyopaque) void {
        const self: *Clock = @ptrCast(@alignCast(raw.?));
        self.refreshes += 1;
    }
};

const W = struct {
    pub const LayoutId = lay.LayoutId;
    pub const AvailableSpace = lay.AvailableSpace;
    pub const A11y = accessible;
    engine: lay.LayoutEngine(void) = .init(a),
    element_id_stack: elem.ElementIdStack = .init(a),
    element_states: elem.ElementStates = .init(a),
    a11y: accessible.A11y,
    dispatch: key.DispatchTree,
    text_system: sys.WindowTextSystem,
    pointer: ptr.WindowPointer,
    interactions: div.InteractionContext(W) = .init(a),
    inherited: style.TextStyle = .{ .font_size = .from(px(10)), .line_height = .from(px(16)) },
    layer: bool = false,
    foreground: usize = 0,
    background: usize = 0,

    fn init(cx: *App, shared: *sys.TextSystem, clock: *Clock) !W {
        return .{
            .a11y = try .init(a, t.io, .{}),
            .dispatch = .init(a, &cx.keymap, &cx.actions),
            .text_system = .init(a, shared),
            .pointer = .init(a, viewport, .{ .context = clock, .now_ns = Clock.read, .refresh = Clock.refresh, .initial_position = pos(1, 1) }),
        };
    }
    fn deinit(self: *W) void {
        self.pointer.deinit();
        self.element_states.deinit();
        self.interactions.deinit();
        self.element_id_stack.deinit();
        self.dispatch.deinit();
        self.a11y.deinit();
        self.engine.deinit();
        self.text_system.deinit();
    }
    pub fn currentView(_: *W) accessible.EntityId {
        return .fromU64(1);
    }
    pub fn pushDispatchNode(self: *W, _: lay.LayoutId) !key.DispatchNodeId {
        return self.dispatch.pushNode();
    }
    pub fn popDispatchNode(self: *W) void {
        self.dispatch.popNode();
    }
    pub fn setActiveDispatchNode(self: *W, id: key.DispatchNodeId) !void {
        try self.dispatch.setActiveNode(id);
    }
    pub fn scaleFactor(_: *W) f32 {
        return 2;
    }
    pub fn remSize(_: *W) Pixels {
        return px(16);
    }
    pub fn textSystem(self: *W) *sys.WindowTextSystem {
        return &self.text_system;
    }
    pub fn textStyle(self: *W) style.TextStyle {
        return self.inherited;
    }
    pub fn pixelSnap(self: *W, size: Pixels) Pixels {
        return px(lay.roundToDevicePixel(size.value, self.scaleFactor()) / self.scaleFactor());
    }
    pub fn requestKeyedMeasure(self: *W, s: style.Style, k: anytype, reuse: anytype, measure: anytype) !LayoutId {
        return self.engine.requestKeyedMeasure(self.element_id_stack.hash().value, .fromStyle(&s), self.remSize(), self.scaleFactor(), k, reuse, measure);
    }
    pub fn computeLayout(self: *W, id: lay.LayoutId, space: lay.Constraints, _: *App) !void {
        try self.engine.computeLayout(id, space, self.scaleFactor(), {});
    }
    pub fn layoutBounds(self: *W, id: lay.LayoutId) !Bounds {
        return self.engine.layoutBounds(id, self.scaleFactor());
    }
    pub fn beginTextLayer(self: *W) !void {
        try expect(!self.layer);
        self.layer = true;
    }
    pub fn endTextLayer(self: *W) void {
        self.layer = false;
    }
    pub fn glyphPaintState(_: *W) u8 {
        return 0;
    }
    pub fn prepareGlyphRun(_: *W, _: *u8, _: f.FontId, _: Pixels, color: f.Hsla) !f.Hsla {
        return color;
    }
    pub fn paintGlyphWithState(self: *W, _: *const f.Hsla, _: Point, _: f.GlyphId) !void {
        self.foreground += 1;
    }
    pub fn paintEmojiWithState(self: *W, _: *const u8, _: Point, _: f.FontId, _: f.GlyphId, _: Pixels) !void {
        self.foreground += 1;
    }
    pub fn paintUnderline(_: *W, _: Point, _: Pixels, _: f.UnderlineStyle) !void {}
    pub fn paintStrikethrough(_: *W, _: Point, _: Pixels, _: f.StrikethroughStyle) !void {}
    pub fn paintTextBackground(self: *W, _: Bounds, _: f.Hsla) !void {
        self.background += 1;
    }

    fn frame(self: *W, cx: *App, item: anytype, width: f32) !?accessible.TreeUpdate {
        var arena = try elem.ElementArena.init(a, 8192);
        defer arena.deinit();
        var scope = elem.ElementArenaScope.enter(&arena);
        defer scope.deinit();
        var root = try elem.intoAnyElement(W, item);
        defer root.deinit();
        self.dispatch.deactivate();
        self.pointer.beginFrame();
        try self.element_states.beginFrame();
        try self.a11y.startFrame(viewport, self.scaleFactor());
        _ = try root.layoutAsRoot(.{ .width = .fromPixels(px(width)), .height = .max_content }, self, cx);
        _ = try root.prepaint(self, cx);
        self.pointer.prepaintOverlay();
        try self.pointer.finishPrepaint();
        try root.paint(self, cx);
        self.pointer.paintOverlay();
        try self.pointer.finishFrame();
        try self.element_states.endFrame();
        self.text_system.finishFrame();
        self.engine.clear();
        return self.a11y.finishFrame(.{});
    }
    fn event(self: *W, input: inputs.PlatformInput) !void {
        _ = try self.pointer.dispatchEvent(&input);
        try self.interactions.checkCallbacks();
    }
    fn down(self: *W, position: Point, button: inputs.MouseButton) !void {
        try self.event(.{ .mouse_down = .{ .position = position, .button = button, .click_count = 1 } });
    }
    fn up(self: *W, position: Point, button: inputs.MouseButton) !void {
        try self.event(.{ .mouse_up = .{ .position = position, .button = button, .click_count = 1 } });
    }
    fn move(self: *W, position: Point) !void {
        try self.event(.{ .mouse_move = .{ .position = position } });
    }
};

const Links = struct {
    clicks: [16]usize = undefined,
    click_count: usize = 0,
    hovers: [16]?usize = undefined,
    hover_count: usize = 0,
    tip_index: ?usize = null,
    tip_releases: usize = 0,

    const Click = struct {
        links: *Links,
        pub fn call(self: *@This(), index: usize, _: *W, _: *App) void {
            const data = self.links;
            data.clicks[data.click_count] = index;
            data.click_count += 1;
        }
    };
    const Hover = struct {
        links: *Links,
        pub fn call(self: *@This(), index: ?usize, _: inputs.MouseMoveEvent, _: *W, _: *App) !void {
            const data = self.links;
            data.hovers[data.hover_count] = index;
            data.hover_count += 1;
        }
    };
    const Tooltip = struct {
        links: *Links,
        fn visible(_: ?*anyopaque, _: Bounds, _: *ptr.WindowPointer) bool {
            return true;
        }
        fn release(raw: ?*anyopaque) void {
            const data: *Links = @ptrCast(@alignCast(raw.?));
            data.tip_releases += 1;
        }
        pub fn call(self: *@This(), index: usize, _: *W, _: *App) ?ptr.AnyTooltip {
            self.links.tip_index = index;
            return .{ .context = self.links, .mouse_position = .{}, .size = g.size(px(30), px(10)), .check_visible_and_update = visible, .release = release };
        }
    };

    fn draw(self: *Links, w: *W, cx: *App, with_tooltip: bool) !void {
        const item = api.InteractiveText(W).init("links", try api.StyledText.init(a, "abcdef\nghi"));
        var linked = try item.onClick(&.{ .{ .start = 1, .end = 9 }, .{ .start = 2, .end = 4 } }, Click{ .links = self });
        linked = try linked.onHover(Hover{ .links = self });
        if (with_tooltip) linked = try linked.tooltip(Tooltip{ .links = self });
        if (try w.frame(cx, linked, 18)) |result| {
            var update = result;
            defer update.deinit();
            if (update.get(elem.ElementId.from("links").hash())) |label| try t.expectEqualStrings("abcdef\nghi", label.value.?);
        }
    }
};

test "text: erased plain strings and accessible identities share layout and paint passes" {
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    var backend: sys.NoopTextSystem = .{};
    var shared = try sys.TextSystem.init(a, t.io, .init(&backend));
    defer shared.deinit();
    var clock: Clock = .{};
    var window = try W.init(&cx, &shared, &clock);
    defer window.deinit();
    var callbacks = window.a11y.callbacks(null).?;
    defer callbacks.deinit();
    var initial = try callbacks.activation();
    initial.deinit();
    const id = elem.ElementId.from("greeting");
    var first = (try window.frame(&cx, api.Text.init(id, "Hello"), 100)).?;
    defer first.deinit();
    const label = first.get(id.hash()).?;
    try eq(accessible.Role.label, label.role);
    try t.expectEqualStrings("Hello", label.value.?);
    try eq(@as(f64, 200), label.bounds.?.x1);
    var changed = (try window.frame(&cx, api.Text.init(id, "Goodbye"), 100)).?;
    defer changed.deinit();
    try t.expectEqualStrings("Goodbye", changed.get(id.hash()).?.value.?);
    var plain = (try window.frame(&cx, "plain", 100)).?;
    defer plain.deinit();
    try expect(plain.get(id.hash()) == null);
    const SharedString = @import("../shared_string.zig").SharedString;
    var dynamic = (try window.frame(&cx, try SharedString.init(a, "A longer retained string that requires storage"), 400)).?;
    dynamic.deinit();
    const Cow = @import("../arc_cow.zig").ArcCowStr;
    var owned = (try window.frame(&cx, try Cow.init(a, "owned"), 100)).?;
    owned.deinit();
    try expect(window.foreground >= 22);
    var links: Links = .{};
    try links.draw(&window, &cx, false);
}

test "text: clicks across soft and hard breaks, re-render, overlaps and capture cancellation" {
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    var backend: sys.NoopTextSystem = .{};
    var shared = try sys.TextSystem.init(a, t.io, .init(&backend));
    defer shared.deinit();
    var clock: Clock = .{};
    var window = try W.init(&cx, &shared, &clock);
    defer window.deinit();
    var links: Links = .{};
    try links.draw(&window, &cx, false);
    try window.move(pos(7, 1));
    try window.down(pos(7, 1), .left);
    try links.draw(&window, &cx, false);
    try eq(style.CursorStyle.pointing_hand, window.pointer.cursorStyle().?);
    try window.up(pos(7, 33), .left);
    try eq(@as(usize, 1), links.click_count);
    try eq(@as(usize, 0), links.clicks[0]);
    try window.down(pos(13, 1), .left);
    try window.up(pos(1, 17), .left);
    try t.expectEqualSlices(usize, &.{ 0, 0, 1 }, links.clicks[0..links.click_count]);
    try window.down(pos(7, 1), .right);
    try window.up(pos(7, 1), .right);
    try window.down(pos(7, 1), .left);
    try window.up(pos(80, 1), .left);
    try window.up(pos(7, 1), .left);
    try window.down(pos(7, 1), .left);
    const cancel = inputs.MouseUpEvent{ .position = pos(7, 1) };
    window.pointer.frame.dispatch(.{ .mouse_up = &cancel }, .capture, &window.pointer);
    try window.up(pos(7, 1), .left);
    try eq(@as(usize, 3), links.click_count);
    try expect(clock.refreshes >= 8);
}

test "text: hover exits and re-enters, tooltip delay, press suppression and removal" {
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    var backend: sys.NoopTextSystem = .{};
    var shared = try sys.TextSystem.init(a, t.io, .init(&backend));
    defer shared.deinit();
    var clock: Clock = .{};
    var window = try W.init(&cx, &shared, &clock);
    defer window.deinit();
    var links: Links = .{};
    try links.draw(&window, &cx, true);
    try window.move(pos(7, 1));
    try window.move(pos(8, 2));
    try window.move(pos(100, 1));
    try window.move(pos(13, 1));
    try t.expectEqualSlices(?usize, &.{ 1, null, 2 }, links.hovers[0..links.hover_count]);
    const deadline = window.interactions.nextTooltipDeadline().?;
    try eq(@as(i96, 500_000_000), deadline.nanoseconds);
    try window.down(pos(13, 1), .left);
    try window.interactions.pollTooltips(&window, &cx, deadline);
    try expect(links.tip_index == null);
    try window.up(pos(13, 1), .left);
    try window.move(pos(13, 1));
    try window.interactions.pollTooltips(&window, &cx, window.interactions.nextTooltipDeadline().?);
    try eq(@as(?usize, 2), links.tip_index);
    try links.draw(&window, &cx, true);
    try expect(window.pointer.tooltip_bounds != null);
    try links.draw(&window, &cx, false);
    try expect(window.pointer.tooltip_bounds == null);
    try eq(@as(usize, 1), links.tip_releases);
}

test "text: painted snapshots outlive the frame with separate background and foreground passes" {
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    var backend: sys.NoopTextSystem = .{};
    var shared = try sys.TextSystem.init(a, t.io, .init(&backend));
    defer shared.deinit();
    var clock: Clock = .{};
    var window = try W.init(&cx, &shared, &clock);
    defer window.deinit();
    const spans = [_]style.HighlightSpan{.init(0, 3, style.HighlightStyle{ .background_color = f.Hsla.blue() })};
    const first = try (try api.StyledText.init(a, "abc")).withHighlights(&spans);
    var layout = first.layout().clone();
    defer layout.deinit();
    try t.expectError(error.NotMeasured, layout.paintForeground(&window));
    _ = try window.frame(&cx, first, 40);
    try eq(@as(usize, 1), window.background);
    try eq(@as(usize, 3), window.foreground);
    try layout.paintBackground(&window);
    try eq(@as(usize, 2), window.background);
    try eq(@as(usize, 3), window.foreground);
    try layout.paintForeground(&window);
    try eq(@as(usize, 2), window.background);
    try eq(@as(usize, 6), window.foreground);
    const second = try (try api.StyledText.init(a, "abc")).withHighlights(&spans);
    var other = second.layout().clone();
    defer other.deinit();
    _ = try window.frame(&cx, second, 40);
    try expect(layout.lines()[0].owner == other.lines()[0].owner);
    try expect(layout.isPlaced() and other.isPlaced());
    try shared.addFonts(&.{});
    const third = try (try api.StyledText.init(a, "abc")).withHighlights(&spans);
    var changed = third.layout().clone();
    defer changed.deinit();
    _ = try window.frame(&cx, third, 40);
    try expect(layout.lines()[0].owner != changed.lines()[0].owner);
    try t.expectEqualStrings("abc", layout.lines()[0].text);
}

test "text: callback data survives pointer-record replay and releases with the last owner" {
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    var backend: sys.NoopTextSystem = .{};
    var shared = try sys.TextSystem.init(a, t.io, .init(&backend));
    defer shared.deinit();
    var clock: Clock = .{};
    var window = try W.init(&cx, &shared, &clock);
    defer window.deinit();
    var clicks: usize = 0;
    var drops: usize = 0;
    const Handler = struct {
        count: *usize,
        drops: *usize,
        pub fn call(self: *@This(), _: usize, _: *W, _: *App) !void {
            self.count.* += 1;
            return error.ListenerFailure;
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    const item = api.InteractiveText(W).init("listener", try api.StyledText.init(a, "link"));
    _ = try window.frame(&cx, try item.onClick(&.{.{ .start = 0, .end = 4 }}, Handler{ .count = &clicks, .drops = &drops }), 60);
    var record = try window.pointer.frame.recordSince(a, .{});
    defer record.deinit(a);
    window.pointer.beginFrame();
    try window.pointer.replayPrepaint(&record);
    try window.pointer.finishPrepaint();
    try window.pointer.replayPaint(&record);
    try window.pointer.finishFrame();
    try window.down(pos(1, 1), .left);
    try t.expectError(error.ListenerFailure, window.up(pos(7, 1), .left));
    try eq(@as(usize, 1), clicks);
    try eq(@as(usize, 0), drops);
    window.pointer.beginFrame();
    try eq(@as(usize, 0), drops);
    record.clear();
    try eq(@as(usize, 1), drops);
    const invalid = api.InteractiveText(W).init("invalid", try api.StyledText.init(a, "é"));
    try t.expectError(error.InvalidTextRange, invalid.onClick(&.{.{ .start = 1, .end = 2 }}, Handler{ .count = &clicks, .drops = &drops }));
    try eq(@as(usize, 2), drops);
}
