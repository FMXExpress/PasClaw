import unittest

from jobq import Job, JobQueue, Worker, FakeClock, Postpone, JobError


def boom(job):
    raise ValueError("bad " + job.id)


class WorkerTests(unittest.TestCase):
    def setUp(self):
        self.clock = FakeClock()
        self.calls = []

        def ok(job):
            self.calls.append(job.id)
            return job.payload.get("n", 0) * 2

        self.w = Worker(JobQueue(), {"ok": ok, "boom": boom}, clock=self.clock)

    def test_done(self):
        self.w.submit(Job("a", "ok", {"n": 21}))
        self.assertEqual(self.w.run_due(), 1)
        j = self.w.finished["a"]
        self.assertEqual((j.state, j.result, j.attempts), ("done", 42, 1))
        self.assertEqual(self.w.events.events, [("start", "a", 1), ("done", "a")])

    def test_fail(self):
        self.w.submit(Job("a", "boom"))
        self.w.submit(Job("b", "ok"))
        self.assertEqual(self.w.run_due(), 2)
        a = self.w.finished["a"]
        self.assertEqual((a.state, a.error, a.attempts), ("failed", "ValueError: bad a", 1))
        self.assertEqual(self.w.events.events,
                         [("start", "a", 1), ("fail", "a", "ValueError: bad a"), ("start", "b", 1), ("done", "b")])

    def test_postpone(self):
        tries = []

        def flaky(job):
            tries.append(self.clock.now())
            if len(tries) == 1:
                raise Postpone(30)
            return "ok"

        self.w.handlers["flaky"] = flaky
        self.w.submit(Job("f", "flaky"))
        self.w.submit(Job("g", "ok", run_at=30))
        self.w.run_due()
        self.assertEqual(self.w.events.kinds("f"), ["start", "postpone"])
        self.clock.advance(30)
        self.w.run_due()
        self.assertEqual(self.w.finished["f"].attempts, 1)
        self.assertEqual(self.calls, ["g"])
        self.assertEqual([e for e in self.w.events.events if e[0] == "start"],
                         [("start", "f", 1), ("start", "f", 1), ("start", "g", 1)])

    def test_cancel(self):
        self.w.submit(Job("a", "ok", run_at=10))
        self.assertTrue(self.w.cancel("a"))
        self.clock.advance(10)
        self.assertEqual(self.w.run_due(), 0)
        self.assertEqual(self.w.events.events, [("cancel", "a")])

    def test_unknown_handler(self):
        with self.assertRaises(JobError):
            self.w.submit(Job("a", "nope"))


if __name__ == "__main__":
    unittest.main()
