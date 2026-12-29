//! Composing string and editor views. Zig rewrite under Apache-2.0 of
//! crates/gpui/examples/view_example/view_example_main.rs at 8033604e6b36.
const std = @import("std");
const gpui = @import("zgpui");
const ui = @import("view_example/support.zig");
const edit = @import("view_example/example_editor.zig");
pub const Editor = edit.Editor;
pub const Input = @import("view_example/example_input.zig").Input;
pub const TextArea = @import("view_example/example_text_area.zig").TextArea;
const Window = gpui.Window;
const App = gpui.App;
const Div = gpui.Div(Window);
const px = gpui.px;
const hsla = gpui.hsla;
const Quit = gpui.UnitAction("view_example::Quit");

const CursorReadout = struct {
    editor: edit.Handle,
    pub fn deinit(self: *CursorReadout) void {
        self.editor.deinit();
    }
    pub fn render(self: CursorReadout, _: *Window, cx: *App) !Div {
        var owned = self;
        defer owned.deinit();
        var label = (try Div.init(cx.allocator)).id("cursor-readout").role(.status).textSm().textColor(hsla(0, 0, 0.45, 1));
        errdefer label.deinit();
        return label.child(try ui.label(cx.allocator, @src(), "cursor @ {d}", .{self.editor.read(cx).cursor}));
    }
};

fn section(a: std.mem.Allocator, comptime title: []const u8) !Div {
    // Repeated heading and cursor text share source locations. Scope their
    // identities to the enclosing section in the accessibility tree.
    var body = (try Div.init(a)).id(title).flex().flexCol().gap(px(8));
    errdefer body.deinit();
    return body.child((try Div.init(a)).id("heading").role(.heading).textSm().textColor(hsla(0, 0, 0.3, 1)).child(gpui.text(@src(), title)));
}

const ViewExample = struct {
    fn empty(_: *Window, _: *gpui.Context(gpui.SharedString)) gpui.SharedString {
        return .{};
    }
    fn emailValue(_: *Window, _: *gpui.Context(gpui.SharedString)) gpui.SharedString {
        return .newStatic("me@example.com");
    }
    fn notesEditor(w: *Window, cx: *gpui.Context(Editor)) !Editor {
        return Editor.init("multi\nline", w, cx);
    }
    fn inputEditor(w: *Window, cx: *gpui.Context(Editor)) !Editor {
        return Editor.init("editable", w, cx);
    }

    fn row(a: std.mem.Allocator, handle: *const edit.Handle, multiline: bool) !Div {
        var body = (try Div.init(a)).flex().gap(px(12));
        errdefer body.deinit();
        body = if (multiline)
            body.itemsStart().child(TextArea.editor(try handle.clone(), 3).color(hsla(250.0 / 360.0, 0.7, 0.4, 1)).named("Notes"))
        else
            body.itemsCenter().child(Input.editor(try handle.clone()).width(px(320)).named("Editable input"));
        return body.child(CursorReadout{ .editor = try handle.clone() });
    }
    pub fn render(_: *ViewExample, w: *Window, cx: *gpui.Context(ViewExample)) !Div {
        const a = cx.app.allocator;
        var name = try w.useState(gpui.SharedString, @src(), cx.app, empty);
        defer name.deinit();
        var email = try w.useState(gpui.SharedString, @src(), cx.app, emailValue);
        defer email.deinit();
        var bio = try w.useState(gpui.SharedString, @src(), cx.app, empty);
        defer bio.deinit();
        var notes = try w.useState(Editor, @src(), cx.app, notesEditor);
        defer notes.deinit();
        var owned = try w.useState(Editor, @src(), cx.app, inputEditor);
        defer owned.deinit();

        var root = (try Div.init(a)).flex().flexCol().sizeFull().bg(gpui.rgb(0xf0f0f0)).p(px(24)).gap(px(24));
        errdefer root.deinit();
        {
            var inputs = try section(a, "Inputs — from a String (cursor stays internal)");
            errdefer inputs.deinit();
            inputs = inputs.child(Input.init(try name.clone()).width(px(320)).named("Name"));
            inputs = inputs.child(Input.init(try email.clone()).width(px(320)).color(hsla(0, 0, 0.3, 1)).named("Email"));
            root = root.child(inputs);
        }
        {
            var input = try section(a, "Input — from an Editor (read its cursor beside it)");
            errdefer input.deinit();
            root = root.child(input.child(try row(a, &owned, false)));
        }
        {
            var areas = try section(a, "Text areas — from a String, or from an Editor");
            errdefer areas.deinit();
            areas = areas.child(TextArea.init(try bio.clone(), 3).named("Bio"));
            root = root.child(areas.child(try row(a, &notes, true)));
        }
        return root;
    }
    fn make(_: *Window, cx: *App) !gpui.Entity(ViewExample) {
        return cx.create(ViewExample{});
    }
};
fn quit(_: *const Quit, cx: *App) void {
    cx.quit();
}

fn expectText(w: *Window, expected: []const u8) !void {
    const backend = &w.host.?.input_backend;
    var handler = backend.takeInputHandler() orelse return error.MissingInputHandler;
    defer backend.setInputHandler(handler);
    var range: ?gpui.UTF16Range = null;
    const text = try handler.handler.textForRange(w.allocator, .init(0, std.math.maxInt(usize)), &range, w, w.app) orelse return error.MissingText;
    defer w.allocator.free(text);
    if (!std.mem.eql(u8, text, expected)) return error.UnexpectedEditorText;
}

fn checkFields(w: *Window) !void {
    var points: [5]ui.Point = undefined;
    var n: usize = 0;
    for (w.pointer.frame.hitboxes.items) |hit| {
        if (hit.bounds.size.width.value != 320 and hit.bounds.size.width.value != 400) continue;
        if (n == points.len) return error.DuplicateField;
        points[n] = hit.bounds.center();
        n += 1;
    }
    if (n != points.len) return error.MissingField;
    for (points, [_][]const u8{ "", "me@example.com", "editable", "", "multi\nline" }, 0..) |point, expected, index| {
        try ui.click(w, point);
        try ui.redraw(w);
        try expectText(w, expected);
        switch (index) {
            0 => {
                try ui.typeText(w, "ab");
                try ui.key(w, "left");
                try ui.key(w, "backspace");
                try expectText(w, "b");
            },
            2 => {
                try ui.key(w, "end");
                try ui.typeText(w, "!");
                try expectText(w, "editable!");
            },
            3 => {
                try ui.typeText(w, "a");
                try ui.key(w, "enter");
                try ui.typeText(w, "b");
                try expectText(w, "a\nb");
            },
            else => {},
        }
    }
    try ui.click(w, points[0]);
    try ui.redraw(w);
    try expectText(w, "b");
}

/// Launch the five fields in a single GPUI window.
pub fn launch(cx: *App, headless: bool) !void {
    try edit.bindKeys(cx);
    if (headless and !cx.isTest()) try cx.setGlobal(edit.FixedTime{});
    try ui.bind(cx, "cmd-q", Quit, null);
    try cx.onAction(Quit, quit);
    const handle = try cx.openWindow(.{ .window_bounds = .centered(null, gpui.size(px(560), px(480)), cx.platform().displayContext()) }, ViewExample.make);
    if (!headless) return cx.activate(true);
    try checkFields((try handle.erase().resolve(cx)).window);
}

test "accessibility exposes five distinct fields, routes focus and follows edits" {
    _ = @import("view_example/example_tests.zig");
    const t = std.testing;
    const Inspect = struct {
        fn activate(w: *Window, _: *App) void {
            w.activateWindow();
        }
        fn fields(w: *Window, _: *App) !void {
            const tree = w.a11y.lastA11yTreeUpdate() orelse return error.MissingTree;
            const names = [_][]const u8{ "Name", "Email", "Editable input", "Bio", "Notes" };
            var count: usize = 0;
            var headings: usize = 0;
            var readouts: usize = 0;
            for (tree.nodes) |entry| {
                const node = entry.node;
                if (node.role == .heading) headings += 1;
                if (node.role == .status) readouts += 1;
                if (node.role != .text_input and node.role != .multiline_text_input) continue;
                try t.expect(count < names.len);
                try t.expectEqualStrings(names[count], node.label orelse return error.MissingLabel);
                try t.expectEqual(count >= 3, node.role == .multiline_text_input);
                try t.expect(node.supportsAction(.focus));
                if (count == 0) {
                    var callbacks = w.a11y.callbacks(null) orelse return error.MissingAdapter;
                    defer callbacks.deinit();
                    try callbacks.action(.{ .target_node = entry.id, .action = .focus });
                    w.refresh();
                }
                count += 1;
            }
            try t.expectEqual(names.len, count);
            try t.expectEqual(3, headings);
            try t.expectEqual(2, readouts);
        }
        fn focused(w: *Window, _: *App) !void {
            const tree = w.a11y.lastA11yTreeUpdate() orelse return error.MissingTree;
            const node = tree.get(tree.focus) orelse return error.MissingFocus;
            try t.expectEqualStrings("Name", node.label orelse return error.MissingLabel);
            try t.expectEqualStrings("Lin", node.value orelse return error.MissingValue);
        }
    };
    var app = try gpui.TestAppContext.single(t.allocator, t.io);
    defer app.deinit();
    try app.update(edit.bindKeys);
    const handle = try app.openHeadlessWindow(.init(px(560), px(480)), ViewExample.make);
    var visual = gpui.VisualTestContext.fromWindow(handle.erase(), &app);
    defer visual.deinit();
    try visual.update(Inspect.activate);
    try visual.simulateAccessibilityActivation();
    try visual.runUntilParkedWithFrame();
    try visual.update(Inspect.fields);
    try visual.runUntilParkedWithFrame();
    try visual.simulateInput("Lin");
    try visual.runUntilParkedWithFrame();
    try visual.update(Inspect.focused);
}
