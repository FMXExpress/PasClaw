import io
import shutil
import tempfile
import unittest

from kvstore import cli, FakeClock


class CliTests(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.clock = FakeClock()

    def tearDown(self):
        shutil.rmtree(self.d)

    def kv(self, *args):
        out, err = io.StringIO(), io.StringIO()
        rc = cli.main(["--dir", self.d] + list(args), out=out, err=err, clock=self.clock)
        return rc, out.getvalue()

    def test_roundtrip(self):
        self.assertEqual(self.kv("set", "a", "hello"), (0, "OK\n"))
        self.assertEqual(self.kv("get", "a"), (0, "hello\n"))
        self.assertEqual(self.kv("incr", "n", "3"), (0, "3\n"))
        self.assertEqual(self.kv("keys"), (0, "a\nn\n"))
        self.assertEqual(self.kv("del", "a"), (0, "OK\n"))
        self.assertEqual(self.kv("get", "a"), (1, ""))

    def test_errors(self):
        self.assertEqual(self.kv("incr", "n", "x")[0], 2)
        self.kv("set", "s", "abc")
        self.assertEqual(self.kv("incr", "s")[0], 2)


if __name__ == "__main__":
    unittest.main()
