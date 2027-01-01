# invoice

Line items, discounts, tax and totals for small invoices, with exact
money arithmetic.

```sh
python3 -m invoice.cli invoice.json          # the rendered invoice
python3 -m invoice.cli invoice.json --json   # totals only
python3 -m unittest -v                              # the tests
```

An invoice file:

```json
{"number": "2024-001", "currency": "USD", "tax_rate": "20",
 "lines": [{"description": "Widget", "quantity": 3, "unit_price": "4.50"}],
 "discounts": [{"type": "percent", "percent": "10"}, {"type": "fixed", "amount": "2.00"}],
 "notes": "Thanks!"}
```

## Layout

| module | what |
|---|---|
| `invoice/money.py` | currencies and their minor-unit exponents; amounts in minor units: parse, format, round, percentages |
| `invoice/models.py` | `Line`, `Invoice` |
| `invoice/discounts.py` | discount types and their registry |
| `invoice/totals.py` | `compute(invoice)` → `Totals` |
| `invoice/render.py` | `render_text(invoice)` |
| `invoice/loader.py` | `load_invoice` / `dump_invoice` (dicts), `loads` / `dumps` (JSON) |
| `invoice/cli.py` | the command line |

## Conventions

### Money

- Every amount is an `int` of **minor units** of the invoice's currency
  (cents for USD, whole yen for JPY, fils for KWD: see `money.CURRENCIES`).
  Floats are never used for money or percentages, anywhere.
- In JSON, amounts are decimal strings in major units (`"4.50"`).
  `money.parse_amount` converts them and rejects more decimal places than
  the currency has.
- Whenever a computation yields a fraction of a minor unit, it is rounded
  **half to even** (banker's rounding) with `money.round_minor`;
  `money.apply_percent` does this for percentages. Rounding happens **per
  line**: a percentage off several lines is computed and rounded for each
  line separately, never once on their sum.
- Percentages are decimal strings (`"12.5"`) or ints between 0 and 100,
  read with `money.parse_percent`, and written back with
  `money.format_percent` (`"12.5"`, `"15"`).

### Discounts

- Each discount has a scope. **Line** discounts (`percent`) apply first,
  in the order the invoice lists them, each to every line's *running*
  amount (what is left after the discounts before it). **Invoice**
  discounts (`fixed`) then apply to the running total, in order.
- A discount never takes an amount below zero; `totals.compute` clamps.
- Tax is charged on the total after every discount.
- A discount type is a class in `discounts.py` with a `from_dict` parser
  registered in `REGISTRY`, a `to_dict` that writes the same shape back,
  and a description in `render.py` for the rendered invoice.

### Errors

- Loading an invoice raises `InvoiceError` for any invalid input: a
  missing field, a wrong type, an out-of-range value or an unknown field.
  Never a bare `KeyError`, `TypeError` or `ValueError`.
- The message starts with the field's path, e.g.
  `discounts[1].percent: must be between 0 and 100: '120'`.
- Counts (`quantity`, and any other count) are ints ≥ 1; a bool is not an
  int here.

### Round trip

`dump_invoice(load_invoice(d)) == d` for any valid, normalized `d`
(amounts with the currency's decimal places, percentages as
`format_percent` writes them).
