"""One stored value and its metadata."""
from dataclasses import dataclass
from typing import Optional

from .errors import CorruptJournal


@dataclass
class Entry:
    value: str
    expires_at: Optional[float] = None     # absolute clock time, or None

    def expired(self, now):
        return self.expires_at is not None and now >= self.expires_at

    def to_record(self):
        """The JSON-able form used by both the snapshot and the journal."""
        rec = {"v": self.value}
        if self.expires_at is not None:
            rec["x"] = self.expires_at
        return rec

    @classmethod
    def from_record(cls, rec):
        v = rec.get("v")
        if not isinstance(v, str):
            raise CorruptJournal("record without a string value: %r" % (rec,))
        x = rec.get("x")
        if x is not None and (isinstance(x, bool) or not isinstance(x, (int, float))):
            raise CorruptJournal("record with a bad expiry: %r" % (rec,))
        return cls(v, None if x is None else float(x))
