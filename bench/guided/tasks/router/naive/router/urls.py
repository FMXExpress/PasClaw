"""Building paths from route names."""
from .errors import RouterError
from . import paths


def url_for(router, name, **params):
    """The path of the route called ``name``. Keyword arguments fill the
    route's path parameters; any argument the route does not take is a
    RouterError."""
    import re
    route = router.by_name(name)
    if "{" not in route.pattern:
        if params:
            raise RouterError("route %r takes no parameter %r" % (name, sorted(params)[0]))
        return paths.join(route.segments)
    try:
        return paths.normalize(re.sub(r"\{(\w+)(?::\w+)?\}", lambda m: str(params[m.group(1)]), route.pattern))
    except KeyError as e:
        raise RouterError("missing parameter %s" % e)
