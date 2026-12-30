//! PlatformTextSystem adapter. A supplied native shaper has first refusal.
//! Browser-only applications use document fonts and dynamically added faces.
const std = @import("std");
const A = std.mem.Allocator;
const Str = []const u8;
const f = @import("../font.zig");
const ot = @import("../font/opentype.zig");
const sfnt = @import("sfnt.zig");
const g = @import("../geometry.zig");
const px = g.px;
const l = @import("../line_layout.zig");
const ts = @import("../text_system.zig");
const Host = @import("host.zig").Host;
const GlyphCache = @import("glyph_cache.zig").GlyphCache;
const CanvasGlyph = @import("glyph_cache.zig").CanvasGlyph;
const classify = @import("canvas_fallback.zig");
const canvas = @import("canvas_text.zig");
const runs = @import("run_replacements.zig");
const bit: usize = 1 << (@bitSizeOf(usize) - 1);
const Font = struct { id: f.FontId, desc: f.Font, mono: bool };
const Traits = struct {
    weight: u16 = 400,
    style: f.FontStyle = .normal,
    mono: bool = false,
    fn read(bytes: Str) Traits {
        const dir = ot.Directory.init(bytes, 0) orelse return .{};
        var face = Traits{};
        if (dir.table("head".*)) |head| if (head.len >= 46) {
            const flags = ot.be16(head, 44);
            if (flags & 2 != 0) face.style = .italic;
            if (flags & 1 != 0) face.weight = 700;
        };
        if (dir.table("OS/2".*)) |os| {
            if (os.len >= 6) {
                const weight = ot.be16(os, 4);
                if (weight >= 1 and weight <= 1000) face.weight = weight;
            }
            if (os.len >= 64) {
                const flags = ot.be16(os, 62);
                if (flags & 512 != 0) face.style = .oblique else if (flags & 1 != 0) face.style = .italic;
            }
        }
        if (dir.table("post".*)) |post| if (post.len >= 16) {
            face.mono = ot.be32(post, 12) != 0;
        };
        return face;
    }
};
const FontFile = struct {
    name: []u8,
    data: ts.FontData,
    face: Traits,
    cmap: ?sfnt.Charmap,
    metrics: ?f.FontMetrics,
    info: f.FontFaceInfo,

    /// Browser font fallback is invisible to measureText. For an installed
    /// face we can check its Unicode cmap, including nonspacing marks,
    /// before the browser silently substitutes fonts from the OS.
    fn covers(self: *const FontFile, cluster: Str) bool {
        const cmap = self.cmap orelse return false;
        var it = std.unicode.Utf8View.initUnchecked(cluster).iterator();
        while (it.nextCodepoint()) |cp| switch (cp) {
            // Control and default-ignorable scalars (including joiners,
            // variation selectors and emoji tags) need no separate glyph.
            0...0x1f, 0x7f...0x9f, 0xad, 0x34f, 0x61c, 0x115f...0x1160, 0x17b4...0x17b5 => continue,
            0x180b...0x180f, 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f => continue,
            0x3164, 0xfe00...0xfe0f, 0xfeff, 0xffa0, 0xfff0...0xfff8, 0x1bca0...0x1bca3, 0x1d173...0x1d17a, 0xe0000...0xe0fff => continue,
            else => if (cmap.glyph(cp) == null) return false,
        };
        return true;
    }

    fn score(self: *const FontFile, desc: f.Font) f32 {
        // CSS style resolution precedes the directional weight search.
        const style: f32 = if (self.face.style == desc.style) 0 else if (self.face.style == .normal or desc.style == .normal) 4000 else 2000;
        const request = desc.weight.value;
        const weight: f32 = @floatFromInt(self.face.weight);
        const delta = weight - request;
        if (request < 400) return style + if (delta > 0) 1000 + delta else -delta;
        if (request > 500) return style + if (delta < 0) 1000 - delta else delta;
        return style + if (delta < 0) 100 - delta else if (weight > 500) 1200 + delta else delta;
    }
    fn deinit(self: *FontFile, a: A) void {
        self.info.deinit(a);
        self.data.deinit();
        a.free(self.name);
    }
};
const system_fallback = "IBM Plex Sans";
pub const ClusterFace = struct { font: f.FontId, color: bool, missing: bool = false };

const Key = struct { font: usize, glyph: u32, size: u32 };
const T = WebTextSystem;
pub const WebTextSystem = struct {
    allocator: A,
    host: Host,
    native: ?ts.PlatformTextSystem = null,
    policy: classify.CanvasFontFallback = .emoji,
    glyphs: GlyphCache = .{},
    fonts: std.ArrayList(Font) = .empty,
    files: std.ArrayList(FontFile) = .empty,
    // Older IDs may still be referenced by retained scenes and cached metrics.
    current_fonts: usize = 0,
    cache: std.AutoHashMapUnmanaged(Key, canvas.Metrics) = .empty,
    sink: ?f.MissingGlyphSink = null,

    pub fn platform(self: *T) ts.PlatformTextSystem {
        return .init(self);
    }

    pub fn deinit(self: *T) void {
        const a = self.allocator;
        for (self.fonts.items) |*font| font.desc.deinit(a);
        self.fonts.deinit(a);
        for (self.files.items) |*file| {
            self.host.send(.font_remove, .{ .text = file.name });
            file.deinit(a);
        }
        self.files.deinit(a);
        self.glyphs.deinit(a);
        self.cache.deinit(a);
        self.* = undefined;
    }
    pub fn setMissingGlyphSink(self: *T, sink: ?f.MissingGlyphSink) void {
        self.sink = sink;
    }

    pub fn removeMissingGlyphSink(self: *T, sink: f.MissingGlyphSink) void {
        if (sink.matches(self.sink)) self.sink = null;
    }
    pub fn fontsChanged(self: *T) void {
        self.cache.clearRetainingCapacity();
        if (self.native == null) self.current_fonts = self.fonts.items.len;
    }
    fn match(self: *T, desc: f.Font) ?*FontFile {
        var best: ?*FontFile = null;
        var score: f32 = std.math.inf(f32);
        for (self.files.items) |*file| {
            const family = if (std.mem.eql(u8, desc.family, f.SYSTEM_UI_FONT)) system_fallback else desc.family;
            if (!std.ascii.eqlIgnoreCase(file.name, family)) continue;
            const distance = file.score(desc);
            if (distance <= score) {
                best = file;
                score = distance;
            }
        }
        return best;
    }
    pub fn addFonts(self: *T, files: []const Str) !void {
        if (self.native) |native| {
            try native.addFonts(files);
            self.cache.clearRetainingCapacity();
            return;
        }
        for (files) |bytes| {
            const name = try familyName(self.allocator, bytes);
            errdefer self.allocator.free(name);
            var data = try ts.FontData.init(self.allocator, bytes, 0);
            errdefer data.deinit();
            try self.files.ensureUnusedCapacity(self.allocator, 1);
            const face = Traits.read(bytes);
            const directory = ot.Directory.init(data.data, 0) orelse return error.InvalidFont;
            var info = try f.FontFaceInfo.fromTables(self.allocator, directory, .{ .colr = .layers_and_paint_graphs, .bitmaps = .drawn });
            errdefer info.deinit(self.allocator);
            const file = FontFile{ .name = name, .data = data, .face = face, .cmap = sfnt.Charmap.init(directory), .metrics = sfnt.metrics(directory), .info = info };
            if (self.host.call(.font_add, .{ .text = name, .data = bytes, .x = @floatFromInt(face.weight), .flags = @backingInt(face.style) }) == 0) return error.FontLoadFailed;
            for (self.files.items) |*old| {
                if (old.face.style == face.style and old.face.weight == face.weight and std.mem.eql(u8, old.name, name)) {
                    // genericFontFamily may have handed out the old name.
                    const stable_name = old.name;
                    old.info.deinit(self.allocator);
                    old.data.deinit();
                    old.* = file;
                    old.name = stable_name;
                    self.allocator.free(name);
                    break;
                }
            } else self.files.appendAssumeCapacity(file);
            self.fontsChanged();
        }
    }
    pub fn allFontNames(self: *T, a: A) ![][]const u8 {
        if (self.native) |native| return native.allFontNames(a);
        var families: std.ArrayList(Str) = .empty;
        errdefer {
            for (families.items) |name| a.free(name);
            families.deinit(a);
        }
        for (self.files.items) |file| {
            for (families.items) |name| {
                if (std.mem.eql(u8, name, file.name)) break;
            } else {
                try families.ensureUnusedCapacity(a, 1);
                families.appendAssumeCapacity(try a.dupe(u8, file.name));
            }
        }
        std.mem.sortUnstable(Str, families.items, {}, struct {
            fn less(_: void, left: Str, right: Str) bool {
                return std.mem.lessThan(u8, left, right);
            }
        }.less);
        return families.toOwnedSlice(a);
    }
    pub fn genericFontFamily(self: *T, family: ts.GenericFontFamily) ?Str {
        if (self.native) |native| return native.genericFontFamily(family);
        for (self.files.items) |file| {
            if (family == .monospace and file.face.mono) return file.name;
            if (family == .sans_serif and std.ascii.eqlIgnoreCase(file.name, system_fallback)) return system_fallback;
        }
        return if (family == .sans_serif) "sans-serif" else @tagName(family);
    }
    pub fn fontId(self: *T, desc: f.Font) !f.FontId {
        const id = if (self.native) |native| try native.fontId(desc) else f.FontId.init(self.fonts.items.len);
        if (id.value >= bit) return error.FontIdExhausted;
        for (self.fonts.items[self.current_fonts..]) |font| if (if (self.native != null) font.id.eql(id) else font.desc.eql(desc)) return font.id;
        var resolved = desc;
        const mono = if (self.native) |native| blk: {
            // Do not reject a usable native font if optional Canvas fallback
            // metadata cannot be queried. Use the actual selected face style.
            if (native.fontData(id) catch null) |source| {
                var data = source;
                defer data.deinit();
                if (data.index == 0) if (ot.Directory.init(data.data, 0)) |dir| {
                    const face = Traits.read(data.data);
                    resolved.style = face.style;
                    if (dir.table("fvar".*) == null) resolved.weight = .init(@floatFromInt(face.weight));
                };
            }
            const thin = (native.glyphForChar(id, 'i') catch null) orelse break :blk false;
            const wide = (native.glyphForChar(id, 'm') catch null) orelse break :blk false;
            break :blk (native.advance(id, thin) catch break :blk false).width == (native.advance(id, wide) catch break :blk false).width;
        } else if (self.match(desc)) |file| file.face.mono else std.ascii.findIgnoreCase(desc.family, "mono") != null;
        try self.fonts.ensureUnusedCapacity(self.allocator, 1);
        self.fonts.appendAssumeCapacity(.{ .id = id, .mono = mono, .desc = try resolved.clone(self.allocator) });
        return id;
    }
    fn record(self: *T, id: f.FontId) !*Font {
        const raw = id.value & ~bit;
        if (raw < self.fonts.items.len and self.fonts.items[raw].id.value == raw) return &self.fonts.items[raw];
        for (self.fonts.items) |*item| if (item.id.value == raw) return item;
        return error.InvalidFontId;
    }
    pub fn fontClass(self: *T, id: f.FontId) f.FallbackFontClass {
        const entry = self.record(id) catch return .proportional;
        return if (entry.mono) .monospace else .proportional;
    }
    fn isNative(self: *T, id: f.FontId) bool {
        return self.native != null and id.value & bit == 0;
    }
    fn base(id: f.FontId) f.FontId {
        return .init(id.value & ~bit);
    }
    pub fn prewarmFonts(self: *T, ids: []const f.FontId) !void {
        const native = self.native orelse return;
        for (ids) |id| {
            if (id.value & bit != 0) break;
        } else return native.prewarmFonts(ids);
        const tmp = try self.allocator.alloc(f.FontId, ids.len);
        defer self.allocator.free(tmp);
        for (ids, tmp) |id, *mapped| mapped.* = base(id);
        try native.prewarmFonts(tmp);
    }
    pub fn fontData(self: *T, id: f.FontId) !?ts.FontData {
        if (id.value & bit != 0) return null;
        if (self.native) |native| return native.fontData(id);
        const font = try self.record(id);
        if (self.match(font.desc)) |file| return file.data.clone();
        return null;
    }
    /// Prefer the explicit cascade, then other faces of the same family,
    /// then remaining families in registration order. Exclusion is by face,
    /// independent of feature variants.
    fn findFallback(self: *T, desc: f.Font, character: u21, tail: Str, excluded: []const f.FontId) !?f.FontId {
        const primary = self.match(desc);
        const chain: []const Str = if (desc.fallbacks) |list| list.fallbackList() else &.{};
        var chosen: ?*FontFile = null;
        var rank: usize = std.math.maxInt(usize);
        candidates: for (self.files.items) |*file| {
            if (file == primary) continue;
            const cmap = file.cmap orelse continue;
            if (cmap.glyph(character) == null or !file.covers(tail)) continue;
            for (excluded) |id| {
                const other = self.record(id) catch continue;
                if (self.match(other.desc) == file) continue :candidates;
            }
            const pos = for (chain, 0..) |name, i| {
                if (std.ascii.eqlIgnoreCase(name, file.name)) break i;
            } else if (primary != null and std.ascii.eqlIgnoreCase(primary.?.name, file.name)) chain.len else chain.len + 1;
            if (pos > rank) continue;
            if (pos == rank and (!std.ascii.eqlIgnoreCase(chosen.?.name, file.name) or chosen.?.score(desc) <= file.score(desc))) continue;
            chosen = file;
            rank = pos;
        }
        const file = chosen orelse return null;
        return try self.fontId(.{ .family = file.name, .style = file.face.style, .weight = .init(@floatFromInt(file.face.weight)), .features = desc.features });
    }
    pub fn fallbackFont(self: *T, id: f.FontId, character: u21, excluded: []const f.FontId) !?f.FontId {
        if (self.native) |native| return native.fallbackFont(base(id), character, excluded);
        return self.findFallback((try self.record(id)).desc, character, "", excluded);
    }
    pub fn clusterFace(self: *T, font: f.FontId, cluster: Str, emoji: bool) !ClusterFace {
        var fallback = classify.classifyCanvasFallback(cluster);
        if (fallback) |*choice| choice.emoji_presentation = emoji;
        return self.resolveCluster(font, cluster, fallback);
    }

    pub fn resolveCluster(self: *T, font: f.FontId, cluster: Str, fallback: ?classify.CanvasFallback) !ClusterFace {
        const primary = base(font);
        const desc = (try self.record(primary)).desc;
        const choice = if (fallback) |hint| (if (self.policy.allows(hint.is_emoji)) hint else null) else null;
        const wants_color = if (choice) |hint| hint.emoji_presentation else false;
        // CSS-only families expose no font bytes. Preserve browser selection
        // for them instead of inferring missing glyphs from their width.
        var file = self.match(desc) orelse return .{ .font = primary, .color = wants_color };
        var result = ClusterFace{ .font = primary, .color = false };
        var it = (try std.unicode.Utf8View.init(cluster)).iterator();
        const c = it.nextCodepoint() orelse return result;
        if (!file.covers(cluster)) {
            if (try self.findFallback(desc, c, cluster[it.i..], &.{})) |id| {
                result.font = id;
                file = self.match((try self.record(id)).desc).?;
            } else result.missing = true;
        }
        if (!result.missing) {
            if (file.cmap) |cmap| if (cmap.glyph(c)) |id| {
                result.color = file.info.isColorGlyph(id);
            };
        }
        if (choice != null and (result.missing or (wants_color and !result.color))) {
            // Keep Canvas fallback IDs distinct from the requested face,
            // including in the atlas and in retained layouts.
            return .{ .font = .init(primary.value | bit), .color = wants_color };
        }
        return result;
    }
    pub fn fontMetrics(self: *T, id: f.FontId) !f.FontMetrics {
        if (self.native) |native| return native.fontMetrics(base(id));
        if (self.match((try self.record(id)).desc)) |file| if (file.metrics) |m| return m;
        const glyph = try self.glyphs.getOrInsert(self.allocator, id, "Hg", false);
        const ink = try self.measure(id, glyph, 1000);
        const cap = try self.measure(id, try self.glyphs.getOrInsert(self.allocator, id, "H", false), 1000);
        const lower = try self.measure(id, try self.glyphs.getOrInsert(self.allocator, id, "x", false), 1000);
        return .{ .units_per_em = 1000, .ascent = if (ink.font_ascent > 0) ink.font_ascent else ink.ascent, .descent = if (ink.font_descent > 0) -ink.font_descent else -ink.descent, .line_gap = 0, .underline_position = -100, .underline_thickness = 50, .cap_height = cap.ascent, .x_height = lower.ascent, .bounding_box = .init(.init(ink.left, -ink.descent), .init(ink.right - ink.left, ink.ascent + ink.descent)) };
    }
    fn units(self: *T, id: f.FontId) !f32 {
        if (self.native) |native| return @floatFromInt((try native.fontMetrics(base(id))).units_per_em);
        if (self.match((try self.record(id)).desc)) |file| if (file.metrics) |m| return @floatFromInt(m.units_per_em);
        return 1000;
    }
    pub fn typographicBounds(self: *T, id: f.FontId, glyph: f.GlyphId) !g.Bounds(f32) {
        if (self.isNative(id)) return self.native.?.typographicBounds(id, glyph);
        const ink = try self.measure(id, glyph, try self.units(id));
        return .init(.init(ink.left, -ink.descent), .init(ink.right - ink.left, ink.ascent + ink.descent));
    }
    pub fn advance(self: *T, id: f.FontId, glyph: f.GlyphId) !g.Size(f32) {
        if (self.isNative(id)) return self.native.?.advance(id, glyph);
        return .init((try self.measure(id, glyph, try self.units(id))).advance, 0);
    }
    pub fn glyphForChar(self: *T, id: f.FontId, c: u21) !?f.GlyphId {
        if (self.isNative(id)) return self.native.?.glyphForChar(id, c);
        var bytes: [4]u8 = undefined;
        const text = bytes[0..try std.unicode.utf8Encode(c, &bytes)];
        var color = if (classify.classifyCanvasFallback(text)) |choice| choice.emoji_presentation else false;
        const record_desc = (try self.record(id)).desc;
        if (id.value & bit == 0) if (self.match(record_desc)) |file| if (file.cmap) |cmap| {
            const gid = cmap.glyph(c) orelse return null;
            color = color or file.info.isColorGlyph(gid);
        };
        return try self.glyphs.getOrInsert(self.allocator, id, text, color);
    }
    pub fn css(self: *T, id: f.FontId, size: f32, color: bool) ![]u8 {
        const font = try self.record(id);
        var desc = font.desc;
        var prefer_emoji = color;
        if (self.match(desc)) |file| {
            desc.family = file.name;
            if (id.value & bit == 0 and file.info.color_glyphs.len != 0) prefer_emoji = false;
        }
        const css_font = try canvas.cssFont(self.allocator, desc, font.mono, prefer_emoji, size);
        const features = desc.features.tagValueList();
        if (features.len == 0) return css_font;
        defer self.allocator.free(css_font);
        // Font family controls are escaped by cssFont. A tab separates the
        // valid CSS font shorthand from the optional feature settings list.
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);
        try out.appendSlice(self.allocator, css_font);
        for (features, 0..) |feature, i| {
            const tag = f.FontFeatureTag.init(feature.tag.bytes) orelse return error.InvalidFontFeatureTag;
            try out.print(self.allocator, "{s}\"{s}\" {d}", .{ if (i == 0) "\t" else ", ", &tag.bytes, feature.value });
        }
        return out.toOwnedSlice(self.allocator);
    }
    fn canvasGlyph(self: *T, id: f.FontId, glyph: f.GlyphId) !CanvasGlyph {
        // Canvas has no direct .notdef API. Use the same replacement
        // character as DOM layout, without assigning it a real glyph ID.
        if (glyph.value == 0 and self.native == null) {
            _ = try self.record(id);
            return .{ .font_id = id, .text = @import("context.zig").replacement, .color = false };
        }
        return self.glyphs.glyph(id, glyph) orelse error.InvalidGlyph;
    }
    pub fn measure(self: *T, id: f.FontId, glyph: f.GlyphId, size: f32) anyerror!canvas.Metrics {
        const key = Key{ .font = id.value, .glyph = glyph.value, .size = @bitCast(size) };
        if (self.cache.get(key)) |value| return value;
        const entry = try self.canvasGlyph(id, glyph);
        if (entry.word) |whole| return (try self.measure(id, whole, size)).slice(entry.crop);
        const family = try self.css(id, size, entry.color);
        defer self.allocator.free(family);
        const result = try canvas.measureDirected(self.host, entry.text, family, entry.rtl);
        if (self.cache.count() >= 4096) self.cache.clearRetainingCapacity();
        try self.cache.put(self.allocator, key, result);
        return result;
    }
    pub fn glyphRasterBounds(self: *T, p: f.RenderGlyphParams) !g.Bounds(g.DevicePixels) {
        if (self.isNative(p.font_id)) return self.native.?.glyphRasterBounds(p);
        const entry = try self.canvasGlyph(p.font_id, p.glyph_id);
        return (try self.measure(p.font_id, p.glyph_id, p.font_size.value * p.scale_factor)).croppedBounds(p, entry.crop);
    }
    pub fn rasterizeGlyph(self: *T, a: A, p: f.RenderGlyphParams, bounds: g.Bounds(g.DevicePixels)) !ts.RasterizedGlyph {
        if (self.isNative(p.font_id)) return self.native.?.rasterizeGlyph(a, p, bounds);
        const entry = try self.canvasGlyph(p.font_id, p.glyph_id);
        const family = try self.css(p.font_id, p.font_size.value * p.scale_factor, entry.color);
        defer self.allocator.free(family);
        const shift = if (entry.word) |whole| (try self.measure(p.font_id, whole, p.font_size.value * p.scale_factor)).advance * entry.crop.first() else 0;
        return .{ .size = bounds.size, .data = try canvas.rasterizeDirected(a, self.host, entry.text, family, entry.color, p, bounds, shift, entry.rtl) };
    }
    pub fn recommendedRenderingMode(self: *T, id: f.FontId, size: g.Pixels) f.TextRenderingMode {
        return if (self.isNative(id)) self.native.?.recommendedRenderingMode(id, size) else .grayscale;
    }
    pub fn glyphDilationForColor(self: *T, color: f.Hsla) u8 {
        return if (self.native) |native| native.glyphDilationForColor(color) else 0;
    }

    pub fn layoutLine(self: *T, a: A, text: Str, size: g.Pixels, fonts: []const l.FontRun) !l.LineLayout {
        const native = self.native orelse {
            var line = try @import("context.zig").layout(self, a, text, size, fonts);
            errdefer line.deinit(a);
            try self.reportMissing(a, text, fonts, &line);
            return line;
        };
        var mapped: []const l.FontRun = fonts;
        var owned: []l.FontRun = &.{};
        defer a.free(owned);
        for (fonts) |run| {
            if (run.font_id.value & bit == 0) continue;
            owned = try a.alloc(l.FontRun, fonts.len);
            for (fonts, owned) |src, *target| target.* = .{ .len = src.len, .font_id = base(src.font_id) };
            mapped = owned;
            break;
        }
        var line = try native.layoutLine(a, text, size, mapped);
        errdefer line.deinit(a);
        if (self.policy != .disabled and size.value > 0 and std.math.isFinite(size.value)) {
            var candidates = try runs.collectCandidates(a, text, mapped, &line);
            defer candidates.deinit(a);
            var replacements: std.ArrayList(runs.Replacement) = .empty;
            defer replacements.deinit(a);
            for (candidates.items) |candidate| {
                const span = candidate.glyphs orelse continue;
                if (!self.policy.allows(candidate.is_emoji) or !span.contiguous or (!span.missing and !(candidate.color and !span.native_color))) continue;
                const width = span.end_x.value - span.position.x.value;
                if (width < 0) continue;
                const id = f.FontId.init(candidate.font_id.value | bit);
                const glyph = try self.glyphs.getOrInsert(self.allocator, id, text[candidate.source.start..candidate.source.end], candidate.color);
                const ink = self.measure(id, glyph, size.value) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => continue,
                };
                try replacements.append(a, .{ .glyph_range = span.range, .font_id = id, .glyph = .{ .index = candidate.source.start, .position = span.position, .id = glyph, .is_emoji = candidate.color }, .width_delta = px(ink.advance - width) });
            }
            std.mem.sortUnstable(runs.Replacement, replacements.items, {}, runs.Replacement.less);
            try runs.applyReplacements(a, &line, replacements.items);
        }
        try self.reportMissing(a, text, mapped, &line);
        return line;
    }

    fn reportMissing(self: *T, a: A, text: Str, mapped: []const l.FontRun, line: *const l.LineLayout) !void {
        if (self.sink) |sink| {
            var missing: std.ArrayList(usize) = .empty;
            defer missing.deinit(a);
            for (line.runs.items) |r| if (r.font_id.value & bit == 0) {
                for (r.glyphs.items()) |glyph| if (glyph.id.value == 0) {
                    try missing.append(a, glyph.index);
                };
            };
            if (missing.items.len != 0) sink.report(a, try f.MissingGlyph.forTextIndices(a, text, mapped, missing.items, self));
        }
    }
};

fn familyName(a: A, bytes: Str) ![]u8 {
    const dir = ot.Directory.init(bytes, 0) orelse return error.InvalidFont;
    const names = dir.table("name".*) orelse return error.InvalidFont;
    if (names.len < 6) return error.InvalidFont;
    const entries = ot.records(names, 6, ot.be16(names, 2), 12) orelse return error.InvalidFont;
    const base: usize = ot.be16(names, 4);
    for ([_]u16{ 16, 1 }) |kind| for (0..entries.len / 12) |i| {
        const offset = i * 12;
        if (ot.be16(entries, offset + 6) != kind) continue;
        const start = base + ot.be16(entries, offset + 10);
        const end = start + ot.be16(entries, offset + 8);
        if (end > names.len or end == start) continue;
        const platform = ot.be16(entries, offset);
        if (platform == 0 or platform == 3) {
            const n = end - start;
            if (n % 2 != 0) continue;
            const wide = try a.alloc(u16, n / 2);
            defer a.free(wide);
            for (wide, 0..) |*cp, j| cp.* = std.mem.nativeToLittle(u16, ot.be16(names, start + j * 2));
            return std.unicode.utf16LeToUtf8Alloc(a, wide);
        }
        if (platform == 1 and std.unicode.utf8ValidateSlice(names[start..end])) return a.dupe(u8, names[start..end]);
    };
    return error.InvalidFont;
}

test "web: browser shaping caches measurements, uses byte indices and reports bounded raster sizes" {
    const h = @import("host.zig");
    const Mock = struct {
        fn call(_: ?*anyopaque, op: h.Op, p: h.Packet) f64 {
            switch (op) {
                .measure => {
                    const metrics = canvas.Metrics{ .advance = 8, .left = -1, .right = 7, .ascent = 6, .descent = 2 };
                    @memcpy(p.out, std.mem.asBytes(&metrics));
                },
                .raster => @memset(p.out, 128),
                else => return 0,
            }
            return 1;
        }
    };
    const t = std.testing;
    const a = t.allocator;
    var web = T{ .allocator = a, .host = .{ .invoke = Mock.call } };
    defer web.deinit();
    const system = ts.PlatformTextSystem.init(&web);
    const id = try system.fontId(.{});
    const text = "é👩‍💻!";
    var line = try system.layoutLine(a, text, px(16), &.{.{ .font_id = id, .len = text.len }});
    defer line.deinit(a);
    try t.expectEqual(24, line.width.value);
    const glyphs = line.runs.items[0].glyphs.items();
    try t.expectEqual(3, glyphs.len);
    try t.expectEqual(2, glyphs[1].index);
    try t.expect(glyphs[1].is_emoji);
    const params = f.RenderGlyphParams{ .font_size = px(16), .font_id = id, .glyph_id = glyphs[0].id, .scale_factor = 1 };
    const bounds = try system.glyphRasterBounds(params);
    var image = try system.rasterizeGlyph(a, params, bounds);
    defer image.deinit(a);
    try t.expectEqual(100, image.data.len);
    try t.expectError(error.InvalidRasterSize, system.rasterizeGlyph(a, params, .init(.{}, .init(.init(4096), .init(4096)))));
}

test {
    _ = @import("context_tests.zig");
}
