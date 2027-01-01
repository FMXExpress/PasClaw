import unittest
from decimal import Decimal

from invoice import money
from invoice.errors import MoneyError, InvoiceError


class MoneyTests(unittest.TestCase):
    def test_parse_amount(self):
        self.assertEqual(money.parse_amount("12.50", "USD"), 1250)
        self.assertEqual(money.parse_amount("300", "JPY"), 300)
        self.assertEqual(money.parse_amount("1.234", "KWD"), 1234)

    def test_parse_amount_rejects(self):
        for bad, code in [("1.234", "USD"), ("1.5", "JPY"), ("-1", "USD"), ("x", "USD"), (1.5, "USD")]:
            with self.assertRaises(MoneyError):
                money.parse_amount(bad, code)

    def test_format(self):
        self.assertEqual(money.format_amount(1250, "USD"), "12.50")
        self.assertEqual(money.format_amount(-5, "USD"), "-0.05")
        self.assertEqual(money.format_amount(300, "JPY"), "300")
        self.assertEqual(money.format_money(-5, "USD"), "-$0.05")

    def test_round_half_even(self):
        self.assertEqual(money.round_minor(Decimal("2.5")), 2)
        self.assertEqual(money.round_minor(Decimal("3.5")), 4)
        self.assertEqual(money.round_minor(Decimal("-2.5")), -2)

    def test_percent(self):
        self.assertEqual(money.parse_percent("12.5"), Decimal("12.5"))
        self.assertEqual(money.apply_percent(1000, Decimal("12.5")), 125)
        self.assertEqual(money.apply_percent(250, Decimal("5")), 12)   # 12.5 -> 12
        for bad in ["101", "-1", 12.5, True, None, "abc"]:
            with self.assertRaises(InvoiceError):
                money.parse_percent(bad)

    def test_format_percent(self):
        self.assertEqual(money.format_percent(Decimal("12.50")), "12.5")
        self.assertEqual(money.format_percent(Decimal("15.0")), "15")


if __name__ == "__main__":
    unittest.main()
