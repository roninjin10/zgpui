//! Zig rewrite under Apache-2.0 of crates/gpui_platform/benches/atlas_upload.rs.
//! The seed holds a texture live across a batch. Removal, seeding, hit
//! population, tile allocation, validation and readback are outside timing.
const std = @import("std");
const driver = @import("driver.zig");
const ctx = @import("../../bench_context.zig");
const atlas = @import("../../atlas.zig");
const scene = @import("../../scene.zig");
const g = @import("../../geometry.zig");
const Metal = @import("../../metal.zig").MetalHeadlessRenderer;
const Kind = atlas.AtlasTextureKind;
const Tile = atlas.AtlasTile;
const Size = atlas.DeviceSize;
const Allocator = std.mem.Allocator;

const Entry = struct {
    key: atlas.AtlasKey,
    bytes: []u8,

    fn init(a: Allocator, kind: Kind, size: Size, index: usize) !Entry {
        const bytes = try a.alloc(u8, kind.byteCount(size));
        errdefer a.free(bytes);
        const key: atlas.AtlasKey = switch (kind) {
            .monochrome => .{ .svg = .{ .path = try std.fmt.allocPrint(a, "atlas-upload-{d}", .{index}), .size = size } },
            .polychrome => .{ .image = .{ .image_id = @fromBackingInt(index) } },
            .subpixel => unreachable,
        };
        var offset: usize = 0;
        for (0..@intCast(size.height.value)) |row| {
            for (0..@intCast(size.width.value)) |column| {
                const value: u8 = @truncate(index *% 73 +% row *% 31 +% column *% 17);
                if (kind == .monochrome) {
                    bytes[offset] = value;
                    offset += 1;
                } else {
                    bytes[offset..][0..4].* = .{ value, value +% 53, value +% 107, 255 };
                    offset += 4;
                }
            }
        }
        return .{ .key = key, .bytes = bytes };
    }
    fn deinit(self: *Entry, a: Allocator) void {
        if (self.key == .svg) a.free(self.key.svg.path);
        a.free(self.bytes);
    }
};

const Builder = struct {
    calls: *usize,
    data: atlas.AtlasData,

    fn build(self: *const Builder) !?atlas.AtlasData {
        self.calls.* += 1;
        std.mem.doNotOptimizeAway(&self.data);
        return self.data;
    }
};

const Fixture = struct {
    a: Allocator,
    cache: atlas.PlatformAtlas,
    dimensions: Size,
    seed: Entry,
    entries: []Entry,

    fn init(a: Allocator, cache: atlas.PlatformAtlas, kind: Kind, dims: Size, count: usize) !Fixture {
        const entries = try a.alloc(Entry, count);
        var initialized: usize = 0;
        errdefer {
            for (entries[0..initialized]) |*entry| entry.deinit(a);
            a.free(entries);
        }
        for (entries, 0..) |*entry, i| {
            entry.* = try .init(a, kind, dims, i);
            initialized += 1;
        }
        return .{ .a = a, .cache = cache, .dimensions = dims, .seed = try .init(a, kind, dims, count), .entries = entries };
    }
    fn deinit(self: *Fixture) void {
        self.seed.deinit(self.a);
        for (self.entries) |*entry| entry.deinit(self.a);
        self.a.free(self.entries);
    }
    fn insert(self: *const Fixture, entry: *const Entry, calls: *usize) !Tile {
        const builder = Builder{ .calls = calls, .data = .{ .size = self.dimensions, .bytes = entry.bytes } };
        std.mem.doNotOptimizeAway(&entry.key);
        return try self.cache.getOrInsertWith(entry.key, .init(&builder, Builder.build)) orelse error.MissingAtlasTile;
    }
    fn prepare(self: *const Fixture, misses: bool) !Batch {
        for (self.entries) |entry| self.cache.remove(entry.key);
        self.cache.remove(self.seed.key);
        var calls: usize = 0;
        const seed = try self.insert(&self.seed, &calls);
        if (calls != 1) return error.SeedAlreadyCached;
        if (!misses) {
            for (self.entries) |*entry| {
                const tile = try self.insert(entry, &calls);
                if (!tile.texture_id.eql(seed.texture_id)) return error.MismatchedTexture;
            }
            if (calls != self.entries.len + 1) return error.WrongBuilderCount;
        }
        return .{ .fixture = self, .texture = seed.texture_id, .misses = misses, .tiles = try self.a.alloc(Tile, self.entries.len) };
    }
    fn validatePixels(self: *const Fixture, renderer: *Metal) !void {
        var batch = try self.prepare(true);
        defer batch.deinit();
        try batch.run();
        try batch.validate();
        for (self.entries, batch.tiles) |entry, tile| {
            var frame = try tileScene(self.a, tile);
            defer frame.deinit();
            var image = try renderer.renderSceneToImage(&frame, self.dimensions);
            defer image.deinit();
            if (!image.size().eql(self.dimensions)) return error.InvalidReadbackSize;
            if (tile.texture_id.kind == .monochrome) {
                if (entry.bytes.len != image.pixels().len) return error.InvalidReadbackSize;
                for (image.pixels(), entry.bytes) |pixel, alpha| {
                    if (!std.mem.eql(u8, &pixel, &.{ alpha, alpha, alpha, 255 })) return error.AtlasPixelMismatch;
                }
            } else if (!std.mem.eql(u8, image.asBytes(), entry.bytes)) return error.AtlasPixelMismatch;
        }
        var hits = try self.prepare(false);
        defer hits.deinit();
        try hits.run();
        try hits.validate();
    }
};

const Batch = struct {
    fixture: *const Fixture,
    texture: atlas.AtlasTextureId,
    misses: bool,
    calls: usize = 0,
    tiles: []Tile,

    fn run(self: *Batch) !void {
        for (self.fixture.entries, self.tiles) |*entry, *tile| tile.* = try self.fixture.insert(entry, &self.calls);
        std.mem.doNotOptimizeAway(self.tiles.ptr);
    }
    fn validate(self: *const Batch) !void {
        if (self.calls != (if (self.misses) self.tiles.len else 0)) return error.WrongBuilderCount;
        for (self.tiles) |tile| {
            if (!self.texture.eql(tile.texture_id)) return error.MismatchedTexture;
            if (!tile.bounds.size.toGeometry().eql(self.fixture.dimensions)) return error.InvalidTileSize;
        }
    }
    fn deinit(self: *Batch) void {
        self.fixture.a.free(self.tiles);
    }
};

fn tileScene(a: Allocator, tile: Tile) !scene.Scene {
    const size = tile.bounds.size;
    const bounds = g.Bounds(g.ScaledPixels).init(.{}, .init(.from(size.width.value), .from(size.height.value)));
    var frame = scene.Scene.init(a);
    errdefer frame.deinit();
    switch (tile.texture_id.kind) {
        .monochrome => try frame.insertPrimitive(scene.MonochromeSprite{ .tile = tile, .bounds = bounds, .content_mask = .{ .bounds = bounds }, .color = .white(), .transformation = .unit() }),
        .polychrome => try frame.insertPrimitive(scene.PolychromeSprite{ .tile = tile, .bounds = bounds, .content_mask = .{ .bounds = bounds } }),
        .subpixel => unreachable,
    }
    try frame.finish();
    return frame;
}

const Work = struct {
    fixture: *const Fixture,
    misses: bool,

    pub fn sample(self: Work, b: *ctx.Bencher, report: *ctx.BenchReport) !void {
        try b.beginSample();
        errdefer b.abortSample();
        for (0..b.iterations) |_| {
            var batch = try self.fixture.prepare(self.misses);
            defer batch.deinit();
            try b.start();
            try batch.run();
            try b.finish();
            try batch.validate();
        }
        // Primary is the batch, secondary metrics normalize per lookup.
        const iterations = b.iterations;
        defer b.iterations = iterations;
        b.iterations *= self.fixture.entries.len;
        try b.finishSample(report.metrics());
    }
};

const SizeCase = struct { width: i32, height: i32, count: usize };
const sizes = [_]SizeCase{
    .{ .width = 1, .height = 1, .count = 128 },
    .{ .width = 3, .height = 2, .count = 128 },
    .{ .width = 16, .height = 16, .count = 128 },
    .{ .width = 256, .height = 256, .count = 8 },
};
const kinds = [_]Kind{ .monochrome, .polychrome };

pub fn cases(r: *driver.Runner) !void {
    const supported = @import("builtin").os.tag == .macos;
    var unavailable = !supported or r.suite.selection.renderer == .cpu;
    var warned = false;
    for (kinds) |kind| {
        for (sizes) |size| {
            var renderer: ?Metal = null;
            defer if (supported) {
                if (renderer) |*device| device.deinit();
            };
            var fixture: ?Fixture = null;
            defer if (fixture) |*f| f.deinit();
            for ([_]bool{ true, false }) |misses| {
                var label: [64]u8 = undefined;
                const name = try std.fmt.bufPrint(&label, "{s}_{s}/{d}x{d}_{d}", .{ if (misses) "miss" else "hit", if (kind == .monochrome) "a8" else "bgra8", size.width, size.height, size.count });
                if (!try r.selected(name)) continue;
                if (supported and !unavailable and renderer == null) {
                    try r.requireRelease();
                    renderer = Metal.init(r.a) catch |err| switch (err) {
                        error.NoMetalDevice => null,
                        else => return err,
                    };
                    unavailable = renderer == null;
                }
                if (!supported or unavailable) {
                    if (r.suite.selection.renderer == .required) return error.MetalUnavailable;
                    if (!warned) std.debug.print("atlas_upload skipped, Metal required\n", .{});
                    warned = true;
                    r.suite.skipped += 1;
                    continue;
                }
                if (fixture == null) {
                    fixture = try Fixture.init(r.a, renderer.?.spriteAtlas(), kind, atlas.deviceSize(size.width, size.height), size.count);
                    try fixture.?.validatePixels(&renderer.?);
                }
                try r.measure(name, size.count, Work{ .fixture = &fixture.?, .misses = misses });
            }
        }
    }
}

test "perfcore atlas dimensions, exact BGRA/A8 readback, texture reuse and hit/miss counts" {
    const t = std.testing;
    const metrics = @import("../../bench_metrics.zig");
    var m = try metrics.BenchMeasurement.init(t.allocator, metrics.WallTime.init(t.io));
    defer m.deinit();
    var b = ctx.Bencher.init(&m, 2);
    var report = ctx.BenchReport.init(t.allocator);
    defer report.deinit();
    for (kinds) |kind| {
        for (sizes) |size| {
            var cache = try atlas.PackedAtlas.init(t.allocator);
            defer cache.deinit();
            const dimensions = atlas.deviceSize(size.width, size.height);
            var fixture = try Fixture.init(t.allocator, cache.platform(), kind, dimensions, size.count);
            defer fixture.deinit();
            const bytes = try t.allocator.alloc(u8, kind.byteCount(dimensions));
            defer t.allocator.free(bytes);
            for ([_]bool{ true, false }) |misses| {
                var batch = try fixture.prepare(misses);
                defer batch.deinit();
                try batch.run();
                try batch.validate();
                for (fixture.entries, batch.tiles) |entry, tile| {
                    try cache.backend.readTile(tile, bytes);
                    try t.expectEqualSlices(u8, entry.bytes, bytes);
                    var frame = try tileScene(t.allocator, tile);
                    defer frame.deinit();
                    try t.expectEqual(1, frame.len());
                }
                try (Work{ .fixture = &fixture, .misses = misses }).sample(&b, &report);
                try t.expectEqual(2, b.iterations);
                try t.expect(b.total > 0);
            }
        }
    }
}

test "perfcore atlas fixture rolls back each partial allocation" {
    const Failure = struct {
        fn exercise(a: Allocator) !void {
            var cache = try atlas.PackedAtlas.init(a);
            defer cache.deinit();
            var fixture = try Fixture.init(a, cache.platform(), .monochrome, atlas.deviceSize(3, 2), 3);
            defer fixture.deinit();
            var batch = try fixture.prepare(false);
            defer batch.deinit();
            try batch.run();
            try batch.validate();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Failure.exercise, .{});
}
