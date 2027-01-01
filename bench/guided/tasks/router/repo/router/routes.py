"""One route: a method, a pattern, a handler and its own middleware."""
from . import paths
from .errors import RouterError

METHODS = {"GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"}


def parse_pattern(pattern):
    """'/users/list' -> ['users', 'list']. Patterns are literal paths."""
    if not isinstance(pattern, str) or not pattern.startswith("/"):
        raise RouterError("a pattern starts with '/': %r" % (pattern,))
    if "{" in pattern or "}" in pattern:
        raise RouterError("path parameters are not supported: %r" % pattern)
    return paths.split(pattern)


class Route:
    def __init__(self, method, pattern, handler, name=None, middleware=()):
        method = method.upper()
        if method not in METHODS:
            raise RouterError("unknown method %r" % method)
        if not callable(handler):
            raise RouterError("handler for %s %s is not callable" % (method, pattern))
        self.method = method
        self.pattern = pattern
        self.segments = parse_pattern(pattern)
        self.handler = handler
        self.name = name
        self.middleware = list(middleware)

    def matches(self, segments):
        return self.segments == segments

    def __repr__(self):
        return "Route(%s %s)" % (self.method, self.pattern)
