//! Temporary Cargo bin in the pinned gpui_visual_tests workspace. The checked-in
//! GPUI sources, lockfile, font loader and native text systems stay untouched.
use anyhow::{Context, Result, ensure};
use gpui::{
    Font, FontFeatures, FontId, FontRun, FontStyle, FontWeight, LineLayout, Pixels,
    PlatformTextSystem, font, px,
};
use gpui_visual_tests::{FALLBACK_FONTS, bundled_fonts, fallback_fonts};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{collections::HashMap, fs, path::PathBuf};

#[derive(Deserialize)]
struct Corpus {
    files: Vec<String>,
    fallbacks: Vec<String>,
    cases: Vec<Case>,
}

#[derive(Deserialize)]
struct Case {
    name: String,
    size: f32,
    runs: Vec<Span>,
}

#[derive(Deserialize)]
struct Span {
    text: String,
    family: Option<String>,
    weight: Option<f32>,
    #[serde(default)]
    italic: bool,
    #[serde(default)]
    disable_calt: bool,
    #[serde(default)]
    prefix: Vec<String>,
}

fn hit(line: &LineLayout, x: Pixels) -> Value {
    json!({
        "x": f32::from(x),
        "exact": line.index_for_x(x),
        "closest": line.closest_index_for_x(x),
    })
}

struct Trace<'a> {
    platform: &'a dyn PlatformTextSystem,
    faces: HashMap<FontId, Value>,
}

impl Trace<'_> {
    fn face(&mut self, id: FontId) -> Result<Value> {
        if let Some(face) = self.faces.get(&id) {
            return Ok(face.clone());
        }
        let file = self
            .platform
            .font_data(id)
            .context("no selected font data")?;
        let data: &[u8] = file.data.as_ref().as_ref();
        let hash = data.iter().fold(0xcbf29ce484222325u64, |v, b| {
            (v ^ u64::from(*b)).wrapping_mul(0x100000001b3)
        });
        let face = json!({"index": file.index, "bytes": data.len(), "fnv1a": hash});
        self.faces.insert(id, face.clone());
        Ok(face)
    }

    fn record(&mut self, case: &Case, gallery_fallbacks: bool) -> Result<Value> {
        let mut text = String::new();
        let mut inputs = Vec::new();
        let mut requested = Vec::new();
        for span in &case.runs {
            text.push_str(&span.text);
            let prefix: Vec<_> = span.prefix.iter().map(String::as_str).collect();
            let descriptor = Font {
                weight: FontWeight(span.weight.unwrap_or(400.0)),
                style: if span.italic {
                    FontStyle::Italic
                } else {
                    FontStyle::Normal
                },
                features: if span.disable_calt {
                    FontFeatures::disable_ligatures()
                } else {
                    FontFeatures::default()
                },
                fallbacks: gallery_fallbacks.then(|| fallback_fonts(&prefix)),
                ..font(
                    span.family
                        .clone()
                        .unwrap_or_else(|| "IBM Plex Sans".into()),
                )
            };
            let font_id = self.platform.font_id(&descriptor)?;
            requested.push(self.face(font_id)?);
            inputs.push(FontRun {
                len: span.text.len(),
                font_id,
            });
        }
        let line = self.platform.layout_line(&text, px(case.size), &inputs);
        let mut runs = Vec::new();
        for run in &line.runs {
            let glyphs: Vec<_> = run
                .glyphs
                .iter()
                .map(|g| {
                    let advance = self
                        .platform
                        .advance(run.font_id, g.id)
                        .ok()
                        .map(|v| [v.width, v.height]);
                    json!({
                        "id": g.id.0, "index": g.index,
                        "x": f32::from(g.position.x), "y": f32::from(g.position.y),
                        "emoji": g.is_emoji, "advance": advance,
                    })
                })
                .collect();
            let m = self.platform.font_metrics(run.font_id);
            let b = m.bounding_box;
            runs.push(json!({
                "face": self.face(run.font_id)?,
                "metrics": {
                    "units_per_em": m.units_per_em, "ascent": m.ascent, "descent": m.descent,
                    "line_gap": m.line_gap, "underline_position": m.underline_position,
                    "underline_thickness": m.underline_thickness,
                    "cap_height": m.cap_height, "x_height": m.x_height,
                    "bounds": [b.origin.x, b.origin.y, b.size.width, b.size.height],
                },
                "glyphs": glyphs,
            }));
        }

        let mut carets = Vec::new();
        for index in text.char_indices().map(|(i, _)| i).chain([text.len()]) {
            let face = line
                .font_id_for_index(index)
                .map(|id| self.face(id))
                .transpose()?;
            carets.push(
                json!({"index": index, "face": face, "hit": hit(&line, line.x_for_index(index))}),
            );
        }
        let mut hits: Vec<_> = (0..130)
            .map(|i| hit(&line, px((i as f32 - 1.0) * 3.25)))
            .collect();
        hits.push(hit(&line, line.width));
        hits.push(hit(&line, px(4096.0)));
        Ok(json!({
            "name": case.name, "text": text, "requested": requested, "len": line.len,
            "size": f32::from(line.font_size), "width": f32::from(line.width),
            "ascent": f32::from(line.ascent), "descent": f32::from(line.descent),
            "runs": runs, "carets": carets, "hits": hits,
        }))
    }
}

fn main() -> Result<()> {
    let root = PathBuf::from(std::env::args_os().nth(1).context("missing Zig root")?);
    let corpus: Corpus =
        serde_json::from_slice(&fs::read(root.join("tools/shaping/corpus.json"))?)?;
    let fonts = bundled_fonts()?;
    ensure!(fonts.len() == corpus.files.len(), "font counts differ");
    ensure!(
        corpus
            .fallbacks
            .iter()
            .map(String::as_str)
            .eq(FALLBACK_FONTS),
        "fallback lists differ"
    );
    for (path, file) in corpus.files.iter().zip(&fonts) {
        let zig = fs::read(root.join("src/visual_tests/fonts").join(path))?;
        ensure!(&zig[..] == &file[..], "font bytes differ for {path}");
    }

    let platform = gpui_platform::current_text_system();
    platform.add_fonts(fonts)?;
    let mut trace = Trace {
        platform: platform.as_ref(),
        faces: HashMap::new(),
    };
    let native_cases: Vec<Case> = if cfg!(target_os = "macos") {
        serde_json::from_slice(&fs::read(root.join("tools/shaping/macos.json"))?)?
    } else {
        Vec::new()
    };
    for (cases, gallery_fallbacks) in [(&corpus.cases, true), (&native_cases, false)] {
        for case in cases {
            let row = trace
                .record(case, gallery_fallbacks)
                .with_context(|| format!("shaping {}", case.name))?;
            println!("{row}");
        }
    }
    Ok(())
}
