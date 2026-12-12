#!/usr/bin/env python3
"""`pasclaw update` end to end on Linux, against a fake GitHub API that
serves a release the way release-artifacts.yml publishes it.

A copy of the binary is updated, never the build itself. Checked:
  - --check names this platform's tarball and changes nothing;
  - an update replaces the binary with the tarball's `pasclaw`, byte for
    byte (the payload holds every byte value: the old download decoded the
    body as UTF-8 and mangled it), executable, with no .new file and no
    work folder left behind;
  - a sha256 digest the download does not match stops it, binary untouched;
  - a release already installed (or older) downloads nothing;
  - a release without this platform's asset says so and changes nothing;
  - a failed download changes nothing;
  - the work folder, seen while the download is served, is new, randomly
    named and readable only by this user (0700): a predictable name
    another user could make first would let them plant the `pasclaw`
    that gets installed.

usage: update_e2e.py <pasclaw-binary>
"""
import hashlib
import http.server
import io
import json
import os
import platform
import re
import shutil
import socket
import stat
import subprocess
import sys
import tarfile
import tempfile
import threading

STATE = {"release": None, "files": {}, "downloads": 0, "tmp": None, "seen": []}


def fail(msg, out=None):
    print("FAIL: " + msg)
    if out:
        print("---- output (tail) ----\n" + "\n".join(out.splitlines()[-30:]))
    sys.exit(1)


def ok(msg):
    print("  ok   " + msg)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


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
            # The work folder as it stands while pasclaw downloads into it.
            STATE["seen"].append([(n, os.lstat(os.path.join(STATE["tmp"], n)).st_mode)
                                  for n in os.listdir(STATE["tmp"])])
            self.send(200, STATE["files"][self.path[4:]], "application/octet-stream")
        else:
            self.send(404, b'{"message":"Not Found"}', "application/json")


def tarball(top, payload):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as t:
        for name, data, mode in ((top + "/pasclaw", payload, 0o755),
                                 (top + "/README.md", b"readme\n", 0o644)):
            info = tarfile.TarInfo(name)
            info.size = len(data)
            info.mode = mode
            t.addfile(info, io.BytesIO(data))
    return buf.getvalue()


def main():
    if len(sys.argv) != 2:
        print(__doc__)
        sys.exit(2)
    src_bin = os.path.abspath(sys.argv[1])
    arch = {"x86_64": "x86_64", "amd64": "x86_64",
            "aarch64": "aarch64", "arm64": "aarch64"}.get(platform.machine().lower())
    if arch is None or not sys.platform.startswith("linux"):
        print("update_e2e: skipped (Linux x86_64/aarch64 only)")
        return

    work = tempfile.mkdtemp(prefix="pasclaw-update-e2e-")
    port = free_port()
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    base = "http://127.0.0.1:%d" % port
    try:
        bindir = os.path.join(work, "bin")
        tmp = os.path.join(work, "tmp")
        home = os.path.join(work, "home")
        for d in (bindir, tmp, home):
            os.makedirs(d)
        STATE["tmp"] = tmp
        target = os.path.join(bindir, "pasclaw")
        shutil.copy2(src_bin, target)
        original = open(target, "rb").read()

        env = {k: v for k, v in os.environ.items()
               if k.lower() not in ("http_proxy", "https_proxy", "all_proxy", "no_proxy")}
        env.update(HOME=home, TMPDIR=tmp, TEMP=tmp, TMP=tmp, NO_COLOR="1",
                   PASCLAW_UPDATE_API=base)

        def run(*args):
            p = subprocess.run([target, "update", "--repo", "o/r"] + list(args),
                               env=env, capture_output=True, text=True, timeout=120)
            return p.returncode, p.stdout + p.stderr

        def unchanged(what, out):
            if open(target, "rb").read() != original:
                fail(what + ": the binary changed", out)
            if os.path.exists(target + ".new"):
                fail(what + ": pasclaw.new left behind", out)
            if os.listdir(tmp):
                fail(what + ": work folder left behind: %s" % os.listdir(tmp), out)

        # Every byte value, more than once: a UTF-8 round trip cannot keep it.
        payload = b"\x7fELF" + bytes(range(256)) * 300 + b"\xff\xfe\x00\x80"
        name = "pasclaw-99.0.0-linux-%s.tar.gz" % arch
        tgz = tarball("pasclaw-99.0.0-linux-%s" % arch, payload)

        def asset(n, data=None, digest=True):
            a = {"name": n, "browser_download_url": base + "/dl/" + n,
                 "size": len(data) if data else 1}
            if data is not None and digest:
                a["digest"] = "sha256:" + hashlib.sha256(data).hexdigest()
            return a

        def release(tag, assets):
            STATE["release"] = {"tag_name": tag, "name": tag,
                                "html_url": "https://example.invalid/" + tag,
                                "assets": assets}

        windows_only = [asset("PasClaw-99.0.0-x64-setup.zip"),
                        asset("PasClaw-99.0.0-x64-portable.zip"),
                        asset("PasClaw-99.0.0-x86-setup.zip")]
        STATE["files"] = {name: tgz}

        # Already installed.
        release("v0.0.1", windows_only + [asset(name, tgz)])
        code, out = run()
        if code != 0 or "up to date" not in out or STATE["downloads"]:
            fail("an older release should be up to date, nothing downloaded", out)
        unchanged("up to date", out)
        ok("an older release: up to date, nothing downloaded")

        # No asset for this platform.
        release("v99.0.0", windows_only)
        code, out = run()
        if code != 0 or ("no *-linux-%s.tar.gz" % arch) not in out or STATE["downloads"]:
            fail("a release without a linux tarball should say so", out)
        unchanged("no asset", out)
        ok("a release without this platform's tarball says so")

        # --check names the asset and changes nothing.
        release("v99.0.0", windows_only + [asset(name, tgz)])
        code, out = run("--check")
        if code != 0 or name not in out or STATE["downloads"]:
            fail("--check should name %s and download nothing" % name, out)
        unchanged("--check", out)
        ok("--check names " + name)

        # A digest the bytes do not match.
        bad = asset(name, tgz)
        bad["digest"] = "sha256:" + "0" * 64
        release("v99.0.0", windows_only + [bad])
        code, out = run()
        if code == 0 or "checksum mismatch" not in out:
            fail("a wrong sha256 should stop the update", out)
        unchanged("checksum mismatch", out)
        ok("a sha256 mismatch stops it, binary untouched")

        # The download fails.
        gone = asset("pasclaw-99.0.0-linux-%s.tar.gz" % arch, tgz)
        gone["browser_download_url"] = base + "/dl/missing"
        release("v99.0.0", windows_only + [gone])
        code, out = run()
        if code == 0 or "download failed" not in out:
            fail("a 404 download should fail the update", out)
        unchanged("download 404", out)
        ok("a failed download changes nothing")

        # The update itself.
        release("v99.0.0", windows_only + [asset(name, tgz)])
        code, out = run()
        if code != 0:
            fail("update exited %d" % code, out)
        if "sha256 matches" not in out:
            fail("the digest should have been checked", out)
        got = open(target, "rb").read()
        if got != payload:
            fail("the binary is not the tarball's pasclaw (%d bytes, want %d)"
                 % (len(got), len(payload)), out)
        if not os.stat(target).st_mode & stat.S_IXUSR:
            fail("the new binary is not executable", out)
        if os.path.exists(target + ".new") or os.listdir(tmp):
            fail("leftovers after the update: %s" % os.listdir(tmp), out)
        ok("updated: byte-exact, executable, sha256 checked, nothing left behind")

        work_dirs = STATE["seen"][-1]
        if (len(work_dirs) != 1 or not re.fullmatch(r"pasclaw-update-[0-9a-f]{24}", work_dirs[0][0])
                or not stat.S_ISDIR(work_dirs[0][1]) or stat.S_IMODE(work_dirs[0][1]) != 0o700):
            fail("the work folder should be one new pasclaw-update-<random> dir, mode 0700: %s"
                 % [(n, oct(m)) for n, m in work_dirs], out)
        ok("the work folder is %s..., mode 0700" % work_dirs[0][0][:20])

        # No digest listed: still installs, without claiming a check.
        shutil.copy2(src_bin, target)
        release("v99.0.0", [asset(name, tgz, digest=False)])
        code, out = run()
        if code != 0 or open(target, "rb").read() != payload or "sha256" in out:
            fail("an asset without a digest should install, unchecked", out)
        ok("an asset without a digest installs, no check claimed")
        names = set(n for seen in STATE["seen"] for n, _ in seen)
        if len(names) != len(STATE["seen"]):
            fail("each update should use a new work folder name: %s" % sorted(names))
        ok("each of the %d downloads used a new work folder name" % len(names))
    finally:
        srv.shutdown()
        shutil.rmtree(work, ignore_errors=True)
    print("update_e2e: OK")


if __name__ == "__main__":
    main()
