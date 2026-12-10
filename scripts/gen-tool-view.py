#!/usr/bin/env python3
"""Write the tool cards' detail viewer into both gateway pages.

Why this exists
---------------
The web UI (src/pkg/gateway/webui.html) and the web desktop
(src/pkg/gateway/desktop.html) are each one self-contained page embedded in
the binary, and both draw tool cards. What a card's arguments, result and
error look like -- JSON as a tree, JSON inside strings unwrapped, an MCP
result's envelope taken off, multi-line strings as blocks, Raw and Copy --
should be the same on both, so it lives once, in
src/pkg/gateway/tool-view.js, and this script copies it into each page
between the BEGIN/END GENERATED TOOL VIEW markers (inside a <script>
element of its own). Each page styles the tv-* classes with its own look.

    usage: python3 scripts/gen-tool-view.py [--check]

`--check` fails when either page's copy differs from tool-view.js, so
`make lint-tool-view` catches a hand edit inside a block, or an edit to
tool-view.js without a re-run.
"""
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "src", "pkg", "gateway", "tool-view.js")
PAGES = [os.path.join(ROOT, "src", "pkg", "gateway", n) for n in ("webui.html", "desktop.html")]

BEGIN = "/* BEGIN GENERATED TOOL VIEW */"
END = "/* END GENERATED TOOL VIEW */"
NOTE = ("/* GENERATED from src/pkg/gateway/tool-view.js by scripts/gen-tool-view.py"
        " -- do not edit here. */")


def block(js):
    if "</script" in js.lower():
        raise SystemExit("tool-view.js must not contain a closing script tag")
    return BEGIN + "\n" + NOTE + "\n" + js.rstrip("\n") + "\n" + END


def splice(html, rel, js):
    if html.count(BEGIN) != 1 or html.count(END) != 1:
        raise SystemExit("%s: wants exactly one %s and one %s" % (rel, BEGIN, END))
    a = html.index(BEGIN)
    b = html.index(END) + len(END)
    if b < a:
        raise SystemExit("%s: %s comes before %s" % (rel, END, BEGIN))
    return html[:a] + block(js) + html[b:]


def main(argv):
    check = "--check" in argv[1:]
    with open(SRC, encoding="utf-8") as f:
        js = f.read()
    stale = []
    for page in PAGES:
        rel = os.path.relpath(page, ROOT)
        with open(page, encoding="utf-8", newline="") as f:
            html = f.read()
        out = splice(html, rel, js)
        if out == html:
            continue
        if check:
            stale.append(rel)
        else:
            with open(page, "w", encoding="utf-8", newline="") as f:
                f.write(out)
            print("wrote " + rel)
    if stale:
        print("tool view: out of date with src/pkg/gateway/tool-view.js: " + ", ".join(stale) +
              " -- run python3 scripts/gen-tool-view.py")
        return 1
    if check:
        print("tool view: OK")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
