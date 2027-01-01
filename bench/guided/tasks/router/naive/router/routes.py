"""One route: a method, a pattern, a handler and its own middleware."""
import re

from . import paths
from .errors import RouterError

METHODS = {"GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"}


def parse_pattern(pattern):
    """'/users/list' -> ['users', 'list']. Patterns are literal paths."""
    if not isinstance(pattern, str) or not pattern.startswith("/"):
        raise RouterError("a pattern starts with '/': %r" % (pattern,))
    return paths.split(pattern)


def _regex(pattern):
    def repl(m):
        if m.group(2) == "int":
            return r"(?P<%s>\d+)" % m.group(1)
        return r"(?P<%s>[^/]+)" % m.group(1)
    return re.compile("^" + re.sub(r"\{(\w+)(?::(\w+))?\}", repl, paths.normalize(pattern)) + "$")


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
        self.regex = _regex(pattern) if "{" in pattern else None

    def matches(self, segments):
        if self.regex is None:
            return self.segments == segments
        return self.regex.match("/" + "/".join(segments)) is not None

    def extract(self, path):
        if self.regex is None:
            return {}
        m = self.regex.match("/" + "/".join(paths.split(path)))
        params = m.groupdict()
        for k, v in params.items():
            if ("{%s:int}" % k) in self.pattern:
                params[k] = int(v)
        return params

    def __repr__(self):
        return "Route(%s %s)" % (self.method, self.pattern)
