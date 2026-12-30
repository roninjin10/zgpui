import unittest

from hits import compare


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


if __name__ == "__main__":
    unittest.main()
