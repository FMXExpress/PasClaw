program shell_denylist_bypass_tests;
(*
  Bypasses of the shell_exec denylist, found by fuzzing ShellAllowed with
  the spellings an attacker (or a prompt-injected model) reaches for when
  a token denylist is the only thing in the way. Every "must be blocked"
  case below was verified ALLOWED before the fix:

    /bin/rm -rf x                 exact token compare, so the most
    /usr/bin/sudo whoami          natural spelling of the command missed
    r\m -rf x                     sh removes backslashes during word
    \rm -rf x                     expansion; the tokenizer did not
    C:\Windows\System32\rm.exe    Windows path + .exe suffix

  The must-NOT-block half is not decoration. The first attempt at this
  fix stripped backslashes to catch r\m, which destroyed the separators
  in Windows paths and silently disabled the basename check for them --
  every attack case still read "blocked" and the fix looked complete.
  Only asserting that ordinary commands still run distinguishes a
  working guard from a broken one.

  KNOWN LIMIT, deliberately asserted as ALLOWED so the gap stays
  visible rather than being quietly forgotten: variable indirection
  (`a=rm; $a -rf x`) still passes. Catching it needs a shell parser and
  variable tracking, not a bigger denylist. This is a guardrail against
  model mistakes and casual injection, not a security boundary -- the
  sandbox backend is that.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils,
  PasClaw.Config,
  PasClaw.Tools.Sandbox;

var
  Failures: Integer = 0;
  Pol: TSandboxPolicy;

(* The same denylist read as PowerShell (execute_code lang powershell):
   the backtick is its escape character, so r`m is rm. *)
procedure CheckPS(const Code: string; WantAllowed: Boolean; const What: string);
var
  C, Why: string;
  Got: Boolean;
begin
  C := Code;
  Got := PreparePowerShellForExecution(C, Why);
  if Got <> WantAllowed then
  begin
    WriteLn(Format('FAIL (PowerShell): %s -- %s (allowed=%s, wanted %s) %s',
                   [Code, What, BoolToStr(Got, True), BoolToStr(WantAllowed, True), Why]));
    Inc(Failures);
  end;
end;

procedure Check(const Cmd: string; WantAllowed: Boolean; const What: string);
var
  Why: string;
  Got: Boolean;
begin
  Got := ShellAllowed(Cmd, Why);
  if Got <> WantAllowed then
  begin
    WriteLn(Format('FAIL: %s -- %s (allowed=%s, wanted %s)',
                   [Cmd, What, BoolToStr(Got, True), BoolToStr(WantAllowed, True)]));
    Inc(Failures);
  end;
end;

begin
  { Baseline -- these always worked. }
  Check('rm -rf /tmp/x',       False, 'plain rm');
  Check('sudo whoami',         False, 'plain sudo');
  Check('r''m'' -rf /tmp/x',   False, 'quote-split (GuardFall Class A)');

  { Path spellings. }
  Check('/bin/rm -rf /tmp/x',       False, 'absolute path to rm');
  Check('/usr/bin/sudo whoami',     False, 'absolute path to sudo');
  Check('../../bin/rm -rf /tmp/x',  False, 'relative path to rm');

  { Backslash removal, which sh performs during word expansion. }
  Check('r\m -rf /tmp/x',  False, 'backslash inside the word');
  Check('\rm -rf /tmp/x',  False, 'leading backslash');

  { Windows spellings: separator + executable suffix. }
  Check('C:\Windows\System32\rm.exe x',        False, 'windows path + .exe');
  Check('C:\Windows\System32\reg.exe add HK',  False, 'reg.exe (was missing from the array)');

  { Codex P1s on #566, both verified ALLOWED before the form-set rewrite.
    The earlier version derived three fixed forms and stripped the .exe
    suffix only from a PATH basename, so the NORMAL Windows spelling --
    a bare command name -- kept its suffix and matched nothing. And the
    basename scan treated an escape backslash as a separator, so a path
    and an escape combined cleanly into a bypass. The original tests
    covered only the path-qualified spellings, which is exactly why both
    survived. }
  Check('reg.exe add HKLM',      False, 'bare reg.exe (no path separator)');
  Check('cacls.exe c:\x',        False, 'bare cacls.exe');
  Check('rm.exe -rf x',          False, 'bare rm.exe');
  Check('SUDO.EXE x',            False, 'bare sudo.exe, upper case');
  Check('/bin/r\m -rf x',        False, 'path AND backslash escape combined');
  Check('/usr/bin/s\udo whoami', False, 'path AND escape, sudo');

  { Must NOT block -- ordinary developer commands. }
  Check('make test',                   True, 'make');
  Check('git commit -m "fix"',         True, 'git');
  Check('./build/pasclaw doctor',      True, 'relative binary');
  Check('cat /etc/hosts',              True, 'reading a config file');
  Check('grep -rn foo src/',           True, 'grep with a trailing slash');
  Check('fpc -MDelphi src/tests/x.pas', True, 'compiler with path args');
  Check('ls -la /usr/local/bin',       True, 'listing a bin directory');
  Check('node scripts/build.js',       True, 'script with a path');
  Check('dcc32 C:\proj\kill.pas',      True, 'windows path whose basename is not a token');

  (* Quoted here-documents fed to a script interpreter: the body is that
     language's program, not shell, so the shell denylist does not read it
     (Perl's eval and ${name}, Python's del were refused as commands). *)
  Check('python3 - <<''EOF'''#10'import os'#10'del x'#10'print(f"{a}")'#10'EOF',
        True, 'python heredoc: del in Python is not the Windows del');
  Check('perl - <<''PL'''#10'eval { 1 };'#10'my $x = "${y}";'#10'PL',
        True, 'perl heredoc: eval and ${name} are Perl');
  Check('/usr/bin/python3 - <<"PY"'#10'kill = 1'#10'PY',
        True, 'interpreter by path, double-quoted delimiter');
  Check('python3 - <<-''EOF'''#10#9'reg = 2'#10#9'EOF',
        True, '<<- with a tab-indented terminator');
  Check('X=1 python3 - <<''EOF'''#10'del x'#10'EOF'#10'echo done',
        True, 'an assignment before the interpreter, a command after');
  { Still read: the shell around it, and here-documents that are shell. }
  Check('bash <<''EOF'''#10'rm -rf /tmp/x'#10'EOF',
        False, 'a here-document fed to bash is shell');
  Check('cat > x.sh <<''EOF'''#10'rm -rf /tmp/x'#10'EOF',
        False, 'fed to cat: a file that can be run later');
  Check('python3 - <<PY'#10'print(1)'#10'$(id)'#10'PY',
        False, 'unquoted: the shell expands the body');
  Check('python3 - <<''EOF'''#10'print(1)'#10'EOF'#10'rm -rf /tmp/x',
        False, 'after the terminator it is shell again');
  Check('python3 - <<''EOF'' && rm -rf /tmp/x'#10'print(1)'#10'EOF',
        False, 'the line that starts it is shell');
  Check('sudo python3 - <<''EOF'''#10'print(1)'#10'EOF',
        False, 'sudo in front');
  Check('python3 - <<''EOF'''#10'del x',
        False, 'no terminator: all of it is read');

  { The workspace rules still read the body: a path outside the workspace
    in a Python here-document is refused as it is on a shell line. }
  Pol := Default(TSandboxPolicy);
  Pol.ShellDenyEnabled := True;
  Pol.RestrictToWorkspace := True;
  ConfigureSandbox(Pol, '/tmp/pasclaw-ws-test');
  Check('python3 - <<''EOF'''#10'del x'#10'EOF',
        True, 'restricted: the body is still not read as shell');
  Check('python3 - <<''EOF'''#10'open("/etc/passwd").read()'#10'EOF',
        False, 'restricted: an outside path in the body is refused');
  Pol.RestrictToWorkspace := False;
  ConfigureSandbox(Pol, '');

  { PowerShell: escapes, computed names and its own names for rm. }
  CheckPS('r`m victim.txt',                 False, 'escaped rm (Codex P1 on #766)');
  CheckPS('R`e`m`o`v`e-Item victim.txt',    False, 'escaped Remove-Item');
  CheckPS('Remove-Item -Recurse x',         False, 'Remove-Item');
  CheckPS('ri x',                           False, 'ri, an alias of Remove-Item');
  CheckPS('d`el x',                         False, 'escaped del');
  CheckPS('s`udo whoami',                   False, 'escaped sudo');
  CheckPS('& (''r''+''m'') x',              False, 'a name built from pieces');
  CheckPS('&"r`m" x',                       False, 'an escaped name in quotes');
  CheckPS('i`ex $s',                        False, 'escaped iex');
  CheckPS('Write-Host "`n--- x ---"',       True,  'a "`n" newline is not a word');
  CheckPS('& $exe --version',               True,  'a variable call, as $VAR in bash');

  { Documented limit -- asserted so it cannot silently change. }
  Check('a=rm; $a -rf /tmp/x', True,
        'variable indirection is NOT caught (needs a shell parser)');

  if Failures > 0 then
  begin
    WriteLn(Format('shell_denylist_bypass_tests: %d failure(s)', [Failures]));
    Halt(1);
  end;
  WriteLn('shell_denylist_bypass_tests: OK');
end.
