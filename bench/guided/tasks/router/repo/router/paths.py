"""Path helpers shared by routing and URL building.

A request path is split on "/" *before* percent-decoding, so an encoded
slash (%2F) stays inside its segment; each segment is then decoded.
"""
from urllib.parse import quote, unquote


def normalize(path):
    """'/a/b/' -> '/a/b'; '' -> '/'; '/' stays '/'. A trailing slash is
    ignored everywhere except the root."""
    if not path.startswith("/"):
        path = "/" + path
    if len(path) > 1 and path.endswith("/"):
        path = path.rstrip("/") or "/"
    return path


def split(path):
    """'/a/b%20c' -> ['a', 'b c']; '/' -> []."""
    path = normalize(path)
    if path == "/":
        return []
    return [unquote(s) for s in path[1:].split("/")]


def join(segments):
    """The inverse of split: each segment is quoted, '/' included."""
    if not segments:
        return "/"
    return "/" + "/".join(quote(s, safe="") for s in segments)
