import unittest

from lru import LRUCache


class HiddenTests(unittest.TestCase):
    def test_update_refreshes(self):
        c = LRUCache(2)
        c.put("a", 1)
        c.put("b", 2)
        c.put("a", 10)
        c.put("c", 3)
        self.assertEqual(c.get("a"), 10)
        self.assertIsNone(c.get("b"))

    def test_contains_does_not_refresh(self):
        c = LRUCache(2)
        c.put("a", 1)
        c.put("b", 2)
        self.assertTrue("a" in c)
        c.put("c", 3)
        self.assertFalse("a" in c)

    def test_default(self):
        c = LRUCache(1)
        self.assertEqual(c.get("x", 7), 7)
        self.assertEqual(len(c), 0)

    def test_keys_order(self):
        c = LRUCache(3)
        for k in "abc":
            c.put(k, k)
        c.get("a")
        self.assertEqual(list(c.keys()), ["b", "c", "a"])

    def test_capacity_zero(self):
        c = LRUCache(0)
        c.put("a", 1)
        self.assertEqual(len(c), 0)
        self.assertIsNone(c.get("a"))

    def test_bad_capacity(self):
        for bad in (-1, "2", 1.5, True):
            with self.assertRaises(ValueError):
                LRUCache(bad)

    def test_none_value_is_stored(self):
        c = LRUCache(1)
        c.put("a", None)
        self.assertTrue("a" in c)
        self.assertIsNone(c.get("a", 5))
