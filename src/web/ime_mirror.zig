//! The hidden textarea contains a bounded UTF-16 context. Import edits
//! relative to a fresh application selection, never a stale absolute offset.
const std = @import("std");
const h = @import("host.zig");
const input = @import("../input.zig");
const A = std.mem.Allocator;
const Str = []const u8;
const R = input.UTF16Range;
const zero = R.caret(0);
fn units(s: Str) usize {
    return std.unicode.calcUtf16LeLen(s) catch 0;
}
// A textarea folds CRLF into LF. Substitute only in the owned mirror
// so every document UTF-16 offset still addresses the same character.
fn mirrorText(text: []u8) void {
    for (text) |*byte| {
        if (byte.* == '\r') byte.* = ' ';
    }
}

test "textarea edits preserve document offsets after CRLF and bare CR" {
    var text = "😀\r\na\rb".*;
    mirrorText(&text);
    try std.testing.expectEqualStrings("😀 \na b", &text);
    const edit = diff(&text, "😀 \na 日b", .caret(6), 7, .caret(16));
    try std.testing.expectEqual(R.caret(16), edit.range);
    try std.testing.expectEqualStrings("日", edit.text);
}

pub const Edit = struct { range: R, text: Str };
pub fn diff(old: Str, new: Str, before: R, after: usize, live: R) Edit {
    var right = units(old) -| before.end;
    var left = before.start;
    var end = units(new);
    var rest = new;
    var i = old.len;
    while (i != 0 and end != after) {
        var start = i - 1;
        while (start > 0 and (old[start] & 0xc0) == 0x80) start -= 1;
        const slice = old[start..i];
        const n: usize = if (slice.len == 4) 2 else 1;
        if (n > right or !std.mem.endsWith(u8, rest, slice)) break;
        rest = rest[0 .. rest.len - slice.len];
        right -= n;
        end -= n;
        i = start;
    }
    var it = std.unicode.Utf8View.initUnchecked(old).iterator();
    while (it.nextCodepointSlice()) |slice| {
        const n: usize = if (slice.len == 4) 2 else 1;
        if (n > left or !std.mem.startsWith(u8, rest, slice)) break;
        rest = rest[slice.len..];
        left -= n;
    }
    return .{ .range = .init(live.start -| left, live.end +| right), .text = rest };
}
pub const ImeMirror = struct {
    text: []u8 = &.{},
    selection: R = zero,
    window_start: usize = 0,
    composing: bool = false,
    virtual: bool = false,
    rejected: bool = false,
    pub fn deinit(self: *ImeMirror, a: A) void {
        a.free(self.text);
        self.* = .{};
    }
    pub fn adopt(self: *ImeMirror, a: A, text: Str, selection: R) !void {
        if (!std.mem.eql(u8, self.text, text)) {
            const value = try a.dupe(u8, text);
            a.free(self.text);
            self.text = value;
        }
        self.selection = selection;
    }
    pub fn configure(host: h.Host, cfg: input.TextInputConfiguration) void {
        host.send(.config, .{ .text = @tagName(cfg.autocapitalize), .data = if (cfg.input_action == .unspecified) "" else @tagName(cfg.input_action), .flags = @as(u32, @intFromBool(cfg.autocorrect)) | (@as(u32, @intFromBool(cfg.suggestions)) << 1) });
    }
    pub fn importEdit(self: *ImeMirror, a: A, handler: anytype, text: Str, sel: R) !void {
        if (self.composing or std.mem.eql(u8, self.text, text)) return;
        const live = handler.selectedTextRange(false) orelse return;
        const edit = diff(self.text, text, self.selection, sel.start, live.range);
        try handler.replaceTextInRange(edit.range, edit.text);
        try self.adopt(a, text, sel);
    }
    pub fn importSelection(self: *ImeMirror, handler: anytype, text: Str, range: R) bool {
        if (self.composing or !std.mem.eql(u8, self.text, text) or std.meta.eql(range, self.selection)) return true;
        const live = handler.selectedTextRange(false) orelse return false;
        if (live.range.start < self.selection.start or live.range.end < self.selection.end) return false;
        const shift = live.range.start - self.selection.start;
        if (shift != live.range.end - self.selection.end) return false;
        handler.setSelectedTextRange(.init(shift +| range.start, shift +| range.end));
        self.window_start = shift;
        self.selection = range;
        return true;
    }
    pub fn clear(self: *ImeMirror, a: A, host: h.Host) void {
        a.free(self.text);
        self.text = &.{};
        self.selection = zero;
        self.window_start = 0;
        host.send(.mirror, .{});
    }
    /// A moved selection can be a remote insertion before the window.
    /// Verify its new alignment before writing to the textarea. Unnecessary
    /// selection writes can reset a live mobile keyboard's private state.
    fn consistent(self: *ImeMirror, a: A, handler: anytype, target: R, editable: R, length: usize) !bool {
        if (length == 0 or target.start < self.selection.start or target.end < self.selection.end) return false;
        const start = target.start - self.selection.start;
        if (start != target.end - self.selection.end or start < editable.start or length > editable.end -| start) return false;
        if (self.selection.start < 64 and start > editable.start) return false;
        const end = start + length;
        var adjusted: ?R = null;
        if (length -| self.selection.end < 64 and end < editable.end) {
            if (editable.end != std.math.maxInt(usize)) return false;
            if (try handler.textForRange(a, .init(end, end + 1), &adjusted)) |extra| {
                defer a.free(extra);
                if (extra.len != 0) return false;
            }
        }
        adjusted = null;
        const fresh = try handler.textForRange(a, .init(start, end), &adjusted) orelse return false;
        defer a.free(fresh);
        mirrorText(fresh);
        if (!std.mem.eql(u8, fresh, self.text)) return false;
        self.window_start = start;
        return true;
    }
    /// The browser may clamp a requested selection, for example during
    /// an input method update. Keep the actual DOM offsets for the next import.
    fn write(host: h.Host, text: ?Str, selection: R) R {
        var actual = [2]u32{ @intCast(selection.start), @intCast(selection.end) };
        host.send(.mirror, .{ .flags = @intFromBool(text == null), .text = text orelse "", .x = @floatFromInt(selection.start), .y = @floatFromInt(selection.end), .out = std.mem.asBytes(&actual) });
        return .init(actual[0], actual[1]);
    }
    pub fn sync(self: *ImeMirror, a: A, host: h.Host, handler: anytype, live: Str, sel: R) !void {
        if (self.composing) return;
        const unchanged = std.mem.eql(u8, self.text, live);
        if (unchanged and !self.rejected and !std.meta.eql(self.selection, sel)) return;
        self.rejected = false;
        const current = handler.selectedTextRange(false) orelse return self.clear(a, host);
        const target = current.range;
        const editable = handler.textInputEditableRange() orelse R.init(0, std.math.maxInt(usize));
        const length = units(self.text);
        if (unchanged and std.meta.eql(self.selection, sel) and try self.consistent(a, handler, target, editable, length)) return;
        var adjusted: ?R = null;
        const start = self.window_start;
        const end = start +| length;
        if (unchanged and length > 0 and start >= editable.start and end <= editable.end and target.start >= start and target.end <= end and
            (target.start - start >= 64 or start == editable.start))
        {
            if (try handler.textForRange(a, .init(start, @min(editable.end, end +| 1)), &adjusted)) |fresh| {
                defer a.free(fresh);
                mirrorText(fresh);
                const fresh_len = units(fresh);
                if (std.mem.startsWith(u8, fresh, self.text) and fresh_len <= length +| 1 and
                    (end - target.end >= 64 or fresh_len == length or end == editable.end))
                {
                    const requested = R.init(target.start - start, target.end - start);
                    const actual = if (std.meta.eql(requested, sel)) sel else write(host, null, requested);
                    if (std.meta.eql(actual, requested)) {
                        self.selection = actual;
                        return;
                    }
                }
            }
        }
        const left = @min(editable.end, @max(editable.start, target.start -| 512));
        const range = R.init(left, @max(left, @min(editable.end, target.end +| 512)));
        adjusted = null;
        const content = try handler.textForRange(a, range, &adjusted) orelse return self.clear(a, host);
        a.free(self.text);
        mirrorText(content);
        self.text = content;
        self.window_start = (adjusted orelse range).start;
        const size = units(content);
        self.selection = .init(@min(target.start -| self.window_start, size), @min(target.end -| self.window_start, size));
        self.selection = write(host, content, self.selection);
    }
};
test "web: IME edit shape uses UTF-16 and fresh collaborative offsets" {
    const t = std.testing;
    const edit = diff("A😀B", "A日B", .caret(3), 2, .caret(13));
    try t.expectEqual(R.init(11, 13), edit.range);
    try t.expectEqualStrings("日", edit.text);
    const repeated = diff("abcabc", "abcabcabc", .caret(3), 6, .caret(8));
    try t.expectEqual(R.caret(8), repeated.range);
    try t.expectEqualStrings("abc", repeated.text);
    try t.expectEqual(R.init(5, 7), diff("😀😀", "😀", .caret(0), 0, .caret(5)).range);
}

test "web: bounded IME context and selection edits track live document offsets" {
    const t = std.testing;
    const Mock = struct {
        live: R = R.caret(700),
        editable: R = R.init(1, 1400),
        writes: usize = 0,
        selection_only: bool = false,
        text: [1500]u8 = @splat('a'),
        replaced: ?R = null,
        pub fn selectedTextRange(self: *@This(), _: bool) ?input.UTF16Selection {
            return .{ .range = self.live };
        }
        pub fn setSelectedTextRange(self: *@This(), range: R) void {
            self.live = range;
        }
        pub fn textInputEditableRange(self: *@This()) ?R {
            return self.editable;
        }
        pub fn textForRange(self: *@This(), a: A, r: R, adjusted: *?R) !?[]u8 {
            try t.expect(r.start >= self.editable.start and r.end <= self.editable.end);
            adjusted.* = r;
            return try a.dupe(u8, self.text[r.start..r.end]);
        }
        pub fn replaceTextInRange(self: *@This(), range: R, replacement: Str) !void {
            self.replaced = range;
            try t.expectEqualStrings("字", replacement);
        }
        fn invoke(raw: ?*anyopaque, op: h.Op, packet: h.Packet) f64 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (op == .mirror) {
                self.writes += 1;
                self.selection_only = packet.flags != 0;
            }
            return 1;
        }
    };
    var mock = Mock{};
    // Distinguish a caret move from the same text shifting by one unit.
    mock.text[500] = 'b';
    const host = h.Host{ .invoke = Mock.invoke, .context = &mock };
    var ime = ImeMirror{};
    defer ime.deinit(t.allocator);
    try ime.sync(t.allocator, host, &mock, "", zero);
    try t.expectEqual(1024, ime.text.len);
    try t.expectEqual(R.caret(512), ime.selection);
    try t.expectEqual(188, ime.window_start);
    try t.expectEqual(1, mock.writes);
    // Remote insertion ahead of the current window, followed by its undo.
    mock.text[500] = 'a';
    mock.text[504] = 'b';
    mock.live = .caret(704);
    try ime.sync(t.allocator, host, &mock, ime.text, ime.selection);
    try t.expectEqual(192, ime.window_start);
    try t.expectEqual(1, mock.writes);
    mock.text[504] = 'a';
    mock.text[500] = 'b';
    mock.live = .caret(700);
    try ime.sync(t.allocator, host, &mock, ime.text, ime.selection);
    try t.expectEqual(188, ime.window_start);
    try t.expectEqual(1, mock.writes);
    mock.live = R.caret(701);
    try ime.sync(t.allocator, host, &mock, ime.text, ime.selection);
    try t.expect(mock.selection_only);
    try t.expectEqual(R.caret(513), ime.selection);
    // The document moved ahead by 8 units while DOM selection was changing.
    mock.live = R.caret(709);
    try t.expect(ime.importSelection(&mock, ime.text, .init(510, 516)));
    try t.expectEqual(R.init(706, 712), mock.live);
    mock.live = R.init(706, 713);
    try t.expect(!ime.importSelection(&mock, ime.text, .caret(22)));
    var contents: [1021]u8 = @splat('a');
    contents[312] = 'b';
    @memcpy(contents[510..513], "字");
    const new = &contents;
    ime.composing = true;
    try ime.importEdit(t.allocator, &mock, new, .caret(511));
    try t.expect(mock.replaced == null);
    ime.composing = false;
    try ime.importEdit(t.allocator, &mock, new, .caret(511));
    try t.expectEqual(R.init(706, 713), mock.replaced.?);
    try t.expectEqualStrings(new, ime.text);
    try t.expectEqual(R.caret(511), ime.selection);
}
