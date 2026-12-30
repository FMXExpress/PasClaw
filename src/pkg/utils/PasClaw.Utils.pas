{
  PasClaw.Utils - small helpers used across the codebase.
  Mirrors pieces of pkg/utils in picoclaw.
}
unit PasClaw.Utils;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes, DateUtils;

type
  (* Canonical dynamic string array. FPC's SysUtils already exports a
     TStringArray that every FPC unit shares, so the per-unit local defs were
     all Delphi-only -- the duplication (and dcc64's E2010/E2250 "distinct
     named type" collisions) only ever bit the Delphi build. Mirror that here:
     alias the RTL type on FPC (so PasClaw.Utils.TStringArray is literally
     SysUtils.TStringArray and adds no second type), and provide the ONE
     canonical definition on Delphi, which the former definers now alias.
     PasClaw.Utils depends only on the RTL, so it is safe to use anywhere
     without a cycle. *)
  {$IFDEF FPC}
  TStringArray = SysUtils.TStringArray;
  {$ELSE}
  TStringArray = array of string;
  {$ENDIF}

function DupStr(const S: string; Count: Integer): string;
function VisibleLength(const S: string): Integer;
(* Right-pad S with spaces until its visible length reaches W. Same
   shape as PasClaw.CliUI.PadRight, but exposed from Utils so the
   positioned TUI's chat pane can use it without dragging in the
   CliUI dependency. ANSI escape sequences in S contribute zero to
   the visible length, so a styled line still pads correctly. *)
function PadVisibleRight(const S: string; W: Integer): string;
(* Carve a visible-width-bounded prefix off S. Returns the prefix
   whose visible length is <= MaxVis, with all ANSI escape
   sequences encountered in that span emitted intact (escapes
   contribute zero visible width). Remainder is whatever bytes
   remain in S beyond the prefix; the caller iterates by feeding
   Remainder back in until it's empty. A trailing ANSI reset is
   appended to the prefix when any escape was emitted, so the
   prefix is self-contained -- subsequent output doesn't inherit
   leftover styling from a mid-line wrap. *)
function TruncateVisible(const S: string; MaxVis: Integer;
                         out Remainder: string): string;
(* Keep the TAIL of S within MaxVis visible columns by dropping whole
   leading code points. For an input line, where the cursor end is what
   the operator is looking at. Never splits a multi-byte / multi-unit
   character or a wide one. *)
function TruncateVisibleTail(const S: string; MaxVis: Integer): string;

(* Terminal cell width of one code point IN ISOLATION: 2 for East Asian
   Wide / Fullwidth (CJK, Hangul, fullwidth forms, most emoji), 0 for
   combining marks, zero-width joiners / spaces and variation selectors,
   1 otherwise. A following variation selector changes the answer -- see
   the width helpers, which handle the pair. The width helpers
   above sum this, so a line of Chinese pads and wraps in cells rather
   than in characters -- the positioned TUI overflowed its rows and
   under-padded them before, because a 3-byte 你 counted as one column
   and rendered as two. Control characters count 1, matching what the
   byte-counting version did, so nothing that passed before changes. *)
function CodePointCellWidth(CP: Integer): Integer;

(* UTF-8 by the byte, for callers that receive a byte stream -- the
   Delphi TUI on POSIX gets one byte per GetKey and has to reassemble
   the character itself. Utf8SeqLen: bytes in the sequence this lead
   byte starts (1 for ASCII, 2..4, 0 for a continuation byte or an
   invalid lead such as $C0/$C1/$F5+). Utf8DecodeCodePoint: decode a
   complete sequence, rejecting a wrong length, bad continuation bytes,
   overlong forms and surrogates. Seq holds one byte per Char so the
   same code serves an AnsiString on FPC and a UnicodeString of byte
   values on Delphi. *)
function Utf8SeqLen(Lead: Byte): Integer;
function Utf8DecodeCodePoint(const Seq: string; out CP: Integer): Boolean;
function HasPrefix(const S, Prefix: string): Boolean;
function HasSuffix(const S, Suffix: string): Boolean;
function TrimQuotes(const S: string): string;

{ S as one word for a POSIX shell: in single quotes, where the shell
  expands nothing -- not $(...), not backticks, not $VAR -- with each
  single quote in S written '\''. For a command line that must go through
  /bin/sh (libc's system) with text from elsewhere in it. }
function ShellSingleQuote(const S: string): string;

(* S as one argument of a Windows command line, quoted the way the C
   runtime and CommandLineToArgvW read it back: in double quotes when it
   is empty or has a space, tab or quote; a quote inside as \", and the
   backslashes before a quote or the closing quote doubled. The inverse
   of SplitWindowsCommandLine. Pure, for the unit test. *)
function WindowsQuoteArg(const S: string): string;

(* A Windows command line split into its arguments by the C runtime's
   rules (what CommandLineToArgvW, Python, PowerShell 7 and Node expect a
   program to do): arguments end at a space or tab outside quotes; 2n
   backslashes before a quote are n and the quote opens or closes quoting,
   2n+1 are n and a literal quote; other backslashes are literal; inside
   quotes "" is a literal quote. The program name, the first item, is read
   up to a space outside quotes with no escapes. Pure, for the unit test. *)
function SplitWindowsCommandLine(const CmdLine: string): TArray<string>;

(* This process's arguments, without the program name. On Windows they are
   read from the command line by SplitWindowsCommandLine: Delphi's
   ParamStr treats every quote as a toggle and drops it, so an argument
   with a quote in it -- JSON for `pasclaw __tool` -- could not reach a
   command at all ('{\"limit\":2}' arrived as {\limit\:2}). Elsewhere,
   ParamStr: the kernel hands over the array as is. *)
function ProgramArgs: TArray<string>;
function EnsureDir(const Path: string): Boolean;
function ExpandHome(const Path: string): string;
function HomeDir: string;
function JoinPath(const A, B: string): string;
function FileExistsCI(const Path: string): Boolean;
(* A TSearchRec's last-write time, local, as a TDateTime. Delphi marks the
   DOS-date Time field deprecated and platform-specific and offers
   TimeStamp; FPC keeps Time, which is what PasClaw always read there. *)
function SearchRecDateTime(const SR: TSearchRec): TDateTime;
(* A file time as a change-detection key: digits only, millisecond
   resolution, the same under any locale. *)
function DateTimeKey(const DT: TDateTime): string;
(* Path's last-write time as a DateTimeKey, or '-1' when there is no such
   file -- what the deprecated one-argument FileAge gave. *)
function FileTimeKey(const Path: string): string;
{ UTF-8 bytes as a string, with no trip through the system code page:
  FPC keeps the bytes and tags them CP_UTF8, Delphi decodes. Never raises. }
function UTF8BytesToStr(const B: TBytes): string;
function ReadFileText(const Path: string): string;
{ True when B is well-formed UTF-8 (used by ReadFileText to pick a Latin-1
  fallback for non-UTF-8 files; exposed for tests). }
function BytesAreValidUTF8(const B: TBytes): Boolean;
{ S cut to at most MaxLen string elements without splitting a character:
  under FPC (UTF-8 strings) the cut backs off continuation bytes, under
  Delphi (UTF-16) it backs off a dangling high surrogate. The result stays
  valid text for a JSON encoder or a strict reader. }
function Utf8SafeTruncate(const S: string; MaxLen: Integer): string;
(* The last MaxLen string elements of S, never starting inside a
   character: the start moves forward past continuation bytes (FPC) or a
   low surrogate (Delphi), so the tail can come out a little shorter. The
   counterpart of Utf8SafeTruncate for "keep the end" cuts. *)
function Utf8SafeTail(const S: string; MaxLen: Integer): string;
(* The 1-based index of the start of the character that S[I] belongs to:
   I itself when it starts one, else moved back over at most three
   continuation bytes (FPC) or onto the high surrogate (Delphi). I below 1
   gives 1; I past the end gives Length(S) + 1 (the end is a boundary).
   For slicing by offset, where a caller's offset can land mid-character. *)
function Utf8CharStart(const S: string; I: Integer): Integer;
(* S with every ill-formed UTF-8 sequence replaced by U+FFFD (EF BF BD):
   a stray continuation byte, a lead byte the next bytes do not complete
   (one U+FFFD for the lead and the continuation bytes it did get, the
   "maximal subpart" rule), an overlong form, a surrogate, anything past
   U+10FFFF. Well-formed text comes back as the same string, unallocated.
   Delphi (UTF-16): an unpaired surrogate becomes U+FFFD. For every LLM
   request body: one bad byte in a tool result made Anthropic answer 400
   "invalid unicode code point" and the turn stopped. *)
function Utf8Scrub(const S: string): string;
(* Which script interpreters (python3, python, node, perl, ruby, php) are on
   PathVar, as a line for the model: "Interpreters installed here: perl. Not
   installed: python3, node, ruby, php -- do not call those." The Docker
   image has bash and Debian's perl-base and nothing else, and a model told
   nothing wrote python3, then perl, into execute_code; PasClaw's own
   execute_code text named python3 as its example. On Windows the Store's
   python.exe stub (WindowsApps) is not an interpreter. *)
function InterpretersNoteFor(const PathVar: string): string;
{ InterpretersNoteFor this process's PATH, worked out once. }
function InterpretersNote: string;
{ True when Name (one of the interpreters above) is on this process's PATH;
  python3 also counts a "python". Worked out once, with InterpretersNote. }
function InterpreterInstalled(const Name: string): Boolean;
procedure WriteFileText(const Path, Content: string);
(* WriteFileText's content, put in place in one step: written to a file
   beside Path, then renamed over it, so a reader sees the old text or the
   new, never a file cut short -- and a crash mid-write leaves the old one.
   For config.json, which the gateway, the CLI and the web UI read while
   others save it (a setup-wizard test read it empty, and the gateway's own
   SavedConfigJSON falls back to its in-memory copy on a bad read). The
   file's mode is kept (a 0600 config.json stays 0600), and on Unix the text
   is never in a file more readable than it while it is saved; a symbolic
   link is written through, as WriteFileText does, rather than replaced.
   Where no one-step rename is to hand it is WriteFileText. *)
procedure WriteFileTextAtomic(const Path, Content: string);
{ On Windows, convert '/' to '\' so RTL path parsing (ExtractFilePath,
  ForceDirectories) handles paths the model passes with forward slashes
  (it copies them from fs_read's "path" output). Without this,
  ExtractFilePath('a/b/c.pas') returns '' on Windows and ForceDirectories
  raises "Unable to create directory". On POSIX '\' is a legal filename
  char, so the path is returned untouched. }
function NormalizePathSep(const P: string): string;
function SplitToList(const S: string; Sep: Char): TStringList;
function NowIsoUtc: string;
(* The same stamp, Minutes from now (negative = ago). Two stamps of this
   one fixed shape compare correctly as strings, which is what lets a
   lease's expiry be checked with `<` and no date parsing. *)
function IsoUtcInMinutes(Minutes: Integer): string;

{ Local wall-clock time with its UTC offset and the UTC equivalent, e.g.
  "Thu 2026-08-14 12:25:33 UTC+02:00 (2026-08-14T10:25:33Z)".

  Exists because a model with no stated time falls back to its training
  cutoff, which silently corrupts date arithmetic, "is this still the
  latest version" judgements, relative-time reasoning, and anything
  schedule-shaped. Day-of-week is included because "next Monday" is a
  question models actually get asked. }
function NowStampWithZone: string;

(* Tag S as carrying CP_UTF8 bytes without rewriting them. No-op on
   Delphi (string = UnicodeString, codepages don't apply) and on any
   platform where the string is empty.

   Why this exists. Under FPC {$MODE DELPHI}, `string` is still
   `AnsiString` (1-byte elements) -- it carries a codepage tag.
   Strings produced by `TStringStream(... TEncoding.UTF8).DataString`,
   by `Indy` response reads, and by `fpjson`'s `.Get('field', '')`
   path come out tagged **CP_NONE / 0 (system default)**, even though
   their bytes are valid UTF-8. Downstream code that does
   codepage-aware conversion -- `TEncoding.UTF8.GetBytes(s)`,
   string-concat across mismatched codepages, AnsiString-aware
   I/O -- sees the system tag, interprets the UTF-8 bytes as the
   system codepage (CP1252 on Windows), and re-encodes to UTF-8.
   Result: classic mojibake on the wire and in the terminal --
   `é` (UTF-8 `C3 A9`) becomes `Ã©` (`C3 83 C2 A9`).

   Calling TagUTF8 at every boundary where bytes enter the program
   (HTTP response read, file read, env var, JSON parse output) keeps
   the tag honest. The bytes themselves are untouched -- only the
   `StringCodePage(s)` metadata flips from 0 → 65001. *)
procedure TagUTF8(var S: string); inline;

(* Names the SQLite binding THIS build actually uses, for the
   "index unavailable" diagnostics in memory_search / kb_search /
   session_search and their gateway equivalents.

   Those messages used to say "libsqlite3 missing or unreadable" on
   every target. That is true of the FPC build (sqldb + sqlite3conn
   resolve the shared library at runtime) and of Delphi's Linux64
   target, but it is flatly wrong for the Delphi Windows / macOS /
   mobile build: PasClaw.dpr links FireDAC.Phys.SQLiteWrapper.Stat,
   which statically links SQLite into the exe, so there is no
   sqlite3.dll for the user to go find. Sending them off to install
   one wastes their time and hides the real cause, which on that
   target is always an unwritable path or a corrupt db file.

   The result is embedded inside a parenthetical and inside the
   gateway's hand-built JSON error bodies, so it must stay free of
   double quotes and backslashes. sqlite_hint_tests enforces that. *)
function SqliteBackendHint: string;

(* Renders the reason an index failed to open, for the user-facing
   "unavailable" message.

   Detail is whatever the index captured from the exception that
   actually killed the Open -- "unable to open database file",
   "file is not a database", "cannot load SQLite client library".
   That beats any guess we could make, so it wins when present.
   SqliteBackendHint is the fallback for the paths that can return
   False without raising. *)
function SqliteOpenFailureReason(const Detail: string): string;

(* How to get SQLite where the FPC build loads it at run time: on Linux
   the runtime package's name per distribution (only that package is
   needed -- PasClaw.SqliteLib loads libsqlite3.so.0 when the -dev
   package's libsqlite3.so is not there). '' where SQLite is linked in.
   No double quotes or backslashes: it lands in hand-built JSON. *)
function SqliteInstallHint: string;

implementation

{$IFDEF FPC}{$IFDEF UNIX}
uses
  BaseUnix;
{$ENDIF}{$ENDIF}

function SqliteBackendHint: string;
begin
  {$IFDEF FPC}
    {$IFDEF MSWINDOWS}
    Result := 'sqlite3.dll not on PATH, or not loadable';
    {$ELSE}
    Result := 'libsqlite3 not installed, or not loadable -- ' + SqliteInstallHint;
    {$ENDIF}
  {$ELSE}
    {$IFDEF LINUX}
    { Delphi Linux64: RAD Studio ships no static SQLite wrapper for this
      target, so PasClaw.dpr excludes it and FireDAC falls back to the
      dynamic libsqlite3.so link. }
    Result := 'libsqlite3.so not installed, or not loadable';
    {$ELSE}
    Result := 'db path unwritable or file corrupt -- SQLite is linked ' +
              'statically here, so no sqlite3.dll is involved';
    {$ENDIF}
  {$ENDIF}
end;

function SqliteInstallHint: string;
begin
  {$IFDEF FPC}
    {$IF DEFINED(MSWINDOWS)}
    Result := 'put sqlite3.dll (sqlite.org) next to pasclaw or on PATH';
    {$ELSEIF DEFINED(DARWIN)}
    Result := 'macOS ships it in /usr/lib; PASCLAW_SQLITE_LIB names another';
    {$ELSE}
    Result := 'install the SQLite library: apt install libsqlite3-0, ' +
              'dnf install sqlite-libs, pacman -S sqlite, apk add sqlite-libs ' +
              'or zypper install libsqlite3-0 (PASCLAW_SQLITE_LIB names another)';
    {$IFEND}
  {$ELSE}
    {$IFDEF LINUX}
    Result := 'install the SQLite library with its development link: ' +
              'apt install libsqlite3-dev, dnf install sqlite-devel';
    {$ELSE}
    Result := '';
    {$ENDIF}
  {$ENDIF}
end;

function SqliteOpenFailureReason(const Detail: string): string;
var
  i: Integer;
begin
  Result := Trim(Detail);
  if Result = '' then
  begin
    Result := SqliteBackendHint;
    Exit;
  end;
  { the driver could not load the library at all (FPC: "Can not load
    SQLite client library ..."): say what to install }
  if ((Pos('client library', Result) > 0) or (Pos('load SQLite', Result) > 0) or
      (Pos('libsqlite3', Result) > 0)) and (SqliteInstallHint <> '') and
     (Pos(SqliteInstallHint, Result) = 0) then
    Result := Result + ' -- ' + SqliteInstallHint;
  { Three gateway call sites concatenate this into a hand-built JSON
    body, and driver messages are not under our control -- neutralise
    the two bytes that would break out of the string literal. Newlines
    go too: these land in one-line tool errors. }
  for i := 1 to Length(Result) do
    if (Result[i] = '"') or (Result[i] = '\') or
       (Result[i] = #10) or (Result[i] = #13) then
      Result[i] := ' ';
end;

procedure TagUTF8(var S: string);
begin
  if S = '' then Exit;
  {$IFDEF FPC}
  { SetCodePage with Convert=False retags the AnsiString in place
    without touching the underlying bytes -- exactly the boundary
    behaviour we want. Convert=True would re-encode through the
    current tag's codepage and corrupt anything already-UTF-8 that
    was mis-tagged as CP_0; we do NOT want that. }
  SetCodePage(RawByteString(S), CP_UTF8, False);
  {$ENDIF}
  { Delphi modern: string = UnicodeString, no codepage tag --
    nothing to do, the inline compiler will collapse the call. }
end;

function DupStr(const S: string; Count: Integer): string;
var
  i: Integer;
begin
  Result := '';
  for i := 1 to Count do Result := Result + S;
end;

function Utf8SeqLen(Lead: Byte): Integer;
begin
  if Lead < $80 then Result := 1
  else if (Lead >= $C2) and (Lead <= $DF) then Result := 2
  else if (Lead >= $E0) and (Lead <= $EF) then Result := 3
  else if (Lead >= $F0) and (Lead <= $F4) then Result := 4
  else Result := 0;
end;

function Utf8DecodeCodePoint(const Seq: string; out CP: Integer): Boolean;
var
  L, i, B: Integer;
begin
  Result := False;
  CP := 0;
  if Seq = '' then Exit;
  L := Utf8SeqLen(Ord(Seq[1]) and $FF);
  if (L = 0) or (Length(Seq) <> L) then Exit;
  B := Ord(Seq[1]) and $FF;
  case L of
    1: CP := B;
    2: CP := B and $1F;
    3: CP := B and $0F;
    4: CP := B and $07;
  end;
  for i := 2 to L do
  begin
    B := Ord(Seq[i]) and $FF;
    if (B and $C0) <> $80 then Exit;
    CP := (CP shl 6) or (B and $3F);
  end;
  { Overlong forms and UTF-16 surrogates are not valid scalar values. }
  case L of
    2: if CP < $80 then Exit;
    3: if (CP < $800) or ((CP >= $D800) and (CP <= $DFFF)) then Exit;
    4: if (CP < $10000) or (CP > $10FFFF) then Exit;
  end;
  Result := True;
end;

function CodePointCellWidth(CP: Integer): Integer;
begin
  { Zero-width: combining marks, ZW space/joiners, variation selectors. }
  if ((CP >= $0300) and (CP <= $036F)) or
     ((CP >= $200B) and (CP <= $200F)) or
     (CP = $2060) or (CP = $FEFF) or
     ((CP >= $FE00) and (CP <= $FE0F)) or
     ((CP >= $FE20) and (CP <= $FE2F)) then
    Exit(0);
  { Wide / fullwidth (East Asian Width W and F) plus the emoji blocks
    terminals draw two cells wide. }
  if ((CP >= $1100)  and (CP <= $115F))  or
     ((CP >= $2E80)  and (CP <= $A4CF) and (CP <> $303F)) or
     ((CP >= $AC00)  and (CP <= $D7A3))  or
     ((CP >= $F900)  and (CP <= $FAFF))  or
     ((CP >= $FE30)  and (CP <= $FE4F))  or
     ((CP >= $FF00)  and (CP <= $FF60))  or
     ((CP >= $FFE0)  and (CP <= $FFE6))  or
     ((CP >= $1F300) and (CP <= $1F64F)) or
     ((CP >= $1F680) and (CP <= $1F6FF)) or
     ((CP >= $1F900) and (CP <= $1FAFF)) or
     ((CP >= $20000) and (CP <= $3FFFD)) then
    Exit(2);
  Result := 1;
end;

(* Step one code point through S starting at index i (1-based), leaving
   i just past it. FPC: S is UTF-8 bytes; a stray continuation byte or a
   truncated / malformed sequence yields U+FFFD and advances one byte,
   so bad input costs one column rather than an exception. Delphi: S is
   UTF-16; a surrogate pair is combined, a lone surrogate passes through
   as itself. *)
function NextCodePoint(const S: string; var i: Integer; out CP: Integer): Boolean;
{$IFDEF FPC}
var
  L: Integer;
begin
  Result := False;
  CP := 0;
  if i > Length(S) then Exit;
  L := Utf8SeqLen(Byte(S[i]));
  if (L = 0) or (i + L - 1 > Length(S)) or
     (not Utf8DecodeCodePoint(Copy(S, i, L), CP)) then
  begin
    CP := $FFFD;
    Inc(i);
    Exit(True);
  end;
  Inc(i, L);
  Result := True;
end;
{$ELSE}
var
  W1, W2: Integer;
begin
  Result := False;
  CP := 0;
  if i > Length(S) then Exit;
  W1 := Ord(S[i]);
  Inc(i);
  if (W1 >= $D800) and (W1 <= $DBFF) and (i <= Length(S)) then
  begin
    W2 := Ord(S[i]);
    if (W2 >= $DC00) and (W2 <= $DFFF) then
    begin
      CP := $10000 + ((W1 - $D800) shl 10) + (W2 - $DC00);
      Inc(i);
      Exit(True);
    end;
  end;
  CP := W1;
  Result := True;
end;
{$ENDIF}

(* Cell width of the code point just read, consuming a variation selector
   that follows it.

   VS16 (U+FE0F) promotes a text-presentation glyph to its two-cell emoji
   form: U+2764 is a one-cell heart, U+2764 U+FE0F is the two-cell emoji
   one. VS15 (U+FE0E) forces the one-cell text form. Counting the base as
   1 and the selector as 0 reported one cell where terminals draw two,
   which under-pads the row and truncates a column too late. Codex P2 on
   PR #597.

   i advances past the selector, so a caller copying S[Start..i-1] keeps
   the base and its selector together -- splitting them would change how
   the run renders.

   Not handled: ZWJ sequences (a family emoji is several code points
   joined by U+200D). Terminals disagree on those, so guessing a width
   would trade one wrong answer for another. *)
function WidthWithSelector(const S: string; var i: Integer; CP: Integer): Integer;
var
  j, Sel: Integer;
begin
  Result := CodePointCellWidth(CP);
  if Result = 0 then Exit;   { the selector itself, or a combining mark }
  j := i;
  if NextCodePoint(S, j, Sel) then
  begin
    if Sel = $FE0F then begin Result := 2; i := j; end
    else if Sel = $FE0E then begin Result := 1; i := j; end;
  end;
end;

function VisibleLength(const S: string): Integer;
{ Strip ANSI escapes and count terminal cells. Iterates code points so a
  wide character counts two cells and a combining mark none -- see
  CodePointCellWidth for why the byte-per-column version was wrong. }
var
  i, CP: Integer;
  inEsc: Boolean;
begin
  Result := 0;
  inEsc := False;
  i := 1;
  while NextCodePoint(S, i, CP) do
  begin
    if inEsc then
    begin
      if CP = Ord('m') then inEsc := False;
      Continue;
    end;
    if CP = 27 then { ESC }
    begin
      inEsc := True;
      Continue;
    end;
    Inc(Result, WidthWithSelector(S, i, CP));
  end;
end;

function PadVisibleRight(const S: string; W: Integer): string;
var
  Vis: Integer;
begin
  Vis := VisibleLength(S);
  if Vis >= W then Result := S
  else             Result := S + StringOfChar(' ', W - Vis);
end;

function TruncateVisible(const S: string; MaxVis: Integer;
                         out Remainder: string): string;
var
  i, Start, CP, n, w: Integer;
  inEsc, anyEsc: Boolean;
begin
  Result    := '';
  Remainder := '';
  n         := 0;
  inEsc     := False;
  anyEsc    := False;
  i         := 1;
  while i <= Length(S) do
  begin
    Start := i;
    if not NextCodePoint(S, i, CP) then Break;
    if inEsc then
    begin
      Result := Result + Copy(S, Start, i - Start);
      if CP = Ord('m') then inEsc := False;
      Continue;
    end;
    if CP = 27 then
    begin
      Result := Result + Copy(S, Start, i - Start);
      inEsc  := True;
      anyEsc := True;
      Continue;
    end;
    { A wide character that would straddle the boundary stays whole
      and moves to the remainder -- never half a 你 on each row, and
      never a base separated from its variation selector. }
    w := WidthWithSelector(S, i, CP);
    if n + w > MaxVis then
    begin
      i := Start;
      Break;
    end;
    Inc(n, w);
    Result := Result + Copy(S, Start, i - Start);
  end;
  { Emit a final ANSI reset on the prefix when we opened any
    escapes -- otherwise a wrap mid-styled-run would carry the
    color into the padding / next pane row. Cheap and idempotent. }
  if anyEsc then Result := Result + #27 + '[0m';
  if i <= Length(S) then
    Remainder := Copy(S, i, MaxInt);
end;

function TruncateVisibleTail(const S: string; MaxVis: Integer): string;
var
  i, CP: Integer;
begin
  Result := S;
  while (Result <> '') and (VisibleLength(Result) > MaxVis) do
  begin
    i := 1;
    if not NextCodePoint(Result, i, CP) then Break;
    Result := Copy(Result, i, MaxInt);
  end;
end;

function HasPrefix(const S, Prefix: string): Boolean;
begin
  Result := (Length(S) >= Length(Prefix)) and
            (Copy(S, 1, Length(Prefix)) = Prefix);
end;

function HasSuffix(const S, Suffix: string): Boolean;
begin
  Result := (Length(S) >= Length(Suffix)) and
            (Copy(S, Length(S) - Length(Suffix) + 1, Length(Suffix)) = Suffix);
end;

function TrimQuotes(const S: string): string;
begin
  Result := S;
  if (Length(Result) >= 2) and
     (((Result[1] = '"') and (Result[Length(Result)] = '"')) or
      ((Result[1] = '''') and (Result[Length(Result)] = ''''))) then
    Result := Copy(Result, 2, Length(Result) - 2);
end;

function ShellSingleQuote(const S: string): string;
begin
  { #39 is the single quote: ' closes the quoting, \' is a literal one,
    ' opens it again }
  Result := #39 + StringReplace(S, #39, #39'\'#39#39, [rfReplaceAll]) + #39;
end;

function WindowsQuoteArg(const S: string): string;
var
  i, K, N: Integer;
  NeedQuotes: Boolean;
begin
  NeedQuotes := S = '';
  for i := 1 to Length(S) do
    if CharInSet(S[i], [' ', #9, #10, #11, '"']) then
    begin
      NeedQuotes := True;
      Break;
    end;
  if not NeedQuotes then Exit(S);
  Result := '"';
  N := Length(S);
  i := 1;
  while i <= N do
  begin
    K := 0;
    while (i + K <= N) and (S[i + K] = '\') do Inc(K);
    if i + K > N then
    begin
      { trailing backslashes: doubled, so the closing quote stays one }
      Result := Result + DupStr('\', 2 * K);
      Break;
    end;
    if S[i + K] = '"' then
      Result := Result + DupStr('\', 2 * K + 1) + '"'
    else
      Result := Result + DupStr('\', K) + S[i + K];
    i := i + K + 1;
  end;
  Result := Result + '"';
end;

function SplitWindowsCommandLine(const CmdLine: string): TArray<string>;
var
  i, K, N: Integer;
  InQuote: Boolean;
  Arg: string;
  Count: Integer;

  procedure Add(const A: string);
  begin
    if Count = Length(Result) then SetLength(Result, Count * 2 + 4);
    Result[Count] := A;
    Inc(Count);
  end;

begin
  Result := nil;
  Count := 0;
  N := Length(CmdLine);
  i := 1;
  while (i <= N) and CharInSet(CmdLine[i], [' ', #9]) do Inc(i);
  if i > N then Exit;
  { the program name: quotes toggle, no escapes }
  Arg := '';
  InQuote := False;
  while (i <= N) and (InQuote or not CharInSet(CmdLine[i], [' ', #9])) do
  begin
    if CmdLine[i] = '"' then InQuote := not InQuote
    else Arg := Arg + CmdLine[i];
    Inc(i);
  end;
  Add(Arg);
  while True do
  begin
    while (i <= N) and CharInSet(CmdLine[i], [' ', #9]) do Inc(i);
    if i > N then Break;
    Arg := '';
    InQuote := False;
    while (i <= N) and (InQuote or not CharInSet(CmdLine[i], [' ', #9])) do
    begin
      if CmdLine[i] = '\' then
      begin
        K := 0;
        while (i + K <= N) and (CmdLine[i + K] = '\') do Inc(K);
        if (i + K <= N) and (CmdLine[i + K] = '"') then
        begin
          Arg := Arg + DupStr('\', K div 2);
          if Odd(K) then
          begin
            Arg := Arg + '"';
            i := i + K + 1;
          end
          else
            i := i + K;   { the quote, next, opens or closes quoting }
        end
        else
        begin
          Arg := Arg + DupStr('\', K);
          i := i + K;
        end;
      end
      else if CmdLine[i] = '"' then
      begin
        if InQuote and (i < N) and (CmdLine[i + 1] = '"') then
        begin
          Arg := Arg + '"';
          Inc(i, 2);
        end
        else
        begin
          InQuote := not InQuote;
          Inc(i);
        end;
      end
      else
      begin
        Arg := Arg + CmdLine[i];
        Inc(i);
      end;
    end;
    Add(Arg);
  end;
  SetLength(Result, Count);
end;

{$IFDEF MSWINDOWS}
function GetCommandLineW: PWideChar; stdcall; external 'kernel32.dll' name 'GetCommandLineW';
{$ENDIF}

function ProgramArgs: TArray<string>;
var
  i: Integer;
  {$IFDEF MSWINDOWS}
  All: TArray<string>;
  {$ENDIF}
begin
  {$IFDEF MSWINDOWS}
  {$IFDEF FPC}
  All := SplitWindowsCommandLine(string(UTF8Encode(UnicodeString(GetCommandLineW))));
  {$ELSE}
  All := SplitWindowsCommandLine(string(GetCommandLineW));
  {$ENDIF}
  if Length(All) > 0 then
  begin
    SetLength(Result, Length(All) - 1);
    for i := 1 to High(All) do Result[i - 1] := All[i];
    Exit;
  end;
  {$ENDIF}
  SetLength(Result, ParamCount);
  for i := 1 to ParamCount do Result[i - 1] := ParamStr(i);
end;

function HomeDir: string;
begin
  Result := SysUtils.GetEnvironmentVariable('HOME');
  if Result = '' then
    Result := SysUtils.GetEnvironmentVariable('USERPROFILE');
  if Result = '' then
    Result := GetCurrentDir;
end;

function ExpandHome(const Path: string): string;
begin
  if (Path <> '') and (Path[1] = '~') then
    Result := HomeDir + Copy(Path, 2, MaxInt)
  else
    Result := Path;
end;

function JoinPath(const A, B: string): string;
begin
  if A = '' then Exit(B);
  if B = '' then Exit(A);
  if (A[Length(A)] = PathDelim) or (A[Length(A)] = '/') then
    Result := A + B
  else
    Result := A + PathDelim + B;
end;

function EnsureDir(const Path: string): Boolean;
begin
  if DirectoryExists(Path) then Exit(True);
  Result := ForceDirectories(Path);
end;

function FileExistsCI(const Path: string): Boolean;
begin
  Result := FileExists(Path);
end;

function SearchRecDateTime(const SR: TSearchRec): TDateTime;
begin
  {$IFDEF FPC}
  Result := FileDateToDateTime(SR.Time);
  {$ELSE}
  Result := SR.TimeStamp;
  {$ENDIF}
end;

function DateTimeKey(const DT: TDateTime): string;
begin
  Result := FormatDateTime('yyyymmddhhnnsszzz', DT);
end;

function FileTimeKey(const Path: string): string;
var
  DT: TDateTime;
begin
  if FileAge(Path, DT) then
    Result := DateTimeKey(DT)
  else
    Result := '-1';
end;

function NormalizePathSep(const P: string): string;
begin
  {$IFDEF MSWINDOWS}
  Result := StringReplace(P, '/', '\', [rfReplaceAll]);
  {$ELSE}
  Result := P;
  {$ENDIF}
end;

function Utf8SafeTruncate(const S: string; MaxLen: Integer): string;
var
  n: Integer;
begin
  if Length(S) <= MaxLen then Exit(S);
  n := MaxLen;
  if n < 0 then n := 0;
  {$IFDEF FPC}
  while (n > 0) and ((Byte(S[n + 1]) and $C0) = $80) do Dec(n);
  {$ELSE}
  if (n > 0) and (Ord(S[n]) >= $D800) and (Ord(S[n]) <= $DBFF) then Dec(n);
  {$ENDIF}
  Result := Copy(S, 1, n);
end;

function Utf8SafeTail(const S: string; MaxLen: Integer): string;
var
  Start: Integer;
begin
  if Length(S) <= MaxLen then Exit(S);
  if MaxLen <= 0 then Exit('');
  Start := Length(S) - MaxLen + 1;
  {$IFDEF FPC}
  while (Start <= Length(S)) and ((Byte(S[Start]) and $C0) = $80) do Inc(Start);
  {$ELSE}
  if (Ord(S[Start]) >= $DC00) and (Ord(S[Start]) <= $DFFF) then Inc(Start);
  {$ENDIF}
  Result := Copy(S, Start, MaxInt);
end;

function Utf8CharStart(const S: string; I: Integer): Integer;
{$IFDEF FPC}
var
  Back: Integer;
{$ENDIF}
begin
  if I < 1 then Exit(1);
  if I > Length(S) then Exit(Length(S) + 1);
  {$IFDEF FPC}
  Back := 0;
  while (I > 1) and (Back < 3) and ((Byte(S[I]) and $C0) = $80) do
  begin
    Dec(I);
    Inc(Back);
  end;
  { Only a real lead byte makes the walk back count: over a run of stray
    continuation bytes, the original index is as good a boundary as any. }
  if (Back > 0) and (Utf8SeqLen(Byte(S[I])) <= Back) then Inc(I, Back);
  {$ELSE}
  if (I > 1) and (Ord(S[I]) >= $DC00) and (Ord(S[I]) <= $DFFF) and
     (Ord(S[I - 1]) >= $D800) and (Ord(S[I - 1]) <= $DBFF) then Dec(I);
  {$ENDIF}
  Result := I;
end;

{$IFDEF FPC}
(* Length of the well-formed sequence at S[I], or 0 with Bad set to the
   bytes of the ill-formed part to replace (at least 1). *)
function Utf8WellFormedAt(const S: string; I: Integer; out Bad: Integer): Integer;
var
  B, C, Lo, Hi: Byte;
  N, K: Integer;
begin
  B := Byte(S[I]);
  Bad := 1;
  if B < $80 then Exit(1);
  N := Utf8SeqLen(B);
  if N = 0 then Exit(0);
  Lo := $80; Hi := $BF;
  case B of
    $E0: Lo := $A0;   { overlong }
    $ED: Hi := $9F;   { surrogates }
    $F0: Lo := $90;   { overlong }
    $F4: Hi := $8F;   { past U+10FFFF }
  end;
  for K := 1 to N - 1 do
  begin
    if I + K > Length(S) then begin Bad := K; Exit(0); end;
    C := Byte(S[I + K]);
    if (C < Lo) or (C > Hi) then begin Bad := K; Exit(0); end;
    Lo := $80; Hi := $BF;
  end;
  Result := N;
end;
{$ENDIF}

function Utf8Scrub(const S: string): string;
{$IFDEF FPC}
var
  i, j, n, Bad, L: Integer;
  First: Integer;
begin
  L := Length(S);
  First := 0;
  i := 1;
  while i <= L do
  begin
    if Byte(S[i]) < $80 then begin Inc(i); Continue; end;
    n := Utf8WellFormedAt(S, i, Bad);
    if n = 0 then begin First := i; Break; end;
    Inc(i, n);
  end;
  if First = 0 then Exit(S);
  { Each ill-formed part (one byte or more) becomes three bytes. }
  SetLength(Result, L * 3);
  if First > 1 then Move(S[1], Result[1], First - 1);
  j := First;
  i := First;
  while i <= L do
  begin
    n := Utf8WellFormedAt(S, i, Bad);
    if n > 0 then
    begin
      Move(S[i], Result[j], n);
      Inc(i, n);
      Inc(j, n);
    end
    else
    begin
      Result[j] := #$EF; Result[j + 1] := #$BF; Result[j + 2] := #$BD;
      Inc(j, 3);
      Inc(i, Bad);
    end;
  end;
  SetLength(Result, j - 1);
  SetCodePage(RawByteString(Result), StringCodePage(S), False);
end;
{$ELSE}
var
  i: Integer;
  C: Integer;
  PairsAfter, PairsBefore: Boolean;
begin
  Result := S;
  for i := 1 to Length(S) do
  begin
    C := Ord(S[i]);
    if (C < $D800) or (C > $DFFF) then Continue;
    { a high surrogate needs a low one after it, a low one a high one before }
    PairsAfter := (C <= $DBFF) and (i < Length(S)) and
                  (Ord(S[i + 1]) >= $DC00) and (Ord(S[i + 1]) <= $DFFF);
    PairsBefore := (C >= $DC00) and (i > 1) and
                   (Ord(S[i - 1]) >= $D800) and (Ord(S[i - 1]) <= $DBFF);
    if not (PairsAfter or PairsBefore) then Result[i] := #$FFFD;
  end;
end;
{$ENDIF}

{ True when B holds a well-formed UTF-8 byte sequence (rejects overlong forms,
  stray continuation bytes, and > U+10FFFF leads). Used to decide whether a file
  needs the Latin-1 fallback below. }
function BytesAreValidUTF8(const B: TBytes): Boolean;
var
  i, n, Extra, j: Integer;
  c, Lo, Hi: Byte;
begin
  i := 0; n := Length(B);
  while i < n do
  begin
    c := B[i];
    Lo := $80; Hi := $BF;   { default range for a trailing continuation byte }
    if c < $80 then Extra := 0
    else if (c and $E0) = $C0 then
    begin if c < $C2 then Exit(False); Extra := 1; end   { $C0/$C1 -> overlong }
    else if (c and $F0) = $E0 then
    begin
      Extra := 2;
      { RFC 3629 boundary on the FIRST trailing byte: E0 rejects overlong
        (needs A0..BF), ED rejects the UTF-16 surrogate range U+D800..DFFF
        (needs 80..9F). }
      if c = $E0 then Lo := $A0
      else if c = $ED then Hi := $9F;
    end
    else if (c and $F8) = $F0 then
    begin
      if c > $F4 then Exit(False);                        { $F5..$F7 -> > U+10FFFF }
      Extra := 3;
      { F0 rejects overlong (needs 90..BF); F4 caps the last plane at
        U+10FFFF (needs 80..8F). }
      if c = $F0 then Lo := $90
      else if c = $F4 then Hi := $8F;
    end
    else Exit(False);                                     { stray continuation / invalid lead }
    for j := 1 to Extra do
    begin
      Inc(i);
      if (i >= n) or (B[i] < Lo) or (B[i] > Hi) then Exit(False);
      Lo := $80; Hi := $BF;   { only the first trailing byte is range-restricted }
    end;
    Inc(i);
  end;
  Result := True;
end;

{ Re-encode arbitrary bytes as UTF-8 by treating each input byte as a Latin-1
  codepoint (0..255). Total and lossless: every byte maps to a valid UTF-8
  sequence, so a non-UTF-8 file (e.g. a Windows-1252 PHP source) still reads back
  as valid, displayable text instead of raising an encoding error. }
function Latin1BytesToUTF8(const B: TBytes): TBytes;
var
  i, o, n: Integer;
  c: Byte;
begin
  n := Length(B);
  SetLength(Result, n * 2);   { worst case: 2 UTF-8 bytes per input byte }
  o := 0;
  for i := 0 to n - 1 do
  begin
    c := B[i];
    if c < $80 then begin Result[o] := c; Inc(o); end
    else
    begin
      Result[o] := $C0 or (c shr 6);   Inc(o);
      Result[o] := $80 or (c and $3F); Inc(o);
    end;
  end;
  SetLength(Result, o);
end;

(* Decode B with the system ANSI code page, for files the pre-UTF-8
   TStrings path wrote.

   Windows only, and deliberately so. TStrings.SaveToFile with no encoding
   wrote TEncoding.Default -- the machine's ANSI code page. On a CP932 /
   CP936 / CP949 box that is MULTIBYTE, and those bytes are not valid
   UTF-8, so ReadFileText's Latin-1 fallback would mojibake them; the next
   Save then rewrites the mojibake as UTF-8 and the damage is permanent.
   Trying the system code page first reads those legacy files correctly.
   Codex P1 on PR #597.

   Elsewhere the system code page is UTF-8 (already tried) or has no
   distinct ANSI meaning, so this returns False and the caller falls
   through to Latin-1, exactly as before.

   Goes through UTF-8 bytes rather than assigning the UnicodeString to
   `string` directly: that implicit re-encode through the ANSI code page is
   the EEncodingError the ReadFileText comment below warns about. *)
function AnsiBytesToStr(const B: TBytes; out S: string): Boolean;
{$IFDEF MSWINDOWS}
var
  U: UnicodeString;
{$ENDIF}
begin
  S := '';
  Result := False;
{$IFDEF MSWINDOWS}
  if Length(B) = 0 then Exit;
  try
    U := TEncoding.ANSI.GetString(B);
    if U = '' then Exit;
    S := UTF8BytesToStr(TEncoding.UTF8.GetBytes(U));
    Result := S <> '';
  except
    { A code page that cannot map these bytes is not an error here --
      Latin-1 still has to produce something readable. }
    Result := False;
  end;
{$ENDIF}
end;

{ Wrap already-UTF-8 bytes as pasclaw's `string` WITHOUT any system-codepage
  round-trip: on FPC keep the bytes verbatim and tag them CP_UTF8; on Delphi
  decode to the native UnicodeString. Never raises. }
function UTF8BytesToStr(const B: TBytes): string;
begin
{$IFDEF FPC}
  SetLength(Result, Length(B));
  if Length(B) > 0 then Move(B[0], Result[1], Length(B));
  { The bytes are UTF-8 but a raw AnsiString is tagged CP_0 (system default);
    retag so downstream TEncoding.UTF8.GetBytes on this string doesn't
    double-encode. }
  TagUTF8(Result);
{$ELSE}
  Result := TEncoding.UTF8.GetString(B);
{$ENDIF}
end;

function ReadFileText(const Path: string): string;
var
  Strm: TFileStream;
  Bytes: TBytes;
  NPath: string;
  N: Integer;
begin
  Result := '';
  NPath := NormalizePathSep(Path);
  if not FileExists(NPath) then Exit;
  Strm := TFileStream.Create(NPath, fmOpenRead or fmShareDenyWrite);
  try
    N := Strm.Size;
    SetLength(Bytes, N);
    if N > 0 then Strm.ReadBuffer(Bytes[0], N);
  finally
    Strm.Free;
  end;
  { Drop a leading UTF-8 BOM so it doesn't surface as a stray char on line 1
    (which would break edit_file's first-line matching). }
  if (Length(Bytes) >= 3) and (Bytes[0] = $EF) and (Bytes[1] = $BB) and (Bytes[2] = $BF) then
    Bytes := Copy(Bytes, 3, Length(Bytes) - 3);
  { Decode defensively. The old path -- TEncoding.UTF8.GetString then an
    implicit re-encode of the UnicodeString result back through the system ANSI
    codepage -- raised EEncodingError ("No mapping for the Unicode character
    exists in the target multi-byte code page") on Windows for any file
    character with no mapping in the active codepage (common with legacy 8-bit
    sources). Instead: pass valid UTF-8 through untouched; on Windows try
    the system ANSI code page next, which is what the pre-UTF-8 TStrings
    path wrote and the only correct reading of a legacy CP932/936/949
    file; and reinterpret whatever is left as Latin-1 so it still reads as
    text and never raises. }
  if BytesAreValidUTF8(Bytes) then
    Result := UTF8BytesToStr(Bytes)
  else if not AnsiBytesToStr(Bytes, Result) then
    Result := UTF8BytesToStr(Latin1BytesToUTF8(Bytes));
end;

const
  ScriptInterpreters: array[0..5] of string =
    ('python3', 'python', 'node', 'perl', 'ruby', 'php');

function ExeOnPath(const Exe, PathVar: string): Boolean;
var
  Found: string;
begin
  Found := FileSearch(Exe, PathVar);
  {$IFDEF MSWINDOWS}
  if Found = '' then Found := FileSearch(Exe + '.exe', PathVar);
  if Pos('\WindowsApps\', Found) > 0 then Found := '';
  {$ENDIF}
  Result := Found <> '';
end;

function InterpretersFound(const PathVar: string; out Have, Missing: string): Integer;
var
  i: Integer;
  Py: Boolean;
  procedure Add(var L: string; const N: string);
  begin
    if L <> '' then L := L + ', ';
    L := L + N;
  end;
begin
  Result := 0;
  Have := '';
  Missing := '';
  Py := False;
  for i := Low(ScriptInterpreters) to High(ScriptInterpreters) do
    if ExeOnPath(ScriptInterpreters[i], PathVar) then
    begin
      Add(Have, ScriptInterpreters[i]);
      Inc(Result);
      if i <= 1 then Py := True;
    end
    else if i >= 2 then
      Add(Missing, ScriptInterpreters[i]);
  if not Py then
    if Missing = '' then Missing := 'python3' else Missing := 'python3, ' + Missing;
end;

function InterpretersNoteFor(const PathVar: string): string;
var
  Have, Missing: string;
begin
  InterpretersFound(PathVar, Have, Missing);
  if Have = '' then
    Result := 'No script interpreter is installed here (python3, node, perl, ' +
      'ruby and php are not on PATH): write scripts in the shell itself.'
  else
  begin
    Result := 'Interpreters installed here: ' + Have + '.';
    if Missing <> '' then
      Result := Result + ' Not installed: ' + Missing +
        ' -- do not call those; use one that is here, or the shell.';
  end;
end;

var
  GInterpNote: string = '';
  GInterpHave: string = '';
  GInterpDone: Boolean = False;

procedure EnsureInterpreters;
var
  Missing: string;
begin
  if GInterpDone then Exit;
  InterpretersFound(GetEnvironmentVariable('PATH'), GInterpHave, Missing);
  GInterpNote := InterpretersNoteFor(GetEnvironmentVariable('PATH'));
  GInterpDone := True;
end;

function InterpretersNote: string;
begin
  EnsureInterpreters;
  Result := GInterpNote;
end;

function InterpreterInstalled(const Name: string): Boolean;
var
  L: string;
begin
  EnsureInterpreters;
  L := ', ' + GInterpHave + ',';
  Result := Pos(', ' + Name + ',', L) > 0;
  if (not Result) and (Name = 'python3') then
    Result := Pos(', python,', L) > 0;
end;

function ContentUTF8Bytes(const Content: string): TBytes;
var
  Tagged: string;
begin
  Result := nil;
  if Content = '' then Exit;
  { Retag before GetBytes -- see PasClaw.Utils.TagUTF8 doc. Without this,
    FPC interprets a CP_0 Content as the system codepage and double-encodes
    any non-ASCII to UTF-8 on disk. }
  Tagged := Content;
  TagUTF8(Tagged);
  Result := TEncoding.UTF8.GetBytes(Tagged);
end;

procedure WriteFileText(const Path, Content: string);
var
  Strm: TFileStream;
  Bytes: TBytes;
  NPath, Dir: string;
begin
  NPath := NormalizePathSep(Path);
  { Only force-create the directory when there is one -- ExtractFilePath of
    a bare filename is '', and ForceDirectories('') raises EInOutError
    "Unable to create directory". }
  Dir := ExtractFilePath(NPath);
  if Dir <> '' then EnsureDir(Dir);
  Strm := TFileStream.Create(NPath, fmCreate);
  try
    Bytes := ContentUTF8Bytes(Content);
    if Length(Bytes) > 0 then
      Strm.WriteBuffer(Bytes[0], Length(Bytes));
  finally
    Strm.Free;
  end;
end;

{$IFDEF MSWINDOWS}
{ Declared here, not through Windows / Winapi.Windows: that unit's
  DeleteFile and FindClose would hide SysUtils' in this unit. }
function MoveFileExW_(lpExistingFileName, lpNewFileName: PWideChar;
                      dwFlags: Cardinal): LongBool; stdcall;
  external 'kernel32.dll' name 'MoveFileExW';
{$ENDIF}

var
  GAtomicWriteSeq: Integer = 0;

{$IFDEF FPC}{$IFDEF UNIX}
(* Path made new -- O_EXCL, so not a file or a link someone put there
   first -- with Mode, and Bytes written whole through its descriptor.
   False when any step fails. *)
function WriteNewFile(const Path: string; const Bytes: TBytes; Mode: TMode): Boolean;
var
  Fd: cint;
  Off, N: TSsize;
begin
  Result := False;
  Fd := FpOpen(PChar(Path), O_WRONLY or O_CREAT or O_EXCL, Mode);
  if Fd < 0 then Exit;
  try
    Off := 0;
    while Off < Length(Bytes) do
    begin
      N := FpWrite(Fd, Bytes[Off], Length(Bytes) - Off);
      if N < 0 then
      begin
        if fpgeterrno = ESysEINTR then Continue;
        Exit;
      end;
      if N = 0 then Exit;
      Inc(Off, N);
    end;
    Result := True;
  finally
    if FpClose(Fd) <> 0 then Result := False;
  end;
end;
{$ENDIF}{$ENDIF}

procedure WriteFileTextAtomic(const Path, Content: string);
const
  MOVEFILE_REPLACE_EXISTING_ = 1;
  MOVEFILE_WRITE_THROUGH_    = 8;
var
  NPath, Tmp: string;
  Done: Boolean;
  {$IFDEF FPC}{$IFDEF UNIX}
  St: Stat;
  Dir: string;
  {$ENDIF}{$ENDIF}
begin
  NPath := NormalizePathSep(Path);
  Done := False;
  {$IF DEFINED(MSWINDOWS) OR (DEFINED(FPC) AND DEFINED(UNIX))}
  {$IFDEF FPC}{$IFDEF UNIX}
  if (FpLStat(NPath, St) = 0) and FpS_ISLNK(St.st_mode) then
  begin
    WriteFileText(NPath, Content);
    Exit;
  end;
  {$ENDIF}{$ENDIF}
  { Beside it, so the rename stays on one filesystem; unique per call, so
    two saves at once do not share a temp file. }
  Tmp := NPath + '.tmp-' + IntToStr(NativeUInt(TThread.CurrentThread.ThreadID)) + '-' +
         IntToStr({$IFDEF FPC}InterLockedIncrement{$ELSE}AtomicIncrement{$ENDIF}(GAtomicWriteSeq));
  try
    {$IFDEF FPC}{$IFDEF UNIX}
    (* The text is never readable by more than the file is: for a file that
       is there, the temp file is made 0600 and only given the file's own
       mode once written, just before the rename. It was written with the
       default mode (0644 under the usual umask) and chmodded after, so a
       0600 config.json was readable by anyone on the machine while it was
       being saved, and for good if PasClaw died before the chmod (Codex
       review on #721). A new file gets the default mode, as WriteFileText
       gives it. *)
    Dir := ExtractFilePath(NPath);
    if Dir <> '' then EnsureDir(Dir);
    if FpStat(NPath, St) = 0 then
      Done := WriteNewFile(Tmp, ContentUTF8Bytes(Content), &600) and
              (FpChmod(Tmp, St.st_mode and &7777) = 0)
    else
      Done := WriteNewFile(Tmp, ContentUTF8Bytes(Content), &666);
    Done := Done and (FpRename(Tmp, NPath) = 0);
    {$ENDIF}{$ENDIF}
    {$IFDEF MSWINDOWS}
    WriteFileText(Tmp, Content);
    Done := MoveFileExW_(PWideChar(UnicodeString(Tmp)), PWideChar(UnicodeString(NPath)),
                         MOVEFILE_REPLACE_EXISTING_ or MOVEFILE_WRITE_THROUGH_);
    {$ENDIF}
  except
    Done := False;
  end;
  if not Done then DeleteFile(Tmp);
  {$IFEND}
  if not Done then WriteFileText(NPath, Content);
end;

function SplitToList(const S: string; Sep: Char): TStringList;
var
  i, last: Integer;
begin
  Result := TStringList.Create;
  last := 1;
  for i := 1 to Length(S) do
    if S[i] = Sep then
    begin
      Result.Add(Copy(S, last, i - last));
      last := i + 1;
    end;
  Result.Add(Copy(S, last, MaxInt));
end;

function NowIsoUtc: string;
begin
  Result := IsoUtcInMinutes(0);
end;

function IsoUtcInMinutes(Minutes: Integer): string;
var
  DT: TDateTime;
begin
  {$IFDEF FPC}
  DT := LocalTimeToUniversal(Now);
  {$ELSE}
  DT := TTimeZone.Local.ToUniversalTime(Now);
  {$ENDIF}
  if Minutes <> 0 then DT := IncMinute(DT, Minutes);
  Result := FormatDateTime('yyyy"-"mm"-"dd"T"hh":"nn":"ss"Z"', DT);
end;

function NowStampWithZone: string;
const
  { Fixed English names -- FormatDateTime's 'ddd' is locale-dependent, and
    a model reading "Do" or "jeu." learns less than it should. }
  DOW: array[1..7] of string =
    ('Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat');
var
  LocalDT, UtcDT: TDateTime;
  OffsetMin, H, M: Integer;
  Sign: string;
begin
  LocalDT := Now;
  {$IFDEF FPC}
  UtcDT := LocalTimeToUniversal(LocalDT);
  {$ELSE}
  UtcDT := TTimeZone.Local.ToUniversalTime(LocalDT);
  {$ENDIF}
  { The offset IS the timezone information the model can act on -- a bare
    local time is ambiguous and a bare UTC time makes it do arithmetic to
    answer "what time is it here". Give both. }
  OffsetMin := Round((LocalDT - UtcDT) * 24 * 60);
  if OffsetMin < 0 then
  begin
    Sign := '-';
    OffsetMin := -OffsetMin;
  end
  else
    Sign := '+';
  H := OffsetMin div 60;
  M := OffsetMin mod 60;
  Result := Format('%s %s UTC%s%.2d:%.2d (%s)',
    [DOW[DayOfWeek(LocalDT)],
     FormatDateTime('yyyy"-"mm"-"dd hh":"nn":"ss', LocalDT),
     Sign, H, M,
     FormatDateTime('yyyy"-"mm"-"dd"T"hh":"nn":"ss"Z"', UtcDT)]);
end;

end.
