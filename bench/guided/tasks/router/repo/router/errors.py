class RouterError(Exception):
    """A bad route definition, or a URL that cannot be built."""


class NotFound(Exception):
    """No route matches the path."""


class MethodNotAllowed(Exception):
    """Some route matches the path, but not with this method."""

    def __init__(self, allowed):
        super().__init__("allowed: " + ", ".join(allowed))
        self.allowed = list(allowed)
