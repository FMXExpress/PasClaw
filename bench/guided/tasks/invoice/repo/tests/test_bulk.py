import unittest

from invoice import load_invoice, compute


class BulkTests(unittest.TestCase):
    def test_bulk_discount(self):
        inv = load_invoice({"number": "B1", "currency": "USD",
                            "lines": [{"description": "Bolt", "quantity": 20, "unit_price": "1.00"},
                                      {"description": "Drill", "quantity": 1, "unit_price": "50.00"}],
                            "discounts": [{"type": "bulk", "percent": "10", "min_qty": 10}]})
        t = compute(inv)
        self.assertEqual([lt.discount for lt in t.lines], [200, 0])
        self.assertEqual(t.total, 6800)


if __name__ == "__main__":
    unittest.main()
