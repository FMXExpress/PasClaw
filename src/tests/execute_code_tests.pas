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
  {$IFDEF UNIX}BaseUnix,{$ENDIF}
  SysUtils, Classes, DateUtils,
  PasClaw.Platform,
  PasClaw.Config,
  PasClaw.Tools.Sandbox,
  PasClaw.Utils,
  PasClaw.Shell.Backend,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.CodeLang,
  PasClaw.Tools.OutputCache,
  PasClaw.JSON,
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
    SetExecuteCodeDefaultLang('bash');
    Tool_ExecuteCode('{"code":"import os\nimport sys\nprint(1)"}', Err);
    AssertContains(Err, 'python3 script.py', 'docker, bash default: Python is pointed at python3, not refused as missing');
    { Automatic in the backend is python3 there: the same script runs. }
    SetExecuteCodeDefaultLang('auto');
    Tool_ExecuteCode('{"code":"import os\nimport sys\nprint(1)"}', Err);
    AssertEqStr(Err, '', 'docker, auto: Python runs as python3 there');
  finally
    SetActiveShellBackend(nil);
    SetExecuteCodeDefaultLang('auto');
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
  { Automatic is Python when one runs here, else the shell. }
  if CodeLangAvailable('python') then
    AssertEqStr(ResolveExecuteCodeLang(''), 'python', 'auto with Python here is python')
  else
    AssertEqStr(ResolveExecuteCodeLang(''), ShellAutoCodeLang, 'auto without Python is the shell');
  {$IFNDEF MSWINDOWS}
  AssertEqStr(ShellAutoCodeLang, 'bash', 'the shell auto on unix is bash');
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

  { A non-local backend: python3 is in its image, so auto is python there,
    until a run says python3 is not found; the shell auto is bash. }
  Fake := TFakeDockerBackend.Create;
  SetActiveShellBackend(Fake);
  try
    SetExecuteCodeDefaultLang('auto');
    AssertEqStr(ResolveExecuteCodeLang(''), 'python', 'docker: auto is python3 in the image');
    AssertEqStr(ShellAutoCodeLang, 'bash', 'docker: the shell auto is bash');
    NoteBackendPythonMissing;
    AssertEqStr(ResolveExecuteCodeLang(''), 'bash', 'docker without python3: auto is bash');
    AssertTrue(CodeLangAvailable('python'), 'docker, marked: a python asked for by name still runs');
    ForgetPythonProbe;
    AssertEqStr(ResolveExecuteCodeLang(''), 'python', 'docker: forgotten, python again');
    SetExecuteCodeDefaultLang('python');
    AssertEqStr(ResolveExecuteCodeLang(''), 'python', 'docker: default python runs python3 there');
    AssertEqStr(CodeLangInterpreter('python'), 'python3', 'docker: as python3');
    SetExecuteCodeDefaultLang('powershell');
    AssertEqStr(ResolveExecuteCodeLang(''), 'python',
      'docker: no PowerShell in the image, so Automatic: python3 there');
  finally
    SetActiveShellBackend(nil);
    SetExecuteCodeDefaultLang('auto');
  end;
  WriteLn('  ok: default_lang resolution matrix');
end;

{ The execute_code arguments for Code in Lang ('' leaves lang out). }
function Args(const Lang, Code: string): string;
begin
  Result := '{"code":"' + JsonEscape(Code) + '"';
  if Lang <> '' then Result := Result + ',"lang":"' + Lang + '"';
  Result := Result + '}';
end;

(* The classifier: JavaScript's `import x from '...'` is not Python's
   `import x` (Codex P2 on #763), and PHP and Pascal are named. *)
procedure TestForeignMoreLanguages;
begin
  AssertEqStr(ForeignScriptLanguage('import fs from ''node:fs'';'#10 +
    'import path from ''node:path'';'#10'console.log(1);'#10), 'JavaScript',
    'ES-module imports are JavaScript, not Python');
  AssertEqStr(ForeignScriptLanguage('import {readFileSync} from "fs";'#10 +
    'import * as p from "path";'#10), 'JavaScript', 'named and namespace imports');
  AssertEqStr(ForeignScriptLanguage('import ''./setup.js'';'#10'import x from "y";'#10), 'JavaScript',
    'a side-effect import');
  AssertEqStr(ForeignScriptLanguage('import os'#10'import os.path as p'#10), 'Python',
    'Python''s import is still Python');
  AssertEqStr(ForeignScriptLanguage('from x import y'#10'import z'#10), 'Python', 'from-import');
  AssertEqStr(ForeignScriptLanguage('<?php'#10'echo 1;'#10), 'PHP', 'the PHP tag');
  AssertEqStr(ForeignScriptLanguage('#!/usr/bin/env php'#10'<?php echo 1;'#10), 'PHP', 'a php shebang');
  AssertEqStr(ForeignScriptLanguage('program hello;'#10'begin'#10'  writeln(''hi'');'#10'end.'#10),
    'Pascal', 'a Pascal program');
  AssertEqStr(ForeignScriptLanguage('{$mode objfpc}'#10'uses SysUtils;'#10'begin'#10'end.'#10),
    'Pascal', 'a directive, then uses');
  AssertEqStr(ForeignScriptLanguage('WriteLn(''a'');'#10'WriteLn(''b'');'#10), 'Pascal',
    'bare WriteLn statements');
  AssertEqStr(ForeignScriptLanguage('#!/usr/bin/instantfpc'#10'begin end.'#10), 'Pascal',
    'an instantfpc shebang');
  AssertEqStr(ForeignScriptLanguage('echo begin'#10'echo end.'#10), '', 'bash that echoes Pascal words');
  AssertEqStr(ForeignScriptLanguage('{ echo a; echo b; } > out.txt'#10'cat out.txt'#10), '',
    'a shell brace group');
  AssertEqStr(ForeignScriptLanguage('echo "<?php echo 1;" > a.php'#10'php a.php'#10), '',
    'bash that writes PHP');
  AssertEqStr(ForeignCodeLang('PHP'), 'php', 'PHP -> php');
  AssertEqStr(ForeignCodeLang('Pascal'), 'pascal', 'Pascal -> pascal');
  WriteLn('  ok: the classifier tells JavaScript imports from Python, names PHP and Pascal');
end;

(* The shell-oriented refusal is for SHELL defaults only: under node an
   ES-module script runs (Codex P2 on #763), and under php or pascal a
   script that looks like something else is that language's. *)
procedure TestDetectionOnlyUnderShellDefaults;
var
  Out_, Err: string;
begin
  SetupSandbox;
  if CodeLangAvailable('node') then
  begin
    SetExecuteCodeDefaultLang('node');
    try
      Out_ := Tool_ExecuteCode(Args('', 'import fs from ''node:fs'';'#10 +
        'import path from ''node:path'';'#10 +
        'console.log("esm", typeof fs.readFileSync, path.basename("/a/b.txt"));'#10), Err);
      AssertEqStr(Err, '', 'default node: an ES-module script with no lang runs: ' + Err);
      AssertContains(Out_, 'esm function b.txt', 'and prints');
    finally
      SetExecuteCodeDefaultLang('auto');
    end;
  end
  else
    WriteLn('  skip: no node here');
  SetExecuteCodeDefaultLang('auto');
  Out_ := Tool_ExecuteCode(Args('', 'import fs from ''node:fs'';'#10'import p from ''node:path'';'#10), Err);
  AssertContains(Err, 'this script is JavaScript', 'auto: the ES-module script is named JavaScript');
  if CodeLangAvailable('php') then
  begin
    Out_ := Tool_ExecuteCode(Args('', '<?php'#10'echo "x";'#10), Err);
    AssertContains(Err, 'this script is PHP', 'auto: PHP is named');
    AssertContains(Err, '"lang":"php"', 'with the way to run it');
  end;
  if CodeLangAvailable('pascal') then
  begin
    Out_ := Tool_ExecuteCode(Args('', 'program p;'#10'begin'#10'  writeln(1);'#10'end.'#10), Err);
    AssertContains(Err, 'this script is Pascal', 'auto: Pascal is named');
    AssertContains(Err, '"lang":"pascal"', 'with the way to run it');
  end;
  WriteLn('  ok: other languages are refused only under a shell default');
end;

(* Future imports -- a parenthesised list over lines, a backslash
   continuation, several of them, behind a shebang, an encoding line and a
   docstring (Codex P2 on #763) -- with `tool` defined, run with the real
   python3. *)
procedure TestPythonFutureImports;
var
  Out_, Err, Body: string;
begin
  { The helper is not in the script any more (it is in the runner the
    script is started through), so nothing has to be found a place. }
  Body := 'from __future__ import (' + #10 + '    annotations,' + #10 + ')' + #10 + 'print(1)';
  AssertEqStr(PrepareScriptBody('python', Body), Body, 'a Python script is written as it was sent');
  AssertContains(PythonRunnerSource, ScriptPrologue('python'), 'the runner defines tool');
  AssertContains(PythonRunnerSource, 'dont_inherit=True', 'and compiles the script on its own terms');
  if not CodeLangAvailable('python') then
  begin
    WriteLn('  skip: no python here');
    Exit;
  end;
  SetupSandbox;
  Out_ := Tool_ExecuteCode(Args('python',
    '#!/usr/bin/env python3'#10 +
    '# -*- coding: utf-8 -*-'#10 +
    '"""doc line'#10 +
    'more doc"""'#10 +
    '# a comment'#10 +
    'from __future__ import ('#10 +
    '    annotations,  # the one we need'#10 +
    ')'#10 +
    'from __future__ import \'#10 +
    '    division'#10 +
    'from __future__ import generator_stop'#10 +
    'def f(x: int) -> int:'#10 +
    '    return x'#10 +
    'print("fut", f(3), callable(tool), __doc__.split()[0])'#10), Err);
  AssertEqStr(Err, '', 'the script runs');
  AssertContains(Out_, 'exit=0', 'no SyntaxError: ' + Out_);
  AssertContains(Out_, 'fut 3 True doc', 'the docstring is still the module''s, tool is defined');
  WriteLn('  ok: future imports, a docstring and tool together');
end;

procedure TestPhpRun;
var
  Out_, Err, Body: string;
begin
  Body := PrepareScriptBody('php', 'echo 1;');
  AssertTrue(Copy(Body, 1, 15) = '<?php echo 1;'#10'f', 'the tag is added on line 1, not as a line: ' + Copy(Body, 1, 40));
  AssertEqStr(Body, '<?php echo 1;'#10 + ScriptPrologue('php') + #10, 'and the helper follows the script');
  Body := PrepareScriptBody('php', '<?php'#10'declare('#10'  strict_types=1'#10');'#10'echo 1;');
  AssertEqStr(Body, '<?php'#10'declare('#10'  strict_types=1'#10');'#10'echo 1;'#10 + ScriptPrologue('php') + #10,
    'a script with its tag is untouched, the helper after its last line');
  Body := PrepareScriptBody('php', '#!/usr/bin/env php'#10'echo 1;');
  AssertTrue(Copy(Body, 1, 33) = '#!/usr/bin/env php'#10'<?php echo 1;'#10, 'a shebang stays on line 1: ' + Body);
  Body := PrepareScriptBody('php', '<?php echo 1; ?>'#10'<p>html</p>'#10);
  AssertContains(Body, '<p>html</p>'#10'<?php function tool(', 'a script that ends in HTML: the helper reopens PHP');
  Body := PrepareScriptBody('php', '<?php'#10'Function  Tool($a) { return 1; }'#10'echo tool(1);');
  AssertTrue(Pos('__tool', Body) = 0, 'a script with its own tool() keeps it, ours is left out');
  if not CodeLangAvailable('php') then
  begin
    WriteLn('  skip: no php here');
    Exit;
  end;
  SetupSandbox;
  SetExecuteCodeDefaultLang('auto');
  Out_ := Tool_ExecuteCode(Args('php', 'echo "php ", 6 * 7, "\n";'#10'fwrite(STDERR, "to-stderr\n");'#10 +
    'exit(5);'#10), Err);
  AssertEqStr(Err, '', 'php ran: ' + Err);
  AssertContains(Out_, 'exit=5', 'its exit code');
  AssertContains(Out_, 'php 42', 'its output, with no tag sent');
  AssertContains(Out_, 'to-stderr', 'and stderr');
  Out_ := Tool_ExecuteCode(Args('php', '<?php'#10'declare('#10'  strict_types=1'#10');'#10 +
    'function add(int $a, int $b): int { return $a + $b; }'#10 +
    'echo "strict ", add(2, 3), " ", is_callable(''tool'') ? "T" : "F", "\n";'#10), Err);
  AssertEqStr(Err, '', 'strict_types php ran');
  AssertContains(Out_, 'strict 5 T', 'declare stays first and tool is defined: ' + Out_);
  SetExecuteCodeDefaultLang('php');
  try
    AssertEqStr(ResolveExecuteCodeLang(''), 'php', 'default php');
    Out_ := Tool_ExecuteCode(Args('', '<?php'#10'echo "dflt-php\n";'#10), Err);
    AssertEqStr(Err, '', 'default php: PHP with no lang runs');
    AssertContains(Out_, 'dflt-php', 'and prints');
    AssertEqStr(ResolveExecuteCodeLang('bash'), 'bash', 'explicit bash wins over php');
  finally
    SetExecuteCodeDefaultLang('auto');
  end;
  WriteLn('  ok: php scripts run');
end;

procedure TestPascalRun;
var
  Out_, Err, Body: string;
  Argv: TStringArray;
begin
  Body := PrepareScriptBody('pascal', 'WriteLn(1);');
  AssertEqStr(Body, '{$mode objfpc}{$H+} uses SysUtils, Classes; begin WriteLn(1);'#10'end.'#10,
    'statements are wrapped, with SysUtils, Classes and objfpc, all on the first line');
  Body := PrepareScriptBody('pascal', 'program p;'#10'begin end.');
  AssertTrue(Copy(Body, 1, 31) = '{$mode objfpc}{$H+} program p;'#10, 'a program gets its mode on line 1: ' + Body);
  Body := PrepareScriptBody('pascal', '{$mode delphi}'#10'program p;'#10'begin end.');
  AssertTrue(Pos('objfpc', Body) = 0, 'a program''s own mode is kept');
  Body := PrepareScriptBody('pascal', 'program p;'#10'uses SysUtils, pasclaw_tool;'#10'begin end.');
  AssertContains(Body, 'uses SysUtils;', 'pasclaw_tool comes from -Fa, not twice');
  AssertTrue(BuildExecuteCodeArgv('pascal', '/tmp/x.pas', Argv), 'pascal argv');
  AssertEqStr(Argv[0], 'instantfpc', 'instantfpc');
  AssertContains(Argv[1], '--set-cache=', 'its cache under PasClaw''s tmp');
  AssertEqStr(Argv[3], '-Fapasclaw_tool', 'the tool unit loaded');
  AssertEqStr(Argv[High(Argv)], '/tmp/x.pas', 'script last');
  if not CodeLangAvailable('pascal') then
  begin
    WriteLn('  skip: no instantfpc/fpc here');
    Exit;
  end;
  SetupSandbox;
  SetExecuteCodeDefaultLang('auto');
  Out_ := Tool_ExecuteCode(Args('pascal', 'WriteLn(''pas '', 6 * 7, '' '', ExtractFileExt(''a.txt''));'#10 +
    'Halt(4);'#10), Err);
  AssertEqStr(Err, '', 'pascal statements ran: ' + Err);
  AssertContains(Out_, 'exit=4', 'their exit code: ' + Out_);
  AssertContains(Out_, 'pas 42 .txt', 'their output (SysUtils in scope)');
  Out_ := Tool_ExecuteCode(Args('fpc', 'program counting;'#10'uses SysUtils, pasclaw_tool;'#10 +
    'var i: Integer;'#10'begin'#10'  for i := 1 to 3 do Write(i);'#10'  WriteLn;'#10'end.'#10), Err);
  AssertEqStr(Err, '', 'a full program ran (lang fpc)');
  AssertContains(Out_, '123', 'its output: ' + Out_);
  Out_ := Tool_ExecuteCode(Args('instantfpc', 'WriteLn(undefined_thing);'#10), Err);
  AssertContains(Out_, 'exit=1', 'a compile error is exit 1');
  AssertContains(Out_, 'undefined_thing', 'with the compiler''s message');
  SetExecuteCodeDefaultLang('pascal');
  try
    Out_ := Tool_ExecuteCode(Args('', 'program p;'#10'begin'#10'  writeln(''dflt-pas'');'#10'end.'#10), Err);
    AssertEqStr(Err, '', 'default pascal: a program with no lang runs');
    AssertContains(Out_, 'dflt-pas', 'and prints');
  finally
    SetExecuteCodeDefaultLang('auto');
  end;
  AssertTrue(not FileExists(JoinPath(JoinPath(JoinPath(GetHome, 'tmp'), 'instantfpc'), 'exec-x.pas')) ,
    'sanity');
  WriteLn('  ok: pascal scripts run through instantfpc');
end;

procedure TestNewLangsFallback;
var
  Note: string;
begin
  CodeLangSearchPath := EmptyDir;
  try
    SetExecuteCodeDefaultLang('php');
    AssertTrue(not CodeLangAvailable('php'), 'no php on an empty path');
    AssertEqStr(ResolveExecuteCodeLang(''), AutoCodeLang, 'missing php: auto');
    EffectiveCodeLang(Note);
    AssertContains(Note, 'no PHP interpreter', 'the note names PHP');
    SetExecuteCodeDefaultLang('pascal');
    AssertEqStr(ResolveExecuteCodeLang(''), AutoCodeLang, 'missing instantfpc: auto');
    EffectiveCodeLang(Note);
    AssertContains(Note, 'instantfpc', 'the note names instantfpc');
  finally
    RemoveDir(CodeLangSearchPath);
    CodeLangSearchPath := '';
    SetExecuteCodeDefaultLang('auto');
  end;
  AssertEqStr(NormalizeCodeLang('ifpc'), 'pascal', 'ifpc -> pascal');
  AssertEqStr(NormalizeCodeLang('FPC'), 'pascal', 'fpc -> pascal');
  AssertEqStr(NormalizeCodeLang('PHP'), 'php', 'PHP -> php');
  WriteLn('  ok: php and pascal fall back when not installed');
end;

procedure TestBuildArgvPython;
var
  Argv: TStringArray;
begin
  Argv := nil;
  AssertTrue(BuildExecuteCodeArgv('python', '/tmp/x.py', Argv), 'python argv builds');
  { the full path of the Python that passed the probe, or python3 when none
    did (so the spawn says what is missing) }
  AssertTrue((Argv[0] = 'python3') or
             (Pos('python', LowerCase(ExtractFileName(Argv[0]))) = 1) or
             (LowerCase(ExtractFileName(Argv[0])) = 'py.exe'),
    'python interpreter first: ' + Argv[0]);
  if CodeLangAvailable('python') then
    AssertTrue(ExtractFilePath(Argv[0]) <> '', 'a Python found here runs by its full path: ' + Argv[0]);
  AssertEqStr(Argv[High(Argv)], '/tmp/x.py', 'script path last');
  AssertEqStr(Argv[High(Argv) - 1], '/tmp/pasclaw_run.py', 'run through the runner beside it');
  AssertEqStr(Argv[High(Argv) - 2], '-u', 'unbuffered');
  AssertEqStr(Argv[High(Argv) - 3], 'utf8', '-X utf8');
  AssertEqStr(PythonRunnerPath('C:\pc\tmp\x.py'), 'C:\pc\tmp\pasclaw_run.py', 'a Windows script path');
  AssertEqStr(PythonRunnerPath('x.py'), 'pasclaw_run.py', 'a bare name');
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
  SetExecuteCodeDefaultLang('bash');
  Out_ := Tool_ExecuteCode('{"code":"import json\nimport os\nprint(json.dumps({\"n\": 1}))"}', Err);
  AssertContains(Err, 'this script is Python', 'bash default: still named');
  AssertContains(Err, '"lang":"python"', 'and told to pass lang python');
  { ... and run under auto, which is Python when it is here. }
  SetExecuteCodeDefaultLang('auto');
  Out_ := Tool_ExecuteCode('{"code":"import json\nimport os\nprint(json.dumps({\"n\": 2}))"}', Err);
  AssertEqStr(Err, '', 'auto with Python here: Python without lang runs');
  AssertContains(Out_, '{"n": 2}', 'auto: and prints');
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
    { Automatic, with Python here: a Python script, and the shells by lang. }
    AssertContains(T.Description, 'Python 3 script', 'auto with Python: a Python script');
    AssertContains(T.Description, 'With no `lang` it runs as python (Automatic: Python was found',
      'auto: says Automatic is Python here');
    AssertContains(T.Description, 'a shell script still runs with `lang`:"bash"',
      'auto: and that bash is still there');
    AssertContains(T.Schema, 'python on this machine, where Python was found', 'the schema says so');
    { What a model has to know before it passes lang:"bash": it was said
      only when the default was a shell. }
    AssertContains(T.Description, 'With `lang`:"bash": no $(...), backticks or ${...}',
      'auto with Python: the bash restrictions are said');
    AssertContains(T.Description, 'a failed command does not stop the script',
      'auto with Python: and that bash carries on after an error');
    AssertContains(T.Description, 'stdin is empty', 'auto with Python: stdin');
    AssertContains(T.Description, 'output past 1 MiB is cut, so write large output to a file',
      'auto with Python: the output cap');
    AssertTrue(Pos('line 1', T.Description) = 0, 'tool is not on line 1 any more');
    AssertTrue(Length(T.Description) < 1500,
      'the description stays short: ' + IntToStr(Length(T.Description)));
    AssertContains(T.Schema, '"bash"', 'bash stays in the enum');
    AssertContains(T.Schema, '"powershell"', 'powershell stays in the enum');
    SetExecuteCodeDefaultLang('bash');
    RefreshExecuteCodeTool(Reg);
    AssertTrue(Reg.Find('execute_code', T), 'registered');
    AssertContains(T.Description, 'SHELL script', 'bash: a shell script');
    AssertContains(T.Description, 'With no `lang` it runs as bash', 'bash: says which');
    AssertContains(T.Description, 'in bash no $(...), backticks or ${...}', 'bash: the restrictions');
    AssertContains(T.Description, 'a failed command does not stop the script', 'bash: carries on after an error');
    AssertContains(T.Description, 'stdin is empty', 'bash: stdin');
    AssertContains(T.Description, 'output past 1 MiB is cut', 'bash: the output cap');
    AssertTrue(Pos('line 1', T.Description) = 0, 'bash: tool is not on line 1 any more');
    AssertTrue(Length(T.Description) < 1900,
      'bash: the description stays short: ' + IntToStr(Length(T.Description)));
    AssertContains(T.Description, 'set `lang` to "python"', 'bash: offers python when it is here');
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
    SetExecuteCodeDefaultLang('powershell');
    RefreshExecuteCodeTool(Reg);
    AssertTrue(Reg.Find('execute_code', T), 'registered');
    {$IFNDEF MSWINDOWS}
    if not CodeLangAvailable('powershell') then
      AssertContains(T.Description, 'python (the default here; powershell is set but not installed)',
        'powershell missing: falls back to Automatic, Python here');
    {$ENDIF}
    SetExecuteCodeDefaultLang('auto');
    RefreshExecuteCodeTool(Reg);
    AssertTrue(Reg.Find('execute_code', T), 'registered');
    AssertContains(T.Description, 'Python 3 script', 'back to auto');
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
  AssertEqStr(Code, Source, 'and run them as written: "`n" is PowerShell''s newline');
  Code := Source + #10 + 'Write-Output `other';
  AssertTrue(PreparePowerShellForExecution(Code, Reason), 'a backtick escape in code is PowerShell''s too');
  Code := 'Write-Output ' + #39 + Source + #39;
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'a backtick as text in single quotes is refused');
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

(* The two PowerShell scripts a Windows chat had refused with `forbidden
   pattern "`" (command substitution)`, as the model wrote them: a "`n"
   newline in Write-Host, and "$j`: ..." -- a backtick keeping the colon
   out of the variable's name. In PowerShell the backtick is the escape
   character, not command substitution; it is refused only where it is
   text handed on, as $( is. *)
procedure TestPowerShellBacktick;
const
  Search =
    '$cat = tool --catalog media | ConvertFrom-Json' + #10 +
    '$cat | ForEach-Object { "$($_.name) : $($_.schema.required -join '', '')" }' + #10 +
    '' + #10 +
    'Write-Host "`n--- SEARCH: product photo ---"' + #10 +
    '$q1 = @{ query = "product photo"; jq_filter = "{models: [.models[0:10][] | {owner: .model.owner, name: .model.name}]}" } | ConvertTo-Json -Depth 10 -Compress' + #10 +
    'tool media__search $q1' + #10;
  Lines =
    '$ErrorActionPreference = ''Stop''' + #10 +
    '$cat = tool --catalog media' + #10 +
    '$lines = $cat -split [char]10' + #10 +
    'for ($i = 0; $i -lt $lines.Count; $i++) {' + #10 +
    '    if ($lines[$i] -match ''predictions'') {' + #10 +
    '        $start = [Math]::Max(0, $i - 1)' + #10 +
    '        $end = [Math]::Min($lines.Count - 1, $i + 10)' + #10 +
    '        for ($j = $start; $j -le $end; $j++) { Write-Output "$j`: $($lines[$j])" }' + #10 +
    '        Write-Output "---"' + #10 +
    '    }' + #10 +
    '}' + #10;
var
  Code, Reason: string;
  Ok: Boolean;
begin
  SetupSandbox;
  Code := Search;
  Ok := PreparePowerShellForExecution(Code, Reason);
  AssertTrue(Ok, 'a "`n" newline in Write-Host is accepted: ' + Reason);
  AssertEqStr(Code, Search, 'and runs as written');
  Code := Lines;
  Ok := PreparePowerShellForExecution(Code, Reason);
  AssertTrue(Ok, '"$j`: ..." is accepted: ' + Reason);
  Code := 'Get-ChildItem . |' + #10 + '  Select-Object Name `' + #10 + '  -First 3';
  Ok := PreparePowerShellForExecution(Code, Reason);
  AssertTrue(Ok, 'a backtick line continuation is accepted: ' + Reason);
  Code := 'Write-Output "tab`there, quote`" inside, dollar `$HOME"';
  Ok := PreparePowerShellForExecution(Code, Reason);
  AssertTrue(Ok, 'escapes in double quotes are accepted: ' + Reason);
  Code := '$s = @"' + #10 + 'a`tb' + #10 + '"@';
  Ok := PreparePowerShellForExecution(Code, Reason);
  AssertTrue(Ok, 'and in a double-quoted here-string: ' + Reason);
  AssertTrue(not ShellAllowed(Search, Reason), 'bash keeps the backtick rule');

  { a backtick that reaches a shell as one stays refused }
  Code := 'bash -c ''echo `id`''';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'a backtick in single quotes, for bash');
  AssertContains(Reason, 'single quotes', 'and says why');
  AssertTrue(Pos('[char]10', Reason) = 0, 'not the old [char]10 advice');
  Code := '$x = @''' + #10 + 'echo `id`' + #10 + '''@' + #10 + 'bash -c $x';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'so in a single-quoted here-string');
  Code := 'bash -c "echo ``id``"';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'an escaped backtick is a backtick in the text');
  Code := 'bash -c "echo `$(id)"';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), '`$( hands bash a $(');
  AssertContains(Reason, '"$("', 'refused for the $( it makes');
  Code := 'bash -c "r`${X}m victim"';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), '`${ hands bash a ${');
  Code := 'bash -c (''r$'' + ''(printf m) victim'')';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'pieces of text are read together');
  Code := 'bash --% -c "echo `id`"';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'after --%');
  Code := 'Write-Output "a`tb';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'a string left open keeps the rule');
  Code := 'Write-Output a#b "`t"';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'so does a # inside a word');
  WriteLn('  ok: PowerShell backticks are its escape character');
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
  Code := 'Write-Output "${env:ProgramFiles(x86)}"; $n = ${env:PATH}';
  Ok := PreparePowerShellForExecution(Code, Reason);
  AssertTrue(Ok, '${name} is a PowerShell variable: ' + Reason);
  Code := 'bash -c ''r${X}m victim''';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), '${ as text in single quotes is refused');
  AssertContains(Reason, '$env:NAME', 'with the PowerShell way');
  AssertTrue(Pos('yes X | head', Reason) = 0, 'not the bash advice');
  Code := 'Write-Output "a`tb"';
  Ok := PreparePowerShellForExecution(Code, Reason);
  AssertTrue(Ok, 'a backtick escape is PowerShell''s: ' + Reason);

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


(* With the backtick allowed as PowerShell's escape character, r`m is a
   word the token denylist did not know: PowerShell reads it as rm and
   deletes the file (Codex P1 on #766). Each blocked word is checked in
   the script as PowerShell reads it too, a command name PowerShell
   builds is refused, and PowerShell's own names for removing things are
   blocked words. What the chat's scripts do stays allowed. *)
procedure TestPowerShellEscapedWords;
  procedure Refused(const Code, Msg: string);
  var
    C, Reason: string;
  begin
    C := Code;
    AssertTrue(not PreparePowerShellForExecution(C, Reason), Msg + ' is refused: ' + Code);
  end;
  procedure Allowed(const Code, Msg: string);
  var
    C, Reason: string;
  begin
    C := Code;
    AssertTrue(PreparePowerShellForExecution(C, Reason), Msg + ' is allowed: ' + Reason);
  end;
var
  Code, Reason: string;
  Pol: TSandboxPolicy;
  Ws: string;
begin
  SetupSandbox;
  Code := 'r`m victim.txt';
  AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'r`m victim.txt is refused');
  AssertContains(Reason, '"rm"', 'as rm');
  AssertContains(Reason, 'backtick escapes resolved', 'saying how it was read');
  Refused('R`e`m`o`v`e-Item victim.txt', 'R`e`m`o`v`e-Item');
  Refused('Remove-Item -Recurse -Force .\x', 'Remove-Item');
  Refused('ri x', 'the alias ri');
  Refused('del x', 'del');
  Refused('erase x', 'erase');
  Refused('rd x', 'rd');
  Refused('rmdir x', 'rmdir');
  Refused('Get-ChildItem *.log | Remove-Item', 'Remove-Item in a pipeline');
  Refused('Stop-Process -Name x', 'Stop-Process');
  Refused('d`el x', 'd`el');
  Refused('f`ormat c:', 'f`ormat');
  Refused('& (''r''+''m'') x', '& (''r''+''m'')');
  Refused('&"r`m" x', '&"r`m"');
  Refused('& "r$x" victim', 'a name built from a variable in a string');
  Refused('& $(''r''+''m'') x', 'a name from a subexpression');
  Refused('. "rm" x', 'dot-sourcing the word');
  Refused('. (''r''+''m'') x', 'dot-sourcing an expression');
  Refused('$c = ''r'' + ''m''; iex "$c x"', 'iex with a built string');
  Refused('Invoke-Expression $s', 'Invoke-Expression');
  Refused('[scriptblock]::Create($s).Invoke()', 'a scriptblock made from a string');
  Refused('Write-Output "$(& (''r''+''m'') x)"', 'a computed call inside a string''s subexpression');

  { the workspace rules read the resolved words too }
  Ws := IncludeTrailingPathDelimiter(GetTempDir) + 'ps-escape-ws';
  ForceDirectories(Ws);
  Pol := Default(TSandboxPolicy);
  Pol.RestrictToWorkspace := True;
  Pol.ShellDenyEnabled := True;
  ConfigureSandbox(Pol, Ws);
  try
    Refused('Get-Content `/etc/passwd', 'an escaped path outside the workspace');
    Refused('Get-Content .`.\secret.txt', 'an escaped .. path');
    Refused('c`d /tmp', 'an escaped cd');
    Allowed('Get-Content notes.txt', 'a path inside the workspace');
  finally
    SetupSandbox;
    RemoveDir(Ws);
  end;

  { what is not a computed call, and what the chat wrote }
  Allowed('$out = & $exe --version 2>&1', 'a plain variable call and 2>&1');
  Allowed('& ''C:\Tools\x.exe'' --help', 'a literal path');
  Allowed('& { Write-Output hi }', 'a script block');
  Allowed('Write-Output "a & b (c)"', '& in a string');
  Allowed('$r = 1..(3)', 'a range');
  Allowed('$a.(''Name'')', 'a member by name');
  Allowed('git status && Write-Output ok', '&&');
  Allowed('Write-Host "`n--- SEARCH ---"', 'a "`n" newline');
  Allowed('for ($j = 0; $j -lt 3; $j++) { Write-Output "$j`: $($l[$j])" }', '"$j`: ..."');
  Allowed('Get-ChildItem . |' + #10 + '  Select-Object Name `' + #10 + '  -First 3', 'a line continuation');
  Allowed('Write-Output "${env:ProgramFiles(x86)}"', '${env:X}');
  Allowed('$b = $env:PASCLAW_BIN; & $b __tool x', 'the prologue''s own call shape');
  WriteLn('  ok: PowerShell words are read with their escapes resolved');
end;

(* A PowerShell script that wrote errors and carried on (Get-Content of a
   file that is not there, then [regex]::Matches on the $null it got)
   came back exit=0. The epilogue makes that exit 1 with a line saying
   so; a script that exits itself keeps its code, as the epilogue runs
   only at the end, after the model's own last line. *)
procedure TestPowerShellEpilogue;
const
  Failing =
    '$html = Get-Content -Raw -Encoding UTF8 "tmp_page.html"' + #10 +
    'Write-Host "=== HTML LENGTH: $($html.Length) ==="' + #10 +
    '[regex]::Matches($html, ''<link[^>]+preload[^>]+>'') | ForEach-Object { $_.Value }';
var
  Body, Epi, Reason, Output: string;
begin
  Body := PrepareScriptBody('powershell', Failing);
  Epi := ScriptEpilogue('powershell');
  AssertTrue(Epi <> '', 'PowerShell has an epilogue');
  AssertEqStr(ScriptEpilogue('bash'), '', 'bash has none');
  AssertEqStr(ScriptEpilogue('python'), '', 'python has none');
  AssertTrue(Pos(#10, Epi) = 0, 'the epilogue is one line');
  AssertContains(ScriptPrologue('powershell'), '$Error.Clear()', 'the prologue starts with no errors');
  AssertTrue(Pos(Failing + #10#10 + Epi + #10, Body) > 0,
    'the epilogue follows the script, after a blank line a trailing backtick cannot reach');
  AssertTrue(Copy(Body, 1, Length(ScriptPrologue('powershell')) + 2 + Length(Failing)) =
    ScriptPrologue('powershell') + '; ' + Failing,
    'the prologue shares the script''s first line, so the script''s lines keep their numbers');
  AssertContains(Epi, '$Error', 'it counts the errors PowerShell recorded');
  AssertContains(Epi, 'exit 1', 'and exits 1 when there are any');
  AssertContains(Epi, '''SilentlyContinue'', ''Ignore''', 'leaving out the ones a command was told to keep quiet');
  AssertContains(Epi, 'NativeCommandError', 'and a native program''s stderr');
  AssertContains(Epi, '''Stop'') -contains [string]$ErrorActionPreference',
    'and everything under Stop, where an error not caught has stopped the script');
  AssertContains(Epi, '$__pcFirst.InvocationInfo.ScriptLineNumber + ''', 'naming the line in the model''s numbering');
  AssertTrue(Pos('ScriptLineNumber - 1', Epi) = 0, 'which is the file''s own now: nothing to subtract');
  AssertContains(Epi, 'carried on after them (non-terminating errors)', 'and saying what happened');
  AssertTrue(Pos('ErrorActionPreference', ScriptPrologue('powershell')) = 0,
    'the script''s own error preference is left alone');
  AssertTrue(Pos('{ $ErrorActionPreference', Epi) + Pos('; $ErrorActionPreference', Epi) = 0,
    'the epilogue only names it');
  AssertTrue((Pos(#96, Epi) = 0) and (Pos('${', Epi) = 0), 'the epilogue uses nothing the denylist reads');
  if FileSearch('pwsh', GetEnvironmentVariable('PATH')) <> '' then
  begin
    SetupSandbox;
    Output := Tool_ExecuteCode('{"lang":"powershell","code":"Get-Content nope-not-here.txt\nWrite-Output after"}', Reason);
    AssertContains(Output, 'exit=1', 'an error the script carried on after is exit 1');
    AssertContains(Output, 'after', 'and the script did carry on');
    AssertContains(Output, 'PowerShell error(s) were written (the first on line 1)', 'with the line');
    Output := Tool_ExecuteCode('{"lang":"powershell","code":"Get-Content nope-not-here.txt\nexit 0"}', Reason);
    AssertContains(Output, 'exit=0', 'an explicit exit 0 is kept');
    Output := Tool_ExecuteCode('{"lang":"powershell","code":"$p = Get-Command nope-not-here -ErrorAction SilentlyContinue\nWrite-Output fine"}', Reason);
    AssertContains(Output, 'exit=0', 'a probe told to keep quiet is no failure');
  end;
  WriteLn('  ok: PowerShell errors a script carried on after are exit 1');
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

  SetExecuteCodeDefaultLang('bash');
  try
    Out_ := Tool_ExecuteCode('{"code":"import json\nimport os\nhtml = \"<b>del</b> ${x}\"\n"}', Err);
    AssertContains(Err, 'this script is Python', 'execute_code says the script is Python');
    AssertContains(Err, 'write_file', 'and names the tool to use');
    AssertTrue(Pos('forbidden', Err) = 0, 'rather than a denylist refusal: ' + Err);
    Out_ := Tool_ExecuteCode('{"code":"rm -rf /tmp/x"}', Err);
    AssertContains(Err, 'forbidden token "rm"', 'a shell script still meets the denylist');
  finally
    SetExecuteCodeDefaultLang('auto');
  end;
  { Under Automatic's Python too: rm is a shell script, run as one, and the
    denylist reads it. }
  Out_ := Tool_ExecuteCode('{"code":"rm -rf /tmp/x"}', Err);
  AssertContains(Err, 'forbidden token "rm"', 'auto: a shell script still meets the denylist');
  WriteLn('  ok: Python or JavaScript sent as a shell script is named as such');
end;

(* Automatic is Python when a Python RUNS here. Fake interpreters on the
   search path: one that answers the probe is python; a Store-alias-like
   stub that prints its message and exits 9009 is not, nor is an empty
   path -- then Automatic is the shell, as before. The probe runs once per
   interpreter and is cached until forgotten. An explicit default and an
   explicit lang still win. *)
{$IFDEF UNIX}
function FakeDir(const Name, Script: string): string;
var
  Sl: TStringList;
begin
  Result := ExcludeTrailingPathDelimiter(IncludeTrailingPathDelimiter(GetTempDir) +
    'pasclaw-ec-' + Name + '-' + IntToStr(GetProcessID));
  ForceDirectories(Result);
  Sl := TStringList.Create;
  try
    Sl.Text := Script;
    Sl.SaveToFile(JoinPath(Result, 'python3'));
  finally
    Sl.Free;
  end;
  fpChmod(JoinPath(Result, 'python3'), &755);
end;

procedure DropFakeDir(const D: string);
begin
  DeleteFile(JoinPath(D, 'python3'));
  DeleteFile(JoinPath(D, 'probes.txt'));
  RemoveDir(D);
end;

function LineCount(const Path: string): Integer;
var
  Sl: TStringList;
begin
  Result := 0;
  if not FileExists(Path) then Exit;
  Sl := TStringList.Create;
  try
    Sl.LoadFromFile(Path);
    Result := Sl.Count;
  finally
    Sl.Free;
  end;
end;
{$ENDIF}

procedure TestAutoPythonDetection;
{$IFDEF UNIX}
var
  Good, Stub, Empty, Note: string;
  Argv: TStringArray;
{$ENDIF}
begin
  AssertTrue(IsStorePythonAlias('C:\Users\me\AppData\Local\Microsoft\WindowsApps\python.exe'),
    'the WindowsApps alias is the Store stub');
  AssertTrue(IsStorePythonAlias('c:\users\me\appdata\local\microsoft\windowsapps\python3.exe'),
    'in any case');
  AssertTrue(not IsStorePythonAlias('C:\Python312\python.exe'), 'a real install is not');
  {$IFDEF MSWINDOWS}
  AssertEqStr(ShellAutoCodeLang, 'powershell', 'Windows without Python: PowerShell, as before');
  {$ELSE}
  AssertEqStr(ShellAutoCodeLang, 'bash', 'unix without Python: bash, as before');
  {$ENDIF}
  {$IFDEF UNIX}
  SetupSandbox;
  Good := FakeDir('goodpy', '#!/bin/sh'#10'echo probe >> "$(dirname "$0")/probes.txt"'#10'echo 1'#10);
  Stub := FakeDir('stubpy', '#!/bin/sh'#10 +
    'echo "Python was not found; run without arguments to install from the Microsoft Store"'#10 +
    'exit 9009'#10);
  Empty := EmptyDir;
  try
    SetExecuteCodeDefaultLang('auto');
    { a Python that runs }
    CodeLangSearchPath := Good;
    ForgetPythonProbe;
    AssertTrue(PythonWorksForAuto, 'a python3 that answers the probe works');
    AssertEqStr(AutoCodeLang, 'python', 'python present: Automatic is python');
    AssertEqStr(ResolveExecuteCodeLang(''), 'python', 'python present: no lang runs python');
    AssertEqStr(ResolveExecuteCodeLang('auto'), 'python', 'python present: auto runs python');
    AssertEqStr(EffectiveCodeLang(Note), 'python', 'effective is python');
    AssertEqStr(Note, '', 'with no fallback note');
    AssertContains(AutoCodeLangDetail, 'python (' + JoinPath(Good, 'python3') + ' was found',
      'the detail names the interpreter that passed');
    AssertContains(CodeLangStatusJSON, '"auto":"python"', 'GET /v1/execute-code/langs: auto is python');
    AssertContains(CodeLangStatusJSON, '"auto_detail":"python (' + JoinPath(Good, 'python3') +
      ' was found', 'with the detail');
    AssertEqStr(CodeLangInterpreter('python'), JoinPath(Good, 'python3'),
      'the interpreter shown is the one that runs');
    AssertEqStr(ResolveExecuteCodeLang('bash'), 'bash', 'an explicit lang still wins');
    AssertEqStr(ResolveExecuteCodeLang('powershell'), 'powershell', 'explicit powershell too');
    SetExecuteCodeDefaultLang('bash');
    AssertEqStr(ResolveExecuteCodeLang(''), 'bash', 'an explicit default still wins');
    SetExecuteCodeDefaultLang('auto');
    { cached: one probe however often it is asked }
    ForgetPythonProbe;
    DeleteFile(JoinPath(Good, 'probes.txt'));
    AutoCodeLang; AutoCodeLang; CodeLangAvailable('python'); AvailableCodeLangs;
    AssertEqStr(IntToStr(LineCount(JoinPath(Good, 'probes.txt'))), '1', 'the probe runs once');
    ForgetPythonProbe;
    AutoCodeLang;
    AssertEqStr(IntToStr(LineCount(JoinPath(Good, 'probes.txt'))), '2', 'and again once forgotten');
    SetExecuteCodeDefaultLang('auto');
    AutoCodeLang;
    AssertEqStr(IntToStr(LineCount(JoinPath(Good, 'probes.txt'))), '2',
      'the same setting applied again keeps the cache');
    { the Store stub: on PATH, but it does not run }
    CodeLangSearchPath := Stub;
    ForgetPythonProbe;
    AssertTrue(not PythonWorksForAuto, 'a stub that exits 9009 is not a Python');
    AssertTrue(not CodeLangAvailable('python'), 'nor available for lang python');
    AssertEqStr(AutoCodeLang, 'bash', 'stub only: Automatic is the shell');
    AssertEqStr(ResolveExecuteCodeLang(''), 'bash', 'stub only: no lang runs bash');
    AssertContains(AutoCodeLangDetail, 'bash (no working Python was found)', 'the detail says why');
    (* A stub first on PATH, a real Python after it: the one that passed
       the probe is what runs, by its full path -- the bare name would
       find the stub again (Codex P2 on #780). *)
    CodeLangSearchPath := Stub + PathSep + Good;
    ForgetPythonProbe;
    AssertEqStr(AutoCodeLang, 'python', 'stub then Python: Automatic is python');
    AssertTrue(BuildExecuteCodeArgv('python', '/tmp/s.py', Argv), 'python argv');
    AssertEqStr(Argv[0], JoinPath(Good, 'python3'), 'the argv runs the Python that passed the probe');
    AssertEqStr(CodeLangInterpreter('python'), JoinPath(Good, 'python3'), 'and that is the one named');
    AssertContains(AutoCodeLangDetail, JoinPath(Good, 'python3'), 'doctor and langs say it too');
    { nothing at all }
    CodeLangSearchPath := Empty;
    ForgetPythonProbe;
    AssertEqStr(AutoCodeLang, 'bash', 'python absent: today''s choice');
    AssertEqStr(ResolveExecuteCodeLang(''), 'bash', 'python absent: no lang runs bash');
  finally
    CodeLangSearchPath := '';
    ForgetPythonProbe;
    SetExecuteCodeDefaultLang('auto');
    DropFakeDir(Good);
    DropFakeDir(Stub);
    RemoveDir(Empty);
  end;
  {$ENDIF}
  WriteLn('  ok: Automatic is Python when a Python runs here, else the shell');
end;

(* Under Automatic's Python, a script that is plainly a shell script runs as
   that shell (what it did before), JavaScript and the like are refused
   with the lang to pass, and anything that might be Python is Python. *)
procedure TestShellUnderAutoPython;
var
  Out_, Err, Sh: string;
begin
  Sh := ShellAutoCodeLang;
  AssertEqStr(ShellScriptLanguage('ls -la'), Sh, 'ls -la is a shell command');
  AssertEqStr(ShellScriptLanguage('echo hi'#10'pwd'#10), Sh, 'echo and pwd');
  AssertEqStr(ShellScriptLanguage('tool --catalog'), Sh, 'the tool function, shell form');
  AssertEqStr(ShellScriptLanguage('cd src && ls'), Sh, 'cd');
  AssertEqStr(ShellScriptLanguage('#!/bin/bash'#10'import json'#10), 'bash', 'a bash shebang');
  AssertEqStr(ShellScriptLanguage('#!/usr/bin/env sh'#10'x'#10), 'bash', 'an sh shebang');
  AssertEqStr(ShellScriptLanguage('#!/usr/bin/env pwsh'#10'x'#10), 'powershell', 'a pwsh shebang');
  AssertEqStr(ShellScriptLanguage('for f in *.txt; do'#10'  wc -l "$f"'#10'done'#10), 'bash', 'a bash loop');
  AssertEqStr(ShellScriptLanguage('if [ -f a ]; then'#10'  echo y'#10'fi'#10), 'bash', 'a bash if');
  AssertEqStr(ShellScriptLanguage('grep -rn foo .'), 'bash', 'grep');
  AssertEqStr(ShellScriptLanguage('export X=1'#10'echo $X'#10), 'bash', 'export');
  AssertEqStr(ShellScriptLanguage('Get-ChildItem | Select-Object Name'), 'powershell', 'a cmdlet');
  AssertEqStr(ShellScriptLanguage('$x = 1'#10'echo $x'#10), 'powershell', 'a PowerShell variable');
  AssertEqStr(ShellScriptLanguage('$env:PATH'), 'powershell', '$env:');
  AssertEqStr(ShellScriptLanguage('ls'#10'Write-Output "x"'#10), 'powershell', 'a cmdlet anywhere');
  { Python, or might be: left alone }
  AssertEqStr(ShellScriptLanguage('print("hi")'), '', 'print(');
  AssertEqStr(ShellScriptLanguage('import os'#10'os.system("ls -la")'#10), '', 'an import');
  AssertEqStr(ShellScriptLanguage('ls -la'#10'import os'#10), '', 'any Python line wins');
  AssertEqStr(ShellScriptLanguage('ls = [1, 2]'#10'print(ls)'#10), '', 'ls as a Python name');
  AssertEqStr(ShellScriptLanguage('cat(x)'), '', 'a call');
  AssertEqStr(ShellScriptLanguage('ls - la'), '', 'an operator');
  AssertEqStr(ShellScriptLanguage('echo = 2'), '', 'an assignment');
  AssertEqStr(ShellScriptLanguage('for f in files:'#10'    echo(f)'#10), '', 'a Python loop');
  AssertEqStr(ShellScriptLanguage('#!/usr/bin/env python3'#10'ls -la'#10), '', 'a python shebang');
  AssertEqStr(ShellScriptLanguage('x = 1'#10'grep -n x'#10), '', 'an assignment first');
  AssertEqStr(ShellScriptLanguage('os.listdir(".")'), '', 'a method call');
  AssertEqStr(ShellScriptLanguage('apt-get install x'#10'Update-Help'#10), 'powershell',
    'Update-Help is a cmdlet');
  AssertEqStr(ShellScriptLanguage('update-alternatives --list'), '', 'a lower-case hyphen command is no cmdlet');
  (* What the measurement found run as Python: a script whose first
     statement sets shell options, with an awk program under it whose
     lines read as Python assignments; and a bare pipeline. *)
  AssertEqStr(ShellScriptLanguage('set -euo pipefail'#10#10'awk '''#10'{'#10'  n = split($2, part, ".")'#10 +
    '  count[ext]++'#10'}'#10''' data.txt | sort'#10), 'bash', 'set -euo pipefail first, then awk');
  AssertEqStr(ShellScriptLanguage('# needs awk'#10'set -e'#10'x = 1'#10), 'bash', 'set -e after a comment');
  AssertEqStr(ShellScriptLanguage('set -o errexit -o nounset'#10'n = 1'#10), 'bash', 'set -o');
  AssertEqStr(ShellScriptLanguage('sort -t, -k2 /etc/passwd | head -3'), 'bash', 'a command piped into a filter');
  AssertEqStr(ShellScriptLanguage('ps aux | grep -c python'), 'bash', 'ps | grep');
  { and what must stay Python's }
  AssertEqStr(ShellScriptLanguage('x = 1'#10'set -e'#10), '', 'set -e is not the first statement');
  AssertEqStr(ShellScriptLanguage('set - e'), '', 'Python''s set minus e');
  AssertEqStr(ShellScriptLanguage('flags | head'), '', 'a bitwise or of two names');
  AssertEqStr(ShellScriptLanguage('a = b | head -3'), '', 'an assignment with a pipe in it');
  AssertEqStr(ShellScriptLanguage('result | sort'), '', 'no argument before the pipe');
  AssertEqStr(ShellScriptLanguage('sort file1'), '', 'a lone command Python might mean: left to Python and the hint');

  if not CodeLangAvailable('python') then
  begin
    WriteLn('  skip: no python here for the auto-python runs');
    Exit;
  end;
  SetupSandbox;
  SetExecuteCodeDefaultLang('auto');
  {$IFNDEF MSWINDOWS}
  Out_ := Tool_ExecuteCode(Args('', 'for i in 1 2; do echo sh-$i; done'), Err);
  AssertEqStr(Err, '', 'auto-python: a bash loop runs: ' + Err);
  AssertContains(Out_, 'sh-2', 'as bash');
  AssertTrue(Copy(Out_, 1, 5) = 'exit=', 'exit= stays first: ' + Out_);
  AssertContains(Out_, 'ran as bash', 'and says it ran as bash');
  Out_ := Tool_ExecuteCode(Args('', 'echo plain'), Err);
  AssertContains(Out_, 'plain', 'echo runs as the shell');
  Out_ := Tool_ExecuteCode(Args('', 'set -euo pipefail'#10'printf ''a b\n'' | awk '''#10'{'#10'  n = split($0, part, " ")'#10 +
    '  print "fields", n'#10'}'''#10), Err);
  AssertEqStr(Err, '', 'auto-python: set -euo pipefail + awk runs: ' + Err);
  AssertContains(Out_, 'exit=0', 'as bash, not a Python SyntaxError: ' + Out_);
  AssertContains(Out_, 'fields 2', 'with its output');
  AssertContains(Out_, 'ran as bash', 'and the note');
  if not CodeLangAvailable('powershell') then
  begin
    Out_ := Tool_ExecuteCode(Args('', 'Get-ChildItem | Select-Object Name'), Err);
    AssertContains(Err, 'this script is powershell, which is not installed here', 'no pwsh: says so');
    AssertContains(Err, 'pass "lang"', 'and to pass lang');
  end;
  {$ENDIF}
  Out_ := Tool_ExecuteCode(Args('', 'print(6 * 7)'), Err);
  AssertEqStr(Err, '', 'auto-python: Python runs');
  AssertContains(Out_, '42', 'as Python');
  AssertTrue(Pos('ran as', Out_) = 0, 'with no shell note');
  Out_ := Tool_ExecuteCode(Args('', 'import fs from ''node:fs'';'#10'import p from ''node:path'';'#10), Err);
  AssertContains(Err, 'this script is JavaScript', 'auto-python: JavaScript is named');
  { a python default set by the operator: the script is Python's, as #763 }
  SetExecuteCodeDefaultLang('python');
  try
    Out_ := Tool_ExecuteCode(Args('', 'echo hi'), Err);
    AssertTrue(Pos('ran as bash', Out_) = 0, 'default python: no shell detection: ' + Out_);
    Out_ := Tool_ExecuteCode(Args('bash', 'echo explicit'), Err);
    AssertContains(Out_, 'explicit', 'an explicit lang still wins');
    AssertTrue(Pos('ran as', Out_) = 0, 'without a note');
  finally
    SetExecuteCodeDefaultLang('auto');
  end;
  WriteLn('  ok: shell scripts under Automatic''s Python run as their shell');
end;

type
  (* A docker-named backend whose answers are scripted: the probe
     (python3 -c "print(1)") gets ProbeCode/ProbeOut, anything else -- the
     script run -- RunCode/RunOut. *)
  TScriptedDockerBackend = class(TInterfacedObject, IShellBackend)
    ProbeCode, RunCode: Integer;
    ProbeOut, RunOut: string;
    Probes: Integer;
    function Name: string;
    function Describe: string;
    procedure StartSession(const SessionId: string);
    procedure CloseSession(const SessionId: string);
    function Exec(const SessionId, Cmd, WorkDir: string; ExtraEnv: TStringList;
      out Output: string): Integer;
  end;

function TScriptedDockerBackend.Name: string;
begin
  Result := 'docker';
end;

function TScriptedDockerBackend.Describe: string;
begin
  Result := 'docker (scripted test)';
end;

procedure TScriptedDockerBackend.StartSession(const SessionId: string);
begin
end;

procedure TScriptedDockerBackend.CloseSession(const SessionId: string);
begin
end;

function TScriptedDockerBackend.Exec(const SessionId, Cmd, WorkDir: string;
  ExtraEnv: TStringList; out Output: string): Integer;
begin
  if Pos('-c "print(1)"', Cmd) > 0 then
  begin
    Inc(Probes);
    Output := ProbeOut;
    Result := ProbeCode;
  end
  else
  begin
    Output := RunOut;
    Result := RunCode;
  end;
end;

(* In a Docker backend a Python script's own exit 127 with "not found" (a
   subprocess that is missing) is not python3 missing: a probe there says
   which (Codex P2 on #780). Only a real launch failure makes Automatic
   bash; a python asked for by name still runs after it, and a python3
   that starts clears the mark. *)
procedure TestBackendPython127;
var
  B: TScriptedDockerBackend;
  Keep: IShellBackend;
  Out_, Err: string;
begin
  SetupSandbox;
  B := TScriptedDockerBackend.Create;
  Keep := B;
  SetActiveShellBackend(Keep);
  try
    SetExecuteCodeDefaultLang('auto');
    ForgetPythonProbe;
    { the script's own 127: python3 itself runs }
    B.RunCode := 127; B.RunOut := 'sh: 1: missing_command: not found';
    B.ProbeCode := 0; B.ProbeOut := '1'#10;
    Out_ := Tool_ExecuteCode(Args('', 'import subprocess, sys'#10 +
      'sys.exit(subprocess.call("missing_command", shell=True))'#10), Err);
    AssertEqStr(Err, '', 'auto in docker: Python runs');
    AssertContains(Out_, 'exit=127', 'and its 127 comes back');
    AssertTrue(B.Probes = 1, 'a probe told the two apart');
    AssertTrue(Pos('python3 is not installed', Out_) = 0, 'no "not installed" claim: ' + Out_);
    AssertEqStr(AutoCodeLang, 'python', 'a script''s own 127 does not flip Automatic');
    { a real launch failure: the probe fails too }
    B.RunOut := 'sh: 1: python3: not found';
    B.ProbeCode := 127; B.ProbeOut := 'sh: 1: python3: not found';
    Out_ := Tool_ExecuteCode(Args('', 'print(1)'), Err);
    AssertContains(Out_, 'python3 is not installed in the shell backend', 'a launch failure says so');
    AssertEqStr(AutoCodeLang, 'bash', 'and Automatic is bash there');
    { lang python by name is not refused by that mark, and a start clears it }
    B.RunCode := 0; B.RunOut := 'ok';
    Out_ := Tool_ExecuteCode(Args('python', 'print(1)'), Err);
    AssertEqStr(Err, '', 'an explicit python still runs: ' + Err);
    AssertContains(Out_, 'exit=0', 'and ran');
    AssertEqStr(AutoCodeLang, 'python', 'python3 started: Automatic is python again');
  finally
    SetActiveShellBackend(nil);
    Keep := nil;
    ForgetPythonProbe;
    SetExecuteCodeDefaultLang('auto');
  end;
  WriteLn('  ok: a Docker script''s own 127 is not a missing python3');
end;

(* Error line numbers are the script's own. The `tool` prologue was line 1
   of the file, so every language reported a line one too high: line 3 of
   the model's script came back as line 4. Run for real, per language. *)
procedure TestLineNumbersAreTheScripts;
var
  Out_, Err, Body: string;
begin
  { where the helper goes }
  Body := PrepareScriptBody('bash', 'echo hi'#10'echo two');
  AssertEqStr(Body, ScriptPrologue('bash') + '; echo hi'#10'echo two', 'bash: in front of line 1, on line 1');
  Body := PrepareScriptBody('bash', '#!/bin/bash'#10'echo hi');
  AssertEqStr(Body, '#!/bin/bash'#10 + ScriptPrologue('bash') + '; echo hi', 'bash: a shebang keeps line 1');
  Body := PrepareScriptBody('bash', '#!/bin/bash');
  AssertEqStr(Body, '#!/bin/bash'#10 + ScriptPrologue('bash') + '; ', 'bash: a shebang alone');
  Body := PrepareScriptBody('node', 'console.log(1)');
  AssertEqStr(Body, 'console.log(1)'#10 + ScriptPrologue('node') + #10, 'node: after the last line');
  Body := PrepareScriptBody('node', 'async function tool (n) { return n }'#10'console.log(1)');
  AssertTrue(Pos('__tool', Body) = 0, 'node: a script with its own tool() keeps it');
  Body := PrepareScriptBody('node', 'const toolbox = 1; function toolkit() {}'#10);
  AssertContains(Body, '__tool', 'node: toolkit() is not tool()');
  SetupSandbox;
  SetExecuteCodeDefaultLang('auto');
  {$IFNDEF MSWINDOWS}
  Out_ := Tool_ExecuteCode(Args('bash', 'echo a'#10#10'nosuchcmd_zz'#10'echo "L=$LINENO"'#10), Err);
  AssertEqStr(Err, '', 'bash ran');
  AssertContains(Out_, 'line 3: nosuchcmd_zz', 'bash: the failing command is on line 3: ' + Out_);
  AssertContains(Out_, 'L=4', 'bash: $LINENO is the script''s');
  Out_ := Tool_ExecuteCode(Args('bash', 'nosuchcmd_one'#10), Err);
  AssertContains(Out_, 'line 1: nosuchcmd_one', 'bash: line 1 is line 1: ' + Out_);
  Out_ := Tool_ExecuteCode(Args('bash', 'echo a'#10'if then'#10), Err);
  AssertContains(Out_, 'line 2: syntax error', 'bash: a syntax error names its line: ' + Out_);
  Out_ := Tool_ExecuteCode(Args('bash', 'type tool | head -1'#10), Err);
  AssertContains(Out_, 'tool is a function', 'bash: tool is still defined');
  {$ENDIF}
  if CodeLangAvailable('python') then
  begin
    Out_ := Tool_ExecuteCode(Args('python', 'x = 1'#10#10'raise ValueError("this is line 3")'#10), Err);
    AssertEqStr(Err, '', 'python ran');
    AssertContains(Out_, 'exit=1', 'python: an uncaught exception is exit 1: ' + Out_);
    AssertContains(Out_, '.py", line 3, in <module>', 'python: the traceback says line 3: ' + Out_);
    AssertTrue(Pos('pasclaw_run', Out_) = 0, 'python: and shows nothing of the runner: ' + Out_);
    AssertTrue(Pos('line 4', Out_) = 0, 'python: not line 4');
    Out_ := Tool_ExecuteCode(Args('python', 'def f():'#10'    return 1 +'#10), Err);
    AssertContains(Out_, '.py", line 2', 'python: a SyntaxError names its line: ' + Out_);
    AssertContains(Out_, 'SyntaxError', 'python: as a SyntaxError');
    AssertTrue(Pos('Traceback', Out_) = 0, 'python: with no traceback of the runner: ' + Out_);
    Out_ := Tool_ExecuteCode(Args('python', 'import sys'#10'print(callable(tool), __name__, len(sys.argv), ' +
      'sys.argv[0] == __file__, __file__.endswith(".py"))'#10'sys.exit(7)'#10), Err);
    AssertContains(Out_, 'exit=7', 'python: sys.exit keeps its code: ' + Out_);
    AssertContains(Out_, 'True __main__ 1 True True', 'python: tool, __main__, argv and __file__ are the script''s: ' + Out_);
  end
  else WriteLn('  skip: no python here');
  if CodeLangAvailable('node') then
  begin
    Out_ := Tool_ExecuteCode(Args('node', 'const a = 1;'#10#10'null.x;'#10), Err);
    AssertEqStr(Err, '', 'node ran');
    AssertContains(Out_, '.js:3'#10, 'node: the error is on line 3: ' + Out_);
    Out_ := Tool_ExecuteCode(Args('node', 'console.log(typeof tool);'#10), Err);
    AssertContains(Out_, 'function', 'node: tool is defined before the script''s first line runs');
  end
  else WriteLn('  skip: no node here');
  if CodeLangAvailable('php') then
  begin
    Out_ := Tool_ExecuteCode(Args('php', 'echo "a\n";'#10#10'nosuch_fn();'#10), Err);
    AssertEqStr(Err, '', 'php ran');
    AssertContains(Out_, '.php:3', 'php, tag added: the error is on line 3: ' + Out_);
    Out_ := Tool_ExecuteCode(Args('php', '<?php'#10'echo "a\n";'#10'nosuch_fn();'#10), Err);
    AssertContains(Out_, '.php:3', 'php, own tag: the error is on line 3: ' + Out_);
    Out_ := Tool_ExecuteCode(Args('php', 'echo is_callable("tool") ? "T" : "F", "\n";'#10), Err);
    AssertContains(Out_, 'T', 'php: tool is defined before the script''s first line runs');
  end
  else WriteLn('  skip: no php here');
  if CodeLangAvailable('pascal') then
  begin
    Out_ := Tool_ExecuteCode(Args('pascal', 'WriteLn(1);'#10#10'WriteLn(nosuch_ident);'#10), Err);
    AssertEqStr(Err, '', 'pascal ran: ' + Err);
    AssertContains(Out_, '.pas(3,', 'pascal statements: the error is on line 3: ' + Out_);
    Out_ := Tool_ExecuteCode(Args('pascal', 'program p;'#10'begin'#10'  WriteLn(nosuch_ident);'#10'end.'#10), Err);
    AssertContains(Out_, '.pas(3,', 'pascal program: the error is on line 3: ' + Out_);
  end
  else WriteLn('  skip: no instantfpc here');
  WriteLn('  ok: error line numbers are the script''s own');
end;

(* Two readings of a script that were plain substring searches (Codex P2 x2
   on #793), now done as the language reads it:

   - "does the script declare its own `tool`?" matched a comment or a
     string holding `function tool(`, and the helper was left out:
     ReferenceError: tool is not defined.
   - "did this PHP end in HTML mode?" matched a `?>` inside a string, and a
     second `<?php` went in front of the helper while PHP was still open:
     unexpected token "<".

   Each case: what PrepareScriptBody makes of it, then the real run. *)
procedure TestToolDeclarationAndPhpMode;
var
  Out_, Err, JsH, PhpH: string;

  { the script gets our helper (Want) or keeps its own; run: prints Expect }
  procedure Js(const Code: string; Want: Boolean; const Expect, Msg: string);
  var
    Body: string;
  begin
    Body := PrepareScriptBody('node', Code);
    AssertTrue((Pos(JsH, Body) > 0) = Want, 'node, ' + Msg + ': helper present=' + BoolToStr(Want, True));
    AssertEqStr(Copy(Body, 1, Length(Code)), Code, 'node, ' + Msg + ': the script itself is untouched');
    if not CodeLangAvailable('node') then Exit;
    Out_ := Tool_ExecuteCode(Args('node', Code), Err);
    AssertEqStr(Err, '', 'node, ' + Msg + ': ran');
    AssertContains(Out_, 'exit=0', 'node, ' + Msg + ': exit 0: ' + Out_);
    AssertContains(Out_, Expect, 'node, ' + Msg + ': prints ' + Expect + ': ' + Out_);
  end;

  (* Want: our helper is appended; Reopen: behind a new opening tag. *)
  procedure Php(const Code: string; Want, Reopen: Boolean; const Expect, Msg: string);
  var
    Body: string;
  begin
    Body := PrepareScriptBody('php', Code);
    AssertTrue((Pos(PhpH, Body) > 0) = Want, 'php, ' + Msg + ': helper present=' + BoolToStr(Want, True));
    if Want then
      AssertTrue((Pos('<?php ' + PhpH, Body) > 0) = Reopen,
        'php, ' + Msg + ': a new opening tag before the helper=' + BoolToStr(Reopen, True) + ': ' +
        Copy(Body, 1, Pos(PhpH, Body) - 1));
    if not CodeLangAvailable('php') then Exit;
    Out_ := Tool_ExecuteCode(Args('php', Code), Err);
    AssertEqStr(Err, '', 'php, ' + Msg + ': ran');
    AssertContains(Out_, 'exit=0', 'php, ' + Msg + ': exit 0: ' + Out_);
    AssertContains(Out_, Expect, 'php, ' + Msg + ': prints ' + Expect + ': ' + Out_);
    AssertTrue(Pos('function tool($name', Out_) = 0, 'php, ' + Msg + ': the helper is not printed as text: ' + Out_);
  end;

begin
  SetupSandbox;
  SetExecuteCodeDefaultLang('auto');
  JsH := ScriptPrologue('node');
  PhpH := ScriptPrologue('php');

  { ---- JavaScript: not a declaration ---- }
  Js('// function tool(name) calls the gateway'#10'console.log("T=" + typeof tool)'#10,
     True, 'T=function', 'the words in a // comment');
  Js('/* our own:'#10'   function tool(name) {}'#10'*/'#10'console.log("T=" + typeof tool)'#10,
     True, 'T=function', 'in a /* */ comment');
  Js('const s = "function tool(x) {}"; const q = ''const tool = 1'';'#10'console.log("T=" + typeof tool)'#10,
     True, 'T=function', 'in strings');
  Js('const s = `function tool(x) { ${1 + 1} } class tool`;'#10'console.log("T=" + typeof tool)'#10,
     True, 'T=function', 'in a template literal');
  Js('const re = /function tool(x)/; const d = 6 / 2 / 1;'#10'console.log("T=" + typeof tool)'#10,
     True, 'T=function', 'in a regex');
  Js('const obj = {}; obj.tool = 1; obj.const = 2;'#10'console.log("T=" + typeof tool)'#10,
     True, 'T=function', 'a property obj.tool');
  Js('class Box { tool(a) { return a } }'#10'const o = { tool(a) { return a }, function: 1 };'#10 +
     'console.log("T=" + typeof tool)'#10,
     True, 'T=function', 'a method called tool');
  Js('function toolbox(a) { return a }'#10'const tools = 1, toolkit = 2;'#10'console.log("T=" + typeof tool)'#10,
     True, 'T=function', 'toolbox and tools');
  Js('const f = function tool(a) { return a };'#10'console.log("T=" + typeof tool)'#10,
     True, 'T=function', 'a function EXPRESSION named tool');
  Js('function outer() { function tool() { return 1 } return tool() }'#10'console.log("T=" + typeof tool)'#10,
     True, 'T=function', 'a tool() inside another function');
  Js('const s = `a ${ [1].map(function (x) { return `b ${x}` }) } function tool(`;'#10 +
     'console.log("T=" + typeof tool)'#10,
     True, 'T=function', 'nested template literals');

  Js('let n = 1; // was: const tool = require("./tool")'#10'/* let tool = 2'#10'var tool = 3 */'#10 +
     'console.log("T=" + typeof tool)'#10,
     True, 'T=function', 'const tool = in comments');
  Js('const re = /let tool = [a-z/]+/g; const half = n => n / 2 / 1;'#10'console.log("T=" + typeof tool)'#10,
     True, 'T=function', 'let tool = in a regex with a / in a class');
  Js('function outer() {'#10'  function tool() { return 1 }'#10'  return tool()'#10'}'#10 +
     'if (outer()) {'#10'  let tool = 2;'#10'}'#10'console.log("T=" + typeof tool)'#10,
     True, 'T=function', 'declarations inside a function and a block, on lines of their own');

  { ---- JavaScript: a declaration, and ours stays out ---- }
  Js('function tool(a) { return "mine" }'#10'console.log("T=" + tool(1))'#10,
     False, 'T=mine', 'function tool(');
  Js('// a comment first'#10'console.log("T=" + tool(1))'#10'function tool (a) { return "mine" }'#10,
     False, 'T=mine', 'function tool ( after its use');
  Js('async function tool(a) { return "mine" }'#10'tool(1).then(v => console.log("T=" + v))'#10,
     False, 'T=mine', 'async function tool(');
  Js('const tool = (a) => "mine";'#10'console.log("T=" + tool(1))'#10,
     False, 'T=mine', 'const tool =');
  Js('let tool = 5'#10'console.log("T=" + tool)'#10,
     False, 'T=5', 'let tool =');
  Js('var tool = 6;'#10'console.log("T=" + tool)'#10,
     False, 'T=6', 'var tool =');
  Js('class tool { static hi() { return "mine" } }'#10'console.log("T=" + tool.hi())'#10,
     False, 'T=mine', 'class tool');
  Js('const s = "x"'#10'function tool(a) { return "mine" }'#10'console.log("T=" + tool(1))'#10,
     False, 'T=mine', 'function tool( on a new line after a statement with no ;');

  { ---- PHP: still in PHP at the end ---- }
  Php('<?php'#10'echo "?>";'#10'echo "T=" . (function_exists("tool") ? "yes" : "no");'#10,
      True, False, 'T=yes', '?> in a "..." string');
  Php('<?php'#10'echo ''?>'';'#10'echo "T=" . (function_exists("tool") ? "yes" : "no");'#10,
      True, False, 'T=yes', '?> in a ''...'' string');
  Php('<?php'#10'/* done ?> */'#10'echo "T=" . (function_exists("tool") ? "yes" : "no");'#10,
      True, False, 'T=yes', '?> in a /* */ comment');
  Php('<?php'#10'$t = <<<TXT'#10'a ?> b'#10'function tool($x) {}'#10'TXT;'#10 +
      'echo "T=" . (function_exists("tool") ? "yes" : "no");'#10,
      True, False, 'T=yes', '?> in a heredoc');
  Php('<?php'#10'$t = <<<''TXT'''#10'  a ?> b'#10'  TXT;'#10 +
      'echo "T=" . (function_exists("tool") ? "yes" : "no");'#10,
      True, False, 'T=yes', '?> in a nowdoc with an indented end');
  Php('<?php'#10'$a = ["k" => "v"]; $s = "x {$a["k"]} \" ?> y";'#10 +
      'echo "T=" . (function_exists("tool") ? "yes" : "no");'#10,
      True, False, 'T=yes', '?> after an interpolated {$a["k"]} and an escaped quote');
  Php('<?php echo "a"; ?>'#10'mid'#10'<?php echo "T=" . (function_exists("tool") ? "yes" : "no");'#10,
      True, False, 'T=yes', 'closed and opened again');
  Php('echo "?>"; echo "T=" . (function_exists("tool") ? "yes" : "no");'#10,
      True, False, 'T=yes', 'no opening tag of its own');

  Php('<?php'#10'$m = ["?>" => "v"]; $s = "a {$m["?>"]} b";'#10 +
      'echo "T=" . (function_exists("tool") ? "yes" : "no");'#10,
      True, False, 'T=yes', '?> as a quoted key inside {$m[...]}');
  Php('<?php $n = 1; ?>'#10'<p>n</p>'#10'<?= "T=" . (function_exists("tool") ? "yes" : "no");'#10,
      True, False, 'T=yes', 'a <?= that is still open at the end');

  { ---- PHP: in HTML at the end ---- }
  Php('<?php echo "T=" . (function_exists("tool") ? "yes" : "no"); ?>'#10'<p>the end</p>'#10,
      True, True, 'T=yes', 'ends in HTML');
  Php('<?php'#10'echo "T=" . (function_exists("tool") ? "yes" : "no"); // done ?>'#10'tail text'#10,
      True, True, 'T=yes', 'a ?> that ends a // comment really closes PHP');
  Php('<?php'#10'echo "T=" . (function_exists("tool") ? "yes" : "no"); # done ?>'#10'tail text'#10,
      True, True, 'T=yes', 'a ?> that ends a # comment really closes PHP');
  Php('<?php $v = "T=" . (function_exists("tool") ? "yes" : "no"); ?>'#10'<b><?= $v ?></b> "<?php" is how it opens'#10,
      True, True, 'T=yes', 'a <?= block, then HTML that mentions <?php in quotes');

  Php('<?php echo "T=" . (function_exists("tool") ? "yes" : "no"); ?>'#10 +
      '<pre>function tool($x) { } class tool { }</pre>'#10,
      True, True, 'T=yes', 'function tool( in the HTML after the code');

  { ---- PHP: its own tool ---- }
  Php('<?php'#10'// function tool($x) would clash'#10'$s = "function tool(";'#10 +
      'echo "T=" . (function_exists("tool") ? "yes" : "no");'#10,
      True, False, 'T=yes', 'function tool( in a comment and a string');
  Php('<?php'#10'class Box { public function tool($a) { return $a; } }'#10 +
      'echo "T=" . (function_exists("tool") ? "yes" : "no");'#10,
      True, False, 'T=yes', 'a method called tool');
  Php('<?php'#10'function toolbox($a) { return $a; }'#10'echo "T=" . (function_exists("tool") ? "yes" : "no");'#10,
      True, False, 'T=yes', 'toolbox');
  Php('<?php'#10'echo "T=" . tool(1);'#10'function tool($a) { return "mine"; }'#10,
      False, False, 'T=mine', 'function tool(');
  Php('<?php'#10'FUNCTION Tool ($a) { return "mine"; }'#10'echo "T=" . tool(1);'#10,
      False, False, 'T=mine', 'FUNCTION Tool (');
  Php('<?php'#10'if (true) { function tool($a) { return "mine"; } }'#10'echo "T=" . tool(1);'#10,
      False, False, 'T=mine', 'function tool( inside an if');
end;

(* A script that reads stdin gets end-of-file at once. Its stdin was a
   pipe nobody wrote to or closed: `cat` or sys.stdin.read() sat there
   until the shell timeout (600 s). *)
procedure TestStdinIsEmpty;
var
  Out_, Err: string;
  T0: TDateTime;
begin
  {$IFNDEF MSWINDOWS}
  SetupSandbox;
  SetShellToolTimeoutMs(6000);
  try
    T0 := Now;
    Out_ := Tool_ExecuteCode(Args('bash', 'cat'#10'echo after-cat'#10), Err);
    AssertEqStr(Err, '', 'bash ran');
    AssertContains(Out_, 'exit=0', 'bash: cat ends: ' + Out_);
    AssertContains(Out_, 'after-cat', 'bash: and the script carries on');
    AssertTrue(MilliSecondsBetween(Now, T0) < 4000, 'bash: at once, not at the timeout');
    if CodeLangAvailable('python') then
    begin
      T0 := Now;
      Out_ := Tool_ExecuteCode(Args('python', 'import sys'#10'print("[%s]" % sys.stdin.read())'#10), Err);
      AssertContains(Out_, 'exit=0', 'python: stdin.read() ends: ' + Out_);
      AssertContains(Out_, '[]', 'python: with nothing');
      AssertTrue(MilliSecondsBetween(Now, T0) < 4000, 'python: at once');
    end;
  finally
    SetShellToolTimeoutMs(0);
  end;
  WriteLn('  ok: a script that reads stdin gets end-of-file');
  {$ENDIF}
end;

(* Output over the 1 MiB cap. The script was killed there and the tool
   said exit=0: the lines after the big print never ran, an `exit 7` was
   lost, and nothing said so. Now it runs to its end, the result has its
   own exit code, and the output ends with what was cut and what to do. *)
procedure TestOutputOverTheCap;
var
  Cfg: TConfig;
  D, Out_, Err, Tail, InCtx: string;
  WasCut: Boolean;
begin
  {$IFNDEF MSWINDOWS}
  D := ExcludeTrailingPathDelimiter(IncludeTrailingPathDelimiter(GetTempDir) +
         'pasclaw-ec-cap-' + IntToStr(GetProcessID));
  ForceDirectories(D);
  Cfg := LoadConfig;
  try
    ConfigureSandbox(Cfg.Sandbox, D);
    Out_ := Tool_ExecuteCode(Args('bash', 'seq 1 300000'#10'echo done > after.txt'#10'exit 7'#10), Err);
    AssertEqStr(Err, '', 'bash ran');
    AssertTrue(Copy(Out_, 1, 7) = 'exit=7'#10, 'bash: the script''s own exit code: ' + Copy(Out_, 1, 20));
    AssertTrue(FileExists(JoinPath(D, 'after.txt')), 'bash: the line after the big print ran');
    DeleteFile(JoinPath(D, 'after.txt'));
    Tail := Copy(Out_, Length(Out_) - 400, 401);
    AssertContains(Tail, 'output truncated: only the first 1048576 of 1988895 bytes are shown',
      'bash: the result says the output was cut');
    AssertContains(Tail, 'The command kept running to its end', 'bash: and that the script finished');
    AssertContains(Tail, 'Write large output to a file', 'bash: and what to do instead');
    { What the model is shown of that megabyte (the loop's own output cap:
      a head and a tail) still has the exit code and the note. }
    InCtx := StashAndMaybeTruncate(Out_, DefaultToolOutputCap, WasCut);
    AssertTrue(WasCut and (Length(InCtx) < 2 * DefaultToolOutputCap), 'the loop cuts it for the model');
    AssertContains(InCtx, 'exit=7', 'in context: the exit code');
    AssertContains(InCtx, 'output truncated: only the first 1048576 of 1988895 bytes are shown',
      'in context: the note');
    if CodeLangAvailable('python') then
    begin
      Out_ := Tool_ExecuteCode(Args('python', 'import sys'#10'for i in range(300000):'#10'    print(i)'#10 +
        'open("after.txt", "w").write("done")'#10'sys.exit(7)'#10), Err);
      AssertTrue(Copy(Out_, 1, 7) = 'exit=7'#10, 'python: the script''s own exit code: ' + Copy(Out_, 1, 20));
      AssertTrue(FileExists(JoinPath(D, 'after.txt')), 'python: the line after the big print ran');
      DeleteFile(JoinPath(D, 'after.txt'));
      AssertContains(Copy(Out_, Length(Out_) - 400, 401), 'output truncated: only the first 1048576 of',
        'python: the result says the output was cut');
    end;
    { output that never ends: stopped, non-zero, and said }
    Out_ := Tool_ExecuteCode(Args('bash', 'yes flood'#10'echo done > after.txt'#10), Err);
    AssertTrue(Copy(Out_, 1, 9) = 'exit=124'#10, 'endless output: exit 124, never 0: ' + Copy(Out_, 1, 20));
    AssertTrue(not FileExists(JoinPath(D, 'after.txt')), 'endless output: the script was stopped');
    Tail := Copy(Out_, Length(Out_) - 400, 401);
    AssertContains(Tail, 'stopped: the command printed more than 67108864 bytes and was killed',
      'endless output: the result says it was stopped');
    AssertContains(Tail, 'It did NOT finish', 'endless output: and that it did not finish');
    AssertContains(Tail, 'Write large output to a file', 'endless output: and what to do instead');
  finally
    ConfigureSandbox(Cfg.Sandbox, '');
    Cfg.Free;
    RemoveDir(D);
  end;
  WriteLn('  ok: output over the cap is cut and said, with the script''s own exit code');
  {$ENDIF}
end;

(* No lang, and the language Automatic picked cannot parse the script: the
   result says which language it ran as and to pass lang. It was a bare
   Python SyntaxError. *)
procedure TestWrongLanguageNote;
const
  Others = 'python, bash, node';
var
  Out_, Err, N: string;
begin
  N := WrongLanguageNote('python', 'Automatic: Python was found on this machine', 'find . -name x |'#10,
    '  File "/t/x.py", line 1'#10'SyntaxError: invalid syntax'#10, Others);
  AssertContains(N, 'no "lang" was given, so this ran as python (Automatic: Python was found on this machine)',
    'a SyntaxError: says what it ran as');
  AssertContains(N, '"lang":"bash" for a shell script', 'and names bash');
  AssertContains(N, 'Languages that run here: python, bash, node.', 'and what runs here');
  AssertTrue(WrongLanguageNote('python', 'w', 'x', 'IndentationError: unexpected indent', Others) <> '',
    'an IndentationError too');
  AssertTrue(WrongLanguageNote('python', 'w', 'x = 1'#10'sort file1 file2'#10,
    'NameError: name ''sort'' is not defined. Did you mean: ''sorted''?', Others) <> '',
    'a NameError for the word a line starts with, as a command would');
  AssertEqStr(WrongLanguageNote('python', 'w', 'print(sort)'#10,
    'NameError: name ''sort'' is not defined', Others), '', 'a NameError inside real Python: no note');
  AssertEqStr(WrongLanguageNote('python', 'w', 'x = sortd(y)'#10,
    'NameError: name ''sortd'' is not defined', Others), '', 'a misspelt function: no note');
  AssertEqStr(WrongLanguageNote('python', 'w', 'raise ValueError(1)',
    'ValueError: 1', Others), '', 'an ordinary exception: no note');
  AssertTrue(Pos('"lang":"bash"', WrongLanguageNote('python', 'w', 'x', 'SyntaxError: x', 'python, node')) = 0,
    'bash is offered only where it runs');
  AssertContains(WrongLanguageNote('bash', 'the default here', 'x', 'x.sh: line 1: syntax error near', Others),
    'so this ran as bash (the default here)', 'bash''s own parse failure');
  AssertEqStr(WrongLanguageNote('bash', 'w', 'x', 'x.sh: line 1: foo: command not found', Others), '',
    'a missing command is not a parse failure');
  AssertTrue(WrongLanguageNote('node', 'w', 'x', 'SyntaxError: Unexpected identifier', Others) <> '', 'node');
  AssertTrue(WrongLanguageNote('php', 'w', 'x', 'PHP Parse error:  syntax error, unexpected', Others) <> '', 'php');
  if not CodeLangAvailable('python') then
  begin
    WriteLn('  skip: no python here for the wrong-language runs');
    Exit;
  end;
  SetupSandbox;
  SetExecuteCodeDefaultLang('auto');
  { not caught by the detection (a lone command Python might mean) }
  Out_ := Tool_ExecuteCode(Args('', 'x = 1'#10'sort file1 file2'#10), Err);
  AssertEqStr(Err, '', 'it ran');
  AssertContains(Out_, 'SyntaxError', 'as Python, which cannot parse it: ' + Out_);
  AssertContains(Out_, '(note: no "lang" was given, so this ran as python (Automatic: Python was found',
    'and the result says so: ' + Out_);
  AssertContains(Out_, '"lang":"bash" for a shell script', 'with what to pass');
  { an explicit lang: the caller chose, nothing to say }
  Out_ := Tool_ExecuteCode(Args('python', 'x = 1'#10'sort file1 file2'#10), Err);
  AssertContains(Out_, 'SyntaxError', 'explicit python: still a SyntaxError');
  AssertTrue(Pos('no "lang" was given', Out_) = 0, 'explicit python: no note: ' + Out_);
  { real Python that fails in an ordinary way }
  Out_ := Tool_ExecuteCode(Args('', 'import os'#10'raise KeyError("k")'#10), Err);
  AssertContains(Out_, 'KeyError', 'a Python error');
  AssertTrue(Pos('no "lang" was given', Out_) = 0, 'an ordinary failure: no note: ' + Out_);
  { and one that succeeds }
  Out_ := Tool_ExecuteCode(Args('', 'print("SyntaxError: just text")'#10), Err);
  AssertTrue(Pos('no "lang" was given', Out_) = 0, 'exit 0: no note: ' + Out_);
  WriteLn('  ok: a script the default language cannot parse is told which language it ran as');
end;

(* Wording only: bash arithmetic is refused by the "$(" rule; the message
   called it command substitution. The rule is unchanged. *)
procedure TestArithmeticRefusalWording;
var
  Reason: string;
begin
  SetupSandbox;
  AssertTrue(not ShellAllowed('echo $((1 + 2))', Reason), 'arithmetic expansion is still refused');
  AssertContains(Reason, 'forbidden pattern "$("', 'by the same pattern');
  AssertContains(Reason, 'arithmetic expansion $((...))', 'named for what it is: ' + Reason);
  AssertTrue(not ShellAllowed('echo $(whoami)', Reason), 'command substitution is still refused');
  AssertContains(Reason, '(command substitution;', 'and still named command substitution: ' + Reason);
  AssertTrue(not ShellAllowed('echo $(whoami) $((1 + 2))', Reason), 'both: refused');
  AssertContains(Reason, '(command substitution;', 'the first hit names it: ' + Reason);
  WriteLn('  ok: arithmetic expansion is named as such in its refusal');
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
  TestForeignMoreLanguages;
  TestDetectionOnlyUnderShellDefaults;
  TestPythonFutureImports;
  TestPhpRun;
  TestPascalRun;
  TestNewLangsFallback;
  TestPowerShellNewlineDelimiter;
  TestPowerShellSubexpression;
  TestPowerShellBacktick;
  TestPowerShellEscapedWords;
  TestPowerShellEpilogue;
  TestAutoPythonDetection;
  TestShellUnderAutoPython;
  TestBackendPython127;
  TestLineNumbersAreTheScripts;
  TestToolDeclarationAndPhpMode;
  TestStdinIsEmpty;
  TestOutputOverTheCap;
  TestWrongLanguageNote;
  TestArithmeticRefusalWording;
  TestMissingCodeArg;
  TestArgvNeedsQuoting;
  WriteLn('execute_code_tests: OK');
end.
