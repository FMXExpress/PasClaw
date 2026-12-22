# Contributing

## Repository layout

```
src/
  pasclaw/          Program entry point (PasClaw.dpr)
  cmd/              CLI command units — one PasClaw.Cmd.<Name>.pas per top-level command
  pkg/
    agent/          RunToolLoop's compaction / hooks / steering / subagent helpers
    channels/       Telegram, Discord, Slack, Teams, generic webhook, LINE, WhatsApp, Matrix, IRC, Email
    cliui/          ANSI styling, banner, command help rendering
    component/      TPasClawAgent / TPasClawServer TComponent wrappers
    condense/       JSON condensation for tool outputs
    config/         TConfig record + JSON load/save
    cron/           Cron scheduler (PasClaw.Cron.Scheduler)
    gateway/        Indy HTTP server, OpenAI-compatible API, embedded web UI, tool-view formatter
    hashline/       Hashline patch/edit format (PasClaw.Hashline)
    identity/       <platform>:<id> canonical strings + allowlist
    json/           Project-local JSON DOM (PasClaw.JSON)
    kb/             Knowledgebase index + tools
    logger/         Levelled logging + ring buffer + SSE listeners
    mcp/            MCP stdio + HTTP clients + tool bridge
    membench/       Memory benchmark helpers
    memory/         Memory log storage; sub: memory/localvector/ for ONNX + sqlite-vec
    net/            SSRF guard (IPv4 blocklist + DNS re-resolution)
    otel/           PasClaw.Otel — OpenTelemetry traces (OTLP/HTTP+JSON)
    platform/       Platform helpers (Windows OEM decode, etc.)
    providers/      Provider catalog + Anthropic / OpenAI / Gemini HTTP clients + factory
    search/         Web-search providers (DuckDuckGo, Brave, Tavily, SearXNG, Perplexity, Gemini) + HTML→text
    session/        Session store (workspace/sessions/<id>.json)
    shell/          IShellBackend interface + local + docker implementations
    skills/         Skill manifest loading + tool registration + ZIP unpack
    stream/         Streaming reliability (empty-turn retry, idle-timeout)
    tokenizer/      Token counting helpers
    tools/          Built-in tool catalog (fs_*, shell, web, memory, kb, session_search, ...) + RunToolLoop
    tui/            Full-screen terminal UI (Delphi: two-pane; FPC: line-based)
    updater/        GitHub release self-update support
    utils/          Path, file, and string helpers
    vendor/         Vendored deps (dmvcframework for the TUI, etc.)
samples/
  component-console/   Three sample binaries (SampleConsole, SampleSimple, SampleServer)
  skills/hello/        Starter SKILL.md
src/tests/             Pure-Pascal test programs (one per feature)
docs/                  This documentation tree
vendor/Indy/           Vendored Indy (FPC builds only — Delphi has Indy in RAD Studio)
```

## Build conventions

### FPC

```sh
make get-indy        # one-time clone of IndySockets/Indy into vendor/Indy
make get-taurustls   # Linux: one-time clone of TaurusTLS (Indy on OpenSSL 3/4) into vendor/TaurusTLS
make smoke           # build + run a fast subset to catch obvious compile breaks
make all             # build the binary
make clean
```

The Makefile autodetects FPC unit paths on Debian / Homebrew. Overrides:

```sh
make FCLDB_DIR=/opt/fpc/units/x86_64-linux/fcl-db \
     SQLITE_DIR=/opt/fpc/units/x86_64-linux/sqlite \
     LAZUTILS_DIR=/usr/lib/lazarus/3.0/components/lazutils
```

Cross-compile (Windows-on-ARM64):

```sh
make CROSS_TARGET=aarch64-win64 \
     FPC_UNITS_DIR=/opt/fpc/units/aarch64-win64 \
     FPC='fpc -Twin64 -Paarch64' \
     BIN=build/pasclaw-arm64.exe
```

### Delphi

```bat
build-delphi.bat
```

Or open `src/pasclaw/PasClaw.dproj` in the IDE. The `.dproj` keeps `DCC_UnitSearchPath` in sync with the Makefile's `UNIT_DIRS`. When you add a new package directory under `src/pkg/`, you must update **both**:

1. Append the directory to `Makefile`'s `UNIT_DIRS`.
2. Append `..\pkg\<dir>` to `src/pasclaw/PasClaw.dproj`'s `DCC_UnitSearchPath` (single XML element).

A PR that updates one but not the other fails the next dcc64 build:

```
PasClaw.<Caller>.pas(N): F2613 Unit 'PasClaw.<Newpackage>' not found.
```

### Delphi warnings gate

`delphi-warnings-baseline.txt` at the repo root lists every Delphi compiler warning (W codes, not H hints) on main, one row per kind: `project|platform|file|code|message|count`. Line numbers are left out, so moving code doesn't change a row; the count says how often that warning occurs in that file. The header lists the builds it covers: `src/pasclaw/PasClaw.dproj` Win64 and Win32 Release, `studio/PasclawStudio.dproj` Win64 and Win32, `desktop/PasclawDesktop.dproj` Win64 and `browser-desktop/PasclawBrowser.dproj` Win64.

**This is not a CI job.** GitHub's runners have no Delphi and the relay that builds with Delphi can't be reached from CI, so the gate is run by hand, by whoever (person or agent) builds a change with Delphi. With the GridRocket relay:

1. Build each project you touched with the relay's `compile`, then `get_job` until it is done.
2. Save each result under `build/delphi-results/` (any layout): the `result_zip_url` download as is, or its `build.log`, or the `get_job` JSON as `job.json`. A `job.json` next to a `build.log` names that build; otherwise the project comes from the `[...dproj]` at the end of the log's lines and the platform from the compiler banner. The JSON holds at most 200 lines: when its `warning_count` is more than the lines it kept, the check and `--update` refuse it (exit 2) and ask for the zip's `build.log`, and a `build.log` of the same build among the inputs is always used over the JSON. Delete the compiled `output/` to save disk; only `build.log` is read.
3. Run the check:

```sh
make delphi-warnings-check                       # reads build/delphi-results
make delphi-warnings-check DELPHI_RESULTS=/path/to/results
```

It prints each build's total next to the baseline's and exits 1 when a warning is new or occurs more often than in the baseline. Only the builds you saved are compared, so checking one project doesn't need all six. When counts go down it passes and says the baseline can shrink: once the change is on main, rewrite the rows for the builds you have with

```sh
python3 -I scripts/delphi-warnings.py --update delphi-warnings-baseline.txt build/delphi-results
```

and commit the smaller file. `python3 -I scripts/delphi-warnings.py <results>` prints the warnings it finds without comparing. A local MSBuild or dcc log works too (absolute paths are cut back to the repo, whose root is found from the project's known path at the end, so a checkout in `C:\src\PasClaw` works, and MSBuild's repeated summary is skipped); pass `--project src/pasclaw/PasClaw.dproj --platform Win64` if the log doesn't say. `make test-delphi-warnings` (in `make test`) tests the parser and the gate on the samples in `src/tests/fixtures/delphi_warnings/`.

## Test conventions

### One test program per feature

Each test is a standalone Pascal program under `src/tests/`:

```
src/tests/
  fs_grep_tier1_4_tests.pas      ← pins the tier 1-4 fs_grep optimisations
  fs_grep_tier5_6_tests.pas      ← pins tier 5-6 (byte walker + BMH)
  otel_tests.pas                 ← OpenTelemetry trace export shape
  logger_level_quiet_tests.pas   ← --quiet clamp + suppression contract
  shell_filters_tests.pas        ← per-command shell-output condensers
  ...
```

Each compiles to its own binary under `build/`, runs in isolation, exits 0 on success, exits 1 with `FAIL: <msg>` on failure.

### Makefile targets

Every feature test has its own target:

```sh
make test-fs-grep-tier1-4
make test-fs-grep-tier5-6
make test-otel
make test-logger-level-quiet
make test-shell-filters
...
```

`make test` is the aggregate — runs the full battery. It builds `build/pasclaw` first, which brings the shared compiled units in `build/lib` up to date, then runs the tests one per core at a time, each test's output printed together when it ends. Every test compile reads `build/lib` and writes only into a directory of its own (`build/lib/t/<target>`), so compiles running at once never write the same unit. The tests get a `PASCLAW_HOME` of their own (`build/test-home`, emptied first), never `~/.pasclaw`. `make test TEST_JOBS=1` runs them one at a time; `make -jN test-all` runs the list with no build-first step. `make smoke` is the cheapest sanity check (smoke build only; no test compile).

A new test target goes in `TEST_TARGETS`, compiles with `$(TEST_FPC)` rather than `$(FPC) $(FPCFLAGS)`, and must not depend on running alone: free ports, temporary directories, and no fixed paths another test could share.

### Regression test naming

Pin every shipped fix to a named regression test. Test name says **what's pinned**, not the implementation:

| Good | Bad |
|---|---|
| `TestSkipsLargeFileDirectPath` | `TestSizeCheck` |
| `TestRunRootCommandPreservesQuietClamp` | `TestNoOverride` |
| `TestDirectFilePathRespectsCap` | `TestPR240` |

Tests pin **observable behaviour**, not internal mechanisms — so a refactor of the mechanism doesn't break the test as long as the behaviour holds.

### Locking in user-facing regressions

When a code review or user report catches a bug, the fix's regression test should pin **both** halves of the sequence: the path that's correct now AND the path that was buggy. Pattern in `logger_level_quiet_tests.pas`'s `TestRunRootCommandPreservesQuietClamp`:

```pascal
// With the fix
SetLogLevel(llError);
LogInfo(MarkerWithFix);
AssertTrue(not BufferTailHas(MarkerWithFix), 'fix preserves clamp');

// Without the fix (simulated)
SetLogLevel(llError);
SetLogLevelFromString('info');   // the bug
LogInfo(MarkerWithoutFix);
AssertTrue(BufferTailHas(MarkerWithoutFix), 'documents the regression');
```

A future PR that drops the guard fails this test instead of silently reintroducing the bug.

### Test seams

When external state is hard to control in-test (HTTP, env vars, the wall clock), the production unit exposes a swap point:

- `PasClaw.Otel.SetExportTransport(@MyCaptureFunc)` — swap the OTLP/HTTP POST for an in-process callback.
- `PasClaw.Tools.Shell.SetShellRunner(@MyMock)` — swap `RunOneShot` for a scripted mock.

Restore the default after the test (`SetExportTransport(nil)`) so subsequent tests in the same binary aren't affected.

## Comment conventions

PasClaw favours long-form block comments explaining **why** a piece of code exists. Patterns that pay back:

### Unit header

Every `src/pkg/<topic>/PasClaw.<Topic>.pas` opens with a multi-paragraph `(* ... *)` block stating:

1. What the unit's responsibility is in one sentence.
2. The shape of its public API (`Register<Thing>`, `T<Thing>` types).
3. Any non-obvious design choices the reader will hit.
4. Cross-references to related units.

### Inline "WHY" comments

Comment the non-obvious. Skip the obvious. Bad:

```pascal
{ Increment the counter. }
Inc(N);
```

Good:

```pascal
{ FPC 3.2 BaseUnix doesn't ship FpSetenv — only 3.3+ trunk does.
  Call libc setenv(3) via cdecl to stay portable across both. }
function libc_setenv(N, V: PAnsiChar; O: LongInt): LongInt; cdecl;
  external 'c' name 'setenv';
```

### Codex / PR-review attribution

When a code-review caught a bug, the inline fix carries an attribution:

```pascal
{ Codex P2 on PR #119: without this guard, OnError would skip
  exactly the cases an audit/alerting hook most wants to see. }
if (Length(Cfg.Hooks) > 0) and
   ((Resp.StatusCode < 200) or (Resp.StatusCode >= 300)) then
  HooksOnError(...);
```

Future readers grep for `Codex P[12] on PR #N` to find the review thread.

## Commit + PR conventions

### Commit message shape

```
<topic>: <one-line summary>

<body explaining WHY this change exists>

<observable behaviour pinned, if applicable>

<known limitations / follow-ups>
```

Example:

```
fs_grep: ripgrep tier 5+6 -- byte walker + Boyer-Moore-Horspool

Two more ripgrep-inspired wins for fs_grep on top of tier 1-4:
byte-level walker replacing TStringList/StringReplace, and BMH
substring search replacing Pos() with a 256-entry shift table.

Observable behaviour pinned by src/tests/fs_grep_tier5_6_tests.pas:
line numbers exact across the byte walker, CRLF trimming inline,
no-trailing-newline final-line match, multi-match-per-file with
single hashline header, BMH overlapping patterns, m=1 degenerate,
m > n early exit, empty/all-newline bodies don't crash.

Parallel-tool workers still don't propagate the parent's threadvar
span context across the worker boundary — follow-up.
```

### PR description shape

Same skeleton — summary, why, test plan, known limitations / follow-ups. The PR body is the user-facing record of why the change exists; the inline comments are the future-maintainer record.

### Review-fix commits

When a code review on an open PR catches a bug, the follow-up commit names the PR + finding:

```
PR #240 review fix: honor max_file_bytes on direct-file grep

Code review caught that the size cap was only enforced during
directory walk; the direct-file branch missed it. Fix: stat via
FindFirst and skip if SR.Size > MaxFileBytes. Same cost as Walk's
check; no body read on the skip path.

Pin both directions in TestDirectFilePathRespectsCap: oversize
direct-file gets (no matches) at the default 10 MiB cap, and the
same file IS scanned when max_file_bytes is raised.
```

Future readers can `git log --grep "PR #240"` to find every fix related to PR #240.

## Filing issues

The repo's issue tracker lives at https://github.com/FMXExpress/PasClaw/issues. For bug reports, include:

- The `pasclaw version` output.
- The OS + compiler (`fpc -i` or Delphi release).
- The command you ran (with `--quiet` redacted-API-key style, or full output if relevant).
- What you expected vs. what happened.

For feature requests, sketch the use case and the smallest API change that would unlock it.

## Releasing

Releases follow GitHub Releases convention. The updater (`pasclaw update`) reads the latest release from the GitHub API and installs from the asset for the host platform, by name: `-x64-setup.zip` / `-x86-setup.zip` on Windows, `-linux-x86_64.tar.gz` / `-linux-aarch64.tar.gz` on Linux. Those are the names `release-artifacts.yml` uploads; renaming them breaks `pasclaw update`. The DOS and Windows XP zips end in `-dos.zip` and `-winxp-x86.zip`, which none of those suffixes match (`make test-updater-versions` checks it). The Windows XP build (`BuildFlavour` in `PasClaw.Platform`: Free Pascal, 32-bit Windows) updates from `-winxp-x86.zip` and nothing else, by replacing its `pasclaw.exe` ([Windows XP: Updating](windows-xp.md#updating)); `WinXPAssetSuffix` in `PasClaw.Updater` is that name's ending, and `make test-package-retro` holds the packaging script's zip name to it. `make test-update-winxp-e2e` runs that update on Linux against a stand-in release server. Nothing updates from `-dos.zip`.

Cutting a release (`.github/workflows/release-artifacts.yml` has the same steps in its header):

1. Bump the version everywhere it lives; `make lint-version` fails until they agree: `VersionFallback` in `src/pkg/config/PasClaw.Config.pas`, the version info in `src/pasclaw/PasClaw.dproj`, the installer default (`installer/pasclaw.iss` and the table in `installer/README.md`), and the Windows version info of the two clients -- `VerInfo_MajorVer` / `VerInfo_MinorVer` / `VerInfo_Release` and the `FileVersion=` / `ProductVersion=` entries of `VerInfo_Keys`, in both the Win32 and the Win64 group of `studio/PasclawStudio.dproj` and `desktop/PasclawDesktop.dproj`. The clients' exes show that version in Explorer. `PasClaw.exe` itself carries no version resource yet: its `.dpr` has no `{$R *.res}` for MSBuild's generated resource to be linked through.
2. Build Release/Win64 and Release/Win32 with Delphi of `src/pasclaw/PasClaw.dproj`, `studio/PasclawStudio.dproj` and `desktop/PasclawDesktop.dproj`, and check them with the [Delphi warnings gate](#delphi-warnings-gate).
3. Create the GitHub Release for the tag (e.g. `v0.2.0`) and attach, named exactly:
   - `PasClaw-x64.exe`, `PasClaw-x86.exe` -- PasClaw itself;
   - `PasclawStudio-x64.exe`, `PasclawStudio-x86.exe`, `PasclawDesktop-x64.exe`, `PasclawDesktop-x86.exe` -- the native clients;
   - `sk4d-x64.dll`, `sk4d-x86.dll` -- Skia for Studio, copied from the RAD Studio that built it (`$(BDS)\bin64\sk4d.dll` and `$(BDS)\bin\sk4d.dll`). Studio does not start without it, so a Studio exe without its DLL is left out (with a warning) rather than shipped.
4. Publishing the release runs the workflow. It attaches the zipped installers and portable exes (`PasClaw-<ver>-<arch>-setup.zip`, `PasClaw-<ver>-<arch>-portable.zip`), the client zips (`PasClaw-Studio-<ver>-<arch>-portable.zip`, `PasClaw-Desktop-<ver>-<arch>-portable.zip`) the Linux tarballs, which CI compiles with FPC, and the [DOS and Windows XP zips](#the-dos-and-windows-xp-zips) (`pasclaw-<ver>-dos.zip`, `pasclaw-<ver>-winxp-x86.zip`), which CI cross-builds with FPC and tests first, and removes the raw exes and DLLs it packaged. Re-run it from **Actions -> Release artifacts -> Run workflow** with the tag; a re-run takes the exes back out of the zips it made.
5. If the notes list the client zips or the DOS and XP zips, check they are on the release before the next step: **Release notes** does not check that the files it names are there. For the Downloads table of the notes, one row each:
   - `| **MS-DOS (486 or later)** | `pasclaw-<ver>-dos.zip`: `PCLAW.EXE`, the agent on a DOS PC, reaching the model over a serial cable through `pasclaw bridge` on a modern machine |`
   - `| **Windows XP and later (32-bit)** | `pasclaw-<ver>-winxp-x86.zip`: the Free Pascal build of the full `pasclaw.exe`; bring your own OpenSSL 1.0.2 and SQLite DLLs; HTTPS and the agent are not yet tried on XP |`
6. Put the notes in `docs/releases/<tag>.md` through a PR, then run **Release notes** (`release-notes.yml`) with the tag.

The client zips are built by `scripts/package-clients.sh VERSION INDIR OUTDIR`, which you can run locally on the same files to see what ships: each holds the exe, what it reads from beside itself (Studio: `sk4d.dll`, `PasclawDark.style`, `PasclawLight.style`; Desktop: `FMXStyles/Retro/`), `WebView2Loader.dll` from Microsoft's `Microsoft.Web.WebView2` NuGet package (pinned by version and sha256 in the script), the licences, a `THIRD-PARTY-NOTICES.txt` and a `README.txt`. The clients are not in the installer and `pasclaw update` does not touch them.

- **Licences.** `sk4d.dll` is Skia4Delphi (MIT) with Skia (BSD 3-Clause), so every Studio zip carries both texts in `licenses\`. They live in `studio/licenses/`, whose `README.md` says where each was copied from.
- **Checks first.** The script checks the version (`letters, digits, . + _ -`) and that every exe and DLL is a Windows binary of the arch its name says, before it downloads anything. With nothing to package it warns and exits 0 without touching the network.
- **Reproducible.** The same inputs and checkout give the same bytes: every entry carries one timestamp (`SOURCE_DATE_EPOCH`, by default the checkout's commit date), in sorted order, with no extra fields.
- **Re-runs.** A manual run starts from the branch you pick, so the workflow checks out the tag a second time and ships the tag's style books, FMXStyles and licence texts (`PACKAGE_ASSETS_ROOT`); a file the tag is too old to have comes from the workflow's ref, and the log names it. What is attached to the release wins and what is missing comes out of the existing zip: attach only a new `PasclawStudio-<arch>.exe` and it is zipped with the existing zip's `sk4d.dll`; attach only a new `sk4d-<arch>.dll` and it is zipped with the existing zip's exe. With no existing zip, half a Studio pair is left on the release with a warning.
- **Uploads.** A new zip goes up as `<zip>.uploading` and is renamed once complete, so a failed upload leaves the previous zip in place. Runs for the same tag wait for each other.

### The DOS and Windows XP zips

The `retro` job of `release-artifacts.yml` builds both on `ubuntu-24.04`, one matrix leg each, so a failure of one (a toolchain download, a test) leaves the other and every other asset alone:

| Asset | Holds | Tests that must pass first |
|---|---|---|
| `pasclaw-<ver>-dos.zip` | a `PCLAW\` folder with 8.3 names: `PCLAW.EXE`, `CWSDPMI.EXE`, `README.TXT`, `LICENSE.TXT`, `NOTICES.TXT`, `CWSDPMI.DOC`, `COPYING.DJ`, `COPYING.FPC`, `COPYING.LIB`, `COPYING.GPL` | `make test-dos`, `make test-dos-dosbox` (PCLAW.EXE itself in DOSBox-X) |
| `pasclaw-<ver>-winxp-x86.zip` | `pasclaw.exe` (FPC, i386-win32), `README.txt`, `LICENSE.txt`, `THIRD-PARTY-NOTICES.txt`, `licenses\` | `make test-xp` (PE header and imports against XP SP2) |

In the job a test that skips counts as a failure, so a zip is never uploaded untested.

To make them by hand (see [DOS](dos.md#build) and [Windows XP](windows-xp.md#build) for what the toolchain needs):

```sh
make xp-toolchain                      # once: the cross compiler, the DOS and win32 units, the licence texts
make get-indy
make package-retro VERSION=0.2.0       # build/retro/pasclaw-0.2.0-dos.zip and -winxp-x86.zip
make package-retro RETRO=dos           # one of the two; the version defaults to git describe, less the v
make test-package-retro                # test-xp, then packages both and checks the zips; in `make test`
```

`make package-retro` builds with `make dos` and `make xp` and calls `scripts/package-retro.sh VERSION INDIR OUTDIR`, which the workflow calls too. The script never touches the network.

- **Sources.** The job builds the tag's sources (a second checkout, as for the clients) with the toolchain and packaging scripts of the ref the run starts from. A tag from before `make dos` / `make xp` existed gets a notice and no zip.
- **Toolchain.** `scripts/setup-dos-toolchain.sh` builds `ppc386` from the runner's `fpc-source` and takes the units from the official FPC 3.2.2 DOS release and win32 installer on `downloads.freepascal.org`, each pinned by sha256 and downloaded with retries. The job caches the result under the script's hash. `fpc` and `lazarus-src` are Ubuntu 24.04's packages; Indy is cloned by `make get-indy`, as for the Linux tarballs.
- **No DLLs.** The XP build needs OpenSSL 1.0.2 (`libeay32.dll`, `ssleay32.dll`) for HTTPS and `sqlite3.dll` for memory and search. PasClaw has no pinned, hash-checked source of builds of them that run on XP, and the OpenSSL project publishes source only, so the zip ships none and its README says what to get. The packaging script stops if a DLL is in the XP folder.
- **CWSDPMI.** `PCLAW.EXE` does not run without a DPMI host, so `CWSDPMI.EXE` (release 7, from the FPC DOS release) ships beside it. Its terms allow that without source when it is unmodified and users are told of their right to the source and where it is: the script checks the exe's sha256 against release 7's, ships `CWSDPMI.DOC` (its own documentation, which opens with the terms) byte for byte, and `NOTICES.TXT` gives the notice and the source's address.
- **Other licences.** The DOS zip also carries `COPYING.DJ` (the DJGPP stub every go32v2 program starts with; it asks that users are told where to get DJGPP, which `NOTICES.TXT` does) and `COPYING.FPC` with the LGPL and GPL texts it and the others refer to, all byte for byte from the FPC release. The XP zip carries the licences of what is compiled into `pasclaw.exe`: Indy (Modified BSD), the FPC run-time library, Darian and the CMU dictionary, and the zpaq port. PasClaw's own texts are written with CR LF; the DOS ones are plain ASCII.
- **Reproducible zips, not binaries.** The same binaries, checkout and `SOURCE_DATE_EPOCH` give the same zip bytes. Whether two builds give the same `PCLAW.EXE` or `pasclaw.exe` has not been checked.
- **Uploads.** `gh release upload --clobber`: a re-run replaces the zip.

## See also

- [Architecture](./architecture.md) for the system-level orientation map.
- [Troubleshooting](./troubleshooting.md) for issues that have already been hit and fixed (so you can grep for "this looks familiar").
