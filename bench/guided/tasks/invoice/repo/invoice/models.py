from dataclasses import dataclass, field
from decimal import Decimal
from typing import List


@dataclass
class Line:
    description: str
    quantity: int
    unit_price: int          # minor units

    @property
    def gross(self):
        return self.quantity * self.unit_price


@dataclass
class Invoice:
    number: str
    currency: str
    lines: List[Line] = field(default_factory=list)
    discounts: list = field(default_factory=list)     # Discount objects, in order
    tax_rate: Decimal = Decimal(0)                     # percent
    notes: str = ""
