//! Internal row search shared by LineLayout and the differential verifier.
//! The proof in tools/verify/Reflow.lean assumes the comparison against
//! width is monotone on the suffix. Cluster starts need no such ordering.
const std = @import("std");
const layout = @import("../line_layout.zig");
const ShapedGlyph = layout.ShapedGlyph;

pub inline fn firstClusterPast(glyphs: []const ShapedGlyph, plan: []const layout.Break, start: usize, hint: usize, origin: f32, width: f32) usize {
    std.debug.assert(glyphs.len == plan.len and start <= glyphs.len);
    var end = firstPast(glyphs, start, hint, origin, width);
    // A glyph inside a shaping or grapheme cluster cannot end a row.
    while (end < plan.len and plan[end] == .continuation) end += 1;
    return end;
}

// Find the first glyph whose x is past the available row width. Keep
// the subtraction in the same order as WrapState, including at f32
// rounding boundaries. A preceding row's span is only a search hint.
fn firstPast(glyphs: []const ShapedGlyph, start: usize, hint: usize, origin: f32, width: f32) usize {
    if (hint >= start and hint < glyphs.len and glyphs[hint].position.x.value - origin > width and
        (hint == start or !(glyphs[hint - 1].position.x.value - origin > width))) return hint;

    // Exponential search costs little even for many very short rows.
    var low = start;
    var high = start;
    var step: usize = 1;
    while (high < glyphs.len and !(glyphs[high].position.x.value - origin > width)) {
        low = high + 1;
        high = @min(high +| step, glyphs.len);
        step *|= 2;
    }
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (glyphs[mid].position.x.value - origin > width) high = mid else low = mid + 1;
    }
    return low;
}
