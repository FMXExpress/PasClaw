import os
import shutil
import tempfile
import unittest

from kvstore import Store, CorruptJournal
from kvstore import codec


class PersistTests(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.d)

    def test_journal_replay(self):
        with Store(self.d) as s:
            s.set("a", "1")
            s.set("b", "2")
            s.incr("a", 4)
            s.delete("b")
        with Store(self.d) as s:
            self.assertEqual(s.items(), [("a", "5")])

    def test_compact(self):
        with Store(self.d) as s:
            s.set("a", "1")
            s.set("b", "2")
            s.compact()
            s.set("c", "3")
        self.assertTrue(os.path.exists(os.path.join(self.d, "snapshot.json")))
        with open(os.path.join(self.d, "journal.log")) as f:
            self.assertEqual(len(f.read().splitlines()), 1)
        with Store(self.d) as s:
            self.assertEqual(s.keys(), ["a", "b", "c"])

    def test_corrupt(self):
        with open(os.path.join(self.d, "journal.log"), "w") as f:
            f.write('{"op":"set","k":"a","v":"1"}\n{"op":"zap","k":"a"}\n')
        with self.assertRaises(CorruptJournal):
            Store(self.d)

    def test_codec_strict(self):
        self.assertEqual(codec.decode('{"op":"del","k":"a"}'), {"op": "del", "k": "a"})
        for line in ['{"op":"set","k":"a"}', '{"op":"del","k":"a","v":"x"}', '[1]', 'nope']:
            with self.assertRaises(CorruptJournal):
                codec.decode(line)


if __name__ == "__main__":
    unittest.main()
