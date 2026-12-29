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
PIN = "8033604e6b36262fd4548998ff5d0091d824ff37"
DIGESTS = {
    "Cargo.toml": "d637319759e985e38f0cbb21e07290b57cd0bf7eaf4ca3e9fa994c9987dd65e0",
    "crates/gpui/Cargo.toml": "21cbd35a8b5fa5df78a5bce75767395eff11be085a5f8d2a447cb6cae9673613",
    "Cargo.lock": "2a749f4339da8908907e2d3e88ab28f15edab8b24cd5cda210289f7370607944",
    "taffy.rs": "356563d38245451b8054112d42a0b0788de699fca0a919c85dcfba216dac1103",
    "geometry.rs": "d76f4f1361b1ceec9f884def198026d155bc60eb7cddf2e983a0cc540b951a3e",
    "style.rs": "8640070e9198e936ab1245b170a5db2cfdc9e10206b9ac7941dad0ca66ac3626",
    "util.rs": "5c83749e541bd6eb5899d0a1a77524fe1781214ad5913999ed702ddb5b0c7830",
}
SEED = 0x47505549
COUNT = 1000
VECTORS = "259d5430c65712e01004a8f7f3f703221fa2a86e267c4386134634d27741a33e"
MANIFEST = """
[package]
name = "zgpui-layout"
edition = "2024"
version = "0.0.0"

[features]
stacker = []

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


# These pin the complete isolated case including all inputs and 360 outputs.
ORIGINAL = "4131f5b4bd8c76422d4bc2aa87b4b82fb7cc1f96aff42419708473d663d6883b"
PROBE = "e106af6d369050fbe6d965ee76c14e5f1fc136cd0e5f9ae50f638ec6041a208a"
CACHE = "251b7d78727cab599c655eda7e2b944f04d91088bd679b0541a585cf72d22bdc"


def check_cache_probe(directory, cargo, args):
    """Keep the unmodified oracle stream intact. Generate a second result only
    for the exact fixture in which the Rust cache alias survives a rebuild.
    """
    if args.seed != 42 or args.count < 2014 or args.case not in (None, 2063):
        return
    oracle = directory / "oracle"
    metadata = ["cargo", "metadata", "--format-version=1", "--locked"]
    if args.offline:
        metadata.append("--offline")
    packages = json.loads(subprocess.check_output(metadata, cwd=oracle))["packages"]
    taffy = next(p for p in packages if p["name"] == "taffy" and p["version"] == "0.16.1")

    def generate(cwd, digest):
        command = cargo + ["--", "42", "2014", "2063"]
        result = subprocess.run(command, cwd=cwd, capture_output=True)
        if result.returncode:
            raise SystemExit(result.stderr.decode("utf-8", errors="replace"))
        if sha256(result.stdout).hexdigest() != digest:
            raise SystemExit(f"Review the changed height cache probe from {cwd}")
        return result.stdout

    original = generate(oracle, ORIGINAL)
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
    corrected = generate(probe, PROBE)
    (directory / "probe.bin").write_bytes(original + corrected)
    print("Verified both pinned GPUI cache results for seed 42 case 2063", flush=True)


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
    command = cargo + ["--", str(args.seed), str(args.count)]
    if args.case is not None:
        command.append(str(args.case))
    with (directory / "cases.bin").open("wb") as output:
        subprocess.run(command, cwd=oracle, stdout=output, check=True)
    if args.seed == SEED and args.count == COUNT and args.case is None:
        digest = sha256((directory / "cases.bin").read_bytes()).hexdigest()
        if digest != VECTORS:
            raise SystemExit(f"Default reference vectors changed, got SHA-256 {digest}")
        print("Verified pinned GPUI layout vectors", flush=True)
    check_cache_probe(directory, cargo, args)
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
