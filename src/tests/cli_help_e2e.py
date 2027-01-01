#!/usr/bin/env python3
"""`pasclaw <cmd> --help` prints help and runs nothing.

gateway --help used to start a real gateway on 8088, onboard --help ran the
setup wizard, migrate --help ran the migration, config --help printed the
whole config, and resume --help tried to resume a session named "--help".
Each command is run in a fresh home with a short timeout; it must exit 0
quickly with its usage text, start no listener and write no config.

Usage: python3 -I src/tests/cli_help_e2e.py build/pasclaw
"""
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile

ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
CASES = {
    "gateway": "Usage: pasclaw gateway",
    "serve": "Usage: pasclaw serve",
    "agent": "Usage: pasclaw agent",
    "acp": "Usage: pasclaw acp",
    "tui": "Usage: pasclaw tui",
    "resume": "Usage: pasclaw resume",
    "onboard": "Usage: pasclaw onboard",
    "config": "pasclaw config path",
    "migrate": "Usage: pasclaw migrate",
    "status": "Usage: pasclaw status",
    "version": "Usage: pasclaw version",
}


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def listening(port):
    s = socket.socket()
    s.settimeout(0.3)
    try:
        return s.connect_ex(("127.0.0.1", port)) == 0
    finally:
        s.close()


def run(binary, home, args):
    env = dict(os.environ, HOME=home, PASCLAW_HOME=os.path.join(home, ".pasclaw"), NO_COLOR="1")
    for k in list(env):
        if k.endswith("_API_KEY"):
            del env[k]
    try:
        p = subprocess.run([binary] + args, env=env, stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=8)
    except subprocess.TimeoutExpired:
        return None, ""
    return p.returncode, ANSI.sub("", p.stdout.decode("utf-8", "replace"))


def main():
    binary = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "build/pasclaw")
    failures = 0
    for cmd, want in CASES.items():
        home = tempfile.mkdtemp(prefix="pc-help-")
        try:
            port = free_port()
            for flag in ("--help", "-h"):
                args = [cmd, flag]
                if cmd in ("gateway", "serve"):
                    args = [cmd, "--addr", "127.0.0.1", "--port", str(port), flag]
                rc, out = run(binary, home, args)
                problems = []
                if rc is None:
                    problems.append("still running after 8 s")
                elif rc != 0:
                    problems.append("exit %d" % rc)
                if want not in out:
                    problems.append("no %r in output" % want)
                if cmd in ("gateway", "serve") and listening(port):
                    problems.append("a listener is up on %d" % port)
                if cmd == "onboard" and "Onboarding PasClaw" in out:
                    problems.append("the wizard ran")
                if cmd == "config" and '"default_provider"' in out:
                    problems.append("the config was printed")
                if problems:
                    failures += 1
                    print("FAIL: pasclaw %s: %s" % (" ".join(args), "; ".join(problems)))
                else:
                    print("  ok: pasclaw %s %s" % (cmd, flag))
        finally:
            shutil.rmtree(home, ignore_errors=True)
    # Free text that happens to be "--help" is not a request for help.
    home = tempfile.mkdtemp(prefix="pc-help-")
    try:
        rc, out = run(binary, home, ["agent", "-m", "--help"])
        if "Usage: pasclaw agent" in out:
            failures += 1
            print("FAIL: agent -m --help printed help instead of sending the message")
        else:
            print("  ok: agent -m --help sends the text as a message")
    finally:
        shutil.rmtree(home, ignore_errors=True)
    # --brief is a switch, not a flag with a value: the help after it counts
    # (Codex review on #823).
    home = tempfile.mkdtemp(prefix="pc-help-")
    try:
        for flag in ("--help", "-h"):
            rc, out = run(binary, home, ["agent", "--brief", flag])
            if rc != 0 or "Usage: pasclaw agent" not in out:
                failures += 1
                print("FAIL: agent --brief %s did not print help (exit %r)" % (flag, rc))
            else:
                print("  ok: agent --brief %s prints help" % flag)
    finally:
        shutil.rmtree(home, ignore_errors=True)
    if failures:
        print("cli_help_e2e: %d failure(s)" % failures)
        return 1
    print("cli_help_e2e: OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
