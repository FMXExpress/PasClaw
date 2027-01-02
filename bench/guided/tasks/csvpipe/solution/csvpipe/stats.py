"""Per-column summaries of typed rows."""
from decimal import Decimal

# the types whose values are numbers: they get min, max and mean
NUMERIC_TYPES = {"int", "float", "decimal", "percent"}


def _mean(values):
    if all(isinstance(v, Decimal) for v in values):
        return float(sum(values) / len(values))
    return sum(values) / len(values)


def summarize(schema, rows):
    """{column: {"count", "nulls", and "min", "max", "mean" for numeric
    columns or "distinct" for the others}}; mean is a float rounded to 6
    places, None without values."""
    out = {}
    for c in schema.columns:
        vals = [r.get(c.name) for r in rows]
        present = [v for v in vals if v is not None]
        s = {"count": len(present), "nulls": len(vals) - len(present)}
        if c.type in NUMERIC_TYPES:
            s["min"] = min(present) if present else None
            s["max"] = max(present) if present else None
            s["mean"] = round(_mean(present), 6) if present else None
        else:
            s["distinct"] = len({repr(v) for v in present})
        out[c.name] = s
    return out
