//! Scalar offsets, editor units and device geometry for the Apache-2.0 Zig
//! rewrite of crates/gpui_platform_linux/src/linux/{x11,wayland}/window.rs.
//! AT-SPI counts Unicode scalars. AccessKit selection indices count editor
//! units, which can span several scalars (combining sequences and CRLF).
const std = @import("std");
const ax = @import("../a11y.zig");
const Allocator = std.mem.Allocator;
const Rect = ax.Rect;
const Position = ax.TextPosition;
const Unit = struct {
    byte: usize,
    scalar: u21,
    pos: Position,
    bounds: ?Rect,
    word: bool,
    line: bool,
};
pub const Range = struct { start: usize, end: usize };
pub const Boundary = enum { character, word, sentence, line, paragraph, word_end, sentence_end, line_end };

pub fn contains(r: Rect, x: f64, y: f64) bool {
    return x >= r.x0 and y >= r.y0 and x < r.x1 and y < r.y1;
}
fn rect(n: *const ax.Node, run: ax.TextRun, i: usize) ?Rect {
    const base = n.bounds orelse return null;
    const p: f64 = (run.character_positions orelse return null)[i];
    const w: f64 = (run.character_widths orelse return null)[i];
    var r = base;
    switch (run.text_direction orelse .left_to_right) {
        .left_to_right => {
            r.x0 = base.x0 + p;
            r.x1 = r.x0 + w;
        },
        .right_to_left => {
            r.x1 = base.x1 - p;
            r.x0 = r.x1 - w;
        },
        .top_to_bottom => {
            r.y0 = base.y0 + p;
            r.y1 = r.y0 + w;
        },
        .bottom_to_top => {
            r.y1 = base.y1 - p;
            r.y0 = r.y1 - w;
        },
    }
    return r;
}
fn space(c: u21) bool {
    return switch (c) {
        ' ', '\t', '\r', '\n', 0xa0, 0x2028, 0x2029 => true,
        else => false,
    };
}

pub const Document = struct {
    bytes: []const u8,
    units: []const Unit,
    runs: []const Run,
    selection: ?Range,
    caret: ?usize,
    const Run = struct { id: ax.NodeId, start: usize, end: usize, length: usize };

    /// entries is the validated preorder subtree, including its root. Never
    /// copy a password's cleartext into the exported buffer or an event.
    pub fn init(a: Allocator, entries: anytype, secure: bool) !Document {
        const owner = entries[0];
        var bytes: std.ArrayList(u8) = .empty;
        var units: std.ArrayList(Unit) = .empty;
        var runs: std.ArrayList(Run) = .empty;
        var has_runs = false;
        for (entries[1..]) |e| if (e.node.text_run != null) {
            has_runs = true;
            break;
        };
        for (entries, 0..) |e, index| {
            const n = e.node;
            const mask = secure or e.secure;
            if (if (has_runs) n.text_run == null else index != 0) continue;
            const value = n.value orelse "";
            const start = units.items.len;
            var byte: usize = 0;
            var i: usize = 0;
            var word_index: usize = 0;
            while (byte < value.len) : (i += 1) {
                const limit = byte + if (n.text_run) |run| run.character_lengths[i] else try std.unicode.utf8ByteSequenceLength(value[byte]);
                const unit_rect = if (n.text_run) |run| rect(n, run, i) orelse n.bounds else n.bounds;
                var word = false;
                if (n.text_run) |run| {
                    if (word_index < run.word_starts.len and run.word_starts[word_index] == i) {
                        word = true;
                        word_index += 1;
                    }
                }
                const first = byte;
                while (byte < limit) {
                    const scalar_len = try std.unicode.utf8ByteSequenceLength(value[byte]);
                    const scalar = try std.unicode.utf8Decode(value[byte..][0..scalar_len]);
                    const prev = if (units.items.len > 0) units.items[units.items.len - 1].scalar else 0;
                    const fallback = n.text_run == null or n.text_run.?.word_starts.len == 0;
                    try units.append(a, .{
                        .byte = bytes.items.len,
                        .scalar = if (mask) 0x2022 else scalar,
                        .pos = .{ .node = e.id, .character_index = i },
                        .bounds = unit_rect,
                        .word = byte == first and (word or (fallback and !space(scalar) and space(prev))),
                        .line = (byte == 0 and n.text_run != null and n.text_run.?.previous_on_line == null) or prev == '\n',
                    });
                    if (mask) try bytes.appendSlice(a, "•") else try bytes.appendSlice(a, value[byte..][0..scalar_len]);
                    byte += scalar_len;
                }
            }
            try runs.append(a, .{ .id = e.id, .start = start, .end = units.items.len, .length = i });
        }
        var result: Document = .{ .bytes = bytes.items, .units = units.items, .runs = runs.items, .selection = null, .caret = null };
        if (owner.node.text_selection) |s| {
            const anchor = result.offset(s.anchor) orelse return result;
            const focus = result.offset(s.focus) orelse return result;
            result.caret = focus;
            if (anchor != focus) result.selection = .{ .start = @min(anchor, focus), .end = @max(anchor, focus) };
        }
        return result;
    }

    pub fn len(self: Document) usize {
        return self.units.len;
    }
    fn offset(self: Document, pos: Position) ?usize {
        for (self.runs) |r| {
            if (pos.node != r.id) continue;
            if (pos.character_index == r.length) return r.end;
            for (self.units[r.start..r.end], r.start..) |unit, i| if (unit.pos.character_index == pos.character_index) return i;
            return null;
        }
        return null;
    }
    pub fn isBoundary(self: Document, index: usize) bool {
        if (index > self.len()) return false;
        return index == 0 or index == self.len() or !std.meta.eql(self.units[index - 1].pos, self.units[index].pos);
    }
    pub fn position(self: Document, index: usize) ?Position {
        if (index < self.len()) return self.units[index].pos;
        if (index != self.len() or self.runs.len == 0) return null;
        const last = self.runs[self.runs.len - 1];
        return .{ .node = last.id, .character_index = last.length };
    }
    pub fn byteAt(self: Document, i: usize) usize {
        return if (i == self.len()) self.bytes.len else self.units[i].byte;
    }
    pub fn slice(self: Document, r: Range) []const u8 {
        return self.bytes[self.byteAt(r.start)..self.byteAt(r.end)];
    }
    pub fn range(self: Document, start: i32, stop: i32) ?Range {
        const end = if (stop == -1) self.len() else std.math.cast(usize, stop) orelse return null;
        if (start < 0 or start > end or end > self.len()) return null;
        return .{ .start = @intCast(start), .end = end };
    }
    pub fn scalarAt(self: Document, index: usize) i32 {
        return if (index < self.len()) self.units[index].scalar else -1;
    }
    fn boundary(self: Document, at: usize, kind: Boundary) bool {
        if (at == 0 or at == self.len()) return true;
        const prev = self.units[at - 1];
        const next = self.units[at];
        return switch (kind) {
            .character => true,
            .word => next.word,
            .word_end => !space(prev.scalar) and (space(next.scalar) or next.word),
            .line => next.line,
            .line_end => next.scalar == '\n' or (next.line and prev.scalar != '\n'),
            .paragraph => prev.scalar == '\n' or prev.scalar == 0x2029,
            .sentence_end => prev.scalar == '.' or prev.scalar == '?' or prev.scalar == '!' or prev.scalar == '\n',
            .sentence => blk: {
                if (space(next.scalar)) break :blk false;
                var i = at;
                while (i > 0 and space(self.units[i - 1].scalar)) : (i -= 1) {
                    if (self.units[i - 1].scalar == '\n') break :blk true;
                }
                break :blk i == 0 or self.boundary(i, .sentence_end);
            },
        };
    }
    pub fn around(self: Document, at: usize, kind: Boundary, relative: i8) Range {
        const limit = self.len();
        var start = @min(at, limit);
        while (!self.boundary(start, kind)) start -= 1;
        var end = @min(start + 1, limit);
        while (!self.boundary(end, kind)) end += 1;
        if (relative < 0) {
            end = start;
            start -|= 1;
            while (!self.boundary(start, kind)) start -= 1;
        } else if (relative > 0) {
            start = end;
            end = @min(end + 1, limit);
            while (!self.boundary(end, kind)) end += 1;
        }
        return .{ .start = start, .end = end };
    }
    pub fn unitBounds(self: Document, index: usize) ?Rect {
        if (index >= self.len()) return null;
        return self.units[index].bounds;
    }
    pub fn bounds(self: Document, r: Range) ?Rect {
        var result: ?Rect = null;
        for (r.start..r.end) |i| {
            const b = self.unitBounds(i) orelse continue;
            if (result) |*out| {
                out.x0 = @min(out.x0, b.x0);
                out.x1 = @max(out.x1, b.x1);
                out.y0 = @min(out.y0, b.y0);
                out.y1 = @max(out.y1, b.y1);
            } else result = b;
        }
        return result;
    }
    pub fn atPoint(self: Document, x: f64, y: f64) ?usize {
        for (self.units, 0..) |_, i| if (contains(self.unitBounds(i) orelse continue, x, y)) return i;
        return null;
    }
};
