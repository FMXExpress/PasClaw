"""Journal lines: one JSON object per line.

    {"op": "set", "k": "user:1", "v": "alice"}
    {"op": "set", "k": "sess:9", "v": "tok", "x": 1700000060.0}   (x: expires at)
    {"op": "del", "k": "user:1"}

decode() checks every line strictly: an unknown op, a missing field or a
field the op does not define is CorruptJournal, so a damaged journal is
never half-applied silently.
"""
import json

from .errors import CorruptJournal

# op -> (required fields, optional fields), besides "op"
FIELDS = {
    "set": ({"k", "v"}, {"x"}),
    "del": ({"k"}, set()),
}


def encode(op, **fields):
    if op not in FIELDS:
        raise ValueError("unknown op %r" % op)
    rec = {"op": op}
    rec.update(fields)
    return json.dumps(rec, separators=(",", ":"), sort_keys=True) + "\n"


def encode_set(key, entry):
    return encode("set", k=key, **entry.to_record())


def encode_del(key):
    return encode("del", k=key)


def decode(line):
    try:
        rec = json.loads(line)
    except ValueError:
        raise CorruptJournal("not JSON: %r" % line[:80])
    if not isinstance(rec, dict):
        raise CorruptJournal("not an object: %r" % line[:80])
    op = rec.get("op")
    if op not in FIELDS:
        raise CorruptJournal("unknown op %r" % (op,))
    required, optional = FIELDS[op]
    have = set(rec) - {"op"}
    missing = required - have
    if missing:
        raise CorruptJournal("%s without %s" % (op, ", ".join(sorted(missing))))
    extra = have - required - optional
    if extra:
        raise CorruptJournal("%s with unknown field %s" % (op, ", ".join(sorted(extra))))
    if not isinstance(rec["k"], str):
        raise CorruptJournal("key is not a string: %r" % (rec["k"],))
    return rec
