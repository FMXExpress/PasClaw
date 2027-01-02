"""One stored value and its metadata."""
from dataclasses import dataclass

from .errors import CorruptJournal


@dataclass
class Entry:
    value: str

    def to_record(self):
        """The JSON-able form used by both the snapshot and the journal."""
        return {"v": self.value}

    @classmethod
    def from_record(cls, rec):
        v = rec.get("v")
        if not isinstance(v, str):
            raise CorruptJournal("record without a string value: %r" % (rec,))
        return cls(v)
