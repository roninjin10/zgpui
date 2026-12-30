#!/usr/bin/env python3
"""Compare GPUI geometry and derived refinements with their Zig equivalents."""

import argparse
from hashlib import sha256
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PIN = "941d56ef9da5ae21a2b4b3fb03d7d41d0e530c7f"
DIGESTS = {
    "Cargo.lock": "885acf3ee2565f0388f1c7d17db11bf7f2b98b21c8c419701e85ccd7ff9579c5",
    "crates/gpui/src/geometry.rs": "d76f4f1361b1ceec9f884def198026d155bc60eb7cddf2e983a0cc540b951a3e",
    "crates/gpui_util/src/lib.rs": "fc0806e4a4d2552e281fd1053d0f54b69b4ef6197d1bc200e039bbe8958653f3",
    "crates/refineable/src/refineable.rs": "6dfa4f3051e9f8eb7fabd3ea3a6f6e872fd1f3e97d7a7a2a3cac43e12b99429d",
    "crates/refineable/README.md": "471149daa757e0614d0301728eacd46a65b1e919bfed92ee58f777600e5c4eef",
    "crates/refineable/derive_refineable/src/derive_refineable.rs": "70e53891ef53e0972bbbbf9f29688a496b326e19b0964b45bdbacb16a5e8155d",
    "crates/refineable/derive_refineable/README.md": "eeb8e6758bd4c1d748ab9c98f84ead3924a8e851cae702c6ea0a447b0bf82db5",
}
MANIFEST = """
[package]
name = "zgpui-geometry"
edition = "2024"
version = "0.0.0"

[profile.dev]
debug = 0
incremental = false
strip = "symbols"

[dependencies]
refineable = { path = "refineable" }
anyhow = "=1.0.105"
derive_more = { version = "=2.1.1", features = ["add", "add_assign", "mul", "mul_assign", "not"] }
schemars = { version = "=1.2.3", features = ["derive"] }
serde = { version = "=1.0.230", features = ["derive"] }
taffy = { version = "=0.16.1", default-features = false, features = ["std", "grid"] }
"""
REFINEABLE = """
[package]
name = "refineable"
edition = "2024"
version = "0.0.0"
[lib]
path = "src/refineable.rs"
[dependencies]
derive_refineable = { path = "derive_refineable" }
"""
DERIVE = """
[package]
name = "derive_refineable"
edition = "2024"
version = "0.0.0"
[lib]
path = "src/derive_refineable.rs"
proc-macro = true
[dependencies]
proc-macro2 = "=1.0.107"
quote = "=1.0.47"
syn = "=2.0.119"
"""


def prepare(directory, checkout):
    if json.loads((ROOT / "reference.json").read_text())["revision"] != PIN:
        raise SystemExit("Review the geometry comparison for the new reference revision")
    if (checkout / ".git").exists():
        head = subprocess.check_output(
            ["git", "-C", checkout, "rev-parse", "HEAD"], text=True
        ).strip()
        if head != PIN:
            raise SystemExit(f"Expected upstream HEAD {PIN}, found {head}")

    src = directory / "src"
    src.mkdir(parents=True)
    for name, digest in DIGESTS.items():
        path = checkout / name
        data = path.read_bytes().replace(b"\r\n", b"\n")
        if sha256(data).hexdigest() != digest:
            raise SystemExit(f"{path} differs from the source at {PIN}")
        if name.endswith("lib.rs"):
            first = data.index(b"pub fn canonical_float_bits(")
            (src / "bits.rs").write_bytes(data[first:data.index(b"\n}", first) + 2])
        elif name.endswith("geometry.rs"):
            (src / "geometry.rs").write_bytes(data)
        elif name.startswith("crates/refineable/"):
            out = directory / Path(name).relative_to("crates")
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_bytes(data)

    (directory / "Cargo.toml").write_text(MANIFEST)
    (directory / "refineable/Cargo.toml").write_text(REFINEABLE)
    (directory / "refineable/derive_refineable/Cargo.toml").write_text(DERIVE)
    shutil.copyfile(HERE / "Cargo.lock", directory / "Cargo.lock")
    shutil.copyfile(HERE / "cases.rs", src / "main.rs")


def run(directory, args):
    oracle = directory / "oracle"
    prepare(oracle, args.checkout.resolve())
    cargo = ["cargo", "run", "--locked", "--quiet", f"-j{args.jobs}"]
    if args.offline:
        cargo.append("--offline")
    with (directory / "cases.bin").open("wb") as output:
        subprocess.run(
            cargo + ["--", str(args.seed), str(args.count)],
            cwd=oracle, stdout=output, check=True,
        )
    # Release the isolated Rust artifacts before compiling the Zig tests.
    shutil.rmtree(oracle)
    shutil.copytree(ROOT / "src/geometry", directory / "src/geometry")
    for name in ("geometry.zig", "refineable.zig", "arc_cow.zig", "shared_string.zig"):
        shutil.copyfile(ROOT / "src" / name, directory / "src" / name)
    shutil.copyfile(HERE / "compare.zig", directory / "compare.zig")
    subprocess.run([
        "zig", "test", f"-j{args.jobs}", "compare.zig",
        "--test-filter", "geometry differential",
    ], cwd=directory, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, required=True,
                        help="pinned GPUI checkout or source archive")
    parser.add_argument("--offline", action="store_true", help="use only cached crates")
    parser.add_argument("--seed", type=lambda n: int(n, 0), default=0x47505549)
    parser.add_argument("--count", type=int, default=2048, help="random cases after 400 fixed pairs")
    parser.add_argument("--jobs", type=int, choices=(1, 2), default=2)
    args = parser.parse_args()
    if not 0 <= args.seed < 2**64 or not 0 <= args.count <= 100000:
        parser.error("Expected a u64 seed and a count in 0..100000")
    for compiler in ("cargo", "zig"):
        if not shutil.which(compiler):
            parser.error(f"Add {compiler} to PATH")
    try:
        with tempfile.TemporaryDirectory(prefix="zgpui-geometry-") as path:
            run(Path(path), args)
    except subprocess.CalledProcessError as err:
        raise SystemExit(f"{err.cmd[0]} failed with exit code {err.returncode}") from None


if __name__ == "__main__":
    main()
