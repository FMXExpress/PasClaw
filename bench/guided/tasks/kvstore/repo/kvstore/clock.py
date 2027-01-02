"""Clocks. The store never calls time.time() itself; it asks its clock,
so tests (and the CLI's --now) can pin the time."""
import time


class SystemClock:
    def now(self):
        return time.time()


class FakeClock:
    def __init__(self, t=1_700_000_000.0):
        self.t = float(t)

    def now(self):
        return self.t

    def advance(self, secs):
        self.t += secs
        return self.t
