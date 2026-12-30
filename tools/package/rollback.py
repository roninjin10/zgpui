#!/usr/bin/env python3
"""Install, upgrade, then restore a packaged starter in one offline consumer."""

import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from check import HERE, verify_package
from smoke import launch


def digest(data):
    return hashlib.sha256(data).hexdigest()


def install(consumer, env, stage, expected=None):
    """Reinstall to an empty output path while keeping both Zig caches warm."""
    manifest = consumer / "build.zig.zon"
    executable = consumer / "zig-out/bin" / ("hello.exe" if os.name == "nt" else "hello")
    before = manifest.read_bytes()
    executable.unlink(missing_ok=True)
    subprocess.run(["zig", "build", "install-starter", "-Doptimize=ReleaseSafe", "-j2", "--summary", "all"],
                   cwd=consumer, check=True, env=env)
    if manifest.read_bytes() != before:
        raise ValueError(f"{stage} changed the consumer manifest")
    binary = digest(executable.read_bytes())
    print(f"{stage} manifest={digest(before)} executable={binary}", flush=True)
    if expected is not None and binary != expected:
        raise ValueError("Restoring the manifest did not restore the original executable")
    launch([executable, "--headless"], timeout=30, env=env)
    return binary


def probe(scratch, previous, candidate):
    consumer = scratch / "consumer"
    shutil.copytree(HERE / "consumer", consumer,
                    ignore=shutil.ignore_patterns("zig-out", ".zig-cache", "zig-pkg"))
    env = dict(os.environ)
    env.pop("ZIG_LOCAL_PKG_DIR", None)
    env["ZIG_GLOBAL_CACHE_DIR"] = str(scratch / "global")
    env["ZIG_LOCAL_CACHE_DIR"] = str(scratch / "local")
    manifest = consumer / "build.zig.zon"
    initial = manifest.read_bytes()
    packages = consumer / "zig-pkg"

    def fetch(source, name):
        if not source.name.endswith((".tar", ".tar.gz")):
            raise ValueError("Use trusted single-root .tar or .tar.gz source archives")
        archive = scratch / (name + (".tar.gz" if source.suffix == ".gz" else ".tar"))
        shutil.copyfile(source, archive)
        before = set(packages.glob("zgpui-*"))
        # Both archives are local. Start from the empty template so that a
        # second --save cannot silently retain the first dependency URL.
        manifest.write_bytes(initial)
        subprocess.run(["zig", "fetch", "--save=zgpui", "../" + archive.name],
                       cwd=consumer, check=True, env=env)
        installed = set(packages.glob("zgpui-*")) - before
        if len(installed) != 1:
            raise ValueError("Expected two distinct zgpui packages")
        package = installed.pop()
        verify_package(archive, package)
        if package.name.encode() not in manifest.read_bytes():
            raise ValueError("Fetched package differs from the selected dependency")
        archive.unlink()
        return manifest.read_bytes()

    original = fetch(previous, "previous")
    first = install(consumer, env, "baseline")
    updated = fetch(candidate, "candidate")
    if original == updated:
        raise ValueError("Upgrade left the original manifest in place")
    if install(consumer, env, "upgrade") == first:
        raise ValueError("Use revisions with distinct starter executables to exercise rollback")
    manifest.write_bytes(original)
    install(consumer, env, "rollback", expected=first)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("previous", type=Path)
    parser.add_argument("candidate", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="zgpui-rollback-") as tmp:
        probe(Path(tmp), args.previous, args.candidate)


if __name__ == "__main__":
    main()
