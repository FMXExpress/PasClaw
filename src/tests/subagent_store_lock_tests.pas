(*
  subagent_store_lock_tests -- the subagent store between two PROCESSES.

  PasClaw.Session.Subagents saves the end of a run "only into a record that
  still exists". The look and the write used to be one step in this process
  only; another process (`pasclaw session delete`, `pasclaw maintain`, a
  TUI) could delete between the two, and the run's end wrote the transcript
  and the record back, or could delete half of a save and leave files with
  no record. This program is both processes: run with arguments it is the
  other one.

    - a chat's delete in another process, started in the middle of a run's
      end (after the look, before the write), waits for the whole save and
      then takes all of it: nothing is left;
    - the same for the retention sweep (`pasclaw maintain`);
    - a run's end that starts in the middle of another process's delete
      waits, then finds no record and writes nothing: no transcript without
      a record;
    - each of the three again WITHOUT the lock across processes, to show
      the sequence is the one that goes wrong;
    - a process killed while it holds the lock does not hold it: the next
      save goes through at once;
    - a conversation deleted with its chat leaves its marker before the
      record goes, one deleted otherwise leaves none, and a new
      conversation is not the deleted one its handle named.

  make test-subagent-store-lock
*)
program subagent_store_lock_tests;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, DateUtils, Process,
  PasClaw.Utils,
  PasClaw.Providers.Types,
  PasClaw.Session.Store,
  PasClaw.Session.Subagents;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Halt(1);
end;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

{ --------------------------------------------------------- the store }

function HeadOf(const Root, Owner: string): TSubagentConv;
begin
  Result := Default(TSubagentConv);
  Result.Root  := Root;
  Result.Owner := Owner;
  Result.Agent := 'worker';
  Result.Mode  := 'build';
  Result.Model := 'fake';
  Result.Topic := 'count the terns';
end;

function RunOf(const Root, State: string): TSubagentRun;
begin
  Result := Default(TSubagentRun);
  Result.Handle := Root;
  Result.Run    := 1;
  Result.State  := State;
  Result.Mode   := 'build';
  Result.Brief  := 'count the terns';
  Result.StartedAt := DateTimeToUnix(Now, False);
  if State <> 'running' then
  begin
    Result.FinishedAt := Result.StartedAt;
    Result.Report := 'forty terns';
  end;
end;

function Talk: TMessageArray;
begin
  SetLength(Result, 2);
  Result[0] := MakeMessage(mrUser, 'count the terns');
  Result[1] := MakeMessage(mrAssistant, 'forty terns');
end;

procedure MakeChat(const Id: string);
var
  S: TSession;
begin
  S := TSession.Create(Id);
  try
    SetLength(S.Messages, 1);
    S.Messages[0] := MakeMessage(mrUser, 'hello');
    S.Save;
  finally
    S.Free;
  end;
end;

{ A chat with one subagent conversation, its run marked running. }
procedure MakeRunning(const Root, Owner: string);
begin
  MakeChat(Owner);
  Check(SaveSubagentRun(HeadOf(Root, Owner), RunOf(Root, 'running')), 'the record is made: ' + Root);
end;

function EndRun(const Root, Owner: string): Boolean;
begin
  Result := SaveSubagentRunEnd(HeadOf(Root, Owner), RunOf(Root, 'done'), 'sys', Talk, Talk);
end;

function HasRecord(const Root: string): Boolean;
begin
  Result := FileExists(SubagentMetaPath(Root));
end;

function HasTranscript(const Root: string): Boolean;
begin
  Result := FileExists(SessionPath(SubagentSessionId(Root))) or
            HasSessionLog(SubagentSessionId(Root));
end;

{ ------------------------------------------------- the other process }

procedure Touch(const Path: string);
begin
  WriteFileText(Path, 'x');
end;

var
  GFlag: string = '';
  GHoldMs: Integer = 0;

procedure ChildProbe(const Stage: string);
begin
  if Stage <> 'delete-begun' then Exit;
  Touch(GFlag);
  Sleep(GHoldMs);
end;

(* delete-chat <chat>            what `pasclaw session delete` does
   sweep <chat>                  what `pasclaw maintain` does once <chat>'s
                                 file is gone without its subagents (removed
                                 by hand): the sweep takes them
   slow-delete <chat> <flag> <ms>   a chat's delete that stops for <ms>
                                 between the transcript and the record,
                                 with <flag> written when it is there *)
procedure RunAsOtherProcess;
var
  Mode: string;
begin
  Mode := ParamStr(1);
  if Mode = 'delete-chat' then
  begin
    if not DeleteSession(ParamStr(2)) then Halt(3);
  end
  else if Mode = 'sweep' then
  begin
    SysUtils.DeleteFile(SessionPath(ParamStr(2)));
    SweepSubagentConvs;
  end
  else if Mode = 'slow-delete' then
  begin
    GFlag := ParamStr(3);
    GHoldMs := StrToIntDef(ParamStr(4), 1000);
    GSubagentStoreProbe := ChildProbe;
    if not DeleteSession(ParamStr(2)) then Halt(3);
  end
  else
    Halt(2);
  Halt(0);
end;

function StartOther(const Args: array of string): TProcess;
var
  i: Integer;
begin
  Result := TProcess.Create(nil);
  Result.Executable := ParamStr(0);
  for i := 0 to High(Args) do Result.Parameters.Add(Args[i]);
  Result.Options := [];
  Result.Execute;
end;

procedure WaitGone(P: TProcess; const What: string);
var
  i: Integer;
begin
  for i := 1 to 600 do
  begin
    if not P.Running then
    begin
      Check(P.ExitStatus = 0, What + ' exited ' + IntToStr(P.ExitStatus));
      Exit;
    end;
    Sleep(25);
  end;
  P.Terminate(9);
  Fail_(What + ' never ended');
end;

procedure WaitFlag(const Flag, What: string);
var
  i: Integer;
begin
  for i := 1 to 400 do
  begin
    if FileExists(Flag) then Exit;
    Sleep(25);
  end;
  Fail_(What + ' never got there');
end;

{ ------------------------------------------------------------ tests }

var
  GOther: TProcess = nil;
  GOtherArgs: array of string;
  GOtherStillRunning: Boolean = False;

procedure SpawnInWindow(const Stage: string);
(* In the middle of a run's end: the record was seen, nothing is written
   yet. The other process starts now, and is given far longer than it
   needs to do all of its work. *)
begin
  if Stage <> 'end-checked' then Exit;
  GOther := StartOther(GOtherArgs);
  Sleep(900);
  GOtherStillRunning := GOther.Running;
end;

procedure EndWhileOtherDeletes(const Root, Owner: string; const Args: array of string;
  out Saved: Boolean);
var
  i: Integer;
  T0: TDateTime;
begin
  SetLength(GOtherArgs, Length(Args));
  for i := 0 to High(Args) do GOtherArgs[i] := Args[i];
  GOther := nil;
  GSubagentStoreProbe := SpawnInWindow;
  try
    Saved := EndRun(Root, Owner);
  finally
    GSubagentStoreProbe := nil;
  end;
  Check(GOther <> nil, 'the other process was started inside the save');
  T0 := Now;
  WaitGone(GOther, 'the other process');
  { It was started while this process held the lock. Had it inherited the
    open lock file, it would be waiting on itself. }
  Check(MilliSecondsBetween(Now, T0) < 5000,
        'the other process got the lock as soon as the save let go of it');
  FreeAndNil(GOther);
end;

procedure TestDeleteDuringSave;
var
  Saved: Boolean;
begin
  { `pasclaw session delete` }
  MakeRunning('bg-a1', 'chat-l1');
  EndWhileOtherDeletes('bg-a1', 'chat-l1', ['delete-chat', 'chat-l1'], Saved);
  Check(Saved, 'the run''s end was saved: its record was there');
  Check(GOtherStillRunning, 'the delete waited for the save');
  Check(not FileExists(SessionPath('chat-l1')), 'the chat is deleted');
  Check(not HasRecord('bg-a1'), 'and then took the record');
  Check(not HasTranscript('bg-a1'), 'and the transcript just written: nothing is left');
  Check(SubagentRecordFate(SubagentMetaPath('bg-a1')) = sfDeletedWithChat,
        'but the marker that says why');

  { `pasclaw maintain`: the sweep, for a chat whose file went without its
    subagents }
  MakeRunning('bg-a2', 'chat-l2');
  EndWhileOtherDeletes('bg-a2', 'chat-l2', ['sweep', 'chat-l2'], Saved);
  Check(Saved and GOtherStillRunning, 'the sweep waited for the save');
  Check(not HasRecord('bg-a2') and not HasTranscript('bg-a2'), 'and then took all of it');
  Check(SubagentRecordFate(SubagentMetaPath('bg-a2')) = sfDeletedWithChat,
        'with the marker a chat''s delete leaves: its chat is gone');

  { the control: the same, with the lock across processes left out }
  GSubagentStoreCrossLock := False;
  try
    MakeRunning('bg-a3', 'chat-l3');
    EndWhileOtherDeletes('bg-a3', 'chat-l3', ['delete-chat', 'chat-l3'], Saved);
  finally
    GSubagentStoreCrossLock := True;
  end;
  Check(not GOtherStillRunning, 'control: without the lock the delete does not wait');
  Check((not HasRecord('bg-a3')) and HasTranscript('bg-a3'),
        'control: and the run''s end writes a transcript back, with no record');
  DeleteSubagentConv('bg-a3');
  WriteLn('  ok: a delete or a sweep in another process, started inside a run''s end, ' +
          'waits and leaves nothing');
end;

procedure TestSaveDuringDelete;
var
  Other: TProcess;
  Flag: string;
  T0: TDateTime;
  Saved: Boolean;
  Ms: Int64;
begin
  { a conversation with a transcript, and a new run at work }
  MakeRunning('bg-b1', 'chat-m1');
  Check(EndRun('bg-b1', 'chat-m1') and HasTranscript('bg-b1'), 'it has a transcript');
  Flag := JoinPath(SessionsDir, 'flag-b1');
  Other := StartOther(['slow-delete', 'chat-m1', Flag, '1200']);
  try
    WaitFlag(Flag, 'the delete');
    Check(HasRecord('bg-b1') and not FileExists(SessionPath(SubagentSessionId('bg-b1'))),
          'the delete is half done: transcript gone, record still there');
    T0 := Now;
    Saved := EndRun('bg-b1', 'chat-m1');
    Ms := MilliSecondsBetween(Now, T0);
    Check(not Saved, 'a run''s end that met a delete in progress saved nothing');
    Check(Ms >= 500, 'because it waited for the delete: ' + IntToStr(Ms) + ' ms');
    WaitGone(Other, 'the delete');
  finally
    Other.Free;
  end;
  Check(not HasRecord('bg-b1'), 'the record is gone');
  Check(not HasTranscript('bg-b1'), 'and no transcript was left without one');

  { the control }
  MakeRunning('bg-b2', 'chat-m2');
  Check(EndRun('bg-b2', 'chat-m2'), 'it has a transcript');
  Flag := JoinPath(SessionsDir, 'flag-b2');
  Other := StartOther(['slow-delete', 'chat-m2', Flag, '1200']);
  try
    WaitFlag(Flag, 'the delete');
    GSubagentStoreCrossLock := False;
    try
      Saved := EndRun('bg-b2', 'chat-m2');
    finally
      GSubagentStoreCrossLock := True;
    end;
    WaitGone(Other, 'the delete');
  finally
    Other.Free;
  end;
  Check(Saved and (not HasRecord('bg-b2')) and HasTranscript('bg-b2'),
        'control: without the lock a transcript is left with no record');
  DeleteSubagentConv('bg-b2');
  WriteLn('  ok: a run''s end that starts inside another process''s delete waits and writes nothing');
end;

procedure TestKilledHolder;
var
  Other: TProcess;
  Flag: string;
  T0: TDateTime;
  Ms: Int64;
begin
  MakeRunning('bg-c1', 'chat-n1');
  Flag := JoinPath(SessionsDir, 'flag-c1');
  Other := StartOther(['slow-delete', 'chat-n1', Flag, '60000']);
  try
    WaitFlag(Flag, 'the holder');
    Other.Terminate(9);
    Other.WaitOnExit;
  finally
    Other.Free;
  end;
  T0 := Now;
  MakeRunning('bg-c2', 'chat-n2');
  Ms := MilliSecondsBetween(Now, T0);
  Check(Ms < 3000, 'a killed holder does not hold the lock: ' + IntToStr(Ms) + ' ms');
  Check(HasRecord('bg-c2'), 'and the save went through');
  WriteLn('  ok: a process killed while it holds the lock lets go of it');
end;

var
  GSawMarkerFirst: Boolean = False;

procedure MarkerProbe(const Stage: string);
begin
  if Stage = 'delete-begun' then
    GSawMarkerFirst := HasRecord('bg-d1') and FileExists(SubagentGonePath('bg-d1'));
end;

procedure TestMarker;
begin
  MakeRunning('bg-d1', 'chat-o1');
  Check(SubagentRecordFate(SubagentMetaPath('bg-d1')) = sfThere, 'a record that is there');
  Check(SubagentRecordFate('') = sfThere, 'a job that never had one has nothing to lose');
  GSubagentStoreProbe := MarkerProbe;
  try
    Check(DeleteSession('chat-o1'), 'its chat is deleted');
  finally
    GSubagentStoreProbe := nil;
  end;
  Check(GSawMarkerFirst, 'the marker is written before the record goes');
  Check(SubagentRecordFate(SubagentMetaPath('bg-d1')) = sfDeletedWithChat,
        'deleted with its chat, and it says so');
  { the handle used again: a new conversation, not the deleted one }
  MakeRunning('bg-d1', 'chat-o2');
  Check(not FileExists(SubagentGonePath('bg-d1')), 'a new conversation clears the old marker');
  Check(SubagentRecordFate(SubagentMetaPath('bg-d1')) = sfThere, 'and is there');
  { removed otherwise (retention, by hand): no marker }
  Check(DeleteSubagentConv('bg-d1'), 'removed without its chat');
  Check(SubagentRecordFate(SubagentMetaPath('bg-d1')) = sfRemoved, 'gone, and not with its chat');
  Check(FileExists(SessionPath('chat-o2')), 'the chat is untouched');
  WriteLn('  ok: a marker says a conversation went with its chat, is written first, ' +
          'and is not left by anything else');
end;

begin
  if ParamCount > 0 then RunAsOtherProcess;
  if GetEnvironmentVariable('PASCLAW_HOME') = '' then Fail_('PASCLAW_HOME is not set');
  TestMarker;
  TestDeleteDuringSave;
  TestSaveDuringDelete;
  TestKilledHolder;
  WriteLn('subagent_store_lock_tests: OK');
end.
