"""Saving a queue (and the worker's finished jobs) to a JSON file."""
import json
import os

from .errors import JobError
from .job import Job

VERSION = 1


def save(path, queue, finished=None):
    doc = {"version": VERSION, "next_seq": queue.next_seq(),
           "queued": [j.to_dict() for j in queue.jobs()],
           "finished": [j.to_dict() for j in (finished or {}).values()]}
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(doc, f, indent=1, sort_keys=True)
    os.replace(tmp, path)


def load(path, queue):
    """Fill an empty queue from the file; returns the finished jobs."""
    if len(queue):
        raise JobError("load into an empty queue")
    with open(path) as f:
        doc = json.load(f)
    if doc.get("version") != VERSION:
        raise JobError("unknown store version %r" % doc.get("version"))
    queue.restore([Job.from_dict(d) for d in doc.get("queued", [])], doc.get("next_seq", 1))
    return {d["id"]: Job.from_dict(d) for d in doc.get("finished", [])}
