import time


class SystemClock:
    def now(self):
        return time.time()


class FakeClock:
    def __init__(self, t=0.0):
        self.t = float(t)

    def now(self):
        return self.t

    def advance(self, secs):
        self.t += secs
        return self.t
