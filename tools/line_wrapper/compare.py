#!/usr/bin/env python3
"""Compare Unicode breaks and GPUI wrapping with a pinned reference tree."""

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
WRAPPER = "590a96c1f16f68d1bba506311face4fb77d200f4d8eff8b1c4b9a61beff392df"
LOCK = "2a749f4339da8908907e2d3e88ab28f15edab8b24cd5cda210289f7370607944"
VECTORS = {
    "breaks.bin": "b6d013ce1f880e8958b6fe35249cba12db3b2dba28e0c26bed6db1ca8865ae52",
    "wrap.bin": "67377b377dbed5bf7987e466c51b3591d3e19a8b0ab5e229b6ba0ecb464056c5",
}
MANIFEST = """
[package]
name = "zgpui-breaks"
edition = "2024"
version = "0.0.0"

[dependencies]
icu_segmenter = { version = "=2.4.0", default-features = false, features = ["compiled_data"] }
icu_segmenter_data = "=2.4.0"
unicode-segmentation = "=1.14.0"
"""


def checked(path, digest):
    data = path.read_bytes().replace(b"\r\n", b"\n")
    if sha256(data).hexdigest() != digest:
        raise SystemExit(f"{path} differs from the source at {PIN}")
    return data.decode("utf-8")


def reference(checkout):
    if json.loads((ROOT / "reference.json").read_text())["revision"] != PIN:
        raise SystemExit("Review the wrapper comparison for the new reference revision")
    if (checkout / ".git").exists():
        head = subprocess.check_output(
            ["git", "-C", checkout, "rev-parse", "HEAD"], text=True
        ).strip()
        if head != PIN:
            raise SystemExit(f"Expected upstream HEAD {PIN}, found {head}")
    checked(checkout / "Cargo.lock", LOCK)
    source = checked(checkout / "crates/gpui/src/text_system/line_wrapper.rs", WRAPPER)
    # Substitute types supplied by the test harness. The wrap and truncation
    # loops, including calls into ICU4X and unicode-segmentation, remain intact.
    body = source[source.index("use std::"):source.index("#[cfg(test)]")]
    return "use super::*;\n" + (
        body.replace("Pixels::ZERO", "0.0f32")
        .replace("wrap_width * max_lines,", "wrap_width * max_lines as f32,")
        .replace("SharedString::new(&text[..ix])", "String::from(&text[..ix])")
    )


def run(directory, wrapper, offline):
    src = directory / "src"
    src.mkdir()
    (directory / "Cargo.toml").write_text(MANIFEST)
    shutil.copyfile(HERE / "Cargo.lock", directory / "Cargo.lock")
    shutil.copyfile(HERE / "cases.rs", src / "main.rs")
    shutil.copyfile(HERE / "tables.rs", src / "tables.rs")
    (src / "wrapper.rs").write_text(wrapper, encoding="utf-8")
    command = ["cargo", "run", "--locked", "--quiet"]
    if offline:
        command.append("--offline")
    # ICU4X reports missing dictionaries for complex scripts on stderr in
    # debug builds. GPUI explicitly selects this dictionary-free segmenter.
    result = subprocess.run(command, cwd=directory, capture_output=True)
    if result.returncode:
        raise SystemExit(result.stderr.decode("utf-8", errors="replace"))
    tables = ROOT / "src/line_wrapper/data.zig"
    if result.stdout != tables.read_bytes().replace(b"\r\n", b"\n"):
        raise SystemExit("The generated ICU4X line-breaking tables differ from data.zig")
    for filename, expected in VECTORS.items():
        if sha256((directory / filename).read_bytes()).hexdigest() != expected:
            raise SystemExit(f"Reference vectors changed in {filename}")
    print("Verified ICU4X tables and both reference vector digests", flush=True)
    for name in ("line_wrapper", "font", "geometry"):
        shutil.copytree(ROOT / "src" / name, directory / name)
    for name in ("line_wrapper.zig", "font.zig", "geometry.zig", "color.zig"):
        shutil.copyfile(ROOT / "src" / name, directory / name)
    shutil.copyfile(HERE / "compare.zig", directory / "compare.zig")
    subprocess.run(
        ["zig", "test", "compare.zig", "--test-filter", "line differential"],
        cwd=directory, check=True,
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, required=True, help="GPUI source tree")
    parser.add_argument("--offline", action="store_true", help="use the local Cargo cache only")
    args = parser.parse_args()
    wrapper = reference(args.checkout)
    for compiler in ("cargo", "zig"):
        if not shutil.which(compiler):
            parser.error(f"Add {compiler} to PATH")
    with tempfile.TemporaryDirectory(prefix="zgpui-lines-") as tmp:
        run(Path(tmp), wrapper, args.offline)


if __name__ == "__main__":
    main()
