//! OpenType features, cascades, variable instances and SFNT export.
//! Apache-2.0 Zig rewrite of crates/gpui_platform_apple/src/open_type.rs
//! and the font-data loader in crates/gpui_platform_apple/src/text_system.rs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const cf = @import("native.zig");
const Ref = cf.Ref;
const f = @import("../font.zig");
const p = @import("../text_system/platform.zig");
const eql = std.mem.eql;
const log = std.log.scoped(.apple_text);

pub const AddedFace = struct {
    family: []const u8,
    descriptor: Ref,
    weight: f64,
    italic: bool,

    pub fn deinit(self: *AddedFace, a: Allocator) void {
        a.free(self.family);
        cf.CFRelease(self.descriptor);
        self.* = undefined;
    }
};

/// Core Text's descriptors keep the copied CFData alive, including every
/// named instance and every collection member. Never register with the OS.
pub fn loadFaces(a: Allocator, faces: *std.ArrayList(AddedFace), bytes: []const u8) !void {
    if (bytes.len == 0) return error.InvalidFontData;
    const data = cf.CFDataCreate(null, bytes.ptr, @intCast(bytes.len)) orelse return error.OutOfMemory;
    defer cf.CFRelease(data);
    const descriptors = cf.CTFontManagerCreateFontDescriptorsFromData(data) orelse return error.InvalidFontData;
    defer cf.CFRelease(descriptors);
    if (cf.count(descriptors) == 0) return error.InvalidFontData;
    try faces.ensureUnusedCapacity(a, cf.count(descriptors));
    for (0..cf.count(descriptors)) |i| {
        const desc = cf.at(descriptors, i);
        const native = cf.CTFontCreateWithFontDescriptor(desc, 16, null) orelse {
            log.warn("Core Text could not open added face {d}", .{i});
            continue;
        };
        defer cf.CFRelease(native);
        const name = cf.CTFontCopyName(native, cf.kCTFontPostScriptNameKey) orelse {
            log.warn("skipping added face {d} without a PostScript name", .{i});
            continue;
        };
        defer cf.CFRelease(name);
        const family = try cf.fontName(a, native, cf.kCTFontFamilyNameKey) orelse {
            log.warn("skipping added face {d} without a family name", .{i});
            continue;
        };
        faces.appendAssumeCapacity(.{
            .descriptor = cf.CFRetain(desc),
            .family = family,
            .weight = normalizedWeight(native),
            .italic = isItalic(native),
        });
    }
}

pub fn isItalic(native: Ref) bool {
    return cf.CTFontGetSymbolicTraits(native) & 1 != 0;
}

pub fn hasNumericTraits(traits: Ref) bool {
    for ([_]Ref{ cf.kCTFontSymbolicTrait, cf.kCTFontWidthTrait, cf.kCTFontWeightTrait, cf.kCTFontSlantTrait }) |key| {
        if (cf.numeric(traits, key) == null) return false;
    }
    return true;
}

fn normalizedWeight(native: Ref) f64 {
    const traits = cf.CTFontCopyTraits(native) orelse return 0;
    defer cf.CFRelease(traits);
    return cf.numeric(traits, cf.kCTFontWeightTrait) orelse 0;
}

const weight_tag: i64 = tag("wght");
pub const WeightAxis = struct {
    min: f64,
    max: f64,
    current: f64,

    pub fn of(native: Ref) !?WeightAxis {
        const axes = cf.CTFontCopyVariationAxes(native) orelse return null;
        defer cf.CFRelease(axes);
        for (0..cf.count(axes)) |i| {
            const axis = cf.at(axes, i);
            if (cf.CFGetTypeID(axis) != cf.CFDictionaryGetTypeID()) continue;
            if ((cf.numeric(axis, cf.kCTFontVariationAxisIdentifierKey) orelse continue) != @as(f64, @floatFromInt(weight_tag))) continue;
            const min = cf.numeric(axis, cf.kCTFontVariationAxisMinimumValueKey) orelse return null;
            const max = cf.numeric(axis, cf.kCTFontVariationAxisMaximumValueKey) orelse return null;
            var current = cf.numeric(axis, cf.kCTFontVariationAxisDefaultValueKey) orelse return null;
            if (!std.math.isFinite(min) or !std.math.isFinite(max) or min > max) return null;
            if (cf.CTFontCopyVariation(native)) |variation| {
                defer cf.CFRelease(variation);
                const key = try cf.number(weight_tag);
                defer cf.CFRelease(key);
                current = cf.numeric(variation, key) orelse current;
            }
            return .{ .min = min, .max = max, .current = current };
        }
        return null;
    }

    pub fn atWeight(self: WeightAxis, weight: f.FontWeight) ?WeightAxis {
        if (!std.math.isFinite(weight.value)) return null;
        var result = self;
        result.current = std.math.clamp(@as(f64, weight.value), self.min, self.max);
        return if (result.current != self.current) result else null;
    }

    pub fn apply(self: WeightAxis, native: Ref) !Ref {
        const key = try cf.number(weight_tag);
        defer cf.CFRelease(key);
        const value = try cf.number(self.current);
        defer cf.CFRelease(value);
        const variation = try cf.dictionary(&.{key}, &.{value});
        defer cf.CFRelease(variation);
        const desc = try cf.descriptor(&.{cf.kCTFontVariationAttribute}, &.{variation});
        defer cf.CFRelease(desc);
        return cf.CTFontCreateCopyWithAttributes(native, 0, null, desc) orelse error.InvalidFont;
    }
};

pub fn configure(a: Allocator, native: Ref, request: f.Font, faces: []const AddedFace) !Ref {
    const settings = try cf.array();
    defer cf.CFRelease(settings);
    for (request.features.tagValueList()) |feature| {
        const name = try cf.string(&feature.tag.bytes);
        defer cf.CFRelease(name);
        const value = try cf.number(@as(i32, @bitCast(feature.value)));
        defer cf.CFRelease(value);
        const entry = try cf.dictionary(&.{ cf.kCTFontOpenTypeFeatureTag, cf.kCTFontOpenTypeFeatureValue }, &.{ name, value });
        defer cf.CFRelease(entry);
        cf.CFArrayAppendValue(settings, entry);
    }
    const families = if (request.fallbacks) |list| list.fallbackList() else &.{};
    const cascade = if (families.len != 0) try fallbackArray(a, native, families, faces) else null;
    defer cf.release(cascade);
    const desc = if (cascade) |list|
        try cf.descriptor(&.{ cf.kCTFontFeatureSettingsAttribute, cf.kCTFontCascadeListAttribute }, &.{ settings, list })
    else
        try cf.descriptor(&.{cf.kCTFontFeatureSettingsAttribute}, &.{settings});
    defer cf.CFRelease(desc);
    return cf.CTFontCreateCopyWithAttributes(native, 0, null, desc) orelse error.InvalidFont;
}

const Preference = struct {
    weight: f64,
    italic: bool,

    fn less(self: Preference, x: *const AddedFace, y: *const AddedFace) bool {
        if (x.italic != y.italic) return x.italic == self.italic;
        return @abs(x.weight - self.weight) < @abs(y.weight - self.weight);
    }
};

fn fallbackArray(a: Allocator, native: Ref, families: []const []const u8, faces: []const AddedFace) !Ref {
    const result = try cf.array();
    errdefer cf.CFRelease(result);
    const preferred = Preference{ .weight = normalizedWeight(native), .italic = isItalic(native) };
    const weight = try cf.number(preferred.weight);
    defer cf.CFRelease(weight);
    const slant = try cf.number(@as(f64, if (preferred.italic) 1 else 0));
    defer cf.CFRelease(slant);
    const traits = try cf.dictionary(&.{ cf.kCTFontWeightTrait, cf.kCTFontSlantTrait }, &.{ weight, slant });
    defer cf.CFRelease(traits);
    var matches: std.ArrayList(*const AddedFace) = .empty;
    defer matches.deinit(a);
    for (families) |family| {
        matches.clearRetainingCapacity();
        for (faces) |*face| {
            if (eql(u8, face.family, family)) try matches.append(a, face);
        }
        if (matches.items.len != 0) {
            // Preserve registration order for equally good matches.
            std.mem.sort(*const AddedFace, matches.items, preferred, Preference.less);
            for (matches.items) |face| cf.CFArrayAppendValue(result, face.descriptor);
        } else {
            const name = try cf.string(family);
            defer cf.CFRelease(name);
            const desc = try cf.descriptor(&.{ cf.kCTFontFamilyNameAttribute, cf.kCTFontTraitsAttribute }, &.{ name, traits });
            defer cf.CFRelease(desc);
            cf.CFArrayAppendValue(result, desc);
        }
    }
    if (defaultCascade(native)) |defaults| {
        defer cf.CFRelease(defaults);
        for (0..cf.count(defaults)) |i| {
            const desc = cf.at(defaults, i);
            const url = cf.CTFontDescriptorCopyAttribute(desc, cf.kCTFontURLAttribute) orelse continue;
            defer cf.CFRelease(url);
            if (cf.CFGetTypeID(url) == cf.CFURLGetTypeID()) cf.CFArrayAppendValue(result, desc);
        }
    }
    return result;
}

fn defaultCascade(native: Ref) ?Ref {
    const languages = cf.CFLocaleCopyPreferredLanguages();
    defer cf.release(languages);
    return cf.CTFontCopyDefaultCascadeListForLanguages(native, languages);
}

fn encode(character: u21, units: *[2]u16) !usize {
    if (!std.unicode.utf8ValidCodepoint(character)) return error.InvalidCodepoint;
    if (character <= 0xffff) {
        units[0] = @intCast(character);
        return 1;
    }
    const offset = character - 0x10000;
    units[0] = @intCast(0xd800 + (offset >> 10));
    units[1] = @intCast(0xdc00 + (offset & 1023));
    return 2;
}

pub fn glyphForChar(native: Ref, character: u21) !?f.GlyphId {
    var units: [2]u16 = undefined;
    const len = try encode(character, &units);
    var glyphs = [2]u16{ 0, 0 };
    _ = cf.CTFontGetGlyphsForCharacters(native, &units, &glyphs, @intCast(len));
    return if (glyphs[0] == 0) null else f.GlyphId.init(glyphs[0]);
}

/// Try Core Text's preferred match, then explicit and language-specific
/// cascades. The candidate predicate excludes previously attempted faces.
pub fn findFallback(native: Ref, character: u21, candidates: anytype) !?f.FontId {
    var units: [2]u16 = undefined;
    const len = try encode(character, &units);
    const string = cf.CFStringCreateWithCharacters(null, &units, @intCast(len)) orelse return error.OutOfMemory;
    defer cf.CFRelease(string);
    if (cf.CTFontCreateForString(native, string, .init(0, len))) |candidate| {
        defer cf.CFRelease(candidate);
        if (try candidates.accept(candidate, character)) |id| return id;
    }
    const size = cf.CTFontGetSize(native);
    if (cf.CTFontCopyFontDescriptor(native)) |desc| {
        defer cf.CFRelease(desc);
        if (cf.CTFontDescriptorCopyAttribute(desc, cf.kCTFontCascadeListAttribute)) |cascade| {
            defer cf.CFRelease(cascade);
            if (cf.CFGetTypeID(cascade) == cf.CFArrayGetTypeID()) {
                if (try searchCascade(cascade, size, character, candidates)) |id| return id;
            }
        }
    }
    const defaults = defaultCascade(native) orelse return null;
    defer cf.CFRelease(defaults);
    return searchCascade(defaults, size, character, candidates);
}

fn searchCascade(cascade: Ref, size: f64, character: u21, candidates: anytype) !?f.FontId {
    for (0..cf.count(cascade)) |i| {
        const desc = cf.at(cascade, i);
        if (cf.CFGetTypeID(desc) != cf.CTFontDescriptorGetTypeID()) continue;
        const candidate = cf.CTFontCreateWithFontDescriptor(desc, size, null) orelse continue;
        defer cf.CFRelease(candidate);
        if (try candidates.accept(candidate, character)) |id| return id;
    }
    return null;
}

fn tag(bytes: *const [4]u8) u32 {
    return std.mem.readInt(u32, bytes, .big);
}

/// Keep table data borrowed by FontFaceInfo alive until parsing completes.
const Tables = struct {
    native: Ref,
    retained: Ref,

    pub fn table(self: Tables, name: [4]u8) ?[]const u8 {
        const data = cf.CTFontCopyTable(self.native, tag(&name), 0) orelse return null;
        defer cf.CFRelease(data);
        cf.CFArrayAppendValue(self.retained, data);
        return cf.dataBytes(data);
    }
};

pub fn faceInfo(a: Allocator, native: Ref) !f.FontFaceInfo {
    const tables = Tables{ .native = native, .retained = try cf.array() };
    defer cf.CFRelease(tables.retained);
    return f.FontFaceInfo.fromTables(a, tables, .{ .colr = .layers_and_paint_graphs, .bitmaps = .drawn });
}

pub const Alphabet = @import("fixed_latin.zig").Alphabet;

// AAT morx v2. Only accept default-on canonical composition ligatures.
// Substituting the shorter Unicode string requires only the chain headers.
// Independent positioning additionally checks every state machine.
fn canonicalLigatures(bytes: []const u8) bool {
    return inspectLigatures(bytes, null);
}

fn inspectLigatures(bytes: []const u8, alphabet: ?*Alphabet) bool {
    const ot = @import("../font/opentype.zig");
    if (bytes.len < 8 or ot.be32(bytes, 0) != 0x00020000) return false;
    var rest = bytes[8..];
    var found = false;
    for (0..ot.be32(bytes, 4)) |_| {
        if (rest.len < 16) return false;
        const length = ot.be32(rest, 4);
        if (length < 16 or length > rest.len) return false;
        const chain = rest[0..length];
        rest = rest[length..];
        const active = ot.be32(chain, 0);
        const features = ot.records(chain, 16, ot.be32(chain, 8), 12) orelse return false;
        var canonical: u32 = 0;
        for (0..features.len / 12) |i| {
            const feature = features[i * 12 ..];
            // kUnicodeDecompositionType, kCanonicalCompositionOnSelector
            const mask = ot.be32(feature, 4);
            if (ot.be16(feature, 0) == 27 and ot.be16(feature, 2) == 0) {
                canonical |= mask;
            } else if (mask & active != 0) return false;
        }
        if (active != canonical) return false;
        var tables = chain[16 + features.len ..];
        for (0..ot.be32(chain, 12)) |_| {
            if (tables.len < 12) return false;
            const size = ot.be32(tables, 0);
            if (size < 12 or size > tables.len) return false;
            const mask = ot.be32(tables, 8);
            if (alphabet) |letters| {
                // Forward horizontal type 2, optionally covering both axes.
                const coverage = ot.be32(tables, 4);
                if (coverage != 2 and coverage != 0x20000002) return false;
                if (!letters.inspect(tables[12..size])) return false;
            }
            if (mask & active != 0) {
                if (mask & ~canonical != 0 or ot.be32(tables, 4) & 0xff != 2) return false;
                found = true;
            }
            tables = tables[size..];
        }
        // Some installed faces reserve zero-filled space after the last
        // declared subtable (16 or 18 bytes in the system Menlo family).
        // Honor the chain extent, without treating slack as an action.
        if (tables.len != 0 and
            (length % 4 != 0 or tables.len > 32 or !std.mem.allEqual(u8, tables, 0))) return false;
    }
    return found and rest.len == 0;
}

/// Restrict precomposition to fixed-pitch faces with no contextual
/// substitution, positioning, tracking, kerning or variation tables.
/// An unfamiliar shaping model keeps the original Unicode input.
pub fn supportsLatinComposition(native: Ref) bool {
    const available = cf.CTFontCopyAvailableTables(native, 0) orelse return false;
    defer cf.CFRelease(available);
    for (0..cf.count(available)) |i| {
        const value: u32 = @truncate(@intFromPtr(cf.CFArrayGetValueAtIndex(available, @intCast(i))));
        switch (value) {
            tag("GSUB"), tag("GPOS"), tag("kern"), tag("kerx"), tag("trak"), tag("mort"), tag("fvar"), tag("Silf") => return false,
            else => {},
        }
    }
    const data = cf.CTFontCopyTable(native, tag("morx"), 0) orelse return false;
    defer cf.CFRelease(data);
    if (!canonicalLigatures(cf.dataBytes(data))) return false;
    // No fallback may be needed for the surrounding printable ASCII.
    var chars: [95]u16 = undefined;
    for (&chars, 0x20..) |*ch, ix| ch.* = @intCast(ix);
    var glyphs: [chars.len]u16 = undefined;
    return cf.CTFontGetGlyphsForCharacters(native, &chars, &glyphs, chars.len);
}

/// Called only on an installed face that passed supportsLatinComposition.
/// Exclude additional position and glyph-property tables before certifying
/// independent placement. Store no data derived from an input string.
pub fn fixedLatin(a: Allocator, native: Ref) !?*Alphabet {
    const available = cf.CTFontCopyAvailableTables(native, 0) orelse return null;
    defer cf.CFRelease(available);
    for (0..cf.count(available)) |i| {
        const value: u32 = @truncate(@intFromPtr(cf.CFArrayGetValueAtIndex(available, @intCast(i))));
        switch (value) {
            tag("BASE"), tag("GDEF"), tag("bsln"), tag("acnt"), tag("opbd"), tag("just"), tag("prop") => return null,
            else => {},
        }
    }
    const data = cf.CTFontCopyTable(native, tag("morx"), 0) orelse return null;
    defer cf.CFRelease(data);
    var letters = Alphabet.init(native) orelse return null;
    if (!inspectLigatures(cf.dataBytes(data), &letters)) return null;
    const result = try a.create(Alphabet);
    result.* = letters;
    return result;
}

test "Apple canonical composition gate rejects malformed and contextual morx chains" {
    const t = std.testing;
    var table: [48]u8 = undefined;
    const words = [_]u32{ 0x00020000, 1, 1, 40, 1, 1, 27 << 16, 1, 0xffffffff, 12, 2, 1 };
    for (words, 0..) |word, i| put32(table[i * 4 ..], word);
    try t.expect(canonicalLigatures(&table));
    var padded: [84]u8 = @splat(0);
    @memcpy(padded[0..table.len], &table);
    for ([_]usize{ 16, 20, 32 }) |slack| {
        put32(padded[12..], @intCast(40 + slack));
        const chain = padded[0 .. 48 + slack];
        try t.expect(canonicalLigatures(chain));
        for (chain[48..]) |*byte| {
            byte.* = 1;
            try t.expect(!canonicalLigatures(chain));
            byte.* = 0;
        }
        try t.expect(!canonicalLigatures(chain[0 .. chain.len - 1]));
    }
    put32(padded[12..], 76);
    try t.expect(!canonicalLigatures(&padded));
    for (0..table.len) |n| try t.expect(!canonicalLigatures(table[0..n]));
    for ([_]usize{ 0, 1, 2, 3, 4, 5, 6, 7, 9, 10, 11 }) |i| {
        put32(table[i * 4 ..], 0xffffffff);
        try t.expect(!canonicalLigatures(&table));
        put32(table[i * 4 ..], words[i]);
    }
    put32(table[40..], 1); // contextual substitutions
    try t.expect(!canonicalLigatures(&table));
}

fn put32(bytes: []u8, value: u32) void {
    std.mem.writeInt(u32, bytes[0..4], value, .big);
}

pub fn checksum(bytes: []const u8) u32 {
    var total: u32 = 0;
    const chunks = std.mem.bytesAsSlice([4]u8, bytes);
    for (chunks) |*word| total +%= std.mem.readInt(u32, word, .big);
    return total;
}

/// Rebuild one face from its Core Text tables, even for TTC members. A DSIG
/// covers the original file and cannot be carried into the new directory.
pub fn serializeFace(a: Allocator, native: Ref) !?p.FontData {
    const available = cf.CTFontCopyAvailableTables(native, 0) orelse return null;
    defer cf.CFRelease(available);
    const tags = try a.alloc(u32, cf.count(available));
    defer a.free(tags);
    var n: usize = 0;
    var cff = false;
    var has_head = false;
    for (0..tags.len) |i| {
        // CTFontCopyAvailableTables stores unboxed integers in pointer slots.
        const value: u32 = @truncate(@intFromPtr(cf.CFArrayGetValueAtIndex(available, @intCast(i))));
        if (value == tag("DSIG")) continue;
        tags[n] = value;
        n += 1;
        if (value == tag("head")) has_head = true;
        if (value == tag("CFF ") or value == tag("CFF2")) cff = true;
    }
    if (!has_head or n >= 4096) return null;
    std.mem.sortUnstable(u32, tags[0..n], {}, std.sort.asc(u32));
    const selector = std.math.log2_int(usize, n);
    const search_range = @as(usize, 16) << selector;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    try bytes.resize(a, 12 + 16 * n);
    put32(bytes.items, if (cff) tag("OTTO") else 0x00010000);
    for ([_]usize{ n, search_range, selector, 16 * n - search_range }, 0..) |value, i| {
        std.mem.writeInt(u16, bytes.items[4 + 2 * i ..][0..2], @intCast(value), .big);
    }
    var adjustment: usize = 0;
    for (tags[0..n], 0..) |value, i| {
        const data = cf.CTFontCopyTable(native, value, 0) orelse return null;
        defer cf.CFRelease(data);
        const table = cf.dataBytes(data);
        const offset = bytes.items.len;
        if (table.len > std.math.maxInt(u32) - offset) return null;
        const end = std.mem.alignForward(usize, offset + table.len, 4);
        if (end > std.math.maxInt(u32)) return null;
        try bytes.resize(a, end);
        @memcpy(bytes.items[offset..][0..table.len], table);
        @memset(bytes.items[offset + table.len ..], 0);
        if (value == tag("head")) {
            if (table.len < 12) return null;
            adjustment = offset + 8;
            put32(bytes.items[adjustment..], 0);
        }
        const record = bytes.items[12 + 16 * i ..][0..16];
        put32(record, value);
        put32(record[4..], checksum(bytes.items[offset..]));
        put32(record[8..], @intCast(offset));
        put32(record[12..], @intCast(table.len));
    }
    put32(bytes.items[adjustment..], 0xb1b0afba -% checksum(bytes.items));
    return try p.FontData.init(a, bytes.items, 0);
}

pub fn hasReadableGlyphs(native: Ref) bool {
    const tables = cf.CTFontCopyAvailableTables(native, 0) orelse return false;
    defer cf.CFRelease(tables);
    for (0..cf.count(tables)) |i| {
        const value: u32 = @truncate(@intFromPtr(cf.CFArrayGetValueAtIndex(tables, @intCast(i))));
        inline for (.{ "glyf", "CFF ", "CFF2", "sbix", "CBDT", "COLR", "SVG " }) |name| {
            if (value == tag(name)) return true;
        }
    }
    return false;
}

extern fn CTFontCopyAttribute(Ref, Ref) ?Ref;
extern fn CFURLGetFileSystemRepresentation(Ref, u8, [*]u8, isize) u8;

// Darwin's struct statfs with 64-bit inode numbers (sys/mount.h).
const StatFs = extern struct {
    block_size: u32,
    io_size: i32,
    counts: [5]u64,
    fsid: [2]i32,
    owner: u32,
    kind: u32,
    flags: u32,
    subtype: u32,
    names: [16 + 1024 * 2]u8,
    extended: u32,
    reserved: [7]u32,
};
extern "c" fn fstatfs(c_int, *StatFs) c_int;
extern "c" fn @"fstatfs$INODE64"(c_int, *StatFs) c_int;

/// Never map mutable files. Truncation could fault a reader after the
/// descriptor closes. The read-only root volume can be shared safely.
pub fn mapSystemFont(a: Allocator, io: std.Io, native: Ref) !?p.FontData {
    const url = CTFontCopyAttribute(native, cf.kCTFontURLAttribute) orelse return null;
    defer cf.CFRelease(url);
    if (cf.CFGetTypeID(url) != cf.CFURLGetTypeID()) return null;
    var path: [1024]u8 = undefined;
    if (CFURLGetFileSystemRepresentation(url, 1, &path, path.len) == 0) return null;
    const file = std.Io.Dir.openFileAbsolute(io, std.mem.sliceTo(&path, 0), .{}) catch return null;
    defer file.close(io);
    var stats: StatFs = undefined;
    const query = if (@import("builtin").cpu.arch == .x86_64) @"fstatfs$INODE64" else fstatfs;
    if (query(file.handle, &stats) != 0 or stats.flags & 0x4001 != 0x4001) return null;
    const stat = file.stat(io) catch return null;
    if (stat.kind != .file or stat.size < 12) return null;
    var map = file.createMemoryMap(io, .{ .len = @intCast(stat.size), .protection = .{ .read = true }, .populate = false }) catch return null;
    var kept = false;
    defer if (!kept) map.destroy(io);
    const index = matchingFace(map.memory, native) orelse return null;
    const result = try p.FontData.fromMapping(a, io, map, index);
    kept = true;
    return result;
}

fn matchingFace(bytes: []const u8, native: Ref) ?u32 {
    const ot = @import("../font/opentype.zig");
    const name = cf.CTFontCopyTable(native, tag("name"), 0) orelse return null;
    defer cf.CFRelease(name);
    const head = cf.CTFontCopyTable(native, tag("head"), 0) orelse return null;
    defer cf.CFRelease(head);
    const count = if (std.mem.startsWith(u8, bytes, "ttcf")) ot.be32(bytes, 8) else 1;
    if (count > bytes.len / 4) return null;
    var result: ?u32 = null;
    for (0..count) |i| {
        const dir = ot.Directory.init(bytes, @intCast(i)) orelse continue;
        if (!std.mem.eql(u8, dir.table("name".*) orelse continue, cf.dataBytes(name))) continue;
        if (!std.mem.eql(u8, dir.table("head".*) orelse continue, cf.dataBytes(head))) continue;
        if (result != null) return null;
        result = @intCast(i);
    }
    return result;
}
