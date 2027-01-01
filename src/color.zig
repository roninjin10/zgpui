//! GPUI color conversions, gradients and pattern data shared with the renderer.
//! Color channels use linear numeric values in 0..1. RGB components are in
//! sRGB space. The public extern structs retain the C layout used by GPUI.
const std = @import("std");
const json = std.json;
const Record = @import("geometry/json.zig").Record;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const testing = std.testing;

fn unit(value: f32) f32 {
    // Comparisons preserve signed zero and NaN as in f32::clamp.
    return if (value < 0) 0 else if (value > 1) 1 else value;
}

fn channel(value: u8) f32 {
    return @as(f32, @floatFromInt(value)) / 255;
}

fn saturate(comptime T: type, value: f32) T {
    if (!(value > 0)) return 0;
    if (value >= @as(f32, @floatFromInt(std.math.maxInt(T)))) return std.math.maxInt(T);
    return @intFromFloat(value);
}

/// Convert 0xRRGGBB to an opaque color. Any high byte is ignored.
pub fn rgb(hex: u32) Rgba {
    return rgba((hex << 8) | 0xff);
}

/// Convert 0xRRGGBBAA to normalized channels.
pub fn rgba(hex: u32) Rgba {
    return .{
        .r = channel(@truncate(hex >> 24)),
        .g = channel(@truncate(hex >> 16)),
        .b = channel(@truncate(hex >> 8)),
        .a = channel(@truncate(hex)),
    };
}

/// Convert the first premultiplied RGBA pixel in place to straight-alpha BGRA.
pub fn swapRgbaPaToBgra(pixel: []u8) void {
    std.mem.swap(u8, &pixel[0], &pixel[2]);
    unpremultiply(pixel);
}

/// Recover straight RGB for a single pixel. Preserve RGB for zero alpha.
pub fn unpremultiply(pixel: []u8) void {
    if (pixel[3] == 0 or pixel[3] == 255) return;
    const alpha = channel(pixel[3]);
    for (pixel[0..3]) |*component| {
        component.* = saturate(u8, @as(f32, @floatFromInt(component.*)) / alpha + 0.5);
    }
}

/// Match Unicode White_Space, including non-breaking and ideographic space.
fn trimWhitespace(input: []const u8) ![]const u8 {
    const s = std.mem.trim(u8, input, " \t\r\n\x0b\x0c");
    if (s.len == 0 or (s[0] < 0x80 and s[s.len - 1] < 0x80)) return s;
    var it = (try std.unicode.Utf8View.init(s)).iterator();
    var start: ?usize = null;
    var end: usize = 0;
    while (it.i < s.len) {
        const index = it.i;
        switch (it.nextCodepoint().?) {
            9...13, 0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => continue,
            else => {},
        }
        if (start == null) start = index;
        end = it.i;
    }
    return s[start orelse 0 .. end];
}

pub fn premultiply(pixel: *[4]u8) void {
    for (pixel[0..3]) |*component| component.* = @intCast((@as(u16, component.*) * pixel[3] + 127) / 255);
}

pub const Rgba = extern struct {
    r: f32 = 0,
    g: f32 = 0,
    b: f32 = 0,
    a: f32 = 0,

    pub const json_schema =
        \\{"type":"string","pattern":"^#([0-9a-fA-F]{3}|[0-9a-fA-F]{4}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$"}
    ;

    /// Accept #rgb, #rgba, #rrggbb or #rrggbbaa, ignoring surrounding whitespace.
    pub fn parse(input: []const u8) error{InvalidColor}!Rgba {
        const s = trimWhitespace(input) catch return error.InvalidColor;
        if (s.len == 0 or s[0] != '#') return error.InvalidColor;
        const hex = s[1..];
        const width: usize = switch (hex.len) {
            3, 4 => 1,
            6, 8 => 2,
            else => return error.InvalidColor,
        };
        var result: u32 = 0;
        for (0..hex.len / width) |i| {
            const digits = hex[i * width ..][0..width];
            // Two-digit components use the unsigned radix parser in GPUI,
            // which permits a leading plus in the first digit's place.
            const hi = if (width == 2 and digits[0] == '+') 0 else std.fmt.charToDigit(digits[0], 16) catch return error.InvalidColor;
            const lo = std.fmt.charToDigit(digits[width - 1], 16) catch return error.InvalidColor;
            result = (result << 8) | (hi << 4) | lo;
        }
        return if (hex.len / width == 3) rgb(result) else rgba(result);
    }

    /// Round and saturate channels into 0xRRGGBBAA.
    pub fn toU32(self: Rgba) u32 {
        var packed_color: u32 = 0;
        for ([_]f32{ self.r, self.g, self.b, self.a }) |c| {
            packed_color = (packed_color << 8) | saturate(u8, @round(c * 255));
        }
        return packed_color;
    }

    /// Lowercase #rrggbbaa including the alpha channel.
    pub fn toHex(self: Rgba) [9]u8 {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, self.toU32(), .big);
        return "#".* ++ std.fmt.bytesToHex(bytes, .lower);
    }

    pub fn toHsla(self: Rgba) Hsla {
        const high = @max(self.r, self.g, self.b);
        const low = @min(self.r, self.g, self.b);
        const delta = high - low;
        const l = (high + low) / 2;
        const s = if (l == 0 or l == 1) 0 else if (l < 0.5) delta / (2 * l) else delta / (2 - 2 * l);
        const h = if (delta == 0)
            0
        else if (high == self.r)
            @mod((self.g - self.b) / delta, 6) / 6
        else if (high == self.g)
            ((self.b - self.r) / delta + 2) / 6
        else
            ((self.r - self.g) / delta + 4) / 6;
        return .{ .h = h, .s = s, .l = l, .a = self.a };
    }

    pub fn eql(self: Rgba, other: Rgba) bool {
        return self.r == other.r and self.g == other.g and self.b == other.b and self.a == other.a;
    }

    /// GPUI mixes the RGB channels and keeps the base alpha for a partial overlay.
    pub fn blend(self: Rgba, over: Rgba) Rgba {
        if (over.a >= 1) return over;
        if (over.a <= 0) return self;
        const base_weight = 1 - over.a;
        return .{
            .r = self.r * base_weight + over.r * over.a,
            .g = self.g * base_weight + over.g * over.a,
            .b = self.b * base_weight + over.b * over.a,
            .a = self.a,
        };
    }

    /// Replace alpha with a new value clamped to the unit interval.
    pub fn alpha(self: Rgba, a: f32) Rgba {
        var result = self;
        result.a = unit(a);
        return result;
    }

    /// Scale the existing alpha by a factor clamped to the unit interval.
    pub fn opacity(self: Rgba, factor: f32) Rgba {
        var result = self;
        result.a *= unit(factor);
        return result;
    }

    pub fn format(self: Rgba, writer: *Writer) Writer.Error!void {
        try writer.print("rgba(0x{x:0>8})", .{self.toU32()});
    }

    pub fn jsonStringify(self: Rgba, stream: *json.Stringify) !void {
        try stream.write(&self.toHex());
    }

    pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) !Rgba {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        return parse(try json.innerParse([]const u8, allocator, source, options)) catch error.InvalidCharacter;
    }

    pub fn jsonParseFromValue(_: Allocator, source: json.Value, _: json.ParseOptions) !Rgba {
        if (source != .string) return error.UnexpectedToken;
        return parse(source.string) catch error.InvalidCharacter;
    }
};

/// Construct a color with hue measured in turns. Clamp all channels to 0..1.
pub fn hsla(h: f32, s: f32, l: f32, a: f32) Hsla {
    return .{ .h = unit(h), .s = unit(s), .l = unit(l), .a = unit(a) };
}

pub fn opaqueGrey(lightness: f32, opacity: f32) Hsla {
    return hsla(0, 0, lightness, opacity);
}

pub fn transparentWhite() Hsla {
    return hsla(0, 0, 1, 0);
}

pub fn yellow() Hsla {
    return hsla(1.0 / 6.0, 1, 0.5, 1);
}

pub const red = Hsla.red;
pub const green = Hsla.green;
pub const blue = Hsla.blue;
pub const black = Hsla.black;
pub const white = Hsla.white;
pub const transparentBlack = Hsla.transparentBlack;

fn totalOrderKey(x: f32) u32 {
    const bits: u32 = @bitCast(x);
    return if (bits >> 31 != 0) ~bits else bits ^ 0x80000000;
}

pub const Hsla = extern struct {
    h: f32 = 0,
    s: f32 = 0,
    l: f32 = 0,
    a: f32 = 0,

    pub const json_schema = Rgba.json_schema;

    /// Property generators from crates/gpui/src/color.rs. All generated
    /// channels are finite and remain in the closed unit interval.
    pub fn opaqueStrategy() Strategy {
        return .{ .opaque_only = true };
    }

    /// Used by property_test.arbitrary(Hsla) to vary alpha as well.
    pub fn arbitrary() Strategy {
        return .{ .opaque_only = false };
    }

    pub const Strategy = struct {
        pub const Value = Hsla;
        opaque_only: bool,

        const property = @import("property_test/strategy.zig");
        // The generator accepts half-open ranges. Advance by one f32 ULP
        // so that 1.0 is a valid endpoint for each generated channel.
        const component_strategy = property.range(f32, 0, std.math.nextAfter(f32, 1, 2));

        pub fn generate(self: Strategy, generator: *property.Generator) !Hsla {
            return .{
                .h = try generator.draw(component_strategy),
                .s = try generator.draw(component_strategy),
                .l = try generator.draw(component_strategy),
                .a = if (self.opaque_only) 1 else try generator.draw(component_strategy),
            };
        }

        pub fn shrink(self: Strategy, shrinker: *property.Shrinker, value: *Hsla) !void {
            try shrinker.reduce(component_strategy, &value.h);
            try shrinker.reduce(component_strategy, &value.s);
            try shrinker.reduce(component_strategy, &value.l);
            if (!self.opaque_only) try shrinker.reduce(component_strategy, &value.a);
        }
    };

    pub fn red() Hsla {
        return hsla(0, 1, 0.5, 1);
    }

    pub fn green() Hsla {
        return hsla(1.0 / 3.0, 1, 0.25, 1);
    }

    pub fn blue() Hsla {
        return hsla(2.0 / 3.0, 1, 0.5, 1);
    }

    pub fn black() Hsla {
        return hsla(0, 0, 0, 1);
    }

    pub fn white() Hsla {
        return hsla(0, 0, 1, 1);
    }

    pub fn transparentBlack() Hsla {
        return .{};
    }

    /// Accept either color representation when constructing a paint.
    pub fn from(color: anytype) Hsla {
        if (@TypeOf(color) == Hsla) return color;
        return color.toHsla();
    }

    pub fn parse(input: []const u8) error{InvalidColor}!Hsla {
        return (try Rgba.parse(input)).toHsla();
    }

    // Reduce the scaled hue by whole pairs of sectors. The divisor is
    // a power of two, so each multiple is exact. A tiny h can underflow
    // on halving, but then the truncated quotient is zero anyway.
    inline fn hueWeight(h: f32) f32 {
        const pair_offset = h - 2 * @trunc(h * 0.5);
        return 1 - @abs(pair_offset - 1);
    }

    pub fn toRgb(self: Hsla) Rgba {
        const h = self.h * 6;
        const c = (1 - @abs(2 * self.l - 1)) * self.s;
        const x = c * hueWeight(h);
        const m = self.l - c / 2;
        const cm = c + m;
        const xm = x + m;
        const sector = @floor(h);
        const channels: [3]f32 = if (sector == 0 or sector == 6 or std.math.isNan(sector))
            .{ cm, xm, m }
        else if (sector == 1)
            .{ xm, cm, m }
        else if (sector == 2)
            .{ m, cm, xm }
        else if (sector == 3)
            .{ m, xm, cm }
        else if (sector == 4)
            .{ xm, m, cm }
        else
            .{ cm, m, xm };
        return .{ .r = unit(channels[0]), .g = unit(channels[1]), .b = unit(channels[2]), .a = self.a };
    }

    /// IEEE total ordering, including NaN payloads and the sign of zero.
    pub fn order(self: Hsla, other: Hsla) std.math.Order {
        inline for (.{ "h", "s", "l", "a" }) |name| {
            const result = std.math.order(totalOrderKey(@field(self, name)), totalOrderKey(@field(other, name)));
            if (result != .eq) return result;
        }
        return .eq;
    }

    pub fn eql(self: Hsla, other: Hsla) bool {
        return self.order(other) == .eq;
    }

    pub fn hash(self: Hsla) u64 {
        return std.hash.Wyhash.hash(0, std.mem.asBytes(&self));
    }

    /// Draw random channels for property tests.
    pub fn random(rng: std.Random) Hsla {
        return .{ .h = rng.float(f32), .s = rng.float(f32), .l = rng.float(f32), .a = rng.float(f32) };
    }

    pub fn randomOpaque(rng: std.Random) Hsla {
        return .{ .h = rng.float(f32), .s = rng.float(f32), .l = rng.float(f32), .a = 1 };
    }

    pub fn isTransparent(self: Hsla) bool {
        return self.a == 0;
    }

    pub fn isOpaque(self: Hsla) bool {
        return self.a == 1;
    }

    pub fn blend(self: Hsla, over: Hsla) Hsla {
        if (over.a >= 1) return over;
        if (over.a <= 0) return self;
        return self.toRgb().blend(over.toRgb()).toHsla();
    }

    pub fn grayscale(self: Hsla) Hsla {
        var result = self;
        result.s = 0;
        return result;
    }

    /// Remove a fraction of alpha in place, saturating the factor at 0 and 1.
    pub fn fadeOut(self: *Hsla, factor: f32) void {
        self.a *= 1 - unit(factor);
    }

    pub fn opacity(self: Hsla, factor: f32) Hsla {
        var result = self;
        result.a *= unit(factor);
        return result;
    }

    pub fn alpha(self: Hsla, a: f32) Hsla {
        var result = self;
        result.a = unit(a);
        return result;
    }

    pub fn format(self: Hsla, writer: *Writer) Writer.Error!void {
        try writer.print("hsla({d:.2}, {d:.2}%, {d:.2}%, {d:.2})", .{ self.h * 360, self.s * 100, self.l * 100, self.a });
    }

    pub fn jsonStringify(self: Hsla, stream: *json.Stringify) !void {
        try self.toRgb().jsonStringify(stream);
    }

    pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) !Hsla {
        return (try Rgba.jsonParse(allocator, source, options)).toHsla();
    }

    pub fn jsonParseFromValue(allocator: Allocator, source: json.Value, options: json.ParseOptions) !Hsla {
        return (try Rgba.jsonParseFromValue(allocator, source, options)).toHsla();
    }
};

// GPUI's enum variant names are part of its serialized representation.
fn EnumCodec(comptime T: type, comptime names: []const []const u8) type {
    return struct {
        fn parse(name: []const u8) !T {
            for (names, 0..) |item, i| {
                if (std.mem.eql(u8, item, name)) return @fromBackingInt(@intCast(i));
            }
            return error.InvalidEnumTag;
        }

        fn stringify(self: T, stream: *json.Stringify) !void {
            try stream.write(names[@backingInt(self)]);
        }

        fn fromSource(allocator: Allocator, source: anytype, options: json.ParseOptions) !T {
            if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
            return parse(try json.innerParse([]const u8, allocator, source, options));
        }

        fn fromValue(_: Allocator, source: json.Value, _: json.ParseOptions) !T {
            if (source != .string) return error.UnexpectedToken;
            return parse(source.string);
        }
    };
}

pub const BackgroundTag = enum(u32) {
    solid = 0,
    linear_gradient = 1,
    pattern_slash = 2,
    checkerboard = 3,

    const Codec = EnumCodec(@This(), &.{ "Solid", "LinearGradient", "PatternSlash", "Checkerboard" });
    pub const jsonStringify = Codec.stringify;
    pub const jsonParse = Codec.fromSource;
    pub const jsonParseFromValue = Codec.fromValue;
    pub const json_schema =
        \\{"type":"string","enum":["Solid","LinearGradient","PatternSlash","Checkerboard"]}
    ;
};

/// Interpolation space for a linear gradient.
pub const ColorSpace = enum(u32) {
    srgb = 0,
    oklab = 1,

    const Codec = EnumCodec(@This(), &.{ "Srgb", "Oklab" });
    pub const jsonStringify = Codec.stringify;
    pub const jsonParse = Codec.fromSource;
    pub const jsonParseFromValue = Codec.fromValue;
    pub const json_schema =
        \\{"type":"string","enum":["Srgb","Oklab"]}
    ;

    pub fn format(self: ColorSpace, writer: *Writer) Writer.Error!void {
        try writer.writeAll(switch (self) {
            .srgb => "sRGB",
            .oklab => "Oklab",
        });
    }
};

const canonicalBits = @import("geometry/units.zig").canonicalFloatBits;

/// One end of a gradient. Percentage is a fraction of the gradient line.
pub const LinearColorStop = extern struct {
    color: Hsla = .{},
    percentage: f32 = 0,

    pub const jsonParse = Record(@This()).parse;
    pub const jsonParseFromValue = Record(@This()).parseFromValue;
    pub const json_schema = "{\"type\":\"object\",\"required\":[\"color\",\"percentage\"],\"properties\":{\"color\":" ++
        Hsla.json_schema ++ ",\"percentage\":{\"type\":\"number\"}}}";

    pub fn eql(self: LinearColorStop, other: LinearColorStop) bool {
        return self.color.eql(other.color) and canonicalBits(self.percentage) == canonicalBits(other.percentage);
    }

    pub fn opacity(self: LinearColorStop, factor: f32) LinearColorStop {
        return .{ .color = self.color.opacity(factor), .percentage = self.percentage };
    }

    pub fn format(self: LinearColorStop, writer: *Writer) Writer.Error!void {
        try writer.print("LinearColorStop({f}, {d})", .{ self.color, self.percentage });
    }
};

/// C representation consumed by the GPUI renderer. Both gradient stops are
/// present for every paint, with zeroed unused fields and explicit padding.
pub const Background = extern struct {
    tag: BackgroundTag = .solid,
    color_space: ColorSpace = .srgb,
    solid: Hsla = .{},
    gradient_angle_or_pattern_height: f32 = 0,
    colors: [2]LinearColorStop = .{ .{}, .{} },
    pad: u32 = 0,

    pub const jsonParse = Record(@This()).parse;
    pub const jsonParseFromValue = Record(@This()).parseFromValue;
    pub const json_schema =
        "{\"type\":\"object\",\"required\":[\"tag\",\"color_space\",\"solid\",\"gradient_angle_or_pattern_height\",\"colors\",\"pad\"]," ++
        "\"properties\":{\"tag\":" ++ BackgroundTag.json_schema ++ ",\"color_space\":" ++ ColorSpace.json_schema ++
        ",\"solid\":" ++ Hsla.json_schema ++ ",\"gradient_angle_or_pattern_height\":{\"type\":\"number\"}," ++
        "\"colors\":{\"type\":\"array\",\"minItems\":2,\"maxItems\":2,\"items\":" ++ LinearColorStop.json_schema ++
        "},\"pad\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":4294967295}}}";

    pub fn from(value: anytype) Background {
        if (@TypeOf(value) == Background) return value;
        return solidBackground(value);
    }

    pub fn asSolid(self: Background) ?Hsla {
        return if (self.tag == .solid) self.solid else null;
    }

    pub fn colorSpace(self: Background, space: ColorSpace) Background {
        var result = self;
        result.color_space = space;
        return result;
    }

    pub fn opacity(self: Background, factor: f32) Background {
        var result = self;
        result.solid = self.solid.opacity(factor);
        for (&result.colors) |*stop| stop.* = stop.opacity(factor);
        return result;
    }

    pub fn isTransparent(self: Background) bool {
        return switch (self.tag) {
            .solid, .pattern_slash, .checkerboard => self.solid.isTransparent(),
            .linear_gradient => self.colors[0].color.isTransparent() and self.colors[1].color.isTransparent(),
        };
    }

    pub fn eql(self: Background, other: Background) bool {
        return self.tag == other.tag and self.color_space == other.color_space and
            self.solid.eql(other.solid) and
            canonicalBits(self.gradient_angle_or_pattern_height) == canonicalBits(other.gradient_angle_or_pattern_height) and
            self.colors[0].eql(other.colors[0]) and self.colors[1].eql(other.colors[1]) and
            self.pad == other.pad;
    }

    pub fn format(self: Background, writer: *Writer) Writer.Error!void {
        const parameter = self.gradient_angle_or_pattern_height;
        switch (self.tag) {
            .solid => try writer.print("Solid({f})", .{self.solid}),
            .linear_gradient => try writer.print("LinearGradient({d}, {f}, {f})", .{ parameter, self.colors[0], self.colors[1] }),
            .pattern_slash => try writer.print("PatternSlash({f}, {d})", .{ self.solid, parameter }),
            .checkerboard => try writer.print("Checkerboard({f}, {d})", .{ self.solid, parameter }),
        }
    }
};

pub fn solidBackground(color: anytype) Background {
    return .{ .solid = Hsla.from(color) };
}

/// Encode diagonal slash dimensions using the same 0xffff multiplier and
/// truncation as GPUI's shader. Large dimensions wrap as unsigned arithmetic.
pub fn patternSlash(color: anytype, width: f32, interval: f32) Background {
    const scaled_width = saturate(u32, width * 255);
    const scaled_interval = saturate(u32, interval * 255);
    return .{
        .tag = .pattern_slash,
        .solid = Hsla.from(color),
        .gradient_angle_or_pattern_height = @floatFromInt(scaled_width *% 0xffff +% scaled_interval),
    };
}

pub fn checkerboard(color: anytype, size: f32) Background {
    return .{
        .tag = .checkerboard,
        .solid = Hsla.from(color),
        .gradient_angle_or_pattern_height = size,
    };
}

pub fn linearColorStop(color: anytype, percentage: f32) LinearColorStop {
    return .{ .color = Hsla.from(color), .percentage = percentage };
}

/// Angle is measured clockwise in degrees from up. Stops outside the unit
/// interval and reversed stops are retained for the renderer to resolve.
pub fn linearGradient(angle: f32, from: LinearColorStop, to: LinearColorStop) Background {
    return .{
        .tag = .linear_gradient,
        .gradient_angle_or_pattern_height = angle,
        .colors = .{ from, to },
    };
}

test "C renderer layout and numeric tags" {
    try testing.expectEqual(16, @sizeOf(Hsla));
    try testing.expectEqual(16, @sizeOf(Rgba));
    try testing.expectEqual(20, @sizeOf(LinearColorStop));
    try testing.expectEqual(72, @sizeOf(Background));
    try testing.expectEqual(4, @alignOf(Background));
    try testing.expectEqual(4, @offsetOf(Background, "color_space"));
    try testing.expectEqual(8, @offsetOf(Background, "solid"));
    try testing.expectEqual(24, @offsetOf(Background, "gradient_angle_or_pattern_height"));
    try testing.expectEqual(28, @offsetOf(Background, "colors"));
    try testing.expectEqual(68, @offsetOf(Background, "pad"));
    try testing.expectEqual(3, @backingInt(BackgroundTag.checkerboard));
}

test "deserialize GPUI short, long, padded and mixed-case colors" {
    const Case = struct { input: []const u8, expected: u32 };
    for ([_]Case{
        .{ .input = "#f09", .expected = 0xff0099ff },
        .{ .input = "#f09f", .expected = 0xff0099ff },
        .{ .input = "#f097", .expected = 0xff009977 },
        .{ .input = "#ff0099", .expected = 0xff0099ff },
        .{ .input = "#ff0099ff", .expected = 0xff0099ff },
        .{ .input = " #f5f5f5ff   ", .expected = 0xf5f5f5ff },
        .{ .input = "#DeAdbEeF", .expected = 0xdeadbeef },
        .{ .input = "\u{a0}\u{2003} #abc\u{3000}", .expected = 0xaabbccff },
        .{ .input = "#+A+1+F", .expected = 0x0a010fff },
    }) |case| {
        const value = try json.parseFromValue(Rgba, testing.allocator, .{ .string = case.input }, .{});
        defer value.deinit();
        try testing.expect(value.value.eql(rgba(case.expected)));
        try testing.expectEqual(case.expected, (try Hsla.parse(case.input)).toRgb().toU32());
    }
    try testing.expectEqual(0x123456ff, rgb(0xff123456).toU32());
}

test "malformed color inputs never truncate or split Unicode into components" {
    for ([_][]const u8{ "", "f09", "  ", "#", "#12", "#f0000", "#ff0099f", "##fff", "#xyz", "#12_345", "#000 00", "#é1", "😃#fff", "#ff\xff", "#ff0000ffx" }) |s| {
        try testing.expectError(error.InvalidColor, Rgba.parse(s));
    }
    try testing.expectError(error.InvalidCharacter, json.parseFromSlice(Rgba, testing.allocator, "\"#ggg\"", .{}));
    try testing.expectError(error.UnexpectedToken, json.parseFromSlice(Hsla, testing.allocator, "1", .{}));
}

test "JSON stores lowercase #rrggbbaa for RGBA and HSLA" {
    const parsed = try json.parseFromSlice(Rgba, testing.allocator, "\"\\u0023DeAdBeEf\"", .{});
    defer parsed.deinit();
    try testing.expectEqual(0xdeadbeef, parsed.value.toU32());
    try testing.expectFmt("\"#deadbeef\"", "{f}", .{json.fmt(parsed.value, .{})});
    try testing.expectFmt("\"#deadbeef\"", "{f}", .{json.fmt(parsed.value.toHsla(), .{})});
    try testing.expectFmt("rgba(0x000001ff)", "{f}", .{rgb(1)});
    try testing.expectFmt("hsla(180.00, 50.00%, 25.00%, 0.75)", "{f}", .{hsla(0.5, 0.5, 0.25, 0.75)});
    try testing.expectFmt("sRGB Oklab", "{f} {f}", .{ ColorSpace.srgb, ColorSpace.oklab });
}

test "HSLA hue weights agree with remainder across sectors and raw f32 exponents" {
    var prng = std.Random.DefaultPrng.init(0x8b6cef50);
    const rand = prng.random();
    for (0..32768) |i| {
        const h: f32 = switch (i) {
            0...12 => @as(f32, @floatFromInt(i)) - 6,
            13...8191 => rand.float(f32) * 6,
            else => @bitCast(rand.int(u32)),
        };
        const expected = 1 - @abs(@rem(h, 2) - 1);
        const actual = Hsla.hueWeight(h);
        if (std.math.isNan(expected)) {
            try testing.expect(std.math.isNan(actual));
        } else try testing.expectEqual(@as(u32, @bitCast(expected)), @as(u32, @bitCast(actual)));
    }
}

test "round trips through HSLA include extremes and all hue sectors" {
    for ([_]u32{ 0x3b82f6ff, 0x000001ff, 0xf5f5f5ff, 0x12345678, 0, 0xffffffff }) |hex| {
        try testing.expectEqual(hex, rgba(hex).toHsla().toRgb().toU32());
    }
    var prng = std.Random.DefaultPrng.init(0x25525);
    const rand = prng.random();
    for (0..8192) |_| {
        const hex = rand.int(u32);
        try testing.expectEqual(hex, rgba(hex).toHsla().toRgb().toU32());
    }
    try testing.expect(Hsla.randomOpaque(rand).isOpaque());
    const c = Hsla.random(rand);
    try testing.expect(c.a >= 0 and c.a <= 1);
    try testing.expectEqual(red().toRgb(), hsla(1, 1, 0.5, 1).toRgb());
}

test "hex saturates out-of-range channels and rounds to nearest" {
    const c: Rgba = .{ .r = 1.5, .g = -0.5, .b = 0, .a = 1 };
    try testing.expectEqual(0xff0000ff, c.toU32());
    const special: Rgba = .{ .r = std.math.inf(f32), .g = std.math.nan(f32), .b = 0.5, .a = -std.math.inf(f32) };
    try testing.expectEqual(0xff008000, special.toU32());
}

test "unpremultiply preserves white, swaps BGRA and handles zero alpha" {
    for (1..256) |a| {
        const alpha: u8 = @intCast(a);
        var pixel: [4]u8 = @splat(alpha);
        unpremultiply(&pixel);
        try testing.expectEqual([_]u8{ 255, 255, 255, alpha }, pixel);
    }
    var semi = [_]u8{ 127, 64, 32, 128, 66 };
    swapRgbaPaToBgra(&semi);
    try testing.expectEqual([_]u8{ 64, 127, 253, 128, 66 }, semi);
    var zero = [_]u8{ 10, 20, 30, 0 };
    swapRgbaPaToBgra(&zero);
    try testing.expectEqual([_]u8{ 30, 20, 10, 0 }, zero);
    var invalid = [_]u8{ 255, 255, 255, 1 };
    unpremultiply(&invalid);
    try testing.expectEqual([_]u8{ 255, 255, 255, 1 }, invalid);
}

test "alpha, opacity, fade and grayscale" {
    const c = rgba(0x3399ffcc);
    try testing.expectEqual(0.25, c.alpha(0.25).a);
    try testing.expectEqual(1, c.alpha(1.5).a);
    try testing.expectEqual(0, c.alpha(-0.5).a);
    try testing.expectApproxEqAbs(0.4, c.opacity(0.5).a, 1e-6);
    try testing.expectEqual(0.8, c.opacity(2).a);
    var h = hsla(0.7, 1, 0.5, 0.7);
    try testing.expectApproxEqAbs(0.112, h.opacity(0.16).a, 1e-6);
    try testing.expectEqual(hsla(0.7, 0, 0.5, 0.7), h.grayscale());
    h.fadeOut(0.5);
    try testing.expectEqual(0.35, h.a);
    h.fadeOut(-1);
    try testing.expectEqual(0.35, h.a);
    h.fadeOut(2);
    try testing.expect(h.isTransparent());
    try testing.expect(h.alpha(2).isOpaque());
    try testing.expectEqual(white(), opaqueGrey(1.2, 2));
    try testing.expectEqual(transparentBlack(), opaqueGrey(-1, -2));
}

test "blend preserves base alpha for partial overlays" {
    const base = red().alpha(0.25);
    try testing.expectEqual(base, base.blend(transparentWhite()));
    try testing.expectEqual(blue(), base.blend(blue()));
    const mix = base.blend(blue().alpha(0.5));
    try testing.expectEqual(0x80008040, mix.toRgb().toU32());
    try testing.expectEqual(0x008000ff, green().toRgb().toU32());
    try testing.expectEqual(0xffff00ff, yellow().toRgb().toU32());
    const b = base.toRgb();
    try testing.expectEqual(b, b.blend(white().alpha(0).toRgb()));
    try testing.expectEqual(black().toRgb(), b.blend(black().toRgb()));
}

test "HSLA has a total channel order while position equality canonicalizes zero" {
    const pos = transparentBlack();
    const neg = hsla(-0.0, 0, 0, 0);
    const nan = hsla(std.math.nan(f32), 0, 0, 0);
    try testing.expect(!pos.eql(neg));
    try testing.expectEqual(std.math.Order.lt, neg.order(pos));
    try testing.expectEqual(std.math.Order.gt, nan.order(white()));
    try testing.expectEqual(std.math.Order.eq, nan.order(nan));
    try testing.expect(nan.eql(nan));
    try testing.expectEqual(nan.hash(), nan.hash());
    try testing.expect(black().order(white()) == .lt);
    try testing.expect(white().order(red()) == .lt);
    try testing.expect(black().order(pos) == .gt);
    try testing.expect(linearColorStop(pos, -0.0).eql(linearColorStop(pos, 0)));
    try testing.expect(checkerboard(pos, -0.0).eql(checkerboard(pos, 0)));
}

test "solid, slash and checkerboard backgrounds" {
    const c = rgba(0xff0099ff).toHsla();
    var b = Background.from(c);
    try testing.expectEqual(BackgroundTag.solid, b.tag);
    try testing.expectEqual(c, b.asSolid().?);
    try testing.expect(b.eql(Background.from(c.toRgb())));
    try testing.expectEqual(c.opacity(0.5), b.opacity(0.5).solid);
    try testing.expect(!b.isTransparent());
    b.solid = transparentBlack();
    try testing.expect(b.isTransparent());
    const slash = patternSlash(blue(), 1, 0.5);
    try testing.expectEqual(BackgroundTag.pattern_slash, slash.tag);
    try testing.expectEqual(255 * 65535 + 127, slash.gradient_angle_or_pattern_height);
    try testing.expect(slash.asSolid() == null);
    try testing.expect(!slash.isTransparent());
    try testing.expect(slash.opacity(0).isTransparent());
    const check = checkerboard(rgb(0xffffff), 5);
    try testing.expectEqual(BackgroundTag.checkerboard, check.tag);
    try testing.expectEqual(5, check.gradient_angle_or_pattern_height);
    try testing.expect(check.opacity(0).isTransparent());
    try testing.expectFmt("Solid(hsla(0.00, 0.00%, 0.00%, 0.00))", "{f}", .{b});
}

test "two-stop linear gradient and interpolation color space" {
    const from = linearColorStop(rgba(0xff0099ff), 0);
    const to = linearColorStop(rgba(0x00ff99ff), 1);
    const b = linearGradient(90, from, to);
    try testing.expectEqual(BackgroundTag.linear_gradient, b.tag);
    try testing.expectEqual(ColorSpace.srgb, b.color_space);
    try testing.expectEqual(ColorSpace.oklab, b.colorSpace(.oklab).color_space);
    try testing.expect(!b.eql(b.colorSpace(.oklab)));
    try testing.expectEqual(from, b.colors[0]);
    try testing.expectEqual(to, b.colors[1]);
    try testing.expectEqual(from.opacity(0.5), b.opacity(0.5).colors[0]);
    try testing.expectEqual(to.opacity(0.5), b.opacity(0.5).colors[1]);
    try testing.expect(!b.isTransparent());
    try testing.expect(b.opacity(0).isTransparent());
    try testing.expect(!linearGradient(0, from.opacity(0), to).isTransparent());
    try testing.expect(!linearGradient(0, from, to.opacity(0)).isTransparent());
    try testing.expect(b.asSolid() == null);
}

test "background JSON names, schema and round trips" {
    const b = linearGradient(45, linearColorStop(red(), 0), linearColorStop(blue(), 1)).colorSpace(.oklab);
    const serialized =
        \\{"tag":"LinearGradient","color_space":"Oklab","solid":"#00000000","gradient_angle_or_pattern_height":45,"colors":[{"color":"#ff0000ff","percentage":0},{"color":"#0000ffff","percentage":1}],"pad":0}
    ;
    const parsed = try json.parseFromSlice(Background, testing.allocator, serialized, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.eql(b));
    const value = try json.parseFromSlice(json.Value, testing.allocator, serialized, .{});
    defer value.deinit();
    const parsed_value = try json.parseFromValue(Background, testing.allocator, value.value, .{});
    defer parsed_value.deinit();
    try testing.expect(parsed_value.value.eql(b));
    try testing.expectFmt("\"Srgb\"", "{f}", .{json.fmt(ColorSpace.srgb, .{})});
    try testing.expectFmt("\"LinearGradient\"", "{f}", .{json.fmt(b.tag, .{})});
    try testing.expectFmt("\"Checkerboard\"", "{f}", .{json.fmt(BackgroundTag.checkerboard, .{})});
    try testing.expectFmt("\"PatternSlash\"", "{f}", .{json.fmt(BackgroundTag.pattern_slash, .{})});
    try testing.expectError(error.InvalidEnumTag, json.parseFromSlice(ColorSpace, testing.allocator, "\"sRGB\"", .{}));
    try testing.expectError(error.MissingField, json.parseFromSlice(Background, testing.allocator, "{}", .{}));
    try testing.expectError(error.MissingField, json.parseFromSlice(LinearColorStop, testing.allocator, "{}", .{}));
    const schema = try json.parseFromSlice(json.Value, testing.allocator, Background.json_schema, .{});
    defer schema.deinit();
    try testing.expectEqual(6, schema.value.object.get("required").?.array.items.len);
    const buffer = try json.Stringify.valueAlloc(testing.allocator, b, .{});
    defer testing.allocator.free(buffer);
    const again = try json.parseFromSlice(Background, testing.allocator, buffer, .{});
    defer again.deinit();
    try testing.expect(again.value.eql(b));
}

test "Hsla.opaqueStrategy and arbitrary respect color bounds, replay and shrinking" {
    const property = @import("property_test/strategy.zig");
    const Check = struct {
        fn accepts(_: *anyopaque) !bool {
            return true;
        }
    };
    var generator = property.Generator.init(testing.allocator, 29);
    var replay = property.Generator.init(testing.allocator, 29);
    var translucent = false;
    for (0..128) |_| {
        const solid_sample = try generator.draw(Hsla.opaqueStrategy());
        const value = try generator.draw(property.arbitrary(Hsla));
        try testing.expectEqual(solid_sample, try replay.draw(Hsla.opaqueStrategy()));
        try testing.expectEqual(value, try replay.draw(property.arbitrary(Hsla)));
        try testing.expectEqual(1, solid_sample.a);
        for ([_]f32{ solid_sample.h, solid_sample.s, solid_sample.l, value.h, value.s, value.l, value.a }) |component|
            try testing.expect(component >= 0 and component <= 1);
        translucent = translucent or (value.a > 0 and value.a < 1);
    }
    try testing.expect(translucent);

    var candidate = hsla(0.25, 0.5, 0.75, 1);
    var shrinker = property.Shrinker{
        .arena = testing.allocator,
        .io = testing.io,
        .budget = 4,
        .timeout = .zero,
        .started = .now(testing.io, .awake),
        .context = &candidate,
        .evaluate = Check.accepts,
    };
    try shrinker.reduce(Hsla.opaqueStrategy(), &candidate);
    try testing.expectEqual(Hsla.black(), candidate);
    try testing.expectEqual(3, shrinker.accepted);
    try shrinker.reduce(property.arbitrary(Hsla), &candidate);
    try testing.expectEqual(Hsla{}, candidate);
    try testing.expectEqual(4, shrinker.accepted);
}
