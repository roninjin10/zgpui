#!/usr/bin/env python3
"""Inventory the pinned GPUI tree. Name matches do not establish parity."""
import argparse
import collections
import json
from pathlib import Path
import re
import runpy
import subprocess
import tempfile

PIN = "382e75c69b01a2f2b61de72a81195227dd617765"
ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / "reference.json"


def source_tree(repo):
    def git(*args):
        return subprocess.check_output(("git", "-C", repo, *args), text=True)

    if git("rev-parse", "HEAD").strip() != PIN:
        raise SystemExit(f"Expected upstream HEAD {PIN}")
    files = git("ls-tree", "-r", "--name-only", PIN, "crates").splitlines()
    groups = collections.defaultdict(list)
    for path in files:
        _, crate, local = path.split("/", 2)
        groups[crate].append(local)
    facade = git("show", f"{PIN}:crates/gpui/src/gpui.rs")
    # This is a source inventory of the facade before cfg/derive expansion.
    # Keep the original path as well as the public name (including aliases).
    exports = set()
    for kind, name in re.findall(r"^pub (struct|enum|trait|mod|fn|type|const) (\w+)", facade, re.M):
        exports.add(f"{kind} {name}")
    for kind, tree in re.findall(r"^pub (use|extern crate) ([^;]+);", facade, re.M):
        head, brace, body = tree.partition("{")
        if not brace:
            exports.add(tree)
            continue
        if not body.endswith("}") or "{" in body:
            raise ValueError(f"Unexpected use tree: {tree}")
        for item in body[:-1].split(","):
            if item.strip():
                exports.add(head + item.strip())
    cargo = git("show", f"{PIN}:crates/gpui/Cargo.toml")
    explicit = re.findall(r'^path = "(examples/.+?\.rs)"', cargo, re.M)
    examples = sorted(set(explicit) | {
        f for f in groups["gpui"] if re.fullmatch(r"examples/[^/]+\.rs", f)
    })
    scenes = git("show", f"{PIN}:crates/gpui_visual_tests/src/scenes.rs").split("pub fn catalog()", 1)[1]
    return {
        "repository": "https://github.com/zed-industries/gpui",
        "revision": PIN,
        "facade": sorted(exports),
        "examples": examples,
        "visual_scenes": re.findall(r"^ +([a-z_]+::\w+)\(\)", scenes, re.M),
        "crates": dict(sorted(groups.items())),
    }


def check_sources(checkout):
    """Reuse the comparisons' source guards and extraction without running compilers."""
    for name in ("geometry", "color", "keyboard", "layout", "line_wrapper"):
        script = "check.py" if name == "keyboard" else "compare.py"
        harness = runpy.run_path(str(ROOT / "tools" / name / script))
        if harness.get("PIN", harness.get("REVISION")) != PIN:
            raise SystemExit(f"{name} comparison does not target {PIN}")
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            if name == "color":
                harness["extract"](harness["upstream_sources"](checkout), work)
            elif name in ("geometry", "keyboard"):
                harness["prepare"](work, checkout)
            else:
                harness["reference"](checkout)
        print(f"Verified {name} comparison sources")


def target_names(item):
    symbol = item.split()[-1].split("::")[-1]
    yield symbol
    if symbol.islower() and "_" in symbol:
        yield re.sub(r"_([a-z])", lambda m: m[1].upper(), symbol)


def check_mapping(missing):
    """Keep Rust-only names explicit and link each migration path to a consumer test."""
    guide = (ROOT / "docs/rust-api.md").read_text()
    consumer = (ROOT / "examples/consumer.zig").read_text()
    tests = set(re.findall(r'^test "([^"]+)"', consumer, re.M))
    mapped = set()
    for row in guide.splitlines():
        if not row.startswith("| `"):
            continue
        symbol, interface, test = (field.strip() for field in row.strip("|").split("|"))
        key = symbol.strip("`")
        if key in mapped or not interface or test not in tests:
            raise SystemExit(f"Duplicate or untested migration entry for {key}")
        mapped.add(key)
    unaccounted = sorted(set(missing) - mapped)
    stale = sorted(mapped - set(missing))
    if unaccounted or stale:
        raise SystemExit(f"Update docs/rust-api.md. Unmapped {unaccounted}, stale {stale}")
    print(f"{len(mapped)} language and tooling differences linked to downstream tests.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, help="check a local GPUI checkout against the pinned inventory")
    parser.add_argument("--write", action="store_true", help="recreate the inventory from --checkout")
    parser.add_argument("--missing", action="store_true", help="list facade names with no matching Zig export")
    parser.add_argument("--require-names", action="store_true", help="fail when facade names are missing")
    parser.add_argument("--require-mapping", action="store_true", help="check migration entries and consumer test names")
    parser.add_argument("--check-sources", action="store_true", help="verify comparison inputs without Rust or Zig")
    args = parser.parse_args()
    if args.check_sources and not args.checkout:
        parser.error("--check-sources requires --checkout")
    if args.write and not args.checkout:
        parser.error("--write requires --checkout")
    if args.checkout:
        data = source_tree(args.checkout)
        if args.write:
            MANIFEST.write_text(json.dumps(data, indent=2) + "\n")
        elif json.loads(MANIFEST.read_text()) != data:
            raise SystemExit("The pinned upstream inventory changed")
    data = json.loads(MANIFEST.read_text())
    if data["revision"] != PIN:
        raise SystemExit("The inventory revision differs from the reference pin")
    if args.check_sources:
        check_sources(args.checkout)
    zig = (ROOT / "src/root.zig").read_text()
    names = set(re.findall(r"^pub (?:const|fn|var) (\w+)", zig, re.M))
    missing = [item for item in data["facade"] if names.isdisjoint(target_names(item))]
    print(f'{len(data["crates"])} crate directories, {len(data["examples"])} examples, '
          f'{len(data["visual_scenes"])} visual scenes')
    print(f'{len(missing)} of {len(data["facade"])} facade entries lack a same-named Zig declaration. '
          'This source comparison cannot check behavior, signatures, macros or methods.')
    if args.missing:
        print(*missing, sep="\n")
    if args.require_mapping:
        check_mapping(missing)
    if args.require_names and missing:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
