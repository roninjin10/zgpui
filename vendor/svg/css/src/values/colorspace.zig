// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Converting a color from one space to another: CSS Color 4 §11.
//!
//! Every space is reached through XYZ relative to D65, except where two
//! spaces are one space written two ways -- sRGB, HSL and HWB; Lab and LCH;
//! Oklab and OkLCh -- which convert directly, so that a round trip between
//! them is exact rather than two matrix products' worth of rounding away.
//!
//! The matrices, white points and transfer functions are the ones in Color
//! 4's "Sample code for color conversions", copied rather than derived: they
//! are written there as rational fractions or to 64-bit precision, and
//! agreeing with them digit for digit is what makes this agree with every
//! other implementation that did the same.

const std = @import("std");
const testing = std.testing;

const color = @import("color.zig");
const Space = color.Space;
const Absolute = color.Absolute;

const V = [3]f64;
const M = [3][3]f64;

/// `c` in `to`, with its alpha unchanged.
///
/// A missing component is read as zero, which is what Color 4 §4.4 says
/// every use but interpolation does with one. A hue that comes out
/// *powerless* -- any hue of a gray -- comes back missing, which is what
/// interpolation needs to know about it (§13.3), and which reads as zero
/// everywhere else.
pub fn convert(c: Absolute, to: Space) Absolute {
    if (c.space == to) return c;
    const from = zeroed(c);
    const out: [3]?f64 = if (family(c.space) != null and family(c.space) == family(to))
        within(c.space, from, to)
    else
        fromXyz(to, toXyz(c.space, from));
    return .{
        .space = to,
        .components = out,
        .alpha = c.alpha,
        .legacy = c.legacy and family(to) == .srgb,
    };
}

fn zeroed(c: Absolute) V {
    return .{ c.components[0] orelse 0, c.components[1] orelse 0, c.components[2] orelse 0 };
}

/// Spaces that are one space written more than one way.
const Family = enum { srgb, lab, oklab };

fn family(s: Space) ?Family {
    return switch (s) {
        .srgb, .hsl, .hwb => .srgb,
        .lab, .lch => .lab,
        .oklab, .oklch => .oklab,
        else => null,
    };
}

/// Between two spaces of one family, without the detour through XYZ.
fn within(from: Space, v: V, to: Space) [3]?f64 {
    return switch (family(from).?) {
        .srgb => fromSrgb(to, toSrgb(from, v)),
        .lab, .oklab => switch (to) {
            .lab, .oklab => polarToRect(v),
            .lch => rectToPolar(v, lch_powerless),
            .oklch => rectToPolar(v, oklch_powerless),
            else => unreachable,
        },
    };
}

fn toSrgb(from: Space, v: V) V {
    return switch (from) {
        .srgb => v,
        .hsl => hslToRgb(v),
        .hwb => hwbToRgb(v),
        else => unreachable,
    };
}

fn fromSrgb(to: Space, rgb: V) [3]?f64 {
    return switch (to) {
        .srgb => some(rgb),
        .hsl => rgbToHsl(rgb),
        .hwb => rgbToHwb(rgb),
        else => unreachable,
    };
}

fn some(v: V) [3]?f64 {
    return .{ v[0], v[1], v[2] };
}

// -- through XYZ -------------------------------------------------------------

/// XYZ relative to D65.
fn toXyz(from: Space, v: V) V {
    return switch (from) {
        .srgb => mul(srgb_to_xyz, linSrgb(v)),
        .hsl => mul(srgb_to_xyz, linSrgb(hslToRgb(v))),
        .hwb => mul(srgb_to_xyz, linSrgb(hwbToRgb(v))),
        .srgb_linear => mul(srgb_to_xyz, v),
        .display_p3 => mul(p3_to_xyz, linSrgb(v)),
        .display_p3_linear => mul(p3_to_xyz, v),
        .a98_rgb => mul(a98_to_xyz, map(v, linA98)),
        .prophoto_rgb => mul(d50_to_d65, mul(prophoto_to_xyz_d50, map(v, linProPhoto))),
        .rec2020 => mul(rec2020_to_xyz, map(v, lin2020)),
        .xyz_d65 => v,
        .xyz_d50 => mul(d50_to_d65, v),
        .lab => mul(d50_to_d65, labToXyzD50(v)),
        .lch => mul(d50_to_d65, labToXyzD50(polarToRectV(v))),
        .oklab => oklabToXyz(v),
        .oklch => oklabToXyz(polarToRectV(v)),
    };
}

fn fromXyz(to: Space, xyz: V) [3]?f64 {
    return switch (to) {
        .srgb => some(gamSrgb(mul(xyz_to_srgb, xyz))),
        .hsl => rgbToHsl(gamSrgb(mul(xyz_to_srgb, xyz))),
        .hwb => rgbToHwb(gamSrgb(mul(xyz_to_srgb, xyz))),
        .srgb_linear => some(mul(xyz_to_srgb, xyz)),
        .display_p3 => some(gamSrgb(mul(xyz_to_p3, xyz))),
        .display_p3_linear => some(mul(xyz_to_p3, xyz)),
        .a98_rgb => some(map(mul(xyz_to_a98, xyz), gamA98)),
        .prophoto_rgb => some(map(mul(xyz_d50_to_prophoto, mul(d65_to_d50, xyz)), gamProPhoto)),
        .rec2020 => some(map(mul(xyz_to_rec2020, xyz), gam2020)),
        .xyz_d65 => some(xyz),
        .xyz_d50 => some(mul(d65_to_d50, xyz)),
        .lab => some(xyzD50ToLab(mul(d65_to_d50, xyz))),
        .lch => rectToPolar(xyzD50ToLab(mul(d65_to_d50, xyz)), lch_powerless),
        .oklab => some(xyzToOklab(xyz)),
        .oklch => rectToPolar(xyzToOklab(xyz), oklch_powerless),
    };
}

fn mul(m: M, v: V) V {
    var out: V = undefined;
    for (m, 0..) |row, i| out[i] = row[0] * v[0] + row[1] * v[1] + row[2] * v[2];
    return out;
}

fn map(v: V, f: fn (f64) f64) V {
    return .{ f(v[0]), f(v[1]), f(v[2]) };
}

/// A power that keeps the sign, which every extended transfer function
/// below is: negative values are reflected rather than refused.
fn signedPow(x: f64, e: f64) f64 {
    return std.math.copysign(std.math.pow(f64, @abs(x), e), x);
}

// -- transfer functions ------------------------------------------------------

fn linSrgbOne(x: f64) f64 {
    if (@abs(x) <= 0.04045) return x / 12.92;
    return std.math.sign(x) * std.math.pow(f64, (@abs(x) + 0.055) / 1.055, 2.4);
}

fn gamSrgbOne(x: f64) f64 {
    if (@abs(x) > 0.0031308) return std.math.sign(x) * (1.055 * std.math.pow(f64, @abs(x), 1.0 / 2.4) - 0.055);
    return 12.92 * x;
}

fn linSrgb(v: V) V {
    return map(v, linSrgbOne);
}

fn gamSrgb(v: V) V {
    return map(v, gamSrgbOne);
}

fn linA98(x: f64) f64 {
    return signedPow(x, 563.0 / 256.0);
}

fn gamA98(x: f64) f64 {
    return signedPow(x, 256.0 / 563.0);
}

fn linProPhoto(x: f64) f64 {
    if (@abs(x) <= 16.0 / 512.0) return x / 16;
    return signedPow(x, 1.8);
}

fn gamProPhoto(x: f64) f64 {
    if (@abs(x) >= 1.0 / 512.0) return signedPow(x, 1.0 / 1.8);
    return 16 * x;
}

fn lin2020(x: f64) f64 {
    return signedPow(x, 2.4);
}

fn gam2020(x: f64) f64 {
    return signedPow(x, 1.0 / 2.4);
}

// -- the matrices ------------------------------------------------------------

const srgb_to_xyz: M = .{
    .{ 506752.0 / 1228815.0, 87881.0 / 245763.0, 12673.0 / 70218.0 },
    .{ 87098.0 / 409605.0, 175762.0 / 245763.0, 12673.0 / 175545.0 },
    .{ 7918.0 / 409605.0, 87881.0 / 737289.0, 1001167.0 / 1053270.0 },
};

const xyz_to_srgb: M = .{
    .{ 12831.0 / 3959.0, -329.0 / 214.0, -1974.0 / 3959.0 },
    .{ -851781.0 / 878810.0, 1648619.0 / 878810.0, 36519.0 / 878810.0 },
    .{ 705.0 / 12673.0, -2585.0 / 12673.0, 705.0 / 667.0 },
};

const p3_to_xyz: M = .{
    .{ 608311.0 / 1250200.0, 189793.0 / 714400.0, 198249.0 / 1000160.0 },
    .{ 35783.0 / 156275.0, 247089.0 / 357200.0, 198249.0 / 2500400.0 },
    .{ 0.0, 32229.0 / 714400.0, 5220557.0 / 5000800.0 },
};

const xyz_to_p3: M = .{
    .{ 446124.0 / 178915.0, -333277.0 / 357830.0, -72051.0 / 178915.0 },
    .{ -14852.0 / 17905.0, 63121.0 / 35810.0, 423.0 / 17905.0 },
    .{ 11844.0 / 330415.0, -50337.0 / 660830.0, 316169.0 / 330415.0 },
};

/// ProPhoto's white is D50, so its matrices are to and from D50 XYZ.
const prophoto_to_xyz_d50: M = .{
    .{ 0.79776664490064230, 0.13518129740053308, 0.03134773412839220 },
    .{ 0.28807482881940130, 0.71183523424187300, 0.00008993693872564 },
    .{ 0.00000000000000000, 0.00000000000000000, 0.82510460251046020 },
};

const xyz_d50_to_prophoto: M = .{
    .{ 1.34578688164715830, -0.25557208737979464, -0.05110186497554526 },
    .{ -0.54463070512490190, 1.50824774284514680, 0.02052744743642139 },
    .{ 0.00000000000000000, 0.00000000000000000, 1.21196754563894520 },
};

const a98_to_xyz: M = .{
    .{ 573536.0 / 994567.0, 263643.0 / 1420810.0, 187206.0 / 994567.0 },
    .{ 591459.0 / 1989134.0, 6239551.0 / 9945670.0, 374412.0 / 4972835.0 },
    .{ 53769.0 / 1989134.0, 351524.0 / 4972835.0, 4929758.0 / 4972835.0 },
};

const xyz_to_a98: M = .{
    .{ 1829569.0 / 896150.0, -506331.0 / 896150.0, -308931.0 / 896150.0 },
    .{ -851781.0 / 878810.0, 1648619.0 / 878810.0, 36519.0 / 878810.0 },
    .{ 16779.0 / 1248040.0, -147721.0 / 1248040.0, 1266979.0 / 1248040.0 },
};

const rec2020_to_xyz: M = .{
    .{ 63426534.0 / 99577255.0, 20160776.0 / 139408157.0, 47086771.0 / 278816314.0 },
    .{ 26158966.0 / 99577255.0, 472592308.0 / 697040785.0, 8267143.0 / 139408157.0 },
    .{ 0.0, 19567812.0 / 697040785.0, 295819943.0 / 278816314.0 },
};

const xyz_to_rec2020: M = .{
    .{ 30757411.0 / 17917100.0, -6372589.0 / 17917100.0, -4539589.0 / 17917100.0 },
    .{ -19765991.0 / 29648200.0, 47925759.0 / 29648200.0, 467509.0 / 29648200.0 },
    .{ 792561.0 / 44930125.0, -1921689.0 / 44930125.0, 42328811.0 / 44930125.0 },
};

/// Bradford chromatic adaptation.
const d65_to_d50: M = .{
    .{ 1.0479297925449969, 0.022946870601609652, -0.05019226628920524 },
    .{ 0.02962780877005599, 0.9904344267538799, -0.017073799063418826 },
    .{ -0.009243040646204504, 0.015055191490298152, 0.7518742814281371 },
};

const d50_to_d65: M = .{
    .{ 0.955473421488075, -0.02309845494876471, 0.06325924320057072 },
    .{ -0.0283697093338637, 1.0099953980813041, 0.021041441191917323 },
    .{ 0.012314014864481998, -0.020507649298898964, 1.330365926242124 },
};

const d50_white: V = .{ 0.3457 / 0.3585, 1.0, (1.0 - 0.3457 - 0.3585) / 0.3585 };

// -- Lab and Oklab -----------------------------------------------------------

const lab_epsilon = 216.0 / 24389.0;
const lab_kappa = 24389.0 / 27.0;

fn xyzD50ToLab(xyz: V) V {
    var f: V = undefined;
    for (xyz, d50_white, 0..) |value, white, i| {
        const scaled = value / white;
        f[i] = if (scaled > lab_epsilon) std.math.cbrt(scaled) else (lab_kappa * scaled + 16) / 116;
    }
    return .{ 116 * f[1] - 16, 500 * (f[0] - f[1]), 200 * (f[1] - f[2]) };
}

fn labToXyzD50(lab: V) V {
    const f1 = (lab[0] + 16) / 116;
    const f0 = lab[1] / 500 + f1;
    const f2 = f1 - lab[2] / 200;
    const xyz: V = .{
        if (f0 * f0 * f0 > lab_epsilon) f0 * f0 * f0 else (116 * f0 - 16) / lab_kappa,
        if (lab[0] > lab_kappa * lab_epsilon) std.math.pow(f64, (lab[0] + 16) / 116, 3) else lab[0] / lab_kappa,
        if (f2 * f2 * f2 > lab_epsilon) f2 * f2 * f2 else (116 * f2 - 16) / lab_kappa,
    };
    return .{ xyz[0] * d50_white[0], xyz[1] * d50_white[1], xyz[2] * d50_white[2] };
}

const xyz_to_lms: M = .{
    .{ 0.8190224379967030, 0.3619062600528904, -0.1288737815209879 },
    .{ 0.0329836539323885, 0.9292868615863434, 0.0361446663506424 },
    .{ 0.0481771893596242, 0.2642395317527308, 0.6335478284694309 },
};

const lms_to_oklab: M = .{
    .{ 0.2104542683093140, 0.7936177747023054, -0.0040720430116193 },
    .{ 1.9779985324311684, -2.4285922420485799, 0.4505937096174110 },
    .{ 0.0259040424655478, 0.7827717124575296, -0.8086757549230774 },
};

const lms_to_xyz: M = .{
    .{ 1.2268798758459243, -0.5578149944602171, 0.2813910456659647 },
    .{ -0.0405757452148008, 1.1122868032803170, -0.0717110580655164 },
    .{ -0.0763729366746601, -0.4214933324022432, 1.5869240198367816 },
};

const oklab_to_lms: M = .{
    .{ 1.0000000000000000, 0.3963377773761749, 0.2158037573099136 },
    .{ 1.0000000000000000, -0.1055613458156586, -0.0638541728258133 },
    .{ 1.0000000000000000, -0.0894841775298119, -1.2914855480194092 },
};

fn xyzToOklab(xyz: V) V {
    // A sign-matched cube root, which `std.math.cbrt` is -- the sample code
    // warns against a general power function here, which would make a
    // negative LMS value a NaN.
    return mul(lms_to_oklab, map(mul(xyz_to_lms, xyz), cbrt));
}

fn cbrt(x: f64) f64 {
    return std.math.cbrt(x);
}

fn oklabToXyz(lab: V) V {
    const lms = mul(oklab_to_lms, lab);
    return mul(lms_to_xyz, .{ lms[0] * lms[0] * lms[0], lms[1] * lms[1] * lms[1], lms[2] * lms[2] * lms[2] });
}

/// Below this chroma a hue says nothing, and comes back missing.
const lch_powerless = 0.0015;
const oklch_powerless = 0.000004;

fn rectToPolar(v: V, powerless: f64) [3]?f64 {
    const chroma = @sqrt(v[1] * v[1] + v[2] * v[2]);
    var hue = std.math.atan2(v[2], v[1]) * 180 / std.math.pi;
    if (hue < 0) hue += 360;
    return .{ v[0], chroma, if (chroma <= powerless) null else hue };
}

fn polarToRectV(v: V) V {
    const h = v[2] * std.math.pi / 180;
    return .{ v[0], v[1] * @cos(h), v[1] * @sin(h) };
}

fn polarToRect(v: V) [3]?f64 {
    return some(polarToRectV(v));
}

// -- HSL and HWB -------------------------------------------------------------

/// Hue in degrees, saturation and lightness out of 100: Color 4 §7.1.
pub fn hslToRgb(v: V) V {
    const sat = v[1] / 100;
    const light = v[2] / 100;
    const a = sat * @min(light, 1 - light);
    var out: V = undefined;
    for ([_]f64{ 0, 8, 4 }, 0..) |n, i| {
        const k = @mod(n + v[0] / 30, 12);
        out[i] = light - a * @max(-1, @min(@min(k - 3, 9 - k), 1));
    }
    return out;
}

/// Color 4 §7.2.
fn rgbToHsl(rgb: V) [3]?f64 {
    const max = @max(rgb[0], @max(rgb[1], rgb[2]));
    const min = @min(rgb[0], @min(rgb[1], rgb[2]));
    const light = (min + max) / 2;
    const d = max - min;
    var hue: ?f64 = null;
    var sat: f64 = 0;
    if (d != 0) {
        sat = if (light == 0 or light == 1) 0 else (max - light) / @min(light, 1 - light);
        hue = hueOf(rgb, max, d);
    }
    // Very far out of gamut, saturation can come out negative: turn the
    // hue half round and take its size, as the sample code does.
    if (sat < 0) {
        if (hue) |h| hue = h + 180;
        sat = @abs(sat);
    }
    if (hue) |h| if (h >= 360) {
        hue = h - 360;
    };
    if (sat <= 1.0 / 100000.0) hue = null;
    return .{ hue, sat * 100, light * 100 };
}

fn hueOf(rgb: V, max: f64, d: f64) f64 {
    const h: f64 = if (max == rgb[0])
        (rgb[1] - rgb[2]) / d + @as(f64, if (rgb[1] < rgb[2]) 6 else 0)
    else if (max == rgb[1])
        (rgb[2] - rgb[0]) / d + 2
    else
        (rgb[0] - rgb[1]) / d + 4;
    return h * 60;
}

/// Hue in degrees, whiteness and blackness out of 100: Color 4 §8.1.
pub fn hwbToRgb(v: V) V {
    const white = v[1] / 100;
    const black = v[2] / 100;
    if (white + black >= 1) {
        const gray = white / (white + black);
        return .{ gray, gray, gray };
    }
    var rgb = hslToRgb(.{ v[0], 100, 50 });
    for (&rgb) |*c| c.* = c.* * (1 - white - black) + white;
    return rgb;
}

/// Color 4 §8.2.
fn rgbToHwb(rgb: V) [3]?f64 {
    const max = @max(rgb[0], @max(rgb[1], rgb[2]));
    const min = @min(rgb[0], @min(rgb[1], rgb[2]));
    const d = max - min;
    var hue: ?f64 = if (d != 0) hueOf(rgb, max, d) else null;
    if (hue) |h| if (h >= 360) {
        hue = h - 360;
    };
    const white = min;
    const black = 1 - max;
    if (white + black >= 1 - 1.0 / 100000.0) hue = null;
    return .{ hue, white * 100, black * 100 };
}

// -- gamut mapping -----------------------------------------------------------

/// The space whose gamut `dest` shows: HSL and HWB are sRGB's.
fn gamutOf(dest: Space) ?Space {
    return switch (dest) {
        .hsl, .hwb => .srgb,
        else => if (dest.isBounded()) dest else null,
    };
}

/// How far outside 0 to 1 a component may be and still count as inside.
/// A color converted there and back picks up rounding far smaller than
/// this, and a color that far out is not one anybody could see.
const gamut_epsilon = 1e-6;

/// Whether `c` can be shown in `dest` as it is. XYZ, Lab and the rest have
/// no edge, so everything is inside them.
pub fn inGamut(c: Absolute, dest: Space) bool {
    const bounded = gamutOf(dest) orelse return true;
    const there = convert(c, bounded);
    for (there.components) |maybe| {
        const v = maybe orelse 0;
        if (!(v >= -gamut_epsilon and v <= 1 + gamut_epsilon)) return false;
    }
    return true;
}

/// `c` in `dest`, each component clamped into 0 to 1.
fn clip(c: Absolute, dest: Space) Absolute {
    var there = convert(c, dest);
    for (&there.components) |*maybe| {
        const v = maybe.* orelse 0;
        // A NaN from a color of absurd size becomes zero rather than
        // surviving the clamp.
        maybe.* = if (std.math.isNan(v)) 0 else std.math.clamp(v, 0, 1);
    }
    return there;
}

/// deltaEOK: the distance between two colors in Oklab.
fn deltaEOK(a: Absolute, b: Absolute) f64 {
    const x = convert(a, .oklab);
    const y = convert(b, .oklab);
    var sum: f64 = 0;
    for (0..3) |i| {
        const d = x.component(i) - y.component(i);
        sum += d * d;
    }
    return @sqrt(sum);
}

/// One just-noticeable difference in OkLCh, and how close the search gets.
const jnd = 0.02;
const epsilon = 0.0001;

/// `c` brought inside the gamut of `dest`: CSS Color 4 §14.2.1, binary
/// search in OkLCh with local MINDE.
///
/// Lightness and hue are held and chroma is reduced until the color fits --
/// but at each step, a color whose clipped version is within one
/// just-noticeable difference of it *is* that clipped version. That is
/// what keeps a very saturated color near the gamut's edge from being
/// washed out further than anybody could tell was needed. A color already
/// inside is returned unchanged, which is the relative colorimetric intent
/// the specification asks for.
pub fn mapToGamut(c: Absolute, dest: Space) Absolute {
    const bounded = gamutOf(dest) orelse return convert(c, dest);
    const alpha = c.alpha;

    const origin = convert(c, .oklch);
    const lightness = origin.component(0);
    if (lightness >= 1) return convert(.{ .space = .oklab, .components = .{ 1, 0, 0 }, .alpha = alpha }, dest);
    if (lightness <= 0) return convert(.{ .space = .oklab, .components = .{ 0, 0, 0 }, .alpha = alpha }, dest);
    if (inGamut(origin, bounded)) return convert(c, dest);

    // A color of no real size -- a NaN, or a chroma of infinity -- has no
    // search to run: the chroma bounds would never close.
    for (origin.components) |maybe| if (maybe) |v| {
        if (!std.math.isFinite(v)) return convert(clip(c, bounded), dest);
    };

    var current = origin;
    var clipped = clip(current, bounded);
    if (deltaEOK(clipped, current) < jnd) return convert(clipped, dest);

    var min: f64 = 0;
    var max: f64 = origin.component(1);
    var min_in_gamut = true;
    // The pseudocode loops until the bounds close, which they always do for
    // a finite chroma. This bound is only there so that no input can make
    // it not: halving from the largest double to epsilon takes about 1040.
    var steps: usize = 0;
    while (max - min > epsilon and steps < 2048) : (steps += 1) {
        const chroma = (min + max) / 2;
        current.components[1] = chroma;
        if (min_in_gamut and inGamut(current, bounded)) {
            min = chroma;
            continue;
        }
        clipped = clip(current, bounded);
        const e = deltaEOK(clipped, current);
        if (e < jnd) {
            if (jnd - e < epsilon) break;
            min_in_gamut = false;
            min = chroma;
        } else {
            max = chroma;
        }
    }
    return convert(clipped, dest);
}

// -- interpolation -----------------------------------------------------------

/// What a component measures, which is what decides whether a missing one
/// is still missing in another space: Color 4 §13.3's analogous
/// components. The XYZ spaces count as very saturated RGB ones.
const Kind = enum { red, green, blue, lightness, colorfulness, hue, opponent_a, opponent_b, unmatched };

fn kinds(s: Space) [3]Kind {
    return switch (s) {
        .srgb, .srgb_linear, .display_p3, .display_p3_linear, .a98_rgb, .prophoto_rgb, .rec2020, .xyz_d50, .xyz_d65 => .{ .red, .green, .blue },
        .lab, .oklab => .{ .lightness, .opponent_a, .opponent_b },
        .lch, .oklch => .{ .lightness, .colorfulness, .hue },
        .hsl => .{ .hue, .colorfulness, .lightness },
        // Whiteness and blackness have no analogs anywhere.
        .hwb => .{ .hue, .unmatched, .unmatched },
    };
}

/// Which of `to`'s components come out missing when `c` is converted to it
/// for interpolation. An analogous component that was missing is still
/// missing; and if every component *without* an analog was missing, every
/// component without one in `to` is too -- `lab(50% none none)` is
/// `lch(50% none none)` there, not `lch(50% 0 0)`.
fn carried(c: Absolute, to: Space) [3]bool {
    if (c.space == to) return .{ c.components[0] == null, c.components[1] == null, c.components[2] == null };
    const from_kinds = kinds(c.space);
    const to_kinds = kinds(to);

    var out: [3]bool = @splat(false);
    var matched_from: [3]bool = @splat(false);
    var matched_to: [3]bool = @splat(false);
    for (to_kinds, 0..) |k, j| {
        if (k == .unmatched) continue;
        for (from_kinds, 0..) |fk, i| {
            if (fk != k) continue;
            matched_from[i] = true;
            matched_to[j] = true;
            out[j] = c.components[i] == null;
        }
    }
    var set_missing = false;
    var set_size: usize = 0;
    for (0..3) |i| if (!matched_from[i]) {
        set_size += 1;
        set_missing = c.components[i] == null and (set_size == 1 or set_missing);
    };
    if (set_size > 0 and set_missing) {
        for (0..3) |j| if (!matched_to[j]) {
            out[j] = true;
        };
    }
    return out;
}

/// The color `t` of the way from `a` to `b`: Color 4 §13, step by step.
///
/// Both are converted to the interpolation space, a hue a conversion found
/// powerless coming out missing; missing components are carried forward
/// from what was written; a component missing on one side takes the other
/// side's value, and stays missing only if it is missing on both; the hues
/// are fixed up for the hue method; every component but a hue is
/// premultiplied by alpha; each is interpolated on its own; and the
/// premultiplication is undone. Colors outside the space's gamut are mixed
/// as they are, not clipped first, as §13.2 says.
pub fn mix(a: Absolute, b: Absolute, t: f64, method: color.Interpolation) Absolute {
    const space = method.space;
    var x = convert(a, space);
    var y = convert(b, space);
    for ([_]*Absolute{ &x, &y }, [_]Absolute{ a, b }) |into, from| {
        for (carried(from, space), 0..) |missing, i| {
            if (missing) into.components[i] = null;
        }
        if (from.alpha == null) into.alpha = null;
    }

    // Missing on one side is the other side's value.
    for (0..3) |i| {
        if (x.components[i] == null) x.components[i] = y.components[i];
        if (y.components[i] == null) y.components[i] = x.components[i];
    }
    if (x.alpha == null) x.alpha = y.alpha;
    if (y.alpha == null) y.alpha = x.alpha;

    const hue = space.hueIndex();
    if (hue) |h| if (x.components[h] != null and y.components[h] != null) {
        fixHues(&x.components[h].?, &y.components[h].?, method.hue);
    };

    premultiply(&x, hue);
    premultiply(&y, hue);

    var out: Absolute = .{ .space = space, .components = undefined, .alpha = lerpMaybe(x.alpha, y.alpha, t) };
    for (0..3) |i| out.components[i] = lerpMaybe(x.components[i], y.components[i], t);

    // Undone by the interpolated alpha, unless that is zero or missing.
    if (out.alpha) |alpha| if (alpha != 0) {
        for (&out.components, 0..) |*maybe, i| {
            if (hue == i) continue;
            if (maybe.*) |v| maybe.* = v / alpha;
        }
    };
    if (hue) |h| if (out.components[h]) |v| {
        out.components[h] = @mod(v, 360);
    };
    return out;
}

fn lerpMaybe(p: ?f64, q: ?f64, t: f64) ?f64 {
    const from = p orelse return null;
    const to = q orelse return null;
    return from * (1 - t) + to * t;
}

/// §13.4: every component but a hue, times alpha. A missing alpha, or a
/// missing component, is left as it is.
fn premultiply(c: *Absolute, hue: ?usize) void {
    const alpha = c.alpha orelse return;
    for (&c.components, 0..) |*maybe, i| {
        if (hue == i) continue;
        if (maybe.*) |v| maybe.* = v * alpha;
    }
}

/// §13.5's four hue methods, as the pseudocode there writes them.
fn fixHues(h1: *f64, h2: *f64, method: color.HueMethod) void {
    const d = h2.* - h1.*;
    switch (method) {
        .shorter => if (d > 180) {
            h1.* += 360;
        } else if (d < -180) {
            h2.* += 360;
        },
        .longer => if (0 < d and d < 180) {
            h1.* += 360;
        } else if (-180 < d and d <= 0) {
            h2.* += 360;
        },
        .increasing => if (h2.* < h1.*) {
            h2.* += 360;
        },
        .decreasing => if (h1.* < h2.*) {
            h1.* += 360;
        },
    }
}

// -- tests -------------------------------------------------------------------

fn expectNear(want: [3]f64, got: [3]?f64, tolerance: f64) !void {
    for (want, got, 0..) |w, g, i| {
        const v = g orelse {
            std.debug.print("\n  component {d} is missing\n", .{i});
            return error.Missing;
        };
        testing.expectApproxEqAbs(w, v, tolerance) catch |err| {
            std.debug.print("\n  component {d}: want {d}, got {d}\n", .{ i, w, v });
            return err;
        };
    }
}

fn of(space: Space, a: f64, b: f64, c: f64) Absolute {
    return .{ .space = space, .components = .{ a, b, c } };
}

test "sRGB white and red in the spaces everything else is measured by" {
    const white = of(.srgb, 1, 1, 1);
    // D65 white, as the sample code's own white point has it.
    try expectNear(.{ 0.3127 / 0.3290, 1.0, (1.0 - 0.3127 - 0.3290) / 0.3290 }, convert(white, .xyz_d65).components, 1e-9);
    try expectNear(.{ 100, 0, 0 }, convert(white, .lab).components, 1e-4);
    try expectNear(.{ 1, 0, 0 }, convert(white, .oklab).components, 1e-6);
    // A gray has no hue, and says so.
    try testing.expectEqual(@as(?f64, null), convert(white, .oklch).components[2]);
    try testing.expectEqual(@as(?f64, null), convert(white, .hsl).components[0]);

    // HSL and HWB are defined from sRGB, so red is exact in both.
    const red = of(.srgb, 1, 0, 0);
    try expectNear(.{ 0, 100, 50 }, convert(red, .hsl).components, 1e-9);
    try expectNear(.{ 0, 0, 0 }, convert(red, .hwb).components, 1e-9);
}

test "Oklab agrees with the table its author published to test it by" {
    // Björn Ottosson's "Table of example XYZ and Oklab pairs", rounded to
    // three decimals there. CSS recalculated the matrices for a consistent
    // white point, which moves nothing at that precision.
    const table = [_]struct { xyz: V, lab: [3]f64 }{
        .{ .xyz = .{ 0.950, 1.000, 1.089 }, .lab = .{ 1.000, 0.000, 0.000 } },
        .{ .xyz = .{ 1.000, 0.000, 0.000 }, .lab = .{ 0.450, 1.236, -0.019 } },
        .{ .xyz = .{ 0.000, 1.000, 0.000 }, .lab = .{ 0.922, -0.671, 0.263 } },
        .{ .xyz = .{ 0.000, 0.000, 1.000 }, .lab = .{ 0.153, -1.415, -0.449 } },
    };
    for (table) |row| {
        try expectNear(row.lab, convert(of(.xyz_d65, row.xyz[0], row.xyz[1], row.xyz[2]), .oklab).components, 0.0005 + 1e-9);
    }
}

test "every space round-trips through every other" {
    const colors = [_]Absolute{
        of(.srgb, 0.2, 0.5, 0.8),
        of(.display_p3, 0.9, 0.1, 0.3),
        of(.oklch, 0.7, 0.15, 200),
        of(.lab, 40, -20, 30),
        of(.hwb, 300, 10, 20),
    };
    const spaces = std.enums.values(Space);
    for (colors) |c| for (spaces) |there| {
        const back = convert(convert(c, there), c.space);
        for (c.components, back.components, 0..) |w, g, i| {
            testing.expectApproxEqAbs(w.?, g orelse 0, 1e-7) catch |err| {
                std.debug.print("\n  {s} through {s}: component {d}\n", .{ @tagName(c.space), @tagName(there), i });
                return err;
            };
        }
    };
}

test "a missing component converts as zero, and alpha is untouched" {
    const c: Absolute = .{ .space = .srgb, .components = .{ null, 1, 0 }, .alpha = 0.25 };
    const lab = convert(c, .lab);
    const green = convert(of(.srgb, 0, 1, 0), .lab);
    try expectNear(.{ green.component(0), green.component(1), green.component(2) }, lab.components, 1e-12);
    try testing.expectEqual(@as(?f64, 0.25), lab.alpha);
}

test "HWB past full gray is a gray" {
    // Color 4 §8: white and black summing past 100% is a shade of gray,
    // white / (white + black).
    try expectNear(.{ 1.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0 }, convert(of(.hwb, 45, 40, 80), .srgb).components, 1e-12);
}

test "a color inside the gamut is left alone" {
    const inside = of(.display_p3, 0.5, 0.4, 0.3);
    try testing.expect(inGamut(inside, .display_p3));
    try expectNear(.{ 0.5, 0.4, 0.3 }, mapToGamut(inside, .display_p3).components, 1e-12);
    // Everything is inside a space with no edge.
    try testing.expect(inGamut(of(.lab, 50, 500, -500), .lab));
}

test "gamut mapping holds lightness and hue, and reduces chroma until it fits" {
    // Color 4 §14.2's own two examples, which it gives as "such as":
    // mapping is allowed to land anywhere a JND's worth around them.
    const p3 = mapToGamut(of(.display_p3, 1.1, 0.4, 0.2), .display_p3);
    try expectNear(.{ 1, 0.473, 0.314 }, p3.components, 0.02);
    const orange = mapToGamut(of(.oklch, 0.76, 0.27, 60), .display_p3);
    try expectNear(.{ 1, 0.546, 0 }, orange.components, 0.02);

    for ([_]Absolute{
        of(.oklch, 0.7, 0.4, 150),
        of(.display_p3, 0, 1, 0),
        of(.rec2020, 1, 0, 1),
        of(.lab, 60, 120, -80),
        of(.srgb, 1.5, -0.2, 0.3),
    }) |c| {
        const mapped = mapToGamut(c, .srgb);
        try testing.expect(inGamut(mapped, .srgb));
        const before = convert(c, .oklch);
        const after = convert(mapped, .oklch);
        // Lightness held, and hue held to within what clipping the last
        // JND can move it; chroma only ever goes down.
        try testing.expectApproxEqAbs(before.component(0), after.component(0), jnd);
        const turn = @abs(@mod(before.component(2) - after.component(2) + 180, 360) - 180);
        try testing.expect(turn < 5);
        try testing.expect(after.component(1) <= before.component(1) + 1e-9);
    }
}

test "past white and past black are white and black" {
    try expectNear(.{ 1, 1, 1 }, mapToGamut(of(.oklch, 1.2, 0.3, 40), .srgb).components, 1e-9);
    try expectNear(.{ 0, 0, 0 }, mapToGamut(of(.lab, 0, 80, 80), .srgb).components, 1e-9);
}

test "a color of absurd size is still mapped, and ends" {
    for ([_]Absolute{
        of(.srgb, 1e308, -1e308, 0),
        of(.oklch, 0.5, 1e300, 30),
        of(.lab, 50, std.math.inf(f64), 0),
        of(.xyz_d65, std.math.nan(f64), 0.5, 0.5),
    }) |c| {
        const mapped = mapToGamut(c, .srgb);
        for (mapped.components) |v| try testing.expect(!std.math.isNan(v orelse 0));
    }
}

fn parsed(text: []const u8) Absolute {
    return color.parse(text).?.absolute;
}

test "mixing premultiplies, as Color 4 §13.4's worked examples do" {
    // rgb(24% 12% 98% / 0.4) and rgb(62% 26% 64% / 0.6), halfway in sRGB, is
    // rgb(46.8% 20.4% 77.6% / 0.5).
    const srgb = mix(parsed("rgb(24% 12% 98% / 0.4)"), parsed("rgb(62% 26% 64% / 0.6)"), 0.5, .{ .space = .srgb });
    try expectNear(.{ 0.468, 0.204, 0.776 }, srgb.components, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.5), srgb.alpha.?, 1e-12);

    // Its Lab and LCH examples start from `rgb(76% 62% 3% / 0.4)` and
    // `color(display-p3 0.84 0.19 0.72 / 0.6)`, but convert them with
    // constants that differ from the sample code the spec now publishes in
    // the third decimal -- b is 68.622 there and 68.626 here. So they are
    // started from the spec's own converted values, which is the step the
    // examples are there to show: lab(58.873% 51.552 7.108 / 0.5) halfway.
    const lab = mix(parsed("lab(66.927% 4.873 68.622 / 0.4)"), parsed("lab(53.503% 82.672 -33.901 / 0.6)"), 0.5, .{ .space = .lab });
    try expectNear(.{ 58.873, 51.552, 7.108 }, lab.components, 0.0005 + 1e-9);
    // And in LCH, along the shorter arc: lch(58.873% 81.126 31.82 / 0.5).
    const lch = mix(parsed("lch(66.93% 68.79 85.94 / 0.4)"), parsed("lch(53.5% 89.35 337.7 / 0.6)"), 0.5, .{ .space = .lch });
    try expectNear(.{ 58.873, 81.126, 31.82 }, lch.components, 0.005);
}

test "the four hue methods, on §13.5's own colors" {
    const red = of(.oklch, 0.6, 0.24, 30);
    const yellow = of(.oklch, 0.8, 0.15, 90);
    try expectNear(.{ 0.7, 0.195, 60 }, mix(red, yellow, 0.5, .{ .space = .oklch }).components, 1e-9);
    try expectNear(.{ 0.7, 0.195, 240 }, mix(red, yellow, 0.5, .{ .space = .oklch, .hue = .longer }).components, 1e-9);

    const brown = of(.oklch, 0.5, 0.1, 30);
    const turquoise = of(.oklch, 0.7, 0.1, 190);
    try expectNear(.{ 0.6, 0.1, 110 }, mix(brown, turquoise, 0.5, .{ .space = .oklch, .hue = .increasing }).components, 1e-9);
    try expectNear(.{ 0.6, 0.1, 290 }, mix(brown, turquoise, 0.5, .{ .space = .oklch, .hue = .decreasing }).components, 1e-9);
    // Increasing keeps going the same way as the second hue moves past the
    // opposite side; shorter would flip.
    const moved = of(.oklch, 0.7, 0.1, 230);
    try expectNear(.{ 0.6, 0.1, 130 }, mix(brown, moved, 0.5, .{ .space = .oklch, .hue = .increasing }).components, 1e-9);
    try expectNear(.{ 0.6, 0.1, 310 }, mix(brown, moved, 0.5, .{ .space = .oklch, .hue = .decreasing }).components, 1e-9);
}

test "a missing component takes the other color's, and a missing alpha too" {
    // §13.3: the missing hue is the other color's, not zero.
    const got = mix(parsed("oklch(78.3% 0.108 326.5)"), parsed("oklch(39.2% 0.4 none)"), 0.5, .{ .space = .oklch });
    try testing.expectApproxEqAbs(@as(f64, 326.5), got.components[2].?, 1e-9);
    // And a missing alpha is the other color's, premultiplied with it.
    const alpha = mix(parsed("oklch(0.783 0.108 326.5 / 0.5)"), parsed("oklch(0.392 0.4 0 / none)"), 0.5, .{ .space = .oklch });
    try testing.expectApproxEqAbs(@as(f64, 0.5), alpha.alpha.?, 1e-12);
    // Missing on both sides stays missing.
    const both = mix(parsed("oklch(0.5 none 10)"), parsed("oklch(0.7 none 20)"), 0.5, .{ .space = .oklch });
    try testing.expectEqual(@as(?f64, null), both.components[1]);

    // Carried forward across a conversion: Lab's a and b, both missing, are
    // LCH's chroma and hue, both missing.
    try testing.expectEqual([3]bool{ false, true, true }, carried(parsed("lab(50% none none)"), .lch));
    // sRGB and Oklab share no component, so all three are one set.
    try testing.expectEqual([3]bool{ true, true, true }, carried(parsed("rgb(none none none / 50%)"), .oklab));
    try testing.expectEqual([3]bool{ false, false, false }, carried(parsed("rgb(none 0 none)"), .oklab));
    // A missing hue carries into another space's hue, and a missing blue
    // into nothing.
    try testing.expectEqual([3]bool{ false, false, true }, carried(parsed("lch(50% 0.02 none)"), .oklch));
    try testing.expectEqual([3]bool{ false, false, false }, carried(parsed("color(display-p3 0.7 0.5 none)"), .oklch));
}

test "a mix at either end is that end" {
    const a = parsed("color(display-p3 1 0 0)");
    const b = parsed("oklch(0.5 0.1 250 / 0.5)");
    for ([_]Space{ .srgb, .oklab, .oklch, .lab, .hsl, .xyz_d65 }) |space| {
        const start = convert(mix(a, b, 0, .{ .space = space }), .xyz_d65);
        const end = convert(mix(a, b, 1, .{ .space = space }), .xyz_d65);
        try expectNear(.{ convert(a, .xyz_d65).component(0), convert(a, .xyz_d65).component(1), convert(a, .xyz_d65).component(2) }, start.components, 1e-9);
        try expectNear(.{ convert(b, .xyz_d65).component(0), convert(b, .xyz_d65).component(1), convert(b, .xyz_d65).component(2) }, end.components, 1e-9);
    }
}
