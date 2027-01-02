"""kvstore: a small persistent string key-value store with a journal."""
from .errors import StoreError, CorruptJournal
from .clock import SystemClock, FakeClock
from .store import Store

__all__ = ["Store", "StoreError", "CorruptJournal", "SystemClock", "FakeClock"]
