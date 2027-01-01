"""Shape the same styled UTF-8 strings with native Rust and Zig GPUI backends."""
import argparse
import json
import math
import os
from pathlib import Path
import struct
import subprocess
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
REVISION = "e7aeb804605e8b220d0213e47617e23a5c258b3b"
FLOATS = {
    "size", "width", "ascent", "descent", "line_gap", "underline_position",
    "underline_thickness", "cap_height", "x_height", "bounds", "x", "y", "advance",
}


def f32(value):
    # JSON printers can use different decimal expansions for the same f32.
    # Do not use an epsilon, or convert a font fingerprint or index to a float.
    if type(value) not in (float, int) or not math.isfinite(value):
        raise ValueError(f"expected finite f32, got {value!r}")
    return struct.unpack("<f", struct.pack("<f", value))[0]


def differences(rust, zig, path, field=None):
    if isinstance(rust, dict) and isinstance(zig, dict):
        for key in sorted(rust.keys() | zig.keys()):
            if key not in rust or key not in zig:
                yield f"{path}.{key} missing in {'Rust' if key not in rust else 'Zig'}"
            else:
                yield from differences(rust[key], zig[key], f"{path}.{key}", key)
    elif isinstance(rust, list) and isinstance(zig, list):
        if len(rust) != len(zig):
            yield f"{path} length Rust={len(rust)} Zig={len(zig)}"
        for i, (left, right) in enumerate(zip(rust, zig)):
            yield from differences(left, right, f"{path}[{i}]", field)
    elif field in FLOATS and (field != "advance" or (rust is not None and zig is not None)):
        if f32(rust) != f32(zig):
            yield f"{path} Rust={rust!r} Zig={zig!r}"
    elif type(rust) is not type(zig) or rust != zig:
        yield f"{path} Rust={rust!r} Zig={zig!r}"


def validate(row, case):
    text = "".join(span["text"] for span in case["runs"])
    indices = [0]
    for char in text:
        indices.append(indices[-1] + len(char.encode()))
    if (row["name"] != case["name"] or row["text"] != text or row["len"] != indices[-1]
            or len(row["requested"]) != len(case["runs"]) or f32(row["size"]) != f32(case["size"])):
        raise ValueError("layout does not match source")
    if [caret["index"] for caret in row["carets"]] != indices:
        raise ValueError("incomplete UTF-8 caret trace")
    expected = [(i - 1) * 3.25 for i in range(130)] + [f32(row["width"]), 4096]
    if [f32(hit["x"]) for hit in row["hits"]] != expected:
        raise ValueError("incomplete x probes")
    boundaries = set(indices)
    for hit in row["hits"] + [caret["hit"] for caret in row["carets"]]:
        if hit["closest"] not in boundaries or hit["exact"] not in boundaries | {None}:
            raise ValueError(f"hit outside UTF-8 boundaries {hit!r}")
    glyphs = [g for run in row["runs"] for g in run["glyphs"]]
    if bool(text) != bool(glyphs) or any(g["index"] not in boundaries for g in glyphs):
        raise ValueError("missing glyphs or invalid UTF-8 cluster")


def read_trace(path, cases):
    # Iterate physical lines. U+2028 and U+2029 can occur in a JSON string.
    with path.open(encoding="utf-8") as stream:
        rows = [json.loads(line) for line in stream]
    if not cases or len(rows) != len(cases) or len({c["name"] for c in cases}) != len(cases):
        raise ValueError(f"{path} has {len(rows)} records for {len(cases)} cases")
    for row, case in zip(rows, cases):
        try:
            validate(row, case)
        except (ValueError, KeyError, TypeError) as error:
            raise ValueError(f"{path} {case['name']} {error}") from error
    return rows


def expected_cases(platform):
    cases = json.loads((HERE / "corpus.json").read_text(encoding="utf-8"))["cases"]
    if platform == "darwin":
        cases.extend(json.loads((HERE / "macos.json").read_text(encoding="utf-8")))
    return cases


def compare(output):
    # Saved traces can be replayed on a different OS. Unmarked artifacts
    # predate the platform-specific cases and contain only the shared set.
    marker = output / "platform.txt"
    cases = expected_cases(marker.read_text(encoding="utf-8").strip() if marker.is_file() else None)
    rust = read_trace(output / "rust.jsonl", cases)
    zig = read_trace(output / "zig.jsonl", cases)
    errors = []
    failing = []
    for left, right in zip(rust, zig):
        changes = list(differences(left, right, left["name"]))
        if changes:
            failing.append(left["name"])
            errors.extend(changes)
    (output / "differences.txt").write_text("".join(e + "\n" for e in errors), encoding="utf-8")
    summary = [f"### Native shaping against GPUI {REVISION[:12]}", "",
               f"{len(cases) - len(failing)} of {len(cases)} cases match. {len(errors)} differences.", ""]
    for label, rows in (("Rust", rust), ("Zig", zig)):
        runs = [run for row in rows for run in row["runs"]]
        summary.append(f"- {label} recorded {len(runs)} runs, {sum(len(r['glyphs']) for r in runs)} glyphs, "
                       f"{sum(len(r['carets']) for r in rows)} carets and {sum(len(r['hits']) for r in rows)} x probes.")
    if failing:
        summary.extend(["", "Mismatched cases include " + ", ".join(failing) + "."])
    report = "\n".join(summary) + "\n"
    (output / "report.md").write_text(report, encoding="utf-8")
    print(report)
    if errors:
        for error in errors[:30]:
            print(error, file=sys.stderr)
        raise SystemExit("Native shaping differs. See target/shaping/differences.txt for all fields.")


def record(checkout, output):
    def git(*args):
        return subprocess.check_output(["git", *args], cwd=checkout, text=True).strip()

    if git("rev-parse", "HEAD") != REVISION or git("status", "--porcelain", "--untracked-files=no"):
        raise SystemExit(f"Expected unmodified GPUI {REVISION}")
    output.mkdir(exist_ok=True, parents=True)
    (output / "platform.txt").write_text(sys.platform + "\n", encoding="utf-8")
    with (output / "zig.jsonl").open("wb") as destination:
        subprocess.run(["zig", "build", "shaping-trace", "-j2"], cwd=ROOT, check=True, stdout=destination)
    # Cargo discovers the temporary bin without changes to GPUI or its lockfile.
    source = checkout / "crates/gpui_visual_tests/src/bin/zgpui_shaping_trace.rs"
    stream = source.open("xb")
    try:
        with stream:
            stream.write((HERE / "shaping_trace.rs").read_bytes())
        with (output / "rust.jsonl").open("wb") as destination:
            subprocess.run(["cargo", "+1.100.0", "run", "--locked", "-p", "gpui_visual_tests",
                            "--features", "test-support", "--bin", "zgpui_shaping_trace", "--", str(ROOT)],
                           cwd=checkout, check=True, stdout=destination, env=dict(os.environ, GITHUB_SHA=REVISION))
    finally:
        source.unlink()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--checkout", type=Path, help="Path to the pinned gpui checkout")
    mode.add_argument("--compare-only", action="store_true", help="Compare existing JSONL traces")
    parser.add_argument("--out", type=Path, default=ROOT / "target/shaping")
    options = parser.parse_args()
    if options.checkout:
        record(options.checkout.resolve(), options.out)
    compare(options.out)
