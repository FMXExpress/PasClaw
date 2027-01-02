"""One route: a method, a pattern, a handler and its own middleware."""
from . import paths
from .errors import RouterError

METHODS = {"GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"}


CONVERTERS = {"str", "int"}


class Param:
    """A ``{name}`` or ``{name:int}`` segment."""

    def __init__(self, name, conv):
        self.name = name
        self.conv = conv

    def convert(self, seg):
        """The value for a decoded segment, or None if it does not match."""
        if seg == "":
            return None
        if self.conv == "int":
            if not (seg.isascii() and seg.isdigit()):
                return None
            return int(seg)
        return seg

    def __eq__(self, other):
        return isinstance(other, Param) and (self.name, self.conv) == (other.name, other.conv)

    def __repr__(self):
        return "{%s:%s}" % (self.name, self.conv)


def parse_pattern(pattern):
    """'/users/{uid:int}' -> ['users', Param('uid', 'int')]."""
    if not isinstance(pattern, str) or not pattern.startswith("/"):
        raise RouterError("a pattern starts with '/': %r" % (pattern,))
    parts, names = [], set()
    for seg in paths.split(pattern):
        if seg.startswith("{") and seg.endswith("}"):
            name, _, conv = seg[1:-1].partition(":")
            conv = conv or "str"
            if not name.isidentifier():
                raise RouterError("bad parameter name %r in %r" % (name, pattern))
            if conv not in CONVERTERS:
                raise RouterError("unknown converter %r in %r" % (conv, pattern))
            if name in names:
                raise RouterError("parameter %r twice in %r" % (name, pattern))
            names.add(name)
            parts.append(Param(name, conv))
        elif "{" in seg or "}" in seg:
            raise RouterError("a parameter is a whole segment: %r" % pattern)
        else:
            parts.append(seg)
    return parts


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
        # literal segments sort before parameters: see README, rule 3
        self.specificity = tuple(0 if isinstance(p, str) else 1 for p in self.segments)
        self.handler = handler
        self.name = name
        self.middleware = list(middleware)

    def match(self, segments):
        """The path parameters if the decoded segments match, else None."""
        if len(segments) != len(self.segments):
            return None
        params = {}
        for part, seg in zip(self.segments, segments):
            if isinstance(part, str):
                if part != seg:
                    return None
            else:
                v = part.convert(seg)
                if v is None:
                    return None
                params[part.name] = v
        return params

    def matches(self, segments):
        return self.match(segments) is not None

    def __repr__(self):
        return "Route(%s %s)" % (self.method, self.pattern)
