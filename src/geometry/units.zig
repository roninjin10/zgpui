//! Scalar units for layout, graphics and device coordinates. Physical pixel
//! conversions use the same rounding and saturation rules as GPUI.
const std = @import("std");
const math = std.math;
const json = std.json;
const Writer = std.Io.Writer;

pub const Pixels = Unit(.pixels);
pub const ScaledPixels = Unit(.scaled);
pub const DevicePixels = Unit(.device);
pub const PrecisePixels = Unit(.precise);
pub const Rems = Unit(.rems);
pub const Radians = Unit(.radians);
pub const Percentage = Unit(.percentage);

pub const px = Pixels.init;
pub const rems = Rems.init;
pub const radians = Radians.init;

pub fn degrees(value: f32) Radians {
    return radians(value * @as(f32, math.pi / 180.0));
}

pub fn gradians(value: f32) Radians {
    return turns(value / 400.0);
}

/// Preserves both the sign and the number of revolutions.
pub fn turns(value: f32) Radians {
    return radians(value * math.tau);
}

/// Legacy angle representation. Prefer turns for new code.
pub fn percentage(value: f32) Percentage {
    std.debug.assert(value >= 0 and value <= 1);
    return .init(value);
}

/// Normalize signed zero while preserving each NaN payload.
pub fn canonicalFloatBits(value: f32) u32 {
    return if (value == 0) 0 else @bitCast(value);
}

fn orderedBits(value: f32) u32 {
    const raw = canonicalFloatBits(value);
    const sign = 1 << 31;
    return if (raw & sign != 0) ~raw else raw | sign;
}

/// Total order for layout coordinates, including NaNs and signed zero.
pub fn canonicalFloatCmp(a: f32, b: f32) math.Order {
    return math.order(orderedBits(a), orderedBits(b));
}

/// Rust float-to-int casts truncate toward zero and saturate at the bounds.
/// Comparing in the source format also handles the non-representable i32 max.
fn saturate(comptime Int: type, value: anytype) Int {
    const Float = @TypeOf(value);
    if (math.isNan(value)) return 0;
    if (value >= @as(Float, @floatFromInt(math.maxInt(Int)))) return math.maxInt(Int);
    if (value <= @as(Float, @floatFromInt(math.minInt(Int)))) return math.minInt(Int);
    return @intFromFloat(value);
}

pub fn numberAs(comptime T: type, value: anytype) T {
    const Source = @TypeOf(value);
    if (Source == T) return value;
    return switch (@typeInfo(T)) {
        .float => switch (@typeInfo(Source)) {
            .int, .comptime_int => @floatFromInt(value),
            .float, .comptime_float => @floatCast(value),
            else => @compileError("expected a numeric factor, got " ++ @typeName(Source)),
        },
        .int => switch (@typeInfo(Source)) {
            .int, .comptime_int => @intCast(value),
            .float => saturate(T, value),
            .comptime_float => saturate(T, @as(f64, value)),
            else => @compileError("expected an integer factor"),
        },
        else => @compileError("expected numeric destination"),
    };
}

pub const ParseError = error{ InvalidUnit, InvalidNumber };

/// The Zig float parser also accepts hex and digit separators. The Rust
/// parser used by GPUI accepts neither for these unit strings.
pub fn parseNumber(input: []const u8, suffix: []const u8) ParseError!f32 {
    if (!std.mem.endsWith(u8, input, suffix)) return error.InvalidUnit;
    const number = input[0 .. input.len - suffix.len];
    if (std.mem.findAny(u8, number, "_xX") != null) return error.InvalidNumber;
    return std.fmt.parseFloat(f32, number) catch error.InvalidNumber;
}

const Kind = enum { pixels, scaled, device, precise, rems, radians, percentage };

fn Unit(comptime kind: Kind) type {
    const Scalar = switch (kind) {
        .device => i32,
        .precise => f64,
        else => f32,
    };
    const canonical = kind == .pixels or kind == .scaled;
    const suffix = switch (kind) {
        .pixels, .precise => "px",
        .scaled => "px (scaled)",
        .device => " px (device)",
        .rems => "rem",
        .radians => "rad",
        .percentage => "",
    };

    return extern struct {
        const Self = @This();
        value: Scalar = 0,

        pub const ZERO: Self = .{};
        pub const json_schema = @import("json.zig").schema(Scalar);
        pub const MAX: Self = .init(if (Scalar == i32) math.maxInt(i32) else math.floatMax(Scalar));
        pub const MIN: Self = .init(if (Scalar == i32) math.minInt(i32) else -math.floatMax(Scalar));

        pub fn init(value: Scalar) Self {
            return .{ .value = value };
        }

        /// Convert a number or one of the explicitly compatible units.
        /// A scaled pixel becomes a device pixel by rounding *up*.
        pub fn from(value: anytype) Self {
            const T = @TypeOf(value);
            if (T == Self) return value;
            if (kind == .device) {
                if (T == ScaledPixels) return .init(saturate(i32, @ceil(value.value)));
                if (T == u32 or T == u64 or T == usize) return .init(@bitCast(@as(u32, @truncate(value))));
            }
            if ((kind == .scaled and T == DevicePixels) or
                (kind == .pixels and T == PrecisePixels) or
                (kind == .precise and T == Pixels)) return .init(numberAs(Scalar, value.value));
            if (kind == .radians and T == Percentage) return turns(value.value);
            return .init(numberAs(Scalar, value));
        }

        pub fn parse(input: []const u8) ParseError!Self {
            if (kind != .pixels and kind != .rems) @compileError("expected Pixels or Rems");
            return .init(try parseNumber(input, suffix));
        }

        pub fn isZero(self: Self) bool {
            return self.value == 0;
        }

        pub fn eql(self: Self, other: Self) bool {
            if (canonical) return self.bits() == other.bits();
            return self.value == other.value;
        }

        pub fn bits(self: Self) u32 {
            if (!canonical) @compileError("only floating pixel coordinates have canonical bits");
            return canonicalFloatBits(self.value);
        }

        pub fn hash(self: Self) u64 {
            const key = if (canonical) self.bits() else if (self.value == 0) @as(Scalar, 0) else self.value;
            return std.hash.Wyhash.hash(0, std.mem.asBytes(&key));
        }

        pub fn cmp(self: Self, other: Self) math.Order {
            if (canonical) return canonicalFloatCmp(self.value, other.value);
            return math.order(self.value, other.value);
        }

        pub fn max(self: Self, other: Self) Self {
            if (!canonical) return .init(@max(self.value, other.value));
            return if (self.cmp(other) == .gt) self else other;
        }

        pub fn min(self: Self, other: Self) Self {
            if (!canonical) return .init(@min(self.value, other.value));
            return if (self.cmp(other) == .gt) other else self;
        }

        pub fn clamp(self: Self, lower: Self, upper: Self) Self {
            if (!canonical) return .init(math.clamp(self.value, lower.value, upper.value));
            std.debug.assert(lower.cmp(upper) != .gt);
            return self.max(lower).min(upper);
        }

        pub fn add(self: Self, other: Self) Self {
            return .init(self.value + other.value);
        }

        pub fn sub(self: Self, other: Self) Self {
            return .init(self.value - other.value);
        }

        pub fn addAssign(self: *Self, rhs: Self) void {
            self.* = self.add(rhs);
        }

        pub fn subAssign(self: *Self, rhs: Self) void {
            self.* = self.sub(rhs);
        }

        pub fn neg(self: Self) Self {
            return .init(-self.value);
        }

        pub fn mul(self: Self, factor: anytype) if (kind == .rems and @TypeOf(factor) == Pixels) Pixels else Self {
            if (kind == .rems and @TypeOf(factor) == Pixels) return px(self.value * factor.value);
            return .init(self.value * numberAs(Scalar, factor));
        }

        /// Dividing two distances gives a ratio. Dividing by a number
        /// preserves the unit, including truncation for device pixels.
        pub fn div(self: Self, divisor: anytype) if (@TypeOf(divisor) == Self) Scalar else Self {
            if (@TypeOf(divisor) == Self) {
                if (Scalar == i32) return @divTrunc(self.value, divisor.value);
                return self.value / divisor.value;
            }
            const amount = numberAs(Scalar, divisor);
            if (Scalar == i32) return .init(@divTrunc(self.value, amount));
            return .init(self.value / amount);
        }

        pub fn mulAssign(self: *Self, factor: anytype) void {
            self.* = self.mul(factor);
        }

        /// GPUI's distance /= distance stores the ratio in the original
        /// wrapper, while distance / distance returns a bare scalar.
        pub fn divAssign(self: *Self, divisor: anytype) void {
            if (@TypeOf(divisor) == Self) {
                self.* = .init(self.div(divisor));
            } else {
                self.* = self.div(divisor);
            }
        }

        pub fn remAssign(self: *Self, divisor: Self) void {
            self.* = self.rem(divisor);
        }

        pub fn half(self: Self) Self {
            return self.div(2);
        }

        pub fn rem(self: Self, rhs: Self) Self {
            return .init(@rem(self.value, rhs.value));
        }

        pub fn sum(values: []const Self) Self {
            var total = ZERO;
            for (values) |value| total = total.add(value);
            return total;
        }

        pub fn floor(self: Self) Self {
            return .init(@floor(self.value));
        }

        pub fn round(self: Self) Self {
            return .init(@round(self.value));
        }

        pub fn ceil(self: Self) Self {
            return .init(@ceil(self.value));
        }

        pub fn roundToHundredth(self: Self) Self {
            return .init(@round(self.value * 100) / 100);
        }

        pub fn pow(self: Self, exponent: Scalar) Self {
            return .init(math.pow(Scalar, self.value, exponent));
        }

        pub fn abs(self: Self) Self {
            return .from(@abs(self.value));
        }

        /// The sign of -0.0 is negative. NaN propagates.
        pub fn signum(self: Self) Scalar {
            if (math.isNan(self.value)) return self.value;
            return math.copysign(@as(Scalar, 1), self.value);
        }

        pub fn asF32(self: Self) f32 {
            return numberAs(f32, self.value);
        }

        pub fn toF64(self: Self) f64 {
            return numberAs(f64, self.value);
        }

        pub fn toI32(self: Self) i32 {
            return numberAs(i32, self.value);
        }

        pub fn toU32(self: Self) u32 {
            if (kind == .device) return @bitCast(self.value);
            return saturate(u32, self.value);
        }

        pub fn toU64(self: Self) u64 {
            if (kind == .device) return @bitCast(@as(i64, self.value));
            return saturate(u64, self.value);
        }

        pub fn toUsize(self: Self) usize {
            if (kind == .device) return @truncate(self.toU64());
            return saturate(usize, self.value);
        }

        pub fn toBytes(self: Self, bytes_per_pixel: u8) u32 {
            if (kind != .device) @compileError("a byte count needs device pixels");
            return self.toU32() * bytes_per_pixel;
        }

        pub fn scale(self: Self, factor: f32) ScaledPixels {
            if (kind != .pixels) @compileError("only logical pixels have a display scale");
            return .init(self.value * factor);
        }

        /// Convert a logical coordinate to the nearest device pixel.
        pub fn toDevicePixels(self: Self, factor: f32) DevicePixels {
            return .init(self.scale(factor).round().toI32());
        }

        /// Convert a logical distance using the window's current rem size.
        /// Mirrors Rems::from_pixels in GPUI window.rs without importing Window.
        pub fn fromPixels(length: Pixels, window: anytype) Self {
            if (kind != .rems) @compileError("fromPixels requires Rems");
            const info = @typeInfo(@TypeOf(window));
            if (info != .pointer or info.pointer.size != .one)
                @compileError("expected a pointer to a window");
            const borrowed: *const info.pointer.child = window;
            const rem_size: Pixels = borrowed.remSize();
            return .init(length.div(rem_size));
        }

        pub fn toPixels(self: Self, base: if (kind == .rems) Pixels else f32) Pixels {
            if (kind == .rems) return self.mul(base);
            if (kind == .device or kind == .scaled) return px(self.asF32() / base);
            @compileError("expected Rems, DevicePixels or ScaledPixels");
        }

        pub fn format(self: Self, writer: *Writer) Writer.Error!void {
            if (Scalar != i32 and math.isNan(self.value)) return writer.writeAll("NaN" ++ suffix);
            try writer.print("{d}" ++ suffix, .{self.value});
        }

        pub fn jsonStringify(self: Self, out: *json.Stringify) json.Stringify.Error!void {
            if (Scalar != i32 and !math.isFinite(self.value)) return out.write(null);
            try out.write(self.value);
        }

        pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: json.ParseOptions) json.ParseError(@TypeOf(source.*))!Self {
            if (try source.peekNextTokenType() != .number) return error.UnexpectedToken;
            return .init(try json.innerParse(Scalar, allocator, source, options));
        }

        pub fn jsonParseFromValue(allocator: std.mem.Allocator, source: json.Value, options: json.ParseOptions) json.ParseFromValueError!Self {
            switch (source) {
                .integer, .float, .number_string => return .init(try json.innerParseFromValue(Scalar, allocator, source, options)),
                else => return error.UnexpectedToken,
            }
        }
    };
}

test "Rems.fromPixels borrows the current logical rem size" {
    const Window = struct {
        size: Pixels,
        pub fn remSize(self: *const @This()) Pixels {
            return self.size;
        }
    };
    var window = Window{ .size = px(16) };
    const same: *const Window = &window;
    try std.testing.expectEqual(rems(-1.5), Rems.fromPixels(px(-24), &window));
    window.size = px(12.5);
    try std.testing.expectEqual(rems(2), Rems.fromPixels(px(25), same));
    try std.testing.expectEqual(px(6.25), Rems.fromPixels(px(6.25), same).toPixels(window.size));
}
