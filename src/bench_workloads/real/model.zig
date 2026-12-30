//! Zig rewrite under Apache-2.0 of crates/gpui_platform/benches/realistic_ui.rs
//! in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const ui = @import("common.zig");
const Allocator = std.mem.Allocator;
const String = ui.String;
const style = @import("../../style.zig");
const Span = style.HighlightSpan;
const Hsla = @import("../../color.zig").Hsla;
const weight = @import("../../font.zig").FontWeight;
const StyledText = @import("../../text.zig").StyledText;

pub const identifiers = [_][]const u8{
    "buffer",
    "snapshot",
    "selection",
    "range",
    "cursor",
    "position",
    "row",
    "column",
    "display_map",
    "highlights",
    "theme",
    "window",
    "cx",
    "editor",
    "anchor",
    "offset",
    "text_layout",
    "workspace",
    "project",
    "entry",
};
pub const functions = [_][]const u8{
    "update",
    "read",
    "notify",
    "clip_point",
    "to_display_point",
    "layout_line",
    "spawn",
    "insert",
    "summary_for_anchor",
    "max_point",
    "clone",
    "into",
};
pub const types = [_][]const u8{
    "Editor",
    "Window",
    "Context",
    "Point",
    "Anchor",
    "Option",
    "Vec",
    "Range",
    "SharedString",
    "DisplayPoint",
    "Task",
};
pub const words = [_][]const u8{
    "the",    "layout",  "cache", "frame",  "view",    "render", "element", "measure", "text", "this",
    "should", "because", "when",  "pane",   "changes", "every",  "line",    "shaped",  "so",   "we",
    "only",   "need",    "to",    "update", "a",       "and",    "of",      "that",    "is",   "with",
    "state",  "draw",    "scene",
};
pub const completions = [_][2][]const u8{
    .{ "selection", "Selection<Anchor>" },
    .{ "selections", "SelectionsCollection" },
    .{ "selected_text", "fn(&self, cx: &App) -> String" },
    .{ "select_all", "fn(&mut self, window: &mut Window)" },
    .{ "select_next", "fn(&mut self, action: &SelectNext)" },
    .{ "selection_head", "fn(&self) -> DisplayPoint" },
    .{ "set_selections", "fn(&mut self, ranges: Vec<Range>)" },
    .{ "scroll_position", "fn(&self) -> Point<f32>" },
};

/// Match the workload's xorshift and modulo sampling, including the order
/// of conditional draws. SEED must never change the two editor buffers.
const Rng = struct {
    state: u64,
    fn below(self: *Rng, n: usize) usize {
        self.state ^= self.state << 13;
        self.state ^= self.state >> 7;
        self.state ^= self.state << 17;
        return @intCast(self.state % n);
    }
    fn chance(self: *Rng, denominator: usize) bool {
        return self.below(denominator) == 0;
    }
    fn pick(self: *Rng, items: []const []const u8) []const u8 {
        return items[self.below(items.len)];
    }
};

pub const Token = enum {
    keyword,
    function,
    type,
    string,
    number,
    comment,
    punctuation,
    variable,
    property,
    pub fn highlight(self: Token) ?style.HighlightStyle {
        const hex: u32 = switch (self) {
            .keyword => 0xb477cf,
            .function => 0x73ade9,
            .type => 0x6eb4bf,
            .string => 0xa1c181,
            .number => 0xbf956a,
            .comment => 0x5d636f,
            .punctuation => 0xacb2be,
            .property => 0xd07277,
            .variable => return null,
        };
        return .{ .color = ui.rgb(hex).toHsla(), .font_style = if (self == .comment) .italic else null, .font_weight = if (self == .keyword) weight.SEMIBOLD else null };
    }
};

pub const Line = struct {
    text: String = .{},
    highlights: []Span = &.{},
    indent: usize = 0,

    pub fn deinit(self: *Line, a: Allocator) void {
        self.text.deinit();
        a.free(self.highlights);
    }
    pub fn clone(self: *const Line, a: Allocator) !Line {
        const highlights = try a.dupe(Span, self.highlights);
        return .{ .text = self.text.clone(), .highlights = highlights, .indent = self.indent };
    }
    pub fn styled(self: *const Line, a: Allocator) !StyledText {
        return (try StyledText.init(a, self.text)).withHighlights(self.highlights);
    }
    pub fn insert(self: *Line, a: Allocator, column: usize, ch: u8) !void {
        const bytes = self.text.asStr();
        const offset = @min(column, bytes.len);
        const buf = try a.alloc(u8, bytes.len + 1);
        defer a.free(buf);
        @memcpy(buf[0..offset], bytes[0..offset]);
        buf[offset] = ch;
        @memcpy(buf[offset + 1 ..], bytes[offset..]);
        const new = try String.init(a, buf);
        self.text.deinit();
        self.text = new;
        for (self.highlights) |*span| {
            if (span.start >= offset) span.start += 1;
            if (span.end >= offset) span.end += 1;
        }
    }
};

const Builder = struct {
    a: Allocator,
    text: std.ArrayList(u8) = .empty,
    spans: std.ArrayList(Span) = .empty,
    fn push(self: *Builder, token: Token, bytes: []const u8) !void {
        const start = self.text.items.len;
        try self.text.appendSlice(self.a, bytes);
        if (token.highlight()) |hl| try self.spans.append(self.a, .{ .start = start, .end = self.text.items.len, .style = hl });
    }
    fn space(self: *Builder) !void {
        try self.text.append(self.a, ' ');
    }
    fn generate(a: Allocator, rng: *Rng, indent: usize) !Line {
        var b = Builder{ .a = a };
        defer b.text.deinit(a);
        defer b.spans.deinit(a);
        try b.text.appendNTimes(a, ' ', indent * 4);
        switch (rng.below(10)) {
            0 => {
                try b.push(.comment, "// ");
                const start = b.text.items.len;
                for (0..4 + rng.below(9)) |i| {
                    if (i > 0) try b.space();
                    try b.text.appendSlice(a, rng.pick(&words));
                }
                try b.spans.append(a, .{ .start = start, .end = b.text.items.len, .style = Token.comment.highlight().? });
            },
            1 => {
                try b.push(.keyword, "pub");
                try b.space();
                try b.push(.keyword, "fn");
                try b.space();
                try b.push(.function, rng.pick(&functions));
                try b.push(.punctuation, "(&");
                try b.push(.keyword, "self");
                try b.push(.punctuation, ", ");
                try b.push(.variable, rng.pick(&identifiers));
                try b.push(.punctuation, ": ");
                try b.push(.type, rng.pick(&types));
                try b.push(.punctuation, ") -> ");
                try b.push(.type, rng.pick(&types));
                try b.push(.punctuation, "<");
                try b.push(.type, rng.pick(&types));
                try b.push(.punctuation, "> {");
            },
            2 => try b.push(.punctuation, "}"),
            else => {
                try b.push(.keyword, "let");
                try b.space();
                try b.push(.variable, rng.pick(&identifiers));
                try b.push(.punctuation, " = ");
                for (0..1 + rng.below(4)) |call| {
                    if (call > 0) try b.push(.punctuation, ".");
                    if (call == 0 and rng.chance(2)) {
                        try b.push(.keyword, "self");
                        try b.push(.punctuation, ".");
                        try b.push(.property, rng.pick(&identifiers));
                        try b.push(.punctuation, ".");
                    }
                    try b.push(.function, rng.pick(&functions));
                    try b.push(.punctuation, "(");
                    switch (rng.below(4)) {
                        0 => {
                            var buf: [4]u8 = undefined;
                            try b.push(.number, try std.fmt.bufPrint(&buf, "{d}", .{rng.below(4096)}));
                        },
                        1 => try b.push(.string, "\"editor::Cancel\""),
                        2 => {
                            try b.push(.punctuation, "&");
                            try b.push(.variable, rng.pick(&identifiers));
                        },
                        else => try b.push(.variable, rng.pick(&identifiers)),
                    }
                    try b.push(.punctuation, ")");
                }
                try b.push(.punctuation, ";");
            },
        }
        var text = try String.init(a, b.text.items);
        errdefer text.deinit();
        return .{ .text = text, .highlights = try b.spans.toOwnedSlice(a), .indent = indent };
    }
};

pub fn freeLines(a: Allocator, lines: []Line) void {
    for (lines) |*line| line.deinit(a);
    a.free(lines);
}
pub fn file(a: Allocator, seed: u64) ![]Line {
    var rng = Rng{ .state = seed };
    var indent: usize = 0;
    const lines = try a.alloc(Line, 2000);
    @memset(lines, .{});
    errdefer freeLines(a, lines);
    for (lines) |*line| {
        line.* = try Builder.generate(a, &rng, indent);
        const trimmed = std.mem.trim(u8, line.text.asStr(), " ");
        if (std.mem.endsWith(u8, trimmed, "{")) {
            indent = @min(5, indent + 1);
        } else if (std.mem.eql(u8, trimmed, "}")) {
            indent -|= 1;
        } else if (rng.chance(8)) {
            indent = @min(5, indent + 1);
        } else if (rng.chance(6)) indent -|= 1;
    }
    return lines;
}

pub const Entry = struct {
    name: String = .{},
    depth: usize = 0,
    is_dir: bool = false,
    git_status: ?Hsla = null,
    has_error: bool = false,
};
pub fn freeEntries(a: Allocator, entries: []Entry) void {
    for (entries) |*entry| entry.name.deinit();
    a.free(entries);
}
pub fn project(a: Allocator, seed: u64) ![]Entry {
    var rng = Rng{ .state = seed };
    var depth: usize = 0;
    const entries = try a.alloc(Entry, 600);
    @memset(entries, .{});
    errdefer freeEntries(a, entries);
    for (entries, 0..) |*e, i| {
        e.is_dir = i == 0 or rng.chance(5);
        const base = rng.pick(&identifiers);
        e.name = if (e.is_dir) try ui.format(a, "{s}_{d}", .{ base, i % 13 }) else try ui.format(a, "{s}_{s}.rs", .{ base, rng.pick(&functions) });
        e.depth = depth;
        e.git_status = switch (rng.below(12)) {
            0 => ui.rgb(0xa1c181).toHsla(),
            1, 2 => ui.rgb(0xd0a666).toHsla(),
            else => null,
        };
        e.has_error = rng.chance(40);
        if (e.is_dir) {
            depth = @min(6, depth + 1);
        } else if (rng.chance(5)) depth -|= 1 + rng.below(2);
    }
    return entries;
}

pub const Message = struct {
    is_user: bool = false,
    paragraphs: []String = &.{},
    code: []Line = &.{},
    tool_call: ?String = null,
    fn deinit(self: *Message, a: Allocator) void {
        for (self.paragraphs) |*text| text.deinit();
        a.free(self.paragraphs);
        freeLines(a, self.code);
        if (self.tool_call) |*label| label.deinit();
    }
};

fn paragraph(a: Allocator, rng: *Rng, count: usize) !String {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    for (0..count) |i| {
        if (i > 0) try text.append(a, ' ');
        try text.appendSlice(a, rng.pick(&words));
        if (rng.chance(12)) try text.append(a, ',');
    }
    try text.append(a, '.');
    return .init(a, text.items);
}
pub fn freeChat(a: Allocator, messages: []Message) void {
    for (messages) |*message| message.deinit(a);
    a.free(messages);
}
pub fn chat(a: Allocator, seed: u64) ![]Message {
    var rng = Rng{ .state = seed };
    const messages = try a.alloc(Message, 24);
    @memset(messages, .{});
    errdefer freeChat(a, messages);
    for (messages, 0..) |*message, i| {
        message.is_user = i % 2 == 0;
        const count = if (message.is_user) 1 else 1 + rng.below(3);
        message.paragraphs = try a.alloc(String, count);
        @memset(message.paragraphs, .{});
        for (message.paragraphs) |*p| {
            const word_count = 12 + rng.below(50);
            p.* = try paragraph(a, &rng, word_count);
        }
        if (!message.is_user and rng.chance(2)) {
            message.code = try a.alloc(Line, 4 + rng.below(8));
            @memset(message.code, .{});
            for (message.code, 0..) |*line, j| line.* = try Builder.generate(a, &rng, j % 3);
        }
        if (!message.is_user and rng.chance(2)) {
            const module = rng.pick(&identifiers);
            message.tool_call = try ui.format(a, "Read crates/{s}/src/{s}.rs", .{ module, rng.pick(&functions) });
        }
    }
    return messages;
}

test "real benchmark highlighted code generation and insertion preserve byte ranges" {
    const t = std.testing;
    const a = t.allocator;
    var rng = Rng{ .state = 0x9e37_79b9 };
    for (0..300) |i| {
        var line = try Builder.generate(a, &rng, i % 6);
        defer line.deinit(a);
        var copy = try line.clone(a);
        defer copy.deinit(a);
        const offset = @min(i % 90, copy.text.asStr().len);
        try copy.insert(a, i % 90, 'b');
        try t.expectEqual(line.text.asStr().len + 1, copy.text.asStr().len);
        try t.expectEqualStrings(line.text.asStr()[offset..], copy.text.asStr()[offset + 1 ..]);
        for (line.highlights, copy.highlights) |before, after| {
            try t.expectEqual(before.start + @as(usize, @intFromBool(before.start >= offset)), after.start);
            try t.expectEqual(before.end + @as(usize, @intFromBool(before.end >= offset)), after.end);
        }
    }
}

test "real benchmark fixture seeds reproduce both files, project statuses and final message" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try file(a, 0x9e37_79b9);
    defer freeLines(a, first);
    const second = try file(a, 0x9e37_79ba);
    defer freeLines(a, second);
    try t.expectEqual(2000, first.len);
    try t.expectEqualStrings("pub fn insert(&self, selection: Window) -> SharedString<Task> {", first[140].text.asStr());
    try t.expectEqualStrings("    let entry = self.text_layout.clip_point(\"editor::Cancel\").to_display_point(3791);", first[1999].text.asStr());
    try t.expectEqualStrings("// state cache view changes the text because render", second[140].text.asStr());
    try t.expectEqual(2, second[140].highlights.len);
    try t.expectEqual(.italic, second[140].highlights[1].style.font_style.?);
    try t.expectEqual(weight.SEMIBOLD, first[140].highlights[0].style.font_weight.?);
    const entries = try project(a, 0x51ed_270b);
    defer freeEntries(a, entries);
    try t.expectEqualStrings("theme_1", entries[40].name.asStr());
    try t.expect(entries[40].is_dir and entries[40].has_error and entries[40].git_status == null);
    try t.expectEqualStrings("anchor_into.rs", entries[599].name.asStr());
    try t.expectEqual(4, entries[599].depth);
    const messages = try chat(a, 0x2545_f491);
    defer freeChat(a, messages);
    try t.expectEqual(24, messages.len);
    try t.expectEqual(10, messages[23].code.len);
    try t.expect(messages[23].tool_call == null);
    const p = messages[23].paragraphs;
    try t.expect(std.mem.endsWith(u8, p[p.len - 1].asStr(), "view update, every pane scene changes should."));
}
test "real benchmark line builder releases partial text and spans on allocation failure" {
    const Probe = struct {
        fn build(a: Allocator) !void {
            var rng = Rng{ .state = 0x9e37_79ba };
            var line = try Builder.generate(a, &rng, 5);
            defer line.deinit(a);
            var undo = try line.clone(a);
            defer undo.deinit(a);
            try line.insert(a, 16, 'e');
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.build, .{});
}
