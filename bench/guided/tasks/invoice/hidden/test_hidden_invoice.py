import io
import json
import os
import tempfile
import unittest

from invoice import load_invoice, dump_invoice, loads, dumps, compute, render_text, InvoiceError
from invoice import cli


def doc(lines, discounts, code="USD", tax="0"):
    return {"number": "H", "currency": code, "tax_rate": tax,
            "lines": [{"description": "l%d" % i, "quantity": q, "unit_price": p}
                      for i, (q, p) in enumerate(lines)],
            "discounts": discounts}


def bulk(percent, min_qty):
    return {"type": "bulk", "percent": percent, "min_qty": min_qty}


def totals(lines, discounts, **kw):
    return compute(load_invoice(doc(lines, discounts, **kw)))


class HiddenInvoiceTests(unittest.TestCase):
    def test_rounds_half_even(self):
        # 5% of 250 = 12.5 -> 12; 5% of 350 = 17.5 -> 18
        t = totals([(10, "0.25"), (10, "0.35")], [bulk("5", 10)])
        self.assertEqual([lt.discount for lt in t.lines], [12, 18])

    def test_rounds_per_line_not_on_the_sum(self):
        # per line 17.5 -> 18 twice = 36; on the sum 35
        t = totals([(10, "0.35"), (10, "0.35")], [bulk("5", 10)])
        self.assertEqual(t.discount_total, 36)
        self.assertEqual(t.net, 664)

    def test_threshold_inclusive_other_lines_untouched(self):
        t = totals([(10, "1.00"), (9, "1.00"), (11, "1.00")], [bulk("10", 10)])
        self.assertEqual([lt.discount for lt in t.lines], [100, 0, 110])

    def test_line_discounts_in_order_on_running_amount(self):
        t = totals([(10, "10.00")], [{"type": "percent", "percent": "10"}, bulk("50", 5)])
        self.assertEqual(t.net, 4500)
        self.assertEqual([a for _, a in t.discounts], [1000, 4500])
        t = totals([(10, "10.00")], [bulk("50", 5), {"type": "percent", "percent": "10"}])
        self.assertEqual([a for _, a in t.discounts], [5000, 500])

    def test_never_below_zero(self):
        t = totals([(10, "1.00")], [bulk("100", 1), {"type": "fixed", "amount": "5.00"}])
        self.assertEqual((t.net, t.total), (0, 0))
        self.assertEqual([a for _, a in t.discounts], [1000, 0])

    def test_bad_percent(self):
        for bad in ["101", "-1", 12.5, "abc", None, True]:
            with self.assertRaises(InvoiceError, msg=repr(bad)) as cm:
                load_invoice(doc([(1, "1.00")], [bulk(bad, 2)]))
            self.assertTrue(str(cm.exception).startswith("discounts[0].percent"), str(cm.exception))

    def test_bad_min_qty(self):
        for bad in [0, -1, "10", True, 2.5, None]:
            with self.assertRaises(InvoiceError, msg=repr(bad)) as cm:
                load_invoice(doc([(1, "1.00")], [bulk("10", bad)]))
            self.assertTrue(str(cm.exception).startswith("discounts[0].min_qty"), str(cm.exception))

    def test_missing_and_unknown_fields(self):
        for d, prefix in [({"type": "bulk", "percent": "10"}, "discounts[0].min_qty"),
                          ({"type": "bulk", "min_qty": 3}, "discounts[0].percent"),
                          ({"type": "bulk", "percent": "10", "min_qty": 3, "max_qty": 9}, "discounts[0]")]:
            with self.assertRaises(InvoiceError) as cm:
                load_invoice(doc([(1, "1.00")], [d]))
            self.assertTrue(str(cm.exception).startswith(prefix), str(cm.exception))

    def test_jpy_rounds_to_whole_yen(self):
        # 22.5 -> 22, 23.5 -> 24
        t = totals([(10, "45"), (10, "47")], [bulk("5", 10)], code="JPY")
        self.assertEqual([lt.discount for lt in t.lines], [22, 24])

    def test_tax_after_bulk(self):
        t = totals([(10, "1.00")], [bulk("10", 10)], tax="20")
        self.assertEqual((t.net, t.tax, t.total), (900, 180, 1080))

    def test_render_describes_bulk(self):
        inv = load_invoice(doc([(20, "1.00"), (1, "5.00")], [bulk("15", 10)]))
        text = render_text(inv)
        self.assertIn("Bulk 15% off (10+ units)", text)
        self.assertIn("-$3.00", text)
        self.assertTrue(text.rstrip().endswith("$22.00"), text)

    def test_render_percent_format(self):
        inv = load_invoice(doc([(4, "2.00")], [bulk("12.50", 3)]))
        self.assertIn("Bulk 12.5% off (3+ units)", render_text(inv))

    def test_dump_round_trip(self):
        d = doc([(12, "1.50"), (2, "3.00")],
                [bulk("12.5", 10), {"type": "percent", "percent": "5"}, {"type": "fixed", "amount": "1.00"}])
        self.assertEqual(dump_invoice(load_invoice(d)), d)

    def test_json_round_trip_keeps_totals(self):
        inv = load_invoice(doc([(12, "1.55"), (3, "2.00")], [bulk("7.5", 10)], tax="8"))
        again = loads(dumps(inv))
        a, b = compute(inv), compute(again)
        self.assertEqual((a.net, a.tax, a.total), (b.net, b.tax, b.total))
        self.assertEqual(json.loads(dumps(again)), dump_invoice(inv))

    def test_cli_json(self):
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump(doc([(20, "1.00")], [bulk("10", 10)]), f)
        try:
            out = io.StringIO()
            self.assertEqual(cli.main([f.name, "--json"], out=out), 0)
            self.assertEqual(json.loads(out.getvalue())["discount"], "2.00")
            out = io.StringIO()
            self.assertEqual(cli.main([f.name], out=out), 0)
            self.assertIn("Bulk 10% off (10+ units)", out.getvalue())
        finally:
            os.unlink(f.name)


if __name__ == "__main__":
    unittest.main()
