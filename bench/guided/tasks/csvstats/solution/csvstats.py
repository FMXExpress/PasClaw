import csv
import io


def _num(cell):
    try:
        return float(cell.strip())
    except (ValueError, AttributeError):
        return None


def summarize(text):
    rows = [r for r in csv.reader(io.StringIO(text)) if r]
    if len(rows) < 2:
        return {}
    header, out = rows[0], {}
    for i, col in enumerate(header):
        vals = [v for v in (_num(r[i]) for r in rows[1:] if i < len(r)) if v is not None]
        if vals:
            out[col] = {"count": len(vals), "min": float(min(vals)), "max": float(max(vals)),
                        "mean": round(sum(vals) / len(vals), 2)}
    return out
