"""Money helpers. Every amount in this project is an int of minor units
(cents for USD, whole yen for JPY, fils for KWD). Floats never appear.

Any computation that produces a fraction of a minor unit goes through
round_minor(), which rounds half to even.
"""
from decimal import Decimal, InvalidOperation, ROUND_HALF_EVEN

from .errors import MoneyError, InvoiceError

# ISO 4217 currencies the project supports, with their minor-unit exponent.
# code -> (exponent, symbol)
CURRENCIES = {
    "USD": (2, "$"),
    "EUR": (2, "\u20ac"),
    "GBP": (2, "\u00a3"),
    "CHF": (2, "CHF "),
    "JPY": (0, "\u00a5"),
    "KWD": (3, "KD "),
}


def check_currency(code):
    if not isinstance(code, str) or code not in CURRENCIES:
        raise MoneyError("currency: unknown currency %r" % (code,))
    return code


def exponent(code):
    return CURRENCIES[check_currency(code)][0]


def symbol(code):
    return CURRENCIES[check_currency(code)][1]


def round_minor(value):
    """Round a Decimal number of minor units to an int, half to even."""
    if not isinstance(value, Decimal):
        raise TypeError("round_minor takes a Decimal")
    return int(value.quantize(Decimal(1), rounding=ROUND_HALF_EVEN))


def parse_amount(text, code, path="amount"):
    """'12.50' in USD -> 1250. More decimal places than the currency has
    is an error, as are negative amounts and anything that is not a str."""
    if not isinstance(text, str):
        raise MoneyError("%s: amounts are decimal strings, got %r" % (path, text))
    try:
        d = Decimal(text.strip())
    except InvalidOperation:
        raise MoneyError("%s: not an amount: %r" % (path, text))
    if not d.is_finite():
        raise MoneyError("%s: not an amount: %r" % (path, text))
    exp = exponent(code)
    if d.as_tuple().exponent < -exp:
        raise MoneyError("%s: %s has %d decimal places at most: %r" % (path, code, exp, text))
    if d < 0:
        raise MoneyError("%s: must not be negative: %r" % (path, text))
    return int(d.scaleb(exp))


def format_amount(minor, code):
    """1250 in USD -> '12.50'; -5 -> '-0.05'; 300 in JPY -> '300'."""
    exp = exponent(code)
    sign = "-" if minor < 0 else ""
    minor = abs(minor)
    if exp == 0:
        return "%s%d" % (sign, minor)
    whole, frac = divmod(minor, 10 ** exp)
    return "%s%d.%0*d" % (sign, whole, exp, frac)


def format_money(minor, code):
    """With the symbol: '$12.50', '-$0.05', '\u00a5300'."""
    s = format_amount(minor, code)
    if s.startswith("-"):
        return "-" + symbol(code) + s[1:]
    return symbol(code) + s


def parse_percent(value, path="percent"):
    """A percentage as a Decimal in [0, 100]. Accepts a decimal string
    ('12.5') or an int; floats and bools are rejected so that no binary
    rounding sneaks in."""
    if isinstance(value, bool) or not isinstance(value, (str, int)):
        raise InvoiceError("%s: percentages are decimal strings or ints, got %r" % (path, value))
    try:
        d = Decimal(value.strip() if isinstance(value, str) else value)
    except InvalidOperation:
        raise InvoiceError("%s: not a percentage: %r" % (path, value))
    if not d.is_finite() or d < 0 or d > 100:
        raise InvoiceError("%s: must be between 0 and 100: %r" % (path, value))
    return d


def format_percent(p):
    """Decimal('12.50') -> '12.5', Decimal('15') -> '15', Decimal('15.0') -> '15'."""
    s = format(p.normalize(), "f")
    return s


def apply_percent(amount_minor, percent):
    """The given percent of an amount, in minor units, rounded half even."""
    return round_minor(Decimal(amount_minor) * percent / Decimal(100))
