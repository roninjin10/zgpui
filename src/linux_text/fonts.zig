//! Font database, matching and fallback for the Apache-2.0 Zig rewrite of
//! crates/gpui_renderer_wgpu/src/cosmic_text_system.rs and cosmic-text
//! 0.19.0 src/font/{system,fallback/mod}.rs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const f = @import("../font.zig");
const p = @import("../text_system/platform.zig");
const ot = @import("../font/opentype.zig");
const n = @import("native.zig");
const faces = @import("face.zig");
const preferences = @import("fallback.zig");
const Face = faces.Face;
const Id = f.FontId;
const eql = std.mem.eql;
const Bytes = []const u8;

/// An instance has immutable shaping properties and a lazy fallback cascade.
/// The face and this record both have stable addresses across app font loads.
pub const Loaded = struct {
    id: Id,
    face: *Face,
    descriptor: f.Font,
    weight: u16,
    requested: u16,
    font: n.HbFont,
    features: []n.Feature,
    metrics: f.FontMetrics,
    line_metrics: @import("metrics.zig").Line,
    chain: []Id = &.{},
    generation: ?usize = null,
    sorted: ?*n.FontSet = null,
    automatic: std.AutoHashMapUnmanaged(u64, ?Id) = .empty,

    fn deinit(self: *Loaded, a: Allocator, api: *const n.Api) void {
        if (self.sorted) |set| api.fc.FontSetDestroy(set);
        self.automatic.deinit(a);
        a.free(self.chain);
        a.free(self.features);
        self.descriptor.deinit(a);
        api.hb.font_destroy(self.font);
        a.destroy(self);
    }

    pub fn scaler(self: *const Loaded, state: *State) !*n.Face {
        return self.face.activate(&state.api, state.allocator, self.font, self.weight);
    }

    pub fn em(self: *const Loaded) f32 {
        return @floatFromInt(self.metrics.units_per_em);
    }
};

const SystemFace = struct {
    path: Bytes,
    index: u32,
    face: ?*Face,
};

const SelectionMap = std.HashMapUnmanaged(f.Font, ?Id, f.Font.Context, 80);

pub const State = struct {
    allocator: Allocator,
    io: std.Io,
    api: n.Api,
    library: n.Library,
    system_font_fallback: Bytes,
    han: preferences.Han = .sc,
    config: ?n.Config = null,
    system: []const n.Pattern = &.{},
    generics: [5]?Bytes = @splat(null),
    opened: std.ArrayList(SystemFace) = .empty,
    custom: std.ArrayList(*Face) = .empty,
    loaded: std.ArrayList(*Loaded) = .empty,
    families: std.StringHashMapUnmanaged([]*Face) = .empty,
    // Readers release this lock before acquiring the backend lock. Writers
    // hold the backend lock first and publish only after expensive font I/O.
    selection_lock: std.Io.RwLock = .init,
    selections: SelectionMap = .empty,
    generation: usize = 0,

    pub fn init(a: Allocator, io: std.Io, fallback_name: Bytes, desktop: bool) !State {
        var api = try n.Api.init(desktop);
        errdefer api.deinit();
        var library: n.Library = undefined;
        if (api.ft.Init_FreeType(&library) != 0) return error.FreeTypeInitFailed;
        errdefer _ = api.ft.Done_FreeType(library);
        const name = try a.dupe(u8, fallback_name);
        errdefer a.free(name);
        var self: State = .{ .allocator = a, .io = io, .api = api, .library = library, .system_font_fallback = name };
        if (desktop) {
            self.han = preferences.Han.desktop();
            const fc = &api.fc;
            const cfg = fc.InitLoadConfigAndFonts() orelse return error.FontconfigInitFailed;
            errdefer fc.ConfigDestroy(cfg);
            try self.useConfig(cfg, 0);
        }
        return self;
    }

    /// Adopt an immutable Fontconfig snapshot. FcSetApplication (1) lets
    /// tests exercise file-backed discovery with only the pinned fixtures.
    pub fn useConfig(self: *State, cfg: n.Config, which: c_int) !void {
        const fc = &self.api.fc;
        self.config = cfg;
        errdefer self.config = null;
        if (fc.ConfigGetFonts(cfg, which)) |set| self.system = set.items();
        const families = [_][:0]const u8{ "serif", "sans-serif", "monospace", "cursive", "fantasy" };
        for (families, 0..) |family, i| {
            const sorted = try self.sortSystem(family, 400, .normal);
            defer fc.FontSetDestroy(sorted);
            for (sorted.items()) |pat| {
                if (i == @backingInt(p.GenericFontFamily.monospace) and fc.integer(pat, "spacing") < 100) continue;
                const mapped = fc.string(pat, "family", 0) orelse continue;
                // FcFontSort returns references into the config's font set.
                self.generics[i] = mapped;
                break;
            }
        }
    }

    pub fn deinit(self: *State) void {
        const a = self.allocator;
        self.clearSelections();
        self.selections.deinit(a);
        self.families.deinit(a);
        for (self.loaded.items) |item| item.deinit(a, &self.api);
        self.loaded.deinit(a);
        for (self.custom.items) |face| self.destroyFace(face);
        self.custom.deinit(a);
        for (self.opened.items) |entry| if (entry.face) |face| self.destroyFace(face);
        self.opened.deinit(a);
        if (self.config) |cfg| self.api.fc.ConfigDestroy(cfg);
        a.free(self.system_font_fallback);
        _ = self.api.ft.Done_FreeType(self.library);
        self.api.deinit();
    }

    fn destroyFace(self: *State, face: *Face) void {
        face.deinit(self.allocator, &self.api);
        self.allocator.destroy(face);
    }

    fn clearSelections(self: *State) void {
        var families = self.families.iterator();
        while (families.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.families.clearRetainingCapacity();
        self.selection_lock.lockUncancelable(self.io);
        defer self.selection_lock.unlock(self.io);
        var iter = self.selections.keyIterator();
        while (iter.next()) |key| key.deinit(self.allocator);
        self.selections.clearRetainingCapacity();
    }

    fn sortSystem(self: *State, family: [:0]const u8, weight: u16, style: f.FontStyle) !*n.FontSet {
        const fc = &self.api.fc;
        const pattern = fc.PatternCreate() orelse return error.OutOfMemory;
        defer fc.PatternDestroy(pattern);
        const slant: c_int = switch (style) {
            .normal => 0,
            .italic => 100,
            .oblique => 110,
        };
        if (fc.PatternAddString(pattern, "family", family.ptr) == 0 or
            fc.PatternAddInteger(pattern, "weight", fc.WeightFromOpenType(weight)) == 0 or
            fc.PatternAddInteger(pattern, "slant", slant) == 0 or
            fc.ConfigSubstitute(self.config.?, pattern, 0) == 0) return error.OutOfMemory;
        fc.DefaultSubstitute(pattern);
        var result: c_int = 0;
        return fc.FontSort(self.config.?, pattern, 0, null, &result) orelse return error.FontSortFailed;
    }

    fn systemMatches(self: *const State, pat: n.Pattern, name: Bytes) bool {
        var i: c_int = 0;
        while (self.api.fc.string(pat, "family", i)) |family| : (i += 1) {
            if (eql(u8, name, family)) return true;
        }
        return false;
    }

    fn createFace(self: *State, data: p.FontData, scaler: ?faces.ScalerData) !?*Face {
        const face = try self.allocator.create(Face);
        face.* = Face.init(self.allocator, &self.api, self.library, data, scaler) catch |err| {
            self.allocator.destroy(face);
            return switch (err) {
                error.InvalidFontData => null,
                else => err,
            };
        };
        return face;
    }

    /// Read each system file at most once. Collection members share the Arc.
    fn open(self: *State, pat: n.Pattern) !?*Face {
        const fc = &self.api.fc;
        const path = fc.string(pat, "file", 0) orelse return null;
        const index: u32 = @intCast(fc.integer(pat, "index") & 0xffff);
        var shared: ?p.FontData = null;
        var scaler: ?faces.ScalerData = null;
        for (self.opened.items) |entry| {
            if (!eql(u8, entry.path, path)) continue;
            if (entry.index == index) return entry.face;
            if (entry.face) |member| {
                shared = member.file;
                if (member.scaler_data) |view| scaler = view;
            }
        }
        const a = self.allocator;
        try self.opened.ensureUnusedCapacity(a, 1);
        var file = if (shared) |data| data.clone() else blk: {
            const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(std.math.maxInt(i32))) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            defer a.free(bytes);
            break :blk try p.FontData.init(a, bytes, index);
        };
        defer file.deinit();
        file.index = index;
        const face = try self.createFace(file, scaler);
        self.opened.appendAssumeCapacity(.{ .path = path, .index = index, .face = face });
        return face;
    }

    /// Like fontdb, ignore sources which yield no usable SFNT faces. Roll
    /// the entire batch back on allocation failure, including TTC members.
    pub fn addFonts(self: *State, files: []const Bytes) !void {
        const a = self.allocator;
        const old_len = self.custom.items.len;
        errdefer while (self.custom.items.len > old_len) self.destroyFace(self.custom.pop().?);
        files: for (files) |bytes| {
            if (bytes.len < 12 or bytes.len > std.math.maxInt(i32)) continue;
            for (self.custom.items) |face| if (eql(u8, face.file.data, bytes)) continue :files;
            var count: u32 = 1;
            if (eql(u8, bytes[0..4], "ttcf")) {
                count = ot.be32(bytes, 8);
                if (count > 65536 or count > (bytes.len - 12) / 4) continue;
            }
            var file = try p.FontData.init(a, bytes, 0);
            defer file.deinit();
            var scaler: ?faces.ScalerData = null;
            for (0..count) |i| {
                file.index = @intCast(i);
                try self.custom.ensureUnusedCapacity(a, 1);
                if (try self.createFace(file, scaler)) |face| {
                    self.custom.appendAssumeCapacity(face);
                    if (face.scaler_data) |view| scaler = view;
                }
            }
        }
        if (old_len != self.custom.items.len) {
            self.generation +%= 1;
            self.clearSelections();
            for (self.loaded.items) |font| font.automatic.clearRetainingCapacity();
        }
    }

    fn less(_: void, a: Bytes, b: Bytes) bool {
        return std.mem.lessThan(u8, a, b);
    }

    pub fn allNames(self: *const State, a: Allocator) ![]Bytes {
        var names: std.ArrayList(Bytes) = .empty;
        defer names.deinit(a);
        for (self.system) |pat| {
            const name = self.api.fc.string(pat, "family", 0) orelse continue;
            try names.append(a, name);
        }
        for (self.custom.items) |face| try names.append(a, face.family);
        std.mem.sortUnstable(Bytes, names.items, {}, less);
        var count: usize = 0;
        for (names.items) |name| {
            if (count != 0 and eql(u8, name, names.items[count - 1])) continue;
            names.items[count] = name;
            count += 1;
        }
        const result = try a.alloc(Bytes, count);
        errdefer a.free(result);
        for (result, 0..) |*dest, i| {
            dest.* = a.dupe(u8, names.items[i]) catch |err| {
                for (result[0..i]) |copy| a.free(copy);
                return err;
            };
        }
        return result;
    }

    pub fn generic(self: *const State, family: p.GenericFontFamily) ?Bytes {
        if (self.generics[@backingInt(family)]) |mapped| return mapped;
        const defaults = [_]Bytes{ "Times New Roman", "Arial", "Courier New", "Comic Sans MS", "Impact" };
        for (self.custom.items) |face| {
            if (family == .monospace and !face.mono) continue;
            if (face.matches(defaults[@backingInt(family)])) return face.family;
        }
        if (family == .monospace) {
            for (self.custom.items) |face| if (face.mono) return face.family;
        } else if (family == .sans_serif) {
            for (self.custom.items) |face| if (face.matches(self.system_font_fallback)) return self.system_font_fallback;
        }
        return null;
    }

    /// Resolve the default AttrsList span when no run covers a byte. In
    /// isolated databases the configured sans family may itself be absent.
    pub fn defaultFont(self: *State) !*Loaded {
        const families = [_]?Bytes{ self.generic(.sans_serif) orelse self.system_font_fallback, self.generic(.monospace) };
        for (families) |family| {
            const name = family orelse continue;
            const id = self.select(.init(name)) catch |err| switch (err) {
                error.FontNotFound => continue,
                else => return err,
            };
            return self.get(id);
        }
        // Faces without a Latin 'm' can still shape unstyled text.
        for (self.custom.items) |face| {
            if (face.can_map) return self.get(try self.outputId(face, 400));
        }
        return error.FontNotFound;
    }

    pub fn get(self: *const State, id: Id) !*Loaded {
        if (id.value >= self.loaded.items.len) return error.InvalidFontId;
        return self.loaded.items[id.value];
    }

    pub fn fontClass(self: *const State, id: Id) f.FallbackFontClass {
        const font = self.get(id) catch return .proportional;
        return font.face.info.fallbackClass();
    }

    pub fn glyph(self: *const State, id: Id, cp: u21) ?f.GlyphId {
        const font = self.get(id) catch return null;
        return font.face.glyph(&self.api.hb, cp);
    }

    pub fn covers(self: *const State, id: Id, cp: u21) bool {
        return self.glyph(id, cp) != null;
    }

    fn familyFaces(self: *State, name: Bytes) ![]const *Face {
        const mapped = f.fontNameWithFallbacks(name, self.system_font_fallback);
        if (self.families.get(mapped)) |known| return known;
        const a = self.allocator;
        var list: std.ArrayList(*Face) = .empty;
        defer list.deinit(a);
        for (self.custom.items) |face| {
            if (face.matches(mapped)) try list.append(a, face);
        }
        for (self.system) |pattern| {
            if (!self.systemMatches(pattern, mapped)) continue;
            const face = try self.open(pattern) orelse continue;
            if (std.mem.findScalar(*Face, list.items, face) == null) try list.append(a, face);
        }
        try self.families.ensureUnusedCapacity(a, 1);
        const key = try a.dupe(u8, mapped);
        errdefer a.free(key);
        const members = try list.toOwnedSlice(a);
        self.families.putAssumeCapacityNoClobber(key, members);
        return members;
    }

    /// Intern by physical face, family, features, cascade and normalized
    /// weight. A missing style or weight must not create a separate face.
    fn intern(self: *State, face: *Face, desc: f.Font, requested: u16) !Id {
        const weight = face.drawnWeight(requested);
        var key = desc;
        key.weight = .init(@floatFromInt(requested));
        key.style = face.style;
        if (face.instances.get(key)) |id| return id;
        const a = self.allocator;
        const hb = &self.api.hb;
        try face.instances.ensureUnusedCapacity(a, 1);
        try self.loaded.ensureUnusedCapacity(a, 1);
        const font = try faces.instance(hb, face, weight);
        errdefer hb.font_destroy(font);
        const features = try a.alloc(n.Feature, key.features.items.len);
        errdefer a.free(features);
        for (features, key.features.items) |*out, feature| {
            out.* = .{ .tag = n.tag(&feature.tag.bytes), .value = feature.value };
        }
        const item = try a.create(Loaded);
        errdefer a.destroy(item);
        const metrics = faces.instanceMetrics(hb, face, font);
        item.* = .{
            .id = .init(self.loaded.items.len),
            .face = face,
            .descriptor = try key.clone(a),
            .weight = weight,
            .requested = requested,
            .font = font,
            .features = features,
            .metrics = metrics.font,
            .line_metrics = metrics.line,
        };
        face.instances.putAssumeCapacityNoClobber(item.descriptor, item.id);
        self.loaded.appendAssumeCapacity(item);
        return item.id;
    }

    fn fallbackId(self: *State, face: *Face, name: Bytes, features: f.FontFeatures, requested: u16) !Id {
        return self.intern(face, .{ .family = name, .features = features }, face.drawnWeight(requested));
    }

    const Sort = struct {
        style: f.FontStyle,
        weight: u16,
        fn closer(self: Sort, lhs: *Face, rhs: *Face) bool {
            return lhs.rank(.{ .fallback = self.weight }, self.style) < rhs.rank(.{ .fallback = self.weight }, self.style);
        }
    };

    fn chainFor(self: *State, desc: f.Font, style: f.FontStyle, requested: u16) ![]Id {
        const fallbacks = desc.fallbacks orelse return &.{};
        const a = self.allocator;
        var list: std.ArrayList(*Face) = .empty;
        defer list.deinit(a);
        var chain: std.ArrayList(Id) = .empty;
        errdefer chain.deinit(a);
        for (fallbacks.families) |name| {
            list.clearRetainingCapacity();
            try list.appendSlice(a, try self.familyFaces(name));
            std.mem.sort(*Face, list.items, Sort{ .style = style, .weight = requested }, Sort.closer);
            for (list.items) |face| {
                const id = try self.fallbackId(face, name, desc.features, requested);
                try chain.append(a, id);
            }
        }
        return chain.toOwnedSlice(a);
    }

    fn replaceChain(self: *State, item: *Loaded, chain: []Id) void {
        self.allocator.free(item.chain);
        item.chain = chain;
        item.generation = self.generation;
    }

    pub fn refresh(self: *State, item: *Loaded) !void {
        if (item.generation != self.generation)
            self.replaceChain(item, try self.chainFor(item.descriptor, item.face.style, item.requested));
    }

    pub fn cached(self: *State, descriptor: f.Font) ??Id {
        self.selection_lock.lockSharedUncancelable(self.io);
        defer self.selection_lock.unlockShared(self.io);
        return self.selections.get(descriptor);
    }

    fn remember(self: *State, descriptor: f.Font, id: ?Id) !void {
        var key = try descriptor.clone(self.allocator);
        errdefer key.deinit(self.allocator);
        self.selection_lock.lockUncancelable(self.io);
        defer self.selection_lock.unlock(self.io);
        try self.selections.putNoClobber(self.allocator, key, id);
    }

    pub fn select(self: *State, descriptor: f.Font) !Id {
        if (self.cached(descriptor)) |id| return id orelse error.FontNotFound;
        const candidates = try self.familyFaces(descriptor.family);
        const requested = faces.weightOf(descriptor.weight);
        var best: ?*Face = null;
        var rank: u32 = std.math.maxInt(u32);
        for (candidates) |face| {
            if (!face.usable_primary) continue;
            const score = face.rank(.{ .primary = descriptor.weight.value }, descriptor.style);
            if (score < rank) {
                best = face;
                rank = score;
            }
        }
        const chosen = best orelse {
            try self.remember(descriptor, null);
            return error.FontNotFound;
        };
        const chain = try self.chainFor(descriptor, chosen.style, requested);
        errdefer self.allocator.free(chain);
        const id = try self.intern(chosen, descriptor, if (chain.len == 0) chosen.drawnWeight(requested) else requested);
        try self.remember(descriptor, id);
        self.replaceChain(self.loaded.items[id.value], chain);
        return id;
    }

    fn excluded(self: *const State, base: *Loaded, face: *Face, skip: []const Id) bool {
        if (base.face == face) return true;
        for (skip) |id| {
            const other = self.get(id) catch continue;
            if (other.face == face) return true;
        }
        return false;
    }

    fn warm(self: *State, item: *Loaded) !void {
        if (self.config != null and item.sorted == null) {
            const family = try self.allocator.dupeSentinel(u8, item.face.family, 0);
            defer self.allocator.free(family);
            item.sorted = try self.sortSystem(family, item.weight, item.face.style);
        }
    }

    pub fn prewarm(self: *State, ids: []const Id) !void {
        for (ids) |id| {
            const item = self.get(id) catch continue;
            try self.refresh(item);
            try self.warm(item);
            for (item.chain) |other| try self.warm(try self.get(other));
        }
    }

    /// Fallback callers can exclude any instance of a face. The glyph cache
    /// is used only for unconstrained lookups, never for an exclusion search.
    pub fn fallback(self: *State, base: *Loaded, cp: u21, skip: []const Id) !?Id {
        try self.refresh(base);
        for (base.chain) |id| {
            const face = self.loaded.items[id.value].face;
            if (!self.excluded(base, face, skip) and self.covers(id, cp)) return id;
        }
        const hb = &self.api.hb;
        const script = hb.unicode_script(hb.unicode_funcs_get_default(), cp);
        return self.automatic(base, &.{cp}, &.{script}, skip);
    }

    /// Automatic fallback is a second pass after shaping a configured
    /// span. Punctuation and marks inherit the scripts of the entire run.
    /// Consider all unresolved clusters together so that a universal face
    /// for the first one cannot displace a preferred font for later ones.
    pub fn automatic(self: *State, base: *Loaded, missing: []const u21, scripts: []const u32, skip: []const Id) !?Id {
        if (missing.len == 0) return null;
        const cacheable = skip.len == 0 and scripts.len <= 1 and missing.len == 1;
        const script: u64 = if (scripts.len == 0) 0 else scripts[0];
        const key = (script << 32) | missing[0];
        if (cacheable) {
            if (base.automatic.get(key)) |result| return result;
        }
        const face = try self.chooseAutomatic(base, missing, scripts, skip);
        const result: ?Id = if (face) |chosen| try self.outputId(chosen, base.weight) else null;
        if (cacheable and base.automatic.count() < 4096)
            try base.automatic.put(self.allocator, key, result);
        return result;
    }

    // Like font_id_for_cosmic_id, output glyphs may reuse a loaded
    // instance. Shaping still uses the input span's OpenType features.
    fn outputId(self: *State, face: *Face, requested: u16) !Id {
        const weight = face.drawnWeight(requested);
        for (self.loaded.items) |loaded| {
            if (loaded.face == face and loaded.weight == weight) return loaded.id;
        }
        return self.fallbackId(face, face.family, .{}, requested);
    }

    fn chooseAutomatic(self: *State, base: *Loaded, missing: []const u21, scripts: []const u32, skip: []const Id) !?*Face {
        for (scripts) |script| {
            for (preferences.familiesFor(script, self.han)) |family| {
                if (try self.coveringFace(base, missing, skip, family)) |face| return face;
            }
        }
        for (preferences.common) |family| {
            if (try self.coveringFace(base, missing, skip, family)) |face| return face;
        }
        return self.coveringFace(base, missing, skip, null);
    }

    fn coversAny(self: *State, face: *Face, missing: []const u21) bool {
        for (missing) |cp| if (face.glyph(&self.api.hb, cp) != null) return true;
        return false;
    }

    /// Use the Fontconfig charset to avoid loading unrelated system faces.
    /// The preset passes require an exact or attainable variable weight.
    /// The final pass permits any weight, including fallback-only fonts.
    fn coveringFace(self: *State, base: *Loaded, missing: []const u21, skip: []const Id, family: ?Bytes) !?*Face {
        var best: ?*Face = null;
        var score: u64 = std.math.maxInt(u64);
        for (self.custom.items) |face| {
            if (family) |name| if (!face.matches(name) or !face.supportsWeight(base.weight)) continue;
            const rank = face.automaticRank(base.weight, base.face);
            if (rank >= score) continue;
            if (self.excluded(base, face, skip) or !self.coversAny(face, missing)) continue;
            score = rank;
            best = face;
        }
        try self.warm(base);
        const sorted = base.sorted orelse return best;
        const fc = &self.api.fc;
        for (sorted.items()) |pat| {
            if (family) |name| if (!self.systemMatches(pat, name)) continue;
            var charset: n.CharSet = undefined;
            if (fc.PatternGetCharSet(pat, "charset", 0, &charset) == 0) {
                for (missing) |cp| {
                    if (fc.CharSetHasChar(charset, cp) != 0) break;
                } else continue;
            }
            // An exact style, stretch and weight wins over every later
            // non-emoji candidate. Avoid mapping a whole desktop catalog.
            if (best) |chosen| {
                if (chosen.weight == base.weight and chosen.width == base.face.width and chosen.style == base.face.style) {
                    if (chosen.emoji) break;
                    const ps = fc.string(pat, "postscriptname", 0) orelse "";
                    if (std.mem.find(u8, ps, "Emoji") == null) continue;
                }
            }
            const face = try self.open(pat) orelse continue;
            if (family != null and !face.supportsWeight(base.weight)) continue;
            const rank = face.automaticRank(base.weight, base.face);
            if (rank >= score) continue;
            if (self.excluded(base, face, skip) or !self.coversAny(face, missing)) continue;
            score = rank;
            best = face;
        }
        return best;
    }
};
