//! Cases from the upstream style.rs test module and Zig ownership checks.
const std = @import("std");
const t = std.testing;
const eq = t.expectEqual;
const expect = t.expect;
const g = @import("../geometry.zig");
const c = @import("../color.zig");
const f = @import("../font.zig");
const s = @import("../style.zig");
const px = g.px;
const rems = g.rems;
const point = g.point;
const size = g.size;
const bounds = g.bounds;
const device = g.DevicePixels.init;
const red = c.red;
const green = c.green;
const blue = c.blue;
const yellow = c.yellow;
const Style = s.Style;
const Patch = s.StyleRefinement;
const HighlightStyle = s.HighlightStyle;
const span = s.HighlightSpan.init;

test "style defaults and refinement conversion follow distinct upstream defaults" {
    const base: Style = .{};
    try eq(s.Display.block, base.display);
    try eq(s.Visibility.visible, base.visibility);
    try eq(g.Point(s.Overflow){ .x = .visible, .y = .visible }, base.overflow);
    try eq(s.Position.relative, base.position);
    try expect(base.size.width == .auto and base.inset.top == .auto);
    try expect(base.margin.isZero() and base.padding.isZero() and base.gap.isZero());
    try expect(base.flex_basis == .auto and base.flex_grow == 0 and base.flex_shrink == 1);
    try expect(base.textStyle() == null);
    try expect(base.eql(Style.fromCascade(&.{})));
    const converted = Style.fromRefinement(.{});
    try eq(s.Display.flex, converted.display);
    try eq(0, converted.flex_shrink);
    try expect(converted.size.isZero() and converted.inset.isZero() and converted.flex_basis.isZero());
    try eq(s.BorderStyle.solid, converted.border_style);
    try eq(4, @sizeOf(s.BorderStyle));
    try expect((Patch{}).isEmpty());
    const text = s.TextStyle{};
    try eq(px(26), text.lineHeightInPixels(px(16)));
    try expect(text.font().eql(f.Font.init(".SystemUIFont")));
    try expect(s.TextStyle.fromRefinement(.{}).font_size.isZero());
}

test "style text refinements accumulate without replacing sibling fields" {
    const first: Patch = .{
        .padding = .{ .left = .from(px(8)) },
        .text = .{ .font_size = .from(px(20)) },
        .border_color = red(),
    };
    const second: Patch = .{
        .padding = .{ .top = .from(px(4)) },
        .text = .{ .font_weight = .SEMIBOLD },
        .opacity = 0.7,
    };
    const patch = Patch.fromCascade(&.{ first, null, second });
    const result = patch.resolve();
    try eq(g.AbsoluteLength.from(px(20)), result.textStyle().?.font_size.?);
    try eq(f.FontWeight.SEMIBOLD, result.text.font_weight.?);
    try eq(g.DefiniteLength.from(px(8)), result.padding.left);
    try eq(g.DefiniteLength.from(px(4)), result.padding.top);
    try expect(result.isSupersetOf(first) and result.isSupersetOf(second));
    try expect(patch.isSupersetOf(first) and patch.isSupersetOf(second));
    try expect(!first.isSupersetOf(second));
    try expect(patch.subtract(second).eql(first));
    try expect(patch.subtract(patch).isEmpty());
    try expect(result.subtract(patch).padding.top == null);
    try expect(result.eql(Style.fromCascade(&.{ first, second })));
    var updated: Style = .{};
    updated.refine(first);
    updated.refine(second);
    try expect(updated.eql(result));
    var grid: Patch = .{};
    grid.gridLocationMut().column.start = .{ .line = -1 };
    grid.gridLocationMut().row.end = .{ .span = 2 };
    try eq(-1, grid.grid_location.?.column.start.line);
    try eq(2, grid.grid_location.?.row.end.span);
}

test "style object fit rejects zero, negative device coordinates and non-finite aspect ratios" {
    const origin = point(px(10), px(20));
    const frame = bounds(origin, size(px(100), px(100)));
    const empty = bounds(origin, .{});
    for (std.meta.tags(s.ObjectFit)) |mode| {
        for ([_]i32{ -10, 0 }) |bad| {
            try eq(empty, mode.getBounds(frame, .init(device(bad), device(bad))));
            try eq(empty, mode.getBounds(frame, .init(device(100), device(bad))));
            try eq(empty, mode.getBounds(frame, .init(device(bad), device(100))));
        }
        for ([_]f32{ -10, 0, std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |bad| {
            for ([_]g.Size(g.Pixels){ size(px(bad), px(100)), size(px(100), px(bad)) }) |invalid| {
                try eq(empty, mode.fit(frame, invalid));
                try eq(empty, mode.fit(bounds(origin, invalid), frame.size));
            }
        }
        try eq(empty, mode.fit(empty, frame.size));
    }
}

test "style object fit centers containment, coverage and scale-down with translated frames" {
    const frame = bounds(point(px(10), px(20)), size(px(100), px(100)));
    const wide = size(device(200), device(100));
    const contained = bounds(point(px(10), px(45)), size(px(100), px(50)));
    try eq(contained, s.ObjectFit.contain.getBounds(frame, wide));
    try eq(contained, s.ObjectFit.scale_down.getBounds(frame, wide));
    try eq(bounds(point(px(-40), px(20)), size(px(200), px(100))), s.ObjectFit.cover.getBounds(frame, wide));
    try eq(frame, s.ObjectFit.fill.getBounds(frame, wide));
    try eq(bounds(frame.origin, size(px(200), px(100))), s.ObjectFit.none.getBounds(frame, wide));
    try eq(bounds(point(px(35), px(45)), size(px(50), px(50))), s.ObjectFit.scale_down.getBounds(frame, size(device(50), device(50))));
    const tall = size(device(40), device(80));
    try eq(bounds(point(px(35), px(20)), size(px(50), px(100))), s.ObjectFit.contain.getBounds(frame, tall));
    try eq(bounds(point(px(10), px(-30)), size(px(100), px(200))), s.ObjectFit.cover.getBounds(frame, tall));
}

test "style overflow clipping respects axes and transparent borders" {
    const frame = bounds(point(px(10), px(20)), size(px(100), px(50)));
    var style: Style = .{
        .border_widths = .{ .top = .from(px(1)), .right = .from(px(2)), .bottom = .from(px(3)), .left = .from(rems(0.25)) },
        .border_color = red(),
    };
    try expect(style.overflowMask(frame, px(16)) == null);
    style.overflow.x = .hidden;
    const first = style.overflowMask(frame, px(16)).?;
    try eq(bounds(point(px(14), px(20)), size(px(94), px(50))), first.bounds);
    style.overflow = .{ .x = .visible, .y = .scroll };
    const second = style.overflowMask(frame, px(16)).?;
    try eq(bounds(point(px(10), px(21)), size(px(100), px(46))), second.bounds);
    style.overflow.x = .clip;
    const both = style.overflowMask(frame, px(16)).?;
    try eq(bounds(point(px(14), px(21)), size(px(94), px(46))), both.bounds);
    try eq(both, first.intersect(second));
    try eq(both.bounds.scale(2), both.scale(2).bounds);
    style.border_color = c.transparentBlack();
    try eq(frame, style.overflowMask(frame, px(16)).?.bounds);
    style.border_color = null;
    try eq(frame, style.overflowMask(frame, px(16)).?.bounds);
    try expect(!style.hasOpaqueBackground());
    style.background = .from(c.transparentBlack());
    try expect(!style.hasOpaqueBackground());
    style.background = .from(c.red().alpha(0.01));
    try expect(style.hasOpaqueBackground());
}

test "style highlight overlay blends colors, overrides attributes and composes fades" {
    const blank = HighlightStyle{};
    const first = HighlightStyle{
        .color = red(),
        .strikethrough = .{ .thickness = px(2), .color = blue() },
        .fade_out = 0.25,
        .font_style = .italic,
        .font_weight = .LIGHT,
        .background_color = yellow(),
        .underline = .{ .thickness = px(2), .color = red(), .wavy = true },
    };
    try expect(blank.highlight(blank).eql(blank));
    try expect(first.highlight(blank).eql(first));
    try expect(blank.highlight(first).eql(first));
    const second = HighlightStyle{
        .color = blue().alpha(0.7),
        .strikethrough = .{ .thickness = px(4), .color = red() },
        .fade_out = 0.5,
        .font_style = .oblique,
        .font_weight = .EXTRA_BOLD,
        .background_color = green(),
        .underline = .{ .thickness = px(4) },
    };
    var expected = second;
    expected.color = red().blend(second.color.?);
    expected.fade_out = 0.375;
    const result = first.highlight(second);
    try expect(result.eql(expected));
    try eq(expected.hash(), result.hash());
    try eq(1.0, result.highlight(.{ .fade_out = 5 }).fade_out.?);
    try expect(std.math.isNan(result.highlight(.{ .fade_out = std.math.nan(f32) }).fade_out.?));
    const a: HighlightStyle = .{ .fade_out = -0.0 };
    const b: HighlightStyle = .{ .fade_out = 0.0 };
    try expect(a.eql(b) and a.hash() == b.hash());
    const text = (s.TextStyle{}).highlight(first);
    try eq(0.75, text.color.a);
    try eq(f.FontWeight.LIGHT, text.font_weight);
    try eq(f.FontStyle.italic, text.font_style);
    try eq(text.color, HighlightStyle.from(&text).color.?);
    const run = text.toRun(12);
    try eq(12, run.len);
    try expect(run.font.eql(text.font()));
    try eq(text.underline, run.underline);
    try eq(text.strikethrough, run.strikethrough);
    try eq(text.background_color, run.background_color);
    try eq(c.rgb(0xaabbcc).toHsla(), HighlightStyle.from(c.rgb(0xaabbcc)).color.?);
}

test "style later highlights have priority when endpoints coincide" {
    const colors = [_]c.Hsla{ red(), green(), blue(), yellow() };
    for (colors) |first| {
        for (colors) |second| {
            for (colors) |third| {
                var combined = try s.combineHighlights(t.allocator, &.{ span(0, 4, first), span(0, 4, second) }, &.{span(0, 4, third)});
                defer combined.deinit();
                try eq(span(0, 4, third), combined.next().?);
                try expect(combined.next() == null);
            }
        }
    }
}

test "style combineHighlights splits ranges at boundaries and orders layers by input" {
    const a = [_]s.HighlightSpan{
        span(0, 5, green()),
        span(4, 10, f.FontWeight.BOLD),
        span(15, 20, yellow()),
        span(19, 19, red()),
    };
    const b = [_]s.HighlightSpan{
        span(2, 6, f.FontStyle.italic),
        span(1, 3, blue()),
        span(21, 23, red()),
        span(27, 23, red()),
    };
    var iterator = try s.combineHighlights(t.allocator, &a, &b);
    defer iterator.deinit();
    const expected = [_]s.HighlightSpan{
        span(0, 1, green()),
        span(1, 2, blue()),
        span(2, 3, HighlightStyle{ .color = blue(), .font_style = .italic }),
        span(3, 4, HighlightStyle{ .color = green(), .font_style = .italic }),
        span(4, 5, HighlightStyle{ .color = green(), .font_style = .italic, .font_weight = .BOLD }),
        span(5, 6, HighlightStyle{ .font_style = .italic, .font_weight = .BOLD }),
        span(6, 10, f.FontWeight.BOLD),
        span(15, 20, yellow()),
        span(21, 23, red()),
    };
    for (expected) |want| try eq(want, iterator.next().?);
    try expect(iterator.next() == null);
    try expect(iterator.next() == null);
    var empty = try s.combineHighlights(t.allocator, &.{}, &.{});
    defer empty.deinit();
    try expect(empty.next() == null);
}

fn allocateAndStop(allocator: std.mem.Allocator) !void {
    var combined = try s.combineHighlights(allocator, &.{span(0, 5, c.red())}, &.{span(3, 15, c.blue())});
    defer combined.deinit();
    try eq(span(0, 3, c.red()), combined.next().?);
}

test "style combineHighlights releases all memory on partial iteration and allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, allocateAndStop, .{});
}

test "style sparse JSON settings preserve PascalCase enums and omit empty subtrees" {
    const expected =
        \\{"display":"Flex","overflow":{"y":"Scroll"},"padding":{"left":"4px"},"border_style":"Dashed","text":{"font_family":"Mono","font_size":"1.5rem","text_overflow":{"TruncateMiddle":"…"}},"mouse_cursor":"IBeam","grid_cols":{"repeat":3,"min_size":"MaxContent"}}
    ;
    const value = Patch{
        .display = .flex,
        .overflow = .{ .y = .scroll },
        .padding = .{ .left = .from(px(4)) },
        .border_style = .dashed,
        .text = .{ .font_family = "Mono", .font_size = .from(rems(1.5)), .text_overflow = .{ .truncate_middle = "…" } },
        .mouse_cursor = .i_beam,
        .grid_cols = .{ .repeat = 3, .min_size = .max_content },
    };
    try t.expectFmt("{}", "{f}", .{std.json.fmt(Patch{}, .{})});
    try t.expectFmt(expected, "{f}", .{std.json.fmt(value, .{})});
    var parsed = try std.json.parseFromSlice(Patch, t.allocator, expected, .{});
    defer parsed.deinit();
    try expect(value.eql(parsed.value));
    var dynamic = try std.json.parseFromSlice(std.json.Value, t.allocator, expected, .{});
    defer dynamic.deinit();
    var tree = try std.json.parseFromValue(Patch, t.allocator, dynamic.value, .{});
    defer tree.deinit();
    try expect(value.eql(tree.value));
    try t.expectError(error.InvalidEnumTag, std.json.parseFromSlice(Patch, t.allocator, "{\"display\":\"flex\"}", .{}));
    try t.expectError(error.MissingField, std.json.parseFromSlice(Patch, t.allocator, "{\"grid_cols\":{\"repeat\":3}}", .{}));
    var schema = try std.json.parseFromSlice(std.json.Value, t.allocator, Patch.json_schema, .{});
    defer schema.deinit();
    const debug_fields = if (@import("builtin").mode == .debug) 0 else 2;
    try eq(@typeInfo(Patch).@"struct".field_names.len - debug_fields, schema.value.object.get("properties").?.object.count());
}

test "style JSON round-trips fills, shadows and all platform cursor variants" {
    const shadows = [_]s.BoxShadow{s.BoxShadow.init(px(-2), px(4), red()).blurRadius(px(8)).spreadRadius(px(-1)).withInset()};
    for (std.meta.tags(s.CursorStyle)) |cursor| {
        const patch = Patch{
            .mouse_cursor = cursor,
            .background = .from(c.black()),
            .box_shadow = &shadows,
        };
        const serialized = try std.json.Stringify.valueAlloc(t.allocator, patch, .{});
        defer t.allocator.free(serialized);
        var value = try std.json.parseFromSlice(Patch, t.allocator, serialized, .{});
        defer value.deinit();
        try expect(patch.eql(value.value));
    }
}

test "cursor enumeration interleaves both ends and huge skips exhaust it" {
    var both = s.CursorStyle.iter();
    try eq(21, both.len());
    try eq(s.CursorStyle.arrow, both.next().?);
    try eq(s.CursorStyle.contextual_menu, both.nextBack().?);
    try eq(s.CursorStyle.pointing_hand, both.nth(4).?);
    try eq(14, both.len());
    try expect(both.nth(std.math.maxInt(usize)) == null);
    try expect(both.next() == null and both.nextBack() == null);
    var all = s.CursorStyle.iter();
    for (std.meta.tags(s.CursorStyle)) |cursor| try eq(cursor, all.next().?);
    try eq(0, all.len());
}

test "a group style owns its retained name and refines a style" {
    var value = s.GroupStyle{ .group = try .init(t.allocator, "toolbar-action-buttons"), .style = .{ .opacity = 0.75 } };
    var copy = value.clone();
    defer copy.deinit();
    value.deinit();
    try t.expectEqualStrings("toolbar-action-buttons", copy.group.asStr());
    try eq(0.75, copy.style.resolve().opacity.?);
}

test "generic style cascades merge nested changes and borrow font data for the frame" {
    const r = @import("../refineable.zig");
    const D = r.Refineable(Style);
    try eq(Patch, D.Refinement);
    try eq(Patch, r.Refinement(Patch));
    try eq(s.TextStyleRefinement, r.Refinement(s.TextStyle));

    const features = f.FontFeatures.disableLigatures();
    const fallbacks = f.FontFallbacks.fromFonts(&.{ "Mono", "Emoji" });
    const first: Patch = .{
        .size = .{ .height = .from(px(16)) },
        .padding = .{ .left = .from(px(1)) },
        .text = .{ .font_features = features, .font_fallbacks = fallbacks, .font_family = "Source" },
    };
    const second: Patch = .{
        .size = .{ .width = .from(g.relative(0.5)) },
        .padding = .{ .top = .from(rems(2)) },
        .text = .{ .font_size = .from(px(24)), .font_family = "Title" },
    };
    var layers = r.Cascade(Style).init(t.allocator);
    defer layers.deinit();
    layers.base().* = first;
    const low = try layers.reserve();
    const high = try layers.reserve();
    try layers.set(high, second);
    try layers.set(low, .{ .opacity = 0.25, .text = .{ .font_fallbacks = .fromFonts(&.{}) } });
    try eq(0, layers.merged().text.font_fallbacks.?.families.len);
    try layers.set(low, null);
    const merged = layers.merged();
    try expect(merged.eql(first.refined(second)));
    try expect(D.fromCascade(&layers).eql(merged.resolve()));
    try expect(D.fromRefinement(merged).eql(Style.fromRefinement(merged)));
    try expect(D.isSupersetOf(&merged, &second));
    try expect(D.subtract(&merged, &second).eql(merged.subtract(second)));
    try expect(merged.text.font_features.?.items.ptr == features.items.ptr);
    try expect(merged.text.font_fallbacks.?.families.ptr == fallbacks.families.ptr);
    try t.expectEqualStrings("Title", merged.text.font_family.?);
    try expect(merged.text.font_features.?.isCaltEnabled().? == false);
    try eq(2, merged.text.font_fallbacks.?.families.len);
}

test "style wire types follow serde through token and value decoders" {
    const cases = [_][]const u8{
        "{\"opacity\":\"0.5\"}",
        "{\"flex_grow\":\"2\"}",
        "{\"text\":{\"font_family\":[65,66]}}",
        "{\"text\":{\"text_overflow\":{\"Truncate\":[65]}}}",
        "{\"text\":{\"line_clamp\":3.0}}",
        "{\"grid_cols\":{\"repeat\":\"3\",\"min_size\":\"Zero\"}}",
        "{\"grid_location\":{\"row\":{\"start\":{\"Span\":\"3\"},\"end\":\"Auto\"},\"column\":{\"start\":\"Auto\",\"end\":\"Auto\"}}}",
    };
    for (cases) |input| {
        try t.expectError(error.UnexpectedToken, std.json.parseFromSlice(Patch, t.allocator, input, .{}));
        const value = try std.json.parseFromSlice(std.json.Value, t.allocator, input, .{});
        defer value.deinit();
        try t.expectError(error.UnexpectedToken, std.json.parseFromValue(Patch, t.allocator, value.value, .{}));
    }
    const input =
        \\{"future":42,"text":{"line_clamp":3,"future":"ignored"},"grid_cols":{"repeat":2,"min_size":"Zero","future":null},"opacity":null}
    ;
    const parsed = try std.json.parseFromSlice(Patch, t.allocator, input, .{});
    defer parsed.deinit();
    try eq(3, parsed.value.text.line_clamp.?);
    try eq(2, parsed.value.grid_cols.?.repeat);
    try expect(parsed.value.opacity == null);
    const dynamic = try std.json.parseFromSlice(std.json.Value, t.allocator, input, .{});
    defer dynamic.deinit();
    const from_value = try std.json.parseFromValue(Patch, t.allocator, dynamic.value, .{});
    defer from_value.deinit();
    try expect(parsed.value.eql(from_value.value));
}

test "style generic schema embeds structured geometry and text properties" {
    const r = @import("../refineable.zig");
    const D = r.Refineable(Style);
    const raw = try std.json.Stringify.valueAlloc(t.allocator, D.json_schema, .{});
    defer t.allocator.free(raw);
    try t.expectEqualStrings(Patch.json_schema, raw);
    const tree = try std.json.parseFromSlice(std.json.Value, t.allocator, raw, .{});
    defer tree.deinit();
    const properties = tree.value.object.get("properties").?.object;
    try t.expectEqualStrings("object", properties.get("padding").?.object.get("type").?.string);
    const family = properties.get("text").?.object.get("properties").?.object.get("font_family").?;
    try t.expectEqualStrings("string", family.object.get("anyOf").?.array.items[0].object.get("type").?.string);
    const debug = @import("builtin").mode == .debug;
    try eq(debug, properties.get("debug") != null);
    try eq(debug, properties.get("debug_below") != null);

    const saved: Patch = .{ .debug = true, .debug_below = true };
    const expected = if (debug) "{\"debug\":true,\"debug_below\":true}" else "{}";
    try t.expectFmt(expected, "{f}", .{std.json.fmt(D.json(&saved), .{})});
    const decoded = try D.parseJson(t.allocator, "{\"debug\":true,\"debug_below\":true}");
    defer decoded.deinit();
    try eq(debug, decoded.value.debug != null);
    try eq(debug, decoded.value.debug_below != null);
}
