(*
  PasClaw.Client.Desk -- the parts of the FMX desktop that are not FMX.

  Three things the desktop used to decide inline, in code no test could
  reach, and got wrong:

    Tool lines in a chat. The gateway weaves one short line per tool call
      and one per result into a streamed reply (FormatToolCallLine and
      FormatToolResultLine in PasClaw.Gateway.ToolView), and stores the
      same lines with a session's messages. They are what a transcript
      shows -- live, settled, and reopened -- never the call's arguments
      as JSON. DeskLiveText is the live view, DeskReplyParts the settled
      reply, DeskHistoryParts a stored conversation.

    Where a window goes. DeskClampBox keeps a remembered position on the
      desktop there is now; DeskBoxToText / DeskBoxFromText are how an
      app window's place is kept in desktop.ini.

    Esc pressed twice. DeskEscTwice is the rule: two presses within a
      second.

  No FMX and no forms, so it builds with Free Pascal too and has a test
  (src/tests/client_desk_tests.pas).
*)
unit PasClaw.Client.Desk;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

type
  TDeskLineKind = (dlText, dlTool, dlToolErr);

  (* A piece of a transcript. Role is what the desktop files a turn
     under: 'user', 'assistant', 'tool' (a tool call or what came back)
     or 'toolerr' (a call that failed). *)
  TDeskPart = record
    Kind: TDeskLineKind;
    Role: string;
    Text: string;
  end;
  TDeskParts = array of TDeskPart;

  { A window's place: left, top, width, height, in desktop pixels. }
  TDeskBox = record
    X, Y, W, H: Integer;
  end;

(* One line of a reply as the desktop shows it. A gateway tool line
   becomes "* name(args)" for a call, the result indented under it, and
   "! ..." for a call that failed; Kind says which. Any other line is
   returned as it is, as dlText. *)
function DeskToolLine(const Line: string; out Kind: TDeskLineKind): string;

(* A piece of a streamed reply for the live view: the same text with each
   tool line in it replaced by DeskToolLine's, indented as the live view
   indents tool lines. Pieces arrive whole lines at a time where tools
   are concerned (the gateway writes each tool line as one piece). *)
function DeskLiveText(const Chunk: string): string;

(* A finished reply, in order: runs of the assistant's own text (role
   'assistant'), and each tool line on its own ('tool' or 'toolerr').
   Blank runs of text are dropped. *)
function DeskReplyParts(const Reply: string): TDeskParts;

(* A stored conversation (the messages array of GET /v1/sessions/<id>),
   in order: what the person said, what the assistant said, and between
   them a line for every tool call and every result -- the gateway's own
   short line when the message carries one, else the call's name and its
   short arguments. System messages are left out. *)
function DeskHistoryParts(const MessagesJSON: string): TDeskParts;

(* A tool call in one line when the gateway sent no line for it:
   name(key=value, ...), short plain values only, at most 120 characters
   of arguments. Never the raw JSON. *)
function DeskToolCallBrief(const Name, ArgsJSON: string): string;

(* Box moved and shrunk to lie inside Area: no larger than it, no smaller
   than MinW x MinH (unless the area is), and wholly on it. An area with
   no size (not laid out yet) leaves the box alone. *)
function DeskClampBox(const Box, Area: TDeskBox; MinW, MinH: Integer): TDeskBox;
function DeskBox(X, Y, W, H: Integer): TDeskBox;
{ "x,y,w,h", and back. False for anything else, or a box with no size. }
function DeskBoxToText(const B: TDeskBox): string;
function DeskBoxFromText(const S: string; out B: TDeskBox): Boolean;

(* Has a window been moved or resized, and left there? Layout is the
   desktop's layout document as it is now, Seen what it was a moment ago
   (the last look) and Saved what was last saved. True when the same
   windows are open as were saved, some number in the document differs
   from the saved one, and nothing has changed since the last look -- a
   drag still under way is not saved at every step, and windows opening
   or closing are not this function's to report (an empty desktop while
   a workspace is being switched must never be saved as its layout). *)
function DeskLayoutMoved(const Layout, Seen, Saved: string): Boolean;

(* Esc pressed, at NowTick (milliseconds, any clock that only goes
   forward): True when it is the second press within a second. LastTick
   is the caller's, 0 to start with. *)
function DeskEscTwice(var LastTick: Cardinal; NowTick: Cardinal): Boolean;

implementation

uses
  PasClaw.JSON;

const
  {$IFDEF FPC}
  GLYPH_CALL   = #$E2#$8F#$BA;      { U+23FA, UTF-8 }
  GLYPH_RESULT = #$E2#$8E#$BF;      { U+23BF }
  GLYPH_ERROR  = #$E2#$9C#$97;      { U+2717 }
  {$ELSE}
  GLYPH_CALL   = #$23FA;
  GLYPH_RESULT = #$23BF;
  GLYPH_ERROR  = #$2717;
  {$ENDIF}
  LIVE_INDENT  = '  ';

function StartsWith(const S, Head: string): Boolean;
begin
  Result := (Head <> '') and (Copy(S, 1, Length(Head)) = Head);
end;

function DeskToolLine(const Line: string; out Kind: TDeskLineKind): string;
var
  T: string;
begin
  Kind := dlText;
  Result := Line;
  T := TrimLeft(Line);
  if StartsWith(T, GLYPH_CALL) then
  begin
    Kind := dlTool;
    Result := '* ' + Trim(Copy(T, Length(GLYPH_CALL) + 1, MaxInt));
  end
  else if StartsWith(T, GLYPH_RESULT) then
  begin
    T := Trim(Copy(T, Length(GLYPH_RESULT) + 1, MaxInt));
    if StartsWith(T, GLYPH_ERROR) then
    begin
      Kind := dlToolErr;
      Result := '  ! ' + Trim(Copy(T, Length(GLYPH_ERROR) + 1, MaxInt));
    end
    else
    begin
      Kind := dlTool;
      Result := '  ' + T;
    end;
  end;
end;

{ S cut at its line feeds, each piece without its line feed; a text that
  ends in one has an empty last piece. Carriage returns are dropped. }
function CutLines(const S: string): TStringList;
var
  I, From: Integer;
  T: string;
begin
  Result := TStringList.Create;
  T := StringReplace(S, #13, '', [rfReplaceAll]);
  From := 1;
  for I := 1 to Length(T) do
    if T[I] = #10 then
    begin
      Result.Add(Copy(T, From, I - From));
      From := I + 1;
    end;
  Result.Add(Copy(T, From, MaxInt));
end;

function DeskLiveText(const Chunk: string): string;
var
  L: TStringList;
  I: Integer;
  Kind: TDeskLineKind;
  Line: string;
begin
  { the common piece: words of the reply, nothing to look at }
  if (Pos(GLYPH_CALL, Chunk) = 0) and (Pos(GLYPH_RESULT, Chunk) = 0) then
    Exit(Chunk);
  Result := '';
  L := CutLines(Chunk);
  try
    for I := 0 to L.Count - 1 do
    begin
      Line := DeskToolLine(L[I], Kind);
      if Kind <> dlText then Line := LIVE_INDENT + Line;
      if I > 0 then Result := Result + #10;
      Result := Result + Line;
    end;
  finally
    L.Free;
  end;
end;

procedure AddPart(var Parts: TDeskParts; Kind: TDeskLineKind; const Role, Text: string);
var
  N: Integer;
begin
  N := Length(Parts);
  SetLength(Parts, N + 1);
  Parts[N].Kind := Kind;
  Parts[N].Role := Role;
  Parts[N].Text := Text;
end;

procedure AddReplyParts(var Parts: TDeskParts; const Reply: string);
var
  L: TStringList;
  I: Integer;
  Kind: TDeskLineKind;
  Line, Run: string;

  procedure Flush;
  begin
    if Trim(Run) <> '' then AddPart(Parts, dlText, 'assistant', Trim(Run));
    Run := '';
  end;

begin
  Run := '';
  L := CutLines(Reply);
  try
    for I := 0 to L.Count - 1 do
    begin
      Line := DeskToolLine(L[I], Kind);
      if Kind = dlText then
      begin
        if Run <> '' then Run := Run + #10;
        Run := Run + Line;
        Continue;
      end;
      Flush;
      if Kind = dlToolErr then AddPart(Parts, Kind, 'toolerr', Line)
      else AddPart(Parts, Kind, 'tool', Line);
    end;
    Flush;
  finally
    L.Free;
  end;
end;

function DeskReplyParts(const Reply: string): TDeskParts;
begin
  Result := nil;
  AddReplyParts(Result, Reply);
end;

function OneLine(const S: string): string;
var
  I: Integer;
begin
  Result := S;
  for I := 1 to Length(Result) do
    if CharInSet(Result[I], [#9, #10, #13]) then Result[I] := ' ';
  Result := Trim(Result);
  while Pos('  ', Result) > 0 do
    Result := StringReplace(Result, '  ', ' ', [rfReplaceAll]);
end;

function DeskToolCallBrief(const Name, ArgsJSON: string): string;
const
  ArgsMax = 120;
  ValueMax = 48;
var
  Obj: TJsonObject;
  Keys: TStringList;
  I: Integer;
  Raw, V, A: string;
begin
  A := '';
  Obj := nil;
  try
    Obj := TJsonObject.Parse(ArgsJSON);
  except
    Obj := nil;
  end;
  if Obj <> nil then
  try
    Keys := Obj.Keys;
    try
      for I := 0 to Keys.Count - 1 do
      begin
        Raw := Trim(Obj.GetRaw(Keys[I], ''));
        if Raw = '' then Continue;
        (* an object or a list is left out: its JSON is what this line is
           for not showing *)
        if CharInSet(Raw[1], ['{', '[']) then Continue;
        if Raw[1] = '"' then
        begin
          V := Obj.GetStr(Keys[I], '');
          { a long or many-lined value (a script, a file's content) too }
          if (Length(V) > ValueMax) or (Pos(#10, V) > 0) then Continue;
        end
        else
          V := Raw;
        if A <> '' then A := A + ', ';
        A := A + Keys[I] + '=' + OneLine(V);
      end;
    finally
      Keys.Free;
    end;
  finally
    Obj.Free;
  end;
  if Length(A) > ArgsMax then A := Copy(A, 1, ArgsMax - 3) + '...';
  Result := Name + '(' + A + ')';
end;

function DeskHistoryParts(const MessagesJSON: string): TDeskParts;
var
  Root, Item, Call: TJsonObject;
  Arr, Calls: TJsonArray;
  I, J: Integer;
  Role, Content, Line: string;
  Kind: TDeskLineKind;
begin
  Result := nil;
  if Trim(MessagesJSON) = '' then Exit;
  Root := nil;
  try
    { the parser's entry point is an object, so wrap the array in one }
    Root := TJsonObject.Parse('{"m":' + MessagesJSON + '}');
  except
    Root := nil;
  end;
  if Root = nil then Exit;
  Arr := nil;
  try
    Arr := Root.ChildArray('m');
    if Arr = nil then Exit;
    for I := 0 to Arr.Count - 1 do
    begin
      Item := Arr.ItemObject(I);
      if Item = nil then Continue;
      try
        Role := Item.GetStr('role', '');
        Content := '';
        try
          Content := Item.GetStr('content', '');
        except
          Content := '';      { content in parts: nothing a line can show }
        end;
        if Role = 'user' then
        begin
          if Trim(Content) <> '' then AddPart(Result, dlText, 'user', Content);
        end
        else if Role = 'assistant' then
        begin
          { what it said, then what it asked for }
          AddReplyParts(Result, Content);
          Calls := Item.ChildArray('tool_calls');
          if Calls <> nil then
          try
            for J := 0 to Calls.Count - 1 do
            begin
              Call := Calls.ItemObject(J);
              if Call = nil then Continue;
              try
                Line := DeskToolLine(Call.GetStr('line', ''), Kind);
                if Kind = dlText then
                  Line := '* ' + DeskToolCallBrief(Call.GetStr('name', 'tool'),
                    Call.GetStr('args', Call.GetStr('arguments', '')));
                AddPart(Result, dlTool, 'tool', Line);
              finally
                Call.Free;
              end;
            end;
          finally
            Calls.Free;
          end;
        end
        else if Role = 'tool' then
        begin
          Line := DeskToolLine(Item.GetStr('line', ''), Kind);
          if Kind = dlText then
          begin
            { no line from the gateway: the first of it, on one line }
            Line := OneLine(Content);
            if Length(Line) > 100 then Line := Copy(Line, 1, 97) + '...';
            if Line = '' then Continue;
            Line := '  ' + Line;
            Kind := dlTool;
          end;
          if Kind = dlToolErr then AddPart(Result, Kind, 'toolerr', Line)
          else AddPart(Result, Kind, 'tool', Line);
        end;
      finally
        Item.Free;
      end;
    end;
  finally
    Arr.Free;
    Root.Free;
  end;
end;

{ ---- where a window goes ---- }

function DeskBox(X, Y, W, H: Integer): TDeskBox;
begin
  Result.X := X;
  Result.Y := Y;
  Result.W := W;
  Result.H := H;
end;

function DeskClampBox(const Box, Area: TDeskBox; MinW, MinH: Integer): TDeskBox;
begin
  Result := Box;
  if (Area.W <= 0) or (Area.H <= 0) then Exit;
  if Result.W < MinW then Result.W := MinW;
  if Result.H < MinH then Result.H := MinH;
  if Result.W > Area.W then Result.W := Area.W;
  if Result.H > Area.H then Result.H := Area.H;
  if Result.X + Result.W > Area.X + Area.W then Result.X := Area.X + Area.W - Result.W;
  if Result.Y + Result.H > Area.Y + Area.H then Result.Y := Area.Y + Area.H - Result.H;
  if Result.X < Area.X then Result.X := Area.X;
  if Result.Y < Area.Y then Result.Y := Area.Y;
end;

function DeskBoxToText(const B: TDeskBox): string;
begin
  Result := Format('%d,%d,%d,%d', [B.X, B.Y, B.W, B.H]);
end;

function DeskBoxFromText(const S: string; out B: TDeskBox): Boolean;
var
  L: TStringList;
  V: array[0..3] of Integer;
  I: Integer;
begin
  Result := False;
  B := DeskBox(0, 0, 0, 0);
  L := TStringList.Create;
  try
    L.StrictDelimiter := True;
    L.Delimiter := ',';
    L.DelimitedText := Trim(S);
    if L.Count <> 4 then Exit;
    for I := 0 to 3 do
      if not TryStrToInt(Trim(L[I]), V[I]) then Exit;
  finally
    L.Free;
  end;
  if (V[2] <= 0) or (V[3] <= 0) then Exit;
  B := DeskBox(V[0], V[1], V[2], V[3]);
  Result := True;
end;

{ A layout with its digits taken out: which windows, not where. }
function LayoutShape(const S: string): string;
var
  I, N: Integer;
begin
  SetLength(Result, Length(S));
  N := 0;
  for I := 1 to Length(S) do
    if not CharInSet(S[I], ['0'..'9', '-']) then
    begin
      Inc(N);
      Result[N] := S[I];
    end;
  SetLength(Result, N);
end;

function DeskLayoutMoved(const Layout, Seen, Saved: string): Boolean;
begin
  Result := (Layout <> '') and (Saved <> '') and (Layout = Seen) and
            (Layout <> Saved) and (LayoutShape(Layout) = LayoutShape(Saved));
end;

{ ---- Esc, twice ---- }

function DeskEscTwice(var LastTick: Cardinal; NowTick: Cardinal): Boolean;
var
  Since: Cardinal;
begin
  { 0 means "no press yet", so a press that lands on tick 0 is told as 1 }
  if NowTick = 0 then NowTick := 1;
  { the tick wraps (49 days): the distance is counted round the wrap }
  if NowTick >= LastTick then Since := NowTick - LastTick
  else Since := (High(Cardinal) - LastTick) + NowTick + 1;
  Result := (LastTick <> 0) and (Since < 1000);
  if Result then LastTick := 0
  else LastTick := NowTick;
end;

end.
