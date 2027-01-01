# jobq

An in-process job queue: priorities, delayed jobs, a worker that runs
handlers, an event log, and a JSON store to save the queue between runs.

```python
from jobq import Job, JobQueue, Worker, FakeClock

clock = FakeClock()
w = Worker(JobQueue(), {"email": lambda job: "sent"}, clock=clock)
w.submit(Job("j1", "email", {"to": "ann"}))
w.run_due()
print(w.events.events)   # [('start', 'j1', 1), ('done', 'j1')]
```

```sh
python3 -m unittest -v
```

## Layout

| module | what |
|---|---|
| `jobq/job.py` | `Job` and its record form (`to_dict` / `from_dict`) |
| `jobq/queue.py` | `JobQueue`: add, postpone, cancel, pop_ready |
| `jobq/worker.py` | `Worker`: submit, cancel, run_once, run_due |
| `jobq/events.py` | `EventLog` and the event kinds |
| `jobq/store.py` | `save` / `load` |
| `jobq/errors.py` | `JobError`, `Postpone`, `PermanentError` |
| `jobq/clock.py` | `SystemClock`, `FakeClock` |

## Ordering

- A job is **due** once `clock.now() >= job.run_at`. A job that is not
  due never runs before one that is.
- Among due jobs, the **highest priority** runs first; ties go to the job
  with the lower `seq`, its **place in line**, given once by
  `JobQueue.add`.
- **A job keeps its place in line for its whole life.** Whenever a job
  goes back into the queue after running (see `JobQueue.postpone`), it
  keeps its `seq`; only `add` hands out new ones. So, at equal priority,
  a job that went back in line still runs before jobs added after it,
  once it is due.
- Running one job never delays the jobs behind it: a worker step runs
  one handler call and returns.

## Handlers

`handler(job)` returns the job's result, or raises:

- **`Postpone(secs)`**: run the job again `secs` later. This is not a
  failure and not an attempt: `attempts` counts only runs that ended in
  done or fail.
- **`PermanentError`**: a failure that running the job again can never
  fix. It must never lead to the job running again.
- **any other exception**: a failure.

A failed job is in state `failed` with `error` set to
`"<ExceptionType>: <message>"`.

## Events

The worker records every state change in `worker.events`, in order, as
tuples (kinds in `events.py`). Each run emits `start` first and then
exactly one outcome (`done`, `fail` or `postpone`); any other event about
that run comes after its outcome. `start` carries the attempt number,
counting from 1.

## Errors

Invalid fields (a non-int where an int is needed — bools included — or
a value out of range) raise `JobError`, as early as possible: when the
`Job` or `Worker` is created.

## Store

`store.save(path, queue, finished)` / `store.load(path, queue)`. A loaded
queue behaves exactly like the saved one: every job field, each job's
place in line, and the next `seq` come back. Files from older versions
must keep loading; a field they lack takes its default.
