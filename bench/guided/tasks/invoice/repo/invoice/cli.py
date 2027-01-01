"""python3 -m invoice.cli FILE.json [--json]: print an invoice's totals."""
import argparse
import json
import sys

from .errors import InvoiceError
from .loader import loads
from .render import render_text
from .totals import compute
from . import money


def main(argv=None, out=sys.stdout):
    ap = argparse.ArgumentParser(prog="invoice")
    ap.add_argument("file")
    ap.add_argument("--json", action="store_true", help="totals as JSON")
    a = ap.parse_args(argv)
    try:
        with open(a.file) as f:
            inv = loads(f.read())
        if a.json:
            t = compute(inv)
            code = inv.currency
            out.write(json.dumps({"gross": money.format_amount(t.gross, code),
                                  "discount": money.format_amount(t.discount_total, code),
                                  "tax": money.format_amount(t.tax, code),
                                  "total": money.format_amount(t.total, code)}) + "\n")
        else:
            out.write(render_text(inv))
    except (InvoiceError, OSError) as e:
        sys.stderr.write("invoice: %s\n" % e)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
