"""Plain-text rendering of an invoice."""
from . import money
from .errors import InvoiceError
from .totals import compute

WIDTH = 48


def _describe_percent(d, code):
    return "%s%% off" % money.format_percent(d.percent)


def _describe_fixed(d, code):
    return "%s off" % money.format_money(d.amount, code)


def _describe_bulk(d, code):
    return "Bulk %s%% off (%d+ units)" % (money.format_percent(d.percent), d.min_qty)


_DESCRIBERS = {
    "percent": _describe_percent,
    "fixed": _describe_fixed,
    "bulk": _describe_bulk,
}


def describe(discount, code):
    fn = _DESCRIBERS.get(discount.type)
    if fn is None:
        raise InvoiceError("render: no description for discount type %r" % (discount.type,))
    return fn(discount, code)


def _row(left, right):
    gap = max(1, WIDTH - len(left) - len(right))
    return left + " " * gap + right


def render_text(inv):
    t = compute(inv)
    code = inv.currency
    out = ["Invoice %s" % inv.number, "=" * WIDTH]
    for ln, lt in zip(inv.lines, t.lines):
        left = "%s x%d @ %s" % (ln.description, ln.quantity, money.format_money(ln.unit_price, code))
        out.append(_row(left, money.format_money(lt.gross, code)))
    out.append("-" * WIDTH)
    out.append(_row("Subtotal", money.format_money(t.gross, code)))
    for d, amount in t.discounts:
        out.append(_row(describe(d, code), money.format_money(-amount, code)))
    if inv.tax_rate:
        out.append(_row("Tax %s%%" % money.format_percent(inv.tax_rate), money.format_money(t.tax, code)))
    out.append(_row("Total", money.format_money(t.total, code)))
    if inv.notes:
        out += ["", inv.notes]
    return "\n".join(out) + "\n"
