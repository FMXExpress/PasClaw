import unittest

from csvstats import summarize


class HiddenTests(unittest.TestCase):
    def test_quoted_commas(self):
        out = summarize('city,pop\n"Paris, FR",2.1\n"Rome, IT",2.8\n')
        self.assertEqual(out["pop"]["count"], 2)
        self.assertNotIn("city", out)

    def test_non_numeric_cells_skipped(self):
        out = summarize("x\n1\nn/a\n3\n")
        self.assertEqual(out["x"], {"count": 2, "min": 1.0, "max": 3.0, "mean": 2.0})

    def test_blank_lines(self):
        out = summarize("x\n\n1\n\n2\n")
        self.assertEqual(out["x"]["count"], 2)

    def test_short_rows(self):
        out = summarize("a,b\n1,2\n3\n")
        self.assertEqual(out["a"]["count"], 2)
        self.assertEqual(out["b"]["count"], 1)

    def test_empty(self):
        self.assertEqual(summarize(""), {})
        self.assertEqual(summarize("a,b\n"), {})

    def test_spaces_and_floats(self):
        out = summarize("v\n 1.5 \n-2\n4\n")
        self.assertEqual(out["v"], {"count": 3, "min": -2.0, "max": 4.0, "mean": 1.17})

    def test_types_are_float(self):
        out = summarize("v\n1\n2\n")
        self.assertIsInstance(out["v"]["min"], float)
        self.assertIsInstance(out["v"]["mean"], float)
