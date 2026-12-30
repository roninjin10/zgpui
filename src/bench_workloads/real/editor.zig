//! Editor, deferred completion menu and split panes. Zig rewrite under
//! Apache-2.0 of crates/gpui_platform/benches/realistic_ui.rs in
//! zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const ui = @import("common.zig");
const chrome = @import("chrome.zig");
const model = @import("model.zig");
const t = chrome.Theme;
const Window = ui.Window;
const App = ui.App;
const Context = ui.Context;
const Entity = ui.Entity;
const Div = ui.Div;
const div = ui.div;
const px = ui.px;
const icon = chrome.icon;
const iconButton = chrome.iconButton;
const StyledText = @import("../../text.zig").StyledText;
const relative = @import("../../geometry.zig").relative;
const Allocator = std.mem.Allocator;
const StatusBar = chrome.StatusBar;
const font_size: f32 = 15;
const line_height: f32 = 24;
fn float(n: usize) f32 {
    return @floatFromInt(n);
}

pub const Editor = struct {
    a: Allocator,
    lines: []model.Line,
    scroll_top: usize = 120,
    cursor: chrome.Cursor = .{},
    cursor_visible: bool = true,
    show_completions: bool = false,
    completion_query: std.ArrayList(u8) = .empty,
    untyped_line: ?struct { row: usize, line: model.Line } = null,
    edits: usize = 0,
    scrolls: usize = 0,
    size: f32 = font_size,
    status_bar: Entity(StatusBar),

    pub fn init(a: Allocator, seed: u64, status: *const Entity(StatusBar)) !Editor {
        const lines = try model.file(a, seed);
        errdefer model.freeLines(a, lines);
        return .{ .a = a, .lines = lines, .status_bar = try status.clone() };
    }
    pub fn deinit(self: *Editor) void {
        self.status_bar.deinit();
        self.completion_query.deinit(self.a);
        if (self.untyped_line) |*saved| saved.line.deinit(self.a);
        model.freeLines(self.a, self.lines);
    }
    fn lineHeight(self: *const Editor) f32 {
        return self.size * (line_height / font_size);
    }
    fn visibleLineCount(self: *const Editor, w: *Window) usize {
        return @intFromFloat(@ceil(w.viewportSize().height.value / self.lineHeight()));
    }
    pub fn scrollDown(self: *Editor, w: *Window) void {
        const visible = self.visibleLineCount(w);
        self.scroll_top = (self.scroll_top + 3) % (self.lines.len - visible);
        self.scrolls += 1;
    }
    /// Undo a whole burst, including its mutated highlight ranges.
    pub fn startTypingBurst(self: *Editor, row: usize) void {
        if (self.untyped_line) |saved| {
            self.lines[saved.row].deinit(self.a);
            self.lines[saved.row] = saved.line;
            self.untyped_line = null;
        }
        self.cursor = .{ .row = row };
        self.completion_query.clearRetainingCapacity();
    }
    pub fn typeCharacter(self: *Editor, ch: u8, ctx: *Context(Editor)) !void {
        const row = self.cursor.row;
        const line = &self.lines[row];
        try self.completion_query.ensureUnusedCapacity(self.a, 1);
        if (self.untyped_line == null) self.untyped_line = .{ .row = row, .line = try line.clone(self.a) };
        try line.insert(self.a, self.cursor.column, ch);
        self.edits += 1;
        self.cursor.column += 1;
        self.completion_query.appendAssumeCapacity(ch);
        if (self.completion_query.items.len > 6) self.completion_query.clearRetainingCapacity();
        self.show_completions = true;
        self.cursor_visible = true;
        try self.status_bar.update(ctx, &self.cursor);
    }
    pub fn openMenu(self: *Editor, ctx: *Context(Editor)) void {
        self.show_completions = true;
        ctx.notify();
    }
    fn completions(self: *Editor, w: *Window) !Div {
        var menu = (try div(w, @src())).id("completions").w(px(420)).py1().rounded(px(6)).bg(t.elevated)
            .border1().borderColor(t.border_variant).shadowLg().fontFamily(chrome.buffer_font).textSize(px(14)).onMouseDownOut(chrome.down);
        errdefer menu.deinit();
        for (model.completions, 0..) |item, i| {
            const matched = @min(self.completion_query.items.len, item[0].len);
            var row = (try div(w, @src())).id(.{ "completion", i }).flex().itemsCenter().justifyBetween().gap2().h(px(24))
                .px2().mx1().rounded(px(4)).cursorPointer().hover(t.hover);
            errdefer row.deinit();
            if (i == 0) row = row.bg(t.selected);
            row = row.onClick(ui.click).child(try (try StyledText.init(self.a, item[0])).withHighlights(&.{.{
                .start = 0,
                .end = matched,
                .style = .{ .color = t.accent.toHsla(), .font_weight = @import("../../font.zig").FontWeight.BOLD },
            }}));
            row = row.child((try div(w, @src())).overflowHidden().whitespaceNowrap().textColor(t.placeholder).child(item[1]));
            menu = menu.child(row);
        }
        return menu;
    }
    fn gutter(self: *Editor, w: *Window, end: usize) !Div {
        var numbers = (try div(w, @src())).flex().flexCol().flexNone().w(px(64)).pr3().textColor(t.placeholder);
        errdefer numbers.deinit();
        for (self.scroll_top..end) |i| {
            var row = (try div(w, @src())).relative().h(px(self.lineHeight())).flex().justifyEnd();
            errdefer row.deinit();
            if (i == self.cursor.row) row = row.textColor(t.text);
            if (i % 17 == 3) row = row.child((try div(w, @src())).absolute().left0().top0().w(px(3)).hFull().bg(t.modified));
            row = row.child(try ui.format(self.a, "{d}", .{i + 1}));
            numbers = numbers.child(row);
        }
        return numbers;
    }
    fn buffer(self: *Editor, w: *Window, end: usize) !Div {
        var body = (try div(w, @src())).relative().flex().flexCol().flex1().minW0().overflowHidden();
        errdefer body.deinit();
        const height = px(self.lineHeight());
        const x = px(float(self.cursor.column) * 9);
        for (self.scroll_top..end) |i| {
            const line = &self.lines[i];
            var row = (try div(w, @src())).relative().h(height).flexNone().whitespaceNowrap();
            errdefer row.deinit();
            if (i == self.cursor.row) row = row.bg(t.surface);
            if (i >= self.cursor.row -| 2 and i < self.cursor.row)
                row = row.child((try div(w, @src())).absolute().top0().left(px(32)).w(px(260)).hFull().rounded(px(2)).bg(t.selection));
            for (0..line.indent) |level| row = row.child((try div(w, @src())).absolute().top0().left(px(float(level) * 36 + 2)).w(px(1)).hFull().bg(t.indent_guide));
            row = row.child(try line.styled(self.a));
            if (i == self.cursor.row and self.cursor_visible) row = row.child((try div(w, @src())).absolute().top0().left(x).w(px(2)).hFull().bg(t.accent));
            if (i == self.cursor.row and self.show_completions) {
                const anchor = @import("../../anchored.zig").anchored(Window, self.a).position(ui.point(x, height))
                    .snapToWindowWithMargin(px(8)).child(try self.completions(w));
                row = row.child((try @import("../../deferred.zig").deferred(Window, anchor)).withPriority(1));
            }
            body = body.child(row);
        }
        return body;
    }
    fn scrollbar(self: *Editor, w: *Window) !Div {
        var bar = (try div(w, @src())).id("editor-scrollbar").absolute().top0().right0().w(px(14)).hFull().onMouseDown(.left, chrome.down);
        errdefer bar.deinit();
        for (0..24) |marker| bar = bar.child((try div(w, @src())).absolute().right(px(2)).top(relative(float(marker) / 24))
            .w(px(4)).h(px(2)).bg(if (marker % 5 == 0) t.errors else t.modified));
        const fraction = float(self.scroll_top) / float(self.lines.len);
        return bar.child((try div(w, @src())).absolute().right(px(3)).top(relative(fraction)).w(px(8)).h(px(48)).rounded(px(4)).bg(t.border_variant));
    }
    pub fn render(self: *Editor, w: *Window, _: *Context(Editor)) !Div {
        const end = @min(self.scroll_top + self.visibleLineCount(w), self.lines.len);
        var el = (try div(w, @src())).id("editor").keyContext("Editor").relative().flex().flex1().minH0().overflowHidden().bg(t.editor)
            .fontFamily(chrome.buffer_font).textSize(px(self.size)).lineHeight(px(self.lineHeight())).cursorText()
            .onMouseDown(.left, chrome.down).onMouseMove(chrome.move).onScroll(chrome.scroll).onAction(chrome.NoAction, chrome.action);
        errdefer el.deinit();
        el = el.child(try self.gutter(w, end));
        el = el.child(try self.buffer(w, end));
        return el.child(try self.scrollbar(w));
    }
};

pub const Pane = struct {
    index: usize,
    tabs: [7]ui.String = @splat(.{}),
    active_tab: usize = 2,
    editor: Entity(Editor),

    pub fn init(cx: *App, index: usize, status: *const Entity(StatusBar)) !Pane {
        const editor = try ui.create(cx, try Editor.init(cx.allocator, 0x9e37_79b9 + index, status));
        var pane = Pane{ .index = index, .editor = editor };
        errdefer pane.deinit();
        for (&pane.tabs, 0..) |*tab, i| tab.* = try ui.format(cx.allocator, "{s}.rs", .{model.identifiers[(i * 7 + index * 3) % model.identifiers.len]});
        return pane;
    }
    pub fn deinit(self: *Pane) void {
        for (&self.tabs) |*tab| tab.deinit();
        self.editor.deinit();
    }
    fn tabBar(self: *Pane, w: *Window) !Div {
        var bar = (try div(w, @src())).flex().flexNone().h(px(32)).bg(t.surface).borderB1().borderColor(t.border);
        errdefer bar.deinit();
        {
            var tabs = (try div(w, @src())).id(.{ "tabs", self.index }).flex().flex1().minW0().overflowXScroll();
            errdefer tabs.deinit();
            for (&self.tabs, 0..) |*label, i| {
                const active = i == self.active_tab;
                var tab = (try div(w, @src())).id(.{ "tab", i }).group("tab").flex().flexNone().itemsCenter().gap1().hFull().px2()
                    .borderR1().borderColor(t.border).cursorPointer().textSm().textColor(if (active) t.text else t.muted);
                errdefer tab.deinit();
                if (active) tab = tab.bg(t.editor);
                tab = tab.hover(t.hover).onClick(ui.click).onMouseDown(.middle, chrome.down)
                    .tooltip(chrome.Tooltip{ .label = "crates/editor/src/element.rs" })
                    .child(try icon(w, if (i % 3 == 0) "icons/file_code.svg" else "icons/file_rust.svg")).child(label.clone());
                var close = (try div(w, @src())).id("close").flex().itemsCenter().justifyCenter().size(px(16)).rounded(px(4)).hover(t.active).onClick(ui.click);
                errdefer close.deinit();
                close = close.child((try icon(w, "icons/close.svg")).size(px(12)));
                tabs = tabs.child(tab.child(close));
            }
            bar = bar.child(tabs);
        }
        var buttons = (try chrome.group(w)).flexNone().px1().borderL1().borderColor(t.border);
        errdefer buttons.deinit();
        buttons = buttons.child(try iconButton(w, "new-tab", "icons/plus.svg", "New File"));
        buttons = buttons.child(try iconButton(w, "split", "icons/split.svg", "Split Pane"));
        buttons = buttons.child(try iconButton(w, "pane-menu", "icons/ellipsis.svg", "More"));
        return bar.child(buttons);
    }
    fn breadcrumbs(w: *Window) !Div {
        var bar = (try div(w, @src())).flex().flexNone().itemsCenter().justifyBetween().h(px(32)).px2().bg(t.editor).textSm();
        errdefer bar.deinit();
        {
            var parts = (try chrome.group(w)).textColor(t.muted);
            errdefer parts.deinit();
            for ([_][]const u8{ "crates", "editor", "src", "element.rs" }) |part| {
                parts = parts.child((try div(w, @src())).child(part));
                parts = parts.child((try div(w, @src())).child("›"));
            }
            const keyword = model.Token.keyword.highlight().?;
            const typ = model.Token.type.highlight().?;
            parts = parts.child(try (try StyledText.init(w.allocator, "impl Element for EditorElement")).withHighlights(&.{
                .{ .start = 0, .end = 4, .style = keyword }, .{ .start = 5, .end = 12, .style = typ }, .{ .start = 17, .end = 30, .style = typ },
            }));
            bar = bar.child(parts);
        }
        var buttons = try chrome.group(w);
        errdefer buttons.deinit();
        buttons = buttons.child(try iconButton(w, "inlay-hints", "icons/sparkle.svg", "Inlay Hints"));
        buttons = buttons.child(try iconButton(w, "buffer-search", "icons/magnifying_glass.svg", "Search"));
        buttons = buttons.child(try iconButton(w, "code-actions", "icons/settings.svg", "Code Actions"));
        return bar.child(buttons);
    }
    pub fn render(self: *Pane, w: *Window, _: *Context(Pane)) !Div {
        var el = (try div(w, @src())).id(.{ "pane", self.index }).keyContext("Pane").flex().flexCol().sizeFull().onAction(chrome.NoAction, chrome.action);
        errdefer el.deinit();
        el = el.child(try self.tabBar(w));
        el = el.child(try breadcrumbs(w));
        return el.child(try self.editor.clone());
    }
};

test "real benchmark typing restores highlights and updates the status entity" {
    const test_api = std.testing;
    var arena = std.heap.ArenaAllocator.init(test_api.allocator);
    defer arena.deinit();
    var app = try App.init(arena.allocator(), test_api.io);
    defer app.deinit();
    var status = try app.create(StatusBar{});
    defer status.deinit();
    var editor = try ui.create(&app, try Editor.init(app.allocator, 0x9e37_79b9, &status));
    defer editor.deinit();
    const Burst = struct {
        fn input(view: *Editor, ctx: *Context(Editor)) !void {
            var before = try view.lines[140].clone(view.a);
            defer before.deinit(view.a);
            for (0..31) |i| {
                try view.typeCharacter('x', ctx);
                try std.testing.expectEqual((i + 1) % 7, view.completion_query.items.len);
            }
            try std.testing.expectEqual(47, view.cursor.column);
            view.startTypingBurst(141);
            try std.testing.expectEqual(0, view.completion_query.items.len);
            try std.testing.expectEqualStrings(before.text.asStr(), view.lines[140].text.asStr());
            for (before.highlights, view.lines[140].highlights) |l, r| try std.testing.expect(std.meta.eql(l, r));
            try view.typeCharacter('g', ctx);
        }
    };
    try editor.update(&app, Burst.input);
    try test_api.expectEqual(32, editor.read(&app).edits);
    try test_api.expectEqual(chrome.Cursor{ .row = 141, .column = 17 }, status.read(&app).cursor);
}
