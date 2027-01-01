import unittest

from duration import parse_duration


class HiddenTests(unittest.TestCase):
    def test_days_with_space(self):
        self.assertEqual(parse_duration("2d 4h"), 187200)

    def test_case_insensitive(self):
        self.assertEqual(parse_duration("90S"), 90)
        self.assertEqual(parse_duration("1H1M"), 3660)

    def test_fraction(self):
        self.assertEqual(parse_duration("1.5h"), 5400)
        self.assertEqual(parse_duration("0.4s"), 0)

    def test_bare_number(self):
        self.assertEqual(parse_duration("42"), 42)
        self.assertEqual(parse_duration(" 7 "), 7)

    def test_bare_number_only_alone(self):
        with self.assertRaises(ValueError):
            parse_duration("1h 30")

    def test_empty(self):
        for s in ("", "   "):
            with self.assertRaises(ValueError):
                parse_duration(s)

    def test_unknown_unit(self):
        with self.assertRaises(ValueError):
            parse_duration("5x")

    def test_repeated_unit(self):
        with self.assertRaises(ValueError):
            parse_duration("1h2h")

    def test_negative(self):
        with self.assertRaises(ValueError):
            parse_duration("-5m")

    def test_junk(self):
        for s in ("1h abc", "h", "1hh", "1 h 2"):
            with self.assertRaises(ValueError):
                parse_duration(s)

    def test_type_error(self):
        with self.assertRaises(TypeError):
            parse_duration(None)
