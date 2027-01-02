"""Building paths from route names."""
from .errors import RouterError
from . import paths


def url_for(router, name, **params):
    """The path of the route called ``name``. Keyword arguments fill the
    route's path parameters; any argument the route does not take is a
    RouterError."""
    route = router.by_name(name)
    left = dict(params)
    segs = []
    for part in route.segments:
        if isinstance(part, str):
            segs.append(part)
            continue
        if part.name not in left:
            raise RouterError("route %r needs parameter %r" % (name, part.name))
        v = left.pop(part.name)
        if part.conv == "int":
            if isinstance(v, bool) or not isinstance(v, int) or v < 0:
                raise RouterError("parameter %r of %r is a non-negative int, got %r" % (part.name, name, v))
            v = str(v)
        elif isinstance(v, int) and not isinstance(v, bool):
            v = str(v)
        elif not isinstance(v, str) or v == "":
            raise RouterError("parameter %r of %r is a non-empty string, got %r" % (part.name, name, v))
        segs.append(v)
    if left:
        raise RouterError("route %r takes no parameter %r" % (name, sorted(left)[0]))
    return paths.join(segs)
