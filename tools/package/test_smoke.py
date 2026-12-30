import subprocess
import sys
import unittest
from unittest.mock import patch

from smoke import launch


class LaunchTests(unittest.TestCase):
    def test_success(self):
        launch([sys.executable, "-c", "pass"], timeout=10)

    def test_propagates_exit(self):
        with self.assertRaises(subprocess.CalledProcessError) as raised:
            launch([sys.executable, "-c", "raise SystemExit(17)"], timeout=10)
        self.assertEqual(raised.exception.returncode, 17)

    def test_invalid_deadline(self):
        for timeout in (0, -1, float("inf"), float("nan")):
            with self.assertRaises(ValueError):
                launch([], timeout=timeout)

    @patch("smoke.sys.platform", "darwin")
    @patch("smoke.subprocess.run", side_effect=PermissionError("sampling unavailable"))
    def test_timeout_survives_sample_failure(self, sample):
        with self.assertRaises(subprocess.TimeoutExpired):
            launch([sys.executable, "-c", "import time; time.sleep(90)"], timeout=0.1)
        sample.assert_called_once()


if __name__ == "__main__":
    unittest.main()
