"""The worker: takes due jobs from the queue and runs their handlers."""
from .clock import SystemClock
from .errors import JobError, Postpone, PermanentError
from .events import EventLog


class Worker:
    def __init__(self, queue, handlers, clock=None, events=None, backoff_base=1.0, backoff_max=300.0):
        for name, v in (("backoff_base", backoff_base), ("backoff_max", backoff_max)):
            if isinstance(v, bool) or not isinstance(v, (int, float)) or v <= 0:
                raise JobError("%s must be a number > 0, got %r" % (name, v))
        self.backoff_base = backoff_base
        self.backoff_max = backoff_max
        self.queue = queue
        self.handlers = dict(handlers)
        self.clock = clock or SystemClock()
        self.events = events or EventLog()
        self.finished = {}          # id -> Job, jobs that are done or failed

    def submit(self, job):
        if job.name not in self.handlers:
            raise JobError("no handler for %r" % job.name)
        return self.queue.add(job)

    def cancel(self, job_id):
        if self.queue.cancel(job_id):
            self.events.emit("cancel", job_id)
            return True
        return False

    def run_once(self):
        """Run the next due job, if any; return it (or None)."""
        now = self.clock.now()
        job = self.queue.pop_ready(now)
        if job is None:
            return None
        job.state = "running"
        self.events.emit("start", job.id, job.attempts + 1)
        handler = self.handlers[job.name]
        try:
            job.result = handler(job)
        except Postpone as p:
            run_at = now + p.secs
            self.queue.postpone(job, run_at)
            self.events.emit("postpone", job.id, run_at)
            return job
        except Exception as e:
            job.attempts += 1
            if not isinstance(e, PermanentError) and job.attempts <= job.max_retries:
                self._retry(job, e, now)
            else:
                self._fail(job, e)
            return job
        job.attempts += 1
        job.state = "done"
        job.error = None
        self.finished[job.id] = job
        self.events.emit("done", job.id)
        return job

    def backoff(self, failures):
        """The delay after the n-th failed run: base * 2**(n-1), capped."""
        return min(self.backoff_base * 2 ** (failures - 1), self.backoff_max)

    def _retry(self, job, exc, now):
        job.error = "%s: %s" % (type(exc).__name__, exc)
        run_at = now + self.backoff(job.attempts)
        self.queue.postpone(job, run_at)          # keeps its place in line
        self.events.emit("fail", job.id, job.error)
        self.events.emit("retry", job.id, job.attempts + 1, run_at)

    def _fail(self, job, exc):
        job.state = "failed"
        job.error = "%s: %s" % (type(exc).__name__, exc)
        self.finished[job.id] = job
        self.events.emit("fail", job.id, job.error)

    def run_due(self, limit=1000):
        """Run jobs until none is due at the current time; the number run."""
        n = 0
        while n < limit and self.run_once() is not None:
            n += 1
        return n
