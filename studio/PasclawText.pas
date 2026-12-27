unit PasclawText;
(*
  PasclawText - text helpers for Studio's tabs that need no FMX, kept out
  of MasterDetail.pas so FPC can compile and test them
  (make test-studio-text); Studio itself builds only with Delphi.

    - The Memory tab's note list: newest first, then by name with numbers
      compared as numbers; the total size; "3 notes".
    - A fact's line of details: kind, scope, id, event date, expiry.
    - The KB tab's documents: sorted by their path inside their source,
      the source shown short (workspace/kb-files), a hit's score as a
      share of the best one's.
    - The Files tab's paths, in the gateway's separator rather than
      Studio's own (a Mac Studio browsing a Windows gateway): joining,
      the parent, the breadcrumb and how much of it fits; folders before
      files; a text with its line numbers.
    - The Skills tab's words for a skill: its kind, where it came from,
      whether its files changed since install, what a staged change does;
      the details a row opens to; the filter.
    - The Cron tab's schedule in words ("Weekdays at 09:00"), what a job
      runs and where it posts.
    - The Checkpoints tab: the folder every file is under, so a row shows
      src/main.pas; Added / Changed; what an Undo restored; the gateway's
      local timestamps, and how long ago.
    - The Stats tab: a row's share of its table, and what a Reset did.
    - The Relay tab: which relay provider sends work to the workers, a
      worker's models, how long since it was heard from, online or stale.
    - The Logs tab: the SSE stream cut into lines (a chunk can end mid-
      line), each line's level, the level and text filter, where a
      reconnect's replay of the gateway's buffer stops repeating what is
      shown, a line as the view prints it.
    - The MCP tab: a server's state in words, its card line, what is
      waiting for a restart and why, which server a tool belongs to;
      environment variables one per line instead of "A=1;B=2"; what is
      wrong with a name, a command or a variable; what a save did; a
      catalog entry's variables.
    - The Vault tab: the searches it suggests, a result's title and line,
      how many matched, an entry's tags, warning, facts and text (its
      description as readable text, not Markdown source), and what Build
      With hands the chat.
    - The Workflow tab: the tool name agents call a workflow by, saved and
      waiting workflows as rows, sorted by name; Saved / Unsaved changes;
      what to say before throwing edits away, or when a save is refused.
    - The Settings tab's config editor: which section a key belongs to
      (the web UI's sections), which entries a search or a section shows,
      where the selection goes when its entry is gone, which values are
      models (they get a picker), the entry count and the state line.
    - The Background tab: a job's state and how long it ran, its row, its
      facts, its transcript; what a Stop or a follow-up message did.
    - Chat's Context panel: token counts as the web UI writes them (12k,
      1.5M), shares, the total against the window, each part's line and
      how far compaction is.
    - Chat's App pane: the project a chat belongs to, the address its app
      is shown from, what to say when it can't be, and the question before
      a program app runs.
    - MarkdownReadingText: a note as formatted text for a plain TMemo --
      headings underlined, bullets as bullets, **, `, [text](url) and
      the like taken out -- so a note reads as text, not as Markdown
      source. The Memory tab's Source button shows the file as saved.
    - Chat's tool cards: a call's args, result and error for reading
      (ToolPartView), and the pictures a result holds.
    - The mini bar (PasclawMini): the latest reply with each tool line cut
      to one line, the tool a turn is running, what its status line says,
      and where it goes when dragged near a screen edge or restored onto
      a screen that is no longer there.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

const
  { The separator between the parts of a details line: "2.1 KB · 3h ago". }
{$IFDEF FPC}
  META_SEP = ' ' + #$C2#$B7 + ' ';
{$ELSE}
  META_SEP = ' ' + #$00B7 + ' ';
{$ENDIF}
  { One character, U+2026, standing in for what was left out. }
{$IFDEF FPC}
  TEXT_ELLIPSIS = #$E2#$80#$A6;
{$ELSE}
  TEXT_ELLIPSIS = #$2026;
{$ENDIF}

type
  { One step of the agent's working checklist (todo_write). }
  TChecklistItem = record
    Text: string;
    Done: Boolean;
  end;
  TChecklistItems = array of TChecklistItem;

  TMemoryNote = record
    Name: string;
    Size: Int64;
    Mtime: Int64;   { Unix seconds, UTC; 0 when the gateway did not say }
  end;
  TMemoryNotes = array of TMemoryNote;

  TKbDoc = record
    Path: string;   { as indexed }
    Root: string;   { the source folder it was indexed from }
    Rel: string;    { Path inside Root (KbRelPath) }
    Chunks: Int64;
    Mtime: Int64;   { Unix seconds, UTC; 0 when unknown }
  end;
  TKbDocs = array of TKbDoc;

  TFsEntry = record
    Name: string;
    IsDir: Boolean;
    Size: Int64;
    Mtime: Int64;   { Unix seconds, UTC; 0 when unknown }
  end;
  TFsEntries = array of TFsEntry;

  { A breadcrumb step: what it says and the folder it opens. }
  TFsCrumb = record
    Caption: string;
    Path: string;
  end;
  TFsCrumbs = array of TFsCrumb;

  TIntArray = array of Integer;
  TTextArray = array of string;

  { A line of the Logs view: as it came (Raw, to match the gateway's
    replay against), its level and message (ParseLogLine), and the time
    Studio received it ('' for a line that was already in the buffer). }
  TLogEntry = record
    Raw: string;
    Level: string;
    Msg: string;
    TimeText: string;
  end;
  TLogEntries = array of TLogEntry;

  { An installed skill as GET /v1/skills lists it. The provenance fields
    are empty when the install kept no record (HasProvenance False). }
  TSkillInfo = record
    Id: string;
    Name: string;
    Kind: string;
    Description: string;
    Path: string;
    Integrity: string;
    HasProvenance: Boolean;
    Source: string;
    Slug: string;
    Version: string;
    InstalledAt: string;
    Sha256: string;
  end;
  TSkillInfos = array of TSkillInfo;

(* Newest first. Notes modified in the same second, or with no time, by
   name: case ignored, a run of digits compared as a number, so
   note-2.md comes before note-10.md. *)
procedure SortNotesNewestFirst(var Notes: TMemoryNotes);

(* <0, 0, >0 as A sorts before, with, after B: case ignored, digit runs
   compared by value. *)
function NaturalCompareText(const A, B: string): Integer;

function NotesTotalSize(const Notes: TMemoryNotes): Int64;

(* The note's index in Notes by name (case ignored), -1 when absent. *)
function FindNote(const Notes: TMemoryNotes; const Name: string): Integer;

(* "1 note", "3 notes". *)
function CountNoun(N: Int64; const One, Many: string): string;

(* A path's last part, after the last / or \ -- whichever the gateway's
   platform used. *)
function NoteBaseName(const Path: string): string;

(* A distilled fact's details on one line: kind, scope, #id, the event
   date and the expiry, each only when present, joined by a middle dot. *)
function MemoryFactMeta(const Kind, Scope, Id, EventDate,
  Expires: string): string;

(* A search snippet on one line: runs of whitespace and line breaks
   become one space; cut at MaxLen characters with an ellipsis. *)
function OneLineSnippet(const S: string; MaxLen: Integer): string;

(* A KB document's path inside its source: guides/install.md for
   /docs/guides/install.md under /docs. Its base name when Root is empty or
   not a prefix of Path at a folder boundary. *)
function KbRelPath(const Path, Root: string): string;

(* The folder a path is in ('' for a bare name), either slash. *)
function KbDirOf(const Path: string): string;

(* A source folder as shown: uploads land in <workspace>/kb-files, which
   reads as workspace/kb-files; any other root as it is. *)
function KbRootLabel(const Root: string): string;

(* True for the uploads folder, <workspace>/kb-files. *)
function KbIsUploads(const Root: string): Boolean;

(* By Rel: case ignored, numbers as numbers. *)
procedure SortKbDocsByPath(var Docs: TKbDocs);

(* The document indexed as Path, -1 when it is not in Docs. *)
function FindKbDoc(const Docs: TKbDocs; const Path: string): Integer;

(* A hit's score as a whole percentage of the best hit's. BM25 scores are
   negative and fused ones positive, so magnitudes are compared; 0 when
   Best is not above 0, at most 100. *)
function ScoreShare(Score, Best: Double): Integer;

(* The separator a gateway path uses: '\' for a path with backslashes
   and no slash (Windows), '/' otherwise. *)
function FsSep(const Path: string): Char;

(* Path without trailing separators, except a root ('/', 'C:\'). *)
function FsNorm(const Path: string): string;

(* Name inside folder Dir, in Dir's own separator. *)
function FsJoin(const Dir, Name: string): string;

(* An absolute path as breadcrumb steps from its root: '/home/u' is
   '/', 'home', 'u'; 'C:\x' is 'C:', 'x'. Each opens its own folder. *)
function FsSegments(const Path: string): TFsCrumbs;

(* The folder Path is in; '' at a root. *)
function FsParent(const Path: string): string;

(* Path's last step ('' at a root). *)
function FsLastName(const Path: string): string;

(* The breadcrumb for Path: inside the workspace or the launch folder it
   starts at that folder's name ('Workspace', 'Launch dir'); elsewhere at
   the root. *)
function FsCrumbs(const Path, WorkspaceRoot, LaunchRoot: string): TFsCrumbs;

(* Which crumbs to show in Avail pixels, given each one's width: all when
   they fit (or Avail is not known, <= 0); otherwise the first, an
   ellipsis (-1) and as many of the last as fit -- the current folder
   always. *)
function FitCrumbs(const Widths: array of Integer; Avail,
  EllipsisWidth: Integer): TIntArray;

(* Folders first, then by name: case ignored, numbers as numbers. *)
procedure SortFsEntries(var Entries: TFsEntries);

(* "3 folders, 12 files", "1 folder", "" for none. *)
function FsCountText(Folders, Files: Integer): string;

(* Text with a line number before each line, right-aligned to the widest
   number: "  9  ...", " 10  ...". One trailing line break is not a line. *)
function NumberLines(const Text: string): string;

(* A skill's kind as a word: Knowledge (also for ''), Prompt, Shell; any
   other kind as given. *)
function SkillKindLabel(const Kind: string): string;

(* What that kind does, in a sentence; '' for one PasClaw doesn't know. *)
function SkillKindTip(const Kind: string): string;

(* Where a skill came from: ClawHub, pasclaw.dev, GitHub, Local; any other
   source as given. *)
function SkillSourceLabel(const Source: string): string;

(* "v1.2" for "1.2" or "v1.2"; '' for ''. *)
function SkillVersionLabel(const Version: string): string;

(* Whether its files still match the install record, in words, and what
   that means; '' when nothing was recorded. *)
function SkillIntegrityLabel(const Status: string): string;
function SkillIntegrityTip(const Status: string): string;

(* True when there is nothing to warn about: no record, or 'ok'. *)
function SkillIntegrityOk(const Status: string): Boolean;

(* A staged change as words: New skill, Rewrite, Edit; else as given. *)
function SkillActionLabel(const Action: string): string;

(* The row's details line: "Knowledge · ClawHub v1.2 · Changed since
   install" -- the source only when recorded, the integrity only when
   there is something to say. *)
function SkillMeta(const S: TSkillInfo): string;

(* The facts a selected skill shows, one per line: kind, file, source,
   installed, archive digest, files. *)
function SkillFacts(const S: TSkillInfo): string;

(* Whether the filter Query (trimmed, case ignored) is in the skill's name,
   id or description. An empty query matches everything. *)
function SkillMatches(const S: TSkillInfo; const Query: string): Boolean;

(* The install target for a catalog hit: clawhub:<slug> for ClawHub,
   hub:<slug> for pasclaw.dev. *)
function CatalogTarget(const Source, Slug: string): string;

(* Whether a catalog slug is installed already: as a skill's id, or as the
   slug its install record names. *)
function SkillInstalled(const Skills: TSkillInfos; const Slug: string): Boolean;

(* A cron expression in words, for the shapes where words are exact:
   "*/5 * * * *" is "Every 5 minutes", "0 9 * * 1-5" "Weekdays at 09:00",
   "0 9 1 * *" "Monthly on day 1 at 09:00". A step is read only when it
   divides the hour or the day evenly (*/7 restarts at :00, so it is not
   "every 7 minutes"). Anything else is '' and the expression stands
   alone -- the same reading the web UI's Cron tab gives. *)
function CronReading(const Spec: string): string;

(* The number of whitespace-separated fields in a cron expression; a
   schedule has five. *)
function CronFieldCount(const Spec: string): Integer;

(* Where a job posts its result, as words: Discord, Slack, Teams, a
   webhook, LINE, WhatsApp; any other kind as given. *)
function CronChannelLabel(const Kind: string): string;

(* What a job does: "Runs skill daily-brief, posts the result to Slack";
   @maintain is the nightly maintenance pass. *)
function CronRunsText(const Skill, ChannelKind: string): string;

(* The folder every path is under, with '/' separators ('' when there is
   none, or it is just the root) -- so a list can show src/app/main.pas
   instead of the whole absolute path. *)
function CommonDir(const Paths: array of string): string;

(* Path with '/' separators, inside Root when it is under it (as CommonDir
   gives it), else whole. *)
function RelUnder(const Path, Root: string): string;

(* A checkpointed file as a word: Added when the turn created it, Changed
   otherwise; Edited on the legacy backend, which doesn't record which. *)
function CheckpointFileKind(const Backend: string; Created: Boolean): string;

(* What an Undo, Redo or Restore did: "Undone. Restored 2 files: a.pas and
   b.pas." -- up to six names (inside Root), then "and 3 more"; "No files
   needed restoring." when none. *)
function RestoredNote(const Done: string; const Paths: array of string;
  const Root: string): string;

(* A gateway timestamp in its local wall-clock form, 2026-12-02T06:10:00
   (or with a space, or without seconds), as a TDateTime. *)
function ParseLocalStamp(const S: string; out D: TDateTime): Boolean;

(* An age in Studio's short form: just now, 5m ago, 3h ago, 2d ago. '' for
   a time more than a minute ahead (a clock that disagrees). *)
function ShortAge(Seconds: Int64): string;

(* Part's share of Total as a whole percentage: "37%", "<1%" for a share
   above zero that rounds to nothing, "0%" when Total is 0. *)
function SharePercentText(Part, Total: Int64): string;

(* What POST /v1/stats/reset did: "Totals reset.", or which sessions kept
   their counters because a turn was running in them. *)
function StatsResetNote(Skipped: Int64): string;

const
  { A worker the gateway hasn't heard from for longer is shown stale --
    the web UI's Relay tab uses the same 30 s. }
  RELAY_STALE_MS = 30000;

(* "a", "a and b", "a, b and c". *)
function JoinAnd(const Names: array of string): string;

(* The Relay tab's provider line: whether a provider of kind relay is
   configured and is the default (State 'ok'), configured but not the
   default ('info'), or missing ('warn'), in a sentence. *)
function RelayProviderText(const RelayNames: array of string;
  const DefaultName: string; out State: string): string;

(* A worker's models, comma-separated; "Any model" when it names none. *)
function RelayModelsText(const Caps: array of string): string;

(* How long since the gateway heard from a worker: just now, 12s ago,
   5m ago, 3h ago, 2d ago. *)
function RelayAgeText(AgeMs: Int64): string;

(* Online / stale counts as a line: "2 workers online · 1 stale",
   "1 worker online", "No workers online". *)
function RelayWorkersSummary(Online, Stale: Integer): string;

(* The data of each complete SSE event in Buffer + Chunk, in order; what
   follows the last line break stays in Buffer for the next chunk. A
   "data:" line's payload is JSON-unescaped (the gateway's /v1/logs sends
   each line JSON-escaped, without quotes). Other lines are skipped. *)
function SseTakeData(var Buffer: string; const Chunk: string): TTextArray;

(* A JSON string body without its quotes, unescaped: \" \\ \/ \b \f \n \r
   \t and \uXXXX. *)
function JsonUnescapeText(const S: string): string;

(* "[warn] message" as level 'warn' and the message; a line without a
   [level] prefix has level ''. *)
procedure ParseLogLine(const Raw: string; out Level, Msg: string);

(* Whether a line shows under the level toggles and the filter text (case
   ignored, against the level and the message). A level outside the four
   shows whatever the toggles say. *)
function LogLineMatches(const Level, Msg, Needle: string; ShowError, ShowWarn,
  ShowInfo, ShowDebug: Boolean): Boolean;

(* Where the new lines start in Replay -- the gateway's buffer, sent again
   on every connect -- given Tail, the last lines already shown: the index
   after the last line of Tail found at the end of a run matching Tail's
   end. -1 when Replay doesn't contain Tail's last line (the gateway
   restarted, or its buffer moved past what was shown); 0 when Tail is
   empty. *)
function ReplayNewFrom(const Tail, Replay: TTextArray): Integer;

(* A line as the Logs view prints it: "14:05:09  WARN   message". TimeText
   '' (a line from the gateway's buffer) leaves the time's room blank. *)
function FormatLogLine(const Level, Msg, TimeText: string): string;

(* "1,234 lines" style counts are grouped by the caller; this says "120
   lines" or "12 of 120 lines shown". *)
function LogCountText(Shown, Total: Integer): string;

const
  { What GET /v1/config shows in place of a saved secret. Sent back as it
    is, the gateway puts the saved value back (matched by server name and
    variable name). }
{$IFDEF FPC}
  SECRET_MASK = #$E2#$80#$A2#$E2#$80#$A2#$E2#$80#$A2;
{$ELSE}
  SECRET_MASK = #$2022#$2022#$2022;
{$ENDIF}

type
  (* A server as GET /v1/mcp lists it: what config.json says, and what the
     running gateway's connection to it negotiated (State '' when this
     gateway never started it). Apply 'restart': config.json and the
     running server differ until the gateway restarts; 'pending': until no
     chat runs (or Refresh asks the gateway to take it up). Removed:
     running, but no longer in config.json. NeedsAuth: it failed because
     it wants an OAuth sign-in; SignIn is where one stands ('pending',
     'done', 'failed', or '' / 'none'), SignInError why the last failed. *)
  TMcpServer = record
    Name: string;
    Cmd: string;
    Args: string;
    Enabled: Boolean;
    State: string;
    Error: string;
    ProtocolVersion: string;
    Negotiation: string;
    ServerName: string;
    ServerVersion: string;
    Apply: string;
    Removed: Boolean;
    NeedsAuth: Boolean;
    SignIn: string;
    SignInError: string;
  end;
  TMcpServers = array of TMcpServer;

  (* A tool as GET /v1/mcp/tools lists it, with the server it belongs to
     (McpToolServer) and its description without the bridge's tag. *)
  TMcpTool = record
    Name: string;
    Server: string;
    Description: string;
    Schema: string;
  end;
  TMcpTools = array of TMcpTool;

  (* An entry of the bundled catalog, GET /v1/mcp/catalog. *)
  TMcpCatalogEntry = record
    Name: string;
    Description: string;
    Transport: string;
    Cmd: string;
    Args: string;
    EnvVar: string;
    AuthFormat: string;
    RequiresOAuth: Boolean;
  end;
  TMcpCatalog = array of TMcpCatalogEntry;

(* cmd as a URL (http:// or https://): the HTTP transport; anything else is
   a command spoken to over stdin and stdout. *)
function McpIsUrl(const Cmd: string): Boolean;

(* ready, connecting or failed from the connection; disabled when
   config.json turns it off; idle when this gateway hasn't started it. *)
function McpStateOf(const S: TMcpServer): string;
function McpStateLabel(const State: string): string;

(* The command line a card shows. A URL server's args are its
   Authorization header: never shown. *)
function McpCommandText(const Cmd, Args: string): string;

(* The server a tool belongs to: the one whose name plus "__" starts the
   tool's name, the longest such name (names can hold "__"); '' for none.
   McpToolShort is the rest of the name; McpToolDesc drops the
   "[mcp:server] " the bridge puts before each description. *)
function McpToolServer(const ToolName: string; const Servers: TMcpServers): string;
function McpToolShort(const ToolName, Server: string): string;
function McpToolDesc(const Desc, Server: string): string;

(* A card's second line: "stdio · npx -y @x/y · 12 tools"; for a failed
   server, why it couldn't connect. *)
function McpServerLine(const S: TMcpServer; ToolCount: Integer;
  ToolsKnown: Boolean): string;

(* "Protocol 2025-06-18 via initialize · Server github-mcp 1.2": what the
   connection negotiated, '' before it has. *)
function McpServerFacts(const S: TMcpServer): string;

(* What a server's state means and what to do about it: waiting for a
   restart, why it failed, still starting, turned off, not connected.
   LiveApply: the gateway connects servers saved through it at once. *)
function McpServerNote(const S: TMcpServer; LiveApply: Boolean): string;

(* "3 servers · 2 ready · 1 failed · 24 tools". *)
function McpSummary(const Servers: TMcpServers; ToolCount: Integer;
  ToolsKnown: Boolean): string;

(* An enabled server still connecting: worth checking again soon. *)
function McpAnyConnecting(const Servers: TMcpServers): Boolean;

(* The names of the servers that differ from config.json until the
   gateway restarts, joined with "and"; '' for none. *)
function McpRestartNames(const Servers: TMcpServers): string;

(* env is "A=1;B=2" in config.json. The editor shows one variable a line
   (LF between them); a line may also hold several, split at ";". *)
function McpEnvToLines(const Env: string): string;
function McpEnvFromLines(const Text: string): string;

(* What is wrong with the variables, '' for nothing. SavedEnv is the env
   as loaded: a NAME=<mask> line keeps its saved value only under a name
   the saved env has. *)
function McpEnvProblem(const Text, SavedEnv: string): string;

(* A name: letters, digits, - and _, starting with a letter or digit, at
   most 48 characters, not another server's (case ignored). *)
function McpNameProblem(const Name: string; const Others: array of string): string;

(* A command, or a full http(s) URL. *)
function McpCmdProblem(const Cmd: string): string;

function McpHasMask(const S: string): Boolean;

(* What a save did beyond config.json, from PUT /v1/config's "mcp":
   " Connecting a now. Restart the gateway to apply it." *)
function McpApplyText(const Name: string; const Connected,
  Restart: array of string): string;

(* A catalog entry's env: a ${VAR} marker naming where the token is read
   from when the gateway starts, never the token. *)
function McpCatalogEnv(const Transport, EnvVar, AuthFormat: string): string;
function McpCatalogNote(RequiresOAuth: Boolean; const Name,
  EnvVar: string): string;

type
  (* A server of the pasclaw.dev MCP directory, as GET /v1/mcp/directory
     lists it. Adding it takes its own record (GET /v1/mcp/directory/<slug>),
     which comes in the catalog entry's shape. *)
  TMcpDirRow = record
    Slug: string;
    Name: string;
    Summary: string;
    Transport: string;
  end;
  TMcpDirRows = array of TMcpDirRow;

(* The Catalog list's first item, saying where the rows came from:
   "From the PasClaw directory (17)"; a list the gateway kept because the
   directory was out of reach (Source "cache"): "From the PasClaw directory
   (17, saved 3h ago; offline: <error>)"; the bundled servers (Source
   "built-in"): "Built in (5); the directory is offline: <error>". *)
function McpDirectoryHeadText(const Source: string; Count: Integer;
  const Error: string; FetchedAt, NowUnix: Int64): string;

(* A row as the Catalog list shows it: "Pulado Arcade Studio · Build games
   from templates..." (the summary on one line, cut), "· stdio" after it
   for a server that is a command to run rather than a URL. *)
function McpDirectoryRowText(const Row: TMcpDirRow): string;

(* A pick whose record could not be had (GET /v1/mcp/directory/<slug>
   answered Status): what to say on the status line. 422 is a transport
   PasClaw cannot connect to; 404 a server no longer listed. *)
function McpDirectoryFailText(const Name: string; Status: Integer;
  const Error: string): string;

(* The form's note once a directory pick filled it: where it came from and
   where its docs are. The token and sign-in notes follow it, as for a
   catalog entry. *)
function McpDirectoryFormNote(const DisplayName, Docs: string): string;

(* POST /v1/mcp/refresh's outcome on the status line: "Refreshing
   pulado's tools: it connects again and lists them afresh" or why not
   (a chat running, the server turned off). *)
function McpRefreshToolsText(const Name: string; Status: Integer;
  const Error: string): string;

const
  { What the Vault tab offers before a search, as the web UI does. }
  VAULT_SUGGESTIONS: array[0..4] of string = ('JSON', 'REST client', 'SQLite',
    'FireMonkey', 'Indy');

type
  (* An entry as GET /v1/vault/<slug> gives it: the registry's public
     listing, all of it a third party's text. *)
  TVaultEntry = record
    Slug: string;
    DisplayName: string;
    Summary: string;
    DescriptionMarkdown: string;
    Category: string;
    Tags: string;
    RepoUrl: string;
    HomepageUrl: string;
    License: string;
    DelphiVersions: string;
    PackageManager: string;
    InstallSnippet: string;
    LatestVersion: string;
    ViewCount: Int64;
    Blocked: Boolean;
    Suspicious: Boolean;
  end;

(* An http(s) URL with nothing odd in it: one a person may follow. *)
function VaultIsWeb(const U: string): Boolean;

(* "https://github.com/a/b.git" as "github.com/a/b"; anything not a web
   URL as it is. *)
function VaultShortUrl(const U: string): string;

(* A result's title: "SuperObject · JSON · v1.2" (the name, else the
   slug). *)
function VaultResultTitle(const DisplayName, Slug, Category,
  Version: string): string;

(* A result's second line: its summary, else where its code lives. *)
function VaultResultLine(const Summary, RepoUrl: string): string;

(* '12 entries for "JSON"', or 'No entries match "x"'. *)
function VaultCountText(N: Integer; const Query: string): string;

function VaultEntryName(const E: TVaultEntry): string;

(* "JSON · v1.2 · Blocked". *)
function VaultEntryMeta(const E: TVaultEntry): string;

(* Why to be careful with an entry pasclaw.dev blocked or flagged; ''. *)
function VaultEntryNote(const E: TVaultEntry): string;

(* The entry to read: its summary, the facts (repository, homepage,
   license, Delphi versions, package manager, tags, views, slug), how to
   install it and its description, as readable text (LF lines). *)
function VaultEntryText(const E: TVaultEntry): string;

(* What Build With attaches to the chat, and the prompt it starts with,
   as the web UI's. *)
function VaultBuildContext(const E: TVaultEntry): string;
function VaultBuildPrompt(const E: TVaultEntry): string;

type
  (* A workflow as GET /v1/workflows lists it, or as GET
     /v1/workflows/pending lists one the agent saved and nobody has
     approved yet (Sha256 to approve exactly what was listed, Replaces,
     what it needs that this machine lacks, its steps). *)
  TWorkflowSummary = record
    Id: string;
    Name: string;
    Description: string;
    Nodes: Integer;
    Sha256: string;
    Replaces: Boolean;
    Missing: string;
    Steps: string;
    StepsDetail: string;
  end;
  TWorkflowSummaries = array of TWorkflowSummary;

(* The tool agents call a workflow by: "wf_" and its id, anything but
   letters, digits, _ and - made _, at most 64 characters -- the web UI's
   rule. *)
function WorkflowToolName(const Id: string): string;

(* By name (the id when it has none), case ignored. *)
procedure SortWorkflowsByName(var W: TWorkflowSummaries);

(* "4 workflows · 1 waiting for approval", or "No workflows yet". *)
function WorkflowSummaryText(Saved, Pending: Integer): string;

(* A saved workflow's row: "Digest · 3 steps", then "wf_digest · what it
   does". *)
function WorkflowRowTitle(const W: TWorkflowSummary): string;
function WorkflowRowLine(const W: TWorkflowSummary): string;

(* A waiting workflow's row: "Digest · 3 steps · Replaces the saved one",
   then what it needs that is missing here, then its steps. *)
function WorkflowPendingTitle(const W: TWorkflowSummary): string;
function WorkflowPendingLine(const W: TWorkflowSummary): string;

(* "fetch: web_fetch · sum: llm" from the steps' ids and tools. *)
function WorkflowStepsLine(const Ids, Tools: array of string): string;

(* Unsaved changes / Saved / New, not saved. *)
function WorkflowStateText(Dirty, HasSaved: Boolean): string;

(* The question before edits are thrown away. *)
function WorkflowLeaveText(const Name: string): string;

(* Why a save was refused: the validation's detail when there is one. *)
function WorkflowSaveFailText(const Error, Detail: string): string;

const
  { The web UI's Settings sections, in its order, then Other for keys it
    has no place for. CONFIG_SECTION_KEYS[i] lists section i's top-level
    config keys, space-separated. }
  CONFIG_SECTION_COUNT = 11;
  CONFIG_SECTION_TITLES: array[0..CONFIG_SECTION_COUNT] of string = (
    'Models & providers',
    'Agent',
    'Tools & sandbox',
    'Memory & knowledge',
    'MCP servers',
    'Gateway & security',
    'Channels',
    'Scheduling',
    'Diagnostics',
    'Backup & transfer',
    'Advanced',
    'Other');
  CONFIG_SECTION_KEYS: array[0..CONFIG_SECTION_COUNT - 1] of string = (
    'default_provider default_model providers fallbacks fast_model plan_model background_model context_window auto_router advisor prompt_cache anthropic_server_tools openai_server_tools gemini_server_tools relay_wait_timeout_ms',
    'subagents_enabled subagents background_jobs_max compaction prune tool_output_cap condense_reversible instructions orient_task_aware hashline_enabled promptware_enabled render_markdown verification teams decisions checkpoints_enabled checkpoints_keep_last',
    'sandbox shell_backend shell_timeout_sec shell_backend_docker permissions permissions_ask_timeout_sec web_fetch_enabled web_search vault_tools_enabled cron_tool_enabled desktop_tools_enabled agent_tools_enabled builtin_progressive_disclosure workflows_enabled workflows_auto_approve worktree skills self_improving_skills',
    'vector_search_enabled rerank_search_enabled rerank_backend rerank_model memory_distill_enabled memory_facts_budget memory_core_budget_bytes',
    'mcp_servers mcp_codemode_default mcp_progressive_disclosure mcp_compact_results mcp_oauth_client_metadata_url',
    'gateway cli',
    'channels allow_senders',
    'crons heartbeat maintenance',
    'stats_collection_enabled diagnostics',
    'backup',
    'profile stream_reliability decision_models database');

type
  TBoolArray = array of Boolean;

  (* An entry of the config tree: its path ("auto_router/easy_model",
     "providers/0/name"; '' for the root), its caption, JSON kind, a short
     preview of its value, and how deep it sits. *)
  TConfigNode = record
    Path: string;
    Caption: string;
    Kind: string;
    Preview: string;
    Depth: Integer;
  end;
  TConfigNodes = array of TConfigNode;

(* The section a path belongs to, by its first segment: 0 ..
   CONFIG_SECTION_COUNT - 1, or CONFIG_SECTION_COUNT (Other); -1 for the
   root. *)
function ConfigSectionOf(const Path: string): Integer;

(* Which entries to show: those in Section (-1: all) that match Needle
   (case ignored, against the path written with dots or slashes and the
   entry's text), with their ancestors and descendants, so a match keeps
   its place and its contents. The root shows only unfiltered. *)
function ConfigVisibleNodes(const Paths, Texts: TTextArray;
  const Needle: string; Section: Integer): TBoolArray;

(* "a/b/0" -> "a/b"; "a" -> ''. *)
function ConfigParentPath(const Path: string): string;

(* Where the selection goes: Keep's index in Paths, else its nearest
   ancestor's, else -1. *)
function ConfigPickPath(const Paths: TTextArray; const Keep: string): Integer;

(* A value that names a model: default_model, fast_model, plan_model,
   background_model, auto_router/easy_model, advisor/model, the skills
   distiller's model, a provider's, a subagent's or a decision backend's. *)
function ConfigIsModelPath(const Path: string): Boolean;

(* "340 entries", "12 of 340 entries". *)
function ConfigCountText(Shown, Total: Integer): string;

(* The editor's state: not loaded, unsaved changes, or as saved. *)
function ConfigStateText(Loaded, Dirty: Boolean): string;

type
  (* A background job as GET /v1/background lists it: a subagent
     (spawn_background) or a shell command (shell_background), from any
     chat. ExitCode -1: none. *)
  TBgJob = record
    Handle: string;
    Kind: string;
    Agent: string;
    Prompt: string;
    State: string;
    Stopping: Boolean;
    StartedAt: string;
    FinishedAt: string;
    ElapsedSec: Int64;
    Session: string;
    ResultPreview: string;
    Error: string;
    ExitCode: Integer;
    Delivered: Boolean;
    CanCancel: Boolean;
    CanMessage: Boolean;
    ContinuedFrom: string;
    ContinuedBy: string;
    Worktree: string;
    { A subagent: its mode (build, plan, improve, space) and which run of
      its conversation this is (2 and up for a follow-up). }
    Mode: string;
    Run: Integer;
  end;
  TBgJobs = array of TBgJob;

(* 45s, 2m 05s, 1h 02m. *)
function BgDurationText(Sec: Int64): string;

(* Running, Stopping (cancelled, its call still finishing), Done, Failed,
   Cancelled. *)
function BgStateLabel(const State: string; Stopping: Boolean): string;

(* A row: "researcher · Running · 2m 05s" ("Subagent" when it names no
   agent, "Shell" for a command), then what it was asked or what came of
   it. *)
function BgJobTitle(const J: TBgJob): string;
function BgJobLine(const J: TBgJob): string;

(* The detail's facts: handle, its chat, started, finished, exit code,
   delivered or not, continued from / by, worktree. *)
function BgJobFacts(const J: TBgJob): string;

(* "3 jobs · 1 running", or, with none, "No background jobs" (ThisChat:
   "... in this chat"). *)
function BgSummaryText(Total, Running: Integer; ThisChat: Boolean): string;

(* A transcript message as the detail prints it: the task with "> ", the
   reply as written, each tool call "  -> " its line, a tool's result
   "  <- " its line; a system message is left out. *)
function BgTranscriptEntry(const Role, Content, ToolLine: string;
  const CallLines: array of string): string;

(* What a follow-up message did, from the route's status. *)
function BgMessageReplyText(Status: Integer; const NewHandle, Error: string): string;

(* N with thousands separators: 4210 -> "4,210". *)
function GroupThousands(N: Int64): string;

(* Token counts the web UI's way: 950, 1.2k, 12k, 1.5M. *)
function FmtTokens(N: Int64): string;

(* N as a share of OfN: "6%", "2.5%", "<0.1%"; '' without a whole. *)
function TokenPercent(N, OfN: Int64): string;

(* The Context button's glance: "12k · 6%", or "12k" with no window. *)
function ContextGlance(Total, Window: Int64): string;

(* The steps in a todo_write checklist: its "- [ ] step" / "- [x] done
   step" lines ("*" bullets too, X either case), in order; any other line
   is skipped. The web UI reads them with the same rule. *)
function ParseChecklist(const Markdown: string): TChecklistItems;

(* What a turn in flight is doing, for the line under its reply:
   "Thinking…", or "Running fs_read…" while a call has no result yet, then
   the time so far once it is past 3 seconds -- "Thinking… · 12s",
   "… · 1m 05s". The web UI's status line says the same. *)
function TurnStatusText(const OpenTool: string; ElapsedMs: Int64): string;

(* One of the thinking line's three dots, its opacity at a moment of the
   turn: the web UI's typingPulse -- 0.25, up to full at 40% of a 1.2 s
   cycle, back down by 80%, resting to the end -- eased, and each dot
   0.15 s behind the one before so the three ripple. Studio steps the dots
   from its clock with this rather than run a looping animation per dot:
   three of those kept FMX repainting the form many times a second, and
   under Wine no TTimer in the app fired while they ran. *)
function ThinkingDotOpacity(ElapsedMs: Int64; Dot: Integer): Single;

(* "12k of 200k tokens · 6%"; with no window known, where it compacts:
   "12k tokens · window unknown, compacts at 80k (15%)"; or "12k tokens". *)
function ContextTotalText(Total, Window: Int64; const Source: string): string;

(* A part's line: "System prompt · 4,210 tokens · 2%". *)
function ContextCategoryLine(const Name: string; Tokens, Whole: Int64): string;

(* What the counts are measured against, and how far compaction is. *)
function ContextNoteText(const Source: string; Window: Int64; CmpEnabled: Boolean;
  Threshold, Counted, Remaining: Int64): string;

(* The line under the chat: "4 turns", then what is waiting (queued
   messages, attachments) only when there is some; "New chat" for one not
   saved yet with nothing in it. *)
function ChatFooterText(Turns, Queued, Attachments: Integer; NewChat: Boolean): string;

(* One side of the window Studio opens at: 85% of the screen's work area,
   no less than Floor (what everything is laid out to fit) and no more than
   Ceiling -- and never more than the screen has. Floor when the screen's
   size is unknown. *)
function StudioWindowSide(Avail, Floor, Ceiling: Integer): Integer;

(* ---- Window sizes: what the layout does at each size (logical units, so
   the same at every display scale). The widths are the client area's.
   Wide: sessions, chat and Details side by side. Medium: Details floats
   over the chat once the chat cannot keep its measure beside it, down to
   the composer and no further (DetailsFloatH). Compact: the sessions
   column is a drawer over the chat, and list-and-detail pages stack.
   Narrow: one pane at a time, signs for words. At every size a button
   that shows words is as wide as they are (ButtonFitW): what gives way
   is its neighbours, never its caption. *)
const
  { below these the window does not go, and nothing more is promised }
  WIN_MIN_W = 480;
  WIN_MIN_H = 400;
  WIN_NARROW_W = 560;
  WIN_COMPACT_W = 820;
  WIN_MEDIUM_W = 1100;
  { under this height the fixed blocks fold: the page's one-line
    introduction, the chat's footer, the composer's spare line }
  WIN_SHORT_H = 520;
  { Settings' sections are a choice box, not a column, under this width
    (the web UI's 760px) }
  WIN_SETTINGS_COMBO_W = 760;
  { a settings page narrower than this puts each label above its control }
  WIN_SETTINGS_STACK_W = 560;
  SPLIT_SHORT_H = 420;
  SPLIT_SHORT_DETAIL_W = 240;

type
  TWindowClass = (wcNarrow, wcCompact, wcMedium, wcWide);

function WindowClassOf(ClientW: Integer): TWindowClass;
function WindowIsShort(ClientH: Integer): Boolean;
function SettingsNavIsCombo(ClientW: Integer): Boolean;
function SettingsRowsStacked(PageW: Integer): Boolean;

(* The header's tabs: how many of them, from the left, are shown in Avail.
   All of them when they fit; else as many as fit beside the "More" button
   (MoreW), which lists the rest -- never fewer than one. *)
function NavTabsShown(const Widths: array of Integer; Avail, MoreW: Integer): Integer;

type
  (* A page that is a list beside its detail: side by side while the detail
     keeps MinDetailW, else the list above the detail, at most 42% of the
     height so the detail keeps the larger share. A window with under
     SPLIT_SHORT_H for the page has no height to stack in: there the two
     stay side by side while the detail keeps SPLIT_SHORT_DETAIL_W. *)
  TSplitPlan = record
    Stacked: Boolean;
    ListSize: Integer;   { the list's width side by side, its height stacked }
  end;

function SplitPlan(AvailW, AvailH, WantW, WantH, MinDetailW: Integer): TSplitPlan;

type
  (* The chat's Details column (Context, Parameters): docked at the right
     while the chat keeps ChatMinW beside it, narrowing down to MinW; then
     it floats over the chat, 88% of the width at most. *)
  TDetailsPlan = record
    Docked: Boolean;
    Width: Integer;
  end;

function DetailsPlan(Avail, Want, MinW, ChatMinW, Gap: Integer): TDetailsPlan;

type
  (* The sessions column: a docked column, or (Compact and below) a drawer
     over the chat. Width is WantW kept within what the window allows. *)
  TSessionsPlan = record
    Drawer: Boolean;
    Width: Integer;
  end;

function SessionsPlan(ClientW, WantW: Integer): TSessionsPlan;

type
  (* The chat's toolbar. Parameters and Context always show; the rest give
     way in this order as the bar narrows: the parameters' summary, then
     every button shows its sign alone, then Tools, Jobs, Undo and Redo,
     and Files go. *)
  TChatBarPart = (cbParams, cbContext, cbFiles, cbUndoRedo, cbJobs, cbTools,
    cbSummary);
  TChatBarWidths = array[TChatBarPart] of Integer;
  TChatBarFit = record
    Shown: array[TChatBarPart] of Boolean;
    Icons: Boolean;
  end;

(* Full: each part's width with its words; Icon: with its sign alone (the
   summary has none: 0). A part that is not there at all has both 0. *)
function ChatBarFit(Avail, Gap: Integer; const Full, Icon: TChatBarWidths): TChatBarFit;
(* Whether a button can show its sign at all: icons are on ([ui]
   icon_buttons) and the style in use has the face. Where it cannot, a
   button that gives up its words for its sign would be blank, so the two
   captions below keep a short word instead. *)
function IconFaceShown(IconsOn, LookupExists: Boolean): Boolean;
(* Context's caption: "Context 90k (45%)" in full, the glance's last word
   ("45%") with the sign alone; with no sign to show (HasIcon false),
   "Ctx 45%", or "Ctx" before anything is counted. *)
function ContextButtonText(const Glance: string; Icons, HasIcon: Boolean): string;
(* Parameters' caption: the word, or nothing beside its sign; with no sign
   to show, the word stays. *)
function ParamsButtonText(Icons, HasIcon: Boolean): string;
(* The width of one of the two in its short form: the sign alone (MinW), the
   sign and TextW of words (IconRoom for the sign and the padding), or with
   no sign the words and TextPad. *)
function ChatBarShortW(TextW: Integer; HasIcon: Boolean;
  MinW, IconRoom, TextPad: Integer): Integer;
(* A button that shows words is never narrower than they are. WantW is the
   width its place in the layout gives it at this window size; TextW the
   words' measure, Pad the room the face takes beside them (its padding,
   and its sign's where it has one). The wider of the two, so a size
   class that gives a button less than its caption needs ("Connected" in
   44 px) grows it and its neighbours give way; a button with no words
   (its sign alone, TextW 0) keeps WantW. *)
function ButtonFitW(WantW, TextW, Pad: Integer): Integer;

const
  (* Send to background: the words a button shows when it has no icon, the
     width they need, and what it says when pointed at (and to a screen
     reader). The web UI's button says the same. *)
  BG_SEND_CAPTION = 'Send to background';
  BG_SEND_TEXT_W = 150;
  {$IFDEF FPC}
  BG_SEND_DASH = #$E2#$80#$94;   { an em dash, as TEXT_ELLIPSIS is spelt }
  {$ELSE}
  BG_SEND_DASH = #$2014;
  {$ENDIF}
  BG_SEND_HINT = 'Send to background ' + BG_SEND_DASH + ' the chat carries on ' +
    'and the result comes back when it is done';

(* What to say when the gateway sent nothing to the background. Reason is
   its word for why (POST /v1/background/detach's "reason"), Said its own
   sentence, What 'subagent' or 'command'. None of these is a fault -- the
   screen was a moment behind the gateway -- so each is a plain sentence
   that says what is true and asks for nothing:
     nothing_waiting, finished, not_found   it has already finished
     starting                               it goes as soon as it has started
     background, at_cap                     the gateway's sentence (it names
                                            the job, or the limit)
   An unknown reason falls back to Said, then to a sentence of its own. *)
function BgSendRefusalText(const Reason, Said, What: string): string;
(* The floating Details column stops above the composer: of the HostH its
   host (the Chat tab) has, it leaves BelowH -- the composer, and anything
   under it -- so Send and Stop are never under it. Docked, the column is
   beside the composer and is as tall as the tab. Never negative; all of
   HostH when nothing is below (not laid out yet). *)
function DetailsFloatH(HostH, BelowH: Integer): Integer;

type
  TNavCaret = record
    Left, Top: Single;
  end;

(* The More tab's caret: CaretW by CaretH, Inset from the tab's right edge
   to the caret's, centred on the tab's height. From the tab's own size and
   nothing else, so it is in the same place idle, under the pointer and
   pressed, whenever it was last placed. *)
function NavCaretPlace(TabW, TabH, CaretW, CaretH, Inset: Single): TNavCaret;

type
  (* The sessions column, as two things: Pref is the person's choice for a
     window with room for a column, and the only one saved ([sidebar]
     visible); Shown is what is on screen now. In a compact window the
     column is a drawer over the chat, which opens and closes for the
     moment: neither a toggle there nor a closing for another pane (Details
     opening, a chat picked) changes Pref. *)
  TSessionsState = record
    Pref: Boolean;
    Shown: Boolean;
  end;

function SessionsStart(Pref: Boolean): TSessionsState;
(* Shown becomes Value. Explicit: the person asked (the toggle, Ctrl+B);
   outside a compact window that is also their choice from now on. *)
function SessionsSet(const S: TSessionsState; Value, Explicit,
  Compact: Boolean): TSessionsState;
(* The window changed class: out of compact the column is as chosen again,
   whatever the drawer was doing. *)
function SessionsResized(const S: TSessionsState; WasCompact,
  Compact: Boolean): TSessionsState;
(* The column's width to save: the person's (Want) unless they have moved
   the splitter since the layout set it (Actual is not Applied), never the
   width a narrow window cut it down to. *)
function SessionsSaveW(Want, Applied, Actual: Integer): Integer;

type
  TWinRect = record
    Left, Top, Width, Height: Integer;
  end;

(* Where the window opens: the place it was left, moved and cut down to lie
   wholly within one screen's work area -- the one it overlapped most, else
   the first (a monitor since unplugged). No smaller than MinW x MinH unless
   the screen is. With no screens known, Saved at the minimum size at least. *)
function PlaceWindow(const Saved: TWinRect; const Areas: array of TWinRect;
  MinW, MinH: Integer): TWinRect;

type
  (* A short window: which fixed blocks give their rows back. *)
  TShortPlan = record
    Intro: Boolean;        { each page's one-line introduction }
    Footer: Boolean;       { the chat's "12 turns" line }
    ComposerH: Integer;    { the composer's text box }
  end;

function ShortPlan(ClientH, ComposerWantH, ComposerMinH: Integer): TShortPlan;

const
  LOGS_BAR_ONE_ROW_W = 854;   { under it the filter has a row of its own }

type
  (* The Logs tab's bar: four level boxes, the line count, Follow and the
     filter. *)
  TLogsBarPlan = record
    Rows: Integer;      { 1, or 2: the filter under the rest }
    CheckW: Integer;    { each level box }
    CountW: Integer;    { the count; 0 = left out }
  end;

function LogsBarPlan(Avail: Integer): TLogsBarPlan;

(* A fixed block inside a pane (a list under another, a preview under its
   list) in a pane HostH high: SharePct of it, at most WantH and at least
   MinH. *)
function FlexBlockH(HostH, WantH, MinH, SharePct: Integer): Integer;

(* A row's input of a natural width (WantW; 0 = it fills the row) in a row
   RowW wide whose label takes LabelW and whose other parts take OtherW:
   never past the row's edge, and never under MinW. *)
function FormInputW(RowW, LabelW, OtherW, WantW, MinW: Integer): Integer;

(* The project a chat belongs to: the one GET /v1/sessions links it to,
   else the desktop's own project conversations, desktop-<slug> (not
   desktop-shell); '' for none. *)
function AppProjectOfSession(const SessionId, Linked: string): string;

(* An apps origin GET /v1/desktop/config may name: http(s)://host[:port],
   nothing after it. *)
function AppsOriginOk(const S: string): Boolean;

(* Where an app's page is shown from: the url its manifest carries
   (/apps/<p>/ or /apps/<p>/~<key>/; anything else is ignored for
   /apps/<p>/), on the apps origin when the gateway has one, else on the
   gateway itself. *)
function AppPageUrl(const Base, AppsOrigin, Project, ManifestUrl: string): string;

(* What the pane says instead of (or above) the app: none yet (or being
   built, while a turn runs), no entry page, a program that runs rather than
   a page, its run state. '' when the page simply shows. *)
function AppStateNote(Exists, Servable, Ready, Runnable, Working: Boolean;
  const Kind, RunState: string): string;

(* The question before a program app runs, with the command it runs. *)
function AppRunQuestion(const Name, Command: string): string;

(* Markdown as readable text for a plain text box. Line by line:
     # / ## heading      the text, underlined (double / single line);
                         ### and deeper: the text alone, after a blank line
     - * + item          a bullet, two spaces per level of indent;
                         [ ] / [x] become an empty / ticked box
     1. / 1) item        the number and a dot, indented the same way
     > quote             a bar, then the text
     --- *** ___         a short rule
     ```code```          the code as written, indented four spaces
     | table |           the row; the |---| line under the header goes
   Inline: `code`, **bold**, *em*, ~~struck~~ lose their markers (not in
   code); [text](url) becomes "text (url)", ![alt](src) its alt text,
   <https://...> the address; \* and the like the character. Runs of blank
   lines become one. Anything else is passed through. *)
function MarkdownReadingText(const Md: string): string;

(* A tool card's parts -- the call's args, its result, its error -- for
   reading, as the web UI's tool-view.js draws them. What comes is a mixed
   bag: an MCP result is JSON whose text is more JSON, one line of
   backslashes; a script is one JSON string with its lines run together
   as \n; a list is one line a screen wide.

   JSON becomes indented "key: value" lines: a list's items each after a
   "- " (an object's first member on the dash's line), a short list of
   plain values on one line in brackets, a list's length beside its key.
   JSON inside a string is unwrapped in place, and an MCP result's
   envelope down to what it holds (its text, unwrapped in turn; an image
   as a picture; a link as its URI), keeping isError and
   structuredContent when they are set. A string with lines in it (or
   past 160 characters) is a block under its key, each line after a bar,
   labelled with its language when its object names one -- execute_code's
   "code (powershell):" -- and that lang is not repeated. Text that is not
   JSON stays text. ANSI colours are taken out of everything.

   Long strings are cut at TV_MAX_STR, members past TV_MAX_ITEMS counted,
   nesting past TV_MAX_DEPTH noted, and past TV_MAX_TREE characters the
   text is left as it came: Raw has it all.

   Images: what the part holds that is a picture, at most TV_MAX_IMAGES,
   each once. An MCP image or a data:image string anywhere (nothing is
   fetched for those); an http(s) URL only in a RESULT -- what a tool
   returned -- by its extension, or under a key that names a picture
   (cover, thumbnail, image_url...). Args are what the model wrote, and
   fetching a URL it made up is the leak the chat's image rule guards
   against. An error is its text, with no pictures. *)
type
  TToolPartKind = (tpArgs, tpResult, tpError);

  TToolPartView = record
    Raw: string;         { the text as it came, ANSI colours out: Raw, Copy }
    Text: string;        { what the card shows }
    Drawn: Boolean;      { Text is not Raw, so the card offers Raw }
    Images: TTextArray;  { http(s) URLs and data:image URIs }
  end;

const
  TV_MAX_TREE = 200000;
  TV_MAX_STR = 4000;
  TV_MAX_ITEMS = 100;
  TV_MAX_IMAGES = 8;
  TV_MAX_DEPTH = 40;      { levels laid out; deeper, a note (Raw has it) }

function ToolPartView(const RawText: string; Kind: TToolPartKind): TToolPartView;

(* A tool card's one-line header: the call as name(args), its arguments
   as key=value -- execute_code(lang=bash), read_file(path=a.txt) -- each
   short plain value as it is, a long or multi-line one (the script, a
   file's content) left out, and one of those only as key=... when nothing
   else is left. Args that are not a JSON object: on one line, cut short.
   At most 140 characters of arguments. *)
function ToolCallHeader(const Name, Args: string): string;

(* The text without ANSI escape sequences (ESC [ ... a letter). *)
function StripAnsiText(const S: string): string;

(* Whether an http(s) URL is a picture Studio can draw (png, jpg, gif,
   webp, bmp): by its path's extension, or, when its path has none, by
   Key naming one (cover, image, img, thumb, icon, avatar, picture, photo,
   poster, logo, banner, sprite, artwork, screenshot, in any case and
   inside a longer key: image_url, coverUrl). *)
function ToolImageUrl(const Url, Key: string): Boolean;

(* ---- Setup (the onboarding guide) ----
   Studio's setup walks the web UI's steps against the same gateway
   routes: Providers (its form), a profile, MCP servers (its tab), memory
   (Memory > Setup), safety, then done -- recorded for every client
   (POST /v1/onboarding). A profile's settings and config.json's own come
   as dotted paths with their values as JSON text. *)
const
  SETUP_PROVIDER = 0;
  SETUP_PROFILE  = 1;
  SETUP_MCP      = 2;
  SETUP_MEMORY   = 3;
  SETUP_VOICE    = 4;
  SETUP_SAFETY   = 5;
  SETUP_DONE     = 6;
  SETUP_STEPS    = 7;

(* The safety step's settings: config.json paths, what the rows say, and
   PasClaw's defaults as JSON text (the web UI's Settings table). *)
const
  SETUP_SAFETY_COUNT = 7;
  SETUP_SAFETY_PATHS: array[0..SETUP_SAFETY_COUNT - 1] of string = (
    'shell_backend', 'shell_backend_docker.image', 'sandbox.restrict_to_workspace',
    'checkpoints_enabled', 'stats_collection_enabled', 'heartbeat.enabled',
    'heartbeat.interval_mins');
  SETUP_SAFETY_LABELS: array[0..SETUP_SAFETY_COUNT - 1] of string = (
    'Run commands', 'Docker image', 'Restrict to the workspace',
    'Edit checkpoints', 'Usage counters', 'Heartbeat', 'Heartbeat every (min)');
  SETUP_SAFETY_DEFAULTS: array[0..SETUP_SAFETY_COUNT - 1] of string = (
    '"local"', '"python:3.12-slim-bookworm"', 'false', 'true', 'true', 'false', '30');

(* A setting's value for a summary line: on/off, the text of a string. *)
function SetupShowValue(const JsonValue: string): string;

function SetupStepName(Step: Integer): string;
(* "Step 2 of 6: Profile" *)
function SetupStepCaption(Step: Integer): string;
(* What a step says, the web card's words. *)
function SetupStepText(Step: Integer): string;
(* A path's value in Paths/Vals, or False. *)
function SetupLookup(const Path: string; const Paths, Vals: TTextArray;
  out Val: string): Boolean;
(* A setting as in effect: config.json's own value, else the profile's,
   else Default (all JSON text). *)
function SetupEffective(const Path: string; const FilePaths, FileVals,
  ProfPaths, ProfVals: TTextArray; const Default: string): string;
(* What the profile sets that config.json sets its own way. config.json
   wins over a profile, so these are offered to clear -- never a list
   (providers, MCP servers), the router (the Providers form sets it), the
   gateway, the default provider or model. *)
function SetupConflicts(const ProfPaths, ProfVals, FilePaths,
  FileVals: TTextArray): TTextArray;
(* A profile's line in the list: stock is the recommended one, PasClaw's
   own defaults. *)
function SetupProfileText(const Name, Description: string): string;
(* "Sets 6: a = 1, b = true ..." with config.json's own value after the
   ones in Conflicts. *)
function SetupSetsText(const ProfPaths, ProfVals, FilePaths, FileVals,
  Conflicts: TTextArray): string;
(* What config.json sets its own way of the profile's settings:
   "config.json sets 1 of these its own way: tool_output_cap 1000 (stock:
   24576)". Empty when nothing clashes. *)
function SetupClashText(const Name: string; const ProfPaths, ProfVals,
  FilePaths, FileVals, Conflicts: TTextArray): string;
(* The last step: what was done, that it is recorded for every client, and
   what waits for a restart. *)
function SetupDoneText(const Lines: TTextArray; Recorded, Restart: Boolean): string;
(* A JSON string value's text (unquoted, unescaped); other JSON as written. *)
function SetupJsonText(const JsonValue: string): string;
(* How many names of a small model tier (lite, mini, haiku, flash, small,
   nano, tiny, fast) a model id has, as words: "gemini-3.5-flash-lite" has
   two, "gpt-5-mini" one, "gemini-3.5-pro" and "MiniMax-M2" none. *)
function ModelSmallScore(const Id: string): Integer;
(* The model to pick first for the second model (simple turns, rate-limit
   fallback) from a provider's list: the id with the most small-tier
   names, not Main; else the first that is not Main; else ''. The web
   wizard's obGuessSmall. *)
function GuessSmallModel(const Ids: TTextArray; const Main: string): string;

(* ---- The thinking level, beside the chat's model box. One value per
   chat: '' follows Settings, else 'default', 'off', 'low', 'medium' or
   'high', sent as the request's "thinking". The button beside the model
   box and the Parameters panel's box both show it. *)
const
  THINK_LEVEL_COUNT = 6;
  { the menu's and the box's order: As in Settings first }
  THINK_LEVELS: array[0..THINK_LEVEL_COUNT - 1] of string =
    ('', 'default', 'off', 'low', 'medium', 'high');

(* A level as it is kept and sent: lower case, trimmed; '' for "settings",
   "inherit", "auto", nothing, and anything that is not a level. *)
function ThinkLevelNorm(const S: string): string;
(* Whether S names something /think takes: a level, or a word for "as in
   Settings". *)
function ThinkLevelKnown(const S: string): Boolean;
(* 'As in Settings', 'Default', 'Off', 'Low', 'Medium', 'High'. *)
function ThinkLevelTitle(const Level: string): string;
(* Its place in THINK_LEVELS (0 for one that is not a level). *)
function ThinkLevelIndex(const Level: string): Integer;
(* What a menu line says after the name. SettingsLevel is what Settings
   holds, named on the As in Settings line. *)
function ThinkLevelDesc(const Level, SettingsLevel: string): string;
(* The level in force: the chat's own, else what Settings holds. *)
function ThinkLevelInForce(const ChatLevel, SettingsLevel: string): string;
(* The button's caption beside its sign: the level in force, or
   'No thinking' for a model the gateway has no thinking setting for. *)
function ThinkQuickLabel(const ChatLevel, SettingsLevel: string;
  Supported: Boolean): string;
(* The button's hint: the level, whose it is, what it does -- or, for a
   model that takes none, why the button offers nothing. *)
function ThinkQuickHint(const ChatLevel, SettingsLevel, Model: string;
  Supported: Boolean): string;
(* Why a level changes nothing for Model (the status line's words when the
   dimmed button is pressed). *)
function ThinkUnsupportedText(const Model: string): string;
(* /think with no level steps here: as in Settings, off, low, medium,
   high, and round again ('default' is reached by name). *)
function ThinkLevelNext(const ChatLevel: string): string;
(* The Parameters summary's part: 'thinking high', or '' when the chat
   follows Settings. *)
function ThinkParamsBit(const ChatLevel: string): string;
(* What the status line says once a level is set. *)
function ThinkSetText(const ChatLevel, SettingsLevel: string): string;
(* The level Settings holds, the default model and which models take a
   level are read from the gateway (GET /v1/models) and kept; they go stale
   when the configuration changes under Studio. True for a request that may
   have changed them: one that went through, was not a read, and was sent to
   the configuration (/v1/config...) or to the profiles (/v1/profile...). A
   query string is not looked at. *)
function ThinkStaleAfter(const Method, Endpoint: string; Ok: Boolean): Boolean;
(* An answer that set out before a later one was asked for is dropped: Seq
   is the number its request was given, Latest the newest number given. *)
function ThinkAnswerApplies(Seq, Latest: Integer): Boolean;

type
  (* The button in the composer's bar: its sign and the level's name, its
     sign alone, or left out (the level is then in the Details column's
     Parameters, and /think). *)
  TThinkQuickShape = (tqHidden, tqIcon, tqLabel);
  TThinkQuickFit = record
    Shape: TThinkQuickShape;
    ModelW: Integer;   { the model box's width beside it; 0: left out }
  end;

const
  { with the level named beside it, the model box keeps at least this }
  THINK_MODEL_KEEP = 150;
  { narrower than this the model box goes (PasClaw.Client.Voice's
    VoiceBarModelMin) }
  THINK_MODEL_MIN = 64;

(* The button takes its room from the model box, so the bar's other
   controls stay where they were. ModelW: the width the model box was
   given with no button beside it (0: already left out). Spare: what the
   bar has left over. IconW, LabelW: the sign's width and what the name
   adds. Gap: between two controls.
   The name shows while the model box keeps THINK_MODEL_KEEP; the sign
   while it keeps THINK_MODEL_MIN; then the model box goes and the sign
   stays in its place, as in the web UI; with no model box, the sign shows
   if the bar has the room, else the button is left out. What it returns
   never takes more than ModelW (or Spare) had: nothing is clipped. *)
function ThinkQuickFit(ModelW, Spare, IconW, LabelW, Gap: Integer): TThinkQuickFit;

type
  { Where the mini bar sits: free, or snapped to the work area's top or
    bottom edge. }
  TMiniEdge = (meFree, meTop, meBottom);

(* The latest reply as the mini bar shows it: the gateway's tool trace
   lines (a call, U+23FA, and its result, U+23BF) each cut to MaxChars on
   one line -- a call as "> name(args)", a result indented under it, in
   marks every font has -- the rest as it came, blank lines at the ends
   left out. *)
function MiniReplyText(const Reply: string; MaxChars: Integer): string;
(* The tool the turn is running: the name of the last call line when no
   result line came after it; '' otherwise. *)
function MiniRunningTool(const Reply: string): string;
(* The mini bar's status line: disconnected, thinking, running a tool,
   replying, listening, connected. Tool: the tool running, when known;
   '' to take it from the reply's trace (MiniRunningTool). *)
function MiniStatusText(Online, Sending, Dictating, DictBusy, VoiceOn: Boolean;
  const VoicePhase, Tool, Reply: string): string;
(* The bar's top after a drag ends: within Reach of the work area's top or
   bottom edge it snaps there, Inset in from it, and Edge says which. *)
function MiniSnapTop(BarTop, BarH, WorkTop, WorkBottom, Reach, Inset: Single;
  out Edge: TMiniEdge): Single;
(* Pos moved so Pos..Pos+Size lies within Lo..Hi (at Lo when it cannot). *)
function MiniClampAxis(Pos, Size, Lo, Hi: Single): Single;
(* Whether a reply the person put away stays away: yes while it is the
   same reply however much text it gains as it streams; a new reply comes
   back into view. An id is "chat|message": the same message in the same
   chat is the same reply, and so is it in a new chat that has just been
   given its id (the chat part was ''). *)
function MiniReplyStaysHidden(Hidden: Boolean; const ShownId, NowId: string): Boolean;

const
  { how long a notice (the microphone would not start...) shows in the
    bar's status line, in ms }
  MINI_NOTICE_MS = 8000;

(* Whether the bar's status line shows a notice that came at NoticeAt
   (ms on the same clock as NowMs): for MINI_NOTICE_MS, and only until the
   person does something after it came (LastAction, ms; 0 for nothing). *)
function MiniNoticeShows(const Notice: string; NoticeAt, LastAction,
  NowMs: UInt64): Boolean;
(* A notice for one status line: its first line, cut to MaxChars with an
   ellipsis; the whole of it goes in the line's hint. *)
function MiniNoticeLine(const Notice: string; MaxChars: Integer): string;

type
  (* The bar's buttons that give way when the bar is narrower than it
     wants to be (a small screen); Send and back to Studio never do. *)
  TMiniBarPart = (mpAudio, mpComputer, mpVoice, mpDictate);
  TMiniBarParts = set of TMiniBarPart;

(* The bar's width on a work area WorkW wide: Want, or what is left Inset
   in from each side when that is less; never under Least. *)
function MiniBarWidth(WorkW, Want, Inset, Least: Single): Single;
(* Which of the four show in a bar BarW wide: all of them when the
   message box keeps BoxMin; else they go one at a time until it does --
   reply audio first, then computer use, then Voice, Dictate last. Fixed
   is what always stays (the grip, Send, back, the paddings); BtnW one
   button with its gap. *)
function MiniBarParts(BarW, Fixed, BtnW, BoxMin: Single): TMiniBarParts;
(* The message box's width in a bar BarW wide showing Parts: what Fixed
   and a BtnW for each of them leave; never under 0. *)
function MiniBoxWidth(BarW, Fixed, BtnW: Single; Parts: TMiniBarParts): Single;
(* How many lines the message box shows for a draft whose wrapped text is
   TextH tall in a font whose line is LineH: one for no text, the text's
   own count (to the nearest line) up to MaxLines; Scroll says the text
   has more lines than that, so the box needs its scroll bar. *)
function MiniMemoLines(TextH, LineH: Single; Empty: Boolean; MaxLines: Integer;
  out Scroll: Boolean): Integer;
(* Where a menu MenuH tall opens for a button at BtnTop, BtnH tall: Gap
   under it when Below (the bar is docked at the top), Gap over it when
   not; on the other side when it does not fit there; and when it fits on
   neither, kept within WorkTop..WorkBottom. *)
function MiniMenuTop(BtnTop, BtnH, MenuH, Gap, WorkTop, WorkBottom: Single;
  Below: Boolean): Single;

type
  (* The thinking toggle's three states, the web UI's: Hidden shows no
     thinking, Shown a closed card per round (its first words), Expanded
     the cards open. A click goes to the next, round and round. *)
  TThinkMode = (tmHidden, tmShown, tmExpanded);

const
  (* What a Studio that never chose shows: the cards open, as the web UI
     starts. *)
  THINK_MODE_DEFAULT = tmExpanded;

(* The next state a click goes to: Hidden, Shown, Expanded, Hidden. *)
function ThinkModeNext(M: TThinkMode): TThinkMode;
(* The state's word in the ini ([chat] thinking): hidden, shown,
   expanded. *)
function ThinkModeName(M: TThinkMode): string;
(* The ini's word back; anything else, or nothing, is the default. *)
function ThinkModeFromName(const S: string): TThinkMode;
(* What the button says when pointed at, the web's words: the state, then
   what a click does -- "Thinking: expanded, click to hide" with a dash. *)
function ThinkModeHint(M: TThinkMode): string;
(* The button's words where its sign cannot show: Think off, Think, Think
   open. *)
function ThinkModeCaption(M: TThinkMode): string;
(* The style lookup of the state's sign: the web's three. *)
function ThinkModeLookup(M: TThinkMode): string;

implementation

uses
  {$IFDEF FPC}SysUtils{$ELSE}System.SysUtils{$ENDIF};

const
  { Glyphs, encoded for each compiler's string type -- the same split as
    PasClaw.Markdown.Render: FPC's string is bytes (UTF-8 here), Delphi's
    UTF-16, and no one literal is right for both. }
{$IFDEF FPC}
  G_BULLET  = #$E2#$80#$A2;   { U+2022 bullet }
  G_RULE    = #$E2#$94#$80;   { U+2500 light horizontal }
  G_DRULE   = #$E2#$95#$90;   { U+2550 double horizontal }
  G_BAR     = #$E2#$94#$82;   { U+2502 light vertical }
  G_BOX     = #$E2#$98#$90;   { U+2610 ballot box }
  G_BOXDONE = #$E2#$98#$91;   { U+2611 ballot box with check }
  G_ELLIPSIS = #$E2#$80#$A6;  { U+2026 }
{$ELSE}
  G_BULLET  = #$2022;
  G_RULE    = #$2500;
  G_DRULE   = #$2550;
  G_BAR     = #$2502;
  G_BOX     = #$2610;
  G_BOXDONE = #$2611;
  G_ELLIPSIS = #$2026;
{$ENDIF}
  RULE_WIDTH = 24;
  UNDERLINE_MAX = 60;

{ ---- the note list ---- }

function IsDigitChar(C: Char): Boolean; inline;
begin
  Result := (C >= '0') and (C <= '9');
end;

function NaturalCompareText(const A, B: string): Integer;
var
  i, j, si, sj, li, lj, k: Integer;
  ca, cb: Char;
begin
  i := 1;
  j := 1;
  while (i <= Length(A)) and (j <= Length(B)) do
  begin
    if IsDigitChar(A[i]) and IsDigitChar(B[j]) then
    begin
      { Digit runs: leading zeros skipped, then the longer run is the
        bigger number, then digit by digit. }
      while (i <= Length(A)) and (A[i] = '0') do Inc(i);
      while (j <= Length(B)) and (B[j] = '0') do Inc(j);
      si := i;
      sj := j;
      while (i <= Length(A)) and IsDigitChar(A[i]) do Inc(i);
      while (j <= Length(B)) and IsDigitChar(B[j]) do Inc(j);
      li := i - si;
      lj := j - sj;
      if li <> lj then
        Exit(li - lj);
      for k := 0 to li - 1 do
        if A[si + k] <> B[sj + k] then
          Exit(Ord(A[si + k]) - Ord(B[sj + k]));
      Continue;
    end;
    ca := A[i];
    cb := B[j];
    if (ca >= 'A') and (ca <= 'Z') then ca := Chr(Ord(ca) + 32);
    if (cb >= 'A') and (cb <= 'Z') then cb := Chr(Ord(cb) + 32);
    if ca <> cb then
      Exit(Ord(ca) - Ord(cb));
    Inc(i);
    Inc(j);
  end;
  Result := (Length(A) - i) - (Length(B) - j);
end;

function NoteBefore(const X, Y: TMemoryNote): Boolean;
begin
  if X.Mtime <> Y.Mtime then
    Exit(X.Mtime > Y.Mtime);
  Result := NaturalCompareText(X.Name, Y.Name) < 0;
end;

procedure SortNotesNewestFirst(var Notes: TMemoryNotes);
var
  i, j: Integer;
  T: TMemoryNote;
begin
  { Insertion sort: stable, and a memory directory is hundreds of notes,
    not millions. }
  for i := 1 to High(Notes) do
  begin
    T := Notes[i];
    j := i - 1;
    while (j >= 0) and NoteBefore(T, Notes[j]) do
    begin
      Notes[j + 1] := Notes[j];
      Dec(j);
    end;
    Notes[j + 1] := T;
  end;
end;

function NotesTotalSize(const Notes: TMemoryNotes): Int64;
var
  i: Integer;
begin
  Result := 0;
  for i := 0 to High(Notes) do
    if Notes[i].Size > 0 then
      Inc(Result, Notes[i].Size);
end;

function FindNote(const Notes: TMemoryNotes; const Name: string): Integer;
var
  i: Integer;
begin
  for i := 0 to High(Notes) do
    if SameText(Notes[i].Name, Name) then
      Exit(i);
  Result := -1;
end;

function CountNoun(N: Int64; const One, Many: string): string;
begin
  if N = 1 then
    Result := '1 ' + One
  else
    Result := IntToStr(N) + ' ' + Many;
end;

function NoteBaseName(const Path: string): string;
var
  i: Integer;
begin
  for i := Length(Path) downto 1 do
    if (Path[i] = '/') or (Path[i] = '\') then
      Exit(Copy(Path, i + 1, MaxInt));
  Result := Path;
end;

function MemoryFactMeta(const Kind, Scope, Id, EventDate,
  Expires: string): string;
var
  Acc: string;

  procedure Add(const Part: string);
  begin
    if Part = '' then
      Exit;
    if Acc <> '' then
      Acc := Acc + META_SEP;
    Acc := Acc + Part;
  end;

begin
  Acc := '';
  Add(Trim(Kind));
  Add(Trim(Scope));
  if Trim(Id) <> '' then
    Add('#' + Trim(Id));
  if Trim(EventDate) <> '' then
    Add('event ' + Trim(EventDate));
  if Trim(Expires) <> '' then
    Add('until ' + Trim(Expires));
  Result := Acc;
end;

function OneLineSnippet(const S: string; MaxLen: Integer): string;
var
  i: Integer;
  Space: Boolean;
begin
  Result := '';
  Space := False;
  for i := 1 to Length(S) do
    if (S[i] = ' ') or (S[i] = #9) or (S[i] = #10) or (S[i] = #13) then
      Space := Result <> ''
    else
    begin
      if Space then
        Result := Result + ' ';
      Space := False;
      Result := Result + S[i];
    end;
  if (MaxLen > 0) and (Length(Result) > MaxLen) then
    Result := TrimRight(Copy(Result, 1, MaxLen)) + G_ELLIPSIS;
end;

{ ---- the KB tab ---- }

function StripTrailingSlashes(const S: string): string;
begin
  Result := S;
  while (Result <> '') and ((Result[Length(Result)] = '/') or
    (Result[Length(Result)] = '\')) do
    SetLength(Result, Length(Result) - 1);
end;

function KbRelPath(const Path, Root: string): string;
var
  R: string;
begin
  R := StripTrailingSlashes(Root);
  if (R <> '') and (Length(Path) > Length(R) + 1) and
    (Copy(Path, 1, Length(R)) = R) and
    ((Path[Length(R) + 1] = '/') or (Path[Length(R) + 1] = '\')) then
    Result := Copy(Path, Length(R) + 2, MaxInt)
  else
    Result := NoteBaseName(Path);
end;

function KbDirOf(const Path: string): string;
var
  i: Integer;
begin
  for i := Length(Path) downto 2 do
    if (Path[i] = '/') or (Path[i] = '\') then
      Exit(Copy(Path, 1, i - 1));
  Result := '';
end;

function KbIsUploads(const Root: string): Boolean;
begin
  Result := NoteBaseName(StripTrailingSlashes(Root)) = 'kb-files';
end;

function KbRootLabel(const Root: string): string;
var
  Parent: string;
begin
  Result := Root;
  if not KbIsUploads(Root) then
    Exit;
  Parent := NoteBaseName(KbDirOf(StripTrailingSlashes(Root)));
  if Parent <> '' then
    Result := Parent + '/kb-files';
end;

procedure SortKbDocsByPath(var Docs: TKbDocs);
var
  i, j: Integer;
  T: TKbDoc;
begin
  for i := 1 to High(Docs) do
  begin
    T := Docs[i];
    j := i - 1;
    while (j >= 0) and (NaturalCompareText(T.Rel, Docs[j].Rel) < 0) do
    begin
      Docs[j + 1] := Docs[j];
      Dec(j);
    end;
    Docs[j + 1] := T;
  end;
end;

function FindKbDoc(const Docs: TKbDocs; const Path: string): Integer;
var
  i: Integer;
begin
  for i := 0 to High(Docs) do
    if Docs[i].Path = Path then
      Exit(i);
  Result := -1;
end;

function ScoreShare(Score, Best: Double): Integer;
begin
  if Best <= 0 then
    Exit(0);
  Result := Round(Abs(Score) / Best * 100);
  if Result > 100 then
    Result := 100;
  if Result < 0 then
    Result := 0;
end;

{ ---- the Files tab ---- }

function IsSepChar(C: Char): Boolean; inline;
begin
  Result := (C = '/') or (C = '\');
end;

function FsSep(const Path: string): Char;
begin
  if (Pos('/', Path) = 0) and (Pos('\', Path) > 0) then
    Result := '\'
  else
    Result := '/';
end;

function FsNorm(const Path: string): string;
begin
  Result := Path;
  while (Length(Result) > 1) and IsSepChar(Result[Length(Result)]) and
    not ((Length(Result) = 3) and (Result[2] = ':')) do
    SetLength(Result, Length(Result) - 1);
end;

function FsJoin(const Dir, Name: string): string;
begin
  if Dir = '' then
    Result := Name
  else if IsSepChar(Dir[Length(Dir)]) then
    Result := Dir + Name
  else
    Result := Dir + FsSep(Dir) + Name;
end;

function FsSegments(const Path: string): TFsCrumbs;
var
  Sep: Char;
  Parts: array of string;
  Acc, Part: string;
  i, Start: Integer;
  Segs: TFsCrumbs;

  procedure Add(const Caption, P: string);
  begin
    SetLength(Segs, Length(Segs) + 1);
    Segs[High(Segs)].Caption := Caption;
    Segs[High(Segs)].Path := P;
  end;

begin
  SetLength(Result, 0);
  SetLength(Segs, 0);
  if Path = '' then
    Exit;
  Sep := FsSep(Path);
  { Split on runs of either separator; a leading one leaves an empty first
    part, the root. }
  SetLength(Parts, 0);
  Start := 1;
  i := 1;
  while i <= Length(Path) + 1 do
  begin
    if (i > Length(Path)) or IsSepChar(Path[i]) then
    begin
      SetLength(Parts, Length(Parts) + 1);
      Parts[High(Parts)] := Copy(Path, Start, i - Start);
      while (i <= Length(Path)) and IsSepChar(Path[i]) do
        Inc(i);
      Start := i;
      if i > Length(Path) then
        Break;
    end
    else
      Inc(i);
  end;
  Acc := '';
  for i := 0 to High(Parts) do
  begin
    Part := Parts[i];
    if i = 0 then
    begin
      if Part = '' then
      begin
        Acc := Sep;
        Add(Sep, Acc);
      end
      else
      begin
        Acc := Part + Sep;
        Add(Part, Acc);
      end;
    end
    else if Part <> '' then
    begin
      if IsSepChar(Acc[Length(Acc)]) then
        Acc := Acc + Part
      else
        Acc := Acc + Sep + Part;
      Add(Part, Acc);
    end;
  end;
  Result := Segs;
end;

function FsParent(const Path: string): string;
var
  Segs: TFsCrumbs;
begin
  Segs := FsSegments(Path);
  if Length(Segs) > 1 then
    Result := Segs[High(Segs) - 1].Path
  else
    Result := '';
end;

function FsLastName(const Path: string): string;
var
  Segs: TFsCrumbs;
begin
  Segs := FsSegments(Path);
  if Length(Segs) > 1 then
    Result := Segs[High(Segs)].Caption
  else
    Result := '';
end;

function FsCrumbs(const Path, WorkspaceRoot, LaunchRoot: string): TFsCrumbs;
var
  Segs: TFsCrumbs;
  Roots: array[0..1] of string;
  Names: array[0..1] of string;
  i, j, Skip: Integer;
  C, R: string;
begin
  Segs := FsSegments(Path);
  Result := Segs;
  Roots[0] := WorkspaceRoot;  Names[0] := 'Workspace';
  Roots[1] := LaunchRoot;     Names[1] := 'Launch dir';
  C := FsNorm(Path);
  for i := 0 to 1 do
  begin
    if Roots[i] = '' then
      Continue;
    R := FsNorm(Roots[i]);
    if (C = R) or ((Length(C) > Length(R)) and (Copy(C, 1, Length(R)) = R) and
      (IsSepChar(C[Length(R) + 1]) or IsSepChar(R[Length(R)]))) then
    begin
      Skip := Length(FsSegments(Roots[i]));
      SetLength(Result, 1 + Length(Segs) - Skip);
      Result[0].Caption := Names[i];
      Result[0].Path := Roots[i];
      for j := Skip to High(Segs) do
        Result[1 + j - Skip] := Segs[j];
      Exit;
    end;
  end;
end;

function FitCrumbs(const Widths: array of Integer; Avail,
  EllipsisWidth: Integer): TIntArray;
var
  N, i, k, Total, Used: Integer;
begin
  SetLength(Result, 0);
  N := Length(Widths);
  if N = 0 then
    Exit;
  Total := 0;
  for i := 0 to N - 1 do
    Inc(Total, Widths[i]);
  if (Avail <= 0) or (Total <= Avail) or (N = 1) then
  begin
    SetLength(Result, N);
    for i := 0 to N - 1 do
      Result[i] := i;
    Exit;
  end;
  { The first, an ellipsis, the last -- then more of the tail while it fits. }
  Used := Widths[0] + EllipsisWidth + Widths[N - 1];
  if (N = 2) or (Used > Avail) then
  begin
    SetLength(Result, 2);
    Result[0] := -1;
    Result[1] := N - 1;
    Exit;
  end;
  k := N - 1;
  while (k - 1 >= 1) and (Used + Widths[k - 1] <= Avail) do
  begin
    Dec(k);
    Inc(Used, Widths[k]);
  end;
  SetLength(Result, 1);
  Result[0] := 0;
  if k > 1 then
  begin
    SetLength(Result, 2);
    Result[1] := -1;
  end;
  for i := k to N - 1 do
  begin
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := i;
  end;
end;

function FsEntryBefore(const X, Y: TFsEntry): Boolean;
begin
  if X.IsDir <> Y.IsDir then
    Exit(X.IsDir);
  Result := NaturalCompareText(X.Name, Y.Name) < 0;
end;

procedure SortFsEntries(var Entries: TFsEntries);
var
  i, j: Integer;
  T: TFsEntry;
begin
  for i := 1 to High(Entries) do
  begin
    T := Entries[i];
    j := i - 1;
    while (j >= 0) and FsEntryBefore(T, Entries[j]) do
    begin
      Entries[j + 1] := Entries[j];
      Dec(j);
    end;
    Entries[j + 1] := T;
  end;
end;

function FsCountText(Folders, Files: Integer): string;
begin
  Result := '';
  if Folders > 0 then
    Result := CountNoun(Folders, 'folder', 'folders');
  if Files > 0 then
  begin
    if Result <> '' then
      Result := Result + ', ';
    Result := Result + CountNoun(Files, 'file', 'files');
  end;
end;

function NumberLines(const Text: string): string;
var
  Body, Num, Line: string;
  i, Start, Count, Width, LineNo: Integer;
  Acc: string;
begin
  Result := '';
  if Text = '' then
    Exit;
  Body := StringReplace(Text, #13#10, #10, [rfReplaceAll]);
  Body := StringReplace(Body, #13, #10, [rfReplaceAll]);
  if Body[Length(Body)] = #10 then
    SetLength(Body, Length(Body) - 1);
  Count := 1;
  for i := 1 to Length(Body) do
    if Body[i] = #10 then
      Inc(Count);
  Width := Length(IntToStr(Count));
  Acc := '';
  LineNo := 0;
  Start := 1;
  for i := 1 to Length(Body) + 1 do
    if (i > Length(Body)) or (Body[i] = #10) then
    begin
      Inc(LineNo);
      Line := Copy(Body, Start, i - Start);
      Num := IntToStr(LineNo);
      while Length(Num) < Width do
        Num := ' ' + Num;
      if LineNo > 1 then
        Acc := Acc + sLineBreak;
      Acc := Acc + Num + '  ' + Line;
      Start := i + 1;
    end;
  Result := Acc;
end;

{ ---- the Skills tab ---- }

function SkillKindLabel(const Kind: string): string;
var
  K: string;
begin
  K := LowerCase(Trim(Kind));
  if (K = '') or (K = 'knowledge') then
    Result := 'Knowledge'
  else if K = 'prompt' then
    Result := 'Prompt'
  else if K = 'shell' then
    Result := 'Shell'
  else
    Result := Kind;
end;

function SkillKindTip(const Kind: string): string;
var
  K: string;
begin
  K := LowerCase(Trim(Kind));
  if (K = '') or (K = 'knowledge') then
    Result := 'Instructions the agent reads when the task comes up. Adds no tool.'
  else if K = 'prompt' then
    Result := 'A prompt the agent can run as a tool, and you as a slash command.'
  else if K = 'shell' then
    Result := 'A shell command the agent can call as a tool.'
  else
    Result := '';
end;

function SkillSourceLabel(const Source: string): string;
var
  K: string;
begin
  K := LowerCase(Trim(Source));
  if K = 'clawhub' then
    Result := 'ClawHub'
  else if (K = 'pasclawhub') or (K = 'hub') then
    Result := 'pasclaw.dev'
  else if K = 'github' then
    Result := 'GitHub'
  else if K = 'local' then
    Result := 'Local'
  else
    Result := Source;
end;

function SkillVersionLabel(const Version: string): string;
begin
  if Version = '' then
    Result := ''
  else if (Version[1] = 'v') or (Version[1] = 'V') then
    Result := Version
  else
    Result := 'v' + Version;
end;

function SkillIntegrityLabel(const Status: string): string;
var
  K: string;
begin
  K := LowerCase(Trim(Status));
  if K = '' then
    Result := ''
  else if K = 'ok' then
    Result := 'Unchanged since install'
  else if K = 'modified' then
    Result := 'Changed since install'
  else if K = 'incomplete' then
    Result := 'Files missing'
  else if K = 'extra files' then
    Result := 'Extra files'
  else if K = 'unreadable record' then
    Result := 'Install record damaged'
  else
    Result := Status;
end;

function SkillIntegrityTip(const Status: string): string;
var
  K: string;
begin
  K := LowerCase(Trim(Status));
  if K = 'ok' then
    Result := 'Every file matches the digest recorded when it was installed.'
  else if K = 'modified' then
    Result := 'A file''s contents changed after it was installed.'
  else if K = 'incomplete' then
    Result := 'A file recorded at install is gone.'
  else if K = 'extra files' then
    Result := 'A file was added after it was installed.'
  else if K = 'unreadable record' then
    Result := 'Its .provenance.json could not be read.'
  else
    Result := Status;
end;

function SkillIntegrityOk(const Status: string): Boolean;
var
  K: string;
begin
  K := LowerCase(Trim(Status));
  Result := (K = '') or (K = 'ok');
end;

function SkillActionLabel(const Action: string): string;
var
  K: string;
begin
  K := LowerCase(Trim(Action));
  if K = 'create' then
    Result := 'New skill'
  else if K = 'edit' then
    Result := 'Rewrite'
  else if K = 'patch' then
    Result := 'Edit'
  else if K = '' then
    Result := 'Change'
  else
    Result := Action;
end;

function JoinNonEmpty(const Parts: array of string; const Sep: string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(Parts) do
    if Parts[i] <> '' then
    begin
      if Result <> '' then
        Result := Result + Sep;
      Result := Result + Parts[i];
    end;
end;

function SkillMeta(const S: TSkillInfo): string;
var
  Src, Integ: string;
begin
  Src := '';
  if S.HasProvenance and (S.Source <> '') then
    Src := JoinNonEmpty([SkillSourceLabel(S.Source), SkillVersionLabel(S.Version)], ' ');
  Integ := '';
  if not SkillIntegrityOk(S.Integrity) then
    Integ := SkillIntegrityLabel(S.Integrity);
  Result := JoinNonEmpty([SkillKindLabel(S.Kind), Src, Integ], META_SEP);
end;

function SkillFacts(const S: TSkillInfo): string;
var
  Lines: array of string;

  procedure Add(const Line: string);
  begin
    SetLength(Lines, Length(Lines) + 1);
    Lines[High(Lines)] := Line;
  end;

var
  Tip, F: string;
  i: Integer;
begin
  SetLength(Lines, 0);
  Tip := SkillKindTip(S.Kind);
  if Tip <> '' then
    Add('Kind: ' + SkillKindLabel(S.Kind) + '. ' + Tip)
  else
    Add('Kind: ' + SkillKindLabel(S.Kind));
  if S.Path <> '' then
    Add('File: ' + S.Path);
  if S.HasProvenance then
  begin
    Add('Source: ' + JoinNonEmpty([SkillSourceLabel(S.Source), S.Slug,
      SkillVersionLabel(S.Version)], META_SEP));
    if S.InstalledAt <> '' then
      Add('Installed: ' + S.InstalledAt);
    if S.Sha256 <> '' then
      Add('Archive SHA-256: ' + S.Sha256);
    if S.Integrity <> '' then
      Add('Files: ' + SkillIntegrityTip(S.Integrity));
  end
  else
    Add('Source: Not recorded. ClawHub installs keep a record of where a ' +
      'skill came from; others do not.');
  F := '';
  for i := 0 to High(Lines) do
  begin
    if i > 0 then
      F := F + sLineBreak;
    F := F + Lines[i];
  end;
  Result := F;
end;

function SkillMatches(const S: TSkillInfo; const Query: string): Boolean;
var
  Q: string;
begin
  Q := LowerCase(Trim(Query));
  Result := (Q = '') or (Pos(Q, LowerCase(S.Name)) > 0) or
    (Pos(Q, LowerCase(S.Id)) > 0) or (Pos(Q, LowerCase(S.Description)) > 0);
end;

function CatalogTarget(const Source, Slug: string): string;
begin
  if SameText(Trim(Source), 'clawhub') then
    Result := 'clawhub:' + Slug
  else
    Result := 'hub:' + Slug;
end;

function SkillInstalled(const Skills: TSkillInfos; const Slug: string): Boolean;
var
  i: Integer;
begin
  Result := False;
  if Slug = '' then
    Exit;
  for i := 0 to High(Skills) do
    if SameText(Skills[i].Id, Slug) or
      (Skills[i].HasProvenance and SameText(Skills[i].Slug, Slug)) then
      Exit(True);
end;

{ ---- the Cron tab ---- }

function CronFields(const Spec: string): TTextArray;
{ The whitespace-separated fields. }
var
  i, Start: Integer;
  S: string;
begin
  SetLength(Result, 0);
  S := Trim(Spec);
  i := 1;
  while i <= Length(S) do
  begin
    while (i <= Length(S)) and ((S[i] = ' ') or (S[i] = #9)) do
      Inc(i);
    if i > Length(S) then
      Break;
    Start := i;
    while (i <= Length(S)) and (S[i] <> ' ') and (S[i] <> #9) do
      Inc(i);
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := Copy(S, Start, i - Start);
  end;
end;

function CronFieldCount(const Spec: string): Integer;
begin
  Result := Length(CronFields(Spec));
end;

{ A field that is one or two digits, lo..hi; its value in V. }
function CronNum(const F: string; Lo, Hi: Integer; out V: Integer): Boolean;
begin
  Result := False;
  V := 0;
  if (Length(F) < 1) or (Length(F) > 2) then
    Exit;
  if not IsDigitChar(F[1]) or ((Length(F) = 2) and not IsDigitChar(F[2])) then
    Exit;
  V := StrToInt(F);
  Result := (V >= Lo) and (V <= Hi);
end;

{ */N with N dividing Whole evenly, 1 <= N < Whole: N; else 0. }
function CronStep(const F: string; Whole: Integer): Integer;
var
  N: Integer;
begin
  Result := 0;
  if (Length(F) < 3) or (Copy(F, 1, 2) <> '*/') then
    Exit;
  if not CronNum(Copy(F, 3, MaxInt), 0, 99, N) then
    Exit;
  if (N >= 1) and (N < Whole) and (Whole mod N = 0) then
    Result := N;
end;

function Pad2(V: Integer): string;
begin
  Result := IntToStr(V);
  if Length(Result) < 2 then
    Result := '0' + Result;
end;

function CronReading(const Spec: string): string;
const
  DayNames: array[0..6] of string = ('Sunday', 'Monday', 'Tuesday',
    'Wednesday', 'Thursday', 'Friday', 'Saturday');
var
  F: TTextArray;
  Mi, Ho, Dom, Mon, Dow, At, Every: string;
  M, H, D, Ms, Hs, i, Count: Integer;
  Have: array[0..6] of Boolean;
  Days: array of Integer;
begin
  Result := '';
  F := CronFields(Spec);
  if Length(F) <> 5 then
    Exit;
  Mi := F[0];
  Ho := F[1];
  Dom := F[2];
  Mon := F[3];
  Dow := F[4];
  if Mon <> '*' then
    Exit;
  if Dom <> '*' then
  begin
    if (Dow = '*') and CronNum(Dom, 1, 31, D) and CronNum(Mi, 0, 59, M) and
      CronNum(Ho, 0, 23, H) then
      Result := 'Monthly on day ' + IntToStr(D) + ' at ' + Pad2(H) + ':' + Pad2(M);
    Exit;
  end;
  if Dow = '*' then
  begin
    if (Mi = '*') and (Ho = '*') then
      Exit('Every minute');
    Ms := CronStep(Mi, 60);
    if (Ms > 0) and (Ho = '*') then
    begin
      if Ms = 1 then
        Exit('Every minute');
      Exit('Every ' + IntToStr(Ms) + ' minutes');
    end;
    if CronNum(Mi, 0, 59, M) and (Ho = '*') then
    begin
      if M = 0 then
        Exit('Every hour, on the hour');
      Exit('Every hour at :' + Pad2(M));
    end;
    Hs := CronStep(Ho, 24);
    if CronNum(Mi, 0, 59, M) and (Hs > 0) then
    begin
      if Hs = 1 then
        Every := 'Every hour'
      else
        Every := 'Every ' + IntToStr(Hs) + ' hours';
      if M = 0 then
        Exit(Every + ', on the hour');
      Exit(Every + ' at :' + Pad2(M));
    end;
  end;
  if not CronNum(Mi, 0, 59, M) or not CronNum(Ho, 0, 23, H) then
    Exit;
  At := 'at ' + Pad2(H) + ':' + Pad2(M);
  if Dow = '*' then
    Exit('Every day ' + At);
  if Dow = '1-5' then
    Exit('Weekdays ' + At);
  { A list of single days, 0-7 (7 is Sunday again). }
  for i := 0 to 6 do
    Have[i] := False;
  i := 1;
  while i <= Length(Dow) do
  begin
    if not ((Dow[i] >= '0') and (Dow[i] <= '7')) then
      Exit;
    Have[(Ord(Dow[i]) - Ord('0')) mod 7] := True;
    Inc(i);
    if i <= Length(Dow) then
    begin
      if (Dow[i] <> ',') or (i = Length(Dow)) then
        Exit;
      Inc(i);
    end;
  end;
  SetLength(Days, 0);
  for i := 0 to 6 do
    if Have[i] then
    begin
      SetLength(Days, Length(Days) + 1);
      Days[High(Days)] := i;
    end;
  Count := Length(Days);
  if Count = 0 then
    Exit;
  if Count = 7 then
    Exit('Every day ' + At);
  if (Count = 2) and (Days[0] = 0) and (Days[1] = 6) then
    Exit('Weekends ' + At);
  if Count = 1 then
    Exit('Every ' + DayNames[Days[0]] + ' ' + At);
  Result := '';
  for i := 0 to Count - 2 do
  begin
    if i > 0 then
      Result := Result + ', ';
    Result := Result + Copy(DayNames[Days[i]], 1, 3);
  end;
  Result := Result + ' and ' + Copy(DayNames[Days[Count - 1]], 1, 3) + ' ' + At;
end;

function CronChannelLabel(const Kind: string): string;
var
  K: string;
begin
  K := LowerCase(Trim(Kind));
  if K = 'discord' then
    Result := 'Discord'
  else if K = 'slack' then
    Result := 'Slack'
  else if K = 'teams' then
    Result := 'Teams'
  else if K = 'webhook' then
    Result := 'a webhook'
  else if K = 'line' then
    Result := 'LINE'
  else if K = 'whatsapp' then
    Result := 'WhatsApp'
  else
    Result := Kind;
end;

function CronRunsText(const Skill, ChannelKind: string): string;
begin
  if SameText(Trim(Skill), '@maintain') then
    Result := 'Runs the nightly maintenance pass (@maintain)'
  else if Trim(Skill) = '' then
    Result := 'Runs skill (none)'
  else
    Result := 'Runs skill ' + Skill;
  if Trim(ChannelKind) <> '' then
    Result := Result + ', posts the result to ' + CronChannelLabel(ChannelKind);
end;

{ ---- the Checkpoints tab ---- }

function SlashPath(const P: string): string;
begin
  Result := StringReplace(P, '\', '/', [rfReplaceAll]);
end;

function CommonDir(const Paths: array of string): string;
var
  i, Cut: Integer;
  Dir, Pre: string;
  First: Boolean;
begin
  Pre := '';
  First := True;
  for i := 0 to High(Paths) do
  begin
    Dir := KbDirOf(SlashPath(Paths[i]));
    if First then
    begin
      Pre := Dir;
      First := False;
      Continue;
    end;
    { Shorten Pre to the folders it shares with Dir. }
    while (Pre <> '') and not ((Dir = Pre) or
      ((Length(Dir) > Length(Pre)) and (Copy(Dir, 1, Length(Pre)) = Pre) and
      (Dir[Length(Pre) + 1] = '/'))) do
    begin
      Cut := Length(Pre);
      while (Cut > 0) and (Pre[Cut] <> '/') do
        Dec(Cut);
      if Cut <= 0 then
        Pre := ''
      else
        Pre := Copy(Pre, 1, Cut - 1);
    end;
  end;
  if Length(Pre) > 1 then
    Result := Pre
  else
    Result := '';
end;

function RelUnder(const Path, Root: string): string;
var
  N: string;
begin
  N := SlashPath(Path);
  if (Root <> '') and (Length(N) > Length(Root) + 1) and
    (Copy(N, 1, Length(Root)) = Root) and (N[Length(Root) + 1] = '/') then
    Result := Copy(N, Length(Root) + 2, MaxInt)
  else
    Result := N;
end;

function CheckpointFileKind(const Backend: string; Created: Boolean): string;
begin
  if SameText(Backend, 'legacy') then
    Result := 'Edited'
  else if Created then
    Result := 'Added'
  else
    Result := 'Changed';
end;

function RestoredNote(const Done: string; const Paths: array of string;
  const Root: string): string;
var
  i, Shown: Integer;
begin
  Result := Done + '. ';
  if Length(Paths) = 0 then
    Exit(Result + 'No files needed restoring.');
  Result := Result + 'Restored ' + CountNoun(Length(Paths), 'file', 'files') + ': ';
  Shown := Length(Paths);
  if Shown > 6 then
    Shown := 6;
  for i := 0 to Shown - 1 do
  begin
    if i > 0 then
    begin
      if (i = Shown - 1) and (Shown = Length(Paths)) then
        Result := Result + ' and '
      else
        Result := Result + ', ';
    end;
    Result := Result + RelUnder(Paths[i], Root);
  end;
  if Length(Paths) > Shown then
    Result := Result + ' and ' + IntToStr(Length(Paths) - Shown) + ' more';
  Result := Result + '.';
end;

function ParseLocalStamp(const S: string; out D: TDateTime): Boolean;
var
  T: string;
  Y, Mo, Dd, H, Mi, Se: Integer;
  DatePart, TimePart: TDateTime;

  function Num(const Part: string; out V: Integer): Boolean;
  var
    k: Integer;
  begin
    Result := Part <> '';
    for k := 1 to Length(Part) do
      if not IsDigitChar(Part[k]) then
        Result := False;
    if Result then
      V := StrToInt(Part)
    else
      V := 0;
  end;

begin
  Result := False;
  D := 0;
  T := Trim(S);
  { yyyy-mm-dd, then T or a space, then hh:nn, then :ss if there }
  if (Length(T) < 16) or (T[5] <> '-') or (T[8] <> '-') or
    not ((T[11] = 'T') or (T[11] = ' ')) or (T[14] <> ':') then
    Exit;
  if not Num(Copy(T, 1, 4), Y) or not Num(Copy(T, 6, 2), Mo) or
    not Num(Copy(T, 9, 2), Dd) or not Num(Copy(T, 12, 2), H) or
    not Num(Copy(T, 15, 2), Mi) then
    Exit;
  Se := 0;
  if (Length(T) >= 19) and (T[17] = ':') and not Num(Copy(T, 18, 2), Se) then
    Exit;
  if not TryEncodeDate(Y, Mo, Dd, DatePart) or
    not TryEncodeTime(H, Mi, Se, 0, TimePart) then
    Exit;
  D := DatePart + TimePart;
  Result := True;
end;

function ShortAge(Seconds: Int64): string;
var
  M: Int64;
begin
  if Seconds < -60 then
    Exit('');
  M := Seconds div 60;
  if M < 1 then
    Result := 'just now'
  else if M < 60 then
    Result := IntToStr(M) + 'm ago'
  else if M < 60 * 24 then
    Result := IntToStr(M div 60) + 'h ago'
  else
    Result := IntToStr(M div (60 * 24)) + 'd ago';
end;

{ ---- the Stats tab ---- }

function SharePercentText(Part, Total: Int64): string;
var
  Pct: Double;
begin
  if (Total <= 0) or (Part <= 0) then
    Exit('0%');
  Pct := Part * 100.0 / Total;
  if Pct < 0.5 then
    Result := '<1%'
  else
    Result := IntToStr(Round(Pct)) + '%';
end;

function StatsResetNote(Skipped: Int64): string;
begin
  if Skipped <= 0 then
    Result := 'Totals reset.'
  else if Skipped = 1 then
    Result := 'Totals reset, except 1 session that is in use right now. ' +
      'Reset again once it is idle.'
  else
    Result := 'Totals reset, except ' + IntToStr(Skipped) + ' sessions ' +
      'that are in use right now. Reset again once they are idle.';
end;

{ ---- the Relay tab ---- }

function JoinAnd(const Names: array of string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(Names) do
  begin
    if i > 0 then
    begin
      if i = High(Names) then
        Result := Result + ' and '
      else
        Result := Result + ', ';
    end;
    Result := Result + Names[i];
  end;
end;

function RelayProviderText(const RelayNames: array of string;
  const DefaultName: string; out State: string): string;
var
  i, DefIdx: Integer;
  Others: array of string;
begin
  DefIdx := -1;
  for i := 0 to High(RelayNames) do
    if SameText(RelayNames[i], DefaultName) then
    begin
      DefIdx := i;
      Break;
    end;
  if DefIdx >= 0 then
  begin
    State := 'ok';
    Result := 'Relay provider ' + RelayNames[DefIdx] + ' is configured and is ' +
      'the default, so chats run on these workers.';
    SetLength(Others, 0);
    for i := 0 to High(RelayNames) do
      if i <> DefIdx then
      begin
        SetLength(Others, Length(Others) + 1);
        Others[High(Others)] := RelayNames[i];
      end;
    if Length(Others) > 0 then
      Result := Result + ' Also configured: ' + JoinAnd(Others) + '.';
  end
  else if Length(RelayNames) > 0 then
  begin
    State := 'info';
    if Length(RelayNames) = 1 then
      Result := 'Relay provider ' + RelayNames[0] + ' is configured, but it ' +
        'isn''t the default'
    else
      Result := 'Relay providers ' + JoinAnd(RelayNames) + ' are configured, ' +
        'but none is the default';
    if DefaultName <> '' then
      Result := Result + ' (' + DefaultName + ' is)';
    if Length(RelayNames) = 1 then
      Result := Result + ', so only chats that choose it run here.'
    else
      Result := Result + ', so only chats that choose one of them run here.';
  end
  else
  begin
    State := 'warn';
    Result := 'No relay provider is configured, so connected workers get no ' +
      'requests. Add a provider of kind relay in Settings.';
  end;
end;

function RelayModelsText(const Caps: array of string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(Caps) do
    if Trim(Caps[i]) <> '' then
    begin
      if Result <> '' then
        Result := Result + ', ';
      Result := Result + Trim(Caps[i]);
    end;
  if Result = '' then
    Result := 'Any model';
end;

function RelayAgeText(AgeMs: Int64): string;
var
  S, M, H: Int64;
begin
  if AgeMs < 0 then
    AgeMs := 0;
  S := (AgeMs + 500) div 1000;
  if S < 5 then
    Exit('just now');
  if S < 60 then
    Exit(IntToStr(S) + 's ago');
  M := S div 60;
  if M < 60 then
    Exit(IntToStr(M) + 'm ago');
  H := M div 60;
  if H < 24 then
    Result := IntToStr(H) + 'h ago'
  else
    Result := IntToStr(H div 24) + 'd ago';
end;

function RelayWorkersSummary(Online, Stale: Integer): string;
begin
  if Online = 0 then
    Result := 'No workers online'
  else if Online = 1 then
    Result := '1 worker online'
  else
    Result := IntToStr(Online) + ' workers online';
  if Stale > 0 then
    Result := Result + META_SEP + IntToStr(Stale) + ' stale';
end;

{ ---- the Logs tab ---- }

function HexVal(C: Char): Integer;
begin
  if (C >= '0') and (C <= '9') then
    Result := Ord(C) - Ord('0')
  else if (C >= 'a') and (C <= 'f') then
    Result := Ord(C) - Ord('a') + 10
  else if (C >= 'A') and (C <= 'F') then
    Result := Ord(C) - Ord('A') + 10
  else
    Result := -1;
end;

function CodePointText(Cp: Integer): string;
begin
  {$IFDEF FPC}
  { FPC's string is bytes here: the code point as UTF-8. }
  if Cp < $80 then
    Result := Chr(Cp)
  else if Cp < $800 then
    Result := Chr($C0 or (Cp shr 6)) + Chr($80 or (Cp and $3F))
  else
    Result := Chr($E0 or (Cp shr 12)) + Chr($80 or ((Cp shr 6) and $3F)) +
      Chr($80 or (Cp and $3F));
  {$ELSE}
  { Delphi's string is UTF-16: one code unit (a surrogate pair arrives as
    two \u escapes and is two code units). }
  Result := Char(Cp);
  {$ENDIF}
end;

function JsonUnescapeText(const S: string): string;
var
  i, k, Cp, H: Integer;
begin
  Result := '';
  i := 1;
  while i <= Length(S) do
  begin
    if (S[i] = '\') and (i < Length(S)) then
    begin
      case S[i + 1] of
        '"': Result := Result + '"';
        '\': Result := Result + '\';
        '/': Result := Result + '/';
        'b': Result := Result + #8;
        'f': Result := Result + #12;
        'n': Result := Result + #10;
        'r': Result := Result + #13;
        't': Result := Result + #9;
        'u':
          begin
            Cp := 0;
            if i + 5 <= Length(S) then
              for k := i + 2 to i + 5 do
              begin
                H := HexVal(S[k]);
                if H < 0 then
                begin
                  Cp := -1;
                  Break;
                end;
                Cp := Cp * 16 + H;
              end
            else
              Cp := -1;
            if Cp >= 0 then
            begin
              Result := Result + CodePointText(Cp);
              Inc(i, 6);
              Continue;
            end;
            Result := Result + '\u';
          end;
      else
        Result := Result + S[i + 1];
      end;
      Inc(i, 2);
      Continue;
    end;
    Result := Result + S[i];
    Inc(i);
  end;
end;

function SseTakeData(var Buffer: string; const Chunk: string): TTextArray;
var
  All, Line: string;
  i, Start: Integer;
begin
  SetLength(Result, 0);
  All := Buffer + Chunk;
  Start := 1;
  for i := 1 to Length(All) do
    if All[i] = #10 then
    begin
      Line := Copy(All, Start, i - Start);
      if (Line <> '') and (Line[Length(Line)] = #13) then
        SetLength(Line, Length(Line) - 1);
      if Copy(Line, 1, 5) = 'data:' then
      begin
        Line := Copy(Line, 6, MaxInt);
        if (Line <> '') and (Line[1] = ' ') then
          Line := Copy(Line, 2, MaxInt);
        SetLength(Result, Length(Result) + 1);
        Result[High(Result)] := JsonUnescapeText(Line);
      end;
      Start := i + 1;
    end;
  Buffer := Copy(All, Start, MaxInt);
end;

procedure ParseLogLine(const Raw: string; out Level, Msg: string);
var
  i: Integer;
begin
  Level := '';
  Msg := Raw;
  if (Raw = '') or (Raw[1] <> '[') then
    Exit;
  i := 2;
  while (i <= Length(Raw)) and (((Raw[i] >= 'a') and (Raw[i] <= 'z')) or
    ((Raw[i] >= 'A') and (Raw[i] <= 'Z'))) do
    Inc(i);
  if (i = 2) or (i > Length(Raw)) or (Raw[i] <> ']') then
    Exit;
  Level := LowerCase(Copy(Raw, 2, i - 2));
  Msg := Copy(Raw, i + 1, MaxInt);
  if (Msg <> '') and (Msg[1] = ' ') then
    Msg := Copy(Msg, 2, MaxInt);
end;

function LogLineMatches(const Level, Msg, Needle: string; ShowError, ShowWarn,
  ShowInfo, ShowDebug: Boolean): Boolean;
var
  N: string;
begin
  if Level = 'error' then
    Result := ShowError
  else if Level = 'warn' then
    Result := ShowWarn
  else if Level = 'info' then
    Result := ShowInfo
  else if Level = 'debug' then
    Result := ShowDebug
  else
    Result := True;
  N := LowerCase(Trim(Needle));
  if Result and (N <> '') then
    Result := Pos(N, LowerCase(Level + ' ' + Msg)) > 0;
end;

function ReplayNewFrom(const Tail, Replay: TTextArray): Integer;
var
  p, k, Best, Run: Integer;
begin
  if Length(Tail) = 0 then
    Exit(0);
  { The last place in Replay where Tail's last line appears, preferring
    the one that agrees with the most of Tail's lines before it. }
  Result := -1;
  Best := 0;
  for p := High(Replay) downto 0 do
    if Replay[p] = Tail[High(Tail)] then
    begin
      Run := 0;
      k := 0;
      while (p - k >= 0) and (High(Tail) - k >= 0) and
        (Replay[p - k] = Tail[High(Tail) - k]) do
      begin
        Inc(Run);
        Inc(k);
      end;
      if Run > Best then
      begin
        Best := Run;
        Result := p + 1;
        if (Run = Length(Tail)) or (p - k < 0) then
          Break;   { all of Tail, or all of Replay before it: certain }
      end;
    end;
end;

function FormatLogLine(const Level, Msg, TimeText: string): string;
var
  T, L: string;
begin
  T := TimeText;
  if T = '' then
    T := '        ';
  if Level = '' then
    L := 'LOG'
  else
    L := UpperCase(Level);
  while Length(L) < 5 do
    L := L + ' ';
  Result := T + '  ' + L + '  ' + Msg;
end;

function LogCountText(Shown, Total: Integer): string;
begin
  if Total = 0 then
    Result := ''
  else if Shown = Total then
    Result := CountNoun(Total, 'line', 'lines')
  else
    Result := IntToStr(Shown) + ' of ' + CountNoun(Total, 'line', 'lines') + ' shown';
end;

{ ---- the MCP tab ---- }

function McpIsUrl(const Cmd: string): Boolean;
var
  L: string;
begin
  L := LowerCase(Trim(Cmd));
  Result := (Copy(L, 1, 7) = 'http://') or (Copy(L, 1, 8) = 'https://');
end;

function McpStateOf(const S: TMcpServer): string;
begin
  if not S.Enabled then
    Result := 'disabled'
  else if (S.State = 'ready') or (S.State = 'connecting') or (S.State = 'failed') then
    Result := S.State
  else
    Result := 'idle';
end;

function McpStateLabel(const State: string): string;
begin
  if State = 'ready' then
    Result := 'Ready'
  else if State = 'connecting' then
    Result := 'Connecting'
  else if State = 'failed' then
    Result := 'Failed'
  else if State = 'disabled' then
    Result := 'Disabled'
  else
    Result := 'Not connected';
end;

function McpCommandText(const Cmd, Args: string): string;
begin
  if (Trim(Args) = '') or McpIsUrl(Cmd) then
    Result := Trim(Cmd)
  else
    Result := Trim(Cmd) + ' ' + Trim(Args);
end;

function McpToolServer(const ToolName: string; const Servers: TMcpServers): string;
var
  i: Integer;
  N: string;
begin
  Result := '';
  for i := 0 to High(Servers) do
  begin
    N := Servers[i].Name;
    if (N <> '') and (Length(N) > Length(Result)) and
      (Length(ToolName) > Length(N) + 2) and
      (Copy(ToolName, 1, Length(N) + 2) = N + '__') then
      Result := N;
  end;
end;

function McpToolShort(const ToolName, Server: string): string;
begin
  if (Server <> '') and (Length(ToolName) > Length(Server) + 2) and
    (Copy(ToolName, 1, Length(Server) + 2) = Server + '__') then
    Result := Copy(ToolName, Length(Server) + 3, MaxInt)
  else
    Result := ToolName;
end;

function McpToolDesc(const Desc, Server: string): string;
var
  Tag: string;
begin
  Tag := '[mcp:' + Server + '] ';
  if (Server <> '') and (Copy(Desc, 1, Length(Tag)) = Tag) then
    Result := Copy(Desc, Length(Tag) + 1, MaxInt)
  else
    Result := Desc;
end;

function McpServerLine(const S: TMcpServer; ToolCount: Integer;
  ToolsKnown: Boolean): string;
var
  St: string;
begin
  St := McpStateOf(S);
  if (St = 'failed') and S.NeedsAuth then
  begin
    if S.SignIn = 'pending' then
      Result := 'Waiting for the sign-in to finish'
    else
      Result := 'Needs a sign-in: open it and use Sign in';
    Exit;
  end;
  if St = 'failed' then
  begin
    if Trim(S.Error) <> '' then
      Result := 'Couldn''t connect: ' + OneLineSnippet(S.Error, 200)
    else
      Result := 'Couldn''t connect';
    Exit;
  end;
  if S.Removed then
    Result := 'Removed from config.json'
  else
  begin
    if McpIsUrl(S.Cmd) then
      Result := 'HTTP'
    else
      Result := 'stdio';
    if Trim(S.Cmd) <> '' then
      Result := Result + META_SEP + McpCommandText(S.Cmd, S.Args);
  end;
  if ToolsKnown and ((ToolCount > 0) or (St = 'ready')) then
    Result := Result + META_SEP + CountNoun(ToolCount, 'tool', 'tools');
end;

function McpServerFacts(const S: TMcpServer): string;
begin
  Result := '';
  if S.ProtocolVersion <> '' then
  begin
    Result := 'Protocol ' + S.ProtocolVersion;
    if S.Negotiation <> '' then
      Result := Result + ' via ' + S.Negotiation;
  end;
  if Trim(S.ServerName + S.ServerVersion) <> '' then
  begin
    if Result <> '' then
      Result := Result + META_SEP;
    Result := Result + 'Server ' + Trim(Trim(S.ServerName) + ' ' + Trim(S.ServerVersion));
  end;
end;

function McpServerNote(const S: TMcpServer; LiveApply: Boolean): string;
var
  A, B, St: string;
  Restart: Boolean;
begin
  St := McpStateOf(S);
  Restart := S.Apply = 'restart';
  A := '';
  if S.Removed and (S.Apply = 'pending') then
    A := 'Removed from config.json. It stops when no chat is running.'
  else if S.Removed then
    A := 'Removed from config.json. It keeps running until the gateway restarts.'
  else if S.Apply = 'pending' then
    A := 'Saved in config.json; applied when no chat is running (Refresh ' +
      'applies an edit made by hand).'
  else if Restart and (S.State <> '') and not S.Enabled then
    A := 'Turned off in config.json. It keeps running until the gateway restarts.'
  else if Restart and (S.State <> '') then
    A := 'Changed in config.json. It runs as it was started until the gateway restarts.';
  B := '';
  if (St = 'failed') and S.NeedsAuth then
  begin
    if S.SignIn = 'pending' then
      B := 'Waiting for you to finish signing in, in the browser.'
    else
      B := 'It signs in with OAuth: use Sign in below. You sign in on its ' +
        'own site, and PasClaw keeps the token and connects.';
  end
  else if St = 'failed' then
  begin
    B := 'Couldn''t connect.';
    if Trim(S.Error) <> '' then
      B := B + ' ' + Trim(S.Error);
  end
  else if St = 'connecting' then
    B := 'Starting up. Studio checks again every few seconds.'
  else if (St = 'disabled') and (S.State = '') then
    B := 'Turned off, so the gateway doesn''t start it.'
  else if St = 'idle' then
  begin
    if LiveApply then
      B := 'This gateway hasn''t connected to it: it was added to config.json ' +
        'without going through the gateway. Restart the gateway to connect it.'
    else
      B := 'This gateway hasn''t connected to it. It runs without MCP ' +
        '(--no-mcp), or the server was added since it started: restart the ' +
        'gateway to connect it.';
  end;
  if (A <> '') and (B <> '') then
    Result := A + ' ' + B
  else
    Result := A + B;
end;

function McpSummary(const Servers: TMcpServers; ToolCount: Integer;
  ToolsKnown: Boolean): string;
var
  i, Ready, Connecting, Failed, Restart, SignIn, Pending: Integer;
  St: string;
begin
  if Length(Servers) = 0 then
    Exit('No MCP servers configured');
  Ready := 0;
  Connecting := 0;
  Failed := 0;
  Restart := 0;
  SignIn := 0;
  Pending := 0;
  for i := 0 to High(Servers) do
  begin
    St := McpStateOf(Servers[i]);
    if St = 'ready' then
      Inc(Ready)
    else if St = 'connecting' then
      Inc(Connecting)
    else if (St = 'failed') and Servers[i].NeedsAuth then
      Inc(SignIn)   { a step to take, not a failure to count }
    else if St = 'failed' then
      Inc(Failed);
    if Servers[i].Apply = 'restart' then
      Inc(Restart)
    else if Servers[i].Apply = 'pending' then
      Inc(Pending);
  end;
  Result := CountNoun(Length(Servers), 'server', 'servers');
  if Ready > 0 then
    Result := Result + META_SEP + IntToStr(Ready) + ' ready';
  if Connecting > 0 then
    Result := Result + META_SEP + IntToStr(Connecting) + ' connecting';
  if Failed > 0 then
    Result := Result + META_SEP + IntToStr(Failed) + ' failed';
  if SignIn > 0 then
    Result := Result + META_SEP + IntToStr(SignIn) + ' to sign in to';
  if ToolsKnown then
    Result := Result + META_SEP + CountNoun(ToolCount, 'tool', 'tools');
  if Restart > 0 then
    Result := Result + META_SEP + IntToStr(Restart) + ' waiting for a restart';
  if Pending > 0 then
    Result := Result + META_SEP + IntToStr(Pending) + ' not applied yet';
end;

function McpAnyConnecting(const Servers: TMcpServers): Boolean;
var
  i: Integer;
begin
  Result := False;
  for i := 0 to High(Servers) do
    if Servers[i].Enabled and ((Servers[i].State = 'connecting') or
      (Servers[i].SignIn = 'pending')) then
      Exit(True);
end;

function McpRestartNames(const Servers: TMcpServers): string;
var
  i: Integer;
  Names: array of string;
begin
  SetLength(Names, 0);
  for i := 0 to High(Servers) do
    if Servers[i].Apply = 'restart' then
    begin
      SetLength(Names, Length(Names) + 1);
      Names[High(Names)] := Servers[i].Name;
    end;
  Result := JoinAnd(Names);
end;

(* The variables of an env: CR, LF and ";" all separate; trimmed, blanks
   out. *)
function McpEnvParts(const Text: string): TTextArray;
var
  All, Part: string;
  i, Start: Integer;
begin
  SetLength(Result, 0);
  All := StringReplace(StringReplace(Text, #13, #10, [rfReplaceAll]), ';', #10,
    [rfReplaceAll]) + #10;
  Start := 1;
  for i := 1 to Length(All) do
    if All[i] = #10 then
    begin
      Part := Trim(Copy(All, Start, i - Start));
      if Part <> '' then
      begin
        SetLength(Result, Length(Result) + 1);
        Result[High(Result)] := Part;
      end;
      Start := i + 1;
    end;
end;

function McpEnvToLines(const Env: string): string;
var
  i: Integer;
  Parts: TTextArray;
begin
  Parts := McpEnvParts(Env);
  Result := '';
  for i := 0 to High(Parts) do
  begin
    if i > 0 then
      Result := Result + #10;
    Result := Result + Parts[i];
  end;
end;

function McpEnvFromLines(const Text: string): string;
var
  i: Integer;
  Parts: TTextArray;
begin
  Parts := McpEnvParts(Text);
  Result := '';
  for i := 0 to High(Parts) do
  begin
    if i > 0 then
      Result := Result + ';';
    Result := Result + Parts[i];
  end;
end;

function McpEnvKeyOk(const K: string): Boolean;
var
  i: Integer;
begin
  Result := K <> '';
  for i := 1 to Length(K) do
    if not (((K[i] >= 'A') and (K[i] <= 'Z')) or ((K[i] >= 'a') and (K[i] <= 'z')) or
      (K[i] = '_') or ((i > 1) and IsDigitChar(K[i]))) then
      Exit(False);
end;

function McpEnvProblem(const Text, SavedEnv: string): string;
var
  i, j, p: Integer;
  Keys, Parts, Saved: TTextArray;
  K, V: string;
  Known: Boolean;
begin
  Result := '';
  Parts := McpEnvParts(Text);
  Saved := McpEnvParts(SavedEnv);
  SetLength(Keys, 0);
  for i := 0 to High(Parts) do
  begin
    if Parts[i] = SECRET_MASK then
      Continue;   { the whole env saved and masked as one: kept as it is }
    p := Pos('=', Parts[i]);
    if p < 1 then
      Exit('Write each variable as NAME=value: "' + Parts[i] + '" has no "=".');
    K := Trim(Copy(Parts[i], 1, p - 1));
    V := Copy(Parts[i], p + 1, MaxInt);
    if not McpEnvKeyOk(K) then
      Exit('"' + K + '" isn''t a variable name: letters, digits and _, not ' +
        'starting with a digit.');
    for j := 0 to High(Keys) do
      if Keys[j] = K then
        Exit('"' + K + '" is set twice.');
    SetLength(Keys, Length(Keys) + 1);
    Keys[High(Keys)] := K;
    if V = SECRET_MASK then
    begin
      Known := False;
      for j := 0 to High(Saved) do
        if Copy(Saved[j], 1, Length(K) + 1) = K + '=' then
          Known := True;
      if not Known then
        Exit('Enter the value of "' + K + '" again: a renamed variable doesn''t ' +
          'keep its saved value.');
    end;
  end;
end;

function McpNameProblem(const Name: string; const Others: array of string): string;
var
  i: Integer;
  N: string;
  C: Char;
begin
  Result := '';
  N := Trim(Name);
  if N = '' then
    Exit('Give the server a name.');
  for i := 1 to Length(N) do
  begin
    C := N[i];
    if not (((C >= 'A') and (C <= 'Z')) or ((C >= 'a') and (C <= 'z')) or
      IsDigitChar(C) or ((i > 1) and ((C = '_') or (C = '-')))) then
      Exit('Use letters, digits, - and _ only, starting with a letter or digit. ' +
        'The name begins each of its tools'' names.');
  end;
  if Length(N) > 48 then
    Exit('Use 48 characters or fewer.');
  for i := 0 to High(Others) do
    if SameText(Trim(Others[i]), N) then
      Exit('Another server is already called "' + N + '".');
end;

function McpCmdProblem(const Cmd: string): string;
var
  C, Rest: string;
  p: Integer;
begin
  Result := '';
  C := Trim(Cmd);
  if C = '' then
    Exit('Enter the command that starts the server, or its URL.');
  if not McpIsUrl(C) then
    Exit;
  p := Pos('://', C);
  Rest := Copy(C, p + 3, MaxInt);
  if (Rest = '') or (Rest[1] = '/') or (Pos(' ', C) > 0) then
    Result := 'Enter a full URL, such as https://example.com/mcp.';
end;

function McpHasMask(const S: string): Boolean;
begin
  Result := Pos(SECRET_MASK, S) > 0;
end;

function McpApplyText(const Name: string; const Connected,
  Restart: array of string): string;
begin
  Result := '';
  if Length(Connected) > 0 then
    Result := ' Connecting ' + JoinAnd(Connected) + ' now.';
  if Length(Restart) > 0 then
  begin
    if (Length(Restart) = 1) and (Restart[0] = Name) then
      Result := Result + ' Restart the gateway to apply it.'
    else
      Result := Result + ' Restart the gateway to apply ' + JoinAnd(Restart) + '.';
  end;
end;

function McpCatalogEnv(const Transport, EnvVar, AuthFormat: string): string;
begin
  Result := '';
  if not McpEnvKeyOk(EnvVar) then
    Exit;
  if Transport = 'http' then
  begin
    if AuthFormat <> '' then
      Result := 'Authorization=' + StringReplace(AuthFormat, '%s',
        '${' + EnvVar + '}', []);
  end
  else
    Result := EnvVar + '=${' + EnvVar + '}';
end;

function McpCatalogNote(RequiresOAuth: Boolean; const Name,
  EnvVar: string): string;
begin
  if RequiresOAuth then
    Result := 'Signs in with OAuth: once it is added, open it and use Sign in.'
  else if EnvVar <> '' then
    Result := 'Reads its token from $' + EnvVar + ' on the gateway.'
  else
    Result := '';
end;

function McpDirectoryHeadText(const Source: string; Count: Integer;
  const Error: string; FetchedAt, NowUnix: Int64): string;
var
  Age, Why: string;
begin
  Why := Trim(Error);
  if SameText(Source, 'built-in') then
  begin
    Result := 'Built in (' + IntToStr(Count) + ')';
    if Why <> '' then
      Result := Result + '; the directory is offline: ' + OneLineSnippet(Why, 80)
    else
      Result := Result + '; the directory is offline';
    Exit;
  end;
  if Count = 0 then
    Exit('The directory lists no servers');
  Result := 'From the PasClaw directory (' + IntToStr(Count);
  if SameText(Source, 'cache') then
  begin
    Age := '';
    if FetchedAt > 0 then
      Age := ShortAge(NowUnix - FetchedAt);
    if Age <> '' then
      Result := Result + ', saved ' + Age
    else
      Result := Result + ', saved';
    if Why <> '' then
      Result := Result + '; offline: ' + OneLineSnippet(Why, 60)
    else
      Result := Result + '; offline';
  end;
  Result := Result + ')';
end;

function McpDirectoryRowText(const Row: TMcpDirRow): string;
var
  Name: string;
begin
  Name := Trim(Row.Name);
  if Name = '' then
    Name := Row.Slug;
  Result := Name;
  if Trim(Row.Summary) <> '' then
    Result := Result + META_SEP + OneLineSnippet(Row.Summary, 90);
  if (Row.Transport <> '') and not SameText(Row.Transport, 'http') then
    Result := Result + META_SEP + LowerCase(Row.Transport);
end;

function McpDirectoryFailText(const Name: string; Status: Integer;
  const Error: string): string;
begin
  case Status of
    404:
      Result := Name + ' is no longer in the directory';
    422:
      if Trim(Error) <> '' then
        Result := 'PasClaw can''t connect to ' + Name + ' yet: ' + Trim(Error)
      else
        Result := 'PasClaw can''t connect to ' + Name + ' yet';
  else
    if Trim(Error) <> '' then
      Result := 'Couldn''t read ' + Name + ' from the directory: ' + Trim(Error)
    else if Status > 0 then
      Result := 'Couldn''t read ' + Name + ' from the directory (HTTP ' +
        IntToStr(Status) + ')'
    else
      Result := 'Couldn''t read ' + Name + ' from the directory';
  end;
end;

function McpDirectoryFormNote(const DisplayName, Docs: string): string;
begin
  Result := 'Prefilled from the PasClaw directory: ' + DisplayName + '.';
  if Trim(Docs) <> '' then
    Result := Result + ' Docs: ' + Trim(Docs) + '.';
end;

function McpRefreshToolsText(const Name: string; Status: Integer;
  const Error: string): string;
begin
  if (Status >= 200) and (Status < 300) then
    Result := 'Refreshing ' + Name + '''s tools: it connects again and lists them afresh'
  else if Trim(Error) <> '' then
    Result := 'Couldn''t refresh ' + Name + '''s tools: ' + Trim(Error)
  else if Status > 0 then
    Result := 'Couldn''t refresh ' + Name + '''s tools (HTTP ' + IntToStr(Status) + ')'
  else
    Result := 'Couldn''t refresh ' + Name + '''s tools';
end;

{ ---- the Vault tab ---- }

function VaultIsWeb(const U: string): Boolean;
var
  i: Integer;
  L: string;
begin
  L := LowerCase(U);
  if Copy(L, 1, 8) = 'https://' then
    Result := Length(L) > 8
  else if Copy(L, 1, 7) = 'http://' then
    Result := Length(L) > 7
  else
    Exit(False);
  for i := 1 to Length(U) do
    if U[i] <= ' ' then
      Exit(False);
end;

function VaultShortUrl(const U: string): string;
var
  i: Integer;
begin
  if not VaultIsWeb(U) then
    Exit(U);
  Result := Copy(U, Pos('://', U) + 3, MaxInt);
  for i := 1 to Length(Result) do
    if (Result[i] = '?') or (Result[i] = '#') then
    begin
      SetLength(Result, i - 1);
      Break;
    end;
  if LowerCase(Copy(Result, Length(Result) - 3, 4)) = '.git' then
    SetLength(Result, Length(Result) - 4);
  while (Result <> '') and (Result[Length(Result)] = '/') do
    SetLength(Result, Length(Result) - 1);
end;

function VaultVersionLabel(const V: string): string;
begin
  if V = '' then
    Result := ''
  else if ((V[1] = 'v') or (V[1] = 'V')) and (Length(V) > 1) and IsDigitChar(V[2]) then
    Result := V
  else
    Result := 'v' + V;
end;

function VaultResultTitle(const DisplayName, Slug, Category,
  Version: string): string;
begin
  Result := Trim(DisplayName);
  if Result = '' then
    Result := Slug;
  if Trim(Category) <> '' then
    Result := Result + META_SEP + Trim(Category);
  if Trim(Version) <> '' then
    Result := Result + META_SEP + VaultVersionLabel(Trim(Version));
end;

function VaultResultLine(const Summary, RepoUrl: string): string;
begin
  if Trim(Summary) <> '' then
    Result := OneLineSnippet(Summary, 240)
  else
    Result := VaultShortUrl(Trim(RepoUrl));
end;

function VaultCountText(N: Integer; const Query: string): string;
begin
  if N = 0 then
    Result := 'No entries match "' + Query + '"'
  else if N = 1 then
    Result := '1 entry for "' + Query + '"'
  else
    Result := IntToStr(N) + ' entries for "' + Query + '"';
end;

function VaultEntryName(const E: TVaultEntry): string;
begin
  Result := Trim(E.DisplayName);
  if Result = '' then
    Result := E.Slug;
end;

function VaultEntryMeta(const E: TVaultEntry): string;
begin
  Result := Trim(E.Category);
  if Trim(E.LatestVersion) <> '' then
  begin
    if Result <> '' then
      Result := Result + META_SEP;
    Result := Result + VaultVersionLabel(Trim(E.LatestVersion));
  end;
  if E.Blocked or E.Suspicious then
  begin
    if Result <> '' then
      Result := Result + META_SEP;
    if E.Blocked then
      Result := Result + 'Blocked'
    else
      Result := Result + 'Flagged';
  end;
end;

function VaultEntryNote(const E: TVaultEntry): string;
begin
  if E.Blocked then
    Result := 'pasclaw.dev has blocked this entry, so Build With is off. Do not ' +
      'install it.'
  else if E.Suspicious then
    Result := 'pasclaw.dev has flagged this entry for review. Read the repository ' +
      'before you use it.'
  else
    Result := '';
end;

function GroupThousands(N: Int64): string;
var
  Digits: string;
  i, k: Integer;
begin
  Digits := IntToStr(Abs(N));
  Result := '';
  k := 0;
  for i := Length(Digits) downto 1 do
  begin
    if (k > 0) and (k mod 3 = 0) then
      Result := ',' + Result;
    Result := Digits[i] + Result;
    Inc(k);
  end;
  if N < 0 then
    Result := '-' + Result;
end;

function VaultEntryText(const E: TVaultEntry): string;
var
  Facts, Md: string;

  procedure Fact(const Name, Value: string);
  var
    Pad: string;
  begin
    if Trim(Value) = '' then
      Exit;
    Pad := Name;
    while Length(Pad) < 17 do
      Pad := Pad + ' ';
    Facts := Facts + Pad + Trim(Value) + #10;
  end;

begin
  Result := '';
  if Trim(E.Summary) <> '' then
    Result := Trim(E.Summary) + #10#10;
  Facts := '';
  Fact('Repository', E.RepoUrl);
  if Trim(E.HomepageUrl) <> Trim(E.RepoUrl) then
    Fact('Homepage', E.HomepageUrl);
  Fact('License', E.License);
  Fact('Delphi versions', E.DelphiVersions);
  Fact('Package manager', E.PackageManager);
  Fact('Tags', E.Tags);
  if E.ViewCount > 0 then
    Fact('Views', GroupThousands(E.ViewCount));
  Fact('Slug', E.Slug);
  if Facts <> '' then
    Result := Result + Facts + #10;
  Md := '';
  if Trim(E.InstallSnippet) <> '' then
    Md := '## Install'#10'```'#10 + E.InstallSnippet + #10'```'#10#10;
  if Trim(E.DescriptionMarkdown) <> '' then
    Md := Md + '## About'#10 + E.DescriptionMarkdown;
  if Md <> '' then
    Result := Result + MarkdownReadingText(Md);
  Result := TrimRight(Result);
end;

function VaultBuildContext(const E: TVaultEntry): string;
var
  Body: string;
begin
  Result := '# ' + VaultEntryName(E);
  if E.RepoUrl <> '' then
    Result := Result + #10'Repo: ' + E.RepoUrl;
  if E.InstallSnippet <> '' then
    Result := Result + #10#10'Install:'#10'```'#10 + E.InstallSnippet + #10'```';
  Body := E.DescriptionMarkdown;
  if Body = '' then
    Body := E.Summary;
  Result := Result + #10#10 + Body;
end;

function VaultBuildPrompt(const E: TVaultEntry): string;
begin
  Result := 'Help me build a small Object Pascal example using ' +
    VaultEntryName(E) + '. Use the attached library reference for install/setup.';
end;

{ ---- the Workflow tab ---- }

function WorkflowToolName(const Id: string): string;
var
  i: Integer;
  C: Char;
begin
  Result := 'wf_' + Id;
  for i := 1 to Length(Result) do
  begin
    C := Result[i];
    if not (((C >= 'A') and (C <= 'Z')) or ((C >= 'a') and (C <= 'z')) or
      IsDigitChar(C) or (C = '_') or (C = '-')) then
      Result[i] := '_';
  end;
  if Length(Result) > 64 then
    SetLength(Result, 64);
end;

function WorkflowSortKey(const W: TWorkflowSummary): string;
begin
  Result := W.Name;
  if Result = '' then
    Result := W.Id;
end;

procedure SortWorkflowsByName(var W: TWorkflowSummaries);
var
  i, j: Integer;
  T: TWorkflowSummary;
  C: Integer;
begin
  for i := 1 to High(W) do
  begin
    T := W[i];
    j := i - 1;
    while j >= 0 do
    begin
      C := CompareText(WorkflowSortKey(W[j]), WorkflowSortKey(T));
      if (C < 0) or ((C = 0) and (CompareStr(W[j].Id, T.Id) <= 0)) then
        Break;
      W[j + 1] := W[j];
      Dec(j);
    end;
    W[j + 1] := T;
  end;
end;

function WorkflowSummaryText(Saved, Pending: Integer): string;
begin
  if (Saved = 0) and (Pending = 0) then
    Exit('No workflows yet');
  Result := CountNoun(Saved, 'workflow', 'workflows');
  if Pending > 0 then
    Result := Result + META_SEP + IntToStr(Pending) + ' waiting for approval';
end;

function WorkflowRowTitle(const W: TWorkflowSummary): string;
begin
  Result := WorkflowSortKey(W) + META_SEP + CountNoun(W.Nodes, 'step', 'steps');
end;

function WorkflowRowLine(const W: TWorkflowSummary): string;
begin
  Result := WorkflowToolName(W.Id);
  if Trim(W.Description) <> '' then
    Result := Result + META_SEP + OneLineSnippet(W.Description, 200);
end;

function WorkflowPendingTitle(const W: TWorkflowSummary): string;
begin
  Result := WorkflowRowTitle(W);
  if W.Replaces then
    Result := Result + META_SEP + 'Replaces the saved one';
end;

function WorkflowPendingLine(const W: TWorkflowSummary): string;
begin
  Result := '';
  if W.Missing <> '' then
    Result := 'Missing here: ' + W.Missing;
  if W.Steps <> '' then
  begin
    if Result <> '' then
      Result := Result + META_SEP;
    Result := Result + W.Steps;
  end
  else if Result = '' then
    Result := 'No steps';
end;

function WorkflowStepsLine(const Ids, Tools: array of string): string;
var
  i: Integer;
  Part: string;
begin
  Result := '';
  for i := 0 to High(Ids) do
  begin
    Part := Ids[i];
    if (i <= High(Tools)) and (Tools[i] <> '') then
      Part := Part + ': ' + Tools[i];
    if Result <> '' then
      Result := Result + META_SEP;
    Result := Result + Part;
  end;
end;

function WorkflowStateText(Dirty, HasSaved: Boolean): string;
begin
  if Dirty then
    Result := 'Unsaved changes'
  else if HasSaved then
    Result := 'Saved'
  else
    Result := 'New, not saved';
end;

function WorkflowLeaveText(const Name: string): string;
begin
  if Trim(Name) <> '' then
    Result := 'The workflow ' + Trim(Name) + ' has unsaved changes.'
  else
    Result := 'This new workflow isn''t saved.';
end;

function WorkflowSaveFailText(const Error, Detail: string): string;
begin
  if Trim(Detail) <> '' then
    Result := 'Couldn''t save: ' + Trim(Detail)
  else if Trim(Error) <> '' then
    Result := 'Couldn''t save: ' + Trim(Error)
  else
    Result := 'Couldn''t save.';
end;

{ ---- the Settings tab ---- }

function ConfigFirstSegment(const Path: string): string;
var
  p: Integer;
begin
  p := Pos('/', Path);
  if p > 0 then
    Result := Copy(Path, 1, p - 1)
  else
    Result := Path;
end;

function ConfigSectionOf(const Path: string): Integer;
var
  i: Integer;
  Top: string;
begin
  if Path = '' then
    Exit(-1);
  Top := ' ' + ConfigFirstSegment(Path) + ' ';
  for i := 0 to CONFIG_SECTION_COUNT - 1 do
    if Pos(Top, ' ' + CONFIG_SECTION_KEYS[i] + ' ') > 0 then
      Exit(i);
  Result := CONFIG_SECTION_COUNT;
end;

function ConfigIsUnder(const Child, Ancestor: string): Boolean;
begin
  Result := (Ancestor <> '') and (Copy(Child, 1, Length(Ancestor) + 1) = Ancestor + '/');
end;

function ConfigVisibleNodes(const Paths, Texts: TTextArray;
  const Needle: string; Section: Integer): TBoolArray;
var
  i, j: Integer;
  InSection, Match: TBoolArray;
  N, Hay: string;
begin
  SetLength(Result, Length(Paths));
  SetLength(InSection, Length(Paths));
  SetLength(Match, Length(Paths));
  N := LowerCase(Trim(Needle));
  for i := 0 to High(Paths) do
  begin
    if Paths[i] = '' then
      InSection[i] := (Section < 0) and (N = '')
    else
      InSection[i] := (Section < 0) or (ConfigSectionOf(Paths[i]) = Section);
    Match[i] := False;
    if InSection[i] and (N <> '') and (Paths[i] <> '') then
    begin
      Hay := LowerCase(Paths[i] + ' ' + StringReplace(Paths[i], '/', '.', [rfReplaceAll]));
      if i <= High(Texts) then
        Hay := Hay + ' ' + LowerCase(Texts[i]);
      Match[i] := Pos(N, Hay) > 0;
    end;
  end;
  for i := 0 to High(Paths) do
  begin
    Result[i] := InSection[i];
    if Result[i] and (N <> '') then
    begin
      Result[i] := Match[i];
      if not Result[i] then
        for j := 0 to High(Paths) do
          if Match[j] and (ConfigIsUnder(Paths[i], Paths[j]) or
            ConfigIsUnder(Paths[j], Paths[i])) then
          begin
            Result[i] := True;
            Break;
          end;
    end;
  end;
end;

function ConfigParentPath(const Path: string): string;
var
  i: Integer;
begin
  for i := Length(Path) downto 1 do
    if Path[i] = '/' then
      Exit(Copy(Path, 1, i - 1));
  Result := '';
end;

function ConfigPickPath(const Paths: TTextArray; const Keep: string): Integer;
var
  i: Integer;
  K: string;
begin
  K := Keep;
  while True do
  begin
    for i := 0 to High(Paths) do
      if Paths[i] = K then
        Exit(i);
    if K = '' then
      Exit(-1);
    K := ConfigParentPath(K);
  end;
end;

function ConfigIsModelPath(const Path: string): Boolean;
const
  Known: array[0..9] of string = ('default_model', 'fast_model', 'plan_model',
    'background_model', 'auto_router/easy_model', 'advisor/model',
    'self_improving_skills/distiller/model', 'providers/*/model',
    'subagents/*/model', 'decision_models/backends/*/model');
var
  i, Start: Integer;
  Norm, Seg: string;
  AllDigits: Boolean;
  k: Integer;
begin
  Norm := '';
  Start := 1;
  for i := 1 to Length(Path) + 1 do
    if (i > Length(Path)) or (Path[i] = '/') then
    begin
      Seg := Copy(Path, Start, i - Start);
      AllDigits := Seg <> '';
      for k := 1 to Length(Seg) do
        if not IsDigitChar(Seg[k]) then
          AllDigits := False;
      if AllDigits then
        Seg := '*';
      if Norm <> '' then
        Norm := Norm + '/';
      Norm := Norm + Seg;
      Start := i + 1;
    end;
  for i := 0 to High(Known) do
    if Norm = Known[i] then
      Exit(True);
  Result := False;
end;

function ConfigCountText(Shown, Total: Integer): string;
begin
  if Shown = Total then
    Result := CountNoun(Total, 'entry', 'entries')
  else
    Result := IntToStr(Shown) + ' of ' + CountNoun(Total, 'entry', 'entries');
end;

function ConfigStateText(Loaded, Dirty: Boolean): string;
begin
  if not Loaded then
    Result := 'config.json not loaded yet'
  else if Dirty then
    Result := 'Unsaved changes: Save sends them'
  else
    Result := 'As saved in config.json';
end;

{ ---- the Background tab ---- }

function BgDurationText(Sec: Int64): string;
var
  M, S: Int64;
begin
  if Sec < 0 then
    Sec := 0;
  if Sec < 60 then
    Exit(IntToStr(Sec) + 's');
  M := Sec div 60;
  S := Sec mod 60;
  if M < 60 then
  begin
    Result := IntToStr(M) + 'm ';
    if S < 10 then
      Result := Result + '0';
    Exit(Result + IntToStr(S) + 's');
  end;
  Result := IntToStr(M div 60) + 'h ';
  if M mod 60 < 10 then
    Result := Result + '0';
  Result := Result + IntToStr(M mod 60) + 'm';
end;

function BgStateLabel(const State: string; Stopping: Boolean): string;
begin
  if Stopping and (State = 'running') then
    Result := 'Stopping'
  else if State = 'running' then
    Result := 'Running'
  else if State = 'done' then
    Result := 'Done'
  else if State = 'failed' then
    Result := 'Failed'
  else if State = 'cancelled' then
    Result := 'Cancelled'
  else if State = '' then
    Result := 'Unknown'
  else
    Result := UpperCase(Copy(State, 1, 1)) + Copy(State, 2, MaxInt);
end;

function BgJobTitle(const J: TBgJob): string;
begin
  if J.Kind = 'shell' then
    Result := 'Shell'
  else if Trim(J.Agent) <> '' then
    Result := Trim(J.Agent)
  else
    Result := 'Subagent';
  Result := Result + META_SEP + BgStateLabel(J.State, J.Stopping) + META_SEP +
    BgDurationText(J.ElapsedSec);
end;

function BgJobLine(const J: TBgJob): string;
begin
  if (J.State = 'failed') and (Trim(J.Error) <> '') then
    Result := 'Failed: ' + OneLineSnippet(J.Error, 200)
  else if (J.State <> 'running') and (Trim(J.ResultPreview) <> '') then
    Result := OneLineSnippet(J.ResultPreview, 200)
  else if J.Kind = 'shell' then
    Result := '$ ' + OneLineSnippet(J.Prompt, 200)
  else
    Result := OneLineSnippet(J.Prompt, 200);
end;

function BgJobFacts(const J: TBgJob): string;

  procedure Add(var S: string; const Part: string);
  begin
    if Part = '' then
      Exit;
    if S <> '' then
      S := S + META_SEP;
    S := S + Part;
  end;

var
  S: string;
begin
  S := '';
  Add(S, J.Handle);
  if J.Session <> '' then
    Add(S, 'chat ' + J.Session)
  else
    Add(S, 'no chat');
  if J.StartedAt <> '' then
    Add(S, 'started ' + J.StartedAt);
  if J.FinishedAt <> '' then
    Add(S, 'finished ' + J.FinishedAt);
  if J.ExitCode >= 0 then
    Add(S, 'exit code ' + IntToStr(J.ExitCode));
  if J.State <> 'running' then
  begin
    if J.Delivered then
      Add(S, 'its chat has the result')
    else
      Add(S, 'its chat hasn''t read the result yet');
  end;
  if J.ContinuedFrom <> '' then
    Add(S, 'continues ' + J.ContinuedFrom);
  if J.ContinuedBy <> '' then
    Add(S, 'continued by ' + J.ContinuedBy);
  if J.Run > 1 then
    Add(S, 'run ' + IntToStr(J.Run));
  if SameText(J.Mode, 'space') then
    Add(S, 'SPACE mode')
  else if (J.Mode <> '') and not SameText(J.Mode, 'build') then
    Add(S, J.Mode + ' mode');
  if J.Worktree <> '' then
    Add(S, 'worktree ' + J.Worktree);
  Result := S;
end;

function BgSummaryText(Total, Running: Integer; ThisChat: Boolean): string;
begin
  if Total = 0 then
  begin
    if ThisChat then
      Result := 'No background jobs in this chat'
    else
      Result := 'No background jobs';
    Exit;
  end;
  Result := CountNoun(Total, 'job', 'jobs');
  if Running > 0 then
    Result := Result + META_SEP + IntToStr(Running) + ' running';
end;

function BgTranscriptEntry(const Role, Content, ToolLine: string;
  const CallLines: array of string): string;
var
  i: Integer;
begin
  Result := '';
  if Role = 'system' then
    Exit;
  if Role = 'user' then
    Result := '> ' + Trim(Content)
  else if Role = 'tool' then
  begin
    if ToolLine <> '' then
      Result := '  <- ' + ToolLine
    else
      Result := '  <- ' + OneLineSnippet(Content, 200);
  end
  else
  begin
    Result := Trim(Content);
    for i := 0 to High(CallLines) do
    begin
      if Result <> '' then
        Result := Result + #10;
      Result := Result + '  -> ' + CallLines[i];
    end;
  end;
end;

function BgMessageReplyText(Status: Integer; const NewHandle, Error: string): string;
begin
  case Status of
    202:
      Result := 'Sent. It continues as a new job, ' + NewHandle + '.';
    409:
      if Error <> '' then
        Result := 'Not sent: ' + Error
      else
        Result := 'Not sent: the job is still running.';
    429:
      Result := 'Not sent: as many background jobs as allowed are running. Try ' +
        'again when one finishes.';
  else
    if Error <> '' then
      Result := 'Not sent: ' + Error
    else
      Result := 'Not sent (HTTP ' + IntToStr(Status) + ').';
  end;
end;

{ ---- Chat's Context panel ---- }

function FmtTokens(N: Int64): string;
var
  T: Int64;
begin
  if N < 0 then
    N := 0;
  if N < 1000 then
    Exit(IntToStr(N));
  if N < 10000 then
  begin
    T := (N + 50) div 100;
    if T mod 10 = 0 then
      Exit(IntToStr(T div 10) + 'k');
    Exit(IntToStr(T div 10) + '.' + IntToStr(T mod 10) + 'k');
  end;
  if N < 1000000 then
    Exit(IntToStr((N + 500) div 1000) + 'k');
  T := (N + 50000) div 100000;
  if T mod 10 = 0 then
    Result := IntToStr(T div 10) + 'M'
  else
    Result := IntToStr(T div 10) + '.' + IntToStr(T mod 10) + 'M';
end;

function TokenPercent(N, OfN: Int64): string;
var
  P: Double;
  T: Int64;
begin
  if OfN <= 0 then
    Exit('');
  P := N * 100.0 / OfN;
  if (P > 0) and (P < 0.1) then
    Exit('<0.1%');
  if P < 10 then
  begin
    T := Trunc(P * 10 + 0.5);
    if T mod 10 = 0 then
      Exit(IntToStr(T div 10) + '%');
    Exit(IntToStr(T div 10) + '.' + IntToStr(T mod 10) + '%');
  end;
  Result := IntToStr(Trunc(P + 0.5)) + '%';
end;

function ParseChecklist(const Markdown: string): TChecklistItems;
var
  Line: string;
  Mark: Char;
  N: Integer;
  P: Integer;
  S: string;
  Start: Integer;
  Text: string;
begin
  SetLength(Result, 0);
  Text := StringReplace(Markdown, #13, '', [rfReplaceAll]) + #10;
  Start := 1;
  for P := 1 to Length(Text) do
    if Text[P] = #10 then
    begin
      Line := Copy(Text, Start, P - Start);
      Start := P + 1;
      S := TrimLeft(Line);
      if (S = '') or ((S[1] <> '-') and (S[1] <> '*')) then
        Continue;
      S := TrimLeft(Copy(S, 2, MaxInt));
      if (Length(S) < 3) or (S[1] <> '[') or (S[3] <> ']') then
        Continue;
      Mark := S[2];
      if (Mark <> ' ') and (Mark <> 'x') and (Mark <> 'X') then
        Continue;
      S := Trim(Copy(S, 4, MaxInt));
      if S = '' then
        Continue;
      N := Length(Result);
      SetLength(Result, N + 1);
      Result[N].Text := S;
      Result[N].Done := Mark <> ' ';
    end;
end;

function TurnStatusText(const OpenTool: string; ElapsedMs: Int64): string;
var
  S: Int64;
begin
  if OpenTool <> '' then
    Result := 'Running ' + OpenTool + TEXT_ELLIPSIS
  else
    Result := 'Thinking' + TEXT_ELLIPSIS;
  S := ElapsedMs div 1000;
  if S < 3 then
    Exit;
  if S < 60 then
    Result := Result + META_SEP + IntToStr(S) + 's'
  else
    Result := Result + META_SEP + IntToStr(S div 60) + 'm ' +
      Format('%.2d', [S mod 60]) + 's';
end;

function ThinkingDotOpacity(ElapsedMs: Int64; Dot: Integer): Single;
var
  P: Double;
  T: Int64;
  X: Double;
begin
  T := ElapsedMs - Dot * 150;
  if T < 0 then
    Exit(0.25);
  P := (T mod 1200) / 1200;
  if P < 0.4 then
    X := P / 0.4
  else if P < 0.8 then
    X := 1 - (P - 0.4) / 0.4
  else
    X := 0;
  Result := 0.25 + 0.75 * (1 - Cos(Pi * X)) / 2;
end;

function ContextGlance(Total, Window: Int64): string;
begin
  Result := FmtTokens(Total);
  if Window > 0 then
    Result := Result + META_SEP + TokenPercent(Total, Window);
end;

function ContextTotalText(Total, Window: Int64; const Source: string): string;
begin
  if Window <= 0 then
    Exit(FmtTokens(Total) + ' tokens');
  { Window is the compaction threshold, not the model's window }
  if Source = 'compaction' then
    Exit(FmtTokens(Total) + ' tokens' + META_SEP + 'window unknown, compacts at ' +
      FmtTokens(Window) + ' (' + TokenPercent(Total, Window) + ')');
  Result := FmtTokens(Total) + ' of ' + FmtTokens(Window) + ' tokens' + META_SEP +
    TokenPercent(Total, Window);
end;

function ContextCategoryLine(const Name: string; Tokens, Whole: Int64): string;
begin
  Result := Name + META_SEP + GroupThousands(Tokens) + ' tokens';
  if Whole > 0 then
    Result := Result + META_SEP + TokenPercent(Tokens, Whole);
end;

function ContextNoteText(const Source: string; Window: Int64; CmpEnabled: Boolean;
  Threshold, Counted, Remaining: Int64): string;
begin
  Result := '';
  if Source = 'compaction' then
    Result := 'Window unknown, so compaction is at ' + FmtTokens(Window) +
      '. Set context_window in config.json to follow the model''s window. '
  else if Source = 'unknown' then
    Result := 'No context window is set for this model and compaction is off. ';
  if CmpEnabled then
  begin
    Result := Result + 'PasClaw summarises older messages once a call sends more ' +
      'than ' + FmtTokens(Threshold) + ': ' + FmtTokens(Counted) + ' counted now, ';
    if Remaining > 0 then
      Result := Result + FmtTokens(Remaining) + ' to go.'
    else
      Result := Result + 'so the next turn compacts.';
  end;
  Result := Trim(Result);
end;

{ ---- the chat's footer, the window ---- }

function ChatFooterText(Turns, Queued, Attachments: Integer; NewChat: Boolean): string;
begin
  if NewChat and (Turns = 0) then
    Result := 'New chat'
  else
    Result := CountNoun(Turns, 'turn', 'turns');
  if Queued > 0 then
    Result := Result + META_SEP + IntToStr(Queued) + ' queued';
  if Attachments > 0 then
    Result := Result + META_SEP + CountNoun(Attachments, 'attachment', 'attachments');
end;

function StudioWindowSide(Avail, Floor, Ceiling: Integer): Integer;
begin
  if Avail <= 0 then
    Exit(Floor);
  Result := Round(Avail * 0.85);
  if Result < Floor then
    Result := Floor;
  if Result > Ceiling then
    Result := Ceiling;
  if Result > Avail then
    Result := Avail;
end;

{ ---- chat's App pane ---- }

function IsSlugPart(C: Char): Boolean;
begin
  Result := ((C >= 'a') and (C <= 'z')) or IsDigitChar(C);
end;

function WindowClassOf(ClientW: Integer): TWindowClass;
begin
  if ClientW < WIN_NARROW_W then
    Result := wcNarrow
  else if ClientW < WIN_COMPACT_W then
    Result := wcCompact
  else if ClientW < WIN_MEDIUM_W then
    Result := wcMedium
  else
    Result := wcWide;
end;

function WindowIsShort(ClientH: Integer): Boolean;
begin
  Result := ClientH < WIN_SHORT_H;
end;

function SettingsNavIsCombo(ClientW: Integer): Boolean;
begin
  Result := ClientW < WIN_SETTINGS_COMBO_W;
end;

function SettingsRowsStacked(PageW: Integer): Boolean;
begin
  Result := PageW < WIN_SETTINGS_STACK_W;
end;

function NavTabsShown(const Widths: array of Integer; Avail, MoreW: Integer): Integer;
var
  I, Sum: Integer;
begin
  Sum := 0;
  for I := 0 to High(Widths) do
    Sum := Sum + Widths[I];
  if Sum <= Avail then
    Exit(Length(Widths));
  Result := 0;
  Sum := MoreW;
  for I := 0 to High(Widths) do
  begin
    Sum := Sum + Widths[I];
    if Sum > Avail then
      Break;
    Result := I + 1;
  end;
  if (Result < 1) and (Length(Widths) > 0) then
    Result := 1;
end;

function SplitPlan(AvailW, AvailH, WantW, WantH, MinDetailW: Integer): TSplitPlan;
var
  Cap: Integer;
  Need: Integer;
begin
  Need := MinDetailW;
  if (AvailH < SPLIT_SHORT_H) and (Need > SPLIT_SHORT_DETAIL_W) then
    Need := SPLIT_SHORT_DETAIL_W;
  Result.Stacked := AvailW - WantW < Need;
  if not Result.Stacked then
  begin
    Result.ListSize := WantW;
    if AvailW - WantW < MinDetailW then
    begin
      { side by side only because the window is short: the list gives the
        detail the larger share here too }
      Cap := (AvailW * 42) div 100;
      if Result.ListSize > Cap then
        Result.ListSize := Cap;
      if Result.ListSize < 200 then
        Result.ListSize := 200;
    end;
    Exit;
  end;
  Cap := (AvailH * 42) div 100;
  Result.ListSize := WantH;
  if Result.ListSize > Cap then
    Result.ListSize := Cap;
  if Result.ListSize < 96 then
    Result.ListSize := 96;
end;

function DetailsPlan(Avail, Want, MinW, ChatMinW, Gap: Integer): TDetailsPlan;
begin
  if Avail <= 0 then
  begin
    Result.Docked := True;
    Result.Width := Want;
    Exit;
  end;
  Result.Docked := Avail - ChatMinW - Gap >= MinW;
  if Result.Docked then
    Result.Width := Avail - ChatMinW - Gap
  else
    Result.Width := (Avail * 88) div 100;
  if Result.Width > Want then
    Result.Width := Want;
end;

function SessionsPlan(ClientW, WantW: Integer): TSessionsPlan;
var
  Lo, Hi: Integer;
begin
  Result.Drawer := ClientW < WIN_COMPACT_W;
  if Result.Drawer then
  begin
    Lo := 260;
    Hi := ClientW - 48;
  end
  else
  begin
    Lo := 220;
    Hi := (ClientW * 34) div 100;
    if Hi > 420 then
      Hi := 420;
  end;
  if Hi < 260 then
    Hi := 260;
  Result.Width := WantW;
  if Result.Width < Lo then
    Result.Width := Lo;
  if Result.Width > Hi then
    Result.Width := Hi;
end;

function ChatBarFit(Avail, Gap: Integer; const Full, Icon: TChatBarWidths): TChatBarFit;

  function Need(const F: TChatBarFit): Integer;
  var
    P: TChatBarPart;
    W: Integer;
  begin
    Result := 0;
    for P := Low(TChatBarPart) to High(TChatBarPart) do
      if F.Shown[P] then
      begin
        if F.Icons then
          W := Icon[P]
        else
          W := Full[P];
        if W > 0 then
          Result := Result + W + Gap;
      end;
  end;

const
  { what goes, in this order, once every button is its sign alone }
  DROP: array[0..3] of TChatBarPart = (cbTools, cbJobs, cbUndoRedo, cbFiles);
var
  P: TChatBarPart;
  I: Integer;
begin
  for P := Low(TChatBarPart) to High(TChatBarPart) do
    Result.Shown[P] := (Full[P] > 0) or (Icon[P] > 0);
  Result.Icons := False;
  if Need(Result) <= Avail then
    Exit;
  Result.Shown[cbSummary] := False;
  if Need(Result) <= Avail then
    Exit;
  Result.Icons := True;
  for I := 0 to High(DROP) do
  begin
    if Need(Result) <= Avail then
      Exit;
    Result.Shown[DROP[I]] := False;
  end;
end;

function IconFaceShown(IconsOn, LookupExists: Boolean): Boolean;
begin
  Result := IconsOn and LookupExists;
end;

function ContextButtonText(const Glance: string; Icons, HasIcon: Boolean): string;
var
  G: string;
  I: Integer;
begin
  G := Trim(Glance);
  if not Icons then
  begin
    Result := 'Context';
    if G <> '' then
      Result := Result + ' ' + G;
    Exit;
  end;
  I := Length(G);
  while (I > 0) and (G[I] <> ' ') do
    Dec(I);
  Result := Copy(G, I + 1, MaxInt);
  if not HasIcon then
  begin
    if Result = '' then
      Result := 'Ctx'
    else
      Result := 'Ctx ' + Result;
  end;
end;

function ParamsButtonText(Icons, HasIcon: Boolean): string;
begin
  if Icons and HasIcon then
    Result := ''
  else
    Result := 'Params';
end;

function ChatBarShortW(TextW: Integer; HasIcon: Boolean;
  MinW, IconRoom, TextPad: Integer): Integer;
begin
  if not HasIcon then
    Result := TextW + TextPad
  else if TextW <= 0 then
    Result := MinW
  else
    Result := TextW + IconRoom;
  if Result < MinW then
    Result := MinW;
end;

function BgSendRefusalText(const Reason, Said, What: string): string;
var
  It: string;
begin
  if What = 'command' then
    It := 'That command'
  else
    It := 'That subagent';
  if (Reason = 'nothing_waiting') or (Reason = 'finished') or (Reason = 'not_found') then
    Result := It + ' has already finished.'
  else if Reason = 'starting' then
    Result := 'It is still starting; it goes to the background as soon as it has started.'
  else if Trim(Said) <> '' then
    Result := Trim(Said)
  else
    Result := 'It was not sent to the background.';
end;

function ButtonFitW(WantW, TextW, Pad: Integer): Integer;
begin
  Result := WantW;
  if (TextW > 0) and (TextW + Pad > Result) then
    Result := TextW + Pad;
end;

function DetailsFloatH(HostH, BelowH: Integer): Integer;
begin
  if HostH < 0 then
    HostH := 0;
  if BelowH < 0 then
    BelowH := 0;
  Result := HostH - BelowH;
  if Result < 0 then
    Result := 0;
end;

function NavCaretPlace(TabW, TabH, CaretW, CaretH, Inset: Single): TNavCaret;
begin
  Result.Left := TabW - Inset - CaretW;
  if Result.Left < 0 then
    Result.Left := 0;
  Result.Top := (TabH - CaretH) / 2;
  if Result.Top < 0 then
    Result.Top := 0;
end;

function SessionsStart(Pref: Boolean): TSessionsState;
begin
  Result.Pref := Pref;
  Result.Shown := Pref;
end;

function SessionsSet(const S: TSessionsState; Value, Explicit,
  Compact: Boolean): TSessionsState;
begin
  Result := S;
  Result.Shown := Value;
  if Explicit and not Compact then
    Result.Pref := Value;
end;

function SessionsResized(const S: TSessionsState; WasCompact,
  Compact: Boolean): TSessionsState;
begin
  Result := S;
  if WasCompact and not Compact then
    Result.Shown := S.Pref;
end;

function SessionsSaveW(Want, Applied, Actual: Integer): Integer;
begin
  if (Actual > 0) and (Actual <> Applied) then
    Result := Actual
  else
    Result := Want;
end;

function PlaceWindow(const Saved: TWinRect; const Areas: array of TWinRect;
  MinW, MinH: Integer): TWinRect;

  function Overlap(const A, B: TWinRect): Int64;
  var
    W, H: Integer;
  begin
    W := A.Left + A.Width;
    if B.Left + B.Width < W then
      W := B.Left + B.Width;
    if A.Left > B.Left then
      W := W - A.Left
    else
      W := W - B.Left;
    H := A.Top + A.Height;
    if B.Top + B.Height < H then
      H := B.Top + B.Height;
    if A.Top > B.Top then
      H := H - A.Top
    else
      H := H - B.Top;
    if (W <= 0) or (H <= 0) then
      Result := 0
    else
      Result := Int64(W) * H;
  end;

  function Axis(Pos, Size, Lo, Len: Integer): Integer;
  begin
    Result := Pos;
    if Result + Size > Lo + Len then
      Result := Lo + Len - Size;
    if Result < Lo then
      Result := Lo;
  end;

var
  I, Best: Integer;
  Area, BestArea: Int64;
  A: TWinRect;
begin
  Result := Saved;
  if Result.Width < MinW then
    Result.Width := MinW;
  if Result.Height < MinH then
    Result.Height := MinH;
  if Length(Areas) = 0 then
    Exit;
  Best := 0;
  BestArea := 0;
  for I := 0 to High(Areas) do
  begin
    Area := Overlap(Result, Areas[I]);
    if Area > BestArea then
    begin
      BestArea := Area;
      Best := I;
    end;
  end;
  A := Areas[Best];
  if (A.Width <= 0) or (A.Height <= 0) then
    Exit;
  if Result.Width > A.Width then
    Result.Width := A.Width;
  if Result.Height > A.Height then
    Result.Height := A.Height;
  Result.Left := Axis(Result.Left, Result.Width, A.Left, A.Width);
  Result.Top := Axis(Result.Top, Result.Height, A.Top, A.Height);
end;

function ShortPlan(ClientH, ComposerWantH, ComposerMinH: Integer): TShortPlan;
begin
  Result.Intro := not WindowIsShort(ClientH);
  Result.Footer := Result.Intro;
  if Result.Intro then
    Result.ComposerH := ComposerWantH
  else
    Result.ComposerH := ComposerMinH;
end;

function LogsBarPlan(Avail: Integer): TLogsBarPlan;
const
  FOLLOW_W = 84;    { Follow and its gap }
begin
  Result.Rows := 2;
  Result.CheckW := 104;
  Result.CountW := 170;
  if Avail >= LOGS_BAR_ONE_ROW_W then
    Result.Rows := 1
  else if Avail >= 4 * 108 + 178 + FOLLOW_W then
    { two rows, everything at its own size }
  else if Avail >= 4 * 96 + FOLLOW_W + 98 then
  begin
    Result.CheckW := 92;
    Result.CountW := Avail - 4 * 96 - FOLLOW_W - 8;
    if Result.CountW > 170 then
      Result.CountW := 170;
  end
  else
  begin
    Result.CountW := 0;
    Result.CheckW := (Avail - FOLLOW_W) div 4 - 4;
    if Result.CheckW > 104 then
      Result.CheckW := 104;
    if Result.CheckW < 72 then
      Result.CheckW := 72;
  end;
end;

function FlexBlockH(HostH, WantH, MinH, SharePct: Integer): Integer;
begin
  Result := HostH * SharePct div 100;
  if Result > WantH then
    Result := WantH;
  if Result < MinH then
    Result := MinH;
end;

function FormInputW(RowW, LabelW, OtherW, WantW, MinW: Integer): Integer;
begin
  Result := WantW;
  if Result > RowW - LabelW - OtherW then
    Result := RowW - LabelW - OtherW;
  if Result < MinW then
    Result := MinW;
  if (WantW > 0) and (Result > WantW) then
    Result := WantW;
end;

function AppProjectOfSession(const SessionId, Linked: string): string;
var
  i: Integer;
  Slug: string;
  Ok: Boolean;
begin
  if SessionId = '' then
    Exit('');
  if Trim(Linked) <> '' then
    Exit(Trim(Linked));
  Result := '';
  if Copy(SessionId, 1, 8) <> 'desktop-' then
    Exit;
  Slug := Copy(SessionId, 9, MaxInt);
  if (Slug = '') or (Slug = 'shell') or (Length(Slug) > 64) then
    Exit;
  { [a-z0-9]+(-[a-z0-9]+)*: no leading (the loop's i > 1), trailing or
    doubled dash }
  Ok := IsSlugPart(Slug[Length(Slug)]);
  for i := 1 to Length(Slug) do
    if not (IsSlugPart(Slug[i]) or ((Slug[i] = '-') and (i > 1) and (Slug[i - 1] <> '-'))) then
      Ok := False;
  if Ok then
    Result := Slug;
end;

function AppsOriginOk(const S: string): Boolean;
var
  Rest: string;
  i: Integer;
begin
  if Copy(S, 1, 8) = 'https://' then
    Rest := Copy(S, 9, MaxInt)
  else if Copy(S, 1, 7) = 'http://' then
    Rest := Copy(S, 8, MaxInt)
  else
    Exit(False);
  Result := Rest <> '';
  for i := 1 to Length(Rest) do
    if (Rest[i] = '/') or (Rest[i] <= ' ') or (Rest[i] = '?') or (Rest[i] = '#') then
      Exit(False);
end;

function AppManifestUrlOk(const U: string): Boolean;
var
  i, p: Integer;
  Rest: string;
begin
  Result := False;
  if Copy(U, 1, 6) <> '/apps/' then
    Exit;
  Rest := Copy(U, 7, MaxInt);
  p := Pos('/', Rest);
  if p <= 1 then
    Exit;
  for i := 1 to p - 1 do
    if CharInSet(Rest[i], ['?', '#', '~']) then
      Exit;
  Rest := Copy(Rest, p + 1, MaxInt);
  if Rest = '' then
    Exit(True);
  { ~ and 32 lowercase hex digits, then the closing slash }
  if (Length(Rest) <> 34) or (Rest[1] <> '~') or (Rest[34] <> '/') then
    Exit;
  for i := 2 to 33 do
    if not (IsDigitChar(Rest[i]) or ((Rest[i] >= 'a') and (Rest[i] <= 'f'))) then
      Exit;
  Result := True;
end;

function AppPageUrl(const Base, AppsOrigin, Project, ManifestUrl: string): string;
var
  Host, U: string;
begin
  if AppManifestUrlOk(ManifestUrl) then
    U := ManifestUrl
  else
    U := '/apps/' + Project + '/';
  if AppsOriginOk(AppsOrigin) then
    Host := AppsOrigin
  else
    Host := Base;
  while (Host <> '') and (Host[Length(Host)] = '/') do
    SetLength(Host, Length(Host) - 1);
  Result := Host + U;
end;

function AppStateNote(Exists, Servable, Ready, Runnable, Working: Boolean;
  const Kind, RunState: string): string;
begin
  if (not Exists) and Working then
    Exit('Building' + TEXT_ELLIPSIS + ' The app shows here as soon as the agent writes it.');
  if not Exists then
    Exit('No app yet. Say what it should do in this chat, and the agent builds it here.');
  if Servable then
  begin
    if Ready then
      Result := ''
    else
      Result := 'The app has no entry page yet.';
    Exit;
  end;
  if not Runnable then
    Exit('This app (' + Kind + ') has nothing to run yet: its manifest names no command.');
  if RunState = 'running' then
    Result := ''
  else if RunState = 'building' then
    Result := 'Building' + TEXT_ELLIPSIS
  else if RunState = 'failed' then
    Result := 'It failed to start. What it printed is below; Run tries again.'
  else if RunState = 'exited' then
    Result := 'It has stopped. What it printed is below; Run starts it again.'
  else
    Result := 'This app is a program (' + Kind + '), not a page. Run starts it on the ' +
      'gateway''s machine; a page it serves shows here, and what it prints below.';
end;

function AppRunQuestion(const Name, Command: string): string;
begin
  Result := 'Run the app ' + Name + '? It runs on the gateway''s machine';
  if Trim(Command) <> '' then
    Result := Result + ':' + #10#10 + Trim(Command)
  else
    Result := Result + '.';
end;

{ ---- Markdown as text ---- }

function CodePoints(const S: string): Integer;
var
  i: Integer;
begin
  Result := 0;
  for i := 1 to Length(S) do
    {$IFDEF FPC}
    if (Ord(S[i]) and $C0) <> $80 then   { not a UTF-8 continuation byte }
    {$ELSE}
    if (Ord(S[i]) < $DC00) or (Ord(S[i]) > $DFFF) then   { not a low surrogate }
    {$ENDIF}
      Inc(Result);
end;

function RepeatStr(const S: string; N: Integer): string;
var
  i: Integer;
begin
  Result := '';
  for i := 1 to N do
    Result := Result + S;
end;

function IsWordChar(C: Char): Boolean; inline;
begin
  Result := ((C >= 'a') and (C <= 'z')) or ((C >= 'A') and (C <= 'Z')) or
    IsDigitChar(C) or (Ord(C) >= 128);
end;

function IsAsciiPunct(C: Char): Boolean; inline;
begin
  Result := (Ord(C) > 32) and (Ord(C) < 127) and not IsWordChar(C);
end;

function StartsWithAt(const S: string; i: Integer; const Sub: string): Boolean;
begin
  Result := (Sub <> '') and (i >= 1) and (i + Length(Sub) - 1 <= Length(S)) and
    (Copy(S, i, Length(Sub)) = Sub);
end;

function FindFrom(const Sub, S: string; From: Integer): Integer;
var
  i: Integer;
begin
  for i := From to Length(S) - Length(Sub) + 1 do
    if StartsWithAt(S, i, Sub) then
      Exit(i);
  Result := 0;
end;

function CleanInline(const S: string): string; forward;

{ [text](url) or ![alt](src) starting at S[i] = '['. True with the text
  and url and the index after the ')'. }
function ParseLink(const S: string; i: Integer; out Text, Url: string;
  out After: Integer): Boolean;
var
  Close, Depth, j: Integer;
begin
  Result := False;
  Close := FindFrom(']', S, i + 1);
  if (Close = 0) or (Close + 1 > Length(S)) or (S[Close + 1] <> '(') then
    Exit;
  Depth := 0;
  j := Close + 2;
  while j <= Length(S) do
  begin
    if S[j] = '(' then
      Inc(Depth)
    else if S[j] = ')' then
    begin
      if Depth = 0 then
        Break;
      Dec(Depth);
    end;
    Inc(j);
  end;
  if j > Length(S) then
    Exit;
  Text := Copy(S, i + 1, Close - i - 1);
  Url := Trim(Copy(S, Close + 2, j - Close - 2));
  { a title: [text](url "title") }
  if (Pos(' ', Url) > 0) then
    Url := Copy(Url, 1, Pos(' ', Url) - 1);
  if (Length(Url) >= 2) and (Url[1] = '<') and (Url[Length(Url)] = '>') then
    Url := Copy(Url, 2, Length(Url) - 2);
  After := j + 1;
  Result := True;
end;

{ A delimited span -- **x**, ~~x~~ -- starting at S[i]: the inner text and
  the index after the closing marker. The inner text must not start or end
  with a space, so "2 ** 3 ** 4" is left alone. }
function ParsePair(const S: string; i: Integer; const Mark: string;
  out Inner: string; out After: Integer): Boolean;
var
  j: Integer;
begin
  Result := False;
  j := FindFrom(Mark, S, i + Length(Mark));
  if j = 0 then
    Exit;
  Inner := Copy(S, i + Length(Mark), j - i - Length(Mark));
  if (Inner = '') or (Inner[1] = ' ') or (Inner[Length(Inner)] = ' ') then
    Exit;
  After := j + Length(Mark);
  Result := True;
end;

{ *em*: opened by a * not after a word character and not before a space,
  closed by the next * not after a space and not before a word character.
  a*b*c, 2 * 3 and a lone * stay as written. }
function ParseEm(const S: string; i: Integer; out Inner: string;
  out After: Integer): Boolean;
var
  j: Integer;
begin
  Result := False;
  if (i > 1) and IsWordChar(S[i - 1]) then
    Exit;
  if (i + 1 > Length(S)) or (S[i + 1] = ' ') or (S[i + 1] = '*') then
    Exit;
  j := i + 2;
  while j <= Length(S) do
  begin
    if (S[j] = '*') and (S[j - 1] <> ' ') and
      ((j = Length(S)) or not IsWordChar(S[j + 1])) then
    begin
      Inner := Copy(S, i + 1, j - i - 1);
      After := j + 1;
      Exit(True);
    end;
    Inc(j);
  end;
end;

function CleanInline(const S: string): string;
var
  i, j, n, After: Integer;
  Inner, Text, Url, Tick: string;
begin
  Result := '';
  i := 1;
  while i <= Length(S) do
  begin
    { \* and friends: the character itself }
    if (S[i] = '\') and (i < Length(S)) and IsAsciiPunct(S[i + 1]) then
    begin
      Result := Result + S[i + 1];
      Inc(i, 2);
      Continue;
    end;
    { `code`, ``co`de``: the text inside, untouched }
    if S[i] = '`' then
    begin
      n := 0;
      while (i + n <= Length(S)) and (S[i + n] = '`') do
        Inc(n);
      Tick := RepeatStr('`', n);
      j := FindFrom(Tick, S, i + n);
      if j > 0 then
      begin
        Inner := Copy(S, i + n, j - i - n);
        if (Length(Inner) >= 2) and (Inner[1] = ' ') and
          (Inner[Length(Inner)] = ' ') then
          Inner := Copy(Inner, 2, Length(Inner) - 2);
        Result := Result + Inner;
        i := j + n;
      end
      else
      begin
        Result := Result + Tick;
        Inc(i, n);
      end;
      Continue;
    end;
    { ![alt](src): the alt text }
    if (S[i] = '!') and (i < Length(S)) and (S[i + 1] = '[') and
      ParseLink(S, i + 1, Text, Url, After) then
    begin
      Result := Result + CleanInline(Text);
      i := After;
      Continue;
    end;
    { [text](url): "text (url)", or the url alone when that is the text }
    if (S[i] = '[') and ParseLink(S, i, Text, Url, After) then
    begin
      Text := CleanInline(Text);
      if Url = '' then
        Result := Result + Text
      else if (Text = '') or (Text = Url) then
        Result := Result + Url
      else
        Result := Result + Text + ' (' + Url + ')';
      i := After;
      Continue;
    end;
    { <https://...>: the address }
    if S[i] = '<' then
    begin
      j := FindFrom('>', S, i + 1);
      if j > 0 then
      begin
        Inner := Copy(S, i + 1, j - i - 1);
        if (Pos(' ', Inner) = 0) and (StartsWithAt(Inner, 1, 'http://') or
          StartsWithAt(Inner, 1, 'https://') or
          StartsWithAt(Inner, 1, 'mailto:')) then
        begin
          Result := Result + Inner;
          i := j + 1;
          Continue;
        end;
      end;
    end;
    { **bold**, ~~struck~~ }
    if StartsWithAt(S, i, '**') and ParsePair(S, i, '**', Inner, After) then
    begin
      Result := Result + CleanInline(Inner);
      i := After;
      Continue;
    end;
    if StartsWithAt(S, i, '~~') and ParsePair(S, i, '~~', Inner, After) then
    begin
      Result := Result + CleanInline(Inner);
      i := After;
      Continue;
    end;
    { *em* }
    if (S[i] = '*') and ParseEm(S, i, Inner, After) then
    begin
      Result := Result + CleanInline(Inner);
      i := After;
      Continue;
    end;
    Result := Result + S[i];
    Inc(i);
  end;
end;

{ Leading indent in list levels: two spaces or a tab a level, at most 6. }
function IndentLevel(const Raw: string): Integer;
var
  i, Spaces: Integer;
begin
  Spaces := 0;
  for i := 1 to Length(Raw) do
    if Raw[i] = ' ' then
      Inc(Spaces)
    else if Raw[i] = #9 then
      Inc(Spaces, 2)
    else
      Break;
  Result := Spaces div 2;
  if Result > 6 then
    Result := 6;
end;

{ ---, ***, ___ (spaces allowed): three or more of one of them, nothing else. }
function IsRuleLine(const T: string): Boolean;
var
  i, Count: Integer;
  Mark: Char;
begin
  Result := False;
  if T = '' then
    Exit;
  Mark := T[1];
  if not ((Mark = '-') or (Mark = '*') or (Mark = '_')) then
    Exit;
  Count := 0;
  for i := 1 to Length(T) do
    if T[i] = Mark then
      Inc(Count)
    else if T[i] <> ' ' then
      Exit;
  Result := Count >= 3;
end;

{ |---|:--:| -- the line under a table's header. }
function IsTableRule(const T: string): Boolean;
var
  i: Integer;
begin
  Result := (T <> '') and (T[1] = '|') and (Pos('-', T) > 0);
  if Result then
    for i := 1 to Length(T) do
      if not ((T[i] = '|') or (T[i] = '-') or (T[i] = ':') or (T[i] = ' ')) then
        Exit(False);
end;

function MarkdownReadingText(const Md: string): string;
var
  Lines: array of string;
  Body, Raw, T, Item, Fence, Num: string;
  i, n, p, Level, Start: Integer;
  InCode, PendingBlank: Boolean;
  Acc: string;

  procedure Emit(const Line: string);
  begin
    if PendingBlank and (Acc <> '') then
      Acc := Acc + sLineBreak;
    PendingBlank := False;
    if Acc <> '' then
      Acc := Acc + sLineBreak;
    Acc := Acc + Line;
  end;

  procedure Blank;
  begin
    PendingBlank := Acc <> '';
  end;

begin
  Result := '';
  Acc := '';
  if Md = '' then
    Exit;
  Body := StringReplace(Md, #13#10, #10, [rfReplaceAll]);
  Body := StringReplace(Body, #13, #10, [rfReplaceAll]);
  SetLength(Lines, 0);
  Start := 1;
  for i := 1 to Length(Body) + 1 do
    if (i > Length(Body)) or (Body[i] = #10) then
    begin
      SetLength(Lines, Length(Lines) + 1);
      Lines[High(Lines)] := Copy(Body, Start, i - Start);
      Start := i + 1;
    end;

  PendingBlank := False;
  InCode := False;
  Fence := '';
  for i := 0 to High(Lines) do
  begin
    Raw := Lines[i];
    T := Trim(Raw);

    { fenced code: the fence lines go, the code stays as written }
    if InCode then
    begin
      if StartsWithAt(T, 1, Fence) then
      begin
        InCode := False;
        Blank;
      end
      else
        Emit('    ' + TrimRight(Raw));
      Continue;
    end;
    if StartsWithAt(T, 1, '```') or StartsWithAt(T, 1, '~~~') then
    begin
      InCode := True;
      Fence := Copy(T, 1, 3);
      Blank;
      Continue;
    end;

    if T = '' then
    begin
      Blank;
      Continue;
    end;

    { # heading }
    if T[1] = '#' then
    begin
      n := 0;
      while (n < Length(T)) and (T[n + 1] = '#') do
        Inc(n);
      if (n <= 6) and ((n = Length(T)) or (T[n + 1] = ' ')) then
      begin
        Item := Trim(Copy(T, n + 1, MaxInt));
        { a closing run: ## Title ## }
        p := Length(Item);
        while (p >= 1) and (Item[p] = '#') do
          Dec(p);
        if (p < Length(Item)) and ((p = 0) or (Item[p] = ' ')) then
          Item := TrimRight(Copy(Item, 1, p));
        Item := CleanInline(Item);
        Blank;
        Emit(Item);
        if (n <= 2) and (Item <> '') then
        begin
          p := CodePoints(Item);
          if p > UNDERLINE_MAX then
            p := UNDERLINE_MAX;
          if n = 1 then
            Emit(RepeatStr(G_DRULE, p))
          else
            Emit(RepeatStr(G_RULE, p));
        end;
        Continue;
      end;
    end;

    if IsRuleLine(T) then
    begin
      Blank;
      Emit(RepeatStr(G_RULE, RULE_WIDTH));
      Blank;
      Continue;
    end;

    { > quote }
    if T[1] = '>' then
    begin
      Item := Trim(Copy(T, 2, MaxInt));
      if Item = '' then
        Emit(G_BAR)
      else
        Emit(G_BAR + ' ' + CleanInline(Item));
      Continue;
    end;

    Level := IndentLevel(Raw);

    { - item, * item, + item }
    if (Length(T) >= 2) and ((T[1] = '-') or (T[1] = '*') or (T[1] = '+')) and
      (T[2] = ' ') then
    begin
      Item := TrimLeft(Copy(T, 3, MaxInt));
      if StartsWithAt(Item, 1, '[ ] ') or (Item = '[ ]') then
        Item := G_BOX + ' ' + CleanInline(Trim(Copy(Item, 4, MaxInt)))
      else if StartsWithAt(Item, 1, '[x] ') or StartsWithAt(Item, 1, '[X] ') or
        (Item = '[x]') or (Item = '[X]') then
        Item := G_BOXDONE + ' ' + CleanInline(Trim(Copy(Item, 4, MaxInt)))
      else
        Item := G_BULLET + ' ' + CleanInline(Item);
      Emit(RepeatStr('  ', Level) + TrimRight(Item));
      Continue;
    end;

    { 1. item, 1) item }
    p := 1;
    while (p <= Length(T)) and (p <= 9) and IsDigitChar(T[p]) do
      Inc(p);
    if (p > 1) and (p < Length(T)) and ((T[p] = '.') or (T[p] = ')')) and
      (T[p + 1] = ' ') then
    begin
      Num := Copy(T, 1, p - 1);
      Emit(RepeatStr('  ', Level) + Num + '. ' +
        CleanInline(TrimLeft(Copy(T, p + 2, MaxInt))));
      Continue;
    end;

    if IsTableRule(T) then
      Continue;

    Emit(CleanInline(T));
  end;
  Result := Acc;
end;

{ ---- Tool card parts ---------------------------------------------------- }

type
  TTvKind = (tkNull, tkBool, tkNum, tkStr, tkArr, tkObj, tkImg);

  { A JSON value: a leaf's text (a number as written, true/false/null, a
    string unescaped, a picture's data: URI), or a container's members --
    Keys[i] names Kids[i] in an object and is '' in a list. A container
    owns its members; Take hands one over. }
  TTvNode = class
  public
    Kind: TTvKind;
    Text: string;
    Keys: TTextArray;
    Kids: array of TTvNode;
    Count: Integer;
    constructor Create(AKind: TTvKind; const AText: string);
    destructor Destroy; override;
    procedure Add(const Key: string; Kid: TTvNode);
    function IndexOf(const Key: string): Integer;
    function Find(const Key: string): TTvNode;
    function Take(Index: Integer): TTvNode;
  end;

  TTvReader = record
    S: string;
    P: Integer;
    Depth: Integer;
  end;

  TTvOut = record
    Lines: TTextArray;
    N: Integer;
    Images: TTextArray;
    NImg: Integer;
    IsResult: Boolean;
  end;

constructor TTvNode.Create(AKind: TTvKind; const AText: string);
begin
  inherited Create;
  Kind := AKind;
  Text := AText;
end;

destructor TTvNode.Destroy;
var
  i: Integer;
begin
  for i := 0 to Count - 1 do
    Kids[i].Free;
  inherited Destroy;
end;

procedure TTvNode.Add(const Key: string; Kid: TTvNode);
begin
  if Count = Length(Kids) then
  begin
    SetLength(Kids, Count * 2 + 4);
    SetLength(Keys, Count * 2 + 4);
  end;
  Kids[Count] := Kid;
  Keys[Count] := Key;
  Inc(Count);
end;

function TTvNode.IndexOf(const Key: string): Integer;
var
  i: Integer;
begin
  for i := 0 to Count - 1 do
    if Keys[i] = Key then
      Exit(i);
  Result := -1;
end;

function TTvNode.Find(const Key: string): TTvNode;
var
  i: Integer;
begin
  i := IndexOf(Key);
  if i < 0 then
    Result := nil
  else
    Result := Kids[i];
end;

function TTvNode.Take(Index: Integer): TTvNode;
begin
  Result := Kids[Index];
  Kids[Index] := nil;
end;

function TvIsWs(C: Char): Boolean;
begin
  Result := (C = ' ') or (C = #9) or (C = #10) or (C = #13);
end;

procedure TvSkipWs(var R: TTvReader);
begin
  while (R.P <= Length(R.S)) and TvIsWs(R.S[R.P]) do
    Inc(R.P);
end;

function TvHex4(const S: string; At: Integer; out Cp: Integer): Boolean;
var
  k, H: Integer;
begin
  Cp := 0;
  Result := False;
  if At + 3 > Length(S) then
    Exit;
  for k := At to At + 3 do
  begin
    H := HexVal(S[k]);
    if H < 0 then
      Exit;
    Cp := Cp * 16 + H;
  end;
  Result := True;
end;

{ A JSON string at R.P (its opening quote), unescaped. What it decodes to
  is never longer than what it was written as, so one buffer that size
  holds it. }
function TvReadString(var R: TTvReader; out V: string): Boolean;
var
  Stop, i, Len, Cp {$IFDEF FPC}, Lo{$ENDIF}: Integer;
  Buf: string;

  procedure Put(C: Char);
  begin
    Inc(Len);
    Buf[Len] := C;
  end;

  procedure PutCp(Code: Integer);
  begin
    {$IFDEF FPC}
    if Code < $80 then
      Put(Chr(Code))
    else if Code < $800 then
    begin
      Put(Chr($C0 or (Code shr 6)));
      Put(Chr($80 or (Code and $3F)));
    end
    else if Code < $10000 then
    begin
      Put(Chr($E0 or (Code shr 12)));
      Put(Chr($80 or ((Code shr 6) and $3F)));
      Put(Chr($80 or (Code and $3F)));
    end
    else
    begin
      Put(Chr($F0 or (Code shr 18)));
      Put(Chr($80 or ((Code shr 12) and $3F)));
      Put(Chr($80 or ((Code shr 6) and $3F)));
      Put(Chr($80 or (Code and $3F)));
    end;
    {$ELSE}
    { UTF-16: one code unit; a pair of \u surrogates is two of them }
    Put(Char(Code));
    {$ENDIF}
  end;

begin
  Result := False;
  V := '';
  Inc(R.P);
  Stop := R.P;
  while (Stop <= Length(R.S)) and (R.S[Stop] <> '"') do
    if R.S[Stop] = '\' then
      Inc(Stop, 2)
    else
      Inc(Stop);
  if Stop > Length(R.S) then
    Exit;
  SetLength(Buf, Stop - R.P);
  Len := 0;
  i := R.P;
  while i < Stop do
  begin
    if R.S[i] <> '\' then
    begin
      Put(R.S[i]);
      Inc(i);
      Continue;
    end;
    case R.S[i + 1] of
      '"', '\', '/': Put(R.S[i + 1]);
      'b': Put(#8);
      'f': Put(#12);
      'n': Put(#10);
      'r': Put(#13);
      't': Put(#9);
      'u':
        begin
          if not TvHex4(R.S, i + 2, Cp) then
            Exit;
          Inc(i, 6);
          {$IFDEF FPC}
          { UTF-8 wants the code point: a pair of \u surrogates is one, and
            a surrogate alone is no character at all }
          if (Cp >= $D800) and (Cp <= $DBFF) and (i + 5 < Stop) and
             (R.S[i] = '\') and (R.S[i + 1] = 'u') and
             TvHex4(R.S, i + 2, Lo) and (Lo >= $DC00) and (Lo <= $DFFF) then
          begin
            Cp := $10000 + ((Cp - $D800) shl 10) + (Lo - $DC00);
            Inc(i, 6);
          end
          else if (Cp >= $D800) and (Cp <= $DFFF) then
            Cp := $FFFD;
          {$ENDIF}
          PutCp(Cp);
          Continue;
        end;
    else
      Exit;
    end;
    Inc(i, 2);
  end;
  SetLength(Buf, Len);
  V := Buf;
  R.P := Stop + 1;
  Result := True;
end;

function TvNumChar(C: Char): Boolean;
begin
  Result := ((C >= '0') and (C <= '9')) or (C = '.') or (C = 'e') or
    (C = 'E') or (C = '+') or (C = '-');
end;

function TvCloses(Kind: TTvKind; C: Char): Boolean;
begin
  Result := ((Kind = tkObj) and (C = '}')) or ((Kind = tkArr) and (C = ']'));
end;

function TvReadValue(var R: TTvReader): TTvNode;
var
  Start: Integer;
  Key, V: string;
  Kid: TTvNode;
  Digits, Ok: Boolean;
begin
  Result := nil;
  TvSkipWs(R);
  if (R.P > Length(R.S)) or (R.Depth > 200) then
    Exit;
  case R.S[R.P] of
    '{', '[':
      begin
        if R.S[R.P] = '{' then
          Result := TTvNode.Create(tkObj, '')
        else
          Result := TTvNode.Create(tkArr, '');
        Inc(R.P);
        Inc(R.Depth);
        TvSkipWs(R);
        if (R.P <= Length(R.S)) and TvCloses(Result.Kind, R.S[R.P]) then
        begin
          Inc(R.P);
          Dec(R.Depth);
          Exit;
        end;
        Ok := False;
        while True do
        begin
          Key := '';
          if Result.Kind = tkObj then
          begin
            TvSkipWs(R);
            if (R.P > Length(R.S)) or (R.S[R.P] <> '"') or
               not TvReadString(R, Key) then
              Break;
            TvSkipWs(R);
            if (R.P > Length(R.S)) or (R.S[R.P] <> ':') then
              Break;
            Inc(R.P);
          end;
          Kid := TvReadValue(R);
          if Kid = nil then
            Break;
          Result.Add(Key, Kid);
          TvSkipWs(R);
          if R.P > Length(R.S) then
            Break;
          if R.S[R.P] = ',' then
          begin
            Inc(R.P);
            Continue;
          end;
          if TvCloses(Result.Kind, R.S[R.P]) then
          begin
            Inc(R.P);
            Ok := True;
          end;
          Break;
        end;
        Dec(R.Depth);
        if not Ok then
          FreeAndNil(Result);
      end;
    '"':
      if TvReadString(R, V) then
        Result := TTvNode.Create(tkStr, V);
    't', 'f', 'n':
      if Copy(R.S, R.P, 4) = 'true' then
      begin
        Result := TTvNode.Create(tkBool, 'true');
        Inc(R.P, 4);
      end
      else if Copy(R.S, R.P, 5) = 'false' then
      begin
        Result := TTvNode.Create(tkBool, 'false');
        Inc(R.P, 5);
      end
      else if Copy(R.S, R.P, 4) = 'null' then
      begin
        Result := TTvNode.Create(tkNull, 'null');
        Inc(R.P, 4);
      end;
  else
    begin
      Start := R.P;
      Digits := False;
      while (R.P <= Length(R.S)) and TvNumChar(R.S[R.P]) do
      begin
        if (R.S[R.P] >= '0') and (R.S[R.P] <= '9') then
          Digits := True;
        Inc(R.P);
      end;
      if Digits then
        Result := TTvNode.Create(tkNum, Copy(R.S, Start, R.P - Start));
    end;
  end;
end;

{ The value when the text is one JSON object or list (and nothing after
  it); nil for anything else. }
function TvParseText(const S: string): TTvNode;
var
  R: TTvReader;
begin
  Result := nil;
  R.S := S;
  R.P := 1;
  R.Depth := 0;
  TvSkipWs(R);
  if (R.P > Length(S)) or ((S[R.P] <> '{') and (S[R.P] <> '[')) then
    Exit;
  Result := TvReadValue(R);
  if Result = nil then
    Exit;
  TvSkipWs(R);
  if R.P <= Length(S) then
    FreeAndNil(Result);
end;

function TvIsMcpType(const T: string): Boolean;
begin
  Result := (T = 'text') or (T = 'image') or (T = 'audio') or
    (T = 'resource') or (T = 'resource_link');
end;

(* An MCP tool result: {"content": [{"type": "text", ...}, ...]} and only
   the keys the protocol puts beside it. *)
function TvIsMcp(N: TTvNode): Boolean;
var
  i: Integer;
  C, T: TTvNode;
begin
  Result := False;
  if N.Kind <> tkObj then
    Exit;
  for i := 0 to N.Count - 1 do
    if (N.Keys[i] <> 'content') and (N.Keys[i] <> 'isError') and
       (N.Keys[i] <> 'structuredContent') and (N.Keys[i] <> '_meta') then
      Exit;
  C := N.Find('content');
  if (C = nil) or (C.Kind <> tkArr) or (C.Count = 0) then
    Exit;
  for i := 0 to C.Count - 1 do
  begin
    if C.Kids[i].Kind <> tkObj then
      Exit;
    T := C.Kids[i].Find('type');
    if (T = nil) or (T.Kind <> tkStr) or not TvIsMcpType(T.Text) then
      Exit;
  end;
  Result := True;
end;

function TvMimeOk(const M: string): Boolean;
var
  i: Integer;
  C: Char;
begin
  Result := False;
  if (Length(M) <= 6) or (LowerCase(Copy(M, 1, 6)) <> 'image/') then
    Exit;
  for i := 7 to Length(M) do
  begin
    C := M[i];
    if not (((C >= 'a') and (C <= 'z')) or ((C >= 'A') and (C <= 'Z')) or
            ((C >= '0') and (C <= '9')) or (C = '.') or (C = '+') or
            (C = '-')) then
      Exit;
  end;
  Result := True;
end;

function TvStrField(N: TTvNode; const Key: string): TTvNode;
begin
  Result := N.Find(Key);
  if (Result <> nil) and (Result.Kind <> tkStr) then
    Result := nil;
end;

function TvUnwrap(N: TTvNode; Depth: Integer): TTvNode; forward;

{ An MCP result as what it holds. Frees N. }
function TvUnwrapMcp(N: TTvNode; Depth: Integer): TTvNode;
var
  C, It, F, Held, Part: TTvNode;
  i, Sc: Integer;
  T, Txt: string;
  IsErr: Boolean;
begin
  C := N.Find('content');
  Held := TTvNode.Create(tkArr, '');
  for i := 0 to C.Count - 1 do
  begin
    It := C.Kids[i];
    T := It.Find('type').Text;
    if T = 'text' then
    begin
      F := It.Find('text');
      Txt := '';
      if (F <> nil) and (F.Kind in [tkStr, tkNum, tkBool]) then
        Txt := F.Text;
      Part := TvUnwrap(TTvNode.Create(tkStr, Txt), Depth + 1);
    end
    else if (T = 'image') and (TvStrField(It, 'data') <> nil) then
    begin
      F := TvStrField(It, 'mimeType');
      if (F <> nil) and TvMimeOk(F.Text) then
        Txt := F.Text
      else
        Txt := 'image/png';
      Part := TTvNode.Create(tkImg, 'data:' + Txt + ';base64,' +
        TvStrField(It, 'data').Text);
    end
    else if (T = 'resource_link') and (TvStrField(It, 'uri') <> nil) then
      Part := TTvNode.Create(tkStr, TvStrField(It, 'uri').Text)
    else
      Part := TvUnwrap(C.Take(i), Depth + 1);
    Held.Add('', Part);
  end;
  if Held.Count = 1 then
  begin
    Part := Held.Take(0);
    Held.Free;
    Held := Part;
  end;
  F := N.Find('isError');
  IsErr := (F <> nil) and (F.Kind = tkBool) and (F.Text = 'true');
  Sc := N.IndexOf('structuredContent');
  if not IsErr and (Sc < 0) then
    Result := Held
  else
  begin
    Result := TTvNode.Create(tkObj, '');
    if IsErr then
      Result.Add('isError', TTvNode.Create(tkBool, 'true'));
    Result.Add('content', Held);
    if Sc >= 0 then
      Result.Add('structuredContent', TvUnwrap(N.Take(Sc), Depth + 1));
  end;
  N.Free;
end;

{ N with what is packed into it taken out: a string that is a JSON object
  or list becomes that value, an MCP result what it holds. Returns what
  takes N's place: N itself, or N freed and its replacement. }
function TvUnwrap(N: TTvNode; Depth: Integer): TTvNode;
var
  P: TTvNode;
  i: Integer;
begin
  Result := N;
  if Depth > 8 then
    Exit;
  case N.Kind of
    tkStr:
      begin
        P := TvParseText(N.Text);
        if P <> nil then
        begin
          N.Free;
          Result := TvUnwrap(P, Depth + 1);
        end;
      end;
    tkObj, tkArr:
      if TvIsMcp(N) then
        Result := TvUnwrapMcp(N, Depth)
      else
        for i := 0 to N.Count - 1 do
          N.Kids[i] := TvUnwrap(N.Kids[i], Depth + 1);
  end;
end;

function StripAnsiText(const S: string): string;
var
  i, j, Len: Integer;
begin
  if Pos(#27, S) = 0 then
    Exit(S);
  SetLength(Result, Length(S));
  Len := 0;
  i := 1;
  while i <= Length(S) do
  begin
    if (S[i] = #27) and (i < Length(S)) and (S[i + 1] = '[') then
    begin
      j := i + 2;
      while (j <= Length(S)) and (((S[j] >= '0') and (S[j] <= '9')) or
            (S[j] = ';') or (S[j] = '?')) do
        Inc(j);
      if (j <= Length(S)) and (((S[j] >= 'A') and (S[j] <= 'Z')) or
         ((S[j] >= 'a') and (S[j] <= 'z'))) then
      begin
        i := j + 1;
        Continue;
      end;
    end;
    Inc(Len);
    Result[Len] := S[i];
    Inc(i);
  end;
  SetLength(Result, Len);
end;

function TvUrlChar(C: Char): Boolean;
begin
  Result := (C > ' ') and (C <> '"') and (C <> '''') and (C <> '<') and
    (C <> '>');
end;

function TvIsUrl(const S: string): Boolean;
var
  i: Integer;
begin
  Result := False;
  if not (SameText(Copy(S, 1, 7), 'http://') or
          SameText(Copy(S, 1, 8), 'https://')) or (Length(S) <= 8) then
    Exit;
  for i := 1 to Length(S) do
    if not TvUrlChar(S[i]) then
      Exit;
  Result := True;
end;

{ Whether a key names a picture: cover, coverUrl, image_url, thumbnails,
  og:image, art -- a word of it starts with one of the names ("art"
  whole, so start and part are not). }
function TvPictureKey(const Key: string): Boolean;
const
  Hints: array[0..13] of string = ('cover', 'image', 'img', 'thumb', 'icon',
    'avatar', 'picture', 'photo', 'poster', 'logo', 'banner', 'sprite',
    'artwork', 'screenshot');
var
  i, Start, h: Integer;
  W: string;
  C, Prev: Char;
begin
  Result := False;
  Start := 1;
  for i := 1 to Length(Key) + 1 do
  begin
    if i <= Length(Key) then
    begin
      C := Key[i];
      if i > 1 then
        Prev := Key[i - 1]
      else
        Prev := ' ';
      { a word ends before a character that is no letter or digit, and
        before a capital that follows a small letter (coverUrl) }
      if (((C >= 'a') and (C <= 'z')) or ((C >= '0') and (C <= '9')) or
          ((C >= 'A') and (C <= 'Z'))) and
         not ((C >= 'A') and (C <= 'Z') and (Prev >= 'a') and (Prev <= 'z')) then
        Continue;
    end;
    W := LowerCase(Copy(Key, Start, i - Start));
    if W = 'art' then
      Exit(True);
    for h := 0 to High(Hints) do
      if Copy(W, 1, Length(Hints[h])) = Hints[h] then
        Exit(True);
    if (i <= Length(Key)) and (Key[i] >= 'A') and (Key[i] <= 'Z') then
      Start := i
    else
      Start := i + 1;
  end;
end;

function ToolImageUrl(const Url, Key: string): Boolean;
var
  Path, Ext: string;
  i, Dot: Integer;
begin
  Result := False;
  if not TvIsUrl(Url) then
    Exit;
  { the path: after the host, before ? or # }
  Path := Copy(Url, Pos('//', Url) + 2, MaxInt);
  i := Pos('/', Path);
  if i = 0 then
    Path := ''
  else
    Path := Copy(Path, i, MaxInt);
  for i := 1 to Length(Path) do
    if (Path[i] = '?') or (Path[i] = '#') then
    begin
      Path := Copy(Path, 1, i - 1);
      Break;
    end;
  { its last segment's extension }
  i := Length(Path);
  while (i > 0) and (Path[i] <> '/') do
    Dec(i);
  Path := Copy(Path, i + 1, MaxInt);
  Dot := 0;
  for i := Length(Path) downto 1 do
    if Path[i] = '.' then
    begin
      Dot := i;
      Break;
    end;
  if Dot > 0 then
  begin
    Ext := LowerCase(Copy(Path, Dot + 1, MaxInt));
    Exit((Ext = 'png') or (Ext = 'jpg') or (Ext = 'jpeg') or (Ext = 'gif') or
      (Ext = 'webp') or (Ext = 'bmp'));
  end;
  Result := TvPictureKey(Key);
end;

procedure TvLine(var O: TTvOut; const S: string);
begin
  if O.N = Length(O.Lines) then
    SetLength(O.Lines, O.N * 2 + 16);
  O.Lines[O.N] := S;
  Inc(O.N);
end;

procedure TvImage(var O: TTvOut; const Src: string);
var
  i: Integer;
begin
  if O.NImg >= TV_MAX_IMAGES then
    Exit;
  for i := 0 to O.NImg - 1 do
    if O.Images[i] = Src then
      Exit;
  SetLength(O.Images, O.NImg + 1);
  O.Images[O.NImg] := Src;
  Inc(O.NImg);
end;

{ data:image/png;base64,... (no SVG: Studio cannot draw it) }
function TvIsDataImage(const S: string): Boolean;
var
  Semi: Integer;
begin
  Result := False;
  if Copy(S, 1, 11) <> 'data:image/' then
    Exit;
  Semi := Pos(';base64,', S);
  Result := (Semi > 6) and TvMimeOk(Copy(S, 6, Semi - 6)) and
    (Pos('svg', LowerCase(Copy(S, 6, Semi - 6))) = 0);
end;

{ S cut at TV_MAX_STR, not inside a character; More gets how many
  characters were left out. }
function TvCut(const S: string; out More: Integer): string;
var
  N: Integer;
begin
  More := 0;
  if Length(S) <= TV_MAX_STR then
    Exit(S);
  N := TV_MAX_STR;
  {$IFDEF FPC}
  while (N > 0) and ((Ord(S[N + 1]) and $C0) = $80) do
    Dec(N);
  {$ELSE}
  if (Ord(S[N]) >= $D800) and (Ord(S[N]) <= $DBFF) then
    Dec(N);
  {$ENDIF}
  More := Length(S) - N;
  Result := Copy(S, 1, N);
end;

function TvMoreChars(More: Integer): string;
begin
  Result := TEXT_ELLIPSIS + ' ' + GroupThousands(More) +
    ' more characters (Raw has them all)';
end;

{ The http(s) URLs in plain text that are pictures, an image each. A URL
  ends where the chat's links end: trailing . , ; : ! ? * _ ~ are the
  sentence's, not the address's. }
procedure TvTextImages(var O: TTvOut; const S: string);
var
  i, j: Integer;
  U: string;
begin
  i := 1;
  while (i <= Length(S)) and (O.NImg < TV_MAX_IMAGES) do
  begin
    if ((S[i] = 'h') or (S[i] = 'H')) and
       (SameText(Copy(S, i, 7), 'http://') or
        SameText(Copy(S, i, 8), 'https://')) then
    begin
      j := i;
      while (j <= Length(S)) and TvUrlChar(S[j]) and (S[j] <> ')') and
            (S[j] <> ']') do
        Inc(j);
      U := Copy(S, i, j - i);
      while (U <> '') and (Pos(U[Length(U)], '.,;:!?*_~') > 0) do
        SetLength(U, Length(U) - 1);
      if ToolImageUrl(U, '') then
        TvImage(O, U);
      i := j;
    end
    else
      Inc(i);
  end;
end;

function TvIsBlock(const S: string): Boolean;
begin
  Result := (Length(S) > 160) or (Pos(#10, S) > 0) or (Pos(#13, S) > 0);
end;

function TvIsCodeKey(const K: string): Boolean;
var
  L: string;
begin
  L := LowerCase(K);
  Result := (L = 'code') or (L = 'script') or (L = 'command') or
    (L = 'cmd') or (L = 'source') or (L = 'body');
end;

{ The language an object names (lang, else language); '' if none. }
function TvLangOf(N: TTvNode): string;
var
  F: TTvNode;
begin
  Result := '';
  F := TvStrField(N, 'lang');
  if F = nil then
    F := TvStrField(N, 'language');
  if F <> nil then
    Result := F.Text;
end;

{ Whether the object's lang labels one of its blocks, and so is not shown
  again as a member of its own. }
function TvLabelsBlock(N: TTvNode): Boolean;
var
  i: Integer;
begin
  Result := False;
  for i := 0 to N.Count - 1 do
    if TvIsCodeKey(N.Keys[i]) and (N.Kids[i].Kind = tkStr) and
       TvIsBlock(N.Kids[i].Text) then
      Exit(True);
end;

function TvLeafText(N: TTvNode): string;
begin
  if (N.Kind = tkStr) and (N.Text = '') then
    Result := '""'
  else
    Result := N.Text;
end;

{ A short list of plain values, "[1, 2, three]"; '' when it is not one. }
function TvInlineList(N: TTvNode): string;
var
  i: Integer;
  K: TTvNode;
begin
  Result := '';
  if (N.Kind <> tkArr) or (N.Count = 0) or (N.Count > 12) then
    Exit;
  for i := 0 to N.Count - 1 do
  begin
    K := N.Kids[i];
    if not ((K.Kind in [tkNum, tkBool]) or
            ((K.Kind = tkStr) and (Length(K.Text) <= 40) and
             not TvIsBlock(K.Text) and not TvIsUrl(K.Text) and
             not TvIsDataImage(K.Text))) then
      Exit('');
    if i > 0 then
      Result := Result + ', ';
    Result := Result + TvLeafText(K);
  end;
  Result := '[' + Result + ']';
end;

function TvItems(N: Integer): string;
begin
  if N = 1 then
    Result := '1 item'
  else
    Result := GroupThousands(N) + ' items';
end;

procedure TvKids(var O: TTvOut; N: TTvNode; Indent: Integer;
  const Lang, NKey: string); forward;

{ One member, after Indent spaces: "key: value" in an object, "- value" in
  a list. PKey is the key of the container it is in, so thumbnails[] and
  images[].url count as pictures by name too. }
procedure TvMember(var O: TTvOut; const Key: string; InList: Boolean;
  V: TTvNode; Indent: Integer; const Lang, PKey: string);
var
  Lead, Pad, Cut, Hint: string;
  More, i, Start, First: Integer;
begin
  Pad := StringOfChar(' ', Indent);
  if InList then
  begin
    Lead := '-';
    Hint := PKey;
  end
  else
  begin
    Lead := Key + ':';
    Hint := Key + ' ' + PKey;
  end;
  case V.Kind of
    tkImg:
      begin
        TvLine(O, Pad + Lead + ' (picture)');
        TvImage(O, V.Text);
      end;
    tkStr:
      if TvIsDataImage(V.Text) then
      begin
        TvLine(O, Pad + Lead + ' (picture)');
        TvImage(O, V.Text);
      end
      else if TvIsUrl(V.Text) then
      begin
        { a URL is one line however long, and a picture by its key however
          long: a signed CDN address under coverUrl runs past 160 }
        TvLine(O, Pad + Lead + ' ' + V.Text);
        if O.IsResult and ToolImageUrl(V.Text, Hint) then
          TvImage(O, V.Text);
      end
      else if TvIsBlock(V.Text) then
      begin
        if not InList and (Lang <> '') and TvIsCodeKey(Key) then
          Lead := Key + ' (' + Lang + '):';
        TvLine(O, Pad + Lead);
        Cut := TvCut(V.Text, More);
        Cut := StringReplace(Cut, #13#10, #10, [rfReplaceAll]);
        Cut := StringReplace(Cut, #13, #10, [rfReplaceAll]);
        if (More = 0) and (Cut <> '') and (Cut[Length(Cut)] = #10) then
          SetLength(Cut, Length(Cut) - 1);
        Start := 1;
        for i := 1 to Length(Cut) + 1 do
          if (i > Length(Cut)) or (Cut[i] = #10) then
          begin
            TvLine(O, Pad + '  ' + G_BAR + ' ' + Copy(Cut, Start, i - Start));
            Start := i + 1;
          end;
        if More > 0 then
          TvLine(O, Pad + '  ' + TvMoreChars(More));
        if O.IsResult then
          TvTextImages(O, V.Text);
      end
      else
      begin
        TvLine(O, Pad + Lead + ' ' + TvLeafText(V));
        if O.IsResult then
          TvTextImages(O, V.Text);
      end;
    tkArr, tkObj:
      if V.Count = 0 then
      begin
        if V.Kind = tkArr then
          TvLine(O, Pad + Lead + ' []')
        else
          TvLine(O, Pad + Lead + ' {}');
      end
      else if TvInlineList(V) <> '' then
        TvLine(O, Pad + Lead + ' ' + TvInlineList(V))
      else if Indent div 2 >= TV_MAX_DEPTH then
        { each level is a call and two more spaces a line: nesting past
          this is noted, not laid out }
        TvLine(O, Pad + Lead + ' ' + TEXT_ELLIPSIS + ' nested deeper (Raw has it)')
      else if (V.Kind = tkObj) and InList then
      begin
        { "- id: 1", the rest of the object under it }
        First := O.N;
        TvKids(O, V, Indent + 2, Lang, PKey);
        if First < O.N then
          O.Lines[First] := Pad + '- ' + Copy(O.Lines[First], Indent + 3, MaxInt);
      end
      else
      begin
        if V.Kind = tkArr then
          TvLine(O, Pad + Lead + ' ' + TvItems(V.Count))
        else
          TvLine(O, Pad + Lead);
        if InList then
          TvKids(O, V, Indent + 2, Lang, PKey)
        else
          TvKids(O, V, Indent + 2, Lang, Key);
      end;
  else
    TvLine(O, Pad + Lead + ' ' + TvLeafText(V));
  end;
end;

procedure TvKids(var O: TTvOut; N: TTvNode; Indent: Integer;
  const Lang, NKey: string);
var
  i, Shown: Integer;
  SubLang: string;
  SkipLang: Boolean;
begin
  SubLang := Lang;
  SkipLang := False;
  if N.Kind = tkObj then
  begin
    if TvLangOf(N) <> '' then
      SubLang := TvLangOf(N);
    SkipLang := TvLabelsBlock(N);
  end;
  Shown := 0;
  for i := 0 to N.Count - 1 do
  begin
    if SkipLang and ((N.Keys[i] = 'lang') or (N.Keys[i] = 'language')) and
       (N.Kids[i].Kind = tkStr) then
      Continue;
    if Shown >= TV_MAX_ITEMS then
    begin
      TvLine(O, StringOfChar(' ', Indent) + TEXT_ELLIPSIS + ' ' +
        GroupThousands(N.Count - i) + ' more (Raw has them all)');
      Break;
    end;
    TvMember(O, N.Keys[i], N.Kind = tkArr, N.Kids[i], Indent, SubLang, NKey);
    Inc(Shown);
  end;
end;

function TvJoin(const O: TTvOut): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to O.N - 1 do
  begin
    if i > 0 then
      Result := Result + sLineBreak;
    Result := Result + O.Lines[i];
  end;
end;

{ S's first N characters, not ending inside one }
function TvCutAt(const S: string; N: Integer): string;
begin
  if Length(S) <= N then
    Exit(S);
  {$IFDEF FPC}
  while (N > 0) and ((Ord(S[N + 1]) and $C0) = $80) do
    Dec(N);
  {$ELSE}
  if (Ord(S[N]) >= $D800) and (Ord(S[N]) <= $DBFF) then
    Dec(N);
  {$ENDIF}
  Result := Copy(S, 1, N);
end;
function ToolCallHeader(const Name, Args: string): string;
const
  ARGS_MAX = 140;
  VALUE_MAX = 60;
var
  Root, V: TTvNode;
  A, Part, FirstLong: string;
  i: Integer;
begin
  A := '';
  Root := nil;
  if Length(Args) <= TV_MAX_TREE then
    Root := TvParseText(Args);
  try
    if (Root <> nil) and (Root.Kind = tkObj) then
    begin
      FirstLong := '';
      for i := 0 to Root.Count - 1 do
      begin
        V := Root.Kids[i];
        Part := '';
        case V.Kind of
          tkStr:
            if (Length(V.Text) <= VALUE_MAX) and not TvIsBlock(V.Text) then
              Part := TvLeafText(V);
          tkNum, tkBool, tkNull:
            Part := V.Text;
          tkArr:
            if (TvInlineList(V) <> '') and (Length(TvInlineList(V)) <= VALUE_MAX) then
              Part := TvInlineList(V)
            else if V.Count = 0 then
              Part := '[]';
          tkObj:
            if V.Count = 0 then
              Part := '{}';
        end;
        if Part = '' then
        begin
          if FirstLong = '' then
            FirstLong := Root.Keys[i] + '=' + TEXT_ELLIPSIS;
          Continue;
        end;
        if A <> '' then
          A := A + ', ';
        A := A + Root.Keys[i] + '=' + Part;
      end;
      if A = '' then
        A := FirstLong;
    end
    else
    begin
      A := StringReplace(Args, #13, ' ', [rfReplaceAll]);
      A := StringReplace(A, #10, ' ', [rfReplaceAll]);
      A := Trim(StringReplace(A, #9, ' ', [rfReplaceAll]));
      while Pos('  ', A) > 0 do
        A := StringReplace(A, '  ', ' ', [rfReplaceAll]);
    end;
  finally
    Root.Free;
  end;
  if Length(A) > ARGS_MAX then
    A := TvCutAt(A, ARGS_MAX - 1) + TEXT_ELLIPSIS;
  Result := Name + '(' + A + ')';
end;

function ToolPartView(const RawText: string; Kind: TToolPartKind): TToolPartView;
var
  Root: TTvNode;
  O: TTvOut;
  More: Integer;
begin
  Result.Raw := StripAnsiText(RawText);
  Result.Text := Result.Raw;
  Result.Drawn := False;
  Result.Images := nil;
  if Kind = tpError then
    Exit;
  O.Lines := nil;
  O.N := 0;
  O.Images := nil;
  O.NImg := 0;
  O.IsResult := Kind = tpResult;
  if Length(Result.Raw) > TV_MAX_TREE then
    Exit;
  Root := TvParseText(Result.Raw);
  if Root = nil then
  begin
    if O.IsResult then
      TvTextImages(O, Result.Raw);
    Result.Images := O.Images;
    Exit;
  end;
  Root := TvUnwrap(Root, 0);
  try
    case Root.Kind of
      tkStr:
        begin
          Result.Text := TvCut(Root.Text, More);
          if More > 0 then
            Result.Text := Result.Text + sLineBreak + TvMoreChars(More);
          Result.Drawn := True;
          if TvIsDataImage(Root.Text) then
          begin
            Result.Text := '(picture)';
            TvImage(O, Root.Text);
          end
          else if O.IsResult then
            TvTextImages(O, Root.Text);
        end;
      tkImg:
        begin
          Result.Text := '(picture)';
          Result.Drawn := True;
          TvImage(O, Root.Text);
        end;
      tkObj, tkArr:
        if Root.Count > 0 then
        begin
          TvKids(O, Root, 0, '', '');
          Result.Text := TvJoin(O);
          Result.Drawn := True;
        end;
    else
      begin
        Result.Text := Root.Text;
        Result.Drawn := True;
      end;
    end;
    Result.Images := O.Images;
  finally
    Root.Free;
  end;
end;

{ ---- Setup ---- }

function SetupStepName(Step: Integer): string;
begin
  case Step of
    SETUP_PROVIDER: Result := 'Provider and model';
    SETUP_PROFILE:  Result := 'Profile';
    SETUP_MCP:      Result := 'MCP servers';
    SETUP_MEMORY:   Result := 'Memory';
    SETUP_VOICE:    Result := 'Voice';
    SETUP_SAFETY:   Result := 'Safety';
    SETUP_DONE:     Result := 'Done';
  else
    Result := '';
  end;
end;

function SetupStepCaption(Step: Integer): string;
begin
  Result := 'Step ' + IntToStr(Step + 1) + ' of ' + IntToStr(SETUP_STEPS) + ': ' +
    SetupStepName(Step);
end;

function SetupStepText(Step: Integer): string;
begin
  case Step of
    SETUP_PROVIDER: Result :=
      'Pick the provider PasClaw calls and add its key, then its model and, ' +
      'if you like, a cheaper second model for simple turns. Saved straight ' +
      'to the gateway, no restart needed.';
    SETUP_PROFILE: Result :=
      'A profile sets many options at once. Stock is what PasClaw ships ' +
      'with: the defaults its benchmark runs settled on, the same as no ' +
      'profile.';
    SETUP_MCP: Result :=
      'MCP servers give the agent more tools. The MCP tab lists the ' +
      'pasclaw.dev directory: add any you want, then come back here.';
    SETUP_MEMORY: Result :=
      'Optional: local memory search lets the agent recall past notes and ' +
      'files by meaning - on-device embeddings, nothing leaves the host. ' +
      'Reranking sharpens the results.';
    SETUP_VOICE: Result :=
      'Optional: the Speak and Mic buttons in the chat. Voice setup opens ' +
      'in the browser: pick a voice engine and a speech-to-text engine, ' +
      'download a voice or a speech model that runs on the PasClaw machine, ' +
      'and hear a test. Come back here when it is saved.';
    SETUP_SAFETY: Result :=
      'Where the agent''s commands run, and what it keeps and does in the ' +
      'background.';
    SETUP_DONE: Result := 'You''re set.';
  else
    Result := '';
  end;
end;

function SetupLookup(const Path: string; const Paths, Vals: TTextArray;
  out Val: string): Boolean;
var
  i: Integer;
begin
  Val := '';
  for i := High(Paths) downto 0 do      { a later layer wins }
    if Paths[i] = Path then
    begin
      if i <= High(Vals) then Val := Vals[i];
      Exit(True);
    end;
  Result := False;
end;

function SetupEffective(const Path: string; const FilePaths, FileVals,
  ProfPaths, ProfVals: TTextArray; const Default: string): string;
begin
  if SetupLookup(Path, FilePaths, FileVals, Result) then Exit;
  if SetupLookup(Path, ProfPaths, ProfVals, Result) then Exit;
  Result := Default;
end;

function SetupKeptFromReset(const Path: string): Boolean;
begin
  Result := (Copy(Path, 1, 12) = 'auto_router.') or (Copy(Path, 1, 8) = 'gateway.') or
    (Path = 'default_provider') or (Path = 'default_model');
end;

function SetupConflicts(const ProfPaths, ProfVals, FilePaths,
  FileVals: TTextArray): TTextArray;
var
  i, n: Integer;
  Mine, Theirs: string;
  Seen: TTextArray;
  j: Integer;
  Dup: Boolean;
begin
  SetLength(Result, 0);
  SetLength(Seen, 0);
  for i := 0 to High(ProfPaths) do
  begin
    if SetupKeptFromReset(ProfPaths[i]) then Continue;
    Dup := False;
    for j := 0 to High(Seen) do
      if Seen[j] = ProfPaths[i] then begin Dup := True; Break; end;
    if Dup then Continue;
    n := Length(Seen); SetLength(Seen, n + 1); Seen[n] := ProfPaths[i];
    if not SetupLookup(ProfPaths[i], ProfPaths, ProfVals, Theirs) then Continue;
    if not SetupLookup(ProfPaths[i], FilePaths, FileVals, Mine) then Continue;
    if (Copy(TrimLeft(Mine), 1, 1) = '[') or (Copy(TrimLeft(Theirs), 1, 1) = '[') then Continue;
    if Mine = Theirs then Continue;
    n := Length(Result); SetLength(Result, n + 1); Result[n] := ProfPaths[i];
  end;
end;

function SetupProfileText(const Name, Description: string): string;
begin
  if Name = 'stock' then
    Result := 'stock (recommended): what PasClaw ships with, the defaults its ' +
      'benchmark runs settled on. The same as no profile.'
  else if Name = '' then
    Result := 'No profile: set each option yourself in Settings > Advanced.'
  else if Description <> '' then
    Result := Name + ': ' + Description
  else
    Result := Name;
end;

function SetupSetsText(const ProfPaths, ProfVals, FilePaths, FileVals,
  Conflicts: TTextArray): string;
var
  i, j, Count: Integer;
  V, Mine: string;
  Seen: TTextArray;
  Dup, Clash: Boolean;
begin
  Result := '';
  Count := 0;
  SetLength(Seen, 0);
  for i := 0 to High(ProfPaths) do
  begin
    Dup := False;
    for j := 0 to High(Seen) do
      if Seen[j] = ProfPaths[i] then begin Dup := True; Break; end;
    if Dup then Continue;
    SetLength(Seen, Length(Seen) + 1); Seen[High(Seen)] := ProfPaths[i];
    SetupLookup(ProfPaths[i], ProfPaths, ProfVals, V);
    Clash := False;
    for j := 0 to High(Conflicts) do
      if Conflicts[j] = ProfPaths[i] then begin Clash := True; Break; end;
    if Result <> '' then Result := Result + ', ';
    Result := Result + ProfPaths[i] + ' = ' + V;
    if Clash and SetupLookup(ProfPaths[i], FilePaths, FileVals, Mine) then
      Result := Result + ' (config.json: ' + Mine + ')';
    Inc(Count);
  end;
  if Count > 0 then
    Result := 'Sets ' + IntToStr(Count) + ': ' + Result;
end;

function SetupClashText(const Name: string; const ProfPaths, ProfVals,
  FilePaths, FileVals, Conflicts: TTextArray): string;
var
  i: Integer;
  Mine, Theirs: string;
begin
  Result := '';
  for i := 0 to High(Conflicts) do
  begin
    SetupLookup(Conflicts[i], FilePaths, FileVals, Mine);
    SetupLookup(Conflicts[i], ProfPaths, ProfVals, Theirs);
    if Result <> '' then Result := Result + ', ';
    Result := Result + Conflicts[i] + ' ' + Mine + ' (' + Name + ': ' + Theirs + ')';
  end;
  if Result <> '' then
    Result := 'config.json sets ' + IntToStr(Length(Conflicts)) +
      ' of these its own way, and config.json wins over a profile: ' + Result + '.';
end;

function SetupDoneText(const Lines: TTextArray; Recorded, Restart: Boolean): string;
var
  i: Integer;
begin
  if Length(Lines) = 0 then
    Result := 'Nothing was changed here. Settings has every option, and /onboard opens this again.'
  else
  begin
    Result := 'Saved to config.json:';
    for i := 0 to High(Lines) do
      Result := Result + #10 + '- ' + Lines[i];
  end;
  if Restart then
    Result := Result + #10#10 + 'The provider, model and MCP servers are in use now. ' +
      'The profile and the other settings apply when the gateway next starts.';
  if Recorded then
    Result := Result + #10#10 + 'Setup is recorded as done in config.json, for the ' +
      'CLI, the web UI and the desktops too: none of them opens it again on its own.';
end;

function SetupShowValue(const JsonValue: string): string;
begin
  if JsonValue = 'true' then Result := 'on'
  else if JsonValue = 'false' then Result := 'off'
  else Result := SetupJsonText(JsonValue);
end;

function SetupJsonText(const JsonValue: string): string;
var
  S: string;
begin
  S := Trim(JsonValue);
  if (Length(S) >= 2) and (S[1] = '"') and (S[Length(S)] = '"') then
    Result := JsonUnescapeText(Copy(S, 2, Length(S) - 2))
  else
    Result := S;
end;

function ModelSmallScore(const Id: string): Integer;
const
  SmallWords: array[0..7] of string =
    ('lite', 'mini', 'haiku', 'flash', 'small', 'nano', 'tiny', 'fast');
var
  I, J: Integer;
  Part: string;
  C: Char;
  procedure Take;
  var
    K: Integer;
  begin
    for K := Low(SmallWords) to High(SmallWords) do
      if Part = SmallWords[K] then
      begin
        Inc(Result);
        Break;
      end;
    Part := '';
  end;
begin
  Result := 0;
  Part := '';
  J := Length(Id);
  for I := 1 to J do
  begin
    C := Id[I];
    if (C >= 'A') and (C <= 'Z') then
      Part := Part + Chr(Ord(C) + 32)
    else if (C >= 'a') and (C <= 'z') then
      Part := Part + C
    else
      Take;
  end;
  Take;
end;

function GuessSmallModel(const Ids: TTextArray; const Main: string): string;
var
  I, Score, Best: Integer;
  First: string;
begin
  Result := '';
  First := '';
  Best := 0;
  for I := 0 to High(Ids) do
  begin
    if (Ids[I] = '') or (Ids[I] = Main) then
      Continue;
    if First = '' then
      First := Ids[I];
    Score := ModelSmallScore(Ids[I]);
    if Score > Best then
    begin
      Best := Score;
      Result := Ids[I];
    end;
  end;
  if Result = '' then
    Result := First;
end;

{ ---- The thinking level ---------------------------------------------- }

function ThinkLevelNorm(const S: string): string;
var
  I: Integer;
  L: string;
begin
  Result := '';
  L := LowerCase(Trim(S));
  for I := 1 to High(THINK_LEVELS) do
    if L = THINK_LEVELS[I] then
      Exit(L);
end;

function ThinkLevelKnown(const S: string): Boolean;
var
  L: string;
begin
  L := LowerCase(Trim(S));
  Result := (ThinkLevelNorm(L) <> '') or (L = 'settings') or (L = 'inherit') or
    (L = 'auto');
end;

function ThinkLevelIndex(const Level: string): Integer;
var
  I: Integer;
  L: string;
begin
  Result := 0;
  L := ThinkLevelNorm(Level);
  for I := 1 to High(THINK_LEVELS) do
    if L = THINK_LEVELS[I] then
      Exit(I);
end;

function ThinkLevelTitle(const Level: string): string;
begin
  case ThinkLevelIndex(Level) of
    1: Result := 'Default';
    2: Result := 'Off';
    3: Result := 'Low';
    4: Result := 'Medium';
    5: Result := 'High';
  else
    Result := 'As in Settings';
  end;
end;

function ThinkLevelInForce(const ChatLevel, SettingsLevel: string): string;
begin
  Result := ThinkLevelNorm(ChatLevel);
  if Result = '' then
    Result := ThinkLevelNorm(SettingsLevel);
  if Result = '' then
    Result := 'default';
end;

function ThinkLevelDesc(const Level, SettingsLevel: string): string;
begin
  case ThinkLevelIndex(Level) of
    1: Result := 'The provider decides; nothing is asked of it';
    2: Result := 'No thinking, or the least the model takes';
    3: Result := 'A little thinking: quick, cheap';
    4: Result := 'Thinks before and between tool calls';
    5: Result := 'Thinks hardest: more tokens, more time';
  else
    Result := 'Settings says ' +
      LowerCase(ThinkLevelTitle(ThinkLevelInForce('', SettingsLevel))) +
      '; this chat follows it';
  end;
end;

function ThinkQuickLabel(const ChatLevel, SettingsLevel: string;
  Supported: Boolean): string;
begin
  if not Supported then
    Exit('No thinking');
  Result := ThinkLevelTitle(ThinkLevelInForce(ChatLevel, SettingsLevel));
end;

function ThinkUnsupportedText(const Model: string): string;
var
  M: string;
begin
  M := Trim(Model);
  if M = '' then
    M := 'this model';
  Result := 'A thinking level changes nothing with ' + M +
    ': the gateway has no thinking setting for this model, so it thinks as ' +
    'it does by default.';
end;

function ThinkQuickHint(const ChatLevel, SettingsLevel, Model: string;
  Supported: Boolean): string;
var
  Own, Cfg: string;
begin
  if not Supported then
    Exit(ThinkUnsupportedText(Model) + ' Pick another model to choose a level.');
  Own := ThinkLevelNorm(ChatLevel);
  Cfg := LowerCase(ThinkLevelTitle(ThinkLevelInForce('', SettingsLevel)));
  if Own <> '' then
    Result := 'Thinking: ' + LowerCase(ThinkLevelTitle(Own)) +
      ', for this chat. Settings says ' + Cfg + '.'
  else
    Result := 'Thinking: ' + Cfg + ', as in Settings.';
  Result := Result + ' How hard the model thinks before and between tool ' +
    'calls; higher levels cost more tokens and time. /think changes it too.';
end;

function ThinkLevelNext(const ChatLevel: string): string;
begin
  case ThinkLevelIndex(ChatLevel) of
    0: Result := 'off';
    2: Result := 'low';
    3: Result := 'medium';
    4: Result := 'high';
  else
    Result := '';   { from high, and from default: back to Settings }
  end;
end;

function ThinkParamsBit(const ChatLevel: string): string;
begin
  Result := ThinkLevelNorm(ChatLevel);
  if Result <> '' then
    Result := 'thinking ' + Result;
end;

function ThinkSetText(const ChatLevel, SettingsLevel: string): string;
begin
  if ThinkLevelNorm(ChatLevel) = '' then
    Result := 'thinking: as in Settings (' +
      LowerCase(ThinkLevelTitle(ThinkLevelInForce('', SettingsLevel))) + ')'
  else
    Result := 'thinking: ' + ThinkLevelNorm(ChatLevel) + ' for this chat';
end;

function ThinkStaleAfter(const Method, Endpoint: string; Ok: Boolean): Boolean;
var
  M, E: string;
  Q: Integer;
begin
  Result := False;
  if not Ok then
    Exit;
  M := UpperCase(Trim(Method));
  if (M = '') or (M = 'GET') or (M = 'HEAD') or (M = 'OPTIONS') then
    Exit;
  E := LowerCase(Trim(Endpoint));
  Q := Pos('?', E);
  if Q > 0 then
    E := Copy(E, 1, Q - 1);
  Result := (E = '/v1/config') or (Copy(E, 1, 11) = '/v1/config/') or
    (Copy(E, 1, 11) = '/v1/profile');
end;

function ThinkAnswerApplies(Seq, Latest: Integer): Boolean;
begin
  Result := Seq = Latest;
end;

function ThinkQuickFit(ModelW, Spare, IconW, LabelW, Gap: Integer): TThinkQuickFit;
begin
  Result.Shape := tqHidden;
  Result.ModelW := ModelW;
  if Result.ModelW < 0 then
    Result.ModelW := 0;
  if IconW <= 0 then
    Exit;
  if Gap < 0 then
    Gap := 0;
  if ModelW > 0 then
  begin
    if (LabelW > 0) and (ModelW - (Gap + IconW + LabelW) >= THINK_MODEL_KEEP) then
    begin
      Result.Shape := tqLabel;
      Result.ModelW := ModelW - (Gap + IconW + LabelW);
    end
    else if ModelW - (Gap + IconW) >= THINK_MODEL_MIN then
    begin
      Result.Shape := tqIcon;
      Result.ModelW := ModelW - (Gap + IconW);
    end
    else if ModelW >= IconW then
    begin
      { no room for both: the sign, in the model box's place }
      Result.Shape := tqIcon;
      Result.ModelW := 0;
    end;
  end
  else if Spare >= Gap + IconW then
    Result.Shape := tqIcon;
end;

{ ---- The mini bar ---------------------------------------------------- }

const
{$IFDEF FPC}
  MINI_CALL = #$E2#$8F#$BA;     { U+23FA, a tool call's line }
  MINI_RESULT = #$E2#$8E#$BF;   { U+23BF, its result's }
{$ELSE}
  MINI_CALL = #$23FA;
  MINI_RESULT = #$23BF;
{$ENDIF}

function MiniLines(const S: string): TTextArray;
var
  T: string;
  I, Start, N: Integer;
begin
  T := StringReplace(S, #13#10, #10, [rfReplaceAll]);
  T := StringReplace(T, #13, #10, [rfReplaceAll]);
  Result := nil;
  N := 0;
  Start := 1;
  for I := 1 to Length(T) + 1 do
    if (I > Length(T)) or (T[I] = #10) then
    begin
      SetLength(Result, N + 1);
      Result[N] := Copy(T, Start, I - Start);
      Inc(N);
      Start := I + 1;
    end;
end;

function MiniStartsWith(const S, Prefix: string): Boolean;
begin
  Result := Copy(S, 1, Length(Prefix)) = Prefix;
end;

function MiniReplyText(const Reply: string; MaxChars: Integer): string;
var
  Lines: TTextArray;
  I: Integer;
  L, T: string;
begin
  Lines := MiniLines(Reply);
  Result := '';
  for I := 0 to High(Lines) do
  begin
    L := TrimRight(Lines[I]);
    T := TrimLeft(L);
    if MiniStartsWith(T, MINI_CALL) or MiniStartsWith(T, MINI_RESULT) then
    begin
      { marks every font has: a call is "> name(args)", its result
        indented under it }
      if MiniStartsWith(T, MINI_RESULT) then
        T := '    ' + TrimLeft(Copy(T, Length(MINI_RESULT) + 1, MaxInt))
      else
        T := '> ' + TrimLeft(Copy(T, Length(MINI_CALL) + 1, MaxInt));
      if Length(T) > MaxChars then
        T := TrimRight(TvCutAt(T, MaxChars)) + TEXT_ELLIPSIS;
      L := T;
    end;
    if Result <> '' then
      Result := Result + #10;
    Result := Result + L;
  end;
  Result := Trim(Result);
end;

function MiniRunningTool(const Reply: string): string;
var
  Lines: TTextArray;
  I, P: Integer;
  T: string;
begin
  Result := '';
  Lines := MiniLines(Reply);
  for I := High(Lines) downto 0 do
  begin
    T := Trim(Lines[I]);
    if MiniStartsWith(T, MINI_RESULT) then
      Exit('');
    if MiniStartsWith(T, MINI_CALL) then
    begin
      T := Trim(Copy(T, Length(MINI_CALL) + 1, MaxInt));
      P := Pos('(', T);
      if P > 0 then
        T := Copy(T, 1, P - 1);
      Exit(Trim(T));
    end;
  end;
end;

function MiniStatusText(Online, Sending, Dictating, DictBusy, VoiceOn: Boolean;
  const VoicePhase, Tool, Reply: string): string;
var
  Running: string;
begin
  if not Online then
    Exit('disconnected');
  if Dictating then
    Exit('listening ' + TEXT_ELLIPSIS + ' press the mic again to stop');
  if DictBusy then
    Exit('reading what you said ' + TEXT_ELLIPSIS);
  if Sending then
  begin
    Running := Tool;
    if Running = '' then
      Running := MiniRunningTool(Reply);
    if Running <> '' then
      Exit('running ' + Running + ' ' + TEXT_ELLIPSIS);
    if Trim(Reply) = '' then
      Exit('thinking ' + TEXT_ELLIPSIS);
    Exit('replying ' + TEXT_ELLIPSIS);
  end;
  if VoiceOn then
  begin
    if VoicePhase = 'listen' then
      Exit('voice: listening');
    if VoicePhase = 'think' then
      Exit('voice: thinking ' + TEXT_ELLIPSIS);
    if VoicePhase = 'speak' then
      Exit('voice: speaking');
    Exit('voice on');
  end;
  Result := 'connected';
end;

function MiniSnapTop(BarTop, BarH, WorkTop, WorkBottom, Reach, Inset: Single;
  out Edge: TMiniEdge): Single;
begin
  Edge := meFree;
  Result := BarTop;
  if BarTop - WorkTop <= Reach then
  begin
    Edge := meTop;
    Result := WorkTop + Inset;
  end
  else if WorkBottom - (BarTop + BarH) <= Reach then
  begin
    Edge := meBottom;
    Result := WorkBottom - Inset - BarH;
  end;
end;

function MiniClampAxis(Pos, Size, Lo, Hi: Single): Single;
begin
  Result := Pos;
  if Result + Size > Hi then
    Result := Hi - Size;
  if Result < Lo then
    Result := Lo;
end;

function MiniBarWidth(WorkW, Want, Inset, Least: Single): Single;
begin
  Result := Want;
  if WorkW - 2 * Inset < Result then
    Result := WorkW - 2 * Inset;
  if Result < Least then
    Result := Least;
end;

function MiniBarParts(BarW, Fixed, BtnW, BoxMin: Single): TMiniBarParts;
var
  P: TMiniBarPart;
  N: Integer;
begin
  Result := [mpAudio, mpComputer, mpVoice, mpDictate];
  N := 4;
  for P := Low(TMiniBarPart) to High(TMiniBarPart) do
  begin
    if BarW - Fixed - N * BtnW >= BoxMin then
      Exit;
    Exclude(Result, P);
    Dec(N);
  end;
end;

function MiniBoxWidth(BarW, Fixed, BtnW: Single; Parts: TMiniBarParts): Single;
var
  P: TMiniBarPart;
begin
  Result := BarW - Fixed;
  for P := Low(TMiniBarPart) to High(TMiniBarPart) do
    if P in Parts then
      Result := Result - BtnW;
  if Result < 0 then
    Result := 0;
end;

function MiniMemoLines(TextH, LineH: Single; Empty: Boolean; MaxLines: Integer;
  out Scroll: Boolean): Integer;
begin
  Result := 1;
  if (not Empty) and (LineH > 0) then
    Result := Round(TextH / LineH);
  Scroll := Result > MaxLines;
  if Result > MaxLines then
    Result := MaxLines;
  if Result < 1 then
    Result := 1;
end;

function MiniMenuTop(BtnTop, BtnH, MenuH, Gap, WorkTop, WorkBottom: Single;
  Below: Boolean): Single;
var
  Over, Under: Single;
begin
  Over := BtnTop - Gap - MenuH;
  Under := BtnTop + BtnH + Gap;
  if Below then
  begin
    if (Under + MenuH <= WorkBottom) or (Over < WorkTop) then
      Result := Under
    else
      Result := Over;
  end
  else if (Over >= WorkTop) or (Under + MenuH > WorkBottom) then
    Result := Over
  else
    Result := Under;
  Result := MiniClampAxis(Result, MenuH, WorkTop, WorkBottom);
end;

function MiniReplyStaysHidden(Hidden: Boolean; const ShownId, NowId: string): Boolean;
var
  P, Q: Integer;
begin
  if not Hidden then
    Exit(False);
  if ShownId = NowId then
    Exit(True);
  P := Pos('|', ShownId);
  Q := Pos('|', NowId);
  Result := (P = 1) and (Q > 0) and
    (Copy(ShownId, P + 1, MaxInt) = Copy(NowId, Q + 1, MaxInt));
end;

function MiniNoticeShows(const Notice: string; NoticeAt, LastAction,
  NowMs: UInt64): Boolean;
begin
  Result := (Trim(Notice) <> '') and (NoticeAt >= LastAction) and
    (NowMs >= NoticeAt) and (NowMs < NoticeAt + MINI_NOTICE_MS);
end;

function MiniNoticeLine(const Notice: string; MaxChars: Integer): string;
var
  Lines: TTextArray;
begin
  Result := '';
  Lines := MiniLines(Trim(Notice));
  if Length(Lines) > 0 then
    Result := Trim(Lines[0]);
  if (Length(Result) > MaxChars) or (Length(Lines) > 1) then
  begin
    if Length(Result) > MaxChars then
      Result := TrimRight(TvCutAt(Result, MaxChars));
    Result := Result + TEXT_ELLIPSIS;
  end;
end;

function ThinkModeNext(M: TThinkMode): TThinkMode;
begin
  case M of
    tmHidden: Result := tmShown;
    tmShown: Result := tmExpanded;
  else
    Result := tmHidden;
  end;
end;

function ThinkModeName(M: TThinkMode): string;
begin
  case M of
    tmHidden: Result := 'hidden';
    tmShown: Result := 'shown';
  else
    Result := 'expanded';
  end;
end;

function ThinkModeFromName(const S: string): TThinkMode;
var
  W: string;
begin
  W := LowerCase(Trim(S));
  if W = 'hidden' then
    Result := tmHidden
  else if W = 'shown' then
    Result := tmShown
  else if W = 'expanded' then
    Result := tmExpanded
  else
    Result := THINK_MODE_DEFAULT;
end;

function ThinkModeHint(M: TThinkMode): string;
begin
  case M of
    tmHidden: Result := 'Thinking: hidden ' + BG_SEND_DASH + ' click to show collapsed';
    tmShown: Result := 'Thinking: collapsed ' + BG_SEND_DASH + ' click to expand';
  else
    Result := 'Thinking: expanded ' + BG_SEND_DASH + ' click to hide';
  end;
end;

function ThinkModeCaption(M: TThinkMode): string;
begin
  case M of
    tmHidden: Result := 'Think off';
    tmShown: Result := 'Think';
  else
    Result := 'Think open';
  end;
end;

function ThinkModeLookup(M: TThinkMode): string;
begin
  case M of
    tmHidden: Result := 'thinkofftoolbutton';
    tmShown: Result := 'thinktoolbutton';
  else
    Result := 'thinkopentoolbutton';
  end;
end;

end.
