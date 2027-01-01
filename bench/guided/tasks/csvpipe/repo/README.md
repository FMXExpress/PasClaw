# csvpipe

Typed CSV: a schema says what each column holds; csvpipe parses and
checks every cell, reports the bad ones by line and column, and writes
clean data back out as CSV or JSON, or summarises it.

```sh
python3 -m csvpipe.cli schema.json orders.csv
python3 -m csvpipe.cli schema.json orders.csv --summary
python3 -m unittest -v
```

A schema (`schema.json`):

```json
{"columns": [
  {"name": "id", "type": "int", "required": true, "min": 1},
  {"name": "email", "type": "email", "required": true},
  {"name": "total", "type": "decimal", "places": 2, "min": 0},
  {"name": "placed", "type": "date"},
  {"name": "status", "type": "enum", "values": ["new", "paid", "shipped"], "case_sensitive": false}
]}
```

## Layout

| module | what |
|---|---|
| `csvpipe/schema.py` | `load_schema`; the options each type takes (`TYPE_OPTIONS`) |
| `csvpipe/types.py` | every column type: `parse_*`, `check_*`, `export_*`, and the `PARSERS` / `CHECKERS` / `EXPORTERS` tables |
| `csvpipe/pipeline.py` | CSV text to rows of cell text; `run(schema, text)` → `Result(rows, errors)` |
| `csvpipe/export.py` | `to_csv`, `to_json` |
| `csvpipe/stats.py` | `summarize`; which types are numbers (`NUMERIC_TYPES`) |
| `csvpipe/cli.py` | the command line |

## Types

`string`, `int`, `float`, `decimal`, `bool`, `date`, `datetime`, `enum`,
`email`, `list`, `time`, `uuid`, `url`, `phone`, `year`. Their options
are in `schema.TYPE_OPTIONS`; each function's docstring in `types.py`
says exactly what it accepts.

### Conventions every type follows

- **Cells** are stripped of surrounding spaces first. An empty cell is
  `None`, or the error `required` when the column is required. Parsers
  never see an empty string.
- **Errors** from a parser or checker are `Invalid` with a short message;
  the pipeline reports them as `CellError(line, column, message)` and
  leaves the row out. One row can have several errors.
- **min / max** are inclusive, for every type that takes them.
- **Export writes the canonical text**, the form the parser reads back:
  `parse(export(v)) == v` for every value of every type.
- **Decimal numbers** (the `decimal` type and any type whose value is a
  `Decimal`) are read in plain notation only (no exponent, no thousands
  separators) and are **written in plain notation only, never with an
  exponent**. With `places`, they are rounded half to even; without it,
  the digits are kept as read (`1.50` stays `1.50`). Negative zero is
  written without its sign.
- `float` is the one exception to plain notation: without `places` it is
  written as Python's shortest `repr` (`1e-07`).

### Adding a type

A type is a `parse_*` / `check_*` / `export_*` triple in `types.py`,
registered in all three tables there. Its options go in
`schema.TYPE_OPTIONS` (and their kinds in `schema._check_option`). If its
values are numbers, add it to `stats.NUMERIC_TYPES` so summaries give its
min, max and mean. `export.to_json` writes every type not in
`JSON_NATIVE` as its canonical text.
