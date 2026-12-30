"""Verify browser teardown when a helper outlives the main process."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from test import stop_browser


HELPER = """
import sys, time
from pathlib import Path
sys.stdin.read()  # The parent owns the only write end.
time.sleep(.1)
Path("completed").write_text("profile flushed")
"""
BROWSER = """
import subprocess, sys, time
writer = subprocess.Popen([sys.executable, "-c", sys.argv[1]], stdin=subprocess.PIPE)
print("ready", flush=True)
time.sleep(30)
"""


class Cleanup(unittest.TestCase):
    def test_wait_for_last_profile_writer(self):
        with tempfile.TemporaryDirectory() as directory:
            with subprocess.Popen(
                [sys.executable, "-c", BROWSER, HELPER],
                cwd=directory, stdout=subprocess.PIPE, start_new_session=True
            ) as browser:
                try:
                    self.assertEqual(browser.stdout.readline(), b"ready\n")
                finally:
                    stop_browser(browser)
            self.assertEqual((Path(directory) / "completed").read_text(), "profile flushed")


if __name__ == "__main__":
    unittest.main()
