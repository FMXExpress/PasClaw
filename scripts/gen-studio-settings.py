#!/usr/bin/env python3
"""Generate Studio's Settings schema from the web UI's SET_SECTIONS.

Why this exists
---------------
The web UI's Settings (src/pkg/gateway/webui.html) is data-driven: the
SET_SECTIONS table lists every config.json key PasClaw knows -- its section,
group, control, label, description, default, limits and choices -- and one
renderer draws all of them. Studio's Settings was hand-built, a card at a
time, and had fallen to a fraction of the web's keys.

Studio now draws its generic settings from the same table. This script reads
SET_SECTIONS and writes it out as Pascal constants
(src/pkg/component/PasClaw.Client.SettingsSchema.inc), which the UI-free unit
PasClaw.Client.SettingsSchema reads and Studio's renderer draws.

Each field also says how Studio shows it:

  generic   drawn by the renderer from its type (most fields)
  special   covered by one of Studio's own hand-built cards (the Voice page,
            the Providers page, the Workspace page...), so the renderer
            leaves it out rather than show it twice; SPECIAL below says
            which card, and the check below that the card still exists
  link      a row with a button that opens the Studio tab or the web UI
            page that edits it (lists of cards, actions)
  editor    a row with one of Studio's own list editors in it, which edits
            what the web's control does and saves with the rest of the
            page (EDITOR below: the fallback chain, the named subagents,
            the channels, the reply sounds' preview)

The drift guard
---------------
    usage: python3 scripts/gen-studio-settings.py [--check] [--table]

--check (make lint-studio-settings, part of make test) fails when:
  * the .inc is not what this script makes from webui.html now -- a field
    added to (or changed in) the web table has not reached Studio;
  * a web field has a type Studio's renderer does not know and no SPECIAL or
    LINK entry;
  * a SPECIAL or LINK entry names a path the web table no longer has;
  * a SPECIAL entry's evidence (a string the hand-built card uses) is gone
    from studio/MasterDetail.pas -- the card was removed, so the field would
    silently vanish from Studio.
--table prints the parity table (docs/studio-parity.md).
"""
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WEBUI = os.path.join(ROOT, "src", "pkg", "gateway", "webui.html")
OUT = os.path.join(ROOT, "src", "pkg", "component", "PasClaw.Client.SettingsSchema.inc")
STUDIO = os.path.join(ROOT, "studio", "MasterDetail.pas")

# The types Studio's generic renderer draws.
GENERIC_TYPES = {
    "bool", "num", "text", "path", "url", "secret", "select", "model",
    "provider", "channel", "list", "json", "headers",
}

# Which Studio Settings page each web section's generic fields land on. The
# names are the page captions in studio/MasterDetail.pas (SETTINGS_SECTIONS).
SECTION_PAGE = {
    "models": "Providers",
    "agent": "Agent",
    "voice": "Voice",
    "tools": "Tools & safety",
    "memory": "Memory & knowledge",
    "mcp": "MCP servers",
    "gateway": "Gateway",
    "channels": "Channels",
    "scheduling": "Scheduling",
    "diagnostics": "Diagnostics",
    "workspaces": "Workspace",
    "backup": "Workspace",
    "advanced": "Advanced",
}

# Fields one of Studio's hand-built cards already covers:
#   path: (where, evidence string that card's code holds in MasterDetail.pas,
#          the key Studio registers that card under -- SsRegisterCard -- so a
#          search that matches the field keeps the card in view)
VOICE_TTS = "Voice > Reading aloud"
VOICE_STT = "Voice > Dictation"
SPECIAL = {
    "default_provider": ("Providers > Main model", "default_provider", "providers-main"),
    "default_model": ("Providers > Main model", "default_model", "providers-main"),
    "providers": ("Providers > Main model and Second model", "FProviderKeyEdit", "providers-main"),
    "auto_router.enabled": ("Providers > Second model (Route easy turns to it)", "FProviderRouteCheck", "providers-second"),
    "auto_router.easy_provider": ("Providers > Second model (Route easy turns to it)", "easy_provider", "providers-second"),
    "auto_router.easy_model": ("Providers > Second model (Route easy turns to it)", "easy_model", "providers-second"),
    "$voice": ("Voice (this page is the voice setup)", "BuildVoiceSettingsPanel", "voice-tts"),
    "tts.engine": (VOICE_TTS, "FVoTtsEngine", "voice-tts"),
    "tts.replicate_model": (VOICE_TTS, "'replicate_model'", "voice-tts"),
    "tts.replicate_via": (VOICE_TTS, "'replicate_via'", "voice-tts"),
    "tts.replicate_api_key": (VOICE_TTS, "'replicate_api_key'", "voice-tts"),
    "tts.voice": (VOICE_TTS, "FVoRVoice", "voice-tts"),
    "tts.gemini_voice": (VOICE_TTS, "'gemini_voice'", "voice-tts"),
    "tts.openai_base_url": (VOICE_TTS, "'openai_base_url'", "voice-tts"),
    "tts.openai_api_key": (VOICE_TTS, "'openai_api_key'", "voice-tts"),
    "tts.openai_model": (VOICE_TTS, "'openai_model'", "voice-tts"),
    "tts.openai_voice": (VOICE_TTS, "'openai_voice'", "voice-tts"),
    "tts.sherpa_voice": (VOICE_TTS, "'sherpa_voice'", "voice-tts"),
    "tts.wyoming": (VOICE_TTS, "FVoTWy", "voice-tts"),
    "tts.wyoming_voice": (VOICE_TTS, "'wyoming_voice'", "voice-tts"),
    "tts.windows_voice": (VOICE_TTS, "'windows_voice'", "voice-tts"),
    "tts.darian_voice": (VOICE_TTS, "'darian_voice'", "voice-tts"),
    "stt.engine": (VOICE_STT, "FVoSttEngine", "voice-stt"),
    "stt.model": (VOICE_STT, "FVoWModel", "voice-stt"),
    "stt.sherpa_model": (VOICE_STT, "'sherpa_model'", "voice-stt"),
    "stt.wyoming": (VOICE_STT, "FVoSWy", "voice-stt"),
    "stt.language": (VOICE_STT, "FVoLang", "voice-stt"),
    "$workspaces": ("Workspace > Workspaces", "FWsCard", "ws-workspaces"),
    "$backups": ("Workspace > Backups", "FBkCard", "ws-backups"),
    "$export": ("Workspace > Workspace transfer (Save ZIP)", "WorkspaceExportClick", "ws-transfer"),
    "$import": ("Workspace > Workspace transfer (Import ZIP)", "WorkspaceImportClick", "ws-transfer"),
    "$doctor": ("Workspace > Check this install", "FDrCard", "ws-doctor"),
}

# Fields shown as a row with a button: path: (target, button caption, note)
#   target  tab:<Studio tab caption> | page:<Settings page> | web:<hash>
# A web: target sends a person to the browser; none is left.
LINK = {
    "skills": ("tab:Skills", "Open Skills", "The Skills tab installs and removes them."),
    "mcp_servers": ("tab:MCP", "Open MCP", "The MCP tab adds, signs in to and removes servers."),
    "crons": ("tab:Cron", "Open Cron", "The Cron tab adds, runs and removes jobs."),
}

# Fields drawn with one of Studio's list editors (studio/PasclawSettingsLists.pas,
# their checks in PasClaw.Client.SettingsLists): path: (editor, evidence string
# MasterDetail.pas holds where it builds that editor)
EDITOR = {
    "fallbacks": ("fallbacks", "TSsListEditor"),
    "subagents": ("subagents", "TSsListEditor"),
    "channels": ("channels", "TSsListEditor"),
    "$sounds": ("sounds", "SoundsPreview"),
}

# For the parity table only: the web fields Studio's Settings had a control
# for before it drew them from this schema (2026-12-20).
BEFORE = set("""default_provider default_model providers fallbacks auto_router.enabled
auto_router.easy_provider auto_router.easy_model $voice tts.engine tts.replicate_model
tts.replicate_via tts.replicate_api_key tts.voice tts.gemini_voice tts.openai_base_url
tts.openai_api_key tts.openai_model tts.openai_voice tts.sherpa_voice tts.wyoming
tts.wyoming_voice tts.windows_voice tts.darian_voice stt.engine stt.model stt.sherpa_model
stt.wyoming stt.language computer_use.enabled computer_use.control web_fetch_enabled
subagents_enabled workflows_enabled worktree.enabled vault_tools_enabled cron_tool_enabled
desktop_tools_enabled agent_tools_enabled permissions_ask_before execute_code.default_lang
$workspaces $backups $doctor $export $import""".split())

KIND = {
    "bool": "sfBool", "num": "sfNum", "text": "sfText", "path": "sfPath",
    "url": "sfUrl", "secret": "sfSecret", "select": "sfSelect", "model": "sfModel",
    "provider": "sfProvider", "channel": "sfChannel", "list": "sfList",
    "json": "sfJson", "headers": "sfHeaders", "cards": "sfCards",
    "fallbacks": "sfFallbacks", "action": "sfAction",
}


# ---- a reader for the JavaScript literals SET_SECTIONS is written in ----

class JS:
    def __init__(self, src, consts):
        self.s = src
        self.i = 0
        self.consts = consts

    def ws(self):
        s = self.s
        while self.i < len(s):
            c = s[self.i]
            if c in " \t\r\n":
                self.i += 1
            elif s.startswith("//", self.i):
                self.i = s.index("\n", self.i)
            elif s.startswith("/*", self.i):
                self.i = s.index("*/", self.i) + 2
            else:
                break

    def peek(self):
        self.ws()
        return self.s[self.i] if self.i < len(self.s) else ""

    def eat(self, ch):
        self.ws()
        if not self.s.startswith(ch, self.i):
            raise SyntaxError("expected %r at %r" % (ch, self.s[self.i:self.i + 60]))
        self.i += len(ch)

    def string(self):
        q = self.s[self.i]
        self.i += 1
        out = []
        while True:
            c = self.s[self.i]
            if c == "\\":
                n = self.s[self.i + 1]
                if n == "u":
                    out.append(chr(int(self.s[self.i + 2:self.i + 6], 16)))
                    self.i += 6
                    continue
                out.append({"n": "\n", "t": "\t"}.get(n, n))
                self.i += 2
                continue
            if c == q:
                self.i += 1
                return "".join(out)
            out.append(c)
            self.i += 1

    def value(self):
        c = self.peek()
        if c in "\"'":
            return self.string()
        if c == "[":
            self.i += 1
            arr = []
            while self.peek() != "]":
                arr.append(self.value())
                if self.peek() == ",":
                    self.i += 1
            self.i += 1
            return arr
        if c == "{":
            self.i += 1
            obj = {}
            while self.peek() != "}":
                m = re.compile(r"[A-Za-z_$][\w$]*").match(self.s, self.i)
                if m:
                    key = m.group(0)
                    self.i = m.end()
                else:
                    key = self.string()
                self.eat(":")
                obj[key] = self.value()
                if self.peek() == ",":
                    self.i += 1
            self.i += 1
            return obj
        m = re.compile(r"-?\d+(\.\d+)?").match(self.s, self.i)
        if m:
            self.i = m.end()
            return float(m.group(0)) if m.group(1) else int(m.group(0))
        m = re.compile(r"[A-Za-z_$][\w$]*").match(self.s, self.i)
        if m:
            self.i = m.end()
            w = m.group(0)
            if w == "true":
                return True
            if w == "false":
                return False
            if w == "null":
                return None
            if w == "SET_F":
                self.eat("(")
                args = []
                while self.peek() != ")":
                    args.append(self.value())
                    if self.peek() == ",":
                        self.i += 1
                self.i += 1
                path, typ, label, desc = args[:4]
                f = {"path": path, "type": typ, "label": label, "desc": desc}
                f.update(args[4] if len(args) > 4 else {})
                return f
            if w in self.consts:
                return self.consts[w]
            raise SyntaxError("unknown identifier " + w)
        raise SyntaxError("cannot read %r" % self.s[self.i:self.i + 60])


def read_sections(html):
    consts = {}
    for name in ("SET_LOG_LEVELS", "SET_CHANNEL_KINDS"):
        m = re.search(r"const %s = " % name, html)
        if m:
            consts[name] = JS(html[m.end():], {}).value()
    m = re.search(r"const SET_SECTIONS = ", html)
    if not m:
        raise SystemExit("gen-studio-settings: no SET_SECTIONS in webui.html")
    return JS(html[m.end():], consts).value()


# ---- Pascal output ----

def plain(s):
    """The web's text for a plain label: no markdown code ticks, ASCII quotes."""
    s = s.replace("`", "")
    for a, b in (("\u201c", '"'), ("\u201d", '"'), ("\u2018", "'"), ("\u2019", "'"),
                 ("\u2013", "-"), ("\u2014", "--"), ("\u2026", "...")):
        s = s.replace(a, b)
    if any(ord(c) > 126 for c in s):
        raise SystemExit("gen-studio-settings: non-ASCII text left in %r" % s)
    return s


def pas(s, indent="    "):
    """A Pascal string expression; pieces under 200 chars (Delphi refuses
    literals over 255)."""
    s = plain(s)
    if s == "":
        return "''"
    parts = []
    while s:
        cut = 180
        if len(s) > cut:
            sp = s.rfind(" ", 0, cut)
            cut = sp + 1 if sp > 60 else cut
        parts.append("'" + s[:cut].replace("'", "''") + "'")
        s = s[cut:]
    return (" +\n" + indent).join(parts)


def numtext(v):
    if v is None:
        return ""
    if isinstance(v, float) and v.is_integer():
        v = int(v)
    return str(v)


def placement(f):
    p = f["path"]
    if p in SPECIAL:
        return "swSpecial"
    if p in LINK:
        return "swLink"
    if p in EDITOR:
        return "swEditor"
    return "swGeneric"


def problems(sections):
    out = []
    paths = set()
    for s in sections:
        if s["id"] not in SECTION_PAGE:
            out.append("web section %r has no Studio page in SECTION_PAGE" % s["id"])
        for g in s["groups"]:
            for f in g["fields"]:
                paths.add(f["path"])
                if f["type"] not in KIND:
                    out.append("%s: web type %r is unknown here" % (f["path"], f["type"]))
                elif (f["type"] not in GENERIC_TYPES and f["path"] not in SPECIAL
                      and f["path"] not in LINK and f["path"] not in EDITOR):
                    out.append("%s: type %r needs a SPECIAL, LINK or EDITOR entry" % (f["path"], f["type"]))
    for p, (target, _, _) in LINK.items():
        if target.startswith("web:"):
            out.append("%s: a LINK to the web UI sends Studio to the browser; give it a Studio page" % p)
    for p in list(SPECIAL) + list(LINK) + list(EDITOR):
        if p not in paths:
            out.append("%s: marked SPECIAL/LINK but the web table has no such field" % p)
    try:
        studio = open(STUDIO, encoding="utf-8", errors="replace").read()
    except OSError:
        studio = None
    if studio is not None:
        for p, (ed, ev) in EDITOR.items():
            if ev not in studio:
                out.append("%s: drawn by Studio's %s editor, but %r is gone from MasterDetail.pas"
                           % (p, ed, ev))
        for p, (where, ev, card) in SPECIAL.items():
            if ev not in studio:
                out.append("%s: marked as covered by %s, but %r is gone from MasterDetail.pas"
                           % (p, where, ev))
            if "SsRegisterCard('%s'" % card not in studio:
                out.append("%s: its card %r is not registered (SsRegisterCard) in MasterDetail.pas,"
                           " so a search for it would show nothing" % (p, card))
    return out


def generate(sections):
    secs, groups, fields, opts = [], [], [], []
    for s in sections:
        secs.append(s)
        for g in s["groups"]:
            groups.append((len(secs) - 1, g))
            for f in g["fields"]:
                fields.append((len(groups) - 1, f))
                for o in f.get("opts") or []:
                    opts.append((len(fields) - 1, o[0], o[1]))
    L = []
    w = L.append
    w("{ Generated by scripts/gen-studio-settings.py from the web UI's SET_SECTIONS")
    w("  (src/pkg/gateway/webui.html). Do not edit: change the web table or the")
    w("  script, run it, and commit both. make lint-studio-settings checks it. }")
    w("")
    w("const")
    w("  SS_SECTION_COUNT = %d;" % len(secs))
    w("  SS_GROUP_COUNT = %d;" % len(groups))
    w("  SS_FIELD_COUNT = %d;" % len(fields))
    w("  SS_OPT_COUNT = %d;" % len(opts))
    w("")
    w("  SS_SECTIONS: array[0..SS_SECTION_COUNT - 1] of TSsSectionDef = (")
    rows = []
    for s in secs:
        rows.append("    (Id: %s; Title: %s; Page: %s;\n     Intro: %s)" % (
            pas(s["id"]), pas(s["title"]), pas(SECTION_PAGE.get(s["id"], "Advanced")),
            pas(s.get("intro", ""), "      ")))
    w(",\n".join(rows))
    w("  );")
    w("")
    w("  SS_GROUPS: array[0..SS_GROUP_COUNT - 1] of TSsGroupDef = (")
    rows = []
    for si, g in groups:
        rows.append("    (Section: %d; Title: %s;\n     Desc: %s)" % (
            si, pas(g["title"]), pas(g.get("desc", ""), "      ")))
    w(",\n".join(rows))
    w("  );")
    w("")
    w("  SS_FIELDS: array[0..SS_FIELD_COUNT - 1] of TSsFieldDef = (")
    rows = []
    for gi, f in fields:
        typ = f["type"]
        d = f.get("def")
        if d is None:
            deftext = ""
        else:
            deftext = json.dumps(d, separators=(",", ":"), ensure_ascii=True)
        p = f["path"]
        where = placement(f)
        note, target, caption, card = "", "", "", ""
        if where == "swSpecial":
            note = SPECIAL[p][0]
            card = SPECIAL[p][2]
        elif where == "swLink":
            target, caption, note = LINK[p]
        elif where == "swEditor":
            card = EDITOR[p][0]
        extra = ""
        if f.get("paths"):
            extra = " ".join(f["paths"])
        flags = []
        if f.get("mono"):
            flags.append("sffMono")
        if f.get("required"):
            flags.append("sffRequired")
        if f.get("float"):
            flags.append("sffFloat")
        rows.append(
            "    (Group: %d; Path: %s; Kind: %s;\n"
            "     Caption: %s;\n"
            "     Desc: %s;\n"
            "     Def: %s; MinV: %s; MaxV: %s; Units: %s; Live: %d;\n"
            "     Where: %s; Note: %s;\n"
            "     Target: %s; Button: %s; Card: %s;\n"
            "     Paths: %s; Placeholder: %s; Prov: %s; NoneText: %s; Flags: [%s])" % (
                gi, pas(p), KIND[typ], pas(f.get("label", ""), "      "),
                pas(f.get("desc", ""), "      "), pas(deftext), pas(numtext(f.get("min"))),
                pas(numtext(f.get("max"))), pas(f.get("unit", "")), int(f.get("live", 0)),
                where, pas(note, "      "), pas(target), pas(caption), pas(card), pas(extra),
                pas(f.get("placeholder", "")), pas(f.get("prov", "")), pas(f.get("none", "")),
                ", ".join(flags)))
    w(",\n".join(rows))
    w("  );")
    w("")
    if opts:
        w("  SS_OPTS: array[0..SS_OPT_COUNT - 1] of TSsOptDef = (")
        w(",\n".join("    (Field: %d; Value: %s; Caption: %s)" % (fi, pas(v), pas(c, "      "))
                     for fi, v, c in opts))
        w("  );")
    return "\n".join(L) + "\n"


def table(sections):
    """The parity table: per web section, its fields and how Studio shows them."""
    out = []
    tot = {"generic": 0, "special": 0, "link": 0, "editor": 0}
    out.append("| Web section | Web fields | In Studio before | In Studio now | Studio page | Drawn from the schema | Covered by a Studio card | Studio list editor | Button to another tab |")
    out.append("|---|---:|---:|---:|---|---:|---:|---:|---:|")
    before_all = 0
    detail = []
    for s in sections:
        c = {"generic": 0, "special": 0, "link": 0, "editor": 0}
        for g in s["groups"]:
            for f in g["fields"]:
                k = placement(f)[2:].lower()
                c[k] += 1
                tot[k] += 1
                how = {"generic": "schema (%s)" % f["type"],
                       "special": "card: " + SPECIAL.get(f["path"], ("",))[0],
                       "link": "button: " + LINK.get(f["path"], ("",))[0],
                       "editor": "Studio editor: " + EDITOR.get(f["path"], ("",))[0]}[k]
                detail.append("| %s | %s | `%s` | %s |" % (s["title"], g["title"], f["path"], how))
        n = sum(c.values())
        b = sum(1 for g in s["groups"] for f in g["fields"] if f["path"] in BEFORE)
        before_all += b
        out.append("| %s | %d | %d | %d | %s | %d | %d | %d | %d |" % (
            s["title"], n, b, n, SECTION_PAGE.get(s["id"], "?"), c["generic"], c["special"],
            c["editor"], c["link"]))
    out.append("| **All** | **%d** | **%d** | **%d** | | **%d** | **%d** | **%d** | **%d** |" % (
        sum(tot.values()), before_all, sum(tot.values()), tot["generic"], tot["special"],
        tot["editor"], tot["link"]))
    out.append("")
    out.append("| Section | Group | Key | How Studio shows it |")
    out.append("|---|---|---|---|")
    out.extend(detail)
    return "\n".join(out) + "\n"


def main(argv):
    html = open(WEBUI, encoding="utf-8").read()
    sections = read_sections(html)
    if "--table" in argv:
        sys.stdout.write(table(sections))
        return 0
    bad = problems(sections)
    for b in bad:
        print("gen-studio-settings: " + b, file=sys.stderr)
    if bad:
        return 1
    text = generate(sections)
    if "--check" in argv:
        try:
            have = open(OUT, encoding="utf-8").read()
        except OSError:
            have = ""
        if have != text:
            print("gen-studio-settings: %s is out of date with webui.html's SET_SECTIONS;"
                  " run python3 scripts/gen-studio-settings.py and commit it" % os.path.relpath(OUT, ROOT),
                  file=sys.stderr)
            return 1
        n = sum(len(g["fields"]) for s in sections for g in s["groups"])
        print("studio settings: %d web fields, all in the Studio schema" % n)
        return 0
    with open(OUT, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(text)
    print("wrote " + os.path.relpath(OUT, ROOT))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
