import unittest

from jobq import Job, JobQueue, JobError


class QueueTests(unittest.TestCase):
    def test_priority_then_seq(self):
        q = JobQueue()
        for jid, prio in [("a", 0), ("b", 5), ("c", 0), ("d", 5)]:
            q.add(Job(jid, "x", priority=prio))
        order = []
        while True:
            j = q.pop_ready(0)
            if j is None:
                break
            order.append(j.id)
        self.assertEqual(order, ["b", "d", "a", "c"])

    def test_not_due_waits(self):
        q = JobQueue()
        q.add(Job("later", "x", priority=9, run_at=10))
        q.add(Job("now", "x"))
        self.assertEqual(q.pop_ready(0).id, "now")
        self.assertIsNone(q.pop_ready(5))
        self.assertEqual(q.pop_ready(10).id, "later")

    def test_postpone_keeps_place(self):
        q = JobQueue()
        a = q.add(Job("a", "x"))
        q.add(Job("b", "x", run_at=5))
        self.assertIs(q.pop_ready(0), a)
        q.postpone(a, 5)
        self.assertEqual([q.pop_ready(5).id, q.pop_ready(5).id], ["a", "b"])

    def test_cancel_and_duplicates(self):
        q = JobQueue()
        q.add(Job("a", "x"))
        with self.assertRaises(JobError):
            q.add(Job("a", "x"))
        self.assertTrue(q.cancel("a"))
        self.assertFalse(q.cancel("a"))
        self.assertIsNone(q.pop_ready(0))
        q.add(Job("a", "x"))
        self.assertEqual(q.pop_ready(0).id, "a")

    def test_bad_fields(self):
        for kw in [{"id": ""}, {"priority": True}, {"priority": 1.5}, {"run_at": "1"}, {"payload": []}]:
            args = dict({"id": "a", "name": "x"}, **kw)
            with self.assertRaises(JobError, msg=repr(kw)):
                Job(**args)


if __name__ == "__main__":
    unittest.main()
