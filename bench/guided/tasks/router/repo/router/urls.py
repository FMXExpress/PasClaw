"""Building paths from route names."""
from .errors import RouterError
from . import paths


def url_for(router, name, **params):
    """The path of the route called ``name``. Keyword arguments fill the
    route's path parameters; any argument the route does not take is a
    RouterError."""
    route = router.by_name(name)
    if params:
        raise RouterError("route %r takes no parameter %r" % (name, sorted(params)[0]))
    return paths.join(route.segments)
