import unittest
from decimal import Decimal

from invoice import load_invoice, compute, render_text


def inv(lines, discounts=(), tax="0", code="USD"):
    return load_invoice({"number": "T", "currency": code, "tax_rate": tax,
                         "lines": [{"description": d, "quantity": q, "unit_price": p} for d, q, p in lines],
                         "discounts": list(discounts)})


class TotalsTests(unittest.TestCase):
    def test_no_discount(self):
        t = compute(inv([("a", 2, "1.50"), ("b", 1, "3.00")]))
        self.assertEqual((t.gross, t.net, t.total), (600, 600, 600))

    def test_percent_per_line(self):
        t = compute(inv([("a", 1, "2.50"), ("b", 1, "2.50")], [{"type": "percent", "percent": "5"}]))
        self.assertEqual([lt.discount for lt in t.lines], [12, 12])
        self.assertEqual(t.net, 476)

    def test_fixed_after_percent(self):
        t = compute(inv([("a", 1, "10.00")], [{"type": "fixed", "amount": "1.00"},
                                              {"type": "percent", "percent": "50"}]))
        self.assertEqual(t.net, 400)
        self.assertEqual([a for _, a in t.discounts], [100, 500])

    def test_clamped(self):
        t = compute(inv([("a", 1, "1.00")], [{"type": "fixed", "amount": "5.00"}]))
        self.assertEqual(t.net, 0)
        self.assertEqual(t.discount_total, 100)

    def test_tax_after_discounts(self):
        t = compute(inv([("a", 1, "10.00")], [{"type": "percent", "percent": "10"}], tax="20"))
        self.assertEqual((t.net, t.tax, t.total), (900, 180, 1080))


class RenderTests(unittest.TestCase):
    def test_render(self):
        inv = load_invoice({"number": "7", "currency": "USD", "tax_rate": "20",
                            "lines": [{"description": "Widget", "quantity": 2, "unit_price": "5.00"}],
                            "discounts": [{"type": "percent", "percent": "12.5"},
                                          {"type": "fixed", "amount": "1.00"}]})
        text = render_text(inv)
        self.assertIn("Invoice 7", text)
        self.assertIn("Widget x2 @ $5.00", text)
        self.assertIn("12.5% off", text)
        self.assertIn("-$1.25", text)
        self.assertIn("$1.00 off", text)
        self.assertIn("Tax 20%", text)
        self.assertTrue(text.rstrip().endswith("$9.30"), text)

    def test_jpy(self):
        inv = load_invoice({"number": "8", "currency": "JPY",
                            "lines": [{"description": "Tea", "quantity": 3, "unit_price": "450"}]})
        self.assertIn("\u00a51350", render_text(inv))



if __name__ == "__main__":
    unittest.main()
