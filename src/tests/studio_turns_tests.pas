program studio_turns_tests;
(*
  Studio's turns, one per chat (studio/PasclawTurns.pas), without FMX:

    - the bug this replaces: one turn for the whole app, its reply written
      into whichever chat is on screen -- shown with the old code's own
      steps (UpdateLastAssistantTurn is SetLastAssistantIn on the view);
    - two turns in two chats, finishing in either order, each reply in its
      own chat, the view only ever the open chat's;
    - switching chats mid-turn: the reply streams into the turn's own copy,
      and opening the chat again shows that copy, then streams on screen;
    - steering while another chat runs: it goes to the open chat's turn
      only, and a chat with none starts its own;
    - a turn finishing after its chat was deleted: stopped, nothing shown;
    - a new chat's id, taken by the view only while it is on screen;
    - a queued message going out in a chat not on screen; Esc Esc.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}

uses
  SysUtils, Generics.Collections, PasclawTurns;

var
  Failures: Integer = 0;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if Cond then
    WriteLn('  ok   ', Msg)
  else
  begin
    WriteLn('  FAIL ', Msg);
    Inc(Failures);
  end;
end;

procedure CheckEq(const Got, Want, Msg: string);
begin
  if Got = Want then
    WriteLn('  ok   ', Msg)
  else
  begin
    WriteLn('  FAIL ', Msg, ': got "', Got, '", want "', Want, '"');
    Inc(Failures);
  end;
end;

function LastText(View: TChatTurnList): string;
begin
  if View.Count = 0 then
    Exit('');
  Result := View[View.Count - 1].Role + ':' + View[View.Count - 1].Text;
end;

function LastOf(const Turns: TArray<TChatTurn>): string;
begin
  if Length(Turns) = 0 then
    Exit('');
  Result := Turns[High(Turns)].Role + ':' + Turns[High(Turns)].Text;
end;

{ a chat as LoadSession puts it on screen }
procedure Show(View: TChatTurnList; const Turns: array of TChatTurn);
var
  I: Integer;
begin
  View.Clear;
  for I := 0 to High(Turns) do
    View.Add(Turns[I]);
end;

{ what SendClick adds to the open chat before the turn goes }
procedure Asked(View: TChatTurnList; const Prompt: string);
begin
  View.Add(ChatTurn('user', Prompt));
  View.Add(ChatTurn('assistant', ''));
end;

procedure TestOldBug;
var
  View: TChatTurnList;
  ActiveSessionId, TurnSession: string;
begin
  WriteLn('the old single turn: reply lands in the open chat');
  View := TChatTurnList.Create;
  try
    { chat A open, a turn sent in it }
    Show(View, [ChatTurn('user', 'a1'), ChatTurn('assistant', 'A one')]);
    ActiveSessionId := 'A';
    Asked(View, 'a2');
    TurnSession := ActiveSessionId;
    { chat B opened mid-turn: LoadSession replaced the view }
    ActiveSessionId := 'B';
    Show(View, [ChatTurn('user', 'b1'), ChatTurn('assistant', 'B one')]);
    { the stream's next chunk: QueueAssistantUpdate -> UpdateLastAssistantTurn }
    SetLastAssistantIn(View, 'A two, streaming');
    CheckEq(LastText(View), 'assistant:A two, streaming',
      'old path: B''s last reply on screen overwritten by A''s stream');
    { the turn's end: FActiveSessionId := SessionId; UpdateLastAssistantTurn }
    ActiveSessionId := TurnSession;
    SetLastAssistantIn(View, 'A two');
    CheckEq(ActiveSessionId, 'A', 'old path: the open chat now named A');
    CheckEq(View[0].Text, 'b1', 'old path: ...while it shows B''s turns, ' +
      'which the next Send would save under A');
  finally
    View.Free;
  end;
end;

procedure TestTwoChats(AFirst: Boolean);
var
  View: TChatTurnList;
  Runs: TChatRuns;
  RA, RB: TChatRun;
  E: TRunEnd;
  Saved: TArray<TChatTurn>;
begin
  if AFirst then
    WriteLn('two chats, A finishes first')
  else
    WriteLn('two chats, B finishes first');
  View := TChatTurnList.Create;
  Runs := TChatRuns.Create(View);
  try
    Show(View, [ChatTurn('user', 'a1'), ChatTurn('assistant', 'A one')]);
    Asked(View, 'a2');
    RA := Runs.Start('A');
    Check(RA <> nil, 'A starts');
    Check(Runs.Start('A') = nil, 'a second turn in A is refused');
    Check(Runs.SetText(RA, 'A t') = 3, 'A streams into the view');
    { open B: A goes on off screen }
    Runs.Leave;
    Check(Runs.Shown = nil, 'B open: no turn on screen');
    Check(Runs.Start('A') = nil, 'A off screen: still one turn in A');
    Check(Runs.Enter('B') = nil, 'B has no turn');
    Show(View, [ChatTurn('user', 'b1'), ChatTurn('assistant', 'B one')]);
    Asked(View, 'b2');
    RB := Runs.Start('B');
    Check(RB <> nil, 'B starts while A runs');
    Check(Runs.Running('A') and Runs.Running('B'), 'both chats running');
    CheckEq(IntToStr(Runs.Count), '2', 'two turns');
    Check(Runs.SetText(RA, 'A tw') = -1, 'A''s chunk: not on screen');
    Check(Runs.SetText(RB, 'B tw') = 3, 'B''s chunk: on screen');
    CheckEq(LastText(View), 'assistant:B tw', 'the view is B''s');
    CheckEq(LastOf(RA.Turns), 'assistant:A tw', 'A''s copy has A''s text');
    if AFirst then
    begin
      E := Runs.Finish(RA, 'A two', '');
      Check(not E.Shown, 'A ends off screen');
      CheckEq(IntToStr(E.Row), '-1', 'no row of the view changed');
      CheckEq(LastText(View), 'assistant:B tw', 'B on screen untouched');
      Check(not Runs.Running('A') and Runs.Running('B'), 'only B running');
      Saved := RA.Turns;
      CheckEq(LastOf(Saved), 'assistant:A two', 'A''s reply in A''s copy');
      CheckEq(Saved[0].Text, 'a1', 'A''s copy is A''s chat');
      Runs.Release(RA);
      E := Runs.Finish(RB, 'B two', '{"t":1}');
      Check(E.Shown, 'B ends on screen');
      CheckEq(IntToStr(E.Row), '3', 'B''s reply row drawn again');
      CheckEq(LastText(View), 'assistant:B two', 'B''s reply in B');
      CheckEq(View[3].ToolDetails, '{"t":1}', 'B''s tool events kept');
      Check(Runs.Shown = nil, 'B idle now: Send, not Stop');
      Runs.Release(RB);
    end
    else
    begin
      E := Runs.Finish(RB, 'B two', '');
      Check(E.Shown, 'B ends on screen');
      CheckEq(LastText(View), 'assistant:B two', 'B''s reply in B');
      Check(Runs.Running('A') and not Runs.Running('B'), 'only A running');
      Runs.Release(RB);
      { back to A while it still runs: its own copy, then live }
      Check(Runs.Enter('A') = RA, 'A opened again: its turn shown');
      CheckEq(View[0].Text, 'a1', 'the view is A''s');
      CheckEq(LastText(View), 'assistant:A tw', 'with the text so far');
      Check(Runs.SetText(RA, 'A two-') = 3, 'A streams on screen again');
      E := Runs.Finish(RA, 'A two', '');
      Check(E.Shown, 'A ends on screen');
      CheckEq(LastText(View), 'assistant:A two', 'A''s reply in A');
      CheckEq(IntToStr(View.Count), '4', 'nothing of B in A');
      Runs.Release(RA);
    end;
    CheckEq(IntToStr(Runs.Count), '0', 'no turns left');
  finally
    Runs.Free;
    View.Free;
  end;
end;

procedure TestSwitchMidTurn;
var
  View: TChatTurnList;
  Runs: TChatRuns;
  R: TChatRun;
begin
  WriteLn('switching mid-turn');
  View := TChatTurnList.Create;
  Runs := TChatRuns.Create(View);
  try
    Show(View, [ChatTurn('user', 'a1'), ChatTurn('assistant', 'A one')]);
    Asked(View, 'a2');
    R := Runs.Start('A');
    Runs.SetText(R, 'part');
    Runs.SetTools(R, '{"x":1}');
    Runs.Leave;
    Show(View, [ChatTurn('user', 'b1'), ChatTurn('assistant', 'B one')]);
    Runs.SetText(R, 'part two');
    Check(Runs.SetTools(R, '{"x":2}') = -1, 'tools off screen');
    CheckEq(LastText(View), 'assistant:B one', 'B''s reply untouched');
    CheckEq(View[1].ToolDetails, '', 'B''s tools untouched');
    CheckEq(R.Turns[3].ToolDetails, '{"x":2}', 'A''s copy has the tools');
    { reopening the open chat itself keeps the view (it is newer) }
    Check(Runs.Enter('A') = R, 'A opened');
    Runs.SetText(R, 'part three');
    Check(Runs.Enter('A') = R, 'A opened again while open');
    CheckEq(LastText(View), 'assistant:part three',
      'the view not put back to an older copy');
    { a new chat is opened: Leave, and nothing runs there }
    Runs.Leave;
    View.Clear;
    Check(Runs.SteerTarget = '', 'the new chat steers nothing');
    Check(Runs.Start('') <> nil, 'the new chat can send');
  finally
    Runs.Free;
    View.Free;
  end;
end;

procedure TestSteer;
var
  View: TChatTurnList;
  Runs: TChatRuns;
  RA, RB: TChatRun;
begin
  WriteLn('steering while another chat runs');
  View := TChatTurnList.Create;
  Runs := TChatRuns.Create(View);
  try
    Asked(View, 'a1');
    RA := Runs.Start('A');
    CheckEq(Runs.SteerTarget, 'A', 'A open and running: steers A');
    Runs.Leave;
    Show(View, [ChatTurn('user', 'b1')]);
    Runs.Enter('B');
    CheckEq(Runs.SteerTarget, '', 'B open, idle: no steering (A is not B)');
    Asked(View, 'b2');
    RB := Runs.Start('B');
    CheckEq(Runs.SteerTarget, 'B', 'B running: steers B, never A');
    RB.Abort := True;
    CheckEq(Runs.SteerTarget, '', 'a turn being stopped takes no steering');
    Check(not RA.Abort, 'B''s Stop leaves A running');
    { Esc Esc on this computer, for A's conversation }
    Check(Runs.StopBySession('A'), 'Esc Esc stops A off screen');
    Check(RA.Abort, 'A stopping');
    Check(not Runs.StopBySession('A'), 'once');
    Check(not Runs.StopBySession('C'), 'no turn in C');
  finally
    Runs.Free;
    View.Free;
  end;
end;

procedure TestDeleted;
var
  View: TChatTurnList;
  Runs: TChatRuns;
  R: TChatRun;
  E: TRunEnd;
begin
  WriteLn('a turn finishing after its chat was deleted');
  View := TChatTurnList.Create;
  Runs := TChatRuns.Create(View);
  try
    Show(View, [ChatTurn('user', 'a1'), ChatTurn('assistant', 'A one')]);
    Asked(View, 'a2');
    R := Runs.Start('A');
    Check(Runs.Deleted('A') = R, 'deleting A finds its turn');
    Check(R.Abort and R.Discard, 'stopped, not to be saved');
    Check(Runs.Deleted('Z') = nil, 'a chat with no turn: nothing');
    { the delete went through: the view moves to a new chat }
    Runs.Leave;
    Show(View, [ChatTurn('user', 'c1')]);
    Check(Runs.SetText(R, 'late') = -1, 'a late chunk goes nowhere');
    E := Runs.Finish(R, 'late reply', '{"y":1}');
    Check(E.Discarded and not E.Shown, 'ends discarded, off screen');
    CheckEq(IntToStr(E.Row), '-1', 'no row drawn');
    CheckEq(LastText(View), 'user:c1', 'the open chat untouched');
    Check(not Runs.Running('A'), 'A not listed as running');
    Runs.Release(R);
    { deleted while still on screen (the delete not yet answered) }
    Show(View, [ChatTurn('user', 'd1')]);
    Asked(View, 'd2');
    R := Runs.Start('D');
    Runs.Deleted('D');
    E := Runs.Finish(R, 'gone', '');
    Check(E.Shown and E.Discarded, 'on screen, discarded');
    CheckEq(LastText(View), 'assistant:', 'its reply not written');
    Check(Runs.Shown = nil, 'D idle');
    Runs.Release(R);
  finally
    Runs.Free;
    View.Free;
  end;
end;

procedure TestAdoptAndResume;
var
  View: TChatTurnList;
  Runs: TChatRuns;
  R, R2: TChatRun;
  Send: TArray<TChatTurn>;
  E: TRunEnd;
begin
  WriteLn('a new chat''s id; a queued message off screen');
  View := TChatTurnList.Create;
  Runs := TChatRuns.Create(View);
  try
    Asked(View, 'n1');
    R := Runs.Start('');
    Check(not Runs.Running(''), 'no id: not listed');
    Check(Runs.Adopt(R, 'N'), 'id while on screen: the view takes it');
    Check(Runs.Running('N'), 'listed as running');
    Runs.Leave;
    R2 := Runs.Start('');
    Runs.Leave;
    Check(not Runs.Adopt(R2, 'M'), 'id off screen: the view keeps its own');
    Check(Runs.Running('M'), 'M listed as running');
    Check(not Runs.Adopt(nil, 'Q'), 'no run');
    { N ends off screen with a message queued: it goes on in N }
    R.Queue.Enqueue('n2');
    E := Runs.Finish(R, 'N one', '');
    Check(not E.Shown, 'N ends off screen');
    Send := Runs.Resume(R, R.Queue.Dequeue);
    CheckEq(IntToStr(Length(Send)), '3', 'n1, its reply, n2 sent');
    CheckEq(Send[1].Text, 'N one', 'with the reply just finished');
    CheckEq(LastOf(R.Turns), 'assistant:', 'the next reply''s turn');
    Check(Runs.Running('N') and not R.Done, 'N running again');
    Check(Runs.Enter('N') = R, 'opened: its turn on screen');
    CheckEq(IntToStr(View.Count), '4', 'four turns shown');
    Check(Runs.Resume(R, 'x') = nil, 'not while on screen');
    Runs.Release(R);
    Runs.Release(R2);
    Runs.AbortAll;
  finally
    Runs.Free;
    View.Free;
  end;
end;

procedure TestLiveAside;
(* A Gemini Live turn begun in chat A ends after A was left: where its
   rows go, and that a turn running in A carries them. *)
var
  View: TChatTurnList;
  Runs: TChatRuns;
  R: TChatRun;
  T: TArray<TChatTurn>;
  Rows: array of TChatTurn;
  E: TRunEnd;
begin
  WriteLn('a Live turn ending in a chat that is not open');
  Check(LiveEndPlace('A', True, True) = liveEndOpen, 'the same view: on screen');
  Check(LiveEndPlace('', False, False) = liveEndNew, 'a new chat never saved: made');
  Check(LiveEndPlace('A', False, True) = liveEndRun, 'a turn runs in A: into that run');
  Check(LiveEndPlace('A', False, False) = liveEndRefetch,
    'A idle and not open: its saved turns read again, not the old snapshot');
  SetLength(Rows, 2);
  Rows[0] := ChatTurn('user', 'said');
  Rows[1] := ChatTurn('assistant', 'answered');
  { the helpers }
  T := nil;
  CheckEq(IntToStr(InsertAside(T, Rows)), '0', 'no turns: the rows alone');
  SetLength(T, 0);
  T := [ChatTurn('user', 'a1'), ChatTurn('assistant', 'A one'),
    ChatTurn('user', 'a2'), ChatTurn('assistant', '')];
  CheckEq(IntToStr(InsertAside(T, Rows)), '2', 'before the turn in flight');
  CheckEq(T[2].Text + '|' + T[3].Text + '|' + T[4].Text + '|' + T[5].Role,
    'said|answered|a2|assistant', 'the turn''s question and reply stay last');
  T := AppendRows([ChatTurn('user', 'x'), ChatTurn('assistant', 'X')], Rows);
  CheckEq(IntToStr(Length(T)) + ' ' + LastOf(T), '4 assistant:answered',
    'refetched turns, then the rows');
  View := TChatTurnList.Create;
  Runs := TChatRuns.Create(View);
  try
    { A's turn runs off screen }
    Show(View, [ChatTurn('user', 'a1'), ChatTurn('assistant', 'A one')]);
    Asked(View, 'a2');
    R := Runs.Start('A');
    Runs.Leave;
    Show(View, [ChatTurn('user', 'b1'), ChatTurn('assistant', 'B one')]);
    CheckEq(IntToStr(Runs.AddAside(R, Rows)), '-1', 'off screen: no row of the view');
    Check(R.AsideSave, 'the chat is to be saved again when its turn ends');
    CheckEq(IntToStr(Length(R.AsideRows)) + ' ' + LastOf(R.AsideRows), '2 assistant:answered',
      'and the rows kept by themselves, for a turn that fails');
    CheckEq(IntToStr(View.Count), '2', 'B on screen untouched');
    Runs.SetText(R, 'A two');
    E := Runs.Finish(R, 'A two', '');
    Check(not E.Shown, 'A''s turn ended off screen');
    CheckEq(IntToStr(Length(R.Turns)), '6', 'A''s copy: its turns, the Live rows, the turn');
    CheckEq(R.Turns[2].Text + '|' + R.Turns[3].Text + '|' + R.Turns[4].Text +
      '|' + R.Turns[5].Text, 'said|answered|a2|A two',
      'the Live rows kept, and the reply still goes to the turn''s own row');
    Runs.Release(R);
    { A on screen again with a turn running: the rows go into the view }
    Show(View, [ChatTurn('user', 'a1'), ChatTurn('assistant', 'A one')]);
    Asked(View, 'a3');
    R := Runs.Start('A');
    CheckEq(IntToStr(Runs.AddAside(R, Rows)), '2', 'on screen: the view''s row 2');
    Runs.SetText(R, 'A three');
    CheckEq(View[2].Text + '|' + View[4].Text + '|' + LastText(View),
      'said|a3|assistant:A three', 'the view: rows, then the turn streaming');
    R.Discard := True;
    CheckEq(IntToStr(Runs.AddAside(R, Rows)), '-1', 'a deleted chat takes none');
  finally
    Runs.Free;
    View.Free;
  end;
end;

procedure TestHelpers;
var
  T: TArray<TChatTurn>;
begin
  WriteLn('the last reply helpers');
  T := nil;
  CheckEq(IntToStr(SetLastAssistant(T, 'x')), '0', 'none: one added');
  SetLength(T, 2);
  T[1] := ChatTurn('user', 'u');
  CheckEq(IntToStr(SetLastAssistant(T, 'y')), '0', 'the last reply, before a question');
  CheckEq(IntToStr(SetLastAssistantTools(T, '  ')), '-1', 'no tools: nothing');
  CheckEq(IntToStr(SetLastAssistantTools(T, '{}')), '0', 'tools to the reply');
end;

procedure TestLiveSaves;
(* Codex P2 on #813: the Live saves waited on one flag for the whole form,
   tied to the chat that set it, so chat B's save asked for while chat A's
   was on its way was dropped when A's ended. Now per chat. *)
var
  Q: TLiveSaves;
  Body: string;
begin
  WriteLn('Live saves, one at a time per chat');
  Q := TLiveSaves.Create;
  try
    Check(Q.Start('A', 'a1'), 'A''s save goes');
    Check(Q.Start('B', 'b1'), 'B''s save goes while A''s is on its way');
    Check(not Q.Start('A', 'a2'), 'A''s next save waits for A''s');
    Check(not Q.Start('A', 'a3'), 'and a newer one replaces it');
    Check(not Q.Start('B', 'b2'), 'B''s next save waits for B''s');
    Check(Q.Finish('A', 'A', Body) and (Body = 'a3'), 'A''s ends: its newest waiting save goes');
    Check(Q.Busy('A'), 'A is busy with it');
    Check(Q.Finish('B', '', Body) and (Body = 'b2'), 'B''s ends: B''s waiting save goes, not lost');
    Check(not Q.Finish('A', 'A', Body) and not Q.Busy('A'), 'A''s last ends: A idle');
    Check(not Q.Finish('B', 'B', Body) and not Q.Busy('B'), 'B''s last ends: B idle');
    { a new chat, made by its first save: the next one goes under its id }
    CheckEq(LiveSaveKey('', 7), '#new:7', 'a chat not saved yet is keyed by its generation');
    CheckEq(LiveSaveKey('s1', 7), 's1', 'a saved chat by its id');
    Check(Q.Start('#new:7', 'n1'), 'the new chat''s first save goes');
    Check(not Q.Start('#new:7', 'n2'), 'its next waits, so it is not made twice');
    Check(Q.Finish('#new:7', 's9', Body) and (Body = 'n2'), 'made: the waiting save goes');
    Check(Q.Busy('s9') and not Q.Busy('#new:7'), 'under the id it was given');
    Check(not Q.Start('s9', 'n3'), 'and a save of it under that id waits for it');
    Check(Q.Finish('s9', 's9', Body) and (Body = 'n3'), 'then goes');
  finally
    Q.Free;
  end;
end;

begin
  TestOldBug;
  TestTwoChats(True);
  TestTwoChats(False);
  TestSwitchMidTurn;
  TestSteer;
  TestDeleted;
  TestAdoptAndResume;
  TestHelpers;
  TestLiveAside;
  TestLiveSaves;
  if Failures > 0 then
  begin
    WriteLn(Failures, ' failure(s)');
    Halt(1);
  end;
  WriteLn('studio turns: all passed');
end.
