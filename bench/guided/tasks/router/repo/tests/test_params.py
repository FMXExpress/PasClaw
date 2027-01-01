import unittest

from router import App, url_for
from router.testing import TestClient


class ParamTests(unittest.TestCase):
    def test_path_params(self):
        app = App()

        @app.route("/users/{uid:int}/posts/{slug}", name="post")
        def post(req):
            return {"uid": req.params["uid"], "slug": req.params["slug"]}

        r = TestClient(app).get("/users/42/posts/hello")
        self.assertEqual(r.status, 200)
        self.assertEqual(r.body, '{"slug": "hello", "uid": 42}')
        self.assertEqual(url_for(app.router, "post", uid=7, slug="x"), "/users/7/posts/x")


if __name__ == "__main__":
    unittest.main()
