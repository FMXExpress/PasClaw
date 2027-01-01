"""The queue.

Jobs wait in a time heap ordered by run_at until they are due, then move
to a ready heap ordered by (-priority, seq). So among the jobs that are
due, the highest priority goes first and ties go to the job that was
added first; a job that is not due yet never goes ahead of one that is.
See README.md, "Ordering".
"""
import heapq
import itertools

from .errors import JobError


class JobQueue:
    def __init__(self):
        self._waiting = []          # (run_at, seq, id)
        self._ready = []            # (-priority, seq, id)
        self._jobs = {}             # id -> Job, every job the queue holds
        self._seq = itertools.count(1)

    # -- adding -----------------------------------------------------------

    def add(self, job):
        """Put a new job in line. Its seq is its place in line."""
        if job.id in self._jobs:
            raise JobError("duplicate job id %r" % job.id)
        job.seq = next(self._seq)
        job.state = "queued"
        self._insert(job)
        return job

    def _insert(self, job):
        self._jobs[job.id] = job
        heapq.heappush(self._waiting, (job.run_at, job.seq, job.id))

    def postpone(self, job, run_at):
        """Put a job that has just run back in line for run_at. It keeps
        its seq, so it keeps its place among equal-priority jobs."""
        job.run_at = run_at
        job.state = "queued"
        self._insert(job)

    def cancel(self, job_id):
        """Drop a queued job; True if it was queued."""
        job = self._jobs.get(job_id)
        if job is None or job.state != "queued":
            return False
        job.state = "cancelled"
        del self._jobs[job_id]      # heap entries are skipped lazily
        return True

    # -- taking -----------------------------------------------------------

    def _promote(self, now):
        while self._waiting and self._waiting[0][0] <= now:
            run_at, seq, jid = heapq.heappop(self._waiting)
            job = self._jobs.get(jid)
            if job is None or job.seq != seq or job.run_at != run_at:
                continue            # cancelled or re-inserted since
            heapq.heappush(self._ready, (-job.priority, seq, jid))

    def pop_ready(self, now):
        """The next job to run at time now, removed from the queue, or None."""
        self._promote(now)
        while self._ready:
            _, seq, jid = heapq.heappop(self._ready)
            job = self._jobs.get(jid)
            if job is None or job.seq != seq or job.run_at > now:
                continue
            del self._jobs[jid]
            return job
        return None

    def next_run_at(self):
        """The earliest run_at of any queued job, or None."""
        times = [j.run_at for j in self._jobs.values()]
        return min(times) if times else None

    # -- looking ----------------------------------------------------------

    def get(self, job_id):
        return self._jobs.get(job_id)

    def jobs(self):
        """Every queued job, in the order they would run if all were due."""
        return sorted(self._jobs.values(), key=lambda j: (j.run_at, -j.priority, j.seq))

    def __len__(self):
        return len(self._jobs)

    def next_seq(self):
        """For the store: the seq the next added job will get."""
        n = next(self._seq)
        self._seq = itertools.count(n)
        return n

    def restore(self, jobs, next_seq):
        """For the store: put saved jobs back with their own seq."""
        for job in jobs:
            self._insert(job)
        self._seq = itertools.count(next_seq)
