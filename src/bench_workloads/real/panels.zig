//! Virtualized project tree and streaming agent panel. Zig rewrite under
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
const Div = ui.Div;
const div = ui.div;
const px = ui.px;
const icon = chrome.icon;
const iconButton = chrome.iconButton;
const group = chrome.group;
const Allocator = std.mem.Allocator;
const uniform = @import("../../uniform_list.zig");
const list = @import("../../list.zig");

pub const ProjectPanel = struct {
    a: Allocator,
    entries: []model.Entry,
    selected: usize = 40,
    navigations: usize = 0,
    scroll_handle: uniform.UniformListScrollHandle,

    pub fn init(a: Allocator) !ProjectPanel {
        const entries = try model.project(a, 0x51ed_270b);
        errdefer model.freeEntries(a, entries);
        return .{ .a = a, .entries = entries, .scroll_handle = try .init(a) };
    }
    pub fn deinit(self: *ProjectPanel) void {
        self.scroll_handle.deinit();
        model.freeEntries(self.a, self.entries);
    }
    pub fn selectNext(self: *ProjectPanel) void {
        self.selected = (self.selected + 1) % self.entries.len;
        self.navigations += 1;
        self.scroll_handle.scrollToItem(self.selected, .center);
    }
    fn entry(self: *ProjectPanel, i: usize, w: *Window) !Div {
        const file = &self.entries[i];
        var row = (try div(w, @src())).id(.{ "project-entry", i }).group("project-entry").flex().itemsCenter().gap1().h(px(chrome.row_height))
            .wFull().pl(px(@floatFromInt(8 + file.depth * 16))).pr2().cursorPointer().border1()
            .borderColor(@import("../../color.zig").Hsla.transparentBlack()).hover(t.hover);
        errdefer row.deinit();
        if (i == self.selected) row = row.bg(t.selected).borderColor(t.accent);
        row = row.onClick(ui.click).onMouseDown(.right, chrome.down);
        row = if (file.is_dir) row.child(try icon(w, "icons/chevron_down.svg")) else row.child((try div(w, @src())).w(px(14)).flexNone());
        row = row.child(try icon(w, if (file.is_dir) "icons/folder.svg" else "icons/file_rust.svg"));
        var name = (try div(w, @src())).flex1().minW0().overflowHidden().whitespaceNowrap().textSm();
        if (file.git_status) |color| name = name.textColor(color);
        row = row.child(name.child(file.name.clone()));
        if (file.has_error) row = row.child((try icon(w, "icons/warning.svg")).textColor(t.errors));
        return row;
    }
    fn entriesInRange(self: *ProjectPanel, range: @import("../../div.zig").RowRange, w: *Window, _: *Context(ProjectPanel)) !uniform.UniformListItems(Window) {
        var out = uniform.UniformListItems(Window).init(self.a);
        errdefer out.deinit();
        for (range.start..range.end) |i| try out.append(try self.entry(i, w));
        return out;
    }
    pub fn render(self: *ProjectPanel, w: *Window, ctx: *Context(ProjectPanel)) !Div {
        var panel = (try div(w, @src())).id("project-panel").flex().flexCol().sizeFull().bg(t.surface).keyContext("ProjectPanel")
            .onAction(chrome.NoAction, chrome.action);
        errdefer panel.deinit();
        const rows = try uniform.uniformList(Window, self.a, "project-entries", self.entries.len, try ctx.processor(entriesInRange));
        return panel.child(rows.sizeFull().trackScroll(self.scroll_handle));
    }
};

fn toolCall(w: *Window, label: *const ui.String) !Div {
    var tool = (try div(w, @src())).id("tool-call").flex().itemsCenter().justifyBetween().h(px(30)).px2().rounded(px(6))
        .border1().borderColor(t.border_variant).cursorPointer().hover(t.hover).onClick(ui.click);
    errdefer tool.deinit();
    {
        var left = (try div(w, @src())).flex().itemsCenter().gap1p5().textSm().textColor(t.muted);
        errdefer left.deinit();
        left = left.child(try icon(w, "icons/tool_terminal.svg")).child(label.clone());
        tool = tool.child(left);
    }
    var right = try group(w);
    errdefer right.deinit();
    right = right.child((try icon(w, "icons/check.svg")).textColor(t.created));
    right = right.child(try icon(w, "icons/chevron_right.svg"));
    return tool.child(right);
}
fn codeBlock(w: *Window, lines: []const model.Line) !Div {
    var block = (try div(w, @src())).flex().flexCol().rounded(px(6)).border1().borderColor(t.border_variant).bg(t.editor).overflowHidden();
    errdefer block.deinit();
    {
        var header = (try div(w, @src())).flex().itemsCenter().justifyBetween().h(px(28)).px2().bg(t.surface).borderB1()
            .borderColor(t.border_variant).textXs().textColor(t.muted).child("rust");
        errdefer header.deinit();
        header = header.child(try iconButton(w, "copy-code", "icons/copy.svg", "Copy Code"));
        block = block.child(header);
    }
    var body = (try div(w, @src())).flex().flexCol().p2().fontFamily(chrome.buffer_font).textSize(px(13))
        .lineHeight(px(20)).whitespaceNowrap().overflowHidden();
    errdefer body.deinit();
    for (lines) |*line| body = body.child(try line.styled(w.allocator));
    return block.child(body);
}
fn renderMessage(w: *Window, index: usize, message: *const model.Message) !Div {
    var row = (try div(w, @src())).id(.{ "message", index }).flex().flexCol().gap2().px3().py2();
    errdefer row.deinit();
    {
        var body = (try div(w, @src())).flex().flexCol().gap2();
        errdefer body.deinit();
        if (message.is_user) body = body.p2().rounded(px(6)).bg(t.elevated).border1().borderColor(t.border_variant);
        for (message.paragraphs) |*text| body = body.child((try div(w, @src())).textSm().child(text.clone()));
        row = row.child(body);
    }
    if (message.tool_call) |*label| row = row.child(try toolCall(w, label));
    if (message.code.len > 0) row = row.child(try codeBlock(w, message.code));
    return row;
}
fn threadTitle(w: *Window) !Div {
    var title = (try div(w, @src())).flex().flexNone().itemsCenter().justifyBetween().h(px(40)).px2().borderB1().borderColor(t.border);
    errdefer title.deinit();
    title = title.child((try div(w, @src())).textSm().child("Refactor layout cache invalidation"));
    var tools = try group(w);
    errdefer tools.deinit();
    tools = tools.child(try iconButton(w, "new-thread", "icons/plus.svg", "New Thread"));
    tools = tools.child(try iconButton(w, "history", "icons/ellipsis.svg", "History"));
    tools = tools.child(try iconButton(w, "agent-settings", "icons/settings.svg", "Settings"));
    return title.child(tools);
}
fn composer(w: *Window) !Div {
    var box = (try div(w, @src())).flex().flexCol().flexNone().gap2().m2().p2().rounded(px(6)).border1().borderColor(t.border_variant).bg(t.editor);
    errdefer box.deinit();
    box = box.child((try div(w, @src())).h(px(48)).textSm().textColor(t.placeholder).child("Message the agent — @ to include context"));
    var tools = (try div(w, @src())).flex().itemsCenter().justifyBetween();
    errdefer tools.deinit();
    tools = tools.child(try chrome.textButton(w, "model", "icons/ai_zed.svg", "Claude Opus"));
    tools = tools.child(try iconButton(w, "send", "icons/arrow_up.svg", "Send"));
    return box.child(tools);
}

pub const AgentPanel = struct {
    a: Allocator,
    messages: []model.Message,
    state: list.ListState(Window),
    streamed_words: usize = 0,

    pub fn init(a: Allocator) !AgentPanel {
        const messages = try model.chat(a, 0x2545_f491);
        errdefer model.freeChat(a, messages);
        return .{ .a = a, .messages = messages, .state = try .init(a, messages.len, .bottom, px(512)) };
    }
    pub fn deinit(self: *AgentPanel) void {
        self.state.deinit();
        model.freeChat(self.a, self.messages);
    }
    pub fn streamWord(self: *AgentPanel) !void {
        const last = self.messages.len - 1;
        const paragraphs = self.messages[last].paragraphs;
        if (paragraphs.len == 0) return;
        const paragraph = &paragraphs[paragraphs.len - 1];
        const word = model.words[self.streamed_words % model.words.len];
        const bytes = try std.fmt.allocPrint(self.a, "{s} {s}", .{ paragraph.asStr(), word });
        defer self.a.free(bytes);
        var next = try ui.String.init(self.a, bytes);
        errdefer next.deinit();
        try self.state.splice(.{ .start = last, .end = last + 1 }, 1);
        paragraph.deinit();
        paragraph.* = next;
        self.streamed_words += 1;
    }
    const Rows = struct {
        panel: ui.Entity(AgentPanel),
        pub fn call(self: *const Rows, index: usize, w: *Window, cx: *App) !Div {
            const state = try cx.entities.tryRead(&self.panel);
            return renderMessage(w, index, &state.messages[index]);
        }
        pub fn deinit(self: *Rows) void {
            self.panel.deinit();
        }
    };
    pub fn render(self: *AgentPanel, w: *Window, ctx: *Context(AgentPanel)) !Div {
        var panel = (try div(w, @src())).id("agent-panel").keyContext("AgentPanel").flex().flexCol().sizeFull().bg(t.surface)
            .onAction(chrome.NoAction, chrome.action);
        errdefer panel.deinit();
        panel = panel.child(try threadTitle(w));
        panel = panel.child((try list.list(Window, self.state, Rows{ .panel = try ctx.entity() })).flex1().minH0());
        return panel.child(try composer(w));
    }
};

test "real benchmark project selection wraps and centers the deferred target" {
    const check = std.testing;
    var panel = try ProjectPanel.init(check.allocator);
    defer panel.deinit();
    try check.expectEqual(600, panel.entries.len);
    try check.expectEqual(40, panel.selected);
    for (1..1202) |step| {
        panel.selectNext();
        try check.expectEqual((40 + step) % 600, panel.selected);
        try check.expectEqual(step, panel.navigations);
        try check.expectEqual(panel.selected, panel.scroll_handle.logicalScrollTopIndex());
        try check.expectEqual(uniform.ScrollStrategy.center, panel.scroll_handle.state.deferred_scroll_to_item.?.strategy);
    }
}

test "real benchmark streaming preserves the old paragraph on failure and cycles through words" {
    const check = std.testing;
    var memory = std.testing.FailingAllocator.init(check.allocator, .{});
    var panel = try AgentPanel.init(memory.allocator());
    defer panel.deinit();
    const paragraphs = panel.messages[panel.messages.len - 1].paragraphs;
    const tail = &paragraphs[paragraphs.len - 1];
    var before = tail.clone();
    defer before.deinit();
    memory.fail_index = memory.alloc_index;
    try check.expectError(error.OutOfMemory, panel.streamWord());
    try check.expectEqualStrings(before.asStr(), tail.asStr());
    try check.expectEqual(0, panel.streamed_words);
    memory.fail_index = std.math.maxInt(usize);
    var expected_length = before.asStr().len;
    for (0..2 * model.words.len + 1) |step| {
        const word = model.words[step % model.words.len];
        try panel.streamWord();
        const text = tail.asStr();
        try check.expectEqual(@as(u8, ' '), text[expected_length]);
        try check.expectEqualStrings(word, text[expected_length + 1 ..]);
        expected_length = text.len;
        try check.expectEqual(step + 1, panel.streamed_words);
        try check.expectEqual(24, panel.state.itemCount());
    }
    try check.expect(std.mem.startsWith(u8, tail.asStr(), before.asStr()));
}
