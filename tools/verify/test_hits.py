import unittest

from hits import SMALL_REFLOW, check_reflow, compare, small_reflow


class TestVectors(unittest.TestCase):
    def setUp(self):
        self.rows = ["length,pattern,ids,hover"] + [
            f"{n},{k},0,0" for n in range(6) for k in range(6 ** n)
        ]

    def test_complete(self):
        compare(self.rows, self.rows)

    def test_repeated_or_missing(self):
        for broken in (self.rows[:-1], self.rows[:3] + self.rows[2:-1]):
            with self.assertRaises(ValueError):
                compare(broken, broken)

    def test_wrong_channel(self):
        mutant = self.rows.copy()
        mutant[-1] = "5,7775,12345,1"
        with self.assertRaisesRegex(ValueError, "mismatch"):
            compare(self.rows, mutant)


class TestReflow(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rows = []
        for n, start, hint, stride, gate, mask in small_reflow():
            first = max(start, gate)
            cluster = next((i for i in range(first, n) if mask & (1 << i)), n)
            cls.rows.append(f"{len(cls.rows)},{n},{start},{hint},{stride},{gate},{mask},{first},{cluster},0")
        for i in range(4096):
            n = 6 + i % 252
            cls.rows.append(f"{len(cls.rows)},{n},0,0,1,{n},0,{n},{n},{n}")

    def test_complete(self):
        check_reflow(self.rows)

    def test_missing(self):
        with self.assertRaises(ValueError):
            check_reflow(self.rows[:-1])

    def test_stop_on_continuation_or_past_end(self):
        for stop in (1, 7):
            mutant = self.rows.copy()
            mutant[SMALL_REFLOW] = f"{SMALL_REFLOW},6,0,0,1,6,0,6,6,{stop}"
            with self.subTest(stop=stop), self.assertRaises(ValueError):
                check_reflow(mutant)

    def test_mutations(self):
        for i, field in ((1, 3), (SMALL_REFLOW - 1, 6), (SMALL_REFLOW, 1), (SMALL_REFLOW + 1, 0), (0, 8)):
            mutant = self.rows.copy()
            values = mutant[i].split(",")
            values[field] = str(int(values[field]) + 1)
            mutant[i] = ",".join(values)
            with self.subTest(i=i, field=field), self.assertRaises(ValueError):
                check_reflow(mutant)


if __name__ == "__main__":
    unittest.main()
