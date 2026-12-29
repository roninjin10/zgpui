//! Highlight composition and a sweep over two possibly overlapping lists.
const std = @import("std");
const c = @import("../color.zig");
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const TextStyle = @import("../style.zig").TextStyle;
const valueEql = @import("../arc_cow.zig").valueEql;

pub const HighlightStyle = struct {
    color: ?c.Hsla = null,
    font_weight: ?f.FontWeight = null,
    font_style: ?f.FontStyle = null,
    background_color: ?c.Hsla = null,
    underline: ?f.UnderlineStyle = null,
    strikethrough: ?f.StrikethroughStyle = null,
    fade_out: ?f32 = null,

    pub const Context = f.HashContext(HighlightStyle);

    pub fn from(value: anytype) HighlightStyle {
        return switch (@TypeOf(value)) {
            HighlightStyle => value,
            c.Hsla, c.Rgba => .{ .color = c.Hsla.from(value) },
            f.FontWeight => .{ .font_weight = value },
            f.FontStyle => .{ .font_style = value },
            TextStyle, *TextStyle, *const TextStyle => .{
                .color = value.color,
                .font_weight = value.font_weight,
                .font_style = value.font_style,
                .background_color = value.background_color,
                .underline = value.underline,
                .strikethrough = value.strikethrough,
            },
            else => @compileError("expected a color, font weight, font style, text style or highlight"),
        };
    }

    /// Overlay the later style. Foreground colors blend and a second fade
    /// scales the first fade. Other properties use the last supplied value.
    pub fn highlight(self: HighlightStyle, later: HighlightStyle) HighlightStyle {
        var result = self;
        if (later.color) |color| result.color = if (self.color) |base| base.blend(color) else color;
        if (later.font_weight) |weight| result.font_weight = weight;
        if (later.font_style) |style| result.font_style = style;
        if (later.background_color) |color| result.background_color = color;
        if (later.underline) |underline| result.underline = underline;
        if (later.strikethrough) |strike| result.strikethrough = strike;
        if (later.fade_out) |fade| {
            if (self.fade_out) |base| {
                const scaled = base * (1 + fade);
                // Comparisons preserve NaN instead of selecting either bound.
                result.fade_out = if (scaled < 0) 0 else if (scaled > 1) 1 else scaled;
            } else result.fade_out = fade;
        }
        return result;
    }

    fn fadeBits(self: HighlightStyle) ?u32 {
        return if (self.fade_out) |fade| g.canonicalFloatBits(fade) else null;
    }

    pub fn eql(self: HighlightStyle, other: HighlightStyle) bool {
        return self.fadeBits() == other.fadeBits() and self.font_style == other.font_style and
            valueEql(self.font_weight, other.font_weight) and valueEql(self.color, other.color) and
            valueEql(self.background_color, other.background_color) and valueEql(self.underline, other.underline) and
            valueEql(self.strikethrough, other.strikethrough);
    }

    pub fn hash(self: HighlightStyle) u64 {
        var state = std.hash.Wyhash.init(0);
        inline for (.{ self.color, self.font_weight, self.background_color, self.underline, self.strikethrough }) |field| {
            const digest: ?u64 = if (field) |value| value.hash() else null;
            std.hash.autoHash(&state, digest);
        }
        std.hash.autoHash(&state, self.font_style);
        std.hash.autoHash(&state, self.fadeBits());
        return state.final();
    }
};

/// Half-open UTF-8 byte range.
pub const HighlightSpan = struct {
    start: usize,
    end: usize,
    style: HighlightStyle,

    pub fn init(start: usize, end: usize, value: anytype) HighlightSpan {
        return .{ .start = start, .end = end, .style = .from(value) };
    }
};

const Tree = std.Treap(usize, std.math.order);
const Layer = struct { style: HighlightStyle, node: Tree.Node };
const Event = struct {
    offset: usize,
    layer: usize,
    start: bool,

    fn lessThan(_: void, a: Event, b: Event) bool {
        return a.offset < b.offset;
    }
};

/// Owns both input styles and traversal storage. Copies are not independent.
/// Call deinit exactly once, even if iteration stops early.
pub const CombinedHighlights = struct {
    allocator: std.mem.Allocator,
    layers: []Layer,
    events: []Event,
    active: Tree = .{},
    index: usize = 0,
    offset: usize = 0,

    pub fn deinit(self: *CombinedHighlights) void {
        self.allocator.free(self.layers);
        self.allocator.free(self.events);
        self.* = undefined;
    }

    /// Each event boundary starts a new span, even if two neighbors have the
    /// same style. The active set is ordered by input priority, not offset.
    pub fn next(self: *CombinedHighlights) ?HighlightSpan {
        while (self.index < self.events.len) {
            const event = self.events[self.index];
            const begin = self.offset;
            self.offset = event.offset;
            if (begin < self.offset and self.active.root != null) {
                var layers = self.active.inorderIterator();
                var combined: HighlightStyle = .{};
                while (layers.next()) |node| combined = combined.highlight(self.layers[node.key].style);
                return .{ .start = begin, .end = self.offset, .style = combined };
            }
            var entry = self.active.getEntryFor(event.layer);
            entry.set(if (event.start) &self.layers[event.layer].node else null);
            self.index += 1;
        }
        return null;
    }
};

/// Combine a followed by b. Later input spans always overlay earlier spans.
/// No ordering or disjointness requirement is imposed on either list.
pub fn combineHighlights(allocator: std.mem.Allocator, a: []const HighlightSpan, b: []const HighlightSpan) std.mem.Allocator.Error!CombinedHighlights {
    var count: usize = 0;
    for ([_][]const HighlightSpan{ a, b }) |list| {
        for (list) |span| {
            if (span.start < span.end) count += 1;
        }
    }
    const layers = try allocator.alloc(Layer, count);
    errdefer allocator.free(layers);
    const events = try allocator.alloc(Event, count * 2);
    var index: usize = 0;
    for ([_][]const HighlightSpan{ a, b }) |list| {
        for (list) |span| {
            if (span.start >= span.end) continue;
            layers[index].style = span.style;
            events[index * 2] = .{ .offset = span.start, .layer = index, .start = true };
            events[index * 2 + 1] = .{ .offset = span.end, .layer = index, .start = false };
            index += 1;
        }
    }
    std.mem.sortUnstable(Event, events, {}, Event.lessThan);
    return .{ .allocator = allocator, .layers = layers, .events = events };
}
