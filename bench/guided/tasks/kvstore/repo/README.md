# kvstore

A small persistent key-value store for strings: an in-memory dict, a
journal of every change, and snapshots. Comes with a CLI.

```sh
python3 -m kvstore.cli --dir data set greeting hello
python3 -m kvstore.cli --dir data get greeting
python3 -m unittest -v
```

## Layout

| module | what |
|---|---|
| `kvstore/store.py` | `Store`: get / set / delete / incr / keys / items / compact |
| `kvstore/entry.py` | `Entry`: one value and its metadata, and its record form |
| `kvstore/codec.py` | journal lines: encode, and strict decode |
| `kvstore/persist.py` | snapshot file and journal file |
| `kvstore/clock.py` | `SystemClock`, `FakeClock` |
| `kvstore/cli.py` | the command line |

## Rules

### Keys and values

Keys are non-empty strings without whitespace; values are strings.
Anything else, and any other invalid argument to a store method, raises
`StoreError`. A bool is never accepted where an int is expected.

### Metadata

An `Entry` is a value plus its metadata. **`set` replaces a key's value
and all of its metadata**: after `set`, the key is exactly as if it had
just been created. **`incr` and other in-place updates keep the key's
metadata** and change only the value.

### Time

The store reads the time only from its clock (`clock.now()`, seconds
since the epoch as a float), never from `time` directly. Any time the
store keeps is absolute, so it means the same thing after a restart. A
deadline at time `T` has passed once `clock.now() >= T`.

### Durability

Every change is in the journal before the call returns. Reopening a
store on the same directory gives back exactly the state it had, metadata
included, whether the state comes from the snapshot, the journal, or
both. Entries use the same record form (`Entry.to_record` /
`Entry.from_record`) in both files.

The journal decoder is strict: an unknown op or field is
`CorruptJournal`. Files written by older versions must keep loading, so a
new field in a record is optional when reading.

`compact()` writes a snapshot of the live state and empties the journal.

### CLI

Exit status 0 when done, 1 when the key does not exist (`get`, `del`), 2
for bad usage or a `StoreError` (message on stderr). `--now` pins the
clock for scripting and tests.
