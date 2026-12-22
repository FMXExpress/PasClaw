program shell_timeout_tests;
(*
  shell_exec had no wall-clock bound: a command that never returned hung
  the turn for good. Pinned here (POSIX; the Windows arm is the same loop
  with the same flag):

    - the bound kills a sleeping command, reports exit 124 and appends
      "(timed out after N s)"
    - no bound: a quick command is unaffected
    - the per-thread override is what RunOneShot honours, and -1 clears it
    - Tool_Shell's `timeout_sec` argument produces exit=124 on line 1
    - TConfig: shell_timeout_sec defaults to 600 and round-trips, and
      ApplyConfigGlobals stores it as the TOOL default

  and the two things the first cut got wrong (Codex on #608):

    - the configured default reaches the tool shells and ONLY them. A
      bare RunOneShot -- how an app build and a benchmark agent are
      spawned -- is not bounded by a shell command's timeout.
    - the descendant walk works where there is no /proc (macOS, the
      BSDs), via `ps`
    - a timeout kills the whole process TREE. Terminating the /bin/sh
      wrapper alone left the compiler, test runner or `sleep` under it
      running while PasClaw had already reported exit=124.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, DateUtils,
  PasClaw.Platform,
  PasClaw.Shell.Backend,
  PasClaw.Config,
  PasClaw.Utils,          { SplitWindowsCommandLine, WindowsQuoteArg }
  PasClaw.Tools.Shell;

procedure Fail_(const Msg: string); begin WriteLn('FAIL: ' + Msg); Halt(1); end;
procedure AssertTrue(Cond: Boolean; const Msg: string); begin if not Cond then Fail_(Msg); end;
procedure AssertEqInt(Got, Want: Integer; const Msg: string);
begin if Got <> Want then Fail_(Format('%s (got %d, want %d)', [Msg, Got, Want])); end;
procedure AssertContains(const Hay, Needle, Msg: string);
begin if Pos(Needle, Hay) = 0 then Fail_(Msg + ' -- expected "' + Needle + '" in: ' + Copy(Hay, 1, 200)); end;

{$IFDEF UNIX}
{ Is a process with this pid alive? `kill -0` without the signal. }
function PidAlive(const Pid: string): Boolean;
var
  Out_: string;
begin
  Result := RunOneShot('kill -0 ' + Pid + ' 2>/dev/null && echo YES || echo NO', '', Out_) >= 0;
  Result := Result and (Pos('YES', Out_) > 0);
end;
{$ENDIF}

procedure TestCmdExeCommandLine;
var
  A: TStringList;
  L: string;
begin
  A := TStringList.Create;
  try
    A.Add('/C'); A.Add('python -c "print(''hello'')"');
    AssertTrue(CmdExeCommandLine('cmd.exe', A, L), 'cmd.exe /C is recognised');
    AssertTrue(L = 'cmd.exe /S /C "python -c "print(''hello'')""',
      'the command keeps its quotes unescaped inside one outer pair: ' + L);
    AssertTrue(Pos('\"', L) = 0, 'no MSVCRT-style escaped quote');
    AssertTrue(CmdExeCommandLine('CMD', A, L), 'cmd without .exe, any case');
    AssertTrue(not CmdExeCommandLine('/bin/sh', A, L), 'another program is left alone');
    A.Add('extra');
    AssertTrue(not CmdExeCommandLine('cmd.exe', A, L), 'more than one command argument is left alone');
    A.Clear; A.Add('/K'); A.Add('dir');
    AssertTrue(not CmdExeCommandLine('cmd.exe', A, L), 'only /C');
  finally
    A.Free;
  end;
end;

(* What cmd.exe makes of the command line shell_exec hands CreateProcess
   on Windows, modelled here so it is pinned on every host. cmd /C (with
   /S always; without it, whenever the line holds more than two quotes)
   drops the quote after /C and the last quote and runs the rest as
   typed. In what is left, outside double quotes, ^ escapes the next
   character and & and | end a command; %NAME% of an undefined name stays
   as typed. The program it starts then splits its own command line by
   the C runtime's rules, which SplitWindowsCommandLine is. *)
function CmdRuns(const Line: string): string;
var
  P: Integer;
begin
  P := Pos('/C "', Line);
  AssertTrue(P > 0, 'a cmd /C line: ' + Line);
  Result := Copy(Line, P + 4, MaxInt);
  P := Length(Result);
  while (P > 0) and (Result[P] <> '"') do Dec(P);
  AssertTrue(P > 0, 'with a closing quote: ' + Line);
  Delete(Result, P, 1);
end;

function CmdCommands(const S: string): TStringList;
var
  i: Integer;
  Cur: string;
  InQ: Boolean;
begin
  Result := TStringList.Create;
  Cur := '';
  InQ := False;
  i := 1;
  while i <= Length(S) do
  begin
    if S[i] = '"' then InQ := not InQ;
    if (not InQ) and (S[i] = '^') and (i < Length(S)) then
    begin
      Cur := Cur + S[i + 1];
      Inc(i, 2);
      Continue;
    end;
    if (not InQ) and ((S[i] = '&') or (S[i] = '|')) then
    begin
      Result.Add(Trim(Cur));
      Cur := '';
      if (i < Length(S)) and (S[i + 1] = S[i]) then Inc(i);
      Inc(i);
      Continue;
    end;
    Cur := Cur + S[i];
    Inc(i);
  end;
  Result.Add(Trim(Cur));
end;

(* The arguments the program gets for shell_exec's Command, through
   BuildWindowsShellCmdLine, cmd and the C runtime: [0] is the program. *)
function ProgramArgv(const Command: string; out Commands: Integer): TArray<string>;
var
  C: TStringList;
begin
  C := CmdCommands(CmdRuns(BuildWindowsShellCmdLine(Command)));
  try
    Commands := C.Count;
    Result := SplitWindowsCommandLine(C[0]);
  finally
    C.Free;
  end;
end;

procedure AssertArgv(const Command: string; const Want: array of string; const Msg: string);
var
  Got: TArray<string>;
  N, i: Integer;
begin
  Got := ProgramArgv(Command, N);
  AssertEqInt(N, 1, Msg + ': one command');
  AssertEqInt(Length(Got), Length(Want), Msg + ': argument count');
  for i := 0 to High(Want) do
    AssertTrue(Got[i] = Want[i], Msg + Format(': argument %d is [%s], want [%s]', [i, Got[i], Want[i]]));
end;

(* shell_exec on Windows (the Delphi build) sent `python -X utf8 -c
   "import os; ..."` to cmd as one C-runtime-quoted argument: cmd.exe /C
   "python -X utf8 -c \"import os; ...\"". cmd does not read \", so python
   got "import as its program and the rest split at spaces: SyntaxError:
   unterminated string literal, every time. The cases are the commands
   from that chat, then quotes in quotes, & | % ^ and a trailing
   backslash. *)
procedure TestWindowsShellCmdLine;
const
  Re = 'import re; html=open(''tmp_page.html'',encoding=''utf-8'').read(); ' +
       'print(''IMAGES:'', re.findall(r''<img[^>]+>'', html)[:15]); ' +
       'print(''NAV_SNIPPET:'', html[:3500])';
  Pil = 'import os; from PIL import Image; d=''demo''; ' +
        'print([(f, Image.open(os.path.join(d,f)).size, Image.open(os.path.join(d,f)).mode) ' +
        'for f in sorted(os.listdir(d))])';
var
  A: TStringList;
  Old, Line, Refusal: string;
  Got: TArray<string>;
  N: Integer;
begin
  AssertTrue(BuildWindowsShellCmdLine('dir') = 'cmd.exe /S /C "dir"', 'the shape: cmd.exe /S /C "<command>"');
  AssertArgv('python -X utf8 -c "' + Re + '"', ['python', '-X', 'utf8', '-c', Re],
    'the regex one-liner reaches python whole');
  AssertArgv('python -X utf8 -c "' + Pil + '"', ['python', '-X', 'utf8', '-c', Pil],
    'and the PIL one');
  AssertArgv('python -c "print(\"hi there\")"', ['python', '-c', 'print("hi there")'],
    'a quote escaped for the program inside double quotes');
  AssertArgv('python -c "print(''a & b'')"', ['python', '-c', 'print(''a & b'')'],
    '& inside double quotes is text');
  AssertArgv('python -c "print(1|2)"', ['python', '-c', 'print(1|2)'], '| inside double quotes is text');
  AssertArgv('python -c "print(''100%'')"', ['python', '-c', 'print(''100%'')'], 'a lone % stays');
  AssertArgv('python -c "print(''^'')"', ['python', '-c', 'print(''^'')'], '^ inside double quotes stays');
  AssertArgv('echo a^&b', ['echo', 'a&b'], '^ outside quotes escapes for cmd, as typed in a console');
  AssertArgv('dir C:\temp\', ['dir', 'C:\temp\'], 'a trailing backslash is not doubled');
  AssertArgv('"C:\Program Files\Python312\python.exe" -c "print(1)"',
    ['C:\Program Files\Python312\python.exe', '-c', 'print(1)'], 'a quoted program path with a space');
  Got := ProgramArgv('echo a & echo b', N);
  AssertEqInt(N, 2, '& outside quotes still separates commands');
  Got := ProgramArgv('dir | findstr x', N);
  AssertEqInt(N, 2, 'and | still pipes');

  { what the Delphi build sent before, through the same model: the chat's
    error, reproduced }
  Old := 'cmd.exe /C ' + WindowsQuoteArg('python -X utf8 -c "' + Re + '"');
  Got := SplitWindowsCommandLine(CmdRuns(Old));
  AssertTrue(Got[4] = '"import', 'the old line gave python "import: ' + Got[4]);

  { the Delphi spawn's whole line }
  A := TStringList.Create;
  try
    A.Add('/C'); A.Add('python -c "import os; print(1)"');
    AssertTrue(WindowsSpawnCmdLine('cmd.exe', A) = BuildWindowsShellCmdLine('python -c "import os; print(1)"'),
      'the Delphi spawn sends cmd the command as typed: ' + WindowsSpawnCmdLine('cmd.exe', A));
    A.Clear; A.Add('-c'); A.Add('a b');
    AssertTrue(WindowsSpawnCmdLine('python', A) = 'python -c "a b"', 'another program: C-runtime quoting');
    A.Clear; A.Add('C:\a b\');
    AssertTrue(WindowsSpawnCmdLine('x', A) = 'x "C:\a b\\"', 'with its backslash rule');
  finally
    A.Free;
  end;

  { cmd runs one line }
  AssertTrue(WindowsShellCommand('python -c "print(1)"', Line, Refusal), 'one line runs');
  AssertTrue(Line = 'python -c "print(1)"', 'as it is');
  AssertTrue(WindowsShellCommand('dir' + #13#10 + '  ', Line, Refusal), 'a trailing line break runs');
  AssertTrue(Line = 'dir', 'without it');
  AssertTrue(not WindowsShellCommand('python -X utf8 -c "' + #10 + 'import os, urllib.request' + #10 +
    'os.makedirs(''out'', exist_ok=True)' + #10 + '"', Line, Refusal), 'a multi-line python -c is refused');
  AssertContains(Refusal, 'execute_code with "lang":"python"', 'pointing at execute_code');
  AssertContains(Refusal, 'here-string', 'or a PowerShell here-string');
  AssertTrue(not WindowsShellCommand('cd src' + #10 + 'make', Line, Refusal), 'two commands on two lines');
  AssertContains(Refusal, '&&', 'join them with &&');

  { the hint after a failed inline program }
  AssertContains(WindowsInlineCodeHint('python -X utf8 -c "' + Re + '"', 1), 'execute_code with "lang":"python"',
    'a failed python -c is pointed at execute_code');
  AssertContains(WindowsInlineCodeHint('"C:\Python312\python.exe" -c "x"', 1), 'hint:', 'by path too');
  AssertContains(WindowsInlineCodeHint('node -e "x"', 2), 'hint:', 'node -e');
  AssertTrue(WindowsInlineCodeHint('python -c "print(1)"', 0) = '', 'not when it worked');
  AssertTrue(WindowsInlineCodeHint('python script.py', 1) = '', 'not for a script file');
  AssertTrue(WindowsInlineCodeHint('dir /s', 1) = '', 'not for another command');
  WriteLn('  ok: the Windows shell command line keeps the command as typed');
end;

var
  Out_, Err, J: string;
  Code: Integer;
  T0: TDateTime;
  A, B: TConfig;
  {$IFDEF UNIX}
  MarkerDir, PidFile, Kid, CapFile: string;
  Waited: Integer;
  {$ENDIF}
begin
  TestCmdExeCommandLine;
  TestWindowsShellCmdLine;
  {$IFDEF UNIX}
  { The bound, set the way a tool call sets it. }
  SetShellTimeoutOverrideMs(700);
  AssertEqInt(EffectiveShellTimeoutMs, 700, 'the override is what a run uses');
  T0 := Now;
  Code := RunOneShot('sleep 5; echo late', '', Out_);
  AssertEqInt(Code, 124, 'timed-out command reports 124');
  AssertTrue(MilliSecondsBetween(Now, T0) < 3000, 'killed well before the sleep would end');
  AssertContains(Out_, 'timed out after 1 s', 'output carries the note');
  AssertTrue(Pos('late', Out_) = 0, 'the command did not get to finish');

  { No bound. }
  SetShellTimeoutOverrideMs(-1);
  AssertEqInt(EffectiveShellTimeoutMs, 0, 'cleared means none');
  Code := RunOneShot('echo quick', '', Out_);
  AssertEqInt(Code, 0, 'quick command unaffected');
  AssertContains(Out_, 'quick', 'output intact');

  { The override drives RunOneShotWithEnv too. }
  SetShellTimeoutOverrideMs(500);
  Code := RunOneShotWithEnv('sleep 5', '', nil, Out_);
  AssertEqInt(Code, 124, 'override bound kills');
  SetShellTimeoutOverrideMs(-1);

  (* ---- the default is the TOOL shells', not every RunOneShot's ----

     It used to be a process-wide value RunOneShot read directly, so an
     app build (PasClaw.Apps.Runner) and a whole benchmark agent
     (PasClaw.Cmd.Profile) -- both plain RunOneShot callers -- were
     silently killed at the shell default and reported as that job
     failing. (Codex P2 on #608.) *)
  SetShellToolTimeoutMs(700);
  AssertEqInt(EffectiveShellTimeoutMs, 0,
              'the configured default does NOT bound a bare RunOneShot');
  T0 := Now;
  Code := RunOneShot('sleep 2; echo build-finished', '', Out_);
  AssertEqInt(Code, 0, 'a non-tool caller runs past the shell default');
  AssertContains(Out_, 'build-finished', 'and gets its output');
  AssertTrue(MilliSecondsBetween(Now, T0) >= 1500, 'it really did run the 2 s');

  { ...while the tool path DOES get it. }
  T0 := Now;
  Code := RunOneShotViaBackend('', 'sleep 5; echo late', '', Out_);
  AssertEqInt(Code, 124, 'a tool shell is bounded by the configured default');
  AssertTrue(MilliSecondsBetween(Now, T0) < 3000, 'and killed promptly');
  AssertEqInt(ShellTimeoutOverrideMs, 0,
              'the wrapper restored the override it borrowed');

  { An explicit per-call bound still wins over the configured default. }
  SetShellToolTimeoutMs(60000);
  SetShellTimeoutOverrideMs(500);
  T0 := Now;
  Code := RunOneShotViaBackend('', 'sleep 5', '', Out_);
  AssertEqInt(Code, 124, 'the explicit override wins over a larger default');
  AssertTrue(MilliSecondsBetween(Now, T0) < 3000, 'at the override, not the default');
  AssertEqInt(ShellTimeoutOverrideMs, 500, 'and is left as the caller set it');
  SetShellTimeoutOverrideMs(-1);
  SetShellToolTimeoutMs(0);
  WriteLn('  ok: the default bounds tool shells only; an explicit bound wins');

  (* ---- a timeout kills the TREE ----

     The command is run as `/bin/sh -c ...`, so terminating the child
     signals the shell. Anything it started -- here a grandchild sleep
     that records its own pid -- used to survive, still running, with
     PasClaw already reporting exit=124. (Codex P1 on #608.) *)
  MarkerDir := GetEnvironmentVariable('PASCLAW_HOME');
  if MarkerDir = '' then MarkerDir := GetTempDir;
  PidFile := IncludeTrailingPathDelimiter(MarkerDir) + 'treekill.pid';
  if FileExists(PidFile) then DeleteFile(PidFile);

  SetShellTimeoutOverrideMs(700);
  T0 := Now;
  { The grandchild outlives the shell unless the tree is killed: it
    writes its pid, then sleeps far past our bound. }
  Code := RunOneShot('sh -c ''echo $$ > "' + PidFile + '"; sleep 30'' & wait',
                     '', Out_);
  AssertEqInt(Code, 124, 'the wrapper timed out');
  AssertTrue(MilliSecondsBetween(Now, T0) < 4000, 'promptly');
  SetShellTimeoutOverrideMs(-1);

  AssertTrue(FileExists(PidFile), 'the grandchild got far enough to record its pid');
  with TStringList.Create do
  try
    LoadFromFile(PidFile);
    Kid := Trim(Text);
  finally
    Free;
  end;
  AssertTrue(Kid <> '', 'and the pid is readable: "' + Kid + '"');

  { Give the SIGTERM/SIGKILL pass a moment to land, then insist. }
  Waited := 0;
  while PidAlive(Kid) and (Waited < 3000) do
  begin
    Sleep(100);
    Inc(Waited, 100);
  end;
  AssertTrue(not PidAlive(Kid),
    'the grandchild (pid ' + Kid + ') was killed with its shell -- ' +
    'terminating only the /bin/sh wrapper leaves it running while ' +
    'PasClaw already reported exit=124');
  WriteLn(Format('  ok: timeout killed the whole tree (grandchild gone after %d ms)', [Waited]));

  (* ---- the OUTPUT CAP kills the tree too ----

     Same leak, other exit. #608 fixed the timeout and left the 1 MiB
     output cap signalling the shell alone, so a command killed for
     flooding its output left the flooders running. `yes` floods; the
     grandchild records its pid and then outlives any sane test.

     NB for whoever regresses this: it does not fail here, it HANGS.
     The orphaned flooder keeps writing into the pipe nobody is reading
     any more, and RunOneShot never gets to return -- which is the
     second reason the cap has to take the tree down. *)
  if FileExists(PidFile) then DeleteFile(PidFile);
  Code := RunOneShot('sh -c ''echo $$ > "' + PidFile + '"; sleep 45'' & yes cap',
                     '', Out_);
  AssertTrue(Length(Out_) >= 1024 * 1024,
             'the command really did flood past the cap (got ' +
             IntToStr(Length(Out_)) + ' bytes)');
  AssertTrue(FileExists(PidFile), 'the grandchild recorded its pid');
  with TStringList.Create do
  try
    LoadFromFile(PidFile);
    Kid := Trim(Text);
  finally
    Free;
  end;
  Waited := 0;
  while PidAlive(Kid) and (Waited < 3000) do
  begin
    Sleep(100);
    Inc(Waited, 100);
  end;
  AssertTrue(not PidAlive(Kid),
    'the grandchild (pid ' + Kid + ') was killed with the flooding shell');
  WriteLn('  ok: the output cap kills the tree, not just the shell');

  (* ---- a flood that never ends: stopped, and SAID so ----
     The same run: it was killed, so it must not read as a clean exit. *)
  AssertEqInt(Code, OneShotStoppedExitCode, 'a command killed for flooding reports 124, not 0');
  AssertContains(Copy(Out_, Length(Out_) - 400, 401),
    'stopped: the command printed more than ' + IntToStr(OneShotHardStopBytes) + ' bytes',
    'and its output ends with the note that it was stopped');
  AssertContains(Copy(Out_, Length(Out_) - 400, 401), 'to a file',
    'which says where large output belongs');
  AssertTrue(Length(Out_) < OneShotMaxBytes + 1024,
    'only the first 1 MiB is kept (got ' + IntToStr(Length(Out_)) + ')');
  WriteLn('  ok: a runaway flood is stopped at the hard limit with exit 124 and a note');

  (* ---- over the cap, but it ends: the command FINISHES ----
     It was killed at 1 MiB and reported exit 0: the lines after the big
     print never ran, the script's own exit code was lost, and nothing
     said so. Now the rest is read and dropped, the script runs to its
     end, and the note says the output is cut. *)
  CapFile := IncludeTrailingPathDelimiter(GetTempDir) +
             'pasclaw-cap-' + IntToStr(CurrentPid) + '.txt';
  if FileExists(CapFile) then DeleteFile(CapFile);
  Code := RunOneShot('seq 1 300000; echo done > "' + CapFile + '"; exit 7', '', Out_);
  AssertEqInt(Code, 7, 'RunOneShot: the script''s own exit code, after 2 MB of output');
  AssertTrue(FileExists(CapFile), 'RunOneShot: the step after the big print ran');
  DeleteFile(CapFile);
  AssertContains(Copy(Out_, Length(Out_) - 400, 401),
    'output truncated: only the first ' + IntToStr(OneShotMaxBytes) + ' of 1988895 bytes',
    'RunOneShot: the note gives both sizes');
  AssertContains(Copy(Out_, Length(Out_) - 400, 401), 'to a file',
    'RunOneShot: and says to write large output to a file');
  AssertTrue(Pos('stopped:', Out_) = 0, 'RunOneShot: not the stopped note');
  AssertTrue(Copy(Out_, 1, 4) = '1'#10'2'#10, 'RunOneShot: the head of the output is kept');
  AssertTrue(Length(Out_) < OneShotMaxBytes + 1024,
    'RunOneShot: 1 MiB plus the note (got ' + IntToStr(Length(Out_)) + ')');

  Code := RunOneShotWithEnv('seq 1 300000; echo done > "' + CapFile + '"; exit 7', '', nil, Out_);
  AssertEqInt(Code, 7, 'RunOneShotWithEnv: the script''s own exit code');
  AssertTrue(FileExists(CapFile), 'RunOneShotWithEnv: the step after the big print ran');
  DeleteFile(CapFile);
  AssertContains(Copy(Out_, Length(Out_) - 400, 401), 'output truncated: only the first',
    'RunOneShotWithEnv: the note');

  { Exactly at the cap: nothing is cut, so nothing is said. }
  Code := RunOneShot('head -c ' + IntToStr(OneShotMaxBytes) + ' /dev/zero | tr ''\0'' x', '', Out_);
  AssertEqInt(Code, 0, 'a command that prints exactly the cap');
  AssertEqInt(Length(Out_), OneShotMaxBytes, 'keeps all of it, with no note');
  WriteLn('  ok: output over the cap is cut and noted; the command finishes with its own exit code');

  (* ---- stdin is closed ----
     The child's stdin was a pipe nobody wrote to or closed, so `cat`, a
     shell `read` or sys.stdin.read() waited until the wall clock. *)
  SetShellTimeoutOverrideMs(5000);
  T0 := Now;
  Code := RunOneShot('cat; echo after-cat', '', Out_);
  AssertEqInt(Code, 0, 'RunOneShot: a command that reads stdin ends');
  AssertContains(Out_, 'after-cat', 'RunOneShot: and the script carries on');
  AssertTrue(MilliSecondsBetween(Now, T0) < 3000, 'RunOneShot: at once, not at the timeout');
  T0 := Now;
  Code := RunOneShotWithEnv('read x; echo "got[$x]"', '', nil, Out_);
  AssertContains(Out_, 'got[]', 'RunOneShotWithEnv: read sees end-of-file');
  AssertTrue(MilliSecondsBetween(Now, T0) < 3000, 'RunOneShotWithEnv: at once');
  SetShellTimeoutOverrideMs(-1);
  WriteLn('  ok: a command that reads stdin gets end-of-file at once');

  (* ---- the tree walk without /proc ----

     The descendant walk read /proc and nothing else, so on macOS and the
     BSDs -- which have no /proc -- the snapshot came back empty, only the
     shell pid was signalled, and the grandchild above would have
     survived every one of the three exits while PasClaw reported the
     command stopped. `ps -axo pid=,ppid=` is the portable second source.
     (Codex P1 on #619.)

     Exercised here by pointing the procfs root at a path that does not
     exist, which is the only way to take that branch on a box that has
     /proc. If `ps` is missing too there is nothing to assert, so the
     case says so rather than failing. *)
  SetProcFSRootForTests('/nonexistent-procfs-for-tests');
  try
    Code := RunOneShot('/bin/ps -axo pid=,ppid= > /dev/null 2>&1', '', Out_);
    if Code <> 0 then
      WriteLn('  skip: no /bin/ps here, so the no-procfs path cannot be checked')
    else
    begin
      if FileExists(PidFile) then DeleteFile(PidFile);
      SetShellTimeoutOverrideMs(700);
      T0 := Now;
      Code := RunOneShot('sh -c ''echo $$ > "' + PidFile + '"; sleep 45'' & wait',
                         '', Out_);
      AssertEqInt(Code, 124, 'the wrapper timed out (no-procfs path)');
      AssertTrue(MilliSecondsBetween(Now, T0) < 8000, 'promptly');
      SetShellTimeoutOverrideMs(-1);
      AssertTrue(FileExists(PidFile), 'the grandchild recorded its pid');
      with TStringList.Create do
      try
        LoadFromFile(PidFile);
        Kid := Trim(Text);
      finally
        Free;
      end;
      Waited := 0;
      while PidAlive(Kid) and (Waited < 4000) do
      begin
        Sleep(100);
        Inc(Waited, 100);
      end;
      AssertTrue(not PidAlive(Kid),
        'the grandchild (pid ' + Kid + ') survived with no /proc to walk -- ' +
        'which is every kill on macOS and the BSDs');
      WriteLn('  ok: the tree walk finds descendants without /proc (ps)');
    end;
  finally
    SetProcFSRootForTests('');
  end;

  { The tool's argument. }
  Out_ := Tool_Shell('{"command":"sleep 5; echo late","timeout_sec":1}', Err);
  AssertTrue(Err = '', 'tool returns a result, not an error: ' + Err);
  AssertTrue(Pos('exit=124', Out_) = 1, 'line 1 is exit=124: ' + Copy(Out_, 1, 40));
  AssertContains(Out_, 'timed out', 'tool result carries the note');
  AssertEqInt(EffectiveShellTimeoutMs, 0, 'the per-call override did not leak');
  WriteLn('  ok: bound, no bound, override, tool argument');
  {$ELSE}
  WriteLn('  skip: process-timing assertions are POSIX-only here');
  {$ENDIF}

  { Config. }
  A := TConfig.Create;
  B := TConfig.Create;
  try
    AssertEqInt(A.ShellTimeoutSec, 600, 'default 600 s');
    J := A.ToJSON;
    AssertTrue(Pos('shell_timeout_sec', J) = 0, 'default not emitted');
    A.ShellTimeoutSec := 0;
    B.FromJSON(A.ToJSON);
    AssertEqInt(B.ShellTimeoutSec, 0, 'explicit 0 round-trips');
    A.ShellTimeoutSec := 42;
    B.FromJSON(A.ToJSON);
    AssertEqInt(B.ShellTimeoutSec, 42, '42 round-trips');
    ApplyConfigGlobals(B);
    AssertEqInt(ShellToolTimeoutMs, 42000,
                'ApplyConfigGlobals stores it as the TOOL default');
    AssertEqInt(EffectiveShellTimeoutMs, 0,
                'and not as a bound on every RunOneShot');
    SetShellToolTimeoutMs(0);
  finally
    A.Free;
    B.Free;
  end;
  WriteLn('  ok: config default, round-trip, globals');
  WriteLn('PASS');
end.
