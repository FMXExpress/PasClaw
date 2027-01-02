"""The store. See README.md for the rules it keeps."""
import math
import os

from . import codec, persist
from .clock import SystemClock
from .entry import Entry
from .errors import StoreError


def _check_key(key):
    if not isinstance(key, str) or not key or any(c.isspace() for c in key):
        raise StoreError("keys are non-empty strings without whitespace, got %r" % (key,))


def _check_ttl(ttl):
    if isinstance(ttl, bool) or not isinstance(ttl, int) or ttl < 1:
        raise StoreError("ttl is an int of seconds >= 1, got %r" % (ttl,))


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
            self._data[rec["k"]] = Entry.from_record(rec)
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

    def _live(self, key):
        """The key's entry, or None if it is missing or expired."""
        e = self._data.get(key)
        if e is None:
            return None
        if e.expired(self.clock.now()):
            del self._data[key]     # replay ends up expired too: no journal line needed
            return None
        return e

    def set(self, key, value, ttl=None):
        _check_key(key)
        _check_value(value)
        exp = None
        if ttl is not None:
            _check_ttl(ttl)
            exp = self.clock.now() + ttl
        self._put(key, Entry(value, exp))

    def expire(self, key, ttl):
        """Give an existing key a ttl; True if the key exists."""
        _check_key(key)
        _check_ttl(ttl)
        e = self._live(key)
        if e is None:
            return False
        self._put(key, Entry(e.value, self.clock.now() + ttl))
        return True

    def ttl(self, key):
        """Seconds left, rounded up; -1 without expiry; -2 if missing."""
        _check_key(key)
        e = self._live(key)
        if e is None:
            return -2
        if e.expires_at is None:
            return -1
        return math.ceil(e.expires_at - self.clock.now())

    def delete(self, key):
        """Remove key; True if it was there."""
        _check_key(key)
        if self._live(key) is None:
            return False
        self._drop(key)
        return True

    def incr(self, key, by=1):
        """Add ``by`` to an integer value (a missing key counts as 0) and
        return the new value."""
        _check_key(key)
        if isinstance(by, bool) or not isinstance(by, int):
            raise StoreError("incr takes an int, got %r" % (by,))
        e = self._live(key)
        try:
            n = int(e.value) if e is not None else 0
        except ValueError:
            raise StoreError("%s does not hold an integer: %r" % (key, e.value))
        n += by
        self._put(key, Entry(str(n), e.expires_at if e is not None else None))
        return n

    # -- reads ------------------------------------------------------------

    def get(self, key, default=None):
        _check_key(key)
        e = self._live(key)
        return default if e is None else e.value

    def _purge(self):
        now = self.clock.now()
        for k in [k for k, e in self._data.items() if e.expired(now)]:
            del self._data[k]

    def __contains__(self, key):
        return isinstance(key, str) and key in self._data and self._live(key) is not None

    def __len__(self):
        self._purge()
        return len(self._data)

    def keys(self, prefix=""):
        self._purge()
        return sorted(k for k in self._data if k.startswith(prefix))

    def items(self, prefix=""):
        return [(k, self._data[k].value) for k in self.keys(prefix)]

    # -- files ------------------------------------------------------------

    def compact(self):
        """Write a snapshot of the current state and empty the journal."""
        if self.path is None:
            return
        self._purge()
        persist.write_snapshot(self.path, self._data)
        self._journal.truncate()

    def close(self):
        if self._journal is not None:
            self._journal.close()

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()
