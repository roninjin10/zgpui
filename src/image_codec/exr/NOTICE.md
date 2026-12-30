# OpenEXR references and test images

The EXR decoder in this directory is Zig code. Its reference is the GPUI
dependency set at revision `8033604e6b36262fd4548998ff5d0091d824ff37`.
The image selection and conversion behavior follows
[`image` 0.25.10](https://docs.rs/crate/image/0.25.10/source/src/codecs/openexr.rs).
The block formats, Huffman code assignment, wavelet transforms, DWA
channel rules, color transforms and inverse DCT follow
[`exr` 1.74.3](https://docs.rs/crate/exr/1.74.3/source/src/compression/)
and the OpenEXR format. See the [OpenEXR and exrs BSD-3-Clause notices](LICENSE.md).
Include those notices in binary redistributions.

The files under `fixtures/` contain original numeric patterns generated
for these tests with OpenEXR 3.4.4. Each adjacent `.exr.bgra` is the
expected output from loading the file with `image::open` using the
versions above, converting via `to_rgba8()`, then swapping the first
and third byte of every pixel. Expected pixels are stored in row-major
order without padding or a header. The test suite uses the stored data
directly. It requires no Rust or C++ tools.

| File stem | Dimensions | Decoder behavior |
| --- | --- | --- |
| piz | 37 × 35 | HALF color and alpha, FLOAT depth, UINT ID, partial scanline block |
| pxr24 | 13 × 17 | HALF alpha and blue, UINT green, FLOAT red and depth |
| b44 | 11 × 9 | Partial 4 × 4 blocks with raw FLOAT and UINT planes |
| b44a | 13 × 35 | Uniform and varying blocks, linearly quantized green |
| dwaa | 19 × 35 | Huffman AC, grouped RGB, RLE alpha and auxiliary channels |
| dwab | 13 × 259 | Huffman AC over a 256-row group and a short final group |
| dwa-tile | 13 × 11 | One tile, deflated AC and standalone color planes of mixed types |
| many | 2 × 2 | ZIP, RGBA plus 68 auxiliary HALF channels |
| multi | 27 × 19 | Three parts written in reverse order. A mipmapped luminance part precedes tiled RGBA and a second RGB-capable part |
| y | 3 × 3 | Luminance only. The reference rejects this file |

At zero-based coordinates `x,y`, the main HALF pattern uses
`B = ((x + 2*y) % 8) / 7`, `G = ((floor(y/2) + 1) % 11) * 0.102`
and `R = ((floor(x/2) + floor(y/3)) % 19) / 17`. Alpha alternates
between 1 and 0.25 every four columns. The B44A case sets all three
colors to 0.5 where `x < 8` and `y < 24`. Mixed-type variants use
`(x xor y) & 1` for the UINT plane and `((47*x + 19*y) % 100) / 97.5`
for FLOAT red. Depth is `(x + y) % 151` and luminance is `(x + y) % 4`.
Tile dimensions are 13 × 11 with upward rounding of mip levels.
