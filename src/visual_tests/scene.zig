//! Scene definitions and variants from crates/gpui_visual_tests/src/scene.rs.
//! Zig rewrite under Apache-2.0. Specifications borrow their strings and frames.
const std = @import("std");
const g = @import("../geometry.zig");
const c = @import("../color.zig");
const H = c.Hsla;
const render = @import("render.zig");
const Kind = @import("catalog.zig").Kind;
const W = @import("../window.zig").Window;
const App = @import("../app.zig").App;
pub const SceneName = []const u8;
pub const FrameName = []const u8;
pub const ScaleFactor = f32;
pub const SCALE_FACTORS = [_]ScaleFactor{ 1, 1.25, 1.5, 2 };
pub const WHOLE_AND_FRACTIONAL_SCALES = [_]ScaleFactor{ 1, 1.5 };

pub fn rgb(hex: u32) H {
    return c.rgb(hex).toHsla();
}
pub const Backdrop = enum {
    light,
    dark,
    pub const ALL = [_]Backdrop{ .light, .dark };
    pub fn palette(self: Backdrop) Palette {
        const light = self == .light;
        const accent = rgb(if (light) 0x2563eb else 0x60a5fa);
        const background = rgb(if (light) 0xffffff else 0x111827);
        return .{
            .backdrop = self,
            .background = background,
            .surface = rgb(if (light) 0xf3f4f6 else 0x1f2937),
            .raised = rgb(if (light) 0xffffff else 0x374151),
            .text = rgb(if (light) 0x111827 else 0xf9fafb),
            .muted_text = rgb(if (light) 0x6b7280 else 0x9ca3af),
            .border = rgb(if (light) 0xd1d5db else 0x4b5563),
            .accent = accent,
            .accent_text = background,
            .selection = accent.opacity(if (light) 0.25 else 0.3),
            .checker = .{ rgb(if (light) 0xe5e7eb else 0x374151), background },
            .tick = rgb(if (light) 0xef4444 else 0xf87171),
            .shadow = rgb(0).opacity(if (light) 0.35 else 0.7),
            .syntax = .{ .keyword = rgb(if (light) 0x7c3aed else 0xc4b5fd), .function = rgb(if (light) 0x2563eb else 0x93c5fd), .string = rgb(if (light) 0x15803d else 0x86efac), .number = rgb(if (light) 0xc2410c else 0xfdba74), .comment = rgb(if (light) 0x6b7280 else 0x9ca3af), .type_name = rgb(if (light) 0x0e7490 else 0x67e8f9) },
        };
    }
};
pub const Palette = struct {
    backdrop: Backdrop,
    background: H,
    surface: H,
    raised: H,
    text: H,
    muted_text: H,
    border: H,
    accent: H,
    accent_text: H,
    selection: H,
    checker: [2]H,
    tick: H,
    shadow: H,
    syntax: struct { keyword: H, function: H, string: H, number: H, comment: H, type_name: H },
};
pub const Variant = struct {
    scale: ScaleFactor,
    backdrop: Backdrop,
    /// Caller frees the filename stem.
    pub fn fileStem(self: Variant, a: std.mem.Allocator, scene: SceneSpec, frame: Frame) ![]u8 {
        if (scene.frames.len == 1) return std.fmt.allocPrint(a, "{s}@{d}x-{s}", .{ scene.name, self.scale, @tagName(self.backdrop) });
        return std.fmt.allocPrint(a, "{s}.{s}@{d}x-{s}", .{ scene.name, frame.name, self.scale, @tagName(self.backdrop) });
    }
};
pub const Variants = struct {
    scales: []const ScaleFactor = &SCALE_FACTORS,
    backdrops: []const Backdrop = &Backdrop.ALL,
    pub const all = Variants{};
    pub const shapes = Variants{ .backdrops = &.{.light} };
    pub const interface = Variants{ .scales = &WHOLE_AND_FRACTIONAL_SCALES };
    pub const light_interface = Variants{ .scales = &WHOLE_AND_FRACTIONAL_SCALES, .backdrops = &.{.light} };
    pub const animation = Variants{ .scales = &.{1.5}, .backdrops = &.{.light} };
    pub const Iterator = struct {
        variants: Variants,
        scale: usize = 0,
        backdrop: usize = 0,
        pub fn next(self: *Iterator) ?Variant {
            const v = self.variants;
            if (self.scale >= v.scales.len or v.backdrops.len == 0) return null;
            const value = Variant{ .scale = v.scales[self.scale], .backdrop = v.backdrops[self.backdrop] };
            self.backdrop += 1;
            if (self.backdrop == v.backdrops.len) {
                self.backdrop = 0;
                self.scale += 1;
            }
            return value;
        }
    };
    pub fn iter(self: Variants) Iterator {
        return .{ .variants = self };
    }
};

pub const Frame = struct {
    name: FrameName,
    prepare: *const fn (*render.FrameContext) anyerror!void = noop,
    fn noop(_: *render.FrameContext) !void {}
    pub fn init(name: FrameName, prepare: *const fn (*render.FrameContext) anyerror!void) Frame {
        return .{ .name = name, .prepare = prepare };
    }
};
pub const kitchen_sink_frames = [_]Frame{ .{ .name = "editor" }, .init("modal", render.FrameContext.showModal) };
pub const states_frames = [_]Frame{ .{ .name = "normal" }, .init("hover", render.FrameContext.hoverButton), .init("active", render.FrameContext.pressButton), .init("focus_visible", render.FrameContext.focusField) };
pub const still_pointer_frames = [_]Frame{ .init("resting", render.FrameContext.resting), .init("scrolled", render.FrameContext.scrolled), .init("row_inserted", render.FrameContext.row_inserted), .init("covered", render.FrameContext.covered), .init("uncovered", render.FrameContext.uncovered), .init("uniform_list_scrolled", render.FrameContext.uniform_list_scrolled), .init("list_scrolled", render.FrameContext.list_scrolled) };
pub const overlays_frames = [_]Frame{ .init("normal", render.FrameContext.normal), .init("tooltip", render.FrameContext.tooltip), .init("tooltip_in_corner", render.FrameContext.tooltip_in_corner), .init("tooltip_too_wide", render.FrameContext.tooltip_too_wide), .init("drag", render.FrameContext.drag), .init("menu", render.FrameContext.menu) };
pub const animation_steps = [_]Frame{ .{ .name = "0ms" }, .init("250ms", render.FrameContext.advance250), .init("500ms", render.FrameContext.advance250), .init("1000ms", render.FrameContext.advance500) };

pub const SceneSpec = struct {
    name: SceneName,
    description: []const u8,
    size: g.Size(g.Pixels),
    frames: []const Frame = &.{.{ .name = "default" }},
    variants: Variants = .{},
    kind: ?Kind = null,
    seed: u32 = 0,
    style_case: ?@import("style_cases.zig").Case = null,
    build_fn: ?*const fn (Palette, *W, *App) anyerror!W.Views.AnyView = null,

    pub fn init(kind: Kind, description: []const u8, w: f32, h: f32) SceneSpec {
        return .{ .kind = kind, .name = @tagName(kind), .description = description, .size = g.size(g.px(w), g.px(h)) };
    }
    pub fn custom(name: SceneName, description: []const u8, size: g.Size(g.Pixels), builder: *const fn (Palette, *W, *App) anyerror!W.Views.AnyView) SceneSpec {
        return .{ .name = name, .description = description, .size = size, .build_fn = builder };
    }
    pub fn withFrames(self: SceneSpec, frames: []const Frame) SceneSpec {
        var next = self;
        next.frames = frames;
        return next;
    }
    pub fn withVariants(self: SceneSpec, variants: Variants) SceneSpec {
        var next = self;
        next.variants = variants;
        return next;
    }
    pub fn build(self: SceneSpec, palette: Palette, w: *W, cx: *App) !W.Views.AnyView {
        if (self.style_case) |case| return case.build(palette, cx);
        if (self.build_fn) |builder| return builder(palette, w, cx);
        return @import("cells.zig").SceneView.build(self, palette, w, cx);
    }
};

/// Catalog order is stable and matches the manifest order.
pub fn catalog() []const SceneSpec {
    return &@import("catalog.zig").entries;
}
pub fn atlasFiller(seed: u32) SceneSpec {
    var spec = SceneSpec.init(.atlas_filler, "Sixteen 512 px noise images, different for each seed.", 800, 800);
    spec.seed = seed;
    return spec;
}

test "visual catalog names, variants, frames and unique file stems" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var set: std.StringHashMapUnmanaged(void) = .empty;
    try t.expectEqual(29, catalog().len);
    var frames: usize = 0;
    for (catalog()) |scene| {
        frames += scene.frames.len;
        var iter = scene.variants.iter();
        while (iter.next()) |v| for (scene.frames) |frame| {
            const stem = try v.fileStem(a, scene, frame);
            try t.expect(!(try set.getOrPut(a, stem)).found_existing);
        };
    }
    try t.expectEqual(47, frames);
    try t.expectEqual(174, set.count());
    try t.expect(set.contains("states.focus_visible@1.5x-light"));
    try t.expect(!set.contains("animation_frames.500ms@1x-light"));
    try t.expect(set.contains("text_scripts@1.25x-dark"));
}
