import unittest

from router import App, Router, RouterError, Response, url_for
from router.routes import Route
from router.testing import TestClient


def echo(tag):
    def h(req):
        return {"route": tag, "params": req.params}
    return h


def body(resp):
    import json
    return json.loads(resp.body)


class HiddenRouterTests(unittest.TestCase):
    def test_literal_beats_param_whatever_the_order(self):
        app = App()
        app.route("/users/{id}")(echo("param"))
        app.route("/users/me")(echo("me"))
        c = TestClient(app)
        self.assertEqual(body(c.get("/users/me"))["route"], "me")
        self.assertEqual(body(c.get("/users/5")), {"route": "param", "params": {"id": "5"}})

    def test_first_differing_segment_decides(self):
        app = App()
        app.route("/a/{x}/c")(echo("x"))
        app.route("/a/b/{y}")(echo("y"))
        app.route("/t/{p}")(echo("p"))
        app.route("/t/{q:int}")(echo("q"))
        c = TestClient(app)
        self.assertEqual(body(c.get("/a/b/c"))["route"], "y")
        self.assertEqual(body(c.get("/a/z/c"))["route"], "x")
        self.assertEqual(body(c.get("/t/5")), {"route": "p", "params": {"p": "5"}})

    def test_int_converter(self):
        app = App()
        app.route("/n/{id:int}")(echo("int"))
        app.route("/items/{id:int}")(echo("int"))
        app.route("/items/{name}")(echo("name"))
        c = TestClient(app)
        self.assertEqual(body(c.get("/n/42"))["params"], {"id": 42})
        self.assertEqual(body(c.get("/n/007"))["params"], {"id": 7})
        for bad in ["/n/abc", "/n/-1", "/n/1.5", "/n/%D9%A3", "/n/4%202"]:
            self.assertEqual(c.get(bad).status, 404, bad)
        self.assertEqual(body(c.get("/items/abc")), {"route": "name", "params": {"name": "abc"}})
        self.assertEqual(body(c.get("/items/12")), {"route": "int", "params": {"id": 12}})

    def test_route_middleware_sees_params(self):
        app = App()
        seen = []

        def mw(req, nxt):
            seen.append(dict(req.params))
            return nxt(req)

        app.route("/u/{uid:int}", middleware=[mw])(echo("u"))
        TestClient(app).get("/u/9")
        self.assertEqual(seen, [{"uid": 9}])

    def test_params_do_not_leak_between_requests(self):
        app = App()
        entry = []

        def outer(req, nxt):
            entry.append(dict(req.params))
            return nxt(req)

        def meddle(req, nxt):
            req.params["uid"] = "changed"
            req.params["extra"] = 1
            return nxt(req)

        app.use(outer)
        app.route("/u/{uid:int}", middleware=[meddle])(lambda req: "ok")
        app.route("/v/{uid:int}")(echo("v"))
        c = TestClient(app)
        c.get("/u/1")
        c.get("/u/1")
        self.assertEqual(body(c.get("/v/1"))["params"], {"uid": 1})
        r = Router()
        r.add("GET", "/w/{k}", lambda q: "")
        _, p1 = r.match("GET", "/w/a") if hasattr(r, "match") else (None, None)
        if p1 is not None:
            p1["k"] = "zzz"
            self.assertEqual(r.match("GET", "/w/a")[1], {"k": "a"})
        self.assertEqual(entry, [{}, {}, {}])

    def test_405_on_param_routes(self):
        app = App()
        app.route("/users/{id}")(echo("get"))
        app.route("/users/{id:int}", methods=("DELETE",))(echo("del"))
        c = TestClient(app)
        r = c.request("PUT", "/users/5")
        self.assertEqual((r.status, r.headers.get("Allow")), (405, "DELETE, GET, HEAD"))
        r = c.request("PUT", "/users/x")
        self.assertEqual((r.status, r.headers.get("Allow")), (405, "GET, HEAD"))
        self.assertEqual(body(c.delete("/users/5"))["params"], {"id": 5})

    def test_head_on_param_route(self):
        app = App()
        got = []
        app.route("/p/{slug}")(lambda req: got.append(req.params) or "body")
        r = TestClient(app).head("/p/x")
        self.assertEqual((r.status, r.body), (200, ""))
        self.assertEqual(got, [{"slug": "x"}])

    def test_trailing_slash_and_empty_segment(self):
        app = App()
        app.route("/users/{id}")(echo("u"))
        c = TestClient(app)
        self.assertEqual(body(c.get("/users/5/"))["params"], {"id": "5"})
        self.assertEqual(c.get("/users/").status, 404)
        self.assertEqual(c.get("/users//x").status, 404)

    def test_params_are_decoded_per_segment(self):
        app = App()
        app.route("/files/{name}")(echo("f"))
        c = TestClient(app)
        self.assertEqual(body(c.get("/files/a%20b"))["params"], {"name": "a b"})
        self.assertEqual(body(c.get("/files/a%2Fb"))["params"], {"name": "a/b"})
        self.assertEqual(c.get("/files/a/b").status, 404)

    def test_url_for_fills_and_quotes(self):
        app = App()
        app.route("/users/{uid:int}/files/{fname}", name="file")(echo("f"))
        self.assertEqual(url_for(app.router, "file", uid=3, fname="a b"), "/users/3/files/a%20b")
        for fname in ["a/b", "x?y#z", "50%", "caf\u00e9"]:
            path = url_for(app.router, "file", uid=12, fname=fname)
            self.assertEqual(body(TestClient(app).get(path))["params"], {"uid": 12, "fname": fname}, path)

    def test_url_for_errors(self):
        r = Router()
        r.add("GET", "/u/{uid:int}/{slug}", lambda q: "", name="u")
        for kw in [{"uid": 1}, {"uid": 1, "slug": "s", "x": 2}, {"uid": "1", "slug": "s"},
                   {"uid": True, "slug": "s"}, {"uid": 1, "slug": ""}]:
            with self.assertRaises(RouterError, msg=repr(kw)):
                url_for(r, "u", **kw)

    def test_resolve_still_returns_the_route(self):
        r = Router()
        route = r.add("GET", "/u/{id}", lambda q: "")
        self.assertIsInstance(r.resolve("GET", "/u/1"), Route)
        self.assertIs(r.resolve("GET", "/u/1"), route)
        self.assertIs(r.resolve("GET", "/u/1"), route)   # cached
        self.assertIs(r.resolve("HEAD", "/u/2"), route)

    def test_bad_patterns(self):
        r = Router()
        for p in ["/u/{id}/{id}", "/u/{id:float}", "/u/x{id}", "/u/{}", "/u/{id"]:
            with self.assertRaises(RouterError, msg=p):
                r.add("GET", p, lambda q: "")

    def test_cache_cleared_when_a_literal_route_is_added(self):
        app = App()
        app.route("/users/{id}")(echo("param"))
        c = TestClient(app)
        self.assertEqual(body(c.get("/users/me"))["route"], "param")
        app.route("/users/me")(echo("me"))
        self.assertEqual(body(c.get("/users/me"))["route"], "me")


if __name__ == "__main__":
    unittest.main()
