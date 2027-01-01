//! Scene capture CLI. Zig rewrite under Apache-2.0 of
//! crates/gpui_visual_tests/src/bin/render_scenes.rs. Import visual_tests.zig
//! under the module name "visual_tests", with the zgpui native dependencies.
const std = @import("std");
const vt = @import("visual_tests");
const Str = []const u8;
const Allocator = std.mem.Allocator;

fn parseScale(value: Str) !f32 {
    const token = std.mem.trimEnd(u8, value, "x");
    // Rust's str::parse::<f32>() rejects Zig's hex and digit-separator syntax.
    if (std.mem.indexOfAny(u8, token, "xX_") != null) return error.InvalidScale;
    return std.fmt.parseFloat(f32, token) catch return error.InvalidScale;
}

pub const Options = struct {
    out: Str = "target/visual-scenes/" ++ @tagName(@import("builtin").os.tag),
    scenes: std.ArrayList(Str) = .empty,
    scales: std.ArrayList(f32) = .empty,
    backdrops: std.ArrayList(vt.Backdrop) = .empty,
    pub fn deinit(self: *Options, a: Allocator) void {
        self.scenes.deinit(a);
        self.scales.deinit(a);
        self.backdrops.deinit(a);
        self.* = undefined;
    }
    pub fn parse(a: Allocator, args: []const Str) !Options {
        var options = Options{};
        errdefer options.deinit(a);
        var i: usize = 0;
        while (i < args.len) : (i += 2) {
            const arg = args[i];
            const flag = std.meta.stringToEnum(enum { @"--out", @"--scene", @"--scale", @"--backdrop" }, arg) orelse return error.UnknownArgument;
            if (i + 1 == args.len) return error.MissingValue;
            const value = args[i + 1];
            switch (flag) {
                .@"--out" => options.out = value,
                .@"--scene" => try options.scenes.append(a, value),
                .@"--scale" => try options.scales.append(a, try parseScale(value)),
                .@"--backdrop" => try options.backdrops.append(a, std.meta.stringToEnum(vt.Backdrop, value) orelse return error.InvalidBackdrop),
            }
        }
        return options;
    }
    pub fn includesScene(self: Options, scene: vt.SceneSpec) bool {
        for (self.scenes.items) |name| if (std.mem.eql(u8, name, scene.name)) return true;
        return self.scenes.items.len == 0;
    }
    pub fn includesVariant(self: Options, v: vt.Variant) bool {
        return (self.scales.items.len == 0 or std.mem.indexOfScalar(f32, self.scales.items, v.scale) != null) and
            (self.backdrops.items.len == 0 or std.mem.indexOfScalar(vt.Backdrop, self.backdrops.items, v.backdrop) != null);
    }
};

fn run(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    var options = try Options.parse(a, args[1..]);
    defer options.deinit(a);
    var scenes: std.ArrayList(vt.SceneEntry) = .empty;
    for (vt.catalog()) |spec| if (options.includesScene(spec)) try scenes.append(a, try vt.SceneEntry.describe(a, spec));
    if (scenes.items.len == 0) return error.NoMatchingScene;
    const out = try std.Io.Dir.cwd().createDirPathOpen(io, options.out, .{});
    defer out.close(io);
    const renderer = try vt.SceneRenderer.init(init.gpa, io);
    defer renderer.deinit();
    var images: std.ArrayList(vt.ImageEntry) = .empty;
    for (vt.catalog()) |spec| {
        if (!options.includesScene(spec)) continue;
        var variants = spec.variants.iter();
        while (variants.next()) |v| {
            if (!options.includesVariant(v)) continue;
            const results = renderer.render(spec, v) catch |err| {
                std.debug.print("rendering {s} at {d}x on {s}\n", .{ spec.name, v.scale, @tagName(v.backdrop) });
                return err;
            };
            defer vt.freeImages(init.gpa, results);
            for (results) |entry| {
                const file = try std.fmt.allocPrint(a, "{s}.png", .{entry.file_stem});
                try entry.image.save(io, out, file);
                try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(a, "{s}\n", .{file}));
                try images.append(a, .{ .file = file, .scene = spec.name, .frame = entry.frame, .scale = v.scale, .backdrop = @tagName(v.backdrop), .width = entry.image.width, .height = entry.image.height });
            }
        }
    }
    const manifest = vt.Manifest{ .platform = .current(), .commit = init.environ_map.get("GITHUB_SHA"), .runner = vt.Runner.fromEnv(init.environ_map), .scenes = scenes.items, .images = images.items };
    try manifest.write(a, io, out);
}
pub fn main(init: std.process.Init) u8 {
    run(init) catch |err| {
        switch (err) {
            error.MissingCjkFont, error.FixtureDigestMismatch => std.debug.print("error: {s}, expected {s} with SHA-256 {s}\n", .{ @errorName(err), vt.CJK_FONT, vt.CJK_SHA256 }),
            else => std.debug.print("error: {s}\nusage: render_scenes [--out DIR] [--scene NAME]... [--scale FACTOR]... [--backdrop light|dark]...\n", .{@errorName(err)}),
        }
        return 1;
    };
    return 0;
}
test "visual render CLI repeatable filters intersect the catalog" {
    const t = std.testing;
    var opts = try Options.parse(t.allocator, &.{ "--scene", "states", "--scene", "text_sizes", "--scale", "1.25x", "--scale", "1.5", "--backdrop", "light", "--out", "output" });
    defer opts.deinit(t.allocator);
    var frames: usize = 0;
    for (vt.catalog()) |spec| {
        if (!opts.includesScene(spec)) continue;
        var it = spec.variants.iter();
        while (it.next()) |v| {
            if (opts.includesVariant(v)) frames += spec.frames.len;
        }
    }
    try t.expectEqual(6, frames);
    try t.expectEqualStrings("output", opts.out);
    try t.expectEqual(@as(f32, 1.5), try parseScale("15e-1xx"));
    for ([_]Str{ "oops", "1_0", "0x1p0", "0X1.8p0x" }) |value| {
        try t.expectError(error.InvalidScale, Options.parse(t.allocator, &.{ "--scale", value }));
    }
    try t.expectError(error.InvalidBackdrop, Options.parse(t.allocator, &.{ "--backdrop", "bright" }));
    try t.expectError(error.UnknownArgument, Options.parse(t.allocator, &.{"--bad"}));
    try t.expectError(error.MissingValue, Options.parse(t.allocator, &.{"--out"}));
}

test "visual render plan matches all filenames and device extents at GPUI 17109f07a5a7" {
    const t = std.testing;
    var opts = try Options.parse(t.allocator, &.{});
    defer opts.deinit(t.allocator);
    // SHA-256 of the ordered Rust manifest on each of Linux, macOS and Windows.
    // Reproduce with jq -r '.images[] | "\(.file) \(.width)x\(.height)"' manifest.json | sha256sum
    var digest = std.crypto.hash.sha2.Sha256.init(.{});
    var count: usize = 0;
    for (vt.catalog()) |spec| {
        if (!opts.includesScene(spec)) continue;
        var it = spec.variants.iter();
        while (it.next()) |variant| {
            if (!opts.includesVariant(variant)) continue;
            const device = spec.size.toDevicePixels(variant.scale);
            for (spec.frames) |frame| {
                const stem = try variant.fileStem(t.allocator, spec, frame);
                defer t.allocator.free(stem);
                var buf: [160]u8 = undefined;
                digest.update(try std.fmt.bufPrint(&buf, "{s}.png {d}x{d}\n", .{ stem, device.width.toU32(), device.height.toU32() }));
                count += 1;
            }
        }
    }
    var result: [32]u8 = undefined;
    digest.final(&result);
    try t.expectEqual(174, count);
    try t.expectEqualStrings("bbba8962d273bca0cced2a0a60a42e81f4e4a3c7eed3daa201670f9296a2498a", &std.fmt.bytesToHex(result, .lower));
}
