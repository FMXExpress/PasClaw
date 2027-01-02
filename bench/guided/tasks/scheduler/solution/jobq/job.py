"""A job and its record form."""
from dataclasses import dataclass, field
from typing import Optional

from .errors import JobError

STATES = ("queued", "running", "done", "failed", "cancelled")


def _check_int(name, v):
    if isinstance(v, bool) or not isinstance(v, int):
        raise JobError("%s must be an int, got %r" % (name, v))


@dataclass
class Job:
    id: str
    name: str                      # which handler runs it
    payload: dict = field(default_factory=dict)
    priority: int = 0              # higher runs first
    run_at: float = 0.0            # not before this clock time
    state: str = "queued"
    attempts: int = 0              # runs that ended in done or fail
    seq: int = 0                   # place in line, set by the queue
    error: Optional[str] = None    # the last failure's message
    result: object = None
    max_retries: int = 0           # failed runs that may be run again

    def __post_init__(self):
        if not isinstance(self.id, str) or not self.id:
            raise JobError("a job id is a non-empty string, got %r" % (self.id,))
        if not isinstance(self.name, str) or not self.name:
            raise JobError("a job name is a non-empty string, got %r" % (self.name,))
        if not isinstance(self.payload, dict):
            raise JobError("a payload is a dict, got %r" % (self.payload,))
        _check_int("priority", self.priority)
        if isinstance(self.run_at, bool) or not isinstance(self.run_at, (int, float)):
            raise JobError("run_at must be a number, got %r" % (self.run_at,))
        _check_int("max_retries", self.max_retries)
        if self.max_retries < 0:
            raise JobError("max_retries must be >= 0, got %r" % (self.max_retries,))
        if self.state not in STATES:
            raise JobError("unknown state %r" % (self.state,))

    def to_dict(self):
        return {"id": self.id, "name": self.name, "payload": self.payload,
                "priority": self.priority, "run_at": self.run_at, "state": self.state,
                "attempts": self.attempts, "seq": self.seq, "error": self.error,
                "result": self.result, "max_retries": self.max_retries}

    @classmethod
    def from_dict(cls, d):
        try:
            return cls(id=d["id"], name=d["name"], payload=d.get("payload", {}),
                       priority=d.get("priority", 0), run_at=d.get("run_at", 0.0),
                       state=d.get("state", "queued"), attempts=d.get("attempts", 0),
                       seq=d.get("seq", 0), error=d.get("error"), result=d.get("result"),
                       max_retries=d.get("max_retries", 0))
        except (KeyError, TypeError) as e:
            raise JobError("bad job record: %s" % e)
