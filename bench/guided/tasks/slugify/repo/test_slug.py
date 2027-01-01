import unittest

from slug import slugify


class VisibleTests(unittest.TestCase):
    def test_basic(self):
        self.assertEqual(slugify("Hello World"), "hello-world")

    def test_spaces(self):
        self.assertEqual(slugify("  a  b "), "a-b")


if __name__ == "__main__":
    unittest.main()
