import os
import shutil
import tempfile
import unittest

from jobq import Job, JobQueue, Worker, FakeClock, store


class StoreTests(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.path = os.path.join(self.d, "q.json")

    def tearDown(self):
        shutil.rmtree(self.d)

    def test_round_trip_keeps_order(self):
        clock = FakeClock()
        w = Worker(JobQueue(), {"ok": lambda j: j.id}, clock=clock)
        for jid, prio in [("a", 0), ("b", 1), ("c", 0)]:
            w.submit(Job(jid, "ok", {"k": jid}, priority=prio))
        w.run_once()                        # b
        store.save(self.path, w.queue, w.finished)
        q2 = JobQueue()
        finished = store.load(self.path, q2)
        self.assertEqual(finished["b"].result, "b")
        w2 = Worker(q2, {"ok": lambda j: j.id}, clock=clock)
        w2.submit(Job("d", "ok"))
        w2.run_due()
        self.assertEqual([e[1] for e in w2.events.events if e[0] == "start"], ["a", "c", "d"])
        self.assertEqual(q2.next_seq(), 5)


if __name__ == "__main__":
    unittest.main()
