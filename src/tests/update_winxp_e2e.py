#!/usr/bin/env python3
"""The Windows XP build's update, end to end, on this machine.

That build (Free Pascal, 32-bit Windows; docs/windows-xp.md) updates from
its own release asset, pasclaw-<ver>-winxp-x86.zip, by replacing
pasclaw.exe in place. Its code is the same on every platform, so it is run
here through src/tests/updater_winxp_driver.pas against a fake GitHub API.
Checked:
  - it picks the -winxp-x86.zip and nothing else: a release without one
    says "this release has no Windows XP build" and downloads nothing,
    though that release has the Delphi -x86-setup.zip;
  - an update puts the zip's pasclaw.exe in place byte for byte, keeps the
    one that was there as pasclaw.exe.old, and leaves no .new file and no
    work folder; the next update replaces that backup;
  - a sha256 the download does not match stops it, nothing changed;
  - a zip without pasclaw.exe, or whose pasclaw.exe is not a program,
    changes nothing;
  - the old program cannot be moved aside: nothing changed;
  - the new one cannot be put in place: the old one is moved back;
  - a download that fails changes nothing and says how to update by hand.

usage: update_winxp_e2e.py <updater_winxp_driver>
"""
import hashlib
import http.server
import io
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import zipfile

STATE = {"release": None, "files": {}, "downloads": 0}


def fail(msg, out=None):
    print("FAIL: " + msg)
    if out:
        print("---- output ----\n" + out)
    sys.exit(1)


def ok(msg):
    print("  ok   " + msg)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, body, ctype):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/repos/o/r/releases/latest":
            self.send(200, json.dumps(STATE["release"]).encode(), "application/json")
        elif self.path.startswith("/dl/") and self.path[4:] in STATE["files"]:
            STATE["downloads"] += 1
            self.send(200, STATE["files"][self.path[4:]], "application/octet-stream")
        else:
            if self.path.startswith("/dl/"):
                STATE["downloads"] += 1
            self.send(404, b'{"message":"Not Found"}', "application/json")


def xp_zip(top, exe):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr(top + "/README.txt", "readme\r\n")
        if exe is not None:
            z.writestr(top + "/pasclaw.exe", exe)
        z.writestr(top + "/licenses/LGPL-2.txt", "text\r\n")
    return buf.getvalue()


def program(tag):
    """An "exe": MZ, every byte value, and a tag to tell two apart."""
    return b"MZ" + bytes(range(256)) * 8 + tag


def main():
    if len(sys.argv) != 2:
        print(__doc__)
        sys.exit(2)
    driver = os.path.abspath(sys.argv[1])
    work = tempfile.mkdtemp(prefix="pasclaw-update-winxp-e2e-")
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    base = "http://127.0.0.1:%d" % port
    try:
        bindir = os.path.join(work, "bin")
        tmp = os.path.join(work, "tmp")
        for d in (bindir, tmp):
            os.makedirs(d)
        target = os.path.join(bindir, "pasclaw.exe")
        original = program(b"the one installed")
        env = {k: v for k, v in os.environ.items()
               if k.lower() not in ("http_proxy", "https_proxy", "all_proxy", "no_proxy")}
        env.update(HOME=work, TMPDIR=tmp, TEMP=tmp, TMP=tmp, PASCLAW_UPDATE_API=base)

        def reset():
            for n in os.listdir(bindir):
                os.remove(os.path.join(bindir, n))
            with open(target, "wb") as f:
                f.write(original)
            STATE["downloads"] = 0

        def run(*args):
            p = subprocess.run([driver] + list(args), env=env, capture_output=True,
                               text=True, timeout=120)
            return p.returncode, p.stdout + p.stderr

        def asset(name, data=b"x", digest=True):
            STATE["files"][name] = data
            a = {"name": name, "size": len(data), "browser_download_url": base + "/dl/" + name}
            if digest:
                a["digest"] = "sha256:" + hashlib.sha256(data).hexdigest()
            return a

        def release(assets, tag="v99.0.0"):
            STATE["release"] = {"tag_name": tag, "name": tag,
                                "html_url": base + "/releases/" + tag, "assets": assets}

        def unchanged(what, out):
            if sorted(os.listdir(bindir)) != ["pasclaw.exe"]:
                fail(what + ": the folder holds %s" % sorted(os.listdir(bindir)), out)
            if open(target, "rb").read() != original:
                fail(what + ": pasclaw.exe changed", out)
            if os.listdir(tmp):
                fail(what + ": work folder left behind: %s" % os.listdir(tmp), out)

        delphi = [asset("PasClaw-99.0.0-x86-setup.zip"), asset("PasClaw-99.0.0-x64-setup.zip"),
                  asset("PasClaw-99.0.0-x86-portable.zip"), asset("pasclaw-99.0.0-dos.zip"),
                  asset("pasclaw-99.0.0-linux-x86_64.tar.gz")]
        top = "pasclaw-99.0.0-winxp-x86"
        new1 = program(b"the first update")
        zip1 = xp_zip(top, new1)

        # 1. Its own zip is picked, out of every asset of a release.
        reset()
        release(delphi + [asset(top + ".zip", zip1)])
        rc, out = run("check")
        if rc != 0 or ("asset=%s.zip" % top) not in out:
            fail("check does not pick the -winxp-x86.zip", out)
        unchanged("check", out)
        ok("the Windows XP build picks " + top + ".zip")

        # 2. A release without one: said plainly, and nothing downloaded,
        #    though the Delphi 32-bit installer is right there.
        release(delphi)
        for mode in (("check",), ("apply", target)):
            rc, out = run(*mode)
            if rc != 3 or "this release has no Windows XP build" not in out \
                    or "pasclaw-99.0.0-winxp-x86.zip" not in out or "asset=\n" not in out:
                fail("%s on a release with no XP zip: exit %d" % (mode[0], rc), out)
            if STATE["downloads"]:
                fail("%s on a release with no XP zip downloaded something" % mode[0], out)
            unchanged(mode[0] + " with no XP zip", out)
        ok("a release with no XP zip: \"this release has no Windows XP build\", nothing downloaded")

        # 3. The update.
        release(delphi + [asset(top + ".zip", zip1)])
        rc, out = run("apply", target)
        if rc != 0 or "checked=True" not in out or "done=replaced" not in out:
            fail("apply: exit %d" % rc, out)
        if open(target, "rb").read() != new1:
            fail("apply: pasclaw.exe is not the zip's, byte for byte", out)
        if sorted(os.listdir(bindir)) != ["pasclaw.exe", "pasclaw.exe.old"]:
            fail("apply: the folder holds %s" % sorted(os.listdir(bindir)), out)
        if open(target + ".old", "rb").read() != original:
            fail("apply: pasclaw.exe.old is not the one that was installed", out)
        if os.listdir(tmp):
            fail("apply: work folder left behind: %s" % os.listdir(tmp), out)
        if "pasclaw.exe.old" not in out or "Restart pasclaw" not in out:
            fail("apply: the message does not name the backup and the restart", out)
        ok("apply replaces pasclaw.exe, keeps pasclaw.exe.old, sha256 checked, no work folder left")

        # 4. The next update replaces that backup.
        new2 = program(b"the second update")
        release(delphi + [asset(top + ".zip", xp_zip(top, new2))])
        rc, out = run("apply", target)
        if rc != 0 or open(target, "rb").read() != new2 or open(target + ".old", "rb").read() != new1:
            fail("a second apply: exit %d, or the backup is not the previous exe" % rc, out)
        ok("the next update replaces the backup with the exe before it")

        # 5. A digest the download does not match.
        reset()
        bad = asset(top + ".zip", zip1)
        bad["digest"] = "sha256:" + "0" * 64
        release(delphi + [bad])
        rc, out = run("apply", target)
        if rc != 1 or "checksum mismatch" not in out:
            fail("a wrong sha256: exit %d" % rc, out)
        unchanged("a wrong sha256", out)
        ok("a sha256 that does not match stops it, nothing changed")

        # 6. Zips that are not this build.
        for what, z, needle in (("a zip without pasclaw.exe", xp_zip(top, None), "no pasclaw.exe in"),
                                ("a pasclaw.exe that is text", xp_zip(top, b"#!/bin/sh\n" * 200),
                                 "is not a Windows program"),
                                ("a file that is no zip", b"not a zip at all", "unzip")):
            reset()
            release(delphi + [asset(top + ".zip", z)])
            rc, out = run("apply", target)
            if rc != 1 or needle not in out:
                fail("%s: exit %d, no %r" % (what, rc, needle), out)
            unchanged(what, out)
        ok("a zip without a pasclaw.exe program in it changes nothing")

        # 7. The moves fail.
        release(delphi + [asset(top + ".zip", zip1)])
        reset()
        rc, out = run("apply", target, "fail-rename-1")
        if rc != 1 or "cannot move" not in out:
            fail("the old exe cannot be moved aside: exit %d" % rc, out)
        unchanged("the old exe cannot be moved aside", out)
        ok("the old exe cannot be moved aside: nothing changed")
        reset()
        rc, out = run("apply", target, "fail-rename-2")
        if rc != 1 or "is back, nothing changed" not in out:
            fail("the new exe cannot be put in place: exit %d" % rc, out)
        unchanged("the new exe cannot be put in place", out)
        ok("the new exe cannot be put in place: the old one is moved back")

        # 8. The download fails.
        reset()
        gone = asset(top + ".zip", zip1)
        gone["browser_download_url"] = base + "/dl/missing"
        release(delphi + [gone])
        rc, out = run("apply", target)
        if rc != 1 or "download failed" not in out or "libeay32.dll" not in out \
                or "github.com/FMXExpress/PasClaw/releases" not in out:
            fail("a failed download: exit %d, or no way to update by hand named" % rc, out)
        unchanged("a failed download", out)
        ok("a failed download changes nothing and says how to update by hand")

        print("update_winxp_e2e: OK")
    finally:
        srv.shutdown()
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
