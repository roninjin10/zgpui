//! Exercise real Window and frame record paths with synthetic toolkit objects.
//! No AppKit event loop, clipboard, desktop windows or user data are needed.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const scheduler = @import("../scheduler.zig");
const executor = @import("../executor.zig");
const sim = @import("../test_platform.zig");
const app = @import("../app.zig");
const App = app.App;
const Window = @import("../window.zig").Window;
const e = @import("../entity.zig");
const gp = @import("../application.zig");
const d = @import("../div.zig");
const Div = d.Div(Window);
const g = @import("../geometry.zig");
const px = g.px;
const c = @import("../color.zig");
const api = @import("../native_view.zig");
const View = api.NativeView;
const Id = api.NativeViewId;
const keymap = @import("../keymap.zig");
const action = @import("../action.zig");
const input = @import("../interactive.zig");
const style = @import("../style.zig");

fn point(x: f32, y: f32) g.Point(g.Pixels) {
    return g.point(px(x), px(y));
}

const Demo = struct {
    view: View,

    fn make(w: *Window, cx: *App) !e.Entity(Demo) {
        var view = try View.new(w, w, cx);
        errdefer view.deinit();
        view.setBackground(c.blue());
        return cx.create(Demo{ .view = view });
    }

    pub fn deinit(self: *Demo) void {
        self.view.deinit();
    }
    pub fn render(self: *Demo, _: *Window, cx: *app.Context(Demo)) !Div {
        return (try d.div(Window, cx.app.allocator)).size(px(60)).opacity(0.4).child(self.view.clone());
    }
};

fn run(comptime check: anytype) !void {
    var timer = try scheduler.TestRuntime.init(a, t.io, .{});
    defer timer.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var platform = try sim.TestPlatform.init(a, fg);
    defer platform.deinit();
    var application = try gp.Application.init(a, t.io, platform.platform());
    defer application.deinit();
    const cx = application.runtime.appContext();
    const h = try cx.openWindow(.{}, Demo.make);
    var native = platform.expectWindow(h.id);
    defer native.deinit();
    const host = try h.erase().resolve(cx);
    const root = try h.read(cx);
    try check(cx, host, root.view, native);
    try application.check();
}

const Host = @import("../application/host.zig").Host;

fn attachment(cx: *App, host: *Host, raw: View, native: anytype) !void {
    const w = host.window;
    var view = raw.clone();
    defer view.deinit();
    try t.expectEqual(1, native.attachedNativeViewCount());
    try t.expectEqual(Id.FIRST, view.id());
    try t.expectEqual(1, w.scene().native_views.items.len);
    const paint = w.scene().native_views.items[0];
    try t.expectEqual(Id.FIRST, paint.id);
    try t.expectEqual(c.blue(), paint.background);
    try t.expectEqual(px(60).scale(w.scaleFactor()), paint.bounds.size.width);
    try t.expectEqual(Id.FIRST, native.hitTestNativeView(point(30, 30)).?);
    try t.expectEqual(null, native.hitTestNativeView(point(80, 30)));
    var focus = view.focusHandle(cx);
    defer focus.deinit();
    native.simulateNativeViewFocused(Id.FIRST);
    try t.expect(w.isFocused(focus.id));
    var ordinary = try cx.focusHandle();
    defer ordinary.deinit();
    try w.focus(&ordinary, cx);
    try t.expectEqual(null, native.focusedNativeView());
    try w.focus(&focus, cx);
    try t.expectEqual(Id.FIRST, native.focusedNativeView().?);
    _ = try host.present();
    try t.expectEqual(1, native.drawCount());
    const before = w.update_count;
    view.setBackground(c.blue());
    try t.expectEqual(before, w.update_count);
    view.setBackground(c.red());
    try t.expect(w.update_count > before);
    try host.draw(false);
    try t.expectEqual(c.red(), w.scene().native_views.items[0].background);
    try host.handle().close(cx);
    try t.expectEqual(null, native.hitTestNativeView(point(10, 10)));
    native.simulateNativeViewFocused(Id.FIRST);
    try t.expect(!native.simulateKeyDownBeforeNativeView(.{ .keystroke = .{ .key = "escape" } }));
    view.setBackground(c.green());
    try t.expectEqual(1, native.attachedNativeViewCount());
}

test "HostedNative window presents an opaque control, synchronizes focus, and safely drops late callbacks" {
    try run(attachment);
}

const Cached = struct {
    view: View,
    renders: usize = 0,
    pub fn render(self: *Cached, _: *Window, _: *app.Context(Cached)) !Div {
        self.renders += 1;
        return self.view.clone().intoElement();
    }
    pub fn deinit(self: *Cached) void {
        self.view.deinit();
    }
};

fn replay(cx: *App, host: *Host, view: View, native: anytype) !void {
    const w = host.window;
    var state = Cached{ .view = view.clone() };
    var child = cx.create(state) catch |err| {
        state.deinit();
        return err;
    };
    defer child.deinit();
    const size = style.StyleRefinement{ .size = .{ .width = .from(px(60)), .height = .from(px(60)) } };
    const first = point(10, 10);
    const second = point(70, 10);
    var kept: ?api.HitboxId = null;
    var ids: std.ArrayList(api.HitboxId) = .empty;
    defer ids.deinit(a);
    _ = native.simulateInput(.{ .mouse_move = .{ .position = second } });
    for ([_]bool{ false, true, false, true }) |duplicate| {
        var row = (try d.div(Window, a)).flex().flexRow().w(px(120)).h(px(60));
        var opening = (try d.div(Window, a)).size(px(60));
        if (duplicate) opening = opening.child(view.clone());
        row = row.child(opening);
        const scene = try w.draw(row.child(Window.Views.cached(try child.clone(), size)));
        try t.expectEqual(1, scene.native_views.items.len);
        const placement = scene.native_views.items[0];
        if (!duplicate) {
            if (kept) |id| try t.expectEqual(id, placement.hitbox_id);
            kept = placement.hitbox_id;
        } else try t.expect(!placement.hitbox_id.eql(kept.?));
        try t.expectEqual(1, child.read(cx).renders);
        try t.expectEqual(duplicate, native.hitTestNativeView(first) != null);
        try t.expectEqual(!duplicate, native.hitTestNativeView(second) != null);
        try t.expectEqual(!duplicate, w.pointer.mouse_hit_test.nativeView(scene.native_views.items) != null);
        const hits = try w.rendered_frame.hitTest(second, &ids);
        try t.expectEqual(!duplicate, hits.nativeView(scene.native_views.items) != null);
    }

    // The first logical box is visible but snaps down to zero device pixels.
    // The next copy has to take over both painting and pointer blocking.
    var row = (try d.div(Window, a)).relative().w(px(120)).h(px(60));
    row = row.child((try d.div(Window, a)).absolute().w(px(0.125)).h(px(60)).child(view.clone()));
    row = row.child((try d.div(Window, a)).absolute().left(px(60)).size(px(60)).child(view.clone()));
    const scene = try w.draw(row);
    try t.expectEqual(1, scene.native_views.items.len);
    try t.expectEqual(px(60).scale(w.scaleFactor()), scene.native_views.items[0].bounds.left());
    try t.expectEqual(null, native.hitTestNativeView(point(0.0625, 10)));
    try t.expectEqual(view.id(), native.hitTestNativeView(second).?);
    try t.expectEqual(view.id(), w.pointer.mouse_hit_test.nativeView(scene.native_views.items).?);
    _ = try w.draw(Window.E.Empty{});
    try t.expectEqual(0, w.scene().native_views.items.len);
    try t.expectEqual(null, native.hitTestNativeView(second));
    try t.expectEqual(1, native.attachedNativeViewCount());
}

test "HostedNative cached replays reselect duplicate openings and reconcile subpixel hitboxes" {
    try run(replay);
}

const Reserved = action.UnitAction("integration::Reserved");
const Ordinary = action.UnitAction("integration::Ordinary");

fn bind(cx: *App, sequence: []const u8, comptime T: type) !void {
    var binding = try keymap.KeyBinding.init(a, sequence, .unit(T.action_name), "Editor");
    defer binding.deinit(a);
    try cx.bindKeys(&.{binding});
}
const Actions = struct {
    count: usize = 0,
    pub fn call(self: *Actions, _: *const Reserved, _: *Window, _: *App) void {
        self.count += 1;
    }
};

fn key(value: []const u8) input.KeyDownEvent {
    return .{ .keystroke = .{ .key = value, .modifiers = .{ .platform = true } } };
}

fn chords(cx: *App, host: *Host, view: View, native: anytype) !void {
    const w = host.window;
    try bind(cx, "cmd-k cmd-c", Reserved);
    try bind(cx, "cmd-z", Reserved);
    try bind(cx, "cmd-v", Ordinary);
    try view.reserveAction(Reserved);
    var log = Actions{};
    const editor = (try d.div(Window, a)).id("editor").sizeFull().keyContext("Editor").onAction(Reserved, &log);
    _ = try w.draw(editor.child(view.clone()));
    try t.expect(!native.simulateKeyDownBeforeNativeView(key("z")));
    native.simulateNativeViewFocused(view.id());
    try t.expect(!native.simulateKeyDownBeforeNativeView(key("v")));
    try t.expect(native.simulateKeyDownBeforeNativeView(key("z")));
    try t.expectEqual(1, log.count);
    try t.expect(native.simulateKeyDownBeforeNativeView(key("k")));
    try t.expect(w.hasPendingKeystrokes());
    try t.expect(native.simulateKeyDownBeforeNativeView(key("c")));
    try t.expect(!w.hasPendingKeystrokes());
    try t.expectEqual(2, log.count);
    try t.expect(native.simulateKeyDownBeforeNativeView(key("k")));
    try t.expect(!native.simulateKeyDownBeforeNativeView(key("x")));
    try t.expect(!w.hasPendingKeystrokes());
    try t.expect(!native.simulateKeyDownBeforeNativeView(key("c")));
    try t.expectEqual(2, log.count);
    // A focus change cancels pending input, as on ordinary GPUI controls.
    try t.expect(native.simulateKeyDownBeforeNativeView(key("k")));
    var focus = try cx.focusHandle();
    defer focus.deinit();
    try w.focus(&focus, cx);
    try t.expect(!w.hasPendingKeystrokes());
    try t.expect(!native.simulateKeyDownBeforeNativeView(key("c")));
    _ = try w.draw(Window.E.Empty{});
}

test "HostedNative reserved bindings run on the focused dispatch path and unreserved keys stay native" {
    try run(chords);
}

const MouseLog = struct {
    count: usize = 0,
    prevent: bool = false,
    pub fn call(self: *MouseLog, _: *const input.MouseDownEvent, w: *Window, _: *App) void {
        self.count += 1;
        if (self.prevent) w.preventDefault();
    }
};

fn tile(view: View) !Div {
    return (try d.div(Window, a)).absolute().left0().top0().size(px(100)).child(view.clone());
}

fn overlays(_: *App, host: *Host, view: View, native: anytype) !void {
    const w = host.window;
    var behind = MouseLog{};
    var outside = MouseLog{};
    var watch = MouseLog{};
    var root = (try d.div(Window, a)).sizeFull();
    const container = (try d.div(Window, a)).absolute().size(px(100)).bg(c.red()).onMouseDown(.left, &behind);
    root = root.child(container.child(view.clone()));
    root = root.child((try d.div(Window, a)).absolute().size(px(50)).bg(c.green()).occlude().onMouseDownOut(&outside));
    root = root.child((try d.div(Window, a)).absolute().left(px(50)).size(px(20)).onMouseDown(.left, &watch));
    root = root.child((try d.div(Window, a)).absolute().left(px(80)).top(px(80)).size(px(20)).blockMouseExceptScroll());
    const scene = try w.draw(root);
    var batches = scene.batches();
    try t.expect(batches.next().? == .quads);
    try t.expect(batches.next().? == .native_views);
    try t.expect(batches.next().? == .quads);
    try t.expectEqual(null, batches.next());
    try t.expectEqual(null, native.hitTestNativeView(point(25, 25)));
    try t.expectEqual(null, native.hitTestNativeView(point(150, 150)));
    try t.expectEqual(null, native.hitTestNativeView(point(90, 90)));
    try t.expectEqual(view.id(), native.hitTestNativeView(point(75, 75)).?);
    try t.expectEqual(view.id(), native.hitTestNativeView(point(60, 10)).?);
    _ = native.simulateInput(.{ .mouse_move = .{ .position = point(75, 75) } });
    _ = native.simulateInput(.{ .mouse_down = .{ .position = point(75, 75) } });
    _ = native.simulateInput(.{ .mouse_up = .{ .position = point(75, 75) } });
    try t.expectEqual(0, behind.count);
    try t.expectEqual(1, outside.count);
    try t.expectEqual(0, watch.count);
    for ([_]bool{ false, true }) |prevent| {
        watch.prevent = prevent;
        const result = try w.dispatchEvent(&.{ .mouse_down = .{ .position = point(60, 10) } });
        try t.expectEqual(prevent, result.default_prevented);
        _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = point(60, 10) } });
    }
    try t.expectEqual(2, watch.count);
    try t.expectEqual(0, behind.count);
    _ = try w.draw(Window.E.Empty{});
}

test "HostedNative openings respect paint order, occluders, scroll exclusions and pointer watchers" {
    try run(overlays);
}

fn deferred(_: *App, host: *Host, view: View, native: anytype) !void {
    const delay = @import("../deferred.zig").deferred;
    const w = host.window;
    for ([_]bool{ false, true }) |cover| {
        var root = (try d.div(Window, a)).sizeFull();
        const nested = (try d.div(Window, a)).sizeFull().child((try delay(Window, try tile(view))).withPriority(1));
        root = root.child(try delay(Window, nested)).child((try delay(Window, try tile(view))).withPriority(20));
        if (cover) root = root.child((try delay(Window, (try d.div(Window, a)).absolute().inset0().occlude())).withPriority(30));
        const scene = try w.draw(root);
        try t.expectEqual(1, scene.native_views.items.len);
        try t.expectEqual(!cover, native.hitTestNativeView(point(40, 40)) != null);
    }
}

test "HostedNative nested deferred controls preserve traversal priority under an occluder" {
    try run(deferred);
}

fn windows(cx: *App, host: *Host, view: View, native: anytype) !void {
    const other = try cx.openWindow(.{}, Demo.make);
    const second = (try other.erase().resolve(cx)).window;
    try t.expectEqual(view.id(), (try other.read(cx)).view.id());
    try t.expectEqual(0, (try second.draw(view.clone())).native_views.items.len);
    try t.expectEqual(1, host.window.scene().native_views.items.len);
    try t.expectEqual(null, second.hitTestNativeView(point(30, 30)));
    const w = host.window;
    var token: u8 = 0;
    var extra = try w.attachNativeView(&token);
    var clone = extra.clone();
    extra.deinit();
    try t.expectEqual(2, native.attachedNativeViewCount());
    try t.expectEqual(1, (try w.draw(clone.clone())).native_views.items.len);
    try t.expectEqual(clone.id(), native.hitTestNativeView(point(10, 10)).?);
    clone.deinit();
    try t.expectEqual(1, native.attachedNativeViewCount());
    try t.expectEqual(null, native.hitTestNativeView(point(10, 10)));
}

test "HostedNative handles cannot migrate between windows and late hit tests ignore detached controls" {
    try run(windows);
}

const ime = @import("../input.zig");
const Range = ime.UTF16Range;
const Editor = struct {
    const Cx = app.Context(Editor);
    focus: @import("../focus.zig").FocusHandle,
    view: View,
    unmarks: usize = 0,

    fn make(w: *Window, cx: *App) !e.Entity(Editor) {
        var handle = try cx.focusHandle();
        errdefer handle.deinit();
        var view = try w.attachNativeView(w);
        errdefer view.deinit();
        try w.focus(&handle, cx);
        return cx.create(Editor{ .focus = handle, .view = view });
    }
    pub fn deinit(self: *Editor) void {
        self.focus.deinit();
        self.view.deinit();
    }
    fn prepare(_: ime.Bounds, _: *Window, _: *App) void {}
    const Paint = struct {
        owner: e.Entity(Editor),
        pub fn deinit(self: *Paint) void {
            self.owner.deinit();
        }
        pub fn call(self: *Paint, bounds: ime.Bounds, _: void, w: *Window, cx: *App) !void {
            var input_field = ime.ElementInputHandler(Editor).init(bounds, try self.owner.clone());
            const handler = Window.InputHandler.init(a, input_field) catch |err| {
                input_field.deinit();
                return err;
            };
            try w.handleInput(&self.owner.read(cx).focus, handler);
        }
    };
    pub fn render(self: *Editor, _: *Window, cx: *Cx) !Div {
        var root = (try d.div(Window, a)).sizeFull().trackFocus(&self.focus);
        errdefer root.deinit();
        const canvas = try @import("../canvas.zig").canvas(Window, a, prepare, Paint{ .owner = try cx.entity() });
        return root.child(canvas.size(px(30))).child(self.view.clone());
    }

    fn transfer(self: *Editor, w: *Window, cx: *Cx) !void {
        var next = self.view.focusHandle(cx.app);
        defer next.deinit();
        try w.focus(&next, cx.app);
        try t.expectEqual(0, self.unmarks);
    }
    pub fn selectedTextRange(_: *Editor, _: bool, _: *Window, _: *Cx) ?ime.UTF16Selection {
        return .{ .range = .caret(1) };
    }
    pub fn markedTextRange(self: *Editor, _: *Window, _: *Cx) ?Range {
        return if (self.unmarks == 0) .init(0, 1) else null;
    }
    pub fn unmarkText(self: *Editor, _: *Window, _: *Cx) void {
        self.unmarks += 1;
    }
    pub fn textForRange(_: *Editor, _: std.mem.Allocator, _: Range, _: *?Range, _: *Window, _: *Cx) std.mem.Allocator.Error!?[]u8 {
        return null;
    }
    pub fn replaceTextInRange(_: *Editor, _: ?Range, _: []const u8, _: *Window, _: *Cx) std.mem.Allocator.Error!void {}
    pub fn replaceAndMarkTextInRange(_: *Editor, _: ?Range, _: []const u8, _: ?Range, _: *Window, _: *Cx) std.mem.Allocator.Error!void {}
    pub fn boundsForRange(_: *Editor, _: Range, bounds: ime.Bounds, _: *Window, _: *Cx) ?ime.Bounds {
        return bounds;
    }
    pub fn characterIndexForPoint(_: *Editor, _: ime.Point, _: *Window, _: *Cx) ?usize {
        return null;
    }
};

fn composition(cx: *App, _: *Host, _: View, _: anytype) !void {
    const handle = try cx.openWindow(.{}, Editor.make);
    const host = try handle.erase().resolve(cx);
    try handle.update(cx, Editor.transfer);
    try t.expectEqual(1, (try handle.read(cx)).unmarks);
    {
        var handler = host.input_backend.takeInputHandler() orelse return error.InputHandlerNotRestored;
        defer host.input_backend.setInputHandler(handler);
        try t.expectEqual(null, handler.markedTextRange());
    }
    const editor = try handle.read(cx);
    try t.expectEqual(1, editor.unmarks);
    try host.window.focus(&editor.focus, cx);
    var focus = editor.view.focusHandle(cx);
    defer focus.deinit();
    try host.window.focus(&focus, cx);
    try t.expectEqual(2, editor.unmarks);
}

test "HostedNative focus from a leased editor defers unmark until the update ends and restores the handler" {
    try run(composition);
}

fn clipping(_: *App, host: *Host, view: View, native: anytype) !void {
    const w = host.window;
    try w.resize(g.size(px(300), px(160)), 1.5);
    var root = (try d.div(Window, a)).sizeFull();
    const clipped = (try d.div(Window, a)).absolute().size(px(40)).overflowHidden();
    const outside = (try d.div(Window, a)).absolute().left(px(50)).size(px(40)).child(view.clone());
    root = root.child(clipped.child(outside));
    const inset = (try d.div(Window, a)).absolute().left(px(110)).size(px(40)).overflowHidden();
    root = root.child(inset.child(try tile(view)));
    const scene = try w.draw(root);
    try t.expectEqual(1, scene.native_views.items.len);
    const primitive = scene.native_views.items[0];
    try t.expectEqual(px(110).scale(1.5), primitive.bounds.left());
    try t.expectEqual(px(40).scale(1.5), primitive.content_mask.bounds.size.width);
    try t.expectEqual(null, native.hitTestNativeView(point(60, 10)));
    try t.expectEqual(view.id(), native.hitTestNativeView(point(130, 10)).?);
    try t.expectEqual(null, native.hitTestNativeView(point(160, 10)));

    // A reentrant platform query during an update stays with GPUI.
    host.busy = true;
    defer host.busy = false;
    try t.expectEqual(null, native.hitTestNativeView(point(130, 10)));
    try t.expect(!native.simulateKeyDownBeforeNativeView(key("z")));
}

test "HostedNative clipped first copies leave no blocked area and busy queries fall back safely" {
    try run(clipping);
}
