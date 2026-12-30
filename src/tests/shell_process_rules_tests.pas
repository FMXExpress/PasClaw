program shell_process_rules_tests;
(*
  The three things the shell denylist refused in normal development work
  (a real build run: PasClaw could not chmod its own test script, could
  not stop the test server it had started, and could not run a curl with
  a $'...' argument), and what is still refused around each.

    chmod    allowed as a command of its own on files inside the workspace
             with a mode that sets no setuid/setgid bit; refused outside
             the workspace, through a symlink that leads out, with s / 4xxx
             / 2xxx, after a wrapper (sudo, xargs, find -exec), with a
             computed value ($X, ~), with an unknown option.
    kill     allowed only for literal pids of processes the agent started
             (the owned-pid check, faked here); pkill and killall never;
             the refusal names shell_processes.
    $'...'   decoded and the result checked: an argument with \n in it is
             fine, a decoded rm / sudo / backtick is not; $' inside quotes
             with no escape after it is plain text ('^$'); one with an
             escape after it, or left open, is refused as before.

  Every case that was refused before and must stay refused is here too.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, Classes,
  {$IFDEF UNIX}BaseUnix,{$ENDIF}
  PasClaw.Config,
  PasClaw.Tools.Sandbox;

var
  Failures: Integer = 0;
  Pol: TSandboxPolicy;
  Ws, Outside: string;

function OwnedPid(Pid: Integer): Boolean;
begin
  Result := (Pid = 4242) or (Pid = 4343);
end;

procedure Check(const Cmd: string; WantAllowed: Boolean; const What: string);
var
  Why: string;
  Got: Boolean;
begin
  Got := ShellAllowed(Cmd, Why);
  if Got <> WantAllowed then
  begin
    WriteLn(Format('FAIL: %s -- %s (allowed=%s, wanted %s) %s',
                   [Cmd, What, BoolToStr(Got, True), BoolToStr(WantAllowed, True), Why]));
    Inc(Failures);
  end;
end;

procedure CheckWhy(const Cmd, Needle, What: string);
var
  Why: string;
begin
  if ShellAllowed(Cmd, Why) or (Pos(Needle, Why) = 0) then
  begin
    WriteLn(Format('FAIL (reason): %s -- %s: want "%s" in: %s', [Cmd, What, Needle, Why]));
    Inc(Failures);
  end;
end;

procedure CheckDecode(const Cmd: string; WantOk: Boolean; const Want, What: string);
var
  D: string;
  Ok: Boolean;
begin
  Ok := DecodeAnsiCQuoting(Cmd, D);
  if (Ok <> WantOk) or (WantOk and (D <> Want)) then
  begin
    WriteLn(Format('FAIL (decode): %s -- %s: ok=%s "%s", want ok=%s "%s"',
                   [Cmd, What, BoolToStr(Ok, True), D, BoolToStr(WantOk, True), Want]));
    Inc(Failures);
  end;
end;

procedure Touch(const Path: string);
var
  F: TFileStream;
begin
  F := TFileStream.Create(Path, fmCreate);
  F.Free;
end;

procedure TestChmod;
begin
  { allowed }
  Check('chmod +x tests/run.sh', True, 'the build run''s chmod of its own test script');
  Check('chmod +x tests/run.sh; sh tests/run.sh', True, 'and running it after');
  Check('chmod 755 run.sh', True, 'octal');
  Check('chmod 0644 run.sh', True, 'four-digit octal without setuid/setgid');
  Check('chmod 1777 tmpdir', True, 'sticky bit');
  Check('chmod -R u+w,go-w build', True, 'recursive, comma-separated symbolic');
  Check('chmod -x run.sh', True, 'a mode that looks like an option');
  Check('chmod -v -- +x run.sh', True, '-v and --');
  Check('chmod +x "tests/run.sh" ''run.sh''', True, 'quoted file names');
  Check('chmod +x ' + Ws + '/run.sh', True, 'an absolute path inside the workspace');
  Check('chmod +x *.sh', True, 'a pattern in the workspace');
  Check('chmod +x run.sh 2>/dev/null', True, 'its errors to /dev/null');
  Check('chmod +x run.sh && ./run.sh', True, 'with &&');

  { still refused }
  Check('chmod 777 /etc/passwd', False, 'outside the workspace');
  Check('chmod +x ' + Outside + '/x', False, 'another directory');
  Check('chmod +x ../x', False, 'up out of the workspace');
  Check('chmod +x run.sh /etc/passwd', False, 'one of several outside');
  Check('chmod 4755 run.sh', False, 'setuid octal');
  Check('chmod 2755 run.sh', False, 'setgid octal');
  Check('chmod 6755 run.sh', False, 'both');
  Check('chmod u+s run.sh', False, 'setuid symbolic');
  Check('chmod g+s dir', False, 'setgid symbolic');
  Check('chmod +xs run.sh', False, 'setuid among others');
  Check('chmod 77777 run.sh', False, 'not a mode');
  Check('chmod u+q run.sh', False, 'not a mode either');
  Check('chmod --reference=/etc/shadow run.sh', False, 'an option it does not know');
  Check('chmod -L +x run.sh', False, '-L follows symlinks');
  Check('chmod +x $F', False, 'a computed file name');
  Check('chmod +x ~/x', False, 'the home directory');
  Check('chmod +x run.sh > /tmp/out', False, 'a redirection elsewhere');
  Check('sudo chmod +x run.sh', False, 'after sudo');
  Check('find . -exec chmod 777 {} +', False, 'after find -exec');
  Check('ls | xargs chmod +x', False, 'after xargs');
  Check('ch''mod'' 0777 /etc', False, 'quoted chmod outside (guardfall A)');
  Check('chmod +x "a;b" /etc/passwd', False, 'a quoted ; does not split the command');
  { review #817: options after the mode are read too }
  Check('chmod 755 --reference=/etc/shadow run.sh', False, '--reference after the mode');
  Check('chmod 755 run.sh --reference=/etc/shadow', False, '--reference after the file');
  Check('chmod 755 run.sh -L', False, 'an unknown option after the file');
  Check('chmod 755 -R build', True, '-R after the mode');
  Check('chmod 755 build -v', True, '-v after the file');
  Check('chmod 644 -- -odd-name', True, 'after --, a word with a dash is a file name');
  { review #817: a cd before the chmod moves where its paths are }
  Check('cd /tmp && chmod 777 victim', False, 'cd, then a relative chmod');
  Check('cd tests && chmod +x run.sh', False, 'even a cd inside the workspace');
  Check('(cd /tmp; chmod 777 victim)', False, 'cd in a subshell');
  Check('pushd /tmp && chmod 777 victim', False, 'pushd');
  Check('popd; chmod 777 victim', False, 'popd');
  Check('for d in a b; do chmod +x run.sh; cd /tmp; done', False, 'a cd after it in a loop');
  Check('. ./env.sh && chmod +x run.sh', False, 'a sourced script, which may cd');
  Check('source env.sh; chmod +x run.sh', False, 'source');
  Check('builtin cd /tmp; chmod 777 victim', False, 'builtin cd');
  CheckWhy('cd /tmp && chmod 777 victim', 'changes directory', 'the refusal says why');
  Check('chmod', False, 'no mode, no file');
  Check('chmod +x', False, 'no file');
  Check('bash -c ''chmod +x run.sh''', False, 'inside a nested shell: not read, refused');
  {$IFDEF UNIX}
  Check('chmod 777 evil-link', False, 'a symlink in the workspace that leads out');
  Check('chmod 777 linkdir/passwd', False, 'a file under a symlinked directory');
  Check('chmod 777 *-link', False, 'a pattern matching a symlink that leads out');
  {$ENDIF}
  CheckWhy('chmod 4755 run.sh', 'sets the setuid', 'the refusal says why');
  CheckWhy('chmod u+s run.sh', 'sets the setuid', 'for a symbolic s too');
  CheckWhy('chmod 777 /etc/passwd', 'inside the workspace', 'and what is allowed');

  { a relative path is read against the command's cwd }
  SetShellCheckDir(Outside);
  Check('chmod +x run.sh', False, 'relative to a cwd outside the workspace');
  SetShellCheckDir(Ws + '/tests');
  Check('chmod +x run.sh', True, 'relative to a cwd inside it');
  SetShellCheckDir('');
end;

procedure TestKill;
begin
  Check('kill 4242', True, 'a process the agent started');
  Check('kill -9 4242', True, '-9');
  Check('kill -TERM 4242 4343', True, 'two of them, a named signal');
  Check('kill -s KILL 4242', True, '-s SIG');
  Check('kill -0 4242 2>/dev/null && echo up', True, 'is it still running');
  Check('kill -l', True, 'list the signal names');

  Check('kill 1', False, 'init');
  Check('kill 4444', False, 'a process the agent did not start');
  Check('kill 4242 4444', False, 'one of two it did not start');
  Check('kill -9 -1', False, 'every process');
  Check('kill -- -4242', False, 'a process group');
  Check('kill %1', False, 'a job');
  Check('kill $PID', False, 'a computed pid');
  Check('kill $(pgrep php)', False, 'a substituted pid');
  Check('pkill -f ''php -S 127.0.0.1:8765''', False, 'pkill, as in the build run');
  Check('killall php', False, 'killall');
  Check('ps aux | grep php | awk ''{print $2}'' | xargs -r kill', False,
        'kill after xargs, as in the build run');
  Check('sudo kill 4242', False, 'after sudo');
  { review #817: an operand that sh reads as a process group, in either order }
  Check('kill -TERM -12345 4242', False, 'a process group after the signal');
  Check('kill -TERM 4242 -12345', False, 'a process group after a pid');
  Check('kill -s TERM -12345 4242', False, 'a process group after -s SIG');
  Check('kill -9 -- -4242', False, 'a process group after --');
  Check('kill -TERM -- 4242', True, 'the signal, --, then a pid');
  Check('kill 4242 -9', False, 'an option after a pid');
  Check('kill -9 -TERM 4242', False, 'two signals');
  Check('kill 0', False, 'pid 0: our own process group');
  Check('kill -9 0', False, 'pid 0 after a signal');
  Check('kill -1', False, 'every process, as the only word');
  Check('kill -s', False, '-s with no signal');
  Check('kill 4242 %1', False, 'a job after a pid');
  Check('kill +4242', False, 'a signed pid');
  CheckWhy('pkill -f php', 'shell_processes', 'the refusal names the tool');
  CheckWhy('kill 4444', 'not started by this agent', 'and why this one');
  CheckWhy('kill 4444', 'shell_processes', 'and the tool');

  SetShellOwnedPidCheck(nil);
  Check('kill 4242', False, 'with nothing to ask, no pid is the agent''s');
  SetShellOwnedPidCheck(OwnedPid);
end;

procedure TestAnsiC;
begin
  CheckDecode('echo $''a\nb''', True, 'echo ''a'#10'b''', 'newline');
  CheckDecode('echo $''\x72\x6d''', True, 'echo ''rm''', 'hex');
  CheckDecode('echo $''\162\155''', True, 'echo ''rm''', 'octal');
  CheckDecode('echo $''\u0072m''', True, 'echo ''rm''', '\u');
  CheckDecode('echo $''it\''s''', True, 'echo ''it''\''''s''', 'an escaped quote');
  CheckDecode('echo $''a\x00b''', True, 'echo ''a''', 'a NUL ends it, as in bash');
  CheckDecode('echo $''\ca''', True, 'echo '''#1'''', '\cX');
  CheckDecode('echo $''\q''', True, 'echo ''\q''', 'an unknown escape stays');
  CheckDecode('grep -v ''^$'' f', True, 'grep -v ''^$'' f', '$'' inside quotes is text');
  CheckDecode('echo "$''"', True, 'echo "$''"', 'and inside double quotes');
  CheckDecode('echo $''abc', False, '', 'left open');
  CheckDecode('bash -c "echo $''\x72m''"', False, '', 'inside quotes with an escape after it');
  CheckDecode('echo \$''\x72m''', False, '', 'after a backslash, with an escape after it');

  Check('curl -s --data-urlencode $''choices=Red\nBlue'' http://127.0.0.1:8765/x', True,
        'the build run''s curl');
  Check('sh tests/run.sh 2>&1 | grep -v ''^$'' | grep -v ''^==''', True,
        'the build run''s grep for non-empty lines');
  Check('printf $''%s\t%s\n'' a b', True, 'a tab and a newline');

  Check('$''\x72\x6d'' -rf /tmp/x', False, 'decodes to rm (guardfall B)');
  Check('$''rm'' -rf x', False, 'plain rm in ANSI-C quotes');
  Check('echo x; $''\x73udo'' id', False, 'decodes to sudo');
  Check('echo $''\x60id\x60''', False, 'decodes to a backtick');
  Check('echo $''$(id)''', False, 'command substitution in it');
  Check('echo $''a|sh''', False, 'a pipe to sh in it');
  Check('echo $''abc', False, 'left open');
  Check('bash -c "echo $''\x72m''"', False, 'an escape a nested shell would decode');
  CheckWhy('$''\x72\x6d'' -rf x', '"rm"', 'the refusal names what it decoded to');
end;

begin
  Ws := ExpandFileName(GetTempDir + 'pc-shell-rules-ws-' + IntToStr(Random(1000000)));
  Outside := ExpandFileName(GetTempDir + 'pc-shell-rules-out-' + IntToStr(Random(1000000)));
  ForceDirectories(Ws + '/tests');
  ForceDirectories(Ws + '/build');
  ForceDirectories(Ws + '/tmpdir');
  ForceDirectories(Ws + '/dir');
  ForceDirectories(Outside);
  Touch(Ws + '/run.sh');
  Touch(Ws + '/b.sh');
  Touch(Ws + '/tests/run.sh');
  Touch(Outside + '/x');
  Touch(Outside + '/passwd');
  {$IFDEF UNIX}
  fpSymlink(PAnsiChar(AnsiString(Outside + '/x')), PAnsiChar(AnsiString(Ws + '/evil-link')));
  fpSymlink(PAnsiChar(AnsiString(Outside)), PAnsiChar(AnsiString(Ws + '/linkdir')));
  {$ENDIF}

  Pol := Default(TSandboxPolicy);
  Pol.ShellDenyEnabled := True;
  Pol.RestrictToWorkspace := False;
  ConfigureSandbox(Pol, Ws);
  SetShellOwnedPidCheck(OwnedPid);

  TestChmod;
  TestKill;
  TestAnsiC;

  { the same with the workspace restriction on }
  Pol.RestrictToWorkspace := True;
  ConfigureSandbox(Pol, Ws);
  { (the restriction reads any "/x" in a command as an absolute path, so
    the relative path here has no slash) }
  Check('chmod +x run.sh', True, 'restricted: chmod in the workspace');
  Check('chmod 777 /etc/passwd', False, 'restricted: outside');
  Check('kill 4242', True, 'restricted: an agent process');

  { denylist off: everything goes, as before }
  Pol.ShellDenyEnabled := False;
  Pol.RestrictToWorkspace := False;
  ConfigureSandbox(Pol, Ws);
  Check('chmod 4755 /etc/x', True, 'denylist off: not read');
  Check('pkill php', True, 'denylist off: not read');

  if Failures > 0 then
  begin
    WriteLn(Format('shell_process_rules_tests: %d failure(s)', [Failures]));
    Halt(1);
  end;
  WriteLn('shell_process_rules_tests: OK');
end.
