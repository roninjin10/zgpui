//! GPUI examples/tab_stop.rs at 8033604e6b36, Apache-2.0.
//! Equal indices follow document order. Groups keep their local indices.
const std = @import("std");
const gpui = @import("zgpui");
const App = gpui.App;
const Window = gpui.Window;
const Div = gpui.Div(Window);
const px = gpui.px;
const div = gpui.div;
pub const Tab = gpui.UnitAction("example::Tab");
pub const TabPrev = gpui.UnitAction("example::TabPrev");

pub fn bind(cx: *App, key: []const u8, comptime T: type) !void {
    var binding = try gpui.KeyBinding.init(cx.allocator, key, .unit(T.action_name), null);
    defer binding.deinit(cx.allocator);
    try cx.bindKeys(&.{binding});
}

pub fn bindTabs(cx: *App) !void {
    try bind(cx, "tab", Tab);
    try bind(cx, "shift-tab", TabPrev);
}

/// Enable traversal in standalone button demos that start with no focused
/// element. A div's key listener cannot receive the first Tab in that state.
/// Leave modified shortcuts (except Shift-Tab) to the platform or keymap.
pub fn enableTraversal(cx: *App) !void {
    const Navigation = struct {
        fn key(event: *const gpui.KeystrokeEvent, w: *Window, app: *App) void {
            const stroke = event.keystroke;
            const mods = stroke.modifiers;
            if (mods.control or mods.alt or mods.platform or mods.function or !std.mem.eql(u8, stroke.key, "tab")) return;
            if (mods.shift) w.focusPrev() else w.focusNext();
            app.stopPropagation();
        }
    };
    var subscription = try cx.interceptKeystrokes(Navigation.key);
    subscription.detach();
}

/// Retain the weak view only. Borrow the event and window during dispatch.
pub fn listen(cx: anytype, comptime callback: anytype) Listener(@TypeOf(cx.handle.*).Value, callback) {
    return .{ .target = cx.weakEntity() };
}

fn Listener(comptime V: type, comptime callback: anytype) type {
    const Event = @typeInfo(@TypeOf(callback)).@"fn".param_types[1].?;
    return struct {
        target: gpui.WeakEntity(V),
        pub fn deinit(self: *@This()) void {
            self.target.deinit();
        }
        pub fn call(self: *@This(), event: Event, w: *Window, cx: *App) !void {
            const Update = struct {
                event: Event,
                window: *Window,
                pub fn call(update: *@This(), view: *V, context: *gpui.Context(V)) !void {
                    try callback(view, update.event, update.window, context);
                }
            };
            var update = Update{ .event = event, .window = w };
            self.target.update(cx, &update) catch |err| if (err != error.EntityReleased) return err;
        }
    };
}

pub fn press(w: *Window, key: []const u8) !void {
    var stroke = try gpui.Keystroke.parse(w.app.allocator, key);
    defer stroke.deinit(w.app.allocator);
    _ = try w.dispatchEvent(&.{ .key_down = .{ .keystroke = stroke } });
    _ = try w.dispatchEvent(&.{ .key_up = .{ .keystroke = stroke } });
}

pub fn testLaunch(comptime run: anytype) !void {
    const a = std.testing.allocator;
    var timer = try gpui.TestRuntime.init(a, std.testing.io, .{});
    defer timer.deinit();
    const fg = gpui.ForegroundExecutor.fromLocal(timer.scheduler().foreground());
    defer fg.deinit();
    var platform = try gpui.TestPlatform.init(a, fg);
    defer platform.deinit();
    var app = try gpui.Application.init(a, std.testing.io, platform.platform());
    defer app.deinit();
    try run(app.runtime.appContext(), true);
}

const indices = [_]isize{ 1, 2, 3, 0, 2 };
const Example = struct {
    const Cx = gpui.Context(Example);
    focus: gpui.FocusHandle,
    items: [indices.len]gpui.FocusHandle,
    message: []const u8 = "Press `Tab`, `Shift-Tab` to switch focus.",

    fn make(w: *Window, cx: *App) !gpui.Entity(Example) {
        var state = Example{ .focus = try cx.focusHandle(), .items = undefined };
        errdefer state.focus.deinit();
        var n: usize = 0;
        errdefer for (state.items[0..n]) |*h| h.deinit();
        for (&state.items, indices) |*slot, index| {
            slot.* = (try cx.focusHandle()).tabIndex(index).tabStop(index != 0);
            n += 1;
        }
        try w.focus(&state.focus, cx);
        return cx.create(state);
    }

    pub fn deinit(self: *Example) void {
        for (&self.items) |*h| h.deinit();
        self.focus.deinit();
    }

    fn next(self: *Example, _: *const Tab, w: *Window, cx: *Cx) !void {
        w.focusNext();
        self.message = "You have pressed `Tab`.";
        cx.notify();
    }
    fn prev(self: *Example, _: *const TabPrev, w: *Window, cx: *Cx) !void {
        w.focusPrev();
        self.message = "You have pressed `Shift-Tab`.";
        cx.notify();
    }

    fn click(comptime index: usize) type {
        return struct {
            fn clicked(self: *Example, _: *const gpui.ClickEvent, _: *Window, cx: *Cx) !void {
                self.message = std.fmt.comptimePrint("You have clicked Button {d}.", .{index});
                cx.notify();
            }
        };
    }

    fn focused(style: gpui.StyleRefinement) gpui.StyleRefinement {
        return gpui.styled(style).border3().borderColor(gpui.blue()).finish();
    }
    fn hovered(style: gpui.StyleRefinement) gpui.StyleRefinement {
        return gpui.styled(style).bg(gpui.black().opacity(0.1)).finish();
    }
    fn button(a: std.mem.Allocator, id: []const u8, tab: isize, label: []const u8) !Div {
        return (try div(Window, a)).id(id).h10().flex1().flex().justifyCenter().itemsCenter().border1().borderColor(gpui.black()).bg(gpui.black()).textColor(gpui.white()).focus(focused).shadowSm().tabIndex(tab).child(label);
    }

    pub fn render(self: *Example, w: *Window, cx: *Cx) !Div {
        const a = cx.app.allocator;
        var root = (try div(Window, a)).id("app").trackFocus(&self.focus)
            .onAction(Tab, listen(cx, next)).onAction(TabPrev, listen(cx, prev))
            .sizeFull().flex().flexCol().p4().gap3().bg(gpui.white()).textColor(gpui.black()).child(self.message);
        errdefer root.deinit();
        inline for (&self.items, 0..) |*handle, i| {
            var item = (try div(Window, a)).id(gpui.ElementId.namedUsize("item", i)).trackFocus(handle).h10().wFull().flex().justifyCenter().itemsCenter().border1().borderColor(gpui.black());
            if (handle.tab_stop and w.isFocused(handle.id)) item = item.border3().borderColor(gpui.blue());
            item = if (handle.tab_stop) item.hover(hovered).child(std.fmt.comptimePrint("tab_index: {d}", .{indices[i]})) else item.opacity(0.4).child("tab_stop: false");
            root = root.child(item);
        }
        {
            var row = (try div(Window, a)).flex().flexRow().gap3().itemsCenter();
            errdefer row.deinit();
            inline for (1..3) |i| {
                const b = try button(a, std.fmt.comptimePrint("el{d}", .{i}), i + 3, std.fmt.comptimePrint("Button {d}", .{i}));
                row = row.child(b.onClick(listen(cx, click(i).clicked)));
            }
            root = root.child(row);
        }
        inline for (1..3) |group| {
            var block = (try div(Window, a)).id(std.fmt.comptimePrint("group-{d}", .{group})).tabIndex(group + 5).tabGroup().tabStop(false);
            errdefer block.deinit();
            inline for (1..4) |index| {
                const id = std.fmt.comptimePrint("group-{d}-button-{d}", .{ group, index });
                const label = std.fmt.comptimePrint("Tab index [{d}, {d}]", .{ group + 5, index });
                block = block.child(try button(a, id, index, label));
            }
            root = root.child(block);
        }
        return root;
    }
};

pub fn launch(cx: *App, headless: bool) !void {
    try bindTabs(cx);
    const handle = try cx.openWindow(.{ .window_bounds = .centered(null, gpui.size(px(800), px(600)), cx.platform().displayContext()) }, Example.make);
    if (!headless) return cx.activate(true);
    const w = (try handle.erase().resolve(cx)).window;
    const view = try handle.read(cx);
    var ids: [12]gpui.FocusId = undefined;
    for (&ids, 0..) |*id, i| {
        try press(w, "tab");
        id.* = w.focusedId() orelse return error.TabStopMissing;
        for (ids[0..i]) |other| if (id.* == other) return error.TabCycleTooShort;
        if (i < 4 and id.* != view.items[([_]usize{ 0, 1, 4, 2 })[i]].id) return error.TabOrderMismatch;
    }
    try press(w, "tab");
    if (!w.isFocused(ids[0])) return error.ExpectedWraparound;
    try press(w, "shift-tab");
    if (!w.isFocused(ids[11])) return error.ExpectedReverseWraparound;
}

test "tab stops skip disabled items and traverse both groups in order" {
    try testLaunch(launch);
}
