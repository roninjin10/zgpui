"""Cross-compile hello_world for the native illumos linker with Zig 0.17.1."""

from hashlib import sha256
from pathlib import Path
import re
import shutil
import subprocess
import tempfile


def main():
    env = subprocess.check_output(["zig", "env"], text=True)
    if '.version = "0.17.1"' not in env:
        raise SystemExit("Use Zig 0.17.1")
    lib = Path(re.search(r'\.lib_dir = "([^"]+)"', env).group(1))
    threaded = Path("std/Io/Threaded.zig")
    data = (lib / threaded).read_bytes()
    if sha256(data).hexdigest() != "7d783807ef7ebd04c422995c1611094d57f682c5a4ec86cf40731854dae7b4d4":
        raise SystemExit("Unexpected Zig std/Io/Threaded.zig, review the illumos fix")
    # dirReadIllumos calls posixStatFile with a wider error set than
    # Dir.Reader.Error. Handle deletion between readdir and stat explicitly.
    before = b"const stat = try posixStatFile(dr.dir.handle, name, posix.AT.SYMLINK_NOFOLLOW);"
    after = b"""const stat = posixStatFile(dr.dir.handle, name, posix.AT.SYMLINK_NOFOLLOW) catch |err| switch (err) {
            error.FileNotFound => continue,
            error.AccessDenied, error.PermissionDenied, error.SystemResources => |e| return e,
            else => return error.Unexpected,
        };"""
    if data.count(before) != 1:
        raise SystemExit("Unexpected dirReadIllumos implementation")
    with tempfile.TemporaryDirectory() as work:
        patched = Path(work) / "lib"
        shutil.copytree(lib, patched)
        # The other two illumos branches in this Zig release panic on
        # every thread park/unpark. Keep the standard futex and cancellation
        # protocol and supply its two missing operations via pthreads.
        adapter = Path(__file__).with_name("parking.zig")
        shutil.copyfile(adapter, (patched / threaded).with_name("parking.zig"))
        data = data.replace(before, after)
        data = data.replace(b'@panic("TODO: illumos lwp_park")',
                            b'@import("parking.zig").park(timeout, unpark_flag, nowPosix, timestampToPosix) catch return error.Timeout')
        data = data.replace(b'@panic("TODO: illumos lwp_unpark")',
                            b'@import("parking.zig").unpark(tids)')
        (patched / threaded).write_bytes(data)
        subprocess.run([
            "zig", "build", "check-unix", "-Dtarget=x86_64-illumos", "-j1",
            f"-Dillumos-zig-lib={patched}", "--summary", "all",
        ], check=True)


if __name__ == "__main__":
    main()
