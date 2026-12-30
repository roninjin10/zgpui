//! Primary face selection shared by GPUI's Core Text and Linux backends.
//! Zig adaptation under Apache-2.0 of zed-font-kit 94b0f281, src/matching.rs.
//! Copyright 2018 The Pathfinder Project Developers.
const FontStyle = @import("../font.zig").FontStyle;

/// CSS Fonts 3 style preferences after filtering on stretch.
pub fn styleRank(candidate: FontStyle, requested: FontStyle) u2 {
    if (candidate == requested) return 0;
    return switch (requested) {
        .normal, .italic => if (candidate == .oblique) 1 else 2,
        .oblique => if (candidate == .italic) 1 else 2,
    };
}

/// For equal ranks, prefer the closest weight, retaining source order on
/// ties. Font-kit treats 400 and 500 specially with a cutoff at 450.
pub fn weightTier(candidate: f32, requested: f32) u2 {
    if (candidate == requested) return 0;
    if ((requested >= 400 and requested < 450 and candidate == 500) or
        (requested >= 450 and requested <= 500 and candidate == 400)) return 1;
    return if ((requested <= 500) == (candidate < requested)) 2 else 3;
}
