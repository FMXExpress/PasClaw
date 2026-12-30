(*
  PasClaw.Tools.Shell - shell_exec tool. Runs a command via /bin/sh -c
  (or cmd.exe on Windows) and captures stdout+stderr.

  Safety: PasClaw.Tools.Sandbox.ShellAllowed enforces a token + substring
  denylist (sudo, rm, chmod, chown, kill family, mkfs, dd if=,
  command substitution, package installs, device writes, etc.) and,
  when sandbox.restrict_to_workspace is set, refuses commands that
  reference absolute paths outside the workspace. Both checks are
  configured from TConfig.Sandbox at command startup. This is the
  Phase-4-promised "workspace-restricted variant" the original
  comment kept pointing at.
*)
unit PasClaw.Tools.Shell;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}            { Match PasClaw.Platform: keep shell
                                output bytes UTF-8-tagged through the
                                Format(...) string-building in
                                Tool_Shell so they survive into JSON
                                serialization without ANSI-codepage
                                transcoding. }
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

uses
  SysUtils, Classes,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry;

type
  (* How a run hook answered: it left the command alone (shell_exec runs
     it the usual way), it ran it to the end (ExitCode and Output are the
     command's), or the command is still running somewhere else and Output
     is what to tell the model instead of a result. *)
  TShellRunOutcome = (sroDeclined, sroRan, sroHandedOff);
  TShellRunHook = function(const Cmd, WorkDir: string; out ExitCode: Integer;
                           out Output: string): TShellRunOutcome of object;

procedure RegisterShellTool(R: TToolRegistry);

(* Run this thread's next shell_exec commands through Hook instead of the
   shell backend (nil: as usual). Thread-scoped, so one chat's hook is
   never another's. PasClaw.Agent.SubagentBg sets it around a shell_exec
   call so the command runs as a job its turn waits on -- one the operator
   can send to the background. Everything else shell_exec does (the
   denylist, the cwd rules, the per-call timeout, the output filter, the
   cwd line) stays in Tool_Shell. *)
procedure SetShellRunHook(Hook: TShellRunHook);

{ The shell_exec handler itself, exposed for tests (the timeout and cwd
  contracts are pinned against it directly). Production goes through the
  registry. }
function Tool_Shell(const ArgsJSON: string; out ErrMsg: string): string;

(* A shell_exec command as Windows' cmd.exe will run it: Line is Cmd
   without trailing line breaks and blanks. cmd ends a command at a line
   break, so a command with one inside -- several commands one per line,
   or a multi-line `python -c "..."` -- would run its first line only,
   the program cut off after its opening quote. False then, with Refusal
   saying what to use instead. Pure, so it is tested on every host;
   Tool_Shell applies it on Windows with the local backend. *)
function WindowsShellCommand(const Cmd: string; out Line, Refusal: string): Boolean;

(* The hint after a failed command that ran a program from its command
   line (python -c, node -e, php -r ...) under cmd.exe: what cmd does to
   quotes, and where a longer program goes instead. '' for any other
   command or a run that succeeded. Pure, like the above. *)
function WindowsInlineCodeHint(const Cmd: string; ExitCode: Integer): string;

implementation

uses
  PasClaw.JSON,
  PasClaw.Logger,
  PasClaw.Platform,              { SetShellTimeoutOverrideMs -- the per-call bound }
  PasClaw.Tools.Sandbox,
  PasClaw.Tools.Shell.Filters,
  PasClaw.Tools.OutputCache,     { AttachReversibleStashFooter --
                                   when ApplyShellFilter shrinks the
                                   bytes, stash the original so the
                                   model can recall it via
                                   tool_output_get. Same retrieval
                                   substrate the byte-cap path uses. }
  PasClaw.Shell.Procs,           { the agent's processes: shell_processes }
  PasClaw.Shell.Backend;         { dispatch through the active
                                   IShellBackend instead of going
                                   straight to RunOneShot -- the
                                   docker backend exec's into a
                                   per-session container; the local
                                   backend is the legacy path. }

function ParseStringArg(const ArgsJSON, Field: string; out V: string): Boolean;
var
  Obj: TJsonObject;
begin
  Result := False;
  V := '';
  if Trim(ArgsJSON) = '' then Exit;
  try
    Obj := TJsonObject.Parse(ArgsJSON);
    if Obj = nil then Exit;
    try
      if not Obj.Has(Field) then Exit;
      V := Obj.GetStr(Field, '');
      Result := V <> '';
    finally
      Obj.Free;
    end;
  except
    Result := False;
  end;
end;

function LooksLikeWrongDirectory(const Out_: string): Boolean;
{ Signatures a command emits when it ran somewhere the caller did not
  mean. Deliberately narrow: these three are the ones observed in real
  transcripts, and a hint that fires on every red result is noise. }
var
  L: string;
begin
  L := LowerCase(Out_);
  Result := (Pos('no rule to make target', L) > 0) or
            (Pos('no such file or directory', L) > 0) or
            (Pos('not a git repository', L) > 0);
end;

function ParseIntArg(const ArgsJSON, Field: string; Default: Integer): Integer;
var
  Obj: TJsonObject;
begin
  Result := Default;
  if Trim(ArgsJSON) = '' then Exit;
  try
    Obj := TJsonObject.Parse(ArgsJSON);
    if Obj = nil then Exit;
    try
      if Obj.Has(Field) then Result := Obj.GetInt(Field, Default);
    finally
      Obj.Free;
    end;
  except
    Result := Default;
  end;
end;

function WindowsShellCommand(const Cmd: string; out Line, Refusal: string): Boolean;
var
  N: Integer;
begin
  N := Length(Cmd);
  while (N > 0) and CharInSet(Cmd[N], [#10, #13, ' ', #9]) do Dec(N);
  Line := Copy(Cmd, 1, N);
  Refusal := '';
  Result := (Pos(#10, Line) = 0) and (Pos(#13, Line) = 0);
  if not Result then
    Refusal := 'refused: on Windows shell_exec runs the command with cmd.exe, which ends ' +
      'a command at a line break: only the first line would run, and a program spread ' +
      'over lines (python -c "...") would reach the interpreter cut off after its opening ' +
      'quote. For a program of more than one line, call execute_code with "lang":"python" ' +
      '(or "node", or "powershell" with a here-string) -- the body is written to a file, ' +
      'with nothing to quote -- or write it with write_file and run that file here. For ' +
      'several commands, put them on one line joined with &&.';
end;

function WindowsInlineCodeHint(const Cmd: string; ExitCode: Integer): string;
const
  Interpreters: array[0..7] of string = (
    'python', 'python3', 'py', 'node', 'php', 'ruby', 'perl', 'pwsh');
  Flags: array[0..4] of string = ('-c', '-e', '-r', '--eval', '-command');
var
  Words: TStringList;
  W: string;
  i, j, k, P: Integer;
  SawInterp: Boolean;
begin
  Result := '';
  if ExitCode = 0 then Exit;
  Words := TStringList.Create;
  try
    Words.Delimiter := ' ';
    Words.StrictDelimiter := True;
    Words.DelimitedText := StringReplace(LowerCase(Cmd), #9, ' ', [rfReplaceAll]);
    SawInterp := False;
    for i := 0 to Words.Count - 1 do
    begin
      W := Words[i];
      if (W <> '') and (W[1] = '"') then Delete(W, 1, 1);
      if (W <> '') and (W[Length(W)] = '"') then SetLength(W, Length(W) - 1);
      { the program's own name: no directory, no .exe }
      P := Length(W);
      while (P > 0) and (W[P] <> '\') and (W[P] <> '/') do Dec(P);
      W := Copy(W, P + 1, MaxInt);
      if (Length(W) > 4) and (Copy(W, Length(W) - 3, 4) = '.exe') then SetLength(W, Length(W) - 4);
      if not SawInterp then
      begin
        for j := 0 to High(Interpreters) do
          if W = Interpreters[j] then SawInterp := True;
      end
      else
        for k := 0 to High(Flags) do
          if W = Flags[k] then
          begin
            Result := #10'hint: on Windows shell_exec runs cmd.exe, which hands double ' +
              'quotes on as typed, does not take single quotes as quotes, and reads ' +
              '%NAME%, and ^ & | < > outside double quotes, as its own. A program longer ' +
              'than a line is easier as execute_code with "lang":"python" (or "node", or ' +
              '"powershell" with a here-string): the body goes to a file, with nothing ' +
              'to quote.';
            Exit;
          end;
    end;
  finally
    Words.Free;
  end;
end;

threadvar
  GShellRunHook: TShellRunHook;

procedure SetShellRunHook(Hook: TShellRunHook);
begin
  GShellRunHook := Hook;
end;

function Tool_Shell(const ArgsJSON: string; out ErrMsg: string): string;
var
  Hook: TShellRunHook;
  Outcome: TShellRunOutcome;
  Cmd, Reason, WorkDir, ReqDir: string;
  ExitCode, TimeoutSec: Integer;
  Out_, RawOut: string;
  ExplicitCwd: Boolean;
  EffDir, Tail: string;
  AgentEnv: TStringList;
  {$IFDEF MSWINDOWS}Line: string;{$ENDIF}
begin
  ErrMsg := '';
  if not ParseStringArg(ArgsJSON, 'command', Cmd) then
  begin
    ErrMsg := 'missing required argument: command';
    Exit('');
  end;
  { a chmod's relative paths are read against the cwd it will run in }
  if ParseStringArg(ArgsJSON, 'cwd', ReqDir) and (Trim(ReqDir) <> '') then
    SetShellCheckDir(ResolveWorkspacePath(Trim(ReqDir)));
  try
    if not ShellAllowed(Cmd, Reason) then
    begin
      ErrMsg := Reason;
      Exit('');
    end;
  finally
    SetShellCheckDir('');
  end;
  {$IFDEF MSWINDOWS}
  { cmd.exe runs one line: see WindowsShellCommand }
  if ShellBackendIsLocal then
  begin
    if not WindowsShellCommand(Cmd, Line, Reason) then
    begin
      ErrMsg := Reason;
      Exit('');
    end;
    Cmd := Line;
  end;
  {$ENDIF}
  { Start the shell in the SAME directory relative file paths resolve to
    (CurrentWorkspace), so write_file("x") and shell_exec("cat x") agree --
    otherwise, with restriction off, the FS tools wrote into the workspace
    while the shell inherited the launch cwd, and the two looked in different
    places. CurrentWorkspace defaults to the launch dir when no workspace is
    configured, so CLI runs are byte-identical to before; the gateway/serve
    default ($PASCLAW_HOME/workspace) now applies to the shell too. When
    restriction is on this cwd ALSO pins the boundary, paired with the
    cd / chdir / pushd / popd denylist and the '..' check in ShellAllowed.
    Fall back to inheriting the parent cwd if the workspace dir does not
    exist yet (nothing to chdir into). }
  WorkDir := CurrentWorkspace;

  (* Optional `cwd`. Without it, a task whose files live outside the
     workspace -- "work in the repo at /home/user/thing" -- silently runs
     every build and test in the workspace instead. The file tools take
     absolute paths and land correctly, so the edits are real and only the
     shell is lost, which is the worst shape: `make` in a directory with no
     Makefile prints an error the model's own grep filters out and the
     result still reads exit=0.

     Two rules keep it honest:
       - a cwd that does not exist is an ERROR, never a silent fallback.
         Falling back to the workspace is precisely the behaviour that hid
         this for a whole task.
       - under RestrictionActive the target must sit inside the workspace,
         since this cwd is what pins the sandbox boundary alongside the
         cd/chdir denylist. *)
  if not ParseStringArg(ArgsJSON, 'cwd', ReqDir) then ReqDir := '';
  ReqDir := Trim(ReqDir);
  ExplicitCwd := ReqDir <> '';
  if ReqDir <> '' then
  begin
    ReqDir := ResolveWorkspacePath(ReqDir);
    if not DirectoryExists(ReqDir) then
    begin
      Result := Format('exit=1'#10'shell_exec: cwd does not exist: %s', [ReqDir]);
      Exit;
    end;
    if RestrictionActive and (not PathInsideDirectory(ReqDir, CurrentWorkspace)) then
    begin
      Result := Format('exit=1'#10'shell_exec: cwd outside the workspace ' +
                       'while restrict_to_workspace is on: %s', [ReqDir]);
      Exit;
    end;
    WorkDir := ReqDir;
  end;

  if (WorkDir <> '') and (not DirectoryExists(WorkDir)) then
    WorkDir := '';
  LogDebug('shell exec (cwd=%s): %s', [WorkDir, Cmd]);
  { Per-call wall-clock bound. 0 / absent = the process default
    (shell_timeout_sec). Thread-scoped so a parallel batch cannot leak one
    call's choice into another's; cleared in the finally either way. }
  TimeoutSec := ParseIntArg(ArgsJSON, 'timeout_sec', 0);
  if TimeoutSec > 0 then SetShellTimeoutOverrideMs(TimeoutSec * 1000);
  Outcome := sroDeclined;
  try
    Hook := GShellRunHook;
    if Assigned(Hook) then Outcome := Hook(Cmd, WorkDir, ExitCode, Out_);
    if Outcome = sroDeclined then
    begin
      { tagged as the agent's: see PasClaw.Shell.Procs }
      AgentEnv := WithAgentProcEnv(nil);
      try
        ExitCode := RunOneShotWithEnvViaBackend(GetCurrentSessionId, Cmd, WorkDir,
                                                AgentEnv, Out_);
      finally
        AgentEnv.Free;
      end;
    end;
  finally
    if TimeoutSec > 0 then SetShellTimeoutOverrideMs(-1);
  end;
  { Still running, somewhere this call no longer waits on: Out_ says so,
    and there is no exit code or output to dress up. }
  if Outcome = sroHandedOff then
  begin
    Result := Out_;
    Exit;
  end;
  { Per-command condenser, gated on the reversible-condensation switch.
    Codex PR #289 P1: when CondenseReversibleEnabled is False the
    stash footer in AttachReversibleStashFooter no-ops, but the
    filter itself was still rewriting ls/grep/git output and the
    model lost access to the original bytes with no tool_output_get
    handle to retrieve them. Skip the filter entirely so "off" means
    raw output, not condensed-without-recovery.

    Tee-on-failure: ApplyShellFilter returns raw output verbatim when
    ExitCode <> 0 so the model gets full error context to debug. On
    the success path, known commands (git status/diff/log, npm/pytest/
    cargo test, grep/findstr/sls, ls -R / find / dir /s, with
    PowerShell-alias normalisation) get condensed; everything else
    passes through and falls back to the OutputCache byte cap if it
    is still oversize. }
  if CondenseReversibleEnabled then
  begin
    RawOut := Out_;
    Out_   := ApplyShellFilter(Cmd, Out_, ExitCode);
    { When the filter actually shrunk the bytes, stash the original
      under a fresh OutputCache handle and append a footer naming it
      so the model can retrieve the untruncated output via
      tool_output_get. ApplyShellFilter is tee-on-failure, so RawOut
      and Out_ are byte-identical on failure and the footer doesn't
      attach -- no wasted slots for raw error output. }
    Out_ := AttachReversibleStashFooter(RawOut, Out_);
  end;
  (* Report the directory the command ACTUALLY ran in.

     A bare `exit=2 / No rule to make target 'x'` reads as "there is no
     such target" when it means "you are not in that repo", and nothing
     in the result contradicts the wrong reading. Three ante-hoc
     disclosures already exist (the cwd argument, its description, and the
     working-directory line in the system prompt) and none of them are
     present at the moment of failure, which is why this kept recurring.

     Always, not only on failure: the tool description already warns that a
     command can run in the wrong place and report success anyway, and a
     silent wrong-directory SUCCESS is the worse case because nothing
     prompts a second look.

     LINE 1 STAYS BYTE-IDENTICAL. PasClaw.Cmd.Learn matches 'exit=1' /
     'exit=2' at POSITION 1 when mining failures into SCARS, and
     PasClaw.Tools.ToolLoop takes everything before the first newline as
     the progress-ledger entry. The cwd goes on line 2 so both keep
     working untouched. *)
  EffDir := WorkDir;
  if EffDir = '' then EffDir := GetCurrentDir;   { backend inherited ours }
  { Report the path in the namespace the command actually ran in. With the
    docker backend on Windows the host path (C:\...\workspace) is translated
    to a container mount point before `docker exec -w` sees it, so echoing
    the untranslated host value would name a directory that does not exist
    where the command ran -- the opposite of the guarantee this line exists
    to provide. Identity on POSIX and for the local backend. }
  EffDir := HostToContainerPathViaBackend(EffDir);

  Tail := '';
  if (ExitCode <> 0) and (not ExplicitCwd) and LooksLikeWrongDirectory(Out_) then
    Tail := #10'hint: cwd was not specified, so this ran in the directory '
          + 'above. If these paths are relative to a different root, pass '
          + 'cwd, or use an absolute path.';
  {$IFDEF MSWINDOWS}
  if ShellBackendIsLocal then Tail := Tail + WindowsInlineCodeHint(Cmd, ExitCode);
  {$ENDIF}

  Result := Format('exit=%d'#10'cwd=%s'#10'%s%s', [ExitCode, EffDir, Out_, Tail]);
end;

function Tool_ShellProcesses(const ArgsJSON: string; out ErrMsg: string): string;
var
  Obj: TJsonObject;
  Action, Match: string;
  Pid, i, Stopped: Integer;
  L: TAgentProcessArray;
begin
  ErrMsg := '';
  Result := '';
  Action := 'list';
  Match := '';
  Pid := 0;
  if Trim(ArgsJSON) <> '' then
  try
    Obj := TJsonObject.Parse(ArgsJSON);
    if Obj <> nil then
    try
      Action := LowerCase(Trim(Obj.GetStr('action', 'list')));
      Match := Obj.GetStr('match', '');
      Pid := Obj.GetInt('pid', 0);
    finally
      Obj.Free;
    end;
  except
    ErrMsg := 'shell_processes: arguments are not a JSON object';
    Exit;
  end;
  if Action = '' then Action := 'list';
  if not ShellBackendIsLocal then
  begin
    Result := 'Commands run in the ' + GetActiveShellBackend.Name + ' shell backend, ' +
              'where this cannot see or stop them; spawn_cancel stops a shell_background job.';
    Exit;
  end;
  if Action = 'list' then
  begin
    L := ListAgentProcesses;
    if Length(L) = 0 then
      Result := 'No process this agent started is running.'
    else
      Result := Format('%d process(es) this agent started are running:', [Length(L)]) +
                sLineBreak + FormatAgentProcesses(L);
    Exit;
  end;
  if Action <> 'stop' then
  begin
    ErrMsg := 'shell_processes: action is "list" or "stop"';
    Exit;
  end;
  if Pid > 0 then
  begin
    if not StopAgentProcess(Pid) then
    begin
      ErrMsg := Format('shell_processes: process %d was not started by this agent''s ' +
                       'shell (shell_exec / shell_background) or is no longer running -- ' +
                       'not stopped. {"action":"list"} shows the ones that can be.', [Pid]);
      Exit;
    end;
    Result := Format('Stopped process %d.', [Pid]);
    Exit;
  end;
  if Match = '' then
  begin
    ErrMsg := 'shell_processes: stop needs "pid" or "match" (text in the command line)';
    Exit;
  end;
  L := ListAgentProcesses;
  Stopped := 0;
  Result := '';
  for i := 0 to High(L) do
    if Pos(Match, L[i].Command) > 0 then
      if StopAgentProcess(L[i].Pid) then
      begin
        Inc(Stopped);
        Result := Result + Format('stopped pid=%d %s', [L[i].Pid, Copy(L[i].Command, 1, 200)]) +
                  sLineBreak;
      end;
  if Stopped = 0 then
    Result := 'No process this agent started has "' + Match + '" in its command line; ' +
              'nothing stopped.'
  else
    Result := Format('Stopped %d process(es):', [Stopped]) + sLineBreak + Result;
end;

procedure RegisterShellTool(R: TToolRegistry);
var
  T: TTool;
  Backend: IShellBackend;
  BackendNote: string;
begin
  Backend := GetActiveShellBackend;
  if (Backend <> nil) and (Backend.Name <> 'local') then
    { Tell the model where commands actually run so it doesn't
      `apt install` something expecting host-persistence. Same
      trick send_message uses to enumerate configured channels. }
    BackendNote := ' Runs via the ' + Backend.Name + ' shell backend: ' +
                   Backend.Describe + '.'
  else
    BackendNote := '';
  T.Name        := 'shell_exec';
  T.Description := 'Run a shell command via /bin/sh -c (or cmd.exe on Windows). ' +
                   'Captures stdout+stderr and reports "exit=<code>" on the first ' +
                   'line. Large output is auto-truncated to a preview with a ' +
                   'tool_output_get handle -- do NOT pipe to head/tail just to ' +
                   'limit size. Note: with a pipe, exit= is the LAST stage''s code ' +
                   '(both /bin/sh and cmd.exe), so `fpc x | tail` reports tail''s 0 ' +
                   'even when fpc failed -- run a compiler/test WITHOUT a pipe to ' +
                   'see its real exit status.' + BackendNote;
  {$IFDEF MSWINDOWS}
  if (Backend = nil) or (Backend.Name = 'local') then
    T.Description := T.Description +
      ' Here cmd.exe runs the command as typed, on ONE line: quote with double ' +
      'quotes (cmd does not take single quotes as quotes), and run a program of ' +
      'more than one line with execute_code ("lang":"python" ...), not python -c.';
  {$ENDIF}
  T.Schema      := '{"type":"object","properties":' +
                   '{"command":{"type":"string","description":"Shell command to execute."},' +
                   '"cwd":{"type":"string","description":"Directory to run in. Defaults to the workspace -- set this when the files you are working on live somewhere else, or the command runs in the wrong place and reports success anyway."},' +
                   '"timeout_sec":{"type":"integer","description":"Wall-clock limit for this command in seconds. On expiry the process is killed and exit=124 is reported. Default: the configured shell_timeout_sec (600)."}},' +
                   '"required":["command"]}';
  T.Handler     := Tool_Shell;
  T.IsCore      := True;
  T.Category    := tcMutating;  { spawns subprocesses; default-mutating is correct }
  R.Register(T);

  T.Name        := 'shell_processes';
  T.Description := 'List or stop the processes this agent started: shell_exec and ' +
                   'shell_background commands and everything they launched, servers ' +
                   'run with & included. The shell refuses pkill / killall, and kill ' +
                   'of anything else; this is the way to stop a server you started. Processes outlive ' +
                   'the turn (a server can be tested again next turn) and are all ' +
                   'stopped when the gateway stops.';
  T.Schema      := '{"type":"object","properties":' +
                   '{"action":{"type":"string","enum":["list","stop"],"description":"list (default) or stop."},' +
                   '"pid":{"type":"integer","description":"stop: the process id, from list."},' +
                   '"match":{"type":"string","description":"stop: every one of them whose command line contains this text, like pkill -f."}}}';
  T.Handler     := Tool_ShellProcesses;
  T.IsCore      := True;
  T.Category    := tcMutating;
  R.Register(T);
end;

end.
