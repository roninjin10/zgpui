# SVG dependencies

These are the source modules used by `build/svg.zig`, pinned to the
zig-svg revision below and its transitive input revisions. All builds
are offline. Source files follow the local `@import` graph starting at
each library's module root. The optional Unicode URI module, test fonts,
examples, non-library programs and build scripts are excluded. The
original licenses and REUSE declarations accompany each dependency.
Trailing whitespace in license files has been normalized.

| Module directory | Upstream repository | Revision | Source licenses |
|---|---|---|---|
| `css` | https://git.jcollie.dev/jeff/zig-css.git | `90b69c6e816165f60073b96d5337abdb27b7f926` | MIT |
| `riff` | https://git.jcollie.dev/jeff/zig-riff.git | `65314921fc91f1c4e8c52f9bb1ff370eb84332b5` | MIT |
| `svg` | https://git.jcollie.dev/jeff/zig-svg.git | `f0d85d91f2a9469d20657b7b7d18f60ebcab5607` | MIT |
| `uri` | https://git.jcollie.dev/jeff/zig-uri.git | `b0908d4e1ab3a0e953c0ba40933bba65e84df0c2` | MIT |
| `vp8` | https://git.jcollie.dev/jeff/zig-vp8.git | `940c92375d7b841a03aa76f5223480834ac03a8f` | MIT |
| `z2d` | https://git.jcollie.dev/jeff/z2d.git | `e5644a116a307b4b648fda2c47405870274de91d` | MPL-2.0, see LICENSE for Cairo and Pixman notices |
| `z2dimg` | https://git.jcollie.dev/jeff/z2dimg.git | `2c861ac1a9e1ae6ce0497bcb50649b721d12ac08` | MIT |
| `z46` | https://git.jcollie.dev/jeff/z46.git | `e6e78894cb553d1f7c78a577dbb72c66d8b60bbc` | MIT |
| `zig_charset` | https://git.jcollie.dev/jeff/zig-charset.git | `4d63f8c30eeeb37f0aad9736f04568ec220a8c1a` | MIT, BSD-3-Clause and Unicode-3.0 on marked tables |
| `ztree` | https://git.jcollie.dev/jeff/ztree.git | `ab6223ca6b1759d843ee41f9a00605deeb9d38f3` | MIT |
| `zxml` | https://git.jcollie.dev/jeff/zxml.git | `e092a3ede2c0fa3d4ccd5c1157f11f7586f76d1b` | MIT |

## Local changes

* The GPUI build of `z2dimg/src/ico.zig` ranks directory entries by
  declared bit depth, then area, and validates both 16-bit hotspot fields
  against image 0.25.10's limit of 256. It applies complete bottom-up AND
  masks to uncompressed icons without discarding RGB. Embedded PNGs must
  expand to eight-bit RGBA before surface conversion. Their EXIF orientation
  is ignored inside an icon. A zero directory side
  matches 256 or more pixels. Allocation limits use the full embedded
  dimensions. SVG keeps exact dimension checks, area-first
  selection and its original alpha handling.

* In the private GPUI decoder, `z2dimg/src/gif.zig` requires the complete
  pixel stream for each frame, including pixels outside the canvas.
  Frames need a local or global palette. Indices beyond the selected
  table are transparent. SVG retains the original partial frame handling
  and opaque black palette fallback.

* `z2dimg/src/jpeg.zig` adds `decodeComponents` for TIFF. It writes
  upsampled, interleaved JPEG samples to a caller-sized buffer before
  color conversion. The private straight-alpha decoder in
  `build/image_codec.zig` selects GPUI's reconstruction and sampling rules.
  Its [integer IDCT and color conversion](z2dimg/src/jpeg/portable.zig)
  adapt [zune-jpeg 0.5.15](https://crates.io/crates/zune-jpeg/0.5.15)
  under the [MIT license](z2dimg/src/jpeg/LICENSE-zune-jpeg). SVG continues
  to use the original transform, interpolation and color conversion.
* The private image module selects image-webp 0.2.5's rules for ALPH
  declarations, reserved bits, preprocessing and animation frame chunk
  order in `z2dimg/src/webp.zig`.
  The SVG module keeps its existing checks and VP8 decoding path. See
  the [WebP tests and attribution](../../src/image_codec/README.md#webp-fixtures).
* The `uri` module root exports just the data URL parser. The `vp8`
  root, frame and header sources omit trailing test blocks and their
  generated picture fixtures. The VP8 chroma clamps in `rgb.zig` use
  explicit checked conversions to signed dimensions on 32-bit targets.
* `svg/src/raster.zig` adds optional callbacks for preselected platform
  faces and fallback selection. Text chunks span adjacent styles and end
  at absolute character positions. As in usvg 0.51.0, each span's
  fallback sees the complete chunk. A face covering the entire chunk
  replaces the original face for that span. Partial matches supply only
  missing characters. Measurement, anchor placement, path positioning and
  glyph drawing all use the selected face. It also adds a mode for omitting
  unavailable fonts and unresolved or malformed image resources. Other
  errors, including resource limit and allocation errors, still propagate.
* `svg/src/raster.zig` also accepts synchronous path and mask callbacks.
  GPUI uses these to rasterize fills, strokes and hairlines with the
  [coverage implementation](../../src/svg_renderer/coverage.zig). A callback
  may decline an unsupported operation before writing any pixels. In that
  case the SVG backend performs the operation.
* `z2d/src/text.zig` exposes character coverage from the retained
  font file for SVG font selection and preserves zero-width advances.
  Platform SVG text uses the optional single-precision glyph transform
  to match usvg placement before the outer SVG transform. TrueType
  outlines in `z2d/src/internal/Glyph.zig` retain half-unit coordinates
  between adjacent quadratic controls, as in read-fonts 0.47.0.
* `z2d/src/font.zig` and `z2d/src/internal/Glyph.zig` add the Unicode
  many-to-one encoding and format 13 character map lookup. Format 4 applies
  the glyph delta modulo 65536 in both addressing modes. All three modified
  z2d files remain under MPL-2.0. Distributors should make these files and
  the rest of the covered z2d source available under the accompanying MPL.

The GPUI entry point accepts SVG and bounded SVGZ. Rendering is static.
GPUI performs timed transforms in the scene compositor. The renderer uses
platform-provided font files and z2d's TrueType outline shaper. It does not
run scripts, load web fonts, follow URLs or fetch resources from nested SVGs.
