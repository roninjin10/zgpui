import json
from pathlib import Path
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

import compare


class Samples(unittest.TestCase):
    label = "Primitives/scene/grid-256"

    def test_balanced_runs_keep_both_orders_and_all_iteration_counts(self):
        events = []

        def driver(language, observations):
            def collect(args, bench, labels, env, folder):
                self.assertTrue(folder.is_dir())
                events.append((language, folder.name))
                value = observations.pop(0)
                return {name: ([value] * 20, [value + 2] * 20) for name in labels}
            return collect

        with tempfile.TemporaryDirectory() as tmp, \
                patch.object(compare, "measure_rust", driver("rust", [100, 100])), \
                patch.object(compare, "measure_zig", driver("zig", [30, 70])):
            result = dict(compare.measure(SimpleNamespace(balanced=True), "primitives", (self.label,), {}, Path(tmp)))
        self.assertEqual(events, [("rust", "rust-first"), ("zig", "rust-first"),
                                  ("zig", "zig-first"), ("rust", "zig-first")])
        row = result[self.label]
        self.assertEqual(row["rust_ns"], [100] * 40)
        self.assertEqual(row["zig_ns"], [30] * 20 + [70] * 20)
        self.assertEqual(row["zig_iterations"], [32] * 20 + [72] * 20)
        self.assertEqual(row["rust_iterations"], [102] * 40)
        self.assertEqual(row["rust_first_ratio"], 0.3)
        self.assertEqual(row["zig_first_ratio"], 0.7)
        row["ratio"] = 0.5
        self.assertFalse(compare.score(row, 0.5))
        self.assertTrue(compare.score(row, 1))

    def test_score_does_not_round_or_mix_panels(self):
        self.assertTrue(compare.score({"ratio": 0.5}, 0.5))
        self.assertFalse(compare.score({"ratio": 0.50001}, 0.5))
        self.assertFalse(compare.score({"ratio": 1.00001}, 1))
        rows = {self.label: {"ratio": 0.4, "rust_first_ratio": 0.3, "zig_first_ratio": 1.1},
                "Primitives/scene/stripes-1024": {"ratio": 0.5}}
        lines = compare.summary(rows)
        self.assertIn("matched or beat Rust on 0", lines[0])
        self.assertIn("half the time on 1", lines[1])

    def test_match_seed_and_missing_sample(self):
        for suffix in ("", "/seed-0"):
            rows = [f"{self.label}{suffix} sample {i} {i + 1}.00 ns/iter 3 iterations" for i in range(20)]
            self.assertEqual(compare.zig_samples("\n".join(rows), self.label, 20), (list(range(1, 21)), [3] * 20))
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
            rows = [f"{labels[0]}/seed-0 sample {i} {i + 1}.00 ns/iter 3 iterations" for i in range(n)]
            self.assertEqual(len(compare.zig_samples("\n".join(rows), labels[0], n)[0]), n)
            with self.assertRaises(ValueError):
                compare.zig_samples("\n".join(rows[:-1]), labels[0], n)

    def test_reject_extra_workload_and_zero_iterations(self):
        name = "DashboardTable/frame/hover-300"
        good = f"{name}/seed-0 sample 0 10.00 ns/iter 4 iterations"
        for wrong in (good + "\n" + good.replace("300", "3000"), good.replace("4 iterations", "0 iterations")):
            with self.assertRaises(ValueError):
                compare.zig_samples(wrong, name, 1)

    def test_calibration_and_pairing(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "folder" / "case" / "new"
            path.mkdir(parents=True)
            (path / "benchmark.json").write_text(json.dumps({"full_id": self.label}))
            sample = {"times": [3 * i for i in range(1, 21)], "iters": list(range(1, 21))}
            file = path / "sample.json"
            file.write_text(json.dumps(sample))
            self.assertEqual(compare.rust_samples(Path(tmp), self.label, 20), ([3] * 20, sample["iters"]))
            with self.assertRaises(ValueError):
                compare.rust_samples(Path(tmp), "Unrelated", 20)
            for invalid in [0, -1, float("inf"), float("nan")]:
                sample["iters"][5] = invalid
                file.write_text(json.dumps(sample))
                with self.assertRaises(ValueError):
                    compare.rust_samples(Path(tmp), self.label, 20)

    def test_opt_in_panel_is_disjoint_and_preserves_original_16(self):
        original_16 = {name for _, labels in compare.cases(True, False) for name in labels}
        panel_groups = dict(compare.cases(False, False, panel=True))
        panel_names = [name for labels in panel_groups.values() for name in labels]
        self.assertEqual(len(panel_names), 21)
        self.assertEqual(len(panel_names), len(set(panel_names)))
        self.assertEqual(original_16 & set(panel_names), set())

        combined = dict(compare.cases(True, False, panel=True))
        combined_names = [name for labels in combined.values() for name in labels]
        self.assertEqual(len(combined_names), 37)
        self.assertEqual(len(combined_names), len(set(combined_names)))

        cpu_panel = dict(compare.cases(False, True, panel=True))
        self.assertEqual(set(cpu_panel), {"primitives", "line_layout", "focus_cleanup"})
        self.assertEqual(sum(len(labels) for labels in cpu_panel.values()), 7)
        for bench, labels in cpu_panel.items():
            for label in labels:
                self.assertFalse(compare.requires_gpu(bench, label))
                self.assertEqual(compare.zig_suite(bench), "core")

        cpu_combined = dict(compare.cases(True, True, panel=True))
        self.assertEqual(sum(len(labels) for labels in cpu_combined.values()), 17)

    def test_panel_suite_gpu_routing_regex_and_sample_parsing(self):
        self.assertEqual(compare.zig_suite("atlas_upload"), "core")
        self.assertEqual(compare.zig_suite("inspector_render"), "real")
        self.assertEqual(compare.zig_suite("randomized_element_tree"), "tree")
        self.assertTrue(compare.requires_gpu("atlas_upload", "atlas_upload/hit_a8/16x16_128"))
        self.assertTrue(compare.requires_gpu("line_layout", "LineLayout/frame/wrapped"))
        self.assertFalse(compare.requires_gpu("line_layout", "LineLayout/query/case/combined-10240"))
        self.assertTrue(compare.requires_gpu("randomized_element_tree", "Scroll/workload/pane-with-static-siblings"))

        # Space-containing labels must not gain backslash-space escapes rejected by Rust regex.
        spaced = "TextPanels/installed font two updates/panels/32"
        escaped = compare.regex_escape(spaced)
        self.assertEqual(escaped, spaced)
        self.assertNotIn("\\ ", escaped)
        self.assertEqual(compare.log_name(spaced), "TextPanels_installed_font_two_updates_panels_32.log")
        self.assertEqual(compare.log_name(self.label), "Primitives_scene_grid-256.log")

        # Atlas stderr includes trailing lookups/s and tree stderr has space-containing labels.
        atlas = "atlas_upload/hit_a8/16x16_128"
        atlas_rows = [f"{atlas} sample {i} {i + 1}.50 ns/iter 2 iterations 12345.67 lookups/s" for i in range(30)]
        times, counts = compare.zig_samples("\n".join(atlas_rows), atlas, 30)
        self.assertEqual(len(times), 30)
        self.assertEqual(counts, [2] * 30)

        tree_rows = [f"{spaced} sample {i} {i + 1}.25 ns/iter 5 iterations" for i in range(20)]
        times, counts = compare.zig_samples("\n".join(tree_rows), spaced, 20)
        self.assertEqual(len(times), 20)
        self.assertEqual(counts, [5] * 20)

        for bench, labels in compare.PANEL.items():
            n = compare.SAMPLES[bench]
            self.assertGreater(n, 0)
            self.assertGreater(len(labels), 0)


if __name__ == "__main__":
    unittest.main()
