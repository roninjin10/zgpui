//! Zig rewrite under Apache-2.0 of crates/gpui_platform/benches/primitives.rs.
//! Scene inputs stand in for glyphs with the same three synthetic textures
//! as upstream. The window path uses actual font shaping and the sprite atlas.
const std = @import("std");
const driver = @import("driver.zig");
const ctx = @import("../../bench_context.zig");
const app = @import("../../app.zig");
const Window = @import("../../window.zig").Window;
const frame = @import("frame.zig");
const inputs = @import("rectangles.zig");
const g = @import("../../geometry.zig");
const atlas = @import("../../atlas.zig");
const scene = @import("../../scene.zig");
const Scene = scene.Scene;
const seeds = @import("../../seeds.zig");
const reportSceneStats = @import("../../randomized_element_tree.zig").reportSceneStats;
const fill = @import("../../window/paint.zig").fill;
const float = inputs.float;
const px = g.px;
const Rectangles = []const inputs.Rectangle;
const scaled_mask = inputs.mask.scale(1);

fn paintRectangle(w: *Window, r: *const inputs.Rectangle) !void {
    const bounds = r.bounds;
    switch (r.kind) {
        .quad => try w.paintQuad(fill(bounds, r.background)),
        .shadow => try w.paintDropShadows(bounds, .all(px(4)), &.{.{ .color = r.color, .offset = .init(px(0), px(2)), .blur_radius = px(6) }}),
        .underline => try w.paintUnderline(bounds.origin, bounds.size.width, .{ .thickness = px(@min(4, bounds.size.height.value)), .color = r.color, .wavy = false }),
        .path => |path| {
            var shape = path.shape.clone();
            defer shape.deinit();
            try w.paintPath(shape, r.color);
        },
        .text => |bytes| {
            const size = px(std.math.clamp(bounds.size.height.value, 8, 32));
            var line = try w.textSystem().shapeLine(bytes, size, &.{.{
                .len = bytes.len,
                .font = w.textStyle().font(),
                .color = r.color,
            }}, null);
            defer line.deinit();
            try line.paint(bounds.origin, size, .left, null, w);
        },
    }
}

fn glyphTile(index: usize) atlas.AtlasTile {
    return .{
        .texture_id = .{ .index = @intCast(index % 3), .kind = .monochrome },
        .tile_id = .{ .value = @intCast(index) },
        .bounds = .init(.{}, atlas.deviceSize(16, 16)),
    };
}

fn insertPrimitives(s: *Scene, rectangles: Rectangles) !void {
    s.clear();
    for (rectangles, 0..) |*r, i| {
        const bounds = r.bounds.scale(1);
        switch (r.kind) {
            .quad => try s.insertPrimitive(scene.Quad{ .bounds = bounds, .content_mask = scaled_mask, .background = r.background }),
            .shadow => try s.insertPrimitive(scene.Shadow{
                .blur_radius = .init(6),
                .bounds = bounds.dilate(.init(18)),
                .content_mask = scaled_mask,
                .color = r.color,
                .shape_bounds = bounds,
                .shape_corner_radii = .all(.init(4)),
            }),
            .underline => try s.insertPrimitive(scene.Underline{
                .bounds = bounds,
                .content_mask = scaled_mask,
                .color = r.color,
                .thickness = .init(@min(bounds.size.height.value, 4)),
            }),
            .path => |path| try s.insertPrimitive(path.painted),
            .text => |bytes| {
                const size = @min(bounds.size.height.value, 32);
                for (0..bytes.len) |glyph| {
                    var origin = bounds.origin;
                    origin.x.value += size * (float(glyph) * 0.6);
                    try s.insertPrimitive(scene.MonochromeSprite{
                        .tile = glyphTile(i + glyph),
                        .bounds = .init(origin, .init(.init(size * 0.6), .init(size))),
                        .content_mask = scaled_mask,
                        .color = r.color,
                        .transformation = .unit(),
                    });
                }
            },
        }
    }
}

const Ordering = struct {
    rectangles: Rectangles,
    scene_buffer: Scene,

    pub fn call(self: *Ordering) !void {
        try insertPrimitives(&self.scene_buffer, self.rectangles);
        try self.scene_buffer.finish();
        std.mem.doNotOptimizeAway(&self.scene_buffer);
    }
    pub fn sample(self: *Ordering, b: *ctx.Bencher, report: *ctx.BenchReport) !void {
        try report.metrics().iter(b, self);
    }
};

const Finish = struct {
    a: std.mem.Allocator,
    rectangles: Rectangles,

    // Criterion LargeInput uses ceil(iterations / 1000) live inputs per
    // batch. Only finish is timed, never allocation, insertion or destruction.
    pub fn sample(self: Finish, b: *ctx.Bencher, report: *ctx.BenchReport) !void {
        try b.beginSample();
        errdefer b.abortSample();
        const batch_size: usize = @intCast((b.iterations + 999) / 1000);
        const scenes = try self.a.alloc(Scene, batch_size);
        defer self.a.free(scenes);
        var remaining = b.iterations;
        while (remaining != 0) {
            const batch = scenes[0..@min(remaining, scenes.len)];
            var initialized: usize = 0;
            defer for (batch[0..initialized]) |*s| s.deinit();
            for (batch) |*s| {
                s.* = .init(self.a);
                initialized += 1;
                try insertPrimitives(s, self.rectangles);
            }
            try b.start();
            for (batch) |*s| try s.finish();
            try b.finish();
            std.mem.doNotOptimizeAway(batch.ptr);
            remaining -= batch.len;
        }
        try b.finishSample(report.metrics());
    }
};

fn validateEditor(s: *const Scene, count: usize) !void {
    const counts = s.primitiveCounts();
    if (counts.shadows != inputs.overlayCount(count) or counts.underlines != 16 or
        counts.monochrome_sprites + counts.subpixel_sprites <= 100) return error.IncompleteEditorFrame;
    var previous: ?scene.Shadow = null;
    for (s.shadows.items) |shadow| {
        if (previous) |lower| {
            if (!lower.shape_bounds.intersects(shadow.shape_bounds) or lower.order >= shadow.order) return error.OverlayOrder;
        }
        const covered = blk: {
            inline for (.{ s.monochrome_sprites.items, s.subpixel_sprites.items }) |sprites| {
                for (sprites) |sprite| {
                    if (previous) |lower| if (sprite.order < lower.order) continue;
                    if (sprite.order < shadow.order and shadow.shape_bounds.intersects(sprite.bounds)) break :blk true;
                }
            }
            break :blk false;
        };
        if (!covered) return error.OverlayMissingText;
        previous = shadow;
    }
}

const Paint = struct {
    benchmark_name: []const u8 = "paint_rectangles",
    case: inputs.Case,

    fn extent(w: *Window, _: *app.App) f32 {
        const size = w.viewportSize();
        return @min(512, @min(size.width.value, size.height.value) - 64);
    }
    pub fn sample(self: Paint, cx: *ctx.BenchAppContext) !void {
        var win = try cx.addEmptyWindow();
        const a = cx.shared.allocator();
        const rectangles = try inputs.init(a, self.case, try win.update(extent));
        defer inputs.deinit(a, rectangles);
        try frame.paint(&win, &OrderingView{ .rectangles = rectangles, .case = self.case }, false);
    }
    const OrderingView = struct {
        rectangles: Rectangles,
        case: inputs.Case,
        pub fn paint(self: *const OrderingView, w: *Window) !void {
            for (self.rectangles) |*r| try paintRectangle(w, r);
        }
        pub fn validate(self: *const OrderingView, s: *const Scene) !void {
            if (self.case.pattern == .editor) try validateEditor(s, self.case.count);
            var buffer: [80]u8 = undefined;
            var label: [128]u8 = undefined;
            reportSceneStats(s, try std.fmt.bufPrint(&label, "Primitives/paint/{s}", .{try self.case.name(&buffer, false)}));
        }
    };
};

const Stage = enum { paint, scene, finish };
fn runCase(r: *driver.Runner, case: inputs.Case, stage: Stage) !void {
    var buffer: [80]u8 = undefined;
    const name = try case.name(&buffer, stage == .paint);
    if (!try r.selected(name)) return;
    r.b.seed = case.seed;
    if (stage == .paint) return r.app(name, Paint{ .case = case });
    const rectangles = try inputs.init(r.a, case, 512);
    defer inputs.deinit(r.a, rectangles);
    if (stage == .finish) return r.measure(name, 1, Finish{ .a = r.a, .rectangles = rectangles });
    var work = Ordering{ .rectangles = rectangles, .scene_buffer = .init(r.a) };
    defer work.scene_buffer.deinit();
    try r.measure(name, 1, &work);
    reportSceneStats(&work.scene_buffer, try r.fullName(name));
}

fn cases(r: *driver.Runner, stage: Stage) !void {
    const plan = try seeds.Seeds.init(2, &.{}, r.suite.environment);
    for ([_]usize{ 256, 1024, 4096 }) |count| {
        var it = plan;
        while (it.next()) |seed| try runCase(r, .{ .pattern = .random, .count = count, .seed = seed }, stage);
        for (std.enums.values(inputs.Pattern)) |pattern| {
            if (pattern != .random) try runCase(r, .{ .pattern = pattern, .count = count }, stage);
        }
    }
}
pub fn paintRectangles(r: *driver.Runner) !void {
    try cases(r, .paint);
}
pub fn sceneOrdering(r: *driver.Runner) !void {
    try cases(r, .scene);
}
pub fn sceneFinish(r: *driver.Runner) !void {
    try cases(r, .finish);
}

const Lines = struct {
    count: usize,
    buffer: Scene,

    pub fn call(self: *Lines) !void {
        const s = &self.buffer;
        s.clear();
        for (0..self.count) |row| {
            try s.pushLayer();
            for (0..80) |column| {
                var tile = glyphTile(row * 80 + column);
                tile.texture_id.index = 0;
                try s.insertPrimitive(scene.MonochromeSprite{
                    .tile = tile,
                    .bounds = inputs.rect(float(column) * 8, float(row) * 16, 8, 15).scale(1),
                    .content_mask = scaled_mask,
                    .transformation = .unit(),
                });
            }
            try s.popLayer();
        }
        try s.finish();
        std.mem.doNotOptimizeAway(s);
    }
};

const Record = struct {
    count: usize,
    a: std.mem.Allocator,
    pub fn sample(self: Record, b: *ctx.Bencher, report: *ctx.BenchReport) !void {
        var work = Lines{ .count = self.count, .buffer = .init(self.a) };
        defer work.buffer.deinit();
        try work.call();
        try report.metrics().iter(b, &work);
        const sprites = work.buffer.monochrome_sprites.items;
        if (sprites.len != self.count * 80) return error.IncompleteLines;
        for (sprites, 0..) |sprite, i| {
            if (sprite.tile.tile_id.value != i or sprite.order != 1) return error.LineOrder;
        }
    }
};
pub fn textLines(r: *driver.Runner) !void {
    for ([_]usize{ 4, 32, 64 }) |count| {
        var buffer: [24]u8 = undefined;
        const name = try std.fmt.bufPrint(&buffer, "record-{d}", .{count});
        if (!try r.selected(name)) continue;
        try r.measure(name, 1, Record{ .count = count, .a = r.a });
    }
}
