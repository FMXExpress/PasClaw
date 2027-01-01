"""The event log: every state change the worker makes, in order.

Events are tuples whose first item is the kind:

    ("start", job_id, attempt)       attempt counts from 1
    ("done", job_id)
    ("fail", job_id, message)
    ("postpone", job_id, run_at)
    ("retry", job_id, attempt, run_at)   after a fail: attempt is the next run's
    ("cancel", job_id)
"""


class EventLog:
    def __init__(self):
        self.events = []
        self._listeners = []

    def on(self, fn):
        self._listeners.append(fn)
        return fn

    def emit(self, *event):
        self.events.append(tuple(event))
        for fn in self._listeners:
            fn(tuple(event))

    def kinds(self, job_id=None):
        return [e[0] for e in self.events if job_id is None or e[1] == job_id]

    def of(self, job_id):
        return [e for e in self.events if e[1] == job_id]
