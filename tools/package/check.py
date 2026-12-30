#!/usr/bin/env python3
"""Build a separate, offline Zig consumer from a tracked source archive."""

import argparse
import os
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import tarfile
import tempfile
from smoke import launch


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
# These files must be present even on a build host using another backend.
# Native interfaces ship as Zig ABI declarations, independent of OS SDKs.
REQUIRED = {
    "build.zig", "build.zig.zon", "LICENSE", "NOTICE", "README.md",
    "CHANGELOG.md", "docs/rust-api.md", "reference.json", "tools/reference.py",
    "build/windows/gpui.rc", "build/windows/gpui.manifest.xml",
    "src/root.zig", "src/windows_platform/abi.zig", "src/macos_platform/native.zig",
    "src/linux_platform/native.zig", "src/ios/native.zig", "src/wgpu/abi.zig",
    "src/metal/shaders.metal", "src/d3d11/shaders.hlsl", "src/wgpu/shaders.wgsl",
    "src/wgpu/web.mjs", "web/host.mjs", "vendor/zafi/src/root.zig",
    "vendor/svg/svg/src/root.zig", "src/font/fixtures/GpuiTestColor.ttf",
    "examples/media/app-icon.png", "examples/media/cat.gif",
    "examples/media/exif-orientation-rotate-180.jpg", "examples/media/arrow_circle.svg",
}


def verify_package(archive, package):
    """Compare the sources shipped by Zig with the selected archive."""
    checked = set()
    with tarfile.open(archive, "r:*") as source:
        for member in source:
            if not member.isfile():
                continue
            # git archive --prefix and GitHub source archives have one root.
            path = PurePosixPath(member.name)
            if path.is_absolute() or ".." in path.parts or len(path.parts) < 2:
                raise ValueError(f"expected a source archive with one root, got {path}")
            name = "/".join(path.parts[1:])
            if name not in REQUIRED and not name.startswith(
                ("src/", "build/", "examples/", "web/", "docs/", "tools/", "vendor/svg/", "vendor/zafi/")
            ):
                continue
            installed = package / name
            if not installed.is_file():
                raise ValueError(f"build.zig.zon omitted {name}")
            with source.extractfile(member) as original:
                if original.read() != installed.read_bytes():
                    raise ValueError(f"package bytes changed for {name}")
            checked.add(name)
    missing = REQUIRED - checked
    if missing:
        raise ValueError("missing release inputs " + ", ".join(sorted(missing)))
    print(f"Verified {len(checked)} installed files in {package.name}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", type=Path,
                        help="trusted local .tar or .tar.gz with a single root, defaults to git archive HEAD")
    parser.add_argument("--target", action="append", default=[],
                        help="also cross-build the consumer for a Zig target, repeatable")
    parser.add_argument("--windows-executable", type=Path, action="append", default=[],
                        help="on native Windows also inspect this built PE's manifest, repeatable")
    args = parser.parse_args()
    if args.windows_executable and os.name != "nt":
        parser.error("--windows-executable requires a Windows host")
    with tempfile.TemporaryDirectory(prefix="zgpui-probe-") as temp:
        scratch = Path(temp).resolve()
        consumer = scratch / "consumer"
        consumer.mkdir()
        for filename in ("build.zig", "build.zig.zon", "consumer.zig", "windows_manifest.zig", "application.manifest"):
            shutil.copyfile(HERE / "consumer" / filename, consumer / filename)
        if args.archive:
            if not args.archive.name.endswith((".tar", ".tar.gz")):
                parser.error("--archive must be a .tar or .tar.gz file")
            archive = scratch / ("source.tar.gz" if args.archive.suffix == ".gz" else "source.tar")
            shutil.copyfile(args.archive, archive)
        else:
            archive = scratch / "source.tar"
            subprocess.run(["git", "archive", "--format=tar", "--prefix=zgpui/",
                            "-o", str(archive), "HEAD"], cwd=ROOT, check=True)

        # Neither an existing package nor a compiled test in the checkout
        # should satisfy this probe. Everything generated is disposable.
        env = dict(os.environ)
        env.pop("ZIG_LOCAL_PKG_DIR", None)
        env["ZIG_GLOBAL_CACHE_DIR"] = str(scratch / "global")
        env["ZIG_LOCAL_CACHE_DIR"] = str(scratch / "local")

        def zig(*cmd):
            subprocess.run(["zig", *cmd], cwd=consumer, check=True, env=env)

        zig("version")
        zig("fetch", "--save=zgpui", "../" + archive.name)
        package, = (consumer / "zig-pkg").glob("zgpui-*")
        verify_package(archive, package)
        archive.unlink()
        zig("build", "test", "-j2", "--summary", "all")
        # Run the installed executable directly so an expired launch
        # deadline cannot leave a grandchild or a blocked build runner.
        executable = consumer / "zig-out/bin" / ("hello.exe" if os.name == "nt" else "hello")
        for mode in ("Debug", "ReleaseSafe"):
            zig("build", "install-starter", "-Doptimize=" + mode, "-j2", "--summary", "all")
            print(f"Checking packaged starter in {mode}", flush=True)
            launch([executable, "--headless"], timeout=30, env=env)

        def manifests(target=None):
            # Always link both variants. Run only programs built for this host.
            options = ["-Dtarget=" + target] if target else []
            for custom in (False, True):
                zig("build", "install-manifest-check", "-j2", "--summary", "all", *options,
                    "-Down-manifest=" + str(custom).lower())
                if target is None:
                    paths = [] if custom else [path.resolve(strict=True) for path in args.windows_executable]
                    subprocess.run([consumer / "zig-out/bin/manifest-check.exe", *paths],
                                   cwd=consumer, check=True, env=env)

        if os.name == "nt":
            manifests()
        for target in args.target:
            zig("build", "check", "-j2", "--summary", "all", "-Dtarget=" + target)
            if "windows" in target.split("-"):
                manifests(target)


if __name__ == "__main__":
    main()
