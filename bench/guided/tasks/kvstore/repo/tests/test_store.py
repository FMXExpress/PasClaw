import unittest

from kvstore import Store, StoreError


class StoreTests(unittest.TestCase):
    def test_set_get_delete(self):
        s = Store()
        s.set("a", "1")
        self.assertEqual(s.get("a"), "1")
        self.assertTrue("a" in s)
        self.assertEqual(len(s), 1)
        self.assertTrue(s.delete("a"))
        self.assertFalse(s.delete("a"))
        self.assertIsNone(s.get("a"))
        self.assertEqual(s.get("a", "d"), "d")

    def test_keys_and_items(self):
        s = Store()
        for k in ["user:2", "user:1", "job:1"]:
            s.set(k, k.upper())
        self.assertEqual(s.keys(), ["job:1", "user:1", "user:2"])
        self.assertEqual(s.keys("user:"), ["user:1", "user:2"])
        self.assertEqual(s.items("job"), [("job:1", "JOB:1")])

    def test_incr(self):
        s = Store()
        self.assertEqual(s.incr("n"), 1)
        self.assertEqual(s.incr("n", 5), 6)
        self.assertEqual(s.incr("n", -10), -4)
        s.set("x", "abc")
        with self.assertRaises(StoreError):
            s.incr("x")
        with self.assertRaises(StoreError):
            s.incr("n", True)

    def test_bad_args(self):
        s = Store()
        for k in ["", "a b", 3, None]:
            with self.assertRaises(StoreError):
                s.set(k, "v")
        with self.assertRaises(StoreError):
            s.set("k", 3)


if __name__ == "__main__":
    unittest.main()
