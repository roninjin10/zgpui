//! Font-local glyph lookup with global stable IDs and borrowed warm keys.
const std = @import("std");
const f = @import("../font.zig");
const Allocator = std.mem.Allocator;
/// Cropped masks share one UTF-8 word. Fractions stay valid across device scales.
pub const Crop = struct {
    begin: u16 = 0,
    end: u16 = 65535,
    pub fn first(self: Crop) f32 {
        return @as(f32, @floatFromInt(self.begin)) / 65535;
    }
    pub fn last(self: Crop) f32 {
        return @as(f32, @floatFromInt(self.end)) / 65535;
    }
    pub fn full(self: Crop) bool {
        return self.begin == 0 and self.end == 65535;
    }
};
pub const CanvasGlyph = struct {
    font_id: f.FontId,
    text: []const u8,
    color: bool,
    crop: Crop = .{},
    rtl: bool = false,
    word: ?f.GlyphId = null,
    pub fn hash(_: void, k: CanvasGlyph) u64 {
        return std.hash.Wyhash.hash((@as(u64, k.crop.begin) << 32) ^ (@as(u64, k.crop.end) << 16) ^ k.font_id.value ^ (@as(u64, @intFromBool(k.rtl)) << 62) ^ (@as(u64, @intFromBool(k.color)) << 63), k.text);
    }
    pub fn eql(_: void, x: CanvasGlyph, y: CanvasGlyph) bool {
        return x.font_id.eql(y.font_id) and x.color == y.color and x.rtl == y.rtl and std.meta.eql(x.crop, y.crop) and std.mem.eql(u8, x.text, y.text);
    }
};
const Context = struct {
    pub fn hash(_: Context, k: CanvasGlyph) u64 {
        return CanvasGlyph.hash({}, k);
    }
    pub fn eql(_: Context, x: CanvasGlyph, y: CanvasGlyph) bool {
        return CanvasGlyph.eql({}, x, y);
    }
};
pub const GlyphCache = struct {
    entries: std.ArrayList(CanvasGlyph) = .empty,
    keys: std.HashMapUnmanaged(CanvasGlyph, f.GlyphId, Context, 80) = .empty,
    pub fn deinit(self: *GlyphCache, a: Allocator) void {
        self.keys.deinit(a);
        for (self.entries.items) |item| if (item.word == null) a.free(item.text);
        self.entries.deinit(a);
        self.* = .{};
    }
    pub fn idFor(self: *const GlyphCache, font: f.FontId, text: []const u8, color: bool) ?f.GlyphId {
        return self.keys.get(.{ .font_id = font, .text = text, .color = color });
    }
    pub fn getOrInsert(self: *GlyphCache, a: Allocator, font: f.FontId, text: []const u8, color: bool) !f.GlyphId {
        return self.getDirected(a, font, text, color, false);
    }
    fn getDirected(self: *GlyphCache, a: Allocator, font: f.FontId, text: []const u8, color: bool, rtl: bool) !f.GlyphId {
        if (self.keys.get(.{ .font_id = font, .text = text, .color = color, .rtl = rtl })) |id| return id;
        if (self.entries.items.len >= std.math.maxInt(u32)) return error.GlyphIdExhausted;
        try self.entries.ensureUnusedCapacity(a, 1);
        try self.keys.ensureUnusedCapacity(a, 1);
        const entry = CanvasGlyph{ .font_id = font, .text = try a.dupe(u8, text), .color = color, .rtl = rtl };
        self.entries.appendAssumeCapacity(entry);
        const id = f.GlyphId.init(@intCast(self.entries.items.len));
        self.keys.putAssumeCapacity(entry, id);
        return id;
    }
    pub fn getSlice(self: *GlyphCache, a: Allocator, font: f.FontId, text: []const u8, crop: Crop) !f.GlyphId {
        return self.getDirectionalSlice(a, font, text, crop, false);
    }
    pub fn getDirectionalSlice(self: *GlyphCache, a: Allocator, font: f.FontId, text: []const u8, crop: Crop, rtl: bool) !f.GlyphId {
        const whole = try self.getDirected(a, font, text, false, rtl);
        if (crop.full()) return whole;
        const entry = CanvasGlyph{ .font_id = font, .text = self.glyph(font, whole).?.text, .color = false, .crop = crop, .word = whole, .rtl = rtl };
        if (self.keys.get(entry)) |id| return id;
        if (self.entries.items.len >= std.math.maxInt(u32)) return error.GlyphIdExhausted;
        try self.entries.ensureUnusedCapacity(a, 1);
        try self.keys.ensureUnusedCapacity(a, 1);
        self.entries.appendAssumeCapacity(entry);
        const id = f.GlyphId.init(@intCast(self.entries.items.len));
        self.keys.putAssumeCapacity(entry, id);
        return id;
    }
    pub fn glyph(self: *const GlyphCache, font: f.FontId, id: f.GlyphId) ?CanvasGlyph {
        if (id.value == 0 or id.value > self.entries.items.len) return null;
        const result = self.entries.items[id.value - 1];
        return if (result.font_id.eql(font)) result else null;
    }
};
test "web: glyph registration retains keys and distinguishes fonts and presentation" {
    const a = std.testing.allocator;
    var cache = GlyphCache{};
    defer cache.deinit(a);
    var value = "abc".*;
    const id = try cache.getOrInsert(a, .init(0), &value, true);
    value[0] = 'x';
    const saved = cache.glyph(.init(0), id).?;
    try std.testing.expectEqualStrings("abc", saved.text);
    try std.testing.expectEqual(id, try cache.getOrInsert(std.testing.failing_allocator, .init(0), "abc", true));
    try std.testing.expect(!id.eql(try cache.getOrInsert(a, .init(1), "abc", true)));
    try std.testing.expect(!id.eql(try cache.getOrInsert(a, .init(0), "abc", false)));
    try std.testing.expect(cache.glyph(.init(1), id) == null);
}
