program client_screen_tests;
(*
  Pins PasClaw.Client.Screen: the desktop's half of the screen tools that
  needs no FireMonkey -- reading a screen_request, writing the control
  list as the text the model reads, and finding the control a click or
  typing names.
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

begin
  TestParse;
  TestTree;
  TestFind;
  TestFindWindowNarrowing;
  TestCheckTarget;
  TestAnswer;
  if Failures > 0 then
  begin
    WriteLn(Format('client_screen_tests: %d failure(s)', [Failures]));
    Halt(1);
  end;
  WriteLn('client_screen_tests: all checks passed');
end.
