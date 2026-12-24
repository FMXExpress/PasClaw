(*
  PasClaw.Tools.ToolClient -- the `tool` clients execute_code puts in a
  script that runs where the pasclaw executable cannot.

  A script's `tool <name> '<json>'` used to be one thing everywhere: run
  `$PASCLAW_BIN __tool`, the host's own executable, which dials the tool
  RPC. Under the Docker shell backend that needs the executable inside the
  container: bind-mounted on a Linux host, where it also runs. On a Windows
  host it was not mounted and could not run if it were (a PE in a Linux
  container), and the script got
      C:/.../PasClaw.exe: No such file or directory
  On macOS the Mach-O was mounted and failed to start. With code mode on
  that is every MCP tool unreachable from the container.

  So where the executable cannot run, the script gets a client for the
  tool RPC written in its own language instead, with nothing to install:

    bash        pasclaw_tool.sh beside the script: bash's own /dev/tcp
                (bash and coreutils are all it needs), then python3, then
                curl (telnet://), and one line saying what to do when none
                connects. It asks for the raw reply (PasClaw.Tools.RPC) and
                sends the arguments as bytes after the request line, so it
                holds no JSON parser and no escaping.
    python      socket + json, in the runner the script starts through
    node        a child node (net is asynchronous, `tool` is not)
    php         stream_socket_client
    powershell  System.Net.Sockets.TcpClient (pwsh 7)
    pascal      ssockets, in the pasclaw_tool unit

  They read the port, the token and the host to dial from the file
  $PASCLAW_TOOL_RPC_INFO names, as `pasclaw __tool` does: the token is
  never on a command line. Every gate (permission rules, ask-before, plan
  and space mode, hooks) is on the server's side of the RPC, so a call
  through a client meets exactly what `pasclaw __tool` meets.

  The sources are plain ASCII, split into short literals (FPC caps one at
  255 characters).
*)
unit PasClaw.Tools.ToolClient;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

type
  (* How a script's `tool` reaches the tool RPC. *)
  TToolCallRoute = (
    tcrHostBinary,   { run $PASCLAW_BIN __tool: this executable }
    tcrRpcClient);   { the script's own client, from this unit }

const
  { The bash client's file name, under $PASCLAW_HOME/tmp. }
  BashToolClientFile = 'pasclaw_tool.sh';

(* 'windows', 'darwin', 'linux' or 'other': what this executable was built
   for. *)
function ToolClientHostOS: string;

(* Pure. BackendIsLocal: scripts run on this host, so this executable runs
   there. Otherwise they run in the backend's Linux container: an
   executable that is not Linux's cannot, and a Linux one does only when a
   probe there started it (HostBinaryRunsThere: mounted, same architecture,
   a libc it can use). *)
function DecideToolCallRoute(const HostOS: string; BackendIsLocal,
                             HostBinaryRunsThere: Boolean): TToolCallRoute;

const
  (* How execute_code asks whether this executable starts in a container:
     it runs it there with this variable set to '1', and any program that
     links this unit answers with the line below and exits 0 before doing
     anything else (this unit's initialization). A program that is not
     there, or cannot be loaded, ends 126 or 127 in the shell. Not a
     subcommand: a test harness that links the tools is asked the same way,
     and must not start running its tests inside its own test. *)
  ToolClientProbeEnv    = 'PASCLAW_PROBE_EXEC';
  ToolClientProbeAnswer = 'pasclaw-exec-probe-ok';

function BashToolClientSource: string;
{ `def tool(name, args=None):` and its body, for the Python runner. }
function PythonToolClientSource: string;
{ One line each, like the host-binary helpers they stand in for. }
function NodeToolClientLine: string;
function PhpToolClientLine: string;
function PowerShellToolClientLine: string;
{ The pasclaw_tool unit. }
function PascalToolClientUnitSource: string;

implementation

uses
  SysUtils;

function ToolClientHostOS: string;
begin
  {$IF DEFINED(MSWINDOWS)}
  Result := 'windows';
  {$ELSEIF DEFINED(DARWIN) OR DEFINED(MACOS)}
  Result := 'darwin';
  {$ELSEIF DEFINED(LINUX)}
  Result := 'linux';
  {$ELSE}
  Result := 'other';
  {$IFEND}
end;

function DecideToolCallRoute(const HostOS: string; BackendIsLocal,
                             HostBinaryRunsThere: Boolean): TToolCallRoute;
begin
  if BackendIsLocal then Exit(tcrHostBinary);
  if (HostOS = 'linux') and HostBinaryRunsThere then Exit(tcrHostBinary);
  Result := tcrRpcClient;
end;

function BashToolClientSource: string;
begin
  Result :=
    '# Written by PasClaw: execute_code''s `tool` for a bash script that runs where'#10 +
    '# the pasclaw executable cannot (a Linux container under a Windows or macOS'#10 +
    '# host). Speaks the tool RPC itself: bash''s /dev/tcp, else python3, else curl.'#10 +
    '# Usage: tool <name> [''<json>'' | @file | --args-file <file> | --args-stdin]'#10 +
    '#        tool --catalog [server]'#10 +
    '# Exit: 0 result on stdout; 1 the tool failed (message on stderr); 2 no call.'#10 +
    'pc_die() { printf ''tool: %s\n'' "$1" >&2; exit 2; }'#10 +
    '[ "$#" -ge 1 ] || pc_die "usage: tool <name> [''<json>'' | @file | --args-stdin], or tool --catalog [server]"'#10 +
    'pc_name=$1'#10 +
    'pc_file='#10 +
    'pc_body='#10 +
    'pc_info=$PASCLAW_TOOL_RPC_INFO'#10 +
    '[ -n "$pc_info" ] || pc_die ''PASCLAW_TOOL_RPC_INFO is not set: tool works only inside an execute_code script'''#10 +
    '[ -r "$pc_info" ] || pc_die "the tool RPC file $pc_info is not readable here: the execute_code call that start' +
    'ed this script has ended, or its run/ directory is not mounted in this container"'#10 +
    'pc_text=$(cat -- "$pc_info")'#10 +
    'pc_port='#10 +
    'pc_token='#10 +
    'pc_host=127.0.0.1'#10 +
    '[[ $pc_text =~ \"port\":\ *([0-9]+) ]] && pc_port=${BASH_REMATCH[1]}'#10 +
    '[[ $pc_text =~ \"token\":\ *\"([0-9A-Za-z]+)\" ]] && pc_token=${BASH_REMATCH[1]}'#10 +
    '[[ $pc_text =~ \"host\":\ *\"([0-9A-Za-z._:-]+)\" ]] && pc_host=${BASH_REMATCH[1]}'#10 +
    '[ -n "$pc_port" ] && [ -n "$pc_token" ] || pc_die "the tool RPC file $pc_info has no port or token"'#10 +
    'pc_safe=''^[0-9A-Za-z_.:/@-]*$'''#10 +
    'if [ "$pc_name" = --catalog ]; then'#10 +
    '  [[ ${2-} =~ $pc_safe ]] || pc_die "not a server name: $2"'#10 +
    '  pc_head="{\"token\":\"$pc_token\",\"reply\":\"raw\",\"catalog\":\"${2-}\"}"'#10 +
    '  pc_len=0'#10 +
    'else'#10 +
    '  [[ $pc_name =~ $pc_safe ]] || pc_die "not a tool name: $pc_name"'#10;
  Result := Result +
    '  case ${2-} in'#10 +
    '    --args-stdin) pc_body=$(cat) ;;'#10 +
    '    --args-file) [ "$#" -ge 3 ] || pc_die ''--args-file needs a path''; pc_file=$3 ;;'#10 +
    '    @*) pc_file=${2#@} ;;'#10 +
    '    *) pc_body=${2-} ;;'#10 +
    '  esac'#10 +
    '  if [ -n "$pc_file" ]; then'#10 +
    '    [ -r "$pc_file" ] || pc_die "no arguments file \"$pc_file\""'#10 +
    '    pc_len=$(wc -c < "$pc_file")'#10 +
    '  else'#10 +
    '    [ -n "$pc_body" ] || pc_body=''{}'''#10 +
    '    pc_len=$(printf ''%s'' "$pc_body" | wc -c)'#10 +
    '  fi'#10 +
    '  pc_len=$((pc_len))'#10 +
    '  pc_head="{\"token\":\"$pc_token\",\"reply\":\"raw\",\"name\":\"$pc_name\",\"args_len\":$pc_len}"'#10 +
    'fi'#10 +
    'pc_request() {'#10 +
    '  printf ''%s\n'' "$pc_head"'#10 +
    '  if [ -n "$pc_file" ]; then cat -- "$pc_file"; elif [ "$pc_len" -gt 0 ]; then printf ''%s'' "$pc_body"; fi'#10 +
    '}'#10 +
    '# Each transport writes what the server sends to stdout, after a line "C"'#10 +
    '# once it is connected (so a connection that never opens is given up on'#10 +
    '# after 5 s), or a line "E <why>" when it could not connect.'#10 +
    'pc_devtcp() {'#10 +
    '  exec 3<>"/dev/tcp/$pc_host/$pc_port" || { echo ''E failed''; return; }'#10 +
    '  echo C'#10 +
    '  pc_request >&3'#10 +
    '  cat <&3'#10 +
    '}'#10 +
    'pc_python3() {'#10;
  Result := Result +
    '  command -v python3 >/dev/null 2>&1 || { echo ''E not installed''; return; }'#10 +
    '  pc_request | python3 -c '''#10 +
    'import socket, sys'#10 +
    'try:'#10 +
    '    s = socket.create_connection((sys.argv[1], int(sys.argv[2])), 5)'#10 +
    'except Exception as e:'#10 +
    '    print("E failed (%s)" % e)'#10 +
    '    sys.exit(0)'#10 +
    'o = sys.stdout.buffer'#10 +
    'o.write(b"C\n")'#10 +
    'o.flush()'#10 +
    's.settimeout(None)'#10 +
    's.sendall(sys.stdin.buffer.read())'#10 +
    'while True:'#10 +
    '    b = s.recv(65536)'#10 +
    '    if not b:'#10 +
    '        break'#10 +
    '    o.write(b)'#10 +
    '    o.flush()'#10 +
    ''' "$pc_host" "$pc_port"'#10 +
    '}'#10 +
    'pc_curl() {'#10 +
    '  command -v curl >/dev/null 2>&1 || { echo ''E not installed''; return; }'#10 +
    '  # telnet:// is a plain TCP stream in curl; the request goes in on stdin'#10 +
    '  pc_request | curl -sS -N --connect-timeout 5 "telnet://$pc_host:$pc_port" || echo "E failed (curl exit $?)"'#10 +
    '}'#10 +
    'pc_tried='#10 +
    'for pc_t in ${PASCLAW_TOOL_TRANSPORTS:-devtcp python3 curl}; do'#10 +
    '  case $pc_t in devtcp|python3|curl) ;; *) continue ;; esac'#10 +
    '  exec 4< <("pc_$pc_t" 2>/dev/null)'#10;
  Result := Result +
    '  pc_pid=$!'#10 +
    '  pc_line='#10 +
    '  if [ "$pc_t" = curl ]; then'#10 +
    '    # curl says nothing on connecting: its first line is the answer''s'#10 +
    '    IFS= read -r -t 65 pc_line <&4'#10 +
    '  else'#10 +
    '    IFS= read -r -t 6 pc_line <&4 || pc_line="E failed (no connection within 5 s)"'#10 +
    '    [ "$pc_line" = C ] && { pc_line=; IFS= read -r -t 60 pc_line <&4; }'#10 +
    '  fi'#10 +
    '  pc_line=${pc_line%$''\r''}'#10 +
    '  case $pc_line in'#10 +
    '    ok) cat <&4; pc_rc=0 ;;'#10 +
    '    err) cat <&4 >&2; pc_rc=1 ;;'#10 +
    '    E\ *)'#10 +
    '      kill "$pc_pid" 2>/dev/null'#10 +
    '      exec 4<&-'#10 +
    '      case $pc_t in devtcp) pc_what=''bash /dev/tcp'' ;; *) pc_what=$pc_t ;; esac'#10 +
    '      pc_tried="$pc_tried${pc_tried:+; }$pc_what: ${pc_line#E }"'#10 +
    '      continue ;;'#10 +
    '    '''') kill "$pc_pid" 2>/dev/null; pc_die "no answer from PasClaw''s tool RPC at $pc_host:$pc_port within 60 s' +
    ' (the call may still be running)" ;;'#10 +
    '    *) kill "$pc_pid" 2>/dev/null; pc_die "PasClaw''s tool RPC answered: $pc_line" ;;'#10 +
    '  esac'#10 +
    '  exec 4<&-'#10 +
    '  kill "$pc_pid" 2>/dev/null'#10 +
    '  exit "$pc_rc"'#10 +
    'done'#10 +
    'pc_die "cannot reach PasClaw''s tool RPC at $pc_host:$pc_port from where this script runs ($pc_tried). With the' +
    ' Docker shell backend the container must reach the host: use network bridge or host (not none), let the host f' +
    'irewall accept connections from Docker''s network, and have bash, python3 or curl in the image."'#10;
end;

function PythonToolClientSource: string;
begin
  Result :=
    'def tool(name, args=None):'#10 +
    '    import json as _j, os as _o, socket as _s'#10 +
    '    _p = _o.environ.get(''PASCLAW_TOOL_RPC_INFO'')'#10 +
    '    if not _p:'#10 +
    '        raise RuntimeError(''tool %s: PASCLAW_TOOL_RPC_INFO is not set: tool works only inside an execute_code ' +
    'script'' % name)'#10 +
    '    try:'#10 +
    '        with open(_p, encoding=''utf-8'') as _f:'#10 +
    '            _i = _j.load(_f)'#10 +
    '        _a = (_i.get(''host'') or ''127.0.0.1'', int(_i[''port'']))'#10 +
    '        _q = {''token'': _i[''token'']}'#10 +
    '    except (OSError, ValueError, KeyError, TypeError) as _e:'#10 +
    '        raise RuntimeError(''tool %s: the tool RPC file %s could not be read here (%s): the execute_code call t' +
    'hat started this script has ended, or its run/ directory is not mounted in this container'' % (name, _p, _e))'#10 +
    '    if name == ''--catalog'':'#10 +
    '        _q[''catalog''] = args or '''''#10 +
    '    else:'#10 +
    '        _q[''name''] = name'#10 +
    '        _q[''args_text''] = args if isinstance(args, str) else _j.dumps({} if args is None else args)'#10 +
    '    try:'#10 +
    '        _c = _s.create_connection(_a, 5)'#10 +
    '    except OSError as _e:'#10 +
    '        raise RuntimeError("tool %s: cannot reach PasClaw''s tool RPC at %s:%d from where this script runs (%s)' +
    '. With the Docker shell backend the container must reach the host: use network bridge or host (not none), and ' +
    'let the host firewall accept connections from Docker''s network." % (name, _a[0], _a[1], _e))'#10 +
    '    _b = []'#10 +
    '    try:'#10 +
    '        _c.settimeout(60)'#10 +
    '        _c.sendall((_j.dumps(_q) + ''\n'').encode(''utf-8''))'#10 +
    '        while True:'#10;
  Result := Result +
    '            _d = _c.recv(65536)'#10 +
    '            if not _d:'#10 +
    '                break'#10 +
    '            _b.append(_d)'#10 +
    '            if b''\n'' in _d:'#10 +
    '                break'#10 +
    '    except OSError as _e:'#10 +
    '        raise RuntimeError("tool %s: no answer from PasClaw''s tool RPC within 60 s (%s)" % (name, _e))'#10 +
    '    finally:'#10 +
    '        _c.close()'#10 +
    '    try:'#10 +
    '        _r = _j.loads(b''''.join(_b).decode(''utf-8''))'#10 +
    '    except ValueError:'#10 +
    '        raise RuntimeError("tool %s: PasClaw''s tool RPC sent no answer" % name)'#10 +
    '    if _r.get(''err''):'#10 +
    '        raise RuntimeError(''tool %s: %s'' % (name, _r[''err'']))'#10 +
    '    return (_r.get(''result'') or '''').rstrip(''\n'')'#10;
end;

function NodeToolClientLine: string;
begin
  Result :=
    'function tool(name, args) { const cp = typeof require === ''function'' ? require(''child_process'') : process.getB' +
    'uiltinModule(''child_process''); const c = name === ''--catalog''; const q = c ? {catalog: args || ''''} : {name: na' +
    'me, args_text: typeof args === ''string'' ? args : JSON.stringify(args === undefined || args === null ? {} : arg' +
    's)}; const r = cp.spawnSync(process.execPath, [''-e'', "const fs = require(''fs''), net = require(''net''); const ou' +
    't = (r) => { process.stdout.write(JSON.stringify(r)); process.exit(0); }; let q; const p = process.env.PASCLAW' +
    '_TOOL_RPC_INFO; if (!p) out({err: ''PASCLAW_TOOL_RPC_INFO is not set: tool works only inside an execute_code sc' +
    'ript''}); let i; try { i = JSON.parse(fs.readFileSync(p, ''utf8'')); q = JSON.parse(fs.readFileSync(0, ''utf8'')); ' +
    'q.token = i.token; } catch (e) { out({err: ''the tool RPC file '' + p + '' could not be read here ('' + e.message ' +
    '+ ''): the execute_code call that started this script has ended, or its run/ directory is not mounted in this c' +
    'ontainer''}); } const host = i.host || ''127.0.0.1''; const s = net.connect({host: host, port: i.port}); const bu' +
    'fs = []; let up = false; const t = setTimeout(() => s.destroy(new Error(''no connection within 5 s'')), 5000); s' +
    '.on(''connect'', () => { up = true; clearTimeout(t); s.setTimeout(60000); s.write(JSON.stringify(q) + ''\\n''); })' +
    '; s.on(''timeout'', () => s.destroy(new Error(''no answer within 60 s''))); s.on(''data'', (d) => { bufs.push(d); if' +
    ' (d.includes(10)) s.end(); }); s.on(''error'', (e) => { clearTimeout(t); out({err: up ? \"no answer from PasClaw' +
    '''s tool RPC (\" + e.message + '')'' : \"cannot reach PasClaw''s tool RPC at \" + host + '':'' + i.port + '' from whe' +
    're this script runs ('' + e.message + \"). With the Docker shell backend the container must reach the host: use' +
    ' network bridge or host (not none), and let the host firewall accept connections from Docker''s network.\"}); }' +
    '); s.on(''close'', () => { const b = Buffer.concat(bufs).toString(''utf8''); if (b.trim() === '''') out({err: \"PasC' +
    'law''s tool RPC sent no answer\"}); process.stdout.write(b, () => process.exit(0)); });"], {input: JSON.stringi' +
    'fy(q), encoding: ''utf8'', maxBuffer: 1073741824}); if (r.error) throw r.error; let a; try { a = JSON.parse(r.st' +
    'dout); } catch (e) { throw new Error(''tool '' + name + '': '' + ((r.stderr || r.stdout || '''').trim() || ''no answe' +
    'r'')); } if (a.err) throw new Error(''tool '' + name + '': '' + a.err); return (a.result || '''').replace(/\n+$/, '''')' +
    '; }';
end;

function PhpToolClientLine: string;
begin
  Result :=
    'function tool($name, $args = null) { $p = getenv(''PASCLAW_TOOL_RPC_INFO''); if (!$p) { throw new RuntimeExcepti' +
    'on("tool $name: PASCLAW_TOOL_RPC_INFO is not set: tool works only inside an execute_code script"); } $i = json' +
    '_decode((string)@file_get_contents($p), true); if (!is_array($i) || empty($i[''port'']) || empty($i[''token''])) {' +
    ' throw new RuntimeException("tool $name: the tool RPC file $p could not be read here: the execute_code call th' +
    'at started this script has ended, or its run/ directory is not mounted in this container"); } $h = empty($i[''h' +
    'ost'']) ? ''127.0.0.1'' : $i[''host'']; $q = [''token'' => $i[''token'']]; if ($name === ''--catalog'') { $q[''catalog''] =' +
    ' (string)$args; } else { $q[''name''] = $name; $q[''args_text''] = is_string($args) ? $args : json_encode(($args =' +
    '== null || $args === []) ? new stdClass() : $args); } $s = @stream_socket_client(''tcp://'' . $h . '':'' . $i[''por' +
    't''], $en, $es, 5); if (!$s) { throw new RuntimeException("tool $name: cannot reach PasClaw''s tool RPC at $h:" ' +
    '. $i[''port''] . " from where this script runs ($es). With the Docker shell backend the container must reach the' +
    ' host: use network bridge or host (not none), and let the host firewall accept connections from Docker''s netwo' +
    'rk."); } stream_set_timeout($s, 60); fwrite($s, json_encode($q) . "\n"); $b = ''''; while (!feof($s)) { $d = fre' +
    'ad($s, 65536); if ($d === false || $d === '''') { break; } $b .= $d; if (strpos($d, "\n") !== false) { break; } ' +
    '} fclose($s); $r = json_decode($b, true); if (!is_array($r)) { throw new RuntimeException("tool $name: no answ' +
    'er from PasClaw''s tool RPC within 60 s"); } if (!empty($r[''err''])) { throw new RuntimeException("tool $name: "' +
    ' . $r[''err'']); } return rtrim(isset($r[''result'']) ? $r[''result''] : '''', "\n"); }';
end;

function PowerShellToolClientLine: string;
begin
  Result :=
    'function tool { $n = [string]$args[0]; $x = ''''; if ($args.Count -gt 1) { $x = [string]$args[1] }; $piped = @($' +
    'input); $w = "With the Docker shell backend the container must reach the host: use network bridge or host (not' +
    ' none), and let the host firewall accept connections from Docker''s network."; $bad = { param($m) [Console]::Er' +
    'ror.WriteLine(''tool: '' + $m); $global:LASTEXITCODE = 2 }; $p = $env:PASCLAW_TOOL_RPC_INFO; if (-not $p) { & $b' +
    'ad ''PASCLAW_TOOL_RPC_INFO is not set: tool works only inside an execute_code script''; return }; $port = 0; $to' +
    'k = ''''; $h = ''''; try { $j = [Text.Json.JsonDocument]::Parse([IO.File]::ReadAllText($p)).RootElement; $port = $' +
    'j.GetProperty(''port'').GetInt32(); $tok = $j.GetProperty(''token'').GetString(); $e = $j; if ($j.TryGetProperty(''' +
    'host'', [ref]$e)) { $h = $e.GetString() } } catch { $port = 0 }; if ($port -le 0 -or -not $tok) { & $bad "the t' +
    'ool RPC file $p could not be read here: the execute_code call that started this script has ended, or its run/ ' +
    'directory is not mounted in this container"; return }; if (-not $h) { $h = ''127.0.0.1'' }; $q = [ordered]@{ tok' +
    'en = $tok }; if ($n -eq ''--catalog'') { $q.catalog = $x } else { $t = $x; $f = ''''; if ($x -eq ''--args-file'') { ' +
    '$f = [string]$args[2] } elseif ($x.StartsWith(''@'')) { $f = $x.Substring(1) }; if ($f) { if (-not (Test-Path -L' +
    'iteralPath $f)) { & $bad "no arguments file `"$f`""; return }; $t = [IO.File]::ReadAllText((Resolve-Path -Lite' +
    'ralPath $f).ProviderPath) } elseif ($x -eq ''--args-stdin'') { $t = $piped -join "`n" }; $q.name = $n; $q.args_t' +
    'ext = $t }; $c = [Net.Sockets.TcpClient]::new(); try { if (-not $c.ConnectAsync($h, $port).Wait(5000)) { throw' +
    ' ''no connection within 5 s'' } } catch { $c.Close(); & $bad "cannot reach PasClaw''s tool RPC at ${h}:$port from' +
    ' where this script runs ($($_.Exception.GetBaseException().Message)). $w"; return }; $r = $null; try { $s = $c' +
    '.GetStream(); $s.ReadTimeout = 60000; $u = [Text.UTF8Encoding]::new($false); $b = $u.GetBytes(($q | ConvertTo-' +
    'Json -Compress) + "`n"); $s.Write($b, 0, $b.Length); $r = [IO.StreamReader]::new($s, $u).ReadLine() } catch { ' +
    '$r = $null } finally { $c.Close() }; $a = @{}; try { foreach ($k in [Text.Json.JsonDocument]::Parse([string]$r' +
    ').RootElement.EnumerateObject()) { $a[$k.Name] = $k.Value.GetString() } } catch { & $bad "no answer from PasCl' +
    'aw''s tool RPC within 60 s"; return }; if ($a[''err'']) { [Console]::Error.WriteLine($a[''err'']); $global:LASTEXIT' +
    'CODE = 1; return }; $global:LASTEXITCODE = 0; ([string]$a[''result''] -replace "(`r?`n)+$", '''') -split "`r?`n" }' +
    '; $Error.Clear()';
end;

function PascalToolClientUnitSource: string;
begin
  Result :=
    'unit pasclaw_tool;'#10 +
    '{ execute_code''s `tool` for Pascal scripts that run where the pasclaw'#10 +
    '  executable cannot (a Linux container under a Windows or macOS host): it'#10 +
    '  speaks PasClaw''s tool RPC itself. Written by PasClaw; loaded into every'#10 +
    '  Pascal script (-Fa). }'#10 +
    '{$mode objfpc}{$H+}'#10 +
    'interface'#10 +
    'uses SysUtils, Classes;'#10 +
    'type'#10 +
    '  EPasClawTool = class(Exception);'#10 +
    '{ Name: the tool; ArgsJSON: its arguments as a JSON object. Raises'#10 +
    '  EPasClawTool when the tool fails. tool(''--catalog'', ''<server>'') returns'#10 +
    '  the code-mode schemas. }'#10 +
    'function tool(const Name: string; const ArgsJSON: string = ''{}''): string;'#10 +
    'implementation'#10 +
    'uses ssockets;'#10 +
    '{ Bytes in, bytes out: the text is UTF-8 whatever the program''s code page. }'#10 +
    'function ReadAll(const Path: string): string;'#10 +
    'var'#10 +
    '  F: TFileStream;'#10 +
    'begin'#10 +
    '  F := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);'#10 +
    '  try'#10 +
    '    SetLength(Result, F.Size);'#10 +
    '    if F.Size > 0 then F.ReadBuffer(Result[1], F.Size);'#10 +
    '  finally'#10 +
    '    F.Free;'#10 +
    '  end;'#10 +
    'end;'#10 +
    'function JsonQuote(const S: string): string;'#10;
  Result := Result +
    'var'#10 +
    '  I: Integer;'#10 +
    'begin'#10 +
    '  Result := ''"'';'#10 +
    '  for I := 1 to Length(S) do'#10 +
    '    case S[I] of'#10 +
    '      ''"'': Result := Result + ''\"'';'#10 +
    '      ''\'': Result := Result + ''\\'';'#10 +
    '      #10: Result := Result + ''\n'';'#10 +
    '      #13: Result := Result + ''\r'';'#10 +
    '      #9: Result := Result + ''\t'';'#10 +
    '      #0..#8, #11, #12, #14..#31: Result := Result + ''\u'' + IntToHex(Ord(S[I]), 4);'#10 +
    '    else'#10 +
    '      Result := Result + S[I];'#10 +
    '    end;'#10 +
    '  Result := Result + ''"'';'#10 +
    'end;'#10 +
    'procedure PutUtf8(M: TMemoryStream; C: Cardinal);'#10 +
    'var'#10 +
    '  B: array[0..3] of Byte;'#10 +
    '  N: Integer;'#10 +
    'begin'#10 +
    '  if C < $80 then begin B[0] := C; N := 1; end'#10 +
    '  else if C < $800 then'#10 +
    '  begin B[0] := $C0 or (C shr 6); B[1] := $80 or (C and $3F); N := 2; end'#10 +
    '  else if C < $10000 then'#10 +
    '  begin'#10 +
    '    B[0] := $E0 or (C shr 12); B[1] := $80 or ((C shr 6) and $3F);'#10 +
    '    B[2] := $80 or (C and $3F); N := 3;'#10 +
    '  end'#10;
  Result := Result +
    '  else'#10 +
    '  begin'#10 +
    '    B[0] := $F0 or (C shr 18); B[1] := $80 or ((C shr 12) and $3F);'#10 +
    '    B[2] := $80 or ((C shr 6) and $3F); B[3] := $80 or (C and $3F); N := 4;'#10 +
    '  end;'#10 +
    '  M.WriteBuffer(B, N);'#10 +
    'end;'#10 +
    '{ The value of a top-level member of a JSON object: a string decoded, a'#10 +
    '  number as its digits. False when the member is not there. }'#10 +
    'function JsonMember(const J, Key: string; out Value: string): Boolean;'#10 +
    'var'#10 +
    '  P, L, Start: Integer;'#10 +
    '  K, V: string;'#10 +
    '  function Hex4(At: Integer): Cardinal;'#10 +
    '  begin'#10 +
    '    Result := StrToIntDef(''$'' + Copy(J, At, 4), $FFFD);'#10 +
    '  end;'#10 +
    '  procedure Blanks;'#10 +
    '  begin'#10 +
    '    while (P <= L) and (J[P] in ['' '', #9, #10, #13]) do Inc(P);'#10 +
    '  end;'#10 +
    '  function Str: string;'#10 +
    '  var'#10 +
    '    M: TMemoryStream;'#10 +
    '    C, D: Cardinal;'#10 +
    '    From: Integer;'#10 +
    '  begin'#10 +
    '    M := TMemoryStream.Create;'#10 +
    '    try'#10 +
    '      Inc(P);'#10;
  Result := Result +
    '      while (P <= L) and (J[P] <> ''"'') do'#10 +
    '      begin'#10 +
    '        if J[P] <> ''\'' then'#10 +
    '        begin'#10 +
    '          From := P;'#10 +
    '          while (P <= L) and (J[P] <> ''"'') and (J[P] <> ''\'') do Inc(P);'#10 +
    '          M.WriteBuffer(J[From], P - From);'#10 +
    '          Continue;'#10 +
    '        end;'#10 +
    '        Inc(P);'#10 +
    '        if P > L then Break;'#10 +
    '        case J[P] of'#10 +
    '          ''n'': PutUtf8(M, 10);'#10 +
    '          ''r'': PutUtf8(M, 13);'#10 +
    '          ''t'': PutUtf8(M, 9);'#10 +
    '          ''b'': PutUtf8(M, 8);'#10 +
    '          ''f'': PutUtf8(M, 12);'#10 +
    '          ''u'':'#10 +
    '            begin'#10 +
    '              C := Hex4(P + 1);'#10 +
    '              Inc(P, 4);'#10 +
    '              if (C >= $D800) and (C <= $DBFF) and (Copy(J, P + 1, 2) = ''\u'') then'#10 +
    '              begin'#10 +
    '                D := Hex4(P + 3);'#10 +
    '                if (D >= $DC00) and (D <= $DFFF) then'#10 +
    '                begin'#10 +
    '                  C := $10000 + ((C - $D800) shl 10) + (D - $DC00);'#10 +
    '                  Inc(P, 6);'#10 +
    '                end;'#10 +
    '              end;'#10;
  Result := Result +
    '              PutUtf8(M, C);'#10 +
    '            end;'#10 +
    '        else'#10 +
    '          PutUtf8(M, Ord(J[P]));'#10 +
    '        end;'#10 +
    '        Inc(P);'#10 +
    '      end;'#10 +
    '      Inc(P);'#10 +
    '      SetLength(Result, M.Size);'#10 +
    '      if M.Size > 0 then Move(M.Memory^, Result[1], M.Size);'#10 +
    '    finally'#10 +
    '      M.Free;'#10 +
    '    end;'#10 +
    '  end;'#10 +
    'begin'#10 +
    '  Result := False;'#10 +
    '  Value := '''';'#10 +
    '  L := Length(J);'#10 +
    '  P := 1;'#10 +
    '  Blanks;'#10 +
    '  if (P > L) or (J[P] <> ''{'') then Exit;'#10 +
    '  Inc(P);'#10 +
    '  while P <= L do'#10 +
    '  begin'#10 +
    '    Blanks;'#10 +
    '    if (P > L) or (J[P] <> ''"'') then Exit;'#10 +
    '    K := Str;'#10 +
    '    Blanks;'#10 +
    '    if (P > L) or (J[P] <> '':'') then Exit;'#10 +
    '    Inc(P);'#10;
  Result := Result +
    '    Blanks;'#10 +
    '    if P > L then Exit;'#10 +
    '    if J[P] = ''"'' then V := Str'#10 +
    '    else'#10 +
    '    begin'#10 +
    '      { a number or a word; nothing nested is sent to this client }'#10 +
    '      Start := P;'#10 +
    '      while (P <= L) and not (J[P] in ['','', ''}'', '' '', #9, #10, #13]) do Inc(P);'#10 +
    '      V := Copy(J, Start, P - Start);'#10 +
    '    end;'#10 +
    '    if K = Key then'#10 +
    '    begin'#10 +
    '      Value := V;'#10 +
    '      Exit(True);'#10 +
    '    end;'#10 +
    '    Blanks;'#10 +
    '    if (P > L) or (J[P] <> '','') then Exit;'#10 +
    '    Inc(P);'#10 +
    '  end;'#10 +
    'end;'#10 +
    'function tool(const Name: string; const ArgsJSON: string): string;'#10 +
    'var'#10 +
    '  InfoPath, Host, Token, Line, Err: string;'#10 +
    '  Port, N: Integer;'#10 +
    '  S: TInetSocket;'#10 +
    '  M: TMemoryStream;'#10 +
    '  Buf: array[0..65535] of Byte;'#10 +
    '  Done: Boolean;'#10 +
    'begin'#10 +
    '  InfoPath := GetEnvironmentVariable(''PASCLAW_TOOL_RPC_INFO'');'#10;
  Result := Result +
    '  if InfoPath = '''' then'#10 +
    '    raise EPasClawTool.Create(''tool '' + Name + '': PASCLAW_TOOL_RPC_INFO is not set: '' +'#10 +
    '      ''tool works only inside an execute_code script'');'#10 +
    '  Host := '''';'#10 +
    '  Token := '''';'#10 +
    '  Port := 0;'#10 +
    '  try'#10 +
    '    Line := ReadAll(InfoPath);'#10 +
    '    if JsonMember(Line, ''port'', Err) then Port := StrToIntDef(Err, 0);'#10 +
    '    JsonMember(Line, ''token'', Token);'#10 +
    '    JsonMember(Line, ''host'', Host);'#10 +
    '  except'#10 +
    '    on X: Exception do Port := 0;'#10 +
    '  end;'#10 +
    '  if (Port <= 0) or (Token = '''') then'#10 +
    '    raise EPasClawTool.Create(''tool '' + Name + '': the tool RPC file '' + InfoPath +'#10 +
    '      '' could not be read here: the execute_code call that started this script has '' +'#10 +
    '      ''ended, or its run/ directory is not mounted in this container'');'#10 +
    '  if Host = '''' then Host := ''127.0.0.1'';'#10 +
    '  if Name = ''--catalog'' then'#10 +
    '  begin'#10 +
    '    if ArgsJSON = ''{}'' then Line := '''' else Line := ArgsJSON;'#10 +
    '    Line := ''{"token":'' + JsonQuote(Token) + '',"catalog":'' + JsonQuote(Line) + ''}''#10;'#10 +
    '  end'#10 +
    '  else'#10 +
    '    Line := ''{"token":'' + JsonQuote(Token) + '',"name":'' + JsonQuote(Name) +'#10 +
    '      '',"args_text":'' + JsonQuote(ArgsJSON) + ''}''#10;'#10 +
    '  try'#10 +
    '    S := TInetSocket.Create(Host, Port, 5000);'#10 +
    '  except'#10;
  Result := Result +
    '    on X: Exception do'#10 +
    '      raise EPasClawTool.Create(''tool '' + Name + '': cannot reach PasClaw''''s tool RPC at '' +'#10 +
    '        Host + '':'' + IntToStr(Port) + '' from where this script runs ('' + X.Message +'#10 +
    '        ''). With the Docker shell backend the container must reach the host: use '' +'#10 +
    '        ''network bridge or host (not none), and let the host firewall accept '' +'#10 +
    '        ''connections from Docker''''s network.'');'#10 +
    '  end;'#10 +
    '  M := TMemoryStream.Create;'#10 +
    '  try'#10 +
    '    S.IOTimeout := 60000;'#10 +
    '    S.WriteBuffer(Line[1], Length(Line));'#10 +
    '    Done := False;'#10 +
    '    repeat'#10 +
    '      N := S.Read(Buf, SizeOf(Buf));'#10 +
    '      if N > 0 then'#10 +
    '      begin'#10 +
    '        M.WriteBuffer(Buf, N);'#10 +
    '        Done := IndexByte(Buf, N, 10) >= 0;'#10 +
    '      end;'#10 +
    '    until (N <= 0) or Done;'#10 +
    '    SetLength(Line, M.Size);'#10 +
    '    if M.Size > 0 then Move(M.Memory^, Line[1], M.Size);'#10 +
    '  finally'#10 +
    '    M.Free;'#10 +
    '    S.Free;'#10 +
    '  end;'#10 +
    '  Err := '''';'#10 +
    '  if not JsonMember(Line, ''err'', Err) and not JsonMember(Line, ''result'', Result) then'#10 +
    '    raise EPasClawTool.Create(''tool '' + Name + '': no answer from PasClaw''''s tool RPC within 60 s'');'#10 +
    '  JsonMember(Line, ''result'', Result);'#10;
  Result := Result +
    '  if Err <> '''' then raise EPasClawTool.Create(''tool '' + Name + '': '' + Err);'#10 +
    '  while (Result <> '''') and (Result[Length(Result)] in [#10, #13]) do'#10 +
    '    SetLength(Result, Length(Result) - 1);'#10 +
    'end;'#10 +
    'end.'#10;
end;

initialization
  { Only a Linux host is ever asked (DecideToolCallRoute): elsewhere the
    answer is known, and a GUI program has no console to write to. }
  {$IFDEF LINUX}
  if GetEnvironmentVariable(ToolClientProbeEnv) = '1' then
  begin
    WriteLn(ToolClientProbeAnswer);
    Halt(0);
  end;
  {$ENDIF}

end.
