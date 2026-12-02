# Memory

PasClaw's memory subsystem is an operator-curated SQLite FTS5 + (optional) hybrid vector index over markdown notes under `$PASCLAW_HOME/workspace/memory/`.

## Files

```
workspace/memory/
├── SOUL.md                   ← optional: who the agent is; always loaded
├── USER.md                   ← optional: stable facts about the user; always loaded
├── MEMORY.md                 ← the primary note file; always loaded
├── SCARS.md                  ← Atlas-style stable §ANCHOR-NAME ids per recurring failure (pasclaw learn --write-scars, and the nightly pasclaw maintain); reached by memory_search
├── 2026-06-12.md             ← per-day daily notes (cron output appended here; agent writes too); today's and yesterday's always loaded
├── 2026-06-13.md
├── facts.db                  ← distilled facts with kind / scope / confidence / expiry; searchable, swept by pasclaw maintain
├── maintenance/2026-06-13.md ← the nightly pass's report
└── fetched-<sanitised>.md    ← URL bodies written by memory_fetch
```

The index is rebuilt lazily on every `memory_search` call (small N, fast rebuild). For large corpora use the [knowledgebase](./knowledgebase.md) instead — its index is explicit-sync, not lazy.

## Tiers

Memory that stays useful for months is split by how it reaches the model, not by topic:

| tier | what | reaches the model | holds |
|---|---|---|---|
| **1 — always loaded** | `SOUL.md`, `USER.md`, `MEMORY.md`, today's and yesterday's daily note, plus the distilled-facts block | every turn, no search | only what still applies in six months: who the user is, how their systems are laid out, standing preferences |
| **2 — searchable** | the rest of `workspace/memory/*.md`, `SCARS.md`, `facts.db` | `memory_search`, `memory_write` | dated and one-off material: task progress, what happened Tuesday, a fix that worked once, anything with an expiry |
| **3 — reference** | the [knowledgebase](./knowledgebase.md) | `kb_search` / `kb_get`, on demand | durable documents and procedures: network topology, deployment steps, manuals |

**The six-months test.** *Would you still want the agent acting on this in six months with no refresher?* Yes means tier 1. No means a dated note or a fact with an expiry. The model is told this rule in its system prompt, and `pasclaw maintain` reports which tier-1 files are growing.

**Every tier-1 file is capped** at `memory_core_budget_bytes` (default 16 KB, roughly 200 lines; `0` removes the cap). A file over the cap is cut at a line boundary and the model sees a note saying how many bytes were left out and that `memory_search` reaches them — so a daily note used as a scratchpad cannot quietly eat the prompt, and the fix is visible rather than silent. `USER.md` and `SOUL.md` are optional: create them when the facts about the user, or the persona, deserve their own short file instead of a section of `MEMORY.md`. There is no separate budget for them; the same cap applies.

## Tools

| Tool | Purpose |
|---|---|
| `memory_search(query, k?)` | FTS5 BM25 (+ hybrid vector and reranking once the models are fetched) over `workspace/memory/*.md` and `MEMORY.md`, recency-decayed and de-duplicated, plus the distilled fact store. |
| `memory_write(text, kind?, scope?, expires?, event_date?, source?)` | Record one durable fact in the fact store. Mutating — plan mode refuses it, and MCP exposes it only under `--mcp-allow-write`. |
| `memory_fetch(url, name?)` | Fetch a URL and write it to `workspace/memory/fetched-<sanitised>.md`. Registered when `web_fetch_enabled: true`. |
| `session_search(query, k?)` | FTS5 over the full text of every saved session under `workspace/sessions/`. Indexed separately at `workspace/sessions/.search.db`. |

## `memory_search`

```
memory_search({"q": "anthropic streaming retry", "k": 5})
```

Returns up to `k` snippets. Retrieval is keyword (FTS5, BM25) until the local search models are on disk, then hybrid keyword + vector with Reciprocal Rank Fusion, then rescored by the local cross-encoder reranker (see [Hybrid vector backend](#hybrid-vector-backend); the gateway fetches the models itself). Embeddings are computed locally and never leave the host.

What comes back is then ordered for a memory directory, which is mostly daily notes repeating themselves:

- **A wider pool.** The backend is asked for three times `k` (at least 15, at most 50).
- **Noise dropped.** A hit scoring under 2% of the best one goes. With the reranker on, an unrelated note scores about 0, and a list with fewer relevant notes than `k` used to be padded with them.
- **Recency decay.** A dated daily note (`2026-12-01.md`, `2026-12-01-standup.md`) loses half its weight every 30 days. `MEMORY.md`, `USER.md`, `SOUL.md` and any undated note are evergreen. Applied after the noise cut, so an old match is weighted down, never dropped for its age.
- **Duplicates filtered.** A hit whose words overlap a better-placed one's by 90% or more is dropped, and the rest are picked by maximal marginal relevance (λ 0.7): a distinct, slightly weaker note beats a third copy of the top one.

Each hit's `relevance` is that final score, 0 to 1. The web UI's Memory search (`/v1/memory/search`) ranks the same way.

The FTS5 query normaliser strips punctuation, lowercases, and folds Unicode whitespace. Same normaliser `session_search` uses, so both tools treat a query identically.

## `memory_fetch`

```
memory_fetch({"url": "https://blog.example.com/post", "name": "example-post"})
```

Fetches the URL through the same SSRF-guarded pipeline `web_fetch` uses, runs the content through HTML→text extraction, and writes it to `workspace/memory/fetched-<name>.md` with a 4-line provenance header:

```
---
source:      https://blog.example.com/post
fetched_at:  2026-06-12T19:34:18Z
name:        example-post
size_bytes:  18432
---

<body...>
```

The body **never enters context**. The next `memory_search` indexes the file via the same lazy-sync path as any other `workspace/memory/*.md`.

### Auto-dedup

A second `memory_fetch` against the same URL within 24h short-circuits the HTTP and returns "already indexed (cached Nh ago)". The check matches the existing cached file's `source:` and `fetched_at:` header lines against the request before any network round-trip — no provider HTTP made.

The 24h window is deliberate: long enough that a normal agent session doesn't keep re-fetching the same URLs, short enough that legitimately stale content gets refreshed when the conversation comes back to it days later.

Inspired by [chopratejas/headroom](https://github.com/chopratejas/headroom)'s cross-agent memory dedup.

## `session_search`

FTS5 keyword search over every **saved** session, message by message: past conversations, and the turns compaction summarised out of the current one. Each session is indexed from its record (the transcript log `<id>.log.jsonl`, or the live file when there is no log), one row per message. A hit gives the session id, title, the message's number, role, snippet and BM25 score, and the `session_read` call that opens it at that number. Index at `workspace/sessions/.search.db`, lazily rebuilt (a session is reindexed when its `UpdatedAt` advances or its files' sizes change). Gateway stat buckets (`_gateway_v1_chat.json` et al.) are excluded. See [Sessions → Compaction](./sessions.md#compaction) for how a compacted conversation is pointed at it.

Reuses `memory_search`'s FTS query normaliser so both tools treat a query identically.

## System-prompt injection

The system prompt always carries, each capped at `memory_core_budget_bytes` (see [Tiers](#tiers)):

1. `SOUL.md` if present.
2. `USER.md` if present.
3. `MEMORY.md` verbatim (or task-aware slices when `orient_task_aware: true`).
4. Today's daily note (`<today>.md`).
5. Yesterday's daily note (`<yesterday>.md`).
6. The distilled-facts block, when `memory_distill_enabled` is on (`memory_facts_budget` bytes).

`SCARS.md` is **not** injected; it is reached through `memory_search` like any other note. (Earlier versions of this page said otherwise.)

Operators wanting **only** task-relevant slices instead of the verbatim files can try it for a single run without editing config:

```sh
pasclaw agent --orient -m "…"      # --no-orient forces it back off
```

or enable it persistently in `config.json`:

```json
"orient_task_aware": true
```

`PasClaw.Agent.Orient` slices each memory file into markdown-heading sections (paragraph blocks for headingless prose), scores each section against the current task by distinct-token overlap (lowercased, stopword-stripped, length ≥ 3 — deliberately lexical: this runs synchronously in prompt assembly and must not depend on the vector stack's provisioned weights), and injects only the sections that score > 0 — original document order preserved, 4 KB budget per file, with an `(N sections elided — memory_search reaches them)` note so the model knows what it isn't seeing.

The task hint is the current user message (one-shot `-m`, each interactive turn, each `/goal` turn). Call sites without a clear task (gateway requests, embedders that don't pass one) keep verbatim whole-file injection regardless of the flag.

Off by default on every profile — the only ways to turn it on are the `--orient` CLI flag (per run) or `orient_task_aware: true` (persistent).

Inspired by [Abbasi-Alain/atlas](https://github.com/Abbasi-Alain/atlas)'s `orient` step.

## Hybrid vector backend

**The gateway fetches it.** With `memory_auto_provision: true` (the default), `pasclaw gateway` checks once a day, in the background, for what vector search and reranking need, and fetches what is missing:
- sqlite-vec, ONNX Runtime and the MiniLM embedding model (~90 MB), when `vector_search_enabled` is on;
- the bge reranker (~280 MB), when `rerank_search_enabled` is on.

It logs what it is fetching and when it is done; `memory_search` stays keyword-only until then. A download is written to `<file>.part` and renamed when whole, so a gateway stopped halfway leaves nothing that looks installed. A failed fetch is tried again the next day.

To keep a machine from downloading, set `memory_auto_provision: false`, or set `PASCLAW_NO_AUTO_PROVISION=1` for one process (`make test` sets it). By hand:

```sh
pasclaw memory provision     # fetch sqlite-vec + ONNX Runtime + MiniLM into cache/localvector/
pasclaw memory status        # show provisioned artifact state
```

**Reranking is on by default** (`rerank_search_enabled: true`). It does nothing until the local reranker is on disk, and it never falls back to the chat model. Once the model is there, each `memory_search` / `kb_search` rescores up to 50 candidates with it: about half a second a search on a CPU.

**The index follows the notes.** The vector index records what it was built from: each note's path, size and modification time, in `<index>.sync` next to it. A search with nothing changed re-embeds nothing, and a change rebuilds the index from the notes. Before, every search appended every note's chunks again, so the index held each note once per search ever run.

Provisioning artifacts land under `$PASCLAW_HOME/cache/localvector/`:

| Artifact | Purpose |
|---|---|
| `sqlite-vec.so` / `.dll` / `.dylib` | SQLite extension for vector search. |
| `onnxruntime.so` / `.dll` / `.dylib` | ONNX Runtime (the embedder runs ONNX). |
| `all-MiniLM-L6-v2.onnx` | MiniLM 384-d embedder. |
| `tokenizer.json` | HF-style tokenizer for MiniLM. |

The embedder runs **locally**. Embeddings never leave the host — no provider API key required for vector search.

Toggle: `vector_search_enabled: true` (default). Until the models are fetched, `memory_search` and `kb_search` are FTS5-only.

### The static tier — vectors without provisioning

The fact store does not wait for that download. When the ONNX embedder is
unavailable it registers a **static** embedder instead: `hash-ngram-v1@256`,
implemented in `PasClaw.Memory.Embed.Static` with no model file, no
vocabulary and no native runtime. Feature hashing over word unigrams and
character 4-grams, signed accumulation, sublinear damping, L2 normalise.

Be clear about what that buys, because it is easy to oversell:

- it **is** robust to *partial* misspelling and to inflection. A query with
  one word wrong out of several still reaches its fact (cosine ~0.42 against
  the 0.30 retrieval gate). A query where *every* word is misspelled does
  not: `relaese chekclist` scores ~0.18 against the fact it names, which is
  well clear of unrelated text (~0.10) but below the `MinCosine = 0.30` gate
  in `RankFactsBySemantic` — a threshold tuned for MiniLM, not for a bag of
  hashed n-grams. Measured, not estimated; the numbers are pinned in
  `memory_static_embed_tests`;
- it gives the hybrid RRF path a second rank to fuse from the first turn,
  and stops a database accumulating rows with no vector at all;
- it is **not semantic**. `car` and `automobile` score near zero. Nothing
  here has read a corpus.

Because a lexical score is a poor basis for an irreversible merge, the
static tier registers with semantic dedup **disabled**. It ranks; it never
merges. Exact-text dedup is unaffected.

That gate is the obvious next thing to look at. The signal-to-noise
separation is real (0.18 vs 0.10) but the margin is thin, and picking a
lower per-tier threshold off one example pair would be tuning on a sample of
one. The principled fix is a scorer suited to short-query/long-document
matching — cosine between L2-normalised bags systematically under-scores a
short query — rather than a new constant.

A static *semantic* tier is possible later — the model2vec / potion family
is a distilled token-vector table, ~8–30 MB of data with no native runtime,
mean-pooled over the tokenizer `LocalVector.Tokenizer` already implements.
That is still a download, so it belongs beside the ONNX tier rather than in
the always-available one.

### Embedder identity

Every stored vector records which embedder produced it, as `<name>@<dim>`
in the `facts.embed_model` column. Vectors from different embedders are
never compared: two models can share a dimension and still place unrelated
text in the same region, and cosine similarity cannot tell the difference —
so a length check alone is not a guard.

On a model switch, rows from the old space are ignored by semantic reads
(retrieval degrades to keyword ranking) until `BackfillEmbeddings` rewrites
them, which happens automatically at the next startup that registers an
embedder. Rows written before this column existed carry `''` and are
treated the same way.

## `pasclaw learn` — failure mining

```sh
pasclaw learn --min 2 --since 30
pasclaw learn --write             # append a dated block to MEMORY.md
pasclaw learn --write-scars       # also emit SCARS.md
```

Walks `$PASCLAW_HOME/workspace/sessions/*.json` and scans every `mrTool` message for failure-shaped lines (`error:`, `exception:`, `command not found`, `permission denied`, `no such file`, a nonzero `exit=` of any code, etc.), and for misuses a tool pointed out in its own result: the call worked, but the result says it was the wrong call and what to do instead (`grep_files` given a regex, or a definition hunted by guessing its keyword). The notes and what they cluster under are one table in `PasClaw.Tools.Notes`, which the tool builds its notes from, and a line counts only when it starts with one. A misuse clusters by what was done wrong, not by its text, so hunts for two different names are one pattern; it is reported and written with its kind.

What a tool only returns is quoted, not failed. For a tool whose result is text it read, fetched or keeps, only the first line counts, and only as its own `ERROR:` or misuse note. That covers `read_file`, `grep_files`, `memory_search` and `web_fetch`, and also a board's `task`, `rule` and `project`, whose results carry the checks' output, and a subagent's answer (`agent`, `spawn_wait`). So a file with errors in it, a search hit on `SCARS.md`, or one board check read by every agent on the team is not a new failure. The list is `QuotingTools` in `PasClaw.Tools.Notes`, and `learn_tests` fails on a read-only tool it does not classify. Lines of `SCARS.md`, of a maintenance report, and of the Patterns block `--write` puts in `MEMORY.md` are skipped wherever they turn up, a `cat` in a shell included. Without that, `SCARS.md` read back in two sessions would come back as patterns of its own.

Some lines say a result failed but not how: a nonzero `exit=N` (the first line of every `shell_exec` and `execute_code` result), a Python traceback's header, `build FAILED (...)`. They count the result as failed, but they are never a pattern, because every failing command in every session shares them. The pattern is the line that says what went wrong (`ValueError: ...`).

Before a line is kept, its colour codes are removed, so a coloured and a plain run of one failure are one pattern. Its credentials are masked as `<redacted>`:
- URL userinfo;
- tokens with a known prefix (`ghp_`, `sk-`, `xoxb-`, `AKIA`, ...);
- the value after `password=`, `token:`, a `--password` flag or `Bearer`;
- base64 keys;
- long mixed-case alphanumeric runs.

Masking applies in the sample and in the signature, because `SCARS.md` is written unattended and `pasclaw export` copies it into committed rule files. The line is then cut to 400 columns, so a minified bundle on one line is not a megabyte in `SCARS.md`; masking runs first, over the first 4,000 columns, so a secret is never cut in half before it is seen whole. Each candidate normalises into a clustering signature that strips per-session variability — digit runs ≥ 2 collapse to `<n>`, hex runs ≥ 8 (with at least one letter) to `<hash>`, absolute paths to `<path>` — so "fs_write to /tmp/abc123/foo.pas line 42 failed" and "fs_write to /tmp/xyz789/foo.pas line 17 failed" cluster as one pattern. Patterns seen in at least `--min-sessions` distinct sessions (default 2) print sorted by frequency with the tool that triggered them, a verbatim sample, and a first/last-seen window. The tool is the latest call with the result's id: some servers number calls per turn (`c1`, `c2`, ...), so an id alone does not name one call in a session. `--write` appends a dated `### Patterns observed` block to `workspace/memory/MEMORY.md`. `--write-scars` additionally emits `workspace/memory/SCARS.md` with Atlas-style stable `§ANCHOR-NAME` ids per pattern — citable from commit messages and PRs via `git log --grep "§"`. Operator-edited Root-cause / Do / Do-NOT rationale survives re-runs (only new patterns get fresh anchor blocks). A pattern is found again by its signature marker, so a renamed anchor is followed. Two patterns that derive the same anchor (it keeps five words) get `-2`, `-3`, ... rather than the second being dropped as "already there". `--since <days>` limits the scan window so old sessions don't keep resurfacing fixes the operator has already applied.

The nightly [`pasclaw maintain`](./maintenance.md) runs the same mining over the last 30 days, lists the recurring patterns in its report with the anchors they have in `SCARS.md`, and adds the new ones. Both age a session by its last update. A session saved without timestamps ages by its creation time, or else by its file's modification time, so it leaves the window like any other instead of recurring forever.

Inspired by [chopratejas/headroom](https://github.com/chopratejas/headroom)'s `headroom learn` (mining + MEMORY.md) and [Abbasi-Alain/atlas](https://github.com/Abbasi-Alain/atlas) (SCARS anchor convention).

## See also

- [Knowledgebase](./knowledgebase.md) for explicit-sync RAG over large corpora.
- [Tools](./tools.md) — full schemas for `memory_search` / `memory_fetch` / `session_search`.
- [Configuration](./configuration.md) for `vector_search_enabled` / `orient_task_aware` / `web_fetch_enabled`.
- [Sessions](./sessions.md) for the session JSON shape `session_search` indexes.
