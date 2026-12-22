#!/usr/bin/env python3
"""scripts/package-retro.sh on the real `make dos` and `make xp` outputs.

    package_retro_test.py DOSDIR XPDIR INDY_DIR

Checks the two release zips it makes (pasclaw-<ver>-dos.zip and
pasclaw-<ver>-winxp-x86.zip): their names, exactly which files they hold,
line endings, DOS 8.3 names and plain ASCII, the licence texts, that no DLL
is in either, that a second run gives the same bytes, and that the inputs
it must refuse are refused. `make test-package-retro` runs it; DOS_TOOLCHAIN
says where the toolchain's licence texts are.
"""
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SCRIPT = os.path.join(ROOT, "scripts", "package-retro.sh")
VER = "9.8.7"
CWSDPMI_SHA256 = "2de899fecaa90632b8b9bdfc0305cb0375e59ae252c37e32d06c1ed3f98a8f44"
# What the Delphi and Linux builds' `pasclaw update` picks an asset by
# (AssetSuffixFor, src/pkg/updater).
UPDATER_SUFFIXES = ["-x64-setup.zip", "-x86-setup.zip", "-linux-x86_64.tar.gz",
                    "-linux-aarch64.tar.gz"]
# The other assets of a release (release-artifacts.yml).
OTHER_ASSETS = ["PasClaw-%s-x64-setup.zip", "PasClaw-%s-x86-setup.zip",
                "PasClaw-%s-x64-portable.zip", "PasClaw-%s-x86-portable.zip",
                "PasClaw-Studio-%s-x64-portable.zip", "PasClaw-Studio-%s-x86-portable.zip",
                "PasClaw-Desktop-%s-x64-portable.zip", "PasClaw-Desktop-%s-x86-portable.zip",
                "pasclaw-%s-linux-x86_64.tar.gz", "pasclaw-%s-linux-aarch64.tar.gz"]
DOS_FILES = ["COPYING.DJ", "COPYING.FPC", "COPYING.GPL", "COPYING.LIB", "CWSDPMI.DOC",
             "CWSDPMI.EXE", "LICENSE.TXT", "NOTICES.TXT", "PCLAW.EXE", "README.TXT"]
XP_FILES = ["LICENSE.txt", "README.txt", "THIRD-PARTY-NOTICES.txt",
            "licenses/CMUdict-LICENSE.txt", "licenses/Darian-LICENSE.txt",
            "licenses/FPC-COPYING.txt", "licenses/Indy-LICENSE.txt", "licenses/LGPL-2.txt",
            "licenses/zpaq-LICENSE.txt", "licenses/zpaq-NOTICE.txt", "pasclaw.exe"]

fails = []


def check(ok, what):
    if not ok:
        fails.append(what)
        print("FAIL: " + what)


def run(indir, outdir, ver=VER, env=None):
    e = dict(os.environ, SOURCE_DATE_EPOCH="1700000000", INDY_DIR=INDY)
    e.pop("GITHUB_ACTIONS", None)
    if env:
        e.update(env)
    p = subprocess.run(["bash", SCRIPT, ver, indir, outdir], env=e,
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    return p.returncode, p.stdout


def sha(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def crlf_only(data):
    """Every line ends CR LF, and there is no CR or LF outside such a pair."""
    return data.endswith(b"\r\n") and b"\n" not in data.replace(b"\r\n", b"") \
        and b"\r" not in data.replace(b"\r\n", b"")


def refused(what, indir, needle, ver=VER, env=None):
    out = tempfile.mkdtemp(dir=TMP)
    rc, text = run(indir, out, ver, env)
    check(rc != 0, "%s: exit %d, want a failure" % (what, rc))
    check(needle in text, "%s: no %r in: %s" % (what, needle, text.strip()[-300:]))
    check(os.listdir(out) == [], "%s: left %s behind" % (what, os.listdir(out)))


def main():
    global INDY, TMP
    if len(sys.argv) != 4:
        print(__doc__)
        return 2
    dosdir, xpdir, INDY = (os.path.abspath(a) for a in sys.argv[1:])
    TMP = tempfile.mkdtemp(prefix="package-retro-test-")
    try:
        return tests(dosdir, xpdir)
    finally:
        shutil.rmtree(TMP, ignore_errors=True)


def tests(dosdir, xpdir):
    ind = os.path.join(TMP, "in")
    os.mkdir(ind)
    shutil.copy(os.path.join(dosdir, "PCLAW.EXE"), ind)
    shutil.copy(os.path.join(dosdir, "CWSDPMI.EXE"), ind)
    shutil.copy(os.path.join(xpdir, "pasclaw.exe"), ind)
    lic = os.path.join(os.environ.get("DOS_TOOLCHAIN") or
                       os.path.expanduser("~/.cache/pasclaw/dos-toolchain"), "licenses")

    out = os.path.join(TMP, "out")
    rc, text = run(ind, out)
    check(rc == 0, "packaging both: exit %d: %s" % (rc, text))
    dos_zip = "pasclaw-%s-dos.zip" % VER
    xp_zip = "pasclaw-%s-winxp-x86.zip" % VER
    check(sorted(os.listdir(out)) == [dos_zip, xp_zip], "OUTDIR holds %s" % sorted(os.listdir(out)))
    if fails:
        return 1

    # The Windows XP build updates from the XP zip, found by how its name
    # ends: the updater's constant and the script's name must agree.
    with open(os.path.join(ROOT, "src", "pkg", "updater", "PasClaw.Updater.pas")) as f:
        m = re.search(r"WinXPAssetSuffix\s*=\s*'([^']+)'", f.read())
    check(m is not None, "PasClaw.Updater.pas has no WinXPAssetSuffix")
    if m:
        check(xp_zip.endswith(m.group(1)) and len(m.group(1)) > 8,
              "%s does not end in the updater's WinXPAssetSuffix %r" % (xp_zip, m.group(1)))
        check(not dos_zip.endswith(m.group(1)), "%s ends in the XP build's suffix" % dos_zip)
        for other in OTHER_ASSETS:
            check(not (other % VER).lower().endswith(m.group(1).lower()),
                  "%s ends in the XP build's suffix" % (other % VER))

    # Names: nothing another build's `pasclaw update` picks by, and no
    # other asset's name.
    for name in (dos_zip, xp_zip):
        for suf in UPDATER_SUFFIXES:
            check(not name.lower().endswith(suf), "%s ends in the updater's %s" % (name, suf))
        check(name not in [a % VER for a in OTHER_ASSETS], "%s is another asset's name" % name)
        check(not name.lower().endswith(("-portable.zip", "-setup.zip", ".tar.gz", ".exe")),
              "%s could be taken for a main build" % name)

    # --- the DOS zip ---
    with zipfile.ZipFile(os.path.join(out, dos_zip)) as z:
        names = z.namelist()
        check(names == ["PCLAW/" + f for f in DOS_FILES], "DOS zip holds %s" % names)
        for n in names:
            for part in n.split("/"):
                check(re.fullmatch(r"[A-Z0-9]{1,8}(\.[A-Z0-9]{1,3})?", part) is not None,
                      "DOS zip: %s is not an 8.3 name" % n)
        data = {n.split("/", 1)[1]: z.read(n) for n in names}
        check(all(i.date_time == (2023, 11, 14, 22, 13, 20) for i in z.infolist()),
              "DOS zip: entries do not carry SOURCE_DATE_EPOCH")
        check(all(i.extra == b"" for i in z.infolist()), "DOS zip: an entry has extra fields")
    with open(os.path.join(ind, "PCLAW.EXE"), "rb") as f:
        check(data["PCLAW.EXE"] == f.read(), "DOS zip: PCLAW.EXE is not the one built")
    check(data["PCLAW.EXE"][:2] == b"MZ" and b"go32stub" in data["PCLAW.EXE"][:4096],
          "DOS zip: PCLAW.EXE is not a go32v2 program")
    check(hashlib.sha256(data["CWSDPMI.EXE"]).hexdigest() == CWSDPMI_SHA256,
          "DOS zip: CWSDPMI.EXE is not release 7, unmodified")
    for n in ("CWSDPMI.DOC", "COPYING.DJ", "COPYING.FPC", "COPYING.LIB", "COPYING.GPL"):
        with open(os.path.join(lic, n), "rb") as f:
            check(data[n] == f.read(), "DOS zip: %s is not the toolchain's, byte for byte" % n)
    for n in DOS_FILES:
        if n.endswith(".EXE"):
            continue
        check(crlf_only(data[n]), "DOS zip: %s is not CR LF throughout" % n)
        # The GPL texts have form feeds between their pages.
        check(all(b in (13, 10, 12) or 32 <= b < 127 for b in data[n]),
              "DOS zip: %s has a byte that is not plain ASCII" % n)
    for n in ("README.TXT", "NOTICES.TXT"):
        long = [l for l in data[n].decode("ascii").split("\r\n") if len(l) > 78]
        check(not long, "DOS zip: %s has lines over 78 columns: %s" % (n, long[:2]))
    readme = data["README.TXT"].decode("ascii")
    for needle in ("PasClaw for DOS " + VER, "null-modem", "pasclaw bridge", "pasclaw gateway",
                   "CWSDPMI.EXE", "docs/dos.md", "486"):
        check(needle in readme, "DOS README.TXT does not mention %r" % needle)
    notices = data["NOTICES.TXT"].decode("ascii")
    # CWSDPMI's terms: users are told of their right to the source, and a
    # site for it is named. copying.dj: where to get DJGPP.
    for needle in ("right to receive the source code", "csdpmi7s.zip", "https://",
                   "Sandmann", "unmodified", "delorie.com/djgpp", "DJ Delorie",
                   "Free Pascal", "COPYING.FPC", "COPYING.DJ", "CWSDPMI.DOC"):
        check(needle in notices, "DOS NOTICES.TXT does not mention %r" % needle)
    check(b"MIT License" in data["LICENSE.TXT"], "DOS LICENSE.TXT is not PasClaw's licence")
    check(b"may be redistributed" in data["CWSDPMI.DOC"], "CWSDPMI.DOC has no terms")

    # --- the XP zip ---
    folder = "pasclaw-%s-winxp-x86/" % VER
    with zipfile.ZipFile(os.path.join(out, xp_zip)) as z:
        names = z.namelist()
        check(names == [folder + f for f in XP_FILES], "XP zip holds %s" % names)
        data = {n[len(folder):]: z.read(n) for n in names}
        check(all(i.extra == b"" for i in z.infolist()), "XP zip: an entry has extra fields")
    check(not [n for n in names if n.lower().endswith(".dll")], "XP zip: holds a DLL")
    with open(os.path.join(ind, "pasclaw.exe"), "rb") as f:
        check(data["pasclaw.exe"] == f.read(), "XP zip: pasclaw.exe is not the one built")
    for n in XP_FILES:
        if n == "pasclaw.exe":
            continue
        check(crlf_only(data[n]), "XP zip: %s is not CR LF throughout" % n)
    readme = data["README.txt"].decode("utf-8")
    for needle in ("Windows XP", "Free Pascal", "libeay32.dll", "ssleay32.dll", "sqlite3.dll",
                   "OpenSSL 1.0.2", "No DLL comes in this zip", "NOT been tried",
                   "PasClaw-%s-x64-setup.zip" % VER, "pasclaw update", "pasclaw.exe.old",
                   "docs/windows-xp.md"):
        check(needle in readme, "XP README.txt does not mention %r" % needle)
    notices = data["THIRD-PARTY-NOTICES.txt"].decode("utf-8")
    for n in XP_FILES:
        if n.startswith("licenses/"):
            check(n.replace("/", "\\") in notices, "XP notices do not name %s" % n)
    check(b"Indy Modified BSD License" in data["licenses/Indy-LICENSE.txt"], "XP zip: Indy licence")
    check(b"Carnegie Mellon" in data["licenses/CMUdict-LICENSE.txt"], "XP zip: CMUdict licence")

    # --- the same inputs give the same bytes ---
    out2 = os.path.join(TMP, "out2")
    rc, text = run(ind, out2)
    check(rc == 0, "second run: exit %d" % rc)
    for name in (dos_zip, xp_zip):
        check(sha(os.path.join(out, name)) == sha(os.path.join(out2, name)),
              "%s differs between two runs" % name)

    # --- one without the other ---
    only_xp = os.path.join(TMP, "only-xp")
    os.mkdir(only_xp)
    shutil.copy(os.path.join(ind, "pasclaw.exe"), only_xp)
    o = os.path.join(TMP, "out-xp")
    rc, text = run(only_xp, o)
    check(rc == 0 and os.listdir(o) == [xp_zip], "only pasclaw.exe: exit %d, %s" % (rc, os.listdir(o)))
    only_dos = os.path.join(TMP, "only-dos")
    os.mkdir(only_dos)
    shutil.copy(os.path.join(ind, "PCLAW.EXE"), only_dos)
    shutil.copy(os.path.join(ind, "CWSDPMI.EXE"), only_dos)
    o = os.path.join(TMP, "out-dos")
    # The DOS zip needs neither Indy nor the sources' licences of the XP one.
    rc, text = run(only_dos, o, env={"INDY_DIR": os.path.join(TMP, "no-indy")})
    check(rc == 0 and os.listdir(o) == [dos_zip], "only the DOS pair: exit %d, %s" % (rc, text))
    empty = os.path.join(TMP, "empty")
    os.mkdir(empty)
    o = os.path.join(TMP, "out-empty")
    rc, text = run(empty, o)
    check(rc == 0 and os.listdir(o) == [] and "warning" in text,
          "nothing to package: exit %d, %s, %r" % (rc, os.listdir(o), text))

    # --- what it must refuse ---
    refused("a version with a slash", ind, "is not a version", ver="1.0/../x")
    refused("an empty version", ind, "is not a version", ver="")

    d = os.path.join(TMP, "half-dos")
    os.mkdir(d)
    shutil.copy(os.path.join(ind, "PCLAW.EXE"), d)
    refused("PCLAW.EXE without CWSDPMI.EXE", d, "no CWSDPMI.EXE beside it")

    d = os.path.join(TMP, "patched-cwsdpmi")
    os.mkdir(d)
    shutil.copy(os.path.join(ind, "PCLAW.EXE"), d)
    with open(os.path.join(ind, "CWSDPMI.EXE"), "rb") as f:
        b = bytearray(f.read())
    b[-1] ^= 1
    with open(os.path.join(d, "CWSDPMI.EXE"), "wb") as f:
        f.write(b)
    refused("a modified CWSDPMI.EXE", d, "unmodified only")

    d = os.path.join(TMP, "win-as-dos")
    os.mkdir(d)
    shutil.copy(os.path.join(ind, "pasclaw.exe"), os.path.join(d, "PCLAW.EXE"))
    shutil.copy(os.path.join(ind, "CWSDPMI.EXE"), d)
    refused("a Windows exe named PCLAW.EXE", d, "a Windows program, not a DOS one")

    d = os.path.join(TMP, "dos-as-win")
    os.mkdir(d)
    shutil.copy(os.path.join(ind, "PCLAW.EXE"), os.path.join(d, "pasclaw.exe"))
    refused("a DOS exe named pasclaw.exe", d, "is not a PE file")

    d = os.path.join(TMP, "text-as-win")
    os.mkdir(d)
    with open(os.path.join(d, "pasclaw.exe"), "w") as f:
        f.write("not a program\n")
    refused("a text file named pasclaw.exe", d, "no MZ signature")

    with open(os.path.join(ind, "pasclaw.exe"), "rb") as f:
        pe = bytearray(f.read())
    off = int.from_bytes(pe[60:64], "little")
    check((int.from_bytes(pe[off + 72:off + 74], "little"),
           int.from_bytes(pe[off + 74:off + 76], "little")) <= (5, 1),
          "the built pasclaw.exe asks for a Windows newer than XP")

    d = os.path.join(TMP, "vista")
    os.mkdir(d)
    b = bytearray(pe)
    b[off + 72:off + 76] = (6).to_bytes(2, "little") + (0).to_bytes(2, "little")
    with open(os.path.join(d, "pasclaw.exe"), "wb") as f:
        f.write(b)
    refused("a pasclaw.exe for Windows 6.0", d, "asks for Windows 6.0 or later")

    d = os.path.join(TMP, "x64")
    os.mkdir(d)
    b = bytearray(pe)
    b[off + 4:off + 6] = b"\x64\x86"
    with open(os.path.join(d, "pasclaw.exe"), "wb") as f:
        f.write(b)
    refused("a 64-bit pasclaw.exe", d, "not a 32-bit x86 program")

    refused("no toolchain licence texts", only_dos, "run 'make dos-toolchain'",
            env={"RETRO_LICENSES": os.path.join(TMP, "no-licenses")})
    refused("no Indy licence", only_xp, "LICENSE-IndyBSD",
            env={"INDY_DIR": os.path.join(TMP, "no-indy")})

    if fails:
        print("package_retro_test: %d FAILED" % len(fails))
        return 1
    print("package_retro_test: OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
