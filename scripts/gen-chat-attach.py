#!/usr/bin/env python3
"""Write the chat composers' attachment logic into both gateway pages.

Why this exists
---------------
The web UI (src/pkg/gateway/webui.html) and the web desktop
(src/pkg/gateway/desktop.html) are each one self-contained page embedded in
the binary, and both have chat composers that attach files. The logic that
decides text from binary, uploads into the workspace, writes the
"Attached file:" blocks into the message and draws them back as cards must
behave the same on both, so it lives once, in src/pkg/gateway/chat-attach.js,
and this script copies it into each page between the BEGIN/END GENERATED
CHAT ATTACH markers (inside a <script> element of its own). Each page styles
the class names with its own tokens.

    usage: python3 scripts/gen-chat-attach.py [--check]

`--check` fails when either page's copy differs from chat-attach.js, so
`make lint-chat-attach` catches a hand edit inside a block, or an edit to
chat-attach.js without a re-run.
"""
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "src", "pkg", "gateway", "chat-attach.js")
PAGES = [os.path.join(ROOT, "src", "pkg", "gateway", n) for n in ("webui.html", "desktop.html")]

BEGIN = "/* BEGIN GENERATED CHAT ATTACH */"
END = "/* END GENERATED CHAT ATTACH */"
NOTE = ("/* GENERATED from src/pkg/gateway/chat-attach.js by scripts/gen-chat-attach.py"
        " -- do not edit here. */")


def block(js):
    if "</script" in js.lower():
        raise SystemExit("chat-attach.js must not contain a closing script tag")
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
        print("chat attach: out of date with src/pkg/gateway/chat-attach.js: " + ", ".join(stale) +
              " -- run python3 scripts/gen-chat-attach.py")
        return 1
    if check:
        print("chat attach: OK")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
