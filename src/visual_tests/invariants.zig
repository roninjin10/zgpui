//! Readback tests from crates/gpui_visual_tests/tests/invariants.rs.
//! Zig rewrite under Apache-2.0. Failures preserve the original images and diff.
const std = @import("std");
const s = @import("scene.zig");
const render = @import("render.zig");
const fonts = @import("fonts.zig");
const compare = @import("compare.zig");
const Image = @import("png.zig").RgbaImage;
const t = std.testing;
const Str = []const u8;
const variant = s.Variant{ .scale = 1.5, .backdrop = .light };
const base = "target/tmp/visual_invariants";
const translation_tolerance = 2;

pub const Property = enum { repeatability, translation, caching, when_needed, resized, rescaled, rem_size_changed, styles, atlas };
const Check = struct {
    renderer: *render.SceneRenderer,
    io: std.Io,
    root: std.Io.Dir,
    failures: usize = 0,

    fn check(self: *Check, name: Str, label: Str, a: Image, b: Image, tolerance: u8) !void {
        const same = std.meta.eql(a.dimensions(), b.dimensions());
        if (same) {
            for (std.mem.sliceAsBytes(a.pixels), std.mem.sliceAsBytes(b.pixels)) |x, y| {
                if (@max(x, y) - @min(x, y) > tolerance) break;
            } else return;
        }
        var result = try compare.compareImages(self.renderer.a, a, b, tolerance);
        defer result.deinit();
        self.failures += 1;
        const stem = try std.fmt.allocPrint(self.renderer.a, "{s}/{s}.{s}", .{ base, name, label });
        defer self.renderer.a.free(stem);
        switch (result) {
            .different_sizes => |size| std.debug.print("{s} ({s}) size {any} instead of {any}, see {s}.*.png\n", .{ name, label, size.actual, size.expected, stem }),
            .same_size => |diff| std.debug.print("{s} ({s}) {d} pixels differ by up to {d}, see {s}.*.png\n", .{ name, label, diff.differing_pixels, diff.max_channel_difference, stem }),
        }
        try self.root.createDirPath(self.io, base);
        try self.save(stem, "expected", a);
        try self.save(stem, "actual", b);
        if (result == .same_size) try self.save(stem, "difference", result.same_size.image);
    }
    fn save(self: *Check, stem: Str, label: Str, image: Image) !void {
        const path = try std.fmt.allocPrint(self.renderer.a, "{s}.{s}.png", .{ stem, label });
        defer self.renderer.a.free(path);
        try image.save(self.io, self.root, path);
    }
    fn compareFrames(self: *Check, property: Property, scene: s.SceneSpec, scale: f32) !void {
        const renderer = self.renderer;
        const v = s.Variant{ .scale = scale, .backdrop = .light };
        const first = try renderer.render(scene, v);
        defer render.freeImages(renderer.a, first);
        const second = try renderer.renderWith(scene, v, switch (property) {
            .styles => unreachable,
            .repeatability => .{},
            .translation => .{ .offset = @import("cells.zig").point(4, 4) },
            .caching => .{ .caching = .cached },
            .when_needed => .{ .redraw = .when_needed },
            .resized => .{ .redraw = .when_needed, .caching = .cached, .initial_window = .{ .larger = @import("cells.zig").extent(160, 120) } },
            .rescaled => .{ .redraw = .when_needed, .caching = .cached, .initial_window = .{ .at_scale = 2 } },
            .rem_size_changed => .{ .redraw = .when_needed, .caching = .cached, .initial_window = .{ .with_rem_size = @import("../geometry.zig").px(20) } },
            .atlas => unreachable,
        });
        defer render.freeImages(renderer.a, second);
        if (first.len != scene.frames.len or second.len != first.len) return error.FrameCountMismatch;
        for (first, second) |l, r| {
            if (property == .translation) {
                const offset: u32 = @intFromFloat(4 * scale);
                var crop = try r.image.crop(renderer.a, offset, offset, l.image.width, l.image.height);
                defer crop.deinit();
                try self.check(l.file_stem, "translated", l.image, crop, translation_tolerance);
            } else try self.check(l.file_stem, @tagName(property), l.image, r.image, 0);
        }
    }
    fn atlas(self: *Check, scene: s.SceneSpec) !void {
        const renderer = self.renderer;
        const sequence = [_]s.SceneSpec{ scene, s.atlasFiller(0), s.atlasFiller(1), s.atlasFiller(2), scene };
        const images = try renderer.renderInSequence(&sequence, variant);
        defer render.freeImages(renderer.a, images);
        if (images.len != sequence.len) return error.FrameCountMismatch;
        try self.check(scene.name, "after_filling_atlas", images[0], images[4], 0);
    }
};

/// Run one property over the complete catalog, aggregating all pixel mismatches.
pub fn run(renderer: *render.SceneRenderer, io: std.Io, dir: std.Io.Dir, property: Property) !void {
    var check = Check{ .renderer = renderer, .io = io, .root = dir };
    switch (property) {
        .styles => for (@import("style_cases.zig").cases()) |c| {
            const plain = try renderer.render(c.scene(.never), variant);
            defer render.freeImages(renderer.a, plain);
            const applied = try renderer.render(c.scene(.always), variant);
            defer render.freeImages(renderer.a, applied);
            inline for (.{ .uncached, .cached }) |mode| {
                const result = try renderer.renderWith(c.scene(.triggered), variant, .{ .caching = mode, .redraw = .when_needed });
                defer render.freeImages(renderer.a, result);
                for (plain, applied, result, 0..) |off, on, actual, i| {
                    if (std.mem.eql(u8, std.mem.sliceAsBytes(off.image.pixels), std.mem.sliceAsBytes(on.image.pixels))) return error.IneffectiveStyle;
                    var buf: [180]u8 = undefined;
                    const name = try std.fmt.bufPrint(&buf, "{s}.{s}.id-{}.{s}", .{ @tagName(c.trigger), @tagName(c.placement), c.identified, actual.file_stem });
                    try check.check(name, @tagName(mode), if (i == 2) on.image else off.image, actual.image, 0);
                }
            }
        },
        .atlas => for ([_]Str{ "sprites", "text_shaping", "kitchen_sink" }) |name| {
            for (s.catalog()) |scene| {
                if (std.mem.eql(u8, scene.name, name)) {
                    try check.atlas(scene);
                    break;
                }
            } else return error.UnknownScene;
        },
        .translation => for (s.SCALE_FACTORS) |scale| {
            for (s.catalog()) |scene| try check.compareFrames(property, scene, scale);
        },
        else => for (s.catalog()) |scene| try check.compareFrames(property, scene, variant.scale),
    }
    if (check.failures > 0) {
        std.debug.print("{d} images differ\n", .{check.failures});
        return error.VisualMismatch;
    }
}

fn testProperty(property: Property) !void {
    const renderer = (if (property == .styles) render.SceneRenderer.initWithFonts(t.allocator, t.io, &fonts.embedded) else render.SceneRenderer.init(t.allocator, t.io)) catch |err| switch (err) {
        error.MissingCjkFont, error.NoMetalDevice, error.UnsupportedPlatform => {
            std.debug.print(" {s} ", .{@errorName(err)});
            return error.SkipZigTest;
        },
        else => return err,
    };
    defer renderer.deinit();
    try run(renderer, t.io, .cwd(), property);
}
test "visual shader readback triggered styles" {
    try testProperty(.styles);
}
test "visual shader readback repeatability" {
    try testProperty(.repeatability);
}
test "visual shader readback translation" {
    try testProperty(.translation);
}
test "visual shader readback caching" {
    try testProperty(.caching);
}
test "visual shader readback when needed" {
    try testProperty(.when_needed);
}
test "visual shader readback after changing an open window" {
    try testProperty(.resized);
    try testProperty(.rescaled);
    try testProperty(.rem_size_changed);
}
test "visual shader readback atlas pressure" {
    try testProperty(.atlas);
}
test "visual shader readback smoke without optional CJK" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const renderer = try render.SceneRenderer.initWithFonts(t.allocator, t.io, &fonts.embedded);
    defer renderer.deinit();
    const result = renderer.render(s.catalog()[0], variant) catch |err| switch (err) {
        error.NoMetalDevice => return error.SkipZigTest,
        else => return err,
    };
    defer render.freeImages(t.allocator, result);
    const image = result[0].image;
    try t.expectEqual([2]u32{ 1140, 600 }, image.dimensions());
    try t.expectEqual([4]u8{ 255, 255, 255, 255 }, image.pixels[0]);
    var blue: usize = 0;
    for (image.pixels) |p| {
        if (p[2] -| p[0] > 100) blue += 1;
    }
    try t.expect(blue > 1000);
}
