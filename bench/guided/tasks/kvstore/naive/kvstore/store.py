"""The store. See README.md for the rules it keeps."""
import os

from . import codec, persist
from .clock import SystemClock
from .entry import Entry
from .errors import StoreError


def _check_key(key):
    if not isinstance(key, str) or not key or any(c.isspace() for c in key):
        raise StoreError("keys are non-empty strings without whitespace, got %r" % (key,))


def _check_value(value):
    if not isinstance(value, str):
        raise StoreError("values are strings, got %r" % (value,))


class Store:
    """Store(path=None, clock=None). With a path (a directory) every change
    is journaled there before the call returns; without one the store is
    in memory only."""

    def __init__(self, path=None, clock=None):
        self.clock = clock or SystemClock()
        self.path = path
        self._data = {}
        self._exp = {}
        self._journal = None
        if path is not None:
            os.makedirs(path, exist_ok=True)
            self._data = persist.read_snapshot(path)
            self._journal = persist.Journal(path)
            for rec in self._journal.replay():
                self._apply(rec)

    # -- replay -----------------------------------------------------------

    def _apply(self, rec):
        if rec["op"] == "set":
            self._data[rec["k"]] = Entry.from_record({"v": rec["v"]})
            if "ttl" in rec:
                self._exp[rec["k"]] = self.clock.now() + rec["ttl"]
        elif rec["op"] == "del":
            self._data.pop(rec["k"], None)

    # -- writes -----------------------------------------------------------

    def _put(self, key, entry):
        if self._journal is not None:
            self._journal.append(codec.encode_set(key, entry))
        self._data[key] = entry

    def _drop(self, key):
        if self._journal is not None:
            self._journal.append(codec.encode_del(key))
        del self._data[key]

    def set(self, key, value, ttl=None):
        _check_key(key)
        _check_value(value)
        if ttl is not None:
            if ttl <= 0:
                raise StoreError("ttl must be positive")
            self._exp[key] = self.clock.now() + ttl
            if self._journal is not None:
                self._journal.append(codec.encode("set", k=key, v=value, ttl=ttl))
            self._data[key] = Entry(value)
            return
        self._put(key, Entry(value))

    def _expired(self, key):
        exp = self._exp.get(key)
        if exp is not None and self.clock.now() > exp:
            self._data.pop(key, None)
            del self._exp[key]
            return True
        return False

    def expire(self, key, ttl):
        if self.get(key) is None:
            return False
        self.set(key, self.get(key), ttl=ttl)
        return True

    def ttl(self, key):
        if self.get(key) is None:
            return -2
        if key not in self._exp:
            return -1
        return int(self._exp[key] - self.clock.now())

    def delete(self, key):
        """Remove key; True if it was there."""
        _check_key(key)
        if key not in self._data:
            return False
        self._drop(key)
        return True

    def incr(self, key, by=1):
        """Add ``by`` to an integer value (a missing key counts as 0) and
        return the new value."""
        _check_key(key)
        if isinstance(by, bool) or not isinstance(by, int):
            raise StoreError("incr takes an int, got %r" % (by,))
        e = self._data.get(key)
        try:
            n = int(e.value) if e is not None else 0
        except ValueError:
            raise StoreError("%s does not hold an integer: %r" % (key, e.value))
        n += by
        self._put(key, Entry(str(n)))
        return n

    # -- reads ------------------------------------------------------------

    def get(self, key, default=None):
        _check_key(key)
        self._expired(key)
        e = self._data.get(key)
        return default if e is None else e.value

    def __contains__(self, key):
        return key in self._data

    def __len__(self):
        return len(self._data)

    def keys(self, prefix=""):
        return sorted(k for k in self._data if k.startswith(prefix))

    def items(self, prefix=""):
        return [(k, self._data[k].value) for k in self.keys(prefix)]

    # -- files ------------------------------------------------------------

    def compact(self):
        """Write a snapshot of the current state and empty the journal."""
        if self.path is None:
            return
        persist.write_snapshot(self.path, self._data)
        self._journal.truncate()

    def close(self):
        if self._journal is not None:
            self._journal.close()

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()
