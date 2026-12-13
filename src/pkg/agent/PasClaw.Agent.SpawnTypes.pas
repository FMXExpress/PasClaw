(*
  PasClaw.Agent.SpawnTypes -- the kinds of subagent `spawn` and
  `spawn_background` start, chosen by their `type` argument.

    default       a configured subagent (the `agent` argument), as always.

    sweetconsole  a build loop with short instructions, in the way of
                  SweetConsole (FMXExpress/SweetConsole): one project
                  folder; write the code, build it, fix the first error
                  and build again until the build is clean; keep
                  CLAUDE.md as the project's memory; answer in a few
                  lines ending `BUILD: <command>`. It runs here, on the
                  parent's provider, with file tools and shell_exec only.
                  PasClaw then re-runs that command itself and hands a
                  failure back (TBuildLoopCheck, at most a few rounds), so
                  "done" means a build PasClaw saw pass, not one the model
                  says passed.

    claude        Claude Code -- `claude -p` -- in a Docker container with
                  the workspace mounted. Another agent entirely, on its
                  own account (ANTHROPIC_API_KEY or CLAUDE_CODE_OAUTH_TOKEN
                  from PasClaw's environment, passed by name, or a login
                  kept in <home>/claude-code), with every permission inside
                  the container and nothing outside it. PasClaw reads the
                  JSON result; its session id comes back so a later spawn
                  can continue it (`resume`).
*)
unit PasClaw.Agent.SpawnTypes;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Config,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.ToolLoop;   { TToolLoopRunFn -- the build check runs through the loop }

type
  TSpawnType = (stDefault, stBuild, stClaude);

  TSpawnNames = array of string;

const
  SpawnTypeNames: array[TSpawnType] of string = ('default', 'sweetconsole', 'claude');
  { Under $PASCLAW_HOME: the claude container's HOME -- its login and the
    sessions `resume` continues. }
  ClaudeHomeDirName = 'claude-code';
  { What the failure feedback and the result quote of a build's output. }
  BuildOutputTailChars = 4000;

(* '' and 'default' are stDefault; the names above, any case. *)
function ParseSpawnType(const S: string; out T: TSpawnType): Boolean;

(* type "claude" is offered: spawn_types.claude.enabled (on when Cfg is nil)
   and `docker` on PATH. *)
function ClaudeSpawnAvailable(Cfg: TConfig): Boolean;

(* The schema properties the spawn tools add, as JSON object text:
   `type` (an enum of the types offered), `dir` and `resume` (the latter
   only when claude is offered). *)
function SpawnTypeParamJSON(Cfg: TConfig): string;
function SpawnDirParamJSON: string;
function SpawnResumeParamJSON: string;
(* One sentence per offered type, for the tools' descriptions. *)
function SpawnTypesBlurb(Cfg: TConfig): string;

(* The folder a typed spawn works in: Dir (relative to Base, or absolute)
   or Base itself when Dir is ''. It must be Base or inside it -- the
   build loop's files and the claude container's mount stop there.
   CreateIt makes a missing one. *)
function ResolveSpawnDir(const Base, Dir: string; CreateIt: Boolean;
  out AbsDir, Err: string): Boolean;

{ ---- sweetconsole: the build loop ---- }

(* The build loop's system prompt for ProjectDir: the host (or the shell
   backend), the workflow, CLAUDE.md, the BUILD line, the rules. *)
function BuildLoopSystemPrompt(const ProjectDir: string): string;
(* The build loop's tools that Reg has: file tools, shell_exec,
   delphi_build. *)
function BuildLoopToolNames(Reg: TToolRegistry): TSpawnNames;
(* The spec a build-loop spawn runs: name "sweetconsole", the prompt
   above, those tools, MaxIter from the config (80 when Cfg is nil). *)
function BuildLoopSpec(Cfg: TConfig; Reg: TToolRegistry;
  const ProjectDir: string): TSubagentSpec;
function BuildLoopVerifyRounds(Cfg: TConfig): Integer;
(* The command on the answer's last `BUILD:` line, backticks and quotes
   taken off; '' when there is none. *)
function ExtractBuildCommand(const Answer: string): string;

type
  (* Checks a build loop's final answer (TToolLoopConfig.CheckAnswer):
     re-runs its BUILD command in the project folder as a shell_exec call
     the loop makes (RunTool), so through every gate the model's own
     shell_exec meets -- the permission rules and their ask, plan mode, the
     denylist -- and the active shell backend. A failed build, or no BUILD
     line, goes back to the model as one more turn, at most MaxRounds
     times; after that the answer stands and Report says what PasClaw saw.
     A command PasClaw may not run is reported, not handed back: the model
     is not invited to word its way past a rule. MaxRounds 0 never re-runs
     anything. *)
  TBuildLoopCheck = class
  private
    FDir, FSessionId: string;
    FMaxRounds, FRounds: Integer;
    FReport: string;
    FVerified: Boolean;
  public
    constructor Create(const ADir, ASessionId: string; AMaxRounds: Integer);
    function Check(const Answer: string; const RunTool: TToolLoopRunFn;
      out Feedback: string): Boolean;
    { One line for the result: what PasClaw re-ran and how it went; ''
      when it checked nothing. }
    property Report: string read FReport;
    property Verified: Boolean read FVerified;
    property Rounds: Integer read FRounds;
    property Dir: string read FDir;
    property SessionId: string read FSessionId;
    property MaxRounds: Integer read FMaxRounds;
  end;

(* The spawn result: the answer, then the check's report. *)
function BuildLoopResult(const Answer: string; Check: TBuildLoopCheck): string;

{ ---- claude: Claude Code in Docker ---- }

type
  TClaudeRun = record
    Base:          string;   { mounted: the workspace, or the worktree }
    Dir:           string;   { the container's working folder (host path) }
    Prompt:        string;
    Model:         string;   { '' = the config's, else Claude Code's own }
    Resume:        string;   { a session id to continue, or '' }
    ContainerName: string;
    HomeDir:       string;   { the container's HOME, on the host }
    Cfg:           TClaudeSpawnConfig;
  end;

(* <home>/claude-code, created if missing. *)
function ClaudeHomeDir: string;
(* A container name for one run: pasclaw-claude-<suffix>, a random
   suffix when Suffix is ''. *)
function ClaudeContainerName(const Suffix: string): string;
(* One `claude -p` run, waited for here: docker, the result read, and the
   container removed if the run was cut off. The inline path, for a spawn
   tool with no background coordinator on its registry. *)
function RunClaudeBlocking(const R: TClaudeRun; TimeoutMs: Integer;
  out Failed: Boolean; out SessionId: string): string;
(* `docker rm -f Name`, for a run that was killed: the docker client going
   does not take the container with it. *)
procedure RemoveClaudeContainer(const Name: string);
(* `docker` argv (without `docker`) for one `claude -p` run. *)
procedure BuildClaudeArgv(const R: TClaudeRun; Args: TStrings);
(* The git directory a run in Dir needs that the Base mount does not hold,
   or '': Dir in a linked worktree (its `.git` is a file naming a directory
   under the main repository's .git, which `commondir` leads back to), or
   Base below the repository's root. Mounted at its own path, so the
   worktree's references resolve in the container. POSIX only: a Windows
   path cannot be mounted at itself. *)
function ClaudeGitMount(const Base, Dir: string): string;
(* What a run printed, made a result: Claude Code's answer and a footer
   (turns, cost, the session id to resume). Failed when the run did not
   answer -- its error, with a hint for a missing image or login. *)
function ClaudeResultText(const Output: string; ExitCode: Integer;
  const Image: string; out Failed: Boolean; out SessionId: string): string;
function ClaudeTimeoutMs(Cfg: TConfig): Integer;
function ClaudeSpawnConfig(Cfg: TConfig): TClaudeSpawnConfig;

implementation

uses
  PasClaw.JSON,
  PasClaw.Logger,
  PasClaw.Utils,            { ExeOnPath, Utf8SafeTruncate }
  PasClaw.Platform,         { RunArgvCapture }
  PasClaw.Crypto.Random,    { GetRandomBytes -- container names }
  PasClaw.Tools.Sandbox,    { PathInsideDirectory }
  PasClaw.Tools.Worktree,   { FindRepoRootOnDisk -- the git dir a claude run needs }
  PasClaw.Shell.Backend     { the backend's name, for the build loop's prompt }
  {$IF DEFINED(FPC) AND DEFINED(UNIX) AND NOT DEFINED(FREEPASCALOS)}
  , BaseUnix                { FpGetuid / FpGetgid: the container runs as us }
  {$IFEND}
  ;

function ParseSpawnType(const S: string; out T: TSpawnType): Boolean;
var
  K: TSpawnType;
  N: string;
begin
  N := LowerCase(Trim(S));
  T := stDefault;
  if N = '' then Exit(True);
  for K := Low(TSpawnType) to High(TSpawnType) do
    if N = SpawnTypeNames[K] then
    begin
      T := K;
      Exit(True);
    end;
  Result := False;
end;

function ClaudeSpawnConfig(Cfg: TConfig): TClaudeSpawnConfig;
begin
  if Cfg <> nil then Exit(Cfg.SpawnClaude);
  Result.Enabled     := True;
  Result.Image       := 'pasclaw/claude-code';
  Result.Model       := '';
  Result.MaxTurns    := 0;
  Result.TimeoutMins := 30;
  Result.Network     := '';
  SetLength(Result.Env, 0);
end;

function ClaudeSpawnAvailable(Cfg: TConfig): Boolean;
begin
  if (Cfg <> nil) and (not Cfg.SpawnClaude.Enabled) then Exit(False);
  Result := ExeOnPath('docker', GetEnvironmentVariable('PATH'));
end;

function JStr(const S: string): string;
var
  O: TJsonObject;
  J: string;
begin
  O := TJsonObject.Create;
  try
    O.PutStr('v', S);
    J := O.ToJSON;   (* {"v":"..."} *)
  finally
    O.Free;
  end;
  Result := Copy(J, Pos(':', J) + 1, MaxInt);
  Result := Copy(Result, 1, Length(Result) - 1);
end;

function SpawnTypeParamJSON(Cfg: TConfig): string;
var
  Enum, Desc: string;
begin
  Enum := '"default","sweetconsole"';
  Desc := 'What kind of subagent. "default" (or omitted): the one named by ' +
          '`agent`. "sweetconsole": a build loop for one project folder ' +
          '(`dir`) -- it writes the code, builds it and fixes every error ' +
          'until the build is clean, keeps CLAUDE.md as the project''s ' +
          'notes, and PasClaw re-runs its build to check; `agent` is not used.';
  if ClaudeSpawnAvailable(Cfg) then
  begin
    Enum := Enum + ',"claude"';
    Desc := Desc + ' "claude": Claude Code (claude -p) in a Docker container ' +
            'with the workspace mounted, working in `dir` with every permission ' +
            'inside the container; its answer ends with a session id you can ' +
            'pass back as `resume`. `model` is a Claude model or alias (sonnet, ' +
            'opus); `agent` is not used.';
  end;
  Result := '{"type":"string","enum":[' + Enum + '],"description":' + JStr(Desc) + '}';
end;

function SpawnDirParamJSON: string;
begin
  Result := '{"type":"string","description":' + JStr(
    'For type "sweetconsole" or "claude": the project folder, relative to the ' +
    'workspace (or the worktree); created if missing. Default: the workspace ' +
    'itself. Give a new project its own folder.') + '}';
end;

function SpawnResumeParamJSON: string;
begin
  Result := '{"type":"string","description":' + JStr(
    'For type "claude": a session id from an earlier claude result, to ' +
    'continue that conversation.') + '}';
end;

function SpawnTypesBlurb(Cfg: TConfig): string;
begin
  Result := 'type "sweetconsole" runs a build loop on one project folder (dir) ' +
            'that does not stop until the build is clean';
  if ClaudeSpawnAvailable(Cfg) then
    Result := Result + '; type "claude" runs Claude Code (claude -p) in Docker';
  Result := Result + '.';
end;

function TrimSlash(const S: string): string;
begin
  Result := ExcludeTrailingPathDelimiter(S);
end;

function ResolveSpawnDir(const Base, Dir: string; CreateIt: Boolean;
  out AbsDir, Err: string): Boolean;
var
  B, D: string;
begin
  Result := False;
  Err := '';
  B := Base;
  if B = '' then B := GetCurrentDir;
  B := TrimSlash(ExpandFileName(B));
  D := Trim(Dir);
  if D = '' then
    AbsDir := B
  else
  begin
    D := StringReplace(D, '/', PathDelim, [rfReplaceAll]);
    if ExtractFileDrive(D) <> '' then AbsDir := D
    else if (D <> '') and (D[1] = PathDelim) then AbsDir := D
    else AbsDir := IncludeTrailingPathDelimiter(B) + D;
    AbsDir := TrimSlash(ExpandFileName(AbsDir));
  end;
  if (not SameFileName(AbsDir, B)) and (not PathInsideDirectory(AbsDir, B)) then
  begin
    Err := 'dir must be inside ' + B + ': ' + AbsDir;
    Exit;
  end;
  if not DirectoryExists(AbsDir) then
  begin
    if not CreateIt then
    begin
      Err := 'dir does not exist: ' + AbsDir;
      Exit;
    end;
    if not ForceDirectories(AbsDir) then
    begin
      Err := 'could not create dir: ' + AbsDir;
      Exit;
    end;
  end;
  Result := True;
end;

{ ---- sweetconsole ---- }

function HostOS: string;
begin
  {$IF DEFINED(MSWINDOWS)}   Result := 'Windows';
  {$ELSEIF DEFINED(DARWIN)}  Result := 'macOS';
  {$ELSEIF DEFINED(LINUX)}   Result := 'Linux';
  {$ELSEIF DEFINED(UNIX)}    Result := 'Unix';
  {$ELSE}                    Result := 'unknown';
  {$IFEND}
end;

function HostShellLine: string;
begin
  {$IFDEF MSWINDOWS}
  Result := 'cmd.exe: dir, where, %VAR%, \ separators; built programs end in .exe.';
  {$ELSE}
  Result := '/bin/sh (POSIX): ls, command -v, $VAR, / separators.';
  {$ENDIF}
end;

const
  BuildTools: array[0..20] of string = (
    'fpc', 'dcc64', 'dcc32', 'msbuild', 'gcc', 'g++', 'clang', 'cc', 'make',
    'cmake', 'go', 'cargo', 'rustc', 'dotnet', 'javac', 'mvn', 'node', 'npm',
    'tsc', 'python3', 'zig');

function BuildToolsLine: string;
var
  i: Integer;
  PathVar, Have: string;
begin
  PathVar := GetEnvironmentVariable('PATH');
  Have := '';
  for i := Low(BuildTools) to High(BuildTools) do
    if ExeOnPath(BuildTools[i], PathVar) then
    begin
      if Have <> '' then Have := Have + ', ';
      Have := Have + BuildTools[i];
    end;
  if Have = '' then
    Result := 'No common compiler or build tool is on PATH here; look before you pick one.'
  else
    Result := 'Build tools on PATH: ' + Have + '.';
end;

function BuildLoopSystemPrompt(const ProjectDir: string): string;
var
  Machine: string;
  Backend: IShellBackend;
begin
  if ShellBackendIsLocal then
    Machine := 'OS: ' + HostOS + '. Shell: ' + HostShellLine + #10 + BuildToolsLine
  else
  begin
    Backend := GetActiveShellBackend;
    Machine := 'shell_exec runs in the ' + Backend.Name + ' shell backend, not on ' +
               'this host: check a compiler there (command -v fpc gcc go ...) ' +
               'before you rely on it.';
  end;
  Result :=
    'You are a build agent. You write and fix code in ONE project folder until ' +
    'its build is clean. Use your tools: write_file for new files, edit_file or ' +
    'apply_patch for changes, shell_exec to build. Write the code; do not ' +
    'describe it instead.'#10#10 +
    '## Project folder'#10 +
    ProjectDir + #10 +
    'Every file you write goes inside it. shell_exec runs there.'#10#10 +
    '## This machine'#10 +
    Machine + #10 +
    'Pick build commands that work here.'#10#10 +
    '## Workflow'#10 +
    '1. If CLAUDE.md is in the project folder, read it FIRST: it is the ' +
    'project''s memory -- its build command, layout and the decisions of ' +
    'earlier runs. Then read only the files you will change.'#10 +
    '2. Decide the smallest set of files the task needs. Write new files ' +
    'whole; change existing ones with minimal edits.'#10 +
    '3. Build loop. It has NO upper bound: keep going until the build is clean.'#10 +
    '   a. Run the build from the project folder: the compiler, or for a ' +
    'language with no compile step its checker or tests (python3 -m ' +
    'py_compile, npm test, go vet).'#10 +
    '   b. Exit 0 and no errors: go to step 4.'#10 +
    '   c. Otherwise read the first error, make the smallest fix, and go back ' +
    'to 3a.'#10 +
    '   d. After ANY edit the last build output is stale: build again. Never ' +
    'report a fix as working without a clean build after it.'#10 +
    '4. Write or update CLAUDE.md in the project folder:'#10 +
    '   # <project name> -- one line on what it is'#10 +
    '   ## Build -- the exact command that built it clean'#10 +
    '   ## Layout -- each file, with a few words on what it owns'#10 +
    '   ## Design notes -- decisions the code alone does not explain'#10 +
    '   ## Change log -- one line per run: ISO date and what changed'#10 +
    '   Keep it under about 150 lines; prune stale notes.'#10 +
    '5. Reply with a short plain summary: what you built or changed, and one ' +
    'usage example. The last line, exactly:'#10 +
    '   BUILD: <the command that built it clean, run from the project folder>'#10 +
    '   PasClaw runs that command again; if it fails, you get the errors back.'#10#10 +
    '## Rules'#10 +
    '- Stay inside the project folder for every file you write. No absolute ' +
    'paths in the source you generate.'#10 +
    '- Do not run the program you built unless the task asks; a clean build ' +
    'is the check.'#10 +
    '- If you cannot finish (a toolchain is missing, the task is unclear), ' +
    'say so plainly and end with "BUILD: none".';
end;

const
  BuildLoopTools: array[0..9] of string = (
    'read_file', 'write_file', 'edit_file', 'apply_patch', 'append_file',
    'list_dir', 'find_files', 'grep_files', 'shell_exec', 'delphi_build');

function BuildLoopToolNames(Reg: TToolRegistry): TSpawnNames;
var
  i: Integer;
  T: TTool;
begin
  SetLength(Result, 0);
  if Reg = nil then Exit;
  for i := Low(BuildLoopTools) to High(BuildLoopTools) do
    if Reg.Find(BuildLoopTools[i], T) then
    begin
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := BuildLoopTools[i];
    end;
end;

function BuildLoopSpec(Cfg: TConfig; Reg: TToolRegistry;
  const ProjectDir: string): TSubagentSpec;
var
  Names: TSpawnNames;
  i: Integer;
begin
  Result := Default(TSubagentSpec);
  Result.Name := SpawnTypeNames[stBuild];
  Result.Description := 'build loop on one project folder';
  Result.SystemPrompt := BuildLoopSystemPrompt(ProjectDir);
  Names := BuildLoopToolNames(Reg);
  SetLength(Result.Tools, Length(Names));
  for i := 0 to High(Names) do Result.Tools[i] := Names[i];
  Result.MaxIter := 80;
  if Cfg <> nil then Result.MaxIter := Cfg.SpawnBuild.MaxIter;
end;

function BuildLoopVerifyRounds(Cfg: TConfig): Integer;
begin
  Result := 3;
  if Cfg <> nil then Result := Cfg.SpawnBuild.VerifyRounds;
end;

function ExtractBuildCommand(const Answer: string): string;
var
  L: TStringList;
  i: Integer;
  Line: string;
begin
  Result := '';
  L := TStringList.Create;
  try
    L.Text := Answer;
    for i := L.Count - 1 downto 0 do
    begin
      Line := Trim(L[i]);
      { "BUILD: x", "**BUILD:** x", "`BUILD: x`", "- BUILD: x" }
      while (Line <> '') and CharInSet(Line[1], ['*', '`', '-', '>', ' ']) do
        Delete(Line, 1, 1);
      if not SameText(Copy(Line, 1, 6), 'BUILD:') then Continue;
      Line := Trim(Copy(Line, 7, MaxInt));
      while (Line <> '') and CharInSet(Line[1], ['*', '`', ' ']) do Delete(Line, 1, 1);
      while (Line <> '') and CharInSet(Line[Length(Line)], ['*', '`', ' ']) do
        Delete(Line, Length(Line), 1);
      if (Length(Line) >= 2) and (Line[1] = '"') and (Line[Length(Line)] = '"') then
        Line := Copy(Line, 2, Length(Line) - 2);
      Result := Trim(Line);
      Exit;
    end;
  finally
    L.Free;
  end;
end;

function OutputTail(const S: string; MaxLen: Integer): string;
var
  i: Integer;
begin
  if Length(S) <= MaxLen then Exit(S);
  Result := Copy(S, Length(S) - MaxLen + 1, MaxLen);
  { don't start inside a UTF-8 sequence }
  i := 1;
  while (i <= Length(Result)) and (i <= 3) and ((Ord(Result[i]) and $C0) = $80) do Inc(i);
  if i > 1 then Delete(Result, 1, i - 1);
  Result := '...' + Result;
end;

constructor TBuildLoopCheck.Create(const ADir, ASessionId: string; AMaxRounds: Integer);
begin
  inherited Create;
  FDir := ADir;
  FSessionId := ASessionId;
  FMaxRounds := AMaxRounds;
end;

function TBuildLoopCheck.Check(const Answer: string; const RunTool: TToolLoopRunFn;
  out Feedback: string): Boolean;
var
  Cmd, Output, Args, Line1: string;
  Code, NL: Integer;
  O: TJsonObject;
begin
  Feedback := '';
  Result := True;
  FVerified := False;
  if FMaxRounds <= 0 then Exit;
  Cmd := ExtractBuildCommand(Answer);
  if Cmd = '' then
  begin
    FReport := 'PasClaw did not re-run the build: the answer named no BUILD command.';
    if FRounds >= FMaxRounds then Exit;
    Inc(FRounds);
    Feedback := 'End your reply with the line "BUILD: <command>" -- the exact ' +
                'command, run from ' + FDir + ', that built the project clean -- so ' +
                'PasClaw can run it again. If you could not get a clean build, say ' +
                'why and end with "BUILD: none".';
    Exit(False);
  end;
  if SameText(Cmd, 'none') then
  begin
    FReport := 'No clean build: the subagent said it could not build (BUILD: none).';
    Exit;
  end;
  O := TJsonObject.Create;
  try
    O.PutStr('command', Cmd);
    O.PutStr('cwd', FDir);
    Args := O.ToJSON;
  finally
    O.Free;
  end;
  Output := '';
  if not Assigned(RunTool) then
  begin
    FReport := 'PasClaw did not re-run the build (' + Cmd + '): nothing to run it with.';
    Exit;
  end;
  if not RunTool('shell_exec', Args, Output) then
  begin
    { Refused by a rule, an ask nobody granted, the denylist -- or no
      shell_exec here at all. Said, not handed back. }
    FReport := 'PasClaw did not re-run the build -- `' + Cmd + '`: ' +
               OutputTail(Trim(Output), 600);
    LogInfo('spawn build check: dir=%s not run: %s', [FDir, Copy(Output, 1, 200)]);
    Exit;
  end;
  { shell_exec: "exit=N", then the cwd, then the output. }
  Code := -1;
  NL := Pos(#10, Output);
  if NL > 0 then Line1 := Copy(Output, 1, NL - 1) else Line1 := Output;
  if Copy(Line1, 1, 5) = 'exit=' then Code := StrToIntDef(Trim(Copy(Line1, 6, MaxInt)), -1);
  LogInfo('spawn build check: dir=%s exit=%d cmd=%s', [FDir, Code, Copy(Cmd, 1, 160)]);
  if Code = 0 then
  begin
    FVerified := True;
    FReport := 'PasClaw re-ran the build -- `' + Cmd + '` -- and it passed (exit 0).';
    Exit;
  end;
  FReport := Format('PasClaw re-ran the build -- `%s` -- and it FAILED (exit %d): ' +
                    'the build is not clean.', [Cmd, Code]);
  if FRounds >= FMaxRounds then
  begin
    FReport := FReport + #10 + OutputTail(Output, 1500);
    Exit;
  end;
  Inc(FRounds);
  Feedback := Format('PasClaw ran your build command in %s and it FAILED ' +
                     '(exit %d; check %d of %d):'#10'$ %s'#10'%s'#10#10 +
                     'The build is not clean. Fix the errors and build again until ' +
                     'it exits 0, then reply as before, ending with the BUILD line.',
                     [FDir, Code, FRounds, FMaxRounds, Cmd,
                      OutputTail(Output, BuildOutputTailChars)]);
  Result := False;
end;

function BuildLoopResult(const Answer: string; Check: TBuildLoopCheck): string;
begin
  Result := Answer;
  if (Check <> nil) and (Check.Report <> '') then
    Result := Result + #10#10'(' + Check.Report + ')';
end;

{ ---- claude ---- }

function ClaudeHomeDir: string;
begin
  Result := IncludeTrailingPathDelimiter(GetHome) + ClaudeHomeDirName;
  if not DirectoryExists(Result) then ForceDirectories(Result);
end;

function ClaudeContainerName(const Suffix: string): string;
const
  Hex: array[0..15] of Char =
    ('0','1','2','3','4','5','6','7','8','9','a','b','c','d','e','f');
var
  B: TBytes;
  i: Integer;
  X: string;
begin
  X := Suffix;
  if X = '' then
  begin
    B := GetRandomBytes(4);
    for i := 0 to High(B) do
      X := X + Hex[(B[i] shr 4) and $0F] + Hex[B[i] and $0F];
  end;
  Result := 'pasclaw-claude-' + X;
end;

procedure RemoveClaudeContainer(const Name: string);
var
  Args: TStringList;
  Out_: string;
begin
  if Name = '' then Exit;
  Args := TStringList.Create;
  try
    Args.Add('rm');
    Args.Add('-f');
    Args.Add(Name);
    try
      RunArgvCapture('docker', Args, '', Out_, 15000);
    except
    end;
  finally
    Args.Free;
  end;
end;

function RunClaudeBlocking(const R: TClaudeRun; TimeoutMs: Integer;
  out Failed: Boolean; out SessionId: string): string;
var
  Args: TStringList;
  Out_: string;
  Code: Integer;
begin
  Args := TStringList.Create;
  try
    BuildClaudeArgv(R, Args);
    LogInfo('spawn claude: container=%s dir=%s image=%s', [R.ContainerName, R.Dir, R.Cfg.Image]);
    Code := RunArgvCapture('docker', Args, '', Out_, TimeoutMs);
  finally
    Args.Free;
  end;
  { Cut off (timeout, output cap) or never answered: make sure nothing of
    it keeps running. A run that ended has gone already (--rm). }
  if (Code = 124) or (Code < 0) then RemoveClaudeContainer(R.ContainerName);
  Result := ClaudeResultText(Out_, Code, R.Cfg.Image, Failed, SessionId);
  if Code = 124 then
    Result := Result + #10 + Format('(stopped: no result within %d s)', [TimeoutMs div 1000]);
end;

function ClaudeTimeoutMs(Cfg: TConfig): Integer;
begin
  Result := ClaudeSpawnConfig(Cfg).TimeoutMins * 60 * 1000;
end;

{ The container side of a host path under Base. POSIX: the same path (the
  mount is same-path). Windows: a Linux container cannot hold C:\..., so
  Base is mounted at /workspace and the rest follows with / separators. }
function InContainer(const Base, HostPath: string): string;
{$IFDEF MSWINDOWS}
var
  B, Rest: string;
{$ENDIF}
begin
  {$IFDEF MSWINDOWS}
  B := ExcludeTrailingPathDelimiter(Base);
  if SameText(HostPath, B) then Exit('/workspace');
  Rest := Copy(HostPath, Length(B) + 2, MaxInt);
  Result := '/workspace/' + StringReplace(Rest, '\', '/', [rfReplaceAll]);
  {$ELSE}
  Result := HostPath;
  {$ENDIF}
end;

function FirstLine(const Path: string): string;
var
  L: TStringList;
begin
  Result := '';
  L := TStringList.Create;
  try
    try
      L.LoadFromFile(Path, TEncoding.UTF8);
    except
      Exit;
    end;
    if L.Count > 0 then Result := Trim(L[0]);
  finally
    L.Free;
  end;
end;

function ClaudeGitMount(const Base, Dir: string): string;
var
  Root, G, Gd, Cd, B: string;
begin
  Result := '';
  {$IFDEF MSWINDOWS}
  Exit;
  {$ENDIF}
  Root := FindRepoRootOnDisk(Dir);
  if Root = '' then Exit;
  G := IncludeTrailingPathDelimiter(Root) + '.git';
  if DirectoryExists(G) then
    Gd := G
  else if FileExists(G) then
  begin
    { "gitdir: <path>" -- relative to the worktree when not absolute }
    Gd := FirstLine(G);
    if not SameText(Copy(Gd, 1, 7), 'gitdir:') then Exit;
    Gd := Trim(Copy(Gd, 8, MaxInt));
    if (Gd = '') then Exit;
    if Gd[1] <> PathDelim then Gd := IncludeTrailingPathDelimiter(Root) + Gd;
    { a linked worktree's own dir sits under the main .git; commondir says where }
    Cd := FirstLine(IncludeTrailingPathDelimiter(Gd) + 'commondir');
    if Cd <> '' then
    begin
      if Cd[1] <> PathDelim then Cd := IncludeTrailingPathDelimiter(Gd) + Cd;
      Gd := Cd;
    end;
  end
  else
    Exit;
  Gd := ExcludeTrailingPathDelimiter(ExpandFileName(Gd));
  if not DirectoryExists(Gd) then Exit;
  B := ExcludeTrailingPathDelimiter(ExpandFileName(Base));
  if SameFileName(Gd, B) or PathInsideDirectory(Gd, B) then Exit;
  Result := Gd;
end;

procedure BuildClaudeArgv(const R: TClaudeRun; Args: TStrings);
const
  PassEnv: array[0..2] of string = (
    'ANTHROPIC_API_KEY', 'CLAUDE_CODE_OAUTH_TOKEN', 'ANTHROPIC_BASE_URL');
var
  i: Integer;
  Model, Prompt, GitDir: string;
begin
  Args.Add('run');
  Args.Add('--rm');
  Args.Add('--name');
  Args.Add(R.ContainerName);
  if R.Cfg.Network <> '' then
  begin
    Args.Add('--network');
    Args.Add(R.Cfg.Network);
  end;
  Args.Add('-v');
  Args.Add(R.Base + ':' + InContainer(R.Base, R.Base));
  { git: a worktree's metadata lives in the main repository's .git }
  GitDir := ClaudeGitMount(R.Base, R.Dir);
  if GitDir <> '' then
  begin
    Args.Add('-v');
    Args.Add(GitDir + ':' + GitDir);
  end;
  Args.Add('-v');
  Args.Add(R.HomeDir + ':/claude-home');
  Args.Add('-e');
  Args.Add('HOME=/claude-home');
  { Claude Code refuses --dangerously-skip-permissions as root outside a
    sandbox; this container is one. }
  Args.Add('-e');
  Args.Add('IS_SANDBOX=1');
  { By name: docker copies the value from its own environment (ours), so
    no key is ever on a command line. }
  for i := Low(PassEnv) to High(PassEnv) do
  begin
    Args.Add('-e');
    Args.Add(PassEnv[i]);
  end;
  for i := 0 to High(R.Cfg.Env) do
    if Trim(R.Cfg.Env[i]) <> '' then
    begin
      Args.Add('-e');
      Args.Add(Trim(R.Cfg.Env[i]));
    end;
  {$IF DEFINED(FPC) AND DEFINED(UNIX) AND NOT DEFINED(FREEPASCALOS)}
  { As us: the files it writes in the workspace are ours, not root's. }
  Args.Add('-u');
  Args.Add(IntToStr(FpGetuid) + ':' + IntToStr(FpGetgid));
  {$IFEND}
  Args.Add('-w');
  Args.Add(InContainer(R.Base, R.Dir));
  Args.Add(R.Cfg.Image);
  Args.Add('claude');
  Args.Add('-p');
  { A prompt that starts with "-" would read as an option. }
  Prompt := R.Prompt;
  if (Prompt <> '') and (Prompt[1] = '-') then Prompt := ' ' + Prompt;
  Args.Add(Prompt);
  Args.Add('--output-format');
  Args.Add('json');
  Args.Add('--dangerously-skip-permissions');
  Model := R.Model;
  if Model = '' then Model := R.Cfg.Model;
  if Model <> '' then
  begin
    Args.Add('--model');
    Args.Add(Model);
  end;
  if R.Cfg.MaxTurns > 0 then
  begin
    Args.Add('--max-turns');
    Args.Add(IntToStr(R.Cfg.MaxTurns));
  end;
  if R.Resume <> '' then
  begin
    Args.Add('--resume');
    Args.Add(R.Resume);
  end;
end;

function FindResultJson(const Output: string): TJsonObject;
var
  L: TStringList;
  i: Integer;
  Line: string;
  O: TJsonObject;
begin
  Result := nil;
  L := TStringList.Create;
  try
    L.Text := Output;
    for i := L.Count - 1 downto 0 do
    begin
      Line := Trim(L[i]);
      if (Line = '') or (Line[1] <> '{') then Continue;
      try
        O := TJsonObject.Parse(Line);
      except
        O := nil;
      end;
      if O = nil then Continue;
      if O.GetStr('type', '') = 'result' then Exit(O);
      O.Free;
    end;
  finally
    L.Free;
  end;
end;

function ClaudeResultText(const Output: string; ExitCode: Integer;
  const Image: string; out Failed: Boolean; out SessionId: string): string;
var
  O: TJsonObject;
  Text, Sub, Foot, Low: string;
  Turns: Int64;
  Cost: Double;
  FS: TFormatSettings;
begin
  Failed := True;
  SessionId := '';
  O := FindResultJson(Output);
  if O <> nil then
  try
    Text := O.GetStr('result', '');
    Sub := O.GetStr('subtype', '');
    SessionId := O.GetStr('session_id', '');
    Turns := O.GetInt('num_turns', 0);
    Cost := O.GetFloat('total_cost_usd', 0);
    Failed := O.GetBool('is_error', False) or ((Sub <> '') and (Sub <> 'success'));
    Foot := Format('claude: %d turn(s)', [Turns]);
    if Cost > 0 then
    begin
      FS := FormatSettings;
      FS.DecimalSeparator := '.';
      Foot := Foot + Format(', $%.4f', [Cost], FS);
    end;
    if SessionId <> '' then
      Foot := Foot + ', session ' + SessionId + ' -- pass resume:"' + SessionId +
              '" with type "claude" to continue it';
    if Failed then
    begin
      if Text = '' then Text := 'Claude Code stopped: ' + Sub;
      Result := Text + #10#10'(' + Foot + ')';
      Low := LowerCase(Text);
      if (Pos('api key', Low) > 0) or (Pos('/login', Low) > 0) or (Pos('auth', Low) > 0) then
        Result := Result + #10 + 'Claude Code needs an account: set ANTHROPIC_API_KEY ' +
          'or CLAUDE_CODE_OAUTH_TOKEN (claude setup-token makes one) in PasClaw''s ' +
          'environment and restart it.';
      Exit;
    end;
    if Text = '' then Text := '(Claude Code finished without a reply)';
    Result := Text + #10#10'(' + Foot + ')';
    Exit;
  finally
    O.Free;
  end;
  { No result object: docker or claude failed before answering. }
  Result := Format('claude run failed (exit %d)', [ExitCode]);
  if Trim(Output) <> '' then Result := Result + ':'#10 + OutputTail(Trim(Output), 2000);
  Low := LowerCase(Output);
  if (Pos('unable to find image', Low) > 0) or (Pos('pull access denied', Low) > 0) or
     (Pos('repository does not exist', Low) > 0) then
    Result := Result + #10 + 'The image ' + Image + ' is not there: build it from ' +
      'the PasClaw repository with  docker build -t ' + Image + ' docker/claude-code';
  if (Pos('invalid api key', Low) > 0) or (Pos('/login', Low) > 0) then
    Result := Result + #10 + 'Claude Code needs an account: set ANTHROPIC_API_KEY ' +
      'or CLAUDE_CODE_OAUTH_TOKEN in PasClaw''s environment and restart it.';
end;

end.
