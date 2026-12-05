program client_attach_tests;
(*
  Pins PasClaw.Client.Attach: how a native chat composer writes an
  attached file into a message and reads it back.

  Two halves:

    1. These checks: compose, the round trip through AttachParse, and
       AttachPrepare's choice for real files on disk -- a text file is
       inlined; an image, a text file with NULs and one too long to inline
       go to the workspace with the type a message names; one over the
       upload cap and one that cannot be read are refused.
    2. `--parity <cases>`: answers the cases client_attach_parity.js sends,
       which runs the same cases through chat-attach.js and compares. A
       turn the FMX desktop writes is read back by the web pages, and
       theirs by it, so the two must agree to the byte.

  usage: client_attach_tests [--parity <cases-file>]
*)
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, Classes, PasClaw.Client.Attach;

var
  Failures: Integer = 0;
  Scratch: string;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Inc(Failures);
end;

procedure ExpectStr(const Got, Want, Msg: string);
begin
  if Got <> Want then
    Fail_(Msg + ' -- got "' + Got + '", want "' + Want + '"');
end;

procedure ExpectTrue(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

{ ---- the parity protocol: one case per line, tab-separated hex ---- }

function ToHex(const S: string): string;
const
  Digits = '0123456789abcdef';
var
  I: Integer;
begin
  SetLength(Result, Length(S) * 2);
  for I := 1 to Length(S) do
  begin
    Result[I * 2 - 1] := Digits[(Ord(S[I]) shr 4) + 1];
    Result[I * 2] := Digits[(Ord(S[I]) and 15) + 1];
  end;
end;

function FromHex(const H: string): string;
var
  I: Integer;
begin
  SetLength(Result, Length(H) div 2);
  for I := 1 to Length(H) div 2 do
    Result[I] := Chr(StrToInt('$' + Copy(H, I * 2 - 1, 2)));
end;

function BytesOf_(const S: string): TBytes;
begin
  Result := nil;
  SetLength(Result, Length(S));
  if S <> '' then Move(S[1], Result[0], Length(S));
end;

function YN(B: Boolean): string;
begin
  if B then Result := 'T' else Result := 'F';
end;

{ A parse result as one string: each attachment, then what was typed. }
function EncodeParse(const Text: string): string;
var
  Atts: TAttachments;
  Typed: string;
  I: Integer;
begin
  Atts := AttachParse(Text, Typed);
  Result := '';
  for I := 0 to High(Atts) do
    if Atts[I].IsText then
      Result := Result + 'T|' + Atts[I].Name + '|' + Atts[I].Content + #1
    else
      Result := Result + 'F|' + Atts[I].Path + '|' + Atts[I].Name + '|' +
                Atts[I].Mime + '|' + Atts[I].Size + #1;
  Result := Result + #2 + Typed;
end;

function PrepareCase(const FileName: string): string;
var
  Content, Mime: string;
  Size: Int64;
begin
  case AttachPrepare(FileName, Content, Mime, Size) of
    ahInline:
      Result := AttachInlineBlock(AttachBaseName(FileName), Content);
    ahUpload:
      Result := AttachPathBlock('uploads/chat/' + AttachBaseName(FileName), Mime, Size);
    ahTooLarge:
      Result := 'TOOLARGE';
  else
    Result := 'UNREADABLE';
  end;
end;

function Answer(const Fn: string; const A: array of string): string;
begin
  if Fn = 'size' then Result := AttachFmtSize(StrToInt64(A[0]))
  else if Fn = 'ext' then Result := AttachExt(A[0])
  else if Fn = 'mime' then Result := AttachMime(A[0])
  else if Fn = 'kind' then Result := AttachKind(A[0], A[1])
  else if Fn = 'label' then Result := AttachTypeLabel(A[0], A[1])
  else if Fn = 'says' then
    Result := YN(AttachSaysText(A[0])) + YN(AttachSaysBinary(A[0]))
  else if Fn = 'binary' then Result := YN(AttachLooksBinary(BytesOf_(A[0])))
  else if Fn = 'istext' then Result := YN(AttachIsText(A[0], BytesOf_(A[1])))
  else if Fn = 'fence' then Result := AttachFence(A[0])
  else if Fn = 'inline' then Result := AttachInlineBlock(A[0], A[1])
  else if Fn = 'path' then Result := AttachPathBlock(A[0], A[1], StrToInt64(A[2]))
  else if Fn = 'parse' then Result := EncodeParse(A[0])
  else if Fn = 'summary' then Result := AttachSummary(A[0])
  else if Fn = 'lines' then Result := IntToStr(AttachLineCount(A[0]))
  else if Fn = 'prepare' then Result := PrepareCase(A[0])
  else Result := '?unknown case ' + Fn;
end;

procedure RunParity(const CasesFile: string);
var
  Lines, Parts: TStringList;
  I, J: Integer;
  Args: array of string;
begin
  Lines := TStringList.Create;
  Parts := TStringList.Create;
  try
    Lines.LoadFromFile(CasesFile);
    Parts.Delimiter := #9;
    Parts.StrictDelimiter := True;
    for I := 0 to Lines.Count - 1 do
    begin
      if Lines[I] = '' then Continue;
      Parts.DelimitedText := Lines[I];
      SetLength(Args, Parts.Count - 1);
      for J := 1 to Parts.Count - 1 do
        Args[J - 1] := FromHex(Parts[J]);
      WriteLn(ToHex(Answer(Parts[0], Args)));
    end;
  finally
    Parts.Free;
    Lines.Free;
  end;
end;

{ ---- the checks ---- }

procedure WriteFile_(const Name: string; const Data: string);
var
  FS: TFileStream;
begin
  FS := TFileStream.Create(Name, fmCreate);
  try
    if Data <> '' then FS.WriteBuffer(Data[1], Length(Data));
  finally
    FS.Free;
  end;
end;

procedure TestCompose;
var
  Text, Typed: string;
  Atts: TAttachments;
begin
  ExpectStr(AttachCompose([], 'hi'), 'hi', 'no attachments: the typed text alone');
  Text := AttachCompose([AttachInlineBlock('a.txt', 'one'),
                         AttachPathBlock('uploads/c/clip.mp4', 'video/mp4', 12345678)],
                        'look at these');
  ExpectStr(Text,
    'Attached file: a.txt'#10'```'#10'one'#10'```'#10#10 +
    'Attached file: uploads/c/clip.mp4 (video/mp4, 11.8 MB) -- saved in the workspace at that path'#10#10 +
    'look at these', 'two blocks, then the typed text');
  Atts := AttachParse(Text, Typed);
  ExpectTrue(Length(Atts) = 2, 'two attachments read back');
  if Length(Atts) = 2 then
  begin
    ExpectTrue(Atts[0].IsText, 'the first is inline text');
    ExpectStr(Atts[0].Name, 'a.txt', 'inline name');
    ExpectStr(Atts[0].Content, 'one', 'inline content');
    ExpectTrue(not Atts[1].IsText, 'the second is a workspace file');
    ExpectStr(Atts[1].Path, 'uploads/c/clip.mp4', 'path');
    ExpectStr(Atts[1].Name, 'clip.mp4', 'name from the path');
    ExpectStr(Atts[1].Mime, 'video/mp4', 'type');
    ExpectStr(Atts[1].Size, '11.8 MB', 'size as written');
  end;
  ExpectStr(Typed, 'look at these', 'the typed text after them');
  ExpectStr(AttachSummary(Text), 'look at these  [attached: 2 files]', 'summary');
  ExpectStr(AttachCompose([AttachInlineBlock('b.md', '')], ''),
    'Attached file: b.md'#10'```'#10#10'```', 'a block alone, an empty file');
  ExpectStr(AttachSummary('Attached file: b.md'#10'```'#10#10'```'), '[attached: b.md]',
    'summary of one file with nothing typed');
  ExpectStr(AttachSummary('plain words'), 'plain words', 'summary of a turn with no files');
end;

procedure TestPrepare;
var
  Content, Mime, Name, Big: string;
  Size: Int64;
  How: TAttachHow;
  FS: TFileStream;
begin
  Name := Scratch + 'notes.md';
  WriteFile_(Name, #$EF#$BB#$BF'# Notes'#10'caf'#$C3#$A9#10);
  How := AttachPrepare(Name, Content, Mime, Size);
  ExpectTrue(How = ahInline, 'a small text file is inlined');
  ExpectStr(Content, '# Notes'#10'caf'#$C3#$A9#10, 'its text, the BOM dropped');
  ExpectTrue(Size = 17, 'its size on disk, the BOM counted');

  Name := Scratch + 'Makefile';
  WriteFile_(Name, 'all:'#10#9'echo hi'#10);
  ExpectTrue(AttachPrepare(Name, Content, Mime, Size) = ahInline,
    'a text file with no extension is inlined (the bytes decide)');

  Name := Scratch + 'shot.png';
  WriteFile_(Name, #$89'PNG'#13#10#$1A#10#0#0#0#13'IHDR');
  How := AttachPrepare(Name, Content, Mime, Size);
  ExpectTrue(How = ahUpload, 'an image goes to the workspace');
  ExpectStr(Mime, 'image/png', 'named by its type');

  Name := Scratch + 'odd.txt';
  WriteFile_(Name, 'text'#0'with a NUL');
  How := AttachPrepare(Name, Content, Mime, Size);
  ExpectTrue(How = ahUpload, 'a .txt with a NUL in it is not inlined');
  ExpectStr(Mime, 'text/plain', 'and still named text/plain, from its extension');

  Name := Scratch + 'huge.log';
  Big := StringOfChar('x', AttachInlineMax + 10);
  WriteFile_(Name, Big);
  How := AttachPrepare(Name, Content, Mime, Size);
  ExpectTrue(How = ahUpload, 'text too long to inline goes to the workspace');
  ExpectStr(Mime, 'text/plain', 'as text/plain, not octet-stream');
  ExpectStr(Content, '', 'with no content held');

  Name := Scratch + 'blob.bin';
  WriteFile_(Name, #1#2#3#4#5#6#7#8);
  How := AttachPrepare(Name, Content, Mime, Size);
  ExpectTrue(How = ahUpload, 'binary bytes go to the workspace');
  ExpectStr(Mime, 'application/octet-stream', 'as octet-stream');

  { over the gateway's cap: a sparse file, nothing written }
  Name := Scratch + 'movie.mp4';
  FS := TFileStream.Create(Name, fmCreate);
  try
    FS.Size := Int64(AttachUploadMax) + 1;
  finally
    FS.Free;
  end;
  ExpectTrue(AttachPrepare(Name, Content, Mime, Size) = ahTooLarge,
    'a file over the upload cap is refused');
  DeleteFile(Name);

  ExpectTrue(AttachPrepare(Scratch + 'missing.txt', Content, Mime, Size) = ahUnreadable,
    'a file that cannot be opened is unreadable');
end;

procedure TestSizes;
begin
  ExpectStr(AttachFmtSize(0), '0 B', '0');
  ExpectStr(AttachFmtSize(1023), '1023 B', '1023');
  ExpectStr(AttachFmtSize(1280), '1.3 KB', 'a tie rounds up, as toFixed');
  ExpectStr(AttachFmtSize(10240), '10 KB', 'whole KB from 10 KB');
  ExpectStr(AttachFmtSize(1048576), '1.0 MB', '1 MB');
  ExpectStr(AttachFmtSize(Int64(3) * 1073741824 div 2), '1.5 GB', '1.5 GB');
  ExpectTrue(AttachTextLength('caf'#$C3#$A9) = 4, 'UTF-16 length of a 2-byte character');
  ExpectTrue(AttachTextLength(#$F0#$9F#$98#$80) = 2, 'a 4-byte character is two UTF-16 units');
  ExpectTrue(AttachUtf8Size('caf'#$C3#$A9) = 5, 'UTF-8 size');
end;

procedure RemoveScratch;
var
  SR: TSearchRec;
begin
  if FindFirst(Scratch + '*', faAnyFile, SR) = 0 then
  try
    repeat
      if (SR.Attr and faDirectory) = 0 then DeleteFile(Scratch + SR.Name);
    until FindNext(SR) <> 0;
  finally
    FindClose(SR);
  end;
  RemoveDir(Scratch);
end;

begin
  if (ParamCount >= 2) and (ParamStr(1) = '--parity') then
  begin
    RunParity(ParamStr(2));
    Halt(0);
  end;
  Scratch := IncludeTrailingPathDelimiter(GetTempDir(False)) +
             'client-attach-' + IntToStr(GetProcessID) + PathDelim;
  ForceDirectories(Scratch);
  TestCompose;
  TestPrepare;
  TestSizes;
  RemoveScratch;
  if Failures > 0 then
  begin
    WriteLn(Failures, ' failure(s)');
    Halt(1);
  end;
  WriteLn('client_attach_tests: all passed');
end.
