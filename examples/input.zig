//! Single-line editor from GPUI examples/input.rs at 8033604e6b36, Apache-2.0.
//! Selection is stored in UTF-8 bytes. Platform callbacks use UTF-16 offsets,
//! while the keyboard steps across extended grapheme clusters.
const std = @import("std");
const gpui = @import("zgpui");
const tabs = @import("tab_stop.zig");
const App = gpui.App;
const Window = gpui.Window;
const Allocator = std.mem.Allocator;
const Div = gpui.Div(Window);
const div = gpui.div;
const px = gpui.px;
const Point = gpui.Point(gpui.Pixels);
const Bounds = gpui.Bounds(gpui.Pixels);
const Range = gpui.UTF16Range;

const Bytes = struct {
    start: usize,
    end: usize,

    fn caret(index: usize) Bytes {
        return .{ .start = index, .end = index };
    }
    fn empty(self: Bytes) bool {
        return self.start == self.end;
    }
    fn fromUtf16(text: []const u8, range: Range) Bytes {
        const start = offset(.utf16, text, range.start);
        return .{ .start = start, .end = @max(start, offset(.utf16, text, range.end)) };
    }
    fn toUtf16(self: Bytes, text: []const u8) Range {
        return .init(offset(.utf8, text, self.start), offset(.utf8, text, self.end));
    }
};

// Both directions clamp beyond the end and round a split scalar up. All
// insertion paths validate UTF-8 before bytes can enter the editor.
fn offset(comptime from: enum { utf8, utf16 }, text: []const u8, target: usize) usize {
    var bytes: usize = 0;
    var units: usize = 0;
    while (bytes < text.len and (if (from == .utf8) bytes else units) < target) {
        const size = std.unicode.utf8ByteSequenceLength(text[bytes]) catch unreachable;
        bytes += size;
        units += if (size == 4) @as(usize, 2) else 1;
    }
    return if (from == .utf8) units else bytes;
}

fn boundary(text: []const u8, index: usize, forward: bool) usize {
    var it = gpui.GraphemeIterator.init(text) catch unreachable;
    var previous: usize = 0;
    while (it.next() != null) {
        const after = it.offset();
        if (forward and after > index) return after;
        if (!forward and after >= index) return previous;
        previous = after;
    }
    return previous;
}

const Command = enum { Backspace, Delete, Left, Right, SelectLeft, SelectRight, SelectAll, Paste, Copy, Cut, Home, End, ShowCharacterPalette };
const bindings = .{
    .{ "backspace", Command.Backspace },   .{ "delete", Command.Delete },
    .{ "left", Command.Left },             .{ "right", Command.Right },
    .{ "shift-left", Command.SelectLeft }, .{ "shift-right", Command.SelectRight },
    .{ "cmd-a", Command.SelectAll },       .{ "cmd-v", Command.Paste },
    .{ "cmd-c", Command.Copy },            .{ "cmd-x", Command.Cut },
    .{ "home", Command.Home },             .{ "end", Command.End },
} ++ (if (@import("builtin").os.tag == .macos) .{.{ "ctrl-cmd-space", Command.ShowCharacterPalette }} else .{});
fn Action(comptime op: Command) type {
    return gpui.UnitAction("text_input::" ++ @tagName(op));
}
const Quit = gpui.UnitAction("text_input::Quit");

const Line = struct {
    allocator: Allocator,
    bounds: Bounds,
    font: gpui.Font,
    size: gpui.Pixels,
    shaped: gpui.ShapedLine,

    pub fn deinit(self: *Line) void {
        self.shaped.deinit();
        self.font.deinit(self.allocator);
    }

    fn region(layout: anytype, bounds: Bounds, bytes: Bytes) Bounds {
        return .fromCorners(gpui.point(bounds.left().add(layout.xForIndex(bytes.start)), bounds.top()), gpui.point(bounds.left().add(layout.xForIndex(bytes.end)), bounds.bottom()));
    }
};

const TextInput = struct {
    const Cx = gpui.Context(TextInput);
    allocator: Allocator,
    focus_handle: gpui.FocusHandle,
    content: []u8 = &.{},
    placeholder: []const u8 = "Type here...",
    selected: Bytes = .caret(0),
    reversed: bool = false,
    marked: ?Bytes = null,
    last: ?Line = null,
    selecting: bool = false,

    pub fn deinit(self: *TextInput) void {
        if (self.last) |*line| line.deinit();
        self.allocator.free(self.content);
        self.focus_handle.deinit();
    }

    fn cursor(self: *const TextInput) usize {
        return if (self.reversed) self.selected.start else self.selected.end;
    }
    fn move(self: *TextInput, index: usize, extend: bool, w: *Window, cx: *Cx) void {
        const anchor = if (!extend) index else if (self.reversed) self.selected.end else self.selected.start;
        // GPUI flips direction when the moving endpoint crosses the
        // anchor. Merely reaching the anchor preserves the IME direction.
        self.reversed = index < anchor or (extend and index == anchor and self.reversed);
        self.selected = .{ .start = @min(index, anchor), .end = @max(index, anchor) };
        w.notifyTextSelectionChanged(&self.focus_handle);
        cx.notify();
    }

    fn changed(self: *TextInput, w: *Window, cx: *Cx) void {
        w.notifyTextInputChanged(&self.focus_handle);
        cx.notify();
    }
    // Mouse input and IME geometry queries may both arrive between an
    // edit and the next frame. Shape the current content at the last size.
    fn refreshLayout(self: *const TextInput, line: *const Line, w: *Window) !*gpui.LineRef {
        var buffer: [3]gpui.TextRun = undefined;
        const parts = self.runs(&buffer, .{ .len = self.content.len, .font = line.font, .color = gpui.black() });
        return w.textSystem().layoutLine(self.content, line.size, parts, null);
    }

    fn hit(self: *const TextInput, position: Point, w: *Window) !usize {
        if (self.content.len == 0) return 0;
        const line = self.last orelse return 0;
        if (position.y.value < line.bounds.top().value) return 0;
        if (position.y.value > line.bounds.bottom().value) return self.content.len;
        const x = position.x.sub(line.bounds.left());
        if (std.mem.eql(u8, line.shaped.text, self.content)) return line.shaped.layout.closestIndexForX(x);
        const current = try self.refreshLayout(&line, w);
        defer current.release();
        return current.layout.closestIndexForX(x);
    }
    fn down(self: *TextInput, event: *const gpui.MouseDownEvent, w: *Window, cx: *Cx) !void {
        try w.focus(&self.focus_handle, cx.app);
        w.requestVirtualKeyboard();
        const index = try self.hit(event.position, w);
        self.selecting = true;
        self.move(index, event.modifiers.shift, w, cx);
    }
    fn up(self: *TextInput, _: *const gpui.MouseUpEvent, _: *Window, _: *Cx) !void {
        self.selecting = false;
    }
    fn drag(self: *TextInput, event: *const gpui.MouseMoveEvent, w: *Window, cx: *Cx) !void {
        if (self.selecting) self.move(try self.hit(event.position, w), true, w, cx);
    }
    fn command(comptime op: Command) type {
        return struct {
            fn run(self: *TextInput, _: *const Action(op), w: *Window, cx: *Cx) !void {
                switch (op) {
                    .Left, .Right, .SelectLeft, .SelectRight => {
                        const forward = op == .Right or op == .SelectRight;
                        const extend = op == .SelectLeft or op == .SelectRight;
                        const next = if (extend or self.selected.empty()) boundary(self.content, self.cursor(), forward) else if (forward) self.selected.end else self.selected.start;
                        self.move(next, extend, w, cx);
                    },
                    .Home, .End => self.move(if (op == .Home) 0 else self.content.len, false, w, cx),
                    .SelectAll => {
                        self.move(0, false, w, cx);
                        self.move(self.content.len, true, w, cx);
                    },
                    .Backspace, .Delete => {
                        if (self.selected.empty()) {
                            const next = boundary(self.content, self.cursor(), op == .Delete);
                            if (next == self.cursor()) {
                                w.playSystemBell();
                                return;
                            }
                            self.move(next, true, w, cx);
                        }
                        try self.replaceTextInRange(null, "", w, cx);
                    },
                    .Paste => {
                        var item = cx.app.readClipboard(.standard) orelse return;
                        defer item.deinit();
                        const text = try item.text(self.allocator) orelse return;
                        defer self.allocator.free(text);
                        std.mem.replaceScalar(u8, text, '\n', ' ');
                        try self.replaceTextInRange(null, text, w, cx);
                    },
                    .Copy, .Cut => {
                        if (self.selected.empty()) return;
                        const text = self.content[self.selected.start..self.selected.end];
                        cx.app.writeClipboard(.standard, try gpui.ClipboardItem.newString(self.allocator, text));
                        if (op == .Cut) try self.replaceTextInRange(null, "", w, cx);
                    },
                    .ShowCharacterPalette => w.showCharacterPalette(),
                }
            }
        };
    }

    pub fn textForRange(self: *TextInput, a: Allocator, r: Range, adjusted: *?Range, _: *Window, _: *Cx) Allocator.Error!?[]u8 {
        const bytes = Bytes.fromUtf16(self.content, r);
        adjusted.* = bytes.toUtf16(self.content);
        return try a.dupe(u8, self.content[bytes.start..bytes.end]);
    }
    pub fn selectedTextRange(self: *TextInput, _: bool, _: *Window, _: *Cx) ?gpui.UTF16Selection {
        return .{ .range = self.selected.toUtf16(self.content), .reversed = self.reversed };
    }
    pub fn setSelectedTextRange(self: *TextInput, r: Range, w: *Window, cx: *Cx) void {
        self.selected = Bytes.fromUtf16(self.content, r);
        self.reversed = false;
        w.notifyTextSelectionChanged(&self.focus_handle);
        cx.notify();
    }
    pub fn textLengthUtf16(self: *TextInput, _: *Window, _: *Cx) ?usize {
        return offset(.utf8, self.content, self.content.len);
    }
    pub fn markedTextRange(self: *TextInput, _: *Window, _: *Cx) ?Range {
        return (self.marked orelse return null).toUtf16(self.content);
    }
    pub fn unmarkText(self: *TextInput, w: *Window, cx: *Cx) void {
        self.marked = null;
        self.changed(w, cx);
    }
    pub fn replaceTextInRange(self: *TextInput, r: ?Range, text: []const u8, w: *Window, cx: *Cx) Allocator.Error!void {
        try self.replace(r, text, false, null, w, cx);
    }
    pub fn replaceAndMarkTextInRange(self: *TextInput, r: ?Range, text: []const u8, selection: ?Range, w: *Window, cx: *Cx) Allocator.Error!void {
        try self.replace(r, text, true, selection, w, cx);
    }

    fn replace(self: *TextInput, r: ?Range, text: []const u8, mark: bool, selection: ?Range, w: *Window, cx: *Cx) Allocator.Error!void {
        if (!std.unicode.utf8ValidateSlice(text)) return;
        const old = if (r) |range| Bytes.fromUtf16(self.content, range) else self.marked orelse self.selected;
        const next = try std.mem.concat(self.allocator, u8, &.{ self.content[0..old.start], text, self.content[old.end..] });
        const local = if (selection) |range| Bytes.fromUtf16(text, range) else Bytes.caret(text.len);
        self.selected = .{ .start = old.start + local.start, .end = old.start + local.end };
        self.reversed = false;
        self.marked = if (mark and text.len != 0) .{ .start = old.start, .end = old.start + text.len } else null;
        self.allocator.free(self.content);
        self.content = next;
        self.changed(w, cx);
    }

    fn runs(self: *const TextInput, buffer: *[3]gpui.TextRun, base: gpui.TextRun) []const gpui.TextRun {
        const mark = self.marked orelse {
            buffer[0] = base;
            return buffer[0..1];
        };
        buffer.* = .{ base.withLen(mark.start), base.withLen(mark.end - mark.start), base.withLen(base.len - mark.end) };
        buffer[1].underline = .{ .color = base.color, .thickness = px(1), .wavy = false };
        return buffer[@intFromBool(mark.start == 0)..if (mark.end == base.len) @as(usize, 2) else 3];
    }

    pub fn boundsForRange(self: *TextInput, r: Range, bounds: Bounds, w: *Window, _: *Cx) ?Bounds {
        if (self.content.len == 0) return .{ .origin = bounds.origin, .size = gpui.size(px(0), bounds.size.height) };
        const line = self.last orelse return null;
        const bytes = Bytes.fromUtf16(self.content, r);
        if (std.mem.eql(u8, line.shaped.text, self.content)) return Line.region(line.shaped.layout, bounds, bytes);
        const refreshed = self.refreshLayout(&line, w) catch return null;
        defer refreshed.release();
        return Line.region(&refreshed.layout, bounds, bytes);
    }
    pub fn selectionBoundsForRange(self: *TextInput, a: Allocator, r: Range, bounds: Bounds, w: *Window, cx: *Cx) Allocator.Error![]Bounds {
        const box = self.boundsForRange(r, bounds, w, cx) orelse return &.{};
        return a.dupe(Bounds, &.{box});
    }
    pub fn characterIndexForPoint(self: *TextInput, p: Point, _: *Window, _: *Cx) ?usize {
        const line = self.last orelse return null;
        const point = line.bounds.localize(p) orelse return null;
        if (!std.mem.eql(u8, line.shaped.text, self.content)) return null;
        return offset(.utf8, self.content, line.shaped.layout.closestIndexForX(point.x));
    }

    const Prepared = struct {
        input: gpui.Entity(TextInput),
        line: ?Line,
        selected: Bytes,
        pub fn deinit(self: *Prepared) void {
            self.input.deinit();
            if (self.line) |*line| line.deinit();
        }
        pub fn call(self: *Prepared, editor: *TextInput, _: *Cx) void {
            if (editor.last) |*old| old.deinit();
            editor.last = self.line;
            self.line = null;
        }
    };
    const Prepare = struct {
        input: gpui.Entity(TextInput),
        pub fn deinit(self: *Prepare) void {
            self.input.deinit();
        }
        pub fn call(self: *Prepare, bounds: Bounds, w: *Window, cx: *App) !Prepared {
            const editor = self.input.read(cx);
            const style = w.textStyle();
            const placeholder = editor.content.len == 0;
            const text = if (placeholder) editor.placeholder else editor.content;
            const color = if (placeholder) gpui.hsla(0, 0, 0, 0.2) else style.color;
            var font = try style.font().clone(cx.allocator);
            errdefer font.deinit(cx.allocator);
            const size = style.font_size.toPixels(w.remSize());
            var buffer: [3]gpui.TextRun = undefined;
            const parts = editor.runs(&buffer, .{ .len = text.len, .font = font, .color = color });
            var shaped = try w.textSystem().shapeLine(text, size, parts, null);
            errdefer shaped.deinit();
            return .{ .input = try self.input.clone(), .selected = editor.selected, .line = .{ .allocator = cx.allocator, .bounds = bounds, .shaped = shaped, .font = font, .size = size } };
        }
    };

    fn draw(bounds: Bounds, state: Prepared, w: *Window, cx: *App) !void {
        var prepared = state;
        defer prepared.deinit();
        const focus = &prepared.input.read(cx).focus_handle;
        var adapter = gpui.ElementInputHandler(TextInput).init(bounds, try prepared.input.clone());
        const handler = Window.InputHandler.init(cx.allocator, adapter) catch |err| {
            adapter.deinit();
            return err;
        };
        try w.handleInput(focus, handler);
        const line = &prepared.line.?.shaped;
        const region = Line.region(line.layout, bounds, prepared.selected);
        if (!prepared.selected.empty()) try w.paintQuad(gpui.fill(region, gpui.rgba(0x3311ff30)));
        try line.paint(bounds.origin, w.lineHeight(), .left, null, w);
        if (prepared.selected.empty() and w.isFocused(focus.id)) {
            const caret = Bounds{ .origin = region.origin, .size = gpui.size(px(2), bounds.size.height) };
            try w.paintQuad(gpui.fill(caret, gpui.blue()));
        }
        try prepared.input.update(cx, &prepared);
    }
    pub fn render(self: *TextInput, _: *Window, cx: *Cx) !Div {
        const a = cx.app.allocator;
        var root = (try div(Window, a)).id("editor").flex().keyContext("TextInput").trackFocus(&self.focus_handle).cursorText();
        errdefer root.deinit();
        inline for (bindings) |binding| {
            const op = binding[1];
            root = root.onAction(Action(op), tabs.listen(cx, command(op).run));
        }
        root = root.onMouseDown(.left, tabs.listen(cx, down))
            .onMouseUp(.left, tabs.listen(cx, up)).onMouseUpOut(.left, tabs.listen(cx, up))
            .onMouseMove(tabs.listen(cx, drag)).bg(gpui.rgb(0xeeeeee)).lineHeight(px(30)).textSize(px(24));
        var field = (try div(Window, a)).h(px(38)).wFull().p(px(4)).bg(gpui.white());
        errdefer field.deinit();
        const canvas = try gpui.canvas(Window, a, Prepare{ .input = try cx.entity() }, draw);
        return root.child(field.child(canvas.wFull().h(px(30))));
    }
};

const Example = struct {
    const Cx = gpui.Context(Example);
    const Handle = gpui.WindowHandle(Example);
    allocator: Allocator,
    input: gpui.Entity(TextInput),
    focus: gpui.FocusHandle,
    recent: std.ArrayList(gpui.Keystroke) = .empty,

    fn make(w: *Window, cx: *App) !gpui.Entity(Example) {
        var focus = try cx.focusHandle();
        errdefer focus.deinit();
        var editor = TextInput{ .allocator = cx.allocator, .focus_handle = try cx.focusHandle() };
        var input = cx.create(editor) catch |err| {
            editor.deinit();
            return err;
        };
        errdefer input.deinit();
        try w.focus(&input.read(cx).focus_handle, cx);
        return cx.create(Example{ .allocator = cx.allocator, .focus = focus, .input = input });
    }

    fn clear(self: *Example) void {
        for (self.recent.items) |*stroke| stroke.deinit(self.allocator);
        self.recent.clearRetainingCapacity();
    }
    pub fn deinit(self: *Example) void {
        self.clear();
        self.recent.deinit(self.allocator);
        self.focus.deinit();
        self.input.deinit();
    }
    const Record = struct {
        stroke: gpui.Keystroke,
        pub fn call(self: *Record, view: *Example, cx: *Cx) !void {
            try view.recent.ensureUnusedCapacity(view.allocator, 1);
            view.recent.appendAssumeCapacity(try self.stroke.clone(view.allocator));
            cx.notify();
        }
    };
    const Observe = struct {
        handle: Handle,
        pub fn call(self: *Observe, event: *const gpui.KeystrokeEvent, w: *Window, cx: *App) !void {
            if (!self.handle.erase().eql(w.windowHandle() orelse return)) return;
            var root = try w.root(Example) orelse return error.MissingRoot;
            defer root.deinit();
            var record = Record{ .stroke = event.keystroke };
            try root.update(cx, &record);
        }
    };

    const LayoutChange = struct {
        handle: Handle,
        pub fn call(self: *LayoutChange, cx: *App) !void {
            if (!self.handle.isOpen(cx)) return;
            var root = try self.handle.entity(cx);
            defer root.deinit();
            cx.notify(root.entityId());
        }
    };
    const Reset = struct {
        window: *Window,
        pub fn call(self: *Reset, editor: *TextInput, cx: *TextInput.Cx) void {
            editor.allocator.free(editor.content);
            editor.content = &.{};
            editor.selected = .caret(0);
            editor.reversed = false;
            editor.marked = null;
            editor.selecting = false;
            if (editor.last) |*line| line.deinit();
            editor.last = null;
            editor.changed(self.window, cx);
        }
    };
    fn reset(self: *Example, _: *const gpui.MouseUpEvent, w: *Window, cx: *Cx) !void {
        self.clear();
        var request = Reset{ .window = w };
        try self.input.update(cx.app, &request);
        cx.notify();
    }
    fn quit(_: *Example, _: *const Quit, _: *Window, cx: *Cx) !void {
        cx.app.quit();
    }
    fn hover(style: gpui.StyleRefinement) gpui.StyleRefinement {
        return gpui.styled(style).bg(gpui.yellow().blend(gpui.opaqueGrey(0.5, 0.5))).cursorPointer().finish();
    }
    fn label(a: Allocator, comptime fmt: []const u8, args: anytype) !gpui.SharedString {
        const value = try std.fmt.allocPrint(a, fmt, args);
        defer a.free(value);
        return gpui.SharedString.init(a, value);
    }
    pub fn render(self: *Example, _: *Window, cx: *Cx) !Div {
        const a = self.allocator;
        var root = (try div(Window, a)).id("app").bg(gpui.rgb(0xaaaaaa)).trackFocus(&self.focus)
            .onAction(Quit, tabs.listen(cx, quit)).flex().flexCol().sizeFull();
        errdefer root.deinit();
        {
            var bar = (try div(Window, a)).bg(gpui.white()).borderB1().borderColor(gpui.black())
                .flex().flexRow().justifyBetween();
            errdefer bar.deinit();
            // Leave space for Reset even for a long keyboard layout name.
            {
                var name = (try div(Window, a)).flex1().minW0().truncate();
                errdefer name.deinit();
                bar = bar.child(name.child(try label(a, "Keyboard {s}", .{cx.app.keyboardLayout().name})));
            }
            const button = (try div(Window, a)).id("reset").flexShrink0().border1().borderColor(gpui.black()).px2()
                .bg(gpui.yellow()).child("Reset").hover(hover).onMouseUp(.left, tabs.listen(cx, reset));
            root = root.child(bar.child(button));
        }
        root = root.child(try self.input.clone());
        var iter = std.mem.reverseIterator(self.recent.items);
        while (iter.next()) |stroke| {
            const key = try stroke.unparse(a, cx.app.platformInfo().os);
            defer a.free(key);
            const line = if (stroke.key_char) |char| try label(a, "{s} -> \"{s}\"", .{ key, char }) else try label(a, "{s} ", .{key});
            root = root.child(line);
        }
        return root;
    }
};

fn openEditor(cx: *App) !Example.Handle {
    inline for (bindings) |binding| try tabs.bind(cx, binding[0], Action(binding[1]));
    try tabs.bind(cx, "cmd-q", Quit);
    const handle = try cx.openWindow(.{ .window_bounds = .centered(null, gpui.size(px(300), px(300)), cx.platform().displayContext()) }, Example.make);
    var strokes = try cx.observeKeystrokes(Example.Observe{ .handle = handle });
    defer strokes.deinit();
    var changes = try cx.onKeyboardLayoutChange(Example.LayoutChange{ .handle = handle });
    changes.detach();
    strokes.detach();
    return handle;
}

pub fn launch(cx: *App, headless: bool) !void {
    const handle = try openEditor(cx);
    if (!headless) return cx.activate(true);
    try checkEditor(handle, cx);
}

fn checkEditor(handle: Example.Handle, cx: *App) !void {
    const host = try handle.erase().resolve(cx);
    const w = host.window;
    const view = try handle.read(cx);
    var composing: Bounds = undefined;
    const editor = view.input.read(cx);
    if (!host.window.isFocused(editor.focus_handle.id)) return error.ExpectedFocus;
    {
        const owned = host.native.takeInputHandler() orelse return error.MissingInputHandler;
        defer host.native.setInputHandler(owned);
        // Launch already holds the App update lease. Use the installed input
        // handler with this context. Native callbacks acquire their own lease
        // outside launch, covered separately below.
        const field = &(owned.get(Window.PlatformInputHandler) orelse return error.WrongInputHandler).handler;
        const empty = field.boundsForRange(.caret(0), w, cx) orelse return error.MissingCaret;
        if (empty.size.width.value != 0) return error.PlaceholderUsedForCaret;
        try field.replaceTextInRange(null, "A🙂Z", w, cx);
        try field.replaceAndMarkTextInRange(.init(1, 3), "é🙂", .init(1, 3), w, cx);
        if (!std.mem.eql(u8, editor.content, "Aé🙂Z") or !std.meta.eql(editor.selected, Bytes{ .start = 3, .end = 7 })) return error.BadMarkedText;
        try field.replaceAndMarkTextInRange(null, "漢", .caret(1), w, cx);
        if (!std.mem.eql(u8, editor.content, "A漢Z") or !std.meta.eql(editor.selected, Bytes.caret(4))) return error.BadComposition;
        try field.replaceAndMarkTextInRange(null, "", null, w, cx);
        if (!std.mem.eql(u8, editor.content, "AZ") or field.markedTextRange(w, cx) != null) return error.StaleMark;
        try field.replaceTextInRange(.init(0, 2), "e🙂漢", w, cx);
        if (field.textLengthUtf16(w, cx) != 4) return error.IncorrectLength;
        var actual: ?Range = null;
        const sample = try field.textForRange(cx.allocator, .init(2, 99), &actual, w, cx) orelse return error.MissingText;
        defer cx.allocator.free(sample);
        if (!std.mem.eql(u8, sample, "漢") or !std.meta.eql(actual.?, Range.init(3, 4))) return error.IncorrectUtf16Range;
        try field.replaceAndMarkTextInRange(.init(0, 4), "あ", .caret(1), w, cx);
        composing = field.boundsForRange(.caret(1), w, cx) orelse return error.MissingCompositionCaret;
        if (composing.origin.x.value <= empty.origin.x.value) return error.StaleCaret;
    }
    try host.draw(true);
    {
        const owned = host.native.takeInputHandler() orelse return error.LostInputHandler;
        defer host.native.setInputHandler(owned);
        const field = &owned.get(Window.PlatformInputHandler).?.handler;
        const painted = field.boundsForRange(.caret(1), w, cx) orelse return error.MissingCaretAfterDraw;
        if (!std.meta.eql(composing, painted)) return error.DifferentCaretAfterDraw;
        field.unmarkText(w, cx);
        try field.replaceTextInRange(.init(0, 1), "e\u{301}🙂", w, cx);
    }
    try tabs.press(host.window, "shift-left");
    if (!editor.reversed or editor.selected.start != 3 or editor.selected.end != 7) return error.BadShiftLeft;
    try tabs.press(host.window, "backspace");
    try tabs.press(host.window, "backspace");
    if (editor.content.len != 0 or view.recent.items.len != 3) return error.MissingKeystrokes;
    try host.draw(true);
}
test "input forwards native composition, selection, text and action events" {
    try tabs.testLaunch(launch);
}
test "input offsets clamp, round split scalars up and step by grapheme" {
    const expect = std.testing.expectEqual;
    const text = "e🙂漢";
    try expect(Bytes{ .start = 1, .end = 5 }, Bytes.fromUtf16(text, .init(1, 3)));
    try expect(Bytes{ .start = 5, .end = 8 }, Bytes.fromUtf16(text, .init(3, 99)));
    try expect(Range.init(3, 4), (Bytes{ .start = 2, .end = 8 }).toUtf16(text));
    const family = "👩‍👧";
    try expect(family.len, boundary(family ++ "X", 0, true));
    try expect(0, boundary(family ++ "X", family.len, false));
}

// This path runs only against TestPlatform's isolated clipboard. The regular
// headless launch also works on desktops that share the system clipboard.
fn nativeEditor(cx: *App, _: bool) !void {
    const t = std.testing;
    const handle = try openEditor(cx);
    const host = try handle.erase().resolve(cx);
    const w = host.window;
    const root = try handle.read(cx);
    const editor = root.input.read(cx);
    {
        const box = host.native.takeInputHandler().?;
        defer host.native.setInputHandler(box);
        const native = box.get(Window.PlatformInputHandler).?;
        try native.replaceTextInRange(null, "e🙂漢");
        try t.expectEqual(@as(usize, 4), native.textLengthUtf16().?);
        native.setSelectedTextRange(.init(1, 3));
        try t.expectEqual(Bytes{ .start = 1, .end = 5 }, editor.selected);
        try t.expectEqual(Range.init(1, 3), native.selectedTextRange(false).?.range);
        native.setSelectedTextRange(.init(3, 99));
        try t.expectEqual(Bytes{ .start = 5, .end = 8 }, editor.selected);
    }
    try tabs.press(w, "cmd-x");
    try t.expectEqualStrings("e🙂", editor.content);
    try tabs.press(w, "cmd-v");
    try t.expectEqualStrings("e🙂漢", editor.content);
    try tabs.press(w, "cmd-a");
    cx.writeClipboard(.standard, try gpui.ClipboardItem.newString(cx.allocator, "A\nB"));
    try tabs.press(w, "cmd-v");
    try t.expectEqualStrings("A B", editor.content);
    try host.draw(true);
    const bounds = editor.last.?.bounds;
    {
        const box = host.native.takeInputHandler().?;
        defer host.native.setInputHandler(box);
        const native = box.get(Window.PlatformInputHandler).?;
        try t.expectEqual(@as(usize, 0), native.characterIndexForPoint(gpui.point(bounds.left(), bounds.center().y)).?);
        try t.expect(native.characterIndexForPoint(gpui.point(px(-1), px(-1))) == null);
        const long: [10_000]u8 = @splat('a');
        try native.replaceTextInRange(.init(0, 3), &long);
        try t.expect(native.characterIndexForPoint(bounds.center()) == null);
    }
    try host.draw(true);
    {
        const box = host.native.takeInputHandler().?;
        defer host.native.setInputHandler(box);
        const native = box.get(Window.PlatformInputHandler).?;
        const rects = try native.selectionBoundsForRange(cx.allocator, .init(0, 10_000));
        defer cx.allocator.free(rects);
        try t.expectEqual(1, rects.len);
        try t.expect(rects[0].size.width.value > 0);
        try native.replaceTextInRange(.init(0, 10_000), "hello");
    }
    // A typed edit and a pointer press can arrive before another paint.
    // Use the new five-byte line, never an offset in the old 10,000-byte line.
    w.pointer.setHovered(true);
    const right = gpui.point(bounds.right().sub(px(3)), bounds.center().y);
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = right } });
    _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = right } });
    _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = right } });
    try t.expectEqual(Bytes.caret(5), editor.selected);
    try tabs.press(w, "left");
    try tabs.press(w, "shift-left");
    try tabs.press(w, "shift-right");
    try t.expectEqual(Bytes.caret(4), editor.selected);
    {
        const box = host.native.takeInputHandler().?;
        defer host.native.setInputHandler(box);
        const native = box.get(Window.PlatformInputHandler).?;
        try t.expect(native.selectedTextRange(false).?.reversed);
    }
    try tabs.press(w, "shift-right");
    try t.expect(!editor.reversed);
    try t.expectEqual(Bytes{ .start = 4, .end = 5 }, editor.selected);
    try host.draw(true);
    const left = gpui.point(bounds.left(), bounds.center().y);
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = left } });
    _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = left } });
    try t.expect(editor.selecting);
    // Drag into the editor's bottom padding, then release outside.
    const below = gpui.point(left.x, bounds.bottom().add(px(2)));
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = below, .pressed_button = .left } });
    _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = gpui.point(left.x, below.y.add(px(12))) } });
    try t.expectEqual(Bytes{ .start = 0, .end = 5 }, editor.selected);
    try t.expect(!editor.selecting);
    try host.draw(true);
    for (w.scene().quads.items) |quad| {
        if (!quad.background.solid.eql(gpui.yellow())) continue;
        const center = quad.bounds.center();
        const point = gpui.point(px(center.x.value / w.scaleFactor()), px(center.y.value / w.scaleFactor()));
        _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = point } });
        _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = point } });
        _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = point } });
        try t.expectEqual(0, root.recent.items.len);
        try t.expectEqual(0, editor.content.len);
        try t.expect(editor.marked == null);
        try t.expectEqual(Bytes.caret(0), editor.selected);
        return;
    }
    return error.MissingResetButton;
}

test "native input callbacks handle long selections, clipboard, mouse drag and reset" {
    try tabs.testLaunch(nativeEditor);
}
