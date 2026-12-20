program file_times_tests;
(*
  SearchRecDateTime, DateTimeKey and FileTimeKey (PasClaw.Utils): the file
  times the KB and workflow-store signatures, the notes list, the cron
  session check and the desktop's off-origin warning read, now that
  Delphi's deprecated TSearchRec.Time and one-argument FileAge are gone.
  Pinned:

    - a known last-write time comes back from a TSearchRec within a second,
      and agrees with FileAge(Path, DT);
    - a file written just now reads as about now (local time, not UTC);
    - DateTimeKey is digits only, the same for the same time and different
      for a different one, down to the millisecond;
    - a changed file time changes FileTimeKey, an unchanged one does not;
    - a file that is not there gives '-1', as FileAge(Path) did.
*)
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$APPTYPE CONSOLE}
uses
  SysUtils, DateUtils, PasClaw.Utils;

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

function RecTime(const Path: string; out DT: TDateTime): Boolean;
var
  SR: TSearchRec;
begin
  Result := FindFirst(Path, faAnyFile, SR) = 0;
  if not Result then Exit;
  try
    DT := SearchRecDateTime(SR);
  finally
    FindClose(SR);
  end;
end;

function AllDigits(const S: string): Boolean;
var
  I: Integer;
begin
  Result := S <> '';
  for I := 1 to Length(S) do
    if (S[I] < '0') or (S[I] > '9') then Exit(False);
end;

var
  Path, Missing, K1, K2: string;
  Known, Other, DT, Aged: TDateTime;
begin
  Dir := JoinPath(GetTempDir(False), 'pasclaw-file-times-' + IntToStr(GetProcessID));
  ForceDirectories(Dir);
  Path := JoinPath(Dir, 'a.json');
  Missing := JoinPath(Dir, 'not-there.json');
  WriteFileText(Path, '{}');

  { Even seconds: a DOS file date, which FileSetDate takes, has 2 s steps. }
  Known := EncodeDateTime(2020, 6, 15, 10, 30, 0, 0);
  Other := EncodeDateTime(2021, 1, 2, 3, 4, 6, 0);

  WriteLn('fresh file');
  Check(RecTime(Path, DT), 'FindFirst finds the file');
  Check(SecondsBetween(DT, Now) <= 5,
        'a file written now reads as now, local time (' + DateTimeToStr(DT) + ')');

  WriteLn('known time');
  Check(FileSetDate(Path, DateTimeToFileDate(Known)) = 0, 'FileSetDate sets the time');
  Check(RecTime(Path, DT), 'FindFirst still finds it');
  Check(Abs(MilliSecondsBetween(DT, Known)) < 1000,
        'SearchRecDateTime gives it back within a second (' + DateTimeToStr(DT) + ')');
  Check(FileAge(Path, Aged), 'FileAge(Path, DT) reads it');
  Check(Abs(MilliSecondsBetween(DT, Aged)) < 1000, 'and the two agree');

  WriteLn('keys');
  K1 := FileTimeKey(Path);
  Check(AllDigits(K1) and (Length(K1) = 17), 'FileTimeKey is 17 digits (' + K1 + ')');
  Check(K1 = DateTimeKey(Aged), 'FileTimeKey is DateTimeKey of FileAge');
  Check(FileTimeKey(Path) = K1, 'an unchanged file keeps its key');
  Check(DateTimeKey(Known) = '20200615103000000', 'DateTimeKey spells the time out');
  Check(DateTimeKey(IncMilliSecond(Known, 1)) <> DateTimeKey(Known),
        'DateTimeKey tells times a millisecond apart');
  Check(FileSetDate(Path, DateTimeToFileDate(Other)) = 0, 'FileSetDate moves the time');
  K2 := FileTimeKey(Path);
  Check(K2 <> K1, 'a changed time changes the key (' + K2 + ')');
  Check(RecTime(Path, DT), 'FindFirst finds it again');
  Check(DateTimeKey(DT) = K2,
        'the search-record key matches the FileAge key');

  WriteLn('missing file');
  Check(FileTimeKey(Missing) = '-1', 'a missing file gives -1, as FileAge(Path) did');
  Check(not RecTime(Missing, DT), 'FindFirst does not find it');

  DeleteFile(Path);
  RemoveDir(Dir);
  if Fails > 0 then
  begin
    WriteLn(IntToStr(Fails) + ' failure(s)');
    Halt(1);
  end;
  WriteLn('file_times_tests: all OK');
end.
