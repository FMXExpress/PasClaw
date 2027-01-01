"""A test client: requests straight into App.dispatch."""
from urllib.parse import parse_qsl, urlsplit

from .http import Request


class TestClient:
    __test__ = False

    def __init__(self, app):
        self.app = app

    def request(self, method, url, headers=None, body=b""):
        u = urlsplit(url)
        req = Request(method.upper(), u.path or "/", dict(parse_qsl(u.query)), dict(headers or {}), body)
        return self.app.dispatch(req)

    def get(self, url, **kw):
        return self.request("GET", url, **kw)

    def head(self, url, **kw):
        return self.request("HEAD", url, **kw)

    def post(self, url, **kw):
        return self.request("POST", url, **kw)

    def delete(self, url, **kw):
        return self.request("DELETE", url, **kw)
