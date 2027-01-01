import unittest
from datetime import date
from decimal import Decimal

from csvpipe import types
from csvpipe.errors import Invalid
from csvpipe.schema import Column


def col(t, **opts):
    return Column("c", t, False, opts)


class TypeTests(unittest.TestCase):
    def test_int(self):
        self.assertEqual(types.parse("-12", col("int")), -12)
        for bad in ["1.0", "1_000", "x", "+"]:
            with self.assertRaises(Invalid):
                types.parse(bad, col("int"))
        with self.assertRaises(Invalid):
            types.check(0, col("int", min=1))
        types.check(1, col("int", min=1, max=1))

    def test_float(self):
        self.assertEqual(types.parse("1.5e3", col("float")), 1500.0)
        for bad in ["nan", "inf", "1_0"]:
            with self.assertRaises(Invalid):
                types.parse(bad, col("float"))
        self.assertEqual(types.export(1e-07, col("float")), "1e-07")
        self.assertEqual(types.export(2.5, col("float", places=0)), "2")
        self.assertEqual(types.export(-0.001, col("float", places=2)), "0.00")

    def test_decimal(self):
        self.assertEqual(types.parse("1.50", col("decimal")), Decimal("1.50"))
        for bad in ["1e3", "1,000", "NaN", "."]:
            with self.assertRaises(Invalid):
                types.parse(bad, col("decimal"))
        self.assertEqual(types.export(Decimal("1.50"), col("decimal")), "1.50")
        self.assertEqual(types.export(Decimal("2.345"), col("decimal", places=2)), "2.34")
        self.assertEqual(types.export(Decimal("2.355"), col("decimal", places=2)), "2.36")
        with self.assertRaises(Invalid):
            types.check(Decimal("10.01"), col("decimal", max="10"))

    def test_bool_enum(self):
        self.assertIs(types.parse("YES", col("bool")), True)
        self.assertEqual(types.export(False, col("bool", false=["nope"])), "nope")
        c = col("enum", values=["New", "Done"], case_sensitive=False)
        self.assertEqual(types.parse("new", c), "New")
        with self.assertRaises(Invalid):
            types.parse("new", col("enum", values=["New"]))

    def test_dates(self):
        c = col("date", format="%d/%m/%Y", min="01/01/2024")
        self.assertEqual(types.parse("09/03/2024", c), date(2024, 3, 9))
        self.assertEqual(types.export(date(2024, 3, 9), c), "09/03/2024")
        with self.assertRaises(Invalid):
            types.check(date(2023, 12, 31), c)
        dt = types.parse("2024-03-09T10:00:00+02:00", col("datetime"))
        self.assertEqual(types.export(dt, col("datetime")), "2024-03-09T08:00:00Z")

    def test_others(self):
        self.assertEqual(types.parse("Ann@Example.COM", col("email")), "Ann@example.com")
        self.assertEqual(types.parse(" a ; ;b", col("list")), ["a", "b"])
        self.assertEqual(types.export(["a", "b"], col("list", sep="|")), "a|b")
        self.assertEqual(types.export(32700, col("time")), "09:05")
        self.assertEqual(types.parse("09:05:30", col("time")), 32730)
        self.assertEqual(types.parse("0123456789ABCDEF0123456789abcdef", col("uuid")),
                         "01234567-89ab-cdef-0123-456789abcdef")
        self.assertEqual(types.parse("HTTPS://Example.com/A?b", col("url")), "https://example.com/A?b")
        self.assertEqual(types.parse("+1 (555) 010-9999", col("phone")), "+15550109999")
        self.assertEqual(types.parse("1999", col("year")), 1999)
        with self.assertRaises(Invalid):
            types.parse("0999", col("year"))


if __name__ == "__main__":
    unittest.main()
