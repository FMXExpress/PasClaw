# router

A tiny HTTP router with middleware, for apps and tests that do not need
a server. Requests go straight into `App.dispatch`.

```python
from router import App
from router.testing import TestClient

app = App()

@app.route("/hello", name="hello")
def hello(req):
    return "hi\n"

print(TestClient(app).get("/hello").body)
```

```sh
python3 -m unittest -v
```

## Layout

| module | what |
|---|---|
| `router/app.py` | `App`: middleware, routing, handlers, 404/405 |
| `router/router.py` | `Router`: the route table, `resolve`, `allowed`, the cache |
| `router/routes.py` | `Route` and pattern parsing |
| `router/paths.py` | normalize, split, join |
| `router/urls.py` | `url_for(router, name, **params)` |
| `router/http.py` | `Request`, `Response`, `text`, `json_response` |
| `router/testing.py` | `TestClient` |

## Routing rules

1. **Trailing slashes** are ignored, except for the root: `/a/` is `/a`.
2. **Segments.** A path is split on `/` *before* percent-decoding, then
   each segment is decoded. `/files/a%2Fb` has one segment after
   `files`, `a/b`. Patterns are matched against decoded segments.
3. **Most specific wins.** When several routes match a path, compare
   them segment by segment: at the first segment where they differ, a
   literal segment beats anything else. Among equally specific routes,
   the one added first wins. The order routes are added in must not
   otherwise matter.
4. **404 or 405.** No route matches the path: 404. Some route matches
   the path but none with the request's method: 405, with an `Allow`
   header listing the methods that do (sorted; `HEAD` whenever `GET`).
5. **HEAD** falls back to the GET route and drops the body.
6. **`Router.resolve(method, path)` returns the `Route`** to run (or
   raises `NotFound` / `MethodNotAllowed`). `App`, `url_for` and the tests
   depend on that.
7. **Caching.** `resolve` caches per (method, path), and `add` clears the
   cache. The cache is an optimisation only: nothing a request or its
   middleware does can leak into a later request.

## Middleware

A middleware is `mw(request, call_next) -> Response`.

- **App middleware** (`app.use(mw)`) wraps everything, routing included:
  it also sees 404s and 405s. The first added is the outermost.
- **Route middleware** (`@app.route(..., middleware=[...])`) runs after
  routing, inside the app middleware, first added outermost. It sees the
  request exactly as the handler will: everything routing puts on the
  request is already there.
- A middleware may change the request (`request.state` is free for it)
  or replace the response.

## URLs

`url_for(router, name, **params)` returns the path of a named route. It
quotes what it puts in a path so that dispatching the result gives back
the same route and the same values. Unknown names, missing arguments and
arguments the route does not take raise `RouterError`.
