import io
import json
import os
import shutil
import tempfile
import unittest

from kvstore import Store, StoreError, FakeClock, cli


class HiddenExpiryTests(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.clock = FakeClock(1000.0)

    def tearDown(self):
        shutil.rmtree(self.d)

    def open(self):
        return Store(self.d, clock=self.clock)

    def test_expired_is_missing_everywhere(self):
        s = Store(clock=self.clock)
        s.set("a:1", "x", ttl=5)
        s.set("a:2", "y")
        self.clock.advance(5)          # a deadline at T has passed once now >= T
        self.assertIsNone(s.get("a:1"))
        self.assertFalse("a:1" in s)
        self.assertEqual(len(s), 1)
        self.assertEqual(s.keys(), ["a:2"])
        self.assertEqual(s.keys("a:"), ["a:2"])
        self.assertEqual(s.items(), [("a:2", "y")])
        self.assertFalse(s.delete("a:1"))
        self.assertEqual(s.ttl("a:1"), -2)

    def test_ttl_rounds_up(self):
        s = Store(clock=self.clock)
        s.set("k", "v", ttl=10)
        self.clock.advance(0.5)
        self.assertEqual(s.ttl("k"), 10)
        self.clock.advance(8.6)
        self.assertEqual(s.ttl("k"), 1)
        s.set("p", "v")
        self.assertEqual(s.ttl("p"), -1)
        self.assertEqual(s.ttl("nope"), -2)

    def test_set_replaces_metadata(self):
        s = Store(clock=self.clock)
        s.set("k", "v1", ttl=10)
        s.set("k", "v2")
        self.assertEqual(s.ttl("k"), -1)
        self.clock.advance(20)
        self.assertEqual(s.get("k"), "v2")
        s.set("j", "v", ttl=100)
        s.set("j", "v", ttl=3)
        self.assertEqual(s.ttl("j"), 3)

    def test_incr_keeps_ttl(self):
        s = Store(clock=self.clock)
        s.set("n", "1", ttl=10)
        self.assertEqual(s.incr("n"), 2)
        self.assertEqual(s.ttl("n"), 10)
        self.clock.advance(11)
        self.assertIsNone(s.get("n"))

    def test_incr_on_expired_starts_fresh(self):
        s = Store(clock=self.clock)
        s.set("n", "41", ttl=1)
        self.clock.advance(2)
        self.assertEqual(s.incr("n"), 1)
        self.assertEqual(s.ttl("n"), -1)

    def test_bad_ttl(self):
        s = Store(clock=self.clock)
        s.set("k", "v")
        for bad in [0, -1, 1.5, "5", True]:
            with self.assertRaises(StoreError, msg=repr(bad)):
                s.set("k2", "v", ttl=bad)
            with self.assertRaises(StoreError, msg=repr(bad)):
                s.expire("k", bad)
        self.assertNotIn("k2", s)

    def test_expire(self):
        s = Store(clock=self.clock)
        self.assertFalse(s.expire("missing", 5))
        self.assertNotIn("missing", s)
        s.set("k", "v")
        self.assertTrue(s.expire("k", 5))
        self.assertEqual(s.ttl("k"), 5)
        self.assertEqual(s.get("k"), "v")
        self.clock.advance(6)
        self.assertFalse(s.expire("k", 5))

    def test_reopen_keeps_absolute_deadline(self):
        with self.open() as s:
            s.set("k", "v", ttl=10)
        self.clock.advance(8)
        with self.open() as s:
            self.assertEqual(s.ttl("k"), 2)
            self.assertEqual(s.get("k"), "v")
        self.clock.advance(3)
        with self.open() as s:
            self.assertIsNone(s.get("k"))
            self.assertEqual(s.keys(), [])

    def test_reopen_after_incr_and_expire(self):
        with self.open() as s:
            s.set("n", "1", ttl=30)
            s.incr("n", 2)
            s.set("m", "x")
            s.expire("m", 20)
            s.set("p", "y", ttl=5)
            s.set("p", "z")
        with self.open() as s:
            self.assertEqual((s.get("n"), s.ttl("n")), ("3", 30))
            self.assertEqual(s.ttl("m"), 20)
            self.assertEqual((s.get("p"), s.ttl("p")), ("z", -1))

    def test_compact_keeps_ttls_and_drops_expired(self):
        with self.open() as s:
            s.set("a", "1", ttl=5)
            s.set("b", "2", ttl=50)
            s.set("c", "3")
            self.clock.advance(6)
            s.compact()
        with open(os.path.join(self.d, "snapshot.json")) as f:
            snap = json.load(f)
        self.assertEqual(sorted(snap["items"]), ["b", "c"])
        with self.open() as s:
            self.assertEqual(s.keys(), ["b", "c"])
            self.assertEqual(s.ttl("b"), 44)
            self.assertEqual(s.ttl("c"), -1)

    def test_old_files_still_load(self):
        with open(os.path.join(self.d, "snapshot.json"), "w") as f:
            json.dump({"version": 1, "items": {"a": {"v": "1"}}}, f)
        with open(os.path.join(self.d, "journal.log"), "w") as f:
            f.write('{"k":"b","op":"set","v":"2"}\n{"k":"a","op":"del"}\n')
        with self.open() as s:
            self.assertEqual(s.items(), [("b", "2")])
            self.assertEqual(s.ttl("b"), -1)

    def test_cli(self):
        def kv(*args):
            out, err = io.StringIO(), io.StringIO()
            rc = cli.main(["--dir", self.d] + list(args), out=out, err=err, clock=self.clock)
            return rc, out.getvalue()
        self.assertEqual(kv("set", "s", "tok", "--ttl", "60"), (0, "OK\n"))
        self.assertEqual(kv("ttl", "s"), (0, "60\n"))
        self.assertEqual(kv("set", "p", "x"), (0, "OK\n"))
        self.assertEqual(kv("ttl", "p"), (0, "-1\n"))
        self.assertEqual(kv("expire", "p", "5"), (0, "OK\n"))
        self.assertEqual(kv("expire", "nope", "5"), (1, ""))
        self.clock.advance(30)
        self.assertEqual(kv("ttl", "s"), (0, "30\n"))
        self.assertEqual(kv("keys"), (0, "s\n"))
        self.assertEqual(kv("get", "p"), (1, ""))
        self.assertEqual(kv("ttl", "p"), (0, "-2\n"))
        self.assertEqual(kv("set", "q", "x", "--ttl", "0")[0], 2)


if __name__ == "__main__":
    unittest.main()
