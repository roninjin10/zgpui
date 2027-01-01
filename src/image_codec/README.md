# Portable GPUI raster images

This module implements the raster behavior of `assets/image_adapter.rs`
and `assets/image.rs` at GPUI revision
`8033604e6b36262fd4548998ff5d0091d824ff37`. It works on owned or borrowed
memory and never opens files, requests a URL or calls a platform image
service.

## Registration and ownership

Run `@import("build/image_codec.zig").add(b, gpui)` immediately after the
SVG module setup. The build shares the [existing dependency pins and
licenses](../../vendor/svg/README.md) for z2dimg, z2d, VP8 and RIFF.
An isolated build-cache copy of z2dimg uses `straight.zig` to keep
straight channels in the codec's private ARGB scratch surfaces. This
keeps RGB values at zero alpha intact without changing the surfaces
used by SVG. There is no additional package download or Rust runtime.

Use a thread-safe allocator that outlives all returned handles. Transfer
the decoder to `image_loader.Services` at application setup.

```zig
var services: image_loader.Services = .{
    .decoder = try image_codec.initImageDecoder(allocator),
};
defer services.deinit();
var rendered = try image.toImageDataWith(&services, &services.decoder);
defer rendered.deinit();
```

The core `assets.DefaultImageDecoder` still permits applications without
raster decoding. Unsupported declarations and unknown signatures return
null so a resource loader can try SVG. A declared MIME type selects the
reader. Recognized malformed images report an error. TGA requires an
explicit declaration and has no advertised extension. The default
upstream feature set has no AVIF or PCX reader.

`ImageCodec.init(allocator)` is a lightweight direct adapter. Its
`formats()` and `extensions()` borrow static storage. Its
`convertClipboardImage` retains an identical representation byte for
byte and otherwise encodes the primary frame. `convertToPng` returns an
owned slice for clipboard providers that sniff the input bytes. Free
this slice with the allocator passed in. The other encoding APIs return
owned `assets.Image` handles. Call `deinit()` on each one.

`RenderImage.frameDuration(index)` returns the original duration. Legacy `RenderImage.delay(index).numerDenomMs()` returns a pair of 32-bit integers representing milliseconds. Delays beyond the representable range saturate at 4,294,967,295 ms, including cases where image 0.25.10 can overflow during rounding.

`g.RenderImage.fromRgba(allocator, width, height, bytes)` consumes straight RGBA8 on success and creates one zero-delay frame. Exact-size buffers convert in place. On error the caller retains the original bytes.

`fromRgba` and `frameFromRgba` take ownership on success. They exchange
red and blue and trim trailing capacity. `fromLegacyFrames` copies
borrowed BGRA pixels and skips zero-area frames.

`RenderImage.fromOwnedLegacyFrames` takes distinct BGRA allocations from
the supplied allocator on success. It reuses tightly packed pixel buffers,
copies only visible bytes from padded ones, and releases skipped frames.
The caller retains the descriptor slice and, on error, every pixel buffer.

Decoded frames are
top-down, tightly packed, straight BGRA8 with a raw frame duration.
Static images use zero duration. EXIF correction applies to static
JPEG, PNG, WebP and TIFF images when orientation is available.

## Format support

| Format | Decode | Encode |
|---|---|---|
| PNG | Gray, RGB, indexed, alpha, 1–16 bit and Adam7. APNG uses its default image. | RGBA8 and APNG |
| JPEG | Huffman baseline, extended sequential and progressive 8-bit, including grayscale, CMYK and YCCK | Baseline 8-bit. Alpha is discarded. Quality is a fraction from 0 to 1. |
| WebP | Lossy VP8, lossless VP8L, animation and alpha | Lossless stills and timed full-canvas frames |
| GIF | GIF87a and GIF89a including interlace, cropped rectangles, delays and disposal | Still and animated. Alpha threshold 128, exact palette up to 256 entries, then a 6×7×6 color cube. |
| ICO | Embedded PNG expanding to RGBA8 or DIB with highest declared depth, then largest area | One embedded PNG |
| BMP | Windows and OS/2 bitmaps supported by z2dimg | Windows bitmap |
| TIFF | First page, classic TIFF or declared BigTIFF with 32-bit-addressable fields, tiles or strips, chunky or planar | Little-endian classic TIFF, straight RGBA8, one or more pages |
| TGA | Declared RGB555, BGR24, BGRA32, grayscale with optional alpha, 8/16-bit palette indices, raw and RLE | Top-down uncompressed BGRA32 |
| PNM | P1–P7, ASCII and binary, packed bits and 8/16-bit samples | RGBA PAM |
| farbfeld | RGBA16 big endian | RGBA16 big endian |
| OpenEXR | First flat RGB or RGBA part, UINT, HALF and FLOAT, scanlines or full-resolution tiles, NONE, RLE, ZIPS, ZIP, PIZ, PXR24, B44, B44A, DWAA and DWAB | Uncompressed RGBA FLOAT scanlines |
| QOI | RGB and RGBA | RGBA |
| DDS | First surface, first mip, DXT1/3/5 or DX10 BC1/2/3 | Read only |
| Radiance HDR | RGBE scanlines with legacy or planar RLE | RGBE, with opaque output |

`encodeBgra` accepts a bitmap and `encodeFrame` selects a poster frame.
`encode` preserves the frame count or rejects a still-only destination.
GIF, WebP and APNG require equally sized frames. Encoded TIFF pages may
differ in size. Loop count zero means indefinite playback. GIF uses
centisecond timing. WebP uses millisecond timing. Re-encoding starts
from decoded pixels and omits source metadata, profiles and filenames.

## Limits and differences

- The defaults check 512 MiB per still image and 128 MiB per animation
  frame, including native output depth and the BGRA allocation. GIF
  checks the unclipped frame descriptor too. Decoder working storage
  and the compressed input are separate from those limits. A caller
  needing a hard process budget should also bound the allocator.
- As an additional bound, animations permit at most 1,024 frame
  attempts and 268,435,456 cumulative pixels for both stored snapshots
  and decoded frame rectangles. The first canvas is transparent.
  GIF can skip damaged frames when a sub-block boundary is available.
  WebP playback stops at the first frame error and retains earlier frames.
  Both formats reject animations with no valid frames. Resource and
  allocation errors fail the complete image.
- PAM validates the declared tuple against the depth and maximum. As in
  image 0.25.10, omitting the tuple selects byte samples. PNM samples
  above the declared maximum saturate within their storage type except
  for bitmap and BLACKANDWHITE channels, which require zero or one.
  Plain PNM accepts comments in the header and requires complete decimal
  samples in the raster. P1 permits adjacent single-bit digits.
- The TIFF reader handles unsigned 1/2/4/8/16/32-bit and floating
  32-bit samples, grayscale, palette, RGB(A) and CMYK. It supports
  uncompressed data, PackBits, LZW, Deflate, bilevel CCITT Group 4
  and 8-bit JPEG strips or tiles. Horizontal and floating-point
  predictors work with planar and interleaved samples. RGB alpha
  channels retain their stored values, including associated alpha.
  Non-color bands following RGB(A) or CMYK are ignored. Group 3,
  optional Group 4 extension mode, raw subsampled YCbCr and arbitrary
  multispectral interpretation are unsupported. The [CCITT code
  tables](tiff/fax_codes.zig) include the MIT notice for fax 0.2.7.
- EXR accepts flat single-part and multipart files with unit sampling.
  It selects the first part containing exact channel names R, G and B.
  A is optional. Other channels contribute to the storage limit. The
  decoder reads the highest resolution, crops the data window to the
  display window and clips sample values to the normalized interval for
  8-bit display. Deep data, subsampled channels, luminance-only images
  and HTJ2K compression are unsupported. See the [EXR notices and
  fixtures](exr/NOTICE.md). Radiance expects Y followed by X in the
  resolution line.
- JPEG reconstruction targets zune-jpeg 0.5.15, including its two-pass
  integer inverse DCT, rounding after each chroma filter and fixed-point
  YCbCr conversion. It accepts horizontal sampling factors 1, 2 and 4
  and vertical factors 1 through 4. Arithmetic, lossless, hierarchical
  and 12-bit JPEG files are unsupported. JPEG output is checked byte for
  byte on the fixtures below. Other decoders can use different rounding
  and interpolation.
- WebP uses the VP8 decoder's smooth chroma interpolation and integer
  color conversion. The fixtures below match image-webp 0.2.5 byte for
  byte. Other decoders may use different chroma filters. Animated frames
  share a straight RGBA canvas. Disposal clears to transparent black and
  the ANIM background color is a hint. Images that declare RGB output
  export opaque pixels, including uncovered canvas regions. The lossless
  WebP writer uses literal codes to bound working memory. The adapter
  preserves raw delays and pixels without a color-management step.

The test suite uses GPUI reference fixtures, native size boundaries,
malformed records, orientation mappings, transparent clipboard pixels,
animated and static round trips, and exhaustive allocation failure
injection on representative formats.

## JPEG fixtures

The [JPEG tests](jpeg/tests.zig) use original synthetic rasters encoded
with libjpeg-turbo 3.2.0. Coordinates start at zero and channel values
wrap modulo 256. The RGB pattern is `(81x+27y+43, 11xy+131, 17x²−59y+11)`.
The CMYK pattern is `(7x+23, 73y, 31x+19y, 5x+3y+72)`.

The file names give the sampling or color space, dimensions and mode.
For RGB input, `cjpeg` used quality 83 for `base`, quality 92 with
`-progressive` for `progress` and quality 5 with `-restart 3B` for
`wide`. The latter exercises 16-bit quantization tables. The `mixed`
sample factors are `2x2,1x1,1x2`, `3v` uses `1x3,1x1,1x1` and `410`
uses `4x2,1x1,1x1`. The CMYK and YCCK encoders used quality 90.

Each `.jpg.bgra` file is an independent reference decoded by Rust
image 0.25.10 with zune-jpeg 0.5.15. The reference applies the
decoder's orientation, converts to RGBA8 and swaps red and blue.
The Zig tests read the checked-in inputs and expected bytes offline.

## WebP fixtures

The [WebP tests](webp/tests.zig) use synthetic rasters encoded with
libwebp 1.6.0. The first pattern uses the RGB formula above and alpha
`9x+79y`. The second uses `(103⌊x/8⌋+2y, 61⌊y/9⌋+x, 3x−2y+90)` and
alpha `17(3+xy)`. The third uses `(192,69,233)` and cycles alpha through
0, 1, 128, 254 and 255 along diagonals. The fourth uses
`(17x,93y,97xy)` and alpha from `[6,46,129,201,225,255]` at index
`(2x+y) % 6`. Values wrap modulo 256.

Standalone names give the encoding, dimensions and zero-based pattern.
The `sharp` and `coarse` encodings use opaque VP8 at qualities 83 and 8
with strong and simple filters. The `packed` and `raw` encodings use
quality 53 with compressed alpha and quality 67 with uncompressed
alpha. The opacity cases clear the alpha hint in VP8L or VP8X.
The small animations mix VP8, ALPH and VP8L chunks with even frame
offsets, explicit delays and the ANMF blend and disposal flags. The
`alpha-pairs` animation overlays RGB (214,109,12) at alpha x on RGB
(19,142,254) at alpha y for every combination of alpha bytes.

Rust image 0.25.10 with image-webp 0.2.5 supplied the reference RGBA
frames. Each `.bgra` file holds the corresponding full-canvas frames in
order with red and blue exchanged. The alpha-pair test stores the SHA-256
of the two concatenated BGRA frames. The [blend calculation](backend.zig)
adapts [image-webp 0.2.5](https://crates.io/crates/image-webp/0.2.5)
under its [MIT license](webp/LICENSE-image-webp).
