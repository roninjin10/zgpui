const std = @import("std");
const t = std.testing;
const eq = t.expectEqual;
const expect = t.expect;
const g = @import("../geometry.zig");
const s = @import("../style.zig");
const api = @import("../styled.zig");
const styled = api.styled;
const Patch = s.StyleRefinement;
const px = g.px;
const rems = g.rems;
const f = @import("../font.zig");
const c = @import("../color.zig");

test "styled box setters update only the requested sides" {
    const patch = styled(Patch{}).flex().gap2().wFull().px4().ptNeg1p5().mb1_2().hAuto().finish();
    try eq(s.Display.flex, patch.display.?);
    try eq(g.DefiniteLength.from(rems(0.5)), patch.gap.width.?);
    try eq(g.Length.from(g.relative(1)), patch.size.width.?);
    try eq(g.DefiniteLength.from(rems(1)), patch.padding.left.?);
    try eq(patch.padding.left, patch.padding.right);
    try eq(g.DefiniteLength.from(rems(-0.375)), patch.padding.top.?);
    try eq(g.Length.from(g.relative(0.5)), patch.margin.bottom.?);
    try expect(patch.padding.bottom == null);
    try expect(patch.size.height.? == .auto);
}

fn addGap(builder: api.Styled(Patch)) api.Styled(Patch) {
    return builder.gap3().gapX(px(14));
}

test "styled elements work by value, by mutable pointer, and by direct aliases" {
    const Element = struct {
        patch: Patch = .{},
        label: []const u8,

        pub fn style(self: *@This()) *Patch {
            return &self.patch;
        }

        const Ops = api.Methods(@This());
        pub const flex = Ops.flex;
        pub const wFull = Ops.wFull;
        pub const roundedTlSm = Ops.roundedTlSm;
        pub const fontWeight = Ops.fontWeight;
    };
    var original = Element{ .label = "Hello" };
    const result = styled(original).flex().wFull().roundedTlSm().fontWeight(.BOLD).finish();
    try expect(original.patch.isEmpty());
    try t.expectEqualStrings(original.label, result.label);
    const direct = original.flex().wFull().roundedTlSm().fontWeight(.BOLD);
    try expect(result.patch.eql(direct.patch));
    const pointer = styled(&original).flex().wFull().roundedTlSm().fontWeight(.BOLD).finish();
    try expect(pointer == &original);
    try expect(original.patch.eql(result.patch));
    const patch = styled(Patch{}).styled(addGap).finish();
    try eq(g.DefiniteLength.from(px(14)), patch.gap.width.?);
    try eq(g.DefiniteLength.from(rems(0.75)), patch.gap.height.?);
    var builder = styled(Patch{});
    builder.textStyle().font_family = "Mono";
    try t.expectEqualStrings("Mono", builder.finish().text.font_family.?);
}

test "styled custom measurements retain units, allow field-level precedence and preserve unrelated values" {
    const patch = styled(Patch{}).size(g.relative(0.5)).w(px(17)).minSize(rems(2)).minH(.auto)
        .maxSizeFull().maxW(px(340)).m(.auto).my(px(8)).ml(rems(3)).p(px(12))
        .py(g.relative(0.2)).pr(px(19)).absolute().inset(g.relative(0.25)).left(rems(-0.5))
        .right(.auto).bottomFull().topNegPx().gap(rems(1)).gapYNegFull()
        .border(px(2)).borderX(rems(0.5)).borderT4().borderB8()
        .rounded(px(4)).roundedT(rems(2)).roundedTrFull().roundedBlNone().finish();
    const result = patch.resolve();
    try eq(g.Size(g.Length).init(.from(px(17)), .from(g.relative(0.5))), result.size);
    try eq(g.Size(g.Length).init(.from(rems(2)), .auto), result.min_size);
    try eq(g.Size(g.Length).init(.from(px(340)), .from(g.relative(1))), result.max_size);
    try eq(g.Edges(g.Length){ .top = .from(px(8)), .bottom = .from(px(8)), .left = .from(rems(3)), .right = .auto }, result.margin);
    try eq(g.Edges(g.DefiniteLength){ .top = g.relative(0.2), .bottom = g.relative(0.2), .left = .from(px(12)), .right = .from(px(19)) }, result.padding);
    try eq(g.Edges(g.Length){ .top = .from(px(-1)), .bottom = .from(g.relative(1)), .left = .from(rems(-0.5)), .right = .auto }, result.inset);
    try eq(g.Size(g.DefiniteLength).init(.from(rems(1)), g.relative(-1)), result.gap);
    try eq(g.Edges(g.AbsoluteLength){ .top = .from(px(4)), .bottom = .from(px(8)), .left = .from(rems(0.5)), .right = .from(rems(0.5)) }, result.border_widths);
    try eq(g.Corners(g.AbsoluteLength){ .top_left = .from(rems(2)), .top_right = .from(px(9999)), .bottom_left = .from(px(0)), .bottom_right = .from(px(4)) }, result.corner_radii);
    try eq(s.Position.absolute, result.position);
}

test "styled visibility differs from display and overflow combines with line clamping" {
    const start = styled(Patch{});
    const collapsed = start.hidden().visible().finish();
    try eq(s.Display.none, collapsed.display.?);
    try eq(s.Visibility.visible, collapsed.visibility.?);
    const retained = start.relative().block().invisible().scrollbarWidth(rems(1)).finish();
    try eq(s.Display.block, retained.display.?);
    try eq(s.Visibility.hidden, retained.visibility.?);
    try eq(g.AbsoluteLength.from(rems(1)), retained.scrollbar_width.?);
    const truncated = start.truncate().finish();
    try eq(s.Overflow.hidden, truncated.overflow.x.?);
    try eq(s.Overflow.hidden, truncated.overflow.y.?);
    try eq(s.WhiteSpace.nowrap, truncated.text.white_space.?);
    try t.expectEqualStrings("…", truncated.text.text_overflow.?.truncate);
    const lines = start.lineClamp(3).whitespaceNormal().textEllipsisMiddle().finish();
    try eq(3, lines.text.line_clamp.?);
    try eq(truncated.overflow, lines.overflow);
    try t.expectEqualStrings("…", lines.text.text_overflow.?.truncate_middle);
    try eq(s.WhiteSpace.normal, lines.text.white_space.?);
    try expect(start.overflowXHidden().finish().overflow.y == null);
    try expect(start.overflowYHidden().finish().overflow.x == null);
    try t.expectEqualStrings("…", start.textEllipsisStart().finish().text.text_overflow.?.truncate_start);
    try t.expectEqualStrings("...", start.textOverflow(.{ .truncate = "..." }).finish().text.text_overflow.?.truncate);
    try expect(start.debug().debugBelow().finish().debug_below.?);
}

test "styled flex rules, alignment and aspect ratio" {
    const base = styled(Patch{}).flex();
    const grow = base.flex1().flexRowReverse().flexWrapReverse().itemsStart().selfEnd().justifyBetween().contentAround().aspectSquare().finish();
    try eq(1, grow.flex_grow.?);
    try eq(1, grow.flex_shrink.?);
    try eq(g.Length.from(g.relative(0)), grow.flex_basis.?);
    try eq(s.FlexDirection.row_reverse, grow.flex_direction.?);
    try eq(s.FlexWrap.wrap_reverse, grow.flex_wrap.?);
    try eq(s.AlignItems.flex_start, grow.align_items.?);
    try eq(s.AlignSelf.end, grow.align_self.?);
    try eq(s.JustifyContent.space_between, grow.justify_content.?);
    try eq(s.AlignContent.space_around, grow.align_content.?);
    try eq(1, grow.aspect_ratio.?);
    try expect(base.contentCenter().contentNormal().finish().align_content == null);

    const auto = base.flexAuto().finish();
    try eq(1, auto.flex_grow.?);
    try eq(1, auto.flex_shrink.?);
    try expect(auto.flex_basis.? == .auto);
    const initial = base.flexInitial().finish();
    try eq(0, initial.flex_grow.?);
    try eq(1, initial.flex_shrink.?);
    try expect(initial.flex_basis.? == .auto);
    const none = base.flexNone().finish();
    try eq(0, none.flex_grow.?);
    try eq(0, none.flex_shrink.?);
    try expect(none.flex_basis.? == .auto);
    const explicit = base.flexGrow(4).flexShrink(0.5).flexBasis(px(70)).aspectRatio(1.5).finish();
    try eq(4, explicit.flex_grow.?);
    try eq(0.5, explicit.flex_shrink.?);
    try eq(g.Length.from(px(70)), explicit.flex_basis.?);
    try eq(1.5, explicit.aspect_ratio.?);
    try expect(base.flexBasis(.auto).finish().flex_basis.? == .auto);
    try expect(base.flexGrow0().flexShrink0().finish().isSupersetOf(.{ .flex_grow = 0, .flex_shrink = 0 }));
    try expect(base.flexGrow1().flexShrink1().finish().isSupersetOf(.{ .flex_grow = 1, .flex_shrink = 1 }));
}

test "styled typography, decoration updates and font descriptors" {
    const base = styled(Patch{});
    const sizes = [_]api.Styled(Patch){ base.textXs(), base.textSm(), base.textBase(), base.textLg(), base.textXl(), base.text2xl(), base.text3xl() };
    for (sizes, [_]f32{ 0.75, 0.875, 1, 1.125, 1.25, 1.5, 1.875 }) |builder, amount|
        try eq(g.AbsoluteLength.from(rems(amount)), builder.finish().text.font_size.?);
    const text = base.textSize(px(18)).lineHeight(g.relative(1.25)).textColor(c.rgb(0xff0000))
        .textBg(c.green()).fontFamily("My Font").fontWeight(.SEMIBOLD).fontFeatures(.disableLigatures())
        .italic().textCenter().lineThrough().underline().textDecorationWavy()
        .textDecoration4().textDecorationColor(c.blue()).finish().text.resolve();
    try eq(px(23), text.lineHeightInPixels(px(16)));
    try eq(c.red(), text.color);
    try eq(c.green(), text.background_color.?);
    try t.expectEqualStrings("My Font", text.font_family);
    try eq(f.FontStyle.italic, text.font_style);
    try eq(f.FontWeight.SEMIBOLD, text.font_weight);
    try expect(text.font_features.eql(.disableLigatures()));
    try eq(f.TextAlign.center, text.text_align);
    try eq(c.blue(), text.underline.?.color.?);
    try eq(px(4), text.underline.?.thickness);
    try expect(text.underline.?.wavy);
    try eq(px(1), text.strikethrough.?.thickness);
    const removed = base.underline().lineThrough().textDecorationNone().finish().text;
    try expect(removed.underline == null and removed.strikethrough != null);
    const decoration = base.textDecorationColor(c.blue()).textDecorationSolid().finish().text.underline.?;
    try eq(px(0), decoration.thickness);
    try expect(!decoration.wavy);
    const descriptor = f.Font.init("Other Font").bold().italic();
    const copied = base.font(descriptor).textAlign(.right).finish().text.resolve();
    try expect(copied.font().eql(descriptor));
    try eq(f.TextAlign.right, copied.text_align);
    try eq(f.FontStyle.normal, base.italic().notItalic().finish().text.font_style.?);
}

test "styled grid templates, auto placement, spans and line indices" {
    const base = styled(Patch{}).grid();
    const grid = base.gridColsMinContent(5).gridRowsMaxContent(3).colStart(-3).colEnd(-1).rowSpan(4).finish();
    try eq(s.Display.grid, grid.display.?);
    try eq(s.GridTemplate{ .repeat = 5, .min_size = .min_content }, grid.grid_cols.?);
    try eq(s.GridTemplate{ .repeat = 3, .min_size = .max_content }, grid.grid_rows.?);
    try eq(std.math.Order.gt, grid.grid_cols.?.order(grid.grid_rows.?));
    try eq(-3, grid.grid_location.?.column.start.line);
    try eq(-1, grid.grid_location.?.column.end.line);
    try eq(4, grid.grid_location.?.row.start.span);
    try eq(4, grid.grid_location.?.row.end.span);
    const full = base.gridCols(1).gridRows(2).colSpanFull().rowSpanFull().finish();
    try eq(s.GridTemplateMinSize.zero, full.grid_cols.?.min_size);
    try eq(s.GridTemplateMinSize.zero, full.grid_rows.?.min_size);
    try eq(1, full.grid_location.?.column.start.line);
    try eq(-1, full.grid_location.?.column.end.line);
    try eq(full.grid_location.?.column, full.grid_location.?.row);
    const reset = base.colSpan(4).rowStart(2).rowEnd(3).colStartAuto().colEndAuto().rowStartAuto().rowEndAuto().finish();
    try eq(g.GridLocation{}, reset.grid_location.?);
    const swapped = base.gridRowsMinContent(3).gridColsMaxContent(1).finish();
    try eq(s.GridTemplateMinSize.min_content, swapped.grid_rows.?.min_size);
    try eq(s.GridTemplateMinSize.max_content, swapped.grid_cols.?.min_size);
}

test "styled paint data and named shadow presets" {
    const base = styled(Patch{}).borderDashed().borderColor(c.rgb(0xff0000)).bg(c.green()).opacity(0.4);
    const paint = base.finish();
    try eq(s.BorderStyle.dashed, paint.border_style.?);
    try eq(c.red(), paint.border_color.?);
    try eq(c.green(), paint.background.?.asColor().?.asSolid().?);
    try eq(0.4, paint.opacity.?);
    const custom = [_]s.BoxShadow{s.BoxShadow.init(px(3), px(4), c.blue()).withInset()};
    try expect(base.shadow(&custom).finish().box_shadow.?[0].inset);
    try eq(0, base.shadowNone().finish().box_shadow.?.len);
    const presets = [_]api.Styled(Patch){ base.shadow2xs(), base.shadowXs(), base.shadowSm(), base.shadowMd(), base.shadowLg(), base.shadowXl(), base.shadow2xl() };
    for (presets, [_]usize{ 1, 1, 2, 2, 2, 2, 1 }, [_]f32{ 0, 2, 3, 6, 15, 25, 50 }, [_]f32{ 1, 1, 1, 4, 10, 20, 25 }) |builder, count, blur, y| {
        const shadows = builder.finish().box_shadow.?;
        try eq(count, shadows.len);
        try eq(px(blur), shadows[0].blur_radius);
        try eq(px(y), shadows[0].offset.y);
        try eq(px(0), shadows[0].offset.x);
    }
    try eq(px(-12), base.shadow2xl().finish().box_shadow.?[0].spread_radius);
    try eq(px(-6), base.shadowXl().finish().box_shadow.?[1].spread_radius);
}

test "styled cursor aliases follow CSS directions and GPUI cursor names" {
    const cases = .{
        .{ "cursorDefault", .arrow },
        .{ "cursorPointer", .pointing_hand },
        .{ "cursorText", .i_beam },
        .{ "cursorMove", .closed_hand },
        .{ "cursorNotAllowed", .operation_not_allowed },
        .{ "cursorContextMenu", .contextual_menu },
        .{ "cursorCrosshair", .crosshair },
        .{ "cursorVerticalText", .i_beam_cursor_for_vertical_layout },
        .{ "cursorAlias", .drag_link },
        .{ "cursorCopy", .drag_copy },
        .{ "cursorNoDrop", .operation_not_allowed },
        .{ "cursorGrab", .open_hand },
        .{ "cursorGrabbing", .closed_hand },
        .{ "cursorEwResize", .resize_left_right },
        .{ "cursorNsResize", .resize_up_down },
        .{ "cursorNeswResize", .resize_up_right_down_left },
        .{ "cursorNwseResize", .resize_up_left_down_right },
        .{ "cursorColResize", .resize_column },
        .{ "cursorRowResize", .resize_row },
        .{ "cursorNResize", .resize_up },
        .{ "cursorEResize", .resize_right },
        .{ "cursorSResize", .resize_down },
        .{ "cursorWResize", .resize_left },
    };
    inline for (cases) |case| {
        const patch = @field(api.Styled(Patch), case[0])(styled(Patch{})).finish();
        try eq(@as(s.CursorStyle, case[1]), patch.mouse_cursor.?);
        try expect(patch.eql(styled(Patch{}).cursor(case[1]).finish()));
    }
}

test "styled exposes every upstream helper on the wrapper and Methods" {
    comptime {
        @setEvalBranchQuota(10_000_000);
        const Builder = api.Styled(Patch);
        const names = @typeInfo(api.Methods(Builder)).@"struct".decl_names;
        // Pinned to the complete GPUI Styled trait and generated helpers,
        // excluding the required style accessor implemented by the element.
        if (names.len != 3215) @compileError("review the GPUI style API before changing helper count");
        var preset_count: usize = 0;
        for (names) |name| {
            if (!@hasDecl(Builder, name)) @compileError("missing style method " ++ name);
            const method = @field(Builder, name);
            const info = @typeInfo(@TypeOf(method)).@"fn";
            if (info.param_types.len != 1 or info.param_types[0] != Builder) continue;
            // Exercise every no-argument fluent method. Only these two
            // properties intentionally clear rather than add a value.
            const patch = method(styled(Patch{})).finish();
            if (patch.isEmpty() and !std.mem.eql(u8, name, "textDecorationNone") and
                !std.mem.eql(u8, name, "contentNormal")) @compileError("ineffective style method " ++ name);
            preset_count += 1;
        }
        if (preset_count != 3132) @compileError("unexpected predefined setter count");
    }
}

test "styled borrows shared names and inspector presets refine an existing patch" {
    const inspect = @import("../inspector/reflection.zig").styled_reflection;
    const SharedString = @import("../shared_string.zig").SharedString;
    var family = try SharedString.init(t.allocator, "Mono");
    defer family.deinit();
    const first = styled(Patch{}).fontFamily(&family).pt2().hPx().finish();
    try expect(first.text.font_family.?.ptr == family.asStr().ptr);
    const half = inspect.findMethod(Patch, "w_neg_1_2").?;
    const padding = inspect.findMethod(Patch, "px_1p5").?;
    const emphasis = inspect.findMethod(Patch, "italic").?;
    const result = emphasis.invoke(padding.invoke(half.invoke(first)));
    try expect(result.eql(styled(first).wNeg1_2().px1p5().italic().finish()));
    const resolved = result.resolve();
    try eq(g.Length.from(g.relative(-0.5)), resolved.size.width);
    try eq(g.Length.from(px(1)), resolved.size.height);
    try eq(g.DefiniteLength.from(rems(0.375)), resolved.padding.left);
    try eq(g.DefiniteLength.from(rems(0.5)), resolved.padding.top);
    try t.expectEqualStrings("Mono", resolved.text.font_family.?);
    try eq(f.FontStyle.italic, resolved.text.font_style.?);

    const bytes = try std.json.Stringify.valueAlloc(t.allocator, result, .{});
    defer t.allocator.free(bytes);
    const parsed = try std.json.parseFromSlice(Patch, t.allocator, bytes, .{});
    defer parsed.deinit();
    try expect(result.eql(parsed.value));
}
