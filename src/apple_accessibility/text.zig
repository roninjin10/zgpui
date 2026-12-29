//! UTF-16 positions, line navigation and run geometry. Apache-2.0 Zig rewrite
//! of the text bridge used by crates/gpui_platform_macos/src/window.rs
//! (AccessKit consumer text.rs and macOS node.rs, util.rs).
const std = @import("std");
const a = @import("../a11y.zig");
const ns = @import("native.zig");
const Range = ns.Range;
const Point = ns.Point;

const Boundary = struct { byte: usize, utf16: usize };
const Run = struct {
    id: a.NodeId,
    node: *const a.Node,
    first: usize,
    end: usize,
    line: usize,

    fn indexAt(self: Run, point: Point) usize {
        const rect = self.node.bounds.?;
        const run = self.node.text_run.?;
        const positions = run.character_positions orelse return 0;
        const widths = run.character_widths orelse return 0;
        const distance = switch (run.text_direction orelse return 0) {
            .left_to_right => point.x - rect.x0,
            .right_to_left => rect.x1 - point.x,
            .top_to_bottom => point.y - rect.y0,
            .bottom_to_top => rect.y1 - point.y,
        };
        var i = positions.len;
        while (i > 0) {
            i -= 1;
            if (distance >= positions[i] and distance < positions[i] + widths[i]) return i;
        }
        return positions.len;
    }

    fn frame(self: Run, start: usize, end: usize) ?a.Rect {
        const rect = self.node.bounds orelse return null;
        const run = self.node.text_run.?;
        const positions = run.character_positions orelse return null;
        const widths = run.character_widths orelse return null;
        const direction = run.text_direction orelse return null;
        if (start == 0 and end == positions.len) return rect;
        const from: f64 = if (start < positions.len) positions[start] else positions[start - 1] + widths[start - 1];
        const to: f64 = if (end == start) from else positions[end - 1] + widths[end - 1];
        if (!std.math.isFinite(from) or !std.math.isFinite(to)) return null;
        var result = rect;
        switch (direction) {
            .left_to_right => {
                result.x0 = rect.x0 + from;
                result.x1 = rect.x0 + to;
            },
            .right_to_left => {
                result.x0 = rect.x1 - to;
                result.x1 = rect.x1 - from;
            },
            .top_to_bottom => {
                result.y0 = rect.y0 + from;
                result.y1 = rect.y0 + to;
            },
            .bottom_to_top => {
                result.y0 = rect.y1 - to;
                result.y1 = rect.y1 - from;
            },
        }
        return result;
    }
};

const Position = struct {
    run: Run,
    index: usize,
    fn portable(self: Position) a.TextPosition {
        return .{ .node = self.run.id, .character_index = self.index - self.run.first };
    }
};
const Span = struct { start: Position, end: Position };

/// All storage belongs to a frame arena. Indexes are editor units, not Unicode
/// scalars. A boundary may span a surrogate pair, combining marks or CRLF.
pub const Document = struct {
    runs: []const Run,
    boundaries: []const Boundary,
    bytes: []const u8,
    lines: []const Range,
    selection: ?Range,
    insertion_line: usize,

    pub fn init(arena: std.mem.Allocator, entries: []const @import("snapshot.zig").Entry, descendants: []const usize, secure: bool, selection: ?a.TextSelection) !?*const Document {
        var run_count: usize = 0;
        var units: usize = 0;
        var bytes: usize = 0;
        for (descendants) |i| {
            // An enclosing document must not expose a nested password field.
            if (entries[i].secure != secure) continue;
            const n = entries[i].node;
            if (n.text_run) |run| {
                run_count += 1;
                units += run.character_lengths.len;
                bytes += n.value.?.len;
            }
        }
        if (run_count == 0) return null;
        const doc = try arena.create(Document);
        const runs = try arena.alloc(Run, run_count);
        const boundaries = try arena.alloc(Boundary, units + 1);
        const value = try arena.alloc(u8, bytes);
        const lines = try arena.alloc(Range, run_count);
        var cursor: Boundary = .{ .byte = 0, .utf16 = 0 };
        var r: usize = 0;
        var line: usize = 0;
        var char: usize = 0;
        boundaries[0] = cursor;
        lines[0] = .{};
        for (descendants) |i| {
            const e = &entries[i];
            if (e.secure != secure) continue;
            const run = e.node.text_run orelse continue;
            if (r > 0) {
                const prev = runs[r - 1];
                if (prev.node.text_run.?.next_on_line != e.id and run.previous_on_line != prev.id) {
                    line += 1;
                    lines[line] = .{ .location = cursor.utf16 };
                }
            }
            const text = e.node.value.?;
            @memcpy(value[cursor.byte..][0..text.len], text);
            runs[r] = .{ .id = e.id, .node = e.node, .first = char, .end = char + run.character_lengths.len, .line = line };
            for (run.character_lengths) |len| {
                cursor.utf16 += try std.unicode.calcUtf16LeLen(value[cursor.byte..][0..len]);
                cursor.byte += len;
                char += 1;
                boundaries[char] = cursor;
            }
            lines[line].length = cursor.utf16 - lines[line].location;
            r += 1;
        }
        doc.* = .{ .runs = runs, .bytes = value, .boundaries = boundaries, .lines = lines[0 .. line + 1], .selection = null, .insertion_line = 0 };
        if (selection) |s| {
            const anchor = doc.resolve(s.anchor) orelse return doc;
            const focus = doc.resolve(s.focus) orelse return doc;
            doc.selection = .between(boundaries[anchor.index].utf16, boundaries[focus.index].utf16);
            doc.insertion_line = focus.run.line;
        }
        return doc;
    }

    pub fn length(self: Document) usize {
        return self.boundaries[self.boundaries.len - 1].utf16;
    }

    fn resolve(self: Document, pos: a.TextPosition) ?Position {
        for (self.runs) |run| {
            if (pos.node == run.id) return .{ .run = run, .index = run.first + @min(run.end - run.first, pos.character_index) };
        }
        return null;
    }

    // At a shared boundary, use the following run except at document end.
    // Offsets inside an editor unit are biased to the start of that unit.
    fn lookup(self: Document, offset: usize) ?Position {
        if (offset > self.length()) return null;
        if (offset == self.length()) {
            const run = self.runs[self.runs.len - 1];
            return .{ .run = run, .index = run.end };
        }
        var low: usize = 0;
        var high = self.runs.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (self.boundaries[self.runs[mid].end].utf16 <= offset) low = mid + 1 else high = mid;
        }
        const run = self.runs[low];
        low = run.first;
        high = run.end;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (self.boundaries[mid + 1].utf16 <= offset) low = mid + 1 else high = mid;
        }
        return .{ .run = run, .index = low };
    }

    fn span(self: Document, range: Range) ?Span {
        const end = std.math.add(usize, range.location, range.length) catch return null;
        return .{ .start = self.lookup(range.location) orelse return null, .end = self.lookup(end) orelse return null };
    }

    pub fn toSelection(self: Document, range: Range) ?a.TextSelection {
        const s = self.span(range) orelse return null;
        return .{ .anchor = s.start.portable(), .focus = s.end.portable() };
    }

    pub fn slice(self: Document, range: Range) ?[]const u8 {
        const s = self.span(range) orelse return null;
        return self.bytes[self.boundaries[s.start.index].byte..self.boundaries[s.end.index].byte];
    }

    pub fn lineForIndex(self: Document, offset: usize) ?usize {
        return (self.lookup(offset) orelse return null).run.line;
    }

    fn character(self: Document, index: usize) Range {
        return .between(self.boundaries[index].utf16, self.boundaries[@min(index + 1, self.boundaries.len - 1)].utf16);
    }

    pub fn rangeForIndex(self: Document, offset: usize) Range {
        return self.character((self.lookup(offset) orelse return .{}).index);
    }

    pub fn rangeForPosition(self: Document, p: Point) Range {
        var i = self.runs.len;
        var past_end: ?usize = null;
        while (i > 0) {
            i -= 1;
            const run = self.runs[i];
            const b = run.node.bounds orelse continue;
            if (ns.contains(b, p)) return self.character(run.first + run.indexAt(p));
            if (past_end != null) continue;
            const past = switch (run.node.text_run.?.text_direction orelse continue) {
                .left_to_right => p.y >= b.y0 and p.y < b.y1 and p.x >= b.x1,
                .right_to_left => p.y >= b.y0 and p.y < b.y1 and p.x < b.x0,
                .top_to_bottom => p.x >= b.x0 and p.x < b.x1 and p.y >= b.y1,
                .bottom_to_top => p.x >= b.x0 and p.x < b.x1 and p.y < b.y0,
            };
            if (past) past_end = run.end;
        }
        if (self.runs[0].node.bounds) |b| {
            if (p.x < b.x0 or p.y < b.y0) return self.character(0);
        }
        return self.character(past_end orelse self.boundaries.len - 1);
    }

    pub fn frame(self: Document, range: Range) ?a.Rect {
        const s = self.span(range) orelse return null;
        const start = s.start.index;
        const end = s.end.index;
        if (start == end) {
            const i = start - s.start.run.first;
            return s.start.run.frame(i, i);
        }
        var union_rect: ?a.Rect = null;
        for (self.runs) |run| {
            if (run.end <= start) continue;
            if (run.first >= end) break;
            const b = run.frame(start -| run.first, @min(end, run.end) - run.first) orelse return null;
            union_rect = if (union_rect) |prev| .{
                .x0 = @min(prev.x0, b.x0),
                .y0 = @min(prev.y0, b.y0),
                .x1 = @max(prev.x1, b.x1),
                .y1 = @max(prev.y1, b.y1),
            } else b;
        }
        return union_rect;
    }
};
