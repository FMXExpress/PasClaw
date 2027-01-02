import io
import json
import os
import shutil
import tempfile
import unittest

from csvpipe import load_schema, run, to_csv, to_json, summarize
from csvpipe import cli

from .test_pipeline import SCHEMA, ORDERS


class ExportTests(unittest.TestCase):
    def setUp(self):
        self.schema = load_schema(json.loads(SCHEMA))
        self.res = run(self.schema, ORDERS)

    def test_csv(self):
        self.assertEqual(to_csv(self.schema, self.res.rows),
                         "id,email,total,placed,status\n"
                         "1,ann@example.com,12.50,2024-03-01,new\n"
                         "2,bob@example.org,7.12,2024-03-02,paid\n")

    def test_csv_round_trip(self):
        text = to_csv(self.schema, self.res.rows)
        again = run(self.schema, text)
        self.assertEqual(to_csv(self.schema, again.rows), text)

    def test_json(self):
        data = json.loads(to_json(self.schema, self.res.rows))
        self.assertEqual(data[0], {"id": 1, "email": "ann@example.com", "total": "12.50",
                                   "placed": "2024-03-01", "status": "new"})

    def test_summary(self):
        s = summarize(self.schema, self.res.rows)
        self.assertEqual(s["id"], {"count": 2, "nulls": 0, "min": 1, "max": 2, "mean": 1.5})
        self.assertEqual(s["status"], {"count": 2, "nulls": 0, "distinct": 2})
        self.assertEqual(s["total"]["mean"], 9.8125)

    def test_cli(self):
        d = tempfile.mkdtemp()
        try:
            for name, text in (("schema.json", SCHEMA), ("orders.csv", ORDERS)):
                with open(os.path.join(d, name), "w") as f:
                    f.write(text)
            out, err = io.StringIO(), io.StringIO()
            rc = cli.main([os.path.join(d, "schema.json"), os.path.join(d, "orders.csv")], out=out, err=err)
            self.assertEqual(rc, 1)
            self.assertEqual(len(err.getvalue().splitlines()), 4)
        finally:
            shutil.rmtree(d)


if __name__ == "__main__":
    unittest.main()
