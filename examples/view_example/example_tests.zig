//! Deterministic input and blink tests. Zig rewrite under Apache-2.0 of
//! crates/gpui/examples/view_example/example_tests.rs at 8033604e6b36.
const std = @import("std");
const gpui = @import("zgpui");
const edit = @import("example_editor.zig");
const Input = @import("example_input.zig").Input;
const Window = gpui.Window;
const App = gpui.App;
const Div = gpui.Div(Window);
const px = gpui.px;
const t = std.testing;

const Harness = struct {
    a: edit.Handle,
    b: edit.Handle,
    const Cx = gpui.Context(Harness);
    const Make = struct {
        window: *Window,
        pub fn call(self: *const Make, cx: *gpui.Context(edit.Editor)) !edit.Editor {
            return edit.Editor.init("", self.window, cx);
        }
    };
    fn build(w: *Window, cx: *Cx) !Harness {
        const builder = Make{ .window = w };
        var a = try cx.app.new(edit.Editor, &builder);
        errdefer a.deinit();
        var b = try cx.app.new(edit.Editor, &builder);
        errdefer b.deinit();
        try w.focus(&a.read(cx.app).focus_handle, cx.app);
        return .{ .a = a, .b = b };
    }
    pub fn deinit(self: *Harness) void {
        self.a.deinit();
        self.b.deinit();
    }
    pub fn render(self: *Harness, _: *Window, cx: *Cx) !Div {
        var fields = (try Div.init(cx.app.allocator)).flex().flexCol().sizeFull();
        errdefer fields.deinit();
        fields = fields.child(Input.editor(try self.a.clone()));
        return fields.child(Input.editor(try self.b.clone()));
    }
    fn cursor(self: *const Harness, cx: *const App) usize {
        return self.a.read(cx).cursor;
    }
    fn value(self: *const Harness, cx: *const App) !edit.Value {
        return self.a.read(cx).value.clone();
    }
    fn first(self: *const Harness, cx: *const App) gpui.SharedString {
        return self.a.read(cx).text(cx);
    }
    fn second(self: *const Harness, cx: *const App) gpui.SharedString {
        return self.b.read(cx).text(cx);
    }
    fn visible(self: *const Harness, cx: *const App) bool {
        return self.a.read(cx).cursor_visible;
    }
    fn active(self: *const Harness, cx: *const App) bool {
        return self.a.read(cx).blink_task != null;
    }
};
fn check(text: gpui.SharedString, expected: []const u8) !void {
    var owned = text;
    defer owned.deinit();
    try t.expectEqualStrings(expected, owned.asStr());
}
fn activate(w: *Window, _: *App) void {
    w.activateWindow();
}

test "typing, sibling isolation, external UTF-8 writes, cursor movement and deletion" {
    var app = try gpui.TestAppContext.single(t.allocator, t.io);
    defer app.deinit();
    try app.update(edit.bindKeys);
    var window = try app.addWindowView(Harness.build);
    defer window.deinit();
    const visual = &window.cx;
    const harness = &window.view;
    try visual.update(activate);
    try visual.runUntilParkedWithFrame();
    try visual.simulateInput("hello");
    try check(try harness.readWith(visual, Harness.first), "hello");
    try check(try harness.readWith(visual, Harness.second), "");
    try t.expectEqual(5, try harness.readWith(visual, Harness.cursor));
    var value = try harness.readWith(visual, Harness.value);
    defer value.deinit();
    try value.write(&app, .newStatic("日本"));
    try t.expectEqual(3, try harness.readWith(visual, Harness.cursor));
    try check(try harness.readWith(visual, Harness.first), "日本");
    try visual.simulateKeystrokes("delete backspace");
    try visual.simulateInput("abc");
    try visual.simulateKeystrokes("left left");
    try t.expectEqual(1, try harness.readWith(visual, Harness.cursor));
    try visual.simulateKeystrokes("right delete home");
    try visual.simulateInput("👩‍💻");
    try visual.simulateKeystrokes("left delete end");
    try check(try harness.readWith(visual, Harness.first), "ab");
    try t.expectEqual(2, try harness.readWith(visual, Harness.cursor));
    try t.expect(try harness.readWith(visual, Harness.visible));
    try visual.advanceClock(.fromMilliseconds(499));
    try t.expect(try harness.readWith(visual, Harness.visible));
    try visual.advanceClock(.fromMilliseconds(1));
    try t.expect(!try harness.readWith(visual, Harness.visible));
    try visual.simulateClick(.init(px(10), px(45)), .{});
    try visual.runUntilParkedWithFrame();
    try visual.simulateInput("x");
    try check(try harness.readWith(visual, Harness.second), "x");
    try check(try harness.readWith(visual, Harness.first), "ab");
    try t.expect(!try harness.readWith(visual, Harness.active));
}

test "a string-backed editor never notifies the value on blink" {
    const Field = struct {
        value: edit.Value,
        const Self = @This();
        fn make(_: *Window, cx: *gpui.Context(Self)) !Self {
            return .{ .value = try cx.app.create(gpui.SharedString{}) };
        }
        pub fn deinit(self: *Self) void {
            self.value.deinit();
        }
        pub fn render(self: *Self, _: *Window, _: *gpui.Context(Self)) !Input {
            return Input.init(try self.value.clone());
        }
        fn guard(self: *Self, cx: *gpui.Context(Self)) !gpui.Subscription {
            return cx.app.observe(&self.value, unexpected);
        }
        fn unexpected(_: *const edit.Value, _: *App) void {
            @panic("blink notified its string");
        }
        fn read(self: *const Self, cx: *const App) gpui.SharedString {
            return self.value.read(cx).clone();
        }
    };
    var app = try gpui.TestAppContext.single(t.allocator, t.io);
    defer app.deinit();
    var window = try app.addWindowView(Field.make);
    defer window.deinit();
    const visual = &window.cx;
    try visual.update(activate);
    try visual.runUntilParkedWithFrame();
    {
        var guard = try window.view.update(visual, Field.guard);
        defer guard.deinit();
        try visual.simulateClick(.init(px(10), px(10)), .{});
        try visual.runUntilParkedWithFrame();
        try visual.advanceClock(.fromMilliseconds(500));
        try visual.runUntilParkedWithFrame();
    }
    try visual.simulateInput("x");
    try check(try window.view.readWith(visual, Field.read), "x");
}

test "platform IME checks out the focused element and corrects UTF-16 ranges" {
    var app = try gpui.TestAppContext.single(t.allocator, t.io);
    defer app.deinit();
    var window = try app.addWindowView(Harness.build);
    defer window.deinit();
    var native = try window.cx.platformWindow();
    defer native.deinit();
    const owned = native.takeInputHandler() orelse return error.NoInputHandler;
    defer native.setInputHandler(owned);
    const field = owned.get(Window.PlatformInputHandler).?;
    try field.replaceTextInRange(null, "a🦀日");
    try t.expectEqual(gpui.UTF16Range.caret(4), field.selectedTextRange(false).?.range);
    var actual: ?gpui.UTF16Range = null;
    const part = (try field.textForRange(t.allocator, .init(2, 50), &actual)).?;
    defer t.allocator.free(part);
    try t.expectEqualStrings("日", part);
    try t.expectEqual(gpui.UTF16Range.init(3, 4), actual.?);
    try field.replaceAndMarkTextInRange(.init(1, 3), "b", .caret(1));
    try t.expect(field.markedTextRange() == null);
    field.unmarkText();
    try check(try window.view.readWith(&app, Harness.first), "ab日");
    try t.expectEqual(gpui.UTF16Range.caret(2), field.selectedTextRange(false).?.range);
}

test "seeded key dispatch agrees with an independent list of graphemes" {
    var app = try gpui.TestAppContext.single(t.allocator, t.io);
    defer app.deinit();
    try app.update(edit.bindKeys);
    var window = try app.addWindowView(Harness.build);
    defer window.deinit();
    const visual = &window.cx;
    try visual.update(activate);
    try visual.runUntilParkedWithFrame();
    // The symbols stay separate in any order. The oracle uses token indices
    // while the real editor maintains a byte offset into UTF-8.
    const symbols = [_][]const u8{ "A", "日", "e\u{301}", "🇨🇦", "👩‍💻" };
    var tokens: std.ArrayList([]const u8) = .empty;
    defer tokens.deinit(t.allocator);
    var cursor: usize = 0;
    var rng = std.Random.DefaultPrng.init(8033604);
    const keys = [_][]const u8{ "left", "right", "backspace", "delete", "home", "end" };
    for (0..96) |_| {
        const op = rng.random().uintLessThan(usize, keys.len + symbols.len);
        if (op < keys.len) {
            try visual.simulateKeystrokes(keys[op]);
            switch (op) {
                0 => cursor -|= 1,
                1 => cursor = @min(cursor + 1, tokens.items.len),
                2 => if (cursor != 0) {
                    cursor -= 1;
                    _ = tokens.orderedRemove(cursor);
                },
                3 => if (cursor != tokens.items.len) {
                    _ = tokens.orderedRemove(cursor);
                },
                4 => cursor = 0,
                5 => cursor = tokens.items.len,
                else => unreachable,
            }
        } else {
            const symbol = symbols[op - keys.len];
            try visual.simulateInput(symbol);
            try tokens.insert(t.allocator, cursor, symbol);
            cursor += 1;
        }
        const expected = try std.mem.join(t.allocator, "", tokens.items);
        defer t.allocator.free(expected);
        var offset: usize = 0;
        for (tokens.items[0..cursor]) |token| offset += token.len;
        try check(try window.view.readWith(visual, Harness.first), expected);
        try t.expectEqual(offset, try window.view.readWith(visual, Harness.cursor));
    }
}

test "cached text area paints a blinking caret below two blank lines and reflows on external write" {
    const Area = struct {
        editor: edit.Handle,
        const Self = @This();
        fn make(w: *Window, cx: *gpui.Context(Self)) !Self {
            var editor = try cx.app.new(edit.Editor, &Harness.Make{ .window = w });
            errdefer editor.deinit();
            try w.focus(&editor.read(cx.app).focus_handle, cx.app);
            return .{ .editor = editor };
        }
        pub fn deinit(self: *Self) void {
            self.editor.deinit();
        }
        const TextArea = @import("example_text_area.zig").TextArea;
        pub fn render(self: *Self, _: *Window, _: *gpui.Context(Self)) !TextArea {
            return TextArea.editor(try self.editor.clone(), 3);
        }
        fn value(self: *const Self, cx: *const App) !edit.Value {
            return self.editor.read(cx).value.clone();
        }
        fn caretTop(w: *Window, _: *App) !?f32 {
            var y: ?f32 = null;
            for (w.scene().quads.items) |quad| {
                const size = quad.bounds.size;
                if (size.height.value != 20 * w.scaleFactor() or size.width.value > 2 * w.scaleFactor()) continue;
                if (y != null) return error.MultipleCarets;
                y = quad.bounds.origin.y.value / w.scaleFactor();
            }
            return y;
        }
    };
    var app = try gpui.TestAppContext.single(t.allocator, t.io);
    defer app.deinit();
    try app.update(edit.bindKeys);
    var window = try app.addWindowView(Area.make);
    defer window.deinit();
    const visual = &window.cx;
    try visual.update(activate);
    try visual.runUntilParkedWithFrame();
    try visual.simulateKeystrokes("home");
    try visual.runUntilParkedWithFrame();
    const start = try visual.update(Area.caretTop) orelse return error.MissingCaret;
    try visual.simulateKeystrokes("enter enter");
    try visual.runUntilParkedWithFrame();
    try t.expectEqual(start + 40, (try visual.update(Area.caretTop)).?);
    var value = try window.view.readWith(visual, Area.value);
    defer value.deinit();
    try value.write(&app, .newStatic("日"));
    try visual.runUntilParkedWithFrame();
    try t.expectEqual(start, (try visual.update(Area.caretTop)).?);
    try visual.advanceClock(.fromMilliseconds(500));
    try visual.runUntilParkedWithFrame();
    try t.expectEqual(null, try visual.update(Area.caretTop));
}
