program client_screen_tests;
(*
  Pins PasClaw.Client.Screen: the desktop's half of the screen tools that
  needs no FireMonkey -- reading a screen_request, writing the control
  list as the text the model reads, and finding the control a click or
  typing names; the numbered list and when a number is stale; whether a
  click changed anything; and when the person has taken over.
*)
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, Classes, PasClaw.JSON, PasClaw.Client.Screen;

var
  Failures: Integer = 0;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Inc(Failures);
end;

procedure Expect(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

procedure ExpectStr(const Got, Want, Msg: string);
begin
  if Got <> Want then
    Fail_(Msg + ' -- got "' + Got + '", want "' + Want + '"');
end;

function Win(const Title: string; Active: Boolean = False): TScreenNode;
begin
  Result := Default(TScreenNode);
  Result.IsWindow := True;
  Result.Role := 'window';
  Result.Name := Title;
  Result.Active := Active;
  Result.X := 10; Result.Y := 20; Result.W := 300; Result.H := 200;
end;

function Ctl(const Window, Role, Name: string): TScreenNode;
begin
  Result := Default(TScreenNode);
  Result.Window := Window;
  Result.Role := Role;
  Result.Name := Name;
  Result.X := 1; Result.Y := 2; Result.W := 3; Result.H := 4;
end;

procedure Add(var Nodes: TScreenNodes; const N: TScreenNode);
begin
  SetLength(Nodes, Length(Nodes) + 1);
  Nodes[High(Nodes)] := N;
end;

function Sample: TScreenNodes;
var
  N: TScreenNode;
begin
  Result := nil;
  Add(Result, Win('bench -- Chat', True));
  Add(Result, Ctl('bench -- Chat', 'button', 'Attach'));
  N := Ctl('bench -- Chat', 'memo', 'Message');
  N.HasValue := True;
  N.Value := 'line one'#10'say "hi"';
  N.Focused := True;
  Add(Result, N);
  Add(Result, Ctl('bench -- Chat', 'button', 'Send'));
  Add(Result, Win('Projects'));
  N := Ctl('Projects', 'item', 'alpha (8)');
  N.Selected := True;
  Add(Result, N);
  N := Ctl('Projects', 'button', 'Send report');
  N.Disabled := True;
  Add(Result, N);
  N := Ctl('Projects', 'checkbox', 'Show archived');
  N.HasChecked := True;
  Add(Result, N);
  Add(Result, Win('Open App'));
  Add(Result, Ctl('Open App', 'button', 'Yes'));
  Add(Result, Ctl('Open App', 'button', 'No'));
  Add(Result, Ctl('Open App', 'titlebutton', 'Close'));
end;

function Req(const Name, Role, Window: string; Index: Integer = 0): TScreenRequest;
begin
  Result := Default(TScreenRequest);
  Result.Name := Name;
  Result.Role := Role;
  Result.Window := Window;
  Result.Index := Index;
end;

procedure TestParse;
var
  R: TScreenRequest;
begin
  Expect(ParseScreenRequest('{"type":"screen_request","id":"scr-3","client":"d2",' +
    '"do":"Type","args":{"name":"Message","role":"Memo","window":"Chat",' +
    '"text":"","index":2,"double":true,"submit":true,"for":"Type",' +
    '"expect":"memo \"Message\" in \"Chat\""}}', R), 'a screen_request parses');
  ExpectStr(R.For_, 'type', 'for, lower-cased');
  ExpectStr(R.Expect, 'memo "Message" in "Chat"', 'expect, as given');
  ExpectStr(R.Id, 'scr-3', 'id');
  ExpectStr(R.Client, 'd2', 'client');
  ExpectStr(R.Verb, 'type', 'verb, lower-cased');
  ExpectStr(R.Name, 'Message', 'name');
  ExpectStr(R.Role, 'memo', 'role, lower-cased');
  ExpectStr(R.Window, 'Chat', 'window');
  Expect(R.HasText and (R.Text = ''), 'an empty "text" is still text (clears the box)');
  Expect(R.Index = 2, 'index');
  Expect(R.Double and R.Submit, 'double and submit');
  Expect(ParseScreenRequest('{"type":"screen_request","id":"scr-4","do":"tree"}', R),
         'no args is fine');
  Expect(not R.HasText and (R.Name = ''), 'no args, nothing set');
  Expect(not ParseScreenRequest('{"type":"desktop-command","id":"x"}', R),
         'another event type is not a request');
  Expect(not ParseScreenRequest('not json', R), 'junk is not a request');
end;

procedure TestTree;
var
  T: string;
begin
  T := ScreenTreeText(Sample);
  Expect(Pos('window "bench -- Chat" at 10,20 300x200 active', T) = 1,
         'the first line is the active window: ' + T);
  Expect(Pos(#10'  button "Attach" at 1,2 3x4'#10, T) > 0, 'a control is indented under its window');
  Expect(Pos('memo "Message" at 1,2 3x4 value="line one\nsay \"hi\"" focused', T) > 0,
         'a value keeps its line break as \n and its quotes escaped: ' + T);
  Expect(Pos('item "alpha (8)" at 1,2 3x4 selected', T) > 0, 'selected');
  Expect(Pos('button "Send report" at 1,2 3x4 disabled', T) > 0, 'disabled');
  Expect(Pos('checkbox "Show archived" at 1,2 3x4 unchecked', T) > 0, 'unchecked');

  T := ScreenTreeText(Sample, 'projects');
  Expect(Pos('window "bench -- Chat"', T) > 0, 'a filtered-out window keeps its line');
  Expect(Pos('"Attach"', T) = 0, 'but not its controls');
  Expect(Pos('item "alpha (8)"', T) > 0, 'the window the filter names lists its controls');
  Expect(Pos('"Yes"', T) = 0, 'and no other window does');

  T := ScreenTreeText(Sample, '', 3);
  Expect(Pos('... 9 more lines not shown', T) > 0, 'the cap says how much it left out: ' + T);
  ExpectStr(ScreenTreeText(nil), 'Nothing is on the screen.', 'an empty screen');
end;

procedure TestFind;
var
  Nodes: TScreenNodes;
  F: Integer;
  Err: string;
begin
  Nodes := Sample;
  Expect(ScreenFind(Nodes, Req('send', '', ''), F, Err) and (Nodes[F].Name = 'Send'),
         'an exact name (ignoring case) wins over one that contains it: ' + Err);
  Expect(ScreenFind(Nodes, Req('archived', '', ''), F, Err) and (Nodes[F].Name = 'Show archived'),
         'a part of a name finds it when nothing is named that exactly');
  Expect(ScreenFind(Nodes, Req('Projects', 'window', ''), F, Err) and Nodes[F].IsWindow,
         'a window is found by its title');
  Expect(not ScreenFind(Nodes, Req('Nope', '', ''), F, Err) and
         (Pos('Nothing on the screen is named "Nope"', Err) > 0) and (Pos('ui_tree', Err) > 0),
         'no match says so and points at ui_tree: ' + Err);
  { In "Open App": the window itself, "No" and "Close" contain an o; "Yes"
    does not. }
  Expect(not ScreenFind(Nodes, Req('o', '', 'open'), F, Err) and
         (Pos('3 controls match "o" in a window titled "open":', Err) = 1) and
         (Pos('1. window "Open App"', Err) > 0) and
         (Pos('2. button "No" in "Open App"', Err) > 0) and (Pos('index', Err) > 0),
         'several matches are listed, numbered, with how to pick: ' + Err);
  Expect(ScreenFind(Nodes, Req('o', '', 'open', 2), F, Err) and (Nodes[F].Name = 'No'),
         'index 2 picks the second');
  Expect(not ScreenFind(Nodes, Req('o', '', 'open', 4), F, Err) and
         (Pos('index 4, but only 3', Err) > 0), 'an index past the matches says so');
  Expect(ScreenFind(Nodes, Req('o', 'button', 'open'), F, Err) and (Nodes[F].Name = 'No'),
         'role button leaves one: "No" (the title button is another role): ' + Err);
  Expect(ScreenFind(Nodes, Req('close', 'titlebutton', 'Open App'), F, Err) and
         (Nodes[F].Role = 'titlebutton'), 'role narrows');
end;

procedure TestFindWindowNarrowing;
var
  Nodes: TScreenNodes;
  F: Integer;
  Err: string;
begin
  Nodes := Sample;
  Expect(ScreenFind(Nodes, Req('Send', '', 'Projects'), F, Err) and
         (Nodes[F].Name = 'Send report'),
         'in Projects, the only control containing "Send" is "Send report": ' + Err);
  Expect(ScreenFind(Nodes, Req('Send', '', 'chat'), F, Err) and (Nodes[F].Name = 'Send') and
         (Nodes[F].Window = 'bench -- Chat'), 'in the chat, the Send button');
end;

procedure TestCheckTarget;
var
  Nodes: TScreenNodes;
  R: TScreenRequest;
  F: Integer;
  Err: string;
begin
  Nodes := Sample;
  R := Req('send', '', 'chat');
  R.Verb := 'click';
  Expect(ScreenFind(Nodes, R, F, Err) and ScreenCheckTarget(Nodes, R, F, Err),
         'a click on an enabled button passes: ' + Err);
  R.Expect := 'button "Send" in "bench -- Chat"';
  Expect(ScreenCheckTarget(Nodes, R, F, Err), 'the control the person allowed passes');
  R.Expect := 'button "Send report" in "Projects"';
  Expect(not ScreenCheckTarget(Nodes, R, F, Err) and
         (Pos('The screen changed after the person allowed it', Err) = 1) and
         (Pos('Nothing was done', Err) > 0),
         'another control than the one allowed is refused: ' + Err);
  R := Req('Send report', '', '');
  R.Verb := 'click';
  Expect(ScreenFind(Nodes, R, F, Err) and not ScreenCheckTarget(Nodes, R, F, Err) and
         (Pos('is disabled', Err) > 0), 'a disabled control is refused');
  R := Req('Send', '', 'chat');
  R.Verb := 'find';
  R.For_ := 'type';
  Expect(ScreenFind(Nodes, R, F, Err) and not ScreenCheckTarget(Nodes, R, F, Err) and
         (Pos('does not take text', Err) > 0), 'find for typing refuses a button: ' + Err);
  R := Req('Message', '', '');
  R.Verb := 'find';
  R.For_ := 'type';
  Expect(ScreenFind(Nodes, R, F, Err) and ScreenCheckTarget(Nodes, R, F, Err),
         'find for typing passes a memo');
end;

procedure TestAnswer;
var
  O: TJsonObject;
begin
  O := TJsonObject.Parse(ScreenAnswerJSON(True, 'a "quoted"'#10'text'));
  try
    Expect(O.GetBool('ok', False) and (O.GetStr('text', '') = 'a "quoted"'#10'text'),
           'an ok answer carries the text, escaped');
  finally
    O.Free;
  end;
  O := TJsonObject.Parse(ScreenAnswerJSON(False, 'no such control'));
  try
    Expect((not O.GetBool('ok', True)) and (O.GetStr('error', '') = 'no such control'),
           'a refusal carries the error');
  finally
    O.Free;
  end;
  ExpectStr(ScreenClip('  first line'#10'second', 80), 'first line', 'a name is its first line');
  ExpectStr(ScreenClip(StringOfChar('x', 100), 10), 'xxxxxxx...', 'clipped to the max');
  Expect(ScreenRoleTakesText('edit') and ScreenRoleTakesText('memo') and
         ScreenRoleTakesText('combobox') and not ScreenRoleTakesText('button'),
         'text goes into edits, memos and combo boxes only');
end;

{ ---- numbers ---- }

procedure TestNumbered;
var
  Nodes: TScreenNodes;
  N: TScreenNode;
  Marks: TScreenMarks;
  Nums: TScreenNumbers;
  T, Plain: string;
  F: Integer;
  Err: string;
  R: TScreenRequest;
begin
  Nodes := Sample;
  N := Ctl('Projects', 'button', 'Archive');
  N.Disabled := True;
  Add(Nodes, N);
  Add(Nodes, Ctl('Projects', 'text', 'Three projects'));
  N := Ctl('', 'area', 'Taskbar');
  Add(Nodes, N);
  N := Ctl('', 'button', 'Needs you (1)');
  N.PersonOnly := True;
  Add(Nodes, N);
  Add(Nodes, Ctl('', 'button', 'Ask'));

  T := ScreenNumberedTreeText(Nodes, Marks);
  Expect(Pos('  [1] button "Attach" at 1,2 3x4', T) > 0, 'the first control is 1: ' + T);
  Expect(Pos('  [2] memo "Message" at', T) > 0, 'a text box is numbered');
  Expect(Pos('  [3] button "Send" at', T) > 0, 'numbers run in the list''s order');
  Expect(Pos('  [4] item "alpha (8)" at', T) > 0, 'and on across windows');
  Expect(Pos('  [5] checkbox "Show archived" at', T) > 0, 'a check box is numbered');
  Expect(Pos('  [8] titlebutton "Close" at', T) > 0, 'and a window''s title button');
  Expect(Pos('  [9] button "Ask" at', T) > 0, 'and on into the taskbar');
  Expect(Pos(#10'window "Projects" at', T) > 0, 'a window''s own line has no number');
  Expect(Pos('  button "Archive" at 1,2 3x4 disabled', T) > 0, 'a disabled control has none');
  Expect(Pos('  button "Send report" at 1,2 3x4 disabled', T) > 0, 'nor does this one');
  Expect(Pos('  text "Three projects"', T) > 0, 'text has none');
  Expect(Pos('  area "Taskbar"', T) > 0, 'an area has none');
  Expect(Pos('  button "Needs you (1)"', T) > 0, 'what is the person''s alone has none');
  Expect(Pos('Numbered 1 to 9', T) > 0, 'the answer says how far the numbers go: ' + T);
  Expect(Marks.Valid and (Length(Marks.Labels) = 9), 'the numbering is remembered');
  ExpectStr(Marks.Labels[2], 'button "Send" in "bench -- Chat"', 'what 3 meant');
  Nums := ScreenNumberNodes(Nodes);
  Expect((Length(Nums) = Length(Nodes)) and (Nums[0] = 0) and (Nums[1] = 1) and
         (Nums[3] = 3) and (Nums[High(Nums)] = 9),
         'the desktop draws by the same numbers, one per node');
  Plain := Copy(T, 1, Pos(#10'Numbered 1 to', T) - 1);
  for F := 1 to 9 do Plain := StringReplace(Plain, '[' + IntToStr(F) + '] ', '', []);
  ExpectStr(ScreenTreeText(Nodes), Plain,
            'the numbered list is the plain list with numbers before the controls');

  { the same screen: each number finds what it meant }
  Expect(ScreenResolveNumber(Nodes, Marks, 3, F, Err) and (Nodes[F].Name = 'Send'),
         'number 3 finds Send: ' + Err);
  R := Default(TScreenRequest);
  R.Verb := 'click';
  R.Number := 4;
  R.Name := 'Attach';                    { a number, when given, is what counts }
  Expect(ScreenLocate(Nodes, R, Marks, F, Err) and (Nodes[F].Name = 'alpha (8)'),
         'a request with a number is found by number');
  R.Number := 0;
  R.Name := 'send';
  Expect(ScreenLocate(Nodes, R, Marks, F, Err) and (Nodes[F].Name = 'Send'),
         'and one without, by name');

  { out of range, and before any numbering }
  Expect((not ScreenResolveNumber(Nodes, Marks, 10, F, Err)) and
         (Pos('There is no number 10', Err) > 0) and (Pos('1 to 9', Err) > 0),
         'a number past the end is refused: ' + Err);
  Expect(not ScreenResolveNumber(Nodes, Marks, 0, F, Err), 'so is 0');
  Marks := Default(TScreenMarks);
  Expect((not ScreenResolveNumber(Nodes, Marks, 1, F, Err)) and
         (Pos('no numbers have been given out', Err) > 0),
         'a number before any numbering is refused: ' + Err);
end;

(* A desktop that names no controls (Id = 0) is held to the whole list:
   any change in what is numbered makes every number stale. *)
procedure TestStaleByList;
var
  Nodes, Later: TScreenNodes;
  Marks: TScreenMarks;
  F, I: Integer;
  Err: string;
begin
  Nodes := Sample;
  ScreenNumberedTreeText(Nodes, Marks);
  { a control appears before Send: 3 would now land on another control }
  Later := nil;
  for I := 0 to High(Nodes) do
  begin
    if Nodes[I].Name = 'Send' then Add(Later, Ctl('bench -- Chat', 'button', 'Stop'));
    Add(Later, Nodes[I]);
  end;
  Expect((not ScreenResolveNumber(Later, Marks, 3, F, Err)) and (F = -1) and
         (Pos('Number 3 is stale', Err) > 0) and
         (Pos('button "Send" in "bench -- Chat"', Err) > 0) and
         (Pos('Nothing was done', Err) > 0) and (Pos('"numbered": true', Err) > 0),
         'a number from a list that has changed is stale, and says what it was: ' + Err);
  Expect(not ScreenResolveNumber(Later, Marks, 1, F, Err),
         'every number of that numbering is, even one whose line did not move');
  { a control renamed in place }
  Later := Copy(Nodes, 0, Length(Nodes));
  Later[3].Name := 'Stop';
  Expect(not ScreenResolveNumber(Later, Marks, 3, F, Err), 'a renamed control makes it stale');
  { what is not numbered may come and go: a window, a question for the person }
  Later := Copy(Nodes, 0, Length(Nodes));
  Add(Later, Win('Needs you'));
  Add(Later, Ctl('Needs you', 'button', 'Allow once'));
  Later[High(Later)].PersonOnly := True;
  Later[2].Value := 'typed since';
  Later[2].Focused := False;
  Expect(ScreenResolveNumber(Later, Marks, 3, F, Err) and (Later[F].Name = 'Send'),
         'being asked something, or a value changing, does not: ' + Err);
end;

(* A desktop that names its controls: the number stays on its control. *)
procedure TestStaleById;
var
  Nodes, Later: TScreenNodes;
  Marks: TScreenMarks;
  F, I: Integer;
  Err: string;
begin
  Nodes := Sample;
  for I := 0 to High(Nodes) do Nodes[I].Id := NativeUInt(1000 + I);
  ScreenNumberedTreeText(Nodes, Marks);
  Expect((Length(Marks.Ids) = 8) and (Marks.Ids[2] = 1003), 'the numbering remembers the control');
  { the list shifts round it: the number follows the control }
  Later := nil;
  Add(Later, Win('New window'));
  Add(Later, Ctl('New window', 'button', 'Send'));
  Later[1].Id := 77;
  for I := 0 to High(Nodes) do Add(Later, Nodes[I]);
  Expect(ScreenResolveNumber(Later, Marks, 3, F, Err) and (Later[F].Id = 1003) and
         (Later[F].Window = 'bench -- Chat'),
         'a number follows its control when the list shifts: ' + Err);
  { the control is gone, and another has its name }
  Later := Copy(Nodes, 0, Length(Nodes));
  Later[3].Id := 5555;
  Expect((not ScreenResolveNumber(Later, Marks, 3, F, Err)) and
         (Pos('Number 3 is stale', Err) > 0),
         'another control of the same name is not the one that was numbered: ' + Err);
  { the control is there, and says something else now }
  Later := Copy(Nodes, 0, Length(Nodes));
  Later[3].Name := 'Stop';
  Expect(not ScreenResolveNumber(Later, Marks, 3, F, Err),
         'the same control under another name is stale too');
end;

{ ---- did it change anything ---- }

procedure TestChangeNote;
var
  A, B: TScreenNodes;
  Changed: Boolean;
  T: string;
begin
  A := Sample;
  B := Sample;
  T := ScreenChangeNote(A, B, Changed);
  Expect((not Changed) and (Pos('Nothing on the screen changed', T) > 0) and
         (Pos('do not go on as if it worked', T) > 0),
         'the same list before and after: nothing changed: ' + T);
  B[2].Value := 'other';
  T := ScreenChangeNote(A, B, Changed);
  Expect(Changed and (Pos('The screen changed after it: 1 line(s) new or different, 1 gone.', T) > 0) and
         (Pos('First: memo "Message"', T) > 0),
         'a value that differs is a change: ' + T);
  B := Sample;
  B[2].Focused := False;
  ScreenChangeNote(A, B, Changed);
  Expect(Changed, 'so is the focus moving');
  B := Sample;
  Add(B, Win('Saved'));
  Add(B, Ctl('Saved', 'button', 'OK'));
  T := ScreenChangeNote(A, B, Changed);
  Expect(Changed and (Pos('2 line(s) new or different, 0 gone', T) > 0) and
         (Pos('First: window "Saved"', T) > 0), 'a window that opened: ' + T);
  SetLength(B, Length(A) - 1);
  B := Copy(A, 0, Length(A) - 1);
  T := ScreenChangeNote(A, B, Changed);
  Expect(Changed and (Pos('0 line(s) new or different, 1 gone', T) > 0), 'a control that went: ' + T);
  { the same lines in another order is the same screen, not a change of lines }
  B := Sample;
  B[1] := A[3];
  B[3] := A[1];
  ScreenChangeNote(A, B, Changed);
  Expect(not Changed, 'lines are compared as a set');
end;

{ ---- who is at the controls ---- }

procedure TestTakeover;
var
  T: TScreenTakeover;
  Msg: string;
begin
  T := Default(TScreenTakeover);
  { the message that starts a turn is typed before its first request }
  TakeoverInput(T, 1000);
  TakeoverRequest(T, 'r1', 1500);
  Expect(TakeoverAllows(T, 'r1', 1500, Msg) and (Msg = ''),
         'input from before the turn began is not a takeover');
  { no input since: every click runs }
  TakeoverRequest(T, 'r1', 3000);
  Expect(TakeoverAllows(T, 'r1', 3000, Msg), 'a turn nobody interrupts clicks freely');

  { the person clicks while the turn works the screen }
  TakeoverInput(T, 5000);
  TakeoverRequest(T, 'r1', 5200);
  Expect((not TakeoverAllows(T, 'r1', 5200, Msg)) and (Pos('The person took control', Msg) > 0) and
         (Pos('Stop here', Msg) > 0) and (Pos('stay paused', Msg) > 0) and (Pos('4 s', Msg) > 0),
         'the next click is refused, and says so: ' + Msg);
  TakeoverRequest(T, 'r1', 7000);
  Expect(not TakeoverAllows(T, 'r1', 7000, Msg), 'still refused inside the quiet period');
  { they move again: the quiet period starts over }
  TakeoverInput(T, 8000);
  TakeoverRequest(T, 'r1', 9500);
  Expect(not TakeoverAllows(T, 'r1', 9500, Msg),
         'more input starts the quiet period again (4.5 s after the first, 1.5 s after the last)');
  TakeoverRequest(T, 'r1', 8000 + ScreenQuietMs - 1);
  Expect(not TakeoverAllows(T, 'r1', 8000 + ScreenQuietMs - 1, Msg), 'refused to the last millisecond');
  TakeoverRequest(T, 'r1', 8000 + ScreenQuietMs);
  Expect(TakeoverAllows(T, 'r1', 8000 + ScreenQuietMs, Msg) and (Msg = ''),
         'once they have been quiet for the period, the turn clicks again');
  TakeoverRequest(T, 'r1', 60000);
  Expect(TakeoverAllows(T, 'r1', 60000, Msg), 'and goes on clicking');

  { input the turn was never told about: its next click is refused even
    when it comes long after }
  TakeoverInput(T, 70000);
  TakeoverRequest(T, 'r1', 90000);
  Expect((not TakeoverAllows(T, 'r1', 90000, Msg)) and (Pos('20 s ago', Msg) > 0) and
         (Pos('stay paused', Msg) = 0),
         'a click long after input it has not heard of is refused once: ' + Msg);
  TakeoverRequest(T, 'r1', 90500);
  Expect(TakeoverAllows(T, 'r1', 90500, Msg), 'then, told and with the person quiet, it clicks');

  { the next turn starts clean: the person spoke to it after that input }
  TakeoverInput(T, 100000);
  TakeoverRequest(T, 'r2', 100300);
  Expect(TakeoverAllows(T, 'r2', 100300, Msg), 'a new turn is not paused by what came before it');
  TakeoverRequest(T, 'r1', 100400);
  Expect(not TakeoverAllows(T, 'r1', 100400, Msg), 'the turn that was working still is');

  { answering the question a find led to is not taking over }
  T := Default(TScreenTakeover);
  TakeoverRequest(T, 'r3', 1000);
  TakeoverAsking(T, 'r3', 1001);
  TakeoverInput(T, 3000);                 { the person opens Needs you and clicks Allow }
  TakeoverRequest(T, 'r3', 3100);
  Expect(TakeoverAllows(T, 'r3', 3100, Msg), 'the click they just allowed runs: ' + Msg);
  TakeoverInput(T, 3200);                 { the question is over: this is theirs }
  TakeoverRequest(T, 'r3', 3300);
  Expect(not TakeoverAllows(T, 'r3', 3300, Msg), 'input after the question was answered counts again');
  { a question nobody answered does not switch the pause off for good }
  T := Default(TScreenTakeover);
  TakeoverRequest(T, 'r4', 1000);
  TakeoverAsking(T, 'r4', 1000);
  TakeoverRequest(T, 'r5', 2000);
  TakeoverInput(T, 1000 + ScreenAskMaxMs + 5);
  TakeoverRequest(T, 'r5', 1000 + ScreenAskMaxMs + 10);
  Expect(not TakeoverAllows(T, 'r5', 1000 + ScreenAskMaxMs + 10, Msg),
         'an old unanswered question stops excusing input');

  { requests that name no turn: one run until they stop for a while }
  T := Default(TScreenTakeover);
  TakeoverRequest(T, '', 1000);
  TakeoverInput(T, 2000);
  TakeoverRequest(T, '', 2100);
  Expect(not TakeoverAllows(T, '', 2100, Msg), 'unnamed requests are paused like a turn');
  T := Default(TScreenTakeover);
  TakeoverRequest(T, '', 1000);
  TakeoverInput(T, 2000);
  TakeoverRequest(T, '', 2000 + ScreenRunIdleMs + 1);
  Expect(TakeoverAllows(T, '', 2000 + ScreenRunIdleMs + 1, Msg),
         'after a long gap they are a new run, and old input is before it');
end;

procedure TestPointTarget;
var
  Nodes: TScreenNodes;
  R: TScreenRequest;
  F: Integer;
  Err: string;
begin
  Nodes := Sample;
  Nodes[1].Disabled := True;
  R := Default(TScreenRequest);
  R.Verb := 'point';
  R.Name := 'Attach';
  Expect(ScreenFind(Nodes, R, F, Err) and ScreenCheckTarget(Nodes, R, F, Err),
         'a disabled control can be pointed at: ' + Err);
  R.Verb := 'click';
  Expect(ScreenFind(Nodes, R, F, Err) and not ScreenCheckTarget(Nodes, R, F, Err),
         'and still cannot be clicked');
  Expect(ParseScreenRequest('{"type":"screen_request","id":"scr-1","client":"d1","run":"t0a-7",' +
           '"do":"click","args":{"number":4,"numbered":true}}', R) and
         (R.Run = 't0a-7') and (R.Number = 4) and R.Numbered and (R.Name = ''),
         'a request carries its run, a number, and the numbered flag');
end;

begin
  TestParse;
  TestTree;
  TestFind;
  TestFindWindowNarrowing;
  TestCheckTarget;
  TestAnswer;
  TestNumbered;
  TestStaleByList;
  TestStaleById;
  TestChangeNote;
  TestTakeover;
  TestPointTarget;
  if Failures > 0 then
  begin
    WriteLn(Format('client_screen_tests: %d failure(s)', [Failures]));
    Halt(1);
  end;
  WriteLn('client_screen_tests: all checks passed');
end.
