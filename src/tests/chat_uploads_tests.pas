program chat_uploads_tests;
(*
  Pins POST /v1/uploads' saving half -- SaveChatUpload, and the two
  cleaners in front of it, SafeUploadName and SafeUploadFolder -- which the
  chat composers use to put a binary attachment (an image, a video, a PDF)
  into the workspace instead of reading it as text into the message.

  What must hold, because the route writes a file wherever these say:
    - a client name or chat id is one plain path segment: no separators,
      no '..', no leading dot or dash, no device names, nothing but
      letters, digits, '.', '-' and '_'; the extension survives;
    - the file lands at <workspace>/uploads/<chat>/<name>, byte for byte,
      and the answer's path is that, workspace-relative and '/'-separated;
    - an existing file is never overwritten: name-2.ext, name-3.ext --
      also when uploads of one name land at the same moment (each gets a
      name of its own and keeps its own bytes);
    - an empty body, a missing name and a body over the cap are refused
      with 400 / 400 / 413, and nothing is written;
    - (Unix) an uploads directory that is a symlink out of the workspace
      is refused (403), and a dangling symlink at the target name is not
      followed out of it.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, SyncObjs,
  {$IFDEF UNIX}BaseUnix,{$ENDIF}
  PasClaw.Utils,           { JoinPath }
  PasClaw.Config,          { TSandboxPolicy }
  PasClaw.Tools.Sandbox,   { ConfigureSandbox }
  PasClaw.Gateway.Server;  { SafeUploadName, SafeUploadFolder, SaveChatUpload }

var
  Failures: Integer = 0;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Inc(Failures);
end;

procedure ExpectStr(const Got, Want, Msg: string);
begin
  if Got <> Want then Fail_(Msg + ' -- got "' + Got + '", want "' + Want + '"');
end;

procedure ExpectInt(Got, Want: Int64; const Msg: string);
begin
  if Got <> Want then Fail_(Msg + ' -- got ' + IntToStr(Got) + ', want ' + IntToStr(Want));
end;

procedure ExpectTrue(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

function PlainOnly(const S: string): Boolean;
var
  i: Integer;
begin
  Result := S <> '';
  for i := 1 to Length(S) do
    if not CharInSet(S[i], ['A'..'Z', 'a'..'z', '0'..'9', '.', '-', '_']) then Exit(False);
  if Result and CharInSet(S[1], ['.', '-', '_']) then Result := False;
end;

function Bytes(const S: string): TMemoryStream;
var
  B: TBytes;
begin
  Result := TMemoryStream.Create;
  B := TEncoding.UTF8.GetBytes(S);
  if Length(B) > 0 then Result.WriteBuffer(B[0], Length(B));
end;

function BinaryBytes(N: Integer): TMemoryStream;
var
  i: Integer;
  B: Byte;
begin
  Result := TMemoryStream.Create;
  for i := 0 to N - 1 do
  begin
    B := Byte((i * 37) mod 256);   { includes 0x00 and every high byte }
    Result.WriteBuffer(B, 1);
  end;
end;

function FileBytesEqual(const Path: string; M: TMemoryStream): Boolean;
var
  F: TMemoryStream;
begin
  Result := False;
  if not FileExists(Path) then Exit;
  F := TMemoryStream.Create;
  try
    F.LoadFromFile(Path);
    Result := (F.Size = M.Size) and CompareMem(F.Memory, M.Memory, M.Size);
  finally
    F.Free;
  end;
end;

procedure TestNames;
const
  Weird: array[0..9] of string = ('a/b', '/', '\', 'x/../../y', ' .. ', '~/.ssh/id_rsa',
                                  'C:\x\y.z', 'a:b.txt', '%2e%2e%2fx', 'é');
var
  Long, Got: string;
  i: Integer;
begin
  ExpectStr(SafeUploadName('notes.txt'), 'notes.txt', 'a plain name is kept');
  ExpectStr(SafeUploadName('clip.mp4'), 'clip.mp4', 'a video name is kept');
  ExpectStr(SafeUploadName('archive.tar.gz'), 'archive.tar.gz', 'inner dots are kept');
  ExpectStr(SafeUploadName('../../etc/passwd'), 'passwd', 'a POSIX path keeps only its leaf');
  ExpectStr(SafeUploadName('..\..\windows\win.ini'), 'win.ini', 'a Windows path keeps only its leaf');
  ExpectStr(SafeUploadName('My Clip (1).mp4'), 'My_Clip_1.mp4', 'spaces and brackets become one _');
  ExpectStr(SafeUploadName('.env'), 'file.env', 'a dotfile is not hidden');
  ExpectStr(SafeUploadName('..'), 'file', '".." is not a name');
  ExpectStr(SafeUploadName('.'), 'file', '"." is not a name');
  ExpectStr(SafeUploadName('-rf'), 'rf', 'a leading dash goes');
  ExpectStr(SafeUploadName('a'#0'b.txt'), 'a_b.txt', 'a NUL is not passed on');
  ExpectStr(SafeUploadName('日本語.txt'), 'file.txt', 'a non-ASCII base keeps the extension');
  ExpectStr(SafeUploadName('CON.txt'), 'CON_.txt', 'a Windows device name is defused');
  ExpectStr(SafeUploadName('lpt3'), 'lpt3_', 'a device name in any case');
  ExpectStr(SafeUploadName(''), 'file', 'an empty name');
  Long := '';
  for i := 1 to 300 do Long := Long + 'a';
  Got := SafeUploadName(Long + '.png');
  ExpectTrue(Length(Got) <= 100, 'a long name is cut to 100 (' + IntToStr(Length(Got)) + ')');
  ExpectTrue(Copy(Got, Length(Got) - 3, 4) = '.png', 'a cut name keeps its extension: ' + Got);
  Got := SafeUploadName('report.averyveryveryverylongextension');
  ExpectTrue(PlainOnly(Got) and (Pos('.', Got) = 0), 'an absurd extension folds into the name: ' + Got);
  for i := Low(Weird) to High(Weird) do
    ExpectTrue(PlainOnly(SafeUploadName(Weird[i])), 'only plain characters for "' + Weird[i] +
               '": ' + SafeUploadName(Weird[i]));

  ExpectStr(SafeUploadFolder('desktop-demo'), 'desktop-demo', 'a chat id is kept');
  ExpectStr(SafeUploadFolder('20261205T101010-abc'), '20261205T101010-abc', 'a web chat id is kept');
  ExpectStr(SafeUploadFolder('../x'), 'x', 'a traversal chat id is defused');
  ExpectStr(SafeUploadFolder('a/b\c'), 'a_b_c', 'separators in a chat id');
  ExpectStr(SafeUploadFolder(''), 'chat', 'no chat id');
  ExpectStr(SafeUploadFolder('..'), 'chat', 'a chat id of ".."');
  ExpectTrue(Length(SafeUploadFolder(Long)) <= 64, 'a long chat id is cut');
  if Failures = 0 then WriteLn('  ok: names and chat ids are one plain path segment');
end;

procedure TestSave(const Ws: string);
var
  R: TChatUploadResult;
  M, M2: TMemoryStream;
  Before: Integer;
begin
  Before := Failures;
  M := BinaryBytes(4096);
  try
    R := SaveChatUpload('desktop-demo', 'clip.mp4', M, 1024 * 1024);
    ExpectInt(R.Status, 200, 'a binary upload saves: ' + R.Error);
    ExpectStr(R.RelPath, 'uploads/desktop-demo/clip.mp4', 'the answer names the workspace path');
    ExpectStr(R.Name, 'clip.mp4', 'the leaf');
    ExpectInt(R.Bytes, 4096, 'the size');
    ExpectTrue(FileBytesEqual(JoinPath(Ws, 'uploads/desktop-demo/clip.mp4'), M),
               'the file in the workspace is the body, byte for byte');

    R := SaveChatUpload('desktop-demo', 'clip.mp4', M, 1024 * 1024);
    ExpectStr(R.RelPath, 'uploads/desktop-demo/clip-2.mp4', 'a second clip.mp4 does not overwrite');
    R := SaveChatUpload('desktop-demo', 'clip.mp4', M, 1024 * 1024);
    ExpectStr(R.RelPath, 'uploads/desktop-demo/clip-3.mp4', 'nor a third');
    R := SaveChatUpload('desktop-demo', 'README', M, 1024 * 1024);
    R := SaveChatUpload('desktop-demo', 'README', M, 1024 * 1024);
    ExpectStr(R.RelPath, 'uploads/desktop-demo/README-2', 'a name with no extension');

    R := SaveChatUpload('../../outside', '../../../escape.bin', M, 1024 * 1024);
    ExpectInt(R.Status, 200, 'a traversal name is cleaned, not obeyed');
    ExpectStr(R.RelPath, 'uploads/outside/escape.bin', 'and lands inside uploads/');
    ExpectTrue(not FileExists(JoinPath(ExtractFileDir(Ws), 'escape.bin')), 'nothing was written beside the workspace');

    R := SaveChatUpload('', 'x.bin', M, 1024 * 1024);
    ExpectStr(R.RelPath, 'uploads/chat/x.bin', 'no chat id: uploads/chat/');

    { The cap. }
    R := SaveChatUpload('cap', 'big.bin', M, 4095);
    ExpectInt(R.Status, 413, 'a body over the cap is refused');
    ExpectTrue(Pos('too large', R.Error) > 0, 'and says so: ' + R.Error);
    ExpectTrue(not DirectoryExists(JoinPath(Ws, 'uploads/cap')), 'and nothing is written');
    R := SaveChatUpload('cap', 'fits.bin', M, 4096);
    ExpectInt(R.Status, 200, 'a body exactly at the cap is taken');
  finally
    M.Free;
  end;

  M2 := Bytes('');
  try
    R := SaveChatUpload('s', 'empty.txt', M2, 1024);
    ExpectInt(R.Status, 400, 'an empty body is refused');
  finally
    M2.Free;
  end;
  R := SaveChatUpload('s', 'none.txt', nil, 1024);
  ExpectInt(R.Status, 400, 'no body is refused');
  M2 := Bytes('hello');
  try
    R := SaveChatUpload('s', '   ', M2, 1024);
    ExpectInt(R.Status, 400, 'a missing name is refused');
    ExpectTrue(Pos('name', R.Error) > 0, 'and says which: ' + R.Error);
  finally
    M2.Free;
  end;
  if Failures = Before then
    WriteLn('  ok: uploads land in uploads/<chat>/ byte for byte, never overwrite, and are capped');
end;

{$IFDEF UNIX}
procedure TestSymlinks(const Root: string);
var
  Ws, Outside: string;
  R: TChatUploadResult;
  M: TMemoryStream;
  Pol: TSandboxPolicy;
  Before: Integer;
begin
  Before := Failures;
  M := Bytes('payload');
  try
    { uploads/ itself a symlink out of the workspace. }
    Ws := JoinPath(Root, 'ws-link');
    Outside := JoinPath(Root, 'outside');
    ForceDirectories(Ws);
    ForceDirectories(Outside);
    if fpSymlink(PChar(Outside), PChar(JoinPath(Ws, 'uploads'))) <> 0 then
      Fail_('could not make the uploads symlink')
    else
    begin
      Pol := Default(TSandboxPolicy);
      ConfigureSandbox(Pol, Ws);
      R := SaveChatUpload('s', 'x.txt', M, 1024);
      ExpectInt(R.Status, 403, 'an uploads/ that leads out of the workspace is refused');
      ExpectTrue(not FileExists(JoinPath(Outside, 's/x.txt')), 'and nothing is written there');
    end;

    { A dangling symlink at the name the file would take. }
    Ws := JoinPath(Root, 'ws-dangle');
    ForceDirectories(JoinPath(Ws, 'uploads/s'));
    Pol := Default(TSandboxPolicy);
    ConfigureSandbox(Pol, Ws);
    if fpSymlink(PChar(JoinPath(Outside, 'planted.txt')),
                 PChar(JoinPath(Ws, 'uploads/s/evil.txt'))) <> 0 then
      Fail_('could not make the dangling symlink')
    else
    begin
      R := SaveChatUpload('s', 'evil.txt', M, 1024);
      ExpectInt(R.Status, 200, 'an upload beside a dangling link is saved');
      ExpectStr(R.RelPath, 'uploads/s/evil-2.txt', 'under a free name');
      ExpectTrue(not FileExists(JoinPath(Outside, 'planted.txt')), 'the link was not followed out');
    end;
  finally
    M.Free;
  end;
  if Failures = Before then
    WriteLn('  ok: symlinks do not carry an upload out of the workspace');
end;
{$ENDIF}

{ Sixteen uploads of one name, let go at the same moment -- as the
  composer sends two "clip.mp4" from different folders. Each must get a
  name of its own and keep its own bytes: with the free-name check and the
  create apart, two found the same name free and the second truncated the
  first. }
const
  RaceN = 16;
type
  TRaceUpload = class(TThread)
  public
    Go: TEvent;
    Tag: Byte;
    { '' for the same-name race: chat "race", file "same.bin" }
    Session, FileName: string;
    R: TChatUploadResult;
    procedure Execute; override;
  end;

procedure TRaceUpload.Execute;
var
  M: TMemoryStream;
  I: Integer;
  B: Byte;
begin
  M := TMemoryStream.Create;
  try
    B := Tag;
    for I := 1 to 64 * 1024 do M.WriteBuffer(B, 1);
    Go.WaitFor(INFINITE);
    if Session = '' then
      R := SaveChatUpload('race', 'same.bin', M, 1024 * 1024)
    else
      R := SaveChatUpload(Session, FileName, M, 1024 * 1024);
  finally
    M.Free;
  end;
end;

procedure TestConcurrentSameName(const Ws: string);
var
  T: array[0..RaceN - 1] of TRaceUpload;
  Go: TEvent;
  I, J, Before: Integer;
  Seen: TStringList;
  F: TFileStream;
  Buf: array of Byte;
  Own: Boolean;
begin
  Before := Failures;
  Go := TEvent.Create(nil, True, False, '');
  Seen := TStringList.Create;
  try
    for I := 0 to RaceN - 1 do
    begin
      T[I] := TRaceUpload.Create(True);
      T[I].Go := Go;
      T[I].Tag := I + 1;
      T[I].Start;
    end;
    Sleep(50);
    Go.SetEvent;
    for I := 0 to RaceN - 1 do T[I].WaitFor;
    for I := 0 to RaceN - 1 do
    begin
      if T[I].R.Status <> 200 then
      begin
        Fail_('a concurrent upload failed: ' + T[I].R.Error);
        Continue;
      end;
      if Seen.IndexOf(T[I].R.RelPath) >= 0 then
        Fail_('two uploads were answered the same path: ' + T[I].R.RelPath)
      else
        Seen.Add(T[I].R.RelPath);
      { the file at that path is all this upload's byte }
      F := TFileStream.Create(JoinPath(Ws, StringReplace(T[I].R.RelPath, '/', PathDelim, [rfReplaceAll])),
                              fmOpenRead or fmShareDenyNone);
      try
        SetLength(Buf, F.Size);
        if F.Size > 0 then F.ReadBuffer(Buf[0], F.Size);
      finally
        F.Free;
      end;
      Own := Length(Buf) = 64 * 1024;
      if Own then
        for J := 0 to High(Buf) do
          if Buf[J] <> I + 1 then begin Own := False; Break; end;
      if not Own then
        Fail_('the file at ' + T[I].R.RelPath + ' is not that upload''s bytes (' +
              IntToStr(Length(Buf)) + ' bytes)');
    end;
    for I := 0 to RaceN - 1 do T[I].Free;
  finally
    Seen.Free;
    Go.Free;
  end;
  if Failures = Before then
    WriteLn('  ok: uploads of one name at the same moment each get a name and keep their bytes');
end;

(* Several files into a chat whose uploads/ folder does not exist yet, at
   the same moment -- what the composers do on a new chat's first send of
   more than one file: each upload runs ForceDirectories on that folder, and
   all but the one that made it found it made under them and failed with
   "could not create uploads/<chat>". Rounds, each into a fresh folder, so
   the window is hit. *)
procedure TestConcurrentNewFolder;
const
  Rounds = 25;
var
  T: array[0..RaceN - 1] of TRaceUpload;
  Go: TEvent;
  I, Round, Before: Integer;
begin
  Before := Failures;
  for Round := 1 to Rounds do
  begin
    Go := TEvent.Create(nil, True, False, '');
    try
      for I := 0 to RaceN - 1 do
      begin
        T[I] := TRaceUpload.Create(True);
        T[I].Go := Go;
        T[I].Tag := I + 1;
        T[I].Session := 'fresh-' + IntToStr(Round);
        T[I].FileName := 'file' + IntToStr(I) + '.bin';
        T[I].Start;
      end;
      Sleep(20);
      Go.SetEvent;
      for I := 0 to RaceN - 1 do T[I].WaitFor;
      for I := 0 to RaceN - 1 do
      begin
        if T[I].R.Status <> 200 then
          Fail_('round ' + IntToStr(Round) + ': an upload into a new folder failed: ' +
                T[I].R.Error);
        T[I].Free;
      end;
    finally
      Go.Free;
    end;
    if Failures > Before then Break;
  end;
  if Failures = Before then
    WriteLn('  ok: files into a chat''s new folder at the same moment all land');
end;

var
  Root, Ws: string;
  Pol: TSandboxPolicy;
begin
  { Under $PASCLAW_HOME, which the Makefile target makes fresh. }
  Root := JoinPath(GetHome, 'chat-uploads');
  Ws := JoinPath(Root, 'ws');
  ForceDirectories(Ws);
  Pol := Default(TSandboxPolicy);
  ConfigureSandbox(Pol, Ws);

  TestNames;
  TestSave(Ws);
  TestConcurrentSameName(Ws);
  TestConcurrentNewFolder;
  {$IFDEF UNIX}
  TestSymlinks(Root);
  {$ENDIF}

  if Failures > 0 then
  begin
    WriteLn(IntToStr(Failures) + ' failure(s)');
    Halt(1);
  end;
  WriteLn('chat uploads: OK');
end.
