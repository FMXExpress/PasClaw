"""kv: the command line.

    python3 -m kvstore.cli --dir DATA set KEY VALUE [--ttl SECS]
    python3 -m kvstore.cli --dir DATA expire KEY SECS
    python3 -m kvstore.cli --dir DATA ttl KEY
    python3 -m kvstore.cli --dir DATA get KEY
    python3 -m kvstore.cli --dir DATA del KEY
    python3 -m kvstore.cli --dir DATA incr KEY [BY]
    python3 -m kvstore.cli --dir DATA keys [PREFIX]
    python3 -m kvstore.cli --dir DATA compact

Exit status: 0 done, 1 the key does not exist (get, del, expire), 2 bad usage or
a StoreError (the message goes to stderr).
"""
import argparse
import sys

from .clock import FakeClock
from .errors import StoreError
from .store import Store


def build_parser():
    ap = argparse.ArgumentParser(prog="kv")
    ap.add_argument("--dir", required=True, help="the data directory")
    ap.add_argument("--now", type=float, help="pin the clock (seconds since the epoch)")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("set")
    p.add_argument("key")
    p.add_argument("value")
    p.add_argument("--ttl", type=int)
    p = sub.add_parser("expire")
    p.add_argument("key")
    p.add_argument("secs", type=int)
    p = sub.add_parser("ttl")
    p.add_argument("key")
    p = sub.add_parser("get")
    p.add_argument("key")
    p = sub.add_parser("del")
    p.add_argument("key")
    p = sub.add_parser("incr")
    p.add_argument("key")
    p.add_argument("by", nargs="?", type=int, default=1)
    p = sub.add_parser("keys")
    p.add_argument("prefix", nargs="?", default="")
    sub.add_parser("compact")
    return ap


def run(a, store, out):
    if a.cmd == "set":
        store.set(a.key, a.value, ttl=a.ttl)
        out.write("OK\n")
    elif a.cmd == "expire":
        if not store.expire(a.key, a.secs):
            return 1
        out.write("OK\n")
    elif a.cmd == "ttl":
        out.write("%d\n" % store.ttl(a.key))
    elif a.cmd == "get":
        v = store.get(a.key)
        if v is None:
            return 1
        out.write(v + "\n")
    elif a.cmd == "del":
        if not store.delete(a.key):
            return 1
        out.write("OK\n")
    elif a.cmd == "incr":
        out.write("%d\n" % store.incr(a.key, a.by))
    elif a.cmd == "keys":
        for k in store.keys(a.prefix):
            out.write(k + "\n")
    elif a.cmd == "compact":
        store.compact()
        out.write("OK\n")
    return 0


def main(argv=None, out=None, err=None, clock=None):
    out = out or sys.stdout
    err = err or sys.stderr
    ap = build_parser()
    try:
        a = ap.parse_args(argv)
    except SystemExit as e:
        return 2 if e.code else 0
    if clock is None and a.now is not None:
        clock = FakeClock(a.now)
    try:
        with Store(a.dir, clock=clock) as store:
            return run(a, store, out)
    except StoreError as e:
        err.write("kv: %s\n" % e)
        return 2


if __name__ == "__main__":
    sys.exit(main())
