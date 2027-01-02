"""Typed rows back out: CSV (the canonical text of every value) or JSON."""
import csv
import io
import json

from . import types

# types whose values JSON can hold as they are; the rest are written as
# their canonical text
JSON_NATIVE = {"string", "int", "float", "bool", "enum", "email", "list"}


def to_csv(schema, rows):
    out = io.StringIO()
    w = csv.writer(out, lineterminator="\n")
    w.writerow(schema.names())
    for row in rows:
        w.writerow([types.export(row.get(c.name), c) for c in schema.columns])
    return out.getvalue()


def to_json(schema, rows):
    data = []
    for row in rows:
        obj = {}
        for c in schema.columns:
            v = row.get(c.name)
            if v is None or c.type in JSON_NATIVE:
                obj[c.name] = v
            else:
                obj[c.name] = types.export(v, c)
        data.append(obj)
    return json.dumps(data, sort_keys=True)
