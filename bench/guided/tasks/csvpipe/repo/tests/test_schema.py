import unittest

from csvpipe import load_schema, SchemaError


class SchemaTests(unittest.TestCase):
    def test_ok(self):
        s = load_schema({"columns": [{"name": "a", "type": "decimal", "places": 2, "min": "0", "max": 10},
                                     {"name": "b", "type": "enum", "values": ["x"]}]})
        self.assertEqual(s.names(), ["a", "b"])
        self.assertEqual(s.column("a").options, {"places": 2, "min": "0", "max": 10})

    def test_bad(self):
        for cols in [[{"name": "a", "type": "money"}],
                     [{"name": "a", "type": "int", "places": 2}],
                     [{"name": "a", "type": "decimal", "places": -1}],
                     [{"name": "a", "type": "decimal", "min": "x"}],
                     [{"name": "a", "type": "int", "min": 5, "max": 1}],
                     [{"name": "a", "type": "int"}, {"name": "a", "type": "int"}],
                     [{"name": "a", "type": "enum", "values": []}]]:
            with self.assertRaises(SchemaError, msg=repr(cols)):
                load_schema({"columns": cols})


if __name__ == "__main__":
    unittest.main()
