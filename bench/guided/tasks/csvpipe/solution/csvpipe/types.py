"""Column types: parse, check and export, one section per type.

Every type has three functions:

    parse_<type>(text, col)   -> value    the cell text (already stripped,
                                          never empty) to a Python value
    check_<type>(value, col)  -> None     the column's constraints (min,
                                          max, max_len, ...) on a parsed value
    export_<type>(value, col) -> str      a value back to cell text, in the
                                          canonical form parse_<type> reads

and is registered in PARSERS, CHECKERS and EXPORTERS at the bottom of this
module. Parsers and checkers raise Invalid with a short message; the
pipeline adds the line and column. Empty cells never reach these
functions: the pipeline turns them into None (or a "required" error).

The conventions every type follows are in README.md ("Types").
"""
import math
import re
from datetime import date, datetime, timezone
from decimal import Decimal, InvalidOperation, ROUND_HALF_EVEN

from .errors import Invalid


# ---------------------------------------------------------------------------
# shared helpers
# ---------------------------------------------------------------------------

_INT_RE = re.compile(r"^[+-]?[0-9]+$")
_DECIMAL_RE = re.compile(r"^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)$")


def _decimal_text(text):
    """A plain decimal number: digits, one optional point, an optional
    sign. No exponent, no thousands separators, no NaN or infinity.
    Returns a Decimal or None."""
    if not _DECIMAL_RE.match(text):
        return None
    try:
        return Decimal(text)
    except InvalidOperation:
        return None


def _bound(col, key, conv):
    """The column's min or max option converted with conv, or None."""
    if key not in col.options:
        return None
    return conv(col.options[key])


def _check_range(value, col, conv, show=str):
    """min and max are inclusive."""
    lo = _bound(col, "min", conv)
    hi = _bound(col, "max", conv)
    if lo is not None and value < lo:
        raise Invalid("%s is below the minimum %s" % (show(value), show(lo)))
    if hi is not None and value > hi:
        raise Invalid("%s is above the maximum %s" % (show(value), show(hi)))


def _to_decimal(v):
    """A schema bound (int, float or str) as a Decimal."""
    return Decimal(str(v))


def _quantize(d, places):
    """Round half to even to the given number of places."""
    q = Decimal(1).scaleb(-places)
    return d.quantize(q, rounding=ROUND_HALF_EVEN)


def _no_negative_zero(text):
    """'-0', '-0.00' -> '0', '0.00'."""
    if text.startswith("-") and set(text[1:]) <= set("0."):
        return text[1:]
    return text


# ---------------------------------------------------------------------------
# string
# ---------------------------------------------------------------------------

def parse_string(text, col):
    """Any text. The pipeline has already stripped surrounding spaces."""
    return text


def check_string(value, col):
    """max_len counts characters; pattern must match the whole value."""
    max_len = col.options.get("max_len")
    if max_len is not None and len(value) > max_len:
        raise Invalid("longer than %d characters" % max_len)
    pattern = col.options.get("pattern")
    if pattern is not None and not re.fullmatch(pattern, value):
        raise Invalid("does not match %s" % pattern)


def export_string(value, col):
    """As is."""
    return str(value)


# ---------------------------------------------------------------------------
# int
# ---------------------------------------------------------------------------

def parse_int(text, col):
    """Optional sign and ASCII digits. No underscores, no spaces, no
    decimal point (even '3.0' is not an int)."""
    if not _INT_RE.match(text):
        raise Invalid("not an integer: %r" % text)
    return int(text)


def check_int(value, col):
    """min and max, inclusive; bounds given as strings are read as
    decimals, so a bound of "2.5" works as you would expect."""
    _check_range(value, col, _to_decimal)


def export_int(value, col):
    """Plain digits with an optional minus sign."""
    return str(value)


# ---------------------------------------------------------------------------
# float
# ---------------------------------------------------------------------------

def parse_float(text, col):
    """A decimal number, or one with an exponent ('1.5e3'). NaN and the
    infinities are refused."""
    try:
        v = float(text)
    except ValueError:
        raise Invalid("not a number: %r" % text)
    if math.isnan(v) or math.isinf(v):
        raise Invalid("not a finite number: %r" % text)
    if "_" in text:
        raise Invalid("not a number: %r" % text)
    return v


def check_float(value, col):
    """min and max, inclusive."""
    _check_range(value, col, float)


def export_float(value, col):
    """With places: fixed notation rounded half to even, from the float's
    shortest repr (so 2.675 with places 2 is '2.68', as written). Without:
    Python's shortest repr ('0.1', '1e-07')."""
    places = col.options.get("places")
    if places is not None:
        text = format(_quantize(Decimal(repr(value)), places), "f")
        return _no_negative_zero(text)
    return repr(value)


# ---------------------------------------------------------------------------
# decimal
# ---------------------------------------------------------------------------

def parse_decimal(text, col):
    """A plain decimal number (see _decimal_text). The value keeps the
    digits as written: '1.50' stays Decimal('1.50')."""
    d = _decimal_text(text)
    if d is None:
        raise Invalid("not a decimal: %r" % text)
    return d


def check_decimal(value, col):
    """min and max, inclusive."""
    _check_range(value, col, _to_decimal)


def export_decimal(value, col):
    """With places: fixed notation rounded half to even. Without: the
    digits as they were read. Plain notation either way, never an
    exponent."""
    places = col.options.get("places")
    if places is not None:
        text = format(_quantize(value, places), "f")
        return _no_negative_zero(text)
    return _no_negative_zero(format(value, "f"))


# ---------------------------------------------------------------------------
# percent
# ---------------------------------------------------------------------------

def parse_percent(text, col):
    """A plain decimal number followed by '%' ('12.5%', '12.5 %'). The
    value is the number as a Decimal: '12.5%' -> Decimal('12.5')."""
    if not text.endswith("%"):
        raise Invalid("not a percentage: %r" % text)
    d = _decimal_text(text[:-1].strip())
    if d is None:
        raise Invalid("not a percentage: %r" % text)
    return d


def check_percent(value, col):
    """min and max, in percent, inclusive."""
    _check_range(value, col, _to_decimal)


def export_percent(value, col):
    """As a decimal (places, plain notation), then '%'."""
    return export_decimal(value, col) + "%"


# ---------------------------------------------------------------------------
# bool
# ---------------------------------------------------------------------------

DEFAULT_TRUE = ["true", "yes", "y", "1"]
DEFAULT_FALSE = ["false", "no", "n", "0"]


def _bool_words(col):
    t = [w.lower() for w in col.options.get("true", DEFAULT_TRUE)]
    f = [w.lower() for w in col.options.get("false", DEFAULT_FALSE)]
    return t, f


def parse_bool(text, col):
    """One of the column's true or false words, case-insensitive."""
    t, f = _bool_words(col)
    low = text.lower()
    if low in t:
        return True
    if low in f:
        return False
    raise Invalid("not a boolean: %r" % text)


def check_bool(value, col):
    """No constraints."""
    return None


def export_bool(value, col):
    """The first true or false word of the column."""
    t, f = _bool_words(col)
    return t[0] if value else f[0]


# ---------------------------------------------------------------------------
# date
# ---------------------------------------------------------------------------

DEFAULT_DATE_FORMAT = "%Y-%m-%d"


def _date_format(col):
    return col.options.get("format", DEFAULT_DATE_FORMAT)


def _read_date(text, fmt):
    try:
        return datetime.strptime(text, fmt).date()
    except ValueError:
        return None


def parse_date(text, col):
    """In the column's format (default ISO, 2024-03-09)."""
    d = _read_date(text, _date_format(col))
    if d is None:
        raise Invalid("not a date in %s: %r" % (_date_format(col), text))
    return d


def check_date(value, col):
    """min and max, inclusive, written in the column's format."""
    fmt = _date_format(col)
    _check_range(value, col, lambda s: _read_date(s, fmt), show=lambda d: d.strftime(fmt))


def export_date(value, col):
    """In the column's format."""
    return value.strftime(_date_format(col))


# ---------------------------------------------------------------------------
# datetime
# ---------------------------------------------------------------------------

def _read_datetime(text):
    """ISO 8601 with a time zone; 'Z' means UTC. The value is aware and
    converted to UTC."""
    t = text[:-1] + "+00:00" if text.endswith("Z") else text
    try:
        dt = datetime.fromisoformat(t)
    except ValueError:
        return None
    if dt.tzinfo is None:
        return None
    return dt.astimezone(timezone.utc)


def parse_datetime(text, col):
    """ISO 8601 with a zone offset or Z."""
    dt = _read_datetime(text)
    if dt is None:
        raise Invalid("not an ISO datetime with a zone: %r" % text)
    return dt


def check_datetime(value, col):
    """min and max, inclusive, ISO with a zone."""
    _check_range(value, col, _read_datetime, show=lambda d: export_datetime(d, col))


def export_datetime(value, col):
    """UTC, seconds precision unless there are microseconds, with Z."""
    v = value.astimezone(timezone.utc)
    spec = "microseconds" if v.microsecond else "seconds"
    return v.replace(tzinfo=None).isoformat(timespec=spec) + "Z"


# ---------------------------------------------------------------------------
# enum
# ---------------------------------------------------------------------------

def _enum_values(col):
    return col.options.get("values", [])


def parse_enum(text, col):
    """One of the column's values. With case_sensitive false, matching
    ignores case and the value is the spelling the schema uses."""
    values = _enum_values(col)
    if col.options.get("case_sensitive", True):
        if text in values:
            return text
    else:
        for v in values:
            if v.lower() == text.lower():
                return v
    raise Invalid("not one of %s: %r" % (", ".join(values), text))


def check_enum(value, col):
    """parse_enum has already checked membership."""
    return None


def export_enum(value, col):
    """The schema's spelling."""
    return str(value)


# ---------------------------------------------------------------------------
# email
# ---------------------------------------------------------------------------

_EMAIL_RE = re.compile(r"^[^@\s]+@[^@\s]+\.[^@\s]+$")


def parse_email(text, col):
    """local@domain.tld; the domain is lower-cased, the local part kept."""
    if not _EMAIL_RE.match(text):
        raise Invalid("not an email address: %r" % text)
    local, _, domain = text.rpartition("@")
    return local + "@" + domain.lower()


def check_email(value, col):
    """No constraints."""
    return None


def export_email(value, col):
    """As parsed."""
    return value


# ---------------------------------------------------------------------------
# list
# ---------------------------------------------------------------------------

DEFAULT_SEP = ";"


def _sep(col):
    return col.options.get("sep", DEFAULT_SEP)


def parse_list(text, col):
    """Items separated by the column's sep (default ';'); each item is
    stripped and empty items are dropped."""
    items = [x.strip() for x in text.split(_sep(col))]
    return [x for x in items if x]


def check_list(value, col):
    """max_items."""
    n = col.options.get("max_items")
    if n is not None and len(value) > n:
        raise Invalid("more than %d items" % n)


def export_list(value, col):
    """Items joined with the sep."""
    return _sep(col).join(value)


# ---------------------------------------------------------------------------
# time
# ---------------------------------------------------------------------------

_TIME_RE = re.compile(r"^([01][0-9]|2[0-3]):([0-5][0-9])(?::([0-5][0-9]))?$")


def _read_time(text):
    """'HH:MM' or 'HH:MM:SS', 24-hour, as seconds since midnight."""
    m = _TIME_RE.match(text)
    if not m:
        return None
    h, mi, se = int(m.group(1)), int(m.group(2)), int(m.group(3) or 0)
    return h * 3600 + mi * 60 + se


def parse_time(text, col):
    """A time of day, 24-hour clock: 09:30 or 09:30:15. The value is the
    number of seconds since midnight (an int)."""
    v = _read_time(text)
    if v is None:
        raise Invalid("not a time (HH:MM or HH:MM:SS): %r" % text)
    return v


def check_time(value, col):
    """min and max, inclusive, written as times."""
    _check_range(value, col, _read_time, show=lambda v: export_time(v, col))


def export_time(value, col):
    """HH:MM, or HH:MM:SS when the seconds are not zero."""
    h, rest = divmod(value, 3600)
    m, sec = divmod(rest, 60)
    if sec:
        return "%02d:%02d:%02d" % (h, m, sec)
    return "%02d:%02d" % (h, m)


# ---------------------------------------------------------------------------
# uuid
# ---------------------------------------------------------------------------

_UUID_RE = re.compile(r"^[0-9a-fA-F]{8}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{12}$")


def parse_uuid(text, col):
    """32 hex digits, with or without the four hyphens, any case. The
    value is the canonical lower-case hyphenated form."""
    if not _UUID_RE.match(text):
        raise Invalid("not a UUID: %r" % text)
    h = text.replace("-", "").lower()
    return "%s-%s-%s-%s-%s" % (h[:8], h[8:12], h[12:16], h[16:20], h[20:])


def check_uuid(value, col):
    """No constraints."""
    return None


def export_uuid(value, col):
    """Canonical form."""
    return value


# ---------------------------------------------------------------------------
# url
# ---------------------------------------------------------------------------

_URL_RE = re.compile(r"^(https?)://([^/\s:?#]+)(:[0-9]{1,5})?([/?#]\S*)?$", re.I)


def parse_url(text, col):
    """An http or https URL with a host. The scheme and host are
    lower-cased; the rest is kept as written."""
    m = _URL_RE.match(text)
    if not m:
        raise Invalid("not an http(s) URL: %r" % text)
    scheme, host, port, rest = m.group(1).lower(), m.group(2).lower(), m.group(3) or "", m.group(4) or ""
    return "%s://%s%s%s" % (scheme, host, port, rest)


def check_url(value, col):
    """hosts: when set, the host must be one of them."""
    hosts = col.options.get("hosts")
    if hosts is None:
        return None
    host = value.split("://", 1)[1]
    host = re.split(r"[:/?#]", host, 1)[0]
    if host not in [h.lower() for h in hosts]:
        raise Invalid("host %s is not allowed" % host)


def export_url(value, col):
    """As parsed."""
    return value


# ---------------------------------------------------------------------------
# phone
# ---------------------------------------------------------------------------

_PHONE_JUNK = re.compile(r"[\s().-]")


def parse_phone(text, col):
    """A phone number: an optional leading +, then 7 to 15 digits; spaces,
    dots, dashes and parentheses between them are ignored. The value is
    '+' and the digits when the text started with '+', else the digits."""
    plus = text.startswith("+")
    digits = _PHONE_JUNK.sub("", text[1:] if plus else text)
    if not digits.isascii() or not digits.isdigit() or not 7 <= len(digits) <= 15:
        raise Invalid("not a phone number: %r" % text)
    return ("+" if plus else "") + digits


def check_phone(value, col):
    """international: when true, the number must start with '+'."""
    if col.options.get("international") and not value.startswith("+"):
        raise Invalid("not an international number: %s" % value)


def export_phone(value, col):
    """As parsed: '+' and digits, or digits."""
    return value


# ---------------------------------------------------------------------------
# year
# ---------------------------------------------------------------------------

def parse_year(text, col):
    """Four ASCII digits, 1000 to 9999. The value is an int."""
    if not (len(text) == 4 and text.isascii() and text.isdigit()) or text[0] == "0":
        raise Invalid("not a year: %r" % text)
    return int(text)


def check_year(value, col):
    """min and max, inclusive."""
    _check_range(value, col, int)


def export_year(value, col):
    """Four digits."""
    return "%04d" % value


# ---------------------------------------------------------------------------
# registry
# ---------------------------------------------------------------------------

PARSERS = {
    "string": parse_string,
    "int": parse_int,
    "float": parse_float,
    "decimal": parse_decimal,
    "percent": parse_percent,
    "bool": parse_bool,
    "date": parse_date,
    "datetime": parse_datetime,
    "enum": parse_enum,
    "email": parse_email,
    "list": parse_list,
    "time": parse_time,
    "uuid": parse_uuid,
    "url": parse_url,
    "phone": parse_phone,
    "year": parse_year,
}

CHECKERS = {
    "string": check_string,
    "int": check_int,
    "float": check_float,
    "decimal": check_decimal,
    "percent": check_percent,
    "bool": check_bool,
    "date": check_date,
    "datetime": check_datetime,
    "enum": check_enum,
    "email": check_email,
    "list": check_list,
    "time": check_time,
    "uuid": check_uuid,
    "url": check_url,
    "phone": check_phone,
    "year": check_year,
}

EXPORTERS = {
    "string": export_string,
    "int": export_int,
    "float": export_float,
    "decimal": export_decimal,
    "percent": export_percent,
    "bool": export_bool,
    "date": export_date,
    "datetime": export_datetime,
    "enum": export_enum,
    "email": export_email,
    "list": export_list,
    "time": export_time,
    "uuid": export_uuid,
    "url": export_url,
    "phone": export_phone,
    "year": export_year,
}


def parse(text, col):
    return PARSERS[col.type](text, col)


def check(value, col):
    return CHECKERS[col.type](value, col)


def export(value, col):
    if value is None:
        return ""
    return EXPORTERS[col.type](value, col)
