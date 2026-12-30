import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from rollback import digest, install


class RestoreTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.consumer = Path(temp.name)
        self.manifest = self.consumer / "build.zig.zon"
        self.manifest.write_bytes(b"old")
        self.exe = self.consumer / "zig-out/bin" / ("hello.exe" if os.name == "nt" else "hello")
        self.exe.parent.mkdir(parents=True)
        self.exe.write_bytes(b"stale")

    def run_restore(self, build):
        with patch("rollback.subprocess.run", side_effect=build):
            return install(self.consumer, {}, "rollback", digest(b"baseline"))

    @patch("rollback.launch")
    def test_reject_stale_output(self, launch):
        with self.assertRaises(FileNotFoundError):
            self.run_restore(lambda *_args, **_kwargs: None)
        launch.assert_not_called()

    @patch("rollback.launch")
    def test_reject_candidate_binary(self, launch):
        with self.assertRaisesRegex(ValueError, "executable"):
            self.run_restore(lambda *a, **kw: self.exe.write_bytes(b"candidate"))
        launch.assert_not_called()

    @patch("rollback.launch")
    def test_reject_manifest_edit(self, launch):
        def edit(*args, **kwargs):
            self.exe.write_bytes(b"baseline")
            self.manifest.write_bytes(b"new")

        with self.assertRaisesRegex(ValueError, "manifest"):
            self.run_restore(edit)
        launch.assert_not_called()

    @patch("rollback.launch", side_effect=subprocess.TimeoutExpired(["hello"], 30))
    def test_never_retry_a_stalled_restore(self, launch):
        with self.assertRaises(subprocess.TimeoutExpired):
            self.run_restore(lambda *a, **kw: self.exe.write_bytes(b"baseline"))
        launch.assert_called_once_with([self.exe, "--headless"], timeout=30, env={})


if __name__ == "__main__":
    unittest.main()
