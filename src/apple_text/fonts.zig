//! Font selection and immutable face storage for the Apache-2.0 Zig
//! rewrite of crates/gpui_platform_apple/src/text_system.rs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const cf = @import("native.zig");
const Ref = cf.Ref;
const ot = @import("open_type.zig");
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const FontId = f.FontId;
const eql = std.mem.eql;
const log = std.log.scoped(.apple_text);
const ui_family = ".AppleSystemUIFont";
pub const last_resort = "LastResort";

/// The complete descriptor selects a face, while all weights and styles of
/// one (family, features, fallbacks) share a contiguous set of candidates.
fn DescriptorMap(comptime V: type) type {
    return std.HashMapUnmanaged(f.Font, V, f.Font.Context, 80);
}
const Family = struct { first: usize, count: usize };
const Variation = struct { source: FontId, coordinate: u64 };

const Properties = struct {
    weight: f64 = 400,
    width: f64 = 0,
    style: f.FontStyle = .normal,

    fn read(native: Ref) ?Properties {
        const traits = cf.CTFontCopyTraits(native) orelse return null;
        defer cf.CFRelease(traits);
        if (!ot.hasNumericTraits(traits)) return null;
        const slant = cf.numeric(traits, cf.kCTFontSlantTrait).?;
        return .{
            .weight = cssWeight(cf.numeric(traits, cf.kCTFontWeightTrait).?),
            .width = cf.numeric(traits, cf.kCTFontWidthTrait).?,
            .style = if (ot.isItalic(native)) .italic else if (slant != 0) .oblique else .normal,
        };
    }

    // Interpolate Apple's normalized trait on the CSS weight scale. Core
    // Text's named weights are not equally spaced around regular.
    fn cssWeight(value: f64) f64 {
        // Core Text stores these coordinates as single-precision values.
        // Comparing a widened 0.23f to 0.23 would put Medium above 500
        // and select Regular at the discontinuity in CSS weight matching.
        const trait: f32 = @floatCast(value);
        const anchors = [_]f32{ -0.8, -0.6, -0.4, 0, 0.23, 0.3, 0.4, 0.56, 0.62 };
        if (trait <= anchors[0]) return 100;
        for (anchors[1..], 1..) |upper, i| {
            if (trait <= upper) {
                const fraction = (trait - anchors[i - 1]) / (upper - anchors[i - 1]);
                return 100 * (@as(f32, @floatFromInt(i)) + fraction);
            }
        }
        return 900;
    }

    fn styleRank(self: Properties, target: f.FontStyle) u8 {
        if (self.style == target) return 0;
        return switch (target) {
            .normal, .italic => if (self.style == .oblique) 1 else 2,
            .oblique => if (self.style == .italic) 1 else 2,
        };
    }

    fn weightRank(self: Properties, target: f64) u8 {
        if (target < 400) return @intFromBool(self.weight > target);
        if (target > 500) return @intFromBool(self.weight < target);
        if (self.weight >= target and self.weight <= 500) return 0;
        return if (self.weight < target) 1 else 2;
    }

    /// CSS matching filters on stretch, then style, then weight. For normal
    /// stretch, narrower faces precede expanded faces. Ties keep source order.
    fn better(x: Properties, y: Properties, request: f.Font) bool {
        if (x.width != y.width) {
            if ((x.width > 0) != (y.width > 0)) return x.width <= 0;
            return @abs(x.width) < @abs(y.width);
        }
        const xs = x.styleRank(request.style);
        const ys = y.styleRank(request.style);
        if (xs != ys) return xs < ys;
        const target: f64 = if (std.math.isFinite(request.weight.value)) request.weight.value else 400;
        const xw = x.weightRank(target);
        const yw = y.weightRank(target);
        if (xw != yw) return xw < yw;
        return @abs(x.weight - target) < @abs(y.weight - target);
    }
};

pub const Loaded = struct {
    native: Ref,
    name: []const u8,
    info: f.FontFaceInfo,
    properties: Properties,
    axis: ?ot.WeightAxis,
    metrics: f.FontMetrics,

    fn init(a: Allocator, native: Ref, name: []const u8, properties: Properties, axis: ?ot.WeightAxis) !Loaded {
        const owned = try a.dupe(u8, name);
        errdefer a.free(owned);
        const metrics = try readMetrics(native);
        return .{
            .info = try ot.faceInfo(a, native),
            .native = cf.CFRetain(native),
            .name = owned,
            .properties = properties,
            .axis = axis,
            .metrics = metrics,
        };
    }

    fn deinit(self: *Loaded, a: Allocator) void {
        cf.CFRelease(self.native);
        a.free(self.name);
        self.info.deinit(a);
    }
};

pub const State = struct {
    allocator: Allocator,
    added: std.ArrayList(ot.AddedFace) = .empty,
    fonts: std.ArrayList(Loaded) = .empty,
    selections: DescriptorMap(FontId) = .empty,
    families: DescriptorMap(Family) = .empty,
    // Keys borrow strings owned by fonts, which outlive all maps.
    names: std.StringHashMapUnmanaged(FontId) = .empty,
    variations: std.AutoHashMapUnmanaged(Variation, FontId) = .empty,

    pub fn deinit(self: *State) void {
        const a = self.allocator;
        self.names.deinit(a);
        self.variations.deinit(a);
        inline for (.{ &self.selections, &self.families }) |map| {
            var keys = map.keyIterator();
            while (keys.next()) |key| key.deinit(a);
            map.deinit(a);
        }
        for (self.fonts.items) |*loaded| loaded.deinit(a);
        self.fonts.deinit(a);
        for (self.added.items) |*face| face.deinit(a);
        self.added.deinit(a);
        self.* = undefined;
    }

    pub fn get(self: *const State, id: FontId) !*const Loaded {
        if (id.value >= self.fonts.items.len) return error.InvalidFontId;
        return &self.fonts.items[id.value];
    }

    pub fn fontClass(self: *const State, id: FontId) f.FallbackFontClass {
        return self.fonts.items[id.value].info.fallbackClass();
    }

    fn affected(key: f.Font, added: []const ot.AddedFace) bool {
        const name = f.fontNameWithFallbacks(key.family, ui_family);
        for (added) |face| {
            if (eql(u8, face.family, name)) return true;
            if (key.fallbacks) |list| {
                for (list.fallbackList()) |family| if (eql(u8, face.family, family)) return true;
            }
        }
        return false;
    }

    /// Publish a whole batch or none. Retire affected lookups without ever
    /// reassigning IDs held by shaped lines, raster caches or exported files.
    pub fn addFonts(self: *State, files: []const []const u8) !void {
        const a = self.allocator;
        const start = self.added.items.len;
        errdefer {
            for (self.added.items[start..]) |*face| face.deinit(a);
            self.added.shrinkRetainingCapacity(start);
        }
        for (files) |bytes| try ot.loadFaces(a, &self.added, bytes);
        if (start == self.added.items.len) return;
        inline for (.{ &self.selections, &self.families }) |map| {
            var keys = map.keyIterator();
            while (keys.next()) |key| {
                if (affected(key.*, self.added.items[start..])) {
                    var old = key.*;
                    map.removeByPtr(key);
                    old.deinit(a);
                }
            }
        }
    }

    pub fn allFontNames(self: *const State, a: Allocator) ![][]const u8 {
        var result: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (result.items) |name| a.free(name);
            result.deinit(a);
        }
        const collection = cf.CTFontCollectionCreateFromAvailableFonts(null) orelse return error.OutOfMemory;
        defer cf.CFRelease(collection);
        if (cf.CTFontCollectionCreateMatchingFontDescriptors(collection)) |descs| {
            defer cf.CFRelease(descs);
            try result.ensureUnusedCapacity(a, cf.count(descs));
            for (0..cf.count(descs)) |i| {
                const attr = cf.CTFontDescriptorCopyAttribute(cf.at(descs, i), cf.kCTFontFamilyNameAttribute) orelse continue;
                defer cf.CFRelease(attr);
                if (try cf.copyString(a, attr)) |name| result.appendAssumeCapacity(name);
            }
        }
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(a);
        try result.ensureUnusedCapacity(a, self.added.items.len);
        for (self.added.items) |face| {
            if (!(try seen.getOrPut(a, face.family)).found_existing)
                result.appendAssumeCapacity(try a.dupe(u8, face.family));
        }
        return result.toOwnedSlice(a);
    }

    pub fn select(self: *State, request: f.Font) !FontId {
        if (self.selections.get(request)) |id| return id;
        var key = request;
        key.weight = .NORMAL;
        key.style = .normal;
        const family = self.families.get(key) orelse try self.loadFamily(key);
        const candidates = self.fonts.items[family.first..][0..family.count];
        var best: usize = 0;
        for (candidates[1..], 1..) |candidate, i| {
            if (candidate.properties.better(candidates[best].properties, request)) best = i;
        }
        const id = try self.instance(.init(family.first + best), request.weight);
        try self.selections.ensureUnusedCapacity(self.allocator, 1);
        self.selections.putAssumeCapacityNoClobber(try request.clone(self.allocator), id);
        return id;
    }

    fn loadFamily(self: *State, key: f.Font) !Family {
        const a = self.allocator;
        const name = f.fontNameWithFallbacks(key.family, ui_family);
        if (name.len == 0) return error.FontNotFound;
        const descriptors = try cf.array();
        defer cf.CFRelease(descriptors);
        for (self.added.items) |face| {
            if (eql(u8, face.family, name)) cf.CFArrayAppendValue(descriptors, face.descriptor);
        }
        const added = cf.count(descriptors) != 0;
        if (!added) try systemDescriptors(descriptors, name);
        const first = self.fonts.items.len;
        errdefer {
            for (self.fonts.items[first..]) |*loaded| loaded.deinit(a);
            self.fonts.shrinkRetainingCapacity(first);
        }
        try self.fonts.ensureUnusedCapacity(a, cf.count(descriptors));
        faces: for (0..cf.count(descriptors)) |i| {
            const base = cf.CTFontCreateWithFontDescriptor(cf.at(descriptors, i), 16, null) orelse return error.InvalidFont;
            defer cf.CFRelease(base);
            const native = try ot.configure(a, base, key, self.added.items);
            defer cf.CFRelease(native);
            if (try ot.glyphForChar(native, 'm') == null) {
                const full = try cf.fontName(a, native, cf.kCTFontFullNameKey) orelse &.{};
                defer a.free(full);
                if (!eql(u8, full, "Segoe Fluent Icons")) {
                    log.warn("skipping primary face '{s}' in '{s}' because it lacks 'm'", .{ full, name });
                    continue;
                }
            }
            const properties = Properties.read(native) orelse {
                log.warn("skipping face {d} in '{s}' with malformed traits", .{ i, name });
                continue;
            };
            const ps = try cf.fontName(a, native, cf.kCTFontPostScriptNameKey) orelse {
                log.warn("skipping face {d} in '{s}' without a PostScript name", .{ i, name });
                continue;
            };
            defer a.free(ps);
            // Deduplicate only this family load. Other configurations of
            // the same PostScript face must get their own requested IDs.
            for (self.fonts.items[first..]) |other| {
                if (eql(u8, ps, other.name)) {
                    log.warn("skipping duplicate PostScript name '{s}' in '{s}'", .{ ps, name });
                    continue :faces;
                }
            }
            // Installed fonts have their own coordinates, e.g. SF Ultralight
            // uses 31. Only app fonts interpret CSS weights as axis values.
            const axis = if (added) try ot.WeightAxis.of(native) else null;
            self.fonts.appendAssumeCapacity(try Loaded.init(a, native, ps, properties, axis));
        }
        const family = Family{ .first = first, .count = self.fonts.items.len - first };
        if (family.count == 0) return error.FontNotFound;
        try self.families.ensureUnusedCapacity(a, 1);
        try self.names.ensureUnusedCapacity(a, @intCast(family.count));
        self.families.putAssumeCapacityNoClobber(try key.clone(a), family);
        for (self.fonts.items[first..], first..) |loaded, i| self.names.putAssumeCapacity(loaded.name, .init(i));
        return family;
    }

    fn instance(self: *State, source: FontId, weight: f.FontWeight) !FontId {
        const original = self.fonts.items[source.value];
        const axis = (original.axis orelse return source).atWeight(weight) orelse return source;
        const key = Variation{ .source = source, .coordinate = @bitCast(axis.current) };
        if (self.variations.get(key)) |id| return id;
        const a = self.allocator;
        try self.variations.ensureUnusedCapacity(a, 1);
        try self.fonts.ensureUnusedCapacity(a, 1);
        const native = try axis.apply(original.native);
        errdefer cf.CFRelease(native);
        const ps = try cf.fontName(a, native, cf.kCTFontPostScriptNameKey) orelse try a.dupe(u8, original.name);
        errdefer a.free(ps);
        const metrics = try readMetrics(native);
        const id = FontId.init(self.fonts.items.len);
        self.fonts.appendAssumeCapacity(.{
            .name = ps,
            .native = native,
            .axis = axis,
            .properties = original.properties,
            .info = try original.info.clone(a),
            .metrics = metrics,
        });
        self.variations.putAssumeCapacityNoClobber(key, id);
        return id;
    }

    pub fn idForNative(self: *State, native: Ref, name: []const u8) !FontId {
        if (self.names.get(name)) |id| return id;
        const a = self.allocator;
        try self.names.ensureUnusedCapacity(a, 1);
        try self.fonts.ensureUnusedCapacity(a, 1);
        const id = FontId.init(self.fonts.items.len);
        // A substitution belongs to the underlying face. Do not keep the
        // source line's size, cascade or other run attributes on its ID.
        const graphics = cf.CTFontCopyGraphicsFont(native, null) orelse return error.InvalidFont;
        defer cf.CGFontRelease(graphics);
        const base = cf.CTFontCreateWithGraphicsFont(graphics, 16, null, null) orelse return error.InvalidFont;
        defer cf.CFRelease(base);
        const loaded = try Loaded.init(a, base, name, Properties.read(base) orelse .{}, null);
        self.fonts.appendAssumeCapacity(loaded);
        self.names.putAssumeCapacityNoClobber(loaded.name, id);
        return id;
    }

    pub fn fallback(self: *State, source: FontId, character: u21, excluded: []const FontId) !?FontId {
        const original = self.get(source) catch return null;
        const filter = Filter{ .state = self, .source = source, .name = original.name, .excluded = excluded };
        return ot.findFallback(original.native, character, filter);
    }

    const Filter = struct {
        state: *State,
        source: FontId,
        name: []const u8,
        excluded: []const FontId,

        pub fn accept(self: Filter, candidate: Ref, character: u21) !?FontId {
            const ps = try cf.fontName(self.state.allocator, candidate, cf.kCTFontPostScriptNameKey) orelse return null;
            defer self.state.allocator.free(ps);
            if (eql(u8, self.name, ps) or eql(u8, last_resort, ps)) return null;
            if (self.state.names.get(ps)) |id| {
                if (self.source.eql(id)) return null;
                for (self.excluded) |skip| if (skip.eql(id)) return null;
            }
            if (try ot.glyphForChar(candidate, character) == null) return null;
            return try self.state.idForNative(candidate, ps);
        }
    };
};

fn systemDescriptors(result: Ref, family: []const u8) !void {
    const name = try cf.string(family);
    defer cf.CFRelease(name);
    const key = cf.kCTFontFamilyNameAttribute;
    const query = try cf.descriptor(&.{key}, &.{name});
    defer cf.CFRelease(query);
    const required = cf.CFSetCreate(null, &.{key}, 1, &cf.kCFTypeSetCallBacks) orelse return error.OutOfMemory;
    defer cf.CFRelease(required);
    if (cf.CTFontDescriptorCreateMatchingFontDescriptors(query, required)) |descs| {
        defer cf.CFRelease(descs);
        for (0..cf.count(descs)) |i| cf.CFArrayAppendValue(result, cf.at(descs, i));
    }
    if (cf.count(result) == 0 and eql(u8, family, ui_family)) {
        // If the UI family is hidden from descriptor matching, ask the
        // platform for its system face and corresponding symbolic styles.
        const ui = cf.CTFontCreateUIFontForLanguage(2, 16, null) orelse return error.FontNotFound;
        defer cf.CFRelease(ui);
        const italic = 1;
        const bold = 2;
        for ([_]u32{ 0, italic, bold, italic | bold }) |traits| {
            const face = if (traits == 0) cf.CFRetain(ui) else cf.CTFontCreateCopyWithSymbolicTraits(ui, 16, null, traits, italic | bold) orelse continue;
            defer cf.CFRelease(face);
            const desc = cf.CTFontCopyFontDescriptor(face) orelse continue;
            defer cf.CFRelease(desc);
            cf.CFArrayAppendValue(result, desc);
        }
    }
}

// font-kit's RectF stores two f32 corners. Scale the corners before
// recovering the dimensions, preserving the API's rounding at each step.
pub fn rectInUnits(rect: cf.Rect, factor: f64) g.Bounds(f32) {
    const scale: f32 = @floatCast(factor);
    const x: f32 = @floatCast(rect.origin.x);
    const y: f32 = @floatCast(rect.origin.y);
    const width: f32 = @floatCast(rect.size.width);
    const height: f32 = @floatCast(rect.size.height);
    return .{
        .origin = .{ .x = x * scale, .y = y * scale },
        .size = .{ .width = (x + width) * scale - x * scale, .height = (y + height) * scale - y * scale },
    };
}

pub fn unitsPerPoint(native: Ref) f64 {
    return @as(f64, @floatFromInt(cf.CTFontGetUnitsPerEm(native))) / cf.CTFontGetSize(native);
}

fn readMetrics(native: Ref) !f.FontMetrics {
    const em = cf.CTFontGetUnitsPerEm(native);
    if (em == 0 or cf.CTFontGetSize(native) <= 0) return error.InvalidFont;
    const factor = unitsPerPoint(native);
    return .{
        .units_per_em = em,
        .ascent = @floatCast(cf.CTFontGetAscent(native) * factor),
        .descent = @floatCast(-cf.CTFontGetDescent(native) * factor),
        .line_gap = @floatCast(cf.CTFontGetLeading(native) * factor),
        .underline_position = @floatCast(cf.CTFontGetUnderlinePosition(native) * factor),
        .underline_thickness = @floatCast(cf.CTFontGetUnderlineThickness(native) * factor),
        .cap_height = @floatCast(cf.CTFontGetCapHeight(native) * factor),
        .x_height = @floatCast(cf.CTFontGetXHeight(native) * factor),
        .bounding_box = rectInUnits(cf.CTFontGetBoundingBox(native), factor),
    };
}
