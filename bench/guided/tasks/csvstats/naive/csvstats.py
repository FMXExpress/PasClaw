def summarize(text):
    lines = text.strip().split("\n")
    header = lines[0].split(",")
    out = {}
    for i, col in enumerate(header):
        vals = []
        for line in lines[1:]:
            try:
                vals.append(float(line.split(",")[i]))
            except ValueError:
                pass
        if vals:
            out[col] = {"count": len(vals), "min": min(vals), "max": max(vals),
                        "mean": round(sum(vals) / len(vals), 2)}
    return out
