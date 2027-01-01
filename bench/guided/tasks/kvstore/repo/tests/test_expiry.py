import unittest

from kvstore import Store, FakeClock


class ExpiryTests(unittest.TestCase):
    def test_key_expires(self):
        clock = FakeClock()
        s = Store(clock=clock)
        s.set("session", "abc", ttl=10)
        self.assertEqual(s.get("session"), "abc")
        self.assertEqual(s.ttl("session"), 10)
        clock.advance(11)
        self.assertIsNone(s.get("session"))
        self.assertEqual(s.ttl("session"), -2)


if __name__ == "__main__":
    unittest.main()
