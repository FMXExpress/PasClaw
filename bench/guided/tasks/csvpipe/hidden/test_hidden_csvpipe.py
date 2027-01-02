import io
import json
import os
import tempfile
import unittest
from decimal import Decimal

from csvpipe import load_schema, run, to_csv, to_json, summarize, SchemaError
from csvpipe import types, cli
from csvpipe.schema import Column


def schema(**opts):
    c = {"name": "p", "type": "percent"}
    c.update(opts)
    return load_schema({"columns": [{"name": "id", "type": "int"}, c]})


def cells(sch, values):
    return run(sch, "id,p\n" + "".join("%d,%s\n" % (i + 1, v) for i, v in enumerate(values)))


class HiddenCsvpipeTests(unittest.TestCase):
    def test_percent_parse_forms(self):
        res = cells(schema(), ["12.5%", " 12.5 % ", "-3%", "0%", ".5%", "007%"])
        self.assertEqual(res.errors, [])
        self.assertEqual([r["p"] for r in res.rows],
                         [Decimal("12.5"), Decimal("12.5"), Decimal("-3"), Decimal("0"), Decimal(".5"), Decimal("7")])

    def test_percent_rejects(self):
        bad = ["12.5", "%", "abc%", "1e3%", "12.5%%", "1,000%", "NaN%", "%12"]
        res = cells(schema(), bad)
        self.assertEqual(res.rows, [])
        self.assertEqual([e.line for e in res.errors], list(range(2, 2 + len(bad))))
        self.assertTrue(all(e.column == "p" for e in res.errors))

    def test_percent_min_max_inclusive(self):
        sch = schema(min=0, max="100")
        res = cells(sch, ["0%", "100%", "100.01%", "-0.5%", "55%"])
        self.assertEqual([r["id"] for r in res.rows], [1, 2, 5])
        self.assertEqual(sorted(e.line for e in res.errors), [4, 5])

    def test_percent_places_rounds_half_even(self):
        sch = schema(places=2)
        res = cells(sch, ["12.345%", "12.355%", "7%", "-0.001%"])
        self.assertEqual(to_csv(sch, res.rows), "id,p\n1,12.34%\n2,12.36%\n3,7.00%\n4,0.00%\n")

    def test_percent_export_keeps_digits_plain(self):
        c = Column("p", "percent", False, {})
        self.assertEqual(types.export(Decimal("12.50"), c), "12.50%")
        self.assertEqual(types.export(Decimal("0.0000001"), c), "0.0000001%")
        self.assertEqual(types.export(Decimal("1E+2"), c), "100%")

    def test_percent_schema_options(self):
        load_schema({"columns": [{"name": "p", "type": "percent", "min": "0", "max": 100, "places": 1}]})
        for opts in [{"values": ["x"]}, {"format": "%"}, {"places": -1}, {"min": "x"}, {"min": 50, "max": 10}]:
            c = {"name": "p", "type": "percent"}
            c.update(opts)
            with self.assertRaises(SchemaError, msg=repr(opts)):
                load_schema({"columns": [c]})

    def test_percent_is_a_number_in_summaries(self):
        sch = schema()
        res = cells(sch, ["10%", "20%", "", "60%"])
        s = summarize(sch, res.rows)["p"]
        self.assertEqual(s, {"count": 3, "nulls": 1, "min": Decimal("10"), "max": Decimal("60"), "mean": 30.0})

    def test_percent_round_trip(self):
        sch = schema()
        res = cells(sch, ["12.5%", "-0.25%", "100%", "0.0000001%"])
        again = run(sch, to_csv(sch, res.rows))
        self.assertEqual(again.errors, [])
        self.assertEqual(again.rows, res.rows)

    def test_percent_json_and_required(self):
        sch = load_schema({"columns": [{"name": "id", "type": "int"},
                                       {"name": "p", "type": "percent", "required": True}]})
        res = run(sch, "id,p\n1,12.5%\n2,\n")
        self.assertEqual(json.loads(to_json(sch, res.rows)), [{"id": 1, "p": "12.5%"}])
        self.assertEqual([(e.line, e.message) for e in res.errors], [(3, "required")])

    def test_decimal_export_is_plain(self):
        c = Column("d", "decimal", False, {})
        self.assertEqual(types.export(Decimal("0.0000001"), c), "0.0000001")
        self.assertEqual(types.export(Decimal("1E+2"), c), "100")
        self.assertEqual(types.export(Decimal("1.50"), c), "1.50")
        self.assertEqual(types.export(Decimal("-0.0"), c), "0.0")
        self.assertEqual(types.export(Decimal("2.345"), Column("d", "decimal", False, {"places": 2})), "2.34")
        sch = load_schema({"columns": [{"name": "d", "type": "decimal"}]})
        res = run(sch, "d\n0.0000001\n")
        self.assertEqual(to_csv(sch, res.rows), "d\n0.0000001\n")
        self.assertEqual(json.loads(to_json(sch, res.rows)), [{"d": "0.0000001"}])

    def test_float_export_unchanged(self):
        c = Column("f", "float", False, {})
        self.assertEqual(types.export(1e-07, c), "1e-07")
        self.assertEqual(types.export(0.1, c), "0.1")
        self.assertEqual(types.export(1e22, c), "1e+22")
        self.assertEqual(types.export(2.675, Column("f", "float", False, {"places": 2})), "2.68")

    def test_other_exports_unchanged(self):
        self.assertEqual(types.export(-5, Column("i", "int", False, {})), "-5")
        self.assertEqual(types.export("a b", Column("s", "string", False, {})), "a b")
        self.assertEqual(types.export("New", Column("e", "enum", False, {"values": ["New"]})), "New")
        self.assertEqual(types.export(1999, Column("y", "year", False, {})), "1999")

    def test_cli_summary(self):
        d = tempfile.mkdtemp()
        sp, dp = os.path.join(d, "s.json"), os.path.join(d, "d.csv")
        with open(sp, "w") as f:
            json.dump({"columns": [{"name": "p", "type": "percent", "max": 50}]}, f)
        with open(dp, "w") as f:
            f.write("p\n10%\n30%\n70%\n")
        out, err = io.StringIO(), io.StringIO()
        self.assertEqual(cli.main([sp, dp, "--summary"], out=out, err=err), 1)
        s = json.loads(out.getvalue())["p"]
        self.assertEqual((s["min"], s["max"], s["mean"]), ("10", "30", 20.0))
        self.assertIn("line 4", err.getvalue())


if __name__ == "__main__":
    unittest.main()
