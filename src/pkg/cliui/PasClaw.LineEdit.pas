unit PasClaw.LineEdit;

(*
  PasClaw.LineEdit - the terminal REPLs' line editor and input history.

  `pasclaw agent` and `pasclaw tui` (its line-mode REPL) read the prompt
  with this instead of a bare ReadLn, so the terminal gets what the web
  UI's composer has: Up / Down through what was typed before, and the
  usual editing keys.

    Left / Right, Home / End        move (Ctrl-B / Ctrl-F, Ctrl-A / Ctrl-E)
    Backspace / Delete              delete before / under the cursor
    Ctrl-U / Ctrl-K                 delete to the start / to the end
    Ctrl-W                          delete the word before the cursor
    Up / Down                       history (Ctrl-P / Ctrl-N)
    Enter                           submit
    Ctrl-D                          EOF on an empty line, else Delete
    Ctrl-C                          what it did before: the terminal is
                                    put back and SIGINT is raised (on
                                    Windows the console's Ctrl-C event)

  History: Up walks back from the newest entry, saving what was in the
  line as the draft; Down walks forward, and past the newest puts the
  draft back. Up at the oldest stays put. Any other key ends navigation
  (the recalled text stays, to be edited).

  It is kept in $PASCLAW_HOME/input_history, one entry per line, newest
  last, at most 500 entries, an entry never the same as the one before
  it. Newlines and backslashes in an entry are escaped (\n, \r, \\).
  The agent and the TUI share the file; each add re-reads it first, so
  two terminals open at once both keep what the other typed.

  Shape. TLineEditor is a pure state machine: feed it key events, read
  its text, cursor and a redraw string. It never touches the terminal,
  so lineedit_tests drives it without one. TKeyDecoder turns the POSIX
  byte stream (UTF-8 and ESC sequences) into those key events. Only
  ReadEditedLine knows about terminals: raw mode through termios on
  FPC/Unix, console input records on Windows. Anywhere else -- stdin not
  a terminal (a pipe, a test), a Windows console that cannot take VT
  sequences, Delphi on POSIX, DOS, FreePascalOS -- it is the plain
  Print(Prompt) + ReadLn it replaced, exactly.

  Ghost text. TLineEditor.Suggestion is shown dim after the cursor while
  the line is empty, and Tab or Right takes it into the line. The REPLs
  set it with SetNextLineSuggestion after a turn: the next-prompt guess
  (PasClaw.Agent.SuggestLocal). Enter on an empty line sends nothing and
  keeps the guess for the next prompt; LastLineSuggestion and
  LastLineTookSuggestion say afterwards whether one was shown and taken.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

const
  InputHistoryMax = 500;

type
  TCodePoints = array of Integer;

  TLineKeyKind = (lkNone, lkChar, lkEnter, lkLeft, lkRight, lkHome, lkEnd,
                  lkBackspace, lkDelete, lkUp, lkDown, lkTab,
                  lkKillToStart, lkKillToEnd, lkKillWord,
                  lkCtrlD, lkInterrupt, lkSuspend);

  TLineKey = record
    Kind: TLineKeyKind;
    CP: Integer;          { the character, for lkChar }
  end;

  TLineEditResult = (lerContinue, lerSubmit, lerEOF, lerInterrupt, lerSuspend);

  { The editing state. History is the caller's list (oldest first) and is
    only read here; adding a submitted line is AddHistoryEntry's job. }
  TLineEditor = class
  private
    FBuf: TCodePoints;
    FLen: Integer;
    FCursor: Integer;
    FHistory: TStrings;
    FHistIdx: Integer;      { -1: not navigating }
    FDraft: string;
    FPrompt: string;
    FSuggestion: string;
    FTook: Boolean;         { Tab / Right took the ghost into the line }
    FDone: Boolean;
    FScroll: Integer;       { first character drawn when the line is wider than the row }
    procedure SetText(const S: string);
    function GetText: string;
    procedure InsertCP(CP: Integer);
    procedure DeleteRange(AFrom, ACount: Integer);
    function GhostShown: Boolean;
    function GetNavigating: Boolean;
  public
    DimOn, DimOff: string;  { around the ghost text; default ESC[2m / ESC[0m }
    (* The terminal's width in cells; 0 = unknown (draw the whole line).
       A line wider than the row is never left to wrap -- a wrapped line
       cannot be redrawn from a carriage return -- it scrolls sideways
       instead, keeping the cursor in view. *)
    Width: Integer;
    constructor Create(AHistory: TStrings);
    { Start a new line: empty, not navigating, prompt as given. }
    procedure Start(const APrompt: string);
    function Feed(const Key: TLineKey): TLineEditResult;
    { Return to the start of the row and draw prompt + line (+ ghost),
      clear the rest of the row, put the cursor where it belongs. }
    function Render: string;
    property Text: string read GetText write SetText;
    { Cursor, in characters from the start of the line. }
    property Cursor: Integer read FCursor;
    property Navigating: Boolean read GetNavigating;
    property Suggestion: string read FSuggestion write FSuggestion;
    { Tab or Right took the ghost into this line. }
    property SuggestionTaken: Boolean read FTook;
    property Prompt: string read FPrompt;
  end;

  { POSIX input bytes to key events. Feed one byte; True when it completed
    a key. A lone ESC followed by anything that is not a sequence is
    dropped and the byte after it read as itself. }
  TKeyDecoder = record
    State: Integer;         { 0 plain, 1 after ESC, 2 in ESC [, 3 after ESC O, 4 in UTF-8 }
    Param: string;
    Utf8: string;
    Utf8Need: Integer;
    procedure Reset;
    function Feed(B: Byte; out Key: TLineKey): Boolean;
  end;

function MakeKey(Kind: TLineKeyKind; CP: Integer = 0): TLineKey;
function CharKey(CP: Integer): TLineKey;
{ The key a control character means (#1 Ctrl-A ... #127 DEL); lkNone if
  it means nothing here. }
function ControlKeyKind(Code: Integer): TLineKeyKind;

function StrToCodePoints(const S: string): TCodePoints;
function CodePointsToStr(const A: TCodePoints; AFrom, ACount: Integer): string;

{ History file lines: \ -> \\, LF -> \n, CR -> \r, and back. }
function EscapeHistoryEntry(const S: string): string;
function UnescapeHistoryEntry(const S: string): string;
{ Replace L with the file's entries (the last InputHistoryMax). A missing
  or unreadable file leaves L empty. }
procedure LoadHistoryFile(const Path: string; L: TStrings);
{ Add Entry: re-read Path first when given, skip an entry equal to the
  newest, keep the last InputHistoryMax, write Path back. Blank entries
  are not kept. A failed write is ignored -- history is a convenience. }
procedure AddHistoryEntry(L: TStrings; const Entry, Path: string);

{ Is stdin an interactive terminal the editor can drive? }
function InputIsTerminal: Boolean;

(* Print Prompt and read one line, edited, with HistoryPath's history
   (empty: no history kept). False at EOF (Ctrl-D on an empty line, or
   end of input). Not a terminal: Print(Prompt), then EOF / ReadLn as
   before, and nothing is written to the history. *)
function ReadEditedLine(const Prompt, HistoryPath: string; out Line: string): Boolean;

{ The ghost suggestion the next ReadEditedLine shows (empty: none): the
  next-prompt guess. Only a terminal shows it; a plain read drops it. }
procedure SetNextLineSuggestion(const S: string);
{ The ghost the last ReadEditedLine started with ('' when none was shown),
  and whether Tab / Right took it into the line. }
function LastLineSuggestion: string;
function LastLineTookSuggestion: Boolean;
(* A key is waiting to be read on an interactive stdin: the person has
   started typing. False when stdin is not a terminal, or it cannot tell. *)
function InputWaiting: Boolean;
(* Around a wait that watches for keys (InputWaiting): a terminal in its
   usual line mode reports nothing until Enter, so the wait could not see
   a key being typed. KeyWatchBegin takes it out of line mode -- echo and
   Ctrl-C as they were -- and KeyWatchEnd puts it back; keys typed in
   between stay queued for the next ReadEditedLine. A Ctrl-C during the
   watch puts the terminal back before the signal goes on. Nested or
   unpaired calls are harmless; both are no-ops off a Unix terminal. *)
procedure KeyWatchBegin;
procedure KeyWatchEnd;

implementation

uses
  PasClaw.Utils, PasClaw.CliUI
  {$IFDEF MSWINDOWS}
  , {$IFDEF FPC}Windows{$ELSE}Winapi.Windows{$ENDIF}
  {$ENDIF}
  {$IFDEF UNIX}
  , BaseUnix, TermIO
  {$ENDIF}
  ;

function MakeKey(Kind: TLineKeyKind; CP: Integer): TLineKey;
begin
  Result.Kind := Kind;
  Result.CP := CP;
end;

function CharKey(CP: Integer): TLineKey;
begin
  Result := MakeKey(lkChar, CP);
end;

function ControlKeyKind(Code: Integer): TLineKeyKind;
begin
  case Code of
    1:  Result := lkHome;        { Ctrl-A }
    2:  Result := lkLeft;        { Ctrl-B }
    3:  Result := lkInterrupt;   { Ctrl-C }
    4:  Result := lkCtrlD;
    5:  Result := lkEnd;         { Ctrl-E }
    6:  Result := lkRight;       { Ctrl-F }
    8, 127: Result := lkBackspace;
    9:  Result := lkTab;
    10, 13: Result := lkEnter;
    11: Result := lkKillToEnd;   { Ctrl-K }
    14: Result := lkDown;        { Ctrl-N }
    16: Result := lkUp;          { Ctrl-P }
    21: Result := lkKillToStart; { Ctrl-U }
    23: Result := lkKillWord;    { Ctrl-W }
    26: Result := lkSuspend;     { Ctrl-Z }
  else
    Result := lkNone;
  end;
end;

{ ---- code points <-> string (UTF-8 bytes on FPC, UTF-16 on Delphi) ---- }

function StrToCodePoints(const S: string): TCodePoints;
var
  i, n, L, CP: Integer;
  {$IFNDEF FPC}
  W2: Integer;
  {$ENDIF}
begin
  Result := nil;
  SetLength(Result, Length(S));
  n := 0;
  i := 1;
  while i <= Length(S) do
  begin
    {$IFDEF FPC}
    L := Utf8SeqLen(Byte(S[i]));
    if (L = 0) or (i + L - 1 > Length(S)) or
       not Utf8DecodeCodePoint(Copy(S, i, L), CP) then
    begin
      CP := $FFFD;
      L := 1;
    end;
    Inc(i, L);
    {$ELSE}
    CP := Ord(S[i]);
    L := 1;
    if (CP >= $D800) and (CP <= $DBFF) and (i < Length(S)) then
    begin
      W2 := Ord(S[i + 1]);
      if (W2 >= $DC00) and (W2 <= $DFFF) then
      begin
        CP := $10000 + ((CP - $D800) shl 10) + (W2 - $DC00);
        L := 2;
      end;
    end;
    Inc(i, L);
    {$ENDIF}
    Result[n] := CP;
    Inc(n);
  end;
  SetLength(Result, n);
end;

function CodePointToStr(CP: Integer): string;
begin
  {$IFDEF FPC}
  if CP < $80 then Result := Chr(CP)
  else if CP < $800 then
    Result := Chr($C0 or (CP shr 6)) + Chr($80 or (CP and $3F))
  else if CP < $10000 then
    Result := Chr($E0 or (CP shr 12)) + Chr($80 or ((CP shr 6) and $3F)) +
              Chr($80 or (CP and $3F))
  else
    Result := Chr($F0 or (CP shr 18)) + Chr($80 or ((CP shr 12) and $3F)) +
              Chr($80 or ((CP shr 6) and $3F)) + Chr($80 or (CP and $3F));
  {$ELSE}
  if CP < $10000 then Result := Char(CP)
  else
    Result := Char($D800 + ((CP - $10000) shr 10)) +
              Char($DC00 + ((CP - $10000) and $3FF));
  {$ENDIF}
end;

function CodePointsToStr(const A: TCodePoints; AFrom, ACount: Integer): string;
var
  i: Integer;
begin
  Result := '';
  if AFrom < 0 then AFrom := 0;
  if ACount > Length(A) - AFrom then ACount := Length(A) - AFrom;
  for i := AFrom to AFrom + ACount - 1 do Result := Result + CodePointToStr(A[i]);
  TagUTF8(Result);
end;

function CellsOf(const A: TCodePoints; AFrom, ACount: Integer): Integer;
var
  i: Integer;
begin
  Result := 0;
  if AFrom < 0 then AFrom := 0;
  if ACount > Length(A) - AFrom then ACount := Length(A) - AFrom;
  for i := AFrom to AFrom + ACount - 1 do Inc(Result, CodePointCellWidth(A[i]));
end;

{ ---- TLineEditor ---- }

constructor TLineEditor.Create(AHistory: TStrings);
begin
  inherited Create;
  FHistory := AHistory;
  DimOn := #27'[2m';
  DimOff := #27'[0m';
  Start('');
end;

procedure TLineEditor.Start(const APrompt: string);
begin
  FPrompt := APrompt;
  SetLength(FBuf, 0);
  FLen := 0;
  FCursor := 0;
  FHistIdx := -1;
  FDraft := '';
  FDone := False;
  FTook := False;
  FScroll := 0;
end;

function TLineEditor.GetNavigating: Boolean;
begin
  Result := FHistIdx <> -1;
end;

function TLineEditor.GetText: string;
begin
  Result := CodePointsToStr(FBuf, 0, FLen);
end;

procedure TLineEditor.SetText(const S: string);
begin
  FBuf := StrToCodePoints(S);
  FLen := Length(FBuf);
  FCursor := FLen;
end;

procedure TLineEditor.InsertCP(CP: Integer);
var
  i: Integer;
begin
  if FLen >= Length(FBuf) then SetLength(FBuf, FLen * 2 + 16);
  for i := FLen downto FCursor + 1 do FBuf[i] := FBuf[i - 1];
  FBuf[FCursor] := CP;
  Inc(FLen);
  Inc(FCursor);
end;

procedure TLineEditor.DeleteRange(AFrom, ACount: Integer);
var
  i: Integer;
begin
  if AFrom < 0 then begin Inc(ACount, AFrom); AFrom := 0; end;
  if AFrom + ACount > FLen then ACount := FLen - AFrom;
  if ACount <= 0 then Exit;
  for i := AFrom to FLen - ACount - 1 do FBuf[i] := FBuf[i + ACount];
  Dec(FLen, ACount);
  SetLength(FBuf, FLen);
  if FCursor > AFrom + ACount then Dec(FCursor, ACount)
  else if FCursor > AFrom then FCursor := AFrom;
end;

function TLineEditor.GhostShown: Boolean;
begin
  Result := (FLen = 0) and (FSuggestion <> '') and not FDone;
end;

function TLineEditor.Feed(const Key: TLineKey): TLineEditResult;
var
  Count, p: Integer;
begin
  Result := lerContinue;
  { History first: Up / Down step it, anything else ends navigation. }
  if Key.Kind = lkUp then
  begin
    if (FHistory = nil) or (FHistory.Count = 0) then Exit;
    Count := FHistory.Count;
    if FHistIdx = -1 then
    begin
      FDraft := GetText;
      FHistIdx := Count - 1;
    end
    else if FHistIdx > Count - 1 then FHistIdx := Count - 1
    else if FHistIdx > 0 then Dec(FHistIdx)
    else Exit;                                  { at the oldest: stay put }
    SetText(FHistory[FHistIdx]);
    Exit;
  end;
  if Key.Kind = lkDown then
  begin
    if FHistIdx = -1 then Exit;
    if (FHistory <> nil) and (FHistIdx < FHistory.Count - 1) then
    begin
      Inc(FHistIdx);
      SetText(FHistory[FHistIdx]);
    end
    else
    begin
      FHistIdx := -1;
      SetText(FDraft);
    end;
    Exit;
  end;
  if Key.Kind <> lkNone then FHistIdx := -1;

  case Key.Kind of
    lkChar:
      if Key.CP >= 32 then InsertCP(Key.CP);
    lkEnter:
      begin
        FDone := True;
        Result := lerSubmit;
      end;
    lkLeft:
      if FCursor > 0 then Dec(FCursor);
    lkRight:
      if GhostShown then begin SetText(FSuggestion); FTook := True; end
      else if FCursor < FLen then Inc(FCursor);
    lkTab:
      if GhostShown then begin SetText(FSuggestion); FTook := True; end;
    lkHome:
      FCursor := 0;
    lkEnd:
      FCursor := FLen;
    lkBackspace:
      if FCursor > 0 then DeleteRange(FCursor - 1, 1);
    lkDelete:
      DeleteRange(FCursor, 1);
    lkCtrlD:
      if FLen = 0 then
      begin
        FDone := True;
        Result := lerEOF;
      end
      else DeleteRange(FCursor, 1);
    lkKillToStart:
      DeleteRange(0, FCursor);
    lkKillToEnd:
      DeleteRange(FCursor, FLen - FCursor);
    lkKillWord:
      begin
        p := FCursor;
        while (p > 0) and (FBuf[p - 1] = 32) do Dec(p);
        while (p > 0) and (FBuf[p - 1] <> 32) do Dec(p);
        DeleteRange(p, FCursor - p);
      end;
    lkInterrupt:
      Result := lerInterrupt;
    lkSuspend:
      Result := lerSuspend;
  end;
end;

(* Cells the prompt takes on screen: its ANSI colour sequences take none. *)
function VisibleCells(const S: string): Integer;
var
  A: TCodePoints;
  i: Integer;
begin
  A := StrToCodePoints(S);
  Result := 0;
  i := 0;
  while i < Length(A) do
  begin
    if (A[i] = 27) and (i + 1 < Length(A)) and (A[i + 1] = Ord('[')) then
    begin
      Inc(i, 2);
      while (i < Length(A)) and not ((A[i] >= $40) and (A[i] <= $7E)) do Inc(i);
      Inc(i);
      Continue;
    end;
    Inc(Result, CodePointCellWidth(A[i]));
    Inc(i);
  end;
end;

function TLineEditor.Render: string;
var
  Back, Avail, Last: Integer;
  G: TCodePoints;
begin
  Avail := MaxInt;
  if Width > 0 then
  begin
    { one cell spare: writing the last column wraps some terminals }
    Avail := Width - VisibleCells(FPrompt) - 1;
    if Avail < 8 then Avail := 8;
  end;
  if FScroll > FCursor then FScroll := FCursor;
  if FScroll < 0 then FScroll := 0;
  while (FScroll < FCursor) and (CellsOf(FBuf, FScroll, FCursor - FScroll) >= Avail) do
    Inc(FScroll);
  if (FScroll > 0) and (CellsOf(FBuf, 0, FLen) < Avail) then FScroll := 0;
  { the characters after FScroll that fit }
  Last := FScroll;
  while (Last < FLen) and (CellsOf(FBuf, FScroll, Last - FScroll + 1) <= Avail) do Inc(Last);
  Result := #13 + FPrompt + CodePointsToStr(FBuf, FScroll, Last - FScroll);
  Back := CellsOf(FBuf, FCursor, Last - FCursor);
  if GhostShown then
  begin
    G := StrToCodePoints(FSuggestion);
    Last := 0;
    while (Last < Length(G)) and (CellsOf(G, 0, Last + 1) <= Avail) do Inc(Last);
    Result := Result + DimOn + CodePointsToStr(G, 0, Last) + DimOff;
    Inc(Back, CellsOf(G, 0, Last));
  end;
  Result := Result + #27'[K';
  if Back > 0 then Result := Result + #27'[' + IntToStr(Back) + 'D';
end;

{ ---- TKeyDecoder ---- }

procedure TKeyDecoder.Reset;
begin
  State := 0;
  Param := '';
  Utf8 := '';
  Utf8Need := 0;
end;

function TKeyDecoder.Feed(B: Byte; out Key: TLineKey): Boolean;
var
  CP, N: Integer;
begin
  Key := MakeKey(lkNone);
  Result := False;
  case State of
    1:  { after ESC }
      begin
        if B = Ord('[') then begin State := 2; Param := ''; Exit; end;
        if B = Ord('O') then begin State := 3; Exit; end;
        State := 0;      { Alt-<key> or a lone ESC: the key as itself }
      end;
    2:  { ESC [ params final }
      begin
        if (B >= Ord('0')) and (B <= Ord('9')) or (B = Ord(';')) then
        begin
          if Length(Param) < 16 then Param := Param + Chr(B);
          Exit;
        end;
        State := 0;
        case Chr(B) of
          'A': Key := MakeKey(lkUp);
          'B': Key := MakeKey(lkDown);
          'C': Key := MakeKey(lkRight);
          'D': Key := MakeKey(lkLeft);
          'H': Key := MakeKey(lkHome);
          'F': Key := MakeKey(lkEnd);
          '~':
            begin
              N := StrToIntDef(Copy(Param, 1, Pos(';', Param + ';') - 1), 0);
              case N of
                1, 7: Key := MakeKey(lkHome);
                3:    Key := MakeKey(lkDelete);
                4, 8: Key := MakeKey(lkEnd);
              end;
            end;
        end;
        Result := Key.Kind <> lkNone;
        Exit;
      end;
    3:  { ESC O x }
      begin
        State := 0;
        case Chr(B) of
          'A': Key := MakeKey(lkUp);
          'B': Key := MakeKey(lkDown);
          'C': Key := MakeKey(lkRight);
          'D': Key := MakeKey(lkLeft);
          'H': Key := MakeKey(lkHome);
          'F': Key := MakeKey(lkEnd);
        end;
        Result := Key.Kind <> lkNone;
        Exit;
      end;
    4:  { inside a UTF-8 sequence }
      begin
        if (B and $C0) = $80 then
        begin
          Utf8 := Utf8 + Chr(B);
          if Length(Utf8) < Utf8Need then Exit;
          State := 0;
          if not Utf8DecodeCodePoint(Utf8, CP) then CP := $FFFD;
          Key := CharKey(CP);
          Exit(True);
        end;
        State := 0;      { broken sequence: one replacement, then this byte }
        Key := CharKey($FFFD);
        { the byte itself is lost to keep the decoder simple }
        Exit(True);
      end;
  end;
  { plain }
  if B = 27 then begin State := 1; Exit; end;
  if (B < 32) or (B = 127) then
  begin
    Key := MakeKey(ControlKeyKind(B));
    Exit(Key.Kind <> lkNone);
  end;
  if B < $80 then begin Key := CharKey(B); Exit(True); end;
  N := Utf8SeqLen(B);
  if N < 2 then begin Key := CharKey($FFFD); Exit(True); end;
  Utf8 := Chr(B);
  Utf8Need := N;
  State := 4;
end;

{ ---- history file ---- }

function EscapeHistoryEntry(const S: string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 1 to Length(S) do
    case S[i] of
      '\': Result := Result + '\\';
      #10: Result := Result + '\n';
      #13: Result := Result + '\r';
    else
      Result := Result + S[i];
    end;
end;

function UnescapeHistoryEntry(const S: string): string;
var
  i: Integer;
begin
  Result := '';
  i := 1;
  while i <= Length(S) do
  begin
    if (S[i] = '\') and (i < Length(S)) then
    begin
      case S[i + 1] of
        'n': Result := Result + #10;
        'r': Result := Result + #13;
        '\': Result := Result + '\';
      else
        Result := Result + S[i] + S[i + 1];
      end;
      Inc(i, 2);
      Continue;
    end;
    Result := Result + S[i];
    Inc(i);
  end;
end;

procedure LoadHistoryFile(const Path: string; L: TStrings);
var
  Raw, Line: string;
  i, Start: Integer;
begin
  L.Clear;
  if (Path = '') or not FileExists(Path) then Exit;
  try
    Raw := ReadFileText(Path);
  except
    Exit;
  end;
  Start := 1;
  for i := 1 to Length(Raw) + 1 do
    if (i > Length(Raw)) or (Raw[i] = #10) then
    begin
      Line := Copy(Raw, Start, i - Start);
      if (Line <> '') and (Line[Length(Line)] = #13) then SetLength(Line, Length(Line) - 1);
      if Line <> '' then L.Add(UnescapeHistoryEntry(Line));
      Start := i + 1;
    end;
  while L.Count > InputHistoryMax do L.Delete(0);
end;

procedure AddHistoryEntry(L: TStrings; const Entry, Path: string);
var
  Body: string;
  i: Integer;
begin
  if Trim(Entry) = '' then Exit;
  if Path <> '' then LoadHistoryFile(Path, L);
  if (L.Count > 0) and (L[L.Count - 1] = Entry) then Exit;
  L.Add(Entry);
  while L.Count > InputHistoryMax do L.Delete(0);
  if Path = '' then Exit;
  Body := '';
  for i := 0 to L.Count - 1 do Body := Body + EscapeHistoryEntry(L[i]) + #10;
  try
    ForceDirectories(ExtractFileDir(Path));
    WriteFileTextAtomic(Path, Body);
  except
    { history is a convenience; a read-only home must not stop the REPL }
  end;
end;

{ ---- the terminal ---- }

var
  GHistory: TStringList = nil;
  GHistoryPath: string = '';
  GNextSuggestion: string = '';
  GLastSuggestion: string = '';
  GLastTook: Boolean = False;

procedure SetNextLineSuggestion(const S: string);
begin
  GNextSuggestion := S;
end;

function LastLineSuggestion: string;
begin
  Result := GLastSuggestion;
end;

function LastLineTookSuggestion: Boolean;
begin
  Result := GLastTook;
end;

{ A line is done: what its ghost was and whether it was taken. Enter on
  an empty line sends nothing, so an untaken guess waits for the next
  prompt, as the web UI's stays in its empty box. }
procedure NoteLineDone(Ed: TLineEditor; Submitted: Boolean);
begin
  GLastSuggestion := Ed.Suggestion;
  GLastTook := Ed.SuggestionTaken;
  if Submitted and (Trim(Ed.Text) = '') and not Ed.SuggestionTaken then
    GNextSuggestion := Ed.Suggestion;
end;

function PlainReadLine(const Prompt: string; out Line: string): Boolean;
begin
  { nothing shows a ghost here }
  GNextSuggestion := '';
  GLastSuggestion := '';
  GLastTook := False;
  Line := '';
  Print(Prompt);
  if EOF then Exit(False);
  ReadLn(Line);
  Result := True;
end;

function HistoryFor(const Path: string): TStringList;
begin
  if GHistory = nil then GHistory := TStringList.Create;
  if Path <> GHistoryPath then
  begin
    GHistoryPath := Path;
    LoadHistoryFile(Path, GHistory);
  end;
  Result := GHistory;
end;

{$IFDEF UNIX}
{$IFDEF FPC}
{$DEFINE LINEEDIT_TERM}
function InputIsTerminal: Boolean;
begin
  Result := IsATTY(0) = 1;
end;

function InputWaiting: Boolean;
var
  FDs: TFDSet;
  TV: TTimeVal;
begin
  Result := False;
  if not InputIsTerminal then Exit;
  fpFD_ZERO(FDs);
  fpFD_SET(0, FDs);
  TV.tv_sec := 0;
  TV.tv_usec := 0;
  Result := fpSelect(1, @FDs, nil, nil, @TV) > 0;
end;

var
  GWatchOld: TermIOS;
  GWatching: Boolean = False;
  GWatchPrevInt: SigActionRec;

procedure WatchSigInt(Sig: cint); cdecl;
begin
  { the terminal as it was, then the signal as it would have been }
  if GWatching then tcsetattr(0, TCSANOW, GWatchOld);
  GWatching := False;
  fpSigAction(SIGINT, @GWatchPrevInt, nil);
  fpKill(fpGetPid, SIGINT);
end;

procedure KeyWatchBegin;
var
  T: TermIOS;
  Act: SigActionRec;
begin
  if GWatching or not InputIsTerminal or (tcgetattr(0, GWatchOld) <> 0) then Exit;
  T := GWatchOld;
  T.c_lflag := T.c_lflag and not ICANON;
  T.c_cc[VMIN] := 1;
  T.c_cc[VTIME] := 0;
  FillChar(Act, SizeOf(Act), 0);
  Act.sa_handler := SigActionHandler(@WatchSigInt);
  fpSigAction(SIGINT, @Act, @GWatchPrevInt);
  GWatching := True;
  tcsetattr(0, TCSANOW, T);
end;

procedure KeyWatchEnd;
begin
  if not GWatching then Exit;
  GWatching := False;
  tcsetattr(0, TCSANOW, GWatchOld);
  fpSigAction(SIGINT, @GWatchPrevInt, nil);
end;

function TerminalColumns: Integer;
var
  WS: TWinSize;
begin
  Result := 0;
  if (fpIOCtl(1, TIOCGWINSZ, @WS) = 0) and (WS.ws_col > 0) then Result := WS.ws_col;
end;

procedure MakeRaw(var T: TermIOS);
begin
  T.c_lflag := T.c_lflag and not (ICANON or ECHO or ISIG or IEXTEN);
  T.c_iflag := T.c_iflag and not (IXON or ICRNL or INLCR);
  T.c_cc[VMIN] := 1;
  T.c_cc[VTIME] := 0;
end;

function ReadEditedLine(const Prompt, HistoryPath: string; out Line: string): Boolean;
var
  Old, Raw: TermIOS;
  Ed: TLineEditor;
  Dec_: TKeyDecoder;
  Key: TLineKey;
  B: Byte;
  R: TLineEditResult;
begin
  Line := '';
  if not InputIsTerminal or (tcgetattr(0, Old) <> 0) then
    Exit(PlainReadLine(Prompt, Line));
  Raw := Old;
  MakeRaw(Raw);
  Ed := TLineEditor.Create(HistoryFor(HistoryPath));
  try
    Ed.DimOn := Ansi.Dim;
    Ed.DimOff := Ansi.Reset;
    Ed.Start(Prompt);
    Ed.Width := TerminalColumns;
    Ed.Suggestion := GNextSuggestion;
    GNextSuggestion := '';
    GLastSuggestion := Ed.Suggestion;
    GLastTook := False;
    Dec_.Reset;
    tcsetattr(0, TCSANOW, Raw);
    try
      Print(Ed.Render);
      Result := True;
      while True do
      begin
        if fpRead(0, B, 1) <> 1 then
        begin
          Result := False;
          Break;
        end;
        if not Dec_.Feed(B, Key) then Continue;
        R := Ed.Feed(Key);
        Print(Ed.Render);
        case R of
          lerSubmit: Break;
          lerEOF: begin Result := False; Break; end;
          lerInterrupt:
            begin
              { Ctrl-C did what it always did: the terminal back first,
                then the signal. If something catches it and returns, the
                line is abandoned. }
              tcsetattr(0, TCSANOW, Old);
              PrintLn('^C');
              fpKill(fpGetPid, SIGINT);
              Ed.Text := '';
              Exit(True);
            end;
          lerSuspend:
            begin
              tcsetattr(0, TCSANOW, Old);
              PrintLn;
              fpKill(fpGetPid, SIGTSTP);
              tcsetattr(0, TCSANOW, Raw);
              Print(Ed.Render);
            end;
        end;
      end;
    finally
      tcsetattr(0, TCSANOW, Old);
    end;
    PrintLn;
    NoteLineDone(Ed, Result);
    if Result then
    begin
      Line := Ed.Text;
      AddHistoryEntry(GHistory, Trim(Line), HistoryPath);
    end;
  finally
    Ed.Free;
  end;
end;
{$ENDIF}
{$ENDIF}

{$IFDEF MSWINDOWS}
{$DEFINE LINEEDIT_TERM}
function InputIsTerminal: Boolean;
var
  Mode: DWORD;
begin
  Result := GetConsoleMode(GetStdHandle(STD_INPUT_HANDLE), Mode);
end;

{ a key pressed and not read yet; focus, mouse and key-up records are not }
procedure KeyWatchBegin;
begin
end;

procedure KeyWatchEnd;
begin
end;

function InputWaiting: Boolean;
var
  H: THandle;
  Recs: array[0..31] of TInputRecord;
  N: DWORD;
  i: Integer;
begin
  Result := False;
  if not InputIsTerminal then Exit;
  H := GetStdHandle(STD_INPUT_HANDLE);
  N := 0;
  if not PeekConsoleInput(H, Recs[0], Length(Recs), N) then Exit;
  for i := 0 to Integer(N) - 1 do
    if (Recs[i].EventType = KEY_EVENT) and Recs[i].Event.KeyEvent.bKeyDown then
      Exit(True);
end;

{ The redraw is VT sequences: a console that will not take them (before
  Windows 10) keeps the plain read. }
function ConsoleTakesVT: Boolean;
const
  VT = $0004;   { ENABLE_VIRTUAL_TERMINAL_PROCESSING }
var
  H: THandle;
  Mode: DWORD;
begin
  H := GetStdHandle(STD_OUTPUT_HANDLE);
  if (H = INVALID_HANDLE_VALUE) or not GetConsoleMode(H, Mode) then Exit(False);
  if (Mode and VT) <> 0 then Exit(True);
  Result := SetConsoleMode(H, Mode or VT);
end;

function WinKey(const K: TKeyEventRecord; var HighSurrogate: Integer; out Key: TLineKey): Boolean;
var
  C: Integer;
begin
  Key := MakeKey(lkNone);
  case K.wVirtualKeyCode of
    VK_LEFT:   Key := MakeKey(lkLeft);
    VK_RIGHT:  Key := MakeKey(lkRight);
    VK_UP:     Key := MakeKey(lkUp);
    VK_DOWN:   Key := MakeKey(lkDown);
    VK_HOME:   Key := MakeKey(lkHome);
    VK_END:    Key := MakeKey(lkEnd);
    VK_DELETE: Key := MakeKey(lkDelete);
  end;
  if Key.Kind <> lkNone then Exit(True);
  C := Ord(K.UnicodeChar);
  if C = 0 then Exit(False);
  if (C >= $D800) and (C <= $DBFF) then begin HighSurrogate := C; Exit(False); end;
  if (C >= $DC00) and (C <= $DFFF) and (HighSurrogate <> 0) then
  begin
    C := $10000 + ((HighSurrogate - $D800) shl 10) + (C - $DC00);
    HighSurrogate := 0;
    Key := CharKey(C);
    Exit(True);
  end;
  HighSurrogate := 0;
  if (C < 32) or (C = 127) then Key := MakeKey(ControlKeyKind(C))
  else Key := CharKey(C);
  Result := Key.Kind <> lkNone;
end;

function ReadEditedLine(const Prompt, HistoryPath: string; out Line: string): Boolean;
var
  H: THandle;
  OldMode: DWORD;
  Rec: TInputRecord;
  N: DWORD;
  Ed: TLineEditor;
  Key: TLineKey;
  R: TLineEditResult;
  HighS, Rep: Integer;
  Stop: Boolean;
  SBI: TConsoleScreenBufferInfo;
begin
  Line := '';
  H := GetStdHandle(STD_INPUT_HANDLE);
  if (H = INVALID_HANDLE_VALUE) or not GetConsoleMode(H, OldMode) or not ConsoleTakesVT then
    Exit(PlainReadLine(Prompt, Line));
  Ed := TLineEditor.Create(HistoryFor(HistoryPath));
  try
    Ed.DimOn := Ansi.Dim;
    Ed.DimOff := Ansi.Reset;
    Ed.Start(Prompt);
    if GetConsoleScreenBufferInfo(GetStdHandle(STD_OUTPUT_HANDLE), SBI) then
      Ed.Width := SBI.srWindow.Right - SBI.srWindow.Left + 1;
    Ed.Suggestion := GNextSuggestion;
    GNextSuggestion := '';
    GLastSuggestion := Ed.Suggestion;
    GLastTook := False;
    HighS := 0;
    { No line input, no echo, and Ctrl-C as a key, so the console mode is
      put back before the Ctrl-C event goes out. }
    SetConsoleMode(H, OldMode and not DWORD(ENABLE_LINE_INPUT or ENABLE_ECHO_INPUT or
                                             ENABLE_PROCESSED_INPUT));
    Result := True;
    Stop := False;
    try
      Print(Ed.Render);
      while not Stop do
      begin
        {$IFDEF FPC}
        if not ReadConsoleInputW(H, @Rec, 1, @N) or (N = 0) then
        {$ELSE}
        if not ReadConsoleInputW(H, Rec, 1, N) or (N = 0) then
        {$ENDIF}
        begin
          Result := False;
          Break;
        end;
        if (Rec.EventType <> KEY_EVENT) or not Rec.Event.KeyEvent.bKeyDown then Continue;
        if not WinKey(Rec.Event.KeyEvent, HighS, Key) then Continue;
        Rep := Rec.Event.KeyEvent.wRepeatCount;
        if Rep < 1 then Rep := 1;
        while (Rep > 0) and not Stop do
        begin
          Dec(Rep);
          R := Ed.Feed(Key);
          case R of
            lerSubmit: Stop := True;
            lerEOF: begin Result := False; Stop := True; end;
            lerInterrupt:
              begin
                Print(Ed.Render);
                SetConsoleMode(H, OldMode);
                PrintLn('^C');
                GenerateConsoleCtrlEvent(CTRL_C_EVENT, 0);
                Ed.Text := '';
                Exit(True);
              end;
          end;
        end;
        Print(Ed.Render);
      end;
    finally
      SetConsoleMode(H, OldMode);
    end;
    PrintLn;
    NoteLineDone(Ed, Result);
    if Result then
    begin
      Line := Ed.Text;
      AddHistoryEntry(GHistory, Trim(Line), HistoryPath);
    end;
  finally
    Ed.Free;
  end;
end;
{$ENDIF}

{$IFNDEF LINEEDIT_TERM}
{ Delphi on POSIX, DOS, FreePascalOS: the plain read it always was. }
function InputIsTerminal: Boolean;
begin
  Result := False;
end;

procedure KeyWatchBegin;
begin
end;

procedure KeyWatchEnd;
begin
end;

function InputWaiting: Boolean;
begin
  Result := False;
end;

function ReadEditedLine(const Prompt, HistoryPath: string; out Line: string): Boolean;
begin
  Result := PlainReadLine(Prompt, Line);
end;
{$ENDIF}

initialization

finalization
  FreeAndNil(GHistory);

end.
