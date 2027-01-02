import unittest

from csvstats import summarize


class VisibleTests(unittest.TestCase):
    def test_simple(self):
        out = summarize("name,age\nann,30\nbob,40\n")
        self.assertEqual(out, {"age": {"count": 2, "min": 30.0, "max": 40.0, "mean": 35.0}})


if __name__ == "__main__":
    unittest.main()
