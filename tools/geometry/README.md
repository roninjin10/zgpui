# Geometry and refinement differential tests

Use Zig 0.17.1, Python 3.9 or newer and Rust 1.98 with Cargo. Run from
the Zig project root with a GPUI checkout or source archive at the revision
in `reference.json`.

```sh
zig test -j2 src/geometry.zig
zig test -j2 src/refineable.zig
python3 tools/geometry/compare.py --checkout ../gpui
python3 tools/geometry/compare.py --checkout ../gpui --offline --seed 42 --count 8192
```

The comparison checks the GPUI revision and the SHA-256 digests of the
upstream lock file, Rust source and included READMEs. It compiles the complete
`geometry.rs`, the original refinement trait and its actual procedural macro
as isolated crates. Only the `canonical_float_bits` function is needed from
`gpui_util`. Cargo uses the checked-in subset lock file with `--locked`.
Use `--offline` when the pinned crates are already cached and `--jobs 1` to
limit compilation parallelism. Temporary build output uses Python's temporary
directory. Set `TMPDIR` to select a different scratch volume.

Each run starts with all 400 ordered pairs of selected f32 bit patterns.
These include signed zero, subnormals, integer conversion thresholds,
infinities and both quiet and signaling NaNs. The default adds 2,048 random
pairs. The seed also selects signed and degenerate rectangles, scales, axes
and optional fields for every case. The Rust program writes each input and
its expected results to a little-endian stream. The Zig test replays that
stream and compares every output word, including the sign bit of zero.
A mismatch reports the case number, operation and expected and actual bits.
Reuse the same seed and a count that includes the failing case to reproduce.

The numerical checks cover anchors and midpoint radii, axis transforms,
half-open hit tests, empty and zero-area rectangles, intersect, union, join,
pixel rounding and saturation, assignment operators and rem resolution.
The generated refinement checks exercise nested points and sizes, sparse
optionals, a nonzero base default, reservation order, clearing and replacement,
direct conversion versus a cascade, applying changes, supersets and subtraction.
The ordinary Zig tests additionally check JSON, schemas, formatting, generic
user-defined units, ownership and allocation failures. The numerical harness
does not compare compiler-specific debug strings or process-local hash values.
