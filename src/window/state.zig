//! Per-element stacks, logical coordinates and Style::paint from GPUI's
//! window.rs and window/style.rs. Zig rewrite under Apache-2.0.
const std = @import("std");
const g = @import("../geometry.zig");
const c = @import("../color.zig");
const style = @import("../style.zig");
const app = @import("../app.zig");
const e = @import("../entity.zig");
const drawing = @import("paint.zig");
const DebugBelow = @import("public.zig").DebugBelow;
const grid = @import("../layout/rounding.zig");
const P = g.Pixels;
const Point = g.Point(P);
const Size = g.Size(P);
const Bounds = g.Bounds(P);
const Mask = style.ContentMask(P);
const px = g.px;

/// The built-in painter needs only this subset of a resolved Style. Keep
/// units in logical form: remSize can change between layout and paint or
/// while drawing the children. Shadow slices borrow the frame as usual.
pub const Decoration = struct {
    background: ?style.Fill,
    box_shadow: []const style.BoxShadow,
    border_color: ?c.Hsla,
    border_style: style.BorderStyle,
    border_widths: g.Edges(g.AbsoluteLength),
    corner_radii: g.Corners(g.AbsoluteLength),
    debug: bool,
    debug_below: bool,

    pub inline fn hasPaint(base: *const style.StyleRefinement) bool {
        return base.background != null or base.border_color != null or base.box_shadow != null;
    }

    pub fn fromRefinement(base: *const style.StyleRefinement) Decoration {
        var box: Decoration = undefined;
        base.resolveFields(&box);
        return box;
    }

    pub fn paint(self: *const Decoration, w: anytype, bounds: Bounds) !void {
        try Methods(@TypeOf(w.*)).paintBox(w, bounds, self);
    }

    pub fn finish(self: *const Decoration, w: anytype, bounds: Bounds) !void {
        try Methods(@TypeOf(w.*)).finishBox(w, bounds, self);
    }
};

pub const State = struct {
    allocator: std.mem.Allocator,
    viewport: Size,
    scale: f32,
    root_rem: P = px(16),
    base_text: style.TextStyle = .{},
    masks: std.ArrayList(Mask) = .empty,
    offsets: std.ArrayList(Point) = .empty,
    opacities: std.ArrayList(f32) = .empty,
    views: std.ArrayList(e.EntityId) = .empty,
    rems: std.ArrayList(P) = .empty,
    debug_depth: usize = 0,

    const stacks = .{ "masks", "offsets", "opacities", "views", "rems" };

    pub fn deinit(self: *State) void {
        inline for (stacks) |key| @field(self, key).deinit(self.allocator);
        self.* = undefined;
    }

    pub fn clear(self: *State) void {
        inline for (stacks) |key| @field(self, key).clearRetainingCapacity();
        self.debug_depth = 0;
    }

    pub fn balanced(self: *const State) bool {
        inline for (stacks) |key| if (@field(self, key).items.len != 0) return false;
        return self.debug_depth == 0;
    }
};

pub fn Methods(comptime W: type) type {
    return struct {
        pub fn scaleFactor(self: *const W) f32 {
            return self.state.scale;
        }

        pub fn viewportSize(self: *const W) Size {
            return self.state.viewport;
        }

        pub fn remSize(self: *const W) P {
            return self.state.rems.getLastOrNull() orelse self.state.root_rem;
        }

        pub fn pushRemSize(self: *W, size: P) !void {
            try self.state.rems.append(self.state.allocator, size);
        }
        pub fn popRemSize(self: *W) void {
            _ = self.state.rems.pop().?;
        }

        pub fn pixelSnap(self: *const W, logical: P) P {
            const scale = scaleFactor(self);
            return px(grid.roundToDevicePixel(logical.value, scale) / scale);
        }
        pub fn pixelSnapF64(self: *const W, logical: f64) f64 {
            const scale: f64 = scaleFactor(self);
            return grid.roundHalfTowardZeroF64(logical * scale) / scale;
        }

        pub fn pixelSnapPoint(self: *const W, origin: Point) Point {
            return .init(pixelSnap(self, origin.x), pixelSnap(self, origin.y));
        }
        pub fn pixelSnapBounds(self: *const W, bounds: Bounds) Bounds {
            return .init(pixelSnapPoint(self, bounds.origin), .init(pixelSnap(self, bounds.size.width), pixelSnap(self, bounds.size.height)));
        }

        // Each slot is the cumulative sparse refinement for its scope.
        // Resolve over the live base, including changes made inside a
        // scope. No resolved TextStyle or font data is kept by the stack.
        pub fn textStyle(self: *const W) style.TextStyle {
            const stack = self.text_style_stack.items;
            if (stack.len == 0) return self.state.base_text;
            var result = self.state.base_text;
            result.refineBorrowed(&stack[stack.len - 1]);
            return result;
        }

        pub fn lineHeight(self: *const W) P {
            const base = &self.state.base_text;
            const stack = self.text_style_stack.items;
            if (stack.len == 0) return base.lineHeightInPixels(remSize(self));
            const top = &stack[stack.len - 1];
            const height = top.line_height orelse base.line_height;
            return height.toPixels(top.font_size orelse base.font_size, remSize(self)).round();
        }

        // Keep the full-size temporary out of the recursive element
        // traversal. A patch may itself point into the stack being grown.
        noinline fn growTextStyle(self: *W, patch: ?*const style.TextStyleRefinement) !void {
            const stack = &self.text_style_stack;
            var next = stack.getLastOrNull() orelse style.TextStyleRefinement{};
            if (patch) |p| next.refineBorrowed(p);
            try stack.append(self.state.allocator, next);
        }

        pub fn pushTextStyle(self: *W, patch: ?*const style.TextStyleRefinement) !void {
            const stack = &self.text_style_stack;
            const n = stack.items.len;
            if (n == stack.capacity) return growTextStyle(self, patch);
            const next = stack.addOneAssumeCapacity();
            if (n == 0) {
                next.* = if (patch) |p| p.* else .{};
            } else {
                next.* = stack.items[n - 1];
                if (patch) |p| next.refineBorrowed(p);
            }
        }
        pub inline fn popTextStyle(self: *W) void {
            const n = self.text_style_stack.items.len;
            std.debug.assert(n != 0);
            self.text_style_stack.items.len = n - 1;
        }

        pub fn elementOffset(self: *const W) Point {
            return self.state.offsets.getLastOrNull() orelse .{};
        }
        pub fn pushAbsoluteElementOffset(self: *W, offset: Point) !void {
            try self.state.offsets.append(self.state.allocator, offset);
        }
        pub fn pushElementOffset(self: *W, delta: Point) !void {
            try pushAbsoluteElementOffset(self, elementOffset(self).add(delta));
        }
        pub fn popElementOffset(self: *W) void {
            _ = self.state.offsets.pop().?;
        }

        pub fn elementOpacity(self: *const W) f32 {
            return self.state.opacities.getLastOrNull() orelse 1;
        }
        pub fn pushElementOpacity(self: *W, opacity: ?f32) !void {
            try self.state.opacities.append(self.state.allocator, elementOpacity(self) * (opacity orelse 1));
        }
        pub fn popElementOpacity(self: *W) void {
            _ = self.state.opacities.pop().?;
        }

        pub fn contentMask(self: *const W) Mask {
            return self.state.masks.getLastOrNull() orelse .{ .bounds = .init(.{}, viewportSize(self)) };
        }
        pub fn pushContentMask(self: *W, clip: ?Mask) !void {
            var mask = contentMask(self);
            if (clip) |value| mask.bounds = value.bounds.intersect(mask.bounds);
            try self.state.masks.append(self.state.allocator, mask);
            self.pointer.content_mask = mask;
        }
        pub fn popContentMask(self: *W) void {
            _ = self.state.masks.pop().?;
            self.pointer.content_mask = contentMask(self);
        }

        pub fn currentView(self: *const W) e.EntityId {
            return self.state.views.getLastOrNull() orelse self.root_view;
        }
        pub fn pushRenderedView(self: *W, id: e.EntityId) !void {
            try self.state.views.append(self.state.allocator, id);
        }
        pub fn popRenderedView(self: *W) void {
            _ = self.state.views.pop().?;
        }

        pub fn paintStyle(self: *W, bounds: Bounds, s: *const style.Style, _: *app.App) !void {
            try paintBox(self, bounds, s);
        }

        fn paintBox(self: *W, bounds: Bounds, s: anytype) !void {
            const debug = @import("builtin").mode == .debug;
            if (debug and s.debug_below) try DebugBelow.enter(self);
            errdefer if (debug and s.debug_below) DebugBelow.leave(self);
            const painter = self.painter();
            if (debug and (s.debug or DebugBelow.isActive(self)))
                try painter.paintQuad(drawing.outline(bounds, c.red(), .solid));
            // Layout-only containers still bracket the debug scope and
            // paint any border after their children in finishStyle.
            const shadows = s.box_shadow.len != 0;
            const fill = s.background != null and !s.background.?.color.isTransparent();
            if (!shadows and !fill) return;
            const radii = s.corner_radii.toPixels(remSize(self)).clampRadiiForQuadSize(bounds.size);
            if (shadows) try painter.paintDropShadows(bounds, radii, s.box_shadow);
            if (fill) {
                const color = s.background.?.color;
                var edge = if (color.tag == .linear_gradient) color.colors[0].color else color.solid;
                edge.a = 0;
                try painter.paintQuad(drawing.quad(bounds, radii, color, g.Edges(P){}, edge, s.border_style));
            }
            if (shadows) try painter.paintInsetShadows(bounds, radii, s.box_shadow);
        }

        pub fn finishStyle(self: *W, bounds: Bounds, s: *const style.Style, _: *app.App) !void {
            try finishBox(self, bounds, s);
        }

        fn finishBox(self: *W, bounds: Bounds, s: anytype) !void {
            defer if (@import("builtin").mode == .debug and s.debug_below) DebugBelow.leave(self);
            const color = s.border_color orelse return;
            if (color.isTransparent()) return;
            const rem = remSize(self);
            const widths = s.border_widths.toPixels(rem);
            if (std.meta.eql(widths, g.Edges(P){})) return;
            var bg = color;
            bg.a = 0;
            const radii = s.corner_radii.toPixels(rem).clampRadiiForQuadSize(bounds.size);
            try self.painter().paintQuad(drawing.quad(bounds, radii, bg, widths, color, s.border_style));
        }
    };
}

test "window text scopes match raw refinements through nested changes, pops and live base changes" {
    const t = std.testing;
    const f = @import("../font.zig");
    const Patch = style.TextStyleRefinement;
    const all = Patch{
        .color = c.blue(),
        .font_family = "Title",
        .font_features = f.FontFeatures.disableLigatures(),
        .font_fallbacks = .fromFonts(&.{ "Mono", "Emoji" }),
        .font_size = .from(g.rems(1.5)),
        .line_height = .from(g.relative(1.25)),
        .font_weight = .BOLD,
        .font_style = .italic,
        .background_color = c.white(),
        .underline = .{ .thickness = px(2), .wavy = true },
        .strikethrough = .{ .thickness = px(1) },
        .white_space = .nowrap,
        .text_overflow = .{ .truncate_middle = "..." },
        .text_align = .right,
        .line_clamp = 3,
    };
    var fixture: @import("../element_primitives/testing.zig").Fixture = undefined;
    try fixture.init(.init(px(160), px(70)), 1);
    defer fixture.deinit();
    const w = fixture.window;
    const fields = @typeInfo(Patch).@"struct".field_names;
    inline for (fields) |name| {
        var only: Patch = .{};
        @field(only, name) = @field(all, name);
        try t.expect(only.isSome());
        try w.pushTextStyle(&only);
        try t.expect(w.state.base_text.refined(only).eql(w.textStyle()));
        w.popTextStyle();
    }

    var raw: std.ArrayList(Patch) = .empty;
    defer raw.deinit(t.allocator);
    var prng = std.Random.DefaultPrng.init(0x9f10_e8b5);
    const rng = prng.random();
    for (0..384) |i| {
        if (raw.items.len != 0 and (i >= 256 or rng.uintLessThan(u8, 3) == 0)) {
            w.popTextStyle();
            _ = raw.pop();
        } else {
            var layer: Patch = .{};
            inline for (fields) |name| {
                if (rng.uintLessThan(u8, 8) == 0) @field(layer, name) = @field(all, name);
            }
            if (rng.boolean()) layer.color = c.red();
            if (rng.boolean()) layer.font_size = .from(px(11));
            if (rng.boolean()) layer.text_align = .left;
            if (rng.boolean()) layer.font_fallbacks = .fromFonts(&.{});
            try t.expectEqual(!layer.isEmpty(), layer.isSome());
            const absent = i % 11 == 0;
            try w.pushTextStyle(if (absent) null else &layer);
            try raw.append(t.allocator, if (absent) .{} else layer);
            layer = .{};
        }
        w.state.base_text.font_family = if (rng.boolean()) "Outer" else "Alternate";
        w.state.base_text.text_align = if (rng.boolean()) .center else .right;
        w.state.root_rem = if (rng.boolean()) px(12) else px(17);
        var expected = w.state.base_text;
        for (raw.items) |patch| expected.refine(patch);
        try t.expect(expected.eql(w.textStyle()));
        try t.expectEqual(expected.text_align, @import("../text.zig").inheritedAlignment(w));
        try t.expectEqual(expected.lineHeightInPixels(w.remSize()), w.lineHeight());
        try t.expectEqual(raw.items.len, w.text_style_stack.items.len);
    }
    while (raw.pop() != null) w.popTextStyle();
    try t.expect(w.state.base_text.eql(w.textStyle()));
}

test "window text scope growth handles stack aliases and allocation failure" {
    const t = std.testing;
    const Host = struct {
        state: State,
        text_style_stack: std.ArrayList(style.TextStyleRefinement) = .empty,
    };
    const M = Methods(Host);
    var failing = t.FailingAllocator.init(t.allocator, .{ .resize_fail_index = 0 });
    const a = failing.allocator();
    var host = Host{ .state = .{ .allocator = a, .viewport = .{}, .scale = 1 } };
    defer host.text_style_stack.deinit(a);
    try host.text_style_stack.ensureTotalCapacityPrecise(a, 2);
    try M.pushTextStyle(&host, &.{ .text_align = .right });
    try M.pushTextStyle(&host, &.{ .text_align = .left, .font_family = "Inner" });
    const before = M.textStyle(&host);
    failing.fail_index = failing.alloc_index;
    try t.expectError(error.OutOfMemory, M.pushTextStyle(&host, &host.text_style_stack.items[0]));
    try t.expectEqual(2, host.text_style_stack.items.len);
    try t.expect(before.eql(M.textStyle(&host)));
    failing.fail_index = std.math.maxInt(usize);
    try M.pushTextStyle(&host, &host.text_style_stack.items[0]);
    try t.expectEqual(.right, M.textStyle(&host).text_align);
    try t.expectEqualStrings("Inner", M.textStyle(&host).font_family);
    M.popTextStyle(&host);
    try t.expect(before.eql(M.textStyle(&host)));
    M.popTextStyle(&host);
    M.popTextStyle(&host);
    try t.expect(host.state.base_text.eql(M.textStyle(&host)));
}

test "decoration and clipping projections agree with an independently refined style" {
    const t = std.testing;
    const bounds = Bounds.init(.init(px(-12), px(5)), .init(px(90), px(40)));
    const axes = [_]?style.Overflow{ null, .visible, .clip, .hidden, .scroll };
    const shadows = [_]style.BoxShadow{.init(px(2), px(3), c.black())};
    for (axes) |x| {
        for (axes) |y| {
            for ([_]?c.Hsla{ null, .transparentBlack(), c.red() }) |color| {
                const patch = style.StyleRefinement{
                    .overflow = .{ .x = x, .y = y },
                    .background = if (x == null) null else .from(c.blue()),
                    .border_color = color,
                    .border_widths = .{ .left = .from(g.rems(0.5)), .top = .from(px(7)), .bottom = .from(g.rems(1)) },
                    .corner_radii = .{ .top_left = .from(g.rems(0.125)), .bottom_right = .from(px(3)) },
                    .border_style = if (y == null) null else .dashed,
                    .box_shadow = if (x == .hidden) &shadows else null,
                    .debug = x == .scroll,
                    .debug_below = y == .clip,
                };
                const full = (style.Style{}).refined(patch);
                const box = Decoration.fromRefinement(&patch);
                inline for (@typeInfo(Decoration).@"struct".field_names) |name|
                    try t.expect(@import("../arc_cow.zig").valueEql(@field(full, name), @field(box, name)));
                for ([_]P{ px(12), px(21) }) |rem|
                    try t.expectEqual(full.overflowMask(bounds, rem), patch.overflowMask(bounds, rem));
            }
        }
    }
}
