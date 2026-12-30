//! Comparing images and render sets from crates/gpui_visual_tests/src/compare.rs.
//! Zig rewrite under Apache-2.0. Reports own metadata independently of transient pixels.
const std = @import("std");
const m = @import("manifest.zig");
const Image = @import("png.zig").RgbaImage;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Str = []const u8;
const Map = std.json.ArrayHashMap;
const fmt = std.fmt.allocPrint;
const t = std.testing;

pub const ChannelTolerance = u8;
pub const PlatformName = Str;
pub const PixelDifference = struct {
    differing_pixels: u64 = 0,
    total_pixels: u64,
    max_channel_difference: u8 = 0,
    image: Image,
    pub fn share(self: PixelDifference) f64 {
        if (self.total_pixels == 0) return 0;
        return @as(f64, @floatFromInt(self.differing_pixels)) / @as(f64, @floatFromInt(self.total_pixels));
    }
};
pub const Comparison = union(enum) {
    different_sizes: struct { expected: [2]u32, actual: [2]u32 },
    same_size: PixelDifference,
    pub fn deinit(self: *Comparison) void {
        if (self.* == .same_size) self.same_size.image.deinit();
        self.* = undefined;
    }
    pub fn share(self: Comparison) f64 {
        return switch (self) {
            .different_sizes => 1,
            .same_size => |d| d.share(),
        };
    }
};

/// Mark pixels strictly over tolerance in magenta. Dim the rest to one quarter gray.
pub fn compareImages(a: Allocator, expected: Image, actual: Image, tolerance: ChannelTolerance) !Comparison {
    if (!std.meta.eql(expected.dimensions(), actual.dimensions())) return .{ .different_sizes = .{ .expected = expected.dimensions(), .actual = actual.dimensions() } };
    var diff = PixelDifference{ .total_pixels = expected.pixels.len, .image = try Image.init(a, expected.width, expected.height) };
    for (expected.pixels, actual.pixels, diff.image.pixels) |e, v, *p| {
        var delta: u8 = 0;
        for (e, v) |l, r| delta = @max(delta, @max(l, r) - @min(l, r));
        if (delta > tolerance) {
            diff.differing_pixels += 1;
            diff.max_channel_difference = @max(delta, diff.max_channel_difference);
            p.* = .{ 255, 0, 255, 255 };
        } else {
            const gray: u8 = @intCast((@as(u16, e[0]) + e[1] + e[2]) / 12);
            p.* = .{ gray, gray, gray, 255 };
        }
    }
    return .{ .same_size = diff };
}

pub const Thresholds = struct {
    same_platform: ChannelTolerance = 2,
    cross_platform: ChannelTolerance = 32,
    cross_platform_margin: f64 = 0.001,
};
pub const SetSummary = struct { platform: m.Platform, commit: ?Str, runner: ?m.Runner };
pub const Shares = struct { baseline: f64, current: f64 };
pub const PlatformPair = struct { platforms: [2]Str, images: Map(Shares) = .{} };
const Single = struct { platform: Str };
const File = struct { platform: Str, file: Str };
const Pair = [2]Str;

pub const Finding = union(enum) {
    platform_missing: Single,
    platform_added: Single,
    image_changed: struct { platform: Str, file: Str, differing_pixels: u64, max_channel_difference: u8, images: []const Str },
    image_resized: struct { platform: Str, file: Str, baseline: [2]u32, current: [2]u32, images: []const Str },
    image_added: File,
    image_removed: File,
    platforms_diverged: struct { platforms: Pair, file: Str, baseline_share: f64, current_share: f64, images: []const Str },
    platforms_converged: struct { platforms: Pair, file: Str, baseline_share: f64, current_share: f64 },

    pub fn isFailure(self: Finding) bool {
        return switch (self) {
            .platform_missing, .image_changed, .image_resized, .platforms_diverged => true,
            .platform_added, .image_added, .image_removed, .platforms_converged => false,
        };
    }
    pub fn jsonStringify(self: Finding, out: *std.json.Stringify) std.json.Stringify.Error!void {
        try out.beginObject();
        try out.objectField("failure");
        try out.write(self.isFailure());
        try out.objectField("kind");
        try out.write(@tagName(self));
        switch (self) {
            inline else => |payload| inline for (@typeInfo(@TypeOf(payload)).@"struct".field_names) |field| {
                try out.objectField(field);
                try out.write(@field(payload, field));
            },
        }
        try out.endObject();
    }
    fn row(self: Finding, w: *std.Io.Writer) !void {
        switch (self) {
            .platform_missing => |p| try w.print("| {s} |  | no images |\n", .{p.platform}),
            .platform_added => |p| try w.print("| {s} |  | not in the baseline |\n", .{p.platform}),
            .image_added, .image_removed => |p| try w.print("| {s} | {s} | {s} |\n", .{ p.platform, p.file, if (self == .image_added) "new" else "no longer rendered" }),
            .image_changed => |p| try w.print("| {s} | {s} | {d} pixel{s} changed, by up to {d} |\n", .{ p.platform, p.file, p.differing_pixels, plural(p.differing_pixels), p.max_channel_difference }),
            .image_resized => |p| try w.print("| {s} | {s} | {d}×{d} instead of {d}×{d} |\n", .{ p.platform, p.file, p.current[0], p.current[1], p.baseline[0], p.baseline[1] }),
            inline .platforms_diverged, .platforms_converged => |p| try w.print("| {s}, {s} | {s} | differ in {d:.2}% of pixels, {s} from {d:.2}% |\n", .{ p.platforms[0], p.platforms[1], p.file, p.current_share * 100, if (self == .platforms_diverged) "up" else "down", p.baseline_share * 100 }),
        }
    }
};
fn plural(n: u64) Str {
    return if (n == 1) "" else "s";
}

pub const Report = struct {
    storage: std.heap.ArenaAllocator,
    thresholds: Thresholds,
    baseline: Map(SetSummary),
    current: Map(SetSummary),
    findings: []const Finding,
    platform_pairs: []const PlatformPair,

    pub fn deinit(self: *Report) void {
        self.storage.deinit();
        self.* = undefined;
    }
    pub fn failed(self: Report) bool {
        for (self.findings) |f| if (f.isFailure()) return true;
        return false;
    }
    pub fn jsonStringify(self: *const Report, out: *std.json.Stringify) std.json.Stringify.Error!void {
        try out.write(.{ .thresholds = self.thresholds, .baseline = self.baseline, .current = self.current, .findings = self.findings, .platform_pairs = self.platform_pairs });
    }
    fn describe(w: *std.Io.Writer, summary: ?SetSummary) !void {
        const s = summary orelse return w.writeAll("none");
        if (s.commit) |commit| try w.print("`{s}`", .{commit[0..@min(commit.len, 10)]}) else try w.writeAll("unknown commit");
        if (s.runner) |runner| try w.print(", {s} {s}", .{ runner.image_os, runner.image_version });
    }
    fn runnerChanged(l: ?SetSummary, r: ?SetSummary) bool {
        const left = (l orelse return false).runner;
        const right = (r orelse return false).runner;
        if (left == null or right == null) return (left == null) != (right == null);
        return !std.mem.eql(u8, left.?.image_os, right.?.image_os) or !std.mem.eql(u8, left.?.image_version, right.?.image_version);
    }
    /// Caller frees the summary. Each section is truncated independently.
    pub fn toMarkdown(self: *const Report, a: Allocator, footer: Str) ![]u8 {
        var result = std.Io.Writer.Allocating.init(a);
        defer result.deinit();
        const w = &result.writer;
        try w.writeAll("## Visual comparison\n\n");
        var failures: usize = 0;
        for (self.findings) |f| failures += @intFromBool(f.isFailure());
        if (self.baseline.map.count() == 0) {
            try w.writeAll("No baseline was available for comparison.\n\n");
        } else if (failures == 0) {
            try w.writeAll("Nothing differs from the baseline.\n\n");
        } else try w.print("**{d} difference{s} from the baseline.**\n\n", .{ failures, plural(failures) });
        try w.writeAll("| Platform | Baseline | Today |\n|---|---|---|\n");
        var l: []const Str = self.baseline.map.keys();
        var r: []const Str = self.current.map.keys();
        while (l.len != 0 or r.len != 0) {
            const name = if (r.len == 0 or (l.len != 0 and less({}, l[0], r[0]))) l[0] else r[0];
            const left = self.baseline.map.get(name);
            const right = self.current.map.get(name);
            if (left != null) l = l[1..];
            if (right != null) r = r[1..];
            try w.print("| {s} | ", .{name});
            try describe(w, left);
            try w.writeAll(" | ");
            try describe(w, right);
            if (runnerChanged(left, right)) try w.writeAll(" (runner image changed)");
            try w.writeAll(" |\n");
        }
        for ([_]bool{ true, false }) |failure| {
            const n = if (failure) failures else self.findings.len - failures;
            if (n == 0) continue;
            try w.print("\n### {s}\n\n| Platforms | Image | |\n|---|---|---|\n", .{if (failure) "Failures" else "Notices"});
            var seen: usize = 0;
            for (self.findings) |f| {
                if (f.isFailure() != failure) continue;
                try f.row(w);
                seen += 1;
                if (seen == 100) break;
            }
            if (n > seen) try w.print("\n{d} more in `report.json`.\n", .{n - seen});
        }
        if (footer.len > 0) try w.print("\n{s}\n", .{footer});
        return result.toOwnedSlice();
    }
};

fn less(_: void, a: Str, b: Str) bool {
    return std.mem.lessThan(u8, a, b);
}
fn validComponent(s: Str) bool {
    return s.len > 0 and !std.mem.eql(u8, s, ".") and !std.mem.eql(u8, s, "..") and std.mem.indexOfAny(u8, s, "/\\:\x00") == null;
}
const Set = struct {
    directory: Str,
    summary: SetSummary,
    files: std.StringHashMapUnmanaged(void) = .empty,
    sorted: []const Str,
    fn read(self: Set, ctx: *Context, file: Str) !Image {
        const dir = try ctx.root.openDir(ctx.io, self.directory, .{});
        defer dir.close(ctx.io);
        return Image.load(ctx.gpa, ctx.io, dir, file);
    }
};
const Sets = std.StringHashMapUnmanaged(Set);
fn names(a: Allocator, map: anytype) ![]const Str {
    const list = try a.alloc(Str, map.count());
    var it = map.keyIterator();
    for (list) |*name| name.* = it.next().?.*;
    std.mem.sort(Str, list, {}, less);
    return list;
}
const Context = struct {
    a: Allocator,
    gpa: Allocator,
    io: std.Io,
    root: Dir,
    out: Str,
    thresholds: Thresholds,
    exact_images: ?usize = null,
    findings: std.ArrayList(Finding) = .empty,
    fn add(self: *Context, f: Finding) !void {
        try self.findings.append(self.a, f);
    }
    fn sets(self: *Context, path: Str) !Sets {
        var result: Sets = .empty;
        const dir = self.root.openDir(self.io, path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return result,
            else => return err,
        };
        defer dir.close(self.io);
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .directory and entry.kind != .sym_link and entry.kind != .unknown) continue;
            const sub = dir.openDir(self.io, entry.name, .{}) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                else => return err,
            };
            defer sub.close(self.io);
            const stat = sub.statFile(self.io, m.MANIFEST_FILE, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            if (stat.kind != .file) continue;
            const parsed = try m.Manifest.read(self.a, self.io, sub);
            // Nested parsed storage is part of the report arena.
            const data = parsed.value;
            if (self.exact_images) |expected| {
                if (data.images.len != expected) return error.UnexpectedImageCount;
            }
            const os = data.platform.os;
            if (!validComponent(os)) return error.InvalidPlatform;
            if (result.contains(os)) return error.DuplicatePlatform;
            var set = Set{ .directory = try std.fs.path.join(self.a, &.{ path, entry.name }), .summary = .{ .platform = data.platform, .commit = data.commit, .runner = data.runner }, .sorted = undefined };
            for (data.images) |entry_image| {
                if (!validComponent(entry_image.file)) return error.InvalidImageName;
                if (self.exact_images != null and set.files.contains(entry_image.file)) return error.DuplicateImage;
                try set.files.put(self.a, entry_image.file, {});
            }
            set.sorted = try names(self.a, set.files);
            try result.put(self.a, os, set);
        }
        return result;
    }
    const Artifact = struct { Str, Image };
    fn save(self: *Context, sub: Str, file: Str, artifacts: []const Artifact) ![]const Str {
        const stem = if (std.mem.endsWith(u8, file, ".png")) file[0 .. file.len - 4] else file;
        const dir = try self.root.createDirPathOpen(self.io, try std.fs.path.join(self.a, &.{ self.out, sub }), .{});
        defer dir.close(self.io);
        const paths = try self.a.alloc(Str, artifacts.len);
        for (artifacts, paths) |item, *path| {
            const name = try fmt(self.a, "{s}.{s}.png", .{ stem, item[0] });
            try item[1].save(self.io, dir, name);
            path.* = try std.fs.path.join(self.a, &.{ sub, name });
        }
        return paths;
    }
    fn platform(self: *Context, os: Str, b: Set, c: Set) !void {
        for (b.sorted) |file| if (!c.files.contains(file)) try self.add(.{ .image_removed = .{ .platform = os, .file = file } });
        for (c.sorted) |file| if (!b.files.contains(file)) try self.add(.{ .image_added = .{ .platform = os, .file = file } });
        for (b.sorted) |file| {
            if (!c.files.contains(file)) continue;
            var l = try b.read(self, file);
            defer l.deinit();
            var r = try c.read(self, file);
            defer r.deinit();
            var result = try compareImages(self.gpa, l, r, self.thresholds.same_platform);
            defer result.deinit();
            switch (result) {
                .different_sizes => |s| try self.add(.{ .image_resized = .{ .platform = os, .file = file, .baseline = s.expected, .current = s.actual, .images = try self.save(os, file, &.{ .{ "baseline", l }, .{ "current", r } }) } }),
                .same_size => |d| if (d.differing_pixels != 0) try self.add(.{ .image_changed = .{ .platform = os, .file = file, .differing_pixels = d.differing_pixels, .max_channel_difference = d.max_channel_difference, .images = try self.save(os, file, &.{ .{ "baseline", l }, .{ "current", r }, .{ "difference", d.image } }) } }),
            }
        }
    }
    fn pair(self: *Context, os: Pair, b: [2]Set, c: [2]Set) !PlatformPair {
        var result = PlatformPair{ .platforms = os };
        const dir = try fmt(self.a, "{s}-{s}", .{ os[0], os[1] });
        for (c[0].sorted) |file| {
            if (!c[1].files.contains(file) or !b[0].files.contains(file) or !b[1].files.contains(file)) continue;
            var l = try c[0].read(self, file);
            defer l.deinit();
            var r = try c[1].read(self, file);
            defer r.deinit();
            var now = try compareImages(self.gpa, l, r, self.thresholds.cross_platform);
            defer now.deinit();
            var old = blk: {
                var bl = try b[0].read(self, file);
                defer bl.deinit();
                var br = try b[1].read(self, file);
                defer br.deinit();
                break :blk try compareImages(self.gpa, bl, br, self.thresholds.cross_platform);
            };
            defer old.deinit();
            const n = now.share();
            const o = old.share();
            try result.images.map.put(self.a, file, .{ .baseline = o, .current = n });
            if (n > o + self.thresholds.cross_platform_margin) {
                var items: [4]Artifact = undefined;
                items[0] = .{ os[0], l };
                items[1] = .{ os[1], r };
                var len: usize = 2;
                if (now == .same_size) {
                    items[len] = .{ "difference", now.same_size.image };
                    len += 1;
                }
                if (old == .same_size) {
                    items[len] = .{ "baseline-difference", old.same_size.image };
                    len += 1;
                }
                try self.add(.{ .platforms_diverged = .{ .platforms = os, .file = file, .baseline_share = o, .current_share = n, .images = try self.save(dir, file, items[0..len]) } });
            } else if (n < o - self.thresholds.cross_platform_margin) try self.add(.{ .platforms_converged = .{ .platforms = os, .file = file, .baseline_share = o, .current_share = n } });
        }
        return result;
    }
};

/// Compare manifest-bearing subdirectories in lexical platform and file order.
/// Missing roots are empty sets. The CLI additionally requires a current directory.
pub fn compareRenderSets(gpa: Allocator, io: std.Io, root: Dir, baseline: Str, current: Str, out: Str, thresholds: Thresholds) !Report {
    return compareSets(gpa, io, root, baseline, current, out, thresholds, null);
}

/// Check an entire pinned catalog. Inventory errors are fatal even when
/// the caller only wants to collect pixel differences for inspection.
pub fn compareExactRenderSets(gpa: Allocator, io: std.Io, root: Dir, baseline: Str, current: Str, out: Str, count: usize) !Report {
    if (count == 0) return error.EmptyCatalog;
    return compareSets(gpa, io, root, baseline, current, out, .{ .same_platform = 0 }, count);
}

fn compareSets(gpa: Allocator, io: std.Io, root: Dir, baseline: Str, current: Str, out: Str, thresholds: Thresholds, exact_images: ?usize) !Report {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var ctx = Context{ .a = a, .gpa = gpa, .io = io, .root = root, .out = out, .thresholds = thresholds };
    ctx.exact_images = exact_images;
    const b = try ctx.sets(baseline);
    const c = try ctx.sets(current);
    if (exact_images != null) {
        if (b.count() == 0 or c.count() != b.count()) return error.IncompletePlatformSet;
        var sets = b.iterator();
        while (sets.next()) |entry| {
            const actual = c.get(entry.key_ptr.*) orelse return error.IncompletePlatformSet;
            for (entry.value_ptr.sorted) |file| {
                if (!actual.files.contains(file)) return error.IncompleteImageSet;
            }
        }
    }
    var left: Map(SetSummary) = .{};
    var right: Map(SetSummary) = .{};
    for (try names(a, b)) |os| {
        try left.map.put(a, os, b.get(os).?.summary);
        if (!c.contains(os)) try ctx.add(.{ .platform_missing = .{ .platform = os } });
    }
    var common: std.ArrayList(Str) = .empty;
    for (try names(a, c)) |os| {
        try right.map.put(a, os, c.get(os).?.summary);
        if (b.get(os)) |old| {
            try common.append(a, os);
            try ctx.platform(os, old, c.get(os).?);
        } else try ctx.add(.{ .platform_added = .{ .platform = os } });
    }
    var pairs: std.ArrayList(PlatformPair) = .empty;
    for (common.items, 0..) |x, i| {
        for (common.items[i + 1 ..]) |y| try pairs.append(a, try ctx.pair(.{ x, y }, .{ b.get(x).?, b.get(y).? }, .{ c.get(x).?, c.get(y).? }));
    }
    return .{ .storage = arena, .thresholds = thresholds, .baseline = left, .current = right, .findings = ctx.findings.items, .platform_pairs = pairs.items };
}
const Sample = struct { name: Str, black: usize = 0, side: u32 = 100 };
fn writeSet(root: Dir, sub: Str, os: Str, samples: []const Sample) !void {
    const dir = try root.createDirPathOpen(t.io, sub, .{});
    defer dir.close(t.io);
    const entries = try t.allocator.alloc(m.ImageEntry, samples.len);
    defer t.allocator.free(entries);
    for (samples, entries) |s, *entry| {
        var image = try Image.init(t.allocator, s.side, s.side);
        defer image.deinit();
        @memset(image.pixels[0..s.black], .{ 0, 0, 0, 255 });
        @memset(image.pixels[s.black..], .{ 255, 255, 255, 255 });
        try image.save(t.io, dir, s.name);
        entry.* = .{ .file = s.name, .scene = "scene", .frame = "default", .scale = 1, .backdrop = "light", .width = s.side, .height = s.side };
    }
    const manifest = m.Manifest{ .platform = .{ .os = os, .arch = "x86_64", .renderer = "test", .text_system = "test" }, .scenes = &.{}, .images = entries };
    try manifest.write(t.allocator, t.io, dir);
}
fn run(dir: Dir) !Report {
    return compareRenderSets(t.allocator, t.io, dir, "baseline", "current", "out", .{});
}

test "visual exact comparison requires the complete catalog and detects a single channel step" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    const check = struct {
        fn exact(d: Dir, count: usize) !Report {
            return compareExactRenderSets(t.allocator, t.io, d, "baseline", "current", "out", count);
        }
    }.exact;
    try t.expectError(error.EmptyCatalog, check(dir, 0));
    try t.expectError(error.IncompletePlatformSet, check(dir, 1));
    const a = Sample{ .name = "a.png", .side = 1 };
    const b = Sample{ .name = "b.png", .side = 1 };
    try writeSet(dir, "baseline/p", "linux", &.{ a, b });
    try writeSet(dir, "current/p", "linux", &.{a});
    try t.expectError(error.UnexpectedImageCount, check(dir, 2));
    try writeSet(dir, "current/p", "linux", &.{ a, a });
    try t.expectError(error.DuplicateImage, check(dir, 2));
    try writeSet(dir, "current/p", "linux", &.{ a, .{ .name = "other.png" } });
    try t.expectError(error.IncompleteImageSet, check(dir, 2));
    try writeSet(dir, "current/p", "linux", &.{ b, a });
    var identical = try check(dir, 2);
    defer identical.deinit();
    try t.expect(!identical.failed());
    var image = try Image.init(t.allocator, 1, 1);
    defer image.deinit();
    image.pixels[0] = .{ 255, 254, 255, 255 };
    try image.save(t.io, dir, "current/p/a.png");
    var normal = try run(dir);
    defer normal.deinit();
    try t.expect(!normal.failed());
    var exact = try check(dir, 2);
    defer exact.deinit();
    try t.expect(exact.failed());
    try t.expectEqual(1, exact.findings[0].image_changed.max_channel_difference);
}

test "visual compare strict channel tolerance including alpha, grayscale and empty images" {
    var a = try Image.init(t.allocator, 2, 1);
    defer a.deinit();
    var b = try Image.init(t.allocator, 2, 1);
    defer b.deinit();
    @memset(a.pixels, .{ 255, 255, 255, 255 });
    @memset(b.pixels, .{ 253, 255, 255, 255 });
    b.pixels[1][3] = 252;
    var d = try compareImages(t.allocator, a, b, 2);
    defer d.deinit();
    try t.expectEqual(0.5, d.share());
    try t.expectEqual(3, d.same_size.max_channel_difference);
    try t.expectEqualSlices([4]u8, &.{ .{ 63, 63, 63, 255 }, .{ 255, 0, 255, 255 } }, d.same_size.image.pixels);
    var zero = try Image.init(t.allocator, 0, 0);
    defer zero.deinit();
    var empty = try compareImages(t.allocator, zero, zero, 0);
    defer empty.deinit();
    try t.expectEqual(0, empty.share());
}
test "visual compare identical, no baseline, missing and duplicate platform" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const samples = [_]Sample{.{ .name = "a.png", .black = 10 }};
    try writeSet(tmp.dir, "current/one", "linux", &samples);
    var new = try run(tmp.dir);
    defer new.deinit();
    try t.expect(!new.failed() and new.findings[0] == .platform_added);
    try writeSet(tmp.dir, "baseline/one", "linux", &samples);
    var same = try run(tmp.dir);
    defer same.deinit();
    try t.expect(!same.failed() and same.findings.len == 0);
    try writeSet(tmp.dir, "baseline/two", "macos", &samples);
    var missing = try run(tmp.dir);
    defer missing.deinit();
    try t.expect(missing.failed() and missing.findings[0] == .platform_missing);
    try writeSet(tmp.dir, "baseline/three", "macos", &samples);
    try t.expectError(error.DuplicatePlatform, run(tmp.dir));
}
test "visual compare additions and removals are notices, changed and resized images save artifacts" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try writeSet(tmp.dir, "baseline/one", "linux", &.{ .{ .name = "old.png" }, .{ .name = "a.png", .black = 10 }, .{ .name = "b.png" } });
    try writeSet(tmp.dir, "current/one", "linux", &.{ .{ .name = "new.png" }, .{ .name = "b.png", .side = 50 }, .{ .name = "a.png", .black = 12 } });
    var report = try run(tmp.dir);
    defer report.deinit();
    const f = report.findings;
    try t.expect(report.failed() and f.len == 4 and f[0] == .image_removed and f[1] == .image_added);
    try t.expect(!f[0].isFailure() and !f[1].isFailure());
    try t.expectEqual(2, f[2].image_changed.differing_pixels);
    try t.expectEqual(3, f[2].image_changed.images.len);
    const out = try tmp.dir.openDir(t.io, "out", .{});
    defer out.close(t.io);
    for (f[2].image_changed.images) |path| try out.access(t.io, path, .{});
    try t.expectEqual(2, f[3].image_resized.images.len);
    const json = try std.json.Stringify.valueAlloc(t.allocator, report, .{});
    defer t.allocator.free(json);
    try t.expect(std.mem.indexOf(u8, json, "\"failure\":false,\"kind\":\"image_added\"") != null);
    try t.expect(std.mem.indexOf(u8, json, "\"failure\":true,\"kind\":\"image_changed\"") != null);
    const md = try report.toMarkdown(t.allocator, "footer");
    defer t.allocator.free(md);
    try t.expect(std.mem.endsWith(u8, md, "\nfooter\n"));
}
test "visual compare divergence, convergence, stable shares, mismatched dimensions" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const ref = [_]Sample{ .{ .name = "apart.png" }, .{ .name = "together.png" }, .{ .name = "small.png" }, .{ .name = "size.png" } };
    try writeSet(tmp.dir, "baseline/l", "linux", &ref);
    try writeSet(tmp.dir, "current/l", "linux", &ref);
    try writeSet(tmp.dir, "baseline/m", "macos", &.{ .{ .name = "apart.png", .black = 100 }, .{ .name = "together.png", .black = 100 }, .{ .name = "small.png", .black = 100 }, .{ .name = "size.png" } });
    try writeSet(tmp.dir, "current/m", "macos", &.{ .{ .name = "apart.png", .black = 200 }, .{ .name = "together.png", .black = 50 }, .{ .name = "small.png", .black = 105 }, .{ .name = "size.png", .side = 50 } });
    var report = try run(tmp.dir);
    defer report.deinit();
    const pairs = report.platform_pairs;
    try t.expectEqual(1, pairs.len);
    try t.expectEqualStrings("linux", pairs[0].platforms[0]);
    try t.expectEqual(Shares{ .baseline = 0.01, .current = 0.0105 }, pairs[0].images.map.get("small.png").?);
    try t.expectEqual(1, pairs[0].images.map.get("size.png").?.current);
    const findings = report.findings;
    try t.expectEqual(7, findings.len);
    try t.expectEqual(4, findings[4].platforms_diverged.images.len);
    try t.expectEqual(3, findings[5].platforms_diverged.images.len);
    try t.expectEqualStrings("together.png", findings[6].platforms_converged.file);
    try t.expect(!findings[6].isFailure());
}

test "visual randomized RGBA comparisons agree with the channel histogram at all thresholds" {
    var prng = std.Random.DefaultPrng.init(0x4d66df33);
    var x = try Image.init(t.allocator, 27, 13);
    defer x.deinit();
    var y = try Image.init(t.allocator, x.width, x.height);
    defer y.deinit();
    prng.random().bytes(std.mem.sliceAsBytes(x.pixels));
    prng.random().bytes(std.mem.sliceAsBytes(y.pixels));
    var histogram: [256]u64 = @splat(0);
    for (x.pixels, y.pixels) |l, r| {
        var max: u16 = 0;
        for (l, r) |lhs, rhs| max = @max(max, @abs(@as(i16, lhs) - rhs));
        histogram[max] += 1;
    }
    var remaining: u64 = x.pixels.len;
    for (histogram, 0..) |freq, tol| {
        remaining -= freq;
        var d = try compareImages(t.allocator, x, y, @intCast(tol));
        defer d.deinit();
        try t.expectEqual(remaining, d.same_size.differing_pixels);
        var max: usize = 255;
        while (max > tol and histogram[max] == 0) max -= 1;
        try t.expectEqual(if (max > tol) max else 0, d.same_size.max_channel_difference);
    }
}

test "visual manifest components cannot escape artifact directories, unreadable PNGs fail" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]Str{ "", ".", "..", "/a", "dir/b.png", "C:\\file", "..\\test", "a\x00b" }) |name| try t.expect(!validComponent(name));
    try writeSet(tmp.dir, "current/a", "../escape", &.{});
    try t.expectError(error.InvalidPlatform, run(tmp.dir));
    const input = [_]Sample{.{ .name = "one.png", .side = 2 }};
    try writeSet(tmp.dir, "current/a", "linux", &input);
    try writeSet(tmp.dir, "baseline/b", "linux", &input);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "current/a/one.png", .data = "invalid" });
    try t.expectError(error.InvalidPng, run(tmp.dir));
    try tmp.dir.deleteFile(t.io, "current/a/one.png");
    try t.expectError(error.FileNotFound, run(tmp.dir));
}

test "visual Markdown truncates failures and notices separately and identifies runner changes" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var report = try run(tmp.dir);
    defer report.deinit();
    const a = report.storage.allocator();
    const platform = m.Platform.current();
    var summary = SetSummary{ .platform = platform, .commit = "1234567890abcdef", .runner = .{ .image_os = "test", .image_version = "1" } };
    try report.baseline.map.put(a, "linux", summary);
    summary.runner.?.image_version = "2";
    try report.current.map.put(a, "linux", summary);
    const rows = try a.alloc(Finding, 203);
    for (rows[0..101]) |*row| row.* = .{ .platform_missing = .{ .platform = "left" } };
    for (rows[101..]) |*row| row.* = .{ .platform_added = .{ .platform = "right" } };
    report.findings = rows;
    const md = try report.toMarkdown(a, "");
    try t.expect(std.mem.indexOf(u8, md, "| linux | `1234567890`, test 1 | `1234567890`, test 2 (runner image changed) |") != null);
    try t.expectEqual(100, std.mem.count(u8, md, "no images"));
    try t.expectEqual(100, std.mem.count(u8, md, "not in the baseline"));
    try t.expect(std.mem.indexOf(u8, md, "\n1 more in `report.json`.\n") != null);
    try t.expect(std.mem.endsWith(u8, md, "\n2 more in `report.json`.\n"));
}
