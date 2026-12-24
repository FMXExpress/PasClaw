program subagent_lifetime_tests;
(*
  How long a saved subagent conversation lives, and the optional cleanup
  of old chats (sessions.cleanup_days).

    - a subagent lives exactly as long as the chat that owns it: no count
      and no age removes one whose chat is there, a year on, three hundred
      of them;
    - deleting the chat deletes them;
    - the sweep (pasclaw maintain) removes what has no chat to come back
      to: a chat whose file went without them (with the marker a chat's
      delete leaves, at once however recent), a record with no owner;
    - per kind of owner: an ordinary chat, a project's chat, a `pasclaw
      agent` / cron / heartbeat session (each a session file); another
      subagent (its record); an owner never seen saved (kept while this
      process holds its work and for SubagentUnsavedOwnerGraceDays after
      the last use, then removed without a marker); a chat saved after its
      subagent was is noted by the sweep, and then counts as deleted when
      its file goes;
    - deletion markers expire after SubagentGoneKeepDays;
    - cleanup: off (0) removes nothing; on, it removes chats untouched for
      N days with their subagents, and never a pinned chat, a project's
      chat, one with a turn running, one this process holds unfinished
      work of, one with a recent subagent run marked running, or one
      whose subagent was used within the window; a running mark left by a
      dead process (older than SubagentRunningStaleDays) does not protect.

  PASCLAW_HOME is the test's own (the Makefile target sets it).
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, SyncObjs, DateUtils,
  PasClaw.JSON,
  PasClaw.Utils,
  PasClaw.Providers.Types,
  PasClaw.Session.Store,
  PasClaw.Session.Subagents;

var
  NowU: Int64;
  GBusy: string = '';

procedure Check(Cond: Boolean; const Msg: string);
begin
  if not Cond then
  begin
    WriteLn('FAIL: ' + Msg);
    Halt(1);
  end;
end;

function BusyStub(const Owner: string): Boolean;
begin
  Result := (GBusy <> '') and (Owner = GBusy);
end;

procedure MakeChat(const Id: string; Updated: Int64; const Project: string = '');
var
  S: TSession;
begin
  S := TSession.Create(Id);
  try
    SetLength(S.Messages, 1);
    S.Messages[0] := MakeMessage(mrUser, 'hello');
    S.Meta.CreatedAt := Updated;
    S.Meta.UpdatedAt := Updated;
    S.Meta.Project := Project;
    S.Save;
  finally
    S.Free;
  end;
end;

var
  GSeq: Integer = 0;

function NewRoot: string;
begin
  Inc(GSeq);
  Result := 'bg-' + LowerCase(IntToHex($A00000 + GSeq, 6));
end;

(* A conversation of Owner, its last use At (0 = now), its last run in
   State. Saved as a real run is, then its time put back. *)
function Sub(const Owner: string; At: Int64 = 0; const State: string = 'done'): string;
var
  Head: TSubagentConv;
  Run: TSubagentRun;
  O: TJsonObject;
  P: string;
begin
  Result := NewRoot;
  Head := Default(TSubagentConv);
  Head.Root := Result;
  Head.Owner := Owner;
  Head.Agent := 'worker';
  Head.Mode := 'build';
  Run := Default(TSubagentRun);
  Run.Handle := Result;
  Run.Run := 1;
  Run.State := State;
  Run.Brief := 'work for ' + Owner;
  Check(SaveSubagentRun(Head, Run), 'saved: ' + Result);
  Check(SaveSubagentTranscript(Result, 'work', 'm', 'sys',
        [MakeMessage(mrUser, 'go')], [MakeMessage(mrUser, 'go')]), 'its transcript');
  if At <> 0 then
  begin
    P := SubagentMetaPath(Result);
    O := JsonTryParse(ReadFileText(P));
    Check(O <> nil, 'its record parses');
    try
      O.PutInt('updated_at', At);
      O.PutInt('created_at', At);
      WriteFileTextAtomic(P, O.ToJSON);
    finally
      O.Free;
    end;
  end;
end;

function Has(const Root: string): Boolean;
var
  C: TSubagentConv;
begin
  Result := LoadSubagentConv(Root, C);
  if not Result then
    Check(not FileExists(SessionPath(SubagentSessionId(Root))) and
          not HasSessionLog(SubagentSessionId(Root)),
          Root + ': its record went, and its transcript and log with it');
end;

function Days(N: Integer): Int64;
begin
  Result := Int64(N) * 86400;
end;

procedure TestNoCountNoAge;
var
  i: Integer;
  R: array of string;
begin
  MakeChat('chat-live', NowU);
  SetLength(R, 300);
  for i := 0 to High(R) do R[i] := Sub('chat-live', NowU - Days(400));
  Check(SweepSubagentConvs(NowU + Days(365)) = 0, 'a year on, nothing of a live chat goes');
  for i := 0 to High(R) do Check(Has(R[i]), 'kept: ' + R[i]);
  Check(DeleteSession('chat-live'), 'the chat is deleted');
  for i := 0 to High(R) do Check(not Has(R[i]), 'deleting the chat took ' + R[i]);
  Check(FileExists(SubagentGonePath(R[0])), 'with the marker a chat''s delete leaves');
  WriteLn('  ok: 300 subagents of a live chat survive any count and a year; deleting the chat takes them');
end;

procedure TestOrphans;
var
  A, B, Fresh, NoOwner, Late: string;
begin
  { a chat whose file went by hand: its subagents go at the next sweep,
    however recent, with the marker }
  MakeChat('chat-gone', NowU);
  A := Sub('chat-gone');
  Fresh := Sub('chat-gone');
  SysUtils.DeleteFile(SessionPath('chat-gone'));
  Check(SweepSubagentConvs(NowU, True) = 2, 'a dry run counts both');
  Check(Has(A) and Has(Fresh), 'and removes nothing');
  Check(SweepSubagentConvs(NowU) = 2, 'the sweep removes both');
  Check(not Has(A) and not Has(Fresh), 'gone');
  Check(SubagentRecordFate(SubagentMetaPath(A)) = sfDeletedWithChat,
        'as deleted with its chat (the marker), for a process holding it');

  { no owner at all: nobody can reach it }
  NoOwner := Sub('');
  Check(SweepSubagentConvs(NowU) = 1, 'a record with no owner goes');
  Check(not Has(NoOwner), 'gone');

  { an owner never seen saved: kept for the grace, held work keeps it
    longer, then it goes without a marker }
  B := Sub('fpc-tui-session', NowU - Days(SubagentUnsavedOwnerGraceDays - 1));
  Check(SweepSubagentConvs(NowU) = 0, 'within the grace it stays');
  Check(Has(B), 'kept');
  GBusy := 'fpc-tui-session';
  Check(SweepSubagentConvs(NowU + Days(30)) = 0, 'past the grace, but this process holds its chat''s work');
  GBusy := '';
  Check(SweepSubagentConvs(NowU + Days(2)) = 1, 'past the grace, it goes');
  Check(not Has(B), 'gone');
  Check(SubagentRecordFate(SubagentMetaPath(B)) = sfRemoved, 'without a marker: its chat was never deleted');

  { saved before its chat (a first turn's subagent), the chat saved
    after: the sweep notes it; when the chat's file then goes, its
    subagent goes at once, though recent }
  Late := Sub('chat-late');
  Check(SweepSubagentConvs(NowU) = 0, 'a recent subagent of a chat not saved yet stays');
  MakeChat('chat-late', NowU);
  Check(SweepSubagentConvs(NowU) = 0, 'its chat is saved now');
  Check(Has(Late), 'kept');
  SysUtils.DeleteFile(SessionPath('chat-late'));
  Check(SweepSubagentConvs(NowU) = 1, 'the chat seen saved and now gone: its subagent goes at once');
  Check(SubagentRecordFate(SubagentMetaPath(Late)) = sfDeletedWithChat, 'with the marker');
  WriteLn('  ok: the sweep removes what has no chat: a chat gone by hand (at once, marked), no owner, ' +
          'an owner never saved after the grace (unless held); a chat saved late is noted');
end;

procedure TestOwnerKinds;
var
  Proj, Agent, Cron, Hb, Parent, Child: string;
begin
  { every chat-like owner is a session file in the same store }
  MakeChat('chat-proj', NowU - Days(900), 'my-project');
  MakeChat('20261224T101010-a1b2c3d4', NowU - Days(900));     { a `pasclaw agent` session }
  MakeChat('cron-nightly-report', NowU - Days(900));
  MakeChat('heartbeat', NowU - Days(900));
  Proj := Sub('chat-proj', NowU - Days(900));
  Agent := Sub('20261224T101010-a1b2c3d4', NowU - Days(900));
  Cron := Sub('cron-nightly-report', NowU - Days(900));
  Hb := Sub('heartbeat', NowU - Days(900));
  { a subagent owned by another subagent: lives while that one's record does }
  Parent := Sub('chat-proj');
  Child := Sub(SubagentSessionId(Parent), NowU - Days(900));
  Check(SweepSubagentConvs(NowU + Days(100)) = 0, 'every kind of owner that exists keeps its subagents');
  Check(Has(Proj) and Has(Agent) and Has(Cron) and Has(Hb) and Has(Child), 'all kept');
  Check(SubagentOwnerExists('chat-proj') and SubagentOwnerExists(SubagentSessionId(Parent)) and
        not SubagentOwnerExists('') and not SubagentOwnerExists('no-such-chat') and
        not SubagentOwnerExists(SubagentSessionId('bg-ffffff')), 'SubagentOwnerExists');
  Check(DeleteSubagentConv(Parent), 'the parent subagent goes');
  Check(SweepSubagentConvs(NowU) = 1, 'and the sweep takes its child');
  Check(not Has(Child), 'gone');
  Check(DeleteSession('cron-nightly-report') and DeleteSession('heartbeat') and
        DeleteSession('20261224T101010-a1b2c3d4') and DeleteSession('chat-proj'), 'the owners are deleted');
  Check(not Has(Proj) and not Has(Agent) and not Has(Cron) and not Has(Hb), 'each took its subagent');
  WriteLn('  ok: owner kinds: chat, project chat, agent / cron / heartbeat session, a subagent''s subagent');
end;

type
  THolder = class(TThread)
  public
    Id: string;
    Taken, Release: TEvent;
    procedure Execute; override;
  end;

procedure THolder.Execute;
var
  L: TCriticalSection;
begin
  L := SessionTurnLock(Id);
  L.Enter;
  try
    Taken.SetEvent;
    Release.WaitFor(INFINITE);
  finally
    L.Leave;
  end;
end;

procedure TestCleanup;
var
  Old, OldSub, Pinned, Proj, Recent, Busy, Turn, Running, DeadRun, ActiveSub: string;
  S1, S2, S3, S4, Gone: TArray<string>;
  PinAt: Int64;
  H: THolder;
  N: Integer;
begin
  Old := 'chat-old';            MakeChat(Old, NowU - Days(100));
  OldSub := Sub(Old, NowU - Days(100));
  Pinned := 'chat-pinned';      MakeChat(Pinned, NowU - Days(100));
  Check(SetSessionPinned(Pinned, True, PinAt), 'pinned');
  Proj := 'chat-of-project';    MakeChat(Proj, NowU - Days(100), 'proj');
  Recent := 'chat-recent';      MakeChat(Recent, NowU - Days(5));
  Busy := 'chat-busy';          MakeChat(Busy, NowU - Days(100));
  Turn := 'chat-turn';          MakeChat(Turn, NowU - Days(100));
  Running := 'chat-running';    MakeChat(Running, NowU - Days(100));
  Sub(Running, NowU - Days(2), 'running');
  DeadRun := 'chat-deadrun';    MakeChat(DeadRun, NowU - Days(100));
  S3 := nil;
  Sub(DeadRun, NowU - Days(SubagentRunningStaleDays + 40), 'running');
  ActiveSub := 'chat-activesub'; MakeChat(ActiveSub, NowU - Days(100));
  Sub(ActiveSub, NowU - Days(3));

  { off }
  Check(CleanupIdleChats(0, NowU, False, S1) = 0, 'off removes nothing');
  Check(FileExists(SessionPath(Old)), 'the old chat is there');

  { a dry run names; removes nothing }
  GBusy := Busy;
  N := CleanupIdleChats(30, NowU, True, S2);
  Check(N = 3, 'a dry run would remove the old chat, the one of a running turn, and the dead run''s: ' + IntToStr(N));
  Check(FileExists(SessionPath(Old)) and Has(OldSub), 'and removes nothing');

  { a turn running on chat-turn (another thread holds its lock) }
  H := THolder.Create(True);
  H.Id := Turn;
  H.Taken := TEvent.Create(nil, True, False, '');
  H.Release := TEvent.Create(nil, True, False, '');
  H.FreeOnTerminate := False;
  H.Start;
  Check(H.Taken.WaitFor(5000) = wrSignaled, 'the turn holds its lock');
  try
    N := CleanupIdleChats(30, NowU, False, S3);
  finally
    H.Release.SetEvent;
    H.WaitFor;
    H.Taken.Free; H.Release.Free; H.Free;
  end;
  GBusy := '';
  Check(N = 2, 'removed: the old chat and the dead run''s: ' + IntToStr(N));
  Check(not FileExists(SessionPath(Old)) and not Has(OldSub), 'the old chat and its subagent went');
  Check(SubagentRecordFate(SubagentMetaPath(OldSub)) = sfDeletedWithChat, 'as a chat''s delete leaves it');
  Check(not FileExists(SessionPath(DeadRun)), 'a running mark of a dead process does not keep its chat');
  Check(FileExists(SessionPath(Pinned)), 'never a pinned chat');
  Check(FileExists(SessionPath(Proj)), 'never a project''s chat');
  Check(FileExists(SessionPath(Recent)), 'not one touched within the window');
  Check(FileExists(SessionPath(Busy)), 'not one this process holds work of');
  Check(FileExists(SessionPath(Turn)), 'not one with a turn running');
  Check(FileExists(SessionPath(Running)), 'not one with a subagent at work');
  Check(FileExists(SessionPath(ActiveSub)), 'not one whose subagent was used within the window');

  { the turn over and the work done: those go next time }
  N := CleanupIdleChats(30, NowU, False, S4);
  Check(N = 2, 'then the chat whose turn ended and the one no longer busy go: ' + IntToStr(N));
  Gone := S4;
  Check(((Gone[0] = Turn) or (Gone[1] = Turn)) and ((Gone[0] = Busy) or (Gone[1] = Busy)), 'those two');
  WriteLn('  ok: cleanup: off does nothing; on removes old chats with their subagents, never pinned / ' +
          'project / recent / running turn / held work / subagent at work or recently used');
end;

{ The window between the list and the lock: what happens to a chat there
  (GCleanupBeforeLockHook) is what the second look sees. }
procedure RaceHook(const Id: string);
var
  PinAt: Int64;
  Suffix: string;
begin
  Suffix := Copy(Id, 4, MaxInt);
  if Suffix = 'turn' then
    MakeChat(Id, NowU)                       { a turn ended and saved its reply }
  else if Suffix = 'pin' then
    SetSessionPinned(Id, True, PinAt)
  else if Suffix = 'proj' then
    MakeChat(Id, NowU - Days(100), 'proj-now')   { put in a project, nothing else }
  else if Suffix = 'sub' then
    Sub(Id, NowU)                            { a subagent started from it }
  else if Suffix = 'gone' then
    DeleteSession(Id);                       { someone else deleted it }
end;

procedure TestCleanupRecheck;
const
  KINDS: array[0..5] of string = ('turn', 'pin', 'proj', 'sub', 'gone', 'still');
var
  Got: TArray<string>;
  Pfx: string;
  k, Round_: Integer;
  N: Integer;
begin
  for Round_ := 0 to 1 do
  begin
    if Round_ = 0 then Pfx := 'rr-' else Pfx := 'rd-';
    for k := 0 to High(KINDS) do
      MakeChat(Pfx + KINDS[k], NowU - Days(100));
    GCleanupBeforeLockHook := RaceHook;
    try
      { round 0 a real run, round 1 a dry run: the same answer }
      N := CleanupIdleChats(30, NowU, Round_ = 1, Got);
    finally
      GCleanupBeforeLockHook := nil;
    end;
    Check(N = 1, Pfx + ': only the chat nothing happened to is removed: ' + IntToStr(N));
    Check((Length(Got) = 1) and (Got[0] = Pfx + 'still'), Pfx + ': and it is that one');
    Check(FileExists(SessionPath(Pfx + 'turn')), Pfx + ': a turn that saved in the window keeps its chat');
    Check(FileExists(SessionPath(Pfx + 'pin')), Pfx + ': a pin set in the window keeps it');
    Check(FileExists(SessionPath(Pfx + 'proj')), Pfx + ': a project set in the window keeps it');
    Check(FileExists(SessionPath(Pfx + 'sub')), Pfx + ': a subagent started in the window keeps it');
    Check(FileExists(SessionPath(Pfx + 'still')) = (Round_ = 1),
      Pfx + ': the unchanged chat goes, unless this is the dry run');
  end;
  WriteLn('  ok: cleanup looks again under the lock: a turn, pin, project or subagent in the window keeps the chat; ' +
          'a dry run answers the same');
end;

{ A save of the owner on Windows deletes "<id>.json" and renames its .tmp in:
  for that moment only the .tmp is there, and the chat is not gone. }
procedure TestOwnerMidSave;
var
  R: string;
  P: string;
begin
  MakeChat('chat-saving', NowU);
  R := Sub('chat-saving');
  SweepSubagentConvs(NowU);                  { seen saved: owner_saved }
  P := SessionPath('chat-saving');
  Check(RenameFile(P, P + '.tmp'), 'the save''s moment: only the .tmp');
  Check(SubagentOwnerExists('chat-saving'), 'a chat mid-save exists');
  Check(SweepSubagentConvs(NowU) = 0, 'the sweep leaves its subagent');
  Check(Has(R), 'kept');
  Check(RenameFile(P + '.tmp', P), 'the save ends');
  Check(DeleteSession('chat-saving'), 'gone for real');
  Check(not Has(R), 'and its subagent with it');
  WriteLn('  ok: a chat in the middle of a save is not read as gone');
end;

procedure TestGoneMarkers;
var
  R: string;
begin
  MakeChat('chat-m', NowU);
  R := Sub('chat-m');
  Check(DeleteSession('chat-m'), 'deleted');
  SweepSubagentConvs(NowU + Days(29));   { a month: what the docs promise }
  Check(FileExists(SubagentGonePath(R)), 'the marker is kept for SubagentGoneKeepDays');
  SweepSubagentConvs(NowU + Days(31));
  Check(not FileExists(SubagentGonePath(R)), 'and swept after');
  WriteLn('  ok: deletion markers are kept ' + IntToStr(SubagentGoneKeepDays) + ' days');
end;

begin
  NowU := DateTimeToUnix(Now, False);
  GSubagentOwnerBusyFn := BusyStub;
  TestNoCountNoAge;
  TestOrphans;
  TestOwnerKinds;
  TestGoneMarkers;
  TestCleanup;
  TestCleanupRecheck;
  TestOwnerMidSave;
  WriteLn('subagent_lifetime_tests: OK');
end.
