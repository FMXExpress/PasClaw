(*
  PasClaw.Session.Store -- durable conversation sessions.

  Today `pasclaw agent` keeps its message history in process memory; a
  Ctrl-C / `/quit` / crash drops the whole conversation. Openclaw's
  /new / /reset / resume commands and nanobot's durable sessions
  treat each conversation as a persistent object you can come back to.

  Storage layout: one JSON file per session under
  $PASCLAW_HOME/workspace/sessions/<id>.json. The JSON carries
  everything RunToolLoop needs to continue the conversation --
  message history (user / assistant / tool with their tool_call
  pairings preserved), the compacted SystemPrompt override that
  PasClaw.Agent.Compact emits, the last provider/model the
  conversation ran against, an embedder-visible title, and
  created/updated timestamps for listing.

  ID shape: timestamp-prefix + 8 random hex chars (e.g.
  "20260601T134215-a3f4c2e1"). Sorts chronologically; readable by
  humans; collision-safe enough for a personal-agent home directory.

  Usage from Cmd.Agent.RunInteractive:

      Session := TSession.Create(A.Session);   { '' → new id }
      if Session.MetaExists then
        Session.Load(Session.Meta.Id)
      else
        Session.Save;                          { commit metadata }
      ... feed Session.Messages to the loop ...
      Session.Messages := Loop.FinalMessages;
      Session.Meta.SystemPromptOverride := Loop.FinalSystemPrompt;
      Session.Touch;
      Session.Save;

  Other call sites (cmd session list / show / delete, the gateway's
  read-only /v1/sessions endpoint) use ListSessions / SessionPath /
  DeleteSession without instantiating the class.
*)
unit PasClaw.Session.Store;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes, SyncObjs,
  PasClaw.Providers.Types,
  PasClaw.JSON;

type
  (* Per-session working-state snapshot. Tracked across turns so a
     resumed session (after Ctrl-C, after compaction, after a fresh
     `pasclaw agent --session <id>`) picks up with structured
     context the conversation transcript may have lost.

       EditedFiles  most recently touched paths via fs_write /
                    fs_edit_hashline (deduped, last MAX_EDITED
                    entries kept, newest first).
       LastShell    most recent shell_exec command string, capped
                    at WORKING_STATE_CMD_CAP chars.
       LastError    most recent tool-call error surfaced into the
                    transcript.
       Updated      unix-seconds timestamp of the last update so
                    operators can tell when the snapshot last
                    moved.

     Persisted under the 'working_state' object inside session
     JSON. Empty defaults: no fields emitted unless populated, so
     pre-existing session files round-trip without bloat. *)
  { Named alias so PushEditedFile (and any future caller that
    builds the array fresh) can assign back into the record's
    field without dcc64 raising E2008 "Incompatible types" on the
    anonymous `array of string` vs the field's anonymous type.
    Same pattern PasClaw uses elsewhere for TLLMProviderArray /
    TSubagentSpecArray / TStringArray. }
  TEditedFilesArray = array of string;

  TWorkingState = record
    EditedFiles: TEditedFilesArray;
    LastShell:   string;
    LastError:   string;
    Updated:     Int64;
  end;

  (* Persisted per-session usage counters. Populated turn-by-turn by
     the tool loop callers when Cfg.StatsCollectionEnabled is True,
     so /v1/stats can aggregate across sessions without re-parsing
     the message log every refresh.

     Flag-off path leaves every field at zero -- no on-disk diff
     versus the pre-feature schema, so old sessions and stats-off
     sessions round-trip identically.

     The fields chosen mirror what the TUI /stats overlay shows:
     usage tokens (in / out / cache_w / cache_r), iteration count,
     total tool calls, and OutputCache truncation savings. Per-tool
     call counts would be nice but require a string-keyed map in
     JSON which is more bookkeeping than it earns in v1 -- the
     aggregate ToolCalls is enough for "is the agent looping?". *)
  TSessionStats = record
    InputTokens:          Int64;
    OutputTokens:         Int64;
    CacheReadTokens:      Int64;
    CacheCreatedTokens:   Int64;
    Turns:                Int64;
    ToolCalls:            Int64;
    TruncationBytesSaved: Int64;
  end;

  TSessionMeta = record
    Id:                   string;     { 20260601T134215-a3f4c2e1 }
    CreatedAt:            Int64;      { unix seconds, UTC }
    UpdatedAt:            Int64;
    Title:                string;     { auto-derived from first user turn if empty }
    Model:                string;     { last model used }
    Provider:             string;     { last provider name }
    Profile:              string;     { config profile this session runs under }
    (* The directory the session worked in: the sandbox workspace at the
       time of its first save (a project checkout, a git worktree).
       `session list` shows it and `pasclaw resume` returns to it. *)
    Location:             string;
    SystemPromptOverride: string;     { compacted system prompt across turns }
    (* How much of the live transcript is already in the append-only
       transcript log, and whether a compaction has just moved the
       goalposts under that count. See SessionLogPath. *)
    LoggedCount:          Integer;
    LogPending:           Boolean;
    WorkingState:         TWorkingState;
    Stats:                TSessionStats;
    (* The PasClaw project (projects/<name>) this conversation last worked
       on: the agent created it, wrote its app with the `project` tool, or
       wrote a file into its app/ folder. The newest one wins; '' when
       none. Set through LinkSessionProject, which takes effect on the
       next Load or Save of the session -- see there. *)
    Project:              string;
    (* When the session was pinned to the top of the chat lists, unix
       seconds UTC; 0 when it is not pinned. Clients draw the pinned ones
       first, newest pin first. It is not part of the session file: it
       lives in "<id>.pin" beside it and is changed through
       SetSessionPinned only. A Load reads it and a Save leaves it alone
       (and refreshes this field), so no handle can undo a pin and a pin
       never rewrites a transcript. See SetSessionPinned. *)
    PinnedAt:             Int64;
  end;
  TSessionMetaArray = array of TSessionMeta;
  { For callers that hold a reference into a live TSession.Meta --
    e.g. the compaction OnBefore hook, which flushes working state
    into the session about to lose the transcript it came from. }
  PSessionMeta = ^TSessionMeta;

  TSession = class
  private
    FExists: Boolean;
    { The session-file JSON for this handle as it stands: what Save writes. }
    function RecordJSON: string;
  public
    Meta:     TSessionMeta;
    Messages: TMessageArray;
    { Opaque per-turn tool-call detail (full args/results) the web UI streams
      on its side-channel and stashes here so reloaded turns keep full card
      bodies. Raw JSON (an array aligned to the flattened message turns);
      empty when none. The store treats it as an opaque blob -- it is NOT
      part of the message transcript, so it never reaches the model and
      doesn't count as a "rich turn" for the overwrite guard. }
    ToolDetail: string;
    { Create a session handle. When AId is empty, generates a new id
      and leaves FExists False -- caller decides whether to persist
      via Save. When AId is non-empty, attempts to load the file;
      MetaExists reflects whether the load found anything. }
    constructor Create(const AId: string = '');
    function MetaExists: Boolean;
    procedure Save;
    procedure Load(const AId: string);
    { Parse a session-file JSON blob (the native export shape) into this
      handle: meta (title/model/provider/timestamps/working-state/stats),
      the FULL message transcript including tool_calls / tool_call_id
      pairings, and the tool-detail blob. Meta.Id falls back to its
      current value when the blob carries no meta.id. Returns False when
      Text is not a session object. Load is built on this; Session.Port
      uses it to re-import exported sessions without stripping rich turns. }
    function LoadFromText(const Text: string): Boolean;
    { Refresh UpdatedAt to now. Doesn't write -- caller decides when. }
    procedure Touch;
    { Empty Messages, keep Meta (id/title/etc.). Caller decides whether
      to persist. Doesn't reset SystemPromptOverride -- embedders that
      want a hard reset should set it to '' explicitly. }
    procedure ClearMessages;
    { Derive a title from the first mrUser message when Meta.Title is
      empty. Idempotent -- does nothing when Title is already set or
      Messages has no user turn. }
    procedure AutoTitle;
  end;

(* Parse a chat-style request body --
   {"messages":[{"role","content"},...], "title"?, "model"?} -- into a
   message array, with any title/model overrides returned via the out
   params. Roles map through MsgRoleFromString (user/assistant/tool/
   system). Returns an empty array when "messages" is absent or empty;
   raises EArgumentException on invalid JSON so the caller can map it to
   a 400. Used by the gateway's /v1/sessions writer (POST/PUT) and the
   web UI's session persistence; exposed here so it's unit-testable
   without binding an HTTP listener. *)
function ChatBodyToMessages(const Body: string;
                            out Title, Model: string): TMessageArray;

(* True when a transcript carries structure beyond plain user/assistant
   text -- system or tool turns, or assistant turns with tool_calls (ids,
   provider signatures). Such a session was produced by the agent loop /
   TUI; a surface that only models user/assistant turns (the web UI)
   must not overwrite it from its flattened view, or terminal resume for
   tool-using conversations breaks. Exposed so the gateway's /v1/sessions
   PUT can refuse (409) and the web UI fork instead. *)
function SessionHasRichTurns(const Msgs: TMessageArray): Boolean;

(* A client's flattened view of a rich session (its user and assistant
   turns only), merged into the stored transcript without losing either.
   A PUT /v1/sessions/<id> from the web UI or Studio carries the whole
   chat as it is shown; for a rich session the stored messages are kept,
   and a turn the client added that the gateway never saw -- a Gemini Live
   turn, spoken in the browser or Studio, after the chat's last turn or
   put before the question of a turn that was running -- has to be added
   to them, or it is lost on reload and never reaches the agent.

   A turn runs from a user message to the next. The client's turns are
   matched in order to the stored ones by what the user said (the same
   text, one holding the other, or the same words once attached-file
   blocks are set aside). A matched turn is the stored one, its tool work
   and all; a turn only the client has is put in where the client has it,
   as plain user and assistant messages, which are also returned in
   Added. Stored messages are never changed or dropped. When none of the
   client's turns match a stored one, nothing is added (Result is
   Stored): the views do not line up, and guessing would copy the whole
   chat in again. *)
function MergeFlatTurnsIntoRich(const Stored, Flat: TMessageArray;
                                out Added: TMessageArray): TMessageArray;

(* Link a conversation to a project (TSessionMeta.Project), from the
   middle of one of its turns.

   A turn's session object is loaded before the turn and saved after it,
   so a link written to the file while a tool runs would be overwritten
   by that save -- and a session the turn has not created yet has no file
   to write to. So the link is held in this process, keyed by the
   session's file, and applied by every Load and Save of that session:
   the turn's own save persists it, and a reader sees it at once. The
   newest link wins; '' leaves the session as it is. *)
procedure LinkSessionProject(const Id, Project: string);

{ The link LinkSessionProject holds for Id in this process, '' when none
  -- the stored meta is the answer then. }
function PendingSessionProject(const Id: string): string;

(* The file paths a patch body names: apply_patch's envelope ("*** Add
   File: p", "*** Update File: p", "*** Move to: p", and with
   IncludeDeletes "*** Delete File: p") and the hashline header. *)
procedure CollectPatchPaths(const PatchText: string; out Paths: TEditedFilesArray;
                            IncludeDeletes: Boolean = False);

function NewSessionId: string;

(* What a session's title is made from: a person's turn, minus the
   "Attached file:" blocks the chat composers put in front of what was
   typed (a text file inlined in a ``` fence, or a binary named by its
   workspace path -- see src/pkg/gateway/chat-attach.js). A chat that
   opened with a file is titled by what was asked, or by the files' names
   when nothing was typed -- not by "Attached file: notes.txt ```...".
   Content with no such blocks comes back as it is. *)
function TitleFromUserTurn(const Content: string): string;

{ True when Id is a safe filename component for a session file -- see
  IsSafeSessionId in the implementation for the exact rules. Exposed
  so CLI callers (cmd/session, cmd/agent) can surface a clear error
  before invoking Save/Load/Delete with a hostile id. }
function IsSafeSessionId(const Id: string): Boolean;
function SessionsDir: string;
{ Returns '' when Id fails IsSafeSessionId, otherwise the absolute
  path of the session file. Callers MUST handle the empty-string
  case (treat as "no session named X"). }
function SessionPath(const Id: string): string;

(* ---- the pre-prune archive ----

   Pruning DELETES from the session file: the loop's history is what
   PersistSession writes, so a pruned turn is gone from disk and from
   every export of it. That is correct for the live file -- it is the
   resume state, and a resume that replayed the pruned messages would
   undo the prune -- but it means a context-management decision silently
   costs the record of what happened.

   So the transcript is copied ONCE, the first time a session is
   pruned, to <id>.orig.json beside it. Once: the point is the original,
   and a copy taken on the second prune would already be missing what
   the first one removed. Nothing reads it during a run; it exists for
   `session export --full` and for anyone going back to ask what the
   agent actually saw. *)
function SessionArchivePath(const Id: string): string;

{ True when Id names an archive rather than a session ("<id>.orig").
  Such an id has no session path at all -- see SessionPath. }
function IsSessionArchiveId(const Id: string): Boolean;

{ True when Id has an archive on disk. }
function HasSessionArchive(const Id: string): Boolean;

(* Copy the live session file to its archive, unless one already
   exists. Returns True when a copy was made -- False both when the
   archive was already there (the usual case, from the second prune
   on) and when there was nothing to copy. Never raises: failing to
   archive must not fail the turn. *)
(* ---- the append-only transcript log ----

   Compaction is not pruning, but it costs the same thing. The tool
   loop replaces the older half of a conversation with a summary so the
   next turn fits; every surface writes the loop's result back as the
   session; and the turns that were summarised are gone -- from disk,
   from a browser reload, from `session export`. Measured on the
   desktop: one ordinary turn on a long chat took a session from 1602
   stored messages to 117, and the opening of the conversation went
   with it.

   That is right for the LIVE file. It is the resume state, and a
   resume that replayed the summarised turns would undo the
   compaction. It is wrong for the record.

   So every message is written once, as it happens, to
   <id>.log.jsonl beside the session: one JSON object per line,
   appended, never rewritten. The live file stays the model's working
   context; the log is what the conversation WAS. Reading is windowed
   (see ReadSessionLog) because the whole point is that it grows
   without bound.

   JSON Lines rather than a JSON array so appending is a file append
   and not a read-modify-write of the whole history -- this happens on
   every turn, and at 2 MB of transcript the rewrite is the expensive
   part. *)
function SessionLogPath(const Id: string): string;

{ True when Id has a transcript log on disk. }
function HasSessionLog(const Id: string): Boolean;

(* Append messages to the log. Best effort and never raises: a record
   that cannot be written is a lost record, not a lost turn. Returns
   how many lines were written. *)
function AppendSessionLog(const Id: string; const Msgs: TMessageArray): Integer;

{ How many messages the log holds, 0 when there is none. }
function SessionLogCount(const Id: string): Integer;

(* A window into the log, oldest-first, clamped to what exists. Offset
   is a message index from the start; Limit <= 0 means "to the end".
   Total always reports the full length, so a caller paging backwards
   knows where it is. *)
function ReadSessionLog(const Id: string; Offset, Limit: Integer;
                        out Total: Integer): TMessageArray;

(* One lock per session id, for callers that run a whole TURN against
   a stored conversation: load, run the loop, persist. Two concurrent
   turns on the same session both loaded the same prefix, ran
   independently, and whichever persisted last silently replaced the
   other's -- the classic lost update, reachable from the desktop by
   submitting in two tabs at once. Different sessions get different
   locks and never wait on each other.

   Locks are created on first use and kept for the life of the process:
   the population is "distinct session ids turned this run", which is
   small, and freeing one safely would itself need a lock held across
   every acquire. *)
function SessionTurnLock(const Id: string): TCriticalSection;

(* For work no turn may run across (a restore that overwrites the saved
   transcripts): takes every session's turn lock that exists, without
   waiting. True with all of them held; False, nothing held, when any one
   is taken -- a turn is running, or saving its transcript. A session with
   no lock yet has never had a turn this run, so nothing of it is in
   flight. Release with ReleaseSessionTurns. *)
function TryHoldSessionTurns(out Held: TArray<TCriticalSection>): Boolean;
procedure ReleaseSessionTurns(const Held: TArray<TCriticalSection>);

(* The messages an EXPORT should carry: the record when one exists,
   the live transcript otherwise.

   For a compacted session the record is the only complete transcript
   left -- the live file holds a summary and the tail. Exports exist to
   answer "what happened", so an export built from the live file
   silently omits every turn compaction removed while the record sits
   beside it holding them. Pre-log sessions have no record, and their
   live file IS the whole story, so it still serves. *)
function SessionExportMessages(const Id: string): TMessageArray;

(* The raw-JSON export body: the session document with the export
   messages in place of the live array. Meta and any tool-detail blob
   come through verbatim from the live file, because they are current
   state rather than history. False when the session does not exist. *)
function ExportSessionJSON(const Id: string; out Body, Err: string): Boolean;

(* Record this turn in the log and keep the bookkeeping that makes the
   next call correct.

   Meta.LoggedCount is how many messages at the HEAD of the live
   transcript are already logged, so the un-logged tail is just
   Messages[LoggedCount..]. A compaction reshapes the live array under
   that count, which is what LogPending is for: the compaction hook
   sets it after flushing the pre-drop history, and the next save
   re-anchors the count to the new live length -- everything alive
   after a compaction is either already logged or the summary, and a
   summary is derived rather than said. *)
procedure LogSessionTurn(var Meta: TSessionMeta; const Messages: TMessageArray);

function ArchiveSessionOnce(const Id: string): Boolean;

(* The profile a stored session runs under, or '' when the session has
   none / does not exist / the id is unsafe.

   Read WITHOUT loading the transcript, because the caller needs the
   answer before LoadConfig runs and a full TSession.Create would parse
   every message to learn one string. `pasclaw agent --session <id>`
   resumes under the profile the session was created with, so a session
   started under `security` stays sandboxed on resume even from a shell
   whose config names a different profile. *)
function PeekSessionProfile(const Id: string): string;

(* List on-disk sessions. By default skips synthetic "gateway
   bucket" sessions (ids prefixed with `_gateway_`) -- those exist
   only to aggregate stateless gateway-endpoint stats and would
   otherwise clutter the TUI session pane, `pasclaw session list`,
   and `pasclaw learn`'s pattern miner with empty pseudo-sessions
   the operator never created. Callers that DO want them (the
   gateway's /v1/stats aggregator) pass IncludeBuckets=True. *)
function ListSessions(IncludeBuckets: Boolean = False): TSessionMetaArray;

(* Predicate: True iff Id matches the gateway's bucket-session
   naming convention. Centralised here so the TUI / Cmd.Session
   list filtering, the /v1/stats aggregator (which opts back in),
   and any future consumer share one rule. The current rule is
   "starts with `_gateway_`"; tightening this is a one-liner if
   we ever need other prefixed-id session conventions. *)
function IsGatewayBucketSessionId(const Id: string): Boolean;

(* A subagent's saved conversation: an ordinary session file whose id is
   SubagentSessionPrefix + the handle of its first run ("_subagent_bg-1a2b3c").
   It is kept in the same store so the same code saves, logs, reads and
   indexes it, and it is never a chat: ListSessions leaves these out whatever
   it is asked, so no session list, stats total or search over chats shows
   one. ListSubagentSessions is the other half. What a subagent's
   conversation is about (its runs, the chat that owns it) lives in a file
   beside it; see PasClaw.Session.Subagents. *)
const
  SubagentSessionPrefix = '_subagent_';
function IsSubagentSessionId(const Id: string): Boolean;
function ListSubagentSessions: TSessionMetaArray;

type
  TSessionDeletedProc = procedure(const Id: string);
var
  (* Called by DeleteSession once a session's files are gone, with its id.
     PasClaw.Session.Subagents installs one, so that deleting a chat deletes
     the subagent conversations it owned. nil = nobody listens. *)
  GSessionDeletedHook: TSessionDeletedProc = nil;

function DeleteSession(const Id: string): Boolean;

{ True when every counter in S is zero. }
function SessionStatsEmpty(const S: TSessionStats): Boolean;

type
  { Called by ResetSessionStats after the new record is written beside the
    session file and before it replaces it. For tests, which use it to
    change the file at exactly that moment. }
  TResetStatsProbe = procedure;

(* Zero one session's saved counters and leave the rest of it alone.

   The record on disk is rewritten with an empty stats block. Messages,
   tool details, working state, the transcript log and updated_at stay as
   they were, and a session that never recorded where it works is not
   stamped with the caller's workspace, as Save would stamp it. Nothing is
   written for a session whose counters are already zero.

   The file may belong to a conversation another process has open -- a
   TUI, a `pasclaw agent` turn -- and there is no lock across processes. So
   the new record replaces the file only if the file still holds exactly
   what was read; when it does not, the whole thing starts over from the
   new contents. That narrows the moment in which another process's save
   could be overwritten to the time between that check and the rename; it
   cannot close it. In-process callers that run turns on the session
   serialise with SessionTurnLock themselves.

   True when the counters were cleared. False when there was nothing to
   clear, the session does not exist or does not parse, or the file kept
   changing. *)
function ResetSessionStats(const Id: string;
                           BeforeReplace: TResetStatsProbe = nil): Boolean;

(* Add Delta to the stats in session Id's FILE -- the file as it is on
   disk now, not a session someone holds in memory -- and save it, the
   atomic way Save always does. For a turn's running counters
   (TToolLoopConfig.OnRunningStats): meta.stats used to be written only
   when a turn ended, so a turn that ran for half an hour showed no cost
   until it was over. A caller that holds the session's meta adds the
   same Delta to it as well, so its own save at the end of the turn keeps
   it; the end of the turn then adds only what is left
   (UnpersistedTurnStats). Delta.Turns is added as given -- a running turn
   passes 0 and the turn counts once, when it ends.

   A session with no file yet gets one: its meta, these stats and no
   messages, which the turn's own save replaces. A file that is there but
   does not parse is left alone. False then, for an unsafe id, or when
   the save failed; it never raises. Model and Provider, when given, fill
   a meta that has none. Callers in one process serialise on the session
   themselves (the gateway's stats lock). *)
function AddSessionFileStats(const Id: string; const Delta: TSessionStats;
                             const Model: string = '';
                             const Provider: string = ''): Boolean;
(* Delta added to S, field by field. *)
procedure AddSessionStats(var S: TSessionStats; const Delta: TSessionStats);

(* Pin a session to the top of the chat lists, or take the pin off.

   The pin is not in the session file. It is "<id>.pin" beside it: one
   small file holding the unix time the session was pinned ("0" for a pin
   taken off a session whose file still carries an older `pinned_at`).

   That is on purpose. The session file is rewritten whole by whoever
   holds the session -- a turn in flight, compaction, a rename, a terminal
   in another process -- and none of them can be made to wait for a pin
   without a lock every writer on every platform honours. A pin stored in
   the transcript had to rewrite the transcript, and a save landing in the
   middle lost either the turn's messages or the pin. Kept apart, neither
   can happen: pinning never writes a transcript, and saving a transcript
   never writes the pin. The file is replaced atomically
   (WriteFileTextAtomic), so a reader sees the old value or the new one.

   The session's meta still reads `pinned_at` (TSessionMeta.PinnedAt, the
   list route, an export): Load takes it from the pin file. An export
   carries it in meta and an import writes it back out to a pin file.
   Deleting the session deletes the pin. UpdatedAt is never touched, so
   pinning does not reorder the list.

   A session file from before the pin file -- `pinned_at` in its meta --
   is read as pinned, and the first Load of it writes the pin file (only
   when there is none: a pin made meanwhile wins).

   Pinning a session that is already pinned keeps its time (and so its
   place among the pinned ones). Returns False when there is no such
   session; PinnedAt is the stored value afterwards, 0 for not pinned.
   Two callers changing the same pin at once: the later write stands. *)
function SetSessionPinned(const Id: string; Pinned: Boolean;
                          out PinnedAt: Int64): Boolean;
{ The pin a session has now: 0 for none or no such session. Reads the pin
  file; without one, the `pinned_at` an older session file may hold. }
function StoredSessionPinnedAt(const Id: string): Int64;
{ "<sessions>/<id>.pin"; '' for an unsafe id or an archive. }
function SessionPinPath(const Id: string): string;

(* Sort a TSessionMetaArray in place, newest-first by UpdatedAt with
   CreatedAt and Id as deterministic tiebreakers. Exposed for tests
   that pin the ordering; ListSessions calls this internally so
   every surface that reads session metadata (TUI session pane,
   `pasclaw session list`) sees freshest-at-top. *)
procedure SortSessionsNewestFirst(var Sessions: TSessionMetaArray);

(* Exposed for tests: TToolCall <-> JSON conversion used by TSession.
   Round-trip preserves Id, Kind, Func.Name, Func.Arguments, and
   (when non-empty) Gemini 3+'s ProviderSignature. *)
function ToolCallToJSON(const TC: TToolCall): TJsonObject;
procedure ToolCallFromJSON(const Obj: TJsonObject; out TC: TToolCall);

(* Walks a turn's final message history and refreshes Meta.WorkingState
   from fs_write/fs_edit_hashline paths (EditedFiles), shell_exec
   commands (LastShell), and tool errors ('ERROR:' prefix in tool
   results, LastError). Idempotent: re-running with the same Hist
   yields the same state. Callers invoke this after a successful
   tool loop -- TUI from ApplyLoopResultTo, Cmd.Agent from
   PersistSession's nearest equivalent -- so a /quit-then-resume
   sees structured context the transcript may have lost. *)
procedure UpdateWorkingStateAfterTurn(var Meta: TSessionMeta;
                                      const Hist: TMessageArray);

(* Build the message array a session-context turn runs against:
   the stored conversation, then whatever the caller just sent.

   Lives here rather than in the gateway handler that uses it because
   this is the rule worth pinning, and the gateway unit cannot be linked
   into a test binary.

   Stored system turns are dropped. A system prompt is configuration,
   not conversation -- it is composed fresh per request from the
   workspace, the memory and the mode -- so a stored copy replayed in
   the middle of the transcript would be both stale and a second voice
   arguing with the live one. Every other role, tool calls and tool
   results included, is the conversation and comes back verbatim: the
   model needs its own tool results to make sense of what it did.

   New messages are never filtered. Whatever the caller sent is this
   turn, including a system message if they chose to send one -- that
   is the caller speaking now, and the handler decides what it means. *)
function MergeSessionContext(const Stored, Fresh: TMessageArray): TMessageArray;

(* Cut a stored conversation back for a session-context turn that REPLACES
   part of it: Regenerate, Retry or Edit in a client that sends only the new
   message. The client has dropped its last Count user turns (and everything
   after them) and is sending a replacement; FromText is what the first of
   those dropped turns said.

   Without this the stored copy keeps the old question and answer, and the
   re-sent message lands after them: the model sees the question twice.

   The cut happens only when the Count-th user message from the end reads
   FromText, so a client whose idea of the conversation differs from the
   store cuts nothing rather than the wrong thing -- a retried turn that
   failed before it was ever stored is the case in point: the store has no
   copy to drop, and its last user message is the previous turn's. Counted
   from the end, so a compaction of the older part does not move the mark.
   Count <= 0 or an empty FromText: Stored unchanged. *)
function RewindSessionContext(const Stored: TMessageArray; const FromText: string;
                              Count: Integer): TMessageArray;

(* Format the working state as a system-prompt prefix block the
   next turn can prepend so the model picks up where it left off.
   Returns '' when no fields are populated -- callers concat
   unconditionally and rely on the empty-string short-circuit. *)
function FormatWorkingStateBlock(const Meta: TSessionMeta): string;

(* Accumulate a turn's usage / tool-call / truncation deltas into the
   session's persistent stats. Caller checks Cfg.StatsCollectionEnabled
   before invoking -- this helper assumes the flag is on and just
   does the arithmetic. Turns is incremented by 1; everything else
   is added as-is. *)
procedure AccumulateTurnStats(var Meta: TSessionMeta;
                              InputTokens, OutputTokens,
                              CacheReadTokens, CacheCreatedTokens: Int64;
                              ToolCallsDelta, TruncationBytesDelta: Int64);

implementation

uses
  PasClaw.Workspaces,
  PasClaw.Tools.Sandbox,   { CurrentWorkspace -- Meta.Location on first save }
  DateUtils,
  {$IFDEF FPC}{$IFDEF UNIX}BaseUnix,{$ENDIF}{$ENDIF}   { fpLink: WritePinFile }
  {$IFDEF MSWINDOWS}
  { Lets dcc64 inline SysUtils.RenameFile (used by Save's atomic
    write) -- without this it falls back to a regular call and emits
    H2443. Mirrors the pattern used in PasClaw.CliUI / PasClaw.Crypto.Random.
    Delphi only: FPC does not need it, and FPC's Windows unit declares a
    TMessage record that would hide PasClaw.Providers.Types.TMessage. }
  {$IFNDEF FPC}Winapi.Windows,{$ENDIF}
  {$ENDIF}
  PasClaw.Config,
  PasClaw.Utils,
  PasClaw.Hashline,   { HL_FILE_PREFIX / HL_FILE_HASH_SEP for hashline patch headers }
  PasClaw.Logger;

function NowUnix: Int64;
begin
  Result := DateTimeToUnix(Now, False);
end;

function ChatBodyToMessages(const Body: string;
                            out Title, Model: string): TMessageArray;
var
  Req, MsgObj: TJsonObject;
  Arr: TJsonArray;
  i: Integer;
  B, Role, Content: string;
begin
  SetLength(Result, 0);
  Title := '';
  Model := '';
  B := Trim(Body);
  if B = '' then B := '{}';
  { TJsonObject.Parse raises (EPasClawJSON) on malformed input and can
    also return nil; normalise both into EArgumentException so the
    gateway handler maps a bad body to 400 instead of leaking a 500. }
  try
    Req := TJsonObject.Parse(B);
  except
    on E: Exception do
      raise EArgumentException.Create('invalid json body: ' + E.Message);
  end;
  if Req = nil then
    raise EArgumentException.Create('invalid json body');
  try
    Title := Req.GetStr('title', '');
    Model := Req.GetStr('model', '');
    Arr := Req.ChildArray('messages');
    if Arr <> nil then
    try
      for i := 0 to Arr.Count - 1 do
      begin
        MsgObj := Arr.ItemObject(i);     { detached copy -- free per item }
        if MsgObj = nil then Continue;
        try
          Role    := MsgObj.GetStr('role',    'user');
          Content := MsgObj.GetStr('content', '');
        finally
          MsgObj.Free;
        end;
        SetLength(Result, Length(Result) + 1);
        Result[High(Result)] := MakeMessage(MsgRoleFromString(Role), Content);
      end;
    finally
      Arr.Free;
    end;
  finally
    Req.Free;
  end;
end;

function SessionHasRichTurns(const Msgs: TMessageArray): Boolean;
var
  i: Integer;
begin
  Result := True;
  for i := 0 to High(Msgs) do
    if (Msgs[i].Role = mrSystem) or (Msgs[i].Role = mrTool) or
       ((Msgs[i].Role = mrAssistant) and (Length(Msgs[i].ToolCalls) > 0)) then
      Exit;
  Result := False;
end;

function MergeFlatTurnsIntoRich(const Stored, Flat: TMessageArray;
                                out Added: TMessageArray): TMessageArray;
var
  Starts: array of Integer;   { where each stored turn starts; one more: the end }
  i, j, k, n, Next, Emitted, Matches: Integer;
  MatchOf: array of Integer;  { per Flat message: the stored turn its user turn matched, or -1 }
  Res: TMessageArray;

  function Said(const M: TMessage): string;
  begin
    Result := Trim(TitleFromUserTurn(M.Content));
    if Result = '' then Result := Trim(M.Content);
  end;

  function SameWords(const A, B: TMessage): Boolean;
  var
    TA, TB: string;
  begin
    TA := Trim(A.Content); TB := Trim(B.Content);
    if TA = TB then Exit(True);
    if (TA = '') or (TB = '') then Exit(False);
    Result := (Pos(TB, TA) > 0) or (Pos(TA, TB) > 0) or (Said(A) = Said(B));
  end;

  procedure Put(const M: TMessage);
  begin
    SetLength(Res, Length(Res) + 1);
    Res[High(Res)] := M;
  end;

  procedure PutStoredUpTo(Turn: Integer);
  var
    q: Integer;
  begin
    while Emitted <= Turn do
    begin
      for q := Starts[Emitted] to Starts[Emitted + 1] - 1 do
        Put(Stored[q]);
      Inc(Emitted);
    end;
  end;

begin
  SetLength(Added, 0);
  SetLength(Res, 0);
  SetLength(Starts, 0);
  for i := 0 to High(Stored) do
    if Stored[i].Role = mrUser then
    begin
      SetLength(Starts, Length(Starts) + 1);
      Starts[High(Starts)] := i;
    end;
  n := Length(Starts);           { stored turns }
  SetLength(Starts, n + 1);
  Starts[n] := Length(Stored);
  { match the client's user turns to the stored ones, in order }
  SetLength(MatchOf, Length(Flat));
  Next := 0;
  Matches := 0;
  for i := 0 to High(Flat) do
  begin
    MatchOf[i] := -1;
    if Flat[i].Role <> mrUser then Continue;
    for k := Next to n - 1 do
      if SameWords(Stored[Starts[k]], Flat[i]) then
      begin
        MatchOf[i] := k;
        Next := k + 1;
        Inc(Matches);
        Break;
      end;
  end;
  { the two views do not line up: add nothing rather than guess }
  if (Matches = 0) and (n > 0) then
    Exit(Copy(Stored, 0, Length(Stored)));
  { what comes before the first stored turn (a system prompt) }
  if n > 0 then j := Starts[0] else j := Length(Stored);
  for i := 0 to j - 1 do
    Put(Stored[i]);
  Emitted := 0;
  i := 0;
  { a message before the client's first user turn has no turn: skipped }
  while (i <= High(Flat)) and (Flat[i].Role <> mrUser) do Inc(i);
  while i <= High(Flat) do
  begin
    if MatchOf[i] >= 0 then
    begin
      { a turn both know: the stored one (with any stored turns before it
        the client did not show), and the client's copy of its reply skipped }
      PutStoredUpTo(MatchOf[i]);
      Inc(i);
      while (i <= High(Flat)) and (Flat[i].Role <> mrUser) do Inc(i);
    end
    else
    begin
      { a turn only the client has: added where the client has it }
      repeat
        if Flat[i].Role in [mrUser, mrAssistant] then
        begin
          k := Length(Added);
          SetLength(Added, k + 1);
          Added[k].Role := Flat[i].Role;
          Added[k].Content := Flat[i].Content;
          Put(Added[k]);
        end;
        Inc(i);
      until (i > High(Flat)) or (Flat[i].Role = mrUser);
    end;
  end;
  PutStoredUpTo(n - 1);
  Result := Res;
end;

function NewSessionId: string;
var
  Stamp: string;
  Rand: string;
  i: Integer;
begin
  Stamp := FormatDateTime('yyyymmdd"T"hhnnss', Now);
  Rand := '';
  for i := 1 to 8 do
    Rand := Rand + IntToHex(Random(16), 1);
  Result := Stamp + '-' + LowerCase(Rand);
end;

{ A session id becomes a filename under workspace/sessions/, so we
  refuse anything that could escape the directory (`..`, `/`, `\`,
  NULs, leading `.`) or surprise the FS (overlong names). Allowed
  charset is the superset of NewSessionId's output plus the things a
  human is likely to want for hand-picked ids (`-`, `_`, `.` mid-name)
  -- Codex P1 on PR #117. Keep this strict; widening the charset
  later is easy, narrowing it after files exist on disk is not. }
function IsSafeSessionId(const Id: string): Boolean;
var
  i: Integer;
  C: Char;
begin
  Result := False;
  if Id = '' then Exit;
  if Length(Id) > 128 then Exit;
  if (Id = '.') or (Id = '..') then Exit;
  if Id[1] = '.' then Exit;
  for i := 1 to Length(Id) do
  begin
    C := Id[i];
    if not (((C >= 'a') and (C <= 'z'))
         or ((C >= 'A') and (C <= 'Z'))
         or ((C >= '0') and (C <= '9'))
         or (C = '-') or (C = '_') or (C = '.')) then
      Exit;
  end;
  Result := True;
end;

function SessionsDir: string;
begin
  Result := JoinPath(GetHome, ActiveWorkspaceName + '/sessions');
end;

function IsSessionArchiveId(const Id: string): Boolean;
begin
  { ".log" joins ".orig" here so SessionPath refuses it too: the
    transcript log is a record, and `pasclaw resume <id>.log` writing
    turns into it would make it a diverging second session. }
  Result := ((Length(Id) > 5) and (Copy(Id, Length(Id) - 4, 5) = '.orig'))
         or ((Length(Id) > 4) and (Copy(Id, Length(Id) - 3, 4) = '.log'));
end;

function SessionPath(const Id: string): string;
begin
  if not IsSafeSessionId(Id) then Exit('');
  (* An archive is not a session, and this is the chokepoint that makes
     that true rather than merely intended.

     Hiding "<id>.orig" from ListSessions stops it being OFFERED, and
     that is all it stops -- Load, Save and Delete all resolve through
     here, so `pasclaw resume <id>.orig` opened the archive as an
     ordinary session and wrote turns into a file nothing else reads,
     quietly diverging from the session it was supposed to be the
     record of. A dot is a legal id character, so the name is
     reachable; refusing it here is what makes the archive read-only to
     everything except the export that exists to read it. *)
  if IsSessionArchiveId(Id) then Exit('');
  Result := JoinPath(SessionsDir, Id + '.json');
end;

function PeekSessionProfile(const Id: string): string;
var
  Path, Text: string;
  Root, MetaObj: TJsonObject;
begin
  Result := '';
  Path := SessionPath(Id);
  if (Path = '') or (not FileExists(Path)) then Exit;
  try
    Text := ReadFileText(Path);   { UTF-8 on both arms; see TSession.Save }
  except
    Exit;
  end;
  Root := TJsonObject.Parse(Text);
  if Root = nil then Exit;
  try
    MetaObj := Root.ChildObject('meta');
    if MetaObj = nil then Exit;
    try
      Result := MetaObj.GetStr('profile', '');
    finally
      MetaObj.Free;
    end;
  finally
    Root.Free;
  end;
end;

procedure EnsureSessionsDir;
begin
  if not DirectoryExists(SessionsDir) then
    ForceDirectories(SessionsDir);
end;

function SessionArchivePath(const Id: string): string;
begin
  if not IsSafeSessionId(Id) then Exit('');
  Result := JoinPath(SessionsDir, Id + '.orig.json');
end;

function HasSessionArchive(const Id: string): Boolean;
var
  P: string;
begin
  P := SessionArchivePath(Id);
  Result := (P <> '') and FileExists(P);
end;

function ArchiveSessionOnce(const Id: string): Boolean;
var
  Live, Arch: string;
begin
  Result := False;
  Live := SessionPath(Id);
  Arch := SessionArchivePath(Id);
  if (Live = '') or (Arch = '') then Exit;
  if not FileExists(Live) then Exit;
  if FileExists(Arch) then Exit;       { already have the original }
  try
    { Through the same read/write pair the store uses, so encoding is
      whatever the store writes rather than whatever a byte copy
      guesses. A session file is a few hundred KB at worst. }
    WriteFileText(Arch, ReadFileText(Live));
    Result := True;
  except
    on E: Exception do
      { An archive that cannot be written is a lost record, not a lost
        turn. Say so and carry on. }
      LogWarn('session: could not archive %s before pruning: %s',
              [Id, E.Message]);
  end;
end;

function ToolCallToJSON(const TC: TToolCall): TJsonObject;
var
  Func: TJsonObject;
begin
  Result := TJsonObject.Create;
  Result.PutStr('id',   TC.Id);
  Result.PutStr('type', TC.Kind);
  Func := TJsonObject.Create;
  Func.PutStr('name',      TC.Func.Name);
  Func.PutStr('arguments', TC.Func.Arguments);
  Result.PutObject('function', Func);
  { Persist Gemini 3+'s thoughtSignature so a session saved mid-loop
    survives /quit + resume. Without this the resumed assistant turn
    drops the signature and Gemini's next request 400s with
    "Function call is missing a thought_signature". Omitted from
    JSON when empty -- that's the common case (other providers / older
    Gemini) and keeps stock session files tidy. Codex P2 on PR #154. }
  if TC.ProviderSignature <> '' then
    Result.PutStr('provider_signature', TC.ProviderSignature);
end;

procedure ToolCallFromJSON(const Obj: TJsonObject; out TC: TToolCall);
var
  Func: TJsonObject;
begin
  TC.Id   := Obj.GetStr('id',   '');
  TC.Kind := Obj.GetStr('type', 'function');
  TC.ProviderSignature := Obj.GetStr('provider_signature', '');
  TC.Func.Name      := '';
  TC.Func.Arguments := '';
  Func := Obj.ChildObject('function');
  if Func <> nil then
  try
    TC.Func.Name      := Func.GetStr('name',      '');
    TC.Func.Arguments := Func.GetStr('arguments', '');
  finally
    Func.Free;
  end;
end;

(* WithCarry: also the provider's reasoning blob (TMessage.ReasoningCarry).
   It is for the provider alone and only while the turn it belongs to is
   still running, so the session file keeps it for the turn in progress
   (RecordJSON) and the transcript log and exports leave it out. *)
function MessageToJSON(const M: TMessage; WithCarry: Boolean = False): TJsonObject;
var
  Arr: TJsonArray;
  TCO: TJsonObject;
  i: Integer;
begin
  Result := TJsonObject.Create;
  Result.PutStr('role',    MsgRoleToString(M.Role));
  Result.PutStr('content', M.Content);
  if M.Name <> ''       then Result.PutStr('name',         M.Name);
  if M.ToolCallId <> '' then Result.PutStr('tool_call_id', M.ToolCallId);
  { What the model thought in this round, for a reader of the transcript.
    Never sent to a model. Omitted when empty, as in every older file. }
  if M.Thinking <> '' then Result.PutStr('thinking', M.Thinking);
  { The turn clock the message was sent with (TMessage.Clock), so the
    next turn sends it unchanged. Omitted when empty, as in every older
    file. }
  if M.Clock <> '' then Result.PutStr('clock', M.Clock);
  if WithCarry and (M.ReasoningCarry <> '') then
    Result.PutStr('reasoning_carry', M.ReasoningCarry);
  if Length(M.ToolCalls) > 0 then
  begin
    Arr := TJsonArray.Create;
    for i := 0 to High(M.ToolCalls) do
    begin
      TCO := ToolCallToJSON(M.ToolCalls[i]);
      Arr.AddObject(TCO);
    end;
    Result.PutArray('tool_calls', Arr);
  end;
  (* Pictures the person attached: the saved file and its type, never the
     bytes (PasClaw.Providers.MessageImage). Omitted when there are none,
     as in every older file. *)
  if Length(M.Images) > 0 then
  begin
    Arr := TJsonArray.Create;
    for i := 0 to High(M.Images) do
    begin
      TCO := TJsonObject.Create;
      TCO.PutStr('mime', M.Images[i].Mime);
      TCO.PutStr('path', M.Images[i].Path);
      Arr.AddObject(TCO);
    end;
    Result.PutArray('images', Arr);
  end;
end;

procedure MessageFromJSON(const Obj: TJsonObject; out M: TMessage);
var
  Arr: TJsonArray;
  TCO: TJsonObject;
  i: Integer;
begin
  M.Role       := MsgRoleFromString(Obj.GetStr('role', 'user'));
  M.Content    := Obj.GetStr('content',      '');
  M.Name       := Obj.GetStr('name',         '');
  M.ToolCallId := Obj.GetStr('tool_call_id', '');
  M.Thinking   := Obj.GetStr('thinking',     '');
  M.ReasoningCarry := Obj.GetStr('reasoning_carry', '');
  M.Clock      := Obj.GetStr('clock',        '');
  SetLength(M.ToolCalls, 0);
  Arr := Obj.ChildArray('tool_calls');
  if Arr <> nil then
  try
    SetLength(M.ToolCalls, Arr.Count);
    for i := 0 to Arr.Count - 1 do
    begin
      TCO := Arr.ItemObject(i);
      if TCO = nil then Continue;
      try
        ToolCallFromJSON(TCO, M.ToolCalls[i]);
      finally
        TCO.Free;
      end;
    end;
  finally
    Arr.Free;
  end;
  SetLength(M.Images, 0);
  Arr := Obj.ChildArray('images');
  if Arr <> nil then
  try
    for i := 0 to Arr.Count - 1 do
    begin
      TCO := Arr.ItemObject(i);
      if TCO = nil then Continue;
      try
        if TCO.GetStr('path', '') = '' then Continue;
        SetLength(M.Images, Length(M.Images) + 1);
        M.Images[High(M.Images)].Mime := TCO.GetStr('mime', '');
        M.Images[High(M.Images)].Path := TCO.GetStr('path', '');
      finally
        TCO.Free;
      end;
    end;
  finally
    Arr.Free;
  end;
end;

function SessionLogPath(const Id: string): string;
begin
  if not IsSafeSessionId(Id) then Exit('');
  { An archive has no record of its own -- ".orig.log.jsonl" and
    ".log.log.jsonl" are both nonsense, and the same chokepoint
    argument SessionPath makes applies here. }
  if IsSessionArchiveId(Id) then Exit('');
  Result := JoinPath(SessionsDir, Id + '.log.jsonl');
end;

function HasSessionLog(const Id: string): Boolean;
var
  P: string;
begin
  P := SessionLogPath(Id);
  Result := (P <> '') and FileExists(P);
end;

function AppendSessionLog(const Id: string; const Msgs: TMessageArray): Integer;
var
  P, Line, Tagged: string;
  i: Integer;
  Obj: TJsonObject;
  F: TFileStream;
  Bytes: TBytes;
begin
  Result := 0;
  P := SessionLogPath(Id);
  if (P = '') or (Length(Msgs) = 0) then Exit;
  try
    EnsureSessionsDir;
    if FileExists(P) then
    begin
      F := TFileStream.Create(P, fmOpenReadWrite or fmShareDenyWrite);
      F.Seek(Int64(0), soEnd);
    end
    else
      F := TFileStream.Create(P, fmCreate);
    try
      Line := '';
      for i := 0 to High(Msgs) do
      begin
        Obj := MessageToJSON(Msgs[i]);
        try
          { One line per message -- the newline IS the record separator,
            and ToJSON emits no raw newlines of its own. }
          Line := Line + Obj.ToJSON + #10;
        finally
          Obj.Free;
        end;
        Inc(Result);
      end;
      if Line <> '' then
      begin
        { Retag before GetBytes, for the reason WriteFileText does: an
          untagged string is read as the system codepage and non-ASCII
          gets double-encoded on the way to disk. }
        Tagged := Line;
        TagUTF8(Tagged);
        Bytes := TEncoding.UTF8.GetBytes(Tagged);
        if Length(Bytes) > 0 then F.WriteBuffer(Bytes[0], Length(Bytes));
      end;
    finally
      F.Free;
    end;
  except
    on E: Exception do
    begin
      LogWarn('session: could not append the transcript log for %s: %s',
              [Id, E.Message]);
      Result := 0;
    end;
  end;
end;

function ReadSessionLog(const Id: string; Offset, Limit: Integer;
                        out Total: Integer): TMessageArray;
var
  P, Line: string;
  L: TStringList;
  i, Idx, First, Last, N: Integer;
  Obj: TJsonObject;
  M: TMessage;
begin
  Total := 0;
  SetLength(Result, 0);
  P := SessionLogPath(Id);
  if (P = '') or (not FileExists(P)) then Exit;
  L := TStringList.Create;
  try
    try
      { The log is written as explicit UTF-8 a few dozen lines up; read it
        back the same way. LoadFromFile without an encoding would decode it
        as ANSI on Delphi and hand back mojibake for every CJK turn. }
      L.Text := ReadFileText(P);
    except
      on E: Exception do
      begin
        LogWarn('session: could not read the transcript log for %s: %s',
                [Id, E.Message]);
        Exit;
      end;
    end;
    { Blank trailing lines are an artefact of the separator, not
      records. Count what is real before choosing the window. }
    N := 0;
    for i := 0 to L.Count - 1 do
      if Trim(L[i]) <> '' then Inc(N);
    Total := N;
    if N = 0 then Exit;

    if Offset < 0 then Offset := 0;
    if Offset >= N then Exit;
    First := Offset;
    if Limit <= 0 then Last := N - 1
    else Last := Offset + Limit - 1;
    if Last > N - 1 then Last := N - 1;

    SetLength(Result, Last - First + 1);
    N := 0;                     { index across the real (non-blank) lines }
    i := 0;                     { index into Result }
    for Idx := 0 to L.Count - 1 do
    begin
      Line := Trim(L[Idx]);
      if Line = '' then Continue;
      if (N >= First) and (N <= Last) then
      begin
        M := Default(TMessage);
        try
          Obj := TJsonObject.Parse(Line);
          try
            MessageFromJSON(Obj, M);
          finally
            Obj.Free;
          end;
        except
          { An unreadable line is one lost message, not a lost history:
            keep the slot, say so, and carry on. }
          on E: Exception do
          begin
            M := Default(TMessage);
            M.Role := mrAssistant;
            M.Content := '(unreadable log entry)';
          end;
        end;
        Result[i] := M;
        Inc(i);
      end;
      Inc(N);
      if N > Last then Break;
    end;
    SetLength(Result, i);
  finally
    L.Free;
  end;
end;

function SessionLogCount(const Id: string): Integer;
var
  Total: Integer;
begin
  ReadSessionLog(Id, MaxInt, 0, Total);   { window past the end: counts only }
  Result := Total;
end;

var
  GTurnLocks: TStringList = nil;          { Id -> TCriticalSection }
  GTurnLocksLock: TCriticalSection = nil;
  { Session file -> project, for LinkSessionProject. Keyed by the file
    rather than the id: desktop-<project> ids repeat across workspaces. }
  GSessionProjects: TStringList = nil;
  GSessionProjectsLock: TCriticalSection = nil;

procedure LinkSessionProject(const Id, Project: string);
var
  Path: string;
begin
  if Trim(Project) = '' then Exit;
  Path := SessionPath(Id);
  if Path = '' then Exit;
  GSessionProjectsLock.Enter;
  try
    GSessionProjects.Values[Path] := Project;
  finally
    GSessionProjectsLock.Leave;
  end;
end;

function PendingSessionProject(const Id: string): string;
var
  Path: string;
begin
  Result := '';
  Path := SessionPath(Id);
  if Path = '' then Exit;
  GSessionProjectsLock.Enter;
  try
    Result := GSessionProjects.Values[Path];
  finally
    GSessionProjectsLock.Leave;
  end;
end;

procedure ForgetSessionProject(const Id: string);
var
  Path: string;
  I: Integer;
begin
  Path := SessionPath(Id);
  if Path = '' then Exit;
  GSessionProjectsLock.Enter;
  try
    I := GSessionProjects.IndexOfName(Path);
    if I >= 0 then GSessionProjects.Delete(I);
  finally
    GSessionProjectsLock.Leave;
  end;
end;

procedure ApplyPendingProject(var Meta: TSessionMeta);
var
  P: string;
begin
  P := PendingSessionProject(Meta.Id);
  if P <> '' then Meta.Project := P;
end;

function SessionTurnLock(const Id: string): TCriticalSection;
var
  Idx: Integer;
begin
  GTurnLocksLock.Enter;
  try
    Idx := GTurnLocks.IndexOf(Id);
    if Idx >= 0 then
      Result := TCriticalSection(GTurnLocks.Objects[Idx])
    else
    begin
      Result := TCriticalSection.Create;
      GTurnLocks.AddObject(Id, Result);
    end;
  finally
    GTurnLocksLock.Leave;
  end;
end;

function TryHoldSessionTurns(out Held: TArray<TCriticalSection>): Boolean;
var
  I, N: Integer;
  L: TCriticalSection;
begin
  Result := True;
  SetLength(Held, 0);
  GTurnLocksLock.Enter;
  try
    SetLength(Held, GTurnLocks.Count);
    N := 0;
    for I := 0 to GTurnLocks.Count - 1 do
    begin
      L := TCriticalSection(GTurnLocks.Objects[I]);
      if not L.TryEnter then
      begin
        Result := False;
        Break;
      end;
      Held[N] := L;
      Inc(N);
    end;
    SetLength(Held, N);
  finally
    GTurnLocksLock.Leave;
  end;
  if not Result then
  begin
    ReleaseSessionTurns(Held);
    SetLength(Held, 0);
  end;
end;

procedure ReleaseSessionTurns(const Held: TArray<TCriticalSection>);
var
  I: Integer;
begin
  for I := High(Held) downto 0 do
    Held[I].Leave;
end;

function SessionExportMessages(const Id: string): TMessageArray;
var
  Total: Integer;
  S: TSession;
  i: Integer;
begin
  if HasSessionLog(Id) then
  begin
    Result := ReadSessionLog(Id, 0, 0, Total);
    if Total > 0 then Exit;
  end;
  SetLength(Result, 0);
  S := TSession.Create(Id);
  try
    SetLength(Result, Length(S.Messages));
    for i := 0 to High(S.Messages) do
      Result[i] := S.Messages[i];
  finally
    S.Free;
  end;
end;

var
  PinLock: TCriticalSection;   { SetSessionPinned, one at a time in this process }

function LegacyFilePinnedAt(const Id: string): Int64; forward;

function SessionPinPath(const Id: string): string;
begin
  if (not IsSafeSessionId(Id)) or IsSessionArchiveId(Id) then Exit('');
  Result := JoinPath(SessionsDir, Id + '.pin');
end;

(* What the pin file says: the unix time, 0 for "not pinned". Default when
   there is no pin file (or it cannot be read after a few tries: on
   Windows a reader can meet the file in the instant it is replaced). *)
function StoredPinOr(const Id: string; Default: Int64): Int64;
var
  Path: string;
  Attempt: Integer;
begin
  Result := Default;
  Path := SessionPinPath(Id);
  if Path = '' then Exit;
  for Attempt := 1 to 5 do
  begin
    if not FileExists(Path) then Exit;
    try
      Result := StrToInt64Def(Trim(ReadFileText(Path)), 0);
      if Result < 0 then Result := 0;
      Exit;
    except
      Sleep(2);
    end;
  end;
end;

(* Write the pin file: At > 0 pins; 0 removes the file, or leaves "0" in
   it when the session file still says pinned_at (an older file), which
   would otherwise be read as a pin again.

   OnlyIfAbsent is for moving an older file's pin over: it must not
   replace a pin file made meanwhile. Windows' rename refuses an existing
   target; elsewhere a hard link does. *)
procedure WritePinFile(const Id: string; At: Int64; OnlyIfAbsent: Boolean);
var
  Path, Tmp: string;
begin
  Path := SessionPinPath(Id);
  if Path = '' then Exit;
  try
    if OnlyIfAbsent then
    begin
      if FileExists(Path) then Exit;
      Tmp := Path + '.' + IntToStr(Random(MaxInt)) + '.new';
      WriteFileText(Tmp, IntToStr(At));
      {$IF Defined(FPC) and Defined(UNIX)}
      fpLink(PChar(Tmp), PChar(Path));
      SysUtils.DeleteFile(Tmp);
      {$ELSE}
      {$IFDEF MSWINDOWS}
      if not RenameFile(Tmp, Path) then SysUtils.DeleteFile(Tmp);
      {$ELSE}
      if FileExists(Path) or not RenameFile(Tmp, Path) then
        SysUtils.DeleteFile(Tmp);
      {$ENDIF}
      {$IFEND}
      Exit;
    end;
    if At > 0 then
      WriteFileTextAtomic(Path, IntToStr(At))
    else if LegacyFilePinnedAt(Id) > 0 then
      WriteFileTextAtomic(Path, '0')
    else if FileExists(Path) then
      SysUtils.DeleteFile(Path);
  except
    on E: Exception do
      LogWarn('session %s: pin not written (%s)', [Id, E.Message]);
  end;
end;

{ An export's meta carries the pin, which the session file does not. }
procedure PutExportPin(Root: TJsonObject; At: Int64);
var
  MetaObj: TJsonObject;
begin
  MetaObj := Root.ChildObject('meta');
  if MetaObj = nil then Exit;
  try
    MetaObj.Remove('pinned_at');
    if At > 0 then MetaObj.PutInt('pinned_at', At);
  finally
    MetaObj.Free;
  end;
end;

function ExportSessionJSON(const Id: string; out Body, Err: string): Boolean;
var
  Root, MsgObj: TJsonObject;
  Arr: TJsonArray;
  Msgs: TMessageArray;
  i: Integer;
  Path: string;
begin
  Result := False;
  Body := '';
  Err := '';
  Path := SessionPath(Id);
  if (Path = '') or (not FileExists(Path)) then
  begin
    Err := 'no such session: ' + Id;
    Exit;
  end;
  try
    { The live document, verbatim, so meta and the web UI's tool-detail
      blob survive untouched -- then the messages swapped for the full
      record. A session with no record round-trips byte-compatibly in
      content (same messages back in). }
    Root := TJsonObject.Parse(ReadFileText(Path));
    try
      { The pin travels in meta, though it is stored beside the file. }
      PutExportPin(Root, StoredSessionPinnedAt(Id));
      Msgs := SessionExportMessages(Id);
      Arr := TJsonArray.Create;
      for i := 0 to High(Msgs) do
      begin
        MsgObj := MessageToJSON(Msgs[i]);
        Arr.AddObject(MsgObj);   { takes ownership; sets MsgObj := nil }
      end;
      Root.PutArray('messages', Arr);
      Body := Root.ToJSON;
    finally
      Root.Free;
    end;
    Result := True;
  except
    on E: Exception do
      Err := 'could not read session ' + Id + ': ' + E.Message;
  end;
end;

{ Two messages are the same entry of the record: role, text, and the tool
  call they make or answer. }
function SameLoggedMessage(const A, B: TMessage): Boolean;
var
  i: Integer;
begin
  Result := (A.Role = B.Role) and (A.Content = B.Content) and
            (A.ToolCallId = B.ToolCallId) and
            (Length(A.ToolCalls) = Length(B.ToolCalls));
  if Result then
    for i := 0 to High(A.ToolCalls) do
      if A.ToolCalls[i].Id <> B.ToolCalls[i].Id then Exit(False);
end;

(* After a compaction: how many messages at the start of Live the record
   already accounts for. The tail the compaction kept was logged with the
   full history just before, so it is the record's END; anything in Live
   ahead of it is what the compaction put there in place of the dropped
   turns (a summary message, in the shape that keeps one in the array),
   never a message of its own. So: the first place in Live where a run
   matches the record's last messages, and the count up to that run's
   end -- the longest run at the earliest place. 0 when nothing lines up,
   and then everything alive is appended: a duplicate in the record is
   the lesser harm next to a lost message. *)
function LoggedPrefixAfterCompaction(const Id: string; const Live: TMessageArray): Integer;
var
  Total, N, S, K, i: Integer;
  Tail: TMessageArray;
  Same: Boolean;
begin
  Result := 0;
  Total := SessionLogCount(Id);
  N := Length(Live);
  if N > Total then N := Total;
  if N = 0 then Exit;
  Tail := ReadSessionLog(Id, Total - N, N, Total);
  N := Length(Tail);
  for S := 0 to High(Live) do
    for K := N downto 1 do
    begin
      if S + K > Length(Live) then Continue;
      Same := True;
      for i := 0 to K - 1 do
        if not SameLoggedMessage(Live[S + i], Tail[N - K + i]) then
        begin
          Same := False;
          Break;
        end;
      if Same then Exit(S + K);
    end;
end;

procedure LogSessionTurn(var Meta: TSessionMeta; const Messages: TMessageArray);
var
  Fresh: TMessageArray;
  i, Start: Integer;
begin
  if not IsSafeSessionId(Meta.Id) then Exit;

  (* A compaction happened since the last save: the live array was
     rebuilt around a summary, so the old count indexes an array that
     no longer exists. What survived the cut is a tail of the history
     the compaction hook logged just before it, so it is already in the
     record, at its end; what follows it in the live array came after
     the compaction -- the rest of that turn's tool calls and results,
     the reply -- and is not. So the count re-anchors to how much of
     the live array's start matches the record's end, and the rest is
     appended below. Before, the re-anchor took everything alive as
     logged, and a turn that kept working after a mid-turn compaction
     lost those messages from the record. *)
  if Meta.LogPending then
  begin
    Meta.LoggedCount := LoggedPrefixAfterCompaction(Meta.Id, Messages);
    Meta.LogPending  := False;
  end;

  Start := Meta.LoggedCount;
  if Start < 0 then Start := 0;
  if Start > Length(Messages) then
  begin
    { The live transcript got SHORTER without the compaction hook
      firing -- a /clear, a hand-edited file, a PUT that replaced it.
      There is no honest diff to take, so re-anchor rather than guess,
      and keep whatever the log already holds. }
    Meta.LoggedCount := Length(Messages);
    Exit;
  end;
  if Start = Length(Messages) then Exit;

  SetLength(Fresh, Length(Messages) - Start);
  for i := Start to High(Messages) do
    Fresh[i - Start] := Messages[i];
  { Advance the cursor by what was actually WRITTEN. The append is
    best-effort (a share-locked file, a full disk); counting messages a
    failed append never stored would leave a permanent gap in the record
    -- the next turn's diff would start past them and nothing ever
    retries. Counting only the appended tail leaves the rest eligible. }
  Meta.LoggedCount := Start + AppendSessionLog(Meta.Id, Fresh);
end;


constructor TSession.Create(const AId: string);
begin
  inherited Create;
  if AId = '' then
  begin
    Meta.Id        := NewSessionId;
    Meta.CreatedAt := NowUnix;
    Meta.UpdatedAt := Meta.CreatedAt;
    FExists := False;
    SetLength(Messages, 0);
  end
  else
    Load(AId);
end;

function TSession.MetaExists: Boolean;
begin
  Result := FExists;
end;

const
  WORKING_STATE_MAX_EDITED = 8;       { ring-buffer cap for EditedFiles }
  WORKING_STATE_CMD_CAP    = 200;     { LastShell truncation }

procedure WriteWorkingStateJSON(MetaObj: TJsonObject;
                                const W: TWorkingState);
{ Serialize Meta.WorkingState into a nested object on MetaObj. No
  object is added when every field is empty so a pre-feature
  session file's JSON shape stays untouched after a no-op save. }
var
  Obj: TJsonObject;
  Arr: TJsonArray;
  i: Integer;
begin
  if (Length(W.EditedFiles) = 0) and
     (W.LastShell = '') and
     (W.LastError = '') and
     (W.Updated = 0) then
    Exit;
  Obj := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    try
      for i := 0 to High(W.EditedFiles) do Arr.AddStr(W.EditedFiles[i]);
      Obj.PutArray('edited_files', Arr);
    except
      Arr.Free; raise;
    end;
    Obj.PutStr('last_shell', W.LastShell);
    Obj.PutStr('last_error', W.LastError);
    Obj.PutInt('updated_at', W.Updated);
    MetaObj.PutObject('working_state', Obj);
  except
    Obj.Free; raise;
  end;
end;

procedure ReadWorkingStateJSON(MetaObj: TJsonObject;
                               var W: TWorkingState);
var
  Obj: TJsonObject;
  Arr: TJsonArray;
  i: Integer;
begin
  W := Default(TWorkingState);
  Obj := MetaObj.ChildObject('working_state');
  if Obj = nil then Exit;
  try
    Arr := Obj.ChildArray('edited_files');
    if Arr <> nil then
    try
      SetLength(W.EditedFiles, Arr.Count);
      for i := 0 to Arr.Count - 1 do
        W.EditedFiles[i] := Arr.ItemStr(i, '');
    finally
      Arr.Free;
    end;
    W.LastShell := Obj.GetStr('last_shell', '');
    W.LastError := Obj.GetStr('last_error', '');
    W.Updated   := Obj.GetInt('updated_at',  0);
  finally
    Obj.Free;
  end;
end;

procedure WriteSessionStatsJSON(MetaObj: TJsonObject;
                                const S: TSessionStats);
{ Persist the stats record into the session meta JSON. Skips the
  block entirely when every counter is zero so a stats-off session
  produces byte-identical output to the pre-feature schema -- no
  diff to review, no migration concern. }
var
  Obj: TJsonObject;
begin
  if (S.InputTokens = 0) and (S.OutputTokens = 0) and
     (S.CacheReadTokens = 0) and (S.CacheCreatedTokens = 0) and
     (S.Turns = 0) and (S.ToolCalls = 0) and
     (S.TruncationBytesSaved = 0) then
    Exit;
  Obj := TJsonObject.Create;
  try
    Obj.PutInt('input_tokens',           S.InputTokens);
    Obj.PutInt('output_tokens',          S.OutputTokens);
    Obj.PutInt('cache_read_tokens',      S.CacheReadTokens);
    Obj.PutInt('cache_created_tokens',   S.CacheCreatedTokens);
    Obj.PutInt('turns',                  S.Turns);
    Obj.PutInt('tool_calls',             S.ToolCalls);
    Obj.PutInt('truncation_bytes_saved', S.TruncationBytesSaved);
    MetaObj.PutObject('stats', Obj);
  except
    Obj.Free; raise;
  end;
end;

procedure ReadSessionStatsJSON(MetaObj: TJsonObject; var S: TSessionStats);
var
  Obj: TJsonObject;
begin
  S := Default(TSessionStats);
  Obj := MetaObj.ChildObject('stats');
  if Obj = nil then Exit;
  try
    S.InputTokens          := Obj.GetInt('input_tokens',           0);
    S.OutputTokens         := Obj.GetInt('output_tokens',          0);
    S.CacheReadTokens      := Obj.GetInt('cache_read_tokens',      0);
    S.CacheCreatedTokens   := Obj.GetInt('cache_created_tokens',   0);
    S.Turns                := Obj.GetInt('turns',                  0);
    S.ToolCalls            := Obj.GetInt('tool_calls',             0);
    S.TruncationBytesSaved := Obj.GetInt('truncation_bytes_saved', 0);
  finally
    Obj.Free;
  end;
end;

function ParseFsArg(const ArgsJSON, Field: string): string;
{ Extract a string argument from a tool call's JSON args. Used to
  pull `path` out of fs_write / fs_edit_hashline calls and
  `command` (or fall back to a snippet of the full JSON) out of
  shell_exec. Returns '' on parse failure -- caller treats that
  as "skip this call" rather than crashing the loop. }
var
  Obj: TJsonObject;
begin
  Result := '';
  if Trim(ArgsJSON) = '' then Exit;
  try
    try
      Obj := TJsonObject.Parse(ArgsJSON);
    except
      Exit;
    end;
    if Obj = nil then Exit;
    try
      Result := Obj.GetStr(Field, '');
    finally
      Obj.Free;
    end;
  except
    Result := '';
  end;
end;

procedure CollectPatchPaths(const PatchText: string; out Paths: TEditedFilesArray;
                            IncludeDeletes: Boolean);
{ Pull file paths out of a patch body, covering both formats the file
  tools emit: apply_patch's envelope ("*** Add File: p" / "*** Update
  File: p" / "*** Move to: p") and the hashline patch header ("|p#hash").
  Deletes are skipped unless asked for -- for the working state the file
  is gone, nothing to record as edited. }
var
  Lines: TStringList;
  i: Integer;
  L, P: string;
  H: Integer;

  procedure Add(const S: string);
  begin
    if Trim(S) = '' then Exit;
    SetLength(Paths, Length(Paths) + 1);
    Paths[High(Paths)] := Trim(S);
  end;

begin
  SetLength(Paths, 0);
  if Trim(PatchText) = '' then Exit;
  Lines := TStringList.Create;
  try
    Lines.Text := PatchText;
    for i := 0 to Lines.Count - 1 do
    begin
      L := Trim(Lines[i]);
      if Copy(L, 1, Length('*** Add File: ')) = '*** Add File: ' then
        Add(Copy(L, Length('*** Add File: ') + 1, MaxInt))
      else if Copy(L, 1, Length('*** Update File: ')) = '*** Update File: ' then
        Add(Copy(L, Length('*** Update File: ') + 1, MaxInt))
      else if Copy(L, 1, Length('*** Move to: ')) = '*** Move to: ' then
        Add(Copy(L, Length('*** Move to: ') + 1, MaxInt))
      else if IncludeDeletes and
              (Copy(L, 1, Length('*** Delete File: ')) = '*** Delete File: ') then
        Add(Copy(L, Length('*** Delete File: ') + 1, MaxInt))
      else if Copy(L, 1, Length(HL_FILE_PREFIX)) = HL_FILE_PREFIX then
      begin
        { hashline patch header: <prefix>path<sep>hash (e.g. ¶src/x.pas#a1b2) }
        P := Copy(L, Length(HL_FILE_PREFIX) + 1, MaxInt);
        H := Pos(HL_FILE_HASH_SEP, P);
        if H > 0 then P := Copy(P, 1, H - 1);
        Add(P);
      end;
    end;
  finally
    Lines.Free;
  end;
end;

procedure PushEditedFile(var W: TWorkingState; const Path: string);
{ Move-to-front a path: dedupe by exact match, drop the oldest if
  we'd exceed WORKING_STATE_MAX_EDITED. Keeps the array newest-
  first so the formatted block reads chronologically backward. }
var
  i: Integer;
  Tmp: TEditedFilesArray;     { named-type alias so the W.EditedFiles
                                assignment below doesn't trip dcc64's
                                strict-array E2008. }
begin
  if Path = '' then Exit;
  SetLength(Tmp, 1);
  Tmp[0] := Path;
  for i := 0 to High(W.EditedFiles) do
    if W.EditedFiles[i] <> Path then
    begin
      SetLength(Tmp, Length(Tmp) + 1);
      Tmp[High(Tmp)] := W.EditedFiles[i];
      if Length(Tmp) >= WORKING_STATE_MAX_EDITED then Break;
    end;
  W.EditedFiles := Tmp;
end;

procedure UpdateWorkingStateAfterTurn(var Meta: TSessionMeta;
                                      const Hist: TMessageArray);
var
  i, k, pp: Integer;
  Call: TToolCall;
  Path, Cmd, Body: string;
  PatchPaths: TEditedFilesArray;
  Changed: Boolean;
begin
  Changed := False;

  { Pass 1: assistant turns drive EditedFiles / LastShell from
    tool_calls. fs_write + fs_edit_hashline both carry a `path`
    arg; shell_exec carries `command`. Anything else is ignored
    for working-state purposes -- the model is free to call them
    without polluting the cross-turn snapshot. }
  for i := 0 to High(Hist) do
  begin
    if Hist[i].Role <> mrAssistant then Continue;
    for k := 0 to High(Hist[i].ToolCalls) do
    begin
      Call := Hist[i].ToolCalls[k];
      if (Call.Func.Name = 'write_file') or
         (Call.Func.Name = 'append_file') or
         (Call.Func.Name = 'edit_file') or
         (Call.Func.Name = 'apply_patch') or
         (Call.Func.Name = 'fs_write') or          { back-compat aliases }
         (Call.Func.Name = 'fs_edit_hashline') then
      begin
        Path := ParseFsArg(Call.Func.Arguments, 'path');
        if Path <> '' then
        begin
          PushEditedFile(Meta.WorkingState, Path);
          Changed := True;
        end
        else
        begin
          { No plain `path` arg -> a patch-carrying call (apply_patch's
            envelope, or edit_file/fs_edit_hashline in hashline mode). Pull
            every touched path out of the `patch` body so patch-written
            files aren't silently dropped from the working state. }
          CollectPatchPaths(ParseFsArg(Call.Func.Arguments, 'patch'), PatchPaths);
          for pp := 0 to High(PatchPaths) do
          begin
            PushEditedFile(Meta.WorkingState, PatchPaths[pp]);
            Changed := True;
          end;
        end;
      end
      else if Call.Func.Name = 'shell_exec' then
      begin
        Cmd := ParseFsArg(Call.Func.Arguments, 'command');
        if Cmd <> '' then
        begin
          if Length(Cmd) > WORKING_STATE_CMD_CAP then
            Cmd := Copy(Cmd, 1, WORKING_STATE_CMD_CAP) + '...';
          Meta.WorkingState.LastShell := Cmd;
          Changed := True;
        end;
      end;
    end;
  end;

  { Pass 2: tool messages prefixed with 'ERROR:' carry the most
    recent tool-side failure. The transcript usually shows them
    inline but a compaction pass may drop them; LastError keeps
    the most recent one visible to the resumed turn. }
  for i := 0 to High(Hist) do
  begin
    if Hist[i].Role <> mrTool then Continue;
    Body := Hist[i].Content;
    if (Length(Body) >= 6) and (Copy(Body, 1, 6) = 'ERROR:') then
    begin
      Meta.WorkingState.LastError := Trim(Copy(Body, 7, MaxInt));
      Changed := True;
    end;
  end;

  if Changed then Meta.WorkingState.Updated := NowUnix;
end;

procedure AccumulateTurnStats(var Meta: TSessionMeta;
                              InputTokens, OutputTokens,
                              CacheReadTokens, CacheCreatedTokens: Int64;
                              ToolCallsDelta, TruncationBytesDelta: Int64);
begin
  Inc(Meta.Stats.InputTokens,          InputTokens);
  Inc(Meta.Stats.OutputTokens,         OutputTokens);
  Inc(Meta.Stats.CacheReadTokens,      CacheReadTokens);
  Inc(Meta.Stats.CacheCreatedTokens,   CacheCreatedTokens);
  Inc(Meta.Stats.Turns,                1);
  Inc(Meta.Stats.ToolCalls,            ToolCallsDelta);
  Inc(Meta.Stats.TruncationBytesSaved, TruncationBytesDelta);
end;

function MergeSessionContext(const Stored, Fresh: TMessageArray): TMessageArray;
var
  i, Kept: Integer;
begin
  SetLength(Result, Length(Stored) + Length(Fresh));
  Kept := 0;
  for i := 0 to High(Stored) do
  begin
    if Stored[i].Role = mrSystem then Continue;
    Result[Kept] := Stored[i];
    Inc(Kept);
  end;
  for i := 0 to High(Fresh) do
    Result[Kept + i] := Fresh[i];
  SetLength(Result, Kept + Length(Fresh));
end;

function RewindSessionContext(const Stored: TMessageArray; const FromText: string;
                              Count: Integer): TMessageArray;
var
  i, Seen, Cut: Integer;
begin
  Result := Copy(Stored, 0, Length(Stored));
  if (Count <= 0) or (Trim(FromText) = '') then Exit;
  Seen := 0;
  Cut := -1;
  for i := High(Stored) downto 0 do
    if Stored[i].Role = mrUser then
    begin
      Inc(Seen);
      if Seen = Count then
      begin
        Cut := i;
        Break;
      end;
    end;
  if (Cut < 0) or (Trim(Stored[Cut].Content) <> Trim(FromText)) then Exit;
  SetLength(Result, Cut);
end;

function FormatWorkingStateBlock(const Meta: TSessionMeta): string;
var
  i: Integer;
  Edited, Sep: string;
begin
  Result := '';
  if (Length(Meta.WorkingState.EditedFiles) = 0) and
     (Meta.WorkingState.LastShell = '') and
     (Meta.WorkingState.LastError = '') then
    Exit;

  Result := WorkingStateHeader + sLineBreak;

  if Length(Meta.WorkingState.EditedFiles) > 0 then
  begin
    Edited := '';
    for i := 0 to High(Meta.WorkingState.EditedFiles) do
    begin
      if Edited = '' then Sep := '' else Sep := ', ';
      Edited := Edited + Sep + Meta.WorkingState.EditedFiles[i];
    end;
    Result := Result + 'Recently edited: ' + Edited + sLineBreak;
  end;
  if Meta.WorkingState.LastShell <> '' then
    Result := Result + 'Last shell: ' + Meta.WorkingState.LastShell + sLineBreak;
  if Meta.WorkingState.LastError <> '' then
    Result := Result + 'Last tool error: ' + Meta.WorkingState.LastError + sLineBreak;
end;

function ToolDetailEntryCount(const Raw: string): Integer;
{ Top-level element count of the tool_details blob (a bare JSON array).
  Unparseable input returns MaxInt so the staleness guard in Save drops it
  rather than persisting garbage. }
var
  Root: TJsonObject;
  Arr: TJsonArray;
begin
  Result := MaxInt;
  try
    Root := TJsonObject.Parse('{"d":' + Raw + '}');
    if Root = nil then Exit;
    try
      Arr := Root.ChildArray('d');
      if Arr <> nil then
      try
        Result := Arr.Count;
      finally
        Arr.Free;
      end;
    finally
      Root.Free;
    end;
  except
    Result := MaxInt;
  end;
end;

function TSession.RecordJSON: string;
var
  Root, MetaObj, MsgObj: TJsonObject;
  Arr: TJsonArray;
  i, TurnStart: Integer;
begin
  Root := TJsonObject.Create;
  try
    MetaObj := TJsonObject.Create;
    MetaObj.PutStr('id',                     Meta.Id);
    MetaObj.PutInt('created_at',             Meta.CreatedAt);
    MetaObj.PutInt('updated_at',             Meta.UpdatedAt);
    MetaObj.PutStr('title',                  Meta.Title);
    MetaObj.PutStr('model',                  Meta.Model);
    MetaObj.PutStr('provider',               Meta.Provider);
    MetaObj.PutStr('profile',                Meta.Profile);
    if Meta.Location <> '' then MetaObj.PutStr('location', Meta.Location);
    MetaObj.PutStr('system_prompt_override', Meta.SystemPromptOverride);
    { Omitted at their defaults so a session that never compacted keeps
      a JSON byte-identical to the pre-feature schema. }
    if Meta.LoggedCount > 0 then MetaObj.PutInt('logged_count', Meta.LoggedCount);
    if Meta.LogPending then MetaObj.PutBool('log_pending', True);
    if Meta.Project <> '' then MetaObj.PutStr('project', Meta.Project);
    { No pinned_at: the pin has a file of its own (SetSessionPinned). }
    WriteWorkingStateJSON(MetaObj, Meta.WorkingState);
    WriteSessionStatsJSON(MetaObj, Meta.Stats);
    Root.PutObject('meta', MetaObj);

    { The provider's reasoning blobs are kept for the turn still in
      progress only -- the messages after the last user turn, which is
      all a provider ever sends them for. }
    TurnStart := -1;
    for i := 0 to High(Messages) do
      if Messages[i].Role = mrUser then TurnStart := i;
    Arr := TJsonArray.Create;
    for i := 0 to High(Messages) do
    begin
      MsgObj := MessageToJSON(Messages[i], i > TurnStart);
      Arr.AddObject(MsgObj);   { takes ownership; sets MsgObj := nil }
    end;
    Root.PutArray('messages', Arr);

    { Opaque tool-detail blob, emitted verbatim when present -- but only
      when it can still be index-aligned to THIS transcript. Callers other
      than the web UI's SaveSessionFromBody mutate Messages directly (TUI
      /clear, resume paths persisting a compacted FinalMessages); a blob
      with MORE entries than the transcript is definitely stale and would
      overlay old args/results onto unrelated turns by index on the next
      web reload -- drop it. A blob with fewer/equal entries stays: the
      append-only resume case keeps earlier indexes pointing at the same
      original turns, so their detail remains correct. }
    if Trim(ToolDetail) <> '' then
    begin
      if ToolDetailEntryCount(ToolDetail) > Length(Messages) then
        ToolDetail := ''
      else
        Root.PutRaw('tool_details', ToolDetail);
    end;

    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

{ TmpPath takes Path's place. POSIX rename(2) is atomic and overwrites;
  Windows MoveFile requires the destination not exist -- delete first. }
procedure ReplaceSessionFile(const TmpPath, Path: string);
begin
  {$IFDEF MSWINDOWS}
  if FileExists(Path) then SysUtils.DeleteFile(Path);
  {$ENDIF}
  if not RenameFile(TmpPath, Path) then
  begin
    SysUtils.DeleteFile(TmpPath);
    raise Exception.CreateFmt('session file: rename %s -> %s failed', [TmpPath, Path]);
  end;
end;

procedure TSession.Save;
var
  Path, TmpPath: string;
  FirstSave: Boolean;
begin
  Path := SessionPath(Meta.Id);
  if Path = '' then
    raise EArgumentException.CreateFmt('Session.Save: unsafe id %s', [Meta.Id]);
  { First save stamps where the session works. The sandbox workspace is
    the directory the tools resolve against, which is the one a resume
    should return to; '' before ConfigureSandbox (embedders) stays ''. }
  if Meta.Location = '' then Meta.Location := CurrentWorkspace;
  ApplyPendingProject(Meta);
  EnsureSessionsDir;
  { The pin is not written here: it has a file of its own, so that this
    save and a pin can never overwrite each other (SetSessionPinned). A
    session saved for the first time -- an import, whose meta may say
    pinned_at -- hands its pin over to that file. }
  FirstSave := not FileExists(Path);

  { Atomic write: tmp file + rename. A crash partway through
    SaveToFile would otherwise leave a half-written JSON that Load
    can't parse, defeating the "your conversation survives Ctrl-C"
    promise. Codex P2 on PR #117. }
  TmpPath := Path + '.tmp';
  (* WriteFileText, not TStringList.SaveToFile. Without an encoding
     argument, Delphi's TStrings.SaveToFile writes TEncoding.Default --
     the system ANSI codepage on Windows -- so every non-ASCII
     character in a transcript became '?' (or GBK bytes the UTF-8
     loader then mangled) on disk. FPC wrote the UTF-8 bytes through
     untouched, which is why the bug only showed on the Delphi build.
     The append-only transcript log below already encoded UTF-8
     explicitly; this is the same fix for the main record. Bug report:
     CJK typed in the TUI not showing in the session log. *)
  WriteFileText(TmpPath, RecordJSON);
  ReplaceSessionFile(TmpPath, Path);
  FExists := True;
  if FirstSave then
    WritePinFile(Meta.Id, Meta.PinnedAt, False)
  else
    Meta.PinnedAt := StoredPinOr(Meta.Id, Meta.PinnedAt);
end;

procedure TSession.Load(const AId: string);
var
  Path: string;
begin
  FExists := False;
  SetLength(Messages, 0);
  ToolDetail := '';
  Meta := Default(TSessionMeta);
  Meta.Id := AId;
  Path := SessionPath(AId);
  if Path = '' then Exit;          { unsafe id -- treat as not found }
  if not FileExists(Path) then Exit;

  { ReadFileText decodes UTF-8 on both arms. TStringList.LoadFromFile
    without an encoding decodes BOM-less UTF-8 as ANSI on Delphi, so a
    correctly written transcript came back as mojibake. }
  if LoadFromText(ReadFileText(Path)) then FExists := True;
  { LoadFromText left what the file says (an older file's pinned_at, else
    0). The pin file is the truth; an older file's pin moves into one. }
  if FExists then
  begin
    if (Meta.PinnedAt > 0) and not FileExists(SessionPinPath(AId)) then
      WritePinFile(AId, Meta.PinnedAt, True);
    Meta.PinnedAt := StoredPinOr(AId, Meta.PinnedAt);
  end;
  ApplyPendingProject(Meta);
end;

function TSession.LoadFromText(const Text: string): Boolean;
var
  Root, MetaObj, MsgObj: TJsonObject;
  Arr: TJsonArray;
  i: Integer;
  FallbackId: string;
begin
  Result := False;
  FallbackId := Meta.Id;           { keep the handle's id when the blob has none }
  SetLength(Messages, 0);
  ToolDetail := '';
  try
    Root := TJsonObject.Parse(Text);
  except
    Root := nil;
  end;
  if Root = nil then Exit;
    try
      MetaObj := Root.ChildObject('meta');
      if MetaObj <> nil then
      try
        Meta.Id                   := MetaObj.GetStr('id',                     FallbackId);
        Meta.CreatedAt            := MetaObj.GetInt('created_at',             0);
        Meta.UpdatedAt            := MetaObj.GetInt('updated_at',             0);
        Meta.Title                := MetaObj.GetStr('title',                  '');
        Meta.Model                := MetaObj.GetStr('model',                  '');
        Meta.Provider             := MetaObj.GetStr('provider',               '');
        Meta.Profile              := MetaObj.GetStr('profile',                '');
        Meta.Location             := MetaObj.GetStr('location',               '');
        Meta.SystemPromptOverride := MetaObj.GetStr('system_prompt_override', '');
        Meta.LoggedCount          := MetaObj.GetInt('logged_count',           0);
        Meta.LogPending           := MetaObj.GetBool('log_pending',           False);
        Meta.Project              := MetaObj.GetStr('project',                '');
        Meta.PinnedAt             := MetaObj.GetInt('pinned_at',              0);
        if Meta.PinnedAt < 0 then Meta.PinnedAt := 0;
        ReadWorkingStateJSON(MetaObj, Meta.WorkingState);
        ReadSessionStatsJSON (MetaObj, Meta.Stats);
      finally
        MetaObj.Free;
      end;
      Arr := Root.ChildArray('messages');
      if Arr <> nil then
      try
        SetLength(Messages, Arr.Count);
        for i := 0 to Arr.Count - 1 do
        begin
          MsgObj := Arr.ItemObject(i);
          if MsgObj = nil then Continue;
          try
            MessageFromJSON(MsgObj, Messages[i]);
          finally
            MsgObj.Free;
          end;
        end;
      finally
        Arr.Free;
      end;
      { Opaque tool-detail blob (web UI card bodies); kept verbatim. }
      Arr := Root.ChildArray('tool_details');
      if Arr <> nil then
      try
        ToolDetail := Arr.ToJSON;
      finally
        Arr.Free;
      end;
      Result := True;
    finally
      Root.Free;
    end;
end;

procedure TSession.Touch;
begin
  Meta.UpdatedAt := NowUnix;
end;

procedure TSession.ClearMessages;
begin
  SetLength(Messages, 0);
  { The web UI's tool-card blob is index-aligned to Messages; a cleared
    transcript makes it meaningless, and leaving it would overlay stale
    args/results onto whatever turns come next (TUI /clear then chat,
    reopened in the web UI). }
  ToolDetail := '';
end;

function TitleFromUserTurn(const Content: string): string;
const
  Head  = 'Attached file: ';
  Saved = ' -- saved in the workspace at that path';
var
  S, Line, Fence, Names, Name, PathPart: string;
  I, NL, LineEnd, FL, K, After, Close, Next, P: Integer;
  IsFence: Boolean;
begin
  S := Content;
  I := 1;
  Names := '';
  while Copy(S, I, Length(Head)) = Head do
  begin
    NL := Pos(#10, Copy(S, I, MaxInt));
    if NL > 0 then NL := NL + I - 1;
    if NL = 0 then LineEnd := Length(S) + 1 else LineEnd := NL;
    Line := Copy(S, I + Length(Head), LineEnd - I - Length(Head));
    P := Pos(' (', Line);
    if (P > 1) and ((Copy(Line, Length(Line) - Length(Saved) + 1, MaxInt) = Saved) or
                    (Copy(Line, Length(Line) - Length(Saved), MaxInt) = Saved + '.')) then
    begin
      { A file saved in the workspace: its path, then (type, size). }
      PathPart := Copy(Line, 1, P - 1);
      Name := PathPart;
      K := LastDelimiter('/\', Name);
      if K > 0 then Name := Copy(Name, K + 1, MaxInt);
      Next := LineEnd;
    end
    else
    begin
      { A text file inlined: the name, then a fence of 3+ backticks on its
        own line, the contents, and the same fence again. }
      if (NL = 0) or (Trim(Line) = '') then Break;
      FL := Pos(#10, Copy(S, NL + 1, MaxInt));
      if FL = 0 then Break;
      FL := FL + NL;
      Fence := Copy(S, NL + 1, FL - NL - 1);
      IsFence := Length(Fence) >= 3;
      for K := 1 to Length(Fence) do
        if Fence[K] <> '`' then IsFence := False;
      if not IsFence then Break;
      Close := 0;
      K := FL;
      while K <= Length(S) do
      begin
        if (S[K] = #10) and (Copy(S, K + 1, Length(Fence)) = Fence) then
        begin
          After := K + 1 + Length(Fence);
          if (After > Length(S)) or (S[After] = #10) then
          begin
            Close := K;
            Break;
          end;
        end;
        Inc(K);
      end;
      if Close = 0 then Break;
      Name := Trim(Line);
      Next := Close + 1 + Length(Fence);
    end;
    if Names <> '' then Names := Names + ', ';
    Names := Names + Name;
    I := Next;
    if (I <= Length(S)) and (S[I] = #10) then Inc(I);
    if (I <= Length(S)) and (S[I] = #10) then Inc(I);
  end;
  if Names = '' then Exit(Content);
  Result := Trim(Copy(S, I, MaxInt));
  if Result = '' then Result := Names;
end;

procedure TSession.AutoTitle;
var
  i: Integer;
  Line: string;
const
  MaxTitleLen = 72;
begin
  if Trim(Meta.Title) <> '' then Exit;
  for i := 0 to High(Messages) do
    if Messages[i].Role = mrUser then
    begin
      Line := Trim(TitleFromUserTurn(Messages[i].Content));
      if Length(Line) > MaxTitleLen then
        Line := Copy(Line, 1, MaxTitleLen - 1) + '…';
      Meta.Title := Line;
      Exit;
    end;
end;

procedure SortSessionsNewestFirst(var Sessions: TSessionMetaArray);
{ Insertion sort, in-place, newest-first by UpdatedAt with
  CreatedAt and Id as secondary keys for stable tie-breaking.
  Insertion sort over an N-of-dozens array is plenty fast and
  keeps the implementation self-contained (no Generics.Defaults). }
var
  i, j: Integer;
  Pivot: TSessionMeta;

  function NewerThan(const A, B: TSessionMeta): Boolean;
  begin
    if A.UpdatedAt <> B.UpdatedAt then Exit(A.UpdatedAt > B.UpdatedAt);
    if A.CreatedAt <> B.CreatedAt then Exit(A.CreatedAt > B.CreatedAt);
    Result := A.Id > B.Id;
  end;

begin
  for i := 1 to High(Sessions) do
  begin
    Pivot := Sessions[i];
    j := i - 1;
    while (j >= 0) and NewerThan(Pivot, Sessions[j]) do
    begin
      Sessions[j + 1] := Sessions[j];
      Dec(j);
    end;
    Sessions[j + 1] := Pivot;
  end;
end;

function IsGatewayBucketSessionId(const Id: string): Boolean;
const
  Prefix = '_gateway_';
begin
  Result := (Length(Id) > Length(Prefix)) and
            (Copy(Id, 1, Length(Prefix)) = Prefix);
end;

function IsSubagentSessionId(const Id: string): Boolean;
begin
  { Whatever its case: on a file system that ignores case, "_SUBAGENT_x"
    opens the same file. }
  Result := (Length(Id) > Length(SubagentSessionPrefix)) and
            SameText(Copy(Id, 1, Length(SubagentSessionPrefix)), SubagentSessionPrefix);
end;

function ListSessionsOfKind(IncludeBuckets, Subagents: Boolean): TSessionMetaArray;
var
  SR: TSearchRec;
  Pattern, Id: string;
  TmpSess: TSession;
begin
  SetLength(Result, 0);
  Pattern := JoinPath(SessionsDir, '*.json');
  if FindFirst(Pattern, faAnyFile, SR) = 0 then
  try
    repeat
      if (SR.Attr and faDirectory) <> 0 then Continue;
      Id := ChangeFileExt(SR.Name, '');
      { Skip stray files (.tmp leftovers from a crashed Save, or
        anything a human dropped in here) -- only ids that round-trip
        through IsSafeSessionId are real sessions. }
      if not IsSafeSessionId(Id) then Continue;
      { Pre-prune archives are not sessions. "<id>.orig.json" leaves
        "<id>.orig", which IsSafeSessionId happily accepts -- a dot is
        a legal id character -- so without this every pruned session
        would show up twice, once as itself and once as a ghost that
        resume could open and quietly diverge from. }
      if IsSessionArchiveId(Id) then Continue;
      { A subagent's conversation is not a chat, and a chat is not one. }
      if IsSubagentSessionId(Id) <> Subagents then Continue;
      { Hide gateway bucket sessions from the TUI session pane and
        the `pasclaw session list` / `pasclaw learn` paths -- they
        are stats-only synthetic sessions, never carry messages,
        and would otherwise pollute the operator's session view
        with one entry per stateless gateway endpoint. The /v1/
        stats aggregator opts back in via IncludeBuckets=True. }
      if (not IncludeBuckets) and IsGatewayBucketSessionId(Id) then Continue;
      { Load only the meta; this is wasteful but the sessions tree is
        typically small (10s to low 100s) and ListSessions runs from
        an interactive command. If it grows: write a "headers only"
        Load. }
      TmpSess := TSession.Create(Id);
      try
        if TmpSess.MetaExists then
        begin
          SetLength(Result, Length(Result) + 1);
          Result[High(Result)] := TmpSess.Meta;
        end;
      finally
        TmpSess.Free;
      end;
    until FindNext(SR) <> 0;
  finally
    { Fully-qualified to disambiguate from Winapi.Windows.FindClose
      (which takes a Handle, not a TSearchRec) -- the impl uses now
      pulls Winapi.Windows in for the RenameFile inline expansion,
      and Delphi's name lookup picks the last-in-uses wins. }
    SysUtils.FindClose(SR);
  end;

  { Sort newest-first by UpdatedAt so the TUI session pane and the
    CLI `pasclaw session list` both surface the freshest session at
    the top -- which is almost always the one the operator wants to
    resume. Insertion sort: the list is small (10s to low 100s of
    sessions in practice) so the O(N^2) cost is irrelevant. Ties on
    UpdatedAt fall back to CreatedAt, then Id, so the order is
    deterministic even for sessions created and saved in the same
    second (e.g., the cron-side mass-spawn case). }
  SortSessionsNewestFirst(Result);
end;

function ListSessions(IncludeBuckets: Boolean = False): TSessionMetaArray;
begin
  Result := ListSessionsOfKind(IncludeBuckets, False);
end;

function ListSubagentSessions: TSessionMetaArray;
begin
  Result := ListSessionsOfKind(False, True);
end;

function DeleteSession(const Id: string): Boolean;
var
  Path, LogP: string;
begin
  Result := False;
  Path := SessionPath(Id);
  if Path = '' then Exit;                 { unsafe id }
  if not FileExists(Path) then Exit;
  { SysUtils.DeleteFile takes a string; Winapi.Windows.DeleteFile
    takes a PWideChar. Same shadowing as FindClose above. }
  Result := SysUtils.DeleteFile(Path);
  if Result then
  begin
    (* The record goes with it. Deleting a conversation and leaving its
       full transcript beside the gap would be worse than not having
       kept one -- the operator asked for it gone, and the log is the
       part that remembers what the live file had already forgotten. *)
    LogP := SessionLogPath(Id);
    if (LogP <> '') and FileExists(LogP) then
      SysUtils.DeleteFile(LogP);
    LogP := SessionPinPath(Id);
    if (LogP <> '') and FileExists(LogP) then
      SysUtils.DeleteFile(LogP);
    ForgetSessionProject(Id);
    LogInfo('session %s deleted', [Id]);
    if Assigned(GSessionDeletedHook) then
      try
        GSessionDeletedHook(Id);
      except
        { what a chat owned is best effort; the chat itself is gone }
      end;
  end;
end;

function SessionStatsEmpty(const S: TSessionStats): Boolean;
begin
  Result := (S.InputTokens = 0) and (S.OutputTokens = 0) and
            (S.CacheReadTokens = 0) and (S.CacheCreatedTokens = 0) and
            (S.Turns = 0) and (S.ToolCalls = 0) and
            (S.TruncationBytesSaved = 0);
end;

function ResetSessionStats(const Id: string;
                           BeforeReplace: TResetStatsProbe = nil): Boolean;
const
  MaxTries = 5;
var
  Path, TmpPath, Before: string;
  S: TSession;
  Attempt: Integer;
begin
  Result := False;
  Path := SessionPath(Id);
  if (Path = '') or not FileExists(Path) then Exit;
  { Not Save's "<file>.tmp": a process saving this session right now is
    writing that one. }
  TmpPath := Path + '.reset.tmp';
  for Attempt := 1 to MaxTries do
  begin
    Before := ReadFileText(Path);
    S := TSession.Create;
    try
      { As Load starts: nothing of the handle's own but the id. }
      S.Meta := Default(TSessionMeta);
      S.Meta.Id := Id;
      if not S.LoadFromText(Before) then Exit;
      if SessionStatsEmpty(S.Meta.Stats) then Exit;
      S.Meta.Stats := Default(TSessionStats);
      WriteFileText(TmpPath, S.RecordJSON);
    finally
      S.Free;
    end;
    if Assigned(BeforeReplace) then BeforeReplace();
    { The slow part is done. Is the file still the one that was read? }
    if FileExists(Path) and (ReadFileText(Path) = Before) then
    begin
      ReplaceSessionFile(TmpPath, Path);
      Exit(True);
    end;
    SysUtils.DeleteFile(TmpPath);
    if not FileExists(Path) then Exit;   { deleted meanwhile: nothing to clear }
  end;
  LogWarn('session %s: stats not reset -- the file kept changing', [Id]);
end;

procedure AddSessionStats(var S: TSessionStats; const Delta: TSessionStats);
begin
  Inc(S.InputTokens,          Delta.InputTokens);
  Inc(S.OutputTokens,         Delta.OutputTokens);
  Inc(S.CacheReadTokens,      Delta.CacheReadTokens);
  Inc(S.CacheCreatedTokens,   Delta.CacheCreatedTokens);
  Inc(S.Turns,                Delta.Turns);
  Inc(S.ToolCalls,            Delta.ToolCalls);
  Inc(S.TruncationBytesSaved, Delta.TruncationBytesSaved);
end;

function AddSessionFileStats(const Id: string; const Delta: TSessionStats;
                             const Model: string = '';
                             const Provider: string = ''): Boolean;
var
  Path: string;
  S: TSession;
begin
  Result := False;
  if SessionStatsEmpty(Delta) then Exit(True);
  if not IsSafeSessionId(Id) then Exit;
  Path := SessionPath(Id);
  if Path = '' then Exit;
  try
    S := TSession.Create(Id);
    try
      if not S.MetaExists then
      begin
        { There, but not a session we can read: never overwrite it. }
        if FileExists(Path) then Exit;
        S.Meta.CreatedAt := NowUnix;
        S.Meta.UpdatedAt := S.Meta.CreatedAt;
      end;
      (* Which model and provider ran these tokens. /v1/stats leaves a
         session with no model out of its by-model and by-provider
         breakdowns, so a first turn still running -- or one whose process
         died before its end-of-turn save -- would count in the totals and
         nowhere else. Filled only when the file has none: the end-of-turn
         save sets the current ones. *)
      if (S.Meta.Model = '') and (Model <> '') then S.Meta.Model := Model;
      if (S.Meta.Provider = '') and (Provider <> '') then S.Meta.Provider := Provider;
      AddSessionStats(S.Meta.Stats, Delta);
      S.Save;
      Result := True;
    finally
      S.Free;
    end;
  except
    on E: Exception do
      LogWarn('session %s: running stats not saved: %s', [Id, E.Message]);
  end;
end;

{ The `pinned_at` a session file from before the pin file may hold. }
function LegacyFilePinnedAt(const Id: string): Int64;
var
  Path, Text: string;
  Root, MetaObj: TJsonObject;
begin
  Result := 0;
  Path := SessionPath(Id);
  if (Path = '') or (not FileExists(Path)) then Exit;
  try
    Text := ReadFileText(Path);
  except
    Exit;
  end;
  { A quote inside a JSON string is always escaped, so this text can only
    be a key. No key, no pin -- and no parse of a transcript that may run
    to megabytes. }
  if Pos('"pinned_at"', Text) = 0 then Exit;
  try
    Root := TJsonObject.Parse(Text);
  except
    Root := nil;
  end;
  if Root = nil then Exit;
  try
    MetaObj := Root.ChildObject('meta');
    if MetaObj = nil then Exit;
    try
      Result := MetaObj.GetInt('pinned_at', 0);
      if Result < 0 then Result := 0;
    finally
      MetaObj.Free;
    end;
  finally
    Root.Free;
  end;
end;

function StoredSessionPinnedAt(const Id: string): Int64;
var
  Path: string;
begin
  Result := 0;
  Path := SessionPath(Id);
  if (Path = '') or (not FileExists(Path)) then Exit;
  Result := StoredPinOr(Id, -1);
  if Result < 0 then Result := LegacyFilePinnedAt(Id);
end;

function SetSessionPinned(const Id: string; Pinned: Boolean;
                          out PinnedAt: Int64): Boolean;
var
  Path: string;
begin
  Result := False;
  PinnedAt := 0;
  Path := SessionPath(Id);
  if (Path = '') or not FileExists(Path) then Exit;
  { One pin at a time in this process, so "already pinned: keep its time"
    is decided on what the other caller left. The session file is never
    opened for writing here. }
  PinLock.Acquire;
  try
    PinnedAt := StoredSessionPinnedAt(Id);
    if Pinned <> (PinnedAt > 0) then
    begin
      if Pinned then PinnedAt := NowUnix else PinnedAt := 0;
      WritePinFile(Id, PinnedAt, False);
    end;
  finally
    PinLock.Release;
  end;
  { Deleted meanwhile: its pin goes with it. }
  if not FileExists(Path) then
  begin
    SysUtils.DeleteFile(SessionPinPath(Id));
    PinnedAt := 0;
    Exit;
  end;
  Result := True;
end;

initialization
  Randomize;
  PinLock := TCriticalSection.Create;
  GTurnLocksLock := TCriticalSection.Create;
  GTurnLocks := TStringList.Create;
  GTurnLocks.Sorted := True;          { binary lookup; ids are few but hot }
  GTurnLocks.Duplicates := dupError;
  GSessionProjectsLock := TCriticalSection.Create;
  GSessionProjects := TStringList.Create;

end.
