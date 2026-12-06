(*
  PasClaw.Client.Attach - file attachments for a native chat composer.

  The web chats attach files through chat-attach.js. A native client has
  to produce THE SAME MESSAGE TEXT, because a conversation is one record:
  a turn sent from the FMX desktop is read back by the web desktop, the web
  UI and the Library, and theirs by it. So this is chat-attach.js's message
  half in Pascal -- what is text, how a file is written into a message, and
  how a stored turn is read back into its attachments -- and
  client_attach_tests runs both against the same cases (`make
  test-client-attach`) so the two cannot drift apart quietly.

  An attachment becomes part of the user's message in one of two shapes:

    - A text file (by extension, and a NUL / UTF-8 sniff of its first
      8 KB) up to 256 KB is inlined as a fenced block:
          Attached file: notes.txt
          ```
          <contents>
          ```
    - Anything else -- an image, a video, a PDF, a text file too big to
      inline -- is uploaded into the workspace (POST /v1/uploads) and the
      message names the path, for the agent's file and shell tools:
          Attached file: uploads/<chat>/clip.mp4 (video/mp4, 12.3 MB) -- saved in the workspace at that path

  No UI here: the desktop draws the chips and cards. FPC builds it and the
  tests run against it, which the desktop unit has no CI compiler for.
*)
unit PasClaw.Client.Attach;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

const
  { characters of text inlined into a message (chat-attach.js INLINE_MAX) }
  AttachInlineMax = 256 * 1024;
  { the gateway's cap for POST /v1/uploads }
  AttachUploadMax = 64 * 1024 * 1024;
  AttachSniffBytes = 8192;
  AttachHead  = 'Attached file: ';
  AttachSaved = ' -- saved in the workspace at that path';

type
  (* One attachment read back out of a message.
     IsText: an inlined file -- Name and Content.
     Otherwise an uploaded one -- Path (in the workspace), Name (its last
     part), Mime, and Size as the message wrote it ("12.3 MB"). *)
  TAttachment = record
    IsText: Boolean;
    Name, Path, Mime, Size, Content: string;
  end;
  TAttachments = array of TAttachment;

  { What to do with a file the person picked. }
  TAttachHow = (ahInline, ahUpload, ahTooLarge, ahUnreadable);

{ The extension, lower case, without the dot; '' for none ("Makefile"). }
function AttachExt(const Name: string): string;
{ The last part of a path, either slash. }
function AttachBaseName(const Path: string): string;
{ "512 B", "6.2 KB", "16 KB", "12.3 MB", "1.5 GB" -- as chat-attach.js. }
function AttachFmtSize(N: Int64): string;
{ The type a message names for a file: from its extension, else
  application/octet-stream. }
function AttachMime(const Name: string): string;
{ image, video, audio, pdf, archive, data, code, text or file. }
function AttachKind(const Name, Mime: string): string;
{ A short type word: "MP4 video", "PNG image", "PDF". }
function AttachTypeLabel(const Name, Mime: string): string;
{ The extension says text / says binary. }
function AttachSaysText(const Name: string): Boolean;
function AttachSaysBinary(const Name: string): Boolean;
{ The first bytes of a file look binary: a NUL, too many control
  characters, or invalid UTF-8 (a sequence cut off at the end is fine). }
function AttachLooksBinary(const Head: TBytes): Boolean;
{ Text or not, from the name and the first bytes. }
function AttachIsText(const Name: string; const Head: TBytes): Boolean;

{ A fence longer than any run of backticks in the content. }
function AttachFence(const Content: string): string;
function AttachInlineBlock(const Name, Content: string): string;
function AttachPathBlock(const Path, Mime: string; Size: Int64): string;
{ The outgoing message: the blocks, then what was typed. }
function AttachCompose(const Blocks: array of string; const Typed: string): string;
{ The attachment blocks at the start of a user turn, and the text typed
  after them. }
function AttachParse(const Text: string; out Typed: string): TAttachments;
{ One line for a place that shows a message without its cards: the typed
  text and "[attached: notes.txt]" / "[attached: 3 files]". }
function AttachSummary(const Text: string): string;

{ Lines in a text, as chat-attach.js counts them (0 for empty). }
function AttachLineCount(const S: string): Integer;
{ A text's size in UTF-8 bytes, and its length in UTF-16 units -- the
  units INLINE_MAX counts in. }
function AttachUtf8Size(const S: string): Int64;
function AttachTextLength(const S: string): Integer;
{ UTF-8 bytes to a string as a browser reads a file's text: a leading BOM
  dropped, each invalid sequence one U+FFFD. }
function AttachDecode(const Bytes: TBytes): string;

(* Read a picked file and decide: inline it (Content holds the text), or
   upload it (UploadMime is the type to name), or refuse it (over the
   upload cap, or unreadable). Size is the file's size in bytes. *)
function AttachPrepare(const FileName: string; out Content, UploadMime: string;
  out Size: Int64): TAttachHow;

implementation

uses
  StrUtils;

const
  { chat-attach.js TEXT_EXT and BINARY_EXT, word for word }
  TextExts =
    ' txt text md markdown mdx rst adoc org log out csv tsv json jsonl ndjson geojson ' +
    'xml xsd xsl yaml yml toml ini cfg conf config env properties editorconfig gitignore gitattributes ' +
    'dockerignore npmrc htm html xhtml css scss sass less styl js mjs cjs jsx ts tsx mts cts vue svelte astro ' +
    'py pyi pyw rb php pl pm t lua r jl go rs c h cc cpp cxx hpp hh hxx ipp cs fs fsx vb java kt kts scala ' +
    'groovy gradle swift m mm dart zig nim ex exs erl hrl hs elm clj cljs edn lisp el scm ml mli ' +
    'pas pp p dpr dpk dproj inc lpr lpi lpk dfm fmx lfm sh bash zsh fish ksh csh ps1 psm1 psd1 bat cmd ' +
    'awk sed sql prisma graphql gql proto thrift tf tfvars hcl nix cmake mk mak make dockerfile ' +
    'diff patch tex bib sty cls srt vtt sub ass svg lock sum mod cabal opam spec rc manifest plist ' +
    'asm s nasm v sv vhd vhdl tcl bzl bazel star cue jsonnet ipynb http rest ';
  BinaryExts =
    ' png jpg jpeg gif webp bmp tif tiff ico icns heic heif avif psd raw cr2 nef ' +
    'mp4 m4v mov avi mkv webm wmv flv mpg mpeg 3gp ogv mp3 wav flac aac m4a ogg oga opus wma aiff mid midi ' +
    'pdf doc docx xls xlsx ppt pptx odt ods odp rtf epub pages numbers key ' +
    'zip gz tgz bz2 xz 7z rar tar zst lz lzma cab iso dmg img apk ipa jar war deb rpm msi ' +
    'exe dll so dylib a o obj lib bin dat db sqlite sqlite3 mdb wasm class pyc pyo ' +
    'ttf otf woff woff2 eot glb gltf fbx blend stl 3ds dwg dxf ';
  { chat-attach.js MIME_BY_EXT }
  MimeByExt: array[0..42] of array[0..1] of string = (
    ('png', 'image/png'), ('jpg', 'image/jpeg'), ('jpeg', 'image/jpeg'),
    ('gif', 'image/gif'), ('webp', 'image/webp'), ('bmp', 'image/bmp'),
    ('svg', 'image/svg+xml'), ('ico', 'image/x-icon'), ('avif', 'image/avif'),
    ('heic', 'image/heic'), ('tif', 'image/tiff'), ('tiff', 'image/tiff'),
    ('mp4', 'video/mp4'), ('m4v', 'video/mp4'), ('mov', 'video/quicktime'),
    ('webm', 'video/webm'), ('mkv', 'video/x-matroska'), ('avi', 'video/x-msvideo'),
    ('mpg', 'video/mpeg'), ('mpeg', 'video/mpeg'), ('ogv', 'video/ogg'),
    ('mp3', 'audio/mpeg'), ('wav', 'audio/wav'), ('flac', 'audio/flac'),
    ('aac', 'audio/aac'), ('m4a', 'audio/mp4'), ('ogg', 'audio/ogg'),
    ('oga', 'audio/ogg'), ('opus', 'audio/opus'),
    ('pdf', 'application/pdf'), ('zip', 'application/zip'), ('gz', 'application/gzip'),
    ('tgz', 'application/gzip'), ('7z', 'application/x-7z-compressed'),
    ('rar', 'application/vnd.rar'), ('tar', 'application/x-tar'),
    ('json', 'application/json'), ('csv', 'text/csv'), ('md', 'text/markdown'),
    ('txt', 'text/plain'), ('html', 'text/html'), ('htm', 'text/html'),
    ('xml', 'application/xml'));

function InWords(const Words, W: string): Boolean;
begin
  Result := (W <> '') and (Pos(' ' + W + ' ', Words) > 0);
end;

function AttachExt(const Name: string): string;
var
  I: Integer;
begin
  Result := '';
  for I := Length(Name) downto 1 do
    case Name[I] of
      '/', '\': Exit;
      '.':
        begin
          if I < Length(Name) then
            Result := LowerCase(Copy(Name, I + 1, MaxInt));
          Exit;
        end;
    end;
end;

function AttachBaseName(const Path: string): string;
var
  I: Integer;
begin
  for I := Length(Path) downto 1 do
    if (Path[I] = '/') or (Path[I] = '\') then
      Exit(Copy(Path, I + 1, MaxInt));
  Result := Path;
end;

(* N / Unit to Places decimals, the way JavaScript's toFixed rounds it: to
   the nearest, a tie going up. In integers, so no float formatting (and
   no locale's decimal comma) gets a say. *)
function Fixed(N, AUnit: Int64; Places: Integer): string;
var
  Q: Int64;
begin
  if Places = 0 then
  begin
    Q := (N * 2 + AUnit) div (AUnit * 2);
    Exit(IntToStr(Q));
  end;
  Q := (N * 20 + AUnit) div (AUnit * 2);
  Result := IntToStr(Q div 10) + '.' + IntToStr(Q mod 10);
end;

function AttachFmtSize(N: Int64): string;
begin
  if N < 0 then N := 0;
  if N < 1024 then Exit(IntToStr(N) + ' B');
  if N < 1024 * 1024 then
  begin
    if N < 10 * 1024 then Exit(Fixed(N, 1024, 1) + ' KB');
    Exit(Fixed(N, 1024, 0) + ' KB');
  end;
  if N < Int64(1024) * 1024 * 1024 then Exit(Fixed(N, 1048576, 1) + ' MB');
  Result := Fixed(N, 1073741824, 1) + ' GB';
end;

function AttachMime(const Name: string): string;
var
  E: string;
  I: Integer;
begin
  E := AttachExt(Name);
  if E <> '' then
    for I := Low(MimeByExt) to High(MimeByExt) do
      if MimeByExt[I][0] = E then Exit(MimeByExt[I][1]);
  Result := 'application/octet-stream';
end;

function StartsWith_(const S, Prefix: string): Boolean;
begin
  Result := Copy(S, 1, Length(Prefix)) = Prefix;
end;

function AttachKind(const Name, Mime: string): string;
var
  E, T: string;
begin
  E := AttachExt(Name);
  T := LowerCase(Mime);
  if StartsWith_(T, 'image/') or
     InWords(' png jpg jpeg gif webp bmp svg ico avif heic tif tiff ', E) then
    Exit('image');
  if StartsWith_(T, 'video/') or
     InWords(' mp4 m4v mov avi mkv webm wmv flv mpg mpeg 3gp ogv ', E) then
    Exit('video');
  if StartsWith_(T, 'audio/') or
     InWords(' mp3 wav flac aac m4a ogg oga opus wma aiff mid midi ', E) then
    Exit('audio');
  if (T = 'application/pdf') or (E = 'pdf') then Exit('pdf');
  if (Pos('zip', T) > 0) or (Pos('compressed', T) > 0) or (Pos('x-tar', T) > 0) or
     (Pos('gzip', T) > 0) or (Pos('x-7z', T) > 0) or (Pos('rar', T) > 0) or
     InWords(' zip gz tgz bz2 xz 7z rar tar zst jar apk deb rpm iso dmg ', E) then
    Exit('archive');
  if InWords(' json jsonl ndjson csv tsv xml yaml yml toml ini sql db sqlite ', E) then
    Exit('data');
  if InWords(TextExts, E) and
     not InWords(' txt text md markdown rst log out adoc org srt vtt ', E) then
    Exit('code');
  if InWords(TextExts, E) or StartsWith_(T, 'text/') then Exit('text');
  Result := 'file';
end;

function AttachTypeLabel(const Name, Mime: string): string;
var
  K, E, W: string;
begin
  K := AttachKind(Name, Mime);
  if K = 'pdf' then Exit('PDF');
  E := UpperCase(AttachExt(Name));
  if K = 'code' then W := 'source'
  else W := K;               { image video audio archive data text file }
  if E <> '' then Result := E + ' ' + W else Result := W;
end;

function AttachSaysText(const Name: string): Boolean;
begin
  Result := InWords(TextExts, AttachExt(Name));
end;

function AttachSaysBinary(const Name: string): Boolean;
begin
  Result := InWords(BinaryExts, AttachExt(Name));
end;

(* Valid UTF-8 by the WHATWG decoder's rules (no overlongs, no surrogates,
   nothing past U+10FFFF), with a sequence cut off at the END allowed: the
   head is the first 8 KB of a file, and the cut can fall mid-character. *)
function ValidUtf8Head(const B: TBytes; N: Integer): Boolean;
var
  I, K, Need: Integer;
  C, Lo, Hi: Byte;
begin
  Result := False;
  I := 0;
  while I < N do
  begin
    C := B[I];
    if C < $80 then
    begin
      Inc(I);
      Continue;
    end;
    Lo := $80;
    Hi := $BF;
    if (C >= $C2) and (C <= $DF) then Need := 1
    else if C = $E0 then begin Need := 2; Lo := $A0; end
    else if C = $ED then begin Need := 2; Hi := $9F; end
    else if (C >= $E1) and (C <= $EF) then Need := 2
    else if C = $F0 then begin Need := 3; Lo := $90; end
    else if C = $F4 then begin Need := 3; Hi := $8F; end
    else if (C >= $F1) and (C <= $F3) then Need := 3
    else Exit;
    for K := 1 to Need do
    begin
      if I + K >= N then Exit(True);
      C := B[I + K];
      if K = 1 then
      begin
        if (C < Lo) or (C > Hi) then Exit;
      end
      else if (C < $80) or (C > $BF) then Exit;
    end;
    Inc(I, Need + 1);
  end;
  Result := True;
end;

function AttachLooksBinary(const Head: TBytes): Boolean;
var
  I, N, Ctl: Integer;
  C: Byte;
begin
  N := Length(Head);
  if N = 0 then Exit(False);
  Ctl := 0;
  for I := 0 to N - 1 do
  begin
    C := Head[I];
    if C = 0 then Exit(True);
    if (C < 32) and not (C in [9, 10, 13, 12, 27]) then Inc(Ctl);
  end;
  { more than a tenth, exactly: JS's ctl / len > 0.1 in doubles agrees
    for any head this short, and a float here did not at exactly 10% }
  if Ctl * 10 > N then Exit(True);
  Result := not ValidUtf8Head(Head, N);
end;

(* chat-attach.js classify() for a file with no type: a native picker
   hands over a path, not a MIME type. The extension decides when it says
   binary; otherwise the first bytes do -- a .txt full of NULs is binary,
   a Makefile is text. *)
function AttachIsText(const Name: string; const Head: TBytes): Boolean;
begin
  if AttachSaysBinary(Name) and not AttachSaysText(Name) then Exit(False);
  Result := not AttachLooksBinary(Head);
end;

function AttachFence(const Content: string): string;
var
  I, Run, Longest: Integer;
begin
  Longest := 0;
  Run := 0;
  for I := 1 to Length(Content) do
    if Content[I] = '`' then
    begin
      Inc(Run);
      if Run > Longest then Longest := Run;
    end
    else
      Run := 0;
  if Longest + 1 > 3 then
    Result := StringOfChar('`', Longest + 1)
  else
    Result := '```';
end;

function AttachInlineBlock(const Name, Content: string): string;
var
  F: string;
begin
  F := AttachFence(Content);
  Result := AttachHead + Name + #10 + F + #10 + Content + #10 + F;
end;

function AttachPathBlock(const Path, Mime: string; Size: Int64): string;
begin
  Result := AttachHead + Path + ' (' + Mime + ', ' + AttachFmtSize(Size) + ')' +
            AttachSaved;
end;

function AttachCompose(const Blocks: array of string; const Typed: string): string;
var
  I: Integer;
begin
  if Length(Blocks) = 0 then Exit(Typed);
  Result := Blocks[0];
  for I := 1 to High(Blocks) do
    Result := Result + #10#10 + Blocks[I];
  if Typed <> '' then Result := Result + #10#10 + Typed;
end;

function IsSpace_(C: Char): Boolean;
begin
  Result := C <= ' ';
end;

(* The path line of an uploaded file, chat-attach.js PATH_RE:
     <path> (<mime>, <size>) -- saved in the workspace at that path[.]
   The path has no spaces; the type and size no parentheses, commas or
   newlines. *)
function ParsePathHead(const Head: string; out A: TAttachment): Boolean;
var
  R, Inner: string;
  Sp, I, Comma: Integer;
begin
  Result := False;
  A := Default(TAttachment);
  R := Head;
  if EndsStr(AttachSaved + '.', R) then
    SetLength(R, Length(R) - Length(AttachSaved) - 1)
  else if EndsStr(AttachSaved, R) then
    SetLength(R, Length(R) - Length(AttachSaved))
  else
    Exit;
  Sp := Pos(' ', R);
  if Sp < 2 then Exit;
  for I := 1 to Sp - 1 do
    if IsSpace_(R[I]) then Exit;
  if (Length(R) < Sp + 2) or (R[Sp + 1] <> '(') or (R[Length(R)] <> ')') then Exit;
  Inner := Copy(R, Sp + 2, Length(R) - Sp - 2);
  Comma := 0;
  for I := 1 to Length(Inner) do
    case Inner[I] of
      '(', ')', #10: Exit;
      ',': if Comma = 0 then Comma := I else Exit;
    end;
  if (Comma < 2) or (Comma + 2 > Length(Inner)) or (Inner[Comma + 1] <> ' ') then
    Exit;
  A.IsText := False;
  A.Path := Copy(R, 1, Sp - 1);
  A.Name := AttachBaseName(A.Path);
  A.Mime := Copy(Inner, 1, Comma - 1);
  A.Size := Copy(Inner, Comma + 2, MaxInt);
  Result := True;
end;

function IsFenceLine(const S: string): Boolean;
var
  I: Integer;
begin
  Result := Length(S) >= 3;
  for I := 1 to Length(S) do
    if S[I] <> '`' then Exit(False);
end;

function AttachParse(const Text: string; out Typed: string): TAttachments;
var
  S, Head, Fence: string;
  I, L, NL, LineEnd, FL, K, After, Close_, Next, N: Integer;
  A: TAttachment;
begin
  Result := nil;
  S := Text;
  L := Length(S);
  I := 1;
  N := 0;
  while Copy(S, I, Length(AttachHead)) = AttachHead do
  begin
    NL := PosEx(#10, S, I);
    if NL = 0 then LineEnd := L + 1 else LineEnd := NL;
    Head := Copy(S, I + Length(AttachHead), LineEnd - I - Length(AttachHead));
    if ParsePathHead(Head, A) then
      Next := LineEnd
    else
    begin
      if (NL = 0) or (Trim(Head) = '') then Break;
      FL := PosEx(#10, S, NL + 1);
      if FL = 0 then Break;
      Fence := Copy(S, NL + 1, FL - NL - 1);
      if not IsFenceLine(Fence) then Break;
      Close_ := 0;
      K := PosEx(#10 + Fence, S, FL);
      while K > 0 do
      begin
        After := K + 1 + Length(Fence);
        if (After = L + 1) or (S[After] = #10) then
        begin
          Close_ := K;
          Break;
        end;
        K := PosEx(#10 + Fence, S, K + 1);
      end;
      if Close_ = 0 then Break;
      A := Default(TAttachment);
      A.IsText := True;
      A.Name := Head;
      if Close_ > FL then A.Content := Copy(S, FL + 1, Close_ - FL - 1);
      Next := Close_ + 1 + Length(Fence);
    end;
    SetLength(Result, N + 1);
    Result[N] := A;
    Inc(N);
    I := Next;
    if (I <= L) and (S[I] = #10) then Inc(I);
    if (I <= L) and (S[I] = #10) then Inc(I);
  end;
  Typed := Copy(S, I, MaxInt);
end;

function AttachSummary(const Text: string): string;
var
  Atts: TAttachments;
  Typed, Files: string;
begin
  Atts := AttachParse(Text, Typed);
  if Length(Atts) = 0 then Exit(Text);
  if Length(Atts) = 1 then Files := Atts[0].Name
  else Files := IntToStr(Length(Atts)) + ' files';
  Typed := Trim(Typed);
  if Typed <> '' then Typed := Typed + '  ';
  Result := Typed + '[attached: ' + Files + ']';
end;

function AttachLineCount(const S: string): Integer;
var
  I: Integer;
begin
  if S = '' then Exit(0);
  Result := 1;
  for I := 1 to Length(S) do
    if S[I] = #10 then Inc(Result);
end;

function AttachUtf8Size(const S: string): Int64;
begin
  {$IFDEF FPC}
  Result := Length(S);      { under FPC with H+ the string IS the UTF-8 }
  {$ELSE}
  Result := TEncoding.UTF8.GetByteCount(S);
  {$ENDIF}
end;

function AttachTextLength(const S: string): Integer;
{$IFDEF FPC}
var
  I: Integer;
  C: Byte;
{$ENDIF}
begin
  {$IFDEF FPC}
  { UTF-8 bytes to UTF-16 units: one per lead byte, two for a 4-byte one }
  Result := 0;
  for I := 1 to Length(S) do
  begin
    C := Ord(S[I]);
    if (C and $C0) <> $80 then Inc(Result);
    if C >= $F0 then Inc(Result);
  end;
  {$ELSE}
  Result := Length(S);
  {$ENDIF}
end;

(* UTF-8 as a browser decodes it (the WHATWG decoder, replacement mode):
   each invalid sequence becomes one U+FFFD -- the lead and the
   continuation bytes that were fine so far -- and the byte that broke it
   is read again as the start of the next; a sequence cut off by the end
   is one U+FFFD. A file with a stray Latin-1 byte then reads the same
   here as in the web chat, so the message both write is the same. *)
function SanitizeUtf8(const B: TBytes; Start: Integer): TBytes;
var
  I, J, K, N, O, Need: Integer;
  C, D, Lo, Hi: Byte;
  Ok: Boolean;

  procedure Put(X: Byte);
  begin
    if O >= Length(Result) then SetLength(Result, Length(Result) * 2 + 16);
    Result[O] := X;
    Inc(O);
  end;

  procedure Bad;
  begin
    Put($EF); Put($BF); Put($BD);
  end;

begin
  Result := nil;
  N := Length(B);
  SetLength(Result, N - Start + 16);
  O := 0;
  I := Start;
  while I < N do
  begin
    C := B[I];
    if C < $80 then
    begin
      Put(C);
      Inc(I);
      Continue;
    end;
    Lo := $80;
    Hi := $BF;
    if (C >= $C2) and (C <= $DF) then Need := 1
    else if C = $E0 then begin Need := 2; Lo := $A0; end
    else if C = $ED then begin Need := 2; Hi := $9F; end
    else if (C >= $E1) and (C <= $EF) then Need := 2
    else if C = $F0 then begin Need := 3; Lo := $90; end
    else if C = $F4 then begin Need := 3; Hi := $8F; end
    else if (C >= $F1) and (C <= $F3) then Need := 3
    else
    begin
      Bad;
      Inc(I);
      Continue;
    end;
    Ok := True;
    for J := 1 to Need do
    begin
      if I + J >= N then
      begin
        Bad;
        I := N;
        Ok := False;
        Break;
      end;
      D := B[I + J];
      if J > 1 then
      begin
        Lo := $80;
        Hi := $BF;
      end;
      if (D < Lo) or (D > Hi) then
      begin
        Bad;
        I := I + J;          { the breaking byte starts the next character }
        Ok := False;
        Break;
      end;
    end;
    if Ok then
    begin
      for K := 0 to Need do Put(B[I + K]);
      Inc(I, Need + 1);
    end;
  end;
  SetLength(Result, O);
end;

function AttachDecode(const Bytes: TBytes): string;
var
  Start: Integer;
  Clean: TBytes;
begin
  Start := 0;
  if (Length(Bytes) >= 3) and (Bytes[0] = $EF) and (Bytes[1] = $BB) and
     (Bytes[2] = $BF) then
    Start := 3;
  if Length(Bytes) <= Start then Exit('');
  Clean := SanitizeUtf8(Bytes, Start);
  if Length(Clean) = 0 then Exit('');
  {$IFDEF FPC}
  SetString(Result, PAnsiChar(@Clean[0]), Length(Clean));
  {$ELSE}
  Result := TEncoding.UTF8.GetString(Clean);
  {$ENDIF}
end;

function AttachPrepare(const FileName: string; out Content, UploadMime: string;
  out Size: Int64): TAttachHow;
var
  FS: TFileStream;
  Head, All: TBytes;
  N: Integer;
  SaysText: Boolean;
begin
  Content := '';
  UploadMime := AttachMime(FileName);
  Size := 0;
  SaysText := False;
  try
    FS := TFileStream.Create(FileName, fmOpenRead or fmShareDenyWrite);
    try
      Size := FS.Size;
      if not (AttachSaysBinary(FileName) and not AttachSaysText(FileName)) then
      begin
        N := AttachSniffBytes;
        if Size < N then N := Integer(Size);
        SetLength(Head, N);
        if N > 0 then FS.ReadBuffer(Head[0], N);
        SaysText := AttachIsText(FileName, Head);
      end;
      if SaysText and (Size <= AttachInlineMax * 4) then
      begin
        SetLength(All, Integer(Size));
        FS.Position := 0;
        if Size > 0 then FS.ReadBuffer(All[0], Integer(Size));
        Content := AttachDecode(All);
        if (Pos(#0, Content) = 0) and (AttachTextLength(Content) <= AttachInlineMax) then
          Exit(ahInline);
        Content := '';
      end;
    finally
      FS.Free;
    end;
  except
    Exit(ahUnreadable);
  end;
  { Binary, or text too big to inline: it goes to the workspace. }
  if Size > AttachUploadMax then Exit(ahTooLarge);
  if SaysText and (UploadMime = 'application/octet-stream') then
    UploadMime := 'text/plain';
  Result := ahUpload;
end;

end.
