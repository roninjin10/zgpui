import json
from pathlib import Path
import tempfile
import unittest

import compare


class Samples(unittest.TestCase):
    label = "Primitives/scene/grid-256"

    def test_match_seed_and_missing_sample(self):
        for suffix in ("", "/seed-0"):
            rows = [f"{self.label}{suffix} sample {i} {i + 1}.00 ns/iter" for i in range(20)]
            self.assertEqual(compare.zig_samples("\n".join(rows), self.label, 20), list(range(1, 21)))
            for wrong in [rows[:-1], rows + rows[:1], rows[::-1]]:
                with self.assertRaises(ValueError):
                    compare.zig_samples("\n".join(wrong), self.label, 20)

    def test_extended_plan_and_group_sample_sizes(self):
        self.assertEqual(dict(compare.cases(False, False)), compare.CASES)
        self.assertEqual(dict(compare.cases(False, True)), {"primitives": compare.CASES["primitives"]})
        groups = dict(compare.cases(True, False))
        names = [name for labels in groups.values() for name in labels]
        self.assertEqual(len(set(names)), 16)
        self.assertEqual(len(names), len(set(names)))
        cpu = dict(compare.cases(True, True))
        self.assertEqual(set(cpu), {"primitives", "line_layout", "focus_cleanup"})
        for bench, labels in groups.items():
            n = compare.SAMPLES[bench]
            rows = [f"{labels[0]}/seed-0 sample {i} {i + 1}.00 ns/iter" for i in range(n)]
            self.assertEqual(len(compare.zig_samples("\n".join(rows), labels[0], n)), n)
            with self.assertRaises(ValueError):
                compare.zig_samples("\n".join(rows[:-1]), labels[0], n)

    def test_calibration_and_pairing(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "folder" / "case" / "new"
            path.mkdir(parents=True)
            (path / "benchmark.json").write_text(json.dumps({"full_id": self.label}))
            sample = {"times": [3 * i for i in range(1, 21)], "iters": list(range(1, 21))}
            file = path / "sample.json"
            file.write_text(json.dumps(sample))
            self.assertEqual(compare.rust_samples(Path(tmp), self.label, 20), [3] * 20)
            with self.assertRaises(ValueError):
                compare.rust_samples(Path(tmp), "Unrelated", 20)
            for invalid in [0, -1, float("inf"), float("nan")]:
                sample["iters"][5] = invalid
                file.write_text(json.dumps(sample))
                with self.assertRaises(ValueError):
                    compare.rust_samples(Path(tmp), self.label, 20)


if __name__ == "__main__":
    unittest.main()
