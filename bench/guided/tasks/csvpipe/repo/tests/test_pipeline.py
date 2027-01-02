import json
import unittest
from decimal import Decimal

from csvpipe import load_schema, run, SchemaError

SCHEMA = """{"columns": [
  {"name": "id", "type": "int", "required": true, "min": 1},
  {"name": "email", "type": "email", "required": true},
  {"name": "total", "type": "decimal", "places": 2, "min": 0},
  {"name": "placed", "type": "date"},
  {"name": "status", "type": "enum", "values": ["new", "paid", "shipped"], "case_sensitive": false}
]}
"""

ORDERS = """id,email,total,placed,status
1,ann@Example.com,12.5,2024-03-01,new
2,bob@example.org,7.125,2024-03-02,PAID
3,not-an-email,-1,2024-02-30,lost
"""


def example():
    schema = load_schema(json.loads(SCHEMA))
    return schema, run(schema, ORDERS)


class PipelineTests(unittest.TestCase):
    def test_example(self):
        schema, res = example()
        self.assertEqual(len(res.rows), 2)
        self.assertEqual(res.rows[1]["status"], "paid")
        self.assertEqual(res.rows[1]["total"], Decimal("7.125"))
        self.assertEqual(sorted((e.line, e.column) for e in res.errors),
                         [(4, "email"), (4, "placed"), (4, "status"), (4, "total")])

    def test_required_and_short_rows(self):
        schema = load_schema({"columns": [{"name": "a", "type": "int", "required": True},
                                          {"name": "b", "type": "string"}]})
        res = run(schema, "b,a\nx, 5 \n\ny\n")
        self.assertEqual(res.rows, [{"a": 5, "b": "x"}])
        self.assertEqual([(e.line, e.column, e.message) for e in res.errors], [(4, "a", "required")])

    def test_header(self):
        schema = load_schema({"columns": [{"name": "a", "type": "int"}]})
        with self.assertRaises(SchemaError):
            run(schema, "b\n1\n")
        self.assertEqual(run(schema, "z,a\n1,2\n").rows, [{"a": 2}])


if __name__ == "__main__":
    unittest.main()
