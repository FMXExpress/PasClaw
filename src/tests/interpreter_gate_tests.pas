program interpreter_gate_tests;
(*
  execute_code's Automatic language and the question a script in another
  language asks, by where scripts run:

    Docker backend                     Automatic: Python when it is there,
                                       else the shell. Nothing is asked:
                                       the container is the boundary.
    local, restrict_to_workspace off   Automatic: Python when found, else
                                       the shell. Nothing is asked.
    local, restrict_to_workspace on    Automatic: the shell. A python,
                                       node, php or pascal script, and a
                                       shell command that starts an
                                       interpreter, asks the operator; with
                                       nobody to ask it is refused.

  The shell denylist and the workspace shell rules read shell text only, so
  with the restriction on a script they do not read needs a yes.

    - ShellStartsInterpreter: the word that starts an interpreter, and the
      commands that only mention one;
    - the matrix: five setups by four ways of calling execute_code;
    - the question: allowed runs, declined does not, nobody refuses, "allow
      for this session", a permissions allow rule, ask-before never/always;
    - shell_exec and a bash script that start an interpreter;
    - every surface (description, enum, the system prompt, the code-mode
      section, the langs JSON) flips together when the restriction or the
      backend changes.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes,
  PasClaw.Utils,
  PasClaw.Config,
  PasClaw.JSON,
  PasClaw.Providers.Types,
  PasClaw.Shell.Backend,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.Sandbox,
  PasClaw.Tools.CodeLang,
  PasClaw.Tools.Shell,
  PasClaw.Tools.ExecuteCode,
  PasClaw.Agent.Mode,
  PasClaw.Agent.Prompt,
  PasClaw.MCP.Disclosure,
  PasClaw.Tools.ToolLoop,
  PasClaw.Permissions;

var
  GAsked: Integer = 0;
  GWs: string = '';

procedure Fail_(const Msg: string); begin WriteLn('FAIL: ' + Msg); Halt(1); end;
procedure AssertTrue(Cond: Boolean; const Msg: string); begin if not Cond then Fail_(Msg); end;
procedure AssertEqInt(Got, Want: Integer; const Msg: string);
begin if Got <> Want then Fail_(Format('%s (got %d, want %d)', [Msg, Got, Want])); end;
procedure AssertEqStr(const Got, Want, Msg: string);
begin if Got <> Want then Fail_(Msg + ' (got "' + Got + '", want "' + Want + '")'); end;
procedure AssertContains(const Hay, Needle, Msg: string);
begin if Pos(Needle, Hay) <= 0 then Fail_(Msg + ' (needle "' + Needle + '" missing from "' + Hay + '")'); end;
procedure AssertMissing(const Hay, Needle, Msg: string);
begin if Pos(Needle, Hay) > 0 then Fail_(Msg + ' ("' + Needle + '" is in "' + Hay + '")'); end;

type
  TFakeAsker = class
  public
    Answer: TAskAnswer;
    LastTool, LastArgs, LastReason: string;
    function Ask(const ToolName, ArgsJSON, Resource, Reason: string): TAskAnswer;
  end;

  { Runs nothing and answers exit 0: a container that has what is asked of it. }
  TFakeDocker = class(TInterfacedObject, IShellBackend)
    Ran: Integer;
    function Name: string;
    function Describe: string;
    procedure StartSession(const SessionId: string);
    procedure CloseSession(const SessionId: string);
    function Exec(const SessionId, Cmd, WorkDir: string; ExtraEnv: TStringList;
      out Output: string): Integer;
  end;

function TFakeAsker.Ask(const ToolName, ArgsJSON, Resource, Reason: string): TAskAnswer;
begin
  Inc(GAsked);
  LastTool := ToolName; LastArgs := ArgsJSON; LastReason := Reason;
  Result := Answer;
end;

function TFakeDocker.Name: string; begin Result := 'docker'; end;
function TFakeDocker.Describe: string; begin Result := 'docker (test)'; end;
procedure TFakeDocker.StartSession(const SessionId: string); begin end;
procedure TFakeDocker.CloseSession(const SessionId: string); begin end;
function TFakeDocker.Exec(const SessionId, Cmd, WorkDir: string; ExtraEnv: TStringList;
  out Output: string): Integer;
begin
  Output := 'in-docker';
  Result := 0;
  { execute_code's two questions about a container (what its image holds,
    whether this executable starts there) are not the script: not counted,
    and this answer teaches it nothing. }
  if (Pos('pc-probe-done', Cmd) > 0) or
     ((ExtraEnv <> nil) and (ExtraEnv.IndexOfName('PASCLAW_PROBE_EXEC') >= 0)) then Exit;
  Inc(Ran);
end;

{ restrict_to_workspace on or off, the workspace GWs either way. }
procedure Restrict(TurnOn: Boolean);
var
  Pol: TSandboxPolicy;
begin
  Pol := Default(TSandboxPolicy);
  Pol.RestrictToWorkspace := TurnOn;
  Pol.ShellDenyEnabled := True;
  ConfigureSandbox(Pol, GWs);
end;

function Marker(const Name: string): string;
begin
  Result := JoinPath(GWs, Name);
end;

function Took(const Name: string): Boolean;
begin
  Result := FileExists(Marker(Name));
  if Result then DeleteFile(Marker(Name));
end;

function Args(const Lang, Code: string): string;
begin
  Result := '{"code":"' + JsonEscape(Code) + '"';
  if Lang <> '' then Result := Result + ',"lang":"' + Lang + '"';
  Result := Result + '}';
end;

function EmptyDir: string;
begin
  Result := JoinPath(GWs, 'nopath');
  ForceDirectories(Result);
end;

{ ---- the scanner ---- }

procedure Starts(const Cmd, Want: string);
var
  Name: string;
begin
  AssertTrue(ShellStartsInterpreter(Cmd, Name), 'starts an interpreter: ' + Cmd);
  AssertEqStr(Name, Want, 'the word, in: ' + Cmd);
end;

procedure StartsNone(const Cmd: string);
var
  Name: string;
begin
  AssertTrue(not ShellStartsInterpreter(Cmd, Name),
    'starts no interpreter: ' + Cmd + ' (read "' + Name + '")');
  AssertEqStr(Name, '', 'no word, in: ' + Cmd);
end;

procedure TestScanner;
begin
  Starts('python3 build.py', 'python3');
  Starts('python script.py', 'python');
  Starts('python3.11 -m http.server', 'python3.11');
  Starts('py -3 x.py', 'py');
  Starts('pypy3 x.py', 'pypy3');
  Starts('/usr/bin/python3 x.py', '/usr/bin/python3');
  Starts('./venv/bin/python x.py', './venv/bin/python');
  Starts('C:\Python312\python.exe x.py', 'C:\Python312\python.exe');
  Starts('"C:\Program Files\Python312\python.exe" x.py', 'C:\Program Files\Python312\python.exe');
  Starts('node app.js', 'node');
  Starts('nodejs app.js', 'nodejs');
  Starts('deno run x.ts', 'deno');
  Starts('bun x.ts', 'bun');
  Starts('perl -e ''print 1''', 'perl');
  Starts('ruby x.rb', 'ruby');
  Starts('php artisan migrate', 'php');
  Starts('lua5.4 x.lua', 'lua5.4');
  Starts('instantfpc x.pas', 'instantfpc');
  Starts('tclsh x.tcl', 'tclsh');
  Starts('osascript -e ''beep''', 'osascript');
  Starts('Rscript x.R', 'Rscript');
  Starts('ls && python3 x.py', 'python3');
  Starts('ls; node x.js', 'node');
  Starts('cat data.json | python3 -m json.tool', 'python3');
  Starts('echo start'#10'python3 x.py'#10'echo done', 'python3');
  Starts('env python3 x.py', 'python3');
  Starts('/usr/bin/env python3 x.py', 'python3');
  Starts('PYTHONPATH=lib python3 x.py', 'python3');
  Starts('env -i FOO=1 python3 x.py', 'python3');
  Starts('nohup python3 x.py &', 'python3');
  Starts('timeout 30 python3 x.py', 'python3');
  Starts('nice -n 5 node x.js', 'node');
  Starts('time python3 x.py', 'python3');
  Starts('exec python3 x.py', 'python3');
  Starts('xargs -n 1 python3 x.py', 'python3');
  Starts('find . -name "*.py" -exec python3 {} \;', 'python3');
  Starts('if [ -f x.py ]; then python3 x.py; fi', 'python3');
  Starts('for f in a b; do node $f; done', 'node');
  Starts('bash -c "python3 x.py"', 'python3');
  Starts('sh -c ''ls; node x.js''', 'node');
  Starts('bash -lc "python3 x.py"', 'python3');
  Starts('cmd /c python x.py', 'python');
  Starts('powershell -Command "python x.py"', 'python');
  Starts('& python x.py', 'python');
  Starts('Start-Process python -ArgumentList x.py', 'python');
  Starts('x=$(python3 -c "print(1)")', 'python3');
  Starts('echo "today is $(python3 -c ''print(1)'')"', 'python3');
  Starts('(python3 x.py)', 'python3');
  Starts('{ python3 x.py; }', 'python3');
  Starts('python3 - <<''EOF'''#10'print(1)'#10'EOF', 'python3');
  Starts('bash <<EOF'#10'python3 x.py'#10'EOF', 'python3');
  Starts('"python3" x.py', 'python3');
  Starts('PYTHON3 x.py', 'PYTHON3');

  { the five the brief names, and their neighbours }
  StartsNone('grep python file');
  StartsNone('echo "python"');
  StartsNone('cat python-notes.txt');
  StartsNone('ls python-notes.txt');
  StartsNone('cat nodes.json');
  StartsNone('grep -E "error|python" app.log');
  StartsNone('grep -E ''warn|node|php'' app.log');
  StartsNone('echo the format is python');
  StartsNone('echo "run: python3 x.py"');
  StartsNone('echo ''first; python3 x.py''');
  StartsNone('ls | grep python');
  StartsNone('cat notes.txt > python');
  StartsNone('which python3');
  StartsNone('pip list');
  StartsNone('python3-config --cflags');
  StartsNone('pythonic --help');
  StartsNone('nodemon-notes');
  StartsNone('./node_modules/.bin/eslint .');
  StartsNone('git log --author=python');
  StartsNone('find . -name python');
  StartsNone('# python3 x.py');
  StartsNone('ls # then python3 x.py');
  StartsNone('cat <<''EOF'' > notes.txt'#10'python is a language'#10'node too'#10'EOF');
  StartsNone('bash build.sh "python"');
  StartsNone('mkdir php');
  StartsNone('$python = 1');
  StartsNone('ls 2>&1');
  StartsNone('');
  WriteLn('  ok: the word that starts an interpreter, and the commands that only mention one');
end;

(* What stands between a wrapper and the command it runs: its options,
   the words those options take, its own arguments. Each line in the first
   half ran unasked when the scan stopped at the first word that was not
   an option. *)
procedure TestWrappers;
begin
  { env }
  Starts('env -u PYTHONPATH python3 build.py', 'python3');
  Starts('env --unset=PYTHONPATH python3 build.py', 'python3');
  Starts('env --unset PYTHONPATH python3 build.py', 'python3');
  Starts('env -C /tmp python3 x.py', 'python3');
  Starts('env -i python3 x.py', 'python3');
  Starts('env - python3 x.py', 'python3');
  Starts('env -iu HOME python3 x.py', 'python3');
  Starts('env -uHOME python3 x.py', 'python3');
  Starts('env -i A=1 B=2 node x.js', 'node');
  Starts('env -- python3 x.py', 'python3');
  Starts('env -S "python3 x.py"', 'python3');
  Starts('env -S"python3 x.py"', 'python3');
  Starts('env --split-string="python3 x.py"', 'python3');
  Starts('env --split-string "python3 x.py"', 'python3');
  Starts('env -S python3', 'python3');
  Starts('env -u A -u B python3 x.py', 'python3');
  Starts('FOO=1 env BAR=2 python3 x.py', 'python3');
  Starts('env --mystery PYTHONPATH python3 x.py', 'python3');
  Starts('env --mystery python3 x.py', 'python3');
  { timeout }
  Starts('timeout -s KILL 5 python3 x.py', 'python3');
  Starts('timeout --signal=KILL 5 python3 x.py', 'python3');
  Starts('timeout --signal KILL 5s python3 x.py', 'python3');
  Starts('timeout -k 3 -s TERM 10 node x.js', 'node');
  Starts('timeout --foreground --preserve-status 5 python3 x.py', 'python3');
  Starts('timeout 5 env -u X python3 x.py', 'python3');
  { nice, ionice, chrt, taskset, stdbuf }
  Starts('nice python3 x.py', 'python3');
  Starts('nice -n 5 python3 x.py', 'python3');
  Starts('nice -10 python3 x.py', 'python3');
  Starts('nice --adjustment=5 python3 x.py', 'python3');
  Starts('nice --adjustment 5 python3 x.py', 'python3');
  Starts('ionice -c 2 -n 0 python3 x.py', 'python3');
  Starts('ionice -c2 -n0 python3 x.py', 'python3');
  Starts('ionice -t -c 3 node x.js', 'node');
  Starts('chrt -f 10 python3 x.py', 'python3');
  Starts('chrt 10 python3 x.py', 'python3');
  Starts('taskset 0x3 python3 x.py', 'python3');
  Starts('taskset -c 0,1 python3 x.py', 'python3');
  Starts('stdbuf -oL python3 x.py', 'python3');
  Starts('stdbuf -o L -e 0 python3 x.py', 'python3');
  Starts('stdbuf --output=L python3 x.py', 'python3');
  { nohup, setsid, time, command, exec }
  Starts('nohup python3 x.py', 'python3');
  Starts('setsid python3 x.py', 'python3');
  Starts('setsid -f -w python3 x.py', 'python3');
  Starts('time -p python3 x.py', 'python3');
  Starts('/usr/bin/time -f "%e" -o t.txt python3 x.py', 'python3');
  Starts('command python3 x.py', 'python3');
  Starts('command -p python3 x.py', 'python3');
  Starts('exec -a worker python3 x.py', 'python3');
  Starts('exec -c python3 x.py', 'python3');
  { xargs, watch, parallel, busybox }
  Starts('ls | xargs python3', 'python3');
  Starts('ls | xargs -I {} python3 {}', 'python3');
  Starts('ls | xargs -I{} -P 4 python3 {}', 'python3');
  Starts('ls | xargs -0 -n 1 -P 2 python3', 'python3');
  Starts('ls | xargs --max-args 1 python3', 'python3');
  Starts('ls | xargs --replace python3 {}', 'python3');
  Starts('ls | xargs -a list.txt -d , node', 'node');
  Starts('watch -n 5 python3 x.py', 'python3');
  Starts('watch --interval 5 -d python3 x.py', 'python3');
  Starts('watch "python3 x.py"', 'python3');
  Starts('parallel python3 {} ::: a b', 'python3');
  Starts('parallel -j 4 python3 {} ::: a b', 'python3');
  Starts('parallel --jobs 4 --unknown-thing 3 python3 {} ::: a', 'python3');
  Starts('busybox sh -c "python3 x.py"', 'python3');
  Starts('busybox env python3 x.py', 'python3');
  { wrappers in a row, and by path }
  Starts('nohup nice -n 5 timeout -s INT 30 env -u X python3 x.py', 'python3');
  Starts('/usr/bin/env -u X /usr/bin/python3 x.py', '/usr/bin/python3');
  Starts('/usr/bin/timeout -k 1 5 ./venv/bin/python x.py', './venv/bin/python');
  { find }
  Starts('find . -name "*.txt" -exec python3 fix.py {} +', 'python3');
  Starts('find . -execdir node x.js {} \;', 'node');
  Starts('find . -ok perl -pi -e s/a/b/ {} \;', 'perl');
  Starts('find . -exec env -u X python3 {} \;', 'python3');
  { a shell behind a wrapper, and what it is handed }
  Starts('env bash -c "python3 x.py"', 'python3');
  Starts('timeout -s KILL 5 sh -c ''python3 x.py''', 'python3');
  Starts('env -u X bash -o pipefail -c "node x.js"', 'node');
  Starts('bash -c python3', 'python3');
  Starts('bash <<< "python3 x.py"', 'python3');
  Starts('env bash <<< "python3 x.py"', 'python3');
  Starts('sh <<<''node x.js''', 'node');
  Starts('timeout 5 bash -s <<< "python3 x.py"', 'python3');
  Starts('mytool <<< "python3 x.py"', 'python3');
  Starts('cat <(python3 gen.py)', 'python3');
  Starts('diff <(python3 a.py) <(node b.js)', 'python3');
  Starts('tee >(python3 sink.py)', 'python3');
  { Windows }
  Starts('cmd /c python x.py', 'python');
  Starts('cmd.exe /d /s /c "python x.py"', 'python');
  Starts('cmd /k python', 'python');
  Starts('start python x.py', 'python');
  Starts('start /b python x.py', 'python');
  Starts('start /b /wait python x.py', 'python');
  Starts('start "build" python x.py', 'python');
  Starts('start "build" /min /d C:\work python.exe x.py', 'python.exe');
  Starts('start "" "C:\Python312\python.exe" x.py', 'C:\Python312\python.exe');
  Starts('call python x.py', 'python');
  Starts('powershell -Command "python x.py"', 'python');
  Starts('powershell -NoProfile -ExecutionPolicy Bypass -Command "python x.py"', 'python');
  Starts('powershell -exec bypass -c "python x.py"', 'python');
  Starts('pwsh -c python x.py', 'python');
  Starts('pwsh -NoLogo -Command python x.py', 'python');
  Starts('powershell python x.py', 'python');
  Starts('powershell "python x.py"', 'python');
  Starts('powershell -Command { python x.py }', 'python');
  Starts('& python x.py', 'python');
  Starts('& "C:\Python312\python.exe" x.py', 'C:\Python312\python.exe');
  Starts('Start-Process python', 'python');
  Starts('Start-Process -FilePath python -ArgumentList x.py', 'python');
  Starts('Start-Process -Wait -NoNewWindow -FilePath node -ArgumentList x.js', 'node');
  Starts('Start-Process -ArgumentList x.py -FilePath python', 'python');
  Starts('Start-Process -WorkingDirectory C:\w -Wait python x.py', 'python');
  Starts('saps python x.py', 'python');
  Starts('wsl python3 x.py', 'python3');
  Starts('wsl -d Ubuntu -u me -- python3 x.py', 'python3');
  Starts('wsl -e python3 x.py', 'python3');

  { the other direction: an option's word, a wrapper's own argument, a
    question about an interpreter, a mention }
  StartsNone('env');
  StartsNone('env | grep PYTHONPATH');
  StartsNone('env | grep -i python');
  StartsNone('env -u PYTHONPATH make');
  StartsNone('env -u python3 make');
  StartsNone('env PYTHON=python3 make');
  StartsNone('env -C python make');
  StartsNone('env -S "cat python.txt"');
  StartsNone('timeout 5 cat python.txt');
  StartsNone('timeout 5 grep python notes.txt');
  StartsNone('timeout -s KILL 5 grep node notes.txt');
  StartsNone('timeout --foreground 5 grep python notes.txt');
  StartsNone('timeout -k 2 5 ls python');
  StartsNone('nice -n 5 grep python notes.txt');
  StartsNone('nice -10 make');
  StartsNone('ionice -c 2 -n 0 grep perl notes.txt');
  StartsNone('stdbuf -oL grep ruby notes.txt');
  StartsNone('nohup make python');
  StartsNone('time -p grep python notes.txt');
  StartsNone('exec -a python make');
  StartsNone('command -v python3');
  StartsNone('command -V node');
  StartsNone('command -pv python3');
  StartsNone('which python3');
  StartsNone('type python3');
  StartsNone('man python3');
  StartsNone('whereis node');
  StartsNone('hash python3');
  StartsNone('apt-cache show python3');
  StartsNone('ls | xargs -n 1 grep python');
  StartsNone('ls | xargs -I {} cat {} python.txt');
  StartsNone('ls | xargs -d python cat');
  StartsNone('watch -n 5 ls python');
  StartsNone('find . -name "*.py"');
  StartsNone('find . -name python -type d');
  StartsNone('find . -name "*.py" -exec grep python {} \;');
  StartsNone('find . -exec cat {} \; -name node');
  StartsNone('echo node > x');
  StartsNone('echo python3 >> log.txt');
  StartsNone('git log --grep=python');
  StartsNone('git log --grep python');
  StartsNone('git commit -m "run python3 in ci"');
  StartsNone('bash build.sh python');
  StartsNone('bash -c "grep python notes.txt"');
  StartsNone('env bash -c "ls nodes"');
  StartsNone('bash <<< "grep python notes.txt"');
  StartsNone('grep fun <<< "python is fun"');
  StartsNone('cat <<< "python3 x.py"');
  StartsNone('read a b <<< "python3 x.py"');
  StartsNone('cat <(grep python notes.txt)');
  StartsNone('cmd /c dir python');
  StartsNone('start "python" notepad');
  StartsNone('start /d python notepad');
  StartsNone('start /b notepad python.txt');
  StartsNone('powershell -Command "Get-Content python.txt"');
  StartsNone('powershell -File build.ps1 python');
  StartsNone('Start-Process notepad -ArgumentList python');
  StartsNone('Start-Process -FilePath notepad -WorkingDirectory python');
  StartsNone('Start-Process notepad -Verb python');
  StartsNone('Get-Command python');
  StartsNone('wsl -d python ls');
  StartsNone('wsl ls python');
  WriteLn('  ok: env -u X python3, timeout -s KILL 5 python3 and the rest: the wrapper''s own words are read past, and only those');
end;

(* A here-document is commands when a shell reads it, whatever stands in
   front of the shell; text when cat or grep does; and read as commands
   when what reads it is not known. *)
procedure TestHeredocs;
const
  Body = #10'echo start'#10'python3 build.py'#10'EOF';
begin
  Starts('bash <<EOF' + Body, 'python3');
  Starts('bash <<''EOF''' + Body, 'python3');
  Starts('env bash <<''EOF''' + Body, 'python3');
  Starts('/usr/bin/env bash <<EOF' + Body, 'python3');
  Starts('env -u X bash <<EOF' + Body, 'python3');
  Starts('env -i PATH=/bin sh <<EOF' + Body, 'python3');
  Starts('timeout 5 sh <<EOF' + Body, 'python3');
  Starts('timeout -s KILL 5 sh <<EOF' + Body, 'python3');
  Starts('VAR=1 sh <<EOF' + Body, 'python3');
  Starts('A=1 B=2 nice -n 5 bash -s <<EOF' + Body, 'python3');
  Starts('bash -s <<EOF' + Body, 'python3');
  Starts('bash -s -- arg <<-EOF' + Body, 'python3');
  Starts('zsh <<EOF' + Body, 'python3');
  Starts('dash <<EOF' + Body, 'python3');
  Starts('ksh <<EOF' + Body, 'python3');
  Starts('nohup setsid bash <<EOF' + Body, 'python3');
  Starts('busybox sh <<EOF' + Body, 'python3');
  Starts('ls && env bash <<EOF' + Body, 'python3');
  Starts('<<EOF bash' + Body, 'python3');
  Starts('env <<EOF' + Body, 'python3');
  { not known to read data: the body is read }
  Starts('mytool --run <<EOF' + Body, 'python3');
  Starts('ssh host <<EOF' + Body, 'python3');
  { a here-document inside one a shell reads }
  Starts('bash <<OUTER'#10'env sh <<EOF'#10'node x.js'#10'EOF'#10'OUTER', 'node');
  { the opening line still counts when the body is the interpreter's }
  Starts('python3 - <<''EOF'''#10'print(1)'#10'EOF', 'python3');
  Starts('env -u X python3 - <<EOF'#10'print(1)'#10'EOF', 'python3');

  StartsNone('cat <<EOF' + Body);
  StartsNone('cat > build.sh <<''EOF''' + Body);
  StartsNone('env cat <<EOF' + Body);
  StartsNone('timeout 5 tee notes.txt <<EOF' + Body);
  StartsNone('VAR=1 grep build <<EOF' + Body);
  StartsNone('mkdir -p d && cat > d/README <<EOF' + Body);
  StartsNone('git commit -F - <<EOF'#10'node: fix the build'#10'python3 was wrong'#10'EOF');
  StartsNone('x=$(cat <<EOF' + Body + #10')');
  StartsNone('tool write_file <<EOF' + Body);
  { the terminator is a label, not a command }
  StartsNone('cat <<PYTHON'#10'print(1)'#10'PYTHON');
  StartsNone('cat <<PY'#10'x = 1'#10'PY'#10'ls');
  StartsNone('bash <<NODE'#10'ls'#10'NODE');
  { a shell reads it, and nothing in it starts one }
  StartsNone('env bash <<EOF'#10'grep python notes.txt'#10'echo "python3 x.py"'#10'EOF');
  StartsNone('timeout 5 sh <<EOF'#10'cat nodes.json'#10'EOF');
  WriteLn('  ok: env bash <<EOF and its kin: the body a shell reads is read; cat''s is text; the terminator is a label');
end;

{ ---- the matrix ---- }

type
  TOutcome = (oRuns, oAsked, oNoInterp);

(* One cell: execute_code with Lang ('' = none) and Code, the asker saying
   yes. What it ran as is read from the run itself (Mark, a file the
   script leaves; under Docker, that the backend was handed it). *)
procedure Cell(Disp: IToolDispatcher; Asker: TFakeAsker; Docker: TFakeDocker;
  const Setup, Lang, Code, Mark: string; Want: TOutcome);
var
  Res, Err, What: string;
  Before: Integer;
begin
  What := Setup + ', lang=' + Lang;
  if Lang = '' then What := Setup + ', no lang';
  Asker.Answer := aaAllowOnce;
  GAsked := 0;
  Before := 0;
  if Docker <> nil then Before := Docker.Ran;
  Res := Disp.DispatchTool('execute_code', Args(Lang, Code), Err);
  case Want of
    oNoInterp:
      begin
        AssertContains(Err, 'no python interpreter here', What + ': python is not installed, and says so');
        AssertEqInt(GAsked, 0, What + ': nothing asked');
      end;
    oRuns, oAsked:
      begin
        AssertEqStr(Err, '', What + ': runs');
        AssertContains(Res, 'exit=0', What + ': exit 0');
        AssertEqInt(GAsked, Ord(Want = oAsked), What + ': how often the operator was asked');
        if Docker <> nil then
          AssertEqInt(Docker.Ran, Before + 1, What + ': ran in the container')
        else
          AssertTrue(Took(Mark), What + ': ran as expected (' + Mark + ') -- ' + Res);
      end;
  end;
end;

procedure TestMatrix;
const
  Py = 'open("ran_py.txt","w").write("1")';
  Sh = 'echo 1 > ran_sh.txt';
var
  Reg: TToolRegistry;
  Cfg: TToolLoopConfig;
  Asker: TFakeAsker;
  Disp: IToolDispatcher;
  Docker: TFakeDocker;
  Keep: IShellBackend;
  Note: string;
  Rules: TPermRuleArray;
begin
  if not CodeLangAvailable('python') then
  begin
    WriteLn('  skip: the matrix needs a python on this machine');
    Exit;
  end;
  Reg := TToolRegistry.Create;
  Asker := TFakeAsker.Create;
  try
    RegisterExecuteCodeTool(Reg);
    Cfg := Default(TToolLoopConfig);
    Cfg.Registry := Reg; Cfg.Mode := pmBuild; Cfg.Model := 'fake'; Cfg.MaxIterations := 1;
    Cfg.SteeringKey := 'sess-matrix';
    Cfg.OnAsk := Asker.Ask;
    Disp := MakeLoopDispatcher(Cfg);
    SetLength(Rules, 0); SetPermissionRules(Rules);
    SetAskBeforeLevel(abImportant);

    { ---- local, restrict_to_workspace off, Python here: as before ---- }
    Restrict(False);
    SetExecuteCodeDefaultLang('auto');
    AssertTrue(not InterpretersGated, 'local unrestricted: nothing is gated');
    AssertEqStr(AutoCodeLang, 'python', 'local unrestricted + python: Automatic is python');
    AssertEqStr(AutoCodeLangReason, 'local_python', 'its reason');
    AssertEqStr(GatedCodeLangs, '', 'no gated languages');
    AssertEqStr(ResolveExecuteCodeLang(''), 'python', 'no lang resolves to python');
    Cell(Disp, Asker, nil, 'local unrestricted + python', '', Py, 'ran_py.txt', oRuns);
    Cell(Disp, Asker, nil, 'local unrestricted + python', 'python', Py, 'ran_py.txt', oRuns);
    Cell(Disp, Asker, nil, 'local unrestricted + python', 'bash', Sh, 'ran_sh.txt', oRuns);
    SetExecuteCodeDefaultLang('python');
    AssertEqStr(EffectiveCodeLang(Note), 'python', 'operator default python');
    Cell(Disp, Asker, nil, 'local unrestricted + python, default python', '', Py, 'ran_py.txt', oRuns);

    { ---- local, restrict_to_workspace off, no Python: the shell ---- }
    SetExecuteCodeDefaultLang('auto');
    CodeLangSearchPath := EmptyDir;
    try
      AssertEqStr(AutoCodeLang, ShellAutoCodeLang, 'local unrestricted, no python: Automatic is the shell');
      AssertEqStr(AutoCodeLangReason, 'local_no_python', 'its reason');
      AssertEqStr(ResolveExecuteCodeLang(''), ShellAutoCodeLang, 'no lang resolves to the shell');
      Cell(Disp, Asker, nil, 'local unrestricted, no python', '', Sh, 'ran_sh.txt', oRuns);
      Cell(Disp, Asker, nil, 'local unrestricted, no python', 'python', Py, '', oNoInterp);
      Cell(Disp, Asker, nil, 'local unrestricted, no python', 'bash', Sh, 'ran_sh.txt', oRuns);
      SetExecuteCodeDefaultLang('python');
      AssertEqStr(EffectiveCodeLang(Note), ShellAutoCodeLang, 'default python, not installed: falls back to the shell');
      AssertContains(Note, 'default_lang is "python"', 'and says so');
      Cell(Disp, Asker, nil, 'local unrestricted, no python, default python', '', Sh, 'ran_sh.txt', oRuns);
    finally
      CodeLangSearchPath := '';
      ForgetPythonProbe;
    end;

    { ---- local, restrict_to_workspace on, Python here: the shell, and
           the other languages ask ---- }
    SetExecuteCodeDefaultLang('auto');
    Restrict(True);
    AssertTrue(InterpretersGated, 'local restricted: gated');
    AssertEqStr(AutoCodeLang, ShellAutoCodeLang, 'local restricted + python: Automatic is the shell, not python');
    AssertEqStr(AutoCodeLangReason, 'local_restricted', 'its reason');
    AssertEqStr(GatedCodeLangs, 'python, node, php, pascal', 'the gated languages');
    AssertEqStr(ResolveExecuteCodeLang(''), ShellAutoCodeLang, 'no lang resolves to the shell');
    AssertEqStr(EffectiveCodeLang(Note), ShellAutoCodeLang, 'effective: the shell');
    AssertEqStr(Note, '', 'no fallback note: nothing fell back');
    AssertTrue(CodeLangAvailable('python'), 'python is still there for an explicit lang');
    Cell(Disp, Asker, nil, 'local restricted + python', '', Sh, 'ran_sh.txt', oRuns);
    Cell(Disp, Asker, nil, 'local restricted + python', 'python', Py, 'ran_py.txt', oAsked);
    Cell(Disp, Asker, nil, 'local restricted + python', 'bash', Sh, 'ran_sh.txt', oRuns);
    SetExecuteCodeDefaultLang('python');
    AssertEqStr(EffectiveCodeLang(Note), 'python', 'the operator''s default python is kept, and asks');
    Cell(Disp, Asker, nil, 'local restricted + python, default python', '', Py, 'ran_py.txt', oAsked);
    Cell(Disp, Asker, nil, 'local restricted + python, default python', 'bash', Sh, 'ran_sh.txt', oRuns);
    SetExecuteCodeDefaultLang('auto');

    { ---- Docker (restricted or not): the container is the boundary ---- }
    Keep := nil;
    Docker := TFakeDocker.Create;
    Keep := Docker;
    SetActiveShellBackend(Keep);
    try
      ForgetPythonProbe;
      AssertTrue(not InterpretersGated, 'docker + restriction: not gated');
      AssertEqStr(AutoCodeLang, 'python', 'docker + python: Automatic is python');
      AssertEqStr(AutoCodeLangReason, 'docker_python', 'its reason');
      AssertEqStr(GatedCodeLangs, '', 'docker: no gated languages');
      Cell(Disp, Asker, Docker, 'docker + python', '', Py, '', oRuns);
      Cell(Disp, Asker, Docker, 'docker + python', 'python', Py, '', oRuns);
      Cell(Disp, Asker, Docker, 'docker + python', 'bash', Sh, '', oRuns);
      SetExecuteCodeDefaultLang('python');
      Cell(Disp, Asker, Docker, 'docker + python, default python', '', Py, '', oRuns);
      SetExecuteCodeDefaultLang('auto');

      NoteBackendPythonMissing;
      AssertEqStr(AutoCodeLang, 'bash', 'docker, no python: Automatic is bash');
      AssertEqStr(AutoCodeLangReason, 'docker_no_python', 'its reason');
      AssertEqStr(ResolveExecuteCodeLang(''), 'bash', 'no lang resolves to bash');
      Cell(Disp, Asker, Docker, 'docker, no python', '', Sh, '', oRuns);
      NoteBackendPythonMissing;
      Cell(Disp, Asker, Docker, 'docker, no python', 'python', Py, '', oRuns);
      NoteBackendPythonMissing;
      Cell(Disp, Asker, Docker, 'docker, no python', 'bash', Sh, '', oRuns);
      SetExecuteCodeDefaultLang('python');
      NoteBackendPythonMissing;
      AssertEqStr(EffectiveCodeLang(Note), 'python', 'docker, no python, default python: the operator''s word');
      Cell(Disp, Asker, Docker, 'docker, no python, default python', '', Py, '', oRuns);

      { and with the restriction off under Docker: the same }
      Restrict(False);
      ForgetPythonProbe;
      SetExecuteCodeDefaultLang('auto');
      AssertEqStr(AutoCodeLang, 'python', 'docker unrestricted + python: python');
      Cell(Disp, Asker, Docker, 'docker unrestricted + python', 'python', Py, '', oRuns);
    finally
      SetActiveShellBackend(nil);
      ForgetPythonProbe;
      SetExecuteCodeDefaultLang('auto');
    end;
  finally
    Restrict(False);
    Asker.Free;
    Reg.Free;
  end;
  WriteLn('  ok: five setups by four calls: what runs, and who is asked');
end;

{ ---- the question ---- }

procedure TestTheQuestion;
const
  Py = 'open("ran_py.txt","w").write("1")';
  Py2 = 'open("ran_py.txt","w").write("2")';
  Question = 'restrict_to_workspace is on, and a python script is not read by the ' +
             'shell safety rules or held to the workspace. Allow this script?';
var
  Reg: TToolRegistry;
  Cfg: TToolLoopConfig;
  Asker: TFakeAsker;
  Disp, Headless: IToolDispatcher;
  Res, Err: string;
  Rules: TPermRuleArray;
begin
  if not CodeLangAvailable('python') then
  begin
    WriteLn('  skip: the question needs a python on this machine');
    Exit;
  end;
  Reg := TToolRegistry.Create;
  Asker := TFakeAsker.Create;
  try
    RegisterExecuteCodeTool(Reg);
    Cfg := Default(TToolLoopConfig);
    Cfg.Registry := Reg; Cfg.Mode := pmBuild; Cfg.Model := 'fake'; Cfg.MaxIterations := 1;
    Cfg.SteeringKey := 'sess-question';
    Cfg.OnAsk := Asker.Ask;
    Disp := MakeLoopDispatcher(Cfg);
    SetLength(Rules, 0); SetPermissionRules(Rules);
    SetAskBeforeLevel(abImportant);
    SetExecuteCodeDefaultLang('auto');
    Restrict(True);

    { allowed: runs, and the operator saw the call and why }
    Asker.Answer := aaAllowOnce; GAsked := 0;
    Res := Disp.DispatchTool('execute_code', Args('python', Py), Err);
    AssertEqStr(Err, '', 'allowed: no error');
    AssertTrue(Took('ran_py.txt'), 'allowed: the script ran');
    AssertEqInt(GAsked, 1, 'allowed: asked once');
    AssertEqStr(Asker.LastTool, 'execute_code', 'the asker saw the tool');
    AssertEqStr(Asker.LastArgs, Args('python', Py), 'and the exact call');
    AssertEqStr(Asker.LastReason, Question, 'and the reason');
    { allow once: the same script is asked about again }
    Res := Disp.DispatchTool('execute_code', Args('python', Py), Err);
    AssertEqInt(GAsked, 2, 'allow once asks again');
    AssertTrue(Took('ran_py.txt'), 'and runs again');

    { declined: does not run }
    Asker.Answer := aaDeny; GAsked := 0;
    Res := Disp.DispatchTool('execute_code', Args('python', Py), Err);
    AssertEqInt(GAsked, 1, 'declined: asked');
    AssertTrue(not Took('ran_py.txt'), 'declined: the script did not run');
    AssertContains(Res + Err, 'the user declined', 'declined: says so');
    AssertContains(Res + Err, 'a python script is not read by the shell safety rules', 'declined: says why it asked');
    AssertContains(Res + Err, 'shell_backend to "docker"', 'declined: names the remedy');

    { the asker has nobody: refused }
    Asker.Answer := aaNobody; GAsked := 0;
    Res := Disp.DispatchTool('execute_code', Args('python', Py), Err);
    AssertTrue(not Took('ran_py.txt'), 'nobody answered: did not run');
    AssertContains(Res + Err, 'nobody answered', 'nobody answered: says so');
    AssertContains(Res + Err, 'restrict_to_workspace is on', 'nobody answered: with the reason');

    { a turn with no asker at all (a cron run, a piped agent): refused }
    Cfg.OnAsk := nil;
    GAsked := 0;
    Res := MakeLoopDispatcher(Cfg).DispatchTool('execute_code', Args('python', Py), Err);
    AssertTrue(not Took('ran_py.txt'), 'no asker: did not run');
    AssertContains(Res + Err, 'nobody answered', 'no asker: refused as an ask with nobody to ask');
    AssertContains(Res + Err, 'turn sandbox.restrict_to_workspace off', 'no asker: the remedy');
    Cfg.OnAsk := Asker.Ask;

    { the headless dispatcher (workflows, the MCP server): refused }
    Headless := GHeadlessDispatcher(Reg);
    Res := Headless.DispatchTool('execute_code', Args('python', Py), Err);
    AssertTrue(not Took('ran_py.txt'), 'headless: did not run');
    AssertContains(Res + Err, 'nobody answered', 'headless: refused');

    { no loop at all (the handler called directly): refused }
    Res := Tool_ExecuteCode(Args('python', Py), Err);
    AssertTrue(not Took('ran_py.txt'), 'outside a dispatch: did not run');
    AssertContains(Err, 'nobody answered', 'outside a dispatch: refused');
    { ... while a shell script there runs as ever }
    Res := Tool_ExecuteCode(Args('bash', 'echo 1 > ran_sh.txt'), Err);
    AssertEqStr(Err, '', 'outside a dispatch: bash runs');
    AssertTrue(Took('ran_sh.txt'), 'outside a dispatch: bash ran');

    { allow for this session: that script is not asked about again; another is }
    Asker.Answer := aaAllowSession; GAsked := 0;
    Res := Disp.DispatchTool('execute_code', Args('python', Py), Err);
    AssertEqInt(GAsked, 1, 'session: asked the first time');
    AssertTrue(Took('ran_py.txt'), 'session: ran');
    Asker.Answer := aaDeny;
    Res := Disp.DispatchTool('execute_code', Args('python', Py), Err);
    AssertEqInt(GAsked, 1, 'session: the same script is not asked about again');
    AssertTrue(Took('ran_py.txt'), 'session: and runs');
    Res := Disp.DispatchTool('execute_code', Args('python', Py2), Err);
    AssertEqInt(GAsked, 2, 'session: another script is asked about');
    AssertTrue(not Took('ran_py.txt'), 'session: and, declined, does not run');
    ForgetSessionAllows('sess-question');

    { a permissions "allow" rule does not answer it }
    SetLength(Rules, 1);
    Rules[0].Tool := 'execute_code'; Rules[0].Resource := ''; Rules[0].Effect := peAllow;
    SetPermissionRules(Rules);
    Asker.Answer := aaDeny; GAsked := 0;
    Res := Disp.DispatchTool('execute_code', Args('python', Py), Err);
    AssertEqInt(GAsked, 1, 'an allow rule does not skip the question');
    AssertTrue(not Took('ran_py.txt'), 'allow rule + declined: did not run');
    { a "deny" rule refuses before it }
    Rules[0].Effect := peDeny; SetPermissionRules(Rules);
    GAsked := 0;
    Res := Disp.DispatchTool('execute_code', Args('python', Py), Err);
    AssertEqInt(GAsked, 0, 'a deny rule refuses unasked');
    AssertTrue(not Took('ran_py.txt'), 'deny rule: did not run');
    { an "ask" rule, answered yes, and then this question: the same call
      is not asked about twice only when the rule's answer was "session" }
    SetLength(Rules, 0); SetPermissionRules(Rules);

    { ask-before "never": every built-in question goes ahead, this one too }
    SetAskBeforeLevel(abNever);
    Asker.Answer := aaDeny; GAsked := 0;
    Res := Disp.DispatchTool('execute_code', Args('python', Py), Err);
    AssertEqInt(GAsked, 0, 'never: not asked');
    AssertTrue(Took('ran_py.txt'), 'never: runs, as the other built-in questions do');
    { ask-before "always": the gate asks about the call; not a second time }
    SetAskBeforeLevel(abAlways);
    Asker.Answer := aaAllowOnce; GAsked := 0;
    Res := Disp.DispatchTool('execute_code', Args('python', Py), Err);
    AssertEqInt(GAsked, 1, 'always: asked once, not twice');
    AssertTrue(Took('ran_py.txt'), 'always: runs');
    Asker.Answer := aaDeny; GAsked := 0;
    Res := Disp.DispatchTool('execute_code', Args('python', Py), Err);
    AssertTrue(not Took('ran_py.txt'), 'always, declined: did not run');
    SetAskBeforeLevel(abImportant);

    { node, php and pascal ask the same way }
    Asker.Answer := aaDeny; GAsked := 0;
    if CodeLangAvailable('node') then
    begin
      Res := Disp.DispatchTool('execute_code', Args('node', 'console.log(1)'), Err);
      AssertContains(Asker.LastReason, 'a node script is not read', 'node asks');
    end;
    if CodeLangAvailable('php') then
    begin
      Res := Disp.DispatchTool('execute_code', Args('php', 'echo 1;'), Err);
      AssertContains(Asker.LastReason, 'a php script is not read', 'php asks');
    end;
    if CodeLangAvailable('pascal') then
    begin
      Res := Disp.DispatchTool('execute_code', Args('pascal', 'WriteLn(1);'), Err);
      AssertContains(Asker.LastReason, 'a pascal script is not read', 'pascal asks');
    end;

    { a python shebang with no lang: told to pass lang, as before; nothing asked }
    GAsked := 0;
    Res := Disp.DispatchTool('execute_code', Args('', '#!/usr/bin/env python3'#10'import os'#10'print(1)'), Err);
    AssertContains(Res + Err, '"lang":"python"', 'a python script with no lang: the hint to pass lang');
    AssertEqInt(GAsked, 0, 'the hint asks nobody');

    { restriction off: nothing is asked }
    Restrict(False);
    Asker.Answer := aaDeny; GAsked := 0;
    Res := Disp.DispatchTool('execute_code', Args('python', Py), Err);
    AssertEqInt(GAsked, 0, 'unrestricted: not asked');
    AssertTrue(Took('ran_py.txt'), 'unrestricted: runs');
  finally
    Restrict(False);
    SetAskBeforeLevel(abImportant);
    SetLength(Rules, 0); SetPermissionRules(Rules);
    Asker.Free;
    Reg.Free;
  end;
  WriteLn('  ok: the question: allowed, declined, nobody, session, rules, ask-before levels');
end;

{ ---- interpreters started from the shell ---- }

procedure TestShellStartsOne;
var
  Reg: TToolRegistry;
  Cfg: TToolLoopConfig;
  Asker: TFakeAsker;
  Disp: IToolDispatcher;
  Res, Err, Reason, Code: string;
  Rules: TPermRuleArray;
  Docker: IShellBackend;

  function ShCmd(const Command: string): string;
  begin
    Result := '{"command":"' + JsonEscape(Command) + '"}';
  end;

  { A command that only mentions an interpreter: allowed, nobody asked. }
  procedure Passes(const Command: string);
  begin
    GAsked := 0;
    AssertTrue(ShellAllowed(Command, Reason), 'not about an interpreter: ' + Command + ' -- ' + Reason);
    AssertEqInt(GAsked, 0, 'nobody asked about: ' + Command);
  end;

begin
  if not CodeLangAvailable('python') then
  begin
    WriteLn('  skip: needs a python on this machine');
    Exit;
  end;
  Reg := TToolRegistry.Create;
  Asker := TFakeAsker.Create;
  try
    RegisterShellTool(Reg);
    RegisterExecuteCodeTool(Reg);
    Cfg := Default(TToolLoopConfig);
    Cfg.Registry := Reg; Cfg.Mode := pmBuild; Cfg.Model := 'fake'; Cfg.MaxIterations := 1;
    Cfg.SteeringKey := 'sess-shell';
    Cfg.OnAsk := Asker.Ask;
    Disp := MakeLoopDispatcher(Cfg);
    SetLength(Rules, 0); SetPermissionRules(Rules);
    SetAskBeforeLevel(abImportant);
    SetExecuteCodeDefaultLang('auto');
    Restrict(True);

    { shell_exec starting python: asked }
    Asker.Answer := aaAllowOnce; GAsked := 0;
    Res := Disp.DispatchTool('shell_exec',
      ShCmd('python3 -c "open(''ran_py.txt'',''w'').write(''1'')"'), Err);
    AssertEqStr(Err, '', 'shell_exec + python, allowed: no error -- ' + Res);
    AssertEqInt(GAsked, 1, 'shell_exec + python: asked');
    AssertEqStr(Asker.LastTool, 'shell_exec', 'the asker saw shell_exec');
    AssertEqStr(Asker.LastReason, 'restrict_to_workspace is on, and this starts python3: ' +
      'what python3 runs is not read by the shell safety rules or held to the workspace. ' +
      'Allow it?', 'and the reason');
    AssertTrue(Took('ran_py.txt'), 'shell_exec + python, allowed: ran');
    Asker.Answer := aaDeny; GAsked := 0;
    Res := Disp.DispatchTool('shell_exec',
      ShCmd('python3 -c "open(''ran_py.txt'',''w'').write(''1'')"'), Err);
    AssertEqInt(GAsked, 1, 'shell_exec + python, declined: asked');
    AssertTrue(not Took('ran_py.txt'), 'shell_exec + python, declined: did not run');
    AssertContains(Res + Err, 'this starts python3', 'declined: says what it was about');
    { nobody to ask: refused }
    Res := GHeadlessDispatcher(Reg).DispatchTool('shell_exec',
      ShCmd('python3 -c "open(''ran_py.txt'',''w'').write(''1'')"'), Err);
    AssertTrue(not Took('ran_py.txt'), 'shell_exec + python, headless: did not run');
    AssertContains(Res + Err, 'nobody answered', 'headless: refused');

    { a bash script that starts one: asked, once for the script }
    Asker.Answer := aaAllowOnce; GAsked := 0;
    Res := Disp.DispatchTool('execute_code', Args('bash',
      'echo start'#10'python3 -c "open(''ran_py.txt'',''w'').write(''1'')"'#10'echo done'), Err);
    AssertEqStr(Err, '', 'bash script + python, allowed: no error');
    AssertEqInt(GAsked, 1, 'bash script + python: asked once');
    AssertEqStr(Asker.LastTool, 'execute_code', 'the asker saw execute_code');
    AssertTrue(Took('ran_py.txt'), 'bash script + python, allowed: ran');
    Asker.Answer := aaDeny;
    Res := Disp.DispatchTool('execute_code', Args('bash',
      'echo 1 > ran_sh.txt'#10'python3 -c "print(1)"'), Err);
    AssertTrue(not Took('ran_sh.txt'), 'bash script + python, declined: none of it ran');
    { the quoted here-document the description shows }
    GAsked := 0;
    Res := Disp.DispatchTool('execute_code', Args('bash',
      'python3 - <<''EOF'''#10'open("ran_py.txt","w").write("1")'#10'EOF'), Err);
    AssertEqInt(GAsked, 1, 'a python here-document: asked');
    AssertTrue(not Took('ran_py.txt'), 'declined: did not run');

    { commands that only mention one: not asked, and run }
    Asker.Answer := aaDeny;
    with TStringList.Create do
    try
      Text := 'python is mentioned here'#10'error|python';
      SaveToFile(Marker('notes.txt'));
      SaveToFile(Marker('python-notes.txt'));
      Text := '{"nodes":[]}';
      SaveToFile(Marker('nodes.json'));
    finally
      Free;
    end;
    Passes('grep python notes.txt');
    Passes('echo "python"');
    Passes('cat python-notes.txt');
    Passes('cat nodes.json');
    Passes('grep -E "python|error" notes.txt');
    (* "error|python" in quotes: this unit's scanner starts nothing there
       (TestScanner), and nobody is asked; what refuses it is the denylist's
       older pipe-into-an-interpreter rule, which reads quoted text and
       names the way round it. Unchanged here. *)
    GAsked := 0;
    AssertTrue(not ShellAllowed('grep -E "error|python" notes.txt', Reason),
      'the older pipe rule still reads a quoted |python');
    AssertContains(Reason, 'pipes into a language interpreter', 'by that rule');
    AssertContains(Reason, 'put "python" first', 'which says how to write it');
    AssertEqInt(GAsked, 0, 'and nobody is asked about it');
    Passes('ls python-notes.txt nodes.json');
    Passes('echo the language is python');
    GAsked := 0;
    Res := Disp.DispatchTool('shell_exec', ShCmd('grep -c python notes.txt'), Err);
    AssertEqStr(Err, '', 'grep python: runs');
    AssertEqInt(GAsked, 0, 'grep python: nobody asked');
    Res := Disp.DispatchTool('shell_exec', ShCmd('cat nodes.json'), Err);
    AssertContains(Res, 'nodes', 'cat nodes.json: runs');
    AssertEqInt(GAsked, 0, 'cat nodes.json: nobody asked');
    Res := Disp.DispatchTool('shell_exec', ShCmd('grep -E "python|error" notes.txt'), Err);
    AssertContains(Res, 'error|python', 'a quoted regex naming python: runs');
    AssertEqInt(GAsked, 0, 'a quoted regex: nobody asked');

    { a PowerShell script is read the same way (no pwsh needed: the check
      is what execute_code runs before it starts one) }
    Asker.Answer := aaDeny; GAsked := 0;
    Code := 'Get-ChildItem'#10'python x.py';
    AssertTrue(not PreparePowerShellForExecution(Code, Reason), 'PowerShell starting python: not without a yes');
    AssertContains(Reason, 'this starts python', 'and says what it was about');
    Code := 'Get-ChildItem | Where-Object { $_.Name -match "python" }';
    AssertTrue(PreparePowerShellForExecution(Code, Reason), 'PowerShell mentioning python: allowed -- ' + Reason);

    { a command the rules refuse anyway is refused, not asked about }
    GAsked := 0;
    AssertTrue(not ShellAllowed('cd /tmp && python3 x.py', Reason), 'cd is still refused');
    AssertContains(Reason, 'workspace-escape token', 'by its own rule');
    AssertEqInt(GAsked, 0, 'and nobody is asked about it');

    { restriction off: python from the shell is not asked about }
    Restrict(False);
    Asker.Answer := aaDeny; GAsked := 0;
    Res := Disp.DispatchTool('shell_exec',
      ShCmd('python3 -c "open(''ran_py.txt'',''w'').write(''1'')"'), Err);
    AssertEqInt(GAsked, 0, 'unrestricted: shell + python not asked');
    AssertTrue(Took('ran_py.txt'), 'unrestricted: ran');

    { Docker with the restriction on: not asked about }
    Restrict(True);
    Docker := TFakeDocker.Create;
    SetActiveShellBackend(Docker);
    try
      GAsked := 0;
      AssertTrue(ShellAllowed('python3 x.py', Reason), 'docker: python from the shell is allowed -- ' + Reason);
      AssertEqInt(GAsked, 0, 'docker: nobody asked');
    finally
      SetActiveShellBackend(nil);
    end;
  finally
    Restrict(False);
    Asker.Free;
    Reg.Free;
  end;
  WriteLn('  ok: a shell command or script that starts an interpreter asks; one that mentions it does not');
end;

{ ---- every surface, together ---- }

function CodeModeTool(const Name: string): TTool;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.Name := Name;
  Result.Description := '[mcp:gh] ' + Name;
  Result.Schema := '{"type":"object"}';
  Result.IsCore := False;
  Result.Category := tcReadOnly;
end;

type
  TSurfaces = record
    Auto, Effective, Reason, Detail, Gated, Desc, Schema, Prompt, CodeMode: string;
    Restricted: Boolean;
  end;

function Surfaces(Reg: TToolRegistry; Cfg: TConfig): TSurfaces;
var
  T: TTool;
  J: TJsonObject;
  Arr: TJsonArray;
  i: Integer;
begin
  RefreshExecuteCodeTool(Reg);
  AssertTrue(Reg.Find('execute_code', T), 'execute_code is registered');
  Result.Desc := T.Description;
  Result.Schema := T.Schema;
  Result.Prompt := BuildSystemPrompt(Cfg, '');
  Result.CodeMode := BuildCodeModeSection(Reg);
  J := TJsonObject.Parse(CodeLangStatusJSON);
  AssertTrue(J <> nil, 'the langs JSON parses: ' + CodeLangStatusJSON);
  try
    Result.Auto := J.GetStr('auto', '');
    Result.Effective := J.GetStr('effective', '');
    Result.Reason := J.GetStr('auto_reason', '');
    Result.Detail := J.GetStr('auto_detail', '');
    Result.Restricted := J.GetBool('restricted', False);
    Result.Gated := '';
    Arr := J.ChildArray('gated_langs');
    AssertTrue(Arr <> nil, 'gated_langs is an array');
    for i := 0 to Arr.Count - 1 do
    begin
      if Result.Gated <> '' then Result.Gated := Result.Gated + ',';
      Result.Gated := Result.Gated + Arr.ItemStr(i, '');
    end;
  finally
    J.Free;
  end;
end;

const
  GatedSentence = 'restrict_to_workspace is on here: a python, node, php or pascal script';

procedure IsPythonEverywhere(const S: TSurfaces; const What, WantReason: string);
begin
  AssertEqStr(ResolveExecuteCodeLang(''), 'python', What + ': a script with no lang runs as python');
  AssertEqStr(S.Auto, 'python', What + ': langs auto');
  AssertEqStr(S.Effective, 'python', What + ': langs effective');
  AssertEqStr(S.Reason, WantReason, What + ': langs auto_reason');
  AssertEqStr(S.Gated, '', What + ': no gated_langs');
  AssertTrue(not S.Restricted, What + ': langs restricted is false');
  AssertContains(S.Desc, 'Run a multi-line Python 3 script', What + ': the description is Python''s');
  AssertMissing(S.Desc, GatedSentence, What + ': the description says nothing about asking');
  AssertContains(S.Schema, 'python on this machine, where Python was found', What + ': the schema');
  AssertMissing(S.Schema, 'ask the operator first', What + ': the schema says nothing about asking');
  AssertContains(S.Prompt, 'execute_code runs Python here when no `lang` is given (Automatic',
    What + ': the system prompt');
  AssertMissing(S.Prompt, 'asks the operator first', What + ': the system prompt says nothing about asking');
  AssertContains(S.CodeMode, 'execute_code runs python here by default', What + ': the code-mode section');
  AssertMissing(S.CodeMode, 'asks the operator first', What + ': the code-mode section says nothing about asking');
end;

procedure IsShellAndAsks(const S: TSurfaces; const What: string);
begin
  AssertEqStr(ResolveExecuteCodeLang(''), ShellAutoCodeLang, What + ': a script with no lang runs as the shell');
  AssertEqStr(S.Auto, ShellAutoCodeLang, What + ': langs auto');
  AssertEqStr(S.Effective, ShellAutoCodeLang, What + ': langs effective');
  AssertEqStr(S.Reason, 'local_restricted', What + ': langs auto_reason');
  AssertEqStr(S.Gated, 'python,node,php,pascal', What + ': gated_langs');
  AssertTrue(S.Restricted, What + ': langs restricted is true');
  AssertContains(S.Detail, 'restrict_to_workspace is on', What + ': auto_detail says why');
  AssertContains(S.Desc, 'Run a multi-line SHELL script', What + ': the description is the shell''s');
  AssertContains(S.Desc, 'With no `lang` it runs as ' + ShellAutoCodeLang, What + ': and names it');
  AssertContains(S.Desc, GatedSentence, What + ': the description says the other languages ask');
  AssertContains(S.Schema, ShellAutoCodeLang + ' on this machine; python, node, php and pascal ask the operator first',
    What + ': the schema');
  AssertContains(S.Schema, '"python"', What + ': python stays in the enum');
  AssertContains(S.Prompt, 'execute_code runs ' + ShellAutoCodeLang + ' here when no `lang` is given; a ' +
    'python, node, php or pascal script', What + ': the system prompt');
  AssertMissing(S.Prompt, 'runs Python here', What + ': the system prompt does not say Python');
  AssertMissing(S.CodeMode, 'execute_code runs python here by default', What + ': the code-mode section is the shell''s');
end;

procedure TestSurfacesFlipTogether;
var
  Reg: TToolRegistry;
  Cfg: TConfig;
  S: TSurfaces;
  Docker: IShellBackend;
begin
  if not CodeLangAvailable('python') then
  begin
    WriteLn('  skip: needs a python on this machine');
    Exit;
  end;
  Reg := TToolRegistry.Create;
  Cfg := TConfig.Create;
  try
    RegisterExecuteCodeTool(Reg);
    Reg.RegisterCodeMode(CodeModeTool('gh__list'));
    SetExecuteCodeDefaultLang('auto');

    Restrict(False);
    S := Surfaces(Reg, Cfg);
    IsPythonEverywhere(S, 'local unrestricted', 'local_python');

    { the restriction goes on: everything is the shell, and says who asks }
    Restrict(True);
    S := Surfaces(Reg, Cfg);
    IsShellAndAsks(S, 'local restricted');

    { the operator's own python default under it: kept, and said to ask }
    SetExecuteCodeDefaultLang('python');
    S := Surfaces(Reg, Cfg);
    AssertEqStr(S.Effective, 'python', 'restricted, default python: effective is python');
    AssertEqStr(S.Auto, ShellAutoCodeLang, 'restricted, default python: Automatic is still the shell');
    AssertEqStr(S.Gated, 'python,node,php,pascal', 'restricted, default python: gated_langs');
    AssertContains(S.Desc, 'Run a multi-line Python 3 script', 'restricted, default python: the description');
    AssertContains(S.Desc, GatedSentence, 'restricted, default python: and that it asks');
    AssertContains(S.Prompt, 'Each such script asks the operator first', 'restricted, default python: the system prompt');
    AssertContains(S.CodeMode, 'A python script asks the operator first here', 'restricted, default python: the code-mode section');
    SetExecuteCodeDefaultLang('auto');

    { the backend becomes Docker, restriction still on: Python again }
    Docker := TFakeDocker.Create;
    SetActiveShellBackend(Docker);
    try
      ForgetPythonProbe;
      S := Surfaces(Reg, Cfg);
      AssertEqStr(ResolveExecuteCodeLang(''), 'python', 'docker restricted: python');
      AssertEqStr(S.Auto, 'python', 'docker restricted: langs auto');
      AssertEqStr(S.Reason, 'docker_python', 'docker restricted: langs auto_reason');
      AssertEqStr(S.Gated, '', 'docker restricted: no gated_langs');
      AssertTrue(not S.Restricted, 'docker restricted: langs restricted is false');
      AssertContains(S.Desc, 'Run a multi-line Python 3 script', 'docker restricted: the description');
      AssertMissing(S.Desc, GatedSentence, 'docker restricted: nothing about asking');
      AssertContains(S.Prompt, 'execute_code runs Python here when no `lang` is given (Automatic',
        'docker restricted: the system prompt');
      AssertContains(S.CodeMode, 'execute_code runs python here by default', 'docker restricted: the code-mode section');
      { and without python3 in it }
      NoteBackendPythonMissing;
      S := Surfaces(Reg, Cfg);
      AssertEqStr(S.Auto, 'bash', 'docker, no python: langs auto');
      AssertEqStr(S.Reason, 'docker_no_python', 'docker, no python: langs auto_reason');
      AssertContains(S.Desc, 'Run a multi-line SHELL script', 'docker, no python: the description');
      AssertMissing(S.Desc, GatedSentence, 'docker, no python: nothing about asking');
    finally
      SetActiveShellBackend(nil);
      ForgetPythonProbe;
    end;

    { back to local, still restricted: the shell again }
    S := Surfaces(Reg, Cfg);
    IsShellAndAsks(S, 'local restricted again');

    { and off: Python }
    Restrict(False);
    S := Surfaces(Reg, Cfg);
    IsPythonEverywhere(S, 'local unrestricted again', 'local_python');
  finally
    Restrict(False);
    SetExecuteCodeDefaultLang('auto');
    Cfg.Free;
    Reg.Free;
  end;
  WriteLn('  ok: the description, enum, system prompt, code-mode section and langs JSON flip together');
end;

begin
  GWs := ExcludeTrailingPathDelimiter(IncludeTrailingPathDelimiter(GetTempDir) +
    'pasclaw-interp-gate-' + IntToStr(GetProcessID));
  ForceDirectories(GWs);
  GWs := ExpandFileName(GWs);
  TestScanner;
  TestWrappers;
  TestHeredocs;
  TestMatrix;
  TestTheQuestion;
  TestShellStartsOne;
  TestSurfacesFlipTogether;
  WriteLn('interpreter_gate_tests: OK');
end.
