program bg_wait_state_tests;
(*
  TBgWaitState (PasClaw.Client.Api): what each chat's turn waits on, kept
  right from the event feed and the job list, which race.

  "Send to background" is offered for a chat while the gateway says its
  turn waits on a job. A client hears that on the event feed
  ("background_wait") and reads it from GET /v1/background when the feed
  connects -- an event sent while it was not connected is never seen. The
  two used to overwrite each other: a list taken before an event wiped a
  job that had just started (no control for it, and nothing asks again),
  or brought back one that had just been sent away. And the desktop never
  read the list at all, so an event missed across a reconnection left the
  control missing for good. Pinned here:

    - a list taken before an event does not undo it, either way round,
      by the gateway's numbers ("seq" against the list's "event_seq");
    - a list taken after an event replaces it;
    - with no numbers (an older gateway), what arrived after the list was
      asked for stands, what arrived before does not;
    - a new connection: the list read then fills in what was missed, a
      list asked for before it is dropped, and a restarted gateway's low
      numbers are not taken for old news;
    - two lists under way: the one asked for first cannot land last;
    - what the client did itself (Forget) is not undone by a list that was
      already on its way;
    - the list's JSON: only running jobs a turn waits on count.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes,
  PasClaw.Client.Api;

var
  Failures: Integer = 0;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if not Cond then
  begin
    WriteLn('  FAIL: ', Msg);
    Inc(Failures);
  end;
end;

function Has(S: TBgWaitState; const Session: string): Boolean;
var
  Cmd: Boolean;
begin
  Result := S.WaitingFor(Session, Cmd);
end;

function Job(const Handle, Session, Kind: string): TBgWaitRow;
begin
  Result.Handle := Handle;
  Result.Session := Session;
  Result.Kind := Kind;
  Result.Agent := 'a';
  Result.CanKill := False;
end;

function NoJobs: TBgWaitRows;
begin
  SetLength(Result, 0);
end;

function One(const Handle, Session: string): TBgWaitRows;
begin
  SetLength(Result, 1);
  Result[0] := Job(Handle, Session, 'subagent');
end;

procedure TestNumbers;
var
  S: TBgWaitState;
  Y: TBgWaitSync;
  Cmd: Boolean;
begin
  S := TBgWaitState.Create;
  try
    { the review's case: the job starts while the (older, empty) list is on its way }
    Y := S.BeginSync;                       { list taken at event 10 }
    Check(S.ApplyEvent(11, 'bg-1', 'chat', 'subagent', 'a', False, True), 'the event is taken');
    Check(S.ApplyList(Y, 10, NoJobs), 'the list is applied');
    Check(Has(S, 'chat'), 'a list taken before the event wiped the job it announced');
    { and the other way: sent away while a list that still has it is on its way }
    Y := S.BeginSync;                       { list taken at event 11: has bg-1 }
    S.ApplyEvent(12, 'bg-1', 'chat', 'subagent', 'a', False, False);
    Check(not Has(S, 'chat'), 'the event took it away');
    S.ApplyList(Y, 11, One('bg-1', 'chat'));
    Check(not Has(S, 'chat'), 'a list taken before the event brought back a job that was sent away');
    { a list taken AFTER what is known replaces it }
    S.ApplyEvent(13, 'sh-2', 'chat', 'shell', 'shell', True, True);
    Check(S.WaitingFor('chat', Cmd) and Cmd, 'a command waited on');
    Y := S.BeginSync;
    S.ApplyList(Y, 14, NoJobs);             { the gateway has since seen it end: event 14 was missed }
    Check(not Has(S, 'chat'), 'a list newer than the event did not replace it');
    Y := S.BeginSync;
    S.ApplyList(Y, 15, One('bg-1', 'chat'));
    Check(Has(S, 'chat'), 'a newer list could not bring a job back after an old "not waiting"');
    { told twice, or out of order }
    S.ApplyEvent(20, 'bg-9', 'other', 'subagent', 'a', False, True);
    S.ApplyEvent(21, 'bg-9', 'other', 'subagent', 'a', False, False);
    Check(not S.ApplyEvent(20, 'bg-9', 'other', 'subagent', 'a', False, True), 'an older event is ignored');
    Check(not Has(S, 'other'), 'and does not bring the job back');
    Check(Length(S.RowsOf('chat')) = 1, 'rows of a chat');
  finally
    S.Free;
  end;
  WriteLn('  ok: by the gateway''s numbers: a list taken before an event does not undo it, one taken after replaces it');
end;

procedure TestNoNumbers;
var
  S: TBgWaitState;
  Y: TBgWaitSync;
begin
  S := TBgWaitState.Create;
  try
    Y := S.BeginSync;
    S.ApplyEvent(0, 'bg-1', 'chat', 'subagent', 'a', False, True);    { arrived while the list was on its way }
    S.ApplyList(Y, 0, NoJobs);
    Check(Has(S, 'chat'), 'no numbers: what arrived after the list was asked for must stand');
    Y := S.BeginSync;                                                  { asked for after it }
    S.ApplyList(Y, 0, NoJobs);
    Check(not Has(S, 'chat'), 'no numbers: a list asked for after the event replaces it');
    { an event with a number, a list without (an older gateway behind a newer feed): by arrival }
    S.ApplyEvent(5, 'bg-2', 'chat', 'subagent', 'a', False, True);
    Y := S.BeginSync;
    S.ApplyList(Y, 0, NoJobs);
    Check(not Has(S, 'chat'), 'a list with no number, asked for after the event, replaces it');
  finally
    S.Free;
  end;
  WriteLn('  ok: without numbers: what arrived after the list was asked for stands, what arrived before does not');
end;

procedure TestConnections;
var
  S: TBgWaitState;
  Old, Y, A, B: TBgWaitSync;
begin
  S := TBgWaitState.Create;
  try
    { the desktop's case: "waiting" was sent while it was not connected }
    S.Reset;
    Y := S.BeginSync;
    Check(S.ApplyList(Y, 40, One('bg-1', 'chat')), 'the list read on connecting');
    Check(Has(S, 'chat'), 'a job announced while this client was away is not known after it reconnected');
    { the gateway restarted: its numbers start over }
    S.ApplyEvent(50, 'bg-7', 'chat2', 'subagent', 'a', False, False);   { the old gateway's numbers ran high }
    Old := S.BeginSync;                       { asked of the old gateway, still on its way }
    S.Reset;
    Check(S.ApplyEvent(1, 'bg-7', 'chat2', 'subagent', 'a', False, True), 'a restarted gateway''s first event');
    Check(Has(S, 'chat2'), 'an event numbered 1 after a reconnection was taken for old news');
    Check(not S.ApplyList(Old, 40, One('bg-1', 'chat')), 'a list asked for before the reconnection is dropped');
    Y := S.BeginSync;
    S.ApplyList(Y, 1, One('bg-7', 'chat2'));
    Check(Has(S, 'chat2') and not Has(S, 'chat'), 'the new connection''s list is what stands');
    { two lists under way: the first asked for must not land last }
    A := S.BeginSync;
    B := S.BeginSync;
    Check(S.ApplyList(B, 2, NoJobs), 'the later list');
    Check(not S.ApplyList(A, 1, One('bg-7', 'chat2')), 'the earlier list, arriving late, is dropped');
    Check(not Has(S, 'chat2'), 'and brought nothing back');
    { what this client did itself }
    S.ApplyEvent(3, 'bg-8', 'chat3', 'subagent', 'a', False, True);
    A := S.BeginSync;                         { has bg-8, on its way }
    S.Forget('chat3');                        { this client sent it away }
    Check(not Has(S, 'chat3'), 'forgotten');
    S.ApplyList(A, 3, One('bg-8', 'chat3'));
    Check(not Has(S, 'chat3'), 'a list already on its way undid what this client had just done');
    B := S.BeginSync;
    S.ApplyList(B, 3, One('bg-8', 'chat3'));
    Check(Has(S, 'chat3'), 'a list asked for afterwards is believed');
    Check(S.Count = 1, 'count');
  finally
    S.Free;
  end;
  WriteLn('  ok: a new connection fills in what was missed and starts the numbers over; lists cannot land out of order; Forget holds against a list on its way');
end;

procedure TestJSON;
var
  S: TBgWaitState;
  Y: TBgWaitSync;
  Cmd: Boolean;
  R: TBgWaitRows;
begin
  S := TBgWaitState.Create;
  try
    S.ApplyEvent(8, 'bg-new', 'chatN', 'subagent', 'n', False, True);
    Y := S.BeginSync;
    Check(S.ApplyListJSON(Y,
      '{"jobs":[' +
      '{"handle":"sh-1","kind":"shell","agent":"execute_code","state":"running","session":"chatA","foreground":true,"can_kill":true},' +
      '{"handle":"bg-2","kind":"subagent","agent":"scout","state":"running","session":"chatB","foreground":false},' +
      '{"handle":"bg-3","kind":"subagent","agent":"scout","state":"done","session":"chatC","foreground":true},' +
      '{"handle":"bg-4","kind":"subagent","agent":"scout","state":"running","session":"chatD","foreground":true}' +
      '],"running":3,"event_seq":7}'), 'the body of GET /v1/background');
    Check(S.WaitingFor('chatA', Cmd) and Cmd, 'a running command its turn waits on');
    R := S.RowsOf('chatA');
    Check((Length(R) = 1) and R[0].CanKill and (R[0].Agent = 'execute_code') and (R[0].Handle = 'sh-1'), 'its row');
    Check(not Has(S, 'chatB'), 'a job already in the background is not waited on');
    Check(not Has(S, 'chatC'), 'nor one that is done');
    Check(S.WaitingFor('chatD', Cmd) and not Cmd, 'a subagent');
    Check(Has(S, 'chatN'), 'event_seq is read: event 8 is newer than a list stamped 7');
    Y := S.BeginSync;
    Check(not S.ApplyListJSON(Y, 'not json'), 'not a list');
    Check(not S.ApplyListJSON(Y, '{"error":"no"}'), 'no jobs array');
    Check(Has(S, 'chatA'), 'and nothing was touched');
  finally
    S.Free;
  end;
  WriteLn('  ok: the job list''s JSON: running jobs a turn waits on, and its event number');
end;

begin
  WriteLn('bg_wait_state_tests');
  TestNumbers;
  TestNoNumbers;
  TestConnections;
  TestJSON;
  if Failures > 0 then
  begin
    WriteLn('bg_wait_state_tests: ', Failures, ' FAILED');
    Halt(1);
  end;
  WriteLn('bg_wait_state_tests: OK');
end.
