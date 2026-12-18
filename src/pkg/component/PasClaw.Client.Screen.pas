(*
  PasClaw.Client.Screen - the desktop's half of the screen tools, the part
  that needs no FireMonkey.

  The gateway's ui_tree / ui_click / ui_type (PasClaw.Desktop.Screen) send
  a screen_request down the desktop's event feed. The desktop walks its
  controls into a list of TScreenNode -- that walk is FMX and lives in the
  desktop -- and everything after it is here, where FPC compiles it and
  client_screen_tests asserts it: reading the request, writing the list as
  the text the model reads, finding the control a click names, and the
  answer's JSON. The desktop's own code is then "make a node, call it".

  The text, one line per window and one per control under it:

    window "bench -- Chat" at 108,134 518x418 active
      button "Attach" at 113,488 64x58
      memo "Message" at 182,488 286x58 value="" focused
      button "Send" at 554,488 66x58

  Positions are in the desktop window's own coordinates, for reading which
  control is where; the tools act by name, never by position.

  Three things make the tools safe to watch, and their rules are here too
  so both desktops keep the same ones:

    Numbers.  ui_tree with numbered: true writes "[3]" before each control
      that can be acted on, and the desktop draws the same 3 beside it. A
      click may then name a number. The numbering is remembered as what
      each number meant (TScreenMarks); a number is refused once the
      control it was drawn on is gone or is no longer that control.

    Takeover.  When the person uses the mouse or keyboard while a turn is
      working the screen, that turn's next click or typing is refused, and
      refused again until they have left the desktop alone for
      ScreenQuietMs (TScreenTakeover). The desktop feeds it its real input
      events; what the tools do themselves never goes through those.

    Changed.  After a click or typing, ScreenChangeNote compares the list
      before with the list after and says whether anything is different.
*)
unit PasClaw.Client.Screen;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

type
  TScreenNode = record
    { A window's own line. Its controls follow it, with Window set to its
      title. }
    IsWindow: Boolean;
    Window:   string;
    Role:     string;   { window, button, edit, memo, checkbox, item, tab, ... }
    Name:     string;
    Value:    string;   { a text box's text, a combo box's choice }
    HasValue: Boolean;
    X, Y, W, H: Integer;
    Focused, Disabled, Selected: Boolean;
    { checkbox / radio / switch }
    HasChecked, Checked: Boolean;
    { window: the frontmost one; minimized windows list no controls }
    Active, Minimized: Boolean;
    (* The control itself, as the desktop knows it -- its pointer, say --
       so a number can be told to be still on the control it was given
       to. Never read as anything but "the same or not". 0 = the desktop
       gives none. *)
    Id: NativeUInt;
    (* The person's alone (a question in Needs you, the switch): never
       numbered, so being asked something does not disturb a numbering. *)
    PersonOnly: Boolean;
  end;
  TScreenNodes = array of TScreenNode;
  { One per node: its number in a numbered list, 0 for a line without one. }
  TScreenNumbers = array of Integer;

  (* A numbering as it was given out: Labels[N - 1] is what number N meant
     (ScreenNodeLabel) and Ids[N - 1] the control it was drawn on (the
     node's Id); Filter is the "window" it was listed with. *)
  TScreenMarks = record
    Valid: Boolean;
    Filter: string;
    Labels: array of string;
    Ids: array of NativeUInt;
  end;

  TScreenRequest = record
    Id, Client, Verb: string;      { Verb: tree | find | click | type | point }
    { The turn asking, the same for every request it makes ('' when the
      gateway names none). }
    Run: string;
    Name, Role, Window: string;
    Text: string;
    HasText: Boolean;
    Index: Integer;                { 1-based; 0 = not given }
    { tree: write numbers and draw them. click / type / point / find: the
      control with this number in the last numbering, instead of a name. }
    Numbered: Boolean;
    Number: Integer;               { 0 = not given }
    Double, Submit: Boolean;
    { find: the action it looks for (click | type) }
    For_: string;
    { click / type: the line find gave, which the person allowed. The
      control the name finds now must be that one. }
    Expect: string;
  end;

  (* Who is at the controls. Fed by the desktop: every screen request
     (TakeoverRequest), every real mouse press or key from the person
     (TakeoverInput), and a find that was answered (TakeoverAsking: the
     person is about to be asked, and answering is not taking over). *)
  TScreenRun = record
    Run: string;
    FirstMs, LastMs: Int64;   { first and latest request of this run }
    ToldMs: Int64;            { the input it was last refused over }
  end;
  TScreenTakeover = record
    Runs: array of TScreenRun;
    InputMs: Int64;           { the person's latest input; 0 = none yet }
    AskRun: string;           { a run whose question is with the person }
    AskMs: Int64;
  end;

const
  { What a desktop says it does beyond tree / click / type, on connect
    (&uicaps=). }
  ScreenCapPoint    = 'point';
  ScreenCapNumbers  = 'numbers';
  ScreenCapTakeover = 'takeover';
  ScreenCapChanged  = 'changed';

  { How long the person must leave the mouse and keyboard alone before a
    turn they interrupted may click or type again. }
  ScreenQuietMs = 4000;
  { A question that old is no longer being answered. }
  ScreenAskMaxMs = 10 * 60 * 1000;
  { Requests with no run name (a direct call, an older gateway) count as
    one run until this long passes without one. }
  ScreenRunIdleMs = 60 * 1000;
  { How long a ui_point highlight and the numbers stay on the glass. }
  ScreenPointMs  = 3000;
  ScreenBadgesMs = 120 * 1000;

  { Longest a name or value is written; a control's whole paragraph is not
    its name. }
  ScreenNameMax  = 80;
  ScreenValueMax = 200;
  { Lines in one answer. A board with hundreds of tasks would otherwise be
    a wall the model pays for on every look. }
  ScreenMaxLines = 300;

(* A screen_request event (the feed's raw JSON). False when it is not
   one. *)
function ParseScreenRequest(const EventJSON: string;
  out R: TScreenRequest): Boolean;

(* The list as the model reads it. WindowFilter: only windows whose title
   contains it (ignoring case) list their controls; the others still get
   their one line, so the model knows they are there. '' = every window. *)
function ScreenTreeText(const Nodes: TScreenNodes;
  const WindowFilter: string = ''; MaxLines: Integer = ScreenMaxLines): string;

(* Which lines of the list get a number: the controls a click or typing
   can go to, in the order the list writes them, 1 first. Windows, areas
   and disabled controls get none, nor do lines WindowFilter or MaxLines
   leave out. *)
function ScreenNumberNodes(const Nodes: TScreenNodes;
  const WindowFilter: string = ''; MaxLines: Integer = ScreenMaxLines): TScreenNumbers;

(* The list with "[n]" before each numbered control, and the numbering to
   remember. The desktop draws the same numbers beside the same controls
   (ScreenNumberNodes gives the number per node). *)
function ScreenNumberedTreeText(const Nodes: TScreenNodes;
  out Marks: TScreenMarks; const WindowFilter: string = '';
  MaxLines: Integer = ScreenMaxLines): string;

(* The node number Number meant, if it is still there: the control the
   number was drawn on (its Id) must be on the screen under the same role,
   name and window. A desktop that gives no Ids is held to more: its
   controls, numbered again the same way, must be the same list. False
   with Err when there is no numbering, no such number, or the number is
   stale -- which is never guessed at. *)
function ScreenResolveNumber(const Nodes: TScreenNodes; const Marks: TScreenMarks;
  Number: Integer; out Found: Integer; out Err: string): Boolean;

(* The node a request names: by number when it gives one, else by name
   (ScreenFind). *)
function ScreenLocate(const Nodes: TScreenNodes; const R: TScreenRequest;
  const Marks: TScreenMarks; out Found: Integer; out Err: string): Boolean;

(* What a click or typing changed: the list before against the list
   after, line by line. Changed is False when every line is the same --
   no window, control, value, check mark, selection or focus differs --
   and the sentence says so, so the model does not go on as if it had
   worked. *)
function ScreenChangeNote(const Before, After: TScreenNodes;
  out Changed: Boolean): string;

{ Every screen request, before it is acted on. }
procedure TakeoverRequest(var T: TScreenTakeover; const Run: string; NowMs: Int64);
{ A find was answered: the person may now be asked about it. }
procedure TakeoverAsking(var T: TScreenTakeover; const Run: string; NowMs: Int64);
{ The person pressed a mouse button or a key on the desktop. }
procedure TakeoverInput(var T: TScreenTakeover; NowMs: Int64);
(* May this run click or type now? False, with the text the model reads,
   when the person has used the desktop since the run began working it
   and either they have not been quiet for ScreenQuietMs yet, or this run
   has not been told about it. Input from before the run's first request
   -- the message that started it -- is not a takeover. *)
function TakeoverAllows(var T: TScreenTakeover; const Run: string; NowMs: Int64;
  out Msg: string): Boolean;

(* The node a click or typing names: role and window narrow it; a name
   that matches exactly (ignoring case) wins over one that only contains
   it; Index picks among several. False with Err -- the text the model
   reads -- when nothing matches, or several do and no index says which. *)
function ScreenFind(const Nodes: TScreenNodes; const R: TScreenRequest;
  out Found: Integer; out Err: string): Boolean;

{ Roles a typing can go into. }
function ScreenRoleTakesText(const Role: string): Boolean;

(* May the found node be acted on as R asks -- the action is R.Verb, or
   R.For_ for a find? Pointing always may. Otherwise not when it is disabled, not typing into what takes
   no text, not clicking the desktop or the bar itself, and not when R.Expect
   names another control than the one found (the screen changed after the
   person allowed it). False with Err, the text the model reads. *)
function ScreenCheckTarget(const Nodes: TScreenNodes; const R: TScreenRequest;
  Found: Integer; out Err: string): Boolean;

{ One line naming a node: button "Send" in "bench -- Chat". }
function ScreenNodeLabel(const N: TScreenNode): string;

{ The answer the desktop POSTs to /v1/desktop/screen/<id>. }
function ScreenAnswerJSON(Ok: Boolean; const TextOrError: string): string;

(* A name as it is written: its first line, trimmed, at most Max
   characters. *)
function ScreenClip(const S: string; Max: Integer): string;

implementation

uses
  PasClaw.JSON;

function ScreenClip(const S: string; Max: Integer): string;
var
  P: Integer;
begin
  Result := S;
  P := Pos(#10, Result);
  if P > 0 then Result := Copy(Result, 1, P - 1);
  P := Pos(#13, Result);
  if P > 0 then Result := Copy(Result, 1, P - 1);
  Result := Trim(Result);
  if Length(Result) > Max then Result := Copy(Result, 1, Max - 3) + '...';
end;

{ A value keeps its line breaks, written as \n, so a memo's text reads as
  one line. }
function ClipValue(const S: string): string;
begin
  Result := StringReplace(S, #13#10, '\n', [rfReplaceAll]);
  Result := StringReplace(Result, #10, '\n', [rfReplaceAll]);
  Result := StringReplace(Result, #13, '\n', [rfReplaceAll]);
  if Length(Result) > ScreenValueMax then
    Result := Copy(Result, 1, ScreenValueMax - 3) + '...';
end;

function Quote(const S: string): string;
begin
  Result := '"' + StringReplace(S, '"', '\"', [rfReplaceAll]) + '"';
end;

function ParseScreenRequest(const EventJSON: string;
  out R: TScreenRequest): Boolean;
var
  Obj, Args: TJsonObject;
begin
  R := Default(TScreenRequest);
  Result := False;
  try
    Obj := TJsonObject.Parse(EventJSON);
  except
    Exit;
  end;
  if Obj = nil then Exit;
  try
    if Obj.GetStr('type', '') <> 'screen_request' then Exit;
    R.Id := Obj.GetStr('id', '');
    R.Client := Obj.GetStr('client', '');
    R.Verb := LowerCase(Trim(Obj.GetStr('do', '')));
    R.Run := Obj.GetStr('run', '');
    Args := Obj.ChildObject('args');
    if Args <> nil then
    try
      R.Name := Trim(Args.GetStr('name', ''));
      R.Role := LowerCase(Trim(Args.GetStr('role', '')));
      R.Window := Trim(Args.GetStr('window', ''));
      R.HasText := Args.Has('text');
      R.Text := Args.GetStr('text', '');
      R.Index := Integer(Args.GetInt('index', 0));
      R.Numbered := Args.GetBool('numbered', False);
      R.Number := Integer(Args.GetInt('number', 0));
      R.Double := Args.GetBool('double', False);
      R.Submit := Args.GetBool('submit', False);
      R.For_ := LowerCase(Trim(Args.GetStr('for', '')));
      R.Expect := Args.GetStr('expect', '');
    finally
      Args.Free;
    end;
    Result := R.Id <> '';
  finally
    Obj.Free;
  end;
end;

function NodeLine(const N: TScreenNode): string;
begin
  Result := N.Role + ' ' + Quote(N.Name) +
            Format(' at %d,%d %dx%d', [N.X, N.Y, N.W, N.H]);
  if N.HasValue then Result := Result + ' value=' + Quote(ClipValue(N.Value));
  if N.HasChecked then
  begin
    if N.Checked then Result := Result + ' checked'
    else Result := Result + ' unchecked';
  end;
  if N.Selected then Result := Result + ' selected';
  if N.Focused then Result := Result + ' focused';
  if N.Disabled then Result := Result + ' disabled';
  if N.Active then Result := Result + ' active';
  if N.Minimized then Result := Result + ' minimized';
end;

function ContainsCI(const Hay, Needle: string): Boolean;
begin
  Result := (Needle = '') or (Pos(LowerCase(Needle), LowerCase(Hay)) > 0);
end;

function ScreenNodeNumbered(const N: TScreenNode): Boolean;
begin
  Result := (not N.IsWindow) and (not N.Disabled) and (not N.PersonOnly) and
            (N.Role <> 'area') and (N.Role <> 'frame') and (N.Role <> 'text');
end;

function ScreenNumberNodes(const Nodes: TScreenNodes;
  const WindowFilter: string; MaxLines: Integer): TScreenNumbers;
var
  I, Shown, Next: Integer;
  Open: Boolean;
begin
  SetLength(Result, Length(Nodes));
  Shown := 0;
  Next := 0;
  Open := True;
  for I := 0 to High(Nodes) do
  begin
    Result[I] := 0;
    if Nodes[I].IsWindow then
      Open := ContainsCI(Nodes[I].Name, WindowFilter)
    else if not Open then
      Continue;
    if Shown >= MaxLines then Continue;
    Inc(Shown);
    if ScreenNodeNumbered(Nodes[I]) then
    begin
      Inc(Next);
      Result[I] := Next;
    end;
  end;
end;

{ Numbers: nil for the plain list. }
function TreeText(const Nodes: TScreenNodes; const Numbers: TScreenNumbers;
  const WindowFilter: string; MaxLines: Integer): string;
var
  SL: TStringList;
  I, Shown, Skipped: Integer;
  Open: Boolean;
  Line: string;
begin
  SL := TStringList.Create;
  try
    Shown := 0;
    Skipped := 0;
    Open := True;
    for I := 0 to High(Nodes) do
    begin
      if Nodes[I].IsWindow then
        Open := ContainsCI(Nodes[I].Name, WindowFilter)
      else if not Open then
        Continue;
      if Shown >= MaxLines then
      begin
        Inc(Skipped);
        Continue;
      end;
      Line := NodeLine(Nodes[I]);
      if (I <= High(Numbers)) and (Numbers[I] > 0) then
        Line := '[' + IntToStr(Numbers[I]) + '] ' + Line;
      if Nodes[I].IsWindow then SL.Add(Line)
      else SL.Add('  ' + Line);
      Inc(Shown);
    end;
    if Skipped > 0 then
      SL.Add(Format('... %d more lines not shown: pass "window" to read one ' +
                    'window in full.', [Skipped]));
    if SL.Count = 0 then
    begin
      if WindowFilter <> '' then
        SL.Add('No window''s title contains ' + Quote(WindowFilter) + '.')
      else
        SL.Add('Nothing is on the screen.');
    end;
    Result := TrimRight(SL.Text);
  finally
    SL.Free;
  end;
end;

function ScreenTreeText(const Nodes: TScreenNodes;
  const WindowFilter: string; MaxLines: Integer): string;
begin
  Result := TreeText(Nodes, nil, WindowFilter, MaxLines);
end;

function ScreenNumberedTreeText(const Nodes: TScreenNodes;
  out Marks: TScreenMarks; const WindowFilter: string;
  MaxLines: Integer): string;
var
  Numbers: TScreenNumbers;
  I, Count: Integer;
begin
  Numbers := ScreenNumberNodes(Nodes, WindowFilter, MaxLines);
  Marks.Valid := True;
  Marks.Filter := WindowFilter;
  Count := 0;
  for I := 0 to High(Numbers) do
    if Numbers[I] > Count then Count := Numbers[I];
  SetLength(Marks.Labels, Count);
  SetLength(Marks.Ids, Count);
  for I := 0 to High(Numbers) do
    if Numbers[I] > 0 then
    begin
      Marks.Labels[Numbers[I] - 1] := ScreenNodeLabel(Nodes[I]);
      Marks.Ids[Numbers[I] - 1] := Nodes[I].Id;
    end;
  Result := TreeText(Nodes, Numbers, WindowFilter, MaxLines);
  if Count = 0 then
    Result := Result + #10 + 'Nothing listed can be clicked or typed into, so ' +
              'nothing is numbered.'
  else
    Result := Result + #10 +
      Format('Numbered 1 to %d, and the same numbers are drawn on the desktop ' +
             'beside each control. ui_click, ui_type and ui_point take ' +
             '"number" in place of "name". A number holds while its ' +
             'control is still there.', [Count]);
end;

function ScreenResolveNumber(const Nodes: TScreenNodes; const Marks: TScreenMarks;
  Number: Integer; out Found: Integer; out Err: string): Boolean;
const
  Again = ' Nothing was done. Call ui_tree with "numbered": true again and ' +
          'use the new numbers.';
var
  Numbers: TScreenNumbers;
  I, Count: Integer;
  Same: Boolean;
begin
  Result := False;
  Found := -1;
  Err := '';
  if (not Marks.Valid) or (Length(Marks.Labels) = 0) then
  begin
    Err := Format('Number %d means nothing yet: no numbers have been given ' +
                  'out on this desktop.', [Number]) + Again;
    Exit;
  end;
  if (Number < 1) or (Number > Length(Marks.Labels)) then
  begin
    Err := Format('There is no number %d: the last numbering went from 1 to %d.',
                  [Number, Length(Marks.Labels)]) + Again;
    Exit;
  end;
  if (Number <= Length(Marks.Ids)) and (Marks.Ids[Number - 1] <> 0) then
  begin
    { the very control, wherever it is in the list now }
    for I := 0 to High(Nodes) do
      if (Nodes[I].Id = Marks.Ids[Number - 1]) and
         (ScreenNodeLabel(Nodes[I]) = Marks.Labels[Number - 1]) then
      begin
        Found := I;
        Break;
      end;
  end
  else
  begin
    Numbers := ScreenNumberNodes(Nodes, Marks.Filter);
    Count := 0;
    Same := True;
    for I := 0 to High(Numbers) do
      if Numbers[I] > 0 then
      begin
        Inc(Count);
        if (Numbers[I] > Length(Marks.Labels)) or
           (Marks.Labels[Numbers[I] - 1] <> ScreenNodeLabel(Nodes[I])) then
          Same := False;
        if Numbers[I] = Number then Found := I;
      end;
    if (not Same) or (Count <> Length(Marks.Labels)) then Found := -1;
  end;
  if Found < 0 then
  begin
    Err := Format('Number %d is stale: the control it was drawn on (%s) is ' +
                  'gone, or is not that control any more.',
                  [Number, Marks.Labels[Number - 1]]) + Again;
    Exit;
  end;
  Result := True;
end;

function ScreenLocate(const Nodes: TScreenNodes; const R: TScreenRequest;
  const Marks: TScreenMarks; out Found: Integer; out Err: string): Boolean;
begin
  if R.Number > 0 then
    Result := ScreenResolveNumber(Nodes, Marks, R.Number, Found, Err)
  else
    Result := ScreenFind(Nodes, R, Found, Err);
end;

function ScreenChangeNote(const Before, After: TScreenNodes;
  out Changed: Boolean): string;
var
  A, B: TStringList;
  I, K, Gone, Fresh: Integer;
  First: string;
begin
  A := TStringList.Create;
  B := TStringList.Create;
  try
    A.Text := TreeText(Before, nil, '', MaxInt);
    B.Text := TreeText(After, nil, '', MaxInt);
    { each line of the new list that the old one also had, taken out of
      both: what is left is what differs }
    First := '';
    Fresh := 0;
    for I := 0 to B.Count - 1 do
    begin
      K := A.IndexOf(B[I]);
      if K >= 0 then
        A.Delete(K)
      else
      begin
        Inc(Fresh);
        if First = '' then First := Trim(B[I]);
      end;
    end;
    Gone := A.Count;
    Changed := (Fresh > 0) or (Gone > 0);
    if not Changed then
      Result := 'Nothing on the screen changed after it: no window, control, ' +
                'value or focus is different. It may have done nothing -- ' +
                'do not go on as if it worked.'
    else
    begin
      Result := Format('The screen changed after it: %d line(s) new or ' +
                       'different, %d gone.', [Fresh, Gone]);
      if First <> '' then Result := Result + ' First: ' + First;
    end;
  finally
    A.Free;
    B.Free;
  end;
end;

{ ------------------------------------------------------------- takeover -- }

function RunIndex(var T: TScreenTakeover; const Run: string): Integer;
var
  I: Integer;
begin
  for I := 0 to High(T.Runs) do
    if T.Runs[I].Run = Run then Exit(I);
  Result := -1;
end;

procedure TakeoverRequest(var T: TScreenTakeover; const Run: string; NowMs: Int64);
var
  I, K: Integer;
begin
  { the run has moved on: its question is answered, or never came }
  if (T.AskMs > 0) and (T.AskRun = Run) then T.AskMs := 0;
  I := RunIndex(T, Run);
  if I < 0 then
  begin
    { the newest eight are plenty: a turn that old is over }
    if Length(T.Runs) >= 8 then
    begin
      for K := 1 to High(T.Runs) do T.Runs[K - 1] := T.Runs[K];
      SetLength(T.Runs, Length(T.Runs) - 1);
    end;
    SetLength(T.Runs, Length(T.Runs) + 1);
    I := High(T.Runs);
    T.Runs[I].Run := Run;
    T.Runs[I].FirstMs := NowMs;
    T.Runs[I].ToldMs := 0;
  end
  else if (Run = '') and (NowMs - T.Runs[I].LastMs > ScreenRunIdleMs) then
    T.Runs[I].FirstMs := NowMs;
  T.Runs[I].LastMs := NowMs;
end;

procedure TakeoverAsking(var T: TScreenTakeover; const Run: string; NowMs: Int64);
begin
  T.AskRun := Run;
  T.AskMs := NowMs;
end;

procedure TakeoverInput(var T: TScreenTakeover; NowMs: Int64);
begin
  { answering the question a find led to is not taking over }
  if (T.AskMs > 0) and (NowMs - T.AskMs < ScreenAskMaxMs) then Exit;
  T.InputMs := NowMs;
end;

function TakeoverAllows(var T: TScreenTakeover; const Run: string; NowMs: Int64;
  out Msg: string): Boolean;
var
  I: Integer;
  Ago, Wait: Int64;
begin
  Result := True;
  Msg := '';
  I := RunIndex(T, Run);
  if (I < 0) or (T.InputMs = 0) or (T.InputMs <= T.Runs[I].FirstMs) then Exit;
  Ago := NowMs - T.InputMs;
  if (Ago >= ScreenQuietMs) and (T.Runs[I].ToldMs = T.InputMs) then Exit;
  T.Runs[I].ToldMs := T.InputMs;
  Result := False;
  Msg := Format('The person took control: they used the mouse or keyboard on ' +
                'the desktop %d s ago, while you were working on it, so this ' +
                'was not done. Stop here. Tell them what you were about to do ' +
                'and ask whether to go on; the screen may no longer be as you ' +
                'read it.', [Ago div 1000]);
  Wait := ScreenQuietMs - Ago;
  if Wait > 0 then
    Msg := Msg + Format(' Clicks and typing stay paused until they have left ' +
                        'the desktop alone for %d s (about %d s from now).',
                        [ScreenQuietMs div 1000, (Wait + 999) div 1000]);
end;

function ScreenRoleTakesText(const Role: string): Boolean;
begin
  Result := (Role = 'edit') or (Role = 'memo') or (Role = 'combobox');
end;

function ScreenNodeLabel(const N: TScreenNode): string;
begin
  Result := N.Role + ' ' + Quote(N.Name);
  if (not N.IsWindow) and (N.Window <> '') then
    Result := Result + ' in ' + Quote(N.Window);
end;

function ScreenFind(const Nodes: TScreenNodes; const R: TScreenRequest;
  out Found: Integer; out Err: string): Boolean;
var
  Exact, Partial, Pick: array of Integer;
  I, K: Integer;
  Where, Win: string;
begin
  Result := False;
  Found := -1;
  Err := '';
  SetLength(Exact, 0);
  SetLength(Partial, 0);
  for I := 0 to High(Nodes) do
  begin
    if (R.Role <> '') and not SameText(Nodes[I].Role, R.Role) then Continue;
    if Nodes[I].IsWindow then Win := Nodes[I].Name else Win := Nodes[I].Window;
    if not ContainsCI(Win, R.Window) then Continue;
    if SameText(Nodes[I].Name, R.Name) then
    begin
      SetLength(Exact, Length(Exact) + 1);
      Exact[High(Exact)] := I;
    end
    else if (R.Name <> '') and ContainsCI(Nodes[I].Name, R.Name) then
    begin
      SetLength(Partial, Length(Partial) + 1);
      Partial[High(Partial)] := I;
    end;
  end;
  if Length(Exact) > 0 then Pick := Exact else Pick := Partial;

  Where := '';
  if R.Role <> '' then Where := Where + ' with role ' + R.Role;
  if R.Window <> '' then Where := Where + ' in a window titled ' + Quote(R.Window);
  if Length(Pick) = 0 then
  begin
    Err := 'Nothing on the screen is named ' + Quote(R.Name) + Where +
           '. Read the screen with ui_tree for the names as they are.';
    Exit;
  end;
  if R.Index > 0 then
  begin
    if R.Index > Length(Pick) then
    begin
      Err := Format('index %d, but only %d control(s) match %s%s.',
                    [R.Index, Length(Pick), Quote(R.Name), Where]);
      Exit;
    end;
    Found := Pick[R.Index - 1];
    Exit(True);
  end;
  if Length(Pick) > 1 then
  begin
    Err := Format('%d controls match %s%s:', [Length(Pick), Quote(R.Name), Where]);
    for K := 0 to High(Pick) do
    begin
      if K >= 20 then
      begin
        Err := Err + #10 + Format('  ... and %d more', [Length(Pick) - 20]);
        Break;
      end;
      Err := Err + #10 + Format('  %d. %s', [K + 1, ScreenNodeLabel(Nodes[Pick[K]])]);
    end;
    Err := Err + #10 + 'Pass "index" (1 = the first), "role" or "window" to say which.';
    Exit;
  end;
  Found := Pick[0];
  Result := True;
end;

function ScreenCheckTarget(const Nodes: TScreenNodes; const R: TScreenRequest;
  Found: Integer; out Err: string): Boolean;
var
  N: TScreenNode;
  Action: string;
begin
  Result := False;
  Err := '';
  if (Found < 0) or (Found > High(Nodes)) then
  begin
    Err := 'Nothing on the screen is named ' + Quote(R.Name) + '.';
    Exit;
  end;
  N := Nodes[Found];
  Action := R.Verb;
  if Action = 'find' then Action := R.For_;
  { pointing touches nothing, so anything listed can be pointed at }
  if Action = 'point' then Exit(True);
  if (R.Expect <> '') and (ScreenNodeLabel(N) <> R.Expect) then
  begin
    Err := 'The screen changed after the person allowed it: ' + Quote(R.Name) +
           ' now finds ' + ScreenNodeLabel(N) + ', not ' + R.Expect +
           '. Nothing was done; read the screen again.';
    Exit;
  end;
  if N.Disabled then
  begin
    Err := ScreenNodeLabel(N) + ' is disabled.';
    Exit;
  end;
  if (Action = 'type') and not ScreenRoleTakesText(N.Role) then
  begin
    Err := ScreenNodeLabel(N) + ' does not take text: type into an edit, a ' +
           'memo or a drop-down list.';
    Exit;
  end;
  if (Action <> 'type') and (N.Role = 'area') then
  begin
    Err := 'The ' + N.Name + ' itself is not something to click; click one of ' +
           'the controls listed under it.';
    Exit;
  end;
  Result := True;
end;

function ScreenAnswerJSON(Ok: Boolean; const TextOrError: string): string;
var
  Obj: TJsonObject;
begin
  Obj := TJsonObject.Create;
  try
    Obj.PutBool('ok', Ok);
    if Ok then Obj.PutStr('text', TextOrError)
    else Obj.PutStr('error', TextOrError);
    Result := Obj.ToJSON;
  finally
    Obj.Free;
  end;
end;

end.
