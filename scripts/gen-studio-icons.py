#!/usr/bin/env python3
"""Generate the platform icon button styles for the bundled Studio styles.

Why this exists
---------------
`ApplyButtonIcon` in studio/MasterDetail.pas gives toolbar buttons an icon by
assigning `TButton.StyleLookup`. Those lookup names are *Embarcadero platform
style* resources -- they are not free-form strings, and they only resolve when
the ACTIVE style defines them. PasclawDark/PasclawLight are custom style books,
so with them applied not one of the lookups resolved and every button kept its
caption (which is what `StyleLookupExists` is for: it refuses to blank a caption
for a lookup the style does not have). Correct, but it meant no icons ever.

This script closes that hole: it clones each style book's own `buttonstyle`
entry once per icon name, swaps the TGlyph placeholder for a TPath glyph, and
writes the result back. Cloning rather than authoring from scratch means the
icon buttons inherit the theme's exact background, hover/press animations and
focus glow -- they cannot drift from the rest of the chrome.

The names below are the subset of
https://docwiki.embarcadero.com/RADStudio/Sydney/en/Using_Styled_and_Colored_Buttons_on_Target_Platforms
that (a) is available on Windows and (b) has an IconTintColor entry -- the
column is the giveaway for which lookups actually carry a glyph. Names such as
DeleteToolButton or DoneToolButton are real but tint-less: they are coloured
button *shapes*, not icons, so an icon-only button using one renders blank.
Do not add a name here that is not in that table.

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
CUSTOM = {"SunToolButton", "MoonToolButton",
          "ImportToolButton", "ExportToolButton",
          "MenuToolButton", "SlidersToolButton",
          "ExpandToolButton", "CollapseToolButton",
          "LinkedToolButton", "UnlinkedToolButton",
          "CloseToolButton",
          "AttachToolButton", "MicToolButton", "VoiceToolButton",
          "SpeakerToolButton", "SpeakerOffToolButton",
          "SpeakerTonesToolButton", "SpeakerR2ToolButton",
          "ComputerToolButton"}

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


ARROW_UP = [(0.50, 0.03), (0.97, 0.50), (0.70, 0.50), (0.70, 0.97),
            (0.30, 0.97), (0.30, 0.50), (0.03, 0.50)]

# Refresh: an open ring plus the arrowhead that closes its sweep. The sweep
# runs 100 -> 365 degrees, so "forward" at the open end is a larger angle --
# the head sits past the rim's last point, not on top of it.
_REFRESH_RING = ring(0.5, 0.5, 0.45, 0.30, 100.0, 365.0)
_REFRESH_HEAD = wind([polar(0.5, 0.5, 5.0, 0.60),
                      polar(0.5, 0.5, 5.0, 0.15),
                      polar(0.5, 0.5, 52.0, 0.375)], _REFRESH_RING)

# Sun: disc + 8 rays; moon: one closed path -- an outer arc plus a concave
# return arc, so nonzero winding needs no cancellation tricks. These two are
# PASCLAW-CUSTOM lookup names (no platform equivalent exists for a theme
# toggle); they are safe for the same reason every name here is: only styles
# this generator writes define them, and StyleLookupExists keeps captions on
# any style that does not.
_SUN = [ring(0.5, 0.5, 0.30, 0.19)] + [
    wind([polar(0.5, 0.5, a - 7.0, 0.38), polar(0.5, 0.5, a + 7.0, 0.38),
          polar(0.5, 0.5, a + 5.0, 0.50), polar(0.5, 0.5, a - 5.0, 0.50)],
         [(0, 0), (1, 0), (1, 1), (0, 1)])
    for a in range(0, 360, 45)]

_MOON = [arc(0.5, 0.5, 0.42, 50.0, 310.0) +
         arc(0.78, 0.5, 0.322, 268.0, 92.0)]

# import/export: a tray with an arrow entering or leaving it
_TRAY = [(0.06, 0.60), (0.20, 0.60), (0.20, 0.80), (0.80, 0.80),
         (0.80, 0.60), (0.94, 0.60), (0.94, 0.96), (0.06, 0.96)]
_ARROW_INTO = [(0.42, 0.02), (0.58, 0.02), (0.58, 0.34), (0.76, 0.34),
               (0.50, 0.66), (0.24, 0.34), (0.42, 0.34)]

# pager ends: a double chevron
_CHEV_L = [[(x, 0.50), (x + 0.26, 0.06), (x + 0.40, 0.14),
            (x + 0.19, 0.50), (x + 0.40, 0.86), (x + 0.26, 0.94)]
           for x in (0.06, 0.48)]

# Chrome controls that carry no caption at all. Each is a shape that has to
# survive at 8px, so they are built from bars, discs and blunt arrows -- a
# chain link or a plug would be mush at this size.
_MENU = [rect(0.05, 0.13, 0.95, 0.27),
         rect(0.05, 0.43, 0.95, 0.57),
         rect(0.05, 0.73, 0.95, 0.87)]

# two tracks, each with its handle at a different position
_SLIDERS = [rect(0.04, 0.17, 0.96, 0.29), rect(0.58, 0.07, 0.78, 0.39),
            rect(0.04, 0.61, 0.96, 0.73), rect(0.22, 0.51, 0.42, 0.83)]

# arrows leaving the centre (expand) and arriving at it (collapse)
_ARROW_OUT_L = [(0.02, 0.50), (0.30, 0.20), (0.30, 0.39),
                (0.46, 0.39), (0.46, 0.61), (0.30, 0.61), (0.30, 0.80)]
_EXPAND = [_ARROW_OUT_L, flip_x(_ARROW_OUT_L)]
_ARROW_IN_L = [(0.46, 0.50), (0.18, 0.20), (0.18, 0.39),
               (0.02, 0.39), (0.02, 0.61), (0.18, 0.61), (0.18, 0.80)]
_COLLAPSE = [_ARROW_IN_L, flip_x(_ARROW_IN_L)]

# live = solid, offline = hollow; the oldest status convention there is
_LINKED = [arc(0.5, 0.5, 0.35, 0.0, 360.0)]
_UNLINKED = [ring(0.5, 0.5, 0.37, 0.21)]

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
    return re.findall(r"[MmLlHhVvAaZz]|-?(?:\d+\.?\d*|\.\d+)(?:e-?\d+)?", d)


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
    """SVG path data (M L H V A Z, either case) -> [(points, closed)]."""
    toks, i, out = _svg_tokens(d), 0, []
    cur, x, y, sx, sy, cmd = None, 0.0, 0.0, 0.0, 0.0, None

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


# The stroke: the web draws 1.4 units of 16; at the button's 14 px that is a
# hair over a pixel and breaks up, so a little heavier.
_SW = 1.6

_MIC = same_wind(stroke_outline("M3 7.5a5 5 0 0 0 10 0M8 12.5v2", _SW)) + \
    stroke_outline("M8 1.5a2.5 2.5 0 0 1 2.5 2.5v3a2.5 2.5 0 0 1-5 0v-3A2.5 2.5 0 0 1 8 1.5Z", _SW)
_VOICE = stroke_outline("M2.5 6.5v3M5.5 4v8M8.5 2.5v11M11.5 5v6M14 6.8v2.4", _SW)
# the speaker itself is solid: an outlined cone is mush at this size
_SPEAKER = same_wind(filled("M1.5 5.75v4.5h2.75L8 13.25V2.75L4.25 5.75Z"))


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


_SPEAKER_OFF = _SPEAKER + same_wind(cross(12.5, 8.0, 2.1, 2.4, _SW / 2.0))
_SPEAKER_TONES = _SPEAKER + same_wind(stroke_outline("M13.5 10.25V4.25l1.25.5", _SW) +
                                      disc(12.25, 10.5, 1.6))
_SPEAKER_R2 = _SPEAKER + same_wind(disc(11, 5, 1.25) + disc(13.5, 8, 1.25) + disc(11, 11, 1.25))
_SPEAKER_READ = _SPEAKER + same_wind(stroke_outline(
    "M10.5 5.5a3.5 3.5 0 0 1 0 5M12.3 3.6a6 6 0 0 1 0 8.8", _SW))
_MONITOR = stroke_outline(
    "M3.25 2.5h9.5a1.5 1.5 0 0 1 1.5 1.5v5.5a1.5 1.5 0 0 1-1.5 1.5h-9.5"
    "a1.5 1.5 0 0 1-1.5-1.5V4a1.5 1.5 0 0 1 1.5-1.5Z", _SW) + \
    same_wind(stroke_outline("M5.5 13.75h5M8 11.75v2", _SW))
_PAPERCLIP = stroke_outline(
    "M13 7.5 8.1 12.4a3 3 0 0 1-4.25-4.25L8.9 3.1a2 2 0 0 1 2.85 2.85"
    "L6.8 10.9a1 1 0 0 1-1.4-1.4L9.9 5", _SW)

# The composer's icons are drawn at the web's size, not the 8 px of the
# toolbar glyphs: they stand beside a 30 px Send and a model picker, and are
# the whole of their button.
COMPOSER_PX = 14
SIZES = {
    "AttachToolButton": COMPOSER_PX, "MicToolButton": COMPOSER_PX,
    "VoiceToolButton": COMPOSER_PX, "SpeakerToolButton": COMPOSER_PX,
    "SpeakerOffToolButton": COMPOSER_PX, "SpeakerTonesToolButton": COMPOSER_PX,
    "SpeakerR2ToolButton": COMPOSER_PX, "ComputerToolButton": COMPOSER_PX,
}

# ------------------------------------------------------------------ glyphs --
# Each entry: lookup name -> list of closed subpaths.

# A speech bubble: body plus a tail. Drawn at row scale in the sessions list,
# so it stays blunt -- corners are chamfers, not arcs.
_BUBBLE = [[(0.06, 0.10), (0.94, 0.10), (0.94, 0.68), (0.52, 0.68),
            (0.30, 0.95), (0.30, 0.68), (0.06, 0.68)]]

# The mini bar's own buttons (studio/PasclawMini.pas). A microphone: the
# capsule, the U of its holder, the stem and the foot.
_MIC_HOLDER = ring(0.5, 0.47, 0.30, 0.21, 180.0, 360.0, steps=12)
_MIC = [arc(0.5, 0.27, 0.16, 0.0, 180.0, steps=10) +
        arc(0.5, 0.47, 0.16, 180.0, 360.0, steps=10),
        _MIC_HOLDER,
        wind(rect(0.455, 0.74, 0.545, 0.90), _MIC_HOLDER),
        wind(rect(0.28, 0.88, 0.72, 0.97), _MIC_HOLDER)]

# voice conversation: a level meter's five bars, tallest in the middle
_VOICE = [rect(x - 0.055, 0.5 - h / 2, x + 0.055, 0.5 + h / 2)
          for x, h in ((0.14, 0.30), (0.32, 0.62), (0.50, 0.92),
                       (0.68, 0.62), (0.86, 0.30))]

# the bar's drag handle: two columns of three dots
_GRIP = [rect(x, y, x + 0.16, y + 0.16)
         for x in (0.30, 0.62) for y in (0.14, 0.42, 0.70)]

# "mini bar": a screen with a small bar floating near its foot
_MINIBAR = [rect(0.04, 0.10, 0.96, 0.90), rect_rev(0.13, 0.19, 0.87, 0.81),
            rect(0.25, 0.62, 0.75, 0.72)]

# name -> subpaths, emitted to GLYPH_INC as SVG path data for code to draw
CODE_GLYPHS = {
    "SESSION": _BUBBLE,
    "MIC": _MIC,
    "VOICE": _VOICE,
    "GRIP": _GRIP,
    "MINIBAR": _MINIBAR,
}

GLYPHS = {
    "ArrowUpToolButton":    [ARROW_UP],
    "ArrowDownToolButton":  [flip_y(ARROW_UP)],
    "ArrowLeftToolButton":  [swap(ARROW_UP)],
    "ArrowRightToolButton": [flip_x(swap(ARROW_UP))],

    "StopToolButton":       [rect(0.18, 0.18, 0.82, 0.82)],

    # two crossed bars, wound alike so the crossing fills under nonzero
    "CloseToolButton":      [[(0.10, 0.22), (0.22, 0.10), (0.90, 0.78), (0.78, 0.90)],
                             [(0.78, 0.10), (0.90, 0.22), (0.22, 0.90), (0.10, 0.78)]],

    "PlayToolButton":       [[(0.22, 0.06), (0.92, 0.50), (0.22, 0.94)]],
    "PauseToolButton":      [rect(0.20, 0.08, 0.42, 0.92),
                             rect(0.58, 0.08, 0.80, 0.92)],

    "AddToolButton":        [[(0.36, 0.05), (0.64, 0.05), (0.64, 0.36),
                              (0.95, 0.36), (0.95, 0.64), (0.64, 0.64),
                              (0.64, 0.95), (0.36, 0.95), (0.36, 0.64),
                              (0.05, 0.64), (0.05, 0.36), (0.36, 0.36)]],

    # lid bar + lid handle + tapered body
    "TrashToolButton":      [rect(0.08, 0.17, 0.92, 0.29),
                             rect(0.37, 0.04, 0.63, 0.17),
                             [(0.17, 0.33), (0.83, 0.33),
                              (0.74, 0.96), (0.26, 0.96)]],

    "RefreshToolButton":    [_REFRESH_RING, _REFRESH_HEAD],

    # lens ring + handle
    "MenuToolButton":       _MENU,
    "SlidersToolButton":    _SLIDERS,
    "ExpandToolButton":     _EXPAND,
    "CollapseToolButton":   _COLLAPSE,
    "LinkedToolButton":     _LINKED,
    "UnlinkedToolButton":   _UNLINKED,

    "AttachToolButton":       _PAPERCLIP,
    "MicToolButton":          _MIC,
    "VoiceToolButton":        _VOICE,
    "SpeakerToolButton":      _SPEAKER_READ,
    "SpeakerOffToolButton":   _SPEAKER_OFF,
    "SpeakerTonesToolButton": _SPEAKER_TONES,
    "SpeakerR2ToolButton":    _SPEAKER_R2,
    "ComputerToolButton":     _MONITOR,

    "SunToolButton":        _SUN,
    "MoonToolButton":       _MOON,

    "ImportToolButton":     [_TRAY, _ARROW_INTO],
    "ExportToolButton":     [_TRAY, flip_y([(x, y + 0.36) for x, y in _ARROW_INTO])],
    "PriorToolButton":      _CHEV_L,
    "NextToolButton":       [flip_x(s) for s in _CHEV_L],

    "SearchToolButton":     [ring(0.42, 0.40, 0.36, 0.23),
                             [(0.60, 0.66), (0.70, 0.56),
                              (0.98, 0.84), (0.88, 0.94)]],

    # pencil body + tip
    "ComposeToolButton":    [[(0.79, 0.09), (0.91, 0.21),
                              (0.34, 0.78), (0.22, 0.66)],
                             [(0.22, 0.66), (0.34, 0.78), (0.12, 0.88)]],

    # back sheet (L) + front sheet drawn as an outlined rectangle
    "ActionToolButton":     [[(0.05, 0.05), (0.62, 0.05), (0.62, 0.18),
                              (0.23, 0.18), (0.23, 0.76), (0.05, 0.76)],
                             rect(0.32, 0.24, 0.95, 0.95),
                             rect_rev(0.44, 0.36, 0.83, 0.83)],

    "OrganizeToolButton":   [[(0.04, 0.16), (0.40, 0.16), (0.49, 0.30),
                              (0.96, 0.30), (0.96, 0.86), (0.04, 0.86)]],

    # ring + dot + stem
    "InfoToolButton":       [ring(0.5, 0.5, 0.48, 0.36),
                             rect(0.42, 0.18, 0.58, 0.32),
                             rect(0.42, 0.40, 0.58, 0.82)],

    # three rows of "dot + bar"
    "DetailsToolButton":    [s for i, y in enumerate((0.09, 0.42, 0.75))
                             for s in (rect(0.03, y, 0.19, y + 0.16),
                                       rect(0.29, y, 0.97, y + 0.16))],
}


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
    for name in sorted(CODE_GLYPHS):
        data = svg_path(CODE_GLYPHS[name])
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


def path_object(name, fill, indent):
    hx = path_hex(GLYPHS[name])
    px = "%d.000000000000000000" % SIZES.get(name, 8)
    rows = [hx[i:i + 64] for i in range(0, len(hx), 64)]
    body = ("\n" + indent + "    ").join(rows)
    return "\n".join([
        indent + "object TPath",
        indent + "  StyleName = 'icon'",
        indent + "  Align = Center",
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


def strip_generated(lines):
    """Remove this script's previous output: legacy marker lines, and any
    object whose StyleName is one of the generated lookup names."""
    gen_names = {n.lower() for n in GLYPHS}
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
        print("%s: up to date (%d glyphs)" % (GLYPH_INC, len(CODE_GLYPHS)))
    elif check:
        print("%s: OUT OF DATE -- run scripts/gen-studio-icons.py" % GLYPH_INC)
        bad += 1
    else:
        open(GLYPH_INC, "w", encoding="utf-8", newline="").write(inc)
        print("%s: wrote %d glyphs" % (GLYPH_INC, len(CODE_GLYPHS)))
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
