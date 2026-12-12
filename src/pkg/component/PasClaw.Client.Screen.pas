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
  end;
  TScreenNodes = array of TScreenNode;

  TScreenRequest = record
    Id, Client, Verb: string;      { Verb: tree | find | click | type }
    Name, Role, Window: string;
    Text: string;
    HasText: Boolean;
    Index: Integer;                { 1-based; 0 = not given }
    Double, Submit: Boolean;
    { find: the action it looks for (click | type) }
    For_: string;
    { click / type: the line find gave, which the person allowed. The
      control the name finds now must be that one. }
    Expect: string;
  end;

const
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

(* The node a click or typing names: role and window narrow it; a name
   that matches exactly (ignoring case) wins over one that only contains
   it; Index picks among several. False with Err -- the text the model
   reads -- when nothing matches, or several do and no index says which. *)
function ScreenFind(const Nodes: TScreenNodes; const R: TScreenRequest;
  out Found: Integer; out Err: string): Boolean;

{ Roles a typing can go into. }
function ScreenRoleTakesText(const Role: string): Boolean;

(* May the found node be acted on as R asks -- the action is R.Verb, or
   R.For_ for a find? Not when it is disabled, not typing into what takes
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
    Args := Obj.ChildObject('args');
    if Args <> nil then
    try
      R.Name := Trim(Args.GetStr('name', ''));
      R.Role := LowerCase(Trim(Args.GetStr('role', '')));
      R.Window := Trim(Args.GetStr('window', ''));
      R.HasText := Args.Has('text');
      R.Text := Args.GetStr('text', '');
      R.Index := Integer(Args.GetInt('index', 0));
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

function ScreenTreeText(const Nodes: TScreenNodes;
  const WindowFilter: string; MaxLines: Integer): string;
var
  SL: TStringList;
  I, Shown, Skipped: Integer;
  Open: Boolean;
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
      if Nodes[I].IsWindow then SL.Add(NodeLine(Nodes[I]))
      else SL.Add('  ' + NodeLine(Nodes[I]));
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
