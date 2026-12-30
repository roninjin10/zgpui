//! Native text trace for tools/shaping. Only use the public consumer module.
//! Each JSON line is one complete layout in visual order, with UTF-8 indices.
const std = @import("std");
const ui = @import("zgpui");
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Platform = ui.PlatformTextSystem;

const Span = struct {
    text: Str,
    family: Str = "IBM Plex Sans",
    weight: f32 = 400,
    italic: bool = false,
    disable_calt: bool = false,
    prefix: []const Str = &.{},
};
const Case = struct { name: Str, size: f32, runs: []const Span };
const Corpus = struct { files: []const Str, fallbacks: []const Str, cases: []const Case };

// FontId is local to a backend instance. Identify the actual selected font
// by its exposed bytes and collection index, once per backend handle.
const Face = struct { index: u32, bytes: usize, fnv1a: u64 };
const Faces = struct {
    entries: std.AutoHashMapUnmanaged(usize, Face) = .empty,

    fn get(self: *Faces, a: Allocator, platform: Platform, id: ui.FontId) !Face {
        if (self.entries.get(id.value)) |face| return face;
        var file = try platform.fontData(id) orelse return error.NoFontData;
        defer file.deinit();
        const face = Face{ .index = file.index, .bytes = file.data.len, .fnv1a = std.hash.Fnv1a_64.hash(file.data) };
        try self.entries.put(a, id.value, face);
        return face;
    }
};

const Metrics = struct {
    units_per_em: u32,
    ascent: f32,
    descent: f32,
    line_gap: f32,
    underline_position: f32,
    underline_thickness: f32,
    cap_height: f32,
    x_height: f32,
    bounds: [4]f32,

    fn from(m: ui.FontMetrics) Metrics {
        const b = m.bounding_box;
        return .{
            .units_per_em = m.units_per_em,
            .ascent = m.ascent,
            .descent = m.descent,
            .line_gap = m.line_gap,
            .underline_position = m.underline_position,
            .underline_thickness = m.underline_thickness,
            .cap_height = m.cap_height,
            .x_height = m.x_height,
            .bounds = .{ b.origin.x, b.origin.y, b.size.width, b.size.height },
        };
    }
};
const Glyph = struct { id: u32, index: usize, x: f32, y: f32, emoji: bool, advance: ?[2]f32 };
const Run = struct { face: Face, metrics: Metrics, glyphs: []const Glyph };
const Hit = struct {
    x: f32,
    exact: ?usize,
    closest: usize,

    fn at(line: *const ui.LineLayout, x: ui.Pixels) Hit {
        return .{ .x = x.value, .exact = line.indexForX(x), .closest = line.closestIndexForX(x) };
    }
};
const Caret = struct { index: usize, face: ?Face, hit: Hit };

fn advance(platform: Platform, id: ui.FontId, glyph_id: ui.GlyphId) !?[2]f32 {
    const v = platform.advance(id, glyph_id) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    return .{ v.width, v.height };
}

fn record(a: Allocator, io: std.Io, platform: Platform, faces: *Faces, fallbacks: []const Str, sample: Case) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const inputs = try tmp.alloc(ui.FontRun, sample.runs.len);
    const requested = try tmp.alloc(Face, sample.runs.len);
    var text: std.ArrayList(u8) = .empty;
    for (sample.runs, inputs, requested) |span, *input, *face| {
        try text.appendSlice(tmp, span.text);
        const families = try std.mem.concat(tmp, Str, &.{ span.prefix, fallbacks });
        input.* = .{ .len = span.text.len, .font_id = try platform.fontId(.{
            .family = span.family,
            .weight = .init(span.weight),
            .style = if (span.italic) .italic else .normal,
            .features = if (span.disable_calt) .disableLigatures() else .{},
            .fallbacks = if (families.len == 0) null else .fromFonts(families),
        }) };
        face.* = try faces.get(a, platform, input.font_id);
    }
    var line = try platform.layoutLine(a, text.items, ui.px(sample.size), inputs);
    defer line.deinit(a);
    const runs = try tmp.alloc(Run, line.runs.items.len);
    for (line.runs.items, runs) |*src, *out| {
        const glyphs = try tmp.alloc(Glyph, src.glyphs.items().len);
        for (src.glyphs.items(), glyphs) |glyph, *dst| {
            dst.* = .{
                .id = glyph.id.value,
                .index = glyph.index,
                .x = glyph.position.x.value,
                .y = glyph.position.y.value,
                .emoji = glyph.is_emoji,
                .advance = try advance(platform, src.font_id, glyph.id),
            };
        }
        out.* = .{
            .face = try faces.get(a, platform, src.font_id),
            .metrics = .from(try platform.fontMetrics(src.font_id)),
            .glyphs = glyphs,
        };
    }

    var carets: std.ArrayList(Caret) = .empty;
    var index: usize = 0;
    while (true) {
        const face = if (line.fontIdForIndex(index)) |id| try faces.get(a, platform, id) else null;
        try carets.append(tmp, .{ .index = index, .face = face, .hit = .at(&line, line.xForIndex(index)) });
        if (index == text.items.len) break;
        index += try std.unicode.utf8ByteSequenceLength(text.items[index]);
    }
    // Independent of layout width. Include a negative x and positions
    // beyond the end, even for a long or zero-width line.
    var hits: [132]Hit = undefined;
    for (hits[0..130], 0..) |*hit, i|
        hit.* = .at(&line, ui.px((@as(f32, @floatFromInt(i)) - 1) * 3.25));
    hits[130] = .at(&line, line.width);
    hits[131] = .at(&line, ui.px(4096));
    const json = try std.json.Stringify.valueAlloc(tmp, .{
        .name = sample.name,
        .text = text.items,
        .requested = requested,
        .len = line.len,
        .size = line.font_size.value,
        .width = line.width.value,
        .ascent = line.ascent.value,
        .descent = line.descent.value,
        .runs = runs,
        .carets = carets.items,
        .hits = hits,
    }, .{});
    const stdout = std.Io.File.stdout();
    try stdout.writeStreamingAll(io, json);
    try stdout.writeStreamingAll(io, "\n");
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const a = std.heap.smp_allocator;
    const cwd = std.Io.Dir.cwd();
    const bytes = try cwd.readFileAlloc(io, "tools/shaping/corpus.json", arena, .limited(1024 * 1024));
    const corpus = try std.json.parseFromSliceLeaky(Corpus, arena, bytes, .{});
    const files = try arena.alloc(Str, corpus.files.len);
    for (corpus.files, files) |path, *file| {
        const full = try std.fs.path.join(arena, &.{ "src/visual_tests/fonts", path });
        file.* = try cwd.readFileAlloc(io, full, arena, .limited(32 * 1024 * 1024));
    }
    // Match gpui_platform::current_text_system, including the Linux system
    // font registry. Native selection and fallback stay in PlatformTextSystem.
    var backend = switch (@import("builtin").os.tag) {
        .macos => ui.apple_text.Backend.init(a, io),
        .windows => try ui.windows_text.Backend.init(a, io),
        .linux => try ui.linux_text.Backend.init(a, io, "IBM Plex Sans"),
        else => return error.UnsupportedPlatform,
    };
    defer backend.deinit();
    const platform = backend.platform();
    try platform.addFonts(files);
    var faces: Faces = .{};
    defer faces.entries.deinit(a);
    const native_cases: []const Case = if (@import("builtin").os.tag == .macos) blk: {
        const native = try cwd.readFileAlloc(io, "tools/shaping/macos.json", arena, .limited(1024 * 1024));
        break :blk try std.json.parseFromSliceLeaky([]const Case, arena, native, .{});
    } else &.{};
    for ([_][]const Case{ corpus.cases, native_cases }, [_][]const Str{ corpus.fallbacks, &.{} }) |cases, fallbacks| {
        for (cases) |sample|
            record(a, io, platform, &faces, fallbacks, sample) catch |err| {
                std.debug.print("shaping case {s} failed\n", .{sample.name});
                return err;
            };
    }
}
