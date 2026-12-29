//! A shared UTF-8 value, focused editor entity, and shaped text element.
//! Zig rewrite under Apache-2.0 of crates/gpui/examples/view_example/
//! example_editor.rs at 8033604e6b36.
const std = @import("std");
const gpui = @import("zgpui");
const ui = @import("support.zig");
const App = gpui.App;
const Window = gpui.Window;
const Range = gpui.UTF16Range;
const Bounds = gpui.Bounds(gpui.Pixels);
const px = gpui.px;
const Allocator = std.mem.Allocator;
/// Virtual runner frames hold time still. TestAppContext supplies its own clock.
pub const FixedTime = struct {};
pub const Value = gpui.Entity(gpui.SharedString);
pub const Handle = gpui.Entity(Editor);

const Command = enum {
    left,
    right,
    home,
    end,
    backspace,
    delete,
    enter,

    fn Action(comptime self: Command) type {
        return gpui.UnitAction("view_example::" ++ switch (self) {
            .left => "Left",
            .right => "Right",
            .home => "Home",
            .end => "End",
            .backspace => "Backspace",
            .delete => "Delete",
            .enter => "Enter",
        });
    }
    fn handler(comptime command: Command) fn (*Editor, *const command.Action(), *Window, *Editor.Cx) anyerror!void {
        return struct {
            fn apply(self: *Editor, _: *const command.Action(), w: *Window, cx: *Editor.Cx) !void {
                const content = self.value.read(cx.app).asStr();
                const i = clamp(content, self.cursor);
                switch (command) {
                    .home => self.cursor = 0,
                    .end => self.cursor = content.len,
                    .left => self.cursor = previousBoundary(content, i),
                    .right => self.cursor = nextBoundary(content, i),
                    .backspace => if (i > 0) return self.replace(previousBoundary(content, i), i, "", w, cx),
                    .delete => if (i < content.len) return self.replace(i, nextBoundary(content, i), "", w, cx),
                    .enter => return self.replace(i, i, "\n", w, cx),
                }
                try self.startBlink(cx);
                w.notifyTextSelectionChanged(&self.focus_handle);
                cx.notify();
            }
        }.apply;
    }
};
pub fn bindKeys(cx: *App) !void {
    inline for (comptime std.meta.tags(Command)) |cmd| try ui.bind(cx, @tagName(cmd), cmd.Action(), null);
}
pub fn standardActions(input: gpui.Div(Window), editor: *const Handle, multiline: bool) gpui.Div(Window) {
    var result = input;
    inline for (comptime std.meta.tags(Command)) |cmd| {
        if (cmd != .enter or multiline)
            result = result.onAction(cmd.Action(), ui.listen(editor, cmd.Action(), cmd.handler()));
    }
    return result;
}

fn clamp(bytes: []const u8, offset: usize) usize {
    var i = @min(offset, bytes.len);
    while (i != 0 and i < bytes.len and bytes[i] & 0xc0 == 0x80) i -= 1;
    return i;
}

fn previousBoundary(content: []const u8, i: usize) usize {
    var iter = gpui.GraphemeIterator.init(content) catch unreachable;
    var previous: usize = 0;
    while (iter.next() != null) {
        if (iter.offset() >= i) break;
        previous = iter.offset();
    }
    return previous;
}

fn nextBoundary(content: []const u8, i: usize) usize {
    var iter = gpui.GraphemeIterator.init(content) catch unreachable;
    while (iter.next() != null) if (iter.offset() > i) return iter.offset();
    return content.len;
}

// Both conversions round up when an IME places an endpoint inside a scalar.
fn convert(content: []const u8, offset: usize, comptime from_utf16: bool) usize {
    var iter = (std.unicode.Utf8View.init(content) catch unreachable).iterator();
    var units: usize = 0;
    while ((if (from_utf16) units else iter.i) < offset) {
        const scalar = iter.nextCodepoint() orelse break;
        units += if (scalar > 0xffff) @as(usize, 2) else 1;
    }
    return if (from_utf16) iter.i else units;
}
fn fromUtf16(content: []const u8, range: Range) gpui.ByteRange {
    const start = convert(content, range.start, true);
    return .{ .start = start, .end = @max(start, convert(content, range.end, true)) };
}

fn splice(a: Allocator, content: []const u8, start: usize, end: usize, insert: []const u8) !gpui.SharedString {
    const bytes = try std.mem.concat(a, u8, &.{ content[0..start], insert, content[end..] });
    defer a.free(bytes);
    return gpui.SharedString.init(a, bytes);
}

/// State is scoped to an editor. Several editors can observe the same value.
pub const Editor = struct {
    const Cx = gpui.Context(Editor);
    value: Value,
    focus_handle: gpui.FocusHandle,
    cursor: usize = 0,
    cursor_visible: bool = false,
    blink_task: ?gpui.Task(void) = null,
    focus_sub: gpui.Subscription,
    value_sub: gpui.Subscription,

    pub fn deinit(self: *Editor) void {
        self.stopBlink();
        self.focus_sub.deinit();
        self.value_sub.deinit();
        self.focus_handle.deinit();
        self.value.deinit();
    }
    pub fn focusHandle(self: *const Editor, _: *const App) gpui.FocusHandle {
        return self.focus_handle.clone();
    }
    pub fn text(self: *const Editor, cx: *const App) gpui.SharedString {
        return self.value.read(cx).clone();
    }
    /// Seed an independent editor with a borrowed UTF-8 string.
    pub fn init(seed: []const u8, w: *Window, cx: *Cx) !Editor {
        var initial = try gpui.SharedString.init(cx.app.allocator, seed);
        var value = cx.app.create(initial) catch |err| {
            initial.deinit();
            return err;
        };
        defer value.deinit();
        return over(&value, w, cx);
    }
    /// Retain an existing value and observe external writes to it.
    pub fn over(value: *const Value, w: *Window, cx: *Cx) !Editor {
        var owned = try value.clone();
        errdefer owned.deinit();
        var focus = try cx.app.focusHandle();
        errdefer focus.deinit();
        var subscription = try cx.observe(value, valueChanged);
        errdefer subscription.deinit();
        const watch = try cx.app.allocator.create(FocusWatch);
        watch.* = .{ .app = cx.app, .target = cx.weakEntity(), .id = focus.id };
        var pending = w.focus_state.newFocusListener(.{ .context = watch, .callback = .{ .any = FocusWatch.event }, .release = FocusWatch.drop }) catch |err| {
            FocusWatch.drop(watch);
            return err;
        };
        pending.activate();
        return .{ .value = owned, .focus_handle = focus, .focus_sub = pending.subscription, .value_sub = subscription };
    }

    const FocusWatch = struct {
        app: *App,
        target: gpui.WeakEntity(Editor),
        id: gpui.FocusId,
        fn drop(raw: ?*anyopaque) void {
            const self: *FocusWatch = @ptrCast(@alignCast(raw.?));
            self.target.deinit();
            self.app.allocator.destroy(self);
        }
        fn event(raw: ?*anyopaque, change: gpui.WindowFocusEvent, _: *gpui.WindowFocus) bool {
            const self: *FocusWatch = @ptrCast(@alignCast(raw.?));
            const gain = change.gainedFocus(self.id);
            if (!gain and !change.lostFocus(self.id)) return true;
            const app = self.app;
            self.target.update(app, if (gain) &focused else &blurred) catch |err| {
                if (err == error.EntityReleased) return false;
                app.recordEffectError(err);
            };
            return true;
        }
        fn focused(self: *Editor, cx: *Cx) anyerror!void {
            try self.startBlink(cx);
            cx.notify();
        }
        fn blurred(self: *Editor, cx: *Cx) anyerror!void {
            self.stopBlink();
            cx.notify();
        }
    };

    fn valueChanged(self: *Editor, value: *const Value, cx: *Cx) void {
        self.cursor = clamp(value.read(cx.app).asStr(), self.cursor);
        cx.notify();
    }
    fn blink(self: *Editor, cx: *Cx) void {
        self.cursor_visible = !self.cursor_visible;
        cx.notify();
    }
    fn startBlink(self: *Editor, cx: *Cx) !void {
        if (cx.app.hasGlobal(FixedTime)) {
            self.cursor_visible = true;
            return;
        }
        const task = try ui.repeat(Editor, cx, .fromMilliseconds(500), blink);
        self.stopBlink();
        self.blink_task = task;
        self.cursor_visible = true;
    }
    fn stopBlink(self: *Editor) void {
        if (self.blink_task) |*task| task.deinitOnOwner();
        self.blink_task = null;
        self.cursor_visible = false;
    }

    fn replace(self: *Editor, start: usize, end: usize, insert: []const u8, w: *Window, cx: *Cx) !void {
        const content = self.value.read(cx.app).asStr();
        const next = try splice(cx.app.allocator, content, start, end, insert);
        try self.value.write(cx.app, next);
        self.cursor = start + insert.len;
        w.notifyTextInputChanged(&self.focus_handle);
        cx.notify();
        // The edit has committed. Reporting a failed insertion here could
        // cause the platform to retry it and insert the same text twice.
        self.startBlink(cx) catch |err| cx.app.recordEffectError(err);
    }

    pub fn selectedTextRange(self: *Editor, _: bool, _: *Window, cx: *Cx) ?gpui.UTF16Selection {
        const content = self.value.read(cx.app).asStr();
        return .{ .range = .caret(convert(content, clamp(content, self.cursor), false)) };
    }
    pub fn textForRange(self: *Editor, a: Allocator, requested: Range, actual: *?Range, _: *Window, cx: *Cx) Allocator.Error!?[]u8 {
        const content = self.value.read(cx.app).asStr();
        const bytes = fromUtf16(content, requested);
        actual.* = .init(convert(content, bytes.start, false), convert(content, bytes.end, false));
        return try a.dupe(u8, content[bytes.start..bytes.end]);
    }
    pub fn replaceTextInRange(self: *Editor, requested: ?Range, insert: []const u8, w: *Window, cx: *Cx) Allocator.Error!void {
        const content = self.value.read(cx.app).asStr();
        const cursor = clamp(content, self.cursor);
        const range = if (requested) |r| fromUtf16(content, r) else gpui.ByteRange{ .start = cursor, .end = cursor };
        self.replace(range.start, range.end, insert, w, cx) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => cx.app.recordEffectError(err),
        };
    }
    // This example commits marked text immediately and has only a caret.
    pub fn replaceAndMarkTextInRange(self: *Editor, requested: ?Range, insert: []const u8, _: ?Range, w: *Window, cx: *Cx) Allocator.Error!void {
        try self.replaceTextInRange(requested, insert, w, cx);
    }
    pub fn markedTextRange(_: *Editor, _: *Window, _: *Cx) ?Range {
        return null;
    }
    pub fn unmarkText(_: *Editor, _: *Window, _: *Cx) void {}
    pub fn boundsForRange(_: *Editor, _: Range, _: Bounds, _: *Window, _: *Cx) ?Bounds {
        return null;
    }
    pub fn characterIndexForPoint(_: *Editor, _: ui.Point, _: *Window, _: *Cx) ?usize {
        return null;
    }

    pub fn render(_: *Editor, _: *Window, cx: *Cx) !EditorText {
        return .{ .editor = try cx.entity() };
    }
};

const EditorText = struct {
    editor: Handle,
    pub const RequestLayoutState = void;
    pub const PrepaintState = struct {
        lines: std.ArrayList(gpui.ShapedLine) = .empty,
        caret: ?gpui.PaintQuad = null,
        pub fn deinit(self: *@This(), a: Allocator) void {
            for (self.lines.items) |*line| line.deinit();
            self.lines.deinit(a);
        }
    };
    pub fn deinit(self: *EditorText) void {
        self.editor.deinit();
    }
    pub fn requestLayout(self: *EditorText, _: ?*const gpui.GlobalElementId, _: anytype, w: *Window, cx: *App) !Window.E.LayoutRequest(void) {
        const content = self.editor.read(cx).value.read(cx).asStr();
        const count = std.mem.countScalar(u8, content, '\n') + 1;
        const height = w.lineHeight().value * @as(f32, @floatFromInt(count));
        const style = gpui.styled(gpui.StyleRefinement{}).wFull().h(px(height)).finish().resolve();
        return .{ .layout_id = try w.requestLayout(style, &.{}, cx), .state = {} };
    }
    pub fn prepaint(self: *EditorText, _: ?*const gpui.GlobalElementId, _: anytype, bounds: Bounds, _: *void, w: *Window, cx: *App) !PrepaintState {
        const editor = self.editor.read(cx);
        const content = editor.value.read(cx).asStr();
        const cursor = clamp(content, editor.cursor);
        const show = editor.cursor_visible and w.isFocused(editor.focus_handle.id);
        const style = w.textStyle();
        var state = PrepaintState{};
        errdefer state.deinit(cx.allocator);
        var lines = std.mem.splitScalar(u8, if (content.len == 0) "Type here..." else content, '\n');
        var start: usize = 0;
        while (lines.next()) |line| {
            const run = gpui.TextRun{ .font = style.font(), .len = line.len, .color = if (content.len == 0) gpui.hsla(0, 0, 0.5, 0.5) else style.color };
            try state.lines.ensureUnusedCapacity(cx.allocator, 1);
            const shaped = try w.textSystem().shapeLine(line, style.font_size.toPixels(w.remSize()), &.{run}, null);
            state.lines.appendAssumeCapacity(shaped);
            if (show and cursor >= start and cursor <= start + line.len) {
                const x = if (content.len == 0) 0 else shaped.layout.xForIndex(cursor - start).value;
                const y = w.lineHeight().value * @as(f32, @floatFromInt(state.lines.items.len - 1));
                state.caret = gpui.fill(.{ .origin = .init(px(bounds.left().value + x), px(bounds.top().value + y)), .size = .init(px(1.5), w.lineHeight()) }, style.color);
            }
            start += line.len + 1;
        }
        return state;
    }
    pub fn paint(self: *EditorText, _: ?*const gpui.GlobalElementId, _: anytype, bounds: Bounds, _: *void, state: *PrepaintState, w: *Window, cx: *App) !void {
        const editor = self.editor.read(cx);
        var handler = gpui.ElementInputHandler(Editor).init(bounds, try self.editor.clone());
        const boxed = Window.InputHandler.init(cx.allocator, handler) catch |err| {
            handler.deinit();
            return err;
        };
        try w.handleInput(&editor.focus_handle, boxed);
        const height = w.lineHeight();
        for (state.lines.items, 0..) |*line, i| {
            const y = bounds.top().value + height.value * @as(f32, @floatFromInt(i));
            try line.paint(.init(bounds.left(), px(y)), height, .left, null, w);
        }
        if (state.caret) |caret| try w.paintQuad(caret);
    }
};

test "replacement cleans up failed allocations and rejects malformed UTF-8" {
    const Case = struct {
        fn run(a: Allocator) !void {
            var result = try splice(a, "before 👋 after", 7, 11, "a much longer phrase");
            defer result.deinit();
            try std.testing.expectEqualStrings("before a much longer phrase after", result.asStr());
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
    try std.testing.expectError(error.InvalidUtf8, splice(std.testing.allocator, "abc", 1, 2, "\xff"));
}

test "UTF-16 offsets clamp at the end and round partial scalars forward" {
    const text = "a🦀日";
    for ([_]usize{ 0, 1, 5, 5, 8, 8 }, 0..) |expected, i| try std.testing.expectEqual(expected, convert(text, i, true));
    for ([_]usize{ 0, 1, 3, 3, 3, 3, 4, 4, 4, 4 }, 0..) |expected, i| try std.testing.expectEqual(expected, convert(text, i, false));
    try std.testing.expectEqual(3, clamp("日本", 5));
}

test "extended graphemes move as units in both directions" {
    const parts = [_][]const u8{ "e\u{301}", "🇺🇸", "👩‍👩‍👦", "\r\n", "한" };
    const text = "e\u{301}🇺🇸👩‍👩‍👦\r\n한";
    var start: usize = 0;
    for (parts) |part| {
        const end = start + part.len;
        try std.testing.expectEqual(end, nextBoundary(text, start));
        try std.testing.expectEqual(start, previousBoundary(text, end));
        start = end;
    }
}
