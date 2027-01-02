import json
import unittest

from invoice import load_invoice, dump_invoice, loads, dumps, InvoiceError

BASIC = {"number": "2024-001", "currency": "USD", "tax_rate": "20",
         "lines": [{"description": "Widget", "quantity": 3, "unit_price": "4.50"}],
         "discounts": [{"type": "percent", "percent": "10"}, {"type": "fixed", "amount": "2.00"}],
         "notes": "Thanks!"}


class LoaderTests(unittest.TestCase):
    def test_round_trip(self):
        self.assertEqual(dump_invoice(load_invoice(BASIC)), BASIC)
        self.assertEqual(json.loads(dumps(loads(json.dumps(BASIC)))), BASIC)

    def test_errors_name_the_field(self):
        cases = [
            ({"lines": [{"description": "x", "quantity": 0, "unit_price": "1.00"}]}, "lines[0].quantity"),
            ({"lines": [{"description": "x", "quantity": True, "unit_price": "1.00"}]}, "lines[0].quantity"),
            ({"lines": [{"description": "x", "quantity": 1}]}, "lines[0].unit_price"),
            ({"discounts": [{"type": "percent", "percent": "120"}]}, "discounts[0].percent"),
            ({"discounts": [{"type": "percent"}]}, "discounts[0].percent"),
            ({"discounts": [{"type": "nope"}]}, "discounts[0].type"),
            ({"discounts": [{"type": "fixed", "amount": "1.00", "x": 1}]}, "discounts[0]"),
        ]
        for patch, prefix in cases:
            d = dict(BASIC, **patch)
            with self.assertRaises(InvoiceError) as cm:
                load_invoice(d)
            self.assertTrue(str(cm.exception).startswith(prefix), (prefix, str(cm.exception)))

    def test_unknown_currency(self):
        with self.assertRaises(InvoiceError):
            load_invoice(dict(BASIC, currency="XXX"))


if __name__ == "__main__":
    unittest.main()
