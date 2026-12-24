(*
  PasClaw.Session.Subagents -- what is kept of a subagent's conversation
  between processes.

  A subagent (spawn / spawn_background / spawn_send; PasClaw.Agent.SubagentBg)
  used to live in memory: the last 50 finished jobs of a process, gone at a
  restart. This unit is the durable half.

  One conversation, two files, both in the workspace's sessions directory:

    _subagent_<root>.json   an ordinary session file (PasClaw.Session.Store):
                            the transcript a follow-up continues from, the
                            system prompt it ended with, the model. With its
                            transcript log beside it (<id>.log.jsonl), which
                            session_read and the search index read.
    _subagent_<root>.sub    this unit's: who owns it and its runs.

  <root> is the handle of the conversation's FIRST run. A follow-up
  (spawn_send) is another run of the same conversation with a handle of its
  own; every handle of a conversation names it (FindSubagentConv).

  The owner is the chat that started it -- the session id its results are
  delivered to. Reading and continuing a subagent is the owner's alone; the
  check is the caller's (SubagentOwnedBy), made wherever a handle arrives
  from a model.

  Retention: a conversation lives exactly as long as the chat that owns
  it. There is no count and no age. Deleting the chat deletes them
  (GSessionDeletedHook), from whichever process deletes it. What that
  cannot reach -- a chat deleted with its files by hand, a process that
  died between removing a chat and its subagents, an owner that was never
  saved -- the sweep finds (SweepSubagentConvs, run by `pasclaw maintain`
  and the nightly pass). Its one rule, per owner (SubagentOwnerExists):

    an ordinary chat, a project's chat, a `pasclaw agent` session, a
    cron / heartbeat / named-agent session, a desktop chat window
                    -- all are session files in the same sessions/
                    directory: the owner exists while its file does;
    another subagent ("_subagent_<root>")
                    -- while that conversation's record does (no such
                    owner is saved today: a subagent's own children are
                    not; kept for the day one is);
    no owner at all -- never: nobody can reach it, it goes.

  An owner that is gone goes with its subagents at once when it was seen
  saved (OwnerSaved, set by a save or a sweep that found the chat), and
  with the marker a chat's delete leaves. An owner never seen saved -- a
  first turn still running, a turn that failed before its chat was
  written, the FPC line TUI's fixed key, an ACP client's session -- may
  still be saved or come back; its subagents stay while the owner holds
  them in this process, or while the conversation was used in the last
  SubagentUnsavedOwnerGraceDays days, and go after that.

  Writes are whole-file and atomic. A save and a delete are serialised by
  one lock in this process and, across processes on one workspace (a
  gateway, a TUI, `pasclaw session delete`, `pasclaw maintain`), by an
  exclusive open of "<sessions>/.subagents.lock" held for the length of
  one save or one delete: the operating system lets go of it when its
  holder dies, so there is nothing stale to reclaim.

  A conversation deleted WITH ITS CHAT leaves a marker for the processes
  that still hold it in memory: "_subagent_<root>.gone", written before
  the record is removed and kept SubagentGoneKeepDays. A process that finds
  the record gone reads the marker to tell "its chat was deleted" (stop
  it, let go of it) from "its retention ended" (SubagentRecordFate).
*)
unit PasClaw.Session.Subagents;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

uses
  SysUtils, Classes,
  PasClaw.Providers.Types;

const
  (* How long a deletion marker is kept. A marker is a few bytes, for the
     processes that held the conversation when its chat went; one that has
     not looked in that long lets go without it (TBgJob.NoticeRecord). *)
  SubagentGoneKeepDays = 30;
  (* A conversation whose owner was never seen saved is kept this long
     after its last use (see Retention above). *)
  SubagentUnsavedOwnerGraceDays = 7;
  (* A run marked running in a record untouched this long belongs to a
     process that died: it no longer keeps its chat from the cleanup. *)
  SubagentRunningStaleDays = 7;
  { What a run's record keeps of its brief and of its report. The whole of
    both is in the transcript. }
  SubagentBriefChars  = 2000;
  SubagentReportChars = 16000;
  { A one-line topic: the first line of the first brief. }
  SubagentTopicChars  = 100;

type
  TSubagentRun = record
    Handle:     string;
    Run:        Integer;     { 1; 2 and up for a follow-up }
    State:      string;      { running / done / failed / cancelled }
    Mode:       string;      { the mode THIS run ran in }
    StartedAt:  Int64;       { unix seconds, UTC }
    FinishedAt: Int64;       { 0 while running }
    Brief:      string;      { the prompt or follow-up message }
    Report:     string;      { its result }
    Error:      string;
    TokensIn, TokensOut: Int64;
    Foreground: Boolean;     { its caller waited on it }
  end;
  TSubagentRunArray = array of TSubagentRun;

  TSubagentConv = record
    Root:         string;    { the first run's handle; names the files }
    Owner:        string;    { the chat (session id) that started it }
    Agent:        string;    { the subagents[] entry it runs as }
    Persona:      string;    { "team/member", '' for none }
    Mode:         string;    { the conversation's own mode }
    Model:        string;
    Workspace:    string;    { the store workspace pin of its spawner }
    LoopDir:      string;    { the directory its tools resolve in; '' = default }
    CallerAgent:  string;
    ShellSession: string;
    Worktree:     string;    { git branch, '' for none }
    WorkDir:      string;    { that worktree's path }
    Topic:        string;
    CreatedAt, UpdatedAt: Int64;
    Runs:         TSubagentRunArray;
    (* The owner's chat was seen saved (by a save of this record or a
       sweep). From then on an owner that is gone was deleted. *)
    OwnerSaved:   Boolean;
    Exists:       Boolean;
  end;
  TSubagentConvArray = array of TSubagentConv;

{ "_subagent_<root>": the session id of the conversation rooted at Root. }
function SubagentSessionId(const Root: string): string;
{ The reverse; '' when Id is not a subagent session id. }
function SubagentRootOfSessionId(const Id: string): string;
{ True for what a handle may look like: bg-<hex>. Nothing else is looked
  up on disk. }
function LooksLikeSubagentHandle(const S: string): Boolean;
{ "<sessions>/_subagent_<root>.sub"; '' for a handle that is not one. }
function SubagentMetaPath(const Root: string): string;

function LoadSubagentConv(const Root: string; out C: TSubagentConv): Boolean;
(* The conversation Handle belongs to: its root's, or the one with a run of
   that handle. Also takes a subagent session id. *)
function FindSubagentConv(const Handle: string; out C: TSubagentConv): Boolean;
{ Every conversation in the active workspace, newest (UpdatedAt) first. }
function ListSubagentConvs: TSubagentConvArray;

(* Record a run in its conversation's file: added when the file has no run
   of that handle, replaced when it has. Head carries the conversation's
   fields and is used whole when the file does not exist yet; afterwards
   only its Model, WorkDir and LoopDir are taken (a follow-up may have had
   its worktree made again). Sweeps when it creates. False when it could
   not be written. *)
type
  TSubagentOwnerProc = procedure(const Owner: string);

var
  (* Called with a chat's id when that chat is deleted, before its saved
     subagent conversations are. For whoever holds them in memory. *)
  GSubagentOwnerDeletedHook: TSubagentOwnerProc = nil;

function SaveSubagentRun(const Head: TSubagentConv; const Run: TSubagentRun;
  MayCreate: Boolean = True): Boolean;

(* The end of a run: its transcript and its record, in one step, and only
   into a conversation that is still there. A record that has gone since
   the run started -- its chat was deleted, or the retention sweep took it
   -- is not written again, and neither is a transcript: False, nothing
   written. Under the lock the delete takes, so a delete either sees the
   whole save or prevents it. *)
function SaveSubagentRunEnd(const Head: TSubagentConv; const Run: TSubagentRun;
  const SystemPrompt: string; const Msgs, NewMsgs: TMessageArray): Boolean;

(* Save the conversation's transcript as its session file, and append
   NewMsgs -- what this run added -- to its transcript log. SystemPrompt is
   the loop's at the end (a compaction summary lives there). *)
function SaveSubagentTranscript(const Root, Title, Model, SystemPrompt: string;
  const Msgs, NewMsgs: TMessageArray): Boolean;

{ The saved transcript and the system prompt it ended with. False when
  there is none (a conversation whose first run never finished). }
function LoadSubagentTranscript(const Root: string; out Msgs: TMessageArray;
  out SystemPrompt: string): Boolean;

(* Delete one conversation: its transcript, its log and its record.
   WithChat = it goes because the chat that owned it was deleted, and the
   marker that says so is left first (see SubagentRecordFate). *)
function DeleteSubagentConv(const Root: string; WithChat: Boolean = False): Boolean;
{ Delete what chat Owner owned, as deleted with their chat. Returns how many. }
function DeleteSubagentConvsOf(const Owner: string): Integer;

(* The chat Owner is there to come back to (see Retention): its session
   file, or for a subagent owner its record. False for ''. *)
function SubagentOwnerExists(const Owner: string): Boolean;

type
  TSubagentOwnerBusyFn = function(const Owner: string): Boolean;
var
  (* True when this process holds work of chat Owner that is not over: a
     running job of it, or a finished one whose result has not reached it.
     PasClaw.Agent.SubagentBg installs it; nil = nothing held. *)
  GSubagentOwnerBusyFn: TSubagentOwnerBusyFn = nil;

(* Remove the conversations whose owner no longer exists, at NowUnix_
   (0 = the clock), and deletion markers past SubagentGoneKeepDays.
   Returns how many conversations went. DryRun counts without deleting.
   Marks OwnerSaved on records whose owner it finds saved. *)
function SweepSubagentConvs(NowUnix_: Int64 = 0; DryRun: Boolean = False): Integer;

(* sessions.cleanup_days: remove chats untouched for Days days, with their
   subagents. Days <= 0 does nothing. Each chat is judged twice: from
   the list, then again from the disk while its turn lock is held, just
   before it goes (and for a dry run too). Never a pinned chat, a
   project's chat, a chat with a turn running in this process (its turn
   lock is taken while it goes), one this process holds unfinished work of
   (GSubagentOwnerBusyFn), one with a subagent run marked running in the
   last SubagentRunningStaleDays days, or one whose subagents were used
   within the window (a subagent's activity is its chat's). Removed gets
   the ids that went (or would, with DryRun); each is logged. *)
function CleanupIdleChats(Days: Integer; NowUnix_: Int64; DryRun: Boolean;
  out Removed: TArray<string>): Integer;

type
  TCleanupSeam = procedure(const Id: string);
var
  (* Tests only: called for each chat the first look found idle, before
     its turn lock is taken and it is looked at again; nil in a build. *)
  GCleanupBeforeLockHook: TCleanupSeam = nil;

(* What became of a record a process saved earlier, by its path
   (SubagentMetaPath, taken when it was saved). For whoever holds the
   conversation in memory and has to learn what another process did to it:

     sfThere            the record exists: one stat, nothing else
     sfDeletedWithChat  it is gone and its marker says the chat that owned
                        it was deleted
     sfRemoved          it is gone with no marker: its retention ended, or
                        it was removed by hand

   The marker is written before the record is removed, so a record seen
   gone was either deleted with its chat and says so, or was not. *)
type
  TSubagentRecordFate = (sfThere, sfRemoved, sfDeletedWithChat);

function SubagentRecordFate(const MetaPath: string): TSubagentRecordFate;
{ "<sessions>/_subagent_<root>.gone"; '' for a handle that is not one. }
function SubagentGonePath(const Root: string): string;

type
  TSubagentStoreProbe = procedure(const Stage: string);
var
  (* For tests, which use it to act at exactly that moment. Called with
     the store's lock held: 'end-checked' after a run's end found its
     record and before it writes; 'delete-begun' after a delete removed the
     transcript and before it removes the record. *)
  GSubagentStoreProbe: TSubagentStoreProbe = nil;
  (* For tests: False leaves the lock across processes out, which is how a
     test shows what it is for. *)
  GSubagentStoreCrossLock: Boolean = True;

{ Owner is non-empty and C is Owner's. An empty Owner owns nothing. }
function SubagentOwnedBy(const C: TSubagentConv; const Owner: string): Boolean;

{ The latest run, or a zero record for a conversation without one. }
function SubagentLastRun(const C: TSubagentConv): TSubagentRun;

{ A brief's first line, cut to SubagentTopicChars. }
function SubagentTopicOf(const Brief: string): string;

(* One row per conversation matching the filters, for spawn_list:
     bg-1a2b3c  done  2026-12-23 14:05  runs=2  general-purpose as software-team/qa  plan  "topic"
   Query: every word must occur (case-insensitive) in the topic, a brief,
   a report, the agent or the persona; '' matches all. State: '' or one of
   running / done / failed / cancelled / interrupted, matched against the
   latest run. A run marked running that IsLive does not vouch for reads
   "interrupted". Total is how many matched before Limit. *)
type
  TSubagentLiveFn = function(const Handle: string): Boolean of object;

function SubagentRowsText(const Convs: TSubagentConvArray; const Owner, Query,
  State: string; Limit: Integer; IsLive: TSubagentLiveFn; out Total: Integer): string;

{ The state a caller should show for C's latest run: "interrupted" for one
  marked running that Live is False for. }
function SubagentShownState(const C: TSubagentConv; Live: Boolean): string;

implementation

uses
  { First, so that nothing of it hides a later unit's name. Lets dcc
    inline SysUtils.FileClose (StoreEnter / StoreLeave); without it, H2443. }
  {$IFDEF MSWINDOWS}{$IFNDEF FPC}Winapi.Windows,{$ENDIF}{$ENDIF}
  DateUtils, SyncObjs,
  {$IFDEF FPC}{$IFDEF UNIX}BaseUnix,{$ENDIF}{$ENDIF}   { FpFcntl: StoreEnter }
  PasClaw.JSON,
  PasClaw.Utils,
  PasClaw.Logger,
  PasClaw.Session.Store;

const
  StoreLockName   = '.subagents.lock';
  StoreLockSpinMs = 5;
  { A save or a delete holds it for milliseconds. Past this the lock is
    not coming (a read-only directory, a filesystem without locks), and
    the caller goes on with this process's own lock alone. }
  StoreLockWaitMs = 15000;
  GoneExt = '.gone';
  {$IFDEF FPC}{$IFDEF UNIX}
  FD_CLOEXEC_ = 1;   { <fcntl.h>; BaseUnix has F_SETFD but not this }
  {$ENDIF}{$ENDIF}

var
  GLock: TCriticalSection = nil;
  { Under GLock: how deep this thread is in StoreEnter, and the open lock
    file that excludes other processes. }
  GStoreDepth: Integer = 0;
  GStoreHandle: THandle = THandle(-1);
  GStoreHeld: Boolean = False;

function NowUnix: Int64;
begin
  Result := DateTimeToUnix(Now, False);
end;

(* The store's lock: this process's critical section, and with it an
   exclusive open of the lock file in Dir, which no other process can have
   open at the same time -- fmShareExclusive is the share mode itself on
   Windows, and a non-blocking flock (FPC) or fcntl lock (Delphi) on POSIX.
   Either is dropped by the system when the process holding it ends,
   however it ends. The file stays; only the open excludes.

   Dir is the sessions directory the caller works in. One that does not
   exist has nothing in it to protect: MakeDir makes it (a save), and
   without MakeDir (a delete, a check) the process lock is all there is.
   Re-entrant in one thread, like the critical section. *)
procedure StoreEnter(const Dir: string; MakeDir: Boolean);
var
  P: string;
  H: THandle;
  Waited: Integer;
begin
  GLock.Enter;
  Inc(GStoreDepth);
  if GStoreDepth > 1 then Exit;
  GStoreHeld := False;
  if not GSubagentStoreCrossLock then Exit;
  try
    if not DirectoryExists(Dir) then
    begin
      if not MakeDir then Exit;
      ForceDirectories(Dir);
    end;
    P := JoinPath(Dir, StoreLockName);
    Waited := 0;
    repeat
      if not FileExists(P) then
      begin
        H := FileCreate(P);
        if H <> THandle(-1) then FileClose(H);
      end;
      H := FileOpen(P, fmOpenReadWrite or fmShareExclusive);
      if H <> THandle(-1) then
      begin
        (* Not for a child process: one started while this is held (a
           shell command of another thread) would inherit the descriptor
           and, with it, the lock, for as long as it runs. Windows does not
           pass a file handle on unless asked to. *)
        {$IFDEF FPC}{$IFDEF UNIX}
        FpFcntl(H, F_SETFD, FD_CLOEXEC_);
        {$ENDIF}{$ENDIF}
        GStoreHandle := H;
        GStoreHeld := True;
        Exit;
      end;
      Sleep(StoreLockSpinMs);
      Inc(Waited, StoreLockSpinMs);
    until Waited >= StoreLockWaitMs;
    LogWarn('subagent store: no lock on %s after %d s; going on without it',
            [P, StoreLockWaitMs div 1000]);
  except
    { the process lock is held all the same }
  end;
end;

procedure StoreLeave;
begin
  Dec(GStoreDepth);
  if (GStoreDepth = 0) and GStoreHeld then
  begin
    GStoreHeld := False;
    FileClose(GStoreHandle);
    GStoreHandle := THandle(-1);
  end;
  GLock.Leave;
end;

procedure Probe(const Stage: string);
begin
  if Assigned(GSubagentStoreProbe) then GSubagentStoreProbe(Stage);
end;

function SubagentSessionId(const Root: string): string;
begin
  Result := SubagentSessionPrefix + Root;
end;

function SubagentRootOfSessionId(const Id: string): string;
begin
  if IsSubagentSessionId(Id) then
    Result := Copy(Id, Length(SubagentSessionPrefix) + 1, MaxInt)
  else
    Result := '';
end;

function LooksLikeSubagentHandle(const S: string): Boolean;
var
  i: Integer;
begin
  Result := False;
  if (Length(S) < 4) or (Length(S) > 40) or (Copy(S, 1, 3) <> 'bg-') then Exit;
  for i := 4 to Length(S) do
    if not CharInSet(S[i], ['0'..'9', 'a'..'f', 'A'..'F']) then Exit;
  Result := True;
end;

function SubagentMetaPath(const Root: string): string;
begin
  if not LooksLikeSubagentHandle(Root) then Exit('');
  Result := JoinPath(SessionsDir, SubagentSessionId(Root) + '.sub');
end;

function SubagentGonePath(const Root: string): string;
begin
  if not LooksLikeSubagentHandle(Root) then Exit('');
  Result := JoinPath(SessionsDir, SubagentSessionId(Root) + GoneExt);
end;

function SubagentRecordFate(const MetaPath: string): TSubagentRecordFate;
begin
  if (MetaPath = '') or FileExists(MetaPath) then Exit(sfThere);
  if FileExists(ChangeFileExt(MetaPath, GoneExt)) then Result := sfDeletedWithChat
  else Result := sfRemoved;
end;

function RunToJSON(const R: TSubagentRun): TJsonObject;
begin
  Result := TJsonObject.Create;
  Result.PutStr('handle', R.Handle);
  Result.PutInt('run', R.Run);
  Result.PutStr('state', R.State);
  Result.PutStr('mode', R.Mode);
  Result.PutInt('started_at', R.StartedAt);
  Result.PutInt('finished_at', R.FinishedAt);
  Result.PutStr('brief', R.Brief);
  if R.Report <> '' then Result.PutStr('report', R.Report);
  if R.Error <> '' then Result.PutStr('error', R.Error);
  Result.PutInt('tokens_in', R.TokensIn);
  Result.PutInt('tokens_out', R.TokensOut);
  if R.Foreground then Result.PutBool('foreground', True);
end;

function ConvToJSON(const C: TSubagentConv): string;
var
  O, RO: TJsonObject;
  Arr: TJsonArray;
  i: Integer;
begin
  O := TJsonObject.Create;
  try
    O.PutInt('v', 1);
    O.PutStr('root', C.Root);
    O.PutStr('owner', C.Owner);
    O.PutStr('agent', C.Agent);
    if C.Persona <> '' then O.PutStr('persona', C.Persona);
    O.PutStr('mode', C.Mode);
    O.PutStr('model', C.Model);
    if C.Workspace <> '' then O.PutStr('workspace', C.Workspace);
    if C.LoopDir <> '' then O.PutStr('loop_dir', C.LoopDir);
    if C.CallerAgent <> '' then O.PutStr('caller_agent', C.CallerAgent);
    if C.ShellSession <> '' then O.PutStr('shell_session', C.ShellSession);
    if C.Worktree <> '' then O.PutStr('worktree', C.Worktree);
    if C.WorkDir <> '' then O.PutStr('work_dir', C.WorkDir);
    O.PutStr('topic', C.Topic);
    O.PutInt('created_at', C.CreatedAt);
    O.PutInt('updated_at', C.UpdatedAt);
    if C.OwnerSaved then O.PutBool('owner_saved', True);
    Arr := TJsonArray.Create;
    for i := 0 to High(C.Runs) do
    begin
      RO := RunToJSON(C.Runs[i]);
      Arr.AddObject(RO);
    end;
    O.PutArray('runs', Arr);
    Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

function ConvFromJSON(const Body: string; out C: TSubagentConv): Boolean;
var
  O, RO: TJsonObject;
  Arr: TJsonArray;
  i: Integer;
begin
  C := Default(TSubagentConv);
  Result := False;
  O := JsonTryParse(Body);
  if O = nil then Exit;
  try
    C.Root         := O.GetStr('root', '');
    C.Owner        := O.GetStr('owner', '');
    C.Agent        := O.GetStr('agent', '');
    C.Persona      := O.GetStr('persona', '');
    C.Mode         := O.GetStr('mode', '');
    C.Model        := O.GetStr('model', '');
    C.Workspace    := O.GetStr('workspace', '');
    C.LoopDir      := O.GetStr('loop_dir', '');
    C.CallerAgent  := O.GetStr('caller_agent', '');
    C.ShellSession := O.GetStr('shell_session', '');
    C.Worktree     := O.GetStr('worktree', '');
    C.WorkDir      := O.GetStr('work_dir', '');
    C.Topic        := O.GetStr('topic', '');
    C.CreatedAt    := O.GetInt('created_at', 0);
    C.UpdatedAt    := O.GetInt('updated_at', 0);
    C.OwnerSaved   := O.GetBool('owner_saved', False);
    Arr := O.ChildArray('runs');
    if Arr <> nil then
    begin
      SetLength(C.Runs, Arr.Count);
      for i := 0 to Arr.Count - 1 do
      begin
        C.Runs[i] := Default(TSubagentRun);
        RO := Arr.ItemObject(i);
        if RO = nil then Continue;
        C.Runs[i].Handle     := RO.GetStr('handle', '');
        C.Runs[i].Run        := RO.GetInt('run', i + 1);
        C.Runs[i].State      := RO.GetStr('state', '');
        C.Runs[i].Mode       := RO.GetStr('mode', '');
        C.Runs[i].StartedAt  := RO.GetInt('started_at', 0);
        C.Runs[i].FinishedAt := RO.GetInt('finished_at', 0);
        C.Runs[i].Brief      := RO.GetStr('brief', '');
        C.Runs[i].Report     := RO.GetStr('report', '');
        C.Runs[i].Error      := RO.GetStr('error', '');
        C.Runs[i].TokensIn   := RO.GetInt('tokens_in', 0);
        C.Runs[i].TokensOut  := RO.GetInt('tokens_out', 0);
        C.Runs[i].Foreground := RO.GetBool('foreground', False);
      end;
    end;
    C.Exists := LooksLikeSubagentHandle(C.Root);
    Result := C.Exists;
  finally
    O.Free;
  end;
end;

function LoadSubagentConv(const Root: string; out C: TSubagentConv): Boolean;
var
  P: string;
begin
  C := Default(TSubagentConv);
  Result := False;
  P := SubagentMetaPath(Root);
  if (P = '') or not FileExists(P) then Exit;
  try
    Result := ConvFromJSON(ReadFileText(P), C) and (C.Root = Root);
  except
    Result := False;
  end;
  if not Result then C := Default(TSubagentConv);
end;

{ A before B in the list: newer first, then by root. }
function ConvBefore(const A, B: TSubagentConv): Boolean;
begin
  Result := (A.UpdatedAt > B.UpdatedAt) or
            ((A.UpdatedAt = B.UpdatedAt) and (A.Root > B.Root));
end;

procedure SortConvIdx(const Convs: TSubagentConvArray; var Idx: array of Integer;
  Lo, Hi: Integer);
var
  i, j, P, T: Integer;
begin
  while Lo < Hi do
  begin
    P := Idx[(Lo + Hi) div 2];
    i := Lo; j := Hi;
    repeat
      while ConvBefore(Convs[Idx[i]], Convs[P]) do Inc(i);
      while ConvBefore(Convs[P], Convs[Idx[j]]) do Dec(j);
      if i <= j then
      begin
        T := Idx[i]; Idx[i] := Idx[j]; Idx[j] := T;
        Inc(i); Dec(j);
      end;
    until i > j;
    if j - Lo < Hi - i then
    begin
      SortConvIdx(Convs, Idx, Lo, j);
      Lo := i;
    end
    else
    begin
      SortConvIdx(Convs, Idx, i, Hi);
      Hi := j;
    end;
  end;
end;

function ListSubagentConvs: TSubagentConvArray;
var
  SR: TSearchRec;
  Name, Root: string;
  C: TSubagentConv;
  Sorted: TSubagentConvArray;
  Idx: array of Integer;
  i, N: Integer;
begin
  SetLength(Result, 0);
  N := 0;
  if FindFirst(JoinPath(SessionsDir, SubagentSessionPrefix + '*.sub'), faAnyFile, SR) = 0 then
  try
    repeat
      if (SR.Attr and faDirectory) <> 0 then Continue;
      Name := ChangeFileExt(SR.Name, '');
      Root := SubagentRootOfSessionId(Name);
      if not LoadSubagentConv(Root, C) then Continue;
      SetLength(Result, N + 1);
      Result[N] := C;
      Inc(N);
    until FindNext(SR) <> 0;
  finally
    SysUtils.FindClose(SR);
  end;
  { newest first. No count caps the list any more, so not an insertion
    sort over records: a sort of their indexes, then one copy. }
  SetLength(Idx, Length(Result));
  for i := 0 to High(Idx) do Idx[i] := i;
  SortConvIdx(Result, Idx, 0, High(Idx));
  SetLength(Sorted, Length(Result));
  for i := 0 to High(Idx) do Sorted[i] := Result[Idx[i]];
  Result := Sorted;
end;

function FindSubagentConv(const Handle: string; out C: TSubagentConv): Boolean;
var
  H: string;
  All: TSubagentConvArray;
  i, j: Integer;
begin
  C := Default(TSubagentConv);
  H := Handle;
  if IsSubagentSessionId(H) then H := SubagentRootOfSessionId(H);
  if not LooksLikeSubagentHandle(H) then Exit(False);
  if LoadSubagentConv(H, C) then Exit(True);
  All := ListSubagentConvs;
  for i := 0 to High(All) do
    for j := 0 to High(All[i].Runs) do
      if All[i].Runs[j].Handle = H then
      begin
        C := All[i];
        Exit(True);
      end;
  Result := False;
end;

function SubagentTopicOf(const Brief: string): string;
var
  i: Integer;
begin
  Result := Trim(Brief);
  for i := 1 to Length(Result) do
    if CharInSet(Result[i], [#10, #13]) then
    begin
      Result := Trim(Copy(Result, 1, i - 1));
      Break;
    end;
  if Length(Result) > SubagentTopicChars then
    Result := Utf8SafeTruncate(Result, SubagentTopicChars) + '...';
end;

function Capped(const S: string; MaxLen: Integer): string;
begin
  if Length(S) > MaxLen then Result := Utf8SafeTruncate(S, MaxLen) + '...[cut]'
  else Result := S;
end;

function SaveSubagentRun(const Head: TSubagentConv; const Run: TSubagentRun;
  MayCreate: Boolean = True): Boolean;
var
  C: TSubagentConv;
  R: TSubagentRun;
  P: string;
  i, At: Integer;
begin
  Result := False;
  P := SubagentMetaPath(Head.Root);
  if P = '' then Exit;
  R := Run;
  R.Brief  := Capped(R.Brief, SubagentBriefChars);
  R.Report := Capped(R.Report, SubagentReportChars);
  R.Error  := Capped(R.Error, SubagentBriefChars);
  StoreEnter(SessionsDir, MayCreate);
  try
    try
      if not LoadSubagentConv(Head.Root, C) then
      begin
        { Only a conversation's first run makes its record. A later run,
          or the end of any run, finding none: it was deleted meanwhile,
          and stays deleted. }
        if not MayCreate then Exit;
        C := Head;
        SetLength(C.Runs, 0);
        C.CreatedAt := NowUnix;
        if C.Topic = '' then C.Topic := SubagentTopicOf(Run.Brief);
        { A new conversation is not the deleted one its handle once named. }
        if FileExists(SubagentGonePath(Head.Root)) then
          SysUtils.DeleteFile(SubagentGonePath(Head.Root));
      end
      else
      begin
        if Head.Model <> '' then C.Model := Head.Model;
        if Head.WorkDir <> '' then C.WorkDir := Head.WorkDir;
        if Head.LoopDir <> '' then C.LoopDir := Head.LoopDir;
      end;
      At := -1;
      for i := 0 to High(C.Runs) do
        if C.Runs[i].Handle = R.Handle then At := i;
      if At < 0 then
      begin
        At := Length(C.Runs);
        SetLength(C.Runs, At + 1);
      end;
      C.Runs[At] := R;
      C.UpdatedAt := NowUnix;
      if not C.OwnerSaved then C.OwnerSaved := SubagentOwnerExists(C.Owner);
      C.Exists := True;
      ForceDirectories(SessionsDir);
      WriteFileTextAtomic(P, ConvToJSON(C));
      Result := True;
    except
      on E: Exception do
        LogWarn('subagent %s: its record could not be saved (%s)', [Head.Root, E.Message]);
    end;
  finally
    StoreLeave;
  end;
end;

function SaveSubagentTranscript(const Root, Title, Model, SystemPrompt: string;
  const Msgs, NewMsgs: TMessageArray): Boolean;
var
  S: TSession;
  Id: string;
begin
  Result := False;
  if not LooksLikeSubagentHandle(Root) then Exit;
  Id := SubagentSessionId(Root);
  StoreEnter(SessionsDir, True);
  try
    try
      S := TSession.Create(Id);
      try
        if not S.MetaExists then
        begin
          S.Meta.CreatedAt := NowUnix;
          S.Meta.Title := Title;
        end;
        if Model <> '' then S.Meta.Model := Model;
        S.Meta.SystemPromptOverride := SystemPrompt;
        S.Messages := Copy(Msgs, 0, Length(Msgs));
        S.Touch;
        S.Save;
      finally
        S.Free;
      end;
      AppendSessionLog(Id, NewMsgs);
      Result := True;
    except
      on E: Exception do
        LogWarn('subagent %s: its transcript could not be saved (%s)', [Root, E.Message]);
    end;
  finally
    StoreLeave;
  end;
end;

function SaveSubagentRunEnd(const Head: TSubagentConv; const Run: TSubagentRun;
  const SystemPrompt: string; const Msgs, NewMsgs: TMessageArray): Boolean;
var
  P: string;
begin
  Result := False;
  P := SubagentMetaPath(Head.Root);
  if P = '' then Exit;
  { The check and both writes under one hold of the lock every deleter
    takes, in this process or another: a delete comes wholly before (and
    nothing is written) or wholly after (and takes all of it). }
  StoreEnter(SessionsDir, False);
  try
    if not FileExists(P) then Exit;
    Probe('end-checked');
    { The transcript first: a record that says "done" must have one. }
    if Length(Msgs) > 0 then
      SaveSubagentTranscript(Head.Root, Head.Topic, Head.Model, SystemPrompt, Msgs, NewMsgs);
    Result := SaveSubagentRun(Head, Run, False);
  finally
    StoreLeave;
  end;
end;

function LoadSubagentTranscript(const Root: string; out Msgs: TMessageArray;
  out SystemPrompt: string): Boolean;
var
  S: TSession;
begin
  SetLength(Msgs, 0);
  SystemPrompt := '';
  Result := False;
  if not LooksLikeSubagentHandle(Root) then Exit;
  try
    S := TSession.Create(SubagentSessionId(Root));
    try
      if not S.MetaExists then Exit;
      Msgs := Copy(S.Messages, 0, Length(S.Messages));
      SystemPrompt := S.Meta.SystemPromptOverride;
      Result := True;
    finally
      S.Free;
    end;
  except
    Result := False;
  end;
end;

function DeleteSubagentConv(const Root: string; WithChat: Boolean = False): Boolean;
var
  P: string;
begin
  Result := False;
  P := SubagentMetaPath(Root);
  if P = '' then Exit;
  StoreEnter(SessionsDir, False);
  try
    (* The marker before anything is removed: whoever finds the record
       gone must find the reason already there. A marker that cannot be
       written does not stop the delete -- the files are what was asked
       to go. *)
    if WithChat and FileExists(P) then
      try
        WriteFileTextAtomic(SubagentGonePath(Root), IntToStr(NowUnix));
      except
        on E: Exception do
          LogWarn('subagent %s: no deletion marker (%s)', [Root, E.Message]);
      end;
    { The session file may not exist (a first run that never finished);
      the record is what makes it a conversation. }
    DeleteSession(SubagentSessionId(Root));
    Probe('delete-begun');
    if FileExists(P) then Result := SysUtils.DeleteFile(P);
  finally
    StoreLeave;
  end;
end;

function DeleteSubagentConvsOf(const Owner: string): Integer;
var
  All: TSubagentConvArray;
  i: Integer;
begin
  Result := 0;
  if Owner = '' then Exit;
  All := ListSubagentConvs;
  for i := 0 to High(All) do
    if All[i].Owner = Owner then
      if DeleteSubagentConv(All[i].Root, True) then Inc(Result);
end;

function SubagentLastRun(const C: TSubagentConv): TSubagentRun;
begin
  if Length(C.Runs) = 0 then Result := Default(TSubagentRun)
  else Result := C.Runs[High(C.Runs)];
end;

procedure SweepGoneMarkers(Cutoff: Int64);
(* A deletion marker is for the processes that held the conversation when
   its chat was deleted, and is kept SubagentGoneKeepDays: a process that
   has not looked in that long lets go without it (see
   TBgJob.NoticeRecord). One that does not read as a time goes too. *)
var
  SR: TSearchRec;
  P: string;
  At: Int64;
begin
  if FindFirst(JoinPath(SessionsDir, SubagentSessionPrefix + '*' + GoneExt), faAnyFile, SR) = 0 then
  try
    repeat
      if (SR.Attr and faDirectory) <> 0 then Continue;
      P := JoinPath(SessionsDir, SR.Name);
      try
        At := StrToInt64Def(Trim(ReadFileText(P)), 0);
      except
        At := 0;
      end;
      if At < Cutoff then SysUtils.DeleteFile(P);
    until FindNext(SR) <> 0;
  finally
    SysUtils.FindClose(SR);
  end;
end;

function SubagentOwnerExists(const Owner: string): Boolean;
var
  P: string;
begin
  Result := False;
  if Owner = '' then Exit;
  if IsSubagentSessionId(Owner) then
  begin
    P := SubagentMetaPath(SubagentRootOfSessionId(Owner));
    Result := (P <> '') and FileExists(P);
    Exit;
  end;
  P := SessionPath(Owner);
  if P = '' then Exit;
  (* TSession.Save writes "<id>.json.tmp" and renames it over the file; on
     Windows the old file is deleted first, so for a moment there is no
     "<id>.json" while a save is under way. Its .tmp is there then, and
     after the rename the file is: looked at in this order (file, .tmp,
     file again), a chat being saved is never read as gone. A .tmp left
     by a crashed save keeps the chat's subagents too, the safe side. *)
  Result := FileExists(P) or FileExists(P + '.tmp') or FileExists(P);
end;

function OwnerBusy(const Owner: string): Boolean;
begin
  Result := False;
  if (Owner = '') or not Assigned(GSubagentOwnerBusyFn) then Exit;
  try
    Result := GSubagentOwnerBusyFn(Owner);
  except
    Result := True;   { not known: treated as held }
  end;
end;

(* Record that C's owner was seen saved, under the lock, and only into a
   record that is still there. *)
procedure MarkOwnerSaved(const Root: string);
var
  C: TSubagentConv;
  P: string;
begin
  P := SubagentMetaPath(Root);
  if P = '' then Exit;
  StoreEnter(SessionsDir, False);
  try
    try
      if LoadSubagentConv(Root, C) and not C.OwnerSaved then
      begin
        C.OwnerSaved := True;
        WriteFileTextAtomic(P, ConvToJSON(C));
      end;
    except
      on E: Exception do
        LogWarn('subagent %s: could not note its chat as saved (%s)', [Root, E.Message]);
    end;
  finally
    StoreLeave;
  end;
end;

function SweepSubagentConvs(NowUnix_: Int64 = 0; DryRun: Boolean = False): Integer;
var
  All: TSubagentConvArray;
  i: Integer;
  Grace: Int64;
  Why: string;
  WithChat: Boolean;
begin
  Result := 0;
  if NowUnix_ = 0 then NowUnix_ := NowUnix;
  Grace := NowUnix_ - Int64(SubagentUnsavedOwnerGraceDays) * 86400;
  All := ListSubagentConvs;
  for i := 0 to High(All) do
  begin
    if SubagentOwnerExists(All[i].Owner) then
    begin
      if (not All[i].OwnerSaved) and not DryRun then MarkOwnerSaved(All[i].Root);
      Continue;
    end;
    if All[i].Owner = '' then
    begin
      Why := 'it has no owner';
      WithChat := False;
    end
    else if All[i].OwnerSaved or IsSubagentSessionId(All[i].Owner) then
    begin
      Why := 'its chat ' + All[i].Owner + ' no longer exists';
      WithChat := True;
    end
    else
    begin
      { never seen saved: may still be, while held or recently used }
      if OwnerBusy(All[i].Owner) or (All[i].UpdatedAt >= Grace) then Continue;
      Why := Format('its chat %s was never saved and it was last used more than %d days ago',
                    [All[i].Owner, SubagentUnsavedOwnerGraceDays]);
      WithChat := False;
    end;
    if DryRun then
    begin
      Inc(Result);
      Continue;
    end;
    (* WithChat leaves the marker, so a process holding it learns its chat
       went exactly as from that chat's own delete. A process holding a
       chat that was never saved is not told: the conversation is
       removed as by retention, and the job goes on in memory. *)
    if WithChat and Assigned(GSubagentOwnerDeletedHook) then
      try
        GSubagentOwnerDeletedHook(All[i].Owner);
      except
      end;
    if DeleteSubagentConv(All[i].Root, WithChat) then
    begin
      Inc(Result);
      LogInfo('subagent conversation %s removed: %s', [All[i].Root, Why]);
    end;
  end;
  if not DryRun then
    SweepGoneMarkers(NowUnix_ - Int64(SubagentGoneKeepDays) * 86400);
end;

(* The chats whose subagents keep them (CleanupIdleChats): a subagent
   used within the window, or one that may be at work -- what it does is
   its chat's activity. *)
procedure CollectCleanupKeep(Cutoff, Stale: Int64; Keep: TStringList);
var
  Convs: TSubagentConvArray;
  i: Integer;
begin
  Keep.Clear;
  Convs := ListSubagentConvs;
  for i := 0 to High(Convs) do
    if (Convs[i].UpdatedAt >= Cutoff) or
       ((SubagentLastRun(Convs[i]).State = 'running') and (Convs[i].UpdatedAt >= Stale)) then
      Keep.Add(Convs[i].Owner);
end;

(* The whole rule for one chat, from M as read: idle since before Cutoff
   (Stamp says when), in no project, not pinned, kept by none of its
   subagents (Keep), and nothing of it held by this process. *)
function ChatIsIdle(const M: TSessionMeta; Cutoff: Int64; Keep: TStringList;
  out Stamp: Int64): Boolean;
begin
  Result := False;
  Stamp := M.UpdatedAt;
  if Stamp = 0 then Stamp := M.CreatedAt;
  if Stamp = 0 then Exit;                    { no time: not judged }
  if Stamp >= Cutoff then Exit;
  if (M.Project <> '') or (PendingSessionProject(M.Id) <> '') then
    Exit;   { a project's lifecycle is its own (archive) }
  if (M.PinnedAt > 0) or (StoredSessionPinnedAt(M.Id) > 0) then Exit;
  if Keep.IndexOf(M.Id) >= 0 then Exit;
  if OwnerBusy(M.Id) then Exit;
  Result := True;
end;

(* The same rule again, from the disk as it is now: what the list said
   may be old by the time the chat's lock is held (a turn that ended in
   between saved a new reply). False when the chat is gone or no longer
   idle. *)
function ChatStillIdle(const Id: string; Cutoff, Stale: Int64;
  out Stamp: Int64): Boolean;
var
  S: TSession;
  Keep: TStringList;
begin
  Result := False;
  Stamp := 0;
  Keep := TStringList.Create;
  S := TSession.Create(Id);
  try
    if not S.MetaExists then Exit;
    Keep.Sorted := True;
    Keep.Duplicates := dupIgnore;
    CollectCleanupKeep(Cutoff, Stale, Keep);
    Result := ChatIsIdle(S.Meta, Cutoff, Keep, Stamp);
  finally
    S.Free;
    Keep.Free;
  end;
end;

function CleanupIdleChats(Days: Integer; NowUnix_: Int64; DryRun: Boolean;
  out Removed: TArray<string>): Integer;
var
  Sessions: TSessionMetaArray;
  Keep: TStringList;
  i: Integer;
  Cutoff, Stale, Stamp: Int64;
  Id: string;
  Lock: TCriticalSection;
  Go: Boolean;
begin
  Result := 0;
  SetLength(Removed, 0);
  if Days <= 0 then Exit;
  if NowUnix_ = 0 then NowUnix_ := NowUnix;
  Cutoff := NowUnix_ - Int64(Days) * 86400;
  Stale := NowUnix_ - Int64(SubagentRunningStaleDays) * 86400;
  Keep := TStringList.Create;
  try
    Keep.Sorted := True;
    Keep.Duplicates := dupIgnore;
    CollectCleanupKeep(Cutoff, Stale, Keep);
    Sessions := ListSessions;   { chats only: no buckets, no subagents }
    for i := 0 to High(Sessions) do
    begin
      Id := Sessions[i].Id;
      { the first look, from the list: most chats stop here }
      if not ChatIsIdle(Sessions[i], Cutoff, Keep, Stamp) then Continue;
      if Assigned(GCleanupBeforeLockHook) then GCleanupBeforeLockHook(Id);
      { A turn running on it here holds this lock; skipped, not waited for.
        Held while it is looked at again and goes, so no turn of this
        process starts or ends meanwhile. A dry run takes it too and asks
        the same, so what it lists is what a real run would remove. }
      Lock := SessionTurnLock(Id);
      if not Lock.TryEnter then Continue;
      try
        { the second look, from the disk, under the lock: a turn that ended
          after the list was read, a pin or a project set meanwhile, a
          subagent started since, each keeps the chat }
        Go := ChatStillIdle(Id, Cutoff, Stale, Stamp);
        if Go and not DryRun then Go := DeleteSession(Id);
        if Go then
        begin
          SetLength(Removed, Length(Removed) + 1);
          Removed[High(Removed)] := Id;
          Inc(Result);
          if not DryRun then
            LogInfo('sessions.cleanup_days: removed chat %s (untouched since %s) with its subagents',
                    [Id, FormatDateTime('yyyy-mm-dd', UnixToDateTime(Stamp, False))]);
        end;
      finally
        Lock.Leave;
      end;
    end;
  finally
    Keep.Free;
  end;
end;

function SubagentOwnedBy(const C: TSubagentConv; const Owner: string): Boolean;
begin
  Result := C.Exists and (Owner <> '') and (C.Owner = Owner);
end;

function SubagentShownState(const C: TSubagentConv; Live: Boolean): string;
begin
  Result := SubagentLastRun(C).State;
  if (Result = 'running') and not Live then Result := 'interrupted';
  if Result = '' then Result := 'unknown';
end;

function WordsMatch(const Hay, Query: string): Boolean;
var
  L: TStringList;
  i: Integer;
begin
  Result := True;
  if Trim(Query) = '' then Exit;
  L := TStringList.Create;
  try
    L.Delimiter := ' ';
    L.StrictDelimiter := True;
    L.DelimitedText := LowerCase(Trim(Query));
    for i := 0 to L.Count - 1 do
      if (Trim(L[i]) <> '') and (Pos(Trim(L[i]), Hay) = 0) then Exit(False);
  finally
    L.Free;
  end;
end;

function SubagentRowsText(const Convs: TSubagentConvArray; const Owner, Query,
  State: string; Limit: Integer; IsLive: TSubagentLiveFn; out Total: Integer): string;
var
  i, j, Shown: Integer;
  Hay, St, Who, Line, WantState: string;
  Last: TSubagentRun;
  Live: Boolean;
begin
  Result := '';
  Total := 0;
  Shown := 0;
  WantState := LowerCase(Trim(State));
  for i := 0 to High(Convs) do
  begin
    if not SubagentOwnedBy(Convs[i], Owner) then Continue;
    Last := SubagentLastRun(Convs[i]);
    Live := (Last.State = 'running') and Assigned(IsLive) and IsLive(Last.Handle);
    St := SubagentShownState(Convs[i], Live);
    if (WantState <> '') and (St <> WantState) then Continue;
    Hay := Convs[i].Topic + #10 + Convs[i].Agent + #10 + Convs[i].Persona;
    for j := 0 to High(Convs[i].Runs) do
      Hay := Hay + #10 + Convs[i].Runs[j].Brief + #10 + Convs[i].Runs[j].Report;
    if not WordsMatch(LowerCase(Hay), Query) then Continue;
    Inc(Total);
    if Shown >= Limit then Continue;
    Who := Convs[i].Agent;
    if Convs[i].Persona <> '' then Who := Who + ' as ' + Convs[i].Persona;
    Line := Format('%s  %s  %s  runs=%d  %s  %s  "%s"',
      [Last.Handle, St,
       FormatDateTime('yyyy-mm-dd hh:nn', UnixToDateTime(Convs[i].UpdatedAt, False)),
       Length(Convs[i].Runs), Who, Convs[i].Mode, Convs[i].Topic]);
    if Result <> '' then Result := Result + #10;
    Result := Result + Line;
    Inc(Shown);
  end;
end;

procedure OnSessionDeleted(const Id: string);
begin
  if IsSubagentSessionId(Id) then Exit;
  { First whoever holds its subagents in memory (the coordinator: it stops
    the running ones and lets go of the rest), then the files. A run that
    ends in between finds no record and writes nothing (SaveSubagentRunEnd). }
  if Assigned(GSubagentOwnerDeletedHook) then
    try
      GSubagentOwnerDeletedHook(Id);
    except
    end;
  DeleteSubagentConvsOf(Id);
end;

initialization
  GLock := TCriticalSection.Create;
  GSessionDeletedHook := OnSessionDeleted;

finalization
  GSessionDeletedHook := nil;
  { not freed: a job thread that outlives the unit may still save }

end.
