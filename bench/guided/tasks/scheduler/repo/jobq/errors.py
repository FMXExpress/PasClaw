class JobError(Exception):
    """Invalid use: a bad job field, a duplicate id, an unknown handler."""


class Postpone(Exception):
    """Raised by a handler to run the job again ``secs`` seconds later.
    Not a failure: see README.md, "Handlers"."""

    def __init__(self, secs):
        super().__init__("postponed %ss" % secs)
        self.secs = secs


class PermanentError(Exception):
    """Raised by a handler for a failure that running the job again can
    never fix (bad payload, missing record)."""
