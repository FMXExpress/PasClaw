"""The route table.

resolve(method, path) returns the Route to run or raises NotFound /
MethodNotAllowed; match(method, path) returns (route, params). A HEAD request falls back to the GET route when there
is no HEAD route for the path. Results are cached per (method, path);
adding a route clears the cache.
"""
from . import paths
from .errors import NotFound, MethodNotAllowed, RouterError
from .routes import Route


class Router:
    def __init__(self):
        self._routes = []
        self._names = {}
        self._cache = {}

    def add(self, method, pattern, handler, name=None, middleware=()):
        route = Route(method, pattern, handler, name, middleware)
        for r in self._routes:
            if r.method == route.method and r.segments == route.segments:
                raise RouterError("duplicate route %s %s" % (route.method, pattern))
        if name is not None:
            if name in self._names:
                raise RouterError("duplicate route name %r" % name)
            self._names[name] = route
        self._routes.append(route)
        self._cache.clear()
        return route

    def routes(self):
        return list(self._routes)

    def by_name(self, name):
        try:
            return self._names[name]
        except KeyError:
            raise RouterError("no route named %r" % (name,))

    def _candidates(self, segments):
        """Every route whose pattern matches the path, in the order they
        should be tried."""
        found = []
        for r in self._routes:
            params = r.match(segments)
            if params is not None:
                found.append((r, params))
        found.sort(key=lambda rp: rp[0].specificity)    # stable: first added wins ties
        return found

    def allowed(self, path):
        """The methods some route accepts for this path, sorted; HEAD is
        implied by GET."""
        methods = {r.method for r, _ in self._candidates(paths.split(path))}
        if "GET" in methods:
            methods.add("HEAD")
        return sorted(methods)

    def resolve(self, method, path):
        return self.match(method, path)[0]

    def match(self, method, path):
        """(route, params) for the request; params is a fresh dict."""
        method = method.upper()
        key = (method, paths.normalize(path))
        hit = self._cache.get(key)
        if hit is not None:
            return hit[0], dict(hit[1])
        cands = self._candidates(paths.split(path))
        if not cands:
            raise NotFound(path)
        found = None
        for r, params in cands:
            if r.method == method:
                found = (r, params)
                break
        if found is None and method == "HEAD":
            for r, params in cands:
                if r.method == "GET":
                    found = (r, params)
                    break
        if found is None:
            raise MethodNotAllowed(self.allowed(path))
        self._cache[key] = found
        return found[0], dict(found[1])
