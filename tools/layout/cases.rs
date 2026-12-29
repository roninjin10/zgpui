//! Oracle harness. compare.py generates gpui.rs from the pinned checkout.
//! Only the shell around the Rust engine lives here. No window system,
//! typography backend or asynchronous runtime is required.
#![allow(dead_code)]

use std::collections::{HashMap as FxHashMap, HashSet as FxHashSet};
use std::io::{self, Write};

include!("gpui.rs");

type PathHash = u64;
struct App;
struct Window(f32);
impl Window {
    fn scale_factor(&self) -> f32 {
        self.0
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Pixels(f32);
impl From<f32> for Pixels {
    fn from(v: f32) -> Self {
        Self(v)
    }
}
#[derive(Clone, Copy, Debug, PartialEq)]
enum AbsoluteLength {
    Pixels(Pixels),
    Rems(f32),
}
impl AbsoluteLength {
    fn to_pixels(self, rem: Pixels) -> Pixels {
        match self {
            Self::Pixels(x) => x,
            Self::Rems(r) => Pixels(r * rem.0),
        }
    }
}
#[derive(Clone, Copy, Debug, PartialEq)]
enum DefiniteLength {
    Absolute(AbsoluteLength),
    Fraction(f32),
}
#[derive(Clone, Copy, Debug, PartialEq)]
enum Length {
    Definite(DefiniteLength),
    Auto,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Size<T> {
    width: T,
    height: T,
}
fn size<T>(width: T, height: T) -> Size<T> {
    Size { width, height }
}
impl<T> Size<T> {
    fn map<U>(self, f: impl Fn(T) -> U) -> Size<U> {
        size(f(self.width), f(self.height))
    }
}
#[derive(Clone, Copy, Debug, PartialEq)]
struct Point<T> {
    x: T,
    y: T,
}
impl<T> Point<T> {
    fn map<U>(self, f: impl Fn(T) -> U) -> Point<U> {
        Point {
            x: f(self.x),
            y: f(self.y),
        }
    }
}
impl<T> From<Size<T>> for Point<T> {
    fn from(s: Size<T>) -> Self {
        Point {
            x: s.width,
            y: s.height,
        }
    }
}
impl std::ops::Add for Point<f32> {
    type Output = Self;
    fn add(self, rhs: Self) -> Self {
        Point {
            x: self.x + rhs.x,
            y: self.y + rhs.y,
        }
    }
}
#[derive(Clone, Copy, Debug, PartialEq)]
struct Bounds<T> {
    origin: Point<T>,
    size: Size<T>,
}
impl Bounds<f32> {
    fn from_corners(origin: Point<f32>, far: Point<f32>) -> Self {
        Self {
            origin,
            size: size(far.x - origin.x, far.y - origin.y),
        }
    }
    fn map<T>(self, f: impl Fn(f32) -> T) -> Bounds<T> {
        Bounds {
            origin: self.origin.map(&f),
            size: self.size.map(f),
        }
    }
}
impl std::ops::Div<f32> for Bounds<f32> {
    type Output = Self;
    fn div(self, scale: f32) -> Self {
        self.map(|x| x / scale)
    }
}
#[derive(Clone, Copy, Debug, PartialEq)]
struct Edges<T> {
    top: T,
    right: T,
    bottom: T,
    left: T,
}
fn all<T: Copy>(x: T) -> Edges<T> {
    Edges {
        top: x,
        right: x,
        bottom: x,
        left: x,
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum GridTemplateMinSize {
    Zero,
    MinContent,
    MaxContent,
}
#[derive(Clone, Copy, Debug, PartialEq)]
struct GridTemplate {
    repeat: u16,
    min_size: GridTemplateMinSize,
}
#[derive(Clone, Copy, Debug, PartialEq)]
enum GridPlacement {
    Line(i16),
    Span(u16),
    Auto,
}
#[derive(Clone, Debug, PartialEq)]
struct GridLocation {
    row: Range<GridPlacement>,
    column: Range<GridPlacement>,
}

fn px(x: f32) -> AbsoluteLength {
    AbsoluteLength::Pixels(Pixels(x))
}
fn dp(x: f32) -> DefiniteLength {
    DefiniteLength::Absolute(px(x))
}
fn fixed(x: f32) -> Length {
    Length::Definite(dp(x))
}
fn fraction(x: f32) -> Length {
    Length::Definite(DefiniteLength::Fraction(x))
}
fn rem(x: f32) -> Length {
    Length::Definite(DefiniteLength::Absolute(AbsoluteLength::Rems(x)))
}

fn plain(display: Display) -> Style {
    let auto = size(Length::Auto, Length::Auto);
    Style {
        display,
        overflow: Point {
            x: Overflow::Visible,
            y: Overflow::Visible,
        },
        scrollbar_width: px(0.),
        position: Position::Relative,
        inset: all(Length::Auto),
        size: auto,
        min_size: auto,
        max_size: auto,
        aspect_ratio: None,
        padding: all(dp(0.)),
        margin: all(fixed(0.)),
        border_widths: all(px(0.)),
        align_items: None,
        align_self: None,
        align_content: None,
        justify_content: None,
        gap: size(dp(0.), dp(0.)),
        flex_direction: FlexDirection::Row,
        flex_wrap: FlexWrap::NoWrap,
        flex_basis: Length::Auto,
        flex_grow: 0.,
        flex_shrink: 1.,
        grid_cols: None,
        grid_rows: None,
        grid_location: None,
    }
}

#[derive(Clone, Debug)]
struct Node {
    parent: u8,
    text: u8,
    style: Style,
}

fn measure(
    key: &u8,
    known: Size<Option<Pixels>>,
    space: Size<AvailableSpace>,
    _: bool,
    _: &mut Window,
    _: &mut App,
) -> LeafMeasurement {
    let cell = 2.25 + (*key % 7) as f32;
    let natural = cell * *key as f32;
    let width = known.width.unwrap_or_else(|| match space.width {
        AvailableSpace::MinContent => Pixels(cell),
        AvailableSpace::MaxContent => Pixels(natural),
        AvailableSpace::Definite(w) => Pixels(w.0.min(natural)),
    });
    let lines = (natural / width.0.max(cell)).ceil().max(1.);
    LeafMeasurement {
        size: size(width, known.height.unwrap_or(Pixels(lines * (cell + 6.5)))),
        first_baseline: Some(Pixels(cell + 2.5)),
    }
}

use taffy::prelude::{TaffyGridLine, TaffyGridSpan};
impl Default for Overflow {
    fn default() -> Self {
        Self::Visible
    }
}
impl Default for Length {
    fn default() -> Self {
        fixed(0.)
    }
}
impl Default for DefiniteLength {
    fn default() -> Self {
        dp(0.)
    }
}
impl Eq for Pixels {}

/// Compact little-endian wire format. The enum discriminants follow GPUI's
/// declaration order in style.rs. Zig reads the corresponding tags in style/types.zig.
trait Encode {
    fn put(&self, out: &mut Vec<u8>);
}
macro_rules! record {
    ($ty:ty, $($field:ident),+) => {
        impl Encode for $ty {
            fn put(&self,out:&mut Vec<u8>) { $(self.$field.put(out);)+ }
        }
    };
}
macro_rules! tags {
    ($($ty:ty),+) => { $(
        impl Encode for $ty { fn put(&self, out: &mut Vec<u8>) { out.push(*self as u8); } }
    )+ };
}
tags!(
    u8,
    Display,
    Overflow,
    Position,
    AlignItems,
    AlignContent,
    FlexDirection,
    FlexWrap,
    GridTemplateMinSize
);
impl Encode for f32 {
    fn put(&self, out: &mut Vec<u8>) {
        out.extend(self.to_le_bytes());
    }
}
impl Encode for Pixels {
    fn put(&self, out: &mut Vec<u8>) {
        self.0.put(out);
    }
}
impl<T: Encode> Encode for Size<T> {
    fn put(&self, out: &mut Vec<u8>) {
        self.width.put(out);
        self.height.put(out);
    }
}
impl<T: Encode> Encode for Point<T> {
    fn put(&self, out: &mut Vec<u8>) {
        self.x.put(out);
        self.y.put(out);
    }
}
impl<T: Encode> Encode for Edges<T> {
    fn put(&self, out: &mut Vec<u8>) {
        self.top.put(out);
        self.right.put(out);
        self.bottom.put(out);
        self.left.put(out);
    }
}
impl<T: Encode> Encode for Option<T> {
    fn put(&self, out: &mut Vec<u8>) {
        out.push(self.is_some() as u8);
        if let Some(value) = self {
            value.put(out);
        }
    }
}
impl Encode for AbsoluteLength {
    fn put(&self, out: &mut Vec<u8>) {
        match self {
            Self::Pixels(p) => {
                out.push(0);
                p.put(out);
            }
            Self::Rems(r) => {
                out.push(1);
                r.put(out);
            }
        }
    }
}
impl Encode for DefiniteLength {
    fn put(&self, out: &mut Vec<u8>) {
        match self {
            Self::Absolute(x) => x.put(out),
            Self::Fraction(x) => {
                out.push(2);
                x.put(out);
            }
        }
    }
}
impl Encode for Length {
    fn put(&self, out: &mut Vec<u8>) {
        match self {
            Self::Definite(x) => x.put(out),
            Self::Auto => out.push(3),
        }
    }
}
impl Encode for GridTemplate {
    fn put(&self, out: &mut Vec<u8>) {
        out.push(self.repeat.try_into().unwrap());
        self.min_size.put(out);
    }
}
impl Encode for Range<GridPlacement> {
    fn put(&self, out: &mut Vec<u8>) {
        for p in [self.start, self.end] {
            match p {
                GridPlacement::Auto => out.push(0),
                GridPlacement::Line(n) => {
                    out.push(1);
                    out.extend(n.to_le_bytes());
                }
                GridPlacement::Span(n) => {
                    out.push(2);
                    out.extend(n.to_le_bytes());
                }
            }
        }
    }
}
impl Encode for AvailableSpace {
    fn put(&self, out: &mut Vec<u8>) {
        match self {
            Self::MinContent => out.push(0),
            Self::MaxContent => out.push(1),
            Self::Definite(p) => {
                out.push(2);
                p.put(out);
            }
        }
    }
}
record!(GridLocation, row, column);
record!(Node, parent, text, style);
record!(
    Style,
    display,
    overflow,
    scrollbar_width,
    position,
    inset,
    size,
    min_size,
    max_size,
    aspect_ratio,
    margin,
    padding,
    border_widths,
    align_items,
    align_self,
    align_content,
    justify_content,
    gap,
    flex_direction,
    flex_wrap,
    flex_basis,
    flex_grow,
    flex_shrink,
    grid_rows,
    grid_cols,
    grid_location
);

#[derive(Debug)]
struct Tree {
    family: &'static str,
    scale: f32,
    rem: Pixels,
    available: Size<AvailableSpace>,
    stretch: Option<Size<Pixels>>,
    nodes: Vec<Node>,
}

fn tree(family: &'static str, scale: f32, root: Style) -> Tree {
    Tree {
        family,
        scale,
        rem: Pixels(16.),
        available: size(Pixels(173.5), Pixels(131.25)).into(),
        stretch: None,
        nodes: vec![Node {
            parent: 255,
            text: 0,
            style: root,
        }],
    }
}

impl Tree {
    fn add(&mut self, parent: u8, text: u8, style: Style) -> u8 {
        self.nodes.push(Node {
            parent,
            text,
            style,
        });
        (self.nodes.len() - 1).try_into().unwrap()
    }

    fn write_case(&self, seed: u64, case: usize, out: &mut Vec<u8>) {
        out.extend((case as u32).to_le_bytes());
        out.push(self.family.len().try_into().unwrap());
        out.extend(self.family.as_bytes());
        self.scale.put(out);
        self.rem.put(out);
        self.available.put(out);
        self.stretch.put(out);
        out.push(self.nodes.len().try_into().unwrap());
        for n in &self.nodes {
            n.put(out);
        }

        let mut engine = TaffyLayoutEngine::new();
        let mut ids = vec![None; self.nodes.len()];
        // The first two frames exercise construction and reuse. The third
        // changes authored inputs. Rebuild that same frame from scratch to
        // check the Rust cache independently of the Zig implementation.
        let mut retained = Vec::new();
        let mut changed = Vec::new();
        for frame in 0..4 {
            if frame == 3 {
                engine = TaffyLayoutEngine::new();
            } else if frame != 0 {
                engine.clear();
            }
            engine.clear_if_scale_factor_changed(self.scale);
            let rem = if frame >= 2 {
                Pixels(self.rem.0 + 1.25)
            } else {
                self.rem
            };
            for (i, node) in self.nodes.iter().enumerate().rev() {
                let children: Vec<_> = self
                    .nodes
                    .iter()
                    .enumerate()
                    .filter(|(_, n)| n.parent as usize == i)
                    .map(|(j, _)| ids[j].unwrap())
                    .collect();
                ids[i] = Some(if node.text == 0 {
                    engine.request_layout(i as u64, &node.style, rem, self.scale, &children)
                } else {
                    assert!(children.is_empty());
                    let key = node.text + u8::from(frame >= 2);
                    engine.request_keyed_measure(
                        i as u64,
                        &node.style,
                        rem,
                        self.scale,
                        key,
                        |a, b| a == b,
                        measure,
                    )
                });
            }
            let root = ids[0].unwrap();
            if let Some(s) = self.stretch.filter(|_| frame < 2) {
                engine.stretch_auto_size_to_fill(root, s, self.scale);
            }
            engine.compute_layout(root, self.available, &mut Window(self.scale), &mut App);
            for (node, id) in ids.iter().copied().flatten().enumerate() {
                let b = engine.layout_bounds(id, self.scale);
                let p = engine.snapped_padding(id, self.scale);
                let values = [
                    b.origin.x,
                    b.origin.y,
                    b.size.width,
                    b.size.height,
                    p.top,
                    p.right,
                    p.bottom,
                    p.left,
                ]
                .map(|x| x.0);
                if frame == 2 {
                    retained.push(values);
                    continue;
                }
                if frame == 3 {
                    for (field, (&cached, fresh)) in retained[node].iter().zip(values).enumerate() {
                        if cached != fresh {
                            changed.push((node, field, cached, fresh));
                        }
                    }
                }
                // Zig's changed-input frame must agree with a fresh Rust
                // layout even if the pinned engine reused stale dimensions.
                for value in values {
                    value.put(out);
                }
            }
        }
        // Taffy 0.16.1 checks only parent width in ComputeSize lookups.
        // Pin the precise height differences for the 75% max-height child
        // and its descendant. Fail on additional or absent differences.
        let expected: &[(usize, usize, f32, f32)] = match (self.family, seed, case) {
            ("retained-height", _, _) => &[(2, 3, 15., 16.)],
            ("random-block", 42, 618) => &[(5, 3, 39.0 / 2.625, 44.0 / 2.625)],
            ("random-flex", 0xabcdef12, 6731) => &[(5, 3, 10., 11.), (10, 3, 8., 9.)],
            _ => &[],
        };
        assert_eq!(
            changed, expected,
            "GPUI cache differences (node, field, cached, fresh), seed {seed}, case {case}"
        );
        for (node, _, cached, fresh) in changed {
            eprintln!(
                "Known GPUI height cache difference in case {case}, node {node}: retained {cached}, fresh {fresh}. Checking Zig against {fresh}."
            );
        }
    }
}

const SCALES: &[f32] = &[1., 1.2, 1.25, 1.5, 1.75, 2., 2.625];
const TRACKS: &[GridTemplateMinSize] = &[
    GridTemplateMinSize::Zero,
    GridTemplateMinSize::MinContent,
    GridTemplateMinSize::MaxContent,
];
const ITEMS: &[AlignItems] = &[
    AlignItems::Start,
    AlignItems::End,
    AlignItems::FlexStart,
    AlignItems::FlexEnd,
    AlignItems::Center,
    AlignItems::Baseline,
    AlignItems::Stretch,
];
const ALIGN: &[AlignContent] = &[
    AlignContent::Start,
    AlignContent::End,
    AlignContent::FlexStart,
    AlignContent::FlexEnd,
    AlignContent::Center,
    AlignContent::Stretch,
    AlignContent::SpaceBetween,
    AlignContent::SpaceEvenly,
    AlignContent::SpaceAround,
];

fn examples(mut emit: impl FnMut(Tree)) {
    use GridPlacement::*;
    for &scale in SCALES {
        // Negative and positive half ties, opposing edges rounding inward,
        // fractional padding and hairlines.
        let mut t = tree("snapping", scale, plain(Display::Block));
        t.stretch = Some(size(Pixels(101.5), Pixels(50.5)));
        for offset in [-1.5, -0.5, 0., 0.5, 1.5] {
            let mut child = plain(Display::Block);
            child.position = Position::Absolute;
            child.inset.left = fixed(offset / scale);
            child.inset.top = fixed(0.5 / scale);
            child.size = size(fraction(0.5), fixed(5.5));
            child.border_widths = all(px(0.01));
            child.padding.left = DefiniteLength::Fraction(0.125);
            child.padding.right = dp(2.);
            t.add(0, 0, child);
        }
        emit(t);

        let mut row = plain(Display::Flex);
        row.gap = size(dp(1.5), dp(2.5));
        row.size.width = fixed(137.);
        row.flex_wrap = FlexWrap::Wrap;
        row.align_items = Some(AlignItems::Baseline);
        let mut t = tree("baseline-wrap", scale, row);
        for text in [3, 8, 21, 9, 7] {
            let mut label = plain(Display::Flex);
            label.padding.top = dp(0.5 * text as f32);
            label.border_widths.top = px(0.25);
            t.add(0, text, label);
        }
        emit(t);

        let mut t = tree("block-margins", scale, plain(Display::Block));
        for offset in [4., -8., 3., 0., -2.] {
            let mut block = plain(Display::Block);
            block.margin.top = fixed(offset);
            block.margin.bottom = fixed(5.);
            block.margin.left = Length::Auto;
            block.size.width = fraction(0.7);
            let section = t.add(0, 0, block);
            let mut text = plain(Display::Block);
            text.margin.top = fixed(2.5);
            text.margin.bottom = fixed(-2.5);
            t.add(section, 18, text);
        }
        emit(t);

        for &min_size in TRACKS {
            let mut grid = plain(Display::Grid);
            grid.size.width = fixed(197.);
            grid.grid_cols = Some(GridTemplate {
                repeat: 3,
                min_size,
            });
            grid.grid_rows = Some(GridTemplate {
                repeat: 2,
                min_size,
            });
            grid.padding = all(dp(1.5));
            grid.gap = size(dp(3.), dp(2.));
            let mut t = tree("grid-placement", scale, grid);
            for (index, col) in [
                Line(1)..Span(2),
                Line(-2)..Line(-1),
                Auto..Auto,
                Span(2)..Auto,
                Auto..Auto,
            ]
            .into_iter()
            .enumerate()
            {
                let mut item = plain(Display::Flex);
                item.grid_location = Some(GridLocation {
                    row: Auto..Auto,
                    column: col,
                });
                let id = t.add(0, 0, item);
                t.add(id, (index + 1) as u8 * 3, plain(Display::Flex));
            }
            emit(t);
        }

        let mut t = tree("deep-flex", scale, plain(Display::Flex));
        t.stretch = Some(size(Pixels(315.5), Pixels(231.25)));
        let mut parent = 0;
        for i in 0..12 {
            let mut item = plain(Display::Flex);
            item.size = size(fraction(0.97), fraction(0.97));
            item.align_items = Some(AlignItems::Center);
            item.justify_content = Some(AlignContent::Center);
            item.padding.top = DefiniteLength::Fraction(0.02);
            item.padding.right = dp(i as f32 * 0.125);
            parent = t.add(parent, 0, item);
        }
        t.add(parent, 17, plain(Display::Flex));
        emit(t);
    }
}

struct Random(u64);
impl Random {
    fn below(&mut self, n: u32) -> u32 {
        self.0 = self
            .0
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        ((self.0 >> 32) as u32) % n
    }
    fn one(&mut self, n: u32) -> bool {
        self.below(n) == 0
    }
    fn pick<T: Copy>(&mut self, x: &[T]) -> T {
        x[self.below(x.len() as u32) as usize]
    }
    fn amount(&mut self, n: u32) -> f32 {
        self.below(n * 4 + 1) as f32 * 0.25
    }
    fn length(&mut self) -> Length {
        match self.below(10) {
            0..=3 => Length::Auto,
            4..=6 => fixed(self.amount(100)),
            7 => rem(self.amount(4)),
            _ => fraction(self.pick(&[0., 0.2, 0.33333334, 0.5, 0.75, 1.])),
        }
    }
    fn padding(&mut self) -> DefiniteLength {
        match self.below(6) {
            0 => DefiniteLength::Fraction(self.pick(&[0.025, 0.05, 0.1])),
            1 => DefiniteLength::Absolute(AbsoluteLength::Rems(self.amount(1))),
            _ => dp(self.amount(6)),
        }
    }
    fn style(&mut self, display: Display) -> Style {
        let mut s = plain(display);
        s.size = size(self.length(), self.length());
        if self.one(4) {
            s.min_size.width = fixed(self.amount(22));
        }
        if self.one(6) {
            s.min_size.height = rem(self.amount(2));
        }
        if self.one(5) {
            s.max_size.width = fixed(self.amount(60) + 32.);
        }
        if self.one(6) {
            s.max_size.height = fraction(0.75);
        }
        if self.one(8) {
            s.aspect_ratio = Some(self.pick(&[0.5, 1., 1.5, 2.]));
        }
        if self.one(2) {
            s.padding = all(self.padding());
            s.padding.left = self.padding();
        }
        if self.one(4) {
            s.border_widths = all(px(self.amount(2)));
        }
        if self.one(3) {
            s.margin = all(fixed(self.amount(8) - 3.));
        }
        if self.one(7) {
            s.margin.left = Length::Auto;
        }
        if self.one(3) {
            s.align_self = Some(self.pick(ITEMS));
        }
        if self.one(3) {
            s.align_items = Some(self.pick(ITEMS));
        }
        if self.one(3) {
            s.align_content = Some(self.pick(ALIGN));
        }
        if self.one(3) {
            s.justify_content = Some(self.pick(ALIGN));
        }
        if self.one(6) {
            let overflow = [
                Overflow::Visible,
                Overflow::Hidden,
                Overflow::Clip,
                Overflow::Scroll,
            ];
            s.overflow = Point {
                x: self.pick(&overflow),
                y: self.pick(&overflow),
            };
            s.scrollbar_width = px(self.amount(4));
        }
        if self.one(2) {
            s.gap = size(self.padding(), self.padding());
        }
        if self.one(2) {
            s.flex_grow = self.amount(2);
        }
        if self.one(3) {
            s.flex_shrink = self.amount(2);
        }
        if self.one(3) {
            s.flex_basis = self.length();
        }
        s.flex_direction = self.pick(&[
            FlexDirection::Row,
            FlexDirection::Column,
            FlexDirection::RowReverse,
            FlexDirection::ColumnReverse,
        ]);
        s.flex_wrap = self.pick(&[
            FlexWrap::NoWrap,
            FlexWrap::NoWrap,
            FlexWrap::Wrap,
            FlexWrap::WrapReverse,
        ]);
        if display == Display::Grid {
            s.grid_cols = Some(GridTemplate {
                repeat: 1 + self.below(4) as u16,
                min_size: self.pick(TRACKS),
            });
            if self.one(2) {
                s.grid_rows = Some(GridTemplate {
                    repeat: 1 + self.below(3) as u16,
                    min_size: self.pick(TRACKS),
                });
            }
        }
        s
    }
    fn space(&mut self) -> AvailableSpace {
        match self.below(8) {
            0 => AvailableSpace::MinContent,
            1 => AvailableSpace::MaxContent,
            2 => AvailableSpace::Definite(Pixels(0.)),
            _ => AvailableSpace::Definite(Pixels(self.amount(200) + 64.)),
        }
    }
    fn tree(&mut self, index: usize) -> Tree {
        let display = [Display::Flex, Display::Block, Display::Grid][index % 3];
        let name = ["random-flex", "random-block", "random-grid"][index % 3];
        let mut t = tree(name, self.pick(SCALES), self.style(display));
        t.rem = Pixels(self.pick(&[10., 13.25, 16., 17.5, 20.]));
        t.available = size(self.space(), self.space());
        if self.one(3) {
            t.stretch = Some(size(Pixels(235.5), Pixels(126.25)));
        }
        let mut parents = vec![0];
        for i in 1..(6 + self.below(10)) {
            let parent = if i <= 2 { 0 } else { self.pick(&parents) };
            let display = self.pick(&[Display::Flex, Display::Block, Display::Grid, Display::Flex]);
            let mut s = self.style(display);
            if self.one(18) {
                s.display = Display::None;
            }
            if self.one(6) {
                s.position = Position::Absolute;
                s.inset.left = fixed(self.amount(32) - 8.);
                s.inset.top = self.length();
                if self.one(3) {
                    s.inset.right = fraction(0.1);
                }
            } else if self.one(5) {
                s.inset.top = fixed(self.amount(8) - 4.);
            }
            if t.nodes[parent as usize].style.display == Display::Grid && self.one(3) {
                use GridPlacement::*;
                s.grid_location = Some(GridLocation {
                    row: Auto..Auto,
                    column: self.pick(&[Auto, Line(1), Line(-2)])..Span(1 + self.below(2) as u16),
                });
            }
            let text = if i > 1 && self.one(3) {
                1 + self.below(32) as u8
            } else {
                0
            };
            let id = t.add(parent, text, s);
            if text == 0 && (i == 1 || self.one(2)) {
                parents.push(id);
            }
        }
        t
    }
}

fn main() {
    let mut args = std::env::args().skip(1);
    let seed: u64 = args.next().unwrap().parse().unwrap();
    let count: usize = args.next().unwrap().parse().unwrap();
    let only: Option<usize> = args.next().map(|s| s.parse().unwrap());
    let mut rng = Random(seed);
    let mut index = 0;
    let mut out = io::BufWriter::new(io::stdout().lock());
    out.write_all(&seed.to_le_bytes()).unwrap();
    let mut emit = |tree: Tree| {
        if only.is_none_or(|n| n == index) {
            if only.is_some() {
                eprintln!("case {index}: {tree:#?}");
            }
            let mut bytes = Vec::new();
            tree.write_case(seed, index, &mut bytes);
            out.write_all(&bytes).unwrap();
        }
        index += 1;
    };
    examples(&mut emit);
    let mut t = tree("retained-height", 1., plain(Display::Block));
    t.rem = Pixels(20.);
    let parent = t.add(0, 0, plain(Display::Block));
    let mut absolute = plain(Display::Flex);
    absolute.position = Position::Absolute;
    absolute.inset.top = fraction(1.);
    absolute.max_size.height = fraction(0.75);
    let child = t.add(parent, 0, absolute);
    let mut sibling = plain(Display::Block);
    sibling.size.height = rem(1.);
    t.add(parent, 0, sibling);
    let mut inner = plain(Display::Block);
    inner.size.height = fixed(47.25);
    t.add(child, 0, inner);
    emit(t);
    for i in 0..count {
        emit(rng.tree(i));
    }
    if only.is_some_and(|n| n >= index) {
        eprintln!("Case outside generated suite of {index} trees");
        std::process::exit(2);
    }
    out.flush().unwrap();
}
