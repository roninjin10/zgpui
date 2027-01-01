"""Run independent consumers and compare every byte, including spaces in keys."""
import argparse
import difflib
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
REVISION = "17109f07a5a7f75b484de73404341b40497c957a"


def run(args, directory, destination):
    with destination.open("wb") as stream:
        subprocess.run(args, cwd=directory, stdout=stream, check=True)
    return destination.read_bytes().split(b"\n")


def compare(checkout, output):
    def git(*args):
        return subprocess.check_output(["git", *args], cwd=checkout, text=True).strip()

    if git("rev-parse", "HEAD") != REVISION or git("status", "--porcelain", "--untracked-files=no"):
        raise SystemExit(f"Expected unmodified GPUI {REVISION}")
    output.mkdir(exist_ok=True, parents=True)
    # Reuse the same Cargo.lock and compiled crates as the visual workflow.
    # This path is exclusively created and removed even on a compiler failure.
    source = checkout / "crates/gpui_visual_tests/src/bin/zgpui_runtime_trace.rs"
    fixture = Path(__file__).with_name("runtime_trace.rs").read_bytes()
    stream = source.open("xb")
    try:
        with stream:
            stream.write(fixture)
        rust = run(["cargo", "+1.100.0", "run", "--locked", "-p", "gpui_visual_tests",
                    "--features", "test-support", "--bin", "zgpui_runtime_trace"],
                   checkout, output / "rust.txt")
    finally:
        source.unlink()
    zig = run(["zig", "build", "runtime-trace", "-j2"], ROOT, output / "zig.txt")
    if rust != zig:
        lines = difflib.unified_diff([repr(x) for x in rust], [repr(x) for x in zig],
                                     fromfile="Rust", tofile="Zig", lineterm="")
        for _, line in zip(range(80), lines):
            print(line, file=sys.stderr)
        raise SystemExit("Runtime traces differ")
    if (rust.count(b"deferred") != 129 or sum(line.startswith(b"window ") for line in rust) != 36
            or sum(line.startswith(b"release ") for line in rust) != 1
            or sum(line.startswith(b"key ") for line in rust) != 108
            or sum(line.startswith(b"shortcut ") for line in rust) != 1920
            or sum(line.startswith(b"visible ") for line in rust) != 192 or rust[-1]):
        raise SystemExit("Incomplete runtime trace")
    controls = [line.split() for line in rust if line.startswith(b"control ")]
    counts = [int(row[-2]) for row in controls if row[2] == b"SpinButton"]
    switches = [int(row[-1]) for row in controls if row[2] == b"Switch"]
    if (len(controls) != 32 or counts != list(range(8)) or switches != [0, 1] * 4
            or sum(line.startswith(b"controls close ") for line in rust) != 1):
        raise SystemExit("Incomplete accessibility or pointer dispatch trace")
    scroll = [line for line in rust if line.startswith(b"scroll ")]
    if scroll != [
        b"scroll child 1 -10", b"scroll parent", b"scroll child 2 -30",
        b"scroll child 3 -120", b"scroll parent", b"scroll child 4 -120", b"scroll parent",
        b"scroll child 5 -105", b"scroll parent",
        b"scroll close 0",
    ]:
        raise SystemExit("Unexpected overflow scroll offsets or propagation order")
    button = [line for line in rust if line.startswith((b"clip ", b"activate "))]
    if button != [
        b"clip down-out 125", b"clip up-out 125", b"clip up-out 75", b"clip down 25",
        b"activate click enter", b"activate click space", b"activate child space",
        b"activate parent space", b"clip close 0",
    ]:
        raise SystemExit("Unexpected clipped mouse bounds or keyboard click propagation")
    print(f"{len(rust)-1} public runtime observations matched GPUI {REVISION[:12]}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, required=True)
    parser.add_argument("--out", type=Path, default=ROOT / "target/runtime")
    options = parser.parse_args()
    compare(options.checkout.resolve(), options.out.resolve())
