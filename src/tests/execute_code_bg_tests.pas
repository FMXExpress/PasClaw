program execute_code_bg_tests;
(*
  execute_code run as a job its call waits on, so a long script can be sent
  to the background -- the same job, routes and completion path a
  shell_exec command has (PasClaw.Agent.SubagentBg). Pinned here, without
  a model or a gateway:

    - the pure texts: the job's label (the script, cut) and what the call
      answers when the script is sent away (job handle, output so far, the
      job verbs; "(nothing yet)" before any output);
    - a registry with execute_code and the background tools: a short
      script answers as it always did (exit=0 and its output) and leaves
      nothing on the Background list, and its script file is gone;
    - while a script runs it is listed as a foreground job ("can_detach"),
      named execute_code, its command the script;
    - DetachBackgroundJobs (what POST /v1/background/detach does) ends the
      call at once with the hand-off text and the output so far; the job
      runs on, finishes with the rest of the output, is drained as a
      [background shell results] entry, and its script file goes;
    - cancelling a script its call waits on (the Stop button) kills the
      process tree -- a child it started in the background is gone too --
      and the call answers exit=130;
    - the env reaches the script: code mode's PASCLAW_TOOL_RPC_INFO is set
      in a script run as a job.

  usage: PASCLAW_HOME=<scratch dir> execute_code_bg_tests
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, DateUtils,
  PasClaw.Config,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.Shell,
  PasClaw.Tools.ExecuteCode,
  PasClaw.Agent.Subagent,
  PasClaw.Agent.SubagentBg,
  PasClaw.Platform;

var
  Failures: Integer = 0;

procedure Fail_(const Msg: string);
begin
  WriteLn('  FAIL: ', Msg);
  Inc(Failures);
end;

procedure AssertTrue(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

procedure AssertContains(const Haystack, Needle, Msg: string);
begin
  if Pos(Needle, Haystack) = 0 then
    Fail_(Msg + ' -- wanted "' + Needle + '" in: ' + Copy(Haystack, 1, 600));
end;

procedure AssertNotContains(const Haystack, Needle, Msg: string);
begin
  if Pos(Needle, Haystack) > 0 then
    Fail_(Msg + ' -- did not want "' + Needle + '" in: ' + Copy(Haystack, 1, 600));
end;

type
  { The turn, waiting on its execute_code call. }
  TCodeCaller = class(TThread)
  public
    Reg: TToolRegistry;
    Args, Res, Err: string;
  protected
    procedure Execute; override;
  end;

procedure TCodeCaller.Execute;
begin
  Res := Reg.RunTool('execute_code', Args, Err);
end;

function CodeArgs(const Code: string): string;
begin
  Result := '{"lang":"bash","code":"' +
    StringReplace(StringReplace(Code, '"', '\"', [rfReplaceAll]), #10, '\n', [rfReplaceAll]) + '"}';
end;

function StartCall(Reg: TToolRegistry; const Code: string): TCodeCaller;
begin
  Result := TCodeCaller.Create(True);
  Result.Reg := Reg;
  Result.Args := CodeArgs(Code);
  Result.FreeOnTerminate := False;
  Result.Start;
end;

function WaitFinished(T: TThread; Ms: Integer): Boolean;
var
  Deadline: TDateTime;
begin
  Deadline := IncMilliSecond(Now, Ms);
  while not T.Finished and (Now < Deadline) do Sleep(20);
  Result := T.Finished;
end;

{ The execute_code job running now (foreground or not); '' when none. }
function ExecJob(out Info: TBgJobInfo): Boolean;
var
  Jobs: TBgJobInfoArray;
  i: Integer;
begin
  Result := False;
  Info := Default(TBgJobInfo);
  Jobs := ListBackgroundJobs;
  for i := 0 to High(Jobs) do
    if (Jobs[i].AgentName = 'execute_code') and (Jobs[i].State = 'running') then
    begin
      Info := Jobs[i];
      Exit(True);
    end;
end;

function WaitExecJob(Ms: Integer; out Info: TBgJobInfo): Boolean;
var
  Deadline: TDateTime;
begin
  Deadline := IncMilliSecond(Now, Ms);
  repeat
    if ExecJob(Info) then Exit(True);
    Sleep(20);
  until Now >= Deadline;
  Result := False;
end;

function WaitJobDone(const Handle: string; Ms: Integer; out Info: TBgJobInfo): Boolean;
var
  Deadline: TDateTime;
begin
  Deadline := IncMilliSecond(Now, Ms);
  repeat
    if GetBackgroundJob(Handle, Info) and (Info.State <> 'running') and (Info.FinishedAt <> 0) then
      Exit(True);
    Sleep(20);
  until Now >= Deadline;
  Result := False;
end;

{ Script files execute_code left in $PASCLAW_HOME/tmp. }
function ScriptFilesLeft: Integer;
var
  SR: TSearchRec;
begin
  Result := 0;
  if FindFirst(IncludeTrailingPathDelimiter(ExpandFileName(
       IncludeTrailingPathDelimiter(GetHome) + 'tmp')) + 'exec-*', faAnyFile, SR) = 0 then
  try
    repeat
      Inc(Result);
    until FindNext(SR) <> 0;
  finally
    FindClose(SR);
  end;
end;

function WaitNoScriptFiles(Ms: Integer): Boolean;
var
  Deadline: TDateTime;
begin
  Deadline := IncMilliSecond(Now, Ms);
  repeat
    if ScriptFilesLeft = 0 then Exit(True);
    Sleep(20);
  until Now >= Deadline;
  Result := False;
end;

{$IFDEF UNIX}
function PidAlive(const Pid: string): Boolean;
var
  Out_: string;
begin
  Result := (Pid <> '') and (RunOneShot('kill -0 ' + Pid + ' 2>/dev/null && echo YES || echo NO',
                                         '', Out_) >= 0) and (Pos('YES', Out_) > 0);
end;

function ReadText(const Path: string): string;
begin
  Result := '';
  if not FileExists(Path) then Exit;
  with TStringList.Create do
  try
    LoadFromFile(Path);
    Result := Trim(Text);
  finally
    Free;
  end;
end;
{$ENDIF}

procedure TestTexts;
var
  S, Long: string;
begin
  S := ExecuteCodeHandOffText('sh-abc123', 'step 1 done');
  AssertContains(S, 'execute_code is still running in the background as job sh-abc123',
                 'hand-off names the job');
  AssertContains(S, 'Its output so far:' + sLineBreak + 'step 1 done', 'hand-off carries the output so far');
  AssertContains(S, 'spawn_status("sh-abc123")', 'hand-off names the status verb');
  AssertContains(S, 'spawn_cancel("sh-abc123")', 'hand-off names the cancel verb');
  AssertContains(S, '[background shell results]', 'hand-off says how the result comes back');
  AssertContains(S, 'do not run it again', 'hand-off says not to rerun it');
  S := ExecuteCodeHandOffText('sh-1', '');
  AssertContains(S, '(nothing yet)', 'no output yet reads (nothing yet)');
  AssertTrue(Pos('execute_code (bash): echo hi', ExecuteCodeJobLabel('bash', '  echo hi  ')) = 1,
             'label: language and the trimmed script');
  Long := StringOfChar('x', ExecuteCodeLabelChars + 50);
  S := ExecuteCodeJobLabel('bash', Long);
  AssertTrue(Length(S) = Length('execute_code (bash): ') + ExecuteCodeLabelChars + 3,
             'label is cut at ExecuteCodeLabelChars: ' + IntToStr(Length(S)));
  WriteLn('  ok: hand-off text and job label');
end;

function MakeRegistry(out Coord: TBackgroundSpawnCoordinator): TToolRegistry;
var
  Ctx: TSubagentContext;
  Specs: TSubagentSpecArray;
begin
  Result := TToolRegistry.Create;
  RegisterShellTool(Result);
  RegisterExecuteCodeTool(Result);
  Ctx := Default(TSubagentContext);
  Ctx.ParentRegistry := Result;
  SetLength(Specs, 0);
  Coord := RegisterBackgroundSpawnTools(Result, Ctx, Specs);
  Coord.SetKey('ec-bg-session');
end;

procedure TestShortScriptAnswersAsBefore(Reg: TToolRegistry);
var
  R, Err: string;
  Info: TBgJobInfo;
begin
  R := Reg.RunTool('execute_code', CodeArgs('echo short-one' + #10 + 'echo short-two'), Err);
  AssertTrue(Err = '', 'short script ran: ' + Err);
  AssertTrue(Pos('exit=0' + #10, R) = 1, 'short script: exit=0 on line 1: ' + Copy(R, 1, 80));
  AssertContains(R, 'short-one', 'short script output');
  AssertContains(R, 'short-two', 'short script output, line 2');
  AssertTrue(not ExecJob(Info), 'nothing left on the Background list');
  AssertTrue(ScriptFilesLeft = 0, 'the script file is gone');
  R := Reg.RunTool('execute_code', CodeArgs('exit 3'), Err);
  AssertTrue(Pos('exit=3', R) = 1, 'a failing script keeps its exit code: ' + Copy(R, 1, 40));
  R := Reg.RunTool('execute_code', CodeArgs('echo "rpc=$PASCLAW_TOOL_RPC_INFO"'), Err);
  AssertContains(R, 'rpc=/', 'code mode''s env reaches a script run as a job');
  WriteLn('  ok: a short script answers as before, nothing listed, no file left');
end;

(* The job runner has its own capture loop (the one that can be sent to
   the background), so the three things the one-shot runner got are pinned
   here too: stdin reads end-of-file, output over 1 MiB is cut while the
   script runs on to its own exit code, and output that never ends is
   stopped with exit 124 -- each said in the result. *)
procedure TestJobRunLimits(Reg: TToolRegistry);
{$IFDEF UNIX}
var
  R, Err, Marker, Tail: string;
  T0: TDateTime;
begin
  SetShellToolTimeoutMs(8000);
  try
    T0 := Now;
    R := Reg.RunTool('execute_code', CodeArgs('cat' + #10 + 'echo after-cat'), Err);
    AssertTrue(Err = '', 'stdin: the script ran: ' + Err);
    AssertTrue(Pos('exit=0' + #10, R) = 1, 'stdin: cat ends: ' + Copy(R, 1, 80));
    AssertContains(R, 'after-cat', 'stdin: and the script carries on');
    AssertTrue(MilliSecondsBetween(Now, T0) < 5000, 'stdin: at once, not at the timeout');
  finally
    SetShellToolTimeoutMs(0);
  end;
  Marker := ExpandFileName(IncludeTrailingPathDelimiter(GetHome) + 'ec-bg-after.txt');
  DeleteFile(Marker);
  R := Reg.RunTool('execute_code', CodeArgs('seq 1 300000' + #10 + 'echo done > ' + Marker + #10 + 'exit 7'), Err);
  AssertTrue(Err = '', 'over the cap: the script ran: ' + Err);
  AssertTrue(Pos('exit=7' + #10, R) = 1, 'over the cap: the script''s own exit code: ' + Copy(R, 1, 40));
  AssertTrue(FileExists(Marker), 'over the cap: the line after the big print ran');
  DeleteFile(Marker);
  Tail := Copy(R, Length(R) - 400, 401);
  AssertContains(Tail, 'output truncated: only the first 1048576 of 1988895 bytes are shown',
                 'over the cap: the result says the output was cut');
  AssertContains(Tail, 'Write large output to a file', 'over the cap: and what to do');
  R := Reg.RunTool('execute_code', CodeArgs('yes flood' + #10 + 'echo done > ' + Marker), Err);
  AssertTrue(Pos('exit=124' + #10, R) = 1, 'endless output: exit 124, never 0: ' + Copy(R, 1, 40));
  AssertTrue(not FileExists(Marker), 'endless output: the script was stopped');
  AssertContains(Copy(R, Length(R) - 400, 401), 'stopped: the command printed more than 67108864 bytes',
                 'endless output: the result says it was stopped');
  AssertTrue(WaitNoScriptFiles(3000), 'the script files are gone');
  WriteLn('  ok: a job''s stdin is empty; output over the cap is cut and said, endless output is stopped');
end;
{$ELSE}
begin
  WriteLn('  skip: job run limits (POSIX only here)');
end;
{$ENDIF}

procedure TestSendToBackground(Reg: TToolRegistry; Coord: TBackgroundSpawnCoordinator);
var
  C: TCodeCaller;
  Info, Done: TBgJobInfo;
  Handles: TStringArray;
  Msg, Blk, H: string;
  T0: TDateTime;
begin
  C := StartCall(Reg, 'echo early-part-x1' + #10 + 'sleep 3' + #10 + 'echo late-part-x2');
  try
    AssertTrue(WaitExecJob(5000, Info), 'the running script is listed');
    H := Info.Handle;
    AssertTrue(Info.Foreground, 'listed as a job its turn waits on');
    AssertTrue(Info.Kind = 'shell', 'a shell-kind job: ' + Info.Kind);
    AssertTrue(Pos('execute_code (bash): echo early-part-x1', Info.Command) = 1,
               'its command is the script: ' + Info.Command);
    AssertTrue(Info.Killable, 'a local process Stop can kill');
    Sleep(700);   { the first line printed }
    T0 := Now;
    AssertTrue(DetachBackgroundJobs('ec-bg-session', '', Handles, Msg) = bdoDetached,
               'detach by session: ' + Msg);
    AssertTrue((Length(Handles) = 1) and (Handles[0] = H), 'the script''s job was sent');
    AssertTrue(WaitFinished(C, 2000), 'the call returned at once');
    AssertTrue(MilliSecondsBetween(Now, T0) < 2000, 'well before the script ended');
    AssertTrue(C.Err = '', 'no error: ' + C.Err);
    AssertContains(C.Res, 'still running in the background as job ' + H, 'the call says where it went');
    AssertContains(C.Res, 'early-part-x1', 'with the output so far');
    AssertNotContains(C.Res, 'late-part-x2', 'not the output still to come');
    AssertTrue(GetBackgroundJob(H, Info) and not Info.Foreground and (Info.State = 'running'),
               'an ordinary background job now, still running');
    AssertTrue(WaitJobDone(H, 8000, Done), 'the job finished');
    AssertTrue(Done.State = 'done', 'done: ' + Done.State);
    AssertTrue(Done.ExitCode = 0, 'exit 0');
    AssertContains(Done.ResultText, 'late-part-x2', 'the job has the rest of the output');
    AssertTrue(WaitNoScriptFiles(3000), 'its script file went when it finished');
    Blk := Coord.DrainFinishedBlock(16384, 'ec-bg-session');
    AssertContains(Blk, '[background shell results]', 'delivered as a shell result');
    AssertContains(Blk, 'late-part-x2', 'with the output');
    AssertContains(Blk, 'execute_code (bash)', 'named as execute_code');
  finally
    WaitFinished(C, 5000);
    C.Free;
  end;
  WriteLn('  ok: sent to the background, the call returns at once with the output so far; the job finishes and is drained');
end;

procedure TestStopKillsTheTree(Reg: TToolRegistry);
{$IFDEF UNIX}
var
  C: TCodeCaller;
  Info: TBgJobInfo;
  Msg, PidFile, Pid: string;
  Deadline: TDateTime;
begin
  PidFile := ExpandFileName(IncludeTrailingPathDelimiter(GetHome) + 'ec-bg-child.pid');
  DeleteFile(PidFile);
  C := StartCall(Reg, 'sleep 30 &' + #10 + 'echo $! > ' + PidFile + #10 + 'wait');
  try
    AssertTrue(WaitExecJob(5000, Info), 'the running script is listed');
    Deadline := IncMilliSecond(Now, 5000);
    repeat
      Pid := ReadText(PidFile);
      if Pid <> '' then Break;
      Sleep(20);
    until Now >= Deadline;
    AssertTrue(PidAlive(Pid), 'the script''s child runs: pid ' + Pid);
    AssertTrue(CancelBackgroundJob(Info.Handle, Msg) = bcoKilled, 'Stop kills it: ' + Msg);
    AssertTrue(WaitFinished(C, 5000), 'the call returned');
    AssertTrue(Pos('exit=130', C.Res) = 1, 'the call answers exit=130: ' + Copy(C.Res, 1, 80));
    Deadline := IncMilliSecond(Now, 3000);
    while PidAlive(Pid) and (Now < Deadline) do Sleep(50);
    AssertTrue(not PidAlive(Pid), 'the child it started is gone too (tree kill)');
    AssertTrue(WaitNoScriptFiles(3000), 'its script file is gone');
  finally
    WaitFinished(C, 5000);
    C.Free;
  end;
  WriteLn('  ok: Stop kills the script''s process tree; the call answers exit=130');
end;
{$ELSE}
begin
  WriteLn('  skip: tree kill (POSIX only here)');
end;
{$ENDIF}

var
  Reg: TToolRegistry;
  Coord: TBackgroundSpawnCoordinator;
begin
  WriteLn('execute_code_bg_tests');
  TestTexts;
  Reg := MakeRegistry(Coord);
  try
    TestShortScriptAnswersAsBefore(Reg);
    TestJobRunLimits(Reg);
    TestSendToBackground(Reg, Coord);
    TestStopKillsTheTree(Reg);
  finally
    { The coordinator is the unit's (freed at its finalization), and holds
      the registry: both stay for the process's life. }
  end;
  if Failures > 0 then
  begin
    WriteLn(Failures, ' failure(s)');
    Halt(1);
  end;
  WriteLn('OK');
end.
