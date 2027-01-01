#!/usr/bin/env python3
"""Run pinned GPUI's layout engine and compare every node to Zig's output."""

import argparse
from hashlib import sha256
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PIN = "17109f07a5a7f75b484de73404341b40497c957a"
DIGESTS = {
    "Cargo.toml": "d637319759e985e38f0cbb21e07290b57cd0bf7eaf4ca3e9fa994c9987dd65e0",
    "crates/gpui/Cargo.toml": "36c6e2bb20815f6e99f6d7c66ea4528ad9641b9c1356443b0bbd9e7959446aef",
    "Cargo.lock": "67b595ce65797ac2792b0db1fd5282eea7797850169811c94eb3f0a0384c05cb",
    "taffy.rs": "356563d38245451b8054112d42a0b0788de699fca0a919c85dcfba216dac1103",
    "geometry.rs": "d76f4f1361b1ceec9f884def198026d155bc60eb7cddf2e983a0cc540b951a3e",
    "style.rs": "a61378bf48c86daf116e8d6065d606ac4e8ac060ddf1302ca350ef6325e11923",
    "util.rs": "5c83749e541bd6eb5899d0a1a77524fe1781214ad5913999ed702ddb5b0c7830",
}
SEED = 0x47505549
COUNT = 1000
VECTORS = {
    "cases.bin": "368cf9a0cc5cb2fbe107d568c95be45229c47909f8ff912114d6af72f7372c3f",
    "height-aware.bin": "21d10524d7ecee72142a214d90939246656001c314f256879d6ed4c62ea42cf1",
}
MANIFEST = """
[package]
name = "zgpui-layout"
edition = "2024"
version = "0.0.0"

[features]
stacker = []
height-aware = []

[dependencies]
slotmap = "=1.1.1"
smallvec = "=1.16.6"
taffy = { version = "=0.16.1", default-features = false, features = ["std", "taffy_tree", "flexbox", "grid", "block_layout"] }
"""


def section(source, begin, end):
    first = source.index(begin)
    return source[first:source.index(end, first)]


def reference(checkout):
    if json.loads((ROOT / "reference.json").read_text())["revision"] != PIN:
        raise SystemExit("Review the layout comparison for the new reference revision")
    if (checkout / ".git").exists():
        head = subprocess.check_output(
            ["git", "-C", checkout, "rev-parse", "HEAD"], text=True
        ).strip()
        if head != PIN:
            raise SystemExit(f"Expected upstream HEAD {PIN}, found {head}")

    sources = {}
    for name, digest in DIGESTS.items():
        path = (checkout / "crates/gpui/src" if name.endswith(".rs") else checkout) / name
        data = path.read_bytes().replace(b"\r\n", b"\n")
        if sha256(data).hexdigest() != digest:
            raise SystemExit(f"{path} differs from the source at {PIN}")
        sources[name] = data.decode()

    # Reuse GPUI's engine, including node acquisition, cache invalidation,
    # measuring, conversion into Taffy styles and device-space pixel snapping.
    # Drop only the crate imports and the three unused profiling functions.
    engine = section(sources["taffy.rs"], "use slotmap::", "\n#[cfg(test)]")
    engine = engine[:engine.index("    // Used to understand performance")] + engine[
        engine.index("    pub(crate) fn compute_layout("):
    ]
    # The harness uses the exact fields declared in GPUI's layout_style! macro.
    fields = section(engine, "layout_style! {", "\n}").split("{", 1)[1]
    style = sources["style.rs"]
    enums = section(style, "pub enum AlignItems", "#[cfg(test)]")
    enums = "\n".join(
        line for line in enums.splitlines() if not line.strip().startswith("#[")
    ).replace("pub enum ", "#[derive(Clone, Copy, Debug, PartialEq)]\npub enum ")

    geometry = sources["geometry.rs"]
    return "\n".join([
        "#[derive(Debug, Clone)] struct Style {" + fields + "}",
        enums,
        section(geometry, "impl From<GridPlacement>", "/// Provides a trait"),
        section(sources["util.rs"], "pub(crate) fn round_half_toward_zero(",
                "#[inline]\npub(crate) fn floor_to_device_pixel"),
        engine,
    ])


CACHE = "251b7d78727cab599c655eda7e2b944f04d91088bd679b0541a585cf72d22bdc"


def build_height_aware_reference(directory, args):
    """Build a second Rust reference for the opt-in measurement policy."""
    oracle = directory / "oracle"
    metadata = ["cargo", "metadata", "--format-version=1", "--locked"]
    if args.offline:
        metadata.append("--offline")
    packages = json.loads(subprocess.check_output(metadata, cwd=oracle))["packages"]
    taffy = next(p for p in packages if p["name"] == "taffy" and p["version"] == "0.16.1")

    probe = directory / "probe"
    shutil.copytree(oracle / "src", probe / "src")
    shutil.copytree(Path(taffy["manifest_path"]).parent, probe / "taffy")
    cache = probe / "taffy/src/tree/cache.rs"
    source = cache.read_bytes().replace(b"\r\n", b"\n")
    old = b"entry.key.x_axis_parent_size() == key.x_axis_parent_size()"
    if sha256(source).hexdigest() != CACHE or source.count(old) != 1:
        raise SystemExit("Review the changed Taffy cache source")
    cache.write_bytes(source.replace(old, b"entry.key.parent_size() == key.parent_size()"))

    # A path crate has neither a registry URL nor a checksum in Cargo.lock.
    manifest = (oracle / "Cargo.toml").read_text()
    manifest = manifest.replace("taffy = { version =", 'taffy = { path = "taffy", version =')
    (probe / "Cargo.toml").write_text(manifest)
    lock = (oracle / "Cargo.lock").read_text()
    start = lock.index('name = "taffy"')
    lock = lock[:lock.index("source =", start)] + lock[lock.index("dependencies", start):]
    (probe / "Cargo.lock").write_text(lock)
    return probe


def run(directory, reference_source, args):
    oracle = directory / "oracle"
    src = oracle / "src"
    src.mkdir(parents=True)
    (oracle / "Cargo.toml").write_text(MANIFEST)
    shutil.copyfile(HERE / "Cargo.lock", oracle / "Cargo.lock")
    shutil.copyfile(HERE / "cases.rs", src / "main.rs")
    (src / "gpui.rs").write_text(reference_source, encoding="utf-8")
    cargo = ["cargo", "run", "--quiet", "--locked", "-j2"]
    if args.offline:
        cargo.append("--offline")
    inputs = ["--", str(args.seed), str(args.count)]
    if args.case is not None:
        inputs.append(str(args.case))
    with (directory / "cases.bin").open("wb") as output:
        subprocess.run(cargo + inputs, cwd=oracle, stdout=output, check=True)
    probe = build_height_aware_reference(directory, args)
    with (directory / "height-aware.bin").open("wb") as output:
        subprocess.run(cargo + ["--features", "height-aware"] + inputs,
                       cwd=probe, stdout=output, check=True)
    if args.seed == SEED and args.count == COUNT and args.case is None:
        for filename, expected in VECTORS.items():
            digest = sha256((directory / filename).read_bytes()).hexdigest()
            if digest != expected:
                raise SystemExit(f"{filename} changed, got SHA-256 {digest}")
        print("Verified pinned GPUI layout vectors", flush=True)
    shutil.copytree(ROOT / "src", directory / "src")
    shutil.copyfile(HERE / "compare.zig", directory / "compare.zig")
    (directory / "options.zig").write_text("pub const serde = false;\n")
    subprocess.run([
        "zig", "test", "-j2", "--test-filter", "layout differential",
        "--dep", "zafi", "-Mroot=compare.zig",
        "--dep", "zafi_options", f"-Mzafi={ROOT / 'vendor/zafi/src/root.zig'}",
        "-Mzafi_options=options.zig",
    ], cwd=directory, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, required=True, help="pinned GPUI checkout or source archive")
    parser.add_argument("--offline", action="store_true", help="use only cached crates")
    parser.add_argument("--seed", type=lambda n: int(n, 0), default=SEED)
    parser.add_argument("--count", type=int, default=COUNT, help="number of randomized trees")
    parser.add_argument("--case", type=int, help="print and run only this zero-based case")
    args = parser.parse_args()
    if not 0 <= args.seed < 2**64 or not 0 <= args.count <= 100000:
        parser.error("Expected a u64 seed and a count in 0..100000")
    if args.case is not None and args.case < 0:
        parser.error("Expected a nonnegative case index")
    source = reference(args.checkout.resolve())
    for compiler in ("cargo", "zig"):
        if not shutil.which(compiler):
            parser.error(f"Add {compiler} to PATH")
    try:
        with tempfile.TemporaryDirectory(prefix="zgpui-layout-") as path:
            run(Path(path), source, args)
    except subprocess.CalledProcessError as err:
        raise SystemExit(f"{err.cmd[0]} failed with exit code {err.returncode}") from None


if __name__ == "__main__":
    main()
