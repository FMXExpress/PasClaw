import unittest

from roman import from_roman, to_roman


class HiddenTests(unittest.TestCase):
    def test_bounds(self):
        self.assertEqual(to_roman(1), "I")
        self.assertEqual(to_roman(3999), "MMMCMXCIX")
        for bad in (0, -1, 4000):
            with self.assertRaises(ValueError):
                to_roman(bad)

    def test_types(self):
        for bad in (True, 2.0, "5", None):
            with self.assertRaises(TypeError):
                to_roman(bad)
        with self.assertRaises(TypeError):
            from_roman(5)

    def test_lowercase(self):
        self.assertEqual(from_roman("xiv"), 14)

    def test_invalid_numerals(self):
        for bad in ("", "IIII", "VV", "IC", "XM", "MMMM", "ABC", "IIV", "VX"):
            with self.assertRaises(ValueError, msg=bad):
                from_roman(bad)

    def test_round_trip(self):
        for n in range(1, 4000):
            self.assertEqual(from_roman(to_roman(n)), n)
