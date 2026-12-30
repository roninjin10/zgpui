"""Exercise the simulator launch deadlines without a device or real sleeps."""
import subprocess
import tempfile
import unittest
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from unittest.mock import patch

import verify


class Clock:
    now = 0

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


class LaunchTests(unittest.TestCase):
    def run_launch(self, ack, events, *, result=0, mode="--verify"):
        self.clock = clock = Clock()
        with tempfile.TemporaryDirectory() as work:
            status = Path(work) / "zgpui.txt"
            status.write_text("passed")
            events = iter(events)
            event = next(events, None)

            def poll():
                nonlocal event
                while event and clock.now >= event[0]:
                    status.write_text(event[1])
                    event = next(events, None)
                return result if clock.now >= ack else None

            with patch.object(verify, "time", clock), patch.object(subprocess, "Popen") as start, redirect_stdout(StringIO()):
                proc = start.return_value.__enter__.return_value
                proc.poll.side_effect = poll
                self.proc = proc
                try:
                    verify.launch("test-device", status, mode)
                finally:
                    start.assert_called_once_with(["xcrun", "simctl", "launch", "test-device", verify.BUNDLE, mode])

    def test_slow_first_provisioning_then_normal_execution(self):
        self.run_launch(150, [(151, "starting"), (152, "passed")])
        self.assertGreaterEqual(self.clock.now, 152)
        self.proc.kill.assert_not_called()

    def test_status_before_ack_does_not_mask_a_hung_app(self):
        with self.assertRaisesRegex(TimeoutError, "stalled at starting"):
            self.run_launch(160, [(10, "starting")])
        self.assertLess(self.clock.now, 86)
        self.proc.kill.assert_called_once()

    def test_pass_waits_for_successful_launch_command(self):
        self.run_launch(12, [(1, "starting"), (3, "passed")])
        self.assertGreaterEqual(self.clock.now, 12)
        with self.assertRaises(subprocess.CalledProcessError):
            self.run_launch(12, [(2, "passed")], result=1)

    def test_stale_marker_and_intermediate_progress_do_not_extend_deadline(self):
        with self.assertRaisesRegex(TimeoutError, "stalled at editor"):
            self.run_launch(1, [(24, "starting"), (58, "editor")], mode="--verify-input")
        self.assertLess(self.clock.now, 77)
        self.proc.kill.assert_not_called()

    def test_launch_timeout_is_bounded_in_each_mode(self):
        for mode, limit in [("--verify", 300), ("--verify-input", 120)]:
            with self.subTest(mode=mode):
                with self.assertRaisesRegex(TimeoutError, "simctl launch"):
                    self.run_launch(500, [], mode=mode)
                self.assertAlmostEqual(self.clock.now, limit, delta=0.21)
                self.proc.kill.assert_called_once()

    def test_late_pass_does_not_extend_the_app_deadline(self):
        with self.assertRaisesRegex(TimeoutError, "stalled at starting"):
            self.run_launch(0, [(1, "starting"), (75, "passed")])
        # In contrast, a timely pass can precede the launch acknowledgement.
        self.run_launch(135, [(1, "starting"), (4, "passed")])

    def test_application_failure_is_immediate_even_during_provisioning(self):
        with self.assertRaisesRegex(RuntimeError, "NoDevice"):
            self.run_launch(80, [(1, "starting"), (2, "NoDevice")])
        self.assertLess(self.clock.now, 3)
        self.proc.kill.assert_called_once()


if __name__ == "__main__":
    unittest.main()
