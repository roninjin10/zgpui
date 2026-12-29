//! Text navigation for the Windows accessibility adapter. Zig rewrite under
//! Apache-2.0 of the bridge in crates/gpui_platform_windows/src/window.rs
//! (zed-industries/gpui 8033604e). A document borrows one immutable GPUI frame.
//! All indices refer to editor-supplied character boundaries, including CRLF
//! and any multi-scalar graphemes that the editor treats as a single unit.
const std = @import("std");
const ax = @import("../a11y.zig");
const Allocator = std.mem.Allocator;

pub const Span = struct {
    start: usize,
    end: usize,
    pub fn caret(i: usize) Span {
        return .{ .start = i, .end = i };
    }
    pub fn set(self: *Span, end: bool, i: usize) void {
        if (end) self.end = i else self.start = i;
        if (self.start > self.end) self.* = .caret(i);
    }
    pub fn at(self: Span, end: bool) usize {
        return if (end) self.end else self.start;
    }
};
pub const Character = struct {
    position: ax.TextPosition,
    bytes: []const u8,
    bounds: ?ax.Rect,
    word: bool,
    line: bool,
    paragraph: bool,
    direction: ax.TextDirection,
};
fn rect(bounds: ?ax.Rect, run: ax.TextRun, i: usize, direction: ax.TextDirection) ?ax.Rect {
    var r = bounds orelse return null;
    const x = (run.character_positions orelse return r)[i];
    const width = (run.character_widths orelse return r)[i];
    switch (direction) {
        .left_to_right => {
            r.x0 += x;
            r.x1 = r.x0 + width;
        },
        .right_to_left => {
            r.x1 -= x;
            r.x0 = r.x1 - width;
        },
        .top_to_bottom => {
            r.y0 += x;
            r.y1 = r.y0 + width;
        },
        .bottom_to_top => {
            r.y1 -= x;
            r.y0 = r.y1 - width;
        },
    }
    return r;
}
/// Transient index allocated in a per-call arena. Avoid recursive stack growth
/// on deeply nested documents. Password subtrees never contribute text.
pub const Document = struct {
    chars: []const Character,
    last: ax.TextPosition,
    selection: ?Span = null,
    pub fn init(a: Allocator, tree: ax.TreeUpdate, root: ax.NodeId) !Document {
        const parent = tree.get(root) orelse return error.NoDocument;
        var stack: std.ArrayList(ax.NodeId) = .empty;
        var chars: std.ArrayList(Character) = .empty;
        var last: ?ax.TextPosition = null;
        var newline = true;
        try stack.append(a, root);
        var remaining = tree.nodes.len;
        while (stack.pop()) |id| {
            if (remaining == 0) return error.NoDocument;
            remaining -= 1;
            const n = tree.get(id) orelse return error.NoDocument;
            if (n.role == .password_input) continue;
            const run = n.text_run orelse {
                var i = n.children.len;
                while (i > 0) {
                    i -= 1;
                    try stack.append(a, n.children[i]);
                }
                continue;
            };
            const value = n.value orelse return error.NoDocument;
            const direction = run.text_direction orelse .left_to_right;
            var offset: usize = 0;
            var word_index: usize = 0;
            try chars.ensureUnusedCapacity(a, run.character_lengths.len);
            for (run.character_lengths, 0..) |len, i| {
                const bytes = value[offset..][0..len];
                const word = word_index < run.word_starts.len and run.word_starts[word_index] == i;
                if (word) word_index += 1;
                chars.appendAssumeCapacity(.{
                    .position = .{ .node = id, .character_index = i },
                    .bytes = bytes,
                    .bounds = rect(n.bounds, run, i, direction),
                    .word = word,
                    .line = newline or (i == 0 and run.previous_on_line == null),
                    .paragraph = newline,
                    .direction = direction,
                });
                offset += len;
                newline = bytes[len - 1] == '\n' or bytes[len - 1] == '\r';
            }
            last = .{ .node = id, .character_index = run.character_lengths.len };
        }
        var result: Document = .{ .chars = chars.items, .last = last orelse return error.NoDocument };
        if (parent.text_selection) |sel| {
            const first = result.index(sel.anchor) orelse return result;
            const second = result.index(sel.focus) orelse return result;
            result.selection = .{ .start = @min(first, second), .end = @max(first, second) };
        }
        return result;
    }
    pub fn all(self: Document) Span {
        return .{ .start = 0, .end = self.chars.len };
    }
    pub fn position(self: Document, i: usize) ax.TextPosition {
        return if (i >= self.chars.len) self.last else self.chars[i].position;
    }
    fn index(self: Document, pos: ax.TextPosition) ?usize {
        if (std.meta.eql(self.last, pos)) return self.chars.len;
        for (self.chars, 0..) |c, i| {
            if (c.position.node != pos.node) continue;
            if (c.position.character_index == pos.character_index) return i;
            if (c.position.character_index + 1 == pos.character_index) return i + 1;
        }
        return null;
    }
    pub fn child(self: Document, id: ax.NodeId) ?Span {
        var start: ?usize = null;
        for (self.chars, 0..) |c, i| {
            if (c.position.node == id) {
                if (start == null) start = i;
            } else if (start) |s| return .{ .start = s, .end = i };
        }
        return .{ .start = start orelse return null, .end = self.chars.len };
    }
    pub fn nearest(self: Document, x: f64, y: f64) usize {
        var best = std.math.inf(f64);
        var result: usize = 0;
        for (self.chars, 0..) |c, i| {
            const r = c.bounds orelse continue;
            const dx = @max(r.x0 - x, 0, x - r.x1);
            const dy = @max(r.y0 - y, 0, y - r.y1);
            const d = dx * dx + dy * dy;
            if (d >= best) continue;
            best = d;
            const after = switch (c.direction) {
                .left_to_right => x >= (r.x0 + r.x1) / 2,
                .right_to_left => x < (r.x0 + r.x1) / 2,
                .top_to_bottom => y >= (r.y0 + r.y1) / 2,
                .bottom_to_top => y < (r.y0 + r.y1) / 2,
            };
            result = i + @as(usize, @intFromBool(after));
        }
        return result;
    }
    fn boundary(self: Document, i: usize, unit: i32) bool {
        if (i == 0 or i >= self.chars.len) return true;
        const c = self.chars[i];
        return switch (unit) {
            0 => true,
            1 => c.position.character_index == 0,
            2 => c.word or c.line,
            3 => c.line,
            4 => c.paragraph,
            else => false,
        };
    }
    pub fn enclosing(self: Document, i: usize, unit: i32) Span {
        if (self.chars.len == 0) return .caret(0);
        var start = @min(i, self.chars.len - 1);
        while (!self.boundary(start, unit)) start -= 1;
        var end = start + 1;
        while (!self.boundary(end, unit)) end += 1;
        return .{ .start = start, .end = end };
    }
    pub fn step(self: Document, i: *usize, unit: i32, count: i32, allow_end: bool) i32 {
        var moved: i32 = 0;
        while (moved != count) {
            var next = i.*;
            if (count < 0) {
                if (next == 0) break;
                next -= 1;
                while (!self.boundary(next, unit)) next -= 1;
                moved -= 1;
            } else {
                if (next >= self.chars.len) break;
                next += 1;
                while (!self.boundary(next, unit)) next += 1;
                if (!allow_end and next == self.chars.len) break;
                moved += 1;
            }
            i.* = next;
        }
        return moved;
    }
    pub fn utf16(self: Document, a: Allocator, span: Span, max: usize) ![]const u16 {
        var result: std.ArrayList(u16) = .empty;
        for (self.chars[span.start..span.end]) |c| {
            // Each UTF-8 byte requires at most one UTF-16 code unit.
            try result.ensureUnusedCapacity(a, c.bytes.len);
            const n = try std.unicode.utf8ToUtf16Le(result.unusedCapacitySlice(), c.bytes);
            if (n > max - result.items.len) break;
            result.items.len += n;
        }
        return result.items;
    }
};

test "editor boundaries preserve emoji, line endings, reversed selection and directional hit testing" {
    const a = std.testing.allocator;
    var builder = ax.A11yNodeBuilder.init(a);
    defer builder.deinit();
    try builder.beginFrame(null, null);
    _ = try builder.push(7, .{
        .role = .multiline_text_input,
        .text_selection = .{ .anchor = .{ .node = 2, .character_index = 1 }, .focus = .{ .node = 1, .character_index = 1 } },
    });
    _ = try builder.pushLeaf(1, try .textRun("a😀\r\n", .{ .character_lengths = &.{ 1, 4, 2 }, .word_starts = &.{ 0, 1 } }));
    var rtl = try ax.Node.textRun("אב", .{
        .character_lengths = &.{ 2, 2 },
        .character_positions = &.{ 0, 10 },
        .character_widths = &.{ 10, 10 },
        .text_direction = .right_to_left,
    });
    rtl.bounds = .{ .x0 = 20, .y0 = 10, .x1 = 40, .y1 = 20 };
    _ = try builder.pushLeaf(2, rtl);
    try builder.pop();
    var tree = try builder.finalize();
    defer tree.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const doc = try Document.init(arena.allocator(), tree, 7);
    try std.testing.expectEqual(Span{ .start = 1, .end = 4 }, doc.selection.?);
    try std.testing.expectEqual(Span{ .start = 3, .end = 5 }, doc.enclosing(5, 3));
    try std.testing.expectEqual(3, doc.nearest(39, 15));
    try std.testing.expectEqual(5, doc.nearest(21, 15));
    var i: usize = 0;
    try std.testing.expectEqual(2, doc.step(&i, 2, 7, false));
    try std.testing.expectEqual(3, i);
    try std.testing.expectEqual(-1, doc.step(&i, 4, -1, true));
    try std.testing.expectEqual(0, i);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("a"), try doc.utf16(arena.allocator(), doc.all(), 2));
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("😀\r\nא"), try doc.utf16(arena.allocator(), doc.selection.?, 40));
}
