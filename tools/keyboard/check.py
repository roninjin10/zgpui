"""Verify the keyboard port and Unicode tables.

Run python3 tools/keyboard/check.py PATH_TO_GPUI [--regenerate] from zgpui.
Needs Python 3.9+, Git, rustc 1.100.0, Zig 0.17.1 and an existing local
zed-industries/gpui repository containing the pinned commit. No network or
Cargo dependencies are used. --regenerate writes src/keymap/unicode_data.zig.
"""

import argparse
from pathlib import Path
import re
import subprocess
import tempfile

REVISION = "17109f07a5a7f75b484de73404341b40497c957a"
HERE = Path(__file__).resolve().parent
SRC = HERE.parents[1] / "src"


def output(*args):
    return subprocess.check_output(args).decode("utf-8")


def run_rust(work, name):
    script = work / f"{name}.rs"
    script.write_bytes((HERE / script.name).read_bytes())
    exe = work / name
    subprocess.run(["rustc", "--edition", "2024", "-O", script, "-o", exe], check=True)
    return output(exe)


def prepare(work, checkout):
    def upstream(filename):
        path = f"{REVISION}:crates/gpui/src/platform/{filename}.rs"
        return output("git", "-C", checkout, "show", path)

    (work / "host.rs").write_text(upstream("platform_info"), encoding="utf-8")
    # Keep the reference parser and IME unchanged. Drop only serde and
    # schemars imports, attributes and derives so rustc can run standalone.
    keyboard = upstream("keystroke")
    keyboard = re.sub(r"^use (schemars|serde)::.*\n", "", keyboard, flags=re.M)
    keyboard = re.sub(r", (Deserialize|Serialize|JsonSchema)", "", keyboard)
    keyboard = keyboard.replace("#[serde(default)]", "")
    (work / "keyboard.rs").write_text(keyboard, encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("upstream", type=Path)
    parser.add_argument("--regenerate", action="store_true")
    args = parser.parse_args()
    if output("rustc", "--version").split()[1] != "1.100.0":
        parser.error("the reference and generator require rustc 1.100.0")
    if output("zig", "version").strip() != "0.17.1":
        parser.error("the keyboard tests require Zig 0.17.1")

    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        prepare(work, args.upstream)
        result = run_rust(work, "reference")
        print(result, end="", flush=True)
        for name, file in (("scalar", "keymap/unicode.zig"), ("keys", "keystroke.zig")):
            digest = re.search(rf"^{name} ([0-9a-f]+)", result, flags=re.M)
            if not digest or "0x" + digest.group(1) not in (SRC / file).read_text(encoding="utf-8"):
                raise SystemExit(f"{name} reference disagrees with the expected digest in {file}")
        table = SRC / "keymap/unicode_data.zig"
        generated = run_rust(work, "unicode").encode("utf-8")
        if args.regenerate:
            table.write_bytes(generated)
        if generated != table.read_bytes():
            raise SystemExit("Unicode data differs. Run with --regenerate and inspect the diff.")

    subprocess.run(["zig", "test", SRC / "keystroke.zig"], check=True)


if __name__ == "__main__":
    main()
