//! Font registry, native metrics, and stream ownership. Zig rewrite under
//! Apache-2.0 of crates/gpui_platform_windows/src/direct_write.rs and
//! crates/gpui_util/src/font_data_cache.rs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const f = @import("../font.zig");
const g = @import("../geometry.zig");
const p = @import("../text_system/platform.zig");
const d = @import("native.zig");
const names = @import("names.zig");
const mapping = @import("fallback.zig");

/// Keep the native table contexts live until the independent color index has
/// been built. DirectWrite may return different contexts for the same tag.
const Tables = struct {
    face: d.Face,
    contexts: std.ArrayList(?d.Ptr) = .empty,
    allocator: Allocator,
    failed: bool = false,

    pub fn table(self: *Tables, tag: [4]u8) ?[]const u8 {
        var data: ?[*]const u8 = null;
        var size: u32 = 0;
        var ctx: ?d.Ptr = null;
        var exists: i32 = 0;
        const hr = self.face.v.table(self.face, std.mem.readInt(u32, &tag, .little), &data, &size, &ctx, &exists);
        if (hr < 0 or exists == 0) return null;
        self.contexts.append(self.allocator, ctx) catch {
            self.face.v.release_table(self.face, ctx);
            self.failed = true;
            return null;
        };
        return (data orelse return null)[0..size];
    }

    fn inspect(a: Allocator, face: d.Face) !f.FontFaceInfo {
        var tables = Tables{ .face = face, .allocator = a };
        defer {
            for (tables.contexts.items) |ctx| face.v.release_table(face, ctx);
            tables.contexts.deinit(a);
        }
        var info = try f.FontFaceInfo.fromTables(a, &tables, .{ .colr = .layers, .bitmaps = .not_drawn });
        errdefer info.deinit(a);
        if (tables.failed) return error.OutOfMemory;
        return info;
    }
};

pub const Info = struct {
    family: [:0]u16,
    face: d.Face,
    identity_key: usize,
    info: f.FontFaceInfo,
    metrics: f.FontMetrics,
    features: d.Typography,
    fallback: ?d.Fallback,
    collection: d.Collection,

    fn deinit(self: *Info, a: Allocator) void {
        a.free(self.family);
        d.release(self.face);
        self.info.deinit(a);
        d.release(self.features);
        if (self.fallback) |obj| d.release(obj);
        d.release(self.collection);
    }
};

fn float(i: anytype) f32 {
    return @floatFromInt(i);
}

fn metricsFor(face: d.Face) !f.FontMetrics {
    var m: d.FontMetrics = undefined;
    face.v.metrics(face, &m);
    if (m.em == 0) return error.InvalidFontMetrics;
    return .{
        .units_per_em = m.em,
        .ascent = float(m.ascent),
        .descent = -float(m.descent),
        .line_gap = float(m.gap),
        .cap_height = float(m.cap),
        .x_height = float(m.x_height),
        .underline_position = float(m.underline),
        .underline_thickness = float(m.thickness),
        .bounding_box = .{ .origin = .{ .x = float(m.left), .y = float(m.bottom) }, .size = .{ .width = float(m.right) - float(m.left), .height = float(m.top) - float(m.bottom) } },
    };
}

pub fn glyphMetrics(face: d.Face, glyph: f.GlyphId) !d.GlyphMetrics {
    const index = std.math.cast(u16, glyph.value) orelse return error.InvalidGlyphId;
    var result: d.GlyphMetrics = undefined;
    try d.check(face.v.glyph_metrics(face, &index, 1, &result, 0));
    return result;
}

pub fn bounds(m: d.GlyphMetrics) g.Bounds(f32) {
    return .{
        .origin = .{ .x = float(m.left), .y = float(m.vertical_origin) + float(m.bottom) - float(m.height) },
        .size = .{ .width = float(m.width) - float(m.left) - float(m.right), .height = float(m.height) - float(m.top) - float(m.bottom) },
    };
}

/// Glyph zero is a successful lookup for the .notdef glyph on Windows.
pub fn glyphForChar(face: d.Face, character: u21) !f.GlyphId {
    if (!std.unicode.utf8ValidCodepoint(character)) return error.InvalidCodepoint;
    const cp: u32 = character;
    var glyph: u16 = 0;
    try d.check(face.v.glyph_indices(face, &cp, 1, &glyph));
    return .init(glyph);
}

fn identity(face: d.Face) !usize {
    const key = try d.query(d.Ptr, face, &d.iid_unknown);
    defer d.release(key);
    return @intFromPtr(key);
}

fn systemCollection(factory: d.Factory) !d.Collection {
    var collection: d.Collection = undefined;
    // No downloadable fonts and no blocking check for updates.
    try d.check(factory.v.system(factory, 0, &collection, 0));
    return collection;
}

fn finishCollection(factory: d.Factory, builder: d.Builder) !d.Collection {
    const set = try d.out(d.Set, builder.v.create_set, .{builder});
    defer d.release(set);
    return d.out(d.Collection, factory.v.collection, .{ factory, set });
}

/// A successful ReadFileFragment must be paired with ReleaseFileFragment
/// even when DirectWrite returns a null context. The stream is borrowed.
const Fragment = struct {
    stream: d.Stream,
    context: ?d.Ptr,
    bytes: []const u8,

    fn init(stream: d.Stream) !?Fragment {
        const size = try d.out(u64, stream.v.size, .{stream});
        if (size == 0 or size > std.math.maxInt(isize)) return null;
        var data: ?[*]const u8 = null;
        var context: ?d.Ptr = null;
        try d.check(stream.v.read(stream, &data, 0, size, &context));
        const ptr = data orelse {
            stream.v.release_fragment(stream, context);
            return null;
        };
        return .{ .stream = stream, .context = context, .bytes = ptr[0..@intCast(size)] };
    }

    fn deinit(self: Fragment) void {
        self.stream.v.release_fragment(self.stream, self.context);
    }
};

pub const State = struct {
    allocator: Allocator,
    factory: d.Factory,
    loader: d.Loader,
    system: d.Collection,
    custom: d.Collection,
    locale: [85:0]u16,
    ui: []u8,
    subpixel: bool,
    fonts: std.ArrayList(Info) = .empty,
    selections: std.HashMapUnmanaged(f.Font, f.FontId, f.Font.Context, 80) = .empty,
    identities: std.AutoHashMapUnmanaged(usize, f.FontId) = .empty,

    pub fn init(a: Allocator) !State {
        const factory = try d.createFactory();
        errdefer d.release(factory);
        const loader = try d.out(d.Loader, factory.v.loader, .{factory});
        errdefer d.release(loader);
        try d.check(factory.v.register(factory, loader));
        errdefer _ = factory.v.unregister(factory, loader);
        const system = try systemCollection(factory);
        errdefer d.release(system);
        const builder = try d.out(d.Builder, factory.v.builder, .{factory});
        defer d.release(builder);
        const custom = try finishCollection(factory, builder);
        errdefer d.release(custom);
        var smoothing: u32 = 0;
        const subpixel = d.SystemParametersInfoW(0x200a, 0, &smoothing, 0) == 0 or smoothing == 2;
        return .{
            .allocator = a,
            .factory = factory,
            .loader = loader,
            .system = system,
            .custom = custom,
            .locale = names.localeName(),
            .ui = try names.systemUi(a),
            .subpixel = subpixel,
        };
    }

    fn clearSelections(self: *State) void {
        var keys = self.selections.keyIterator();
        while (keys.next()) |key| key.deinit(self.allocator);
        self.selections.clearRetainingCapacity();
    }

    pub fn deinit(self: *State) void {
        const a = self.allocator;
        self.clearSelections();
        self.selections.deinit(a);
        self.identities.deinit(a);
        for (self.fonts.items) |*info| info.deinit(a);
        self.fonts.deinit(a);
        a.free(self.ui);
        d.release(self.custom);
        d.release(self.system);
        _ = self.factory.v.unregister(self.factory, self.loader);
        d.release(self.loader);
        d.release(self.factory);
        self.* = undefined;
    }

    pub fn get(self: *const State, id: f.FontId) !*const Info {
        if (id.value >= self.fonts.items.len) return error.InvalidFontId;
        return &self.fonts.items[id.value];
    }

    pub fn fontClass(self: *const State, id: f.FontId) f.FallbackFontClass {
        return self.fonts.items[id.value].info.fallbackClass();
    }

    fn memoryFile(self: *State, bytes: []const u8) !d.File {
        const len = std.math.cast(u32, bytes.len) orelse return error.InvalidFontData;
        if (len == 0) return error.InvalidFontData;
        return d.out(d.File, self.loader.v.memory_file, .{ self.loader, self.factory, bytes.ptr, len, null });
    }

    /// Factory5 can decode WOFF and WOFF2 to an SFNT stream. Give the
    /// in-memory loader a copy before the unpacked fragment is released.
    fn decodeFile(self: *State, bytes: []const u8) !d.File {
        if (bytes.len == 0 or bytes.len > std.math.maxInt(u32)) return error.InvalidFontData;
        const len: u32 = @intCast(bytes.len);
        const kind = self.factory.v.container_type(self.factory, bytes.ptr, len);
        if (kind == 0) return self.memoryFile(bytes);
        const stream = try d.out(d.Stream, self.factory.v.unpack, .{ self.factory, kind, bytes.ptr, len });
        defer d.release(stream);
        const fragment = try Fragment.init(stream) orelse return error.InvalidFontData;
        defer fragment.deinit();
        return self.memoryFile(fragment.bytes);
    }

    /// Build a fresh set so a failed batch never becomes visible during a
    /// later registration. Null owner requests a native copy of each file.
    pub fn addFonts(self: *State, files: []const []const u8) !void {
        if (files.len == 0) return;
        const builder = try d.out(d.Builder, self.factory.v.builder, .{self.factory});
        defer d.release(builder);
        const old = try d.out(d.Set, self.custom.v.set, .{self.custom});
        defer d.release(old);
        if (old.v.count(old) != 0) try d.check(builder.v.add_set(builder, old));
        for (files) |bytes| {
            const file = try self.decodeFile(bytes);
            defer d.release(file);
            try d.check(builder.v.add_file(builder, file));
        }
        const updated = try finishCollection(self.factory, builder);
        d.release(self.custom);
        self.custom = updated;
        self.clearSelections();
    }

    pub fn allFontNames(self: *const State, a: Allocator) ![][]const u8 {
        return names.all(a, &.{ self.system, self.custom }, &self.locale);
    }

    fn cache(self: *State, face: d.Face, family: [:0]const u16, collection: d.Collection, descriptor: f.Font) !f.FontId {
        const a = self.allocator;
        const key = try identity(face);
        try self.fonts.ensureUnusedCapacity(a, 1);
        try self.identities.ensureUnusedCapacity(a, 1);
        const metrics = try metricsFor(face);
        const features = try mapping.typography(self.factory, descriptor.features);
        errdefer d.release(features);
        const name = try a.dupeSentinel(u16, family, 0);
        errdefer a.free(name);
        var info = try Tables.inspect(a, face);
        errdefer info.deinit(a);
        const fallback = if (descriptor.fallbacks) |list|
            mapping.build(a, self.factory, &.{ self.custom, self.system }, list) catch |err| switch (err) {
                error.OutOfMemory, error.InvalidUtf8, error.InvalidFontName => return err,
                else => null,
            }
        else
            null;
        const id = f.FontId.init(self.fonts.items.len);
        self.fonts.appendAssumeCapacity(.{
            .family = name,
            .face = d.retain(face),
            .identity_key = key,
            .info = info,
            .metrics = metrics,
            .features = features,
            .fallback = fallback,
            .collection = d.retain(collection),
        });
        self.identities.putAssumeCapacity(key, id);
        return id;
    }

    fn match(self: *State, descriptor: f.Font, name: [:0]const u16, collection: d.Collection) !?f.FontId {
        const set = try d.out(d.Set, collection.v.set, .{collection});
        defer d.release(set);
        const weight: u32 = @intFromFloat(@min(2147483520.0, @max(0, descriptor.weight.value)));
        const style: u32 = switch (descriptor.style) {
            .normal => 0,
            .oblique => 1,
            .italic => 2,
        };
        var alias: ?[:0]u16 = null;
        defer if (alias) |value| self.allocator.free(value);
        var matches = try d.out(d.Set, set.v.matching, .{ set, name.ptr, weight, 5, style });
        defer d.release(matches);
        if (matches.v.count(matches) == 0) {
            alias = try names.weightStretchStyle(self.allocator, set, name.ptr) orelse return null;
            const replacement = try d.out(d.Set, set.v.matching, .{ set, alias.?.ptr, weight, 5, style });
            d.release(matches);
            matches = replacement;
        }
        for (0..matches.v.count(matches)) |i| {
            const face = mapping.faceAt(matches, @intCast(i)) catch |err| {
                if (err == error.OutOfMemory) return err;
                continue;
            };
            defer d.release(face);
            return try self.cache(face, alias orelse name, collection, descriptor);
        }
        return null;
    }

    pub fn select(self: *State, descriptor: f.Font) !f.FontId {
        if (self.selections.get(descriptor)) |id| return id;
        const family = f.fontNameWithFallbacks(descriptor.family, self.ui);
        if (family.len == 0 or std.mem.findScalar(u8, family, 0) != null) return error.InvalidFontName;
        const a = self.allocator;
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, family);
        defer a.free(wide);
        try self.selections.ensureUnusedCapacity(a, 1);
        var key = try descriptor.clone(a);
        errdefer key.deinit(a);
        for (0..2) |pass| {
            if (pass == 1) {
                const refreshed = try systemCollection(self.factory);
                d.release(self.system);
                self.system = refreshed;
            }
            for ([_]d.Collection{ self.custom, self.system }) |collection| {
                const selected = self.match(descriptor, wide, collection) catch |err| switch (err) {
                    error.OutOfMemory, error.InvalidUtf8, error.InvalidFontName => return err,
                    else => continue,
                };
                if (selected) |id| {
                    self.selections.putAssumeCapacityNoClobber(key, id);
                    return id;
                }
            }
        }
        return error.FontNotFound;
    }

    /// Retain the exact face DirectWrite drew, including simulation and
    /// variation choices which may not be reproducible from a family name.
    pub fn drawnFace(self: *State, face: d.Face, requested: ?f.FontId) !f.FontId {
        const key = try identity(face);
        // Descriptors with different typography can share an IUnknown.
        // Keep the run's own FontId if DirectWrite honored its face.
        if (requested) |id| {
            if ((try self.get(id)).identity_key == key) return id;
        }
        if (self.identities.get(key)) |id| return id;
        for ([_]d.Collection{ self.custom, self.system }) |collection| {
            const font = d.out(d.Font, collection.v.from_face, .{ collection, face }) catch |err| {
                if (err == error.OutOfMemory) return err;
                continue;
            };
            defer d.release(font);
            return self.cacheMapped(font, face);
        }
        const strings = try d.out(d.Localized, face.v.names, .{face});
        defer d.release(strings);
        const family = try names.localized(self.allocator, strings, &self.locale);
        defer self.allocator.free(family);
        return self.cache(face, family, self.system, .{});
    }

    fn cacheMapped(self: *State, font: d.Font, face: d.Face) !f.FontId {
        const family = try d.out(d.Family, font.v.family, .{font});
        defer d.release(family);
        const native = try d.out(d.Ptr, family.v.collection, .{family});
        defer d.release(native);
        const collection = try d.query(d.Collection, native, &d.iid_collection);
        defer d.release(collection);
        const strings = try d.out(d.Localized, family.v.names, .{family});
        defer d.release(strings);
        const name = try names.localized(self.allocator, strings, &self.locale);
        defer self.allocator.free(name);
        return self.cache(face, name, collection, .{});
    }

    fn sameFace(face: d.Face, reference: d.Reference) !bool {
        const other = try d.out(d.Reference, face.v.reference, .{face});
        defer d.release(other);
        return reference.v.equals(reference, other) != 0;
    }

    fn map(self: *State, base: *const Info, source: *mapping.Source, excluded: []const f.FontId, fallback: d.Fallback) !?f.FontId {
        var mapped: u32 = 0;
        var scale: f32 = 1;
        var result: ?d.Font = null;
        const face = base.face;
        try d.check(fallback.v.map(fallback, source, 0, source.len, base.collection, base.family.ptr, face.v.weight(face), face.v.style(face), face.v.stretch(face), &mapped, &result, &scale));
        const font = result orelse return null;
        defer d.release(font);
        if (mapped != source.len) return null;
        const raw = try d.out(d.Ptr, font.v.face, .{font});
        defer d.release(raw);
        const chosen = try d.query(d.Face, raw, &d.iid_face);
        defer d.release(chosen);
        const reference = try d.out(d.Reference, chosen.v.reference, .{chosen});
        defer d.release(reference);
        if (try sameFace(face, reference)) return null;
        for (excluded) |id| {
            const info = self.get(id) catch continue;
            if (try sameFace(info.face, reference)) return null;
        }
        if (self.identities.get(try identity(chosen))) |id| return id;
        return try self.cacheMapped(font, chosen);
    }

    pub fn fallbackFont(self: *State, id: f.FontId, cp: u21, excluded: []const f.FontId) !?f.FontId {
        const base = self.get(id) catch return null;
        var source = try mapping.Source.init(cp, &self.locale);
        if (base.fallback) |custom| {
            const chosen = self.map(base, &source, excluded, custom) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => null,
            };
            if (chosen) |found| return found;
        }
        const system = try d.out(d.Fallback, self.factory.v.fallback, .{self.factory});
        defer d.release(system);
        // A failed attempt to cache a custom face may already have
        // reallocated the font array. Resolve the base again by ID.
        return self.map(try self.get(id), &source, excluded, system);
    }
};

/// The loader's IUnknown and the opaque key together identify a file, even
/// for TTC members with distinct face indices.
pub const FileKey = struct {
    loader: d.FileLoader,
    owner: d.Ptr,
    key: []const u8,

    pub fn init(a: Allocator, face: d.Face) !?FileKey {
        var count: u32 = 0;
        try d.check(face.v.files(face, &count, null));
        if (count != 1) return null;
        var file: d.File = undefined;
        try d.check(face.v.files(face, &count, &file));
        defer d.release(file);
        var data: ?[*]const u8 = null;
        var size: u32 = 0;
        try d.check(file.v.key(file, &data, &size));
        const bytes = (data orelse return null)[0..size];
        const loader = try d.out(d.FileLoader, file.v.loader, .{file});
        errdefer d.release(loader);
        const owner = try d.query(d.Ptr, loader, &d.iid_unknown);
        errdefer d.release(owner);
        return .{ .loader = loader, .owner = owner, .key = try a.dupe(u8, bytes) };
    }

    pub fn deinit(self: *FileKey, a: Allocator) void {
        d.release(self.owner);
        d.release(self.loader);
        a.free(self.key);
        self.* = undefined;
    }

    pub fn read(self: FileKey, a: Allocator, index: u32) !?p.FontData {
        const stream = try d.out(d.Stream, self.loader.v.stream, .{ self.loader, self.key.ptr, @as(u32, @intCast(self.key.len)) });
        defer d.release(stream);
        const fragment = try Fragment.init(stream) orelse return null;
        defer fragment.deinit();
        return try p.FontData.init(a, fragment.bytes, index);
    }

    pub fn hash(self: FileKey) u64 {
        return std.hash.Wyhash.hash(@intFromPtr(self.owner), self.key);
    }

    pub fn eql(self: FileKey, other: FileKey) bool {
        return self.owner == other.owner and std.mem.eql(u8, self.key, other.key);
    }
};

pub const Files = std.HashMapUnmanaged(FileKey, p.FontData.Cached, f.HashContext(FileKey), 80);

test "negative bearings and vertical origin are in design units" {
    const b = bounds(.{ .left = -12, .width = 512, .right = -5, .top = 18, .height = 1024, .bottom = 64, .vertical_origin = 800 });
    try std.testing.expectEqual(-12, b.origin.x);
    try std.testing.expectEqual(-160, b.origin.y);
    try std.testing.expectEqual(529, b.size.width);
    try std.testing.expectEqual(942, b.size.height);
}

test "native stream fragments release once on success and null data, never on failed reads" {
    const t = std.testing;
    const Fixture = extern struct {
        const Self = @This();
        const VTable = std.meta.Child(@FieldType(std.meta.Child(d.Stream), "v"));
        const vtable = VTable{ .base = undefined, .size = size, .read = read, .release_fragment = release };
        obj: std.meta.Child(d.Stream) = .{ .v = &vtable },
        length: u64 = 3,
        releases: u32 = 0,
        data: ?[*]const u8 = "abc",
        status: d.Hr = 0,
        fn cast(ptr: d.Ptr) *Self {
            return @ptrCast(@alignCast(ptr));
        }
        fn size(ptr: d.Ptr, len: *u64) callconv(d.cc) d.Hr {
            len.* = cast(ptr).length;
            return 0;
        }
        fn read(ptr: d.Ptr, data: *?[*]const u8, offset: u64, len: u64, ctx: *?d.Ptr) callconv(d.cc) d.Hr {
            const self = cast(ptr);
            if (offset != 0 or len != self.length) return d.invalid_arg;
            data.* = self.data;
            ctx.* = null;
            return self.status;
        }
        fn release(ptr: d.Ptr, ctx: ?d.Ptr) callconv(d.cc) void {
            std.debug.assert(ctx == null);
            cast(ptr).releases += 1;
        }
    };
    var fixture = Fixture{};
    {
        const fragment = (try Fragment.init(&fixture.obj)).?;
        defer fragment.deinit();
        try t.expectEqualStrings("abc", fragment.bytes);
    }
    try t.expectEqual(1, fixture.releases);
    fixture.data = null;
    try t.expectEqual(null, try Fragment.init(&fixture.obj));
    try t.expectEqual(2, fixture.releases);
    fixture.status = d.failed;
    try t.expectError(error.DirectWriteFailure, Fragment.init(&fixture.obj));
    fixture.length = 0;
    try t.expectEqual(null, try Fragment.init(&fixture.obj));
    fixture.length = std.math.maxInt(u64);
    try t.expectEqual(null, try Fragment.init(&fixture.obj));
    try t.expectEqual(2, fixture.releases);
}
