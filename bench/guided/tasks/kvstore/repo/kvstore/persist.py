"""On-disk state: a snapshot (snapshot.json) plus a journal (journal.log)
of every change since the snapshot. Opening a store reads the snapshot
and replays the journal; compacting writes a new snapshot and empties the
journal."""
import json
import os

from . import codec
from .entry import Entry
from .errors import CorruptJournal

SNAPSHOT = "snapshot.json"
JOURNAL = "journal.log"
VERSION = 1


def read_snapshot(d):
    p = os.path.join(d, SNAPSHOT)
    if not os.path.exists(p):
        return {}
    try:
        with open(p) as f:
            doc = json.load(f)
    except ValueError as e:
        raise CorruptJournal("snapshot: %s" % e)
    if not isinstance(doc, dict) or doc.get("version") != VERSION or not isinstance(doc.get("items"), dict):
        raise CorruptJournal("snapshot: unexpected layout")
    return {k: Entry.from_record(rec) for k, rec in doc["items"].items()}


def write_snapshot(d, entries):
    p = os.path.join(d, SNAPSHOT)
    tmp = p + ".tmp"
    with open(tmp, "w") as f:
        json.dump({"version": VERSION, "items": {k: e.to_record() for k, e in sorted(entries.items())}},
                  f, indent=1, sort_keys=True)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, p)


class Journal:
    def __init__(self, d):
        self.path = os.path.join(d, JOURNAL)
        self._f = None

    def replay(self):
        """Yield the decoded records in order."""
        if not os.path.exists(self.path):
            return
        with open(self.path) as f:
            for n, line in enumerate(f, 1):
                if not line.strip():
                    continue
                try:
                    yield codec.decode(line)
                except CorruptJournal as e:
                    raise CorruptJournal("journal line %d: %s" % (n, e))

    def append(self, line):
        if self._f is None:
            self._f = open(self.path, "a")
        self._f.write(line)
        self._f.flush()

    def truncate(self):
        self.close()
        open(self.path, "w").close()

    def close(self):
        if self._f is not None:
            self._f.close()
            self._f = None
