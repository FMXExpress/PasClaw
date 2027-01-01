"""Totals: line discounts, then invoice discounts, then tax."""
from dataclasses import dataclass, field
from typing import List

from . import money


@dataclass
class LineTotal:
    gross: int
    discount: int
    net: int


@dataclass
class Totals:
    lines: List[LineTotal]
    gross: int                 # sum of line gross amounts
    discounts: list = field(default_factory=list)   # [(discount, amount)], invoice order
    net: int = 0               # after every discount
    tax: int = 0
    total: int = 0

    @property
    def discount_total(self):
        return sum(a for _, a in self.discounts)


def compute(inv):
    nets = [ln.gross for ln in inv.lines]
    taken = {id(d): 0 for d in inv.discounts}
    for d in inv.discounts:
        if d.scope != "line":
            continue
        for i, ln in enumerate(inv.lines):
            r = min(max(d.line_reduction(ln, nets[i]), 0), nets[i])
            nets[i] -= r
            taken[id(d)] += r
    running = sum(nets)
    for d in inv.discounts:
        if d.scope != "invoice":
            continue
        r = min(max(d.invoice_reduction(running), 0), running)
        running -= r
        taken[id(d)] += r
    lines = [LineTotal(ln.gross, ln.gross - n, n) for ln, n in zip(inv.lines, nets)]
    tax = money.apply_percent(running, inv.tax_rate)
    return Totals(lines=lines, gross=sum(ln.gross for ln in inv.lines),
                  discounts=[(d, taken[id(d)]) for d in inv.discounts],
                  net=running, tax=tax, total=running + tax)
