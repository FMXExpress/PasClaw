(*
  PasClaw.Tools.ExecuteCode -- execute_code tool. The model writes a
  multi-line bash or PowerShell script body; we materialise it to a
  temp file under $PASCLAW_HOME/tmp/, hand it to the right shell, and
  return the combined output + exit code.

  Why a new tool instead of letting shell_exec take multi-line input?
  Three reasons that keep showing up when you watch a session:

    1. Quote escaping. The model wants to write a for-loop or a
       heredoc; shell_exec wants a single command string. The model
       ends up nesting `bash -c "..."` with escaped quotes inside
       escaped quotes and the script eventually breaks on a stray
       backslash. Materialising the body to a temp file bypasses the
       whole problem -- the script is just the script.

    2. Cross-shell intent. shell_exec is /bin/sh on unix, cmd.exe on
       Windows. The model often wants PowerShell on Windows
       specifically (cmdlets, structured output) and that's awkward
       to express through a sh-prefixed wrapper. execute_code takes
       an explicit `lang` so the model picks bash or powershell and
       we route accordingly.

    3. Inference-round consolidation. Many "fan out then collect"
       patterns (list every *.pas file, grep each for a symbol,
       summarise the hits) take 1 + N + 1 tool calls under shell_exec
       because the model has to issue each grep separately to keep
       the inline command tractable. With execute_code the same
       work is one tool call -- the model writes a 5-line loop and
       reads the aggregated output back. On a 100-file repo that
       saves ~100 inference rounds.

  Safety: every check that gates shell_exec also gates execute_code.
  PasClaw.Tools.Sandbox.ShellAllowed runs against the script body
  (substring scan against the denylist; same rules as inline
  commands -- a `rm -rf /` in line 7 of a script body is just as
  bad as the same string in shell_exec's `command` arg). When
  sandbox.restrict_to_workspace is set, the script's cwd is pinned
  to the workspace, same as shell_exec, so relative paths can't
  escape the boundary.

  Output cap: same OutputCache truncation as every other tool.

  Borrowed conceptually from picoclaw's pkg/tools/exec.go execute_code
  (which targets Python). We diverge on language because the typical
  PasClaw operator already has bash or powershell on the box, no extra
  install -- and the inference-round-consolidation win lands regardless
  of script language.
*)
unit PasClaw.Tools.ExecuteCode;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
{$ENDIF}

interface

uses
  SysUtils, Classes,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.ToolClient,   { TToolCallRoute, and the clients' sources }
  PasClaw.Tools.Shell;     { TShellRunOutcome: a run hook answers as shell_exec's does }

type
  (* What one execute_code run holds until its script is done: the script
     file, the tool-RPC server its `tool` calls reach, and the env that
     tells the script where that server is. Freed by whoever ends up
     waiting for the process: the call itself, or -- when a run hook took
     the run (see SetExecuteCodeRunHook) -- the hook's job, which may
     outlive the call when the script is sent to the background. Freeing
     deletes the script and stops the server. *)
  TExecuteCodeRun = class
  private
    FServer:     TObject;       { TToolRPCServer, owned; nil without code mode }
    FEnv:        TStringList;   { owned; nil without code mode }
    FScriptPath: string;
  public
    Code, Lang: string;         { the model's script and the shell it runs in }
    destructor Destroy; override;
    (* The script was sent to the background as job JobHandle. Its `tool`
       calls go on working: the RPC server keeps its listener and token
       and changes to a dispatcher that answers to the job instead of the
       turn (TToolRPCServer.ServeBackground) -- the session's rules as of
       each call, Stopped as its cancel, every call told to Note. False
       when that cannot be done (AllowTools False: a subagent's script,
       whose tool set goes when the subagent does; or no gated dispatcher
       behind the server): the calls are refused from now on, with
       ExecuteCodeBackgroundToolRefusal. Thread-safe. *)
    function SentToBackground(const JobHandle: string; Stopped: TToolStoppedFn;
                              Note: TToolCallNoteFn; AllowTools: Boolean): Boolean;
    (* The job was stopped: every `tool` call from now on is refused. *)
    procedure JobStopped;
    (* The registry the script's `tool` calls reach; nil without code mode. *)
    function ToolRegistry: TToolRegistry;
    property Env: TStringList read FEnv;
    property ScriptPath: string read FScriptPath;
  end;

  (* A run hook answers like shell_exec's (TShellRunHook): sroDeclined
     leaves the run to execute_code as usual, and the run stays the
     call's; sroRan or sroHandedOff mean the hook took the run and frees
     it when the process is done. Cmd is the command line that starts the
     script, ExitCode/Output as with shell_exec. *)
  TExecuteCodeRunHook = function(const Cmd, WorkDir: string; Run: TExecuteCodeRun;
    out ExitCode: Integer; out Output: string): TShellRunOutcome of object;

const
  ExecuteCodeBackgroundToolRefusal =
    'tool calls are not available to this execute_code script now that it is ' +
    'in the background: it is a subagent''s script, or nothing here can check ' +
    'its calls. Make the call yourself, or run the script again in the foreground.';
  ExecuteCodeStoppedToolRefusal =
    'the background job this script runs in was stopped; no more tool calls are made for it.';

(* Run this thread's next execute_code scripts through Hook instead of the
   shell backend (nil: as usual). Thread-scoped, like SetShellRunHook.
   PasClaw.Agent.SubagentBg sets it around an execute_code call so the
   script runs as a job its turn waits on -- one the operator can send to
   the background. Everything else execute_code does (the language, the
   denylist, the script file, the tool-RPC server, the cwd) stays here. *)
procedure SetExecuteCodeRunHook(Hook: TExecuteCodeRunHook);

procedure RegisterExecuteCodeTool(R: TToolRegistry);

(* The language a call runs as: bash, powershell, python or node. An
   explicit `lang` (or an alias: sh, pwsh, py, js, ...) wins; `auto`, ''
   or a word we do not know is the configured default
   (execute_code.default_lang, PasClaw.Tools.CodeLang) when its
   interpreter is here, else the platform pick. Exposed so a test can pin
   the contract -- a silent change would spawn the wrong interpreter. *)
function ResolveExecuteCodeLang(const Requested: string): string;

(* What the model is told about execute_code, from the setting and what is
   installed: rebuilt at every registration and by RefreshExecuteCodeTool,
   so a PUT /v1/config that changes the default reaches the next turn. *)
function ExecuteCodeDescription: string;
function ExecuteCodeSchema: string;

(* Re-read the setting into R's execute_code (description and schema), if
   R has one. Keeps the registered handler. *)
procedure RefreshExecuteCodeTool(R: TToolRegistry);

var
  (* The binary a script's `tool` calls back through. '' is this
     executable (the usual case); a test harness that is not pasclaw itself
     points it at build/pasclaw. *)
  ExecuteCodeToolBin: string = '';

  (* How a script's `tool` reaches the tool RPC, when it should not be
     worked out: 'binary' ($PASCLAW_BIN __tool) or 'client' (the script's
     own client, PasClaw.Tools.ToolClient). '' is worked out
     (ExecuteCodeToolCallRoute). The PASCLAW_TOOL_ROUTE environment
     variable sets the same thing for a process: a test runs the clients
     on a host with no container, and an operator can force the client in
     an image the executable does not run in. *)
  ExecuteCodeToolRoute: string = '';

(* The route for a script about to run in the active shell backend:
   this executable with the local backend; in a container, this executable
   only when it is Linux's and it started there (probed once per backend
   and image, in the session's container), else the client. *)
function ExecuteCodeToolCallRoute: TToolCallRoute;

(* Build the argv the chosen shell should be invoked with for a
   given script file. Returns the executable in the first element
   and any required flags in the rest -- e.g. PowerShell needs
   `-ExecutionPolicy Bypass -File <script>` so a stock Windows box
   doesn't refuse to run an unsigned script. Exposed so tests can
   pin the invocation contract without needing to spawn anything. *)
(* The one-line `tool` function every script gets: a shell function in bash
  and PowerShell, a function of (name, args) in Python, JavaScript and PHP.
  Pure; exposed for tests.

  PrepareScriptBody puts it where it does not move the script's lines, so
  an error names the line the model wrote (it was a line of its own, line
  1, and every number was one too high):
    bash, PowerShell  in front of the script's first line, on that line
    JavaScript, PHP   after the script's last line (a function declaration
                      is hoisted), left out when the script declares its
                      own `tool`; PHP's opening tag, when it has to be
                      added, goes in front of the first line
    Pascal            the mode directive and the main block's `begin` go
                      in front of the first line (`tool` is a unit)
    Python            not in the script at all: PythonRunnerSource runs it
  A `#!` line stays alone on line 1. *)
function ScriptPrologue(const Lang: string;
                        Route: TToolCallRoute = tcrHostBinary): string;
(* The file a Python script is run through (python <runner> <script>): it
   defines `tool`, then compiles and runs the script as __main__ under its
   own file name, so a traceback shows the script's lines and nothing of
   the runner. PythonRunnerPath: where it is, beside ScriptPath. *)
function PythonRunnerSource(Route: TToolCallRoute = tcrHostBinary): string;
function PythonRunnerPath(const ScriptPath: string;
                          Route: TToolCallRoute = tcrHostBinary): string;
(* What a script ends with: '' but for PowerShell. A PowerShell script
   carries on past an error that does not stop it -- a cmdlet's error
   (Get-Content of a missing file), a .NET method's exception outside a
   try -- and `powershell -File` then exits 0, with the errors in the
   output and nothing telling the model the run failed. The epilogue,
   reached only when the script did not exit itself, counts the errors
   it recorded in $Error (the prologue clears it): leaving out those a
   command was told to keep quiet (-ErrorAction SilentlyContinue or
   Ignore, or the same as the preference at the end) and a native
   program's stderr lines (its exit code says how it went). Under a
   preference of Stop at the end nothing is counted: an error that was
   not caught would have stopped the script already. Any left:
   a line saying how many and where the first was, and exit 1. An
   explicit exit, and an error that stops the script (exit 1 already),
   are as before. $ErrorActionPreference = 'Stop' as the default would
   catch the same errors earlier, but changes what the script does --
   it stops at the first, and Windows PowerShell 5.1 turns a native
   program's redirected stderr into a stopping error -- so the script's
   own preference stays, and this only reports. Pure; exposed for tests. *)
function ScriptEpilogue(const Lang: string): string;
function PrepareScriptBody(const Lang, Code: string;
                           Route: TToolCallRoute = tcrHostBinary): string;

function BuildExecuteCodeArgv(const Lang, ScriptPath: string;
                              out Argv: TStringArray;
                              Route: TToolCallRoute = tcrHostBinary): Boolean;

(* Pick the PowerShell binary to spawn. Prefers `pwsh` (PowerShell
   7+, cross-platform via dotnet) when it's on PATH; falls back to
   `powershell` (Windows PowerShell 5.1, in-box on every supported
   Windows version) on Windows when pwsh isn't installed. On unix
   without pwsh returns `pwsh` anyway so the spawn fails with a
   clean "command not found" -- inventing a unix-side fallback
   would just delay the failure to a less actionable error.

   Exposed so a regression test can pin the lookup contract --
   Codex P2 on PR #199 caught the original implementation
   hardcoding pwsh and silently breaking on stock Windows. *)
function ResolvePowerShellExe: string;

(* True when Arg must be wrapped in `"..."` for `cmd /C` or `/bin/sh -c`
   not to mis-parse it. Bareword-safe tokens (no whitespace, no shell
   metacharacters) pass through unquoted. Exposed so a unit test can
   pin the regression for the "'\"powershell\"' is not recognized"
   cmd.exe bug without spawning anything. *)
function ArgvNeedsQuoting(const Arg: string): Boolean;

(* 'Python', 'JavaScript', 'PHP' or 'Pascal' when Code is plainly that
   language and not a shell script; '' otherwise. Asked only when the
   default language is a shell. A model used to execute_code being Python
   (picoclaw's is) sends Python with no "lang": bash cannot run it, and the
   shell denylist read the script's text as commands first -- a Python
   `del`, or the `${` of a JavaScript template literal inside an HTML
   string, came back as a forbidden command, which says nothing about the
   real mistake. Read the first lines that are not blank or comments. *)
function ForeignScriptLanguage(const Code: string): string;
{ The execute_code language for one of those names; '' for another. }
function ForeignCodeLang(const Foreign: string): string;

(* 'bash' or 'powershell' when Code is plainly a shell script, '' when it
   is not or might be Python. Asked when Automatic picked Python: a model
   used to the shell default sends `ls -la` or `Get-ChildItem` with no
   "lang", and Python cannot run it. A shell shebang; a cmdlet (Verb-Noun,
   capitalised), a line starting with $name, param( or [CmdletBinding] for
   PowerShell; bash's own syntax (if [, then, fi, do, done, export, grep,
   sed, awk, ...) for bash; a command both shells have (echo, ls, cd, cat,
   tool, ...) for ShellAutoCodeLang. Any line that reads as Python (an
   import, def, class, print(, x = ..., a line ending in ':') and it is
   '' -- unless the script's first statement is `set -e` / `set -euo
   pipefail` / `set -o ...`, which only a shell script starts with and
   which decides it at once (the lines of an awk program further down
   read as Python assignments). A command with arguments piped into a
   Unix filter (`sort -t, f | head -3`) is bash too. Pure; exposed for
   tests. *)
function ShellScriptLanguage(const Code: string): string;

(* The note for a script sent with NO `lang` that the language it was run
   as could not even parse -- most often a shell script run as Python under
   Automatic, which came back as a bare SyntaxError (or, for a line like
   `sort -t, f | head`, which is a legal Python expression, a NameError for
   its command word). '' when Output does not look like that. RanAs is the
   language it ran as, Why how that was chosen, Others what else runs here.
   Pure; exposed for tests. *)
function WrongLanguageNote(const RanAs, Why, Code, Output, Others: string): string;

(* The tool handler itself. Exposed (rather than only registered)
   so a regression test can drive it without standing up a full
   agent + provider. Same calling convention as every other
   TToolHandler: ArgsJSON in, Result string out, ErrMsg out for
   failures. *)
function Tool_ExecuteCode(const ArgsJSON: string; out ErrMsg: string): string;

implementation

uses
  DateUtils,    { MilliSecondsBetween / EncodeDate -- the FPC+Delphi-portable
                  way to get a millisecond timestamp. GetTickCount64 is FPC
                  RTL only; Delphi dcc64 errors with E2003 unless we pull
                  in System.SysUtils.GetTickCount64 explicitly, which is
                  itself a Windows-only wrapper. MilliSecondsBetween skips
                  the platform mess. }
  PasClaw.JSON,
  PasClaw.Logger,
  PasClaw.Config,
  PasClaw.Platform,
  PasClaw.Utils,
  PasClaw.Tools.Sandbox,
  PasClaw.Tools.CodeLang,  { execute_code.default_lang and what runs here }
  PasClaw.Tools.RPC,
  PasClaw.Shell.Procs,     { WithAgentProcEnv -- the agent's processes, tagged }
  PasClaw.Shell.Backend;   { route the spawn through the active
                             shell backend so docker sessions
                             execute the script inside the
                             container rather than on the host }

type
  (* Per-registry execute_code handler. RegisterExecuteCodeTool
     creates one of these and registers its Execute method (a
     TToolHandlerObj) instead of the unit-level Tool_ExecuteCode
     function. That way each registry's execute_code carries a
     pointer to ITS registry -- when a subagent's filtered
     registry registers execute_code, the runner that hangs off
     it dispatches RPC callbacks to the SUBAGENT's registry, not
     the parent's full surface. Codex P1 on PR #206. *)
  TExecuteCodeRunner = class
  private
    FRegistry: TToolRegistry;
  public
    constructor Create(Registry: TToolRegistry);
    function Execute(const ArgsJSON: string; out ErrMsg: string): string;
  end;

var
  { Anchored here so the runners outlive the registries that
    registered them -- a registry's tool list holds the
    method-of-object reference and would dangle if the runner
    were freed at registry teardown. Cleared in unit
    finalization. Small (one runner per registry that registered
    execute_code), per-process. }
  GRunners: TList = nil;

threadvar
  GExecuteCodeRunHook: TExecuteCodeRunHook;

procedure SetExecuteCodeRunHook(Hook: TExecuteCodeRunHook);
begin
  GExecuteCodeRunHook := Hook;
end;

{ The copies instantfpc made of ScriptPath in its cache: <name>.pas and the
  binary <name> (<name>.exe), plus fpc's .o next to them. }
procedure RemovePascalCacheCopies(const ScriptPath: string);
var
  Base, Dir: string;
begin
  Dir := ExpandFileName(JoinPath(JoinPath(GetHome, 'tmp'), 'instantfpc'));
  Base := ChangeFileExt(ExtractFileName(ScriptPath), '');
  if Base = '' then Exit;
  DeleteFile(JoinPath(Dir, Base + '.pas'));
  DeleteFile(JoinPath(Dir, Base));
  DeleteFile(JoinPath(Dir, Base + '.exe'));
  DeleteFile(JoinPath(Dir, Base + '.o'));
end;

destructor TExecuteCodeRun.Destroy;
begin
  { The server first: its info file goes and its port is released, so a
    late call from something the script left behind sees a clean
    "tool-rpc info file is missing". }
  FServer.Free;
  FEnv.Free;
  if (FScriptPath <> '') and FileExists(FScriptPath) then
    DeleteFile(FScriptPath);
  { instantfpc keeps a copy of a Pascal script and its binary in the
    cache, by the script's name: one per run, so they go with it. }
  if (Lang = 'pascal') and (FScriptPath <> '') then
    RemovePascalCacheCopies(FScriptPath);
  inherited;
end;

function TExecuteCodeRun.SentToBackground(const JobHandle: string;
  Stopped: TToolStoppedFn; Note: TToolCallNoteFn; AllowTools: Boolean): Boolean;
begin
  Result := False;
  if FServer = nil then Exit;
  Result := AllowTools and
            TToolRPCServer(FServer).ServeBackground(JobHandle, Stopped, Note);
  if not Result then
    TToolRPCServer(FServer).Refuse(ExecuteCodeBackgroundToolRefusal);
end;

procedure TExecuteCodeRun.JobStopped;
begin
  if FServer <> nil then
    TToolRPCServer(FServer).Refuse(ExecuteCodeStoppedToolRefusal);
end;

function TExecuteCodeRun.ToolRegistry: TToolRegistry;
begin
  if FServer = nil then Result := nil
  else Result := TToolRPCServer(FServer).Registry;
end;

constructor TExecuteCodeRunner.Create(Registry: TToolRegistry);
begin
  inherited Create;
  FRegistry := Registry;
end;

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

function ParseStringArgOptional(const ArgsJSON, Field, Default_: string): string;
var
  Obj: TJsonObject;
begin
  Result := Default_;
  if Trim(ArgsJSON) = '' then Exit;
  try
    Obj := TJsonObject.Parse(ArgsJSON);
    if Obj = nil then Exit;
    try
      if Obj.Has(Field) then Result := Obj.GetStr(Field, Default_);
    finally
      Obj.Free;
    end;
  except
    { keep default }
  end;
end;

function AutoLang: string;
{ Resolve 'auto'/'' to a language that actually runs where the script will
  RUN (PasClaw.Tools.CodeLang.AutoCodeLang): Python when a working Python
  is there (not with the local backend under restrict_to_workspace, where
  it is the shell), else the shell -- the host default, but bash when a non-local
  shell backend (docker -> Linux container) is active, since PowerShell
  isn't in the debian image and a Windows host's "powershell" default
  failed with 'sh: powershell: not found' (exit 127). (Explicit
  lang=powershell is still honoured -- and still fails clearly if the env
  lacks it.) }
begin
  Result := AutoCodeLang;
end;

function ResolveExecuteCodeLang(const Requested: string): string;
var
  L, Note: string;
begin
  { 'sh' is a common ask from models that want maximum portability
    -- accept it but route to bash. /bin/sh is dash on Debian /
    Ubuntu which is missing common bashisms; pinning to bash is
    the less surprising default. Operators who genuinely want a
    POSIX-strict shell can run `bash --posix ...` inside their
    code. (NormalizeCodeLang holds the alias table.) }
  L := NormalizeCodeLang(Requested);
  if (L = '') or (L = 'auto') then Exit(EffectiveCodeLang(Note));
  Result := L;
end;

function FindOnPath(const Exe: string): Boolean;
{ Best-effort PATH lookup. FileSearch returns '' when no match. On
  Windows we also try the .exe-suffixed name because that's what
  PATH actually contains; on unix the plain name is canonical. }
{$IFDEF MSWINDOWS}
var
  WithExt: string;
{$ENDIF}
begin
  if FileSearch(Exe, SysUtils.GetEnvironmentVariable('PATH')) <> '' then Exit(True);
  {$IFDEF MSWINDOWS}
  WithExt := Exe;
  if Pos('.', WithExt) = 0 then WithExt := WithExt + '.exe';
  if FileSearch(WithExt, SysUtils.GetEnvironmentVariable('PATH')) <> '' then Exit(True);
  {$ENDIF}
  Result := False;
end;

function ResolvePowerShellExe: string;
begin
  if FindOnPath('pwsh') then Exit('pwsh');
  {$IFDEF MSWINDOWS}
  { Windows PowerShell 5.1 ships in-box on every supported Windows
    version, so this fallback is essentially guaranteed to spawn.
    Codex P2 on PR #199: hardcoding `pwsh` here was a silent break
    on stock Windows where 7+ is an optional install. }
  Exit('powershell');
  {$ELSE}
  { On unix without pwsh, return `pwsh` anyway so RunOneShot's
    spawn surfaces a clean "pwsh: command not found" rather than us
    spawning some unrelated binary the operator happens to have. }
  Exit('pwsh');
  {$ENDIF}
end;

{ instantfpc's cache and the pasclaw_tool unit, under $PASCLAW_HOME/tmp. }
function PascalCacheDir: string;
begin
  Result := ExpandFileName(JoinPath(JoinPath(GetHome, 'tmp'), 'instantfpc'));
end;

{ The client's unit is another file of the same name: its own directory,
  so a process that runs scripts the other way does not read it. }
function PascalUnitDir(Route: TToolCallRoute = tcrHostBinary): string;
begin
  if Route = tcrRpcClient then
    Result := ExpandFileName(JoinPath(JoinPath(GetHome, 'tmp'), 'pascal-rpc'))
  else
    Result := ExpandFileName(JoinPath(JoinPath(GetHome, 'tmp'), 'pascal'));
end;

function BuildExecuteCodeArgv(const Lang, ScriptPath: string;
                              out Argv: TStringArray;
                              Route: TToolCallRoute): Boolean;
var
  Words: TStringArray;
  i: Integer;
begin
  Argv := nil;
  if Lang = 'bash' then
  begin
    SetLength(Argv, 2);
    {$IFDEF FREEPASCALOS}
    Argv[0] := 'sh';     { FreePascalOS has no bash; its POSIX-style sh runs the script }
    {$ELSE}
    Argv[0] := 'bash';
    {$ENDIF}
    Argv[1] := ScriptPath;
    Exit(True);
  end;
  if Lang = 'powershell' then
  begin
    { -ExecutionPolicy Bypass: a default Windows install refuses to
      run unsigned .ps1 files. The model can't sign the script it
      just generated, so Bypass for this invocation is the only
      thing that works. -NoProfile keeps the operator's
      $PROFILE.ps1 out of the picture so the script behaves the
      same regardless of whose box it ran on. -File runs the
      script and exits.

      Executable name comes from ResolvePowerShellExe: pwsh when
      it's on PATH (preferred on unix and on Windows boxes with
      PowerShell 7 installed), `powershell` otherwise (Windows
      PowerShell 5.1 fallback for stock Windows). Don't hardcode
      `pwsh` here -- stock Windows ships only 5.1 and the spawn
      would fail. }
    SetLength(Argv, 6);
    Argv[0] := ResolvePowerShellExe;
    Argv[1] := '-NoProfile';
    Argv[2] := '-ExecutionPolicy';
    Argv[3] := 'Bypass';
    Argv[4] := '-File';
    Argv[5] := ScriptPath;
    Exit(True);
  end;
  if Lang = 'python' then
  begin
    { python3, python, or the Windows launcher `py -3` (CodeLangCommand
      picks; python3 when none is found, so the spawn says what is
      missing). -X utf8: Windows Python otherwise writes the console code
      page, and the model's text is UTF-8; -u: unbuffered, so print()
      and a traceback come back in the order they happened. }
    CodeLangCommand('python', Words);
    SetLength(Argv, Length(Words) + 5);
    for i := 0 to High(Words) do Argv[i] := Words[i];
    Argv[Length(Words)]     := '-X';
    Argv[Length(Words) + 1] := 'utf8';
    Argv[Length(Words) + 2] := '-u';
    { The runner, then the script it runs: see PythonRunnerSource. }
    Argv[Length(Words) + 3] := PythonRunnerPath(ScriptPath, Route);
    Argv[Length(Words) + 4] := ScriptPath;
    Exit(True);
  end;
  if Lang = 'node' then
  begin
    SetLength(Argv, 2);
    Argv[0] := 'node';
    Argv[1] := ScriptPath;
    Exit(True);
  end;
  if Lang = 'php' then
  begin
    SetLength(Argv, 3);
    Argv[0] := 'php';
    Argv[1] := '-f';
    Argv[2] := ScriptPath;
    Exit(True);
  end;
  if Lang = 'pascal' then
  begin
    { instantfpc compiles the script with fpc into its cache, then runs
      it. The cache under PasClaw's tmp, not ~/.cache; the unit holding
      `tool` is loaded into every script (-Fa) from where it is written. }
    SetLength(Argv, 5);
    Argv[0] := 'instantfpc';
    { As the backend sees them: under the Docker backend on Windows these
      were the host's C:\ paths, which a Linux container does not have. }
    Argv[1] := '--set-cache=' + HostToContainerPathViaBackend(PascalCacheDir);
    Argv[2] := '-Fu' + HostToContainerPathViaBackend(PascalUnitDir(Route));
    Argv[3] := '-Fapasclaw_tool';
    Argv[4] := ScriptPath;
    Exit(True);
  end;
  Result := False;
end;

function ScriptExtension(const Lang: string): string;
begin
  if Lang = 'powershell' then Result := '.ps1'
  else if Lang = 'python' then Result := '.py'
  else if Lang = 'node' then Result := '.js'
  else if Lang = 'php' then Result := '.php'
  else if Lang = 'pascal' then Result := '.pas'
  else Result := '.sh';
end;

function ArgvNeedsQuoting(const Arg: string): Boolean;
{ True when Arg must be wrapped in quotes for `cmd /C` or `sh -c`
  not to mis-parse it. Bareword-safe tokens (no whitespace, no
  shell metacharacters) can pass through unquoted, which matters
  on Windows where quoting the executable name itself breaks
  cmd.exe's command lookup (`'"powershell"' is not recognized`).

  The metacharacter set covers what either shell treats specially:
  whitespace + shell-operator chars + quote chars themselves.
  Conservative: false positives just produce unnecessary quoting,
  not incorrect parsing. }
var
  i: Integer;
begin
  if Arg = '' then Exit(True);    { empty arg needs explicit "" }
  for i := 1 to Length(Arg) do
    case Arg[i] of
      ' ', #9, #10, #13,
      '"', '''',
      '&', '|', '<', '>', '^',
      '(', ')',
      '*', '?', ';',
      '$', '`':
        Exit(True);
    end;
  Result := False;
end;

{ Where the bash client is, on this host and as the script sees it. }
function BashToolClientHostPath: string;
begin
  Result := JoinPath(ExpandFileName(JoinPath(GetHome, 'tmp')), BashToolClientFile);
end;

function ShSingleQuoted(const S: string): string;
begin
  Result := '''' + StringReplace(S, '''', '''\''''', [rfReplaceAll]) + '''';
end;

(* `tool` where this executable cannot run: the script's own client for
   the tool RPC (PasClaw.Tools.ToolClient). The same shapes as below: one
   line for bash, PowerShell, JavaScript and PHP; Python's is the runner's. *)
function ClientPrologue(const Lang: string): string;
begin
  if Lang = 'python' then Result := PythonToolClientSource
  else if Lang = 'node' then Result := NodeToolClientLine
  else if Lang = 'php' then Result := PhpToolClientLine
  else if Lang = 'pascal' then Result := ''
  else if (Lang = 'powershell') or (Lang = 'pwsh') then Result := PowerShellToolClientLine
  else
    Result := 'tool() { bash ' +
      ShSingleQuoted(HostToContainerPathViaBackend(BashToolClientHostPath)) + ' "$@"; }';
end;

function ScriptPrologue(const Lang: string; Route: TToolCallRoute): string;
(* What every script starts with: a `tool` function over `pasclaw
   __tool`, so a model writes `tool github__list_issues '<json>' | jq ...`
   instead of spelling the binary and the subcommand. $PASCLAW_BIN is the
   running executable (set in the script's env by Tool_ExecuteCodeImpl);
   the fallback is a `pasclaw` on PATH. One line, which PrepareScriptBody
   places so the model's own line numbers do not shift. PowerShell's pipes the JSON
   to --args-stdin, since Windows PowerShell 5.1 drops the quotes inside
   an argument; `tool x '@args.json'` goes through as it is, for __tool
   to read the file. *)
begin
  if Route = tcrRpcClient then Exit(ClientPrologue(Lang));
  if Lang = 'python' then
    (* One line, like the others; it lives in the runner file, not the
       script (PythonRunnerSource). Pipes the JSON to --args-stdin (no quoting to get
       wrong); a dict is dumped, a str goes as it is. Returns the result
       text; a failed call raises RuntimeError with the tool's message.
       stdout=-1/stderr=-1 (subprocess.PIPE) rather than capture_output,
       which Python 3.6 lacks. *)
    Result := 'def tool(name, args=None): import json as _j, os as _o, subprocess as _s; ' +
      '_c = name == ''--catalog''; ' +
      '_r = _s.run([_o.environ.get(''PASCLAW_BIN'') or ''pasclaw'', ''__tool'', name] + ' +
      '(([args] if args else []) if _c else [''--args-stdin'']), ' +
      'input='''' if _c else (args if isinstance(args, str) else _j.dumps({} if args is None else args)), ' +
      'stdout=-1, stderr=-1, encoding=''utf-8''); ' +
      'return _r.stdout.rstrip(''\n'') if _r.returncode == 0 else ' +
      '(_ for _ in ()).throw(RuntimeError(''tool %s: %s'' % (name, (_r.stderr or _r.stdout).strip())))'
  else if Lang = 'node' then
    (* The same in JavaScript. getBuiltinModule when the file runs as an ES
       module (Node 22 detects one), where there is no require. *)
    Result := 'function tool(name, args) { const cp = typeof require === ''function'' ? ' +
      'require(''child_process'') : process.getBuiltinModule(''child_process''); ' +
      'const c = name === ''--catalog''; ' +
      'const r = cp.spawnSync(process.env.PASCLAW_BIN || ''pasclaw'', [''__tool'', name].concat(' +
      'c ? (args ? [args] : []) : [''--args-stdin'']), {input: c ? '''' : ' +
      '(typeof args === ''string'' ? args : JSON.stringify(args === undefined ? {} : args)), ' +
      'encoding: ''utf8''}); if (r.error) throw r.error; ' +
      'if (r.status !== 0) throw new Error(''tool '' + name + '': '' + (r.stderr || r.stdout).trim()); ' +
      'return r.stdout.replace(/\n$/, ''''); }'
  else if Lang = 'php' then
    (* PHP's: proc_open with an argument array (no shell, PHP 7.4+), the JSON
       on stdin; an array or object is encoded (an empty one as {}), a string
       goes as it is. Returns the result text, throws RuntimeException when
       the tool fails. One line, like the others. *)
    Result :=
      'function tool($name, $args = null) { $b = getenv(''PASCLAW_BIN'') ?: ''pasclaw''; $c = $name === ''--catalog''; ' +
      '$cmd = array_merge([$b, ''__tool'', $name], $c ? ($args ? [$args] : []) : [''--args-stdin'']); ' +
      '$p = proc_open($cmd, [0 => [''pipe'', ''r''], 1 => [''pipe'', ''w''], 2 => [''pipe'', ''w'']], $pipes); ' +
      'if (!is_resource($p)) { throw new RuntimeException("tool $name: could not start $b"); } ' +
      'fwrite($pipes[0], $c ? '''' : (is_string($args) ? $args : json_encode(($args === null || $args === []) ? new stdClass() : $args))); ' +
      'fclose($pipes[0]); $out = stream_get_contents($pipes[1]); $err = stream_get_contents($pipes[2]); fclose($pipes[1]); fclose($pipes[2]); ' +
      'if (proc_close($p) !== 0) { throw new RuntimeException("tool $name: " . trim($err !== '''' ? $err : $out)); } ' +
      'return rtrim($out, "\n"); }'
  else if Lang = 'pascal' then
    { Pascal's is a unit (pasclaw_tool), not a line: PreparePascal }
    Result := ''
  else if (Lang = 'powershell') or (Lang = 'pwsh') then
    Result := 'function tool { $b = $env:PASCLAW_BIN; if (-not $b) { $b = ''pasclaw'' }; ' +
      'if ($args.Count -eq 2 -and $args[0] -ne ''--catalog'' -and -not ([string]$args[1]).StartsWith(''@'')) { ' +
      '$OutputEncoding = [System.Text.UTF8Encoding]::new($false); ' +
      '([string]$args[1]) | & $b __tool $args[0] --args-stdin ' +
      '} else { & $b __tool @args } }; $Error.Clear()'
  else
    (* No parameter-expansion braces here: the denylist rejects them in
       the model's own code, and the prologue should not be the one
       exception a reader has to know about. *)
    Result := 'tool() { local b="$PASCLAW_BIN"; [ -n "$b" ] || b=pasclaw; "$b" __tool "$@"; }';
end;

function ScriptEpilogue(const Lang: string): string;
begin
  if (Lang <> 'powershell') and (Lang <> 'pwsh') then Exit('');
  (* One statement on one line. The line numbers are the model's: the
     prologue shares the script's first line. *)
  Result :=
    '$__pcErrs = @($Error | Where-Object { $__pcE = $_; ' +
      '$__pcA = $null; ' +
      'if ($__pcE -is [System.Management.Automation.ErrorRecord] -and $__pcE.InvocationInfo -and ' +
        '$__pcE.InvocationInfo.BoundParameters -and $__pcE.InvocationInfo.BoundParameters.ContainsKey(''ErrorAction'')) ' +
        '{ $__pcA = [string]$__pcE.InvocationInfo.BoundParameters[''ErrorAction''] }; ' +
      '-not ((''SilentlyContinue'', ''Ignore'') -contains $__pcA) -and ' +
      '-not ($__pcE -is [System.Management.Automation.ErrorRecord] -and ' +
        '[string]$__pcE.FullyQualifiedErrorId -like ''NativeCommandError*'') }); ' +
    'if ($__pcErrs.Count -gt 0 -and -not ((''SilentlyContinue'', ''Ignore'', ''Stop'') -contains [string]$ErrorActionPreference)) { ' +
      '$__pcFirst = $__pcErrs[$__pcErrs.Count - 1]; $__pcAt = ''''; ' +
      'if ($__pcFirst -is [System.Management.Automation.ErrorRecord] -and $__pcFirst.InvocationInfo -and ' +
        '$__pcFirst.InvocationInfo.ScriptLineNumber -gt 0) ' +
        '{ $__pcAt = '' (the first on line '' + $__pcFirst.InvocationInfo.ScriptLineNumber + '')'' }; ' +
      'Write-Host (''execute_code: '' + $__pcErrs.Count + '' PowerShell error(s) were written'' + $__pcAt + ' +
        ''', and the script carried on after them (non-terminating errors), so this run ' +
        'reports exit 1. Errors you caught or expected count too: end the script with ' +
        'exit 0 when the run is fine, or set $ErrorActionPreference = ''''Stop'''' to stop ' +
        'at the first error.''); ' +
      'exit 1 }';
end;

function StartsText_(const S, P: string): Boolean;
begin
  Result := SameText(Copy(S, 1, Length(P)), P);
end;

(* Prefix in front of Code's first line, on that line -- or its second,
   when the first is a `#!` line, which stays alone on line 1. *)
function PrefixFirstLine(const Prefix, Code: string): string;
var
  P: Integer;
begin
  if Copy(Code, 1, 2) <> '#!' then Exit(Prefix + Code);
  P := Pos(#10, Code);
  if P = 0 then Exit(Code + #10 + Prefix);
  Result := Copy(Code, 1, P) + Prefix + Copy(Code, P + 1, MaxInt);
end;

function ScanIdentChar(C: Char): Boolean;
begin
  Result := CharInSet(C, ['a'..'z', 'A'..'Z', '0'..'9', '_', '$']) or (Ord(C) >= 128);
end;

{ S with position I blanked; a line break stays, so lines keep their numbers. }
procedure ScanBlank(var S: string; I: Integer);
begin
  if (I >= 1) and (I <= Length(S)) and not CharInSet(S[I], [#10, #13]) then S[I] := ' ';
end;

(* JavaScript with everything that is not code blanked out: comments, the
   inside of '...' and "..." strings (the quotes stay), the text of a
   template literal (the backticks stay, and so does the code inside its
   ${ } with the braces), and a regex literal, which is left as "...". What
   is left can be searched for a declaration, and its ( [ { counted. *)
function MaskJavaScript(const Code: string): string;
const
  BeforeRegex = ['(', ',', '=', ':', '[', '!', '&', '|', '?', '{', '}', ';',
                 '+', '-', '*', '%', '<', '>', '~', '^'];
  RegexWords: array[0..12] of string =
    ('return', 'typeof', 'instanceof', 'in', 'of', 'new', 'delete', 'void',
     'throw', 'case', 'do', 'else', 'yield');
var
  R, W: string;
  I, N, J, K, Depth, NT: Integer;
  Tpl: array of Integer;   (* the brace depth each open ${ goes back to its template at *)
  PrevSig, Q: Char;
  PrevWord: string;
  InTpl, IsRegex, InClass: Boolean;

  function Ch(P: Integer): Char;
  begin
    if (P >= 1) and (P <= N) then Result := R[P] else Result := #0;
  end;

begin
  R := Code;
  N := Length(R);
  I := 1;
  Depth := 0;
  NT := 0;
  SetLength(Tpl, 0);
  PrevSig := #0;
  PrevWord := '';
  InTpl := False;
  while I <= N do
  begin
    if InTpl then
    begin
      (* template text, up to its backtick or a ${ } *)
      if R[I] = '\' then begin ScanBlank(R, I); ScanBlank(R, I + 1); Inc(I, 2); end
      else if R[I] = '`' then
      begin
        InTpl := False; PrevSig := '`'; PrevWord := ''; Inc(I);
      end
      else if (R[I] = '$') and (Ch(I + 1) = '{') then
      begin
        ScanBlank(R, I);
        if NT >= Length(Tpl) then SetLength(Tpl, NT + 8);
        Tpl[NT] := Depth; Inc(NT);
        Inc(Depth);
        InTpl := False; PrevSig := '{'; PrevWord := '';
        Inc(I, 2);
      end
      else begin ScanBlank(R, I); Inc(I); end;
      Continue;
    end;
    Q := R[I];
    if CharInSet(Q, [' ', #9, #10, #13]) then begin Inc(I); Continue; end;
    if (Q = '/') and (Ch(I + 1) = '/') then
    begin
      while (I <= N) and not CharInSet(R[I], [#10, #13]) do begin ScanBlank(R, I); Inc(I); end;
      Continue;
    end;
    if (Q = '/') and (Ch(I + 1) = '*') then
    begin
      J := I + 2;
      while (J <= N) and not ((R[J] = '*') and (Ch(J + 1) = '/')) do Inc(J);
      if J > N then J := N else Inc(J);
      for K := I to J do ScanBlank(R, K);
      I := J + 1;
      Continue;
    end;
    if CharInSet(Q, ['''', '"']) then
    begin
      J := I + 1;
      while (J <= N) and (R[J] <> Q) and not CharInSet(R[J], [#10, #13]) do
      begin
        if R[J] = '\' then begin ScanBlank(R, J); Inc(J); end;
        ScanBlank(R, J);
        Inc(J);
      end;
      I := J + 1;
      PrevSig := '"'; PrevWord := '';
      Continue;
    end;
    if Q = '`' then
    begin
      InTpl := True;
      Inc(I);
      Continue;
    end;
    if Q = '/' then
    begin
      { a regex literal, or a division? By what stands in front of it. }
      IsRegex := (PrevSig = #0) or CharInSet(PrevSig, BeforeRegex);
      if (not IsRegex) and (PrevWord <> '') then
        for K := Low(RegexWords) to High(RegexWords) do
          if PrevWord = RegexWords[K] then IsRegex := True;
      if IsRegex then
      begin
        J := I + 1;
        InClass := False;
        while (J <= N) and not CharInSet(R[J], [#10, #13]) do
        begin
          if R[J] = '\' then begin ScanBlank(R, J); Inc(J); end
          else if R[J] = '[' then InClass := True
          else if R[J] = ']' then InClass := False
          else if (R[J] = '/') and not InClass then Break;
          ScanBlank(R, J);
          Inc(J);
        end;
        R[I] := '"';
        if (J <= N) and (R[J] = '/') then R[J] := '"';
        I := J + 1;
        { its flags }
        while (I <= N) and CharInSet(R[I], ['a'..'z']) do begin ScanBlank(R, I); Inc(I); end;
        PrevSig := '"'; PrevWord := '';
        Continue;
      end;
    end;
    if ScanIdentChar(Q) then
    begin
      J := I;
      while (J <= N) and ScanIdentChar(R[J]) do Inc(J);
      W := Copy(R, I, J - I);
      PrevWord := W;
      PrevSig := R[J - 1];
      I := J;
      Continue;
    end;
    if Q = '{' then Inc(Depth)
    else if Q = '}' then
    begin
      Dec(Depth);
      if (NT > 0) and (Depth = Tpl[NT - 1]) then
      begin
        (* the end of a ${ }: back in its template's text *)
        Dec(NT);
        InTpl := True;
      end;
    end;
    PrevSig := Q;
    PrevWord := '';
    Inc(I);
  end;
  Result := R;
end;

(* Does this JavaScript declare `tool` itself, at the top level? A function
   declaration (`function tool(`, async, a generator, exported), `class
   tool`, or `const` / `let` / `var tool`. Not the same words in a comment,
   a string, a template literal or a regex; not a function EXPRESSION
   (`x = function tool() ...`), a method or property called tool, a
   declaration inside a block or another function, or `function toolbox(`.
   Then ours is left out: beside a const, let or class it would be a
   redeclaration error, and after a function it would replace the script's. *)
function JavaScriptDeclaresTool(const Code: string): Boolean;
const
  Continues = ['=', '(', ',', ':', '?', '+', '-', '*', '/', '%', '!', '&', '|',
               '^', '~', '<', '>', '[', '.'];
var
  M, W: string;
  I, N, J, Depth: Integer;
  PrevSig: Char;
  NewLine, AtStatement: Boolean;

  function Ch(P: Integer): Char;
  begin
    if (P >= 1) and (P <= N) then Result := M[P] else Result := #0;
  end;

  procedure SkipSpace(var P: Integer);
  begin
    while (P <= N) and CharInSet(M[P], [' ', #9, #10, #13]) do Inc(P);
  end;

  { the identifier at P is exactly `tool`; P moves past it }
  function ToolAt(var P: Integer): Boolean;
  var
    E: Integer;
  begin
    E := P;
    while (E <= N) and ScanIdentChar(M[E]) do Inc(E);
    Result := Copy(M, P, E - P) = 'tool';
    P := E;
  end;

begin
  Result := False;
  M := MaskJavaScript(Code);
  N := Length(M);
  I := 1;
  Depth := 0;
  PrevSig := #0;
  NewLine := False;
  while I <= N do
  begin
    if CharInSet(M[I], [#10, #13]) then begin NewLine := True; Inc(I); Continue; end;
    if CharInSet(M[I], [' ', #9]) then begin Inc(I); Continue; end;
    if ScanIdentChar(M[I]) then
    begin
      J := I;
      while (J <= N) and ScanIdentChar(M[J]) do Inc(J);
      W := Copy(M, I, J - I);
      I := J;
      if Depth = 0 then
      begin
        { these stand in front of a declaration without changing what it is }
        if (W = 'export') or (W = 'default') or (W = 'async') then Continue;
        (* A statement starts here: nothing before it, a ; or a } before it,
           or it is on a new line after something that does not go on. *)
        AtStatement := (PrevSig = #0) or CharInSet(PrevSig, [';', '}']) or
                       (NewLine and not CharInSet(PrevSig, Continues));
        if (PrevSig <> '.') and
           ((W = 'const') or (W = 'let') or (W = 'var')) then
        begin
          SkipSpace(J);
          if ToolAt(J) then Exit(True);
        end
        else if AtStatement and (W = 'class') then
        begin
          SkipSpace(J);
          if ToolAt(J) then Exit(True);
        end
        else if AtStatement and (W = 'function') then
        begin
          SkipSpace(J);
          if Ch(J) = '*' then begin Inc(J); SkipSpace(J); end;
          if ToolAt(J) then
          begin
            SkipSpace(J);
            if Ch(J) = '(' then Exit(True);
          end;
        end;
      end;
      PrevSig := M[I - 1];
      NewLine := False;
      Continue;
    end;
    if CharInSet(M[I], ['{', '(', '[']) then Inc(Depth)
    else if CharInSet(M[I], ['}', ')', ']']) then Dec(Depth);
    PrevSig := M[I];
    NewLine := False;
    Inc(I);
  end;
end;

(* A PHP file with everything that is not PHP code blanked out: the HTML
   outside <?php ... ?>, comments, the inside of '...', "..." and `...`
   strings (the quotes stay) and heredocs and nowdocs whole. EndsInHtml:
   the file ends outside PHP -- what PHP itself would say, so a ?> inside a
   string or a block comment does not count, and one that ends a // or #
   comment does (PHP ends such a comment, and PHP mode, at a ?>). The
   opening tags are <?php and <?= ; the short <? is not taken for one. *)
function MaskPhp(const Code: string; out EndsInHtml: Boolean): string;
var
  R, Id: string;
  I, N, J, K, Nest: Integer;
  Q: Char;
  Html: Boolean;

  function Ch(P: Integer): Char;
  begin
    if (P >= 1) and (P <= N) then Result := R[P] else Result := #0;
  end;

  procedure BlankRange(A, B: Integer);
  var
    X: Integer;
  begin
    for X := A to B do ScanBlank(R, X);
  end;

begin
  R := Code;
  N := Length(R);
  I := 1;
  Html := True;
  while I <= N do
  begin
    if Html then
    begin
      if (R[I] = '<') and (Ch(I + 1) = '?') then
      begin
        if Ch(I + 2) = '=' then
        begin
          BlankRange(I, I + 2); Inc(I, 3); Html := False; Continue;
        end;
        if SameText(Copy(R, I + 2, 3), 'php') and
           ((I + 5 > N) or CharInSet(R[I + 5], [' ', #9, #10, #13])) then
        begin
          BlankRange(I, I + 4); Inc(I, 5); Html := False; Continue;
        end;
      end;
      ScanBlank(R, I);
      Inc(I);
      Continue;
    end;
    Q := R[I];
    if (Q = '?') and (Ch(I + 1) = '>') then
    begin
      BlankRange(I, I + 1); Inc(I, 2); Html := True; Continue;
    end;
    if ((Q = '/') and (Ch(I + 1) = '/')) or ((Q = '#') and (Ch(I + 1) <> '[')) then
    begin
      { to the end of the line -- or to a ?>, which is left for the test above }
      while (I <= N) and not CharInSet(R[I], [#10, #13]) and
            not ((R[I] = '?') and (Ch(I + 1) = '>')) do
      begin
        ScanBlank(R, I);
        Inc(I);
      end;
      Continue;
    end;
    if (Q = '/') and (Ch(I + 1) = '*') then
    begin
      J := I + 2;
      while (J <= N) and not ((R[J] = '*') and (Ch(J + 1) = '/')) do Inc(J);
      if J > N then J := N else Inc(J);
      BlankRange(I, J);
      I := J + 1;
      Continue;
    end;
    if CharInSet(Q, ['''', '"', '`']) then
    begin
      J := I + 1;
      while (J <= N) and (R[J] <> Q) do
      begin
        if R[J] = '\' then begin ScanBlank(R, J); Inc(J); end
        else if (Q <> '''') and (R[J] = '{') and (Ch(J + 1) = '$') then
        begin
          (* {$a["k"]}: an expression, which may hold quotes of its own *)
          Nest := 0;
          while J <= N do
          begin
            if R[J] = '{' then Inc(Nest)
            else if R[J] = '}' then
            begin
              Dec(Nest);
              if Nest = 0 then Break;
            end
            else if CharInSet(R[J], ['''', '"']) then
            begin
              K := J + 1;
              while (K <= N) and (R[K] <> R[J]) do
              begin
                if R[K] = '\' then Inc(K);
                Inc(K);
              end;
              BlankRange(J, K - 1);
              J := K;
            end;
            ScanBlank(R, J);
            Inc(J);
          end;
        end;
        ScanBlank(R, J);
        Inc(J);
      end;
      I := J + 1;
      Continue;
    end;
    if (Q = '<') and (Ch(I + 1) = '<') and (Ch(I + 2) = '<') then
    begin
      { a heredoc or a nowdoc: <<<ID, <<<"ID", <<<'ID' }
      J := I + 3;
      while CharInSet(Ch(J), [' ', #9]) do Inc(J);
      if CharInSet(Ch(J), ['''', '"']) then Inc(J);
      K := J;
      while (K <= N) and ScanIdentChar(R[K]) and (R[K] <> '$') do Inc(K);
      Id := Copy(R, J, K - J);
      if Id <> '' then
      begin
        { its end: a line that starts, after any indent, with the name }
        J := K;
        while J <= N do
        begin
          while (J <= N) and (R[J] <> #10) do Inc(J);
          if J > N then Break;
          Inc(J);
          K := J;
          while CharInSet(Ch(K), [' ', #9]) do Inc(K);
          if (Copy(R, K, Length(Id)) = Id) and not ScanIdentChar(Ch(K + Length(Id))) then
          begin
            J := K + Length(Id);
            Break;
          end;
        end;
        if J > N then J := N + 1;
        BlankRange(I, J - 1);
        I := J;
        Continue;
      end;
    end;
    Inc(I);
  end;
  EndsInHtml := Html;
  Result := R;
end;

(* Does this PHP declare a function `tool` itself? `function tool(` in PHP
   code -- any letter case, any nesting (a function declared inside another
   or in an if is global once that runs) -- but not a class's method, and
   not the same words in a comment, a string, a heredoc or the HTML outside
   the tags. Then ours is left out: two would be a redeclaration error. *)
function PhpDeclaresTool(const Masked: string): Boolean;
const
  MaxDepth = 255;
var
  M, W: string;
  I, N, J, Depth: Integer;
  InClassBody: array[0..MaxDepth] of Boolean;
  PendingClass: Boolean;

  procedure SkipSpace(var P: Integer);
  begin
    while (P <= N) and CharInSet(M[P], [' ', #9, #10, #13]) do Inc(P);
  end;

begin
  Result := False;
  M := LowerCase(Masked);
  N := Length(M);
  I := 1;
  Depth := 0;
  InClassBody[0] := False;
  PendingClass := False;
  while I <= N do
  begin
    if M[I] = '{' then
    begin
      Inc(Depth);
      if Depth <= MaxDepth then
        InClassBody[Depth] := PendingClass or InClassBody[Depth - 1];
      PendingClass := False;
      Inc(I);
    end
    else if M[I] = '}' then
    begin
      if Depth > 0 then Dec(Depth);
      Inc(I);
    end
    else if M[I] = ';' then
    begin
      PendingClass := False;   { Foo::class; and the like }
      Inc(I);
    end
    else if ScanIdentChar(M[I]) then
    begin
      J := I;
      while (J <= N) and ScanIdentChar(M[J]) do Inc(J);
      W := Copy(M, I, J - I);
      if ((W = 'class') or (W = 'interface') or (W = 'trait') or (W = 'enum')) and
         not ((I > 1) and (M[I - 1] = ':')) then
        PendingClass := True
      else if (W = 'function') and
              not ((Depth <= MaxDepth) and InClassBody[Depth]) and (Depth <= MaxDepth) then
      begin
        SkipSpace(J);
        if (J <= N) and (M[J] = '&') then begin Inc(J); SkipSpace(J); end;
        I := J;
        while (J <= N) and ScanIdentChar(M[J]) do Inc(J);
        if Copy(M, I, J - I) = 'tool' then
        begin
          SkipSpace(J);
          if (J <= N) and (M[J] = '(') then Exit(True);
        end;
      end;
      I := J;
    end
    else
      Inc(I);
  end;
end;

{ Code, then Helper on a line of its own after it. }
function AppendHelperLine(const Code, Helper: string): string;
begin
  Result := Code;
  if (Result <> '') and (Result[Length(Result)] <> #10) then Result := Result + #10;
  Result := Result + Helper + #10;
end;

function PythonRunnerSource(Route: TToolCallRoute): string;
begin
  Result :=
    '# Written by PasClaw: execute_code runs a Python script through this file'#10 +
    '# (python pasclaw_run.py <script>). It defines tool(), then runs the script'#10 +
    '# as __main__ under its own name, so a traceback shows the script''s lines.'#10 +
    ScriptPrologue('python', Route) + #10 +
    'def _pasclaw_run():'#10 +
    '    import sys'#10 +
    '    path = sys.argv[1]'#10 +
    '    del sys.argv[0]'#10 +
    '    g = globals()'#10 +
    '    del g[''_pasclaw_run'']'#10 +
    '    g[''__file__''] = path'#10 +
    '    with open(path, ''rb'') as f:'#10 +
    '        src = f.read()'#10 +
    '    try:'#10 +
    '        exec(compile(src, path, ''exec'', dont_inherit=True), g)'#10 +
    '    except SystemExit:'#10 +
    '        raise'#10 +
    '    except BaseException:'#10 +
    '        t, v, tb = sys.exc_info()'#10 +
    '        tb = tb.tb_next  # not this file''s frame'#10 +
    '        sys.excepthook(t, v.with_traceback(tb), tb)'#10 +
    '        sys.exit(1)'#10 +
    '_pasclaw_run()'#10;
end;

function PythonRunnerName(Route: TToolCallRoute): string;
begin
  { another file for the client's runner: see PascalUnitDir }
  if Route = tcrRpcClient then Result := 'pasclaw_run_rpc.py'
  else Result := 'pasclaw_run.py';
end;

function PythonRunnerPath(const ScriptPath: string; Route: TToolCallRoute): string;
var
  i: Integer;
begin
  { Either separator: under the Docker backend on Windows this is the
    container's path for a script written at a Windows one. }
  i := Length(ScriptPath);
  while (i > 0) and not CharInSet(ScriptPath[i], ['/', '\']) do Dec(i);
  Result := Copy(ScriptPath, 1, i) + PythonRunnerName(Route);
end;

(* PHP: the code needs its opening tag: when it has none, `<?php` goes in
   front of its first line, on that line (after a shebang, which stays on
   line 1). The helper goes after the last line -- PHP declares a file's
   top-level functions before it runs anything -- behind a new opening tag
   when the script ended in HTML mode. Nothing of the script moves. *)
function PreparePhp(const Code: string; Route: TToolCallRoute): string;
var
  First, P: Integer;
  Body, Rest, Masked, Helper: string;
  EndsInHtml: Boolean;
begin
  Body := Code;
  { where the script proper starts: after a shebang line }
  First := 1;
  if Copy(Body, 1, 2) = '#!' then
  begin
    P := Pos(#10, Body);
    if P = 0 then begin Body := Body + #10; P := Length(Body); end;
    First := P + 1;
  end;
  Rest := TrimLeft(Copy(Body, First, MaxInt));
  if not StartsText_(Rest, '<?php') then
    Insert('<?php ', Body, First);
  { read as PHP reads it: a ?> in a string is not the end of PHP mode }
  Masked := MaskPhp(Body, EndsInHtml);
  if PhpDeclaresTool(Masked) then Exit(Body);
  Helper := ScriptPrologue('php', Route);
  if EndsInHtml then Helper := '<?php ' + Helper;
  Result := AppendHelperLine(Body, Helper);
end;

(* Pascal through instantfpc: a whole program as it is (with
   {$mode objfpc}{$H+} first when it names no mode), or statements wrapped
   in a main block that uses SysUtils and Classes. `tool` comes from the
   pasclaw_tool unit, loaded with -Fa, so a program must not list it as
   well (fpc: duplicate identifier) -- taken out of a uses clause here. A
   shebang line is blanked. What is added goes in front of the first line,
   on that line, so fpc's (line,column) are the script's lines. *)
function PreparePascal(const Code: string): string;
var
  Lines: TStringList;
  i: Integer;
  T, Body: string;
  Full: Boolean;
begin
  Lines := TStringList.Create;
  try
    Lines.Text := Code;
    if (Lines.Count > 0) and (Copy(Lines[0], 1, 2) = '#!') then Lines[0] := '';
    Full := False;
    for i := 0 to Lines.Count - 1 do
    begin
      T := LowerCase(Trim(Lines[i]));
      if (Copy(T, 1, 8) = 'program ') or (T = 'end.') or
         ((Length(T) > 4) and (Copy(T, Length(T) - 3, 4) = 'end.') and
          CharInSet(T[Length(T) - 4], [' ', ';', #9])) then
        Full := True;
      { pasclaw_tool comes with -Fa }
      T := Lines[i];
      T := StringReplace(T, 'uses pasclaw_tool;', '', [rfIgnoreCase]);
      T := StringReplace(T, ', pasclaw_tool', '', [rfIgnoreCase]);
      T := StringReplace(T, ',pasclaw_tool', '', [rfIgnoreCase]);
      T := StringReplace(T, 'pasclaw_tool, ', '', [rfIgnoreCase]);
      T := StringReplace(T, 'pasclaw_tool,', '', [rfIgnoreCase]);
      Lines[i] := T;
    end;
    Lines.LineBreak := #10;
    Body := Lines.Text;
  finally
    Lines.Free;
  end;
  if Full then
  begin
    if Pos('{$mode', LowerCase(Body)) = 0 then
      Result := '{$mode objfpc}{$H+} ' + Body
    else
      Result := Body;
  end
  else
  begin
    while (Body <> '') and CharInSet(Body[Length(Body)], [#10, #13]) do
      SetLength(Body, Length(Body) - 1);
    Result := '{$mode objfpc}{$H+} uses SysUtils, Classes; begin ' +
              Body + #10 + 'end.' + #10;
  end;
end;

function PrepareScriptBody(const Lang, Code: string; Route: TToolCallRoute): string;
var
  Helper: string;
begin
  if Lang = 'php' then Exit(PreparePhp(Code, Route));
  if Lang = 'pascal' then Exit(PreparePascal(Code));
  { Python's `tool` is in the runner the script is started through. }
  if Lang = 'python' then Exit(Code);
  Helper := ScriptPrologue(Lang, Route);
  if Lang = 'node' then
  begin
    if JavaScriptDeclaresTool(Code) then Exit(Code);
    Exit(AppendHelperLine(Code, Helper));
  end;
  { bash and PowerShell define a function when its line runs: it has to
    come first, so it shares the script's first line. }
  Result := PrefixFirstLine(Helper + '; ', Code);
  (* A blank line first: a last line that ends in a backtick continues
     onto the next one, and would take the epilogue with it. *)
  if ScriptEpilogue(Lang) <> '' then
    Result := Result + #10#10 + ScriptEpilogue(Lang) + #10;
end;

function PascalToolUnitSource: string;
begin
  Result :=
    'unit pasclaw_tool;'#10 +
    '{ execute_code''s `tool` for Pascal scripts: calls one of the agent''s tools'#10 +
    '  through `pasclaw __tool <name> --args-stdin` and returns its result.'#10 +
    '  Written by PasClaw; loaded into every Pascal script (-Fa). }'#10 +
    '{$mode objfpc}{$H+}'#10 +
    'interface'#10 +
    'uses SysUtils, Classes, Process;'#10 +
    'type'#10 +
    '  EPasClawTool = class(Exception);'#10 +
    '{ Name: the tool; ArgsJSON: its arguments as a JSON object. Raises'#10 +
    '  EPasClawTool when the tool fails. tool(''--catalog'', ''<server>'') returns'#10 +
    '  the code-mode schemas. }'#10 +
    'function tool(const Name: string; const ArgsJSON: string = ''{}''): string;'#10 +
    'implementation'#10 +
    'function tool(const Name: string; const ArgsJSON: string): string;'#10 +
    'var'#10 +
    '  P: TProcess;'#10 +
    '  Bin, Err: string;'#10 +
    '  Buf: array[0..4095] of Byte;'#10 +
    '  N: LongInt;'#10 +
    '  O, E: TMemoryStream;'#10 +
    '  Busy: Boolean;'#10 +
    '  procedure Drain;'#10 +
    '  begin'#10 +
    '    while P.Output.NumBytesAvailable > 0 do'#10 +
    '    begin'#10 +
    '      N := P.Output.Read(Buf, SizeOf(Buf));'#10 +
    '      if N > 0 then begin O.WriteBuffer(Buf, N); Busy := True; end;'#10 +
    '    end;'#10 +
    '    while P.Stderr.NumBytesAvailable > 0 do'#10 +
    '    begin'#10 +
    '      N := P.Stderr.Read(Buf, SizeOf(Buf));'#10 +
    '      if N > 0 then begin E.WriteBuffer(Buf, N); Busy := True; end;'#10 +
    '    end;'#10 +
    '  end;'#10 +
    '  function Text(S: TMemoryStream): string;'#10 +
    '  begin'#10 +
    '    SetLength(Result, S.Size);'#10 +
    '    if S.Size > 0 then Move(S.Memory^, Result[1], S.Size);'#10 +
    '  end;'#10 +
    'begin'#10 +
    '  Bin := GetEnvironmentVariable(''PASCLAW_BIN'');'#10 +
    '  if Bin = '''' then Bin := ''pasclaw'';'#10 +
    '  P := TProcess.Create(nil);'#10 +
    '  O := TMemoryStream.Create;'#10 +
    '  E := TMemoryStream.Create;'#10 +
    '  try'#10 +
    '    P.Executable := Bin;'#10 +
    '    P.Parameters.Add(''__tool'');'#10 +
    '    P.Parameters.Add(Name);'#10 +
    '    if Name = ''--catalog'' then'#10 +
    '    begin'#10 +
    '      if (ArgsJSON <> '''') and (ArgsJSON <> ''{}'') then P.Parameters.Add(ArgsJSON);'#10 +
    '    end'#10 +
    '    else'#10 +
    '      P.Parameters.Add(''--args-stdin'');'#10 +
    '    P.Options := [poUsePipes];'#10 +
    '    try'#10 +
    '      P.Execute;'#10 +
    '    except'#10 +
    '      on X: Exception do'#10 +
    '        raise EPasClawTool.Create(''tool '' + Name + '': could not start '' + Bin + '': '' + X.Message);'#10 +
    '    end;'#10 +
    '    if (Name <> ''--catalog'') and (ArgsJSON <> '''') then'#10 +
    '      P.Input.WriteBuffer(ArgsJSON[1], Length(ArgsJSON));'#10 +
    '    P.CloseInput;'#10 +
    '    repeat'#10 +
    '      Busy := False;'#10 +
    '      Drain;'#10 +
    '      if not Busy then Sleep(2);'#10 +
    '    until not P.Running;'#10 +
    '    Drain;'#10 +
    '    Result := Text(O);'#10 +
    '    while (Result <> '''') and (Result[Length(Result)] in [#10, #13]) do'#10 +
    '      SetLength(Result, Length(Result) - 1);'#10 +
    '    if P.ExitCode <> 0 then'#10 +
    '    begin'#10 +
    '      Err := Trim(Text(E));'#10 +
    '      if Err = '''' then Err := Result;'#10 +
    '      raise EPasClawTool.Create(''tool '' + Name + '': '' + Err);'#10 +
    '    end;'#10 +
    '  finally'#10 +
    '    E.Free;'#10 +
    '    O.Free;'#10 +
    '    P.Free;'#10 +
    '  end;'#10 +
    'end;'#10 +
    'end.'#10;
end;

{ Write pasclaw_tool.pas where -Fu points, unless it is there already. }
function EnsurePascalToolUnit(Route: TToolCallRoute; out ErrMsg: string): Boolean;
var
  P, Want: string;
begin
  ErrMsg := '';
  Result := True;
  if Route = tcrRpcClient then Want := PascalToolClientUnitSource
  else Want := PascalToolUnitSource;
  P := JoinPath(PascalUnitDir(Route), 'pasclaw_tool.pas');
  try
    ForceDirectories(PascalUnitDir(Route));
    ForceDirectories(PascalCacheDir);
    if FileExists(P) and (ReadFileText(P) = Want) then Exit;
    WriteFileText(P, Want);
  except
    on E: Exception do
    begin
      ErrMsg := 'execute_code: could not write the Pascal tool unit: ' + E.Message;
      Result := False;
    end;
  end;
end;

{ Write the Python runner beside the scripts, unless it is there already. }
function EnsurePythonRunner(Route: TToolCallRoute; out ErrMsg: string): Boolean;
var
  Dir, P, Want: string;
begin
  ErrMsg := '';
  Result := True;
  Want := PythonRunnerSource(Route);
  Dir := ExpandFileName(JoinPath(GetHome, 'tmp'));
  P := JoinPath(Dir, PythonRunnerName(Route));
  try
    ForceDirectories(Dir);
    if FileExists(P) and (ReadFileText(P) = Want) then Exit;
    { Atomic: another script may be starting through it right now. }
    WriteFileTextAtomic(P, Want);
  except
    on E: Exception do
    begin
      ErrMsg := 'execute_code: could not write the Python runner: ' + E.Message;
      Result := False;
    end;
  end;
end;

{ Write the bash client beside the scripts, unless it is there already. }
function EnsureBashToolClient(out ErrMsg: string): Boolean;
var
  P, Want: string;
begin
  ErrMsg := '';
  Result := True;
  Want := BashToolClientSource;
  P := BashToolClientHostPath;
  try
    ForceDirectories(ExtractFilePath(P));
    if FileExists(P) and (ReadFileText(P) = Want) then Exit;
    WriteFileTextAtomic(P, Want);
  except
    on E: Exception do
    begin
      ErrMsg := 'execute_code: could not write the bash tool client: ' + E.Message;
      Result := False;
    end;
  end;
end;

function OwnExecutablePath: string;
begin
  if ExecuteCodeToolBin <> '' then Exit(ExpandFileName(ExecuteCodeToolBin));
  Result := ExpandFileName(ParamStr(0));
end;

function MakeTempScript(const Lang, Code: string; Route: TToolCallRoute;
                       out Path: string; out ErrMsg: string): Boolean;
{ Materialise the model's script body to disk under
  $PASCLAW_HOME/tmp/exec-<unique>.<ext>, with the `tool` prologue in
  front. Caller is responsible for deleting it; we do that in the finally
  block of Tool_ExecuteCode. }
var
  Dir: string;
  Sl: TStringList;
begin
  Result := False;
  Path   := '';
  ErrMsg := '';
  { Absolute: the script now starts in the workspace, so a relative
    PASCLAW_HOME would leave the shell looking for it in the wrong place. }
  Dir := ExpandFileName(JoinPath(GetHome, 'tmp'));
  if not DirectoryExists(Dir) then
    if not ForceDirectories(Dir) then
    begin
      ErrMsg := 'execute_code: failed to create temp dir ' + Dir;
      Exit;
    end;
  { MilliSecondsBetween(Now, 1970-01-01) + Random gives enough
    uniqueness for a single-process tool that runs sequentially.
    No locking needed because the registry serialises tool
    dispatch. Same pattern as PasClaw.Skills.GitHub.UniqueSuffix;
    avoids the FPC-only GetTickCount64 that Delphi dcc64 refuses
    to resolve. }
  Path := JoinPath(Dir,
                   Format('exec-%d-%d%s',
                          [Int64(MilliSecondsBetween(Now, EncodeDate(1970, 1, 1))),
                           Random(1000000),
                           ScriptExtension(Lang)]));
  Sl := TStringList.Create;
  try
    { LF line endings, always. TStringList.SaveToFile defaults to the host
      line ending -- CRLF on Windows -- but with the docker backend the
      script runs in a Linux container where bash treats the trailing \r as
      part of the last token ("ls -la\r" -> "invalid option", "-maxdepth
      2\r" -> "not a positive integer"). LF is correct for bash and
      accepted by PowerShell, so force it unconditionally. }
    Sl.LineBreak := #10;
    Sl.Text := PrepareScriptBody(Lang, Code, Route);
    try
      { Model-authored source can hold non-ASCII in strings and comments;
        interpreters read UTF-8. Sl.Text honours the LF LineBreak above. }
      WriteFileText(Path, Sl.Text);
    except
      on E: Exception do
      begin
        ErrMsg := 'execute_code: failed writing script: ' + E.Message;
        Exit;
      end;
    end;
  finally
    Sl.Free;
  end;
  Result := True;
end;

function ForeignScriptLanguage(const Code: string): string;
(* A score, not one look: the first line that counts must be one of the
   language's own and at least two lines must be, so a bash script that
   happens to start with ImageMagick's `import` is left alone. Every test
   is on how a line STARTS: a shell line that writes or greps code
   (echo 'const fs = require("fs");' > app.js) starts with its command,
   and is the shell's. (Codex P2 on PR #720: require( matched anywhere.)

   The two `import`s are told apart: JavaScript's names a module in quotes
   (`import fs from 'node:fs';`, `import {a} from "x"`, `import './x.js';`),
   Python's never does (`import os`, `import os.path as p`) -- an ES-module
   script read as Python was refused under a node default (Codex P2 on
   #763). PHP opens with its tag; Pascal starts with `program`, `uses`,
   `begin` or a compiler directive and ends `end.`. *)
var
  Lines: TStringList;
  I, Seen, Py, Js, Pas: Integer;
  L, LL: string;
  FirstPy, FirstJs, FirstPas: Boolean;

  function StartsWith(const S, P: string): Boolean;
  begin
    Result := Copy(S, 1, Length(P)) = P;
  end;

  function EndsWith(const S, P: string): Boolean;
  begin
    Result := (Length(S) >= Length(P)) and (Copy(S, Length(S) - Length(P) + 1, Length(P)) = P);
  end;

  function IsIdentStart(const S: string; At: Integer): Boolean;
  begin
    Result := (At <= Length(S)) and CharInSet(S[At], ['a'..'z', 'A'..'Z', '_']);
  end;

  function HasQuote(const S: string): Boolean;
  begin
    Result := (Pos('''', S) > 0) or (Pos('"', S) > 0) or (Pos('`', S) > 0);
  end;

  function JsImport(const S: string): Boolean;
  begin
    Result := StartsWith(S, 'import ') and
      ((Pos(' from ''', S) + Pos(' from "', S) > 0) or
       StartsWith(S, 'import ''') or StartsWith(S, 'import "') or
       StartsWith(S, 'import {') or StartsWith(S, 'import * as '));
  end;

  function PyLine(const S: string): Boolean;
  begin
    Result := (StartsWith(S, 'import ') and IsIdentStart(S, 8) and (Pos(' -', S) = 0) and
               not HasQuote(S) and (Pos(';', S) = 0) and (Pos('{', S) = 0)) or
              (StartsWith(S, 'from ') and (Pos(' import ', S) > 0) and not HasQuote(S)) or
              ((StartsWith(S, 'def ') or StartsWith(S, 'class ')) and
               (S[Length(S)] = ':')) or
              StartsWith(S, 'if __name__') or StartsWith(S, 'print(') or
              StartsWith(S, 'with open(');
  end;

  function JsLine(const S: string): Boolean;
  begin
    Result := ((StartsWith(S, 'const ') or StartsWith(S, 'let ') or StartsWith(S, 'var ')) and
               (Pos(' = ', S) > 0)) or
              StartsWith(S, 'console.log(') or StartsWith(S, '''use strict''') or
              StartsWith(S, '"use strict"') or StartsWith(S, 'require(') or
              JsImport(S);
  end;

  { S is lower-cased. }
  function PasLine(const S: string): Boolean;
  begin
    Result := (StartsWith(S, 'program ') and EndsWith(S, ';')) or
              (StartsWith(S, 'uses ') and EndsWith(S, ';')) or
              (S = 'begin') or (S = 'end.') or (S = 'var') or
              StartsWith(S, '{$') or
              StartsWith(S, 'writeln(') or StartsWith(S, 'writeln;') or
              ((StartsWith(S, 'procedure ') or StartsWith(S, 'function ')) and
               EndsWith(S, ';') and (Pos('{', S) = 0));
  end;

begin
  Result := '';
  Lines := TStringList.Create;
  try
    Lines.Text := Code;
    Seen := 0; Py := 0; Js := 0; Pas := 0;
    FirstPy := False; FirstJs := False; FirstPas := False;
    for I := 0 to Lines.Count - 1 do
    begin
      L := Trim(Lines[I]);
      if L = '' then Continue;
      LL := LowerCase(L);
      if (Seen = 0) and StartsWith(L, '#!') then
      begin
        if Pos('python', L) > 0 then Exit('Python');
        if Pos('node', L) > 0 then Exit('JavaScript');
        if Pos('php', L) > 0 then Exit('PHP');
        if (Pos('instantfpc', L) > 0) or (Pos('ifpc', L) > 0) then Exit('Pascal');
        Exit;   { a shell's own shebang }
      end;
      if (Seen = 0) and StartsWith(LL, '<?php') then Exit('PHP');
      if StartsWith(L, '#') or StartsWith(L, '//') then Continue;
      { A Pascal comment line -- a brace comment or a (* *) one -- not a
        shell brace group, which holds a ';'. }
      if (StartsWith(L, '{ ') and EndsWith(L, '}') and (Pos(';', L) = 0)) or
         StartsWith(L, '(*') then Continue;
      if JsLine(L) then
      begin
        Inc(Js);
        if Seen = 0 then FirstJs := True;
      end
      else if PyLine(L) then
      begin
        Inc(Py);
        if Seen = 0 then FirstPy := True;
      end
      else if PasLine(LL) then
      begin
        Inc(Pas);
        if Seen = 0 then FirstPas := True;
      end;
      Inc(Seen);
      if Seen >= 30 then Break;
    end;
  finally
    Lines.Free;
  end;
  if FirstPy and (Py >= 2) then Result := 'Python'
  else if FirstJs and (Js >= 2) then Result := 'JavaScript'
  else if FirstPas and (Pas >= 2) then Result := 'Pascal';
end;

function ForeignCodeLang(const Foreign: string): string;
begin
  if Foreign = 'Python' then Result := 'python'
  else if Foreign = 'JavaScript' then Result := 'node'
  else if Foreign = 'PHP' then Result := 'php'
  else if Foreign = 'Pascal' then Result := 'pascal'
  else Result := '';
end;

(* Did python3 start in the active backend? Asked only after a python run
   there exited 127 with "not found": that is the shell's "python3: not
   found", or the script's own -- a subprocess it ran that is missing,
   sys.exit(127) -- and only a probe tells them apart (Codex P2 on #780).
   `python3 -c "print(1)"` must print 1. *)
function BackendPythonStarts: Boolean;
var
  Out_: string;
  Code: Integer;
begin
  try
    Code := RunOneShotWithEnvViaBackend(GetCurrentSessionId, 'python3 -c "print(1)"', '',
                                        nil, Out_);
  except
    Code := -1;
    Out_ := '';
  end;
  Result := (Code = 0) and (Trim(Out_) = '1');
end;

var
  { The backend (Name|Describe) whose container was asked whether this
    executable starts there, and the answer. One process, one answer per
    backend and image; an unanswered probe is asked again. }
  GBinProbeKey: Cardinal = 0;      { a hash: two calls may ask at once }
  GBinProbeRuns: Boolean = False;

function BackendKeyHash(const S: string): Cardinal;
var
  i: Integer;
begin
  Result := 2166136261;
  for i := 1 to Length(S) do
    Result := Cardinal((Result xor Cardinal(Ord(S[i]) and $FF)) * 16777619);
  if Result = 0 then Result := 1;
end;

(* Does this executable start in the active backend's container? It is run
   there with ToolClientProbeEnv set, and answers with one line before it
   does anything else (PasClaw.Tools.ToolClient). 126 or 127 (not there,
   not Linux's, another architecture, a libc it cannot load) is a no.
   Anything else -- the backend did not answer -- is no for this call only. *)
function HostBinaryRunsInBackend: Boolean;
var
  B: IShellBackend;
  Bin, Out_, Verdict: string;
  Key: Cardinal;
  Code: Integer;
  Env: TStringList;
begin
  Result := False;
  B := GetActiveShellBackend;
  if (B = nil) or ShellBackendIsLocal then Exit(True);
  Key := BackendKeyHash(B.Name + '|' + B.Describe);
  if GBinProbeKey = Key then Exit(GBinProbeRuns);
  Bin := HostToContainerPathViaBackend(OwnExecutablePath);
  Env := TStringList.Create;
  try
    Env.Add(ToolClientProbeEnv + '=1');
    try
      Code := RunOneShotWithEnvViaBackend(GetCurrentSessionId,
                '"' + StringReplace(Bin, '"', '\"', [rfReplaceAll]) + '"', '', Env, Out_);
    except
      Exit;
    end;
  finally
    Env.Free;
  end;
  if (Code = 0) and (Pos(ToolClientProbeAnswer, Out_) > 0) then Result := True
  else if (Code <> 126) and (Code <> 127) then Exit;
  GBinProbeRuns := Result;
  GBinProbeKey := Key;
  if Result then Verdict := 'starts' else Verdict := 'does not start';
  LogDebug('execute_code: this executable %s in the %s shell backend (exit %d)',
           [Verdict, B.Name, Code]);
end;

function ExecuteCodeToolCallRoute: TToolCallRoute;
var
  Want: string;
begin
  Want := LowerCase(Trim(ExecuteCodeToolRoute));
  if Want = '' then
    Want := LowerCase(Trim(SysUtils.GetEnvironmentVariable('PASCLAW_TOOL_ROUTE')));
  if Want = 'client' then Exit(tcrRpcClient);
  if Want = 'binary' then Exit(tcrHostBinary);
  if ShellBackendIsLocal then Exit(tcrHostBinary);
  { Asked only where it can be yes: a Linux executable. }
  Result := DecideToolCallRoute(ToolClientHostOS, False,
              (ToolClientHostOS = 'linux') and HostBinaryRunsInBackend);
end;

function ShellScriptLanguage(const Code: string): string;
(* Precision over recall: a Python script run as a shell does damage a
   refusal would not, so anything that might be Python is left to Python,
   and a line counts only by how it STARTS. *)
const
  { Commands bash and PowerShell (by its aliases, or the `tool` function
    both prologues define) both run. }
  Common: array[0..17] of string =
    ('echo', 'ls', 'cd', 'cat', 'pwd', 'rm', 'cp', 'mv', 'mkdir', 'sleep',
     'curl', 'wget', 'tool', 'git', 'npm', 'npx', 'pip', 'dir');
  { Commands and words only bash (or a Unix tool from it) runs. }
  BashOnly: array[0..47] of string =
    ('export', 'grep', 'egrep', 'sed', 'awk', 'find', 'touch', 'chmod',
     'chown', 'tar', 'unzip', 'zip', 'head', 'tail', 'wc', 'uniq', 'cut',
     'tr', 'xargs', 'apt', 'apt-get', 'sudo', 'source', 'set', 'unset',
     'which', 'du', 'df', 'ln', 'basename', 'dirname', 'shopt', 'trap',
     'jq', 'sh', 'bash', 'then', 'fi', 'do', 'done', 'esac', 'pip3',
     'make', 'docker', 'uname', 'whoami', 'printf', 'chdir');
  { Alone on a line, still a command, never a Python statement. }
  Bare: array[0..9] of string =
    ('ls', 'pwd', 'whoami', 'uname', 'df', 'then', 'fi', 'do', 'done', 'esac');
  { Cmdlet verbs (Verb-Noun). }
  { What a pipe feeds: `<command> <args> | <one of these>` is a shell line. }
  Filters: array[0..13] of string =
    ('grep', 'egrep', 'sed', 'awk', 'head', 'tail', 'wc', 'uniq', 'cut',
     'tr', 'xargs', 'jq', 'sort', 'tee');
  Verbs: array[0..38] of string =
    ('Get', 'Set', 'New', 'Remove', 'Write', 'Read', 'Test', 'Invoke', 'Start',
     'Stop', 'Out', 'Select', 'Where', 'ForEach', 'Sort', 'Measure', 'Import',
     'Export', 'ConvertTo', 'ConvertFrom', 'Copy', 'Move', 'Rename', 'Add',
     'Clear', 'Format', 'Join', 'Split', 'Resolve', 'Push', 'Pop', 'Expand',
     'Compress', 'Wait', 'Update', 'Enable', 'Disable', 'Restart', 'Group');
var
  Lines: TStringList;
  I, Seen, Stmts, J: Integer;
  L, Tok, Rest: string;
  Ps, Sh, Both: Boolean;

  function StartsWith(const S, P: string): Boolean;
  begin
    Result := Copy(S, 1, Length(P)) = P;
  end;

  function InList(const W: string; const A: array of string): Boolean;
  var
    K: Integer;
  begin
    Result := False;
    for K := 0 to High(A) do
      if A[K] = W then Exit(True);
  end;

  function IsIdent(const S: string): Boolean;
  var
    K: Integer;
  begin
    Result := (S <> '') and CharInSet(S[1], ['a'..'z', 'A'..'Z', '_']);
    if Result then
      for K := 2 to Length(S) do
        if not CharInSet(S[K], ['a'..'z', 'A'..'Z', '0'..'9', '_', '.']) then Exit(False);
  end;

  (* Python, by how the line starts: a statement keyword, a call of print,
     a block opener (ends in ':'), a decorator, a docstring, or an
     assignment `name = ...` / `name += ...` / `a.b[0] = ...` (a shell
     cannot put spaces round its `=`). *)
  function PyLine(const S: string): Boolean;
  var
    K: Integer;
    Head: string;
  begin
    Result := StartsWith(S, 'import ') or StartsWith(S, 'from ') or
      StartsWith(S, 'def ') or StartsWith(S, 'class ') or StartsWith(S, 'async ') or
      StartsWith(S, 'print(') or StartsWith(S, 'if __name__') or
      StartsWith(S, 'with ') or StartsWith(S, 'try:') or StartsWith(S, 'elif ') or
      StartsWith(S, 'except') or StartsWith(S, 'return') or StartsWith(S, 'raise ') or
      StartsWith(S, 'assert ') or StartsWith(S, 'lambda') or StartsWith(S, 'yield') or
      StartsWith(S, '@') or StartsWith(S, '"""') or StartsWith(S, '''''''') or
      (S[Length(S)] = ':');
    if Result then Exit;
    K := Pos(' = ', S);
    if K = 0 then K := Pos(' += ', S);
    if K = 0 then K := Pos(' -= ', S);
    if K > 1 then
    begin
      Head := Copy(S, 1, K - 1);
      { a[0] = ..., d["k"] = ..., a, b = ... }
      if Pos('[', Head) > 0 then Head := Copy(Head, 1, Pos('[', Head) - 1);
      if Pos(',', Head) > 0 then Head := Trim(Copy(Head, 1, Pos(',', Head) - 1));
      Result := IsIdent(Head);
    end;
  end;

  (* The command word followed by an argument, not by Python's operators
     or a call: `cd src`, `ls -la`, `echo "hi"` -- not `cat(x)`,
     `ls - la`, `ls.sort()`. *)
  function CommandArgs(const R: string): Boolean;
  var
    A: string;
  begin
    Result := False;
    if (R = '') or (R[1] <> ' ') then Exit;
    A := TrimLeft(R);
    if A = '' then Exit;
    if StartsWith(A, './') or StartsWith(A, '../') or StartsWith(A, '~') then Exit(True);
    if (A[1] = '/') and (Length(A) > 1) and CharInSet(A[2], ['a'..'z', 'A'..'Z', '_']) then
      Exit(True);
    if CharInSet(A[1], ['=', '(', '.', '[', ',', ':', '+', '*', '/', '%', '<',
                        '>', '!', '&', '|', '^', '@']) then Exit;
    if (A[1] = '-') and ((Length(A) = 1) or CharInSet(A[2], [' ', '='])) then Exit;
    if StartsWith(A, 'in ') or StartsWith(A, 'and ') or StartsWith(A, 'or ') or
       StartsWith(A, 'is ') or StartsWith(A, 'not ') or StartsWith(A, 'if ') or
       StartsWith(A, 'for ') or StartsWith(A, 'else ') then Exit;
    Result := True;
  end;

  (* `set -e`, `set -euo pipefail`, `set -o errexit -o nounset`, `set +x`:
     the word set, then only option words. Python's `set - e` has spaces
     round its operator, and nothing a program starts with. *)
  function SetOptions(const S: string): Boolean;
  var
    K: Integer;
  begin
    Result := False;
    if not (StartsWith(S, 'set -') or StartsWith(S, 'set +')) then Exit;
    if (Length(S) < 6) or not CharInSet(S[6], ['a'..'z', 'A'..'Z']) then Exit;
    for K := 5 to Length(S) do
      if not CharInSet(S[K], ['a'..'z', 'A'..'Z', ' ', '-', '+']) then Exit;
    Result := True;
  end;

  { a plain command word: lower-case letters, digits, - and _ }
  function CommandWord(const S: string): Boolean;
  var
    K: Integer;
  begin
    Result := (S <> '') and CharInSet(S[1], ['a'..'z']);
    if Result then
      for K := 2 to Length(S) do
        if not CharInSet(S[K], ['a'..'z', '0'..'9', '-', '_']) then Exit(False);
  end;

  { ` | <filter>` at the end of S or before a space. }
  function PipedToFilter(const S: string): Boolean;
  var
    K, E: Integer;
    R: string;
  begin
    Result := False;
    R := S;
    repeat
      K := Pos(' | ', R);
      if K = 0 then Exit;
      R := TrimLeft(Copy(R, K + 3, MaxInt));
      E := 1;
      while (E <= Length(R)) and (R[E] <> ' ') do Inc(E);
      if InList(Copy(R, 1, E - 1), Filters) then Exit(True);
    until False;
  end;

  function Cmdlet(const T: string): Boolean;
  var
    D: Integer;
  begin
    D := Pos('-', T);
    Result := (D > 1) and (D < Length(T)) and InList(Copy(T, 1, D - 1), Verbs) and
              CharInSet(T[D + 1], ['A'..'Z']);
  end;

begin
  Result := '';
  Ps := False; Sh := False; Both := False;
  Lines := TStringList.Create;
  try
    Lines.Text := Code;
    Seen := 0;
    Stmts := 0;
    for I := 0 to Lines.Count - 1 do
    begin
      L := Trim(Lines[I]);
      if L = '' then Continue;
      if (Seen = 0) and StartsWith(L, '#!') then
      begin
        if (Pos('pwsh', L) > 0) or (Pos('powershell', LowerCase(L)) > 0) then Exit('powershell');
        if (Pos('python', L) > 0) or (Pos('node', L) > 0) or (Pos('php', L) > 0) or
           (Pos('fpc', L) > 0) then Exit;
        if Pos('sh', L) > 0 then Exit('bash');
        Exit;
      end;
      Inc(Seen);
      if Seen > 40 then Break;
      if StartsWith(L, '#') or StartsWith(L, '<#') then Continue;
      Inc(Stmts);
      { The script's first statement sets shell options: a shell script,
        whatever its later lines look like. }
      if (Stmts = 1) and SetOptions(L) then Exit('bash');
      if PyLine(L) then Exit('');
      { the first word, up to a space or ; }
      J := 1;
      while (J <= Length(L)) and not CharInSet(L[J], [' ', #9, ';']) do Inc(J);
      Tok := Copy(L, 1, J - 1);
      Rest := StringReplace(Copy(L, J, MaxInt), #9, ' ', [rfReplaceAll]);
      if (L[1] = '$') and (Length(L) > 1) and CharInSet(L[2], ['a'..'z', 'A'..'Z', '_', '{']) then
      begin
        { $x = 1, $env:PATH, $files | ..., $x.Count -- not bash's $HOME/bin/x }
        if (Pos(' = ', L) > 0) or StartsWith(LowerCase(L), '$env:') or
           (Pos(' | ', L) > 0) or (Pos('.', Tok) > 0) then Ps := True;
      end
      else if Cmdlet(Tok) or StartsWith(LowerCase(L), 'param(') or
              StartsWith(L, '[CmdletBinding') or StartsWith(LowerCase(L), 'foreach (') then
        Ps := True
      else if StartsWith(L, 'if [') or StartsWith(L, 'while [') or
              (StartsWith(L, 'for ') and (Pos('; do', L) > 0)) or
              (StartsWith(L, 'case ') and (Copy(L, Length(L) - 2, 3) = ' in')) or
              ((Pos('() {', L) > 1) and IsIdent(Copy(L, 1, Pos('() {', L) - 1))) then
        Sh := True
      else if CommandWord(Tok) and CommandArgs(Rest) and PipedToFilter(Rest) then
        Sh := True
      else if (Rest = '') and InList(Tok, Bare) then
      begin
        if InList(Tok, BashOnly) then Sh := True else Both := True;
      end
      else if InList(Tok, BashOnly) and CommandArgs(Rest) then
        Sh := True
      else if InList(Tok, Common) and CommandArgs(Rest) then
        Both := True
      else if StartsWith(L, './') then
        Both := True;
    end;
  finally
    Lines.Free;
  end;
  if Ps then Result := 'powershell'
  else if Sh then Result := 'bash'
  else if Both then Result := ShellAutoCodeLang;
end;

function WrongLanguageNote(const RanAs, Why, Code, Output, Others: string): string;
var
  Parse: Boolean;
  P, Q, I: Integer;
  Name, L: string;
  Lines: TStringList;
begin
  Result := '';
  Parse := False;
  if RanAs = 'python' then
  begin
    Parse := (Pos('SyntaxError:', Output) > 0) or (Pos('IndentationError:', Output) > 0) or
             (Pos('TabError:', Output) > 0);
    if not Parse then
    begin
      { NameError: name 'sort' is not defined -- and `sort` is how a line
        of the script starts, as a command would. }
      P := Pos('NameError: name ''', Output);
      if P > 0 then
      begin
        P := P + Length('NameError: name ''');
        Q := P;
        while (Q <= Length(Output)) and (Output[Q] <> '''') do Inc(Q);
        Name := Copy(Output, P, Q - P);
        Lines := TStringList.Create;
        try
          Lines.Text := Code;
          for I := 0 to Lines.Count - 1 do
          begin
            L := Trim(Lines[I]);
            if (Name <> '') and (Copy(L, 1, Length(Name)) = Name) and
               ((Length(L) = Length(Name)) or CharInSet(L[Length(Name) + 1], [' ', #9])) then
            begin
              Parse := True;
              Break;
            end;
          end;
        finally
          Lines.Free;
        end;
      end;
    end;
  end
  else if RanAs = 'bash' then
    Parse := Pos('syntax error', Output) > 0
  else if RanAs = 'powershell' then
    Parse := (Pos('ParserError', Output) > 0) or (Pos('ParseException', Output) > 0)
  else if RanAs = 'node' then
    Parse := Pos('SyntaxError:', Output) > 0
  else if RanAs = 'php' then
    Parse := (Pos('Parse error:', Output) > 0) or (Pos('syntax error', Output) > 0)
  else if RanAs = 'pascal' then
    Parse := (Pos('Syntax error', Output) > 0) or (Pos('Illegal expression', Output) > 0);
  if not Parse then Exit;
  Result := 'no "lang" was given, so this ran as ' + RanAs + ' (' + Why + '), and it ' +
    'does not read as ' + RanAs + '. If the script is in another language, call ' +
    'execute_code again with "lang" set';
  if (RanAs = 'python') and (Pos('bash', Others) > 0) then
    Result := Result + ' ("lang":"bash" for a shell script)';
  Result := Result + '. Languages that run here: ' + Others + '.';
end;

function Tool_ExecuteCodeImpl(Registry: TToolRegistry;
                              const ArgsJSON: string;
                              out ErrMsg: string): string;
{ The real handler. Takes the registry explicitly so the wrapper
  (TExecuteCodeRunner.Execute or the registry-less Tool_ExecuteCode
  legacy entry) can hand in the right one. Registry-aware lets
  per-call RPC servers bind to the correct registry, satisfying
  Codex P1 (subagent allowlist enforcement).

  Per-call RPC server lifecycle is the second half of the
  Codex-P2 fix: each invocation gets its own server, on its own
  kernel-allocated port, with its own info file, and tells the
  spawned script where to find it via the PASCLAW_TOOL_RPC_INFO
  env var. No global state means two concurrent execute_codes
  (parent + subagent, or two parallel tool calls) can't trample
  each other's bindings. }
var
  Lang, Code, ResolvedLang, ScriptPath, RunScriptPath, Reason, WorkDir, Cmd, Out_: string;
  Foreign, ShellLang, ShellNote: string;
  AutoPython: Boolean;
  Interp: string;
  Explicit, FallbackNote, FLang, Ext, WhyLang, LangNote: string;
  Argv: TStringArray;
  ExitCode, i: Integer;
  Server: TToolRPCServer;
  ExtraEnv: TStringList;
  InfoPath: string;
  Disp: IToolDispatcher;
  Run: TExecuteCodeRun;
  Hook: TExecuteCodeRunHook;
  Outcome: TShellRunOutcome;
  Route: TToolCallRoute;
begin
  ErrMsg := '';
  Result := '';
  { Capture the loop's gated dispatcher NOW, on the thread the loop is
    dispatching this call on -- the RPC server's threads cannot see the
    loop's threadvar context. nil outside a loop (tests), in which case
    the server falls back to Registry.RunTool as before. }
  Disp := nil;
  if Assigned(GCaptureDispatcher) then Disp := GCaptureDispatcher();

  if not ParseStringArg(ArgsJSON, 'code', Code) then
  begin
    ErrMsg := 'missing required argument: code';
    Exit;
  end;
  Lang         := ParseStringArgOptional(ArgsJSON, 'lang', 'auto');
  Explicit     := NormalizeCodeLang(Lang);
  if Explicit = 'auto' then Explicit := '';
  (* A container backend: look once at what its image has, before deciding
     what this script runs as. Until then python3 was only assumed, and a
     slim image answered a Python script with "python3: not found". What
     the model is told (the description, the `lang` list) follows from the
     next request on. A language asked for by name that was not there is
     looked for again: it may have been installed in the container since.
     The look is of THIS session's container and decides for this session
     only (the thread's scope, set by ExecuteCodeScoped); what the model is
     told is the image's, which only a first look at a new container sets. *)
  if not ShellBackendIsLocal then
    if (not BackendSessionProbed(BackendProbeScope)) or
       ((Explicit <> '') and (Explicit <> 'bash') and not CodeLangAvailable(Explicit)) then
      if ProbeBackendInterpreters(BackendProbeScope) then
        RefreshExecuteCodeTool(Registry);
  ResolvedLang := ResolveExecuteCodeLang(Lang);
  FallbackNote := '';
  if Explicit = '' then
  begin
    EffectiveCodeLang(FallbackNote);
    if (FallbackNote <> '') and not TakeFallbackNote then FallbackNote := '';
  end;

  { An explicit lang whose interpreter is not here: say so, rather than a
    spawn's "command not found". (bash and powershell keep their own
    failure, as before: a Windows host may have bash only in a backend.) }
  if (Explicit <> '') and (Explicit <> 'bash') and not ShellBackendIsLocal and
     BackendInterpretersKnown and not CodeLangAvailable(Explicit) then
  begin
    { one line, before anything is started there }
    ErrMsg := BackendLangMissingMessage(Explicit);
    Exit;
  end;
  if (Explicit <> '') and not IsShellCodeLang(Explicit) and not CodeLangAvailable(Explicit) then
  begin
    ErrMsg := 'execute_code: no ' + Explicit + ' interpreter here';
    if Explicit = 'python' then
      ErrMsg := ErrMsg + ' (looked for python3, python' +
        {$IFDEF MSWINDOWS}' and py -3' +{$ENDIF} ')'
    else if Explicit = 'pascal' then
      ErrMsg := ErrMsg + ' (it needs instantfpc and fpc on PATH)';
    ErrMsg := ErrMsg + '. Languages that run here: ' + AvailableCodeLangs + '.';
    Exit;
  end;

  (* A program in another language sent with no lang while the default is
     a SHELL: bash cannot run it, and the shell denylist would read its
     text as commands. Only then -- under a python, node, php or pascal
     default the script is that language's, whatever it looks like to a
     classifier written for shell (Codex P2 on #763: node's ES imports read
     as Python). *)
  (* Under Automatic's Python (not a python the operator set): a shell
     script sent with no lang, as a model used to the shell default sends
     it, runs as that shell -- what it did before Python became Automatic
     -- when it is plainly one (ShellScriptLanguage), and when that shell is
     not here the reply says to pass lang. JavaScript, PHP or Pascal are
     refused as under a shell default; Python, and anything that might be
     Python, runs as Python. *)
  AutoPython := (Explicit = '') and (ResolvedLang = 'python') and
                ((ExecuteCodeDefaultLang = 'auto') or
                 not CodeLangAvailable(ExecuteCodeDefaultLang));
  ShellNote := '';
  Foreign := '';
  if (Explicit = '') and (IsShellCodeLang(ResolvedLang) or AutoPython) then
    Foreign := ForeignScriptLanguage(Code);
  if AutoPython and (Foreign = 'Python') then Foreign := '';
  if AutoPython and (Foreign = '') then
  begin
    ShellLang := ShellScriptLanguage(Code);
    if ShellLang <> '' then
    begin
      if not CodeLangAvailable(ShellLang) then
      begin
        ErrMsg := 'execute_code runs Python here when no "lang" is given (Automatic: ' +
          'Python was found), and this script is ' + ShellLang + ', which is not ' +
          'installed here. Write it in Python, or pass "lang" with a language that ' +
          'runs here: ' + AvailableCodeLangs + '.';
        Exit;
      end;
      ResolvedLang := ShellLang;
      ShellNote := 'ran as ' + ShellLang + ': the script is ' + ShellLang +
        '. With no "lang" execute_code runs Python here (Automatic); pass "lang":"' +
        ShellLang + '" for a shell script.';
    end;
  end;
  if Foreign <> '' then
  begin
    FLang := ForeignCodeLang(Foreign);
    if FLang = 'python' then begin Interp := 'python3'; Ext := 'py'; end
    else if FLang = 'node' then begin Interp := 'node'; Ext := 'js'; end
    else if FLang = 'php' then begin Interp := 'php'; Ext := 'php'; end
    else begin Interp := 'instantfpc'; Ext := 'pas'; end;
    ErrMsg := 'execute_code runs ' + ResolvedLang + ' here by default, and this ' +
      'script is ' + Foreign + '. ';
    if CodeLangAvailable(FLang) then
      ErrMsg := ErrMsg + 'To run it as ' + Foreign + ', call execute_code again with ' +
        '"lang":"' + FLang + '". ';
    ErrMsg := ErrMsg + 'To write a file, use ' +
      'write_file; to make an app''s files, project action="app" with ' +
      '"files"; ';
    { Name the interpreter only when it is there: in the Docker image there is
      no python3, and this used to send the model to it anyway. }
    if ScriptInterpreterKnown(Interp) or CodeLangAvailable(FLang) or not ShellBackendIsLocal then
      ErrMsg := ErrMsg + 'to run ' + Foreign + ', write it with write_file and ' +
        'run it with shell_exec (e.g. ' + Interp + ' script.' + Ext + ').'
    else
      ErrMsg := ErrMsg + Foreign + ' cannot run here: ' + ScriptInterpretersNote;
    Exit;
  end;
  { How this script's `tool` reaches the tool RPC: this executable, or,
    where it cannot run (a Linux container under a Windows or macOS host),
    the script's own client. }
  Route := ExecuteCodeToolCallRoute;
  if ResolvedLang = 'powershell' then
  begin
    if not PreparePowerShellForExecution(Code, ErrMsg) then Exit;
  end
  else if not IsShellCodeLang(ResolvedLang) then
  begin
    if not InterpreterScriptAllowed(Code, Reason) then
    begin
      ErrMsg := Reason;
      Exit;
    end;
    (* Local backend with restrict_to_workspace on: this script is not read
       by the shell rules, so the operator is asked (or, with nobody to ask,
       it is refused) -- however the language was chosen: `lang`, the
       operator's default, or a shebang. *)
    if not InterpreterScriptGate(ResolvedLang, Reason) then
    begin
      ErrMsg := Reason;
      Exit;
    end;
    { Pascal scripts reach `tool` through a unit beside them. }
    if (ResolvedLang = 'pascal') and not EnsurePascalToolUnit(Route, ErrMsg) then Exit;
    { Python ones through the runner they are started with. }
    if (ResolvedLang = 'python') and not EnsurePythonRunner(Route, ErrMsg) then Exit;
  end
  else if not ShellAllowed(Code, Reason) then
  begin
    ErrMsg := Reason;
    Exit;
  end;

  { bash's client is a file beside the script. }
  if (Route = tcrRpcClient) and (ResolvedLang = 'bash') and
     not EnsureBashToolClient(ErrMsg) then Exit;

  { Per-call RPC server: bound to THIS registry only, info file
    on a path no other concurrent execute_code call can pick. If
    the bind fails for any reason (port exhaustion, locked-down
    sandbox) the script still runs -- it just can't make
    `pasclaw __tool` callbacks. Registry-less callers (standalone
    test harnesses) skip the server entirely; there'd be nothing
    to dispatch to. }
  Server   := nil;
  ExtraEnv := nil;
  if Registry <> nil then
    try
      InfoPath := MakePerCallInfoPath;
      Server   := TToolRPCServer.Create(Registry, InfoPath, Disp);
      { Where to listen, and what the script should dial. Both empty on a
        host-namespace backend, which leaves the server exactly as it was:
        loopback, no "host" field in the info file. The Docker backend
        answers with the bridge gateway and host.docker.internal, without
        which the callback cannot cross the container's network namespace
        at all. }
      Server.BindIP        := ShellBackendRpcBindIP;
      Server.AdvertiseHost := ShellBackendRpcConnectHost;
      Server.Start;
      ExtraEnv := TStringList.Create;
      { The script runs in the active backend's namespace, so the env
        value must be the path IT sees. Identity on the local backend
        and on POSIX docker; mapped on Windows docker. }
      ExtraEnv.Add('PASCLAW_TOOL_RPC_INFO=' +
                   HostToContainerPathViaBackend(InfoPath));
      { The binary the `tool` prologue calls. Same namespace rule; the
        Docker backend binds the executable read-only at the same path
        on a Linux host so this resolves inside the container too. Not
        set where the script has its own client instead: under a Windows
        host it named C:/.../PasClaw.exe, a path no container has. }
      if Route = tcrHostBinary then
        ExtraEnv.Add('PASCLAW_BIN=' + HostToContainerPathViaBackend(OwnExecutablePath));
    except
      on E: Exception do
      begin
        LogWarn('execute_code: tool-rpc unavailable: %s', [E.Message]);
        if Server <> nil then begin Server.Free; Server := nil; end;
        if ExtraEnv <> nil then begin ExtraEnv.Free; ExtraEnv := nil; end;
      end;
    end;

  { Tagged as the agent's, and what it starts with it (PasClaw.Shell.Procs). }
  ExtraEnv := WithAgentProcEnv(ExtraEnv);
  { From here the run owns the server, the env and the script file. }
  Run := TExecuteCodeRun.Create;
  Run.FServer := Server;
  Run.FEnv    := ExtraEnv;
  Run.Code    := Code;
  Run.Lang    := ResolvedLang;
  try
    if not MakeTempScript(ResolvedLang, Code, Route, ScriptPath, ErrMsg) then Exit;
    Run.FScriptPath := ScriptPath;
    begin
      { The temp file is written/deleted at the HOST path (ScriptPath),
        but the command that runs it must reference the path the active
        backend sees. Identity on the local backend and on POSIX docker
        (same-path bind mount); on Windows docker the host C:\...\tmp\
        script is mapped to its /pasclaw/tmp mount point -- otherwise
        `bash C:\...\script` would not exist inside the Linux container. }
      RunScriptPath := HostToContainerPathViaBackend(ScriptPath);
      if not BuildExecuteCodeArgv(ResolvedLang, RunScriptPath, Argv, Route) then
      begin
        ErrMsg := 'execute_code: unsupported lang "' + Lang + '"';
        Exit;
      end;

      { Compose the spawn command. RunOneShotWithEnv wants a single
        command string it can hand to /bin/sh -c (or cmd /c on
        Windows) -- we don't have a direct argv-vector API.

        Quote each argument that contains whitespace or shell
        special chars; leave bareword-safe tokens (the executable
        name like `bash` / `pwsh` / `powershell`) unquoted. Earlier
        revisions unconditionally wrapped every element in `"..."`
        -- on Windows that produced `cmd /C ""powershell" "-File"
        "C:\..\.ps1""` which cmd.exe's parser misreads as a request
        for a program literally named `"powershell"` (with quotes),
        failing with "'\"powershell\"' is not recognized". The
        script path under $PASCLAW_HOME/tmp/ does still need
        quoting on hosts where the user profile name has spaces. }
      Cmd := '';
      for i := 0 to High(Argv) do
      begin
        if Cmd <> '' then Cmd := Cmd + ' ';
        if ArgvNeedsQuoting(Argv[i]) then
          Cmd := Cmd + '"' + StringReplace(Argv[i], '"', '\"', [rfReplaceAll]) + '"'
        else
          Cmd := Cmd + Argv[i];
      end;

      (* The workspace, as shell_exec and the file tools use, restricted or
         not. Only with the restriction on did it start there: otherwise it
         inherited the gateway's own directory (/home/pasclaw in the Docker
         image), so a script that opened kb.db, which shell_exec had just
         listed, found no such file. *)
      WorkDir := CurrentWorkspace;
      if (WorkDir <> '') and (not DirectoryExists(WorkDir)) then
        WorkDir := '';
      LogDebug('execute_code (lang=%s cwd=%s rpc=%s): %s',
               [ResolvedLang, WorkDir,
                BoolToStr(Server <> nil, True), ScriptPath]);
      { A run hook (the background-job coordinator) may take the run: the
        script then runs as a job this call waits on, which the operator
        can send to the background. Declined: the usual one-shot. }
      Outcome := sroDeclined;
      Hook := GExecuteCodeRunHook;
      if Assigned(Hook) then
      begin
        Outcome := Hook(Cmd, WorkDir, Run, ExitCode, Out_);
        if Outcome <> sroDeclined then Run := nil;   { the hook's now }
      end;
      if Outcome = sroDeclined then
        ExitCode := RunOneShotWithEnvViaBackend(GetCurrentSessionId, Cmd, WorkDir,
                                                ExtraEnv, Out_);
      { Still running, somewhere this call no longer waits on: Out_ says
        so, and there is no exit code to report. }
      if Outcome = sroHandedOff then Result := Out_
      else
      begin
        Result := Format('exit=%d'#10'%s', [ExitCode, Out_]);
        { Under another shell backend nothing told us python3 is in its
          image: when it is not, say what to change instead of a bare 127,
          and Automatic is the shell there from now on. }
        if (ExitCode = 127) and (ResolvedLang = 'python') and not ShellBackendIsLocal and
           (Pos('not found', Out_) > 0) and not BackendPythonStarts then
        begin
          NoteBackendPythonMissing;
          { This container was looked at and had python3 then: it has been
            removed since. Look again, so this session stops being offered
            it. Its own answer only; the image's stays unless there is no
            session (one container) to tell from it. }
          if ProbeBackendInterpreters(BackendProbeScope) then
            RefreshExecuteCodeTool(Registry);
          Result := Result + #10'(python3 is not installed in the shell backend''s ' +
            'image: pass "lang":"bash", or set execute_code.default_lang to bash.';
          if AutoPython then
            Result := Result + ' Automatic is ' + AutoCodeLang + ' there from now on.';
          Result := Result + ')';
        end;
        { python3 ran in the backend: whatever an earlier run concluded,
          Automatic may be Python there again. }
        if (ResolvedLang = 'python') and not ShellBackendIsLocal and (ExitCode <> 127) and
           (ExitCode <> -1) then
          ClearBackendPythonMissing;
        { The Python found earlier did not start (127 from sh, 9009 from
          cmd, -1 a spawn failure): look again before the next script. }
        if ((ExitCode = 127) or (ExitCode = 9009) or (ExitCode = -1)) and
           (ResolvedLang = 'python') and ShellBackendIsLocal then
          ForgetPythonProbe;
        if ShellNote <> '' then Result := Result + #10'(note: ' + ShellNote + ')';
        { No lang, and the language it ran as could not parse it: say which
          language that was. A SyntaxError alone does not. }
        if (Explicit = '') and (ShellNote = '') and (ExitCode <> 0) then
        begin
          if AutoPython then WhyLang := 'Automatic: Python was found on this machine'
          else WhyLang := 'the default here';
          LangNote := WrongLanguageNote(ResolvedLang, WhyLang, Code, Out_, AvailableCodeLangs);
          if LangNote <> '' then Result := Result + #10'(note: ' + LangNote + ')';
        end;
        { After the output, not before: callers read the first line as exit=N. }
        if FallbackNote <> '' then Result := Result + #10'(note: ' + FallbackNote + ')';
      end;
    end;
  finally
    { Tear the RPC server down before returning so the info file
      goes away and the port is released (TExecuteCodeRun.Destroy),
      unless a run hook took the run and frees it itself. }
    Run.Free;
  end;
end;

(* One call, answering for its own session's container: what a look inside
   it found decides which languages run for this call (PasClaw.Tools.
   CodeLang). The scope is the thread's, and is put back afterwards. *)
function ExecuteCodeScoped(Registry: TToolRegistry;
                           const ArgsJSON: string; out ErrMsg: string): string;
var
  Scope: string;
begin
  Scope := BackendProbeScope;
  SetBackendProbeScope(GetCurrentSessionId);
  try
    Result := Tool_ExecuteCodeImpl(Registry, ArgsJSON, ErrMsg);
  finally
    SetBackendProbeScope(Scope);
  end;
end;

function TExecuteCodeRunner.Execute(const ArgsJSON: string;
                                    out ErrMsg: string): string;
begin
  Result := ExecuteCodeScoped(FRegistry, ArgsJSON, ErrMsg);
end;

function Tool_ExecuteCode(const ArgsJSON: string; out ErrMsg: string): string;
{ Legacy entry kept for the existing execute_code_tests harness
  -- those tests don't have a registry to bind so they run
  execute_code without tool-RPC. Production callers go through
  TExecuteCodeRunner.Execute via the registry. }
begin
  Result := ExecuteCodeScoped(nil, ArgsJSON, ErrMsg);
end;

{ The shells that run here, for "`lang`:..." : '"bash" or "powershell"'. }
function ShellLangsHere: string;
begin
  Result := '';
  if CodeLangAvailable('bash') then Result := '"bash"';
  if CodeLangAvailable('powershell') then
  begin
    if Result <> '' then Result := Result + ' or ';
    Result := Result + '"powershell"';
  end;
end;

function LangsLine: string;
var
  Eff, Note, D, Shells: string;
begin
  Eff := EffectiveCodeLang(Note);
  D := ExecuteCodeDefaultLang;
  Result := 'With no `lang` it runs as ' + Eff;
  if (D = 'auto') and (Eff = 'python') then
  begin
    Result := Result + ' (Automatic: Python was found on this machine; without it, ' +
      ShellAutoCodeLang + ')';
    Shells := ShellLangsHere;
    if Shells <> '' then
      Result := Result + '; a shell script still runs with `lang`:' + Shells;
  end
  else if D = 'auto' then
    Result := Result + ' (this machine''s default)'
  else if D = Eff then
    Result := Result + ' (set as the default here)'
  else
    Result := Result + ' (the default here; ' + D + ' is set but not installed)';
  Result := Result + '. Languages that run here: ' + AvailableCodeLangs +
            ' -- set `lang` for another.';
end;

(* Said in every description: what a script cannot count on. *)
function RunLimitsNote: string;
begin
  Result := 'stdin is empty (a read gets end-of-file); output past 1 MiB is ' +
            'cut, so write large output to a file.';
end;

(* What a model has to know before it writes bash here. Under a Python
   default this was not said at all, and a model that passed `lang`:"bash"
   met the denylist's refusals one at a time. *)
function BashRulesNote: string;
begin
  Result := 'no $(...), backticks or ${...} (the denylist refuses them), and a ' +
            'failed command does not stop the script or fail the run unless it ' +
            'is the last one -- start with `set -e` for that.';
end;

(* One sentence, only with the local backend while restrict_to_workspace
   is on (InterpretersGated); '' otherwise, so the description is what it
   was. *)
function GatedLangsNote: string;
begin
  if not InterpretersGated then Exit('');
  Result := ' restrict_to_workspace is on here: a python, node, php or pascal ' +
            'script, and a shell command that starts an interpreter (python3, ' +
            'node, perl, ...), asks the operator first and is refused when nobody ' +
            'can answer; shell scripts and the file tools are not asked about.';
end;

function ExecuteCodeDescriptionText: string; forward;

function ExecuteCodeDescription: string;
begin
  Result := ExecuteCodeDescriptionText + GatedLangsNote;
end;

function ExecuteCodeDescriptionText: string;
var
  Example, Eff, Note: string;
begin
  Eff := EffectiveCodeLang(Note);
  if not IsShellCodeLang(Eff) then
  begin
    if Eff = 'python' then
      Result := 'Run a multi-line Python 3 script. ' + LangsLine + ' Write Python ' +
                'itself, not shell (use subprocess for a command, or `lang`:"bash"). ' +
                'Inside the script, `tool("<name>", {...})` (predefined; returns ' +
                'the result text -- json.loads it when it is JSON; raises RuntimeError ' +
                'when the tool fails)'
    else if Eff = 'node' then
      Result := 'Run a multi-line JavaScript (node) script. ' + LangsLine + ' Write ' +
                'JavaScript itself, not shell (child_process for a command, or ' +
                '`lang`:"bash"). Inside the script, `tool("<name>", {...})` (predefined; ' +
                'returns the result text -- JSON.parse it when it is JSON; ' +
                'throws when the tool fails)'
    else if Eff = 'php' then
      Result := 'Run a multi-line PHP script (php -f). ' + LangsLine + ' Write PHP ' +
                'itself, not shell; the opening <?php tag is added when it is missing. ' +
                'Inside the script, `tool(''<name>'', [...])` (an array or a JSON ' +
                'string; predefined; returns the result text -- json_decode ' +
                'it when it is JSON; throws RuntimeException when the tool fails)'
    else
      Result := 'Run a Free Pascal script (compiled and run by instantfpc; the first ' +
                'run of a script compiles it, a few seconds). ' + LangsLine + ' Send ' +
                'a whole program, or just statements, which run in a main block that ' +
                'uses SysUtils and Classes (declare variables in a full program). ' +
                '{$mode objfpc}{$H+} is added when no mode is given. Inside the ' +
                'script, `tool(''<name>'', ''<json>'')` (from the pasclaw_tool unit, ' +
                'already loaded -- do not list it in uses; returns the result as a ' +
                'string; raises EPasClawTool when the tool fails)';
    Result := Result + ' calls any of your tools, including code-mode MCP tools; ' +
              '`tool("--catalog")` or `tool("--catalog", "<server>")` returns their ' +
              'schemas. Chain calls and filter in the script so only the result comes ' +
              'back. Returns combined stdout+stderr and the exit code; starts in the ' +
              'workspace, under the same workspace rules as shell_exec. ' + RunLimitsNote + ' ';
    { Only where bash can be asked for. }
    if CodeLangAvailable('bash') then
      Result := Result + 'With `lang`:"bash": ' + BashRulesNote + ' ';
    Result := Result + ScriptInterpretersNote;
    Exit;
  end;
  { The example interpreter is one that is installed, and the line after it
    says which are: in the Docker image (bash and perl-base) the python3
    example sent the model to an interpreter that is not there. }
  { With another shell backend nothing is known about its interpreters:
    the usual example, and the note says to check. }
  if ScriptInterpreterKnown('python3') or
     ((not ShellBackendIsLocal) and
      ((not BackendInterpretersKnown) or BackendHasCommand('python3'))) then
    Example := 'e.g. `python3 foo.py`, or a heredoc `python3 - <<''EOF''` ... `EOF`'
  else if ScriptInterpreterKnown('node') then
    Example := 'e.g. `node foo.js`'
  else if ScriptInterpreterKnown('perl') then
    Example := 'e.g. `perl foo.pl`'
  else
    Example := 'when one is installed';
  Result := 'Run a multi-line SHELL script (bash or PowerShell -- set `lang`). ' +
            LangsLine + ' ' +
            'With a shell `lang` the body is shell, not program source: to run ' +
            'Python/Node/etc., ';
  if CodeLangAvailable('python') then
    Result := Result + 'set `lang` to "python" (or another language listed), or ';
  Result := Result +
            'invoke the interpreter from the script -- ' + Example + '. ' +
            ScriptInterpretersNote + ' Good for loops, ' +
            'heredocs, and fan-out a single shell_exec can''t express. Returns ' +
            'combined stdout+stderr and exit code. ' + RunLimitsNote + ' Same ' +
            'sandbox/denylist as shell_exec -- in bash ' + BashRulesNote + ' In ' +
            'PowerShell, $(...), ${name} and backtick escapes ("`n") are fine in ' +
            'code and double-quoted strings (not as text in single quotes), and ' +
            'a script that wrote errors and carried on reports exit 1. ' +
            'Inside the script, `tool <name> ''<json-args>''` ' +
            '(JSON in single quotes, no backslashes; ' +
            'a predefined shell function) calls any of your tools, ' +
            'including code-mode MCP tools; `tool --catalog [server]` prints ' +
            'their schemas (in Python, JavaScript, PHP or Pascal: a `tool(name, args)` ' +
            'function). ' +
            'Chain calls and filter in the script so only the ' +
            'result comes back.';
end;

function ExecuteCodeSchema: string;
var
  Eff, Note, Enum, AutoDesc: string;
  i: Integer;
begin
  Eff := EffectiveCodeLang(Note);
  AutoDesc := Eff + ' on this machine';
  if InterpretersGated then
    AutoDesc := AutoDesc + '; python, node, php and pascal ask the operator first';
  if (Eff = 'python') and (ExecuteCodeDefaultLang = 'auto') then
    AutoDesc := 'python on this machine, where Python was found; bash or powershell ' +
      'for a shell script';
  { Every language that runs here, plus the shells' aliases as before. }
  Enum := '"bash","sh","powershell","pwsh"';
  for i := 1 to High(CodeLangChoices) do
    if not IsShellCodeLang(CodeLangChoices[i]) and
       ((CodeLangChoices[i] = Eff) or CodeLangAvailable(CodeLangChoices[i])) then
      Enum := Enum + ',"' + CodeLangChoices[i] + '"';
  Result :=
    '{"type":"object",' +
     '"properties":{' +
       '"code":{"type":"string","description":"Multi-line script body. ' +
              'No need to escape newlines, quotes, or heredocs -- the body ' +
              'is materialised to a temp file before execution."},' +
       '"lang":{"type":"string",' +
              '"description":"' + StringReplace(AvailableCodeLangs, ', ', ' | ', [rfReplaceAll]) +
              ' | auto (default: auto -- ' + AutoDesc + ').",' +
              '"enum":[' + Enum + ',"auto"]}},' +
     '"required":["code"]}';
end;

(* What the model is told is shared by every session that uses the
   registry, so it is the image's answer, never one session's container:
   the scope is lifted while it is built (a refresh runs inside a call). *)
procedure FillExecuteCodeTool(var T: TTool);
var
  Scope: string;
begin
  Scope := BackendProbeScope;
  SetBackendProbeScope('');
  try
    T.Description := ExecuteCodeDescription;
    T.Schema      := ExecuteCodeSchema;
  finally
    SetBackendProbeScope(Scope);
  end;
end;

procedure RegisterExecuteCodeTool(R: TToolRegistry);
var
  T: TTool;
  Runner: TExecuteCodeRunner;
begin
  { Per-registry runner: each TToolRegistry that registers
    execute_code gets its own runner instance carrying a pointer
    to THAT registry. When the model calls execute_code through a
    subagent's filtered registry, the runner that fires sees the
    subagent's tools -- not the parent's. RPC dispatch from the
    spawned script lands in the same restricted registry.
    (Codex P1 on PR #206.)

    Runner outlives the registry; GRunners keeps them alive until
    unit finalization. Memory cost is one tiny object per
    registry-with-execute_code per process; negligible. }
  if GRunners = nil then GRunners := TList.Create;
  Runner := TExecuteCodeRunner.Create(R);
  GRunners.Add(Runner);

  FillChar(T, SizeOf(T), 0);
  T.Name        := 'execute_code';
  FillExecuteCodeTool(T);
  T.Handler     := nil;
  T.HandlerObj  := Runner.Execute;
  T.IsCore      := True;
  T.Category    := tcMutating;  { runs arbitrary code; mutating by default }
  R.Register(T);
end;

procedure RefreshExecuteCodeTool(R: TToolRegistry);
var
  T: TTool;
begin
  if (R = nil) or not R.FindStatic('execute_code', T) then Exit;
  FillExecuteCodeTool(T);
  { Register replaces the entry in place (same name), handler and all. }
  R.Register(T);
end;

procedure FreeRunners;
var
  i: Integer;
begin
  if GRunners = nil then Exit;
  for i := 0 to GRunners.Count - 1 do
    TExecuteCodeRunner(GRunners[i]).Free;
  GRunners.Free;
  GRunners := nil;
end;

{ Empty initialization is intentional. Delphi dcc64 errors with
  E2029 "Declaration expected but 'FINALIZATION' found" when a
  unit has a bare finalization section -- the initialization
  keyword is required as a header even when there's no startup
  work. FPC mode delphi is more permissive and accepts the bare
  finalization, which is why this only surfaced under dcc64. }
initialization

finalization
  FreeRunners;

end.
