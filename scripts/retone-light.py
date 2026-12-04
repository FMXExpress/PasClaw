#!/usr/bin/env python3
"""Retone PasclawLight.style onto the web UI's light palette.

Why
---
Studio and the web UI are one product, and the web's light theme
(webui.html, html.lite) is cool neutral paper with one vivid blue:
--bg #f5f6f8, --surface #ffffff, --surface-2 #f1f2f5, --border #e0e3e9,
--border-strong #c5cad4, --text #1a1d23, --text-2 #4a5160, --text-3 #5f6775,
--accent #1d55c4, --accent-solid #2563eb. This book used to be retoned onto
a warm, muted "paper" palette of its own; next to the web UI that read as a
different app. Same machinery, the web's targets:

  * neutrals become COOL neutrals on the web's hue (220 degrees), a little
    more saturated at the paper end than at the ink end, as the web's greys
    are; white stays white, as the web's surface is;
  * chromatic colours collapse onto the web accent's hue, at no less than its
    saturation -- one vivid blue, the web's;
  * a few roles are named outright (OVERRIDES): the accent, the surfaces,
    the text and glyph inks, the list selection.

Deterministic and idempotent: re-running maps the output to itself, which
`--check` verifies, so the style file and this script cannot drift.

    usage: python3 scripts/retone-light.py [--check] [--report]
"""
import colorsys
import re
import sys

TARGET = "studio/PasclawLight.style"

# FMX named colours (TAlphaColorRec) that appear in this book. They are just
# literals under another spelling, and skipping them left 16 claWhite and 10
# claWhitesmoke references pure white and cool while --check happily reported
# the file fully retoned. Only the 'cla' prefix is a colour: 'clearbutton' and
# 'clearingeditstyle' are STYLE NAMES and must not be touched.
NAMED = {
    "claBlack": "FF000000",
    "claWhite": "FFFFFFFF",
    "claWhitesmoke": "FFF5F5F5",
    "claGainsboro": "FFDCDCDC",
    "claGray": "FF808080",
    "claNull": "00000000",
}

# Classification must be a FIXED POINT: the output of a rule has to fall back
# into the same rule, or a second run would keep transforming. Neutrals land on
# the cool hue with low chroma, and accents on the accent hue above the floor,
# so both are stable.
# Below this a colour is neutral whatever its hue. Above the neutral ramp's
# own ceiling (about 31, at mid grey), so a retoned grey is never mistaken for
# a blue on the next run; the stock book's muted blue-greys fall under it and
# become the web's cool greys, as they should.
CHROMA_MIN = 45
ACCENT_BAND = (160.0, 270.0)   # degrees: the blues and cyans in this book

COOL_HUE = 220.0 / 360.0  # the web's neutrals (#f5f6f8 ... #1a1d23)
NEUTRAL_SAT_LIGHT = 0.18  # saturation at the paper end (#f1f2f5)
NEUTRAL_SAT_DARK = 0.10   # saturation at the ink end (#5f6775)

ACCENT_HUE = 221.0 / 360.0   # --accent-solid #2563eb
# A FLOOR, not a scale: max(x, f) applied twice is max(x, f), and a blue that
# is already vivid keeps its own saturation.
ACCENT_SAT_FLOOR = 0.72

# Roles named outright, each to a web token. Every target is itself a fixed
# point of retone() (cool and low-chroma, or on the accent hue above the
# floor), so a second run leaves it alone.
OVERRIDES = {
    "FF3B6EA8": "FF2563EB",   # the accent                 -> --accent-solid
    "FF3D71AD": "FF1D55D0", "FF3C70AC": "FF1D55D0", "FF3E73B0": "FF1D55D0",
    "FF437CBD": "FF3B74EE", "FF427ABA": "FF2563EB", "FF4179BA": "FF2563EB",
    "FF4078B8": "FF2563EB", "FF213D5E": "FF1D55D0",
    "806292C8": "FFE3E8F4", "803D71AD": "FFE3E8F4", "333B6EA8": "FFE3E8F4",
    "80879BB1": "FFE3E8F4", "606292C8": "FFE3E8F4", "806694C9": "FFE3E8F4",
                              # list selection             -> --surface-3, a breath of blue
    "FFF9F8F6": "FFFFFFFF",   # panels                     -> --surface
    "FFF5F4F0": "FFF5F6F8",   # page                       -> --bg
    "FF5C5851": "FF4A5160",   # glyph fills                -> --text-2
    "FF11100F": "FF1A1D23", "FF121110": "FF1A1D23", "FF131211": "FF1A1D23",
                              # text                       -> --text
    "FFDBD7CF": "FFC5CAD4", "FFDDD9D1": "FFC5CAD4",
                              # control borders            -> --border-strong
    "FF938C7F": "FF5F6775",   # muted text                 -> --text-3
}


def parse(hexstr):
    a = int(hexstr[0:2], 16)
    r = int(hexstr[2:4], 16) / 255.0
    g = int(hexstr[4:6], 16) / 255.0
    b = int(hexstr[6:8], 16) / 255.0
    return a, r, g, b


def fmt(a, r, g, b):
    def c(v):
        return max(0, min(255, int(round(v * 255))))
    return "%02X%02X%02X%02X" % (a, c(r), c(g), c(b))


def chroma255(r, g, b):
    return (max(r, g, b) - min(r, g, b)) * 255.0


def in_gamut(h, l, s, chroma):
    """Is this colour already one of our own outputs?

    The tolerance has to widen as chroma falls: at chroma 5 an 8-bit round
    trip can move the measured hue by eight degrees, so a tight test rejects
    the transform's own output and it drifts forever. Near-neutrals are
    therefore accepted on a cool BAND rather than an exact hue.
    """
    if chroma < 1.0:                       # pure grey/black/white: no hue
        return False
    hue_deg = h * 360.0
    if chroma < CHROMA_MIN:                # cool neutral family
        return 200.0 <= hue_deg <= 240.0
    if abs(hue_deg - ACCENT_HUE * 360.0) < 2.0:
        return s >= ACCENT_SAT_FLOOR - 1e-3
    return False


def retone(hexstr):
    hexstr = hexstr.upper()
    if hexstr in OVERRIDES:
        return OVERRIDES[hexstr]
    a, r, g, b = parse(hexstr)
    h, l, s = colorsys.rgb_to_hls(r, g, b)
    if in_gamut(h, l, s, chroma255(r, g, b)):
        return hexstr
    hue_deg = h * 360.0
    is_accent = (chroma255(r, g, b) >= CHROMA_MIN and
                 ACCENT_BAND[0] <= hue_deg <= ACCENT_BAND[1])
    if not is_accent:
        # neutral -> cool neutral; the papers carry a touch more blue than
        # the inks, as the web's ramp does
        new_s = NEUTRAL_SAT_DARK + (NEUTRAL_SAT_LIGHT - NEUTRAL_SAT_DARK) * l * l
        new_h = COOL_HUE
        new_l = l
    else:
        new_h = ACCENT_HUE
        new_s = max(s, ACCENT_SAT_FLOOR)
        new_l = l
    nr, ng, nb = colorsys.hls_to_rgb(new_h, new_l, new_s)
    return fmt(a, nr, ng, nb)


def transform(text):
    """Retone every colour, however it is spelled. Returns (text, map, unknown)."""
    seen = {}
    unknown = set()

    def repl_hex(m):
        src = m.group(1).upper()
        if src not in seen:
            seen[src] = retone(src)
        return "x" + seen[src]

    def repl_named(m):
        name = m.group(0)
        hexval = NAMED.get(name)
        if hexval is None:
            unknown.add(name)
            return name
        out = retone(hexval)
        if out == hexval:
            # identity (claBlack, claNull): leave the name alone rather than
            # churn it into a literal -- gen-studio-icons.py writes claBlack
            # into this same file, and rewriting it here would set the two
            # generators fighting over the same bytes.
            return name
        seen[hexval] = out
        return "x" + out

    text = re.sub(r"\bx([0-9A-Fa-f]{8})\b", repl_hex, text)
    text = re.sub(r"\bcla[A-Za-z]\w*\b", repl_named, text)
    return text, seen, unknown


def main(argv):
    text = open(TARGET, encoding="utf-8", errors="replace").read()
    out, mapping, unknown = transform(text)

    # idempotence: the output must be a fixed point of the same transform
    again, _, _ = transform(out)
    if again != out:
        print("NOT IDEMPOTENT -- retoning twice changes the file")
        return 1

    if "--report" in argv:
        rows = sorted(set((s, d) for s, d in mapping.items() if s != d))
        print("%-10s -> %-10s" % ("from", "to"))
        for s, d in rows:
            print("x%-9s -> x%-9s" % (s, d))
        print("%d distinct colours, %d changed" % (len(mapping), len(rows)))

    if unknown:
        # an unrecognised colour constant would pass straight through and sit
        # outside the palette unnoticed, which is the exact failure this fix
        # is for -- refuse rather than half-retone.
        print("unknown FMX colour constants (add to NAMED): %s"
              % ", ".join(sorted(unknown)))
        return 1

    if "--check" in argv:
        if out != text:
            print("%s: OUT OF DATE -- run scripts/retone-light.py" % TARGET)
            return 1
        print("%s: retoned (%d colours)" % (TARGET, len(mapping)))
        return 0

    if out == text:
        print("%s: already retoned" % TARGET)
    else:
        open(TARGET, "w", encoding="utf-8", newline="").write(out)
        print("%s: retoned %d distinct colours" % (TARGET, len(mapping)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
