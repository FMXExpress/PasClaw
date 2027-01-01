"""Run unittest files in a directory; print one JSON line with the counts.

    python3 pytest_json.py DIR PATTERN

One check per test method. Used by run.py for the visible and the hidden
tests of the Python tasks.
"""
import io
import json
import os
import sys
import unittest


def main():
    d, pattern = os.path.realpath(sys.argv[1]), sys.argv[2]
    sys.path.insert(0, d)
    os.chdir(d)
    suite = unittest.defaultTestLoader.discover(d, pattern=pattern, top_level_dir=d)
    res = unittest.TextTestRunner(stream=io.StringIO(), verbosity=0).run(suite)
    failed = [t.id() for t, _ in res.failures + res.errors]
    total = res.testsRun
    print(json.dumps({"total": total, "passed": total - len(failed), "failed": failed}))


if __name__ == "__main__":
    main()
