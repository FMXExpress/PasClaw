"""Discount types.

A discount has a ``scope``. Line discounts ("line") reduce each line's
running amount and are applied first, in the order the invoice lists
them; invoice discounts ("invoice") then reduce the running total, again
in order. See README.md, "Discounts".

Each type registers a parser in REGISTRY under its ``type`` name and can
write itself back with to_dict(), in the same shape the parser reads.
"""
from . import money
from .errors import InvoiceError


class Discount:
    type = None
    scope = "line"

    def line_reduction(self, line, amount):
        """How much to take off one line whose running amount is ``amount``."""
        return 0

    def invoice_reduction(self, amount):
        """How much to take off the running invoice total ``amount``."""
        return 0

    def to_dict(self, code):
        raise NotImplementedError


class PercentOff(Discount):
    """``{"type": "percent", "percent": "10"}``: a percentage off every line."""
    type = "percent"
    scope = "line"

    def __init__(self, percent):
        self.percent = percent

    @classmethod
    def from_dict(cls, d, code, path):
        _only(d, {"type", "percent"}, path)
        return cls(money.parse_percent(_req(d, "percent", path), path + ".percent"))

    def line_reduction(self, line, amount):
        return money.apply_percent(amount, self.percent)

    def to_dict(self, code):
        return {"type": self.type, "percent": money.format_percent(self.percent)}


class FixedOff(Discount):
    """``{"type": "fixed", "amount": "5.00"}``: an amount off the invoice total."""
    type = "fixed"
    scope = "invoice"

    def __init__(self, amount):
        self.amount = amount

    @classmethod
    def from_dict(cls, d, code, path):
        _only(d, {"type", "amount"}, path)
        return cls(money.parse_amount(_req(d, "amount", path), code, path + ".amount"))

    def invoice_reduction(self, amount):
        return self.amount

    def to_dict(self, code):
        return {"type": self.type, "amount": money.format_amount(self.amount, code)}


class BulkOff(Discount):
    type = "bulk"
    scope = "line"

    def __init__(self, percent, min_qty):
        self.percent = float(percent)
        self.min_qty = min_qty

    @classmethod
    def from_dict(cls, d, code, path):
        return cls(d["percent"], d["min_qty"])

    def line_reduction(self, line, amount):
        if line.quantity >= self.min_qty:
            return int(amount * self.percent / 100)
        return 0


REGISTRY = {
    "percent": PercentOff.from_dict,
    "fixed": FixedOff.from_dict,
    "bulk": BulkOff.from_dict,
}


def parse_discount(d, code, path="discount"):
    if not isinstance(d, dict):
        raise InvoiceError("%s: a discount is an object, got %r" % (path, d))
    kind = d.get("type")
    parser = REGISTRY.get(kind) if isinstance(kind, str) else None
    if parser is None:
        raise InvoiceError("%s.type: unknown discount type %r" % (path, kind))
    return parser(d, code, path)


def _req(d, key, path):
    if key not in d:
        raise InvoiceError("%s.%s: required" % (path, key))
    return d[key]


def _only(d, keys, path):
    extra = sorted(set(d) - keys)
    if extra:
        raise InvoiceError("%s: unexpected field %r" % (path, extra[0]))


def parse_count(value, path):
    """An int >= 1 (bools are not ints here)."""
    if isinstance(value, bool) or not isinstance(value, int) or value < 1:
        raise InvoiceError("%s: must be an int >= 1, got %r" % (path, value))
    return value
