class StoreError(Exception):
    """Invalid use of the store: a bad key, a bad value or argument."""


class CorruptJournal(StoreError):
    """A snapshot or journal line that cannot be read."""
