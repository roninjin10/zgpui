//! An independent AppKit text view beside a composited WKWebView.
//! Zig rewrite under Apache-2.0 of crates/gpui/examples/
//! native_view_appkit_field.rs at 8033604e6b36.
const std = @import("std");
const gpui = @import("zgpui");
const native = @import("native_view.zig");
const ui = @import("view_example/support.zig");
const Cocoa = native.Cocoa;
const send = Cocoa.send;
const Id = Cocoa.Id;
const mac = @import("builtin").os.tag == .macos;
const Window = gpui.Window;
const App = gpui.App;
const Div = gpui.Div(Window);
const px = gpui.px;
const t = std.testing;

const page: [:0]const u8 =
    \\<!doctype html>
    \\<html>
    \\  <body style="font: 15px -apple-system; margin: 24px">
    \\    <p><input placeholder="A field in the page" size="36" autofocus /></p>
    \\  </body>
    \\</html>
;

const KeyboardInput = enum {
    appkit_field,
    page,
    gpui,
    fn name(self: KeyboardInput) []const u8 {
        return switch (self) {
            .appkit_field => "the AppKit field",
            .page => "the page",
            .gpui => "GPUI",
        };
    }
};

const Placement = struct {
    frame: Cocoa.Rect,
    mask: usize,
    fn init(width: f64, height: f64, flipped: bool) Placement {
        return .{
            .frame = .{ .origin = .{ .x = width - 228, .y = if (flipped) 8 else height - 30 }, .size = .{ .width = 220, .height = 22 } },
            // Flexible left margin and the margin opposite the top.
            .mask = if (flipped) 1 | 32 else 1 | 8,
        };
    }
};

/// NSTextView keeps its own responder identity, unlike an NSTextField's
/// shared field editor. This view is deliberately outside GPUI's focus tree.
const Field = union(enum) {
    desktop: Id,
    fixture: struct { first_responder: bool = false, placement: Placement },

    fn init(web: *const native.Web, w: *Window) !Field {
        if (mac) if (web.object) |object| {
            const ns_window = send(?Id, object, "window", .{}) orelse return error.DetachedWebView;
            const content = send(?Id, ns_window, "contentView", .{}) orelse return error.MissingContentView;
            const bounds = send(Cocoa.Rect, content, "bounds", .{});
            const flipped = send(Cocoa.Bool, content, "isFlipped", .{}) != Cocoa.boolean(false);
            const placement = Placement.init(bounds.size.width, bounds.size.height, flipped);
            const allocated = send(?Id, try Cocoa.class("NSTextView"), "alloc", .{}) orelse return error.ObjectCreationFailed;
            const field = send(?Id, allocated, "initWithFrame:", .{placement.frame}) orelse return error.ObjectCreationFailed;
            errdefer Cocoa.release(field);
            send(void, field, "setString:", .{try Cocoa.string("An AppKit field")});
            send(void, field, "setAutoresizingMask:", .{placement.mask});
            send(void, content, "addSubview:", .{field});
            return .{ .desktop = field };
        };
        const size = w.viewportSize();
        return .{ .fixture = .{ .placement = .init(size.width.value, size.height.value, true) } };
    }
    fn deinit(self: *Field) void {
        if (mac and self.* == .desktop) {
            send(void, self.desktop, "removeFromSuperview", .{});
            Cocoa.release(self.desktop);
        }
    }
    fn focus(self: *Field) bool {
        if (mac and self.* == .desktop) {
            const ns_window = send(?Id, self.desktop, "window", .{}) orelse return false;
            return send(Cocoa.Bool, ns_window, "makeFirstResponder:", .{self.desktop}) != Cocoa.boolean(false);
        }
        self.fixture.first_responder = true;
        return true;
    }
    fn owner(self: *const Field, web: *const native.Web) KeyboardInput {
        if (mac and self.* == .desktop) {
            const ns_window = send(?Id, self.desktop, "window", .{}) orelse return .gpui;
            const responder = send(?Id, ns_window, "firstResponder", .{}) orelse return .gpui;
            const ns_view = Cocoa.class("NSView") catch return .gpui;
            if (send(Cocoa.Bool, responder, "isKindOfClass:", .{ns_view}) == Cocoa.boolean(false)) return .gpui;
            if (send(Cocoa.Bool, responder, "isDescendantOf:", .{self.desktop}) != Cocoa.boolean(false)) return .appkit_field;
            if (send(Cocoa.Bool, responder, "isDescendantOf:", .{web.object.?}) != Cocoa.boolean(false)) return .page;
            return .gpui;
        }
        if (self.fixture.first_responder) return .appkit_field;
        return if (web.fixture().focused) .page else .gpui;
    }
};

const Example = struct {
    const Cx = gpui.Context(Example);
    web: native.Web,
    field: Field,
    keyboard_input: KeyboardInput = .gpui,
    steps: usize = 0,
    accepted: ?bool = null,
    kept: ?bool = null,
    watch: ?gpui.Task(void) = null,
    const step = std.Io.Duration.fromMilliseconds(250);

    const Builder = struct {
        headless: bool,
        pub fn call(self: *const Builder, w: *Window, cx: *App) !gpui.Entity(Example) {
            return cx.new(Example, &Make{ .headless = self.headless, .w = w });
        }
    };
    const Make = struct {
        w: *Window,
        headless: bool,
        pub fn call(self: *const Make, cx: *Cx) !Example {
            var web = try native.Web.init(self.w, self.headless, page, false);
            errdefer web.deinit();
            var field = try Field.init(&web, self.w);
            errdefer field.deinit();
            var focus = web.native.focusHandle({});
            defer focus.deinit();
            try self.w.focus(&focus, cx.app);
            // The runner closes on the next virtual frame. Advance its watch
            // manually and let TestAppContext drive the real timer in tests.
            const timed = !self.headless or cx.app.isTest();
            return .{ .web = web, .field = field, .watch = if (timed) try ui.repeat(Example, cx, step, tick) else null };
        }
    };
    pub fn deinit(self: *Example) void {
        if (self.watch) |*task| task.deinitOnOwner();
        self.field.deinit();
        self.web.deinit();
    }
    fn report(self: *const Example, io: std.Io, comptime verb: []const u8, result: bool) void {
        if (self.field != .desktop) return;
        const prefix = "AppKit field " ++ verb ++ " keyboard input: ";
        std.Io.File.stdout().writeStreamingAll(io, if (result) prefix ++ "true\n" else prefix ++ "false\n") catch {};
    }
    fn tick(self: *Example, cx: *Cx) void {
        self.steps +|= 1;
        if (self.steps == 4) {
            self.accepted = self.field.focus();
            self.report(cx.app.io, "took", self.accepted.?);
        }
        const current = self.field.owner(&self.web);
        if (self.steps == 6) {
            self.kept = current == .appkit_field;
            self.report(cx.app.io, "kept", self.kept.?);
        }
        if (self.keyboard_input != current) {
            self.keyboard_input = current;
            cx.notify();
        }
    }
    pub fn render(self: *Example, _: *Window, cx: *Cx) !Div {
        const a = cx.app.allocator;
        var root = (try Div.init(a)).sizeFull().flex().flexCol().bg(gpui.rgb(0x202428)).textColor(gpui.rgb(0xdddddd));
        errdefer root.deinit();
        {
            var label = (try Div.init(a)).id("input-owner").role(.status).p(px(8));
            errdefer label.deinit();
            root = root.child(label.child(try ui.label(a, @src(), "Keyboard input is with {s}.", .{self.keyboard_input.name()})));
        }
        var content = (try Div.init(a)).flex1();
        errdefer content.deinit();
        return root.child(content.child(try self.web.mount(a)));
    }
    fn readOwner(self: *const Example, _: *const App) KeyboardInput {
        return self.keyboard_input;
    }
    fn retained(self: *const Example, _: *const App) ?bool {
        return self.kept;
    }
};

/// Open with the page focused. The field requests first responder after one second.
pub fn launch(cx: *App, headless: bool) !void {
    if (!mac and !headless) return error.NativeViewsRequireMacOS;
    const handle = try cx.openWindow(.{}, &Example.Builder{ .headless = headless });
    if (!headless) return cx.activate(true);
    const w = (try handle.erase().resolve(cx)).window;
    var entity = try handle.entity(cx);
    defer entity.deinit();
    if (w.scene().native_views.items.len != 1) return error.MissingPage;
    for (1..7) |i| {
        try entity.update(cx, Example.tick);
        try ui.redraw(w);
        const model = entity.read(cx);
        if (model.keyboard_input != (if (i < 4) KeyboardInput.page else KeyboardInput.appkit_field)) return error.WrongResponder;
        if ((i >= 4) != (model.accepted == true) or (i >= 6) != (model.kept == true)) return error.IncorrectWatchTiming;
    }
}

test "top-right attachment masks and margins follow both AppKit coordinate systems" {
    const flipped = Placement.init(900, 700, true);
    const normal = Placement.init(900, 700, false);
    try t.expectEqual(672, flipped.frame.origin.x);
    try t.expectEqual(8, flipped.frame.origin.y);
    try t.expectEqual(670, normal.frame.origin.y);
    try t.expectEqual(33, flipped.mask);
    try t.expectEqual(9, normal.mask);
}

test "watch observes page, field request at 1s and independent retention at 1.5s" {
    var app = try gpui.TestAppContext.single(t.allocator, t.io);
    defer app.deinit();
    const handle = try app.openHeadlessWindow(.init(px(900), px(700)), &Example.Builder{ .headless = true });
    try app.runUntilParked();
    try t.expectEqual(.gpui, try app.readWindow(handle, Example.readOwner));
    try app.advanceClock(.fromMilliseconds(750));
    try t.expectEqual(.page, try app.readWindow(handle, Example.readOwner));
    try app.advanceClock(Example.step);
    try t.expectEqual(.appkit_field, try app.readWindow(handle, Example.readOwner));
    try t.expectEqual(null, try app.readWindow(handle, Example.retained));
    try app.advanceClock(.fromMilliseconds(500));
    try t.expectEqual(true, try app.readWindow(handle, Example.retained));
}

test "losing first responder before the retention check reports false and later page focus is observed" {
    const Responder = struct {
        fn leave(model: *Example, w: *Window, _: *Example.Cx) void {
            model.field.fixture.first_responder = false;
            w.blur();
        }
        fn pageId(model: *const Example, _: *const App) gpui.NativeViewId {
            return model.web.native.id();
        }
    };
    var app = try gpui.TestAppContext.single(t.allocator, t.io);
    defer app.deinit();
    const handle = try app.openHeadlessWindow(.init(px(900), px(700)), &Example.Builder{ .headless = true });
    var visual = gpui.VisualTestContext.fromWindow(handle.erase(), &app);
    defer visual.deinit();
    var platform = try visual.platformWindow();
    defer platform.deinit();
    try app.runUntilParked();
    try app.advanceClock(.fromMilliseconds(1000));
    try t.expectEqual(.appkit_field, try app.readWindow(handle, Example.readOwner));
    try app.updateWindow(handle, Responder.leave);
    try app.advanceClock(.fromMilliseconds(500));
    try t.expectEqual(false, try app.readWindow(handle, Example.retained));
    try t.expectEqual(.gpui, try app.readWindow(handle, Example.readOwner));
    platform.simulateNativeViewFocused(try app.readWindow(handle, Responder.pageId));
    try app.advanceClock(Example.step);
    try t.expectEqual(.page, try app.readWindow(handle, Example.readOwner));
}
