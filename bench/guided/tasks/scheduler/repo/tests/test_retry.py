import unittest

from jobq import Job, JobQueue, Worker, FakeClock


class RetryTests(unittest.TestCase):
    def test_retries_then_succeeds(self):
        clock = FakeClock()
        runs = []

        def flaky(job):
            runs.append(clock.now())
            if len(runs) < 3:
                raise RuntimeError("try again")
            return "ok"

        w = Worker(JobQueue(), {"flaky": flaky}, clock=clock, backoff_base=2.0, backoff_max=60.0)
        w.submit(Job("j", "flaky", max_retries=3))
        for _ in range(10):
            w.run_due()
            clock.advance(1)
        self.assertEqual(runs, [0.0, 2.0, 6.0])
        self.assertEqual(w.finished["j"].state, "done")


if __name__ == "__main__":
    unittest.main()
