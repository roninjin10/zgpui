//! GPUI views and custom elements. Zig rewrite under Apache-2.0 of
//! crates/gpui/src/randomized_element_tree.rs (zed-industries/gpui 8033604e6b36).
const std = @import("std");
const Allocator = std.mem.Allocator;
const api = @import("../randomized_element_tree.zig");
const m = @import("model.zig");
const g = @import("../geometry.zig");
const px = g.px;
const point = g.point;
const P = g.Pixels;
const Point = g.Point(P);
const Bounds = g.Bounds(P);
const Size = g.Size(P);
const c = @import("../color.zig");
const s = @import("../style.zig");
const W = @import("../window.zig").Window;
const app = @import("../app.zig");
const App = app.App;
const Entity = @import("../entity.zig").Entity;
const d = @import("../div.zig");
const Div = d.Div(W);
const Any = W.AnyElement;
const any = W.E.intoAnyElement;
const layout = @import("../layout.zig");
const MeasureContext = @import("../window.zig").MeasureContext;
const Global = ?*const @import("../element.zig").GlobalElementId;
const Inspector = ?*const W.E.InspectorElementId;
const input = @import("../interactive.zig");
const assets = @import("../assets.zig");
const text = @import("../text.zig");
const lists = @import("../list.zig");
const uniform = @import("../uniform_list.zig");
const deferred = @import("../deferred.zig").deferred;
const animation = @import("../animation.zig");
const Shared = api.Shared;
const group = "randomized-tree-root";
pub const pane_id = std.math.maxInt(u64);

fn Versioned(comptime T: type) type {
    return struct {
        handle: T,
        version: u64,
        fn deinit(self: *@This()) void {
            self.handle.deinit();
        }
    };
}

/// Retained separately from the snapshot. A model clone gets fresh scroll
/// positions while a persistent fixture preserves user input across frames.
pub const Resources = struct {
    scrolls: std.AutoHashMapUnmanaged(u64, d.ScrollHandle) = .empty,
    lists: std.AutoHashMapUnmanaged(u64, Versioned(lists.ListState(W))) = .empty,
    uniforms: std.AutoHashMapUnmanaged(u64, Versioned(uniform.UniformListScrollHandle)) = .empty,
    image: ?assets.RenderImage = null,

    pub fn deinit(self: *Resources, a: Allocator) void {
        inline for (.{ "scrolls", "lists", "uniforms" }) |field| {
            const map = &@field(self, field);
            var it = map.valueIterator();
            while (it.next()) |v| v.deinit();
            map.deinit(a);
        }
        if (self.image) |*img| img.deinit();
        self.* = undefined;
    }
    pub fn remove(self: *Resources, id: u64) void {
        inline for (.{ "scrolls", "lists", "uniforms" }) |field| {
            const map = &@field(self, field);
            if (map.getPtr(id)) |v| {
                v.deinit();
                _ = map.remove(id);
            }
        }
    }
    fn scroll(self: *Resources, a: Allocator, id: u64) !d.ScrollHandle {
        if (self.scrolls.get(id)) |handle| return handle;
        try self.scrolls.ensureUnusedCapacity(a, 1);
        const handle = try d.ScrollHandle.init(a);
        self.scrolls.putAssumeCapacityNoClobber(id, handle);
        return handle;
    }
    fn uniformHandle(self: *Resources, a: Allocator, id: u64, version: u64, offset: f32) !uniform.UniformListScrollHandle {
        const entry = try self.uniforms.getOrPut(a, id);
        if (!entry.found_existing) {
            errdefer _ = self.uniforms.remove(id);
            entry.value_ptr.* = .{ .version = version, .handle = try .init(a) };
        }
        if (!entry.found_existing or entry.value_ptr.version != version) {
            entry.value_ptr.handle.state.base_handle.setOffset(point(px(0), px(-offset)));
            entry.value_ptr.version = version;
        }
        return entry.value_ptr.handle;
    }
    fn listState(self: *Resources, a: Allocator, id: u64, version: u64, list: m.List) !lists.ListState(W) {
        const entry = try self.lists.getOrPut(a, id);
        if (!entry.found_existing) {
            errdefer _ = self.lists.remove(id);
            entry.value_ptr.* = .{ .version = version, .handle = try .init(a, list.item_count, .top, px(500)) };
        }
        if (!entry.found_existing or entry.value_ptr.version != version) {
            if (entry.found_existing) try entry.value_ptr.handle.reset(list.item_count);
            if (list.scroll_index > 0 and list.item_count > 0) entry.value_ptr.handle.scrollTo(.{ .item_ix = @min(list.scroll_index, list.item_count - 1) });
            entry.value_ptr.version = version;
        }
        return entry.value_ptr.handle;
    }
    pub fn icon(self: *Resources, a: Allocator) !*const assets.RenderImage {
        if (self.image == null) {
            const pixels: [64][4]u8 = @splat(.{ 220, 88, 120, 255 });
            const bytes = try a.dupe(u8, std.mem.asBytes(&pixels));
            errdefer a.free(bytes);
            const frame = try assets.ImageFrame.fromBgra(a, 8, 8, bytes, .zero);
            self.image = try assets.RenderImage.fromFrames(a, &.{frame});
        }
        return &self.image.?;
    }
};

fn div(w: *W) !Div {
    return Div.init(w.allocator);
}
fn applyText(el: *Div, style: *const m.TextStyle) void {
    const patch = el.textStyle();
    patch.color = style.color;
    patch.font_size = if (style.size_in_rems) .from(g.rems(style.font_size)) else .from(px(style.font_size));
    patch.line_height = if (style.line_height_relative) g.relative(style.line_height) else .from(g.rems(style.line_height));
    patch.white_space = style.white_space;
    patch.text_overflow = style.text_overflow;
    patch.line_clamp = style.line_clamp;
    patch.text_align = style.text_align;
}

pub fn root(shared: *Shared, w: *W) anyerror!Any {
    const model = &shared.model;
    const st = &model.root;
    const options = model.render_options;
    var outer = (try div(w)).flex().p(px(st.padding)).w(px(st.width)).h(px(st.height)).maxWFull().maxHFull()
        .bg(st.background).border(px(st.border_width)).borderColor(st.border_color).rounded(px(st.corner_radius)).opacity(st.opacity);
    {
        errdefer outer.deinit();
        if (options.hover_styles) outer = outer.group(group);
        if (st.clipped) outer = outer.overflowHidden();
        if (!st.visible) outer = outer.invisible();
        applyText(&outer, &st.rich.text);
        if (options.paint == .controls) outer = outer.id("controls-pane").flexCol().overflowYScroll().trackScroll(try shared.resources.scroll(model.allocator, pane_id));
        var content = (try div(w)).flex().gap(px(st.gap));
        errdefer content.deinit();
        if (st.vertical) content = content.flexCol();
        if (st.wrap) content = content.flexWrap();
        if (options.root_scope != 0) content = content.id(if (options.root_scope == 1) "randomized-root-scope-a" else "randomized-root-scope-b");
        try appendChildren(shared, w, &content, 0, model.nodes.items.len, false);
        outer = outer.child(content);
    }
    return any(outer);
}

fn tab(event: *const input.KeyDownEvent, w: *W, _: *App) void {
    if (std.mem.eql(u8, event.keystroke.key, "tab")) w.focusNext();
}
pub fn entity(shared: *Shared, id: u64, focus: ?*const @import("../focus.zig").FocusHandle, w: *W, cx: *App) anyerror!Any {
    var el = if (shared.model.positions.get(id)) |index| try body(shared, w, index) else try any(try div(w));
    if (shared.preference) |*pref| {
        const color = c.rgb(if (pref.read(cx).*) 0x9dbced else 0xe0e4ec);
        const wrap = div(w) catch |err| {
            el.deinit();
            return err;
        };
        el = try any(wrap.textColor(color).child(el));
    }
    if (focus) |handle| {
        const wrap = div(w) catch |err| {
            el.deinit();
            return err;
        };
        el = try any(wrap.id("primary-control").trackFocus(handle).onKeyDown(tab).child(el));
    }
    return el;
}

fn appendChildren(shared: *Shared, w: *W, el: *Div, start: usize, end: usize, defer_first: bool) anyerror!void {
    var i = start;
    const nodes = shared.model.nodes.items;
    while (i < end) : (i = nodes[i].end) {
        const node = &nodes[i];
        const child = if (shared.entities.getPtr(node.id)) |handle| blk: {
            const owned = try handle.clone();
            if (!shared.model.render_options.cached_views) break :blk try any(owned);
            break :blk try any(W.Views.cached(owned, .{ .size = .{ .width = .from(px(node.style.width)), .height = .from(px(node.style.height)) }, .flex_shrink = 0 }));
        } else try body(shared, w, i);
        el.* = if (defer_first and i == start and node.is_entity) el.child(try deferred(W, child)) else el.child(child);
    }
}
fn length(rem: bool, value: f32) g.AbsoluteLength {
    return if (rem) .from(g.rems(value / 16)) else .from(px(value));
}
fn layoutStyle(base: *Div, st: *const m.Style) void {
    const rich = &st.rich;
    const rem = rich.rem_sized;
    base.* = if (rich.display_none) base.hidden() else if (rich.grid) |grid| base.grid().gridCols(grid[0]).gridRows(grid[1]) else base.flex();
    if (rich.grid_span) |span| base.* = base.colSpan(span[0]).rowSpan(span[1]);
    if (rich.absolute_inset) |inset| base.* = base.absolute().top(length(rem, inset[0])).left(length(rem, inset[1]));
    const style = base.style();
    style.flex_grow = rich.flex_grow;
    style.flex_shrink = rich.flex_shrink;
    if (rich.flex_basis) |v| style.flex_basis = .from(length(rem, v));
    if (rich.scrollbar_width) |v| style.scrollbar_width = .from(px(v));
    style.align_items = rich.align_items;
    style.align_self = rich.align_self;
    style.align_content = rich.align_content;
    style.justify_content = rich.justify_content;
    style.aspect_ratio = rich.aspect_ratio;
    if (rich.min_width) |v| style.min_size.width = .from(length(rem, v));
    if (rich.max_width) |v| style.max_size.width = .from(length(rem, v));
    if (rich.min_height) |v| style.min_size.height = .from(length(rem, v));
    if (rich.max_height) |v| style.max_size.height = .from(length(rem, v));
    if (rich.margin > 0) base.* = base.m(length(rem, rich.margin));
    base.* = base.gap(length(rem, st.gap)).p(length(rem, st.padding));
    if (!rich.auto_width) base.* = base.w(length(rem, st.width));
    if (!rich.auto_height) base.* = base.h(length(rem, st.height));
    if (rich.text_override) applyText(base, &rich.text);
    if (st.vertical) base.* = base.flexCol();
    if (st.wrap) base.* = base.flexWrap();
    base.* = base.bg(st.background).border(px(st.border_width)).borderColor(st.border_color).rounded(px(st.corner_radius)).opacity(st.opacity);
    if (st.clipped) base.* = base.overflowHidden();
    if (!st.visible) base.* = base.invisible();
}

const ControlDrag = struct {};
pub const ControlPreview = struct {
    pub fn render(_: *ControlPreview, w: *W, _: *app.Context(ControlPreview)) !Div {
        return (try div(w)).p1().bg(c.rgb(0x454951)).child("Open project");
    }
};
fn preview(_: *W, cx: *App) !Entity(ControlPreview) {
    return cx.create(ControlPreview{});
}
fn drag(_: *const ControlDrag, _: Point, w: *W, cx: *App) !Entity(ControlPreview) {
    return preview(w, cx);
}
fn drop(_: *const ControlDrag, w: *W, _: *App) void {
    w.refresh();
}
// The workload registers inert handlers to measure dispatch and retention.
fn action(_: *const api.RandomizedElementTreeAction, _: *W, _: *App) void {}
fn clicked(_: *const input.ClickEvent, _: *W, _: *App) void {}
fn hoverText(_: ?usize, _: input.MouseMoveEvent, _: *W, _: *App) void {}
fn pulse(el: Div, delta: f32) Div {
    return el.opacity(0.25 + 0.75 * delta);
}

fn body(shared: *Shared, w: *W, index: usize) anyerror!Any {
    const node = &shared.model.nodes.items[index];
    shared.counters.recordElement(node);
    const options = shared.model.render_options;
    const st = &node.style;
    const rich = &st.rich;
    const id = node.id;
    const key = id | (options.id_generation << 32);
    const controls = options.paint == .controls;
    const control = controls and node.child_count == 0;
    const workspace = options.paint == .workspace;
    const paths: usize = switch (options.paint) {
        .path_stress => 6,
        .pathless => 0,
        .oracle => if (id % 8 == 0) 2 else 0,
        .workspace => @intFromBool(id % 128 == 0),
        .controls => @intFromBool(control and id % 40 == 1),
    };
    const icon = switch (options.paint) {
        .oracle => id % 8 == 0,
        .workspace => id % 4 == 0,
        .controls => control and id % 10 == 1,
        else => false,
    };
    var el = try div(w);
    {
        errdefer el.deinit();
        layoutStyle(&el, st);
        if (controls) el = el.flexShrink0().itemsCenter();
        if (control) el = el.hover(s.StyleRefinement{ .background = .from(st.border_color) }).onDrop(ControlDrag, drop);
        if (options.hover_styles and !controls) {
            const css = @import("../styled.zig").styled;
            var hover = css(s.StyleRefinement{}).bg(st.border_color);
            if (!workspace) hover = hover.border(px(st.border_width + 1));
            el = el.hover(hover.finish()).groupHover(group, s.StyleRefinement{ .opacity = 0.65 });
        }
        if (id % @as(u64, if (workspace or controls) 32 else 2) == 0) {
            // Style borrows shadows for all three passes, including deferred children.
            var shadow = try w.arena.alloc([_]s.BoxShadow{s.BoxShadow.init(px(-st.gap), px(st.gap), st.border_color).blurRadius(px(st.corner_radius))});
            defer shadow.deinit();
            el = el.shadow(shadow.get());
        }
        if (node.features.action_handler) el = el.onAction(api.RandomizedElementTreeAction, action);
        if (node.features.key_context or (control and id == 2)) el = el.keyContext("RandomizedElementTree").tabIndex(@intCast(id % 5)).tabStop(id % 7 != 0);
        if (id % 5 == 0) el = el.tabGroup();
        if (node.features.animated) {
            const spinner = (try div(w)).size(px(10)).flexShrink0().roundedFull().bg(st.border_color);
            el = el.child(animation.withAnimation(W, spinner, .{ "randomized-spinner", id }, animation.Animation.init(.fromMilliseconds(800)).repeat(), pulse));
        }
        if (control) {
            const names = [_][]const u8{ "src/platform/renderer.rs", "Open project", "window.rs  ×", "  ▸  src", "let scene = window.rendered_scene();" };
            const label = if (st.label == 0) names[id % 5] else m.labels[st.label];
            el = el.textSm();
            if (id % 5 == 3 or icon) el = el.pl(px(18));
            if (id % 5 == 2) el = el.borderB2().borderColor(c.rgb(0x629bea));
            el = el.child((try div(w)).truncate().child(label));
        }
        if (!controls and (id % 4 == 1 or st.label != 0 or (workspace and node.child_count == 0))) {
            const names = [_][]const u8{ "window.rs", "Open recent", "src", "Cargo.toml", "42 changes", "Search files…" };
            const label = if (workspace and st.label == 0) names[id % 6] else m.labels[st.label];
            if (!workspace or id % 16 == 0) el = el.underline();
            el = el.child(try richText(w.allocator, key, label, &rich.text));
        }
        try appendMeasured(&el, shared, node, key);
        if (rich.popup) |p| {
            const popup = (try div(w)).w(px(p.width)).h(px(p.height)).bg(p.color).child(m.labels[p.label]);
            const anchor = @import("../anchored.zig").anchored(W, w.allocator).position(point(px(p.offset_x), px(p.offset_y))).snapToWindow().child(popup);
            el = el.child((try deferred(W, anchor)).withPriority(p.priority));
        }
        if (icon or paths != 0 or options.paint == .pathless) {
            const draw = Artwork{ .image = if (icon) try shared.resources.icon(shared.model.allocator) else null, .count = paths, .color = st.border_color, .width = st.border_width, .bend = st.corner_radius, .gray = st.clipped };
            el = el.child((try @import("../canvas.zig").canvas(W, w.allocator, Artwork.prepare, draw)).absolute().sizeFull());
        }
        try appendChildren(shared, w, &el, index + 1, node.end, options.deferred_views and rich.popup != null);
        if (node.isKeyed()) {
            el = el.id(.{ "randomized-element", key });
            if (!controls and id % 3 == 0) el = el.overflowScroll().trackScroll(try shared.resources.scroll(shared.model.allocator, id));
            if (control and id % 5 == 1) {
                // bench-test is also compiled in test mode, but runs on a
                // wall clock. Only the fixture and the test scheduler advance
                // deadlines deterministically between input steps.
                if (@import("builtin").is_test and
                    (w.app.runtime == null or w.app.runtime.?.foreground.asRef().isTest()))
                    el = el.tooltip(preview);
                el = el.onDrag(ControlDrag{}, drag);
            }
            if (node.features.click_handler) el = el.cursorPointer().onClick(clicked);
        }
        try el.check();
    }
    const child = try any(el);
    return if (rich.rem_size_override) |v| any(RemSizeScope{ .rem = px(v), .child = child }) else child;
}

fn richText(a: Allocator, key: u64, label: []const u8, st: *const m.TextStyle) !Any {
    if (st.kind == .plain) return any(label);
    const end = if (label.len == 0) 0 else try std.unicode.utf8ByteSequenceLength(label[0]);
    const highlights = [_]s.HighlightSpan{.{ .start = 0, .end = end, .style = .{
        .color = st.highlight_color,
        .background_color = st.highlight_bg,
        .underline = .{ .thickness = px(1), .color = st.highlight_color, .wavy = false },
        .strikethrough = .{ .thickness = px(1), .color = st.color },
    } }};
    const styled = try (try text.StyledText.init(a, label)).withHighlights(if (end == 0) &.{} else &highlights);
    if (st.kind == .styled_runs) return any(styled);
    return any(try text.InteractiveText(W).init(.{ "randomized-interactive-text", key }, styled).onHover(hoverText));
}

const Row = struct {
    item: m.List,
    pub fn call(self: *const Row, _: usize, w: *W, _: *App) !Div {
        return (try div(w)).w(px(self.item.item_width)).h(px(self.item.item_height)).bg(self.item.color);
    }
};
const Rows = struct {
    row: Row,
    pub fn call(self: *const Rows, range: d.RowRange, w: *W, cx: *App, output: *uniform.UniformListItems(W)) !void {
        for (range.start..range.end) |i| try output.append(try self.row.call(i, w, cx));
    }
};
fn appendMeasured(el: *Div, shared: *Shared, node: *const m.Node, key: u64) !void {
    const rich = &node.style.rich;
    const a = shared.model.allocator;
    switch (rich.measured) {
        .none => {},
        .keyed_leaf, .unkeyed_leaf => |leaf| el.* = el.child(MeasuredLeaf{ .leaf = leaf, .keyed = rich.measured == .keyed_leaf }),
        .uniform_list => |list| {
            const handle = try shared.resources.uniformHandle(a, node.id, rich.list_version, list.scroll_offset);
            var element = (try uniform.uniformList(W, a, .{ "randomized-uniform-list", key }, list.item_count, Rows{ .row = .{ .item = list } })).withSizingBehavior(.infer).trackScroll(handle);
            if (list.scroll_offset > 0) element.style().max_size.height = .from(px(32));
            el.* = el.child(element);
        },
        .list => |list| {
            const state = try shared.resources.listState(a, node.id, rich.list_version, list);
            var element = (try lists.list(W, state, Row{ .item = list })).withSizingBehavior(.infer);
            if (list.scroll_index > 0) element.style().max_size.height = .from(px(32));
            el.* = el.child(element);
        },
    }
}

const MeasuredLeaf = struct {
    leaf: m.Leaf,
    keyed: bool,
    pub const RequestLayoutState = void;
    pub const PrepaintState = void;
    const Measure = struct {
        size: Size,
        pub fn measure(self: *const Measure, known: layout.KnownDimensions, space: layout.Constraints, _: MeasureContext) Size {
            const width = known.width orelse switch (space.width) {
                .definite => |v| px(@min(v.value, self.size.width.value)),
                .min_content => self.size.width.mul(0.5),
                .max_content => self.size.width,
            };
            const height = known.height orelse switch (space.height) {
                .definite => |v| px(@min(v.value, self.size.height.value)),
                else => self.size.height,
            };
            return .init(width, height);
        }
    };
    fn reuse(new: *Size, old: *Size) bool {
        return std.meta.eql(new.*, old.*);
    }
    fn keyedMeasure(key: *const Size, known: layout.KnownDimensions, space: layout.Constraints, _: bool, context: MeasureContext) Size {
        return (Measure{ .size = key.* }).measure(known, space, context);
    }
    pub fn requestLayout(self: *MeasuredLeaf, _: Global, _: Inspector, w: *W, _: *App) !W.E.LayoutRequest(void) {
        const size = g.size(px(self.leaf.width), px(self.leaf.height));
        const id = if (self.keyed) try w.requestKeyedMeasure(.{}, size, reuse, keyedMeasure) else try w.requestMeasuredLayout(.{}, Measure{ .size = size });
        return .{ .layout_id = id, .state = {} };
    }
    pub fn prepaint(_: *MeasuredLeaf, _: Global, _: Inspector, _: Bounds, _: *void, _: *W, _: *App) void {}
    pub fn paint(self: *MeasuredLeaf, _: Global, _: Inspector, bounds: Bounds, _: *void, _: *void, w: *W, _: *App) !void {
        try w.paintQuad(@import("../window.zig").fill(bounds, self.leaf.color));
    }
};

const RemSizeScope = struct {
    rem: P,
    child: Any,
    pub const RequestLayoutState = void;
    pub const PrepaintState = void;
    pub fn deinit(self: *RemSizeScope) void {
        self.child.deinit();
    }
    pub fn requestLayout(self: *RemSizeScope, _: Global, _: Inspector, w: *W, cx: *App) !W.E.LayoutRequest(void) {
        try w.pushRemSize(self.rem);
        defer w.popRemSize();
        return .{ .layout_id = try self.child.requestLayout(w, cx), .state = {} };
    }
    pub fn prepaint(self: *RemSizeScope, _: Global, _: Inspector, _: Bounds, _: *void, w: *W, cx: *App) !void {
        try w.pushRemSize(self.rem);
        defer w.popRemSize();
        if (try self.child.prepaint(w, cx)) |handle| {
            var owned = handle;
            owned.deinit();
        }
    }
    pub fn paint(self: *RemSizeScope, _: Global, _: Inspector, _: Bounds, _: *void, _: *void, w: *W, cx: *App) !void {
        try w.pushRemSize(self.rem);
        defer w.popRemSize();
        try self.child.paint(w, cx);
    }
};

const Artwork = struct {
    image: ?*const assets.RenderImage,
    count: usize,
    color: c.Hsla,
    width: f32,
    bend: f32,
    gray: bool,
    const check_svg =
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 12 12"><path d="M2 6L5 9L10 3" stroke="black" fill="none"/></svg>
    ;
    fn prepare(_: Bounds, _: *W, _: *App) void {}
    fn icons(self: *const Artwork, origin: Point, w: *W, image: *const assets.RenderImage) !void {
        const bounds = Bounds.init(origin, g.size(px(12), px(12)));
        var svg = @import("../svg_renderer.zig").SvgRenderer.init(w.allocator, .empty, w.layouts.text_system);
        defer svg.deinit();
        try w.rendered_frame.pushLayer();
        {
            errdefer w.rendered_frame.popLayer() catch {};
            try w.paintImage(bounds, bounds, .all(px(3)), image, 0, self.gray);
            try w.paintSvg(bounds, "randomized-tree/check.svg", check_svg, .unit(), self.color, &svg);
        }
        try w.rendered_frame.popLayer();
    }
    pub fn call(self: *const Artwork, bounds: Bounds, _: void, w: *W, _: *App) !void {
        if (self.image) |image| try self.icons(bounds.origin, w, image);
        const Builder = @import("../path.zig").PathBuilder;
        for (0..self.count) |i| {
            var builder = if (i % 2 == 0) Builder.fill(w.allocator) else Builder.stroke(w.allocator, px(self.width + 0.5));
            defer builder.deinit();
            const origin = bounds.origin.add(point(px(@as(f32, @floatFromInt(i)) * 3 - 8), px(-4)));
            try builder.moveTo(origin);
            try builder.curveTo(origin.add(point(bounds.size.width, bounds.size.height)), origin.add(point(px(self.bend), px(-self.bend))));
            try builder.lineTo(origin.add(point(px(-self.bend), bounds.size.height)));
            try builder.close();
            var path = try builder.build();
            defer path.deinit();
            try w.paintPath(path, self.color);
        }
    }
};
