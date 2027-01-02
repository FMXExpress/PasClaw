import unittest
from decimal import Decimal

from csvpipe import load_schema, run, to_csv


class PercentTests(unittest.TestCase):
    def test_percent_column(self):
        schema = load_schema({"columns": [{"name": "sku", "type": "string"},
                                          {"name": "discount", "type": "percent"}]})
        res = run(schema, "sku,discount\nA1,12.5%\nB2,30%\n")
        self.assertEqual(res.errors, [])
        self.assertEqual([r["discount"] for r in res.rows], [Decimal("12.5"), Decimal("30")])
        self.assertEqual(to_csv(schema, res.rows), "sku,discount\nA1,12.5%\nB2,30%\n")


if __name__ == "__main__":
    unittest.main()
