# Agent teams

A **team** is a ready-made set of [standing agents](./agents.md) with
roles, reporting lines and a shared task board. One command creates it,
points it at work, and leaves it running.

```sh
pasclaw team up software-team --goal "an invoice tracker for my shop"
pasclaw team up software-team --project invoice-desk   # work a board you already have
```

Or in the desktop: **Start → Software Factory**, **Ask PasClaw → Build with a
team**, **Start → New Team…**, or just type *"spin up a software team to
build an invoice tracker"* into Ask PasClaw. All of them drive
`POST /v1/teams/up`, and all of them open the team's factory window.

The **web UI** and **Studio** have a **Teams** tab: the teams up in this
workspace, **Start a team** (a template, a goal or an existing board,
optionally parked), and for the open one its members (who is mid-turn),
its open questions and its timeline, with **Park** / **Resume**, **Remove**
(refused with the gateway's reason while a member is mid-turn) and **Pause
all agents** / **Resume agents**. Resuming a parked team on its own board
keeps the goal it was started on. `pasclaw team export` stays CLI-only (it
writes a file on the gateway's machine).

## The Software Factory

One sentence in, a team building it, one window to watch and steer it from.

- **Start it.** **Start → Software Factory** — say what to build, pick the
  team (Software Team by default; Duo for small things), **Build it**. Or in
  **Ask PasClaw**, choose **Build with a team** and type the sentence.
- **The factory window** is the conversation with the team's lead beside its
  live board. The left side is one timeline: what you told the lead, what
  the lead said back at the end of each turn, and what happened on the board
  ("dev submitted T0002 for review", "foreman rejected T0002: …"), each with
  its time. The right side is the board — in review, working, to do, done —
  with **Accept** / **Reject** on work waiting for a verdict and **Edit** /
  **+ Task** for the rest. The header says whether the team is working,
  waiting, parked or finished, who is busy, and what is in each mailbox; a
  question the team asked you shows above the timeline with **Answer**.
- **Steer it.** What you type in the factory goes to the lead, who plans it
  into tasks and hands them out. After **Build with a team**, Ask switches
  itself to **Tell the … team**, so what you type there next goes to the
  same lead; every team at work has that entry. Writing to a team the
  finished board parked puts it back to work; one you parked stays parked
  (the factory's **Resume** puts it back on).
- It repaints on the board's and the agents' events and does not poll. It
  comes back after a reload, like the other windows.

`GET /v1/teams/<name>/feed` is the window's data: the team's header
(members, leads, status, open questions) and the merged timeline. The lead's
side of it is a new record: each finished turn's reply is kept with its time
(`replies.jsonl` beside the agent's message record), because a session holds
the whole transcript but no times.

## What ships

| Template | Agents |
|---|---|
| `duo` | Foreman, 10x Developer — the smallest team that plans, builds and reports |
| `software-team` | Foreman, Product Manager, 10x Developer, UI Psychologist, Test Engineer, Security Engineer |
| `security` | Foreman, Security Engineer — point it at a project that already exists; it sweeps the app, fixes what it finds, and keeps each hole shut ([Security](#security-a-sweep-that-stays-fixed)) |
| `executive-team` | Chief of Staff routing eight C-suite officers — Strategy, Finance, People, Legal (General Counsel), Operations, Marketing, Product, Board Comms |
| `marketing-team` | Head of Marketing routing seven specialists — Strategist, Content Writer, Social Media Manager, Search and AI Visibility Lead (SEO plus AEO/GEO), Lifecycle Marketer, Creative Director, Marketing Analyst ([Marketing](#the-marketing-team)) |

`executive-team` is a port of
[OpenExecutive](https://github.com/SenteLabsAI/OpenExecutive)'s virtual
C-suite into PasClaw's team machinery. Its orchestrator becomes the
Chief of Staff, its "route each question to the relevant few
specialists" becomes task assignment, and its economy is the wake
policy we already have: an officer with no mail and no open assigned
task is never woken, so nine agents cost like the two or three actually
working on the current question. The chief is told so directly — its
role says *two officers is a normal number; eight means you did not
think*.

Two things deliberately differ from OpenExecutive. Its specialists are
invisible — one synthesized voice, the architecture never shown;
PasClaw's whole desktop exists to *watch* agents work, so the officers'
tasks and documents are in the open while the chief still answers in
one voice (the synthesis lands as `docs/brief.md`). And officer
deliverables are **documents in the project** —
`projects/<project>/docs/*.md`, one file per deliverable, the path in
the task notes — because a recommendation that lives only in a chat
message is not a deliverable. The General Counsel role states in every
deliverable that it is an AI, not licensed counsel, and names which
points need a real lawyer.

```sh
pasclaw team up executive-team --goal "prepare our seed fundraise"
```

Every role prompt is built from the same six sections, because the
sections are what make a team a system instead of five chatbots:

1. **Who you are** — one sentence.
2. **What you own** — the artifact this role is accountable for.
3. **What you do NOT own, and who does** — "requirements are the PM's;
   the environment is the Foreman's; closing your own bug is the Test
   Engineer's". This is what stops two agents doing the same work, or
   both assuming the other had it.
4. **How you work** — the same loop for everyone: *read messages → read
   the board → do one increment → update the board → report only if
   something changed that your manager must know*.
5. **Who you talk to** — work goes through the **task board**; messages
   are for exceptions only (blocked, done, need a decision).
6. **What done means** — it ran or was checked, the board says so,
   your manager heard. Claiming done without evidence is the one
   prohibited move.

Roles carry checklists rather than adjectives (the Test Engineer's is
"empty input, wrong input, out of order, twice") and each ends on one
anti-pattern line ("the 10x is never claiming done untested, not
volume").

## The marketing team

The executive team's CMO writes a go-to-market *plan*. `marketing-team`
does the marketing: the words, the calendar, the briefs and the reports,
as files under `projects/<project>/marketing/`.

```sh
pasclaw team up marketing-team --goal "200 sign-ups in 30 days for Tally, a free invoicing app for freelance designers"
```

| Agent | Owns | Writes |
|---|---|---|
| `head` — Head of Marketing (lead) | the plan, the routing, the verdict on every piece | `plan.md`, then `summary.md`: what is ready to publish, in order |
| `strategist` — Marketing Strategist | the audience, the position, the message, the voice | `positioning.md`, which every other role reads before writing |
| `content` — Content Writer | long-form: articles, landing-page copy, case studies | `content/<piece>.md` |
| `social` — Social Media Manager | short posts, each written for its network, and the calendar | `calendar.md`, `social/<week>.md` |
| `search` — Search and AI Visibility Lead | being found in search engines *and* in AI answers | `search/keywords.md`, `search/briefs/`, `search/audit.md`, `search/ai-visibility.md` |
| `lifecycle` — Lifecycle Marketer | email sequences and the newsletter's shape | `email/<sequence>.md` |
| `creative` — Creative Director | the visual direction, image and video briefs, generated assets | `creative/direction.md`, `creative/briefs/`, `creative/assets/` |
| `analyst` — Marketing Analyst | what the numbers say | `measurement.md`, `reports/<date>.md`, from exports you drop in `data/` |

Eight agents price like the two or three the goal needs — the same wake
policy as the executive team, and the Head is told *three is a normal
number; seven means you did not think*. The Head and the Strategist run
on the default model tier (the Head gives every verdict, and everything
else is written from `positioning.md`); the rest on `fast`.

**Search is one role for SEO and for AI answers.** Getting named and cited
by ChatGPT, Claude, Gemini, Perplexity, Copilot and Google's AI Overviews
goes by two names — AEO (answer engine optimization) and GEO (generative
engine optimization) — for one job, and it shares most of its work with
SEO: pages a machine can read that answer the question asked. So one agent
owns both, and AI visibility is a deliverable of its own,
`search/ai-visibility.md`:

1. **The prompt set** — the 20–40 questions a buyer would ask an assistant
   ("best *category* for *audience*", "*us* vs *alternative*", "how do I
   *job*"), drawn from `positioning.md`.
2. **Where we stand** — per prompt: named? cited with a link? who is named
   instead? which pages does the answer cite?
3. **Why** — whether `robots.txt` blocks the AI crawlers, whether the pages
   show their text without JavaScript, whether the site says plainly what
   the product is, for whom, at what price, and where third parties
   describe it.
4. **The fixes, ranked** — answer-first pages, passages that stand alone,
   honest comparison pages, facts with sources, one consistent description
   everywhere, structured data, the third-party mentions worth earning.

Two rules are written into every role, because they are where a marketing
agent goes wrong on its own:

- **Nothing is published from the team.** No role posts, emails or messages
  a channel. Work the Head accepted is *ready*; `summary.md` lists it for
  you to publish. Anything that would go out, and any spend on ads, tools
  or generated media in bulk, is asked through
  [Needs you](#needs-you-one-queue-for-your-calls).
- **No invented numbers.** A search volume, an open rate, a ranking, or
  what an assistant answers comes from a tool the agent ran or a file under
  `marketing/data/`, with its source, or is labelled an estimate. Part 2 of
  `ai-visibility.md` records only what a tool showed; with no search tool
  connected its rows are left for you to fill in.

**What it can and cannot reach.** The team writes with the tools PasClaw
has. Research uses web search when a search provider is configured. The
Creative Director generates images and video when a tool for it is
connected (the Replicate MCP server, for one) and otherwise delivers the
brief and prompt. There is no built-in connection to X, LinkedIn or
Instagram, and none to an analytics source: publishing is yours, and the
Analyst reads the exports you give it. An MCP server for either would be
used like any other tool, behind the same publishing rule.

## Security: a sweep that stays fixed

The **Security Engineer** (`sec`) is on `software-team`, where the
kickoff hands it a *Security sweep* task that waits on the build, and it
is half of the `security` team, which sweeps a project someone already
built:

```sh
pasclaw team up security --project notes --goal "sweep the notes app and fix what you find"
```

Unlike the UI Psychologist and the Code Reviewer, who file what they find
and leave the fix to the developer, it **fixes** — because the fixes that
matter are architectural: one data layer that takes values only as
parameters, one escaping helper, secrets read from the environment, one
allow-list for paths, one place that decides access. Patching instance by
instance is how the next instance gets in. It runs on the default model
tier, not `fast`: following input to a sink through someone else's code
is the reasoning the cheap tier is worst at.

What it does, from its role:

- **Sweep** in order: where untrusted data enters; where each input is
  used (SQL built from strings, shell commands, `eval`/`exec`, paths
  joined from input, HTML built from input, URLs fetched on a user's say,
  deserializers); secrets in source, config and logs; access checks at
  every entry point; unsafe defaults; crypto. The sinks are one
  `grep -rnEi` call in the shell — except `eval(`, which it searches with
  `grep_files`, because the shell's denylist refuses any command with
  that word in it, a pattern included.
- **Prove** each hole before filing it: the input it sent and what came
  back. One it could not demonstrate is titled `[suspected]`.
- **File** each as one task — `[security] <kind>: <where>`, the attack
  and its severity in the notes, the attack as the **criteria** (a check
  that fails today and passes once fixed), and `cause="<kind>"`
  (`sql-injection`, `path-traversal`, `hardcoded-secret`,
  `missing-authz`). The cause makes it a **finding** (below).
- **Fix** the kind at the boundary, with a test that sends the attack,
  and submit with the attack before and after as evidence. A file the
  developer holds under an active task is the developer's until they
  submit.
- **Keep it fixed**: when a finding's fix is accepted, the board tells it
  to draft the check, and it does — written to the *kind* ("no SQL built
  from strings anywhere in the app"), not the one line.

### Findings

`task action=create … cause="sql-injection"` (or `"cause"` on the
desktop's `POST /v1/projects/<p>/tasks`) files the task as a **finding**:

- The board keeps the project **as the finding was filed** — a snapshot
  like a submission's, outside the workspace — so the defect itself is
  kept. The create result names it (`S0001`); the board shows the task
  with `(finding: sql-injection)`.
- A check for that cause can then be **proven against the defect and its
  accepted fix** (`rule action=draft`, below). One fixed finding is
  enough, where a reject cause needs two rejects before anyone is told.
- When the finding's fix is **accepted**, whoever filed it is told —
  the call that drafts the check, with the cause filled in. A finding the
  operator filed goes to the team's leads. Once per cause: not when a
  rule for it exists, was declined, or is waiting in Needs you.

Measured on a live run ([LIVE.md, run 4](../bench/teamboard/LIVE.md#run-4-a-security-sweep)):
three holes found, demonstrated, fixed and verified, and three checks
proven on the first draft — each then caught a *new* instance of its kind
in a function the original hole was not in.

**Building apps.** An app is files: `projects/<name>/app/index.html` and
`app.json`. The Developer's role says so, because the `desktop` tool's
`build_app` asks a *connected browser* to build and there may be no
browser watching. Workers write files; the Foreman uses the desktop
tool only to *show* the result.

## What `team up` does

1. **Seeds the agents** — idempotent on slug. An agent that already
   exists is **kept and reported**, conversation and edited role intact,
   the same contract `SeedSuiteReporting` has. Parents are created
   before their reports.
2. **Binds a board** — creates the project in goal mode, uses yours in
   project mode. In goal mode the project is named from a **short title
   derived off the front of the goal**, not the whole sentence: *"A book
   comparison app: enter up to 4 book titles and compare them side by
   side"* becomes `book-comparison-app`, not a 63-character slug that
   then appears in every path, task listing and message the team sends.
   Same rule the desktop's Ask path has always used, now server-side so
   a team and a hand-built app name things alike. The full goal is kept
   as the project's description.
3. **Sends the kickoff** to the lead, goal or board named — and the team
   by the names tasks are assigned to (`foreman (Foreman), dev (10x
   Developer, reports to foreman)`). Without it the lead's first call
   was `agent list`, which carried every agent's role prompt.
4. **Starts the lead's first run**, so something happens in seconds.
5. **Writes the team's state file**, which is what the wake loop reads.
6. **Turns review on for the board** (unless the template opts out), with
   the template's reviewers. See [Review](#review-the-board-holds-the-rule).

Templates are validated before anything is created: unique slugs, every
`parent` naming an agent in the same template, no reporting cycles, and
**model tiers rather than model ids** (`primary` / `fast` / inherit) —
a template that pinned a model name would go stale the day the name did.

## Tasks have owners

Tasks carry an `assignee` (an agent slug). The Foreman sets it through
the `task` tool — on `create` or on `update`; the board shows `@dev` on
the row. This is not decoration — it is how the wake loop knows who has
work, and how two workers avoid grabbing the same task. A handover said
only in a message is invisible to everything else.

**Work you add reaches the team.** A task created after kickoff — from the
desktop's **New task…**, `POST /v1/projects/<p>/tasks`, or the `task` tool
by anyone but the lead — is news at once: with an owner, the owner hears
(below); without one, the lead hears "operator added T0005 … nobody owns it"
(or, on a board with takers, the takers hear it is theirs to claim); if it
waits on unfinished work, nobody hears until that is done. Before, the task
sat until the lead happened to look. The desktop's checklist mirror — the
chat agent's own steps — is the one exception: handing those to a team
would do them twice.

**The board tells the new owner.** Assigning a task someone can start
messages them ("T0003 … is assigned to you by foreman"), so the handoff
is mail and the team is due on the next tick. A task that still waits
on other work is not news yet — its owner hears when the last of it is
done. Taking a task yourself (`next`, or assigning yourself) tells
nobody. The lead no longer messages assignees as well.

**Notes are added to, not replaced.** Every role is told to describe what
changed in the task notes; an agent's note now lands under its name
(`[dev] Wrote main.py; running it next.`) after the lead's brief instead
of erasing it. The operator's edit on the desktop still replaces — that
is an editor. The board listing keeps the start and the end of a long
trail (`[... 1000 chars ...]`); the task keeps all of it.

## Review: the board holds the rule

The role prompts used to say "claiming done without evidence is the one
prohibited move" and "have the test engineer verify before you close it",
and nothing stopped either. On a team's board the **store** holds the
rule now, so no route to the board skips it
([plan](./team-board-plan.md), Phase 1):

```
task action=submit  project id evidence        builder: todo/active -> review
task action=verdict project id verdict=accept  reviewer: review -> done
task action=verdict project id verdict=reject reason
                                                reviewer: review -> active
```

- **An agent never marks its own work done.** `task update status=done`
  from an agent is refused with the `submit` it should have been, and a
  finished job (`task action=job status=done`, or the desktop's job
  runner) *submits* the task instead of closing it, with the job's
  summary as the evidence.
- **A submission needs evidence** — what was run and what it printed —
  and is recorded with who submitted it, when, and from which job.
- **The verdict is someone else's.** Refused from the submitter, from the
  task's owner, from anyone not on the reviewer list, and from a caller
  that cannot be identified: the caller is the agent whose turn is
  making the call (the same per-thread identity `agent action=send`
  uses), and a turn that is not a standing agent's — the desktop chat, a
  background subagent — is *not* treated as the operator. The refusal
  names who can give the verdict instead.
- **A reject needs a reason**, goes back to `active` with the same owner,
  and the reason is appended to the task's notes. The builder is
  messaged, which wakes it; the reviewers are messaged on a submit for
  the same reason. A task in review is not its builder's to move — only
  a verdict moves it.
- **Who reviews** is the template's `review.by` (`software-team`: `qa`).
  Without one, the submitter's `parent` reviews — in `duo`, the Foreman
  reviews the developer. A submitter is never its own reviewer, even when
  listed: the Test Engineer's own work goes to *its* parent.
  When that leaves nobody (a lead's own work on a board with no
  `review.by`, since a lead has no parent), no agent gives the verdict:
  the task waits in Needs you for yours. An agent that tries is told so.
  Before this, any agent other than the submitter and owner was let
  through, so a lead's own worker could accept the lead's work.
- **The operator can do anything** — close a task in review, send it
  back, edit frozen criteria — from the desktop's **Accept** / **Reject**
  buttons, `POST /v1/projects/<p>/tasks/<t>/verdict`, or a `PATCH`. A
  person is the authority the review exists for, and every override is
  recorded as theirs.

**Criteria** are a task field of their own, one check per line, apart
from the notes. The Product Manager writes them while the task is
`todo`; once work starts they are **frozen** for agents ("reopen it —
status todo — to change them"), and a builder never writes the criteria
for its own task. The verdict is judged against them, and the `verdict`
result lists them back so a reviewer that skipped one is visible in its
own transcript.

**Held-out checks on submit.** Executables in
`$PASCLAW_HOME/scenarios/<workspace>/<project>/` (the
[verification](./configuration.md) scenario format: `*.sh`, `*.py`,
anything executable; run by name order, with the project directory as
the working directory) run before a submission is accepted. A red one
refuses the submit with its output, so work the operator's checks
already reject never costs a reviewer a turn. They live outside the
workspace for the reason verification scenarios do: a check the builder
can open is a check it can "fix". No directory, no gate.

**Receipts.** Every create, assign, start, submit, accept, reject,
reopen, criteria change and direct status change is a line in
`projects/<p>/activity.jsonl`, written by the store so the HTTP routes
and the desktop are recorded alongside the tool. `GET
/v1/projects/<p>/activity[?task=T0004&limit=50]` serves it, and the
desktop shows a task's history when its row is expanded.

**The file tools cannot go around it.** `task.json`, `job.json`,
`project.json` and `activity.jsonl` are refused to every file-writing
tool (whatever `restrict_to_workspace` says) with a pointer to the task
tool; the app the team builds and a job's `artifacts/` stay writable.
What this does not reach is `shell_exec`, whose writes cannot be
path-checked reliably.

### A repeated cause becomes a proven rule

- **Every submission is snapshotted** — a copy of the project as
  submitted, minus the board's records and dependency folders (`.git`,
  `node_modules`, …), at
  `$PASCLAW_HOME/snapshots/<workspace>/<project>/<task>/S0003/`, outside
  the workspace. It is what the reviewer judged; a project over 50 MB is
  not copied (a partial copy would prove things about files that were
  never there), and the newest ten per task are kept.
- **A reject carries a cause**: a short key for the *kind* of mistake
  (`untested-empty-input`, `wrong-path`), slugged and kept on the task
  and its receipt.
- **The second time one cause rejects work on a board**, the team's lead
  is told: the cause, the tasks, and the call that drafts a rule.
- **`rule action=draft`** (`project`, `cause`, `script`, optional `name`)
  proves the check before anyone sees it: it has to **fail** against the
  snapshot of a submission rejected for that cause — or of the project as
  a [finding](#findings) with that cause was filed — and **pass** against
  the same task's accepted fix. A check that passes everything ("does
  not catch it") or fails everything ("would reject good work") is
  refused with both results.
- **You decide.** A proven draft is a decision in Needs you, with the
  script shown. Approved, it joins the project's held-out checks and
  every submit is held to it by the gate above. Declined, the cause is
  recorded and stops nagging.
- You can write one directly: `POST /v1/projects/<p>/rules
  {"cause","script","name"}` — proven the same way, then installed with
  no approval step. `GET /v1/projects/<p>/rules` (and `rule
  action=list`) shows the rules, the ruled and declined causes, how
  often each cause has rejected work, and the findings filed for it.

The scenarios, the drafts and the snapshots are all outside the
workspace, and all refused to the file tools.

A template opts its board out with `"review": false`; a project made by
hand or by the desktop's Ask path does not require review unless you
switch it on (`POST /v1/projects/<p>/review {"review":true}`), so one
person building one app sees no change.

## Needs you: one queue for your calls

Some things only a person can decide — spend money, pick between two
designs, hand over a key. An agent asks with `agent
action=ask_operator` (a `question`, optional `choices`, optional
`project` and `task`):

- **Only the top of the chain asks you.** An agent with a `parent` has
  its question delivered to the parent's mailbox, marked
  `[escalation]`; the parent decides, or asks in turn. The tool holds
  this, not the role prompt, so twelve working agents still produce only
  the questions their leads could not answer.
- A top-level agent's question becomes a **decision**:
  `workspace/decisions/D0012.json` — who asked, the question, the
  choices, the answer and who gave it. A question about a task **blocks
  the task** until it is answered, with a note saying what it waits on.
- **Needs you** on the desktop taskbar appears whenever something waits
  on you and counts it: open decisions, the gateway's pending permission
  `ask` requests (which had no window before), and tasks in review that
  no agent can give the verdict on. The window answers all three.
- **Off the desk.** With `decisions.channel` naming one of your
  configured channels, a new decision is posted there too. A reply of
  `D12 yes` in a chat with any of PasClaw's bots answers it — **only**
  from a sender listed in `decisions.answer_from` (`"telegram:12345"`);
  everyone else's reply is refused with the reason. `allow_senders`
  alone is not enough: an empty one lets anyone talk to the bot.
- **The answer** reaches the asker's mailbox (*"Operator decided D12:
  yes"*), which wakes it under the mail rule, and the task it blocked
  goes back to what it was doing. With choices, the answer must be one
  of them; a decision is answered once.
- Decisions are on the same footing as the board's records: the file
  tools cannot write them, so an agent cannot answer its own question.

`GET /v1/decisions[?open=1]`, `POST /v1/decisions/<id>/answer
{"answer":"yes"}`, and `GET /v1/needs-you` (open decisions plus reviews
only you can give) are the HTTP side. (Until the security run they answered only in
tests: the gateway forwards a fixed list of paths to the desktop's
router, and these were not on it, so a running gateway said 404 and the
desktop's queue never showed an agent's question or a proven rule. A
test now walks that list for every route the desktop answers.)

## Lanes

A template agent may name a **lane**: path globs, relative to the
workspace, that it owns — `"lane": "projects/{{project}}/app/**"` (or a
list). `team up` fills in the board and records the lanes on the project.
From then on that agent's file writes — `write_file`, `edit_file`,
`apply_patch`, every tool that goes through the sandbox's write check —
land only inside its lane. Anything else is refused with whose lane the
path is in:

> refused: outside dev's lane: projects/shop/docs/plan.md is pm's.
> Message pm instead (agent action=send).

or, when no one owns it, with the agent's own lane and "ask your lead".
A laned agent writing outside the workspace is refused too. Agents
without a lane, and turns that are not a standing agent's, are not
bound. `**` is any run of whole path segments, `*` any run inside one,
`?` one character; a lane is never absolute and never goes through
`..`. Re-binding the board to a template without lanes lifts them. The
built-in templates define none; lanes are for templates that want them.

What lanes do **not** reach is `shell_exec`: a shell command's writes
cannot be path-checked reliably, so this is a guard on the file tools,
not a sandbox.

## The wake loop

The gateway ticks every 30 seconds — and within a second of mail for an
idle agent — and, for each team whose own cadence is due (`wake_minutes`,
default 15) or that has mail waiting:

- **supervises** — restarts runs whose process died;
- **reports stalls to the lead** — a task active with no progress for
  two cadences, whose owner is idle, produces a message to the
  *Foreman*, not another poke at the stuck worker. Waking a stuck worker
  repeats the stall; telling its manager is what unsticks it. So does
  **ready work nobody owns** on a board with no takers, after one
  cadence: nothing else would ever say so, because no owner is idle on
  it (a [live run](../bench/teamboard/LIVE.md) stalled exactly there);
- **hands back expired claims** — see *Leases* below;
- **wakes agents that have a reason to run** — pending messages, *ready*
  tasks assigned to them, ready unassigned work for an agent that takes
  from the pool, or tasks **waiting for their verdict**. A task
  in review wakes its reviewer, not its owner: it is not the owner's to
  move. An agent with nothing to do is left alone: a loop that burns a
  provider call per agent per tick to be told "no news" is a bill, not
  a team;
- **parks a finished team** — a board fully done for two ticks stops
  being woken. New work on that board puts it back on, due at once: the
  park was the board's, and the board has work again. A team *you* parked
  (`pasclaw team down`, `POST /v1/teams/down`) stays parked whatever
  arrives.

The wake list defaults to **every agent in the team**, not just the
lead. That was a real bug before it was a default: with only the lead
eligible, a worker holding an assigned task never ran, because an agent
cannot start another agent's turn and nothing else was looking.

**Mail skips the cadence.** The 15-minute wake is there to stop an idle
agent being re-woken every tick about the same unfinished task — nothing
new has happened. A *message* is the opposite: new information, from a
colleague now waiting on the answer. Making it wait out the cadence
meant a lead delegated and the whole team sat still for fifteen minutes,
with the handoff — the entire point of having a team — the slowest thing
in the system. So a team with mail waiting is due immediately — and
"immediately" means it: queueing mail for an idle agent signals the tick,
which runs within a second rather than at its next 30-second slice (that
slice was most of every handoff in a [live run](../bench/teamboard/LIVE.md):
the same 29 answers took 180 s through the 30-second tick and about 5 s
through the signalled one). Mail queued by another process — the CLI's
kickoff — still waits for the next slice. A pass that mail brought forward
is not a tick: stall
reports, the done-board count and the cadence clock move only on cadence
passes, or a stall report — itself mail — would re-send itself on every
pass until the lead acted.

**Work that waits on other work says so.** A task's `waits_on` lists the
tasks it needs (`task action=update waits_on=["T0002"]`). It is
**ready** when every one of them is done — computed, not stored, so it
cannot go stale — and only a ready task wakes its owner. When the last
prerequisite closes, the board messages the dependent's owner, which
makes the team due on the next tick — or, when it has no owner and the
board no takers, the lead, whose job is to hand it out. An edge to a task not on the board,
to itself, or one that would close a cycle is refused when it is set.
`blocked` stays for waits outside the board ("needs the operator's API
key"). The Foreman stops being the scheduler: nobody has to remember to
unblock anything.

**`task action=next`** is how a worker takes work: it claims the oldest
ready `todo` task assigned to the caller, or — for an agent whose
template says `"takes": "any"` — the oldest ready *unassigned* one. The
scan and the claim happen under one lock, so two agents asking at once
get two different tasks, or one of them hears *nothing is ready* with the
reasons (what its own tasks wait on, what it already holds). The claim
makes the task active and the caller's, with a **lease**.

**Leases.** An agent that starts or claims a task holds it for
`teams.claim_lease_minutes` (default 120); the owner touching the task —
any update, a note — renews it, and the task leaving `active` drops it.
On each tick, an active task whose lease ran out **while its holder runs
no turn** — the same turn-lock test supervision uses to spot a dead run,
so a long legitimate turn is never cut — goes back to `todo` with an
`expire` receipt, back to the pool if it was claimed from there, and the
lead is told. Before, a task held by a dead run waited for the stall
report two cadences later and for the lead to do something.

```sh
pasclaw team status        # who is up, their board, last tick
pasclaw team down duo      # park it: agents, conversations and board stay
pasclaw team rm duo        # retire it: the agents go, conversations stay
pasclaw team pause "lunch" # stop everything, running turns included
pasclaw team resume
```

## Stopping and removing

**Pause is the brake**, and it stops the system rather than asking it to:

- **No new turns start** — the tick, the run route and `team up` all
  check it. `POST /v1/agents/pause {"paused":true}`, the **Pause all**
  button in the roster, or `pasclaw team pause`.
- **Turns already running end too**, at their next *safe boundary*. The
  tool loop asks whether it has been stopped at exactly two points:
  before it calls the model, and after a round's tool calls have all
  come back and landed in the history. Both are moments where the turn's
  state is consistent, which is the whole design — a turn cut between a
  file write and the board update that belongs with it leaves exactly
  the half-finished mess someone hitting stop is trying to avoid. What
  this cannot interrupt is a single provider call already on the wire;
  that is what the stream idle timeout is for. What it *can* stop is the
  thing that actually runs away: a turn grinding through its whole
  iteration budget.
- **Whatever the turn did is kept.** A stopped turn still persists its
  transcript and still ends with a note in the conversation saying it
  was stopped, where it stopped, and what it had already done — so the
  agent's next turn picks up instead of starting the same work again.
  That notice is the only thing the pause writes anywhere; nothing is
  queued for the agent to read later. An earlier version did push a
  "wind down" note into each busy agent's steering queue, and it had to
  go: a turn drains its queue at the top of an iteration, *after* the
  boundary check, so once the flag is set the next boundary cancels the
  turn before the next drain. The note could never reach the turn it
  was written for — it sat there until the operator resumed, and the
  resumed turn read "stop, do not pick up another task" as fresh
  instruction and stood back down.
- **Supervision respects it too.** `POST /v1/agents/supervise` restarts
  agents, and restarting is starting a turn, so it refuses with 409
  while paused. Pass `{"dry": true}` to see the verdicts without acting
  — the desktop's **Supervise** button does that automatically when the
  system is paused, and reports "would restart: …".
- **The pause is on disk.** A gateway restart cannot quietly resume a
  system the operator stopped — of the ways this could fail, that is
  the one that would matter most.

**Removing** has two grains. A single agent: the **Retire** button on
its roster row, or `DELETE /v1/agents/<name>`. A whole team:
`DELETE /v1/teams/<name>` or `pasclaw team rm`. Both keep the
**conversation** and the **project** — a conversation is not garbage
because the role that held it was retired, and the work the team did is
the operator's, not the team's.

Retire is refused while anyone involved is **mid-turn** — pause first,
then retire once the turn has stopped. For a team the check runs over
every member *before* anything is deleted, and the refusal names who is
still working: a half-retired team is worse than one still standing.

A team's roster for this purpose is its template's **agent list**, not
its wake list. Those differ the moment a custom template names a subset
in `wake.who` on purpose — a reviewer meant to run only when work is
handed to it, say — and retiring off the wake list would leave the rest
of the team sitting in the roster while reporting the team retired.

## Watching it work

Agent runs now **narrate**. Each tool call publishes an `agent-activity`
event, and the agent's chat window appends it live. Before this, an
agent's window sat frozen until the run finished — the session file is
only written when a turn ends, so a window that dutifully refreshed was
re-reading an unchanged file.

The Foreman's role tells it to **run the screen**: `open_agent` opens a
teammate's window when work is assigned, then `tile`; `minimize_all`
when the board is done. Those are ordinary `desktop` actions — agents
have always had that tool, nothing had ever told one to use it.

## Personas for subagents

A team member can also be used once, without a team: `spawn` and
`spawn_background` take `persona: "<team>/<member>"`, and the subagent
starts with that member's role text at the head of its system prompt.

```json
{ "agent": "general-purpose", "persona": "software-team/qa",
  "prompt": "Test the export button: ..." }
```

- Any template counts, built-in or your own in `workspace/teams/`. The
  role text is the template's, not that of a team you have already seeded
  and then edited in `agents`.
- The member's model tier applies (`fast` means `fast_model`). Its lane,
  its place under a parent and its board are not used: the subagent has
  no private memory, claims no task and wakes nobody. It is told so in
  one line after the role.
- Tools, step limit and mode are the `agent`'s, and the mode rules for
  subagents hold unchanged.
- `spawn_list` with `personas: true` lists every team and member; an
  unknown name is refused with the same list.

See [Tools → `persona`](./tools.md#persona-start-as-a-team-member).

## Your own templates

Drop a JSON file in `workspace/teams/`. A user template **overrides a
built-in of the same name**, so `software-team.json` means *your*
software team.

```json
{
  "name": "duo",
  "title": "My Duo",
  "agents": [
    { "name": "boss", "title": "Boss", "role": "…", "model": "" },
    { "name": "hand", "title": "Hand", "role": "…", "model": "fast",
      "parent": "boss", "takes": "any" }
  ],
  "kickoff": "Goal: {{goal}}  Project: {{project}}",
  "wake": { "minutes": 15 },
  "review": { "by": ["boss"] }
}
```

`takes` is `"routed"` (the default: only what is assigned to it) or
`"any"` (it may also claim unassigned ready work with `next`). `lane`
(a glob or a list, `{{project}}` filled in) limits where the agent's file
tools may write — see [Lanes](#lanes).
`review.by` must name agents in the template; leave it out and each
submitter's parent reviews. `"review": false` (or `{"required": false}`)
leaves the board without review.

`pasclaw team export <file>` writes the live roster out as one of these
— how a team you hand-tuned becomes a team you can share.

## Flags: none — it asks

Nothing to set. A team's members always have the board tools (`task`,
`rule`, and `project`, which every chat has) and the `agent` tool: a team
*is* those tools, and starting one is your opt-in to agents that manage a
board and message each other.

An **ordinary chat** — the CLI, a project chat, Ask PasClaw — has `project`
outright, because it is how any chat builds an app
([desktop](./desktop.md#making-an-app-from-any-chat)), and gets the others by
**asking you**. They are not in a chat's tool list (no schema bytes until
wanted); `tool_search` finds them, and the call waits for your answer —
**Allow once**, **Allow for this session**, or **Deny** — in **Needs you**
on the desktop, the TUI's footer, or the CLI's prompt:

> task: create, title Add a search box, project shop
> This chat wants to manage the project board (task create) — the work a
> team's agents do.

The same goes for the desktop tool's `team_up` ("spin up a team to build
…"): advertised always, asked before anything starts — on *every* turn,
a team member's included, because starting another team is not one of a
team's own tools. Tiling windows asks nothing. With nobody to ask — a cron
run, a piped `pasclaw agent`, a gateway with no desktop connected — the
call is refused, never quietly allowed; so is one that never meets the
question at all (PasClaw's MCP server runs tools directly). A subagent a
chat spawns inherits the question, not the tool.

To say yes for good, write it down as a permission rule:

```json
"permissions": [{"tool": "task", "effect": "allow"}, {"tool": "agent", "effect": "allow"}]
```

The old switches, `desktop_tools_enabled` and `agent_tools_enabled`, still
mean "yes, every chat, always" for configs that set them; nothing needs
them any more.

The **HTTP route stays open**. A person clicking **New team…** is the
operator, and gating them behind a switch meant for the model is the
same category error `/v1/agents` already documents.
