#!/usr/bin/env python3
"""install.sh against a stand-in GitHub on 127.0.0.1.

The server answers the release API (pretty-printed or one-line JSON, or
403 as when the rate limit is hit), the asset downloads and the
/releases/latest redirect. Each case runs install.sh under dash (and the
first under bash too) with HOME, the install folder and the bin folder
in a temp directory, and an `id` shim so the non-root defaults apply even
when the test runs as root. Nothing touches the network or the real home.
"""
import hashlib
import http.server
import io
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SCRIPT = os.path.join(ROOT, "install.sh")
REPO = "acme/pasclaw"

FAILS = []


def check(cond, msg):
    if cond:
        print("  ok: " + msg)
    else:
        print("  FAIL: " + msg)
        FAILS.append(msg)


def make_tarball(ver, arch, extra=None):
    top = "pasclaw-%s-linux-%s" % (ver, arch)
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tf:
        files = {
            top + "/pasclaw": ("#!/bin/sh\necho 'pasclaw %s (stand-in)'\n" % ver, 0o755),
            top + "/libssl.so.1.0.2": ("not a library\n", 0o644),
        }
        for name, body in (extra or {}).items():
            files[top + "/" + name] = (body, 0o644)
        for name, (body, mode) in files.items():
            data = body.encode()
            ti = tarfile.TarInfo(name)
            ti.size = len(data)
            ti.mode = mode
            tf.addfile(ti, io.BytesIO(data))
    return buf.getvalue()


# tag -> {asset name: bytes}; digests as GitHub lists them
RELEASES = {
    "v0.1.0": {"pasclaw-0.1.0-linux-x86_64.tar.gz": make_tarball("0.1.0", "x86_64", {"OLD-ONLY": "x\n"})},
    "v0.2.0": {"pasclaw-0.2.0-linux-x86_64.tar.gz": make_tarball("0.2.0", "x86_64"),
               "pasclaw-0.2.0-linux-aarch64.tar.gz": make_tarball("0.2.0", "aarch64")},
    "v0.3.0": {"pasclaw-0.3.0-linux-x86_64.tar.gz": make_tarball("0.3.0", "x86_64")},   # wrong digest
    "v0.4.0": {"pasclaw-0.4.0-linux-x86_64.tar.gz": make_tarball("0.4.0", "x86_64"),    # no digest of its own
               "pasclaw-0.4.0-winxp-x86.zip": b"zip"},
}
LATEST = "v0.2.0"
STATE = {"oneline": False, "api_down": False}


def release_json(tag):
    assets = []
    for name, data in RELEASES[tag].items():
        a = {"url": "x", "id": 1, "name": name, "label": "", "content_type": "application/gzip",
             "size": len(data)}
        digest = "sha256:" + hashlib.sha256(data).hexdigest()
        if tag == "v0.3.0":
            digest = "sha256:" + "0" * 64
        if not (tag == "v0.4.0" and name.endswith(".tar.gz")):
            a["digest"] = digest
        a["browser_download_url"] = "http://x/%s/releases/download/%s/%s" % (REPO, tag, name)
        assets.append(a)
    body = {"tag_name": tag, "name": tag, "assets": assets}
    if STATE["oneline"]:
        return json.dumps(body, separators=(",", ":"))
    return json.dumps(body, indent=2)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, body=b"", ctype="application/json", headers=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        p = self.path
        api = "/repos/%s/releases/" % REPO
        if p.startswith(api):
            if STATE["api_down"]:
                return self.send(403, b'{"message":"API rate limit exceeded"}')
            rest = p[len(api):]
            tag = LATEST if rest == "latest" else rest[len("tags/"):] if rest.startswith("tags/") else None
            if tag not in RELEASES:
                return self.send(404, b'{"message":"Not Found"}')
            return self.send(200, release_json(tag).encode())
        if p == "/%s/releases/latest" % REPO:
            return self.send(302, headers={"Location": "/%s/releases/tag/%s" % (REPO, LATEST)})
        if p.startswith("/%s/releases/tag/" % REPO):
            return self.send(200, b"<html>release</html>", "text/html")
        dl = "/%s/releases/download/" % REPO
        if p.startswith(dl):
            tag, _, name = p[len(dl):].partition("/")
            data = RELEASES.get(tag, {}).get(name)
            if data is None:
                return self.send(404, b"Not Found", "text/plain")
            return self.send(200, data, "application/octet-stream")
        self.send(404, b"", "text/plain")


def main():
    if not os.path.exists(SCRIPT):
        print("FAIL: no install.sh at " + SCRIPT)
        return 1
    for tool in ("dash", "curl", "tar", "sha256sum"):
        if not shutil.which(tool):
            print("SKIP: %s not installed" % tool)
            return 0

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    base = "http://127.0.0.1:%d" % srv.server_address[1]

    tmp = tempfile.mkdtemp(prefix="pasclaw-install-sh-")
    try:
        shim = os.path.join(tmp, "shim")
        os.makedirs(shim)
        with open(os.path.join(shim, "id"), "w") as f:
            f.write("#!/bin/sh\necho 1000\n")
        os.chmod(os.path.join(shim, "id"), 0o755)

        def fresh_home(name):
            h = os.path.join(tmp, name)
            os.makedirs(h)
            return h

        def run(home, shell="dash", cwd=None, **env):
            e = {
                "PATH": shim + ":/usr/bin:/bin",
                "HOME": home,
                "PASCLAW_REPO": REPO,
                "PASCLAW_API_URL": base,
                "PASCLAW_DOWNLOAD_URL": base,
                "PASCLAW_ARCH": "x86_64",
                "NO_PROXY": "127.0.0.1", "no_proxy": "127.0.0.1",
            }
            e.update(env)
            r = subprocess.run([shell, SCRIPT], env=e, cwd=cwd, capture_output=True, text=True, timeout=60)
            return r.returncode, r.stdout + r.stderr

        def installed_version(home):
            link = os.path.join(home, ".local/bin/pasclaw")
            if not os.path.islink(link):
                return None
            return subprocess.run([link], capture_output=True, text=True).stdout.strip()

        line = 'export PATH="%s/.local/bin:$PATH"'

        for shell in ("dash", "bash"):
            if not shutil.which(shell):
                continue
            print("fresh install, user defaults (%s)" % shell)
            h = fresh_home("home-" + shell)
            open(os.path.join(h, ".bashrc"), "w").close()
            rc, out = run(h, shell)
            check(rc == 0, "exits 0 (%s)" % out.strip().splitlines()[-1:] if rc else "exits 0")
            check(os.path.isfile(os.path.join(h, ".local/share/pasclaw/pasclaw")), "files in ~/.local/share/pasclaw")
            check(os.path.isfile(os.path.join(h, ".local/share/pasclaw/libssl.so.1.0.2")), "the libraries stay beside the binary")
            check(os.readlink(os.path.join(h, ".local/bin/pasclaw")) == os.path.join(h, ".local/share/pasclaw/pasclaw"),
                  "~/.local/bin/pasclaw links to it")
            check(installed_version(h) == "pasclaw 0.2.0 (stand-in)", "latest (0.2.0) installed")
            check("sha256 matches the release." in out, "sha256 checked")
            for rcf in (".profile", ".bashrc"):
                body = open(os.path.join(h, rcf)).read() if os.path.exists(os.path.join(h, rcf)) else ""
                check(body.count(line % h) == 1, "PATH line in " + rcf)
            check(not os.path.exists(os.path.join(h, ".zshrc")), "no .zshrc made when there was none")
            check("pasclaw 0.2.0 (stand-in)" in out, "prints the version it installed")

        h = os.path.join(tmp, "home-dash")
        print("downgrade to a named version, then upgrade again")
        rc, out = run(h, PASCLAW_VERSION="0.1.0")
        check(rc == 0 and installed_version(h) == "pasclaw 0.1.0 (stand-in)", "PASCLAW_VERSION=0.1.0 (no v) installs 0.1.0")
        rc, out = run(h)
        check(rc == 0 and installed_version(h) == "pasclaw 0.2.0 (stand-in)", "rerun upgrades to latest")
        check(not os.path.exists(os.path.join(h, ".local/share/pasclaw/OLD-ONLY")), "files of the old version are gone")
        check(not os.path.exists(os.path.join(h, ".local/share/pasclaw.new"))
              and not os.path.exists(os.path.join(h, ".local/share/pasclaw.old")), "no .new / .old left behind")
        for rcf in (".profile", ".bashrc"):
            check(open(os.path.join(h, rcf)).read().count(line % h) == 1, "PATH line not repeated in " + rcf)

        print("sha256 mismatch")
        rc, out = run(h, PASCLAW_VERSION="v0.3.0")
        check(rc != 0 and "sha256 mismatch" in out, "refuses a download whose sha256 differs")
        check(installed_version(h) == "pasclaw 0.2.0 (stand-in)", "and leaves the install as it was")

        print("an asset with no digest of its own")
        rc, out = run(h, PASCLAW_VERSION="v0.4.0")
        check(rc == 0 and "lists no sha256" in out, "warns, does not borrow the next asset's digest")
        check("mismatch" not in out, "no false mismatch")

        print("one-line JSON")
        STATE["oneline"] = True
        try:
            rc, out = run(h, PASCLAW_VERSION="v0.2.0")
        finally:
            STATE["oneline"] = False
        check(rc == 0 and "sha256 matches the release." in out, "digest read from JSON that is not pretty-printed")

        print("API refused (rate limit)")
        STATE["api_down"] = True
        try:
            h2 = fresh_home("home-api-down")
            rc, out = run(h2)
            check(rc == 0 and installed_version(h2) == "pasclaw 0.2.0 (stand-in)", "latest found from the redirect")
            check("installing without its sha256" in out, "says the download is not checked")
        finally:
            STATE["api_down"] = False

        print("architectures")
        h3 = fresh_home("home-arch")
        rc, out = run(h3, PASCLAW_ARCH="arm64")
        check(rc == 0 and installed_version(h3) == "pasclaw 0.2.0 (stand-in)", "arm64 takes the aarch64 build")
        rc, out = run(h3, PASCLAW_ARCH="riscv64")
        check(rc != 0 and "no Linux build for riscv64" in out, "an unsupported architecture is named")
        rc, out = run(h3, PASCLAW_ARCH="aarch64", PASCLAW_VERSION="v0.1.0")
        check(rc != 0 and "has no pasclaw-0.1.0-linux-aarch64.tar.gz" in out, "a release without the build says so")
        rc, out = run(h3, PASCLAW_VERSION="v9.9.9")
        check(rc != 0, "an unknown version fails")

        print("custom folders, PATH left alone")
        h4 = fresh_home("home-custom")
        rc, out = run(h4, PASCLAW_INSTALL_DIR=os.path.join(h4, "opt/pc"), PASCLAW_BIN_DIR=os.path.join(h4, "bin"),
                      PASCLAW_NO_MODIFY_PATH="1")
        check(rc == 0 and os.path.islink(os.path.join(h4, "bin/pasclaw")), "link in PASCLAW_BIN_DIR")
        check(os.path.isfile(os.path.join(h4, "opt/pc/pasclaw")), "files in PASCLAW_INSTALL_DIR")
        check(not os.path.exists(os.path.join(h4, ".profile")), "PASCLAW_NO_MODIFY_PATH=1 writes no rc file")
        check("is not on your PATH" in out, "and says how to add it")

        print("PASCLAW_INSTALL_DIR with a trailing slash")
        h5 = fresh_home("home-slash")
        opt = os.path.join(h5, "opt/pc")
        slash_env = dict(PASCLAW_INSTALL_DIR=opt + "//", PASCLAW_BIN_DIR=os.path.join(h5, "bin") + "/",
                         PASCLAW_NO_MODIFY_PATH="1")
        rc, out = run(h5, **slash_env)
        check(rc == 0 and os.path.isfile(os.path.join(opt, "pasclaw")), "fresh install lands in the folder")
        link = os.path.join(h5, "bin/pasclaw")
        check(os.path.islink(link) and os.readlink(link) == os.path.join(opt, "pasclaw"), "link has no doubled slash")
        rc, out = run(h5, PASCLAW_VERSION="0.1.0", **slash_env)
        check(rc == 0 and os.path.exists(link) and subprocess.run([link], capture_output=True, text=True).stdout.strip()
              == "pasclaw 0.1.0 (stand-in)", "a second install over it swaps cleanly")
        check(sorted(os.listdir(os.path.join(h5, "opt"))) == ["pc"], "no .new / .old beside it")
        check(os.path.isdir(opt) and not any(n.startswith(".") for n in os.listdir(opt)), "and none inside it")
        rc, out = run(h5, PASCLAW_INSTALL_DIR="/", PASCLAW_BIN_DIR=os.path.join(h5, "bin"))
        check(rc != 0 and "must name a folder of its own" in out, "PASCLAW_INSTALL_DIR=/ is refused")

        print("relative PASCLAW_INSTALL_DIR and PASCLAW_BIN_DIR")
        h6 = fresh_home("home-relative")
        os.makedirs(os.path.join(h6, "work"))
        rc, out = run(h6, cwd=os.path.join(h6, "work"), PASCLAW_INSTALL_DIR="relative-install",
                      PASCLAW_BIN_DIR="../bin", PASCLAW_NO_MODIFY_PATH="1")
        link = os.path.join(h6, "bin/pasclaw")
        check(rc == 0 and os.path.islink(link), "link made in the relative bin folder")
        check(os.path.islink(link) and os.readlink(link) == os.path.join(h6, "work/relative-install/pasclaw"),
              "link target is absolute")
        r = subprocess.run([link, "--version"], capture_output=True, text=True) if os.path.exists(link) else None
        check(r is not None and r.returncode == 0 and "pasclaw 0.2.0" in r.stdout, "pasclaw runs through the link")
        check(os.path.join(h6, "bin") in out, "reports the bin folder as an absolute path")
    finally:
        srv.shutdown()
        shutil.rmtree(tmp, ignore_errors=True)

    if FAILS:
        print("FAIL: %d check(s) failed" % len(FAILS))
        return 1
    print("PASS: install.sh e2e")
    return 0


if __name__ == "__main__":
    sys.exit(main())
