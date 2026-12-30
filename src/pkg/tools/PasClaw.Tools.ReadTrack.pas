(*
  PasClaw.Tools.ReadTrack - what one turn of the tool loop has already put
  in front of the model, so it is not paid for twice.

  Two things live here, both pure enough to test without a provider:

  1. The read record (TReadTracker). Every read_file result that reached
     the history whole, every write_file whose content is still in the
     history, and every edit_file "now reads (lines A-B)" snippet is a
     span: the file, the lines it showed, a hash of the whole file at that
     moment, and the tool call it came from. A later read_file of lines
     that spans of the SAME hash already cover, while those calls are
     still in the history unchanged, gets a short note pointing at them
     instead of the text again.

     The hash is of the file's bytes, so any change -- a write, an edit,
     a shell command, another program -- makes the old spans miss on their
     own; nothing has to be told about it. A span is also only used while
     the message it points at is still in the history with the same
     length, so compaction, pruning and the end-of-turn stubs (which all
     rewrite or drop those messages) retire it too.

  2. The read streak (StreakEffect). The tool loop counts read-only calls
     in a row -- read_file, grep_files, find_files, list_dir, code_outline,
     tool_output_get, and a shell command that only reads (cat, sed -n,
     grep, ...) -- and after K of them, once per turn, adds a note to the
     tool result asking the model to start writing if it knows enough.
     A write, an edit, a command that changes something or runs a program
     resets the count; anything else leaves it alone.
*)
unit PasClaw.Tools.ReadTrack;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

uses
  SysUtils, Classes,
  PasClaw.Providers.Types;

type
  TReadSpanKind = (rsRead, rsWrote, rsEdited);

  TReadSpan = record
    Path:   string;   { ExpandFileName of the resolved path }
    Hash:   string;   { hash of the whole file when the span was taken }
    CallId: string;   { the tool call the span came from }
    MsgLen: Integer;  { length of that call's message in the history }
    Lo, Hi: Integer;  { lines shown, 1-based inclusive }
    Total:  Integer;  { lines in the file then }
    Kind:   TReadSpanKind;
    CallNo: Integer;  { the loop's tool-call counter at the time }
  end;

  TReadTracker = record
    Spans: array of TReadSpan;
    (* The loop's own workspace (TToolLoopConfig.Workspace), '' for the
       thread's. The tools resolve a relative path there only while they
       dispatch, so the tracker resolves it there too: a subagent in a
       worktree must hash its worktree's file, not the parent's. *)
    Workspace: string;
  end;

  TStreakEffect = (seNeutral, seCount, seReset);

const
  { The most spans one turn keeps; the oldest goes first. }
  ReadTrackMaxSpans = 400;

procedure ReadTrackClear(var T: TReadTracker);

(* The key a path is tracked by: the workspace-resolved, expanded path. *)
function ReadTrackKey(const ArgPath: string): string;

(* After a read_file call: InContext is the text that went into the
   history for it (after any cap). A span is recorded only when that text
   is exactly the file (a whole-file read) or a numbered slice whose
   header matches the file as it is now; anything else (a capped result,
   a PDF's text, hashline output) records nothing. *)
procedure ReadTrackNoteRead(var T: TReadTracker; const CallId, ArgsJSON,
  InContext: string; CallNo: Integer);

(* After a write_file call that landed. ArgsInHistory is the call's
   arguments as the live history now holds them: when the content there
   was elided, or the file on disk is not byte-for-byte the content (the
   hashline prefixes were stripped), no span is taken. *)
procedure ReadTrackNoteWrite(var T: TReadTracker; const CallId, ArgsJSON,
  ArgsInHistory: string; CallNo: Integer);

(* After an edit_file call that landed: its "now reads (lines A-B):"
   snippet, when shown whole, becomes a span. *)
procedure ReadTrackNoteEdit(var T: TReadTracker; const CallId, ArgsJSON,
  ResultInHistory: string; CallNo: Integer);

(* Before a read_file result goes into the history: True with Stub when
   what it asked for is already in front of the model, unchanged. Hist is
   the live history, to check the spans' messages are still there. The
   read's own arguments may say "force":true to always get the text. *)
function ReadTrackCheck(const T: TReadTracker; const Hist: TMessageArray;
  const ArgsJSON, ResultText: string; CallNo: Integer; out Stub: string): Boolean;

(* A shell command that only reads: every simple command in it is one of
   a short list of readers (cat, head, tail, sed without -i, grep, rg,
   ls, find without -delete/-exec, wc, ...), nothing is written with >,
   and no $( ) or backticks run something else. Conservative: anything
   it does not know is not read-only. *)
function ShellLooksReadOnly(const Cmd: string): Boolean;

(* How a tool call moves the read streak. Mutating says whether the
   registry calls the tool mutating (tcMutating). *)
function StreakEffect(const Name, ArgsJSON: string; Mutating: Boolean): TStreakEffect;

(* The note added to the tool result that reaches K read-only calls. *)
function ReadStreakNoteText(K: Integer): string;

implementation

uses
  PasClaw.JSON,
  PasClaw.Hashline,
  PasClaw.Utils,
  PasClaw.Tools.Sandbox;

procedure ReadTrackClear(var T: TReadTracker);
begin
  T.Workspace := '';
  SetLength(T.Spans, 0);
end;

function ArgStr(const ArgsJSON, Key: string): string;
var
  O: TJsonObject;
begin
  Result := '';
  try
    O := TJsonObject.Parse(ArgsJSON);
  except
    O := nil;
  end;
  if O = nil then Exit;
  try
    Result := O.GetStr(Key, '');
  finally
    O.Free;
  end;
end;

function ArgBool(const ArgsJSON, Key: string): Boolean;
var
  O: TJsonObject;
begin
  Result := False;
  try
    O := TJsonObject.Parse(ArgsJSON);
  except
    O := nil;
  end;
  if O = nil then Exit;
  try
    Result := O.GetBool(Key, False);
  finally
    O.Free;
  end;
end;

function ReadTrackKey(const ArgPath: string): string;
begin
  if Trim(ArgPath) = '' then Exit('');
  Result := ExpandFileName(ResolveWorkspacePath(ArgPath));
end;

(* The key in the tracker's workspace: installed around the resolve the
   way DispatchOneToolCall installs it around the tool. *)
function KeyIn(const T: TReadTracker; const ArgPath: string): string;
var
  Saved: string;
begin
  if T.Workspace = '' then Exit(ReadTrackKey(ArgPath));
  Saved := ThreadSandboxWorkspace;
  SetThreadSandboxWorkspace(T.Workspace);
  try
    Result := ReadTrackKey(ArgPath);
  finally
    SetThreadSandboxWorkspace(Saved);
  end;
end;

(* The file now: its text, hash and line count (the way read_file counts:
   CR dropped, split on LF, a final LF ends the last line). False when it
   cannot be read or is a PDF (read_file returns its text, not the file). *)
function FileNow(const Key: string; out Body, Hash: string;
  out Total: Integer): Boolean;
var
  L: TStringList;
begin
  Result := False;
  Body := ''; Hash := ''; Total := 0;
  if (Key = '') or (not FileExists(Key)) then Exit;
  if SameText(ExtractFileExt(Key), '.pdf') then Exit;
  try
    Body := ReadFileText(Key);
  except
    Exit;
  end;
  Hash := ComputeFileHash(Body);
  L := TStringList.Create;
  try
    L.LineBreak := #10;
    L.StrictDelimiter := True;
    L.Text := StringReplace(Body, #13, '', [rfReplaceAll]);
    Total := L.Count;
  finally
    L.Free;
  end;
  Result := True;
end;

(* "(lines A-B of T, ..." at the start of a ranged read_file result. *)
function ParseRangeHeader(const S: string; out Lo, Hi, Total: Integer): Boolean;
const
  Pre = '(lines ';
var
  P, Q: Integer;
  Part: string;
begin
  Result := False;
  Lo := 0; Hi := 0; Total := 0;
  if Copy(S, 1, Length(Pre)) <> Pre then Exit;
  P := Length(Pre) + 1;
  Q := P;
  while (Q <= Length(S)) and CharInSet(S[Q], ['0'..'9']) do Inc(Q);
  if (Q > Length(S)) or (S[Q] <> '-') then Exit;
  Lo := StrToIntDef(Copy(S, P, Q - P), 0);
  P := Q + 1; Q := P;
  while (Q <= Length(S)) and CharInSet(S[Q], ['0'..'9']) do Inc(Q);
  Hi := StrToIntDef(Copy(S, P, Q - P), 0);
  Part := ' of ';
  if Copy(S, Q, Length(Part)) <> Part then Exit;
  P := Q + Length(Part); Q := P;
  while (Q <= Length(S)) and CharInSet(S[Q], ['0'..'9']) do Inc(Q);
  Total := StrToIntDef(Copy(S, P, Q - P), 0);
  Result := (Lo >= 1) and (Hi >= Lo) and (Total >= Hi);
end;

(* The lines a read_file result shows, given the file now. A whole-file
   result must be the file itself; a slice must carry a header that fits
   the file's current line count. *)
function ResultSpan(const ResultText, Body: string; Total: Integer;
  out Lo, Hi: Integer): Boolean;
var
  T: Integer;
begin
  Result := False;
  Lo := 0; Hi := 0;
  if ParseRangeHeader(ResultText, Lo, Hi, T) then
    Exit(T = Total);
  if (ResultText = Body) and (Total > 0) then
  begin
    Lo := 1; Hi := Total;
    Result := True;
  end;
end;

procedure AddSpan(var T: TReadTracker; const S: TReadSpan);
var
  i: Integer;
begin
  { Bounded: drop the oldest when full. A turn that has read this much is
    long past the point where the first reads are what it needs. }
  if Length(T.Spans) >= ReadTrackMaxSpans then
  begin
    for i := 0 to High(T.Spans) - 1 do T.Spans[i] := T.Spans[i + 1];
    T.Spans[High(T.Spans)] := S;
  end
  else
  begin
    SetLength(T.Spans, Length(T.Spans) + 1);
    T.Spans[High(T.Spans)] := S;
  end;
end;

procedure ReadTrackNoteRead(var T: TReadTracker; const CallId, ArgsJSON,
  InContext: string; CallNo: Integer);
var
  S: TReadSpan;
  Body: string;
begin
  if CallId = '' then Exit;
  if ArgBool(ArgsJSON, 'hashline') then Exit;
  S := Default(TReadSpan);
  S.Path := KeyIn(T, ArgStr(ArgsJSON, 'path'));
  if not FileNow(S.Path, Body, S.Hash, S.Total) then Exit;
  if not ResultSpan(InContext, Body, S.Total, S.Lo, S.Hi) then Exit;
  S.CallId := CallId;
  S.MsgLen := Length(InContext);
  S.Kind := rsRead;
  S.CallNo := CallNo;
  AddSpan(T, S);
end;

procedure ReadTrackNoteWrite(var T: TReadTracker; const CallId, ArgsJSON,
  ArgsInHistory: string; CallNo: Integer);
var
  S: TReadSpan;
  Body, Content: string;
begin
  if CallId = '' then Exit;
  if Pos('<elided:', ArgsInHistory) > 0 then Exit;
  Content := ArgStr(ArgsJSON, 'content');
  S := Default(TReadSpan);
  S.Path := KeyIn(T, ArgStr(ArgsJSON, 'path'));
  if not FileNow(S.Path, Body, S.Hash, S.Total) then Exit;
  if (Body <> Content) or (S.Total = 0) then Exit;
  S.Lo := 1; S.Hi := S.Total;
  S.CallId := CallId;
  S.MsgLen := Length(ArgsInHistory);
  S.Kind := rsWrote;
  S.CallNo := CallNo;
  AddSpan(T, S);
end;

(* Lines Lo..Hi of Body as edit_file's snippet shows them: the
   "now reads (lines A-B):" header, then "%6d: text" per line, trailing
   blanks trimmed (FS.EditContextSnippet). *)
function EditSnippet(const Body: string; Lo, Hi: Integer): string;
var
  L: TStringList;
  i: Integer;
begin
  Result := '';
  L := TStringList.Create;
  try
    L.LineBreak := #10;
    L.StrictDelimiter := True;
    L.Text := StringReplace(Body, #13, '', [rfReplaceAll]);
    if Hi > L.Count then Exit;
    for i := Lo to Hi do
      Result := Result + Format('%6d: %s', [i, L[i - 1]]) + #10;
  finally
    L.Free;
  end;
  Result := Format('now reads (lines %d-%d):', [Lo, Hi]) + #10 + TrimRight(Result);
end;

procedure ReadTrackNoteEdit(var T: TReadTracker; const CallId, ArgsJSON,
  ResultInHistory: string; CallNo: Integer);
const
  Mark = 'now reads (lines ';
var
  S: TReadSpan;
  Body, Rest: string;
  P, Q: Integer;
begin
  if CallId = '' then Exit;
  { A snippet cut short ("... (N more line(s))") does not show its range. }
  if Pos(' more line(s))', ResultInHistory) > 0 then Exit;
  P := Pos(Mark, ResultInHistory);
  if P = 0 then Exit;
  S := Default(TReadSpan);
  S.Path := KeyIn(T, ArgStr(ArgsJSON, 'path'));
  if not FileNow(S.Path, Body, S.Hash, S.Total) then Exit;
  Rest := Copy(ResultInHistory, P + Length(Mark), 40);
  Q := Pos('-', Rest);
  if Q = 0 then Exit;
  S.Lo := StrToIntDef(Copy(Rest, 1, Q - 1), 0);
  Rest := Copy(Rest, Q + 1, MaxInt);
  Q := Pos(')', Rest);
  if Q = 0 then Exit;
  S.Hi := StrToIntDef(Copy(Rest, 1, Q - 1), 0);
  if (S.Lo < 1) or (S.Hi < S.Lo) or (S.Hi > S.Total) then Exit;
  (* Every line of the range must be in the result as the model got it.
     The header alone proves nothing: a result over the output cap is cut
     to head and tail (StashAndMaybeTruncate), which can keep "now reads
     (lines A-B)" and drop the lines under it. So rebuild the snippet
     from the file the way edit_file formats it and look for all of it. *)
  if Pos(EditSnippet(Body, S.Lo, S.Hi), ResultInHistory) = 0 then Exit;
  S.CallId := CallId;
  S.MsgLen := Length(ResultInHistory);
  S.Kind := rsEdited;
  S.CallNo := CallNo;
  AddSpan(T, S);
end;

(* Is the message a span points at still in the history as it was? A read
   or an edit: its tool result, same length. A write: the assistant call,
   same arguments length. *)
function SpanLive(const S: TReadSpan; const Hist: TMessageArray): Boolean;
var
  i, k: Integer;
begin
  Result := False;
  for i := High(Hist) downto 0 do
    if S.Kind = rsWrote then
    begin
      if Hist[i].Role = mrAssistant then
        for k := 0 to High(Hist[i].ToolCalls) do
          if Hist[i].ToolCalls[k].Id = S.CallId then
            Exit(Length(Hist[i].ToolCalls[k].Func.Arguments) = S.MsgLen);
    end
    else if (Hist[i].Role = mrTool) and (Hist[i].ToolCallId = S.CallId) then
      Exit(Length(Hist[i].Content) = S.MsgLen);
end;

function ReadTrackCheck(const T: TReadTracker; const Hist: TMessageArray;
  const ArgsJSON, ResultText: string; CallNo: Integer; out Stub: string): Boolean;
var
  Key, Body, Hash: string;
  Total, Lo, Hi, i, Line, Best: Integer;
  Covered: Boolean;
  Live: array of Boolean;
  Shown: string;
begin
  Result := False;
  Stub := '';
  if Length(T.Spans) = 0 then Exit;
  if ArgBool(ArgsJSON, 'force') or ArgBool(ArgsJSON, 'hashline') then Exit;
  Key := KeyIn(T, ArgStr(ArgsJSON, 'path'));
  if not FileNow(Key, Body, Hash, Total) then Exit;
  if not ResultSpan(ResultText, Body, Total, Lo, Hi) then Exit;

  SetLength(Live, Length(T.Spans));
  for i := 0 to High(T.Spans) do
    Live[i] := (T.Spans[i].Path = Key) and (T.Spans[i].Hash = Hash)
               and (T.Spans[i].Total = Total) and SpanLive(T.Spans[i], Hist);

  { Every line asked for must be in some live span. Files read this way
    are source files of at most a few thousand lines, and spans are few. }
  Best := -1;
  for Line := Lo to Hi do
  begin
    Covered := False;
    for i := High(T.Spans) downto 0 do
      if Live[i] and (T.Spans[i].Lo <= Line) and (Line <= T.Spans[i].Hi) then
      begin
        Covered := True;
        if (Best < 0) or (T.Spans[i].CallNo > T.Spans[Best].CallNo) then Best := i;
        Break;
      end;
    if not Covered then Exit;
  end;
  if Best < 0 then Exit;

  if Lo = Hi then Shown := Format('line %d', [Lo])
  else Shown := Format('lines %d-%d', [Lo, Hi]);
  case T.Spans[Best].Kind of
    rsWrote:
      Stub := Format('read_file %s: unchanged since you wrote it with write_file ' +
        '%d call(s) ago (%d lines); that content is still above, so %s are ' +
        'exactly what you wrote. Read again only if you need different ' +
        'lines, or pass "force":true to get the text anyway.',
        [ArgStr(ArgsJSON, 'path'), CallNo - T.Spans[Best].CallNo,
         T.Spans[Best].Total, Shown]);
    rsEdited:
      Stub := Format('read_file %s: unchanged since your edit_file %d call(s) ' +
        'ago, whose result shows %s as they are now; that result is still ' +
        'above. Read again only if you need different lines, or pass ' +
        '"force":true to get the text anyway.',
        [ArgStr(ArgsJSON, 'path'), CallNo - T.Spans[Best].CallNo, Shown]);
  else
    Stub := Format('read_file %s: unchanged since your read %d call(s) ago ' +
      '(%s); that result is still above. Read again only if you need ' +
      'different lines, or pass "force":true to get the text anyway.',
      [ArgStr(ArgsJSON, 'path'), CallNo - T.Spans[Best].CallNo, Shown]);
  end;
  Result := True;
end;

{ ---- the read streak ---- }

const
  ReaderWords: array[0..33] of string = (
    'cat', 'head', 'tail', 'sed', 'grep', 'egrep', 'fgrep', 'rg', 'ls',
    'find', 'wc', 'nl', 'awk', 'sort', 'uniq', 'cut', 'tr', 'diff', 'cmp',
    'stat', 'file', 'du', 'pwd', 'echo', 'printf', 'tree', 'column',
    'basename', 'dirname', 'realpath', 'readlink', 'which', 'jq', 'true');

function IsReaderWord(const W: string): Boolean;
var
  i: Integer;
begin
  for i := 0 to High(ReaderWords) do
    if W = ReaderWords[i] then Exit(True);
  Result := False;
end;

(* Split a command line into its simple commands at ; && || | & and new
   lines, outside quotes. Fails (False) on $( or a backtick anywhere, and
   on a > redirection other than to /dev/null or a descriptor. *)
function SplitSimple(const Cmd: string; Segs: TStringList): Boolean;
var
  i: Integer;
  C, Q: Char;
  Cur, Tail: string;

  procedure Flush;
  begin
    if Trim(Cur) <> '' then Segs.Add(Trim(Cur));
    Cur := '';
  end;

begin
  Result := False;
  Cur := '';
  Q := #0;
  i := 1;
  while i <= Length(Cmd) do
  begin
    C := Cmd[i];
    if Q <> #0 then
    begin
      if (C = '`') or ((Q = '"') and (C = '$') and (i < Length(Cmd)) and (Cmd[i + 1] = '(')) then
        Exit;
      if C = Q then Q := #0;
      Cur := Cur + C;
      Inc(i);
      Continue;
    end;
    case C of
      '''', '"':
        begin Q := C; Cur := Cur + C; end;
      '`': Exit;
      '$':
        begin
          if (i < Length(Cmd)) and (Cmd[i + 1] = '(') then Exit;
          Cur := Cur + C;
        end;
      ';', '|', '&', #10, #13:
        begin
          { 2>&1 and >&2 are descriptor copies, not separators. }
          if (C = '&') and (i > 1) and (Cmd[i - 1] = '>') then
            Cur := Cur + C
          else
            Flush;
        end;
      '>':
        begin
          Tail := Copy(Cmd, i + 1, 10);
          if (Copy(Tail, 1, 1) = '&') then
            Cur := Cur + C
          else if (Copy(TrimLeft(Tail), 1, 9) = '/dev/null') then
            Cur := Cur + C
          else
            Exit;
        end;
      '<':
        Cur := Cur + C;
    else
      Cur := Cur + C;
    end;
    Inc(i);
  end;
  if Q <> #0 then Exit;
  Flush;
  Result := True;
end;

function SegmentReadOnly(const Seg: string): Boolean;
var
  W: TStringList;
  i, First: Integer;
  Word0: string;
begin
  Result := False;
  W := TStringList.Create;
  try
    W.Delimiter := ' ';
    W.StrictDelimiter := True;
    W.DelimitedText := StringReplace(Seg, #9, ' ', [rfReplaceAll]);
    for i := W.Count - 1 downto 0 do
      if W[i] = '' then W.Delete(i);
    if W.Count = 0 then Exit(True);
    First := 0;
    { leading VAR=value assignments }
    while (First < W.Count) and (Pos('=', W[First]) > 1)
          and (Pos('/', Copy(W[First], 1, Pos('=', W[First]))) = 0) do
      Inc(First);
    if First >= W.Count then Exit(True);
    Word0 := W[First];
    { ". ./.env.local" before the real command: loading settings changes
      no file. Any other sourced script could do anything. }
    if (Word0 = '.') or (Word0 = 'source') then
      Exit((First + 1 < W.Count) and (Pos('.env', W[First + 1]) > 0));
    if Word0 = 'cd' then Exit(True);
    if Word0 = 'xargs' then
    begin
      Inc(First);
      while (First < W.Count) and (Copy(W[First], 1, 1) = '-') do Inc(First);
      if First >= W.Count then Exit(False);
      Word0 := W[First];
    end;
    if Word0 = 'git' then
    begin
      if First + 1 >= W.Count then Exit(False);
      Word0 := W[First + 1];
      Exit((Word0 = 'status') or (Word0 = 'diff') or (Word0 = 'log') or
           (Word0 = 'show') or (Word0 = 'grep') or (Word0 = 'ls-files') or
           (Word0 = 'blame'));
    end;
    if Word0 = 'php' then
      Exit((First + 1 < W.Count) and (W[First + 1] = '-l'));
    if not IsReaderWord(Word0) then Exit(False);
    for i := First + 1 to W.Count - 1 do
    begin
      if (Word0 = 'sed') and ((W[i] = '-i') or (Copy(W[i], 1, 2) = '-i') or
         (Copy(W[i], 1, 10) = '--in-place')) then Exit(False);
      if (Word0 = 'find') and ((W[i] = '-delete') or (W[i] = '-exec') or
         (W[i] = '-execdir') or (W[i] = '-ok') or (W[i] = '-okdir') or
         (Copy(W[i], 1, 7) = '-fprint')) then Exit(False);
      if (Word0 = 'awk') and (Pos('system', W[i]) > 0) then Exit(False);
      if (Word0 = 'sort') and ((W[i] = '-o') or (Copy(W[i], 1, 8) = '--output')) then
        Exit(False);
    end;
    Result := True;
  finally
    W.Free;
  end;
end;

function ShellLooksReadOnly(const Cmd: string): Boolean;
var
  Segs: TStringList;
  i: Integer;
begin
  Result := False;
  if Trim(Cmd) = '' then Exit;
  Segs := TStringList.Create;
  try
    if not SplitSimple(Cmd, Segs) then Exit;
    if Segs.Count = 0 then Exit;
    for i := 0 to Segs.Count - 1 do
      if not SegmentReadOnly(Segs[i]) then Exit;
    Result := True;
  finally
    Segs.Free;
  end;
end;

function StreakEffect(const Name, ArgsJSON: string; Mutating: Boolean): TStreakEffect;
begin
  if (Name = 'read_file') or (Name = 'fs_read') or (Name = 'grep_files') or
     (Name = 'fs_grep') or (Name = 'find_files') or (Name = 'list_dir') or
     (Name = 'fs_list') or (Name = 'code_outline') or (Name = 'tool_output_get') then
    Exit(seCount);
  if Name = 'shell_exec' then
  begin
    if ShellLooksReadOnly(ArgStr(ArgsJSON, 'command')) then Exit(seCount);
    Exit(seReset);
  end;
  if (Name = 'execute_code') or Mutating then Exit(seReset);
  Result := seNeutral;
end;

function ReadStreakNoteText(K: Integer): string;
begin
  Result := Format('[note from PasClaw] You''ve made %d read-only calls in a ' +
    'row. If you know enough to start, start writing; read more only for a ' +
    'specific missing fact.', [K]);
end;

end.
