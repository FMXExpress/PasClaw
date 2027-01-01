_PAIRS = [(1000, "M"), (900, "CM"), (500, "D"), (400, "CD"), (100, "C"), (90, "XC"),
          (50, "L"), (40, "XL"), (10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I")]
_VAL = {"I": 1, "V": 5, "X": 10, "L": 50, "C": 100, "D": 500, "M": 1000}


def to_roman(n):
    out = ""
    for value, sym in _PAIRS:
        while n >= value:
            out += sym
            n -= value
    return out


def from_roman(s):
    total = 0
    for i, ch in enumerate(s):
        v = _VAL[ch]
        if i + 1 < len(s) and _VAL[s[i + 1]] > v:
            total -= v
        else:
            total += v
    return total
