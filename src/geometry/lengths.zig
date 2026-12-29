//! Lengths gain resolution requirements at each level. An absolute length
//! needs only a rem size. A fraction also needs a parent dimension. The
//! layout algorithm resolves auto.
const std = @import("std");
const json = std.json;
const Writer = std.Io.Writer;
const units = @import("units.zig");
const Pixels = units.Pixels;
const Rems = units.Rems;
const ParseError = units.ParseError;

pub fn relative(fraction: f32) DefiniteLength {
    return .{ .fraction = fraction };
}

pub fn phi() DefiniteLength {
    return relative(std.math.phi);
}

pub fn auto() Length {
    return .auto;
}

/// Strings contain only a number and a known suffix or the literal "auto".
/// Write them directly to the JSON stream without a temporary allocation.
fn LengthJson(comptime T: type) type {
    return struct {
        pub fn stringify(value: T, out: *json.Stringify) json.Stringify.Error!void {
            try out.print("\"{f}\"", .{value});
        }

        pub fn parse(allocator: std.mem.Allocator, source: anytype, options: json.ParseOptions) json.ParseError(@TypeOf(source.*))!T {
            if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
            const str = try json.innerParse([]const u8, allocator, source, options);
            return T.parse(str) catch error.InvalidNumber;
        }

        pub fn parseFromValue(_: std.mem.Allocator, source: json.Value, _: json.ParseOptions) json.ParseFromValueError!T {
            if (source != .string) return error.UnexpectedToken;
            return T.parse(source.string) catch error.InvalidNumber;
        }
    };
}

pub const AbsoluteLength = union(enum) {
    pixels: Pixels,
    rems: Rems,

    pub const ZERO: AbsoluteLength = .{ .pixels = .ZERO };
    pub const json_schema =
        \\{"type":"string","pattern":"^-?\\d+(\\.\\d+)?(px|rem)$"}
    ;
    pub const jsonStringify = LengthJson(AbsoluteLength).stringify;
    pub const jsonParse = LengthJson(AbsoluteLength).parse;
    pub const jsonParseFromValue = LengthJson(AbsoluteLength).parseFromValue;

    pub fn from(value: anytype) AbsoluteLength {
        return switch (@TypeOf(value)) {
            AbsoluteLength => value,
            Pixels => .{ .pixels = value },
            Rems => .{ .rems = value },
            else => @compileError("expected Pixels, Rems or AbsoluteLength"),
        };
    }

    pub fn parse(input: []const u8) ParseError!AbsoluteLength {
        if (std.mem.endsWith(u8, input, "px")) return .from(try Pixels.parse(input));
        return .from(try Rems.parse(input));
    }

    pub fn toPixels(self: AbsoluteLength, rem_size: Pixels) Pixels {
        return switch (self) {
            .pixels => |value| value,
            .rems => |value| value.toPixels(rem_size),
        };
    }

    pub fn toRems(self: AbsoluteLength, rem_size: Pixels) Rems {
        return switch (self) {
            .pixels => |value| units.rems(value.div(rem_size)),
            .rems => |value| value,
        };
    }

    pub fn isZero(self: AbsoluteLength) bool {
        return switch (self) {
            inline else => |value| value.isZero(),
        };
    }

    pub fn neg(self: AbsoluteLength) AbsoluteLength {
        return switch (self) {
            inline else => |value| .from(value.neg()),
        };
    }

    pub fn eql(self: AbsoluteLength, other: AbsoluteLength) bool {
        return switch (self) {
            .pixels => |v| other == .pixels and v.eql(other.pixels),
            .rems => |v| other == .rems and v.eql(other.rems),
        };
    }

    pub fn format(self: AbsoluteLength, writer: *Writer) Writer.Error!void {
        switch (self) {
            inline else => |value| try value.format(writer),
        }
    }
};

pub const DefiniteLength = union(enum) {
    absolute: AbsoluteLength,
    /// 1.0 represents the entire available length.
    fraction: f32,

    pub const ZERO: DefiniteLength = .{ .absolute = .ZERO };
    pub const json_schema =
        \\{"type":"string","pattern":"^-?\\d+(\\.\\d+)?(px|rem|%)$"}
    ;
    pub const jsonStringify = LengthJson(DefiniteLength).stringify;
    pub const jsonParse = LengthJson(DefiniteLength).parse;
    pub const jsonParseFromValue = LengthJson(DefiniteLength).parseFromValue;

    pub fn from(value: anytype) DefiniteLength {
        if (@TypeOf(value) == DefiniteLength) return value;
        return .{ .absolute = .from(value) };
    }

    pub fn parse(input: []const u8) ParseError!DefiniteLength {
        if (std.mem.endsWith(u8, input, "%")) return relative(try units.parseNumber(input, "%") / 100);
        return .from(try AbsoluteLength.parse(input));
    }

    pub fn toPixels(self: DefiniteLength, base: AbsoluteLength, rem_size: Pixels) Pixels {
        return switch (self) {
            .absolute => |value| value.toPixels(rem_size),
            .fraction => |fraction| base.toPixels(rem_size).mul(fraction),
        };
    }

    pub fn isZero(self: DefiniteLength) bool {
        return switch (self) {
            .absolute => |value| value.isZero(),
            .fraction => |fraction| fraction == 0,
        };
    }

    pub fn neg(self: DefiniteLength) DefiniteLength {
        return switch (self) {
            .absolute => |value| .from(value.neg()),
            .fraction => |fraction| relative(-fraction),
        };
    }

    pub fn eql(self: DefiniteLength, other: DefiniteLength) bool {
        return switch (self) {
            .absolute => |v| other == .absolute and v.eql(other.absolute),
            .fraction => |v| other == .fraction and v == other.fraction,
        };
    }

    pub fn format(self: DefiniteLength, writer: *Writer) Writer.Error!void {
        switch (self) {
            .absolute => |value| try value.format(writer),
            .fraction => |fraction| if (std.math.isNan(fraction))
                try writer.writeAll("NaN%")
            else
                try writer.print("{d}%", .{fraction * 100}),
        }
    }
};

pub const Length = union(enum) {
    definite: DefiniteLength,
    auto,

    pub const ZERO: Length = .{ .definite = .ZERO };
    pub const json_schema =
        \\{"type":"string","pattern":"^(auto|-?\\d+(\\.\\d+)?(px|rem|%))$"}
    ;
    pub const jsonStringify = LengthJson(Length).stringify;
    pub const jsonParse = LengthJson(Length).parse;
    pub const jsonParseFromValue = LengthJson(Length).parseFromValue;

    pub fn from(value: anytype) Length {
        if (@TypeOf(value) == Length) return value;
        if (@TypeOf(value) == void) return ZERO;
        return .{ .definite = .from(value) };
    }

    pub fn parse(input: []const u8) ParseError!Length {
        if (std.mem.eql(u8, input, "auto")) return .auto;
        return .from(try DefiniteLength.parse(input));
    }

    pub fn isZero(self: Length) bool {
        return switch (self) {
            .definite => |value| value.isZero(),
            .auto => false,
        };
    }

    pub fn eql(self: Length, other: Length) bool {
        return switch (self) {
            .definite => |v| other == .definite and v.eql(other.definite),
            .auto => other == .auto,
        };
    }

    pub fn format(self: Length, writer: *Writer) Writer.Error!void {
        switch (self) {
            .definite => |value| try value.format(writer),
            .auto => try writer.writeAll("auto"),
        }
    }
};
