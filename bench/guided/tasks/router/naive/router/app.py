"""The application: middleware around routing around handlers.

A middleware is ``mw(request, call_next) -> Response``. App middleware
(App.use) wraps everything, routing included, in the order it was added:
the first added is the outermost. Route middleware (the ``middleware=``
of a route) runs after routing, inside the app middleware, again first
outermost. The handler is ``handler(request) -> Response | str | dict``.
"""
from .errors import NotFound, MethodNotAllowed
from .http import Response, text, json_response
from .router import Router


def _as_response(result):
    if isinstance(result, Response):
        return result
    if isinstance(result, str):
        return text(result)
    if isinstance(result, (dict, list)):
        return json_response(result)
    raise TypeError("a handler returned %r" % (result,))


def _chain(middleware, last):
    call = last
    for mw in reversed(middleware):
        call = (lambda mw, nxt: lambda req: mw(req, nxt))(mw, call)
    return call


class App:
    def __init__(self):
        self.router = Router()
        self._middleware = []

    def use(self, mw):
        self._middleware.append(mw)
        return mw

    def route(self, pattern, methods=("GET",), name=None, middleware=()):
        def deco(fn):
            for i, m in enumerate(methods):
                self.router.add(m, pattern, fn, name=name if i == 0 else None, middleware=middleware)
            return fn
        return deco

    def _routed(self, req):
        try:
            route = self.router.resolve(req.method, req.path)
        except NotFound:
            return text("not found\n", 404)
        except MethodNotAllowed as e:
            return text("method not allowed\n", 405, Allow=", ".join(e.allowed))
        req.params = route.extract(req.path)
        inner = _chain(route.middleware, lambda r: _as_response(route.handler(r)))
        resp = inner(req)
        if req.method.upper() == "HEAD":
            resp = Response(resp.status, "", dict(resp.headers))
        return resp

    def dispatch(self, req):
        return _chain(self._middleware, self._routed)(req)
