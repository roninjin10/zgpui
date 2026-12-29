//! Zig rewrite of crates/gpui/examples/popover.rs from zed-industries/gpui
//! at 8033604e6b36, under Apache-2.0. Nested deferred layers paint above
//! ordinary content, and only the top dismissible layer handles outside presses.
const std = @import("std");
const gpui = @import("zgpui");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const px = gpui.px;
const Allocator = std.mem.Allocator;

fn button(a: Allocator, id: []const u8, label: []const u8) !Div {
    return (try gpui.div(Window, a)).id(id).role(.button).ariaLabel(label)
        .bg(gpui.black()).textColor(gpui.white()).px3().py1().child(label);
}

fn popover(a: Allocator, id: []const u8) !Div {
    return (try gpui.div(Window, a)).id(id).role(.dialog).flex().flexCol().itemsCenter()
        .justifyCenter().shadowLg().p3().roundedMd().bg(gpui.white()).textColor(gpui.black())
        .border1().textSm().borderColor(gpui.black().opacity(0.1));
}

fn layer(a: Allocator, body: Div, priority: usize) !gpui.Deferred(Window) {
    const anchored = gpui.anchored(Window, a).anchor(.top_left).snapToWindowWithMargin(px(8)).child(body);
    return (try gpui.deferred(Window, anchored)).priority(priority);
}

const Popovers = struct {
    open: bool = false,
    secondary_open: bool = false,
    const Context = gpui.Context(Popovers);

    fn make(_: *Window, cx: *gpui.App) !gpui.Entity(Popovers) {
        return cx.create(Popovers{});
    }

    const Action = enum {
        open_first,
        close_first,
        open_child,
        close_child,

        pub fn call(self: *const Action, view: *Popovers, cx: *Context) void {
            switch (self.*) {
                .open_first => view.open = true,
                .close_first => view.open = false,
                .open_child => view.secondary_open = true,
                .close_child => view.secondary_open = false,
            }
            cx.notify();
        }
    };

    const Listener = struct {
        view: gpui.WeakEntity(Popovers),
        action: Action,

        fn init(cx: *Context, action: Action) Listener {
            return .{ .view = cx.weakEntity(), .action = action };
        }

        pub fn deinit(self: *Listener) void {
            self.view.deinit();
        }

        pub fn call(self: *Listener, _: anytype, _: *Window, cx: *gpui.App) !void {
            try self.view.update(cx, &self.action);
        }
    };

    fn childButton(self: *Popovers, cx: *Context) !Div {
        const a = cx.app.allocator;
        var trigger = (try button(a, "secondary-btn", "Child Popover")).mt2()
            .focusable().tabStop(true).ariaExpanded(self.secondary_open).onClick(Listener.init(cx, .open_child));
        errdefer trigger.deinit();
        if (self.secondary_open) {
            const body = (try popover(a, "child-panel")).ariaLabel("Child Popover").borderColor(gpui.blue())
                .child(gpui.text(@src(), "This is second level Popover with nested deferred!"))
                .onA11yAction(.collapse, Listener.init(cx, .close_child))
                .onMouseDownOut(Listener.init(cx, .close_child));
            trigger = trigger.child(try layer(a, body, 2));
        }
        return trigger;
    }

    fn firstButton(self: *Popovers, cx: *Context) !Div {
        const a = cx.app.allocator;
        var trigger = (try button(a, "popover1", "Open Popover")).focusable().tabStop(true)
            .ariaExpanded(self.open).onClick(Listener.init(cx, .open_first));
        errdefer trigger.deinit();
        if (self.open) {
            var body = (try popover(a, "first-panel")).ariaLabel("Open Popover").w96().gap3()
                .child(gpui.text(@src(), "This is first level Popover, we can use deferred to render it in a floating layer.\nClick outside to close."));
            if (!self.secondary_open) body = body.onMouseDownOut(Listener.init(cx, .close_first))
                .onA11yAction(.collapse, Listener.init(cx, .close_first));
            {
                errdefer body.deinit();
                body = body.child(try self.childButton(cx));
            }
            trigger = trigger.child(try layer(a, body, 1));
        }
        return trigger;
    }

    fn triggers(self: *Popovers, cx: *Context) !Div {
        const a = cx.app.allocator;
        var row = (try gpui.div(Window, a)).flex().flexRow().gap4();
        errdefer row.deinit();
        {
            var initial = (try button(a, "popover0", "Opened Popover")).ariaExpanded(true);
            errdefer initial.deinit();
            const body = (try popover(a, "default-panel")).ariaLabel("Opened Popover").w96().gap3()
                .child(gpui.text(@src(), "This is a default opened Popover, we can use deferred to render it in a floating layer."));
            row = row.child(initial.child(try layer(a, body, 0)));
        }
        return row.child(try self.firstButton(cx));
    }

    pub fn render(self: *Popovers, _: *Window, cx: *Context) !Div {
        const a = cx.app.allocator;
        var root = (try gpui.div(Window, a)).flex().flexCol().gap3().sizeFull().bg(gpui.white())
            .textColor(gpui.black()).justifyCenter().itemsCenter();
        errdefer root.deinit();
        root = root.child(try self.triggers(cx)).child(gpui.text(@src(), "Here is an example text rendered, to ensure the Popover will float above this contents."));
        for ([_]gpui.Hsla{ gpui.red(), gpui.yellow(), gpui.blue(), gpui.green() }) |color|
            root = root.child((try gpui.div(Window, a)).w(px(480)).h2().bg(color.opacity(0.25)));
        return root;
    }
};

fn click(w: *Window, at: gpui.Point(gpui.Pixels)) !void {
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = at } });
    _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = at } });
    _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = at } });
}

fn verify(w: *Window, levels: usize) !void {
    const frame = &w.rendered_frame;
    const draws = frame.active_deferred_draws.items;
    if (draws.len != levels) return error.MissingPopover;
    for (draws, 0..) |id, priority| {
        const draw = frame.deferred_draws.get(id) orelse return error.MissingLayer;
        if (draw.priority != priority) return error.WrongPriority;
    }
    const tree = w.a11y.nodes.completed orelse return error.MissingAccessibilityTree;
    var dialogs: usize = 0;
    var dismissible: usize = 0;
    for (tree.nodes) |entry| {
        if (entry.node.role != .dialog) continue;
        dialogs += 1;
        if (entry.node.supportsAction(.collapse)) dismissible += 1;
    }
    if (dialogs != levels or dismissible != @intFromBool(levels > 1)) return error.WrongDialogActions;
}

fn center(w: *Window, role: gpui.a11y.Role, name: []const u8) !gpui.Point(gpui.Pixels) {
    const tree = w.a11y.nodes.completed orelse return error.MissingAccessibilityTree;
    for (tree.nodes) |entry| {
        if (entry.node.role != role or !std.mem.eql(u8, entry.node.label orelse "", name)) continue;
        if (role == .button and (!entry.node.supportsAction(.click) or entry.node.expanded != false)) return error.InvalidTrigger;
        const bounds = w.a11y.node_bounds.get(entry.id) orelse return error.MissingDialogBounds;
        return bounds.center();
    }
    return error.MissingPopoverControl;
}

/// Open the default window and check nested opening and dismissal headlessly.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    const handle = try cx.openWindow(.{}, Popovers.make);
    cx.activate(true);
    if (!headless) return;
    const host = try handle.erase().resolve(cx);
    const w = host.window;
    w.pointer.setHovered(true);
    var callbacks = w.a11y.callbacks(null) orelse return error.MissingAccessibility;
    defer callbacks.deinit();
    var initial = try callbacks.activation();
    initial.deinit();
    try host.draw(true);
    try verify(w, 1);
    try click(w, try center(w, .button, "Open Popover"));
    try host.draw(true);
    try verify(w, 2);
    try click(w, try center(w, .button, "Child Popover"));
    try host.draw(true);
    try verify(w, 3);
    try click(w, try center(w, .dialog, "Child Popover"));
    try host.draw(true);
    try verify(w, 3);
    const outside = gpui.point(px(2), px(2));
    try click(w, outside);
    try host.draw(true);
    try verify(w, 2);
    const state = try handle.read(cx);
    if (!state.open or state.secondary_open) return error.ParentDismissedWithChild;
    try click(w, outside);
    try host.draw(true);
    try verify(w, 1);
    if ((try handle.read(cx)).open) return error.ParentStillOpen;
}

test "nested deferred panels dismiss one level at a time" {
    const os = @import("builtin").os.tag;
    if (os != .macos and os != .windows) return error.SkipZigTest;
    const t = std.testing;
    try gpui.profiler.initThread(t.allocator, "headless-main", gpui.profiler.systemClock(t.io));
    defer gpui.profiler.deinitThread();
    var app = try gpui.gpui_platform.init(t.allocator, t.io, true, .{ .quit_mode = .last_window_closed });
    defer app.deinit();
    var job = @import("runner.zig").Launch(@This()){ .headless = true };
    try app.run(&job);
    try t.expect(job.started);
    try t.expectEqual(0, app.runtime.windows.count());
}
