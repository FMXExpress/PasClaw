"""Invoices to and from plain dicts / JSON.

    {"number": "2024-001", "currency": "USD", "tax_rate": "20",
     "lines": [{"description": "Widget", "quantity": 3, "unit_price": "4.50"}],
     "discounts": [{"type": "percent", "percent": "10"}],
     "notes": "Thanks!"}

load_invoice() raises InvoiceError for anything invalid, with the field's
path first in the message. dump_invoice() writes the same shape back, so
dump_invoice(load_invoice(d)) == d for a normalized d.
"""
import json

from . import money
from .discounts import parse_discount, parse_count
from .errors import InvoiceError
from .models import Invoice, Line

_TOP = {"number", "currency", "lines", "discounts", "tax_rate", "notes"}
_LINE = {"description", "quantity", "unit_price"}


def _str(d, key, path, default=None):
    if key not in d:
        if default is not None:
            return default
        raise InvoiceError("%s: required" % path)
    v = d[key]
    if not isinstance(v, str):
        raise InvoiceError("%s: must be a string, got %r" % (path, v))
    return v


def load_line(d, code, path):
    if not isinstance(d, dict):
        raise InvoiceError("%s: a line is an object, got %r" % (path, d))
    extra = sorted(set(d) - _LINE)
    if extra:
        raise InvoiceError("%s: unexpected field %r" % (path, extra[0]))
    desc = _str(d, "description", path + ".description")
    if "quantity" not in d:
        raise InvoiceError("%s.quantity: required" % path)
    qty = parse_count(d["quantity"], path + ".quantity")
    if "unit_price" not in d:
        raise InvoiceError("%s.unit_price: required" % path)
    price = money.parse_amount(d["unit_price"], code, path + ".unit_price")
    return Line(desc, qty, price)


def load_invoice(d):
    if not isinstance(d, dict):
        raise InvoiceError("invoice: must be an object")
    extra = sorted(set(d) - _TOP)
    if extra:
        raise InvoiceError("invoice: unexpected field %r" % extra[0])
    number = _str(d, "number", "number")
    code = money.check_currency(_str(d, "currency", "currency"))
    lines = d.get("lines", [])
    if not isinstance(lines, list):
        raise InvoiceError("lines: must be a list")
    discounts = d.get("discounts", [])
    if not isinstance(discounts, list):
        raise InvoiceError("discounts: must be a list")
    tax = money.parse_percent(d.get("tax_rate", "0"), "tax_rate")
    return Invoice(
        number=number, currency=code,
        lines=[load_line(x, code, "lines[%d]" % i) for i, x in enumerate(lines)],
        discounts=[parse_discount(x, code, "discounts[%d]" % i) for i, x in enumerate(discounts)],
        tax_rate=tax, notes=_str(d, "notes", "notes", ""))


def dump_invoice(inv):
    code = inv.currency
    out = {
        "number": inv.number,
        "currency": code,
        "lines": [{"description": ln.description, "quantity": ln.quantity,
                   "unit_price": money.format_amount(ln.unit_price, code)} for ln in inv.lines],
        "discounts": [d.to_dict(code) for d in inv.discounts],
        "tax_rate": money.format_percent(inv.tax_rate),
    }
    if inv.notes:
        out["notes"] = inv.notes
    return out


def loads(text):
    try:
        data = json.loads(text)
    except ValueError as e:
        raise InvoiceError("invoice: not JSON: %s" % e)
    return load_invoice(data)


def dumps(inv):
    return json.dumps(dump_invoice(inv), indent=2, ensure_ascii=False) + "\n"
