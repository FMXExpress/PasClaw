program run_limits_win_tests;
(*
  The process runner's limits on the REAL Windows code path
  (PasClaw.Platform's CreateProcessW half, the one the Delphi build of
  PasClaw runs): what shell_exec, execute_code and RunArgvCapture do with a
  command that prints more than the output cap, one that never stops
  printing, and one that reads its stdin.

  Built with Delphi for Win64 (src/tests/run_limits_win_tests.dproj).
  `make test-run-limits-win` runs it under Wine when wine and the built exe
  are there (src/tests/run_limits_win_test.sh); it runs as it is on Windows
  too. The commands it runs are this exe started again:

    --flood N    print N lines of 80 bytes (0: for ever)
    --cat        read stdin to its end, then print "cat-done <bytes>"
    --exit N     exit with code N

  and it checks, through RunOneShot (cmd.exe /S /C, as shell_exec and
  execute_code run), RunOneShotWithEnv and RunArgvCapture (no shell, as the
  Docker backend runs):

    - 3.2 MB of output: the command runs to its end, the step after the
      big print runs, the exit code is the command's own (7), the first
      1 MiB is kept and the output ends with the "output truncated" note.
      (It was killed at the cap and reported exit 0, with no note.)
    - output that never ends: stopped at OneShotHardStopBytes with exit
      124 and the "stopped" note; the step after it does not run.
    - a command that reads stdin gets end-of-file at once. (Its stdin was
      a pipe nobody wrote to or closed: it waited for the timeout.)
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$APPTYPE CONSOLE}

uses
  {$IFDEF FPC}
  Windows,
  {$ELSE}
  Winapi.Windows,
  {$ENDIF}
  SysUtils, Classes, DateUtils,
  PasClaw.Platform;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Halt(1);
end;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

procedure CheckEqInt(Got, Want: Integer; const Msg: string);
begin
  if Got <> Want then Fail_(Format('%s (got %d, want %d)', [Msg, Got, Want]));
end;

procedure CheckHas(const Hay, Needle, Msg: string);
begin
  if Pos(Needle, Hay) = 0 then
    Fail_(Msg + ' -- expected "' + Needle + '" in: ' + Copy(Hay, Length(Hay) - 300, 301));
end;

function Tail(const S: string): string;
begin
  Result := Copy(S, Length(S) - 400, 401);
end;

{ ---- the child modes ---- }

procedure Flood(Lines: Integer);
const
  LineLen = 80;
  PerBlock = 512;
var
  Block: array[0..LineLen * PerBlock - 1] of AnsiChar;
  H: THandle;
  W: DWORD;
  i, j, Left: Integer;
begin
  for i := 0 to PerBlock - 1 do
  begin
    for j := 0 to LineLen - 3 do Block[i * LineLen + j] := 'x';
    Block[i * LineLen + LineLen - 2] := #13;
    Block[i * LineLen + LineLen - 1] := #10;
  end;
  H := GetStdHandle(STD_OUTPUT_HANDLE);
  Left := Lines;
  while (Lines = 0) or (Left > 0) do
  begin
    j := PerBlock;
    if (Lines > 0) and (Left < j) then j := Left;
    if not WriteFile(H, Block, j * LineLen, W, nil) then Halt(3);   { the reader went away }
    if Lines > 0 then Dec(Left, j);
  end;
end;

procedure CatStdin;
var
  Buf: array[0..4095] of Byte;
  H: THandle;
  R: DWORD;
  Total: Integer;
begin
  H := GetStdHandle(STD_INPUT_HANDLE);
  Total := 0;
  while ReadFile(H, Buf, SizeOf(Buf), R, nil) and (R > 0) do Inc(Total, R);
  WriteLn('cat-done ', Total);
end;

{ ---- the checks ---- }

var
  Exe, Q, Marker, Out_: string;
  Code: Integer;
  T0: TDateTime;
  Args: TStringList;
begin
  if (ParamCount >= 2) and (ParamStr(1) = '--flood') then
  begin
    Flood(StrToIntDef(ParamStr(2), 0));
    Halt(0);
  end;
  if (ParamCount >= 1) and (ParamStr(1) = '--cat') then
  begin
    CatStdin;
    Halt(0);
  end;
  if (ParamCount >= 2) and (ParamStr(1) = '--exit') then
    Halt(StrToIntDef(ParamStr(2), 1));

  Exe := ParamStr(0);
  Q := '"' + Exe + '"';
  Marker := IncludeTrailingPathDelimiter(ExtractFilePath(Exe)) + 'run-limits-after.txt';
  if FileExists(Marker) then DeleteFile(Marker);

  { ---- over the cap, but it ends ---- }
  Code := RunOneShot(Q + ' --flood 40000 & echo done> "' + Marker + '" & ' + Q + ' --exit 7', '', Out_);
  CheckEqInt(Code, 7, 'RunOneShot: the command''s own exit code after 3.2 MB of output');
  Check(FileExists(Marker), 'RunOneShot: the step after the big print ran');
  DeleteFile(Marker);
  CheckHas(Tail(Out_), 'output truncated: only the first ' + IntToStr(OneShotMaxBytes) + ' of 3200000 bytes',
    'RunOneShot: the output ends with the truncation note');
  CheckHas(Tail(Out_), 'to a file', 'RunOneShot: which says where large output belongs');
  Check(Length(Out_) < OneShotMaxBytes + 1024, 'RunOneShot: 1 MiB plus the note, got ' + IntToStr(Length(Out_)));
  Check(Copy(Out_, 1, 8) = 'xxxxxxxx', 'RunOneShot: the head of the output is kept');
  WriteLn('  ok: RunOneShot: output over the cap is cut and noted; the command finishes with its own exit code');

  Args := TStringList.Create;
  try
    Args.Add('PC_RUN_LIMITS=1');
    Code := RunOneShotWithEnv(Q + ' --flood 40000 & ' + Q + ' --exit 5', '', Args, Out_);
  finally
    Args.Free;
  end;
  CheckEqInt(Code, 5, 'RunOneShotWithEnv: the command''s own exit code');
  CheckHas(Tail(Out_), 'output truncated: only the first', 'RunOneShotWithEnv: the note');
  WriteLn('  ok: RunOneShotWithEnv: the same');

  Args := TStringList.Create;
  try
    Args.Add('--flood'); Args.Add('40000');
    Code := RunArgvCapture(Exe, Args, '', Out_, 60000);
  finally
    Args.Free;
  end;
  CheckEqInt(Code, 0, 'RunArgvCapture: the program''s own exit code (0), not 124');
  CheckHas(Tail(Out_), 'output truncated: only the first ' + IntToStr(OneShotMaxBytes) + ' of 3200000 bytes',
    'RunArgvCapture: the note');
  WriteLn('  ok: RunArgvCapture: the same');

  { ---- output that never ends ---- }
  T0 := Now;
  Code := RunOneShot(Q + ' --flood 0 & echo done> "' + Marker + '"', '', Out_);
  CheckEqInt(Code, OneShotStoppedExitCode, 'endless output: exit 124, never 0');
  CheckHas(Tail(Out_), 'stopped: the command printed more than ' + IntToStr(OneShotHardStopBytes) + ' bytes',
    'endless output: the output ends with the stopped note');
  Check(Length(Out_) < OneShotMaxBytes + 1024, 'endless output: only 1 MiB is kept');
  Sleep(500);
  Check(not FileExists(Marker), 'endless output: the step after it did not run');
  WriteLn(Format('  ok: endless output is stopped at the hard limit with exit 124 and a note (%d ms)',
    [MilliSecondsBetween(Now, T0)]));

  Args := TStringList.Create;
  try
    Args.Add('--flood'); Args.Add('0');
    Code := RunArgvCapture(Exe, Args, '', Out_, 120000);
  finally
    Args.Free;
  end;
  CheckEqInt(Code, OneShotStoppedExitCode, 'RunArgvCapture, endless output: exit 124');
  CheckHas(Tail(Out_), 'stopped: the command printed more than', 'RunArgvCapture, endless output: the note');
  Check(Pos('timed out', Out_) = 0, 'RunArgvCapture, endless output: stopped by the byte limit, not the clock');
  WriteLn('  ok: RunArgvCapture: endless output is stopped the same way');

  { ---- stdin is closed ---- }
  SetShellTimeoutOverrideMs(10000);
  T0 := Now;
  Code := RunOneShot(Q + ' --cat & echo after-cat', '', Out_);
  CheckEqInt(Code, 0, 'stdin: a command that reads stdin ends (124 is the timeout)');
  CheckHas(Out_, 'cat-done 0', 'stdin: it read end-of-file');
  CheckHas(Out_, 'after-cat', 'stdin: and the next command ran');
  Check(MilliSecondsBetween(Now, T0) < 6000, 'stdin: at once, not at the timeout');
  SetShellTimeoutOverrideMs(-1);
  Args := TStringList.Create;
  try
    Args.Add('--cat');
    T0 := Now;
    Code := RunArgvCapture(Exe, Args, '', Out_, 10000);
  finally
    Args.Free;
  end;
  CheckEqInt(Code, 0, 'RunArgvCapture, stdin: the program ends');
  CheckHas(Out_, 'cat-done 0', 'RunArgvCapture, stdin: it read end-of-file');
  Check(MilliSecondsBetween(Now, T0) < 6000, 'RunArgvCapture, stdin: at once');
  WriteLn('  ok: a command that reads stdin gets end-of-file at once');

  WriteLn('run_limits_win_tests: OK');
end.
