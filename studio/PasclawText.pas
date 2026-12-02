unit PasclawText;
(*
  PasclawText - text helpers for Studio's tabs that need no FMX, kept out
  of MasterDetail.pas so FPC can compile and test them
  (make test-studio-text); Studio itself builds only with Delphi.

    - The Memory tab's note list: newest first, then by name with numbers
      compared as numbers; the total size; "3 notes".
    - A fact's line of details: kind, scope, id, event date, expiry.
    - The KB tab's documents: sorted by their path inside their source,
      the source shown short (workspace/kb-files), a hit's score as a
      share of the best one's.
    - MarkdownReadingText: a note as formatted text for a plain TMemo --
      headings underlined, bullets as bullets, **, `, [text](url) and
      the like taken out -- so a note reads as text, not as Markdown
      source. The Memory tab's Source button shows the file as saved.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

const
  { The separator between the parts of a details line: "2.1 KB · 3h ago". }
{$IFDEF FPC}
  META_SEP = ' ' + #$C2#$B7 + ' ';
{$ELSE}
  META_SEP = ' ' + #$00B7 + ' ';
{$ENDIF}

type
  TMemoryNote = record
    Name: string;
    Size: Int64;
    Mtime: Int64;   { Unix seconds, UTC; 0 when the gateway did not say }
  end;
  TMemoryNotes = array of TMemoryNote;

  TKbDoc = record
    Path: string;   { as indexed }
    Root: string;   { the source folder it was indexed from }
    Rel: string;    { Path inside Root (KbRelPath) }
    Chunks: Int64;
    Mtime: Int64;   { Unix seconds, UTC; 0 when unknown }
  end;
  TKbDocs = array of TKbDoc;

(* Newest first. Notes modified in the same second, or with no time, by
   name: case ignored, a run of digits compared as a number, so
   note-2.md comes before note-10.md. *)
procedure SortNotesNewestFirst(var Notes: TMemoryNotes);

(* <0, 0, >0 as A sorts before, with, after B: case ignored, digit runs
   compared by value. *)
function NaturalCompareText(const A, B: string): Integer;

function NotesTotalSize(const Notes: TMemoryNotes): Int64;

(* The note's index in Notes by name (case ignored), -1 when absent. *)
function FindNote(const Notes: TMemoryNotes; const Name: string): Integer;

(* "1 note", "3 notes". *)
function CountNoun(N: Int64; const One, Many: string): string;

(* A path's last part, after the last / or \ -- whichever the gateway's
   platform used. *)
function NoteBaseName(const Path: string): string;

(* A distilled fact's details on one line: kind, scope, #id, the event
   date and the expiry, each only when present, joined by a middle dot. *)
function MemoryFactMeta(const Kind, Scope, Id, EventDate,
  Expires: string): string;

(* A search snippet on one line: runs of whitespace and line breaks
   become one space; cut at MaxLen characters with an ellipsis. *)
function OneLineSnippet(const S: string; MaxLen: Integer): string;

(* A KB document's path inside its source: guides/install.md for
   /docs/guides/install.md under /docs. Its base name when Root is empty or
   not a prefix of Path at a folder boundary. *)
function KbRelPath(const Path, Root: string): string;

(* The folder a path is in ('' for a bare name), either slash. *)
function KbDirOf(const Path: string): string;

(* A source folder as shown: uploads land in <workspace>/kb-files, which
   reads as workspace/kb-files; any other root as it is. *)
function KbRootLabel(const Root: string): string;

(* True for the uploads folder, <workspace>/kb-files. *)
function KbIsUploads(const Root: string): Boolean;

(* By Rel: case ignored, numbers as numbers. *)
procedure SortKbDocsByPath(var Docs: TKbDocs);

(* The document indexed as Path, -1 when it is not in Docs. *)
function FindKbDoc(const Docs: TKbDocs; const Path: string): Integer;

(* A hit's score as a whole percentage of the best hit's. BM25 scores are
   negative and fused ones positive, so magnitudes are compared; 0 when
   Best is not above 0, at most 100. *)
function ScoreShare(Score, Best: Double): Integer;

(* Markdown as readable text for a plain text box. Line by line:
     # / ## heading      the text, underlined (double / single line);
                         ### and deeper: the text alone, after a blank line
     - * + item          a bullet, two spaces per level of indent;
                         [ ] / [x] become an empty / ticked box
     1. / 1) item        the number and a dot, indented the same way
     > quote             a bar, then the text
     --- *** ___         a short rule
     ```code```          the code as written, indented four spaces
     | table |           the row; the |---| line under the header goes
   Inline: `code`, **bold**, *em*, ~~struck~~ lose their markers (not in
   code); [text](url) becomes "text (url)", ![alt](src) its alt text,
   <https://...> the address; \* and the like the character. Runs of blank
   lines become one. Anything else is passed through. *)
function MarkdownReadingText(const Md: string): string;

implementation

uses
  {$IFDEF FPC}SysUtils{$ELSE}System.SysUtils{$ENDIF};

const
  { Glyphs, encoded for each compiler's string type -- the same split as
    PasClaw.Markdown.Render: FPC's string is bytes (UTF-8 here), Delphi's
    UTF-16, and no one literal is right for both. }
{$IFDEF FPC}
  G_BULLET  = #$E2#$80#$A2;   { U+2022 bullet }
  G_RULE    = #$E2#$94#$80;   { U+2500 light horizontal }
  G_DRULE   = #$E2#$95#$90;   { U+2550 double horizontal }
  G_BAR     = #$E2#$94#$82;   { U+2502 light vertical }
  G_BOX     = #$E2#$98#$90;   { U+2610 ballot box }
  G_BOXDONE = #$E2#$98#$91;   { U+2611 ballot box with check }
  G_ELLIPSIS = #$E2#$80#$A6;  { U+2026 }
{$ELSE}
  G_BULLET  = #$2022;
  G_RULE    = #$2500;
  G_DRULE   = #$2550;
  G_BAR     = #$2502;
  G_BOX     = #$2610;
  G_BOXDONE = #$2611;
  G_ELLIPSIS = #$2026;
{$ENDIF}
  RULE_WIDTH = 24;
  UNDERLINE_MAX = 60;

{ ---- the note list ---- }

function IsDigitChar(C: Char): Boolean; inline;
begin
  Result := (C >= '0') and (C <= '9');
end;

function NaturalCompareText(const A, B: string): Integer;
var
  i, j, si, sj, li, lj, k: Integer;
  ca, cb: Char;
begin
  i := 1;
  j := 1;
  while (i <= Length(A)) and (j <= Length(B)) do
  begin
    if IsDigitChar(A[i]) and IsDigitChar(B[j]) then
    begin
      { Digit runs: leading zeros skipped, then the longer run is the
        bigger number, then digit by digit. }
      while (i <= Length(A)) and (A[i] = '0') do Inc(i);
      while (j <= Length(B)) and (B[j] = '0') do Inc(j);
      si := i;
      sj := j;
      while (i <= Length(A)) and IsDigitChar(A[i]) do Inc(i);
      while (j <= Length(B)) and IsDigitChar(B[j]) do Inc(j);
      li := i - si;
      lj := j - sj;
      if li <> lj then
        Exit(li - lj);
      for k := 0 to li - 1 do
        if A[si + k] <> B[sj + k] then
          Exit(Ord(A[si + k]) - Ord(B[sj + k]));
      Continue;
    end;
    ca := A[i];
    cb := B[j];
    if (ca >= 'A') and (ca <= 'Z') then ca := Chr(Ord(ca) + 32);
    if (cb >= 'A') and (cb <= 'Z') then cb := Chr(Ord(cb) + 32);
    if ca <> cb then
      Exit(Ord(ca) - Ord(cb));
    Inc(i);
    Inc(j);
  end;
  Result := (Length(A) - i) - (Length(B) - j);
end;

function NoteBefore(const X, Y: TMemoryNote): Boolean;
begin
  if X.Mtime <> Y.Mtime then
    Exit(X.Mtime > Y.Mtime);
  Result := NaturalCompareText(X.Name, Y.Name) < 0;
end;

procedure SortNotesNewestFirst(var Notes: TMemoryNotes);
var
  i, j: Integer;
  T: TMemoryNote;
begin
  { Insertion sort: stable, and a memory directory is hundreds of notes,
    not millions. }
  for i := 1 to High(Notes) do
  begin
    T := Notes[i];
    j := i - 1;
    while (j >= 0) and NoteBefore(T, Notes[j]) do
    begin
      Notes[j + 1] := Notes[j];
      Dec(j);
    end;
    Notes[j + 1] := T;
  end;
end;

function NotesTotalSize(const Notes: TMemoryNotes): Int64;
var
  i: Integer;
begin
  Result := 0;
  for i := 0 to High(Notes) do
    if Notes[i].Size > 0 then
      Inc(Result, Notes[i].Size);
end;

function FindNote(const Notes: TMemoryNotes; const Name: string): Integer;
var
  i: Integer;
begin
  for i := 0 to High(Notes) do
    if SameText(Notes[i].Name, Name) then
      Exit(i);
  Result := -1;
end;

function CountNoun(N: Int64; const One, Many: string): string;
begin
  if N = 1 then
    Result := '1 ' + One
  else
    Result := IntToStr(N) + ' ' + Many;
end;

function NoteBaseName(const Path: string): string;
var
  i: Integer;
begin
  for i := Length(Path) downto 1 do
    if (Path[i] = '/') or (Path[i] = '\') then
      Exit(Copy(Path, i + 1, MaxInt));
  Result := Path;
end;

function MemoryFactMeta(const Kind, Scope, Id, EventDate,
  Expires: string): string;
var
  Acc: string;

  procedure Add(const Part: string);
  begin
    if Part = '' then
      Exit;
    if Acc <> '' then
      Acc := Acc + META_SEP;
    Acc := Acc + Part;
  end;

begin
  Acc := '';
  Add(Trim(Kind));
  Add(Trim(Scope));
  if Trim(Id) <> '' then
    Add('#' + Trim(Id));
  if Trim(EventDate) <> '' then
    Add('event ' + Trim(EventDate));
  if Trim(Expires) <> '' then
    Add('until ' + Trim(Expires));
  Result := Acc;
end;

function OneLineSnippet(const S: string; MaxLen: Integer): string;
var
  i: Integer;
  Space: Boolean;
begin
  Result := '';
  Space := False;
  for i := 1 to Length(S) do
    if (S[i] = ' ') or (S[i] = #9) or (S[i] = #10) or (S[i] = #13) then
      Space := Result <> ''
    else
    begin
      if Space then
        Result := Result + ' ';
      Space := False;
      Result := Result + S[i];
    end;
  if (MaxLen > 0) and (Length(Result) > MaxLen) then
    Result := TrimRight(Copy(Result, 1, MaxLen)) + G_ELLIPSIS;
end;

{ ---- the KB tab ---- }

function StripTrailingSlashes(const S: string): string;
begin
  Result := S;
  while (Result <> '') and ((Result[Length(Result)] = '/') or
    (Result[Length(Result)] = '\')) do
    SetLength(Result, Length(Result) - 1);
end;

function KbRelPath(const Path, Root: string): string;
var
  R: string;
begin
  R := StripTrailingSlashes(Root);
  if (R <> '') and (Length(Path) > Length(R) + 1) and
    (Copy(Path, 1, Length(R)) = R) and
    ((Path[Length(R) + 1] = '/') or (Path[Length(R) + 1] = '\')) then
    Result := Copy(Path, Length(R) + 2, MaxInt)
  else
    Result := NoteBaseName(Path);
end;

function KbDirOf(const Path: string): string;
var
  i: Integer;
begin
  for i := Length(Path) downto 2 do
    if (Path[i] = '/') or (Path[i] = '\') then
      Exit(Copy(Path, 1, i - 1));
  Result := '';
end;

function KbIsUploads(const Root: string): Boolean;
begin
  Result := NoteBaseName(StripTrailingSlashes(Root)) = 'kb-files';
end;

function KbRootLabel(const Root: string): string;
var
  Parent: string;
begin
  Result := Root;
  if not KbIsUploads(Root) then
    Exit;
  Parent := NoteBaseName(KbDirOf(StripTrailingSlashes(Root)));
  if Parent <> '' then
    Result := Parent + '/kb-files';
end;

procedure SortKbDocsByPath(var Docs: TKbDocs);
var
  i, j: Integer;
  T: TKbDoc;
begin
  for i := 1 to High(Docs) do
  begin
    T := Docs[i];
    j := i - 1;
    while (j >= 0) and (NaturalCompareText(T.Rel, Docs[j].Rel) < 0) do
    begin
      Docs[j + 1] := Docs[j];
      Dec(j);
    end;
    Docs[j + 1] := T;
  end;
end;

function FindKbDoc(const Docs: TKbDocs; const Path: string): Integer;
var
  i: Integer;
begin
  for i := 0 to High(Docs) do
    if Docs[i].Path = Path then
      Exit(i);
  Result := -1;
end;

function ScoreShare(Score, Best: Double): Integer;
begin
  if Best <= 0 then
    Exit(0);
  Result := Round(Abs(Score) / Best * 100);
  if Result > 100 then
    Result := 100;
  if Result < 0 then
    Result := 0;
end;

{ ---- Markdown as text ---- }

function CodePoints(const S: string): Integer;
var
  i: Integer;
begin
  Result := 0;
  for i := 1 to Length(S) do
    {$IFDEF FPC}
    if (Ord(S[i]) and $C0) <> $80 then   { not a UTF-8 continuation byte }
    {$ELSE}
    if (Ord(S[i]) < $DC00) or (Ord(S[i]) > $DFFF) then   { not a low surrogate }
    {$ENDIF}
      Inc(Result);
end;

function RepeatStr(const S: string; N: Integer): string;
var
  i: Integer;
begin
  Result := '';
  for i := 1 to N do
    Result := Result + S;
end;

function IsWordChar(C: Char): Boolean; inline;
begin
  Result := ((C >= 'a') and (C <= 'z')) or ((C >= 'A') and (C <= 'Z')) or
    IsDigitChar(C) or (Ord(C) >= 128);
end;

function IsAsciiPunct(C: Char): Boolean; inline;
begin
  Result := (Ord(C) > 32) and (Ord(C) < 127) and not IsWordChar(C);
end;

function StartsWithAt(const S: string; i: Integer; const Sub: string): Boolean;
begin
  Result := (Sub <> '') and (i >= 1) and (i + Length(Sub) - 1 <= Length(S)) and
    (Copy(S, i, Length(Sub)) = Sub);
end;

function FindFrom(const Sub, S: string; From: Integer): Integer;
var
  i: Integer;
begin
  for i := From to Length(S) - Length(Sub) + 1 do
    if StartsWithAt(S, i, Sub) then
      Exit(i);
  Result := 0;
end;

function CleanInline(const S: string): string; forward;

{ [text](url) or ![alt](src) starting at S[i] = '['. True with the text
  and url and the index after the ')'. }
function ParseLink(const S: string; i: Integer; out Text, Url: string;
  out After: Integer): Boolean;
var
  Close, Depth, j: Integer;
begin
  Result := False;
  Close := FindFrom(']', S, i + 1);
  if (Close = 0) or (Close + 1 > Length(S)) or (S[Close + 1] <> '(') then
    Exit;
  Depth := 0;
  j := Close + 2;
  while j <= Length(S) do
  begin
    if S[j] = '(' then
      Inc(Depth)
    else if S[j] = ')' then
    begin
      if Depth = 0 then
        Break;
      Dec(Depth);
    end;
    Inc(j);
  end;
  if j > Length(S) then
    Exit;
  Text := Copy(S, i + 1, Close - i - 1);
  Url := Trim(Copy(S, Close + 2, j - Close - 2));
  { a title: [text](url "title") }
  if (Pos(' ', Url) > 0) then
    Url := Copy(Url, 1, Pos(' ', Url) - 1);
  if (Length(Url) >= 2) and (Url[1] = '<') and (Url[Length(Url)] = '>') then
    Url := Copy(Url, 2, Length(Url) - 2);
  After := j + 1;
  Result := True;
end;

{ A delimited span -- **x**, ~~x~~ -- starting at S[i]: the inner text and
  the index after the closing marker. The inner text must not start or end
  with a space, so "2 ** 3 ** 4" is left alone. }
function ParsePair(const S: string; i: Integer; const Mark: string;
  out Inner: string; out After: Integer): Boolean;
var
  j: Integer;
begin
  Result := False;
  j := FindFrom(Mark, S, i + Length(Mark));
  if j = 0 then
    Exit;
  Inner := Copy(S, i + Length(Mark), j - i - Length(Mark));
  if (Inner = '') or (Inner[1] = ' ') or (Inner[Length(Inner)] = ' ') then
    Exit;
  After := j + Length(Mark);
  Result := True;
end;

{ *em*: opened by a * not after a word character and not before a space,
  closed by the next * not after a space and not before a word character.
  a*b*c, 2 * 3 and a lone * stay as written. }
function ParseEm(const S: string; i: Integer; out Inner: string;
  out After: Integer): Boolean;
var
  j: Integer;
begin
  Result := False;
  if (i > 1) and IsWordChar(S[i - 1]) then
    Exit;
  if (i + 1 > Length(S)) or (S[i + 1] = ' ') or (S[i + 1] = '*') then
    Exit;
  j := i + 2;
  while j <= Length(S) do
  begin
    if (S[j] = '*') and (S[j - 1] <> ' ') and
      ((j = Length(S)) or not IsWordChar(S[j + 1])) then
    begin
      Inner := Copy(S, i + 1, j - i - 1);
      After := j + 1;
      Exit(True);
    end;
    Inc(j);
  end;
end;

function CleanInline(const S: string): string;
var
  i, j, n, After: Integer;
  Inner, Text, Url, Tick: string;
begin
  Result := '';
  i := 1;
  while i <= Length(S) do
  begin
    { \* and friends: the character itself }
    if (S[i] = '\') and (i < Length(S)) and IsAsciiPunct(S[i + 1]) then
    begin
      Result := Result + S[i + 1];
      Inc(i, 2);
      Continue;
    end;
    { `code`, ``co`de``: the text inside, untouched }
    if S[i] = '`' then
    begin
      n := 0;
      while (i + n <= Length(S)) and (S[i + n] = '`') do
        Inc(n);
      Tick := RepeatStr('`', n);
      j := FindFrom(Tick, S, i + n);
      if j > 0 then
      begin
        Inner := Copy(S, i + n, j - i - n);
        if (Length(Inner) >= 2) and (Inner[1] = ' ') and
          (Inner[Length(Inner)] = ' ') then
          Inner := Copy(Inner, 2, Length(Inner) - 2);
        Result := Result + Inner;
        i := j + n;
      end
      else
      begin
        Result := Result + Tick;
        Inc(i, n);
      end;
      Continue;
    end;
    { ![alt](src): the alt text }
    if (S[i] = '!') and (i < Length(S)) and (S[i + 1] = '[') and
      ParseLink(S, i + 1, Text, Url, After) then
    begin
      Result := Result + CleanInline(Text);
      i := After;
      Continue;
    end;
    { [text](url): "text (url)", or the url alone when that is the text }
    if (S[i] = '[') and ParseLink(S, i, Text, Url, After) then
    begin
      Text := CleanInline(Text);
      if Url = '' then
        Result := Result + Text
      else if (Text = '') or (Text = Url) then
        Result := Result + Url
      else
        Result := Result + Text + ' (' + Url + ')';
      i := After;
      Continue;
    end;
    { <https://...>: the address }
    if S[i] = '<' then
    begin
      j := FindFrom('>', S, i + 1);
      if j > 0 then
      begin
        Inner := Copy(S, i + 1, j - i - 1);
        if (Pos(' ', Inner) = 0) and (StartsWithAt(Inner, 1, 'http://') or
          StartsWithAt(Inner, 1, 'https://') or
          StartsWithAt(Inner, 1, 'mailto:')) then
        begin
          Result := Result + Inner;
          i := j + 1;
          Continue;
        end;
      end;
    end;
    { **bold**, ~~struck~~ }
    if StartsWithAt(S, i, '**') and ParsePair(S, i, '**', Inner, After) then
    begin
      Result := Result + CleanInline(Inner);
      i := After;
      Continue;
    end;
    if StartsWithAt(S, i, '~~') and ParsePair(S, i, '~~', Inner, After) then
    begin
      Result := Result + CleanInline(Inner);
      i := After;
      Continue;
    end;
    { *em* }
    if (S[i] = '*') and ParseEm(S, i, Inner, After) then
    begin
      Result := Result + CleanInline(Inner);
      i := After;
      Continue;
    end;
    Result := Result + S[i];
    Inc(i);
  end;
end;

{ Leading indent in list levels: two spaces or a tab a level, at most 6. }
function IndentLevel(const Raw: string): Integer;
var
  i, Spaces: Integer;
begin
  Spaces := 0;
  for i := 1 to Length(Raw) do
    if Raw[i] = ' ' then
      Inc(Spaces)
    else if Raw[i] = #9 then
      Inc(Spaces, 2)
    else
      Break;
  Result := Spaces div 2;
  if Result > 6 then
    Result := 6;
end;

{ ---, ***, ___ (spaces allowed): three or more of one of them, nothing else. }
function IsRuleLine(const T: string): Boolean;
var
  i, Count: Integer;
  Mark: Char;
begin
  Result := False;
  if T = '' then
    Exit;
  Mark := T[1];
  if not ((Mark = '-') or (Mark = '*') or (Mark = '_')) then
    Exit;
  Count := 0;
  for i := 1 to Length(T) do
    if T[i] = Mark then
      Inc(Count)
    else if T[i] <> ' ' then
      Exit;
  Result := Count >= 3;
end;

{ |---|:--:| -- the line under a table's header. }
function IsTableRule(const T: string): Boolean;
var
  i: Integer;
begin
  Result := (T <> '') and (T[1] = '|') and (Pos('-', T) > 0);
  if Result then
    for i := 1 to Length(T) do
      if not ((T[i] = '|') or (T[i] = '-') or (T[i] = ':') or (T[i] = ' ')) then
        Exit(False);
end;

function MarkdownReadingText(const Md: string): string;
var
  Lines: array of string;
  Body, Raw, T, Item, Fence, Num: string;
  i, n, p, Level, Start: Integer;
  InCode, PendingBlank: Boolean;
  Acc: string;

  procedure Emit(const Line: string);
  begin
    if PendingBlank and (Acc <> '') then
      Acc := Acc + sLineBreak;
    PendingBlank := False;
    if Acc <> '' then
      Acc := Acc + sLineBreak;
    Acc := Acc + Line;
  end;

  procedure Blank;
  begin
    PendingBlank := Acc <> '';
  end;

begin
  Result := '';
  Acc := '';
  if Md = '' then
    Exit;
  Body := StringReplace(Md, #13#10, #10, [rfReplaceAll]);
  Body := StringReplace(Body, #13, #10, [rfReplaceAll]);
  SetLength(Lines, 0);
  Start := 1;
  for i := 1 to Length(Body) + 1 do
    if (i > Length(Body)) or (Body[i] = #10) then
    begin
      SetLength(Lines, Length(Lines) + 1);
      Lines[High(Lines)] := Copy(Body, Start, i - Start);
      Start := i + 1;
    end;

  PendingBlank := False;
  InCode := False;
  Fence := '';
  for i := 0 to High(Lines) do
  begin
    Raw := Lines[i];
    T := Trim(Raw);

    { fenced code: the fence lines go, the code stays as written }
    if InCode then
    begin
      if StartsWithAt(T, 1, Fence) then
      begin
        InCode := False;
        Blank;
      end
      else
        Emit('    ' + TrimRight(Raw));
      Continue;
    end;
    if StartsWithAt(T, 1, '```') or StartsWithAt(T, 1, '~~~') then
    begin
      InCode := True;
      Fence := Copy(T, 1, 3);
      Blank;
      Continue;
    end;

    if T = '' then
    begin
      Blank;
      Continue;
    end;

    { # heading }
    if T[1] = '#' then
    begin
      n := 0;
      while (n < Length(T)) and (T[n + 1] = '#') do
        Inc(n);
      if (n <= 6) and ((n = Length(T)) or (T[n + 1] = ' ')) then
      begin
        Item := Trim(Copy(T, n + 1, MaxInt));
        { a closing run: ## Title ## }
        p := Length(Item);
        while (p >= 1) and (Item[p] = '#') do
          Dec(p);
        if (p < Length(Item)) and ((p = 0) or (Item[p] = ' ')) then
          Item := TrimRight(Copy(Item, 1, p));
        Item := CleanInline(Item);
        Blank;
        Emit(Item);
        if (n <= 2) and (Item <> '') then
        begin
          p := CodePoints(Item);
          if p > UNDERLINE_MAX then
            p := UNDERLINE_MAX;
          if n = 1 then
            Emit(RepeatStr(G_DRULE, p))
          else
            Emit(RepeatStr(G_RULE, p));
        end;
        Continue;
      end;
    end;

    if IsRuleLine(T) then
    begin
      Blank;
      Emit(RepeatStr(G_RULE, RULE_WIDTH));
      Blank;
      Continue;
    end;

    { > quote }
    if T[1] = '>' then
    begin
      Item := Trim(Copy(T, 2, MaxInt));
      if Item = '' then
        Emit(G_BAR)
      else
        Emit(G_BAR + ' ' + CleanInline(Item));
      Continue;
    end;

    Level := IndentLevel(Raw);

    { - item, * item, + item }
    if (Length(T) >= 2) and ((T[1] = '-') or (T[1] = '*') or (T[1] = '+')) and
      (T[2] = ' ') then
    begin
      Item := TrimLeft(Copy(T, 3, MaxInt));
      if StartsWithAt(Item, 1, '[ ] ') or (Item = '[ ]') then
        Item := G_BOX + ' ' + CleanInline(Trim(Copy(Item, 4, MaxInt)))
      else if StartsWithAt(Item, 1, '[x] ') or StartsWithAt(Item, 1, '[X] ') or
        (Item = '[x]') or (Item = '[X]') then
        Item := G_BOXDONE + ' ' + CleanInline(Trim(Copy(Item, 4, MaxInt)))
      else
        Item := G_BULLET + ' ' + CleanInline(Item);
      Emit(RepeatStr('  ', Level) + TrimRight(Item));
      Continue;
    end;

    { 1. item, 1) item }
    p := 1;
    while (p <= Length(T)) and (p <= 9) and IsDigitChar(T[p]) do
      Inc(p);
    if (p > 1) and (p < Length(T)) and ((T[p] = '.') or (T[p] = ')')) and
      (T[p + 1] = ' ') then
    begin
      Num := Copy(T, 1, p - 1);
      Emit(RepeatStr('  ', Level) + Num + '. ' +
        CleanInline(TrimLeft(Copy(T, p + 2, MaxInt))));
      Continue;
    end;

    if IsTableRule(T) then
      Continue;

    Emit(CleanInline(T));
  end;
  Result := Acc;
end;

end.
