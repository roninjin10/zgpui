//! Deterministic input and expected-output generator. The comparison script
//! supplies wrapper.rs from the verified upstream checkout at build time.
#![allow(dead_code)]

use std::collections::HashMap as FxHashMap;
use std::fs::File;
use std::io::{self, BufWriter, Write};
use std::sync::Arc;
use wrapper::*;

mod tables;
mod wrapper;

type Pixels = f32;
type SharedString = String;
type FontId = usize;

fn px(x: f32) -> f32 {
    x
}

#[derive(Clone)]
pub struct TextRun {
    len: usize,
}

struct TextSystem;

impl TextSystem {
    fn layout_width(&self, _: FontId, _: Pixels, c: char) -> Pixels {
        (c as u32 % 9 + 1) as f32 * 0.25
    }
}

fn random(mut seed: u32) -> impl FnMut() -> usize {
    move || {
        seed ^= seed << 13;
        seed ^= seed >> 17;
        seed ^= seed << 5;
        seed as usize
    }
}

fn byte(n: usize) -> u8 {
    n.try_into().expect("vector field exceeds one byte")
}

fn breaks() -> io::Result<()> {
    let segmenter = icu_segmenter::LineSegmenter::new_for_non_complex_scripts(Default::default());
    let data = icu_segmenter::provider::Baked::SINGLETON_SEGMENTER_BREAK_LINE_V1;
    let mut symbols = ['?'; 55];
    for cp in (0..=0x10ffff).rev() {
        if let Some(c) = char::from_u32(cp) {
            symbols[data.property_table.get32(cp) as usize] = c;
        }
    }
    let mut rng = random(0xa85cbd97);
    let mut out = BufWriter::new(File::create("breaks.bin")?);
    for i in 0..40000 {
        let text = if i < 55 * 55 {
            [symbols[i / 55], symbols[i % 55]]
                .into_iter()
                .collect::<String>()
        } else {
            (0..rng() % 60)
                .map(|_| {
                    if rng() % 3 == 0 {
                        char::from_u32((rng() % 0x110000) as u32).unwrap_or(' ')
                    } else {
                        symbols[rng() % 55]
                    }
                })
                .collect::<String>()
        };
        let offsets = segmenter.segment_str(&text).collect::<Vec<_>>();
        out.write_all(&[byte(text.len()), byte(offsets.len())])?;
        out.write_all(text.as_bytes())?;
        for offset in offsets {
            out.write_all(&[byte(offset)])?;
        }
    }
    out.flush()
}

fn wrapping() -> io::Result<()> {
    let mut wrapper = LineWrapper::new(1, 10.0, Arc::new(TextSystem), Default::default());
    let mut rng = random(0xbae6cddf);
    let atoms = [
        "a",
        "x",
        "b",
        " ",
        " ",
        ",",
        "!",
        "-",
        "/",
        "(",
        "🙂",
        "👩‍💻",
        "👍🏽",
        "か",
        "漢",
        "。",
        "e\u{301}",
        "ג",
        "ا",
        "ก",
        "ๆ",
        "\r\n",
        "\n",
        "\t",
        "\u{200b}",
        "\u{a0}",
        "🇯🇵",
        "\u{301}",
        "1️⃣",
    ];
    let mut out = BufWriter::new(File::create("wrap.bin")?);
    for i in 0..6000 {
        let text = (0..rng() % 30)
            .map(|_| atoms[rng() % atoms.len()])
            .collect::<String>();
        let quarter_pixels = byte(rng() % 61);
        let width = quarter_pixels as f32 * 0.25;
        let limit = rng() % 5;
        let extra = i % 3;
        let indent = match extra {
            0 => IndentAdjustment::NoIndent,
            1 => IndentAdjustment::SameIndent,
            _ => IndentAdjustment::ExtraColumns(2),
        };
        let boundaries = wrapper
            .wrap_line(&[LineFragment::text(&text)], width, indent)
            .collect::<Vec<_>>();
        out.write_all(&[
            byte(text.len()),
            quarter_pixels,
            byte(limit),
            byte(extra),
            byte(boundaries.len()),
        ])?;
        out.write_all(text.as_bytes())?;
        for b in boundaries {
            out.write_all(&[byte(b.ix), byte(b.next_indent as usize)])?;
        }
        for direction in [TruncateFrom::Start, TruncateFrom::End, TruncateFrom::Middle] {
            let (one, _) = wrapper.truncate_line(text.clone(), width, "…", &[], direction);
            let (multi, _) =
                wrapper.truncate_wrapped_line(text.clone(), width, limit, "…", &[], direction);
            for value in [one, multi] {
                out.write_all(&[byte(value.len())])?;
                out.write_all(value.as_bytes())?;
            }
        }
    }
    out.flush()
}

fn main() -> io::Result<()> {
    tables::emit();
    breaks()?;
    wrapping()
}
