#!/usr/bin/env python3
"""Generate the web desktop's project icons from the FMX desktop's drawings.

Why this exists
---------------
desktop/uDesktopGlyphs.pas draws 22 project icons for the FireMonkey desktop
(mail, a calendar, a pot for recipes...) and picks one per project from its
icon hint, then a word in its name or title. The web desktop
(src/pkg/gateway/desktop.html) had eight hand-drawn icons of its own and
gave every project an app or a folder, so the two clients showed the same
project two different ways.

The Pascal unit is the only place a drawing or a word is written down. This
script reads it -- the glyph names, the generic hints, the word table, the
palette, every Draw procedure, and the Circle and Cog helpers, evaluated
here the way Pascal evaluates them -- and writes the result into
desktop.html between the BEGIN/END GENERATED DESKTOP ICONS markers. A second
hand-copied set of paths would drift the first time a drawing is touched.

How a drawing maps to SVG, layer for layer, in draw order:

    G.Shape(D, Fill)          fill, outlined 1px in the style's ink
    G.Flat(D, Fill)           fill, no outline
    G.Line(D [, Width])       a line in the style's ink
    G.Stroke(D, Color, Width) a line in a colour of its own

The FMX desktop draws "the style's ink" in each style's outline colour; the
web desktop's equivalent is the palette's --darkshadow, so outlines still
change with the style while the fills stay fixed colours, as in FMX.

    usage: python3 scripts/gen-desktop-icons.py [--check]

`--check` regenerates in memory and fails if desktop.html is out of date, so
`make lint-desktop-icons` catches a hand edit inside the block, or a drawing
changed in Pascal without a re-run.
"""
import math
import os
import re
import struct
import sys
from decimal import Decimal, ROUND_HALF_UP

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PAS = os.path.join(ROOT, "desktop", "uDesktopGlyphs.pas")
HTML = os.path.join(ROOT, "src", "pkg", "gateway", "desktop.html")
PAS_REL = "desktop/uDesktopGlyphs.pas"
HTML_REL = "src/pkg/gateway/desktop.html"

BEGIN = "/* BEGIN GENERATED DESKTOP ICONS */"
END = "/* END GENERATED DESKTOP ICONS */"

# What FMX calls the style's ink, in the web desktop's palette.
INK = "var(--darkshadow)"


class PasError(Exception):
    pass


# ------------------------------------------------------------ the tables --

def string_array(src, name):
    """The quoted strings of `Name: array[0..N] of string = (...)`, checked
    against N so a table the regex half-read is an error, not a short list."""
    m = re.search(r"\b%s\s*:\s*array\s*\[\s*0\s*\.\.\s*(\d+)\s*\]\s*of\s+string"
                  r"\s*=\s*\((.*?)\)\s*;" % name, src, re.S | re.I)
    if not m:
        raise PasError("%s: no '%s' array" % (PAS_REL, name))
    items = re.findall(r"'((?:[^']|'')*)'", m.group(2))
    if len(items) != int(m.group(1)) + 1:
        raise PasError("%s: %s declares %d entries, read %d"
                       % (PAS_REL, name, int(m.group(1)) + 1, len(items)))
    return [s.replace("''", "'") for s in items]


def word_table(src):
    m = re.search(r"\bWords\s*:\s*array\s*\[\s*0\s*\.\.\s*(\d+)\s*\]\s*of\s+TWordGlyph"
                  r"\s*=\s*\((.*?)\)\s*\)\s*;", src, re.S | re.I)
    if not m:
        raise PasError("%s: no Words table" % PAS_REL)
    rows = re.findall(r"\(\s*W\s*:\s*'([^']*)'\s*;\s*Glyph\s*:\s*'([^']*)'\s*\)",
                      m.group(2) + ")")
    if len(rows) != int(m.group(1)) + 1:
        raise PasError("%s: Words declares %d entries, read %d"
                       % (PAS_REL, int(m.group(1)) + 1, len(rows)))
    return rows


def palette(src):
    """Name -> (r, g, b, a) for every `Name = TAlphaColor($AARRGGBB);`."""
    out = {}
    for name, hx in re.findall(r"^\s*(\w+)\s*=\s*TAlphaColor\(\s*\$([0-9A-Fa-f]{8})\s*\)\s*;",
                               src, re.M):
        out[name.lower()] = argb(hx)
    if not out:
        raise PasError("%s: no palette constants" % PAS_REL)
    return out


def argb(hx):
    v = int(hx, 16)
    return ((v >> 16) & 255, (v >> 8) & 255, v & 255, (v >> 24) & 255)


# ------------------------------------------------- the Pascal path helpers --
# Same arithmetic as Circle and Cog, so the path data is the text FMX parses.
# Their parameters and locals are Single, so every value is rounded to single
# precision where Pascal stores one; and Delphi's Format('%.2f') rounds a tie
# away from zero where Python's rounds it to even (0.125 is "0.13" there).

def f32(x):
    return struct.unpack("<f", struct.pack("<f", x))[0]


def fmt2(x):
    s = str(Decimal(x).quantize(Decimal("0.01"), rounding=ROUND_HALF_UP))
    return "0.00" if s == "-0.00" else s


def circle(cx, cy, r):
    cx, cy, r = f32(cx), f32(cy), f32(r)
    return ("M%s %s a%s %s 0 1 0 %s 0 a%s %s 0 1 0 %s 0 z"
            % tuple(fmt2(v) for v in (cx - r, cy, r, r, 2 * r, r, r, -2 * r)))


def cog(teeth, inner, outer):
    inner, outer = f32(inner), f32(outer)
    s = ""
    step = f32(2 * math.pi / teeth)
    half = f32(step * 0.22)
    flank = f32(step * 0.32)

    def pt(angle, r, first):
        angle = f32(angle)
        return "%s%s %s " % ("M" if first else "L",
                             fmt2(16 + r * math.cos(angle)), fmt2(16 + r * math.sin(angle)))

    for i in range(int(teeth)):
        a = f32(i * step - math.pi / 2)
        s += pt(a - flank, inner, i == 0)
        s += pt(a - half, outer, False)
        s += pt(a + half, outer, False)
        s += pt(a + flank, inner, False)
    return s + "z"


# The Pascal helpers this script knows how to evaluate. A drawing that calls
# anything else fails the run rather than being guessed at.
HELPERS = {"circle": (circle, 3), "cog": (cog, 3)}


# ------------------------------------------------- a Draw body, evaluated --

TOKEN = re.compile(r"""
    (?P<ws>\s+)
  | (?P<comment>\{[^}]*\}|\(\*.*?\*\)|//[^\n]*)
  | (?P<str>'(?:[^']|'')*')
  | (?P<hex>\$[0-9A-Fa-f]+)
  | (?P<num>\d+(?:\.\d+)?)
  | (?P<id>[A-Za-z_]\w*)
  | (?P<punct>[().,;+\-*])
""", re.X | re.S)


def tokens(text, where):
    out, i = [], 0
    while i < len(text):
        m = TOKEN.match(text, i)
        if not m:
            raise PasError("%s: %s: cannot read %r" % (PAS_REL, where, text[i:i + 20]))
        i = m.end()
        kind = m.lastgroup
        if kind in ("ws", "comment"):
            continue
        out.append((kind, m.group(kind)))
    return out


class Body:
    """One Draw procedure's statements: G.Method(arg, ...); each argument an
    expression of strings, numbers, palette names, TAlphaColor($...) and the
    helpers above, joined with '+'."""

    def __init__(self, text, colors, where):
        self.t = tokens(text, where)
        self.i = 0
        self.colors = colors
        self.where = where

    def err(self, msg):
        near = " ".join(v for _, v in self.t[self.i:self.i + 6])
        return PasError("%s: %s: %s (near: %s)" % (PAS_REL, self.where, msg, near))

    def peek(self):
        return self.t[self.i] if self.i < len(self.t) else (None, None)

    def take(self, value=None):
        tok = self.peek()
        if tok[0] is None or (value is not None and tok[1].lower() != value.lower()):
            raise self.err("expected %r" % value)
        self.i += 1
        return tok

    def calls(self):
        out = []
        while self.peek()[0] is not None:
            if self.take()[1].lower() != "g":
                raise self.err("a statement that is not G.<layer>(...)")
            self.take(".")
            method = self.take()[1]
            self.take("(")
            args = self.args()
            self.take(";")
            out.append((method, args))
        return out

    def args(self):
        out = [self.expr()]
        while self.peek()[1] == ",":
            self.take(",")
            out.append(self.expr())
        self.take(")")
        return out

    def expr(self):
        v = self.term()
        while self.peek()[1] in ("+", "-"):
            op = self.take()[1]
            w = self.term()
            if op == "+" and isinstance(v, str) and isinstance(w, str):
                v = v + w
            elif isinstance(v, (int, float)) and isinstance(w, (int, float)):
                v = v + w if op == "+" else v - w
            else:
                raise self.err("cannot apply %r to %r and %r" % (op, v, w))
        return v

    def term(self):
        v = self.factor()
        while self.peek()[1] == "*":
            self.take("*")
            w = self.factor()
            if not (isinstance(v, (int, float)) and isinstance(w, (int, float))):
                raise self.err("'*' on something that is not a number")
            v = v * w
        return v

    def factor(self):
        kind, val = self.peek()
        if kind == "str":
            self.i += 1
            return val[1:-1].replace("''", "'")
        if kind == "num":
            self.i += 1
            return float(val) if "." in val else int(val)
        if val == "-":
            self.i += 1
            v = self.factor()
            if not isinstance(v, (int, float)):
                raise self.err("unary '-' on something that is not a number")
            return -v
        if val == "(":
            self.i += 1
            v = self.expr()
            self.take(")")
            return v
        if kind == "id":
            self.i += 1
            name = val.lower()
            if name == "talphacolor":
                self.take("(")
                hx = self.take()
                if hx[0] != "hex" or len(hx[1]) != 9:
                    raise self.err("TAlphaColor wants a $AARRGGBB literal")
                self.take(")")
                return ("color", argb(hx[1][1:]))
            if name in HELPERS:
                fn, arity = HELPERS[name]
                self.take("(")
                a = self.args()
                if len(a) != arity or not all(isinstance(x, (int, float)) for x in a):
                    raise self.err("%s takes %d numbers" % (val, arity))
                return fn(*a)
            if name in self.colors:
                return ("color", self.colors[name])
            raise self.err("unknown name %r" % val)
        raise self.err("unexpected token")


# ------------------------------------------------------------- the drawings --

def draw_bodies(src):
    """procedure DrawXxx(var G: TGlyphPen); begin ... end;  ->  {Xxx: body}"""
    out = {}
    for m in re.finditer(r"^procedure\s+Draw(\w+)\s*\(\s*var\s+G\s*:\s*TGlyphPen\s*\)\s*;"
                         r"\s*begin\b(.*?)^end\s*;", src, re.S | re.M | re.I):
        out[m.group(1).lower()] = m.group(2)
    if not out:
        raise PasError("%s: no Draw procedures" % PAS_REL)
    return out


def glyph_procs(src, glyphs):
    """Which Draw procedure each glyph name gets, read from MakeDesktopGlyph's
    case statement -- the one place Pascal says it -- including its else."""
    m = re.search(r"case\s+IndexIn\(\s*GlyphName\s*,\s*Glyphs\s*\)\s+of(.*?)\bend\s*;",
                  src, re.S | re.I)
    if not m:
        raise PasError("%s: no case in MakeDesktopGlyph" % PAS_REL)
    body = m.group(1)
    arms = re.findall(r"(\d+)\s*:\s*Draw(\w+)\s*\(\s*G\s*\)\s*;", body)
    other = re.search(r"\belse\s+Draw(\w+)\s*\(\s*G\s*\)", body)
    if not other:
        raise PasError("%s: MakeDesktopGlyph's case has no else" % PAS_REL)
    out = {}
    for idx, proc in arms:
        idx = int(idx)
        if idx >= len(glyphs):
            raise PasError("%s: case arm %d is past the Glyphs array" % (PAS_REL, idx))
        out[glyphs[idx]] = proc.lower()
    for g in glyphs:
        out.setdefault(g, other.group(1).lower())
    return out


def num(v):
    return ("%.4f" % v).rstrip("0").rstrip(".")


def paint(color, what):
    r, g, b, a = color
    attr = '%s="#%02x%02x%02x"' % (what, r, g, b)
    if a != 255:
        attr += ' %s-opacity="%s"' % (what, num(a / 255.0))
    return attr


def layer(method, args, where):
    def need(n_min, n_max, kinds):
        if not (n_min <= len(args) <= n_max):
            raise PasError("%s: %s: %s takes %d..%d arguments"
                           % (PAS_REL, where, method, n_min, n_max))
        for a, k in zip(args, kinds):
            ok = (isinstance(a, str) if k == "path" else
                  isinstance(a, tuple) and a[0] == "color" if k == "color" else
                  isinstance(a, (int, float)))
            if not ok:
                raise PasError("%s: %s: %s: %r is not a %s" % (PAS_REL, where, method, a, k))

    m = method.lower()
    if m == "shape":
        need(2, 2, ("path", "color"))
        style = '%s stroke="%s"' % (paint(args[1][1], "fill"), INK)
    elif m == "flat":
        need(2, 2, ("path", "color"))
        style = '%s stroke="none"' % paint(args[1][1], "fill")
    elif m == "line":
        need(1, 2, ("path", "width"))
        width = args[1] if len(args) > 1 else 1
        style = 'fill="none" stroke="%s" stroke-width="%s"' % (INK, num(width))
    elif m == "stroke":
        need(3, 3, ("path", "color", "width"))
        style = 'fill="none" %s stroke-width="%s"' % (paint(args[1][1], "stroke"), num(args[2]))
    else:
        raise PasError("%s: %s: unknown layer G.%s" % (PAS_REL, where, method))
    d = " ".join(args[0].split())
    return '<path d="%s" %s/>' % (d, style)


def read_pascal():
    src = open(PAS, encoding="utf-8").read()
    glyphs = string_array(src, "Glyphs")
    generic = string_array(src, "Generic")
    words = word_table(src)
    colors = palette(src)
    bodies = draw_bodies(src)
    procs = glyph_procs(src, glyphs)

    for g in generic:
        if g not in glyphs:
            raise PasError("%s: Generic names %r, which is not a glyph" % (PAS_REL, g))
    for w, g in words:
        if g not in glyphs:
            raise PasError("%s: the word %r means %r, which is not a glyph" % (PAS_REL, w, g))

    svgs = {}
    for g in glyphs:
        proc = procs[g]
        if proc not in bodies:
            raise PasError("%s: %s is drawn by Draw%s, which is not there" % (PAS_REL, g, proc))
        where = "Draw" + proc
        layers = [layer(meth, args, where)
                  for meth, args in Body(bodies[proc], colors, where).calls()]
        if not layers:
            raise PasError("%s: %s draws nothing" % (PAS_REL, where))
        svgs[g] = layers
    return glyphs, generic, words, svgs


# ----------------------------------------------------------------- emission --

def js_str(s):
    """A JS single-quoted literal. The SVG uses double quotes only, so
    anything that would need escaping is a sign the input is not what this
    script expects."""
    if any(c in s for c in "'\\\n\r") or "</script" in s.lower():
        raise PasError("unexpected character in generated text: %r" % s)
    return "'" + s + "'"


def wrap_list(items, indent, width=76):
    lines, cur = [], indent
    for i, it in enumerate(items):
        piece = it + ("," if i < len(items) - 1 else "")
        if len(cur) + len(piece) + 1 > width and cur.strip():
            lines.append(cur.rstrip())
            cur = indent
        cur += piece + " "
    if cur.strip():
        lines.append(cur.rstrip())
    return lines


def build_block(glyphs, generic, words, svgs):
    out = [
        BEGIN,
        "/* GENERATED by scripts/gen-desktop-icons.py from %s -- do not edit." % PAS_REL,
        "",
        "   The FMX desktop's project drawings, 32 x 32, layer for layer: fills are",
        "   fixed colours, and outlines are the style's ink (--darkshadow), as FMX",
        "   draws them in each style's outline colour. Change a drawing or a word",
        "   in the Pascal unit and re-run the script. */",
        "",
        "/* every drawing, in the Pascal unit's order */",
        "const GLYPHS = [",
    ]
    out += wrap_list([js_str(g) for g in glyphs], "  ")
    out += [
        "];",
        "/* what a hint says when nothing closer was on offer */",
        "const GLYPH_GENERIC = [" + ", ".join(js_str(g) for g in generic) + "];",
        "/* a word in a project's name, title or hint, and the drawing it means;",
        "   a word ending in * matches as a prefix, a plain one also with an s */",
        "const GLYPH_WORDS = [",
    ]
    out += wrap_list(["[%s, %s]" % (js_str(w), js_str(g)) for w, g in words], "  ")
    out += ["];", "const ICONS = {"]
    head = '<svg viewBox="0 0 32 32" stroke-linecap="round" stroke-linejoin="round">'
    for g in glyphs:
        key = g if re.match(r"^[a-z_]\w*$", g) else js_str(g)
        out.append("  %s: %s +" % (key, js_str(head)))
        for p in svgs[g]:
            out.append("    %s +" % js_str(p))
        out.append("    '</svg>',")
    out += ["};", END]
    return "\n".join(out)


def splice(html, block):
    if html.count(BEGIN) != 1 or html.count(END) != 1:
        raise PasError("%s: wants exactly one %s and one %s" % (HTML_REL, BEGIN, END))
    a = html.index(BEGIN)
    b = html.index(END) + len(END)
    if b < a:
        raise PasError("%s: %s comes before %s" % (HTML_REL, END, BEGIN))
    return html[:a] + block + html[b:]


def main(argv):
    check = "--check" in argv
    try:
        glyphs, generic, words, svgs = read_pascal()
        have = open(HTML, encoding="utf-8", newline="").read()
        want = splice(have, build_block(glyphs, generic, words, svgs))
    except PasError as e:
        print(str(e))
        return 1
    if want == have:
        print("%s: up to date (%d icons, %d words)" % (HTML_REL, len(glyphs), len(words)))
        return 0
    if check:
        print("%s: OUT OF DATE -- run scripts/gen-desktop-icons.py" % HTML_REL)
        return 1
    open(HTML, "w", encoding="utf-8", newline="").write(want)
    print("%s: wrote %d icons, %d words" % (HTML_REL, len(glyphs), len(words)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
