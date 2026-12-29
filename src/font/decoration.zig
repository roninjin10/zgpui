//! Underline and strikethrough properties from crates/gpui/src/text_system.rs.
//! Zig rewrite under Apache-2.0. Sparse refinements leave absent fields alone,
//! including the optional color. Only a full style can clear a color.
const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const font = @import("../font.zig");
const Hsla = font.Hsla;
const Pixels = font.Pixels;
const Updates = @import("../geometry/refinement.zig").Updates;

pub const UnderlineStyleRefinement = struct {
    thickness: ?Pixels = null,
    color: ?Hsla = null,
    wavy: ?bool = null,

    pub const Refinement = @This();
    const Update = Updates(@This(), Refinement);
    pub const refine = Update.refine;
    pub const refined = Update.refined;
    pub const fromCascade = Update.fromCascade;
    pub const isSupersetOf = Update.isSupersetOf;
    pub const subtract = Update.subtract;
    pub const isEmpty = Update.isEmpty;
    pub const isSome = Update.isSome;
    pub const jsonStringify = Update.jsonStringify;
};

pub const StrikethroughStyleRefinement = struct {
    thickness: ?Pixels = null,
    color: ?Hsla = null,

    pub const Refinement = @This();
    const Update = Updates(@This(), Refinement);
    pub const refine = Update.refine;
    pub const refined = Update.refined;
    pub const fromCascade = Update.fromCascade;
    pub const isSupersetOf = Update.isSupersetOf;
    pub const subtract = Update.subtract;
    pub const isEmpty = Update.isEmpty;
    pub const isSome = Update.isSome;
    pub const jsonStringify = Update.jsonStringify;
};

/// A null color inherits the foreground of the run.
pub const UnderlineStyle = struct {
    thickness: Pixels = .{},
    color: ?Hsla = null,
    wavy: bool = false,

    pub const Refinement = UnderlineStyleRefinement;
    pub const Context = font.HashContext(@This());
    const Ops = Decoration(@This(), Refinement);
    pub const refine = Ops.Update.refine;
    pub const refined = Ops.Update.refined;
    pub const fromCascade = Ops.Update.fromCascade;
    pub const fromRefinement = Ops.fromRefinement;
    pub const isSupersetOf = Ops.isSupersetOf;
    pub const subtract = Ops.subtract;
    pub const eql = Ops.eql;
    pub const hash = Ops.hash;
    pub const jsonParse = Ops.jsonParse;
    pub const jsonParseFromValue = Ops.jsonParseFromValue;
    pub const json_schema =
        \\{"type":"object","required":["thickness","wavy"],"properties":{"thickness":{"type":"number"},"color":{"anyOf":[
    ++ Hsla.json_schema ++
        \\,{"type":"null"}]},"wavy":{"type":"boolean"}}}
    ;
};

pub const StrikethroughStyle = struct {
    thickness: Pixels = .{},
    color: ?Hsla = null,

    pub const Refinement = StrikethroughStyleRefinement;
    pub const Context = font.HashContext(@This());
    const Ops = Decoration(@This(), Refinement);
    pub const refine = Ops.Update.refine;
    pub const refined = Ops.Update.refined;
    pub const fromCascade = Ops.Update.fromCascade;
    pub const fromRefinement = Ops.fromRefinement;
    pub const isSupersetOf = Ops.isSupersetOf;
    pub const subtract = Ops.subtract;
    pub const eql = Ops.eql;
    pub const hash = Ops.hash;
    pub const jsonParse = Ops.jsonParse;
    pub const jsonParseFromValue = Ops.jsonParseFromValue;
    pub const json_schema =
        \\{"type":"object","required":["thickness"],"properties":{"thickness":{"type":"number"},"color":{"anyOf":[
    ++ Hsla.json_schema ++
        \\,{"type":"null"}]}}}
    ;
};

fn Decoration(comptime T: type, comptime Change: type) type {
    return struct {
        const Update = Updates(T, Change);
        const has_wave = @hasField(T, "wavy");
        // GPUI's Default does not make fields optional during deserialization.
        const Wire = if (has_wave)
            struct { thickness: Pixels, color: ?Hsla = null, wavy: bool }
        else
            struct { thickness: Pixels, color: ?Hsla = null };

        fn asChange(self: T) Change {
            var result: Change = .{ .thickness = self.thickness, .color = self.color };
            if (has_wave) result.wavy = self.wavy;
            return result;
        }

        pub fn fromRefinement(change: Change) T {
            return Update.refined(.{}, change);
        }

        pub fn isSupersetOf(self: T, change: Change) bool {
            return asChange(self).isSupersetOf(change);
        }

        pub fn subtract(self: T, change: Change) Change {
            return asChange(self).subtract(change);
        }

        pub fn eql(self: T, other: T) bool {
            if (!self.thickness.eql(other.thickness)) return false;
            if (has_wave and self.wavy != other.wavy) return false;
            return if (self.color) |color| color.eql(other.color orelse return false) else other.color == null;
        }

        pub fn hash(self: T) u64 {
            var hasher = std.hash.Wyhash.init(self.thickness.hash());
            std.hash.autoHash(&hasher, if (self.color) |c| @as(?u64, c.hash()) else null);
            if (has_wave) std.hash.autoHash(&hasher, self.wavy);
            return hasher.final();
        }

        fn fromWire(wire: Wire) T {
            var result: T = .{ .color = wire.color, .thickness = wire.thickness };
            if (has_wave) result.wavy = wire.wavy;
            return result;
        }

        pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) json.ParseError(@TypeOf(source.*))!T {
            var opts = options;
            opts.ignore_unknown_fields = true;
            return fromWire(try json.innerParse(Wire, allocator, source, opts));
        }

        pub fn jsonParseFromValue(allocator: Allocator, source: json.Value, options: json.ParseOptions) json.ParseFromValueError!T {
            var opts = options;
            opts.ignore_unknown_fields = true;
            return fromWire(try json.innerParseFromValue(Wire, allocator, source, opts));
        }
    };
}

test "sparse decorations cascade, subtract and retain present colors" {
    const testing = std.testing;
    const red = Hsla.red();
    const line = UnderlineStyle.fromCascade(&.{ .{ .color = red, .wavy = true }, null, .{ .thickness = .init(2) }, .{ .wavy = false } });
    const change = line.subtract(.{ .thickness = .init(2), .wavy = false });
    try testing.expect(change.isSome() and change.color.?.eql(red));
    try testing.expect(line.isSupersetOf(change));
    try testing.expect(!line.isSupersetOf(.{ .wavy = true }));
    try testing.expect(change.subtract(.{ .color = red }).isEmpty());
    try testing.expect(line.refined(.{}).eql(line));
    try testing.expectEqual(line.hash(), line.refined(.{}).hash());
    const strike = StrikethroughStyle.fromRefinement(.{ .color = red });
    try testing.expect(strike.isSupersetOf(.{ .color = red }));
    try testing.expect(strike.subtract(.{ .color = red }).thickness.?.eql(.{}));
    try testing.expectEqual(strike.hash(), strike.refined(.{ .thickness = .init(-0.0) }).hash());
    const output = try json.Stringify.valueAlloc(testing.allocator, change, .{});
    defer testing.allocator.free(output);
    try testing.expectEqualStrings(
        \\{"color":"#ff0000ff"}
    , output);
}

test "decorations require full wire fields except color" {
    const testing = std.testing;
    const a = testing.allocator;
    const parsed = try json.parseFromSlice(UnderlineStyle, a,
        \\{"color":"#f00","thickness":2,"wavy":true,"extra":0}
    , .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.eql(.{ .color = Hsla.red(), .thickness = .init(2), .wavy = true }));
    try testing.expectError(error.MissingField, json.parseFromSlice(UnderlineStyle, a,
        \\{"thickness":1}
    , .{}));
    const strike = try json.parseFromSlice(StrikethroughStyle, a,
        \\{"thickness":1}
    , .{});
    defer strike.deinit();
    try testing.expectEqual(null, strike.value.color);
}
