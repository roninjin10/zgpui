# Line wrapping comparison

Run this optional check from the zgpui root with Python 3.9+, Zig 0.17.1, Cargo and a Rust compiler supporting the 2024 edition on `PATH`. Give it a local [GPUI source tree at revision 5a09cf5](https://github.com/zed-industries/gpui/tree/5a09cf57d011855eba165537805d8cb2b07238e4).

```sh
python3 tools/line_wrapper/compare.py --checkout ../gpui
```

The command uses Cargo's locked dependencies for the reference generator only. Add `--offline` to use an existing local crate cache. No Rust toolchain or runtime is needed by the Zig library.

The script reads the upstream checkout without changing it. It checks the repository pin, the Git HEAD when present, and the SHA-256 digests of the upstream Cargo lockfile and `crates/gpui/src/text_system/line_wrapper.rs`. It compiles the upstream wrapping logic in a temporary directory with a synthetic text system. Both drivers assign each Unicode scalar an advance of `((codepoint % 9) + 1) / 4` pixels. The Rust harness substitutes plain strings, scalar pixel values, and a standard hash map for framework types.

The comparison makes three checks.

- It regenerates the strict, dictionary-free ICU4X 2.4.0 V1 line-breaking tables and compares the bytes to [data.zig](../../src/line_wrapper/data.zig). The [Unicode license](../../src/line_wrapper/UNICODE-LICENSE.txt) covers these tables.
- It compares every line-break offset for 40,000 strings. The first 3,025 cover all pairs of input property slots, followed by randomized strings using the xorshift32 seed `0xa85cbd97`.
- It compares wrap offsets, continuation indentation and six truncation outputs for each of 6,000 generated strings using the xorshift32 seed `0xbae6cddf`. The generator uses ICU4X 2.4.0 and unicode-segmentation 1.14.0. Cases vary row limits, widths, indentation, whitespace, punctuation, writing systems, combining marks and emoji. All three directions are checked for both flat and wrapped truncation.

Both binary streams must match their pinned SHA-256 digests before the Zig comparison runs. Any difference fails the command. The temporary directory contains the generated sources, fixtures and executable. Normal module tests cover font-run styles, inline objects, shaped layouts, hit testing, frame caches and allocation failures separately.
