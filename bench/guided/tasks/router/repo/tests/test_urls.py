import unittest

from router import Router, RouterError, url_for


class UrlTests(unittest.TestCase):
    def test_static(self):
        r = Router()
        r.add("GET", "/a/b/", lambda q: "", name="ab")
        r.add("GET", "/", lambda q: "", name="root")
        r.add("GET", "/a b", lambda q: "", name="sp")
        self.assertEqual(url_for(r, "ab"), "/a/b")
        self.assertEqual(url_for(r, "root"), "/")
        self.assertEqual(url_for(r, "sp"), "/a%20b")

    def test_errors(self):
        r = Router()
        r.add("GET", "/a", lambda q: "", name="a")
        with self.assertRaises(RouterError):
            url_for(r, "nope")
        with self.assertRaises(RouterError):
            url_for(r, "a", x=1)


if __name__ == "__main__":
    unittest.main()
