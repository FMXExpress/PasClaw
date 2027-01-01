program lineedit_tests;
(*
  PasClaw.LineEdit -- the terminal REPLs' line editor, without a terminal.

    TLineEditor   keys in, text / cursor / redraw out: editing keys,
                  Up / Down history (draft kept and put back, the oldest
                  stays put, another key ends navigation), Enter, Ctrl-D,
                  Ctrl-C, and the ghost-suggestion hook (shown dim while
                  the line is empty, taken with Tab or Right).
    TKeyDecoder   POSIX bytes to keys: ESC [ / ESC O sequences, control
                  characters, UTF-8.
    history file  escaping, de-duplication against the previous entry,
                  the 500-entry cap, a second writer's entries kept.
    TComposerHistory (PasClaw.Client.InputHistory) the native composers'
                  rules: a multi-line draft keeps its arrows, a recalled
                  multi-line entry steps only on its first / last line,
                  the draft comes back; HistoryEntryOf drops attachments.

  Under FPC `string` is UTF-8 bytes, so non-ASCII literals are written as
  byte escapes.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, Classes, PasClaw.Utils, PasClaw.LineEdit, PasClaw.Client.InputHistory;

var
  Failures: Integer = 0;

procedure Check(Cond: Boolean; const What: string);
begin
  if Cond then WriteLn('  ok: ', What)
  else
  begin
    WriteLn('FAIL: ', What);
    Inc(Failures);
  end;
end;

procedure Eq(const Got, Want, What: string);
begin
  if Got = Want then WriteLn('  ok: ', What)
  else
  begin
    WriteLn('FAIL: ', What, ': got "', Got, '", want "', Want, '"');
    Inc(Failures);
  end;
end;

procedure TypeStr(E: TLineEditor; const S: string);
var
  i: Integer;
begin
  for i := 1 to Length(S) do E.Feed(CharKey(Ord(S[i])));
end;

function K(Kind: TLineKeyKind): TLineKey;
begin
  Result := MakeKey(Kind);
end;

function Ctl(C: Char): TLineKey;
begin
  Result := MakeKey(ControlKeyKind(Ord(UpCase(C)) - 64));
end;

procedure TestEditing;
var
  E: TLineEditor;
begin
  WriteLn('-- editing');
  E := TLineEditor.Create(nil);
  try
    E.Start('> ');
    TypeStr(E, 'hello world');
    Eq(E.Text, 'hello world', 'typed text');
    Check(E.Cursor = 11, 'cursor at the end');
    E.Feed(K(lkLeft)); E.Feed(K(lkLeft));
    Check(E.Cursor = 9, 'Left moves back');
    E.Feed(K(lkBackspace));
    Eq(E.Text, 'hello wold', 'Backspace deletes before the cursor');
    E.Feed(K(lkDelete));
    Eq(E.Text, 'hello wod', 'Delete deletes under the cursor');
    E.Feed(Ctl('A'));
    Check(E.Cursor = 0, 'Ctrl-A goes to the start');
    TypeStr(E, '>');
    Eq(E.Text, '>hello wod', 'typing inserts at the cursor');
    E.Feed(Ctl('E'));
    Check(E.Cursor = 10, 'Ctrl-E goes to the end');
    E.Feed(K(lkHome)); E.Feed(K(lkRight)); E.Feed(K(lkRight));
    Check(E.Cursor = 2, 'Home then Right');
    E.Feed(Ctl('K'));
    Eq(E.Text, '>h', 'Ctrl-K deletes to the end');
    E.Feed(K(lkEnd));
    TypeStr(E, 'i there  ');
    E.Feed(Ctl('W'));
    Eq(E.Text, '>hi ', 'Ctrl-W deletes the word before the cursor (and the spaces after it)');
    E.Feed(K(lkLeft));
    E.Feed(Ctl('U'));
    Eq(E.Text, ' ', 'Ctrl-U deletes to the start');
    Check(E.Cursor = 0, '...and leaves the cursor at the start');
    E.Feed(K(lkLeft));
    Check(E.Cursor = 0, 'Left at the start stays');
    E.Feed(K(lkBackspace));
    Eq(E.Text, ' ', 'Backspace at the start does nothing');

    Check(E.Feed(Ctl('D')) = lerContinue, 'Ctrl-D on a non-empty line is not EOF');
    Eq(E.Text, '', '...it deletes under the cursor');
    Check(E.Feed(Ctl('D')) = lerEOF, 'Ctrl-D on an empty line is EOF');

    E.Start('> ');
    TypeStr(E, 'go');
    Check(E.Feed(Ctl('M')) = lerSubmit, 'Enter (CR) submits');
    Eq(E.Text, 'go', '...with the line');
    Check(ControlKeyKind(10) = lkEnter, 'LF is Enter too');
    Check(E.Feed(Ctl('C')) = lerInterrupt, 'Ctrl-C reports an interrupt');
    Check(ControlKeyKind(127) = lkBackspace, 'DEL is Backspace');

    E.Start('> ');
    E.Feed(CharKey($E9));
    E.Feed(CharKey($4F60));
    Eq(E.Text, #$C3#$A9#$E4#$BD#$A0, 'non-ASCII characters go in as UTF-8');
    E.Feed(K(lkLeft));
    Check(E.Cursor = 1, 'the cursor moves by character, not byte');
    Check(Pos(#27'[2D', E.Render) > 0, 'a wide character after the cursor is two cells back');
    E.Feed(K(lkBackspace));
    Eq(E.Text, #$E4#$BD#$A0, 'Backspace removes a whole character');
  finally
    E.Free;
  end;
end;

procedure TestHistory;
var
  E: TLineEditor;
  H: TStringList;
begin
  WriteLn('-- history');
  H := TStringList.Create;
  E := TLineEditor.Create(H);
  try
    E.Start('> ');
    E.Feed(K(lkUp));
    Eq(E.Text, '', 'Up with no history does nothing');
    H.Add('first');
    H.Add('second');
    H.Add('third');
    E.Start('> ');
    TypeStr(E, 'draft');
    E.Feed(K(lkUp));
    Eq(E.Text, 'third', 'Up recalls the newest');
    Check(E.Cursor = 5, '...with the cursor at its end');
    Check(E.Navigating, 'navigating');
    E.Feed(K(lkUp));
    Eq(E.Text, 'second', 'Up again: the one before');
    E.Feed(K(lkUp));
    E.Feed(K(lkUp));
    Eq(E.Text, 'first', 'Up at the oldest stays put');
    E.Feed(K(lkDown));
    Eq(E.Text, 'second', 'Down steps forward');
    E.Feed(K(lkDown));
    E.Feed(K(lkDown));
    Eq(E.Text, 'draft', 'Down past the newest puts the draft back');
    Check(not E.Navigating, '...and ends navigation');
    E.Feed(K(lkDown));
    Eq(E.Text, 'draft', 'Down when not navigating does nothing');

    E.Feed(K(lkUp));
    TypeStr(E, '!');
    Eq(E.Text, 'third!', 'a recalled entry is edited in place');
    Check(not E.Navigating, 'another key ends navigation');
    E.Feed(K(lkUp));
    Eq(E.Text, 'third', 'so Up starts again from the newest');
    E.Feed(K(lkDown));
    Eq(E.Text, 'third!', '...and the edited text is the draft');
    Check(H[2] = 'third', 'the history list itself is not changed by editing');
  finally
    E.Free;
    H.Free;
  end;
end;

procedure TestGhost;
var
  E: TLineEditor;
  R: string;
begin
  WriteLn('-- ghost suggestion hook');
  E := TLineEditor.Create(nil);
  try
    E.DimOn := '<dim>';
    E.DimOff := '</dim>';
    E.Start('> ');
    R := E.Render;
    Eq(R, #13'> '#27'[K', 'no suggestion: prompt, line, clear to end');
    E.Suggestion := 'run the tests';
    R := E.Render;
    Eq(R, #13'> <dim>run the tests</dim>'#27'[K'#27'[13D',
       'empty line: the suggestion dim after the cursor, cursor before it');
    E.Feed(K(lkTab));
    Eq(E.Text, 'run the tests', 'Tab takes the suggestion');
    Eq(E.Render, #13'> run the tests'#27'[K', '...and it is no longer ghost text');
    E.Feed(Ctl('U'));
    E.Feed(K(lkRight));
    Eq(E.Text, 'run the tests', 'Right on an empty line takes it too');
    E.Feed(Ctl('U'));
    TypeStr(E, 'x');
    Check(Pos('<dim>', E.Render) = 0, 'typing hides it');
    E.Feed(K(lkTab));
    Eq(E.Text, 'x', 'Tab on a non-empty line does not take it');
    E.Feed(K(lkBackspace));
    E.Feed(K(lkEnter));
    Check(Pos('<dim>', E.Render) = 0, 'not drawn once the line is submitted');
  finally
    E.Free;
  end;
end;

function Decode(const Bytes: array of Byte): TLineKey;
var
  D: TKeyDecoder;
  i: Integer;
  Key: TLineKey;
begin
  D.Reset;
  Result := MakeKey(lkNone);
  for i := 0 to High(Bytes) do
    if D.Feed(Bytes[i], Key) then Result := Key;
end;

procedure TestDecoder;
var
  D: TKeyDecoder;
  Key: TLineKey;
  Got: string;
  B: Byte;
const
  Seq: array[0..9] of Byte = (27, 91, 66, 104, 27, 79, 70, 27, 120, 13);
begin
  WriteLn('-- key decoder');
  Check(Decode([27, 91, 65]).Kind = lkUp, 'ESC [ A is Up');
  Check(Decode([27, 91, 66]).Kind = lkDown, 'ESC [ B is Down');
  Check(Decode([27, 91, 67]).Kind = lkRight, 'ESC [ C is Right');
  Check(Decode([27, 91, 68]).Kind = lkLeft, 'ESC [ D is Left');
  Check(Decode([27, 91, 72]).Kind = lkHome, 'ESC [ H is Home');
  Check(Decode([27, 79, 70]).Kind = lkEnd, 'ESC O F is End');
  Check(Decode([27, 91, 51, 126]).Kind = lkDelete, 'ESC [ 3 ~ is Delete');
  Check(Decode([27, 91, 49, 126]).Kind = lkHome, 'ESC [ 1 ~ is Home');
  Check(Decode([27, 91, 52, 126]).Kind = lkEnd, 'ESC [ 4 ~ is End');
  Check(Decode([27, 91, 49, 59, 53, 67]).Kind = lkRight, 'ESC [ 1;5 C (Ctrl-Right) is Right');
  Key := Decode([$C3, $A9]);
  Check((Key.Kind = lkChar) and (Key.CP = $E9), 'UTF-8 bytes are one character');
  Key := Decode([$F0, $9F, $98, $80]);
  Check((Key.Kind = lkChar) and (Key.CP = $1F600), 'a four-byte character');
  Check(Decode([1]).Kind = lkHome, 'Ctrl-A byte');
  Check(Decode([23]).Kind = lkKillWord, 'Ctrl-W byte');
  Check(Decode([127]).Kind = lkBackspace, 'DEL byte');
  Check(Decode([3]).Kind = lkInterrupt, 'Ctrl-C byte');
  { a stream: Down, 'h', End, Alt-x (ESC dropped), Enter }
  D.Reset;
  Got := '';
  for B in Seq do
    if D.Feed(B, Key) then
      case Key.Kind of
        lkDown: Got := Got + '[down]';
        lkEnd: Got := Got + '[end]';
        lkEnter: Got := Got + '[enter]';
        lkChar: Got := Got + Chr(Key.CP);
      else
        Got := Got + '[?]';
      end;
  Eq(Got, '[down]h[end]x[enter]', 'a mixed byte stream');
end;

procedure TestHistoryFile;
var
  Dir, Path: string;
  L, L2: TStringList;
  i: Integer;
  Raw: string;
begin
  WriteLn('-- history file');
  Eq(EscapeHistoryEntry('a\b'#10'c'#13), 'a\\b\nc\r', 'escape');
  Eq(UnescapeHistoryEntry('a\\b\nc\r'), 'a\b'#10'c'#13, 'unescape');
  Eq(UnescapeHistoryEntry(EscapeHistoryEntry('\n literal')), '\n literal', 'a typed backslash-n round-trips');

  Dir := IncludeTrailingPathDelimiter(GetTempDir) + 'pasclaw-lineedit-' + IntToStr(Random(1000000));
  Path := IncludeTrailingPathDelimiter(Dir) + 'input_history';
  L := TStringList.Create;
  L2 := TStringList.Create;
  try
    LoadHistoryFile(Path, L);
    Check(L.Count = 0, 'no file: empty history');
    AddHistoryEntry(L, 'one', Path);
    AddHistoryEntry(L, 'two'#10'lines', Path);
    AddHistoryEntry(L, 'two'#10'lines', Path);
    AddHistoryEntry(L, '   ', Path);
    AddHistoryEntry(L, 'one', Path);
    Check(L.Count = 3, 'a repeat of the previous entry and a blank one are not added');
    Raw := ReadFileText(Path);
    Eq(Raw, 'one'#10'two\nlines'#10'one'#10, 'the file: one entry per line, newlines escaped');
    LoadHistoryFile(Path, L2);
    Check((L2.Count = 3) and (L2[1] = 'two'#10'lines'), 'read back as written');

    { another terminal adds to the same file }
    AddHistoryEntry(L2, 'from the other one', Path);
    AddHistoryEntry(L, 'mine', Path);
    LoadHistoryFile(Path, L2);
    Check((L2.Count = 5) and (L2[3] = 'from the other one') and (L2[4] = 'mine'),
          'an add keeps what another writer added');

    for i := 1 to InputHistoryMax + 20 do AddHistoryEntry(L, 'e' + IntToStr(i), Path);
    LoadHistoryFile(Path, L2);
    Check(L2.Count = InputHistoryMax, 'the file keeps the last 500');
    Eq(L2[L2.Count - 1], 'e' + IntToStr(InputHistoryMax + 20), '...newest last');
    Eq(L2[0], 'e21', '...oldest dropped first');
  finally
    L.Free;
    L2.Free;
    DeleteFile(Path);
    RemoveDir(Dir);
  end;
end;

procedure TestComposerHistory;
var
  H: TComposerHistory;
  L: TStringList;
  T: string;
begin
  WriteLn('-- native composer history');
  L := TStringList.Create;
  H := TComposerHistory.Create;
  try
    Check(H.Up(L, '', True, T) = chaPass, 'no history: Up is the memo''s');
    L.Add('first');
    L.Add('two'#13#10'lines');
    L.Add('third');
    Check(H.Up(L, 'a'#13#10'b', True, T) = chaPass, 'a multi-line draft keeps its arrows');
    Check(H.Down(L, True, T) = chaPass, 'Down when not navigating is the memo''s');
    Check((H.Up(L, 'draft', True, T) = chaSet) and (T = 'third'), 'Up recalls the newest');
    Check((H.Up(L, T, True, T) = chaSet) and (T = 'two'#13#10'lines'), 'Up again: the one before');
    Check(H.Up(L, T, False, T) = chaPass, 'off the first line of an entry: the caret moves');
    Check((H.Up(L, T, True, T) = chaSet) and (T = 'first'), 'on its first line: a step back');
    Check(H.Up(L, T, True, T) = chaSwallow, 'at the oldest: swallowed, nothing changes');
    Check((H.Down(L, True, T) = chaSet) and (T = 'two'#13#10'lines'), 'Down steps forward');
    Check(H.Down(L, False, T) = chaPass, 'off the last line: the caret moves');
    Check((H.Down(L, True, T) = chaSet) and (T = 'third'), 'on the last line: a step forward');
    Check((H.Down(L, True, T) = chaSet) and (T = 'draft'), 'past the newest: the draft back');
    Check(not H.Navigating, '...and navigation over');
    H.Up(L, '', True, T);
    H.Other;
    Check(not H.Navigating, 'another key ends navigation');
    Check((H.Up(L, 'third!', True, T) = chaSet) and (T = 'third'), 'Up then starts from the newest');
    Check((H.Down(L, True, T) = chaSet) and (T = 'third!'), '...with the edited text as the draft');
    (* Codex review on #825: the box changed without a key through here
       (Send clicked, New Chat) -- the next Up starts from the newest. *)
    H.Reset;
    Check((H.Up(L, '', True, T) = chaSet) and (T = 'third'), 'recall before a clicked Send');
    Check((H.Up(L, T, True, T) = chaSet) and (T = 'two'#13#10'lines'), 'one further back');
    H.Sync('');
    Check(not H.Navigating, 'a box emptied elsewhere ends navigation');
    Check((H.Up(L, '', True, T) = chaSet) and (T = 'third'), '...so Up starts from the newest again');
    H.Sync('third');
    Check(H.Navigating, 'the entry still in the box keeps navigation');
    Check((H.Up(L, 'two'#10'lines', True, T) = chaSet), 'step back to the two-line entry');
    H.Sync('two'#10'lines');
    Check(H.Navigating, 'a memo handing back LF for CRLF is the same entry');
    Eq(HistoryEntryOf('Attached file: notes.txt'#10'```'#10'body'#10'```'#10#10'  look at this  '),
       'look at this', 'a turn''s attachment blocks are not in its history entry');
    Eq(HistoryEntryOf('plain'), 'plain', 'a plain turn is itself');
  finally
    H.Free;
    L.Free;
  end;
end;

(* A line wider than the terminal scrolls on one row instead of wrapping
   (Codex review on #825: a wrapped line cannot be redrawn from a CR). *)
procedure TestWideLineScrolls;
var
  E: TLineEditor;
  H: TStringList;
  R: string;
  i: Integer;
begin
  H := TStringList.Create;
  E := TLineEditor.Create(H);
  try
    E.Start(#27'[1m> '#27'[0m');   { two visible cells: colour takes none }
    E.Width := 20;                  { 20 - 2 - 1 = 17 cells for the line }
    TypeStr(E, 'abcdefghijklmnopqrstuvwxyz');
    R := E.Render;
    Check(Pos('abcdefghij', R) = 0, 'the start has scrolled out of view');
    Check(Pos('uvwxyz'#27'[K', R) > 0, 'the end, where the cursor is, is drawn');
    Check(Length(R) - Length(#13#27'[1m> '#27'[0m'#27'[K') <= 17,
          'no more than the row holds is written');
    for i := 1 to 26 do E.Feed(K(lkLeft));
    R := E.Render;
    Check(Pos('> '#27'[0mabcdefghijklmnopq'#27'[K', R) > 0,
          'Home-ward the view scrolls back to the start');
    E.Feed(K(lkEnd));
    Check(Pos('uvwxyz', E.Render) > 0, 'End scrolls to the end again');
    E.Start('> ');
    E.Width := 0;
    TypeStr(E, 'abcdefghijklmnopqrstuvwxyz');
    Check(Pos('abcdefghijklmnopqrstuvwxyz', E.Render) > 0, 'unknown width draws all of it');
  finally
    E.Free;
    H.Free;
  end;
end;

begin
  Randomize;
  TestComposerHistory;
  TestEditing;
  TestHistory;
  TestGhost;
  TestDecoder;
  TestHistoryFile;
  TestWideLineScrolls;
  if Failures > 0 then
  begin
    WriteLn('lineedit tests: ', Failures, ' failure(s)');
    Halt(1);
  end;
  WriteLn('lineedit tests: all passed');
end.
