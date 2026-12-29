// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! The first partition's header: everything a frame says about itself before
//! it says anything about a pixel.
//!
//! It is long, flat, and almost entirely a transcription of Annex A of RFC
//! 6386 — which is why it is worth having in one file with the specification
//! open beside it, and why almost every field here is named after the field
//! in that table.
//!
//! What it carries, in the order it carries it: the colour space and whether
//! reconstructed values need clamping; the segmentation map and the
//! per-segment quantiser and filter adjustments; the loop filter's type,
//! level and sharpness, and its per-reference and per-mode adjustments; how
//! many token partitions the coefficients are split across; the five
//! quantiser indices; and then a thousand and fifty-six flags saying which
//! coefficient probabilities this frame replaces.
//!
//! ## Two things Annex A understates
//!
//! **The coefficient update flags are not `L(1)`.** Annex A writes them that
//! way; Section 13.4 is the normative version and reads each one at its own
//! probability out of `coeff.update_probs`. Most probabilities are almost
//! never touched, so the flag for one costs a fraction of a bit rather than
//! a whole one — and a decoder that read them at even odds would consume the
//! wrong number of bits and desynchronise before the first macroblock.
//!
//! **A key frame resets the probabilities before reading its own updates.**
//! The defaults go in first and the header then modifies them, so a frame
//! that updates nothing still gets the defaults rather than whatever the
//! previous frame left behind.
//!
//! ## Only key frames
//!
//! An interframe's header carries reference-frame handling, sign biases and
//! motion-vector probabilities, none of which a still image has. This reads
//! the key-frame form and nothing else, because a still WebP is one key
//! frame and there is no second frame for any of that to refer to.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const boolean = @import("bool.zig");
const coeff = @import("coeff.zig");
const Prob = boolean.Prob;

pub const Error = error{
    /// The header ran off the end of the first partition, which means the
    /// bits read were not the bits written.
    Truncated,
};

/// How many segments a frame may divide its macroblocks into.
pub const segments = 4;

/// The per-segment adjustments.
///
/// A frame may split its macroblocks into four segments and give each its
/// own quantiser and loop filter strength — which is how an encoder spends
/// more bits on a face than on the wall behind it.
pub const Segmentation = struct {
    enabled: bool = false,
    /// Whether this frame re-codes which segment each macroblock is in.
    update_map: bool = false,
    /// Whether the values below replace the segment's setting or adjust it.
    absolute: bool = false,
    quantizer: [segments]i8 = @splat(0),
    loop_filter: [segments]i8 = @splat(0),
    /// The tree that codes a macroblock's segment. 255 where the frame did
    /// not say, which makes that branch free.
    tree_probs: [3]Prob = @splat(255),
};

/// Everything about the deblocking filter except the filtering.
pub const LoopFilter = struct {
    /// The simple filter, rather than the normal one. A different filter,
    /// not a faster one: they produce different pixels.
    simple: bool = false,
    level: u8 = 0,
    sharpness: u8 = 0,
    /// Whether the two delta arrays below apply.
    delta_enabled: bool = false,
    /// By reference frame, and by prediction mode. A still key frame uses
    /// only the first of each, but they are read either way because the
    /// bits are there.
    ref_delta: [4]i8 = @splat(0),
    mode_delta: [4]i8 = @splat(0),
};

/// The five dequantisation indices, as an index and four deltas.
///
/// Four of the five are deltas from the first because they are nearly always
/// close to it: an encoder that wanted them equal spends five bits saying so
/// rather than thirty-five.
pub const Quant = struct {
    y_ac: u8 = 0,
    y_dc_delta: i8 = 0,
    y2_dc_delta: i8 = 0,
    y2_ac_delta: i8 = 0,
    uv_dc_delta: i8 = 0,
    uv_ac_delta: i8 = 0,
};

pub const Header = struct {
    /// Zero is the only colour space defined. One is reserved, and a decoder
    /// meeting it has nothing it can do but say so.
    colour_space: u1 = 0,
    /// Whether the decoder must clamp reconstructed values, or whether the
    /// encoder has promised they will not need it.
    clamping_required: bool = true,
    segmentation: Segmentation = .{},
    loop_filter: LoopFilter = .{},
    /// One, two, four or eight.
    partitions: u8 = 1,
    quant: Quant = .{},
    /// Whether the probability updates in this frame outlive it. Meaningless
    /// for a still image, and read because the bit is there.
    refresh_entropy: bool = true,
    /// The token probabilities, after this frame's updates.
    coeff_probs: coeff.Probs = coeff.default_probs,
    /// Whether macroblocks may be flagged as having no coefficients at all.
    skip_enabled: bool = false,
    prob_skip_false: Prob = 0,
};

/// Reads a key frame's header out of the first partition.
///
/// `d` is left positioned at the per-macroblock prediction records, which
/// are the rest of the first partition.
pub fn readKeyFrame(d: *boolean.Decoder) Error!Header {
    var h: Header = .{};

    h.colour_space = @intCast(d.literal(1));
    // The flag says clamping is *not* required, so it reads inverted.
    h.clamping_required = d.literal(1) == 0;

    h.segmentation.enabled = d.literal(1) == 1;
    if (h.segmentation.enabled) readSegmentation(d, &h.segmentation);

    h.loop_filter.simple = d.literal(1) == 1;
    h.loop_filter.level = @intCast(d.literal(6));
    h.loop_filter.sharpness = @intCast(d.literal(3));
    readFilterDeltas(d, &h.loop_filter);

    h.partitions = @as(u8, 1) << @intCast(d.literal(2));

    readQuant(d, &h.quant);

    h.refresh_entropy = d.literal(1) == 1;

    // A key frame starts from the defaults and then applies its own updates,
    // so a frame that updates nothing still gets the defaults.
    h.coeff_probs = coeff.default_probs;
    readCoeffUpdates(d, &h.coeff_probs);

    h.skip_enabled = d.literal(1) == 1;
    if (h.skip_enabled) h.prob_skip_false = @intCast(d.literal(8));

    // Everything above was read out of a partition of known length. Having
    // run past the end of it means the bits read were not the bits written,
    // and nothing decoded from here would mean anything.
    if (d.exhausted) return error.Truncated;
    return h;
}

fn readSegmentation(d: *boolean.Decoder, s: *Segmentation) void {
    s.update_map = d.literal(1) == 1;
    const update_data = d.literal(1) == 1;

    if (update_data) {
        s.absolute = d.literal(1) == 1;
        for (&s.quantizer) |*q| q.* = @intCast(d.optionalSigned(7));
        for (&s.loop_filter) |*f| f.* = @intCast(d.optionalSigned(6));
    }

    if (s.update_map) {
        for (&s.tree_probs) |*p| {
            // Absent means 255, which costs that branch nothing.
            p.* = if (d.literal(1) == 1) @intCast(d.literal(8)) else 255;
        }
    }
}

fn readFilterDeltas(d: *boolean.Decoder, f: *LoopFilter) void {
    f.delta_enabled = d.literal(1) == 1;
    if (!f.delta_enabled) return;
    if (d.literal(1) == 0) return; // no update this frame
    for (&f.ref_delta) |*v| v.* = @intCast(d.optionalSigned(6));
    for (&f.mode_delta) |*v| v.* = @intCast(d.optionalSigned(6));
}

fn readQuant(d: *boolean.Decoder, q: *Quant) void {
    q.y_ac = @intCast(d.literal(7));
    q.y_dc_delta = @intCast(d.optionalSigned(4));
    q.y2_dc_delta = @intCast(d.optionalSigned(4));
    q.y2_ac_delta = @intCast(d.optionalSigned(4));
    q.uv_dc_delta = @intCast(d.optionalSigned(4));
    q.uv_ac_delta = @intCast(d.optionalSigned(4));
}

/// A thousand and fifty-six flags, each at its own probability.
fn readCoeffUpdates(d: *boolean.Decoder, probs: *coeff.Probs) void {
    for (0..coeff.planes) |i| {
        for (0..coeff.bands) |j| {
            for (0..coeff.contexts) |k| {
                for (0..coeff.branches) |t| {
                    if (d.bool_(coeff.update_probs[i][j][k][t]) == 1) {
                        probs[i][j][k][t] = @intCast(d.literal(8));
                    }
                }
            }
        }
    }
}

/// Where each token partition begins and ends, within the data that follows
/// the first partition.
///
/// The sizes of all but the last are written as three bytes each, in front
/// of the partitions themselves; the last one is whatever is left. So the
/// table is `3 * (n - 1)` bytes and then the data.
pub fn partitionSlices(
    rest: []const u8,
    count: u8,
    out: *[8][]const u8,
) error{Truncated}!void {
    std.debug.assert(count == 1 or count == 2 or count == 4 or count == 8);
    const table = 3 * (@as(usize, count) - 1);
    if (rest.len < table) return error.Truncated;

    var at = table;
    for (0..count - 1) |i| {
        const size = @as(usize, rest[i * 3]) |
            (@as(usize, rest[i * 3 + 1]) << 8) |
            (@as(usize, rest[i * 3 + 2]) << 16);
        if (rest.len - at < size) return error.Truncated;
        out[i] = rest[at..][0..size];
        at += size;
    }
    out[count - 1] = rest[at..];
}
