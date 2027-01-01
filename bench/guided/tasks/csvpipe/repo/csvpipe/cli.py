"""python3 -m csvpipe.cli SCHEMA.json DATA.csv [--json] [--summary]

Prints the cleaned data as CSV (or JSON) on stdout, each bad cell on
stderr. Exit status 1 when any cell was bad, 2 for a bad schema or header.
"""
import argparse
import json
import sys

from .errors import SchemaError
from .export import to_csv, to_json
from .pipeline import run
from .schema import load_schema
from .stats import summarize


def _default(o):
    return str(o)


def main(argv=None, out=None, err=None):
    out = out or sys.stdout
    err = err or sys.stderr
    ap = argparse.ArgumentParser(prog="csvpipe")
    ap.add_argument("schema")
    ap.add_argument("data")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--summary", action="store_true")
    a = ap.parse_args(argv)
    try:
        with open(a.schema) as f:
            schema = load_schema(json.load(f))
        with open(a.data, newline="") as f:
            res = run(schema, f.read())
    except (SchemaError, ValueError) as e:
        err.write("csvpipe: %s\n" % e)
        return 2
    for e in res.errors:
        err.write("%s\n" % e)
    if a.summary:
        out.write(json.dumps(summarize(schema, res.rows), sort_keys=True, default=_default) + "\n")
    elif a.json:
        out.write(to_json(schema, res.rows) + "\n")
    else:
        out.write(to_csv(schema, res.rows))
    return 1 if res.errors else 0


if __name__ == "__main__":
    sys.exit(main())
