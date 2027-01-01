import unittest

from router import Router, RouterError, NotFound, MethodNotAllowed


def h(req):
    return "ok"


class RouterTests(unittest.TestCase):
    def test_resolve_returns_route(self):
        r = Router()
        a = r.add("GET", "/a", h)
        b = r.add("POST", "/a", h)
        self.assertIs(r.resolve("GET", "/a"), a)
        self.assertIs(r.resolve("post", "/a/"), b)

    def test_not_found_and_405(self):
        r = Router()
        r.add("GET", "/a", h)
        r.add("DELETE", "/a", h)
        with self.assertRaises(NotFound):
            r.resolve("GET", "/b")
        with self.assertRaises(MethodNotAllowed) as cm:
            r.resolve("PUT", "/a")
        self.assertEqual(cm.exception.allowed, ["DELETE", "GET", "HEAD"])

    def test_head_falls_back(self):
        r = Router()
        g = r.add("GET", "/a", h)
        self.assertIs(r.resolve("HEAD", "/a"), g)

    def test_decoded_segments(self):
        r = Router()
        x = r.add("GET", "/a b", h)
        self.assertIs(r.resolve("GET", "/a%20b"), x)

    def test_cache_cleared_on_add(self):
        r = Router()
        r.add("GET", "/a", h)
        r.resolve("GET", "/a")
        with self.assertRaises(MethodNotAllowed):
            r.resolve("POST", "/a")
        p = r.add("POST", "/a", h)
        self.assertIs(r.resolve("POST", "/a"), p)

    def test_bad_definitions(self):
        r = Router()
        r.add("GET", "/a", h, name="a")
        for args in [("GET", "/a", h), ("GET", "a", h), ("FETCH", "/b", h), ("GET", "/c", "nope")]:
            with self.assertRaises(RouterError):
                r.add(*args)
        with self.assertRaises(RouterError):
            r.add("GET", "/d", h, name="a")


if __name__ == "__main__":
    unittest.main()
