#!/usr/bin/env python3
"""Round the corners of Studio's buttons and fields, as the web UI's are.

The web UI draws buttons, inputs and selects with a 6 px radius
(--radius in webui.html). Studio's style books drew them square (dark) or
at 2-3 px (light). This sets the radius on every rectangle of the styles
below, in both books: the 'background' rectangle gets RADIUS, and a
rectangle inside it gets its parent's radius less its own inset (its left
margin), so rings drawn outside or inside the background stay concentric.

Deterministic and idempotent; `--check` fails when a book is not rounded.

    usage: python3 scripts/round-studio-buttons.py [--check]
"""
import re
import sys

BOOKS = ("studio/PasclawDark.style", "studio/PasclawLight.style")
STYLES = ("buttonstyle", "speedbuttonstyle", "cornerbuttonstyle",
          "comboboxstyle", "editstyle")
RADIUS = 6.0


def fmt(v):
    return "%.18f" % v


def round_block(lines, start, end):
    """lines[start:end] is one style's object. Returns the new lines."""
    out = []
    stack = []          # (indent, radius) of the TRectangles we are inside
    i = start
    while i < end:
        line = lines[i]
        ind = len(line) - len(line.lstrip(" "))
        while stack and ind <= stack[-1][0] and line.strip() == "end":
            # leaving a rectangle whose own 'end' this is
            if ind == stack[-1][0]:
                stack.pop()
            break
        if line.strip() == "object TRectangle":
            # its own properties: one indent deeper, up to its first child
            # object or its end; deeper lines continue a multi-line value
            # (a gradient's points, a path's data) and are kept as they are
            j = i + 1
            props = []
            while j < end:
                l2 = lines[j]
                i2 = len(l2) - len(l2.lstrip(" "))
                if i2 <= ind:
                    break
                if i2 == ind + 2 and (l2.strip().startswith("object ") or l2.strip() == "end"):
                    break
                props.append(l2)
                j += 1
            margin = 0.0
            for p in props:
                m = re.match(r"\s*Margins\.Left = (-?[0-9.]+)$", p)
                if m and len(p) - len(p.lstrip(" ")) == ind + 2:
                    margin = float(m.group(1))
            parent = stack[-1][1] if stack else None
            r = RADIUS if parent is None else max(0.0, parent - margin)
            props = [p for p in props
                     if not (re.match(r"\s*[XY]Radius = ", p) and len(p) - len(p.lstrip(" ")) == ind + 2)]
            pad = " " * (ind + 2)
            out.append(line)
            out += [pad + "XRadius = " + fmt(r), pad + "YRadius = " + fmt(r)]
            out.extend(props)
            stack.append((ind, r))
            i = j
            continue
        out.append(line)
        i += 1
    return out


def process(text):
    lines = text.split("\n")
    for name in STYLES:
        at = next((k for k, l in enumerate(lines) if l.strip() == "StyleName = '%s'" % name), None)
        if at is None:
            raise SystemExit("no style %s" % name)
        head = at - 1
        ind = len(lines[head]) - len(lines[head].lstrip(" "))
        end = next(k for k in range(at, len(lines)) if lines[k] == " " * ind + "end")
        lines[head:end] = round_block(lines, head, end)
    return "\n".join(lines)


def main():
    check = "--check" in sys.argv[1:]
    bad = 0
    for book in BOOKS:
        text = open(book, encoding="utf-8").read()
        new = process(text)
        if check:
            if new != text:
                print("%s: not rounded (run scripts/round-studio-buttons.py)" % book)
                bad = 1
        elif new != text:
            open(book, "w", encoding="utf-8", newline="").write(new)
            print("%s: rounded" % book)
        else:
            print("%s: already rounded" % book)
    sys.exit(bad)


if __name__ == "__main__":
    main()
