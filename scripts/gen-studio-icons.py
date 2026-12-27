#!/usr/bin/env python3
"""Generate the icon button styles for the bundled Studio styles.

Why this exists
---------------
`ApplyButtonIcon` in studio/MasterDetail.pas gives toolbar buttons an icon by
assigning `TButton.StyleLookup`. Those lookup names are *Embarcadero platform
style* resources -- they are not free-form strings, and they only resolve when
the ACTIVE style defines them. PasclawDark/PasclawLight are custom style books,
so with them applied not one of the lookups resolved and every button kept its
caption (which is what `StyleLookupExists` is for: it refuses to blank a caption
for a lookup the style does not have). Correct, but it meant no icons ever.

This script closes that hole: it writes each icon's style into both books.
Two faces: a flat icon-only button (`<name>toolbutton`, see icon_style) and an
icon + label button (`<name>iconbutton`, see label_style), the latter a clone
of the theme's own `buttonstyle` so it keeps the theme's background,
hover/press animations and focus glow and cannot drift from the chrome.

The glyphs are the web UI's: read from webui.html's <symbol id="i-...">
icons, outlined at the web's stroke and joined into one outline each (see
union), so the two clients draw the same icon.

The PLATFORM names are the subset of
https://docwiki.embarcadero.com/RADStudio/Sydney/en/Using_Styled_and_Colored_Buttons_on_Target_Platforms
that (a) is available on Windows and (b) has an IconTintColor entry -- the
column is the giveaway for which lookups actually carry a glyph. Names such as
DeleteToolButton or DoneToolButton are real but tint-less: they are coloured
button *shapes*, not icons, so an icon-only button using one renders blank.
Every other name is Pasclaw's own (CUSTOM) and must be listed in
MasterDetail.pas's PASCLAW_ONLY_LOOKUPS (--check verifies it).

Glyph geometry is in a 0..1 box; TPath.WrapMode defaults to Fit, so it scales
to whatever size the style gives the path. Data.Path streams as
`Int32 count` then `Int32 kind, Single X, Single Y` per point
(kind 0 = MoveTo, 1 = LineTo) -- verified against the paths already in the
style files.

    usage: python3 scripts/gen-studio-icons.py [--check]

`--check` regenerates in memory and fails if the files are out of date, so CI
can catch a hand-edit that diverges from this source of truth.

DFM has NO comment syntax. The first version of this script bracketed its
output with '{ --- generated --- }' marker lines; to the object-text parser a
'{' opens BINARY HEX DATA, so TStyleBook.LoadFromFile raised on the marker,
the loader swallowed the exception, and the app silently fell back to the
platform default style -- broken theme, dead Light/Dark toggle, and the
platform's own glyphs where ours should be. Generated blocks are therefore
identified by their StyleName (the generated lookup names belong to this script and
nothing else), and validate() enforces the real parser rule -- everything
inside braces must be hex -- across the whole file before a byte is written.
"""
import math
import re
import struct
import sys

STYLES = [
    # path,                       icon fill,   hover wash,  focus ring
    # the web UI's tokens: icons in --text-2, the focus ring in --accent
    # (dark) / --accent-solid (light). The books' other colours were retoned
    # to the same palette; these must agree with them or --check fails.
    ("studio/PasclawDark.style",  "xFFAEB5C2", "claWhite",  "xFF7EAAFF"),
    ("studio/PasclawLight.style", "xFF4A5160", "claBlack",  "xFF2563EB"),
]

# Lookups with NO Embarcadero platform equivalent -- they exist only because
# this script writes them into the bundled books. MasterDetail.pas must treat
# them as unavailable when no book is loaded (otherwise an icon-only button
# blanks its caption and renders empty on the fallback path), so it carries the
# same list as PASCLAW_ONLY_LOOKUPS and --check verifies the two agree.
# Every OTHER name is Pasclaw's own (CUSTOM, computed below the glyph table):
# the names Embarcadero's platform table defines, which a platform style
# resolves too.
PLATFORM = {"ArrowUpToolButton", "ArrowDownToolButton", "ArrowLeftToolButton",
            "ArrowRightToolButton", "StopToolButton", "PlayToolButton",
            "PauseToolButton", "AddToolButton", "TrashToolButton",
            "RefreshToolButton", "SearchToolButton", "ComposeToolButton",
            "ActionToolButton", "OrganizeToolButton", "InfoToolButton",
            "DetailsToolButton", "PriorToolButton", "NextToolButton"}

PAS_SOURCE = "studio/MasterDetail.pas"

# Glyphs the CODE draws (a TPath it builds itself), rather than glyphs a style
# book defines for a button lookup. Emitted as SVG path strings into an include
# file so the geometry has exactly one source: a hand-written path literal in
# MasterDetail.pas would be a second owner of the same shape, and this project
# has paid for that mistake more than once.
GLYPH_INC = "studio/PasclawGlyphs.inc"

# legacy marker lines from the first version; stripped on sight (migration)
LEGACY_MARKERS = {
    "{ --- generated icon button styles: scripts/gen-studio-icons.py --- }",
    "{ --- end generated icon button styles --- }",
}


# ---------------------------------------------------------------- geometry --

def arc(cx, cy, r, a0, a1, steps=28):
    """Points along a circular arc; angles in degrees, screen y (down)."""
    return [(cx + r * math.cos(math.radians(a)), cy - r * math.sin(math.radians(a)))
            for a in (a0 + (a1 - a0) * i / steps for i in range(steps + 1))]


def ring(cx, cy, r_out, r_in, a0=0.0, a1=360.0, steps=32):
    """An annulus as ONE closed polygon: outer arc out, inner arc back.

    Reversing the inner arc makes the hole wind opposite the rim, so nonzero
    fill leaves it empty -- no reliance on an even-odd fill rule.
    """
    return arc(cx, cy, r_out, a0, a1, steps) + arc(cx, cy, r_in, a1, a0, steps)


def polar(cx, cy, a, r):
    return (cx + r * math.cos(math.radians(a)), cy - r * math.sin(math.radians(a)))


def rect(x0, y0, x1, y1):
    return [(x0, y0), (x1, y0), (x1, y1), (x0, y1)]


def rect_rev(x0, y0, x1, y1):
    return [(x0, y0), (x0, y1), (x1, y1), (x1, y0)]


def area(sub):
    """Signed area -- its sign is the subpath's winding direction."""
    return sum(x0 * y1 - x1 * y0
               for (x0, y0), (x1, y1) in zip(sub, sub[1:] + sub[:1])) / 2.0


def wind(sub, like):
    """Make `sub` wind the same way as `like`.

    Overlapping subpaths of OPPOSITE winding cancel under the nonzero fill
    rule -- that is what makes ring()'s hole work, and it is also what turned
    the refresh arrowhead into a sliver where it met the rim. Anything meant
    to ADD to a shape it touches has to turn the same way.
    """
    return sub if (area(sub) >= 0) == (area(like) >= 0) else list(reversed(sub))


def flip_y(sub):
    return [(x, 1.0 - y) for x, y in sub]


def flip_x(sub):
    return [(1.0 - x, y) for x, y in sub]


def swap(sub):
    return [(y, x) for x, y in sub]


# ------------------------------------------------- stroked glyphs (web SVG) --
# The composer's icons are the web UI's own (webui.html's <symbol>s, 16-unit
# viewBox, drawn with a 1.4 stroke). They are ported, not redrawn: the SVG
# path text is sampled here and each stroke turned into its OUTLINE -- one
# closed polygon per open stroke (both sides plus round caps), an outer and a
# reversed inner loop per closed one -- so the TPath only fills, like every
# other glyph in the book. One polygon per stroke rather than a quad per
# segment: overlapping pieces fill correctly only under the nonzero rule, and
# a canvas that fills even-odd would punch a hole at every joint.

def _svg_tokens(d):
    return re.findall(r"[MmLlHhVvCcSsAaZz]|-?(?:\d+\.?\d*|\.\d+)(?:e-?\d+)?", d)


def _arc_points(x0, y0, rx, ry, rot, large, sweep, x1, y1, step_deg=10.0):
    """SVG endpoint arc -> points (SVG 1.1 F.6.5; rot is always 0 here)."""
    if rx == 0 or ry == 0 or (x0 == x1 and y0 == y1):
        return [(x1, y1)]
    dx, dy = (x0 - x1) / 2.0, (y0 - y1) / 2.0
    lam = (dx * dx) / (rx * rx) + (dy * dy) / (ry * ry)
    if lam > 1:
        rx, ry = rx * math.sqrt(lam), ry * math.sqrt(lam)
    num = rx * rx * ry * ry - rx * rx * dy * dy - ry * ry * dx * dx
    den = rx * rx * dy * dy + ry * ry * dx * dx
    co = math.sqrt(max(0.0, num / den)) * (-1 if large == sweep else 1)
    cxp, cyp = co * rx * dy / ry, -co * ry * dx / rx
    cx, cy = cxp + (x0 + x1) / 2.0, cyp + (y0 + y1) / 2.0
    t0 = math.atan2((dy - cyp) / ry, (dx - cxp) / rx)
    t1 = math.atan2((-dy - cyp) / ry, (-dx - cxp) / rx)
    dt = t1 - t0
    if sweep and dt < 0:
        dt += 2 * math.pi
    elif not sweep and dt > 0:
        dt -= 2 * math.pi
    n = max(2, int(abs(math.degrees(dt)) / step_deg + 0.5))
    return [(cx + rx * math.cos(t0 + dt * i / n), cy + ry * math.sin(t0 + dt * i / n))
            for i in range(1, n + 1)]


def svg_polylines(d):
    """SVG path data (M L H V C S A Z, either case) -> [(points, closed)]."""
    toks, i, out = _svg_tokens(d), 0, []
    cur, x, y, sx, sy, cmd = None, 0.0, 0.0, 0.0, 0.0, None
    last_c = None

    def num():
        nonlocal i
        i += 1
        return float(toks[i - 1])

    while i < len(toks):
        if re.match(r"[A-Za-z]", toks[i]):
            cmd = toks[i]
            i += 1
        rel = cmd.islower()
        c = cmd.upper()
        if c not in "CS":
            last_c = None
        if c == "Z":
            if cur:
                out.append((cur, True))
            cur, x, y = None, sx, sy
            continue
        if c == "M":
            nx, ny = num(), num()
            x, y = (x + nx, y + ny) if rel else (nx, ny)
            if cur and len(cur) > 1:
                out.append((cur, False))
            cur, sx, sy = [(x, y)], x, y
            cmd = "l" if rel else "L"      # implicit lineto after a moveto
            continue
        if c == "L":
            nx, ny = num(), num()
            x, y = (x + nx, y + ny) if rel else (nx, ny)
            cur.append((x, y))
        elif c == "H":
            nx = num()
            x = x + nx if rel else nx
            cur.append((x, y))
        elif c == "V":
            ny = num()
            y = y + ny if rel else ny
            cur.append((x, y))
        elif c in "CS":
            if c == "C":
                x1, y1 = num(), num()
                if rel:
                    x1, y1 = x + x1, y + y1
            elif last_c is not None:
                x1, y1 = 2 * x - last_c[0], 2 * y - last_c[1]
            else:
                x1, y1 = x, y
            x2, y2, nx, ny = num(), num(), num(), num()
            if rel:
                x2, y2, nx, ny = x + x2, y + y2, x + nx, y + ny
            for k in range(1, 9):
                t = k / 8.0
                mt = 1 - t
                cur.append((mt ** 3 * x + 3 * mt * mt * t * x1 + 3 * mt * t * t * x2 + t ** 3 * nx,
                            mt ** 3 * y + 3 * mt * mt * t * y1 + 3 * mt * t * t * y2 + t ** 3 * ny))
            last_c = (x2, y2)
            x, y = nx, ny
            continue
        elif c == "A":
            rx, ry, rot, large, sweep, nx, ny = (num() for _ in range(7))
            ex, ey = (x + nx, y + ny) if rel else (nx, ny)
            cur.extend(_arc_points(x, y, rx, ry, rot, int(large), int(sweep), ex, ey))
            x, y = ex, ey
        else:
            raise SystemExit("svg_polylines: unsupported command %r" % cmd)
    if cur and len(cur) > 1:
        out.append((cur, False))
    return out


def _dedupe(pts, closed):
    out = []
    for p in pts:
        if not out or math.hypot(p[0] - out[-1][0], p[1] - out[-1][1]) > 1e-6:
            out.append(p)
    if closed and len(out) > 1 and math.hypot(out[0][0] - out[-1][0], out[0][1] - out[-1][1]) < 1e-6:
        out.pop()
    return out


def _offset(pts, h, closed):
    """The points of one side of a stroke, h to the left, mitred joins."""
    n = len(pts)

    def normal(a, b):
        dx, dy = b[0] - a[0], b[1] - a[1]
        ln = math.hypot(dx, dy)
        return (-dy / ln, dx / ln)

    out = []
    for k in range(n):
        if closed:
            n0, n1 = normal(pts[k - 1], pts[k]), normal(pts[k], pts[(k + 1) % n])
        elif k == 0:
            n0 = n1 = normal(pts[0], pts[1])
        elif k == n - 1:
            n0 = n1 = normal(pts[k - 1], pts[k])
        else:
            n0, n1 = normal(pts[k - 1], pts[k]), normal(pts[k], pts[k + 1])
        mx, my = n0[0] + n1[0], n0[1] + n1[1]
        ml = math.hypot(mx, my)
        if ml < 1e-6:
            mx, my, ml = n1[0], n1[1], 1.0
        mx, my = mx / ml, my / ml
        cosh = max(0.5, mx * n1[0] + my * n1[1])      # miter limit 2
        out.append((pts[k][0] + mx * h / cosh, pts[k][1] + my * h / cosh))
    return out


def _cap(p, toward, h, steps=6):
    """A round cap at p, from the left side round to the right side."""
    dx, dy = p[0] - toward[0], p[1] - toward[1]
    a = math.atan2(dy, dx)
    return [(p[0] + h * math.cos(a + math.pi / 2 - math.pi * i / steps),
             p[1] + h * math.sin(a + math.pi / 2 - math.pi * i / steps))
            for i in range(1, steps)]


# every filled piece turns this way, every hole the other: pieces that touch
# (a stand on a monitor's frame) add up under nonzero
_REF = [(0, 0), (1, 0), (1, 1), (0, 1)]


def stroke_outline(d, width, box=16.0):
    """Web SVG path data -> filled subpaths in the 0..1 box."""
    h = width / 2.0
    subs = []
    for pts, closed in svg_polylines(d):
        pts = _dedupe(pts, closed)
        if len(pts) < 2:
            continue
        if closed:
            outer, inner = _offset(pts, h, True), _offset(pts, -h, True)
            # one loop each way: a hole under nonzero AND even-odd
            if abs(area(outer)) < abs(area(inner)):
                outer, inner = inner, outer
            subs.append(wind(outer, _REF))
            subs.append(wind(inner, list(reversed(_REF))))
        else:
            left, right = _offset(pts, h, False), _offset(pts, -h, False)
            poly = (left + _cap(pts[-1], pts[-2], h) + list(reversed(right)) +
                    _cap(pts[0], pts[1], h))
            subs.append(wind(poly, _REF))
    return [[(x / box, y / box) for x, y in s] for s in subs]


def disc(cx, cy, r, box=16.0, steps=16):
    return [[((cx + r * math.cos(2 * math.pi * i / steps)) / box,
              (cy + r * math.sin(2 * math.pi * i / steps)) / box) for i in range(steps)]]


def filled(d, box=16.0):
    """Web SVG path data, closed, FILLED rather than stroked."""
    return [[(x / box, y / box) for x, y in _dedupe(p, True)] for p, _ in svg_polylines(d)]


def same_wind(subs):
    """Every subpath turning one way, so pieces that touch add up."""
    return [wind(s, _REF) for s in subs]




def cross(cx, cy, ax, ay, h, box=16.0):
    """Two crossed bars as ONE outline, so the crossing is not an overlap:
    a canvas filling even-odd (GDI+, Studio under Wine) leaves no hole.
    (ax, ay) is the half-extent of an arm; h half the stroke."""
    ln = math.hypot(ax, ay)
    # the four arms in angular order; each arm's left normal faces the next
    arms = [(ax / ln, ay / ln), (-ax / ln, ay / ln),
            (-ax / ln, -ay / ln), (ax / ln, -ay / ln)]
    pts = []
    for k, (ux, uy) in enumerate(arms):
        vx, vy = arms[(k + 1) % 4]
        nx, ny = -uy, ux
        pts.append((cx + ux * ln - nx * h, cy + uy * ln - ny * h))
        pts.append((cx + ux * ln + nx * h, cy + uy * ln + ny * h))
        # the inside corner to the next arm: h from both, on the bisector
        bx, by = ux + vx, uy + vy
        bl = math.hypot(bx, by)
        d = h * bl / abs(ux * vy - uy * vx)
        pts.append((cx + bx / bl * d, cy + by / bl * d))
    return [[(x / box, y / box) for x, y in pts]]


# ------------------------------------------------------------------ union --
# GDI+ (Studio under Wine, any canvas without Skia) fills a path EVEN-ODD:
# where two pieces of one glyph overlap -- a stem meeting a frame, a line
# meeting a ring, the two bars of a plus -- the overlap is a hole. Winding
# pieces alike only helps under nonzero. So every glyph is reduced to the
# outline of its UNION before it is written: each edge is split where it
# meets another, and only the pieces with filled ground on one side and
# empty ground on the other are kept and chained into loops. Nothing
# overlaps any more, so both fill rules draw the same shape.

def _cross(ax, ay, bx, by):
    return ax * by - ay * bx


def _winding(px, py, edges):
    w = 0
    for (ax, ay), (bx, by) in edges:
        if ay <= py:
            if by > py and _cross(bx - ax, by - ay, px - ax, py - ay) > 0:
                w += 1
        elif by <= py and _cross(bx - ax, by - ay, px - ax, py - ay) < 0:
            w -= 1
    return w


def union(subs):
    """Closed subpaths (nonzero) -> the loops of their union."""
    edges = []
    for sub in subs:
        for a, b in zip(sub, sub[1:] + sub[:1]):
            if a != b:
                edges.append((a, b))
    n = len(edges)
    boxes = [(min(a[0], b[0]), min(a[1], b[1]), max(a[0], b[0]), max(a[1], b[1]))
             for a, b in edges]
    cuts = [[(0.0, a), (1.0, b)] for a, b in edges]
    tol = 1e-9
    for i in range(n):
        (ax, ay), (bx, by) = edges[i]
        bi = boxes[i]
        rx, ry = bx - ax, by - ay
        l2 = rx * rx + ry * ry
        for j in range(i + 1, n):
            bj = boxes[j]
            if bj[0] > bi[2] + tol or bj[2] < bi[0] - tol or \
               bj[1] > bi[3] + tol or bj[3] < bi[1] - tol:
                continue
            (cx, cy), (dx, dy) = edges[j]
            sx, sy = dx - cx, dy - cy
            den = _cross(rx, ry, sx, sy)
            if abs(den) > 1e-12:
                t = _cross(cx - ax, cy - ay, sx, sy) / den
                u = _cross(cx - ax, cy - ay, rx, ry) / den
                if -tol <= t <= 1 + tol and -tol <= u <= 1 + tol:
                    # an end that lies on the other edge is that exact vertex
                    if abs(u) < 1e-7:
                        p = (cx, cy)
                    elif abs(u - 1) < 1e-7:
                        p = (dx, dy)
                    elif abs(t) < 1e-7:
                        p = (ax, ay)
                    elif abs(t - 1) < 1e-7:
                        p = (bx, by)
                    else:
                        p = (ax + rx * t, ay + ry * t)
                    cuts[i].append((min(1.0, max(0.0, t)), p))
                    cuts[j].append((min(1.0, max(0.0, u)), p))
            elif l2 > 0 and abs(_cross(rx, ry, cx - ax, cy - ay)) < 1e-9 * math.sqrt(l2):
                # collinear: each splits the other at its ends
                s2 = sx * sx + sy * sy
                for p in ((cx, cy), (dx, dy)):
                    t = ((p[0] - ax) * rx + (p[1] - ay) * ry) / l2
                    if tol < t < 1 - tol:
                        cuts[i].append((t, p))
                for p in ((ax, ay), (bx, by)):
                    if s2 > 0:
                        u = ((p[0] - cx) * sx + (p[1] - cy) * sy) / s2
                        if tol < u < 1 - tol:
                            cuts[j].append((u, p))
    keep = {}
    eps = 1e-5
    for i in range(n):
        pts = sorted(cuts[i], key=lambda c: c[0])
        for (t0, p0), (t1, p1) in zip(pts, pts[1:]):
            if p0 == p1 or math.hypot(p1[0] - p0[0], p1[1] - p0[1]) < 1e-9:
                continue
            mx, my = (p0[0] + p1[0]) / 2.0, (p0[1] + p1[1]) / 2.0
            ln = math.hypot(p1[0] - p0[0], p1[1] - p0[1])
            nx, ny = -(p1[1] - p0[1]) / ln, (p1[0] - p0[0]) / ln
            left = _winding(mx + nx * eps, my + ny * eps, edges) != 0
            right = _winding(mx - nx * eps, my - ny * eps, edges) != 0
            if left and not right:
                keep[(p0, p1)] = True
            elif right and not left:
                keep[(p1, p0)] = True
    out_of = {}
    for a, b in keep:
        out_of.setdefault(a, []).append(b)
    loops = []
    used = set()
    for a, b in sorted(keep):
        if (a, b) in used:
            continue
        loop = [a]
        cur, nxt = a, b
        while True:
            used.add((cur, nxt))
            if nxt == a:
                break
            loop.append(nxt)
            cands = [c for c in out_of.get(nxt, []) if (nxt, c) not in used]
            if not cands:
                break
            cur, nxt = nxt, cands[0]
        if len(loop) >= 3:
            loops.append(_simplify(loop))
    return [lp for lp in loops if len(lp) >= 3]


def _simplify(loop):
    """Drop points that sit on the straight line between their neighbours."""
    changed = True
    while changed and len(loop) > 3:
        changed = False
        out = []
        m = len(loop)
        for k in range(m):
            p, q, r = loop[k - 1], loop[k], loop[(k + 1) % m]
            if abs(_cross(q[0] - p[0], q[1] - p[1], r[0] - q[0], r[1] - q[1])) < 1e-12 and \
               (q[0] - p[0]) * (r[0] - q[0]) + (q[1] - p[1]) * (r[1] - q[1]) >= 0:
                changed = True
                continue
            out.append(q)
        loop = out
    return loop


# ------------------------------------------------------- the web's symbols --
# webui.html carries the product's icon set as <symbol id="i-...">: a 16-unit
# box, drawn with a 1.5 stroke, round caps and joins. Studio's glyphs are
# read from there, not redrawn, so an icon cannot look one way in the browser
# and another in Studio. A web icon changed is a --check failure here until
# this script is run again.

WEB_HTML = "src/pkg/gateway/webui.html"

# the web's svg.ic stroke-width
WEB_SW = 1.5


def _attrs(s):
    return dict(re.findall(r'([\w-]+)="([^"]*)"', s))


def _f(v):
    return float(v)


def _rect_d(a):
    x, y, w, h = _f(a["x"]), _f(a["y"]), _f(a["width"]), _f(a["height"])
    r = min(_f(a.get("rx", "0")), w / 2.0, h / 2.0)
    if r <= 0:
        return "M%g %gH%gV%gH%gZ" % (x, y, x + w, y + h, x)
    return ("M%g %gH%gA%g %g 0 0 1 %g %gV%gA%g %g 0 0 1 %g %gH%gA%g %g 0 0 1 %g %g"
            "V%gA%g %g 0 0 1 %g %gZ" %
            (x + r, y, x + w - r, r, r, x + w, y + r, y + h - r, r, r, x + w - r, y + h,
             x + r, r, r, x, y + h - r, y + r, r, r, x + r, y))


def _circle_d(a):
    cx, cy, r = _f(a["cx"]), _f(a["cy"]), _f(a["r"])
    return "M%g %gA%g %g 0 1 0 %g %gA%g %g 0 1 0 %g %gZ" % (
        cx - r, cy, r, r, cx + r, cy, r, r, cx - r, cy)


def web_symbols(path=WEB_HTML):
    """id (without 'i-') -> [(path data, stroke width)]"""
    try:
        html = open(path, encoding="utf-8", errors="replace").read()
    except OSError as exc:
        raise SystemExit("%s: cannot read (%s)" % (path, exc))
    out = {}
    for sid, body in re.findall(r'<symbol id="i-([\w-]+)" viewBox="0 0 16 16">(.*?)</symbol>',
                                html, re.S):
        parts = []
        for tag, attrs in re.findall(r"<(path|rect|circle)\b([^>]*?)/?>", body):
            a = _attrs(attrs)
            d = a["d"] if tag == "path" else _rect_d(a) if tag == "rect" else _circle_d(a)
            parts.append((d, _f(a.get("stroke-width", str(WEB_SW)))))
        out[sid] = parts
    return out


_WEB = None


def web(sid):
    """A web icon as filled outline subpaths in the 0..1 box."""
    global _WEB
    if _WEB is None:
        _WEB = web_symbols()
    if sid not in _WEB:
        raise SystemExit("%s: no <symbol id=\"i-%s\">" % (WEB_HTML, sid))
    subs = []
    for d, w in _WEB[sid]:
        subs += stroke_outline(d, w)
    return subs


def butt(x0, y0, x1, y1, w, box=16.0):
    """A straight stroke with square ends, for a piece Studio draws itself."""
    ln = math.hypot(x1 - x0, y1 - y0)
    nx, ny = -(y1 - y0) / ln * w / 2.0, (x1 - x0) / ln * w / 2.0
    return [[((x0 + nx) / box, (y0 + ny) / box), ((x1 + nx) / box, (y1 + ny) / box),
             ((x1 - nx) / box, (y1 - ny) / box), ((x0 - nx) / box, (y0 - ny) / box)]]


# ------------------------------------------------------------------ glyphs --
# Each entry: lookup name -> list of closed subpaths in the 0..1 box.

# The stroke of the shapes drawn here rather than read from the web: the
# web's own weight.
_SW = WEB_SW

# The composer's audio and screen icons are the web's shapes with two
# changes for 16 px: the speaker cone is solid (an outlined cone is mush at
# this size), and Droid's dots and the tones' note are discs.
_SPEAKER = same_wind(filled("M1.5 5.75v4.5h2.75L8 13.25V2.75L4.25 5.75Z"))
_SPEAKER_OFF = _SPEAKER + cross(12.5, 8.0, 2.1, 2.4, _SW / 2.0)
_SPEAKER_TONES = _SPEAKER + stroke_outline("M13.5 10.25V4.25l1.25.5", _SW) + \
    disc(12.25, 10.5, 1.6)
_SPEAKER_DROID = _SPEAKER + disc(11, 5, 1.25) + disc(13.5, 8, 1.25) + disc(11, 11, 1.25)
_SPEAKER_READ = _SPEAKER + stroke_outline(
    "M10.5 5.5a3.5 3.5 0 0 1 0 5M12.3 3.6a6 6 0 0 1 0 8.8", _SW)

# Collapse: the web's expand (i-wf-expand), its arrows turned inward.
_COLLAPSE = stroke_outline("M13.25 6.5H9.5V2.75M2.75 9.5H6.5v3.75"
                           "M9.5 6.5l3.75-3.75M6.5 9.5l-3.75 3.75", _SW)

# Pager ends (hex viewer): a double chevron, the web's i-back twice.
_FIRST = stroke_outline("M8.25 3.5 3.75 8l4.5 4.5M12.75 3.5 8.25 8l4.5 4.5", _SW)

# Three bars: the web draws no menu glyph; its strokes, its weight.
_MENU = stroke_outline("M2.75 4.25h10.5M2.75 8h10.5M2.75 11.75h10.5", _SW)

# The thinking level: three bars, each taller than the last -- the web's
# button beside the model picker (#think-btn's .think-bars), which fills
# them to the level; here they are the sign and the label names the level.
_EFFORT = butt(3.8, 13.5, 3.8, 9.5, 2.6) + butt(8.0, 13.5, 8.0, 6.25, 2.6) + \
    butt(12.2, 13.5, 12.2, 3.0, 2.6)

# "Mini bar": a screen with a small bar floating near its foot. No web
# icon; drawn on the web's grid and stroke.
_MINIBAR = stroke_outline("M3.5 2.75h9a1.75 1.75 0 0 1 1.75 1.75v7a1.75 1.75 0 0 1"
                          "-1.75 1.75h-9a1.75 1.75 0 0 1-1.75-1.75v-7A1.75 1.75 0 0 1"
                          " 3.5 2.75Z", _SW) + \
    butt(5.25, 9.75, 10.75, 9.75, 2.0)

# A speech bubble: body plus a tail. Drawn at row scale in the sessions list,
# so it stays blunt -- corners are chamfers, not arcs. (Code-drawn only.)
_BUBBLE = [[(0.06, 0.10), (0.94, 0.10), (0.94, 0.68), (0.52, 0.68),
            (0.30, 0.95), (0.30, 0.68), (0.06, 0.68)]]

# the mini bar's drag handle: two columns of three dots (code-drawn only)
_GRIP = [rect(x, y, x + 0.16, y + 0.16)
         for x in (0.30, 0.62) for y in (0.14, 0.42, 0.70)]

# live = solid, offline = hollow: the connection light, not an icon, so it
# keeps its own 8 px dot
_LINKED = [arc(0.5, 0.5, 0.35, 0.0, 360.0)]
_UNLINKED = [arc(0.5, 0.5, 0.37, 0.0, 360.0), arc(0.5, 0.5, 0.21, 360.0, 0.0)]


# name -> subpaths, emitted to GLYPH_INC as SVG path data for code to draw
# (the mini bar's fallbacks when a style has no lookup, and its grip)
def code_glyphs():
    return {
        "SESSION": _BUBBLE,
        "MIC": GLYPHS["MicToolButton"],
        "VOICE": GLYPHS["VoiceToolButton"],
        "GRIP": _GRIP,
        "MINIBAR": GLYPHS["MinibarToolButton"],
        # the sessions column: the pin on a row, and the shortcuts above
        # the list (Plugins, Scheduled jobs, Projects) with their fold
        "PIN": GLYPHS["PinToolButton"],
        "PLUG": web("mcp-plug"),
        "CLOCK": web("cron-clock"),
        "FOLDER": GLYPHS["OrganizeToolButton"],
        "CHEVRON": web("chevron"),
        # the FMX desktop's Send to background (desktop/uDesktopMain.pas)
        "BGSEND": GLYPHS["BackgroundToolButton"],
    }


# Lookup -> glyph. The names Embarcadero's platform table defines keep their
# names (a platform style resolves them too); their SHAPES are the web's.
GLYPHS = {
    # Embarcadero platform names, drawn as the web draws the same verb
    "ArrowUpToolButton":    web("chat-send"),
    "ArrowDownToolButton":  web("chat-down"),
    "ArrowLeftToolButton":  web("back"),
    "ArrowRightToolButton": [flip_x(s) for s in web("back")],
    "StopToolButton":       web("stop"),
    "PlayToolButton":       web("play"),
    "PauseToolButton":      web("lg-pause"),
    "AddToolButton":        web("plus"),
    "TrashToolButton":      web("trash"),
    "RefreshToolButton":    web("refresh"),
    "SearchToolButton":     web("search"),
    "ComposeToolButton":    web("mcp-edit"),
    "ActionToolButton":     web("copy"),
    "OrganizeToolButton":   web("files-folder"),
    "InfoToolButton":       web("info"),
    "DetailsToolButton":    web("eye"),
    "PriorToolButton":      _FIRST,
    "NextToolButton":       [flip_x(s) for s in _FIRST],

    # Pasclaw's own (CUSTOM below)
    "CloseToolButton":      web("x"),
    "MenuToolButton":       _MENU,
    "SidebarToolButton":    web("sidebar"),
    "SlidersToolButton":    web("sliders"),
    "ContextToolButton":    web("context"),
    "ListToolButton":       web("list"),
    "FileToolButton":       web("file"),
    "UndoToolButton":       web("undo"),
    "RedoToolButton":       web("redo"),
    "ImportToolButton":     web("upload"),
    "ExportToolButton":     web("download"),
    "CheckToolButton":      web("check"),
    "FitToolButton":        web("wf-fit"),
    "KeyToolButton":        web("key"),
    "ExpandToolButton":     web("wf-expand"),
    "CollapseToolButton":   _COLLAPSE,
    "SunToolButton":        web("sun"),
    "MoonToolButton":       web("moon"),
    "MinibarToolButton":    _MINIBAR,
    "LinkedToolButton":     _LINKED,
    "UnlinkedToolButton":   _UNLINKED,

    "AttachToolButton":       web("paperclip"),
    "MicToolButton":          web("mic"),
    "VoiceToolButton":        web("voice"),
    "SpeakerToolButton":      _SPEAKER_READ,
    "SpeakerOffToolButton":   _SPEAKER_OFF,
    "SpeakerTonesToolButton": _SPEAKER_TONES,
    "SpeakerDroidToolButton": _SPEAKER_DROID,
    "ComputerToolButton":     web("monitor"),
    "PinToolButton":          web("pin"),
    "EffortToolButton":       _EFFORT,
    # Send to background: the card in front, an arrow to the card behind
    "BackgroundToolButton":   web("bg-send"),
    # the thinking toggle's three states, the web's three signs
    "ThinkToolButton":        web("think"),
    "ThinkOffToolButton":     web("think-off"),
    "ThinkOpenToolButton":    web("think-open"),
    # the MCP tab: its Raw JSON switch, and a result's link opened
    "CodeToolButton":         web("code"),
    "OpenToolButton":         web("vlt-link"),
}

# Every glyph is drawn in the web's 16 px box -- the whole box, not the
# glyph's own extent, so a plus and a paperclip keep the web's proportions --
# except the connection light, which is a dot.
ICON_PX = 16
SIZES = {"LinkedToolButton": 8, "UnlinkedToolButton": 8}
BOXED = set(GLYPHS) - set(SIZES)

# Icon + label: a clone of the theme's own buttonstyle (its face, border,
# hover and focus) with the glyph set before the caption, the two centred
# together. Named <glyph>iconbutton. Only the glyphs a captioned button uses.
ICON_LABEL = {"ArrowUpToolButton", "ArrowDownToolButton", "StopToolButton",
              "PlayToolButton", "PauseToolButton", "AddToolButton",
              "SlidersToolButton", "ContextToolButton", "ListToolButton",
              "FileToolButton", "ImportToolButton", "ExportToolButton",
              "FitToolButton", "DetailsToolButton", "CheckToolButton",
              "CloseToolButton", "RefreshToolButton", "CodeToolButton"}


# The icon + label styles (*iconbutton) are all custom too; MasterDetail.pas
# knows them by their suffix rather than by a list.
CUSTOM = set(GLYPHS) - PLATFORM


def label_name(name):
    return name[:-len("ToolButton")].lower() + "iconbutton"




# ------------------------------------------------------------- DFM encoding --

def svg_path(subpaths):
    """SVG path text -- TPathData.Data parses this directly."""
    out = []
    for sub in subpaths:
        out.append("M" + " L".join("%.4f,%.4f" % (x, y) for x, y in sub) + " Z")
    return " ".join(out)


def build_inc():
    lines = [
        "{ GENERATED by scripts/gen-studio-icons.py -- do not edit.",
        "",
        "  Path data for glyphs the code draws itself. Same geometry source as",
        "  the button styles in the .style books, so a shape cannot differ",
        "  between a button and a hand-built TPath. }",
    ]
    # Delphi takes at most 255 characters in one string literal (E2056), so
    # a long path is written as several, joined with +
    code = code_glyphs()
    for name in sorted(code):
        data = svg_path(outline(code[name]))
        parts = []
        while len(data) > 200:
            cut = data.rindex(" ", 0, 200)
            parts.append(data[:cut])
            data = data[cut:]
        parts.append(data)
        lines.append("  GLYPH_%s = '%s';" % (name, "' +\n    '".join(parts)))
    return "\n".join(lines) + "\n"


def path_hex(subpaths):
    pts = []
    for sub in subpaths:
        for i, (x, y) in enumerate(sub):
            pts.append((0 if i == 0 else 1, x, y))
        pts.append((1, sub[0][0], sub[0][1]))     # explicit close
    blob = struct.pack("<i", len(pts))
    for kind, x, y in pts:
        blob += struct.pack("<iff", kind, x, y)
    return blob.hex().upper()


_OUTLINES = {}


def outline(subs):
    """The union of a glyph's pieces, worked out once per glyph."""
    key = id(subs)
    if key not in _OUTLINES:
        _OUTLINES[key] = (subs, union(subs))
    return _OUTLINES[key][1]


# Two zero-area pieces at the box's corners. TPath's WrapMode Fit scales the
# path's own extent to the control; with these the extent IS the web's 16
# unit box, so each glyph keeps its place and size in it. They cover nothing.
_BOX = [[(0.0, 0.0), (0.0, 0.0), (0.0, 0.0)], [(1.0, 1.0), (1.0, 1.0), (1.0, 1.0)]]


def glyph_paths(name):
    subs = outline(GLYPHS[name])
    return subs + _BOX if name in BOXED else subs


def path_object(name, fill, indent, align="Center", extra=()):
    hx = path_hex(glyph_paths(name))
    px = "%d.000000000000000000" % SIZES.get(name, ICON_PX)
    rows = [hx[i:i + 64] for i in range(0, len(hx), 64)]
    body = ("\n" + indent + "    ").join(rows)
    return "\n".join([
        indent + "object TPath",
        indent + "  StyleName = 'icon'",
        indent + "  Align = " + align] + [indent + "  " + e for e in extra] + [
        indent + "  Fill.Color = " + fill,
        indent + "  Fill.Kind = Solid",
        indent + "  HitTest = False",
        indent + "  Locked = True",
        indent + "  Stroke.Kind = None",
        indent + "  WrapMode = Fit",
        indent + "  Height = " + px,
        indent + "  Width = " + px,
        indent + "  Data.Path = {",
        indent + "    " + body + "}",
        indent + "end",
    ])


# ---------------------------------------------------------------- emission --

def block_at(lines, style_name):
    """(start, end) line indices of the `object T...` whose StyleName matches."""
    for i, ln in enumerate(lines):
        if ln.strip() == "StyleName = '%s'" % style_name:
            start = i - 1
            indent = len(lines[start]) - len(lines[start].lstrip())
            j = start + 1
            while j < len(lines):
                s = lines[j]
                if s.strip() == "end" and (len(s) - len(s.lstrip())) == indent:
                    return start, j
                j += 1
            break
    raise SystemExit("no '%s' block found" % style_name)


def icon_style(name, fill, hover, focus, indent):
    """A FLAT icon button style: glyph, hover wash, focus ring -- no box.

    Deliberately NOT a clone of the theme's buttonstyle: icon buttons carry no
    border and no gradient face ("can we have them not have an
    edge/outline"). Affordance comes from the wash, a rounded rectangle that
    fades in under the pointer (opacity 0 -> 0.10) and presses slightly
    darker, which is how flat icon buttons behave everywhere else.

    The focus ring is not optional: these buttons have no caption, so a
    keyboard user Tabbing through them has NOTHING saying which icon Enter
    will press unless the style shows it. The clone approach inherited the
    theme's IsFocused glow; the flat style must provide its own.
    """
    pad = indent + "  "
    return "\n".join([
        indent + "object TLayout",
        pad + "StyleName = '%s'" % name.lower(),
        pad + "DesignVisible = False",
        pad + "Height = 24.000000000000000000",
        pad + "Width = 34.000000000000000000",
        # A state wash the CODE sets (a mode that is on, a phase of a
        # voice conversation): invisible until then. Its own element, so
        # hover and press still animate the hoverwash over it.
        pad + "object TRectangle",
        pad + "  StyleName = 'tintwash'",
        pad + "  Align = Contents",
        pad + "  Fill.Color = " + hover,
        pad + "  HitTest = False",
        pad + "  Locked = True",
        pad + "  Opacity = 0.000000000000000000",
        pad + "  Stroke.Kind = None",
        pad + "  XRadius = 6.000000000000000000",
        pad + "  YRadius = 6.000000000000000000",
        pad + "end",
        pad + "object TRectangle",
        pad + "  StyleName = 'hoverwash'",
        pad + "  Align = Contents",
        pad + "  Fill.Color = " + hover,
        pad + "  HitTest = False",
        pad + "  Locked = True",
        pad + "  Opacity = 0.000000000000000000",
        pad + "  Stroke.Kind = None",
        pad + "  XRadius = 6.000000000000000000",
        pad + "  YRadius = 6.000000000000000000",
        pad + "  object TFloatAnimation",
        pad + "    Duration = 0.150000005960464500",
        pad + "    PropertyName = 'Opacity'",
        pad + "    StartValue = 0.000000000000000000",
        pad + "    StopValue = 0.100000001490116100",
        pad + "    Trigger = 'IsMouseOver=true'",
        pad + "    TriggerInverse = 'IsMouseOver=false'",
        pad + "  end",
        pad + "  object TFloatAnimation",
        pad + "    Duration = 0.100000001490116100",
        pad + "    PropertyName = 'Opacity'",
        pad + "    StartValue = 0.100000001490116100",
        pad + "    StopValue = 0.200000002980232200",
        pad + "    Trigger = 'IsPressed=true'",
        pad + "    TriggerInverse = 'IsPressed=false'",
        pad + "  end",
        pad + "end",
        pad + "object TRectangle",
        pad + "  StyleName = 'focusring'",
        pad + "  Align = Contents",
        pad + "  Fill.Kind = None",
        pad + "  HitTest = False",
        pad + "  Locked = True",
        pad + "  Opacity = 0.000000000000000000",
        pad + "  Stroke.Color = " + focus,
        pad + "  Stroke.Thickness = 1.500000000000000000",
        pad + "  XRadius = 6.000000000000000000",
        pad + "  YRadius = 6.000000000000000000",
        pad + "  object TFloatAnimation",
        pad + "    Duration = 0.100000001490116100",
        pad + "    PropertyName = 'Opacity'",
        pad + "    StartValue = 0.000000000000000000",
        pad + "    StopValue = 1.000000000000000000",
        pad + "    Trigger = 'IsFocused=true'",
        pad + "    TriggerInverse = 'IsFocused=false'",
        pad + "  end",
        pad + "end",
        path_object(name, fill, pad),
        indent + "end",
    ])


# the room the glyph takes before the caption: its 16 px box and 2 px, which
# with the space the box leaves round the web's strokes is a 5 px gap
LABEL_GAP = 18


def _block_end(lines, start):
    indent = len(lines[start]) - len(lines[start].lstrip())
    j = start + 1
    while not (lines[j].strip() == "end" and len(lines[j]) - len(lines[j].lstrip()) == indent):
        j += 1
    return j


def label_style(name, face):
    """An icon + label button: the theme's buttonstyle with its caption set
    centred at its own width and the glyph standing just before it.

    The caption ('text') is a TText sized to its words (AutoSize) and
    centred, its left margin the glyph's room, so caption and glyph centre
    TOGETHER on any width the button is given. The glyph is the caption's
    child, laid out to its left in that margin, so it follows the words
    wherever they go and takes their height. Everything else -- the face,
    the border, hover, press and the focus glow -- is the theme's own, so an
    icon + label button cannot drift from a plain one. Its ink is the
    caption's."""
    out = list(face)
    out[1] = out[1].replace("'buttonstyle'", "'%s'" % label_name(name))
    # no image-list glyph: the TPath is the glyph
    for i, ln in enumerate(out):
        if ln.strip() == "object TGlyph":
            j = _block_end(out, i)
            del out[i:j + 1]
            break
    for i, ln in enumerate(out):
        if ln.strip() == "object TText" and out[i + 1].strip() == "StyleName = 'text'":
            t0 = i
            break
    else:
        raise SystemExit("buttonstyle has no 'text'")
    t1 = _block_end(out, t0)
    pad = " " * (len(out[t0]) - len(out[t0].lstrip()) + 2)
    ink = None
    props, rest, k = [], [], t0 + 1
    while k < t1 and not out[k].strip().startswith("object "):
        props.append(out[k])
        k += 1
    rest = out[k:t1]
    kept = []
    for ln in props:
        key = ln.strip().split(" = ")[0]
        if key in ("Color", "TextSettings.FontColor"):
            ink = ln.strip().split(" = ")[1]
        if key in ("Align", "Position.X", "Position.Y", "Width", "Height",
                   "Margins.Left", "Margins.Right", "AutoSize", "Size.Width", "Size.Height",
                   "Size.PlatformDefault"):
            continue
        kept.append(ln)
    if ink is None:
        raise SystemExit("buttonstyle's text has no colour")
    kept += [pad + "Align = Center",
             pad + "AutoSize = True",
             pad + "Margins.Left = %d.000000000000000000" % LABEL_GAP]
    icon = path_object(name, ink, pad, "Left",
                       ["Margins.Left = -%d.000000000000000000" % LABEL_GAP])
    out[t0:t1 + 1] = [out[t0]] + kept + rest + [icon, out[t1]]
    return "\n".join(out)


def strip_generated(lines):
    """Remove this script's previous output: legacy marker lines, and any
    object whose StyleName is one of the generated lookup names."""
    gen_names = {n.lower() for n in GLYPHS} | {label_name(n) for n in ICON_LABEL}
    out, i = [], 0
    while i < len(lines):
        s = lines[i].strip()
        if s in LEGACY_MARKERS:
            i += 1
            continue
        if s.startswith("object ") and i + 1 < len(lines):
            m = re.match(r"^StyleName = '([a-z0-9]+)'$", lines[i + 1].strip())
            if m and m.group(1) in gen_names:
                indent = len(lines[i]) - len(lines[i].lstrip())
                j = i + 1
                while j < len(lines) and not (
                        lines[j].strip() == "end"
                        and (len(lines[j]) - len(lines[j].lstrip())) == indent):
                    j += 1
                i = j + 1
                continue
        out.append(lines[i])
        i += 1
    return out


def validate(text, path):
    """Enforce the object-text parser's brace rule over the whole file.

    DFM text has no comments: '{' opens a binary-data token and everything up
    to '}' must be hexadecimal. A violation anywhere makes LoadFromFile raise
    and the app silently fall back to the platform style, so this checks the
    ENTIRE file -- hand-written parts included -- not just this script's own
    output. Quoted strings are skipped, as the parser skips them.
    """
    errs, i, line, n = [], 0, 1, len(text)
    while i < n:
        c = text[i]
        if c == "\n":
            line += 1
        elif c == "'":
            j = i + 1
            while j < n and text[j] != "'" and text[j] != "\n":
                j += 1
            i = j
        elif c == "{":
            j = text.find("}", i + 1)
            if j < 0:
                errs.append((line, "unterminated '{' binary-data token"))
                break
            blob = text[i + 1:j]
            if re.search(r"[^0-9A-Fa-f\s]", blob):
                errs.append(
                    (line, "non-hex inside {...}: DFM has no comment syntax; "
                           "braces open binary data"))
            line += blob.count("\n")
            i = j
        i += 1
    for ln, msg in errs:
        print("%s(%d): %s" % (path, ln, msg))
    return not errs


def build(path, fill, hover, focus):
    src = open(path, encoding="utf-8", errors="replace").read()
    lines = strip_generated(src.split("\n"))

    # anchor after the theme's own buttonstyle so the icons live beside it
    start, end = block_at(lines, "buttonstyle")
    indent = " " * (len(lines[start]) - len(lines[start].lstrip()))

    generated = []
    for name in sorted(GLYPHS):
        generated.append(icon_style(name, fill, hover, focus, indent))
    face = lines[start:end + 1]
    for name in sorted(ICON_LABEL):
        generated.append(label_style(name, face))

    return "\n".join(lines[:end + 1] + generated + lines[end + 1:])


def check_custom_list():
    """PASCLAW_ONLY_LOOKUPS in the Pascal source must equal CUSTOM."""
    try:
        src = open(PAS_SOURCE, encoding="utf-8", errors="replace").read()
    except OSError as exc:
        print("%s: cannot read (%s)" % (PAS_SOURCE, exc))
        return False
    m = re.search(r"PASCLAW_ONLY_LOOKUPS:\s*array\[[^\]]*\]\s*of\s*string\s*=\s*\(([^)]*)\)",
                  src, re.S)
    if not m:
        print("%s: PASCLAW_ONLY_LOOKUPS not found" % PAS_SOURCE)
        return False
    listed = set(re.findall(r"'([^']+)'", m.group(1)))
    want = {n.lower() for n in CUSTOM}
    if listed != want:
        print("%s: PASCLAW_ONLY_LOOKUPS disagrees with this script's CUSTOM set"
              % PAS_SOURCE)
        for n in sorted(want - listed):
            print("    missing from Pascal: %s" % n)
        for n in sorted(listed - want):
            print("    not a custom lookup: %s" % n)
        return False
    unknown = CUSTOM - set(GLYPHS)
    if unknown:
        print("CUSTOM names with no glyph: %s" % ", ".join(sorted(unknown)))
        return False
    print("%s: PASCLAW_ONLY_LOOKUPS matches (%d custom)" % (PAS_SOURCE, len(want)))
    return True


def main(argv):
    check = "--check" in argv
    bad = 0
    if not check_custom_list():
        bad += 1

    inc = build_inc()
    try:
        have_inc = open(GLYPH_INC, encoding="utf-8", errors="replace").read()
    except OSError:
        have_inc = None
    if have_inc == inc:
        print("%s: up to date (%d glyphs)" % (GLYPH_INC, len(code_glyphs())))
    elif check:
        print("%s: OUT OF DATE -- run scripts/gen-studio-icons.py" % GLYPH_INC)
        bad += 1
    else:
        open(GLYPH_INC, "w", encoding="utf-8", newline="").write(inc)
        print("%s: wrote %d glyphs" % (GLYPH_INC, len(code_glyphs())))
    for path, fill, hover, focus in STYLES:
        want = build(path, fill, hover, focus)
        if not validate(want, path):
            print("%s: INVALID -- refusing to %s" %
                  (path, "pass" if check else "write"))
            bad += 1
            continue
        have = open(path, encoding="utf-8", errors="replace").read()
        if want == have:
            print("%s: up to date (%d icons)" % (path, len(GLYPHS)))
            continue
        if check:
            print("%s: OUT OF DATE -- run scripts/gen-studio-icons.py" % path)
            bad += 1
        else:
            open(path, "w", encoding="utf-8", newline="").write(want)
            print("%s: wrote %d icon styles" % (path, len(GLYPHS)))
    return bad


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
