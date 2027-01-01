import unittest

from slug import slugify


class HiddenTests(unittest.TestCase):
    def test_accents(self):
        self.assertEqual(slugify("Crème Brûlée"), "creme-brulee")

    def test_separator_runs(self):
        self.assertEqual(slugify("a--b__c  d"), "a-b-c-d")

    def test_no_edge_dashes(self):
        self.assertEqual(slugify("--Hello, World!--"), "hello-world")

    def test_only_symbols(self):
        self.assertEqual(slugify("!!! ---"), "")

    def test_digits_kept(self):
        self.assertEqual(slugify("Top 10 Tips"), "top-10-tips")

    def test_max_len_word_boundary(self):
        self.assertEqual(slugify("hello big world", 10), "hello-big")
        self.assertEqual(slugify("hello big world", 9), "hello-big")

    def test_max_len_never_exceeded(self):
        for n in range(1, 20):
            self.assertLessEqual(len(slugify("one two three four", n)), n)
            self.assertFalse(slugify("one two three four", n).endswith("-"))

    def test_max_len_long_word(self):
        self.assertEqual(slugify("abcdefghij", 4), "abcd")

    def test_max_len_invalid(self):
        with self.assertRaises(ValueError):
            slugify("abc", 0)

    def test_type_error(self):
        with self.assertRaises(TypeError):
            slugify(None)
        with self.assertRaises(TypeError):
            slugify(123)
