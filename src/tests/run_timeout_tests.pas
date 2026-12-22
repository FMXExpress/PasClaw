program run_timeout_tests;
(*
  Pins RunArgvCapture's TimeoutMs cap -- the guard that keeps a wedged
  Docker daemon (`docker info` that never returns) from hanging
  serve/agent at startup. A timed-out child must be terminated, report
  124, carry a "timed out" note, and -- crucially -- the call must return
  in roughly the timeout window, not run to completion.

  Unix-only (drives /bin/sh); the CI test runner is FPC/Linux.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, Classes,
  PasClaw.Platform;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Halt(1);
end;

{$IFDEF UNIX}
function ElapsedMs(const StartT: TDateTime): Int64;
begin
  Result := Trunc((Now - StartT) * 86400000.0);
end;

procedure RunChecks;
var
  Args: TStrings;
  Output, Marker: string;
  Code: Integer;
  StartT: TDateTime;
  Elapsed: Int64;
begin
  { 1. A child that sleeps far past the timeout is killed at ~the deadline. }
  Args := TStringList.Create;
  try
    Args.Add('-c');
    Args.Add('sleep 10');
    StartT := Now;
    Code := RunArgvCapture('/bin/sh', Args, '', Output, 500);
    Elapsed := ElapsedMs(StartT);
  finally
    Args.Free;
  end;
  if Code <> 124 then Fail_(Format('timed-out child should return 124, got %d', [Code]));
  if Pos('timed out', LowerCase(Output)) = 0 then
    Fail_('timed-out output should note the timeout, got: ' + Output);
  if Elapsed > 4000 then
    Fail_(Format('timeout did not bound runtime: took %d ms (cap 500)', [Elapsed]));

  { 2. A fast child finishes normally well within a generous timeout -- the
       cap must not interfere with successful runs. }
  Args := TStringList.Create;
  try
    Args.Add('-c');
    Args.Add('printf hello');
    Code := RunArgvCapture('/bin/sh', Args, '', Output, 5000);
  finally
    Args.Free;
  end;
  if Code <> 0 then Fail_(Format('fast child should return 0, got %d', [Code]));
  if Trim(Output) <> 'hello' then Fail_('fast child output mismatch: ' + Output);

  { 3. TimeoutMs = 0 keeps the historical unbounded behaviour (still completes). }
  Args := TStringList.Create;
  try
    Args.Add('-c');
    Args.Add('printf ok');
    Code := RunArgvCapture('/bin/sh', Args, '', Output, 0);
  finally
    Args.Free;
  end;
  if (Code <> 0) or (Trim(Output) <> 'ok') then
    Fail_('TimeoutMs=0 path regressed: code=' + IntToStr(Code) + ' out=' + Output);

  (* 4. Output over the cap: the child runs to its end with its own exit
        code, the rest is dropped and the output says so. It was killed at
        the cap and reported 124 with no note. (The Docker backend's
        commands come through here.) *)
  Marker := IncludeTrailingPathDelimiter(GetTempDir) +
            'pasclaw-argv-cap-' + IntToStr(CurrentPid) + '.txt';
  if FileExists(Marker) then DeleteFile(Marker);
  Args := TStringList.Create;
  try
    Args.Add('-c');
    Args.Add('seq 1 300000; echo done > "' + Marker + '"; exit 7');
    Code := RunArgvCapture('/bin/sh', Args, '', Output, 20000);
  finally
    Args.Free;
  end;
  if Code <> 7 then Fail_(Format('over the cap: want the child''s own exit 7, got %d', [Code]));
  if not FileExists(Marker) then Fail_('over the cap: the step after the big print did not run');
  DeleteFile(Marker);
  if Pos('output truncated: only the first ' + IntToStr(OneShotMaxBytes) + ' of 1988895 bytes',
         Copy(Output, Length(Output) - 400, 401)) = 0 then
    Fail_('over the cap: no truncation note at the end: ' + Copy(Output, Length(Output) - 200, 201));
  if Length(Output) > OneShotMaxBytes + 1024 then
    Fail_('over the cap: kept more than 1 MiB: ' + IntToStr(Length(Output)));

  { 5. A flood that never ends is stopped at the hard limit: 124 and a note. }
  Args := TStringList.Create;
  try
    Args.Add('-c');
    Args.Add('yes flood');
    Code := RunArgvCapture('/bin/sh', Args, '', Output, 60000);
  finally
    Args.Free;
  end;
  if Code <> OneShotStoppedExitCode then
    Fail_(Format('endless output: want 124, got %d', [Code]));
  if Pos('stopped: the command printed more than', Copy(Output, Length(Output) - 400, 401)) = 0 then
    Fail_('endless output: no stopped note');
  if Pos('timed out', Output) > 0 then Fail_('endless output: stopped by the byte limit, not the clock');

  { 6. stdin is closed: a child that reads it gets end-of-file at once. }
  Args := TStringList.Create;
  try
    Args.Add('-c');
    Args.Add('cat; echo after-cat');
    StartT := Now;
    Code := RunArgvCapture('/bin/sh', Args, '', Output, 5000);
    Elapsed := ElapsedMs(StartT);
  finally
    Args.Free;
  end;
  if (Code <> 0) or (Pos('after-cat', Output) = 0) then
    Fail_('stdin: cat should end at once: code=' + IntToStr(Code) + ' out=' + Output);
  if Elapsed > 3000 then Fail_(Format('stdin: cat waited %d ms', [Elapsed]));
end;
{$ENDIF}

begin
  {$IFDEF UNIX}
  RunChecks;
  {$ENDIF}
  WriteLn('run_timeout_tests: OK');
end.
