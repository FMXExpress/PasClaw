"""run(schema, text): read the CSV, parse and check every cell."""
import csv
import io
from dataclasses import dataclass, field
from typing import List

from . import types
from .errors import CellError, Invalid, SchemaError


def read_rows(text, schema):
    """Returns [(line, {column: cell text})] for the schema's columns.

    The header must name every schema column (in any order); other columns
    are ignored. A short row is padded with empty cells. Blank lines are
    skipped. Line numbers count the header as line 1."""
    rdr = csv.reader(io.StringIO(text))
    try:
        header = next(rdr)
    except StopIteration:
        raise SchemaError("no header line")
    header = [h.strip() for h in header]
    if len(set(header)) != len(header):
        raise SchemaError("duplicate column in the header")
    missing = [n for n in schema.names() if n not in header]
    if missing:
        raise SchemaError("the header lacks column %r" % missing[0])
    index = {n: header.index(n) for n in schema.names()}
    rows = []
    for cells in rdr:
        line = rdr.line_num
        if not cells or all(not c.strip() for c in cells):
            continue
        rows.append((line, {n: (cells[i] if i < len(cells) else "") for n, i in index.items()}))
    return rows


@dataclass
class Result:
    rows: List[dict] = field(default_factory=list)     # {column: value or None}
    errors: List[CellError] = field(default_factory=list)
    lines: List[int] = field(default_factory=list)      # the CSV line of each row

    @property
    def ok(self):
        return not self.errors


def convert_cell(text, col, line):
    """One cell: strip, empty -> None (or an error when required), else
    parse and check. Raises CellError."""
    text = text.strip()
    if text == "":
        if col.required:
            raise CellError(line, col.name, "required")
        return None
    try:
        value = types.parse(text, col)
        types.check(value, col)
    except Invalid as e:
        raise CellError(line, col.name, str(e))
    return value


def run(schema, text):
    """Every row with all of its errors; a row with any error is left out
    of rows."""
    res = Result()
    for line, cells in read_rows(text, schema):
        row, bad = {}, False
        for col in schema.columns:
            try:
                row[col.name] = convert_cell(cells[col.name], col, line)
            except CellError as e:
                res.errors.append(e)
                bad = True
        if not bad:
            res.rows.append(row)
            res.lines.append(line)
    return res
