"""Regression checks for precision, trace coverage and UTF-8 diagnostics."""
import copy
import json
from pathlib import Path
import tempfile
import unittest

from compare import differences, expected_cases, read_trace, validate


def diff(left, right):
    return list(differences(left, right, "fixture"))


class CompareTests(unittest.TestCase):
    def test_f32_without_epsilon(self):
        self.assertFalse(diff({"width": 0.1}, {"width": 0.10000000149011612}))
        self.assertFalse(diff({"advance": [-0.0, 1.0]}, {"advance": [0, 1]}))
        self.assertTrue(diff({"x": 1.0}, {"x": 1.0 + 2 ** -23}))
        self.assertTrue(diff({"advance": [0, 1]}, {"advance": None}))
        for bad in [None, float("inf"), float("nan"), True]:
            with self.assertRaises(ValueError):
                diff({"ascent": bad}, {"ascent": bad})

    def test_exact_integer_and_boolean_fields(self):
        self.assertTrue(diff({"fnv1a": 2 ** 63}, {"fnv1a": 2 ** 63 + 1}))
        self.assertTrue(diff({"emoji": True}, {"emoji": 1}))
        self.assertTrue(diff({"closest": 3}, {"closest": 3.0}))
        self.assertTrue(diff({"exact": None}, {}))

    def test_paint_order_and_repeated_cluster(self):
        original = {"runs": [{"glyphs": [{"index": 2, "id": 7}, {"index": 2, "id": 8}]},
                             {"glyphs": [{"index": 0, "id": 3}]}]}
        changed = copy.deepcopy(original)
        changed["runs"][0]["glyphs"].reverse()
        self.assertEqual(len(diff(original, changed)), 2)
        self.assertIn("runs[0].glyphs[0].id", diff(original, changed)[0])
        changed["runs"].reverse()
        self.assertTrue(diff(original, changed))
        self.assertTrue(diff(original, {"runs": original["runs"][:-1]}))

    def test_native_cases_extend_the_shared_trace(self):
        shared = expected_cases(None)
        self.assertEqual(expected_cases("linux"), shared)
        self.assertEqual(expected_cases("win32"), shared)
        mac = expected_cases("darwin")
        self.assertEqual(mac[:len(shared)], shared)
        self.assertEqual(len({case["name"] for case in mac}), len(mac))
        weights = {span["weight"] for case in mac[len(shared):] for span in case["runs"]
                   if span.get("family") == ".SystemUIFont"}
        self.assertTrue({*range(100, 1000, 100), 450, 500.25} <= weights)

    def test_complete_utf8_trace(self):
        text = "é\u2028𝄞"
        case = {"name": "utf8", "size": 12, "runs": [{"text": text}]}
        hit = {"x": 0, "exact": None, "closest": 0}
        row = {
            "name": "utf8", "text": text, "len": 9, "size": 12, "width": 14, "requested": [{}],
            "carets": [{"index": i, "hit": hit} for i in (0, 2, 5, 9)],
            "hits": [dict(hit, x=x) for x in [(i - 1) * 3.25 for i in range(130)] + [14, 4096]],
            "runs": [{"glyphs": [{"index": 0}, {"index": 5}]}],
        }
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder, "trace.jsonl")
            path.write_text(json.dumps(row, ensure_ascii=False) + "\n", encoding="utf-8")
            self.assertEqual(read_trace(path, [case]), [row])
            with self.assertRaises(ValueError):
                read_trace(path, [case, dict(case, name="missing")])
        row["runs"][0]["glyphs"][1]["index"] = 3
        with self.assertRaisesRegex(ValueError, "cluster"):
            validate(row, case)
        row["hits"].pop()
        with self.assertRaisesRegex(ValueError, "probes"):
            validate(row, case)
        row["carets"].pop()
        with self.assertRaisesRegex(ValueError, "caret"):
            validate(row, case)


if __name__ == "__main__":
    unittest.main()
