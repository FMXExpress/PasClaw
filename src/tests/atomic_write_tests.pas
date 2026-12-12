program atomic_write_tests;
(*
  WriteFileTextAtomic (PasClaw.Utils), which config.json is saved with.

  WriteFileText truncates the file and then writes it, so a reader in
  between gets an empty or partial file: the web UI's setup-wizard test
  read config.json at the moment the wizard recorded setup as done and
  failed with "Unexpected end of JSON input", once in a few runs. Pinned:

    - a reader never sees anything but a whole version, however often a
      writer replaces the file (WriteFileText fails this within a few
      hundred reads);
    - the file's mode is kept (a 0600 config.json stays 0600);
    - a symbolic link is written through, and stays a link;
    - no temp file is left beside it;
    - a file that is not there yet is made.
*)
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$APPTYPE CONSOLE}
uses
  {$IFDEF FPC}{$IFDEF UNIX}cthreads, BaseUnix,{$ENDIF}{$ENDIF}
  SysUtils, Classes, PasClaw.Utils;

var
  Fails: Integer = 0;
  Dir: string;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if Cond then WriteLn('  ok: ' + Msg)
  else
  begin
    WriteLn('FAIL: ' + Msg);
    Inc(Fails);
  end;
end;

function Version(N: Integer): string;
var
  I: Integer;
begin
  { Big enough that a write takes more than one syscall's worth of time. }
  Result := '{"version":' + IntToStr(N) + ',"pad":"';
  for I := 1 to 20000 do Result := Result + Chr(Ord('a') + (N + I) mod 26);
  Result := Result + '"}';
end;

function IsWhole(const S: string): Boolean;
begin
  Result := (Length(S) > 20) and (Copy(S, 1, 11) = '{"version":') and
            (Copy(S, Length(S) - 1, 2) = '"}');
end;

type
  TWriter = class(TThread)
  public
    Path: string;
    Atomic: Boolean;
    procedure Execute; override;
  end;

procedure TWriter.Execute;
var
  N: Integer;
begin
  N := 0;
  while not Terminated do
  begin
    Inc(N);
    if Atomic then WriteFileTextAtomic(Path, Version(N))
    else WriteFileText(Path, Version(N));
  end;
end;

{ Reads Path while a writer replaces it; how many reads were not whole. }
function TornReads(Atomic: Boolean; Reads: Integer): Integer;
var
  W: TWriter;
  I: Integer;
  S: string;
begin
  Result := 0;
  WriteFileText(JoinPath(Dir, 'race.json'), Version(0));
  W := TWriter.Create(True);
  W.Path := JoinPath(Dir, 'race.json');
  W.Atomic := Atomic;
  W.FreeOnTerminate := False;
  W.Start;
  try
    for I := 1 to Reads do
    begin
      try
        S := ReadFileText(JoinPath(Dir, 'race.json'));
      except
        S := '';
      end;
      if not IsWhole(S) then Inc(Result);
    end;
  finally
    W.Terminate;
    W.WaitFor;
    W.Free;
  end;
end;

function TempLeft: Boolean;
var
  SR: TSearchRec;
begin
  Result := False;
  if FindFirst(JoinPath(Dir, '*.tmp-*'), faAnyFile, SR) = 0 then
  begin
    Result := True;
    FindClose(SR);
  end;
end;

var
  P, L: string;
  Torn: Integer;
  {$IFDEF FPC}{$IFDEF UNIX}
  St: Stat;
  {$ENDIF}{$ENDIF}
begin
  Dir := JoinPath(GetTempDir, 'pasclaw-atomic-' + IntToStr(GetProcessID));
  ForceDirectories(Dir);
  try
    Torn := TornReads(True, 2000);
    Check(Torn = 0, Format('2000 reads while the file is replaced: none torn (%d)', [Torn]));
    Check(not TempLeft, 'no temp file is left beside it');

    P := JoinPath(Dir, 'new.json');
    WriteFileTextAtomic(P, '{"a":1}');
    Check(ReadFileText(P) = '{"a":1}', 'a file that is not there yet is made');
    WriteFileTextAtomic(P, '{"a":2}');
    Check(ReadFileText(P) = '{"a":2}', 'and replaced');

    {$IFDEF FPC}{$IFDEF UNIX}
    FpChmod(P, &600);
    WriteFileTextAtomic(P, '{"a":3}');
    Check((FpStat(P, St) = 0) and ((St.st_mode and &777) = &600),
          'a 0600 file stays 0600');

    L := JoinPath(Dir, 'link.json');
    FpSymlink(PChar(P), PChar(L));
    WriteFileTextAtomic(L, '{"a":4}');
    Check((FpLStat(L, St) = 0) and FpS_ISLNK(St.st_mode), 'a symbolic link stays a link');
    Check(ReadFileText(P) = '{"a":4}', 'and its target has the new text');
    {$ENDIF}{$ENDIF}
    Check(not TempLeft, 'still no temp file');

    { The old way, to show the test can tell: torn reads within a few. }
    Torn := TornReads(False, 2000);
    WriteLn(Format('  (WriteFileText, for comparison: %d of 2000 reads torn)', [Torn]));
  finally
    DeleteFile(JoinPath(Dir, 'race.json'));
    DeleteFile(JoinPath(Dir, 'new.json'));
    DeleteFile(JoinPath(Dir, 'link.json'));
    RemoveDir(Dir);
  end;
  if Fails > 0 then
  begin
    WriteLn(Format('atomic_write_tests: %d failed', [Fails]));
    Halt(1);
  end;
  WriteLn('atomic_write_tests: OK');
end.
