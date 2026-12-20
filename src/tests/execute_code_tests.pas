program execute_code_tests;
(*
  Covers PasClaw.Tools.ExecuteCode -- the execute_code tool. Three
  pieces in scope:

    - ResolveExecuteCodeLang: dispatch table from the model-facing
      `lang` arg (auto/bash/sh/powershell/pwsh/...) to the actual
      shell we'll spawn. The default-fallback path matters because
      a silently-wrong shell wastes inference rounds.

    - BuildExecuteCodeArgv: the argv shape per language. PowerShell
      needs -ExecutionPolicy Bypass -NoProfile -File or a stock
      Windows box refuses to run the script. Pin both shapes so a
      well-meaning refactor doesn't drop a required flag.

    - Tool_ExecuteCode: end-to-end run on the host shell. On a
      Linux CI box this exercises the bash path; on Windows it'd
      exercise PowerShell. We don't gate on $CI -- we just want
      the round trip (script -> spawn -> capture) to work.

  We also pin that the sandbox denylist applies to the script body,
  not just to the shell command -- otherwise execute_code would be
  a trivial workaround for the shell_exec safety floor.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  SysUtils, Classes,
  PasClaw.Config,
  PasClaw.Tools.Sandbox,
  PasClaw.Utils,
  PasClaw.Shell.Backend,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.CodeLang,
  PasClaw.Tools.ExecuteCode;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Halt(1);
end;

procedure AssertEqStr(const Got, Want, Msg: string);
begin
  if Got <> Want then
    Fail_(Msg + ' (got "' + Got + '", want "' + Want + '")');
end;

procedure AssertTrue(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

procedure AssertContains(const Haystack, Needle, Msg: string);
begin
  if Pos(Needle, Haystack) <= 0 then
    Fail_(Msg + ' (needle "' + Needle + '" missing from "' + Haystack + '")');
end;

procedure SetupSandbox;
var
  Cfg: TConfig;
begin
  Cfg := LoadConfig;
  try
    ConfigureSandbox(Cfg.Sandbox, '');
  finally
    Cfg.Free;
  end;
end;

procedure TestResolveLangDispatch;
{ Pin every entry in the dispatch table. `auto` resolves per host;
  bash/sh both collapse to bash (because /bin/sh on Debian is dash,
  which is missing common bashisms the model assumes); powershell
  aliases all collapse to powershell; anything else falls back to
  the host default. }
begin
  AssertEqStr(ResolveExecuteCodeLang('bash'),       'bash',
              'bash -> bash');
  AssertEqStr(ResolveExecuteCodeLang('sh'),         'bash',
              'sh -> bash (dash is missing bashisms; bash is safer default)');
  AssertEqStr(ResolveExecuteCodeLang('powershell'), 'powershell',
              'powershell -> powershell');
  AssertEqStr(ResolveExecuteCodeLang('pwsh'),       'powershell',
              'pwsh alias -> powershell');
  AssertEqStr(ResolveExecuteCodeLang('ps'),         'powershell',
              'ps alias -> powershell');
  AssertEqStr(ResolveExecuteCodeLang('BASH'),       'bash',
              'casing normalised');
  AssertEqStr(ResolveExecuteCodeLang('  bash  '),   'bash',
              'whitespace trimmed');
  { Unknown / empty falls back to the host default. We can't pin
    the exact return on a cross-platform build, but we can pin
    that it's never empty and never echoes back the bad input. }
  AssertTrue(ResolveExecuteCodeLang('') <> '',
             'empty falls back to host default, not empty string');
  AssertTrue(ResolveExecuteCodeLang('') <> '',
             'empty is non-empty (host default)');
  AssertTrue(ResolveExecuteCodeLang('nonsense') <> 'nonsense',
             'unknown lang does not echo back the bad arg');
end;

procedure TestBuildArgvBash;
var
  Argv: TStringArray;
begin
  Argv := nil;
  AssertTrue(BuildExecuteCodeArgv('bash', '/tmp/x.sh', Argv),
             'bash argv builds');
  AssertTrue(Length(Argv) = 2, 'bash argv has 2 elements');
  AssertEqStr(Argv[0], 'bash',      'argv[0] is bash');
  AssertEqStr(Argv[1], '/tmp/x.sh', 'argv[1] is the script path');
end;

procedure TestBuildArgvPowerShell;
{ PowerShell needs -NoProfile + -ExecutionPolicy Bypass + -File
  in that shape. Stock Windows refuses to run an unsigned .ps1
  without Bypass; -NoProfile keeps the operator's $PROFILE.ps1
  out of the picture so the script runs the same regardless of
  whose box it's on. A reorder here (dropping any flag) silently
  changes execution behaviour on Windows.

  argv[0] is whatever ResolvePowerShellExe returned -- either
  'pwsh' (when PowerShell 7 is installed; common on unix dev
  boxes via dotnet) or 'powershell' (the Windows 5.1 fallback).
  Both are valid; pin the set rather than the exact value because
  CI hosts differ in which they have installed. }
var
  Argv: TStringArray;
begin
  Argv := nil;
  AssertTrue(BuildExecuteCodeArgv('powershell', '/tmp/x.ps1', Argv),
             'powershell argv builds');
  AssertTrue(Length(Argv) = 6, 'powershell argv has 6 elements');
  AssertTrue((Argv[0] = 'pwsh') or (Argv[0] = 'powershell'),
             'argv[0] is pwsh or powershell (got "' + Argv[0] + '")');
  AssertEqStr(Argv[1], '-NoProfile',        'argv[1] is -NoProfile');
  AssertEqStr(Argv[2], '-ExecutionPolicy',  'argv[2] is -ExecutionPolicy');
  AssertEqStr(Argv[3], 'Bypass',            'argv[3] is Bypass');
  AssertEqStr(Argv[4], '-File',             'argv[4] is -File');
  AssertEqStr(Argv[5], '/tmp/x.ps1',        'argv[5] is the script path');
end;

procedure TestResolvePowerShellExeFallback;
(* Codex P2 on PR #199: the original implementation hardcoded
   pwsh, which silently breaks on stock Windows (Windows
   PowerShell 5.1 only -- `pwsh` requires the optional
   PowerShell 7+ install). ResolvePowerShellExe now picks pwsh
   when it's on PATH and falls back to `powershell` on Windows.

   We can only pin the unix half of the contract directly from
   this test (the Windows fallback fires only when MSWINDOWS is
   defined). On unix, the test box typically does NOT have pwsh,
   so we expect 'pwsh' -- but if a contributor's box does have
   pwsh installed, that's also valid. Either way the result must
   be non-empty and must be one of the two known values. *)
var
  Exe: string;
begin
  Exe := ResolvePowerShellExe;
  AssertTrue(Exe <> '', 'ResolvePowerShellExe is never empty');
  AssertTrue((Exe = 'pwsh') or (Exe = 'powershell'),
             'ResolvePowerShellExe returns a known binary (got "' + Exe + '")');
end;

procedure TestBuildArgvUnknownLang;
var
  Argv: TStringArray;
begin
  Argv := nil;
  AssertTrue(not BuildExecuteCodeArgv('nodejs', '/tmp/x.js', Argv),
             'unknown lang returns False');
end;

procedure TestEndToEndRoundTrip;
{ Drive the actual tool handler. On a Linux CI box this writes a
  bash script and runs it; the assertion is that the script's
  echo output makes it back through RunOneShot's capture pipe.
  Skip the test gracefully on Windows where the runner may not
  have pwsh installed -- the BuildArgv test above covers the
  PowerShell contract without needing to spawn. }
var
  Out_, Err: string;
begin
  SetupSandbox;
  Out_ := Tool_ExecuteCode(
            '{"lang":"bash","code":"for i in 1 2 3; do echo line $i; done"}',
            Err);
  AssertEqStr(Err, '', 'no error on happy path');
  AssertContains(Out_, 'exit=0',  'success exit code returned');
  AssertContains(Out_, 'line 1', 'first iteration of loop in output');
  AssertContains(Out_, 'line 2', 'second iteration of loop in output');
  AssertContains(Out_, 'line 3', 'third iteration of loop in output');
end;

(* execute_code starts in the workspace, as shell_exec does, with the
   workspace restriction off as well as on. Off, it inherited the process's
   own directory (/home/pasclaw in the Docker image): a script that opened
   kb.db, which shell_exec had just listed in the workspace, found no such
   file. *)
procedure TestRunsInTheWorkspace;
var
  Cfg: TConfig;
  D, Out_, Err: string;
begin
  D := ExcludeTrailingPathDelimiter(IncludeTrailingPathDelimiter(GetTempDir) +
         'pasclaw-ec-ws-' + IntToStr(GetProcessID));
  ForceDirectories(D);
  Cfg := LoadConfig;
  try
    Cfg.Sandbox.RestrictToWorkspace := False;
    ConfigureSandbox(Cfg.Sandbox, D);
    Out_ := Tool_ExecuteCode('{"lang":"bash","code":"pwd -P"}', Err);
    AssertEqStr(Err, '', 'pwd runs');
    AssertContains(Out_, ExpandFileName(D), 'unrestricted: the script starts in the workspace');
  finally
    ConfigureSandbox(Cfg.Sandbox, '');
    Cfg.Free;
    RemoveDir(D);
  end;
end;

type
  { A backend that runs nothing: only its name matters here. }
  TFakeDockerBackend = class(TInterfacedObject, IShellBackend)
    function Name: string;
    function Describe: string;
    procedure StartSession(const SessionId: string);
    procedure CloseSession(const SessionId: string);
    function Exec(const SessionId, Cmd, WorkDir: string; ExtraEnv: TStringList;
      out Output: string): Integer;
  end;

function TFakeDockerBackend.Name: string;
begin
  Result := 'docker';
end;

function TFakeDockerBackend.Describe: string;
begin
  Result := 'docker (test)';
end;

procedure TFakeDockerBackend.StartSession(const SessionId: string);
begin
end;

procedure TFakeDockerBackend.CloseSession(const SessionId: string);
begin
end;

function TFakeDockerBackend.Exec(const SessionId, Cmd, WorkDir: string;
  ExtraEnv: TStringList; out Output: string): Integer;
begin
  Output := '';
  Result := 0;
end;

(* The interpreter line follows where commands run. With the local backend,
   the host's PATH; with the Docker backend, commands run in its container,
   whose PATH the host's says nothing about -- so no claim, and the model is
   told to check there. It gave the host's list under Docker too (Codex
   review on #722). *)
procedure TestInterpretersFollowTheBackend;
var
  Fake: IShellBackend;
  N, Err: string;
begin
  SetActiveShellBackend(nil);
  AssertEqStr(ScriptInterpretersNote, InterpretersNote, 'local: the host''s PATH');
  Fake := TFakeDockerBackend.Create;
  SetActiveShellBackend(Fake);
  try
    N := ScriptInterpretersNote;
    AssertContains(N, 'docker shell backend', 'docker: says where commands run');
    AssertTrue(Pos('Not installed', N) = 0, 'docker: claims nothing missing (' + N + ')');
    AssertTrue(Pos('installed here', N) = 0, 'docker: claims nothing installed');
    AssertTrue(not ScriptInterpreterKnown('perl'), 'docker: no interpreter known');
    SetupSandbox;
    Tool_ExecuteCode('{"code":"import os\nimport sys\nprint(1)"}', Err);
    AssertContains(Err, 'python3 script.py', 'docker: Python is pointed at python3, not refused as missing');
  finally
    SetActiveShellBackend(nil);
  end;
end;

(* execute_code.default_lang: what a script with no `lang` runs as. auto is
   the platform pick (bash here, and under a non-local backend); a default
   whose interpreter is here wins over it; an explicit lang wins over the
   default; a default that is not installed falls back to auto and says so
   once. *)
function EmptyDir: string;
begin
  Result := ExcludeTrailingPathDelimiter(IncludeTrailingPathDelimiter(GetTempDir) +
    'pasclaw-ec-nopath-' + IntToStr(GetProcessID));
  ForceDirectories(Result);
end;

procedure TestDefaultLangMatrix;
var
  Fake: IShellBackend;
  Note, Out_, Err: string;
begin
  SetupSandbox;
  SetExecuteCodeDefaultLang('auto');
  AssertEqStr(ResolveExecuteCodeLang(''), AutoCodeLang, 'auto: the platform pick');
  {$IFNDEF MSWINDOWS}
  AssertEqStr(ResolveExecuteCodeLang(''), 'bash', 'auto on unix is bash');
  {$ENDIF}
  AssertEqStr(EffectiveCodeLang(Note), AutoCodeLang, 'auto: effective is auto');
  AssertEqStr(Note, '', 'auto: no fallback note');
  AssertEqStr(ResolveExecuteCodeLang('py'), 'python', 'py -> python');
  AssertEqStr(ResolveExecuteCodeLang('python3'), 'python', 'python3 -> python');
  AssertEqStr(ResolveExecuteCodeLang('JavaScript'), 'node', 'javascript -> node');
  AssertEqStr(NormalizeCodeLang('cobol'), '', 'an unknown word is not a language');

  if CodeLangAvailable('python') then
  begin
    SetExecuteCodeDefaultLang('python');
    AssertEqStr(ExecuteCodeDefaultLang, 'python', 'the setting is stored');
    AssertEqStr(ResolveExecuteCodeLang(''), 'python', 'default python: no lang runs python');
    AssertEqStr(ResolveExecuteCodeLang('auto'), 'python', 'default python: auto runs python');
    AssertEqStr(ResolveExecuteCodeLang('nonsense'), 'python', 'default python: an unknown lang too');
    AssertEqStr(ResolveExecuteCodeLang('bash'), 'bash', 'an explicit lang wins over the default');
    AssertEqStr(ResolveExecuteCodeLang('powershell'), 'powershell', 'explicit powershell wins too');
  end
  else
    WriteLn('  skip: no python here for the default-python rows');

  SetExecuteCodeDefaultLang('bash');
  AssertEqStr(ResolveExecuteCodeLang(''), 'bash', 'default bash');

  { Not installed: an empty search path. Falls back to auto, says so once. }
  CodeLangSearchPath := EmptyDir;
  try
    SetExecuteCodeDefaultLang('python');
    AssertTrue(not CodeLangAvailable('python'), 'no python on an empty path');
    AssertEqStr(ResolveExecuteCodeLang(''), AutoCodeLang, 'missing python: falls back to auto');
    EffectiveCodeLang(Note);
    AssertContains(Note, 'default_lang is "python"', 'the note names the setting');
    AssertContains(Note, 'run as ' + AutoCodeLang + ' (auto)', 'and what runs instead');
    {$IFNDEF MSWINDOWS}
    Out_ := Tool_ExecuteCode('{"code":"echo fell-back"}', Err);
    AssertEqStr(Err, '', 'the fallback runs');
    AssertContains(Out_, 'fell-back', 'as bash');
    AssertTrue(Copy(Out_, 1, 5) = 'exit=', 'exit= stays the first line: ' + Out_);
    AssertContains(Out_, 'no Python interpreter was found', 'the first result carries the note');
    Out_ := Tool_ExecuteCode('{"code":"echo again"}', Err);
    AssertTrue(Pos('interpreter was found', Out_) = 0, 'only the first: ' + Out_);
    {$ENDIF}
    Out_ := Tool_ExecuteCode('{"lang":"python","code":"print(1)"}', Err);
    AssertContains(Err, 'no python interpreter here', 'an explicit python that is missing says so');
    AssertContains(Err, 'Languages that run here', 'and names what does');
    SetExecuteCodeDefaultLang('powershell');
    {$IFNDEF MSWINDOWS}
    AssertEqStr(ResolveExecuteCodeLang(''), 'bash', 'no pwsh: default powershell falls back');
    {$ENDIF}
  finally
    RemoveDir(CodeLangSearchPath);
    CodeLangSearchPath := '';
  end;

  { A non-local backend: auto is bash, python is python3 in its image. }
  Fake := TFakeDockerBackend.Create;
  SetActiveShellBackend(Fake);
  try
    SetExecuteCodeDefaultLang('auto');
    AssertEqStr(ResolveExecuteCodeLang(''), 'bash', 'docker: auto is bash');
    SetExecuteCodeDefaultLang('python');
    AssertEqStr(ResolveExecuteCodeLang(''), 'python', 'docker: default python runs python3 there');
    AssertEqStr(CodeLangInterpreter('python'), 'python3', 'docker: as python3');
    SetExecuteCodeDefaultLang('powershell');
    AssertEqStr(ResolveExecuteCodeLang(''), 'bash', 'docker: no PowerShell in the image');
  finally
    SetActiveShellBackend(nil);
    SetExecuteCodeDefaultLang('auto');
  end;
  WriteLn('  ok: default_lang resolution matrix');
end;

procedure TestBuildArgvPython;
var
  Argv: TStringArray;
begin
  Argv := nil;
  AssertTrue(BuildExecuteCodeArgv('python', '/tmp/x.py', Argv), 'python argv builds');
  AssertTrue((Argv[0] = 'python3') or (Argv[0] = 'python') or (Argv[0] = 'py'),
    'python interpreter first: ' + Argv[0]);
  AssertEqStr(Argv[High(Argv)], '/tmp/x.py', 'script path last');
  AssertEqStr(Argv[High(Argv) - 1], '-u', 'unbuffered');
  AssertEqStr(Argv[High(Argv) - 2], 'utf8', '-X utf8');
  AssertTrue(BuildExecuteCodeArgv('node', '/tmp/x.js', Argv), 'node argv builds');
  AssertEqStr(Argv[0], 'node', 'node');
end;

procedure TestPythonRun;
var
  Out_, Err: string;
begin
  if not CodeLangAvailable('python') then
  begin
    WriteLn('  skip: no python here');
    Exit;
  end;
  SetupSandbox;
  SetExecuteCodeDefaultLang('auto');
  Out_ := Tool_ExecuteCode('{"lang":"python","code":"import sys\nfor i in range(3):\n' +
    '    print(\"row\", i * 7)\nprint(\"to-stderr\", file=sys.stderr)\nsys.exit(3)"}', Err);
  AssertEqStr(Err, '', 'python ran');
  AssertContains(Out_, 'exit=3', 'its exit code');
  AssertContains(Out_, 'row 14', 'its output');
  AssertContains(Out_, 'to-stderr', 'and its stderr');
  { Python, not shell: the shell denylist does not read it. }
  Out_ := Tool_ExecuteCode('{"lang":"python","code":"d = {\"a\": 1}\ndel d[\"a\"]\n' +
    's = \"${x} $(y) `z`\"\nprint(\"ok\", len(d))"}', Err);
  AssertEqStr(Err, '', 'del and ${ in Python are not shell: ' + Err);
  AssertContains(Out_, 'ok 0', 'and it ran');
  Out_ := Tool_ExecuteCode('{"lang":"python","code":"\"\"\"doc\"\"\"\nfrom __future__ import annotations\n' +
    'def f(x: int) -> int:\n    return x\nprint(\"future\", f(5), callable(tool))"}', Err);
  AssertEqStr(Err, '', 'a __future__ import runs');
  AssertContains(Out_, 'future 5 True', 'with tool defined after it');

  { No lang, Python: refused under a shell default, with the way to run it. }
  Out_ := Tool_ExecuteCode('{"code":"import json\nimport os\nprint(json.dumps({\"n\": 1}))"}', Err);
  AssertContains(Err, 'this script is Python', 'auto: still named');
  AssertContains(Err, '"lang":"python"', 'and told to pass lang python');
  { ... and run under a python default. }
  SetExecuteCodeDefaultLang('python');
  try
    Out_ := Tool_ExecuteCode('{"code":"import json\nimport os\nprint(json.dumps({\"n\": 1}))"}', Err);
    AssertEqStr(Err, '', 'default python: Python without lang runs');
    AssertContains(Out_, '{"n": 1}', 'and prints');
    Out_ := Tool_ExecuteCode('{"lang":"bash","code":"echo shell-still"}', Err);
    AssertContains(Out_, 'shell-still', 'explicit bash still runs bash');
  finally
    SetExecuteCodeDefaultLang('auto');
  end;
  if CodeLangAvailable('node') then
  begin
    Out_ := Tool_ExecuteCode('{"lang":"node","code":"console.log(\"js\", 6 * 7, typeof tool);\nprocess.exit(2)"}', Err);
    AssertEqStr(Err, '', 'node ran');
    AssertContains(Out_, 'exit=2', 'node exit code');
    AssertContains(Out_, 'js 42 function', 'node output, tool defined');
  end;
  WriteLn('  ok: python (and node) scripts run');
end;

(* The description the model reads follows the setting: rebuilt by
   RefreshExecuteCodeTool, which PUT /v1/config calls. *)
procedure TestDescriptionFollowsTheSetting;
var
  Reg: TToolRegistry;
  T: TTool;
begin
  if not CodeLangAvailable('python') then
  begin
    WriteLn('  skip: no python here');
    Exit;
  end;
  SetExecuteCodeDefaultLang('auto');
  Reg := TToolRegistry.Create;
  try
    RegisterExecuteCodeTool(Reg);
    AssertTrue(Reg.Find('execute_code', T), 'registered');
    AssertContains(T.Description, 'SHELL script', 'auto: a shell script');
    AssertContains(T.Description, 'With no `lang` it runs as ' + AutoCodeLang, 'auto: says which');
    AssertContains(T.Description, 'set `lang` to "python"', 'auto: offers python when it is here');
    AssertContains(T.Schema, '"python"', 'python is in the enum when it is here');
    SetExecuteCodeDefaultLang('python');
    RefreshExecuteCodeTool(Reg);
    AssertTrue(Reg.Find('execute_code', T), 'still registered');
    AssertContains(T.Description, 'Python 3 script', 'python: a Python script');
    AssertContains(T.Description, 'With no `lang` it runs as python (set as the default here)',
      'python: says it is the default');
    AssertContains(T.Description, 'tool("<name>", {...})', 'python: the tool call form');
    AssertContains(T.Schema, 'default: auto -- python on this machine', 'schema says so too');
    AssertTrue(Assigned(T.HandlerObj), 'the handler survives the refresh');
    SetExecuteCodeDefaultLang('auto');
    RefreshExecuteCodeTool(Reg);
    AssertTrue(Reg.Find('execute_code', T), 'registered');
    AssertContains(T.Description, 'SHELL script', 'back to auto');
  finally
    Reg.Free;
    SetExecuteCodeDefaultLang('auto');
  end;
  WriteLn('  ok: the description follows execute_code.default_lang');
end;

procedure TestConfigRoundTrip;
var
  A, B: TConfig;
  J: string;
begin
  A := TConfig.Create;
  B := TConfig.Create;
  try
    AssertEqStr(A.ExecuteCodeDefaultLang, 'auto', 'defaults to auto');
    AssertTrue(Pos('execute_code', A.ToJSON) = 0, 'auto is not written');
    A.ExecuteCodeDefaultLang := 'python';
    J := A.ToJSON;
    AssertContains(J, '"default_lang"', 'python is written');
    B.FromJSON(J);
    AssertEqStr(B.ExecuteCodeDefaultLang, 'python', 'and read back');
    B.FromJSON('{"execute_code":{"default_lang":"PY"}}');
    AssertEqStr(B.ExecuteCodeDefaultLang, 'python', 'an alias loads canonical');
    B.FromJSON('{"execute_code":{"default_lang":"cobol"}}');
    AssertEqStr(B.ExecuteCodeDefaultLang, 'auto', 'an unknown word loads as auto');
    A.ExecuteCodeDefaultLang := 'node';
    ApplyConfigGlobals(A);
    AssertEqStr(ExecuteCodeDefaultLang, 'node', 'ApplyConfigGlobals installs it');
    A.ExecuteCodeDefaultLang := 'auto';
    ApplyConfigGlobals(A);
    AssertEqStr(ExecuteCodeDefaultLang, 'auto', 'and back');
  finally
    A.Free;
    B.Free;
  end;
end;

procedure TestDenylistRejectsScriptBody;
(* The denylist is the safety floor. If the model wrote
   `rm -rf /` inside a bash heredoc, that has to be refused
   identically to a shell_exec call carrying the same command.
   Otherwise execute_code is a trivial bypass and we'd be
   silently weakening the sandbox.

   We don't test EVERY denied token here -- shell_exec's own test
   suite covers the matrix. We just pin that the rejection
   triggers when the bad substring is buried inside a multi-line
   body, which is the path most likely to silently regress
   ("ShellAllowed only checks the first line" was a real bug at
   one point). *)
var
  Out_, Err: string;
begin
  SetupSandbox;
  Out_ := Tool_ExecuteCode(
            '{"lang":"bash","code":"echo this looks innocent\nls /tmp\n' +
            'rm -rf /  # buried deep in the script\necho still here"}',
            Err);
  AssertEqStr(Out_, '', 'denied script returns empty result');
  AssertTrue(Err <> '', 'denied script populates ErrMsg');
end;

(* InterpretersNoteFor: which interpreters a PATH has, told to the model
   (system prompt and execute_code) so it stops writing python3 where there
   is none -- the Docker image has bash and perl-base only. *)
procedure TestInterpretersNote;
var
  D, N: string;
  procedure Touch(const Name: string);
  var F: TFileStream;
  begin
    F := TFileStream.Create(IncludeTrailingPathDelimiter(D) + Name, fmCreate);
    F.Free;
  end;
begin
  D := IncludeTrailingPathDelimiter(GetTempDir) + 'pasclaw-interp-' + IntToStr(GetProcessID);
  ForceDirectories(D);
  try
    N := InterpretersNoteFor(D);
    AssertTrue(Pos('No script interpreter', N) > 0, 'an empty PATH: none, use the shell (' + N + ')');
    Touch('perl');
    N := InterpretersNoteFor(D);
    AssertTrue(Pos('installed here: perl.', N) > 0, 'perl alone: installed (' + N + ')');
    AssertTrue(Pos('Not installed: python3, node, ruby, php', N) > 0,
      'and the rest not installed, python3 first (' + N + ')');
    Touch('python');
    N := InterpretersNoteFor(D);
    AssertTrue(Pos('python3', N) = 0, 'a "python" counts for python3 (' + N + ')');
    AssertTrue(Pos('installed here: python, perl.', N) > 0, 'python, perl (' + N + ')');
  finally
    DeleteFile(IncludeTrailingPathDelimiter(D) + 'perl');
    DeleteFile(IncludeTrailingPathDelimiter(D) + 'python');
    RemoveDir(D);
  end;
end;

procedure TestPowerShellNewlineDelimiter;
const
  Source = '$lines = $raw -split "`n"' + #10 + '$text = $lines -join "`n"';
var
  Code, Reason, Output: string;
begin
  SetupSandbox;
  Code := Source;
  AssertTrue(not ShellAllowed(Code, Reason), 'generic shell keeps backtick rule');
  AssertTrue(PreparePowerShellForExecution(Code, Reason), 'accept PowerShell newline delimiters');
  AssertEqStr(Code, '$lines = $raw -split ([char]10)' + #10 +
                    '$text = $lines -join ([char]10)', 'emit LF for both delimiters');
  Code := Source + #10 + 'Write-Output `other';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'reject other backticks');
  Code := 'Write-Output ' + #39 + Source + #39;
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'leave quoted script data alone');
  if FileSearch('pwsh', GetEnvironmentVariable('PATH')) <> '' then
  begin
    Output := Tool_ExecuteCode(
      '{"lang":"powershell","code":"$raw = [string]::Join([char]10, @(\"a\",\"b\"))\n' +
      '$lines = $raw -split \"`n\"\n$text = $lines -join \"`n\"\n' +
      'Write-Output ($lines.Count -eq 2 -and $text -ceq $raw)"}', Reason);
    AssertEqStr(Reason, '', 'PowerShell split/join script accepted');
    AssertContains(Output, 'True', 'PowerShell split and join preserve LF');
  end;
end;

procedure TestPowerShellSubexpression;
(* $( in PowerShell is the subexpression operator -- every "$($t.name)"
   string has one -- and a PowerShell script was refused with "command
   substitution" for it. This is the script that was refused, as the
   model wrote it. Bash keeps the rule (there $(...) builds command
   words), and PowerShell keeps everything else: Invoke-Expression, a
   blocked token, ${...}, a stray backtick -- the last two with the
   PowerShell way to write them. *)
const
  Script =
    '$ErrorActionPreference = ''Stop''' + #10 +
    '$cat = (tool --catalog Pulado) | Out-String' + #10 +
    '# Strip first helper line if present' + #10 +
    '$idx = $cat.IndexOf(''['')' + #10 +
    '$tools = $cat.Substring($idx) | ConvertFrom-Json' + #10 +
    'foreach ($t in $tools) {' + #10 +
    '  $props = @()' + #10 +
    '  foreach ($p in $t.schema.properties.PSObject.Properties) {' + #10 +
    '    $mark = if ($t.schema.required -contains $p.Name) { "*" } else { "" }' + #10 +
    '    $props += "$($p.Name)$mark"' + #10 +
    '  }' + #10 +
    '  Write-Output "$($t.name)($($props -join '', '')) : $($t.description)"' + #10 +
    '}' + #10 +
    '$games = tool Pulado__list_games ''{\"limit\":10}''' + #10 +
    'Write-Output $games';
var
  Code, Reason, Output: string;
  Curly: RawByteString;
  Ok: Boolean;
begin
  SetupSandbox;
  Code := Script;
  { the call first: an argument list can build the message before it runs }
  Ok := PreparePowerShellForExecution(Code, Reason);
  AssertTrue(Ok, 'a PowerShell script with $(...) subexpressions is accepted: ' + Reason);
  AssertEqStr(Code, Script, 'and runs as written');
  AssertTrue(not ShellAllowed('echo "$(whoami)"', Reason), 'bash keeps the $( rule');
  AssertContains(Reason, 'command substitution', 'and says what it is');

  { $( as text PowerShell does not evaluate reaches what the text is
    handed to: bash -c 'r$(printf m) victim' runs rm there }
  Code := 'bash -c ''r$(printf m) victim''';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), '$( in single quotes, for bash, is refused');
  AssertContains(Reason, 'single quotes', 'and says why');
  Code := '$x = @''' + #10 + 'r$(printf m) victim' + #10 + '''@' + #10 + 'bash -c $x';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'so in a single-quoted here-string');
  Code := 'bash -c "r$(''$(printf m)'') victim"';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'so in single quotes inside a subexpression');
  Code := 'Write-Output "$($a -join '', '')"; bash -c ''r$(printf m) victim''';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'after a subexpression holding single quotes');
  Code := 'Write-Output "$($t.name + "x")"; bash -c ''r$(printf m) victim''';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'after a subexpression holding double quotes');
  Code := 'bash --% -c r$(printf m) victim';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'after --%, which passes the rest as it is');
  { what PowerShell evaluates stays allowed }
  Code := '$s = @"' + #10 + 'name: $($t.name)' + #10 + '"@';
  Ok := PreparePowerShellForExecution(Code, Reason);
  AssertTrue(Ok, 'in a double-quoted here-string $( is allowed: ' + Reason);
  Code := '# don''t mind the quote' + #10 + 'Write-Output "$(1)"';
  Ok := PreparePowerShellForExecution(Code, Reason);
  AssertTrue(Ok, 'a quote in a comment does not count: ' + Reason);
  { what it cannot read cleanly keeps the rule }
  Code := 'Write-Output a#b "$(1)"';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'a # that is not plainly a comment');
  Code := 'Write-Output "$(1)';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'a string left open');
  { the bytes of U+2018 and U+2019: a literal goes through the test's code page }
  SetLength(Curly, 3);
  Curly[1] := #$E2; Curly[2] := #$80; Curly[3] := #$98;
  Code := 'Write-Output ' + Curly + 'x' + Curly + ' "$(1)"';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'curly quotes');

  Code := 'Write-Output "$(1+1)"' + #10 + 'iex ($x)';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'Invoke-Expression is still refused');
  Code := 'Write-Output "$(Get-Date)"' + #10 + 'rm -r -fo ./x';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'a blocked token is still refused');
  AssertContains(Reason, '"rm"', 'and named');
  Code := 'Write-Output "${env:HOME}"';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), '${...} is still refused');
  AssertContains(Reason, '$env:NAME', 'with the PowerShell way');
  Code := 'Write-Output "a`tb"';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'a backtick escape is still refused');
  AssertContains(Reason, '[char]10', 'with the PowerShell way');
  AssertTrue(Pos('yes X | head', Reason) = 0, 'not the bash advice');

  if FileSearch('pwsh', GetEnvironmentVariable('PATH')) <> '' then
  begin
    Output := Tool_ExecuteCode(
      '{"lang":"powershell","code":"$t = @{ name = \"x\" }\nWrite-Output \"[$($t.name)] $(1+2)\""}',
      Reason);
    AssertEqStr(Reason, '', 'a $(...) script runs');
    AssertContains(Output, '[x] 3', 'and its subexpressions are evaluated');
    { evaluated by PowerShell: bash gets its value, not a $( }
    Output := Tool_ExecuteCode(
      '{"lang":"powershell","code":"bash -c \"echo got-$(''it'')\""}', Reason);
    AssertEqStr(Reason, '', 'a double-quoted $(...) handed to bash is allowed');
    AssertContains(Output, 'got-it', 'and bash gets the value PowerShell made');
  end;
end;


(* What gemini-3.5-flash sent from a hosted gateway: Python, no "lang".
   The denylist used to answer first -- "forbidden token del" for the
   text inside an HTML string, then "forbidden pattern ${" for a template
   literal in it -- which never said bash cannot run Python. *)
procedure TestForeignLanguage;
var
  Out_, Err: string;
begin
  AssertEqStr(ForeignScriptLanguage('import json'#10'import os'#10#10 +
    'html_content = """<button>del</button><script>let s = `${a}`;</script>"""'#10), 'Python',
    'two imports first is Python');
  AssertEqStr(ForeignScriptLanguage('#!/usr/bin/env python3'#10'x = 1'#10), 'Python',
    'a python shebang is Python');
  AssertEqStr(ForeignScriptLanguage('# build it'#10'from pathlib import Path'#10 +
    'def main():'#10'    pass'#10), 'Python', 'a comment, then from ... import and def');
  AssertEqStr(ForeignScriptLanguage('const fs = require("fs");'#10 +
    'console.log(fs.readdirSync("."));'#10), 'JavaScript', 'require and console.log is JavaScript');
  AssertEqStr(ForeignScriptLanguage('import -window root shot.png'#10'ls -l shot.png'#10), '',
    'ImageMagick''s import in a bash script is bash');
  AssertEqStr(ForeignScriptLanguage('import'#10'echo hi'#10), '', 'one import alone is not enough');
  AssertEqStr(ForeignScriptLanguage('#!/bin/bash'#10'import json'#10'import os'#10), '',
    'a bash shebang is bash whatever follows');
  AssertEqStr(ForeignScriptLanguage('for f in *.txt; do'#10'  wc -l "$f"'#10'done'#10), '',
    'a loop is bash');
  AssertEqStr(ForeignScriptLanguage('let n=1'#10'let n=n+1'#10'echo $n'#10), '',
    'bash''s own let is bash');
  AssertEqStr(ForeignScriptLanguage('echo ''const fs = require("fs");'' > app.js'#10 +
    'echo ''const os = require("os");'' >> app.js'#10), '',
    'a bash script that writes JavaScript is bash');
  AssertEqStr(ForeignScriptLanguage('grep -n "require(" src/*.js'#10 +
    'grep -c "require(" app.js'#10), '', 'and one that greps it');
  AssertEqStr(ForeignScriptLanguage('echo "import json" > a.py'#10'echo "import os" >> a.py'#10), '',
    'and one that writes Python');
  AssertEqStr(ForeignScriptLanguage('require("./setup");'#10'console.log("x");'#10), 'JavaScript',
    'a line that starts with require( is still JavaScript');

  Out_ := Tool_ExecuteCode('{"code":"import json\nimport os\nhtml = \"<b>del</b> ${x}\"\n"}', Err);
  AssertContains(Err, 'this script is Python', 'execute_code says the script is Python');
  AssertContains(Err, 'write_file', 'and names the tool to use');
  AssertTrue(Pos('forbidden', Err) = 0, 'rather than a denylist refusal: ' + Err);
  Out_ := Tool_ExecuteCode('{"code":"rm -rf /tmp/x"}', Err);
  AssertContains(Err, 'forbidden token "rm"', 'a shell script still meets the denylist');
  WriteLn('  ok: Python or JavaScript sent as a shell script is named as such');
end;

procedure TestMissingCodeArg;
var
  Out_, Err: string;
begin
  SetupSandbox;
  Out_ := Tool_ExecuteCode('{}', Err);
  AssertEqStr(Out_, '', 'missing code arg returns empty result');
  AssertContains(Err, 'code', 'error mentions the missing arg');
end;

procedure TestArgvNeedsQuoting;
{ Regression for the Windows cmd-quoting bug that produced
  "'\"powershell\"' is not recognized as an internal or external
  command". Argv[0] is always a bareword executable name on every
  current code path (bash / pwsh / powershell), so the quoting
  helper must NOT wrap it. The script-path argument can contain
  spaces when $PASCLAW_HOME sits under a profile with spaces, so
  it must still get quoted. }
begin
  { Bareword executable names: must NOT be quoted. }
  AssertTrue(not ArgvNeedsQuoting('bash'),
             'bash bareword unquoted');
  AssertTrue(not ArgvNeedsQuoting('powershell'),
             'powershell bareword unquoted');
  AssertTrue(not ArgvNeedsQuoting('pwsh'),
             'pwsh bareword unquoted');

  { Bareword flags: also unquoted. }
  AssertTrue(not ArgvNeedsQuoting('-File'),
             '-File flag unquoted');
  AssertTrue(not ArgvNeedsQuoting('-NoProfile'),
             '-NoProfile flag unquoted');
  AssertTrue(not ArgvNeedsQuoting('Bypass'),
             'Bypass policy value unquoted');

  { Paths without spaces -- safe unquoted. }
  AssertTrue(not ArgvNeedsQuoting('/tmp/x.ps1'),
             'simple POSIX path unquoted');
  AssertTrue(not ArgvNeedsQuoting('/home/u/.pasclaw/tmp/exec.sh'),
             'real-shape POSIX path unquoted');

  { Windows paths without spaces -- safe unquoted. Backslash is not a
    shell metacharacter on either cmd or sh, so a bareword Windows
    path passes through clean. }
  AssertTrue(not ArgvNeedsQuoting('C:\Users\anony\.pasclaw\tmp\exec.ps1'),
             'plain Windows path unquoted (no spaces, no specials)');

  { Paths WITH spaces -- must be quoted. This is the realistic case
    that makes Cmd_Build_Run keep the quoting code path at all. }
  AssertTrue(ArgvNeedsQuoting('C:\Program Files\thing\x.ps1'),
             'Windows path with literal space must be quoted');
  AssertTrue(ArgvNeedsQuoting('/path with space/script.sh'),
             'POSIX path with space must be quoted');

  { Empty string -- needs explicit "" so the arg slot isn't lost. }
  AssertTrue(ArgvNeedsQuoting(''), 'empty arg needs "" wrapping');

  { Shell-special chars in the body. }
  AssertTrue(ArgvNeedsQuoting('a && b'),  '&& metacharacter');
  AssertTrue(ArgvNeedsQuoting('a | b'),   '| pipe');
  AssertTrue(ArgvNeedsQuoting('a"b'),     'embedded quote');
  AssertTrue(ArgvNeedsQuoting('a$b'),     '$ dollar');
  AssertTrue(ArgvNeedsQuoting('a`b'),     '` backtick');
end;

begin
  TestResolveLangDispatch;
  TestBuildArgvBash;
  TestBuildArgvPowerShell;
  TestResolvePowerShellExeFallback;
  TestBuildArgvUnknownLang;
  TestEndToEndRoundTrip;
  {$IFNDEF MSWINDOWS}
  TestRunsInTheWorkspace;
  {$ENDIF}
  TestDenylistRejectsScriptBody;
  TestForeignLanguage;
  TestInterpretersNote;
  TestInterpretersFollowTheBackend;
  TestDefaultLangMatrix;
  TestBuildArgvPython;
  TestPythonRun;
  TestDescriptionFollowsTheSetting;
  TestConfigRoundTrip;
  TestPowerShellNewlineDelimiter;
  TestPowerShellSubexpression;
  TestMissingCodeArg;
  TestArgvNeedsQuoting;
  WriteLn('execute_code_tests: OK');
end.
