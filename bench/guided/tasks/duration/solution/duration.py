import re

_PART = re.compile(r"\s*(\d+(?:\.\d+)?)([dhms])", re.I)
_UNIT = {"d": 86400, "h": 3600, "m": 60, "s": 1}


def parse_duration(s):
    if not isinstance(s, str):
        raise TypeError("s must be a str")
    text = s.strip()
    if not text:
        raise ValueError("empty duration")
    if re.fullmatch(r"\d+(?:\.\d+)?", text):
        return round(float(text))
    pos, total, seen = 0, 0.0, set()
    while pos < len(text):
        m = _PART.match(text, pos)
        if not m:
            raise ValueError("bad duration: %r" % s)
        unit = m.group(2).lower()
        if unit in seen:
            raise ValueError("unit given twice: %r" % unit)
        seen.add(unit)
        total += float(m.group(1)) * _UNIT[unit]
        pos = m.end()
    return round(total)
