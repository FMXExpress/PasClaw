import re
import unicodedata


def slugify(text, max_len=None):
    if not isinstance(text, str):
        raise TypeError("text must be a str")
    if max_len is not None and max_len < 1:
        raise ValueError("max_len must be >= 1")
    folded = unicodedata.normalize("NFKD", text).encode("ascii", "ignore").decode("ascii")
    slug = re.sub(r"[^a-z0-9]+", "-", folded.lower()).strip("-")
    if max_len is not None and len(slug) > max_len:
        cut = slug[:max_len + 1]
        if "-" in cut and cut.rfind("-") > 0:
            slug = cut[:cut.rfind("-")]
        else:
            slug = slug[:max_len]
        slug = slug.strip("-")
    return slug
