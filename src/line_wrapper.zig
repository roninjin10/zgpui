//! Byte-indexed line wrapping and truncation. A LineWrapper borrows its text
//! system and caches character advances for one font and size. The system must
//! provide layoutWidth(font_id, font_size, codepoint) returning Pixels or
//! an error union containing Pixels. Deinitialize the wrapper after use.
//!
//!     var wrapper = LineWrapper.init(allocator, id, px(14), &system);
//!     defer wrapper.deinit();
//!     var rows = try wrapper.wrapLine(&.{ .{ .text = text } }, px(240), .same_indent);
//!     while (try rows.next()) |boundary| { ... }
const std = @import("std");
const Allocator = std.mem.Allocator;
const geometry = @import("geometry.zig");
const px = geometry.px;
const Pixels = geometry.Pixels;
const font = @import("font.zig");
const FontId = font.FontId;
const TextRun = font.TextRun;
const GraphemeIterator = font.GraphemeIterator;
pub const BreakIterator = @import("line_wrapper/breaks.zig").BreakIterator;

pub const TruncateFrom = enum { start, end, middle };

pub const IndentAdjustment = union(enum) {
    no_indent,
    same_indent,
    extra_columns: u32,

    pub const default: IndentAdjustment = .same_indent;
};

/// Inline elements are indivisible and occupy len_utf8 bytes in the source.
pub const LineFragment = union(enum) {
    text: []const u8,
    element: struct { width: Pixels, len_utf8: usize },

    pub fn fromText(text: []const u8) LineFragment {
        return .{ .text = text };
    }

    pub fn fromElement(width: Pixels, len_utf8: usize) LineFragment {
        return .{ .element = .{ .width = width, .len_utf8 = len_utf8 } };
    }
};

/// The UTF-8 offset of the first item on the next row and its indent in spaces.
pub const Boundary = struct {
    ix: usize,
    next_indent: u32 = 0,
};

pub const ByteRange = struct { start: usize, end: usize };

/// Unmodified lines borrow both inputs. If modified, text and the run array
/// are owned. The nested font descriptors still borrow their original strings.
pub const TruncatedLine = struct {
    text: []const u8,
    runs: []const TextRun,
    owned: bool = false,

    pub fn deinit(self: *TruncatedLine, allocator: Allocator) void {
        if (self.owned) {
            allocator.free(self.text);
            allocator.free(self.runs);
        }
        self.* = undefined;
    }
};

pub const CharWidthCache = struct {
    ascii: [128]?Pixels = @splat(null),
    other: std.AutoHashMapUnmanaged(u21, Pixels) = .empty,

    pub fn deinit(self: *CharWidthCache, allocator: Allocator) void {
        self.other.deinit(allocator);
        self.* = .{};
    }
};

/// Shared by shaped and unshaped wrapping. Coordinates may be absolute or
/// relative to the current row as long as all arguments use the same frame.
pub fn WrapState(comptime B: type) type {
    return struct {
        const Self = @This();
        pub const Item = struct { at: B, x: f32 };
        start: Item,
        preferred: ?Item = null,

        pub fn init(at: B) Self {
            return .{ .start = .{ .at = at, .x = 0 } };
        }

        pub fn prefer(self: *Self, item: Item) void {
            self.preferred = item;
        }

        fn after(a: B, b: B) bool {
            if (B == usize) return a > b;
            return b.lessThan(a);
        }

        /// Retry the same item after a break. A carried suffix can overflow
        /// a second time. Keep an oversized first item intact on its own row.
        pub fn nextBreak(self: *Self, item: Item, end: f32, width: f32) ?Item {
            if (!after(item.at, self.start.at) or !(end - self.start.x > width)) return null;
            const candidate = self.preferred orelse item;
            self.preferred = null;
            self.start = if (after(candidate.at, self.start.at)) candidate else item;
            return self.start;
        }
    };
}

const Metrics = struct {
    context: *anyopaque,
    measure: *const fn (*anyopaque, FontId, Pixels, u21) anyerror!Pixels,

    fn init(system: anytype) Metrics {
        const T = @TypeOf(system);
        return .{
            .context = @ptrCast(@constCast(system)),
            .measure = struct {
                fn measure(ctx: *anyopaque, font_id: FontId, font_size: Pixels, cp: u21) anyerror!Pixels {
                    const sys: T = @ptrCast(@alignCast(ctx));
                    return sys.layoutWidth(font_id, font_size, cp);
                }
            }.measure,
        };
    }
};

const Opportunities = struct {
    iter: BreakIterator,
    pending: ?usize = null,

    fn init(text: []const u8) !Opportunities {
        return .{ .iter = try BreakIterator.init(text) };
    }

    fn take(self: *Opportunities, ix: usize) bool {
        while (true) {
            const at = self.pending orelse self.iter.next() orelse return false;
            if (at > ix) {
                self.pending = at;
                return false;
            }
            self.pending = null;
            if (at == ix) return true;
        }
    }
};

pub const LineWrapper = struct {
    pub const MAX_INDENT: u32 = 256;
    pub const MAX_POOLED_NON_ASCII_WIDTHS = 4096;

    allocator: Allocator,
    font_id: FontId,
    font_size: Pixels,
    metrics: Metrics,
    char_widths: CharWidthCache = .{},
    text_buffer: std.ArrayList(u8) = .empty,
    grapheme_offsets: std.ArrayList(usize) = .empty,

    pub fn init(allocator: Allocator, font_id: FontId, font_size: Pixels, system: anytype) LineWrapper {
        return .{ .allocator = allocator, .font_id = font_id, .font_size = font_size, .metrics = .init(system) };
    }

    pub fn deinit(self: *LineWrapper) void {
        self.char_widths.deinit(self.allocator);
        self.text_buffer.deinit(self.allocator);
        self.grapheme_offsets.deinit(self.allocator);
        self.* = undefined;
    }

    /// Consume the wrapper. The caller must deinit a returned cache with
    /// the original allocator or transfer it to a wrapper for the same font.
    pub fn intoPoolableWidths(self: *LineWrapper) ?CharWidthCache {
        defer self.deinit();
        if (self.char_widths.other.count() > MAX_POOLED_NON_ASCII_WIDTHS) return null;
        const result = self.char_widths;
        self.char_widths = .{};
        return result;
    }

    pub fn widthForChar(self: *LineWrapper, cp: u21) !Pixels {
        if (cp < 128) {
            const slot = &self.char_widths.ascii[cp];
            if (slot.*) |width| return width;
            const width = try self.metrics.measure(self.metrics.context, self.font_id, self.font_size, cp);
            slot.* = width;
            return width;
        }
        if (self.char_widths.other.get(cp)) |width| return width;
        const width = try self.metrics.measure(self.metrics.context, self.font_id, self.font_size, cp);
        try self.char_widths.other.put(self.allocator, cp, width);
        return width;
    }

    // Input comes from a validated string or a complete grapheme.
    fn measure(self: *LineWrapper, text: []const u8) !f32 {
        var iter = std.unicode.Utf8View.initUnchecked(text).iterator();
        var width: f32 = 0;
        while (iter.nextCodepoint()) |cp| width += (try self.widthForChar(cp)).value;
        return width;
    }

    pub fn widthForGrapheme(self: *LineWrapper, text: []const u8) !Pixels {
        _ = try std.unicode.Utf8View.init(text);
        return px(try self.measure(text));
    }

    pub const breakIndices = BreakIterator.init;

    fn joinedText(self: *LineWrapper, fragments: []const LineFragment) ![]const u8 {
        if (fragments.len == 1 and fragments[0] == .text) return fragments[0].text;
        self.text_buffer.clearRetainingCapacity();
        for (fragments) |fragment| switch (fragment) {
            .text => |text| {
                if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
                try self.text_buffer.appendSlice(self.allocator, text);
            },
            // A letter placeholder keeps the element attached to adjacent words.
            .element => |el| {
                if (el.len_utf8 > std.math.maxInt(usize) - self.text_buffer.items.len) return error.OutOfMemory;
                try self.text_buffer.appendNTimes(self.allocator, 'a', el.len_utf8);
            },
        };
        return self.text_buffer.items;
    }

    /// The iterator borrows this wrapper and its fragments. Finish iterating
    /// before the next wrapLine call on this wrapper.
    pub fn wrapLine(self: *LineWrapper, fragments: []const LineFragment, width: Pixels, indent: IndentAdjustment) !WrapIterator {
        const text = try self.joinedText(fragments);
        return .{
            .wrapper = self,
            .fragments = fragments,
            .width = width.value,
            .indent = indent,
            .opportunities = try .init(text),
            .graphemes = .initUnchecked(text),
        };
    }

    // Forward segmentation followed by reverse traversal keeps regional
    // indicator and Indic conjunct handling identical in both directions.
    fn reversedOffsets(self: *LineWrapper, graphemes: GraphemeIterator) ![]const usize {
        var iter = graphemes;
        self.grapheme_offsets.clearRetainingCapacity();
        while (iter.next() != null) try self.grapheme_offsets.append(self.allocator, iter.offset());
        return self.grapheme_offsets.items;
    }

    /// Return the half-open byte range to replace, or null if the text fits.
    /// The start and end always fall on extended grapheme boundaries.
    pub fn truncationRange(self: *LineWrapper, line: []const u8, width: Pixels, affix: []const u8, direction: TruncateFrom) !?ByteRange {
        const limit = width.value;
        const reserve = (try self.widthForGrapheme(affix)).value;
        var graphemes = try GraphemeIterator.init(line);
        var used: f32 = 0;
        switch (direction) {
            .end => {
                var cut: usize = 0;
                while (graphemes.next()) |g| {
                    const ix = graphemes.offset() - g.len;
                    if (used + reserve < limit) cut = ix;
                    used += try self.measure(g);
                    if (@floor(used) > limit) return .{ .start = trimEnd(line[0..cut]), .end = line.len };
                }
            },
            .start => {
                const offsets = try self.reversedOffsets(graphemes);
                var cut = line.len;
                var i = offsets.len;
                while (i != 0) {
                    i -= 1;
                    if (used + reserve < limit) cut = offsets[i];
                    used += try self.measure(line[if (i > 0) offsets[i - 1] else 0..offsets[i]]);
                    if (@floor(used) > limit) return .{ .start = 0, .end = cut };
                }
            },
            .middle => {
                if (try self.measure(line) <= limit) return null;
                const budget = limit - reserve;
                const all = ByteRange{ .start = 0, .end = line.len };
                if (budget <= 0) return all;
                const front_budget = budget * @as(f32, 2.0 / 3.0);
                const offsets = try self.reversedOffsets(graphemes);
                var front: usize = 0;
                for (offsets) |end| {
                    used += try self.measure(line[front..end]);
                    if (used > front_budget) break;
                    front = end;
                }
                used = 0;
                var back = line.len;
                var i = offsets.len;
                while (i != 0) {
                    i -= 1;
                    const start = if (i > 0) offsets[i - 1] else 0;
                    used += try self.measure(line[start..back]);
                    if (used > budget - front_budget) break;
                    back = start;
                }
                if (front >= back) return all;
                return .{ .start = front, .end = back };
            },
        }
        return null;
    }

    pub fn truncateLine(self: *LineWrapper, line: []const u8, width: Pixels, affix: []const u8, runs: []const TextRun, direction: TruncateFrom) !TruncatedLine {
        const removed = try self.truncationRange(line, width, affix, direction) orelse return .{ .text = line, .runs = runs };
        return replace(self.allocator, line, removed, affix, runs, direction);
    }

    /// Account for both word wrapping and explicit line breaks when
    /// truncating from the end. Start uses a flat budget and middle one row.
    pub fn truncateWrappedLine(self: *LineWrapper, text: []const u8, width: Pixels, max_lines: usize, affix: []const u8, runs: []const TextRun, direction: TruncateFrom) !TruncatedLine {
        if (max_lines == 0) return .{ .text = "", .runs = &.{} };
        const limit = width.value;
        switch (direction) {
            .start => return self.truncateLine(text, px(limit * @as(f32, @floatFromInt(max_lines))), affix, runs, direction),
            .middle => return self.truncateLine(text, width, affix, runs, direction),
            .end => {},
        }

        const reserve = (try self.widthForGrapheme(affix)).value;
        var row: usize = 0;
        var used: f32 = 0;
        var content = false;
        var wrapping = WrapState(usize).init(0);
        var cut: usize = 0;
        var breaks = try Opportunities.init(text);
        var graphemes = GraphemeIterator.initUnchecked(text);
        walk: while (graphemes.next()) |g| {
            const ix = graphemes.offset() - g.len;
            const opportunity = breaks.take(ix);
            if (std.mem.eql(u8, g, "\n") or std.mem.eql(u8, g, "\r\n")) {
                if (row == max_lines - 1) {
                    if (allTrimmable(text[graphemes.offset()..], false)) {
                        return replace(self.allocator, text, .{ .start = ix, .end = text.len }, "", runs, .end);
                    }
                    break;
                }
                row += 1;
                used = 0;
                content = false;
                wrapping = .init(graphemes.offset());
                cut = graphemes.offset();
                continue;
            }
            if (opportunity and content) wrapping.prefer(.{ .at = ix, .x = used });
            if (g[0] != ' ') content = true;
            var item = WrapState(usize).Item{ .at = ix, .x = used };
            used += try self.measure(g);
            while (wrapping.nextBreak(item, used, limit)) |boundary| {
                if (row == max_lines - 1) break :walk;
                row += 1;
                used -= boundary.x;
                item.x -= boundary.x;
                wrapping.start.x = 0;
                if (row == max_lines - 1) {
                    // Restore the part of the carried word that still fits.
                    cut = boundary.at;
                    var carried = try GraphemeIterator.init(text[cut..ix]);
                    var prefix: f32 = 0;
                    while (carried.next()) |part| {
                        prefix += try self.measure(part);
                        if (prefix + reserve > limit) break;
                        cut += part.len;
                    }
                }
            }
            if (row == max_lines - 1) {
                if (used > limit) break;
                if (used + reserve <= limit) cut = graphemes.offset();
            }
        } else return .{ .text = text, .runs = runs };
        return replace(self.allocator, text, .{ .start = trimEnd(text[0..cut]), .end = text.len }, affix, runs, .end);
    }

    /// Replace the hidden suffix at a hard break. Only the final visible row
    /// is shortened to make room for the affix.
    pub fn truncateAtHardBreak(self: *LineWrapper, text: []const u8, hard_break: usize, width: ?Pixels, affix: []const u8, runs: []const TextRun) !TruncatedLine {
        if (hard_break > text.len) return error.InvalidBoundary;
        _ = try std.unicode.Utf8View.init(text[0..hard_break]);
        _ = try std.unicode.Utf8View.init(affix);
        const visible = text[0..hard_break];
        var cut = visible.len;
        if (cut != 0 and visible[cut - 1] == '\r') cut -= 1;
        if (width) |limit| {
            const start = if (std.mem.findScalarLast(u8, visible[0..cut], '\n')) |i| i + 1 else 0;
            var used = try self.measure(affix);
            var iter = try GraphemeIterator.init(visible[start..cut]);
            while (iter.next()) |g| {
                used += try self.measure(g);
                if (used > limit.value) {
                    cut = start + iter.offset() - g.len;
                    break;
                }
            }
        }
        return replace(self.allocator, text, .{ .start = cut, .end = text.len }, affix, runs, .end);
    }
};

pub const WrapIterator = struct {
    const State = WrapState(usize);
    wrapper: *LineWrapper,
    fragments: []const LineFragment,
    width: f32,
    indent: IndentAdjustment,
    opportunities: Opportunities,
    graphemes: GraphemeIterator,
    fragment_ix: usize = 0,
    byte_ix: usize = 0,
    ix: usize = 0,
    first_content: ?usize = null,
    base_indent: ?u32 = null,
    wrapping: State = .init(0),
    used: f32 = 0,
    cluster: State.Item = .{ .at = 0, .x = 0 },
    measured: bool = false,

    fn nextRow(self: *WrapIterator) !?Boundary {
        const previous = self.wrapping.start.at;
        const item = self.wrapping.nextBreak(self.cluster, self.used, self.width) orelse return null;
        if (self.base_indent == null) {
            if (self.first_content) |start| self.base_indent = @intCast(@min(LineWrapper.MAX_INDENT, start -| previous));
        }
        const space = (try self.wrapper.widthForChar(' ')).value;
        const next_indent = switch (self.indent) {
            .no_indent => 0,
            .same_indent => self.base_indent orelse 0,
            .extra_columns => |extra| blk: {
                const base = self.base_indent orelse break :blk 0;
                const candidate = base +| extra;
                const headroom = @max(self.used - item.x, space * 2);
                if (space * @as(f32, @floatFromInt(candidate)) + headroom > self.width) break :blk 0;
                break :blk @min(LineWrapper.MAX_INDENT, candidate);
            },
        };
        const indent_width = space * @as(f32, @floatFromInt(next_indent));
        self.used = (self.used - item.x) + indent_width;
        self.cluster.x = (self.cluster.x - item.x) + indent_width;
        self.wrapping.start.x = 0;
        return .{ .ix = item.at, .next_indent = next_indent };
    }

    pub fn next(self: *WrapIterator) !?Boundary {
        while (true) {
            if (self.measured) {
                if (try self.nextRow()) |b| return b;
            }
            if (self.fragment_ix == self.fragments.len) return null;
            const fragment = self.fragments[self.fragment_ix];
            const ix = self.ix;
            var character: ?u21 = null;
            switch (fragment) {
                .text => |bytes| {
                    if (self.byte_ix == bytes.len) {
                        self.byte_ix = 0;
                        self.fragment_ix += 1;
                        self.measured = false;
                        continue;
                    }
                    var iter = std.unicode.Utf8View.initUnchecked(bytes[self.byte_ix..]).iterator();
                    character = iter.nextCodepoint().?;
                    self.byte_ix += iter.i;
                    self.ix += iter.i;
                },
                .element => |el| {
                    self.ix += el.len_utf8;
                    self.fragment_ix += 1;
                },
            }
            while (self.graphemes.offset() < ix) {
                if (self.graphemes.next() == null) break;
            }
            const at_start = self.graphemes.offset() == ix and self.graphemes.next() != null;
            if (at_start) self.cluster = .{ .at = ix, .x = self.used };
            if (self.opportunities.take(ix) and at_start and self.first_content != null)
                self.wrapping.prefer(self.cluster);
            if (character == '\n') {
                self.measured = false;
                continue;
            }
            if (character != ' ' and self.first_content == null) self.first_content = ix;
            self.used += if (character) |cp| (try self.wrapper.widthForChar(cp)).value else fragment.element.width.value;
            self.measured = true;
        }
    }
};

fn allTrimmable(text: []const u8, punctuation: bool) bool {
    var iter = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (iter.nextCodepoint()) |cp| switch (cp) {
        9...13, 0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => {},
        '!'...'/', ':'...'@', '['...0x60, '{'...'~' => if (!punctuation) return false,
        else => return false,
    };
    return true;
}

fn trimEnd(text: []const u8) usize {
    var end: usize = 0;
    var iter = GraphemeIterator.init(text) catch unreachable;
    while (iter.next()) |g| {
        if (!allTrimmable(g, true)) end = iter.offset();
    }
    return end;
}

fn replace(allocator: Allocator, text: []const u8, removed: ByteRange, affix: []const u8, runs: []const TextRun, direction: TruncateFrom) !TruncatedLine {
    const result = try std.mem.concat(allocator, u8, &.{ text[0..removed.start], affix, text[removed.end..] });
    errdefer allocator.free(result);
    return .{
        .text = result,
        .runs = try truncateRuns(allocator, runs, removed, affix, direction),
        .owned = true,
    };
}

/// Preserve the style on the removed side of the cut. The caller owns the
/// returned slice. Each run's font descriptor still borrows the input data.
pub fn truncateRuns(allocator: Allocator, runs: []const TextRun, removed: ByteRange, affix: []const u8, direction: TruncateFrom) ![]TextRun {
    const affix_index = if (direction == .start) removed.end -| 1 else removed.start;
    var result: std.ArrayList(TextRun) = .empty;
    defer result.deinit(allocator);
    var start: usize = 0;
    for (runs) |run| {
        const end = std.math.add(usize, start, run.len) catch return error.InvalidRunLength;
        var front = @min(removed.start -| start, run.len);
        var back = @min(end -| removed.end, run.len);
        if (start <= affix_index and affix_index < end) {
            const part = if (direction == .start) &back else &front;
            part.* = std.math.add(usize, part.*, affix.len) catch return error.InvalidRunLength;
        }
        if (front != 0) try result.append(allocator, run.withLen(front));
        if (back != 0) try result.append(allocator, run.withLen(back));
        start = end;
    }
    return result.toOwnedSlice(allocator);
}

test {
    _ = @import("line_wrapper/breaks.zig");
    _ = @import("line_wrapper/tests.zig");
}
