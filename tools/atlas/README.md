# Texture atlas verification

The GPU allocators in GPUI use etagere 0.3.1. The Zig port uses sorted free spans and preserves the placement order, including rounding shelf heights, reserving split tails, reusing holes and coalescing neighboring shelves. A handle exposes only the requested pixel bounds. Invalidating a handle and reusing the texels are separate operations.

The library test named `GPU shelf selection` replays 32,768 allocation and free operations on each of four page sizes. It checks the trace digest and number of live allocations, frees all the survivors and verifies the whole page can be reused.

To reproduce the reference digests with Cargo from the repository root, use the following commands.

```sh
cargo +1.100.0 new --vcs none --bin target/atlas-reference
cp tools/atlas/reference.rs target/atlas-reference/src/main.rs
echo 'etagere = "=0.3.1"' >>target/atlas-reference/Cargo.toml
cargo +1.100.0 run --manifest-path target/atlas-reference/Cargo.toml
```

The checksum in GPUI's Cargo.lock for the etagere crate is `482e9b9608874cd691324c61fcc7cc796cf3f7d309b4a6ba4291e240e158fc6f`. This reference program is independent of the library build.
