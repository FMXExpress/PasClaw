import unittest

from router import App, Response
from router.testing import TestClient


class AppTests(unittest.TestCase):
    def test_handler_results(self):
        app = App()
        app.route("/t")(lambda r: "text")
        app.route("/j")(lambda r: {"a": 1})
        app.route("/r")(lambda r: Response(201, "made"))
        c = TestClient(app)
        self.assertEqual((c.get("/t").status, c.get("/t").body), (200, "text"))
        self.assertEqual(c.get("/j").body, '{"a": 1}')
        self.assertEqual(c.get("/r").status, 201)

    def test_404_405_head(self):
        app = App()
        app.route("/a", methods=("GET", "POST"))(lambda r: "body")
        c = TestClient(app)
        self.assertEqual(c.get("/nope").status, 404)
        r = c.delete("/a")
        self.assertEqual((r.status, r.headers["Allow"]), (405, "GET, HEAD, POST"))
        r = c.head("/a")
        self.assertEqual((r.status, r.body), (200, ""))

    def test_middleware_order(self):
        app = App()
        log = []

        def mw(tag):
            def m(req, nxt):
                log.append(tag + ">")
                resp = nxt(req)
                log.append("<" + tag)
                return resp
            return m

        app.use(mw("app1"))
        app.use(mw("app2"))

        @app.route("/x", middleware=[mw("r1"), mw("r2")])
        def x(req):
            log.append("handler")
            return "x"

        TestClient(app).get("/x")
        self.assertEqual(log, ["app1>", "app2>", "r1>", "r2>", "handler", "<r2", "<r1", "<app2", "<app1"])
        log.clear()
        TestClient(app).get("/missing")
        self.assertEqual(log, ["app1>", "app2>", "<app2", "<app1"])

    def test_middleware_can_short_circuit(self):
        app = App()
        app.use(lambda req, nxt: Response(401, "no") if "auth" not in req.headers else nxt(req))
        app.route("/s")(lambda r: "secret")
        c = TestClient(app)
        self.assertEqual(c.get("/s").status, 401)
        self.assertEqual(c.get("/s", headers={"auth": "1"}).body, "secret")


if __name__ == "__main__":
    unittest.main()
