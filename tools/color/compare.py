#!/usr/bin/env python3
"""Compare numeric color, palette, easing and spring behavior with pinned GPUI."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PIN = "8033604e6b36262fd4548998ff5d0091d824ff37"
DIGESTS = {
    "color": "d74cd4dab916e78bd2ead951637a9aafce015eaffe32f9930b2f76f2080a5cd6",
    "colors": "94b3e7a49d181ad1a2d4cd750ec06de6c773da0cd7ca7ad5e5681798846bafaf",
    "easing": "fd1cf5e6c88146225de6f6277dbeb67fd04384bc701aa6f55a079e3258c82e0f",
    "spring": "1cdc32dc3fd2d2b8cbdc7809e51c276ced938592dd08083fe7cc063a02086663",
}


def upstream_sources(checkout):
    if json.loads((ROOT / "reference.json").read_text())["revision"] != PIN:
        raise SystemExit("Update the color comparison for the new reference pin")
    if (checkout / ".git").exists():
        head = subprocess.check_output(
            ["git", "-C", checkout, "rev-parse", "HEAD"], text=True
        ).strip()
        if head != PIN:
            raise SystemExit(f"Expected upstream HEAD {PIN}, found {head}")
    sources = {}
    for name, expected in DIGESTS.items():
        path = checkout / "crates/gpui/src" / f"{name}.rs"
        data = path.read_bytes().replace(b"\r\n", b"\n")
        if hashlib.sha256(data).hexdigest() != expected:
            raise SystemExit(f"{path} differs from the source at {PIN}")
        sources[name] = data.decode("utf-8")
    return sources


def section(text, first, after):
    start = text.index(first)
    return text[start:text.index(after, start + len(first))]


def extract(sources, directory):
    # Compile the actual algorithms without pulling in GPUI's app, platform,
    # package dependencies, optional property-test features or Rust test suite.
    color, palette, spring = (sources[name] for name in ("color", "colors", "spring"))
    parts = [
        "use std::{fmt::{self,Display,Formatter},hash::{Hash,Hasher}};",
        section(color, "pub fn rgb(", "struct RgbaVisitor;"),
        section(color, "impl From<Hsla> for Rgba", "impl TryFrom<"),
        section(color, "/// An HSLA color", '#[cfg(feature = "proptest")]'),
        section(color, "impl PartialEq for Hsla", "impl JsonSchema for Hsla"),
        section(palette, "pub struct Colors", "impl Colors {"),
        "impl Colors {",
        section(palette, "pub fn dark()", "/// Get [Colors]"),
        "}",
    ]
    (directory / "color.rs").write_text("\n".join(parts), encoding="utf-8")
    parts = [
        "use super::color::{Hsla, Rgba};",
        section(spring, "use std::", "use crate::"),
        section(spring, "const CRITICAL_DAMPING", "impl SpringTarget for Pixels"),
        section(spring, "impl SpringTarget for bool", "impl Interpolate for Pixels"),
        section(spring, "impl Interpolate for Rgba", "#[cfg(test)]"),
    ]
    (directory / "spring.rs").write_text("\n".join(parts), encoding="utf-8")
    (directory / "easing.rs").write_text(sources["easing"], encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, required=True, help="GPUI source tree")
    args = parser.parse_args()
    sources = upstream_sources(args.checkout)
    for compiler in ("rustc", "zig"):
        if not shutil.which(compiler):
            parser.error(f"Add {compiler} to PATH")
    with tempfile.TemporaryDirectory(prefix="zgpui-color-") as tmp:
        directory = Path(tmp)
        rust = directory / "cases"
        if os.name == "nt":
            rust = rust.with_suffix(".exe")
        extract(sources, directory)
        shutil.copyfile(HERE / "cases.rs", directory / "cases.rs")
        subprocess.run(
            ["rustc", "--edition=2024", "cases.rs", "-o", rust],
            cwd=directory, check=True,
        )
        with (directory / "cases.bin").open("wb") as output:
            subprocess.run([rust], stdout=output, cwd=directory, check=True)
        shutil.copyfile(HERE / "compare.zig", directory / "compare.zig")
        shutil.copytree(ROOT / "src/geometry", directory / "geometry")
        # SpringElementState shares the element cleanup helper.
        (directory / "element").mkdir()
        shutil.copyfile(ROOT / "src/element/common.zig", directory / "element/common.zig")
        for name in DIGESTS:
            dest = directory / f"{name}.zig"
            shutil.copyfile(ROOT / "src" / f"{name}.zig", dest)
        subprocess.run(
            ["zig", "test", "compare.zig", "--test-filter", "GPUI numerical comparison"],
            cwd=directory, check=True,
        )


if __name__ == "__main__":
    main()
