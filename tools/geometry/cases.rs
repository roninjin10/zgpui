//! Binary expected values emitted by the pinned GPUI implementation.
#![allow(dead_code)]

extern crate self as gpui_util;
include!("bits.rs");

mod geometry;
use geometry::*;
use refineable::{Cascade, IsEmpty, Refineable};
use std::io::Write;

#[derive(Clone, Refineable)]
struct Frame {
    #[refineable]
    position: Point<i32>,
    #[refineable]
    extent: Size<i32>,
    opacity: Option<i32>,
    level: i32,
}

impl Default for Frame {
    fn default() -> Self {
        Self {
            position: point(1, 2),
            extent: size(3, 4),
            opacity: Some(5),
            level: 6,
        }
    }
}

// Scalars occupy one little-endian word. None uses an out-of-domain
// sentinel, since the sparse refinement inputs below are small integers.
trait Emit {
    fn emit(&self, output: &mut Vec<u8>);
}

macro_rules! scalar {
    ($ty:ty, $v:ident, $expr:expr) => {
        impl Emit for $ty {
            fn emit(&self, output: &mut Vec<u8>) {
                let $v = *self;
                output.extend(($expr).to_le_bytes());
            }
        }
    };
}
scalar!(u32, v, v);
scalar!(i32, v, v);
scalar!(f32, v, v);
scalar!(f64, v, v);
scalar!(bool, v, v as u32);
scalar!(Option<i32>, v, v.unwrap_or(i32::MIN));
scalar!(Pixels, v, v.0);
scalar!(DevicePixels, v, v.0);
scalar!(ScaledPixels, v, v.0);
scalar!(Rems, v, v.0);

macro_rules! fields {
    ($ty:ty, $($field:ident),+) => {
        impl Emit for $ty {
            fn emit(&self, output: &mut Vec<u8>) {
                $(self.$field.emit(output);)+
            }
        }
    };
}
fields!(Point<Pixels>, x, y);
fields!(Point<ScaledPixels>, x, y);
fields!(Point<DevicePixels>, x, y);
fields!(Point<i32>, x, y);
fields!(Size<Pixels>, width, height);
fields!(Size<ScaledPixels>, width, height);
fields!(Size<DevicePixels>, width, height);
fields!(Size<i32>, width, height);
fields!(Bounds<Pixels>, origin, size);
fields!(Bounds<ScaledPixels>, origin, size);
fields!(Bounds<DevicePixels>, origin, size);
fields!(Edges<Pixels>, top, right, bottom, left);
fields!(
    Corners<Pixels>,
    top_left,
    top_right,
    bottom_right,
    bottom_left
);
fields!(PointRefinement<i32>, x, y);
fields!(SizeRefinement<i32>, width, height);
fields!(Frame, position, extent, opacity, level);
fields!(FrameRefinement, position, extent, opacity, level);

macro_rules! emit {
    ($out:expr, $($value:expr),+ $(,)?) => {
        $(($value).emit($out);)+
    };
}

fn patch(mask: u32) -> FrameRefinement {
    let number = ((mask >> 6) & 15) as i32 - 8;
    let field = |i: i32| (mask & (1u32 << i) != 0).then_some(number + i);
    FrameRefinement {
        position: PointRefinement {
            x: field(0),
            y: field(1),
        },
        extent: SizeRefinement {
            width: field(2),
            height: field(3),
        },
        opacity: field(4),
        level: field(5),
    }
}

fn refinements(out: &mut Vec<u8>, mask: u32) {
    let first = patch(mask);
    let second = patch(mask >> 10);
    let last = patch(mask >> 20);
    let mut cascade = Cascade::<Frame>::default();
    *cascade.base() = first.clone();
    let lo = cascade.reserve();
    let hi = cascade.reserve();
    cascade.set(hi, Some(last.clone()));
    cascade.set(lo, Some(second.clone()));
    emit!(out, cascade.merged());
    if mask & (1 << 30) != 0 {
        cascade.set(lo, None);
    }
    if mask & (1 << 31) != 0 {
        cascade.set(hi, Some(first.clone()));
    }
    let merged = cascade.merged();
    let value = Frame::from_cascade(&cascade);
    emit!(
        out,
        merged,
        value,
        Frame::from(merged.clone()),
        first.is_empty(),
        first.is_some(),
        merged.is_empty(),
        merged.is_superset_of(&first),
        value.is_superset_of(&second),
        merged.subtract(&first),
        value.subtract(&second),
        first.refined(last.clone()),
        value.refined(last),
    );
    let clear = PointRefinement::<Option<i32>> {
        x: Some(None),
        y: None,
    };
    let before = point(Some(11), None);
    let after = before.refined(clear.clone());
    emit!(
        out,
        after.x,
        after.y,
        after.is_superset_of(&clear),
        after.subtract(&PointRefinement::default()).x == Some(None)
    );
}

const BIT_PATTERNS: &[u32] = &[
    0, 0x80000000, 1, 0x80000001, 0x007fffff, 0x00800000, 0x3f000000, 0xbf000000, 0x4effffff,
    0x4f000000, 0xcf000000, 0x4f800000, 0x7f7fffff, 0xff7fffff, 0x7f800000, 0xff800000, 0x7fc00000,
    0x7fc01001, 0xffc00000, 0x7f800001,
];

fn run(out: &mut Vec<u8>, index: usize, next: &mut impl FnMut() -> u32) {
    let n = BIT_PATTERNS.len();
    let (a, b) = if index < n * n {
        (BIT_PATTERNS[index / n], BIT_PATTERNS[index % n])
    } else {
        (next(), next())
    };
    let mask = next();
    let input: [f32; 8] = std::array::from_fn(|_| match next() % 12 {
        0 => 0.0,
        1 => -0.0,
        2 => 0.5,
        3 => -0.5,
        4 => 1.0,
        5 => -1.0,
        _ => (next() as i16) as f32 / 17.0,
    });
    let scale = [0.25, 1.0, 1.25, 1.5, 1.75, 2.0, 2.625, 3.0][(next() % 8) as usize];
    emit!(out, a, b, mask, scale);
    for value in input {
        value.emit(out);
    }

    let x = px(f32::from_bits(a));
    let y = px(f32::from_bits(b));
    emit!(
        out,
        canonical_float_bits(x.0),
        x == y,
        x.cmp(&y) as i32,
        x.to_i32(),
        u32::from(x),
        DevicePixels::from(ScaledPixels(x.0)),
        (a as i32).half(),
        DevicePixels(a as i32).half(),
        x.is_zero(),
        if x.0.is_nan() {
            0
        } else {
            x.signum().to_bits()
        }
    );
    let [u, v, w, h, s, t, m, k] = input.map(px);
    let rect = bounds(point(u, v), size(w, h));
    let other = bounds(point(s, t), size(m, k));
    let axis = if mask & 1 == 0 {
        Axis::Vertical
    } else {
        Axis::Horizontal
    };
    let anchor = [
        Anchor::TopLeft,
        Anchor::TopRight,
        Anchor::BottomLeft,
        Anchor::BottomRight,
        Anchor::TopCenter,
        Anchor::BottomCenter,
        Anchor::LeftCenter,
        Anchor::RightCenter,
    ][(index & 7) as usize];
    let mut edges = Edges {
        top: u,
        right: v,
        bottom: w,
        left: h,
    };
    let mut corners = Corners {
        top_left: u,
        top_right: v,
        bottom_right: w,
        bottom_left: h,
    };
    emit!(
        out,
        rect.corner(anchor),
        corners.corner(anchor),
        rect.corner(anchor.opposite()),
        rect.corner(anchor.other_side_along(axis)),
        anchor.is_bottom(),
        anchor.is_center(),
        Bounds::from_anchor_and_size(anchor, rect.origin, rect.size),
        Bounds::centered_at(rect.origin, rect.size),
        rect.origin.magnitude(),
        rect.origin.relative_to(&other.origin),
        rect.origin.clamp(&other.origin, &other.bottom_right()),
        rect.size.min(&other.size),
        rect.size.max(&other.size),
        rect.center(),
        rect.half_perimeter(),
        rect.is_empty(),
        rect.is_zero(),
        rect.origin.is_zero(),
        rect.intersects(&other),
        rect.contains(&other.origin),
        rect.is_contained_within(&other),
        rect.localize(&other.origin).unwrap_or_default(),
        rect.intersect(&other),
        rect.union(&other),
        rect.join(&other),
        rect.space_within(&other),
        rect.dilate(s),
        rect.inset(s),
        rect.extend(edges),
        rect.scale(scale),
        rect.to_device_pixels(scale),
        rect.to_device_pixels(scale).to_pixels(scale),
        edges.along(axis),
        rect.size.along(axis),
        rect.origin.along(axis.invert()),
        edges.apply_along(axis, |z| z.half()),
        rect.origin.apply_along(axis, |z| z.half()),
        rect.size.apply_along(axis, |z| z.half()),
        edges.max(),
        corners.max(),
        corners.clamp_radii_for_quad_size(rect.size),
        corners.is_zero(),
    );
    let mut p = rect.origin;
    p += other.origin;
    p -= rect.origin;
    p *= scale;
    let mut r = rect;
    r *= scale;
    edges *= scale;
    corners *= scale;
    let mut distance = u;
    distance += v;
    distance -= h;
    distance *= scale;
    distance /= px(3.25);
    let mut scaled = distance.scale(scale);
    scaled /= ScaledPixels(2.25);
    distance %= px(5.25);
    scaled %= ScaledPixels(7.25);
    emit!(
        out,
        p,
        r,
        edges,
        corners,
        distance,
        scaled,
        size(rems(u.0), rems(v.0)) * px(16.0),
        relative(w.0).to_pixels(rems(h.0).into(), px(16.0)),
        phi().to_pixels(u.into(), px(16.0)),
        degrees(u.0).0,
        gradians(w.0).0,
        turns(v.0).0,
    );
    refinements(out, mask);
}

fn main() {
    let mut state: u64 = std::env::args().nth(1).unwrap().parse().unwrap();
    let random: usize = std::env::args().nth(2).unwrap().parse().unwrap();
    let count = random + BIT_PATTERNS.len().pow(2);
    let mut output = std::io::BufWriter::new(std::io::stdout().lock());
    output.write_all(&state.to_le_bytes()).unwrap();
    output.write_all(&(count as u32).to_le_bytes()).unwrap();
    let mut next = || {
        state = state
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        (state >> 32) as u32
    };
    let mut row = Vec::new();
    for index in 0..count {
        row.clear();
        run(&mut row, index, &mut next);
        output.write_all(&row).unwrap();
    }
    output.flush().unwrap();
}
