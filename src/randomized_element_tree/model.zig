//! Tree values and deterministic draws. Zig rewrite under Apache-2.0 of
//! crates/gpui/src/randomized_element_tree.rs (zed-industries/gpui 8033604e6b36).
const std = @import("std");
const c = @import("../color.zig");
const s = @import("../style.zig");
const f = @import("../font.zig");
pub const Rng = @import("../scheduler.zig").SeededRng;
const Allocator = std.mem.Allocator;
const Hsla = c.Hsla;

pub const Topology = enum {
    wide,
    deep,
    mixed,
    narrow,

    pub const all = std.enums.values(Topology);
    pub fn isTall(self: Topology) bool {
        return self == .deep or self == .narrow;
    }
    pub fn fromSeed(seed: u64) Topology {
        return all[seed % 4];
    }
};

pub const TreePaint = enum { path_stress, pathless, oracle, workspace, controls };

fn density(value: f64) f64 {
    return if (std.math.isNan(value)) 0 else std.math.clamp(value, 0, 1);
}

/// The same seed drives topology, styles, features and subsequent mutations.
pub const Config = struct {
    seed: u64,
    element_count: usize,
    topology: Topology,
    entity_density: f64 = 0,
    handler_density: f64 = 0,
    animation_density: f64 = 0,
    cached_views: bool = false,
    deferred_views: bool = false,
    hover_styles: bool = false,
    paint: TreePaint = .path_stress,

    pub fn init(seed: u64, count: usize) Config {
        return .{ .seed = seed, .element_count = count, .topology = .fromSeed(seed) };
    }
    pub fn controls(seed: u64, count: usize) Config {
        return init(seed, count).withTopology(.mixed).withEntityDensity(0.25).withHandlerDensity(0.2).withHoverStyles(true).withPaint(.controls);
    }
    pub fn oracle(seed: u64) Config {
        return init(seed, 16).withPaint(.oracle).withDeferredViews(true).withEntityDensity(0.6).withHandlerDensity(0.3).withHoverStyles(true);
    }
    pub fn workspace(seed: u64, count: usize) Config {
        return init(seed, count).withTopology(.wide).withEntityDensity(0.25).withHandlerDensity(0.35).withHoverStyles(true).withPaint(.workspace);
    }
    fn setting(self: Config, comptime name: []const u8, value: @FieldType(Config, name)) Config {
        var result = self;
        @field(result, name) = value;
        return result;
    }
    pub fn withCachedViews(self: Config, enabled: bool) Config {
        return self.setting("cached_views", enabled);
    }
    pub fn withDeferredViews(self: Config, enabled: bool) Config {
        return self.setting("deferred_views", enabled);
    }
    pub fn withHoverStyles(self: Config, enabled: bool) Config {
        return self.setting("hover_styles", enabled);
    }
    pub fn withPaths(self: Config, enabled: bool) Config {
        return self.withPaint(if (enabled) .path_stress else .pathless);
    }
    pub fn withPaint(self: Config, paint: TreePaint) Config {
        return self.setting("paint", paint);
    }
    pub fn withTopology(self: Config, topology: Topology) Config {
        return self.setting("topology", topology);
    }
    pub fn withEntityDensity(self: Config, probability: f64) Config {
        return self.setting("entity_density", density(probability));
    }
    pub fn withHandlerDensity(self: Config, probability: f64) Config {
        return self.setting("handler_density", density(probability));
    }
    pub fn withAnimationDensity(self: Config, probability: f64) Config {
        return self.setting("animation_density", density(probability));
    }
};

/// Borrowed topology choices, including duplicates for weighted sampling.
/// All ranges are inclusive. A constant density consumes no random bits.
pub const Bounds = struct {
    topologies: []const Topology = Topology.all,
    element_count: [2]usize,
    entity_density: [2]f64 = .{ 0, 0 },
    handler_density: [2]f64 = .{ 0, 0 },

    pub fn init(counts: [2]usize) Bounds {
        return .{ .element_count = counts };
    }
    pub fn withTopologies(self: Bounds, choices: []const Topology) Bounds {
        var out = self;
        if (choices.len != 0) out.topologies = choices;
        return out;
    }
    pub fn withEntityDensity(self: Bounds, d: [2]f64) Bounds {
        var out = self;
        out.entity_density = .{ density(d[0]), density(d[1]) };
        return out;
    }
    pub fn withHandlerDensity(self: Bounds, d: [2]f64) Bounds {
        var out = self;
        out.handler_density = .{ density(d[0]), density(d[1]) };
        return out;
    }
    pub fn sample(self: Bounds, r: *Rng) Config {
        const topology = self.topologies[pick(r, self.topologies.len)];
        const count = r.range(self.element_count[0], self.element_count[1]);
        const seed = r.random(u64);
        const entities = sampleDensity(r, self.entity_density);
        const handlers = sampleDensity(r, self.handler_density);
        return Config.init(seed, count).withTopology(topology).withEntityDensity(entities).withHandlerDensity(handlers);
    }
    fn sampleDensity(r: *Rng, d: [2]f64) f64 {
        if (d[0] >= d[1]) return d[0];
        const u = @as(f64, @floatFromInt(r.random(u64) >> 12)) * 0x1p-52;
        return @min(d[1], u * ((d[1] - d[0]) / (1.0 - 0x1p-52)) + d[0]);
    }
};

// rand 0.9 Bernoulli consumes a complete u64 even at zero, but not at one.
// UniformFloat samples the mantissa, unlike StandardUniform's 24-bit f32.
pub fn chance(r: *Rng, p: f64) bool {
    return p >= 1 or r.random(u64) < @as(u64, @intFromFloat(p * 0x1p64));
}
pub fn pick(r: *Rng, count: usize) usize {
    return r.range(0, count - 1);
}
pub fn real(r: *Rng, lo: f32, hi: f32) f32 {
    const u = @as(f32, @floatFromInt(r.random(u32) >> 9)) * 0x1p-23;
    return u * (hi - lo) + lo;
}
pub fn color(r: *Rng) Hsla {
    return .{ .h = real(r, 0, 1), .s = real(r, 0.25, 0.9), .l = real(r, 0.18, 0.82), .a = 1 };
}
fn maybe(r: *Rng, p: f64, lo: f32, hi: f32) ?f32 {
    return if (chance(r, p)) real(r, lo, hi) else null;
}
fn replace(r: *Rng, value: ?f32, lo: f32, hi: f32) ?f32 {
    return if (value != null and chance(r, 0.5)) null else real(r, lo, hi);
}
fn pair(r: *Rng, max: usize) [2]u16 {
    return .{ @intCast(r.range(1, max)), @intCast(r.range(1, max)) };
}
fn items(r: *Rng) ?s.AlignItems {
    return ([_]?s.AlignItems{ .flex_start, .center, .flex_end, .stretch, null })[pick(r, 5)];
}
fn content(r: *Rng) ?s.AlignContent {
    return ([_]?s.AlignContent{ .flex_start, .center, .space_between, .flex_end, null })[pick(r, 5)];
}
pub const labels = [_][]const u8{
    "Retained glyphs: abc Ω",
    "Retained glyphs: abc Ω, now with enough words that narrow parents wrap them",
    "Line one: abc Ω\nLine two wraps when narrow enough",
    "Ω",
    "",
};
pub fn changeLabel(r: *Rng, label: usize) usize {
    return (label + r.range(1, labels.len - 1)) % labels.len;
}

pub const Popup = struct {
    priority: usize,
    offset_x: f32,
    offset_y: f32,
    width: f32,
    height: f32,
    label: usize,
    color: Hsla,
    fn random(r: *Rng) Popup {
        return .{ .priority = pick(r, 3), .offset_x = real(r, 0, 400), .offset_y = real(r, 0, 300), .width = real(r, 40, 180), .height = real(r, 20, 90), .label = pick(r, labels.len), .color = color(r) };
    }
    fn mutate(self: *Popup, r: *Rng) void {
        switch (pick(r, 6)) {
            0 => self.priority = pick(r, 3),
            1 => {
                self.offset_x = real(r, 0, 400);
                self.offset_y = real(r, 0, 300);
            },
            2 => self.width = real(r, 40, 180),
            3 => self.height = real(r, 20, 90),
            4 => self.label = changeLabel(r, self.label),
            else => self.color = color(r),
        }
    }
};

pub const TextStyle = struct {
    color: Hsla = .black(),
    highlight_color: Hsla = .black(),
    highlight_bg: Hsla = .{},
    size_in_rems: bool = false,
    font_size: f32 = 14,
    line_height_relative: bool = true,
    line_height: f32 = 1.3,
    white_space: s.WhiteSpace = .normal,
    text_overflow: ?s.TextOverflow = null,
    line_clamp: ?usize = null,
    text_align: f.TextAlign = .left,
    kind: enum { plain, styled_runs, interactive } = .plain,

    fn randomize(self: *TextStyle, r: *Rng) void {
        for (0..9) |index| self.change(index, r, true);
    }
    pub fn mutate(self: *TextStyle, r: *Rng) void {
        if (chance(r, 0.2)) return self.randomize(r);
        self.change(pick(r, 9), r, false);
    }
    fn change(self: *TextStyle, index: usize, r: *Rng, initial: bool) void {
        switch (index) {
            0 => self.color = color(r),
            1 => {
                self.highlight_color = color(r);
                self.highlight_bg = color(r);
            },
            2 => {
                self.size_in_rems = chance(r, 0.5);
                self.font_size = if (self.size_in_rems) real(r, 0.75, 1.5) else real(r, 10, 22);
            },
            3 => {
                self.line_height_relative = chance(r, 0.5);
                self.line_height = if (self.line_height_relative) real(r, 1.1, 1.8) else real(r, 0.9, 2);
            },
            4 => self.white_space = if (if (initial) chance(r, 0.35) else self.white_space == .normal) .nowrap else .normal,
            5 => self.text_overflow = switch (pick(r, 5)) {
                0 => .{ .truncate = "..." },
                1 => .{ .truncate_start = "..." },
                2 => .{ .truncate_middle = "..." },
                else => null,
            },
            6 => self.line_clamp = switch (pick(r, 4)) {
                0 => 1,
                1 => 2,
                else => null,
            },
            7 => self.text_align = @fromBackingInt(@intCast(pick(r, 3))),
            else => self.kind = @fromBackingInt(@intCast(pick(r, 3))),
        }
    }
};

pub const Leaf = struct { width: f32, height: f32, color: Hsla };
pub const List = struct {
    item_count: usize,
    item_width: f32,
    item_height: f32,
    scroll_offset: f32 = 0,
    scroll_index: usize = 0,
    color: Hsla,
};
pub const Measured = union(enum) { none, keyed_leaf: Leaf, unkeyed_leaf: Leaf, uniform_list: List, list: List };

pub const RichLayout = struct {
    display_none: bool = false,
    grid: ?[2]u16 = null,
    grid_span: ?[2]u16 = null,
    absolute_inset: ?[2]f32 = null,
    auto_width: bool = false,
    auto_height: bool = false,
    min_width: ?f32 = null,
    max_width: ?f32 = null,
    min_height: ?f32 = null,
    max_height: ?f32 = null,
    rem_sized: bool = false,
    rem_size_override: ?f32 = null,
    margin: f32 = 0,
    flex_basis: ?f32 = null,
    flex_grow: f32 = 0,
    flex_shrink: f32 = 0,
    scrollbar_width: ?f32 = null,
    align_items: ?s.AlignItems = null,
    align_self: ?s.AlignSelf = null,
    align_content: ?s.AlignContent = null,
    justify_content: ?s.JustifyContent = null,
    aspect_ratio: ?f32 = null,
    unkeyed: bool = false,
    text_override: bool = false,
    text: TextStyle = .{},
    measured: Measured = .none,
    popup: ?Popup = null,
    list_version: u64 = 0,

    fn random(r: *Rng) RichLayout {
        var self: RichLayout = .{ .display_none = chance(r, 0.06) };
        self.randomizeLayout(r);
        if (chance(r, 0.5)) {
            self.text_override = true;
            self.text.randomize(r);
        }
        if (chance(r, 0.6)) self.randomizeMeasured(r);
        if (chance(r, 0.2)) self.popup = Popup.random(r);
        return self;
    }
    fn randomizeLayout(self: *RichLayout, r: *Rng) void {
        self.grid = if (chance(r, 0.18)) pair(r, 3) else null;
        self.grid_span = if (chance(r, 0.15)) pair(r, 2) else null;
        self.absolute_inset = if (chance(r, 0.12)) .{ real(r, 0, 24), real(r, 0, 24) } else null;
        self.auto_width = chance(r, 0.45);
        self.auto_height = chance(r, 0.45);
        self.min_width = maybe(r, 0.2, 0, 60);
        self.max_width = maybe(r, 0.2, 60, 240);
        self.min_height = maybe(r, 0.2, 0, 50);
        self.max_height = maybe(r, 0.2, 50, 200);
        self.rem_sized = chance(r, 0.35);
        self.rem_size_override = maybe(r, 0.15, 10, 22);
        self.margin = maybe(r, 0.4, 0, 8) orelse 0;
        self.flex_basis = maybe(r, 0.2, 16, 120);
        self.flex_grow = if (chance(r, 0.25)) 1 else 0;
        self.flex_shrink = if (chance(r, 0.5)) 1 else 0;
        self.scrollbar_width = maybe(r, 0.15, 0, 12);
        self.align_items = items(r);
        self.align_self = items(r);
        self.align_content = content(r);
        self.justify_content = content(r);
        self.aspect_ratio = maybe(r, 0.15, 0.5, 2.5);
        self.unkeyed = chance(r, 0.3);
    }
    fn mutateLayout(self: *RichLayout, r: *Rng) void {
        switch (pick(r, 22)) {
            0 => self.auto_width = !self.auto_width,
            1 => self.auto_height = !self.auto_height,
            2 => self.rem_sized = !self.rem_sized,
            3 => self.margin = if (self.margin == 0 or chance(r, 0.7)) real(r, 0, 8) else 0,
            4 => self.flex_grow = 1 - self.flex_grow,
            5 => self.flex_shrink = 1 - self.flex_shrink,
            6 => self.align_items = items(r),
            7 => self.justify_content = content(r),
            8 => self.aspect_ratio = replace(r, self.aspect_ratio, 0.5, 2.5),
            9 => self.unkeyed = !self.unkeyed,
            10 => self.grid = if (self.grid != null and chance(r, 0.5)) null else pair(r, 3),
            11 => self.grid_span = if (self.grid_span != null and chance(r, 0.5)) null else pair(r, 2),
            12 => self.absolute_inset = if (self.absolute_inset != null and chance(r, 0.5)) null else .{ real(r, 0, 24), real(r, 0, 24) },
            13 => self.min_width = replace(r, self.min_width, 0, 60),
            14 => self.max_width = replace(r, self.max_width, 60, 240),
            15 => self.min_height = replace(r, self.min_height, 0, 50),
            16 => self.max_height = replace(r, self.max_height, 50, 200),
            17 => self.rem_size_override = replace(r, self.rem_size_override, 10, 22),
            18 => self.flex_basis = replace(r, self.flex_basis, 16, 120),
            19 => self.scrollbar_width = replace(r, self.scrollbar_width, 0, 12),
            20 => self.align_self = items(r),
            else => self.align_content = content(r),
        }
    }
    fn randomizeMeasured(self: *RichLayout, r: *Rng) void {
        self.list_version +%= 1;
        const tint = color(r);
        const kind = pick(r, 6);
        self.measured = switch (kind) {
            0, 1 => blk: {
                const leaf = Leaf{ .width = real(r, 12, 96), .height = real(r, 10, 48), .color = tint };
                break :blk if (kind == 0) .{ .keyed_leaf = leaf } else .{ .unkeyed_leaf = leaf };
            },
            2, 3 => blk: {
                const count = r.range(0, 6);
                const index = if (kind == 3 and count > 0 and chance(r, 0.5)) pick(r, count) else 0;
                const list = List{ .item_count = count, .item_width = real(r, 24, 80), .item_height = real(r, 10, 24), .scroll_index = index, .scroll_offset = if (kind == 2) maybe(r, 0.5, 0, 48) orelse 0 else 0, .color = tint };
                break :blk if (kind == 2) .{ .uniform_list = list } else .{ .list = list };
            },
            else => .none,
        };
    }
    pub fn mutateMeasured(self: *RichLayout, r: *Rng) void {
        if (chance(r, 0.25) or self.measured == .none) return self.randomizeMeasured(r);
        const uniform = self.measured == .uniform_list;
        switch (self.measured) {
            .none => unreachable,
            .keyed_leaf, .unkeyed_leaf => |*leaf| switch (pick(r, 3)) {
                0 => leaf.width = real(r, 12, 96),
                1 => leaf.height = real(r, 10, 48),
                else => leaf.color = color(r),
            },
            .list, .uniform_list => |*list| {
                const field = pick(r, 5);
                switch (field) {
                    0 => {
                        list.item_count = r.range(0, 6);
                        list.scroll_index = @min(list.scroll_index, list.item_count -| 1);
                    },
                    1 => list.item_width = real(r, 24, 80),
                    2 => list.item_height = real(r, 10, 24),
                    3 => if (uniform) {
                        list.scroll_offset = real(r, 0, 48);
                    } else {
                        list.scroll_index = if (list.item_count > 0) pick(r, list.item_count) else 0;
                    },
                    else => list.color = color(r),
                }
                if (field == 3 or (!uniform and field < 3)) self.list_version +%= 1;
            },
        }
    }
    pub fn mutatePopup(self: *RichLayout, r: *Rng) void {
        if (self.popup) |*p| {
            if (chance(r, 0.75)) p.mutate(r) else self.popup = null;
        } else self.popup = Popup.random(r);
    }
};

pub const Style = struct {
    background: Hsla,
    border_color: Hsla,
    opacity: f32,
    border_width: f32,
    corner_radius: f32,
    width: f32,
    height: f32,
    padding: f32,
    gap: f32,
    clipped: bool,
    visible: bool,
    vertical: bool,
    wrap: bool,
    label: usize = 0,
    rich: RichLayout = .{},

    fn random(r: *Rng, root: bool) Style {
        return .{
            .background = color(r),
            .border_color = color(r),
            .opacity = real(r, 0.25, 1),
            .border_width = real(r, 0, 4),
            .corner_radius = real(r, 0, if (root) 18 else 14),
            .width = if (root) real(r, 520, 980) else real(r, 36, 220),
            .height = if (root) real(r, 360, 760) else real(r, 28, 180),
            .padding = if (root) real(r, 4, 18) else real(r, 1, 10),
            .gap = if (root) real(r, 2, 14) else real(r, 1, 8),
            .clipped = chance(r, if (root) 0.5 else 0.3),
            .visible = root or chance(r, 0.9),
            .vertical = chance(r, 0.5),
            .wrap = chance(r, if (root) 0.7 else 0.4),
        };
    }
    pub fn randomizeBorder(self: *Style, r: *Rng) void {
        self.border_color = color(r);
        self.border_width = real(r, 0, 5);
        self.corner_radius = real(r, 0, 18);
    }
    pub fn mutateLayout(self: *Style, r: *Rng) void {
        if (chance(r, 0.2)) {
            self.vertical = chance(r, 0.5);
            self.wrap = chance(r, 0.4);
            self.padding = real(r, 0, 12);
            self.gap = real(r, 0, 10);
            return self.rich.randomizeLayout(r);
        }
        switch (pick(r, 14)) {
            0 => self.vertical = !self.vertical,
            1 => self.wrap = !self.wrap,
            2 => self.padding = real(r, 0, 12),
            3 => self.gap = real(r, 0, 10),
            else => self.rich.mutateLayout(r),
        }
    }
};

pub const Features = struct {
    action_handler: bool,
    click_handler: bool,
    key_context: bool,
    animated: bool,
    pub fn handlerCount(self: Features) usize {
        return @as(usize, @intFromBool(self.action_handler)) + @as(usize, @intFromBool(self.click_handler));
    }
};

/// Preorder intervals make subtrees contiguous even when siblings move.
/// Parent and owner are stable IDs, independent of the current array index.
pub const Node = struct {
    id: u64,
    style: Style,
    is_entity: bool,
    features: Features,
    depth: usize = 1,
    parent: ?u64 = null,
    owner: ?u64 = null,
    end: usize = 0,
    child_count: usize = 0,
    index: usize = 0,

    pub fn isKeyed(self: *const Node) bool {
        return !self.style.rich.unkeyed or self.id % 3 == 0 or self.is_entity;
    }
    pub fn random(id: u64, config: Config, r: *Rng) Node {
        var style = Style.random(r, false);
        const entity = chance(r, config.entity_density);
        const features = Features{
            .action_handler = chance(r, config.handler_density),
            .click_handler = chance(r, config.handler_density),
            .key_context = chance(r, config.handler_density),
            .animated = entity and config.animation_density > 0 and chance(r, config.animation_density),
        };
        if (chance(r, 0.35)) style.rich = RichLayout.random(r);
        switch (config.paint) {
            .workspace => {
                style.rich.unkeyed = false;
                style.height = 26;
                style.width = 96 + @as(f32, @floatFromInt(id % 4)) * 16;
                style.padding = 2;
                style.border_width = 1;
                style.opacity = 1;
                style.corner_radius = 4;
                style.visible = true;
            },
            .controls => style = .{
                .visible = true,
                .opacity = 1,
                .wrap = false,
                .vertical = false,
                .height = 28,
                .width = 154,
                .border_width = 0,
                .padding = 3,
                .gap = 4,
                .corner_radius = 4,
                .clipped = false,
                .background = c.rgb(0x303540).toHsla(),
                .border_color = c.rgb(0x536478).toHsla(),
            },
            else => {},
        }
        return .{ .id = id, .style = style, .is_entity = entity, .features = features };
    }
};
pub const RenderOptions = struct {
    cached_views: bool,
    deferred_views: bool,
    hover_styles: bool,
    paint: TreePaint,
    id_generation: u64 = 0,
    root_scope: u8 = 0,
};

/// Owned renderable state. Clone before editing a second copy. A snapshot
/// deliberately excludes the generator, transient input, and view handles.
pub const Snapshot = struct {
    allocator: Allocator,
    root: Style,
    nodes: std.ArrayList(Node) = .empty,
    positions: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    root_count: usize = 0,
    next_element_id: u64,
    render_options: RenderOptions,

    pub fn init(a: Allocator, config: Config, r: *Rng) !Snapshot {
        var self = Snapshot{ .allocator = a, .root = undefined, .next_element_id = config.element_count, .render_options = .{
            .cached_views = config.cached_views,
            .deferred_views = config.deferred_views,
            .hover_styles = config.hover_styles,
            .paint = config.paint,
        } };
        errdefer self.deinit();
        try self.reserve(config.element_count);
        if (config.paint == .controls) self.controls(config, r) else {
            var last: usize = 0;
            for (0..config.element_count) |i| {
                const parent: usize = switch (config.topology) {
                    .wide => i,
                    .deep => last,
                    .mixed => r.range(0, i),
                    .narrow => if (chance(r, 0.8)) last else i,
                };
                var node_ = Node.random(i, config, r);
                var index = i;
                if (parent < i) {
                    const p = &self.nodes.items[parent];
                    node_.parent = p.id;
                    node_.depth = p.depth + 1;
                    index = parent + 1;
                    while (index < i and self.nodes.items[index].depth > p.depth) index += 1;
                }
                self.nodes.insertAssumeCapacity(index, node_);
                last = index;
            }
        }
        self.root = Style.random(r, true);
        const root = &self.root;
        switch (config.paint) {
            .controls => {
                root.vertical = true;
                root.wrap = false;
                root.padding = 0;
                root.border_width = 0;
                root.gap = 0;
                root.width = 1100;
                root.height = 720;
                root.opacity = 1;
                root.background = c.rgb(0x202328).toHsla();
            },
            .workspace => {
                root.wrap = true;
                root.vertical = false;
                root.gap = 2;
                root.width = 1200;
                root.height = 800;
                root.clipped = true;
            },
            else => {},
        }
        self.reindex();
        return self;
    }
    fn controls(self: *Snapshot, config: Config, r: *Rng) void {
        var id: usize = 0;
        while (id < config.element_count) {
            const start = id;
            const depth = if (id == 0) r.range(6, 12) else 0;
            var row = Node.random(id, config, r);
            id += 1;
            row.style.width = 1080;
            row.style.height = 36;
            row.style.background = c.rgb(0x292d34).toHsla();
            row.is_entity = id == 1 or row.is_entity;
            self.nodes.appendAssumeCapacity(row);
            const columns = r.range(2, 6);
            for (0..columns) |_| {
                if (id >= config.element_count) break;
                var item = Node.random(id, config, r);
                item.is_entity = id == 1 or item.is_entity;
                item.parent = start;
                self.nodes.appendAssumeCapacity(item);
                id += 1;
            }
            for (0..depth) |_| {
                if (id >= config.element_count) break;
                var parent = Node.random(id, config, r);
                parent.style.width = 1080;
                parent.style.height = 36;
                parent.style.padding = 0;
                parent.style.background = .{};
                self.nodes.items[start].parent = id;
                self.nodes.insertAssumeCapacity(start, parent);
                id += 1;
            }
        }
    }
    pub fn deinit(self: *Snapshot) void {
        self.positions.deinit(self.allocator);
        self.nodes.deinit(self.allocator);
        self.* = undefined;
    }
    pub fn clone(self: *const Snapshot, a: Allocator) !Snapshot {
        var out = self.*;
        out.allocator = a;
        out.nodes = .empty;
        out.positions = .empty;
        errdefer out.deinit();
        try out.reserve(self.nodes.items.len);
        out.nodes.appendSliceAssumeCapacity(self.nodes.items);
        out.reindex();
        return out;
    }
    pub fn reserve(self: *Snapshot, count: usize) !void {
        if (count > std.math.maxInt(u32)) return error.TooManyElements;
        try self.nodes.ensureTotalCapacity(self.allocator, count);
        try self.positions.ensureTotalCapacity(self.allocator, @intCast(count));
    }
    pub fn reindex(self: *Snapshot) void {
        self.positions.clearRetainingCapacity();
        self.root_count = 0;
        for (self.nodes.items, 0..) |*n, i| {
            self.positions.putAssumeCapacityNoClobber(n.id, i);
            n.child_count = 0;
            n.end = i + 1;
            n.owner = if (n.is_entity) n.id else null;
            if (n.parent) |id| {
                const p = &self.nodes.items[self.positions.get(id).?];
                n.index = p.child_count;
                p.child_count += 1;
                n.depth = p.depth + 1;
                if (!n.is_entity) n.owner = p.owner;
            } else {
                n.depth = 1;
                n.index = self.root_count;
                self.root_count += 1;
            }
        }
        var i = self.nodes.items.len;
        while (i != 0) {
            i -= 1;
            const n = &self.nodes.items[i];
            if (n.parent) |id| {
                const p = &self.nodes.items[self.positions.get(id).?];
                p.end = @max(p.end, n.end);
            }
        }
    }
    pub fn node(self: *const Snapshot, id: u64) ?*const Node {
        return &self.nodes.items[self.positions.get(id) orelse return null];
    }
    pub fn descendantCount(self: *const Snapshot) usize {
        return self.nodes.items.len;
    }
    pub fn maxDepth(self: *const Snapshot) usize {
        var depth: usize = 0;
        for (self.nodes.items) |*n| depth = @max(depth, n.depth);
        return depth;
    }
    pub fn elementIds(self: *const Snapshot, a: Allocator) ![]u64 {
        const ids = try a.alloc(u64, self.descendantCount());
        for (self.nodes.items, ids) |*n, *id| id.* = n.id;
        return ids;
    }
    pub fn entityCount(self: *const Snapshot) usize {
        var count: usize = 0;
        for (self.nodes.items) |*n| count += @intFromBool(n.is_entity);
        return count;
    }
    pub fn handlerCount(self: *const Snapshot) usize {
        var count: usize = 0;
        for (self.nodes.items) |*n| count += n.features.handlerCount();
        return count;
    }
};
