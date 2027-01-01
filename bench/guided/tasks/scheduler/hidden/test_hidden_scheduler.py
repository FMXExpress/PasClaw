import json
import os
import shutil
import tempfile
import unittest

from jobq import Job, JobQueue, Worker, FakeClock, JobError, Postpone, PermanentError, store


def always_fail(job):
    raise RuntimeError("nope")


class Rig:
    def __init__(self, handlers, **kw):
        self.clock = FakeClock()
        self.w = Worker(JobQueue(), handlers, clock=self.clock, **kw)

    def run_until(self, t, step=1):
        while True:
            self.w.run_due()
            if self.clock.now() >= t:
                return
            self.clock.advance(step)


class HiddenSchedulerTests(unittest.TestCase):
    def test_backoff_doubles_and_caps(self):
        r = Rig({"f": always_fail}, backoff_base=2, backoff_max=10)
        r.w.submit(Job("j", "f", max_retries=4))
        r.run_until(60)
        retries = [e for e in r.w.events.events if e[0] == "retry"]
        self.assertEqual([e[3] for e in retries], [2, 6, 14, 24])
        self.assertEqual([e[2] for e in retries], [2, 3, 4, 5])

    def test_exhausted_fails_with_exact_events(self):
        r = Rig({"f": always_fail}, backoff_base=1, backoff_max=100)
        r.w.submit(Job("j", "f", max_retries=2))
        r.run_until(20)
        self.assertEqual(r.w.events.kinds("j"),
                         ["start", "fail", "retry", "start", "fail", "retry", "start", "fail"])
        self.assertEqual([e[2] for e in r.w.events.events if e[0] == "start"], [1, 2, 3])
        j = r.w.finished["j"]
        self.assertEqual((j.state, j.attempts, j.error), ("failed", 3, "RuntimeError: nope"))
        self.assertEqual(len(r.w.queue), 0)

    def test_no_retries_is_unchanged(self):
        r = Rig({"f": always_fail})
        r.w.submit(Job("j", "f"))
        r.run_until(10)
        self.assertEqual(r.w.events.events, [("start", "j", 1), ("fail", "j", "RuntimeError: nope")])
        self.assertEqual(r.w.finished["j"].state, "failed")

    def test_retry_keeps_place_in_line(self):
        order = []
        first = {"a": True}

        def h(job):
            order.append(job.id)
            if job.id == "a" and first.pop("a", False):
                raise RuntimeError("once")
            return None

        r = Rig({"h": h}, backoff_base=10, backoff_max=10)
        r.w.submit(Job("a", "h", max_retries=1))
        r.w.submit(Job("b", "h"))
        r.w.submit(Job("c", "h", run_at=10))
        r.w.submit(Job("d", "h", run_at=10))
        r.run_until(20)
        self.assertEqual(order, ["a", "b", "a", "c", "d"])

    def test_retry_does_not_block_others(self):
        order = []

        def h(job):
            order.append((job.id, r.clock.now()))
            if job.id == "a":
                raise RuntimeError("x")

        r = Rig({"h": h}, backoff_base=5, backoff_max=5)
        r.w.submit(Job("a", "h", max_retries=1))
        r.w.submit(Job("b", "h"))
        self.assertIsNotNone(r.w.run_once())
        self.assertEqual(r.w.run_once().id, "b")
        self.assertIsNone(r.w.run_once())
        r.run_until(10)
        self.assertEqual(order, [("a", 0.0), ("b", 0.0), ("a", 5.0)])

    def test_priority_still_rules_among_due_jobs(self):
        order = []
        failed = set()

        def h(job):
            order.append(job.id)
            if job.id in ("lo", "hi") and job.id not in failed:
                failed.add(job.id)
                raise RuntimeError("x")

        r = Rig({"h": h}, backoff_base=3, backoff_max=3)
        r.w.submit(Job("hi", "h", priority=5, max_retries=1))
        r.w.submit(Job("lo", "h", priority=0, max_retries=1))
        r.w.submit(Job("mid", "h", priority=2, run_at=3))
        r.run_until(10)
        self.assertEqual(order, ["hi", "lo", "hi", "mid", "lo"])

    def test_permanent_error_never_retried(self):
        def h(job):
            raise PermanentError("bad payload")

        r = Rig({"h": h})
        r.w.submit(Job("j", "h", max_retries=5))
        r.run_until(100)
        self.assertEqual(r.w.events.kinds("j"), ["start", "fail"])
        self.assertEqual(r.w.finished["j"].error, "PermanentError: bad payload")

    def test_postpone_is_not_a_failure(self):
        seen = []

        def h(job):
            seen.append(r.clock.now())
            if len(seen) == 1:
                raise Postpone(2)
            raise RuntimeError("x")

        r = Rig({"h": h}, backoff_base=1, backoff_max=1)
        r.w.submit(Job("j", "h", max_retries=1))
        r.run_until(20)
        self.assertEqual(r.w.events.kinds("j"), ["start", "postpone", "start", "fail", "retry", "start", "fail"])
        self.assertEqual(seen, [0.0, 2.0, 3.0])
        self.assertEqual(r.w.finished["j"].attempts, 2)

    def test_succeeds_on_retry(self):
        n = []

        def h(job):
            n.append(1)
            if len(n) == 1:
                raise RuntimeError("x")
            return "ok"

        r = Rig({"h": h})
        r.w.submit(Job("j", "h", max_retries=3))
        r.run_until(10)
        j = r.w.finished["j"]
        self.assertEqual((j.state, j.attempts, j.result), ("done", 2, "ok"))
        self.assertEqual(r.w.events.kinds("j"), ["start", "fail", "retry", "start", "done"])
        self.assertEqual(r.w.events.of("j")[2], ("retry", "j", 2, 1.0))

    def test_cancel_while_waiting_to_retry(self):
        r = Rig({"f": always_fail}, backoff_base=5, backoff_max=5)
        r.w.submit(Job("j", "f", max_retries=3))
        r.w.run_due()
        self.assertTrue(r.w.cancel("j"))
        r.run_until(30)
        self.assertEqual(r.w.events.kinds("j"), ["start", "fail", "retry", "cancel"])

    def test_bad_settings(self):
        for bad in [-1, True, 1.5, "2"]:
            with self.assertRaises(JobError, msg=repr(bad)):
                Job("j", "f", max_retries=bad)
        for kw in [{"backoff_base": 0}, {"backoff_base": -1}, {"backoff_max": 0}, {"backoff_base": True}]:
            with self.assertRaises(JobError, msg=repr(kw)):
                Worker(JobQueue(), {}, **kw)

    def test_store_mid_retry(self):
        d = tempfile.mkdtemp()
        try:
            path = os.path.join(d, "q.json")
            order = []

            def h(job):
                order.append((job.id, clock.now()))
                if job.id == "a":
                    raise RuntimeError("x")

            clock = FakeClock()
            w = Worker(JobQueue(), {"h": h}, clock=clock, backoff_base=4, backoff_max=100)
            w.submit(Job("a", "h", max_retries=2))
            w.submit(Job("b", "h", run_at=4))
            w.run_due()                      # a fails once, retry at 4
            store.save(path, w.queue, w.finished)
            q2 = JobQueue()
            store.load(path, q2)
            a = q2.get("a")
            self.assertEqual((a.attempts, a.max_retries, a.run_at), (1, 2, 4.0))
            w2 = Worker(q2, {"h": h}, clock=clock, backoff_base=4, backoff_max=100)
            for _ in range(20):
                clock.advance(1)
                w2.run_due()
            self.assertEqual(order, [("a", 0.0), ("a", 4.0), ("b", 4.0), ("a", 12.0)])
            self.assertEqual(w2.finished["a"].attempts, 3)
            self.assertEqual([e[2] for e in w2.events.events if e[0] == "start" and e[1] == "a"], [2, 3])
        finally:
            shutil.rmtree(d)

    def test_old_store_files_load(self):
        d = tempfile.mkdtemp()
        try:
            path = os.path.join(d, "q.json")
            with open(path, "w") as f:
                json.dump({"version": 1, "next_seq": 3, "finished": [],
                           "queued": [{"id": "a", "name": "f", "seq": 1, "run_at": 0},
                                      {"id": "b", "name": "f", "seq": 2, "run_at": 0}]}, f)
            q = JobQueue()
            store.load(path, q)
            self.assertEqual(q.get("a").max_retries, 0)
            w = Worker(q, {"f": always_fail}, clock=FakeClock())
            w.run_due()
            self.assertEqual(w.events.kinds(), ["start", "fail", "start", "fail"])
        finally:
            shutil.rmtree(d)


if __name__ == "__main__":
    unittest.main()
