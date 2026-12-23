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

  Retention: at most SubagentKeepCount conversations per workspace, none
  untouched for more than SubagentKeepDays days. Saving a new conversation
  sweeps, and so does `pasclaw maintain` (SweepSubagentConvs). A
  conversation with a run still marked running is not swept until it is
  SubagentKeepDays old: a process that died mid-run leaves that mark behind.
  Deleting the chat that owns them deletes them (GSessionDeletedHook).

  Writes are whole-file and atomic, serialised in this process by one lock.
  Two processes on one workspace (a gateway and a TUI) each write only the
  conversations of their own jobs.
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
  SubagentKeepCount = 200;
  SubagentKeepDays  = 30;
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

function DeleteSubagentConv(const Root: string): Boolean;
{ Delete what chat Owner owned. Returns how many. }
function DeleteSubagentConvsOf(const Owner: string): Integer;

(* Apply the retention rule at NowUnix_ (0 = the clock). Returns how many
   conversations went. DryRun counts without deleting. *)
function SweepSubagentConvs(NowUnix_: Int64 = 0; DryRun: Boolean = False): Integer;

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
  DateUtils, SyncObjs,
  PasClaw.JSON,
  PasClaw.Utils,
  PasClaw.Logger,
  PasClaw.Session.Store;

var
  GLock: TCriticalSection = nil;

function NowUnix: Int64;
begin
  Result := DateTimeToUnix(Now, False);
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

function ListSubagentConvs: TSubagentConvArray;
var
  SR: TSearchRec;
  Name, Root: string;
  C, Pivot: TSubagentConv;
  i, j, N: Integer;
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
  { newest first; the list is at most a few hundred }
  for i := 1 to High(Result) do
  begin
    Pivot := Result[i];
    j := i - 1;
    while (j >= 0) and ((Result[j].UpdatedAt < Pivot.UpdatedAt) or
          ((Result[j].UpdatedAt = Pivot.UpdatedAt) and (Result[j].Root < Pivot.Root))) do
    begin
      Result[j + 1] := Result[j];
      Dec(j);
    end;
    Result[j + 1] := Pivot;
  end;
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
  Created: Boolean;
begin
  Result := False;
  P := SubagentMetaPath(Head.Root);
  if P = '' then Exit;
  R := Run;
  R.Brief  := Capped(R.Brief, SubagentBriefChars);
  R.Report := Capped(R.Report, SubagentReportChars);
  R.Error  := Capped(R.Error, SubagentBriefChars);
  Created := False;
  GLock.Enter;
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
        Created := True;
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
      C.Exists := True;
      ForceDirectories(SessionsDir);
      WriteFileTextAtomic(P, ConvToJSON(C));
      Result := True;
    except
      on E: Exception do
        LogWarn('subagent %s: its record could not be saved (%s)', [Head.Root, E.Message]);
    end;
  finally
    GLock.Leave;
  end;
  if Created and Result then
    try
      SweepSubagentConvs;
    except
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
  GLock.Enter;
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
    GLock.Leave;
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
  GLock.Enter;
  try
    if not FileExists(P) then Exit;
    { The transcript first: a record that says "done" must have one. }
    if Length(Msgs) > 0 then
      SaveSubagentTranscript(Head.Root, Head.Topic, Head.Model, SystemPrompt, Msgs, NewMsgs);
    Result := SaveSubagentRun(Head, Run, False);
  finally
    GLock.Leave;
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

function DeleteSubagentConv(const Root: string): Boolean;
var
  P: string;
begin
  Result := False;
  P := SubagentMetaPath(Root);
  if P = '' then Exit;
  GLock.Enter;
  try
    { The session file may not exist (a first run that never finished);
      the record is what makes it a conversation. }
    DeleteSession(SubagentSessionId(Root));
    if FileExists(P) then Result := SysUtils.DeleteFile(P);
  finally
    GLock.Leave;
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
      if DeleteSubagentConv(All[i].Root) then Inc(Result);
end;

function SubagentLastRun(const C: TSubagentConv): TSubagentRun;
begin
  if Length(C.Runs) = 0 then Result := Default(TSubagentRun)
  else Result := C.Runs[High(C.Runs)];
end;

function SweepSubagentConvs(NowUnix_: Int64 = 0; DryRun: Boolean = False): Integer;
var
  All: TSubagentConvArray;
  i, Kept: Integer;
  Cutoff: Int64;
  Go: Boolean;
begin
  Result := 0;
  if NowUnix_ = 0 then NowUnix_ := NowUnix;
  Cutoff := NowUnix_ - Int64(SubagentKeepDays) * 86400;
  All := ListSubagentConvs;   { newest first }
  Kept := 0;
  for i := 0 to High(All) do
  begin
    Go := All[i].UpdatedAt < Cutoff;
    if (not Go) and (Kept >= SubagentKeepCount) then
      { past the count: the oldest go, but not one that may be at work }
      Go := SubagentLastRun(All[i]).State <> 'running';
    if not Go then
    begin
      Inc(Kept);
      Continue;
    end;
    if DryRun or DeleteSubagentConv(All[i].Root) then Inc(Result);
  end;
  if (Result > 0) and not DryRun then
    LogInfo('subagent conversations: %d removed (keep %d, %d days)',
            [Result, SubagentKeepCount, SubagentKeepDays]);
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
