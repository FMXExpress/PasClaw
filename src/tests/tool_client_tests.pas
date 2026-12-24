program tool_client_tests;
(*
  execute_code's `tool` where the pasclaw executable cannot run.

  Reported from Windows with the Docker shell backend: a script in the
  Linux container called a code-mode MCP tool and got
      C:/.../PasClaw.exe: No such file or directory
  -- the `tool` wrapper named the host's executable. Now a script that
  runs where this executable cannot gets its own client for the tool RPC
  (PasClaw.Tools.ToolClient). There is no Docker daemon here, so:

    - DecideToolCallRoute, on made-up hosts and backends
    - what is generated for every language on both routes
    - the tool RPC's two additions (raw reply, arguments as bytes or text)
      over a real TToolRPCServer on loopback
    - every client run for real through execute_code against that server,
      on the local backend with the route forced: bash by each transport
      (bash alone, then python3, then curl), python, node, php, pascal and
      pwsh where installed -- a call, non-ASCII, a result of several MB,
      a tool error, a wrong token, nobody listening, a gated tool
    - a fake container backend: which route it gets, what reaches the
      container (no host path, no PASCLAW_BIN), what its image is found to
      hold, what the model is told, and a language that is not there

  The Makefile runs it with PASCLAW_BIN naming a Windows path that does
  not exist and no pasclaw on PATH, as in the report.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, md5,
  IdTCPClient, IdGlobal,
  PasClaw.Config,
  PasClaw.Utils,
  PasClaw.Platform,
  PasClaw.JSON,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.RPC,
  PasClaw.Tools.Sandbox,
  PasClaw.Tools.CodeLang,
  PasClaw.Tools.ToolClient,
  PasClaw.Tools.ExecuteCode,
  PasClaw.Shell.Backend;

var
  GChecks: Integer = 0;

procedure Fail_(const Msg: string); begin WriteLn('FAIL: ' + Msg); Halt(1); end;
procedure AssertTrue(Cond: Boolean; const Msg: string);
begin Inc(GChecks); if not Cond then Fail_(Msg); end;
procedure AssertEqStr(const Got, Want, Msg: string);
begin
  Inc(GChecks);
  if Got <> Want then Fail_(Msg + ' (got "' + Copy(Got, 1, 300) + '", want "' + Want + '")');
end;
procedure AssertContains(const Hay, Needle, Msg: string);
begin
  Inc(GChecks);
  if Pos(Needle, Hay) = 0 then
    Fail_(Msg + ' -- expected "' + Needle + '" in: ' + Copy(Hay, 1, 700));
end;
procedure AssertLacks(const Hay, Needle, Msg: string);
begin
  Inc(GChecks);
  if Pos(Needle, Hay) > 0 then
    Fail_(Msg + ' -- did not expect "' + Needle + '" in: ' + Copy(Hay, 1, 700));
end;

const
  BigLines = 100000;      { about 4.3 MB }

(* Bytes, not literals: a literal outside ASCII is tagged with the source's
   code page, and joining it to an untagged string converts it through this
   process's (no locale here). *)
function RawText(const B: array of Byte): string;
var
  i: Integer;
begin
  SetLength(Result, Length(B));
  for i := 0 to High(B) do Result[i + 1] := Char(B[i]);
end;

function Plain(const S: string): string;
begin
  SetLength(Result, Length(S));
  if Length(S) > 0 then Move(S[1], Result[1], Length(S));
end;

{ "h\u00e9llo \u2713 \u65e5\u672c \U0001f600" as UTF-8 }
function Uni: string;
begin
  Result := RawText([$68, $C3, $A9, $6C, $6C, $6F, $20, $E2, $9C, $93, $20, $E6, $97, $A5, $E6, $9C, $AC, $20,
     $F0, $9F, $98, $80]);
end;

function BigLine: string;
begin
  Result := RawText([$68, $C3, $A9, $6C, $6C, $6F, $20, $E2, $9C, $93, $20, $E6, $97, $A5, $E6, $9C, $AC, $20,
     $30, $31, $32, $33, $34, $35, $36, $37, $38, $39, $20, $61, $62, $63, $64, $65, $66, $67,
     $68, $69, $6A, $0A]);
end;

var
  GBig: string = '';
  GDangerRan: Integer = 0;

function BigText: string;
var
  i: Integer;
  L: string;
begin
  if GBig = '' then
  begin
    L := BigLine;
    SetLength(GBig, Length(L) * BigLines);
    for i := 0 to BigLines - 1 do Move(L[1], GBig[i * Length(L) + 1], Length(L));
  end;
  Result := GBig;
end;

function T_Echo(const ArgsJSON: string; out ErrMsg: string): string;
var
  O: TJsonObject;
begin
  ErrMsg := '';
  O := TJsonObject.Parse(ArgsJSON);
  try
    Result := 'echo:' + O.GetStr('text', '<none>');
  finally
    O.Free;
  end;
end;

function T_Big(const ArgsJSON: string; out ErrMsg: string): string;
begin
  ErrMsg := '';
  Result := BigText;
end;

function T_Fail(const ArgsJSON: string; out ErrMsg: string): string;
begin
  Result := '';
  ErrMsg := 'boom: it failed, ' + Uni;
end;

function T_Danger(const ArgsJSON: string; out ErrMsg: string): string;
begin
  ErrMsg := '';
  Inc(GDangerRan);
  Result := 'danger ran';
end;

function MakeReg: TToolRegistry;
  procedure Add(const N: string; H: TToolHandler; Cat: TToolCategory);
  var
    T: TTool;
  begin
    FillChar(T, SizeOf(T), 0);
    T.Name := N; T.Description := N; T.Schema := '{"type":"object"}';
    T.Handler := H; T.IsCore := True; T.Category := Cat;
    Result.Register(T);
  end;
begin
  Result := TToolRegistry.Create;
  Add('echo', @T_Echo, tcReadOnly);
  Add('big', @T_Big, tcReadOnly);
  Add('fail', @T_Fail, tcReadOnly);
  Add('danger', @T_Danger, tcMutating);
  RegisterExecuteCodeTool(Result);
end;

{ ---- the decision ---- }

procedure TestDecision;
begin
  AssertTrue(DecideToolCallRoute('windows', True, False) = tcrHostBinary,
    'local backend on Windows: the executable');
  AssertTrue(DecideToolCallRoute('linux', True, False) = tcrHostBinary,
    'local backend on Linux: the executable');
  AssertTrue(DecideToolCallRoute('darwin', True, True) = tcrHostBinary,
    'local backend on macOS: the executable');
  AssertTrue(DecideToolCallRoute('windows', False, False) = tcrRpcClient,
    'Windows host, container: the client');
  AssertTrue(DecideToolCallRoute('windows', False, True) = tcrRpcClient,
    'Windows host, container: the client whatever a probe said');
  AssertTrue(DecideToolCallRoute('darwin', False, True) = tcrRpcClient,
    'macOS host, container: the client');
  AssertTrue(DecideToolCallRoute('other', False, True) = tcrRpcClient,
    'another host, container: the client');
  AssertTrue(DecideToolCallRoute('linux', False, True) = tcrHostBinary,
    'Linux host, container where the executable starts: the executable, as before');
  AssertTrue(DecideToolCallRoute('linux', False, False) = tcrRpcClient,
    'Linux host, container where it does not start (musl, another arch): the client');
  WriteLn('  ok: the route for every host and backend');
end;

{ ---- what is generated ---- }

procedure TestGenerated;
const
  Langs: array[0..3] of string = ('bash', 'powershell', 'node', 'php');
var
  i, j: Integer;
  B, C: string;
  Argv: TStringArray;
  Sl: TStringList;
begin
  for i := Low(Langs) to High(Langs) do
  begin
    B := ScriptPrologue(Langs[i]);
    C := ScriptPrologue(Langs[i], tcrRpcClient);
    AssertEqStr(ScriptPrologue(Langs[i], tcrHostBinary), B, Langs[i] + ': the default route is the executable');
    AssertContains(B, '__tool', Langs[i] + ', executable: runs __tool');
    AssertContains(B, 'PASCLAW_BIN', Langs[i] + ', executable: through $PASCLAW_BIN');
    AssertLacks(C, 'PASCLAW_BIN', Langs[i] + ', client: no executable');
    AssertLacks(C, '__tool', Langs[i] + ', client: no __tool');
    AssertTrue(Pos(#10, C) = 0, Langs[i] + ', client: one line, so the script''s lines do not move');
    if Langs[i] <> 'bash' then
      AssertContains(C, 'PASCLAW_TOOL_RPC_INFO', Langs[i] + ', client: reads the RPC file');
  end;
  C := ScriptPrologue('bash', tcrRpcClient);
  AssertContains(C, BashToolClientFile, 'bash, client: runs the client file');
  AssertContains(C, 'tool() { bash ', 'bash, client: a function, as before');
  { the client file: no braces the denylist would mind are in the SCRIPT }
  AssertLacks(C, '$(', 'bash, client line: no command substitution in the script itself');

  { python: the runner carries it }
  B := PythonRunnerSource;
  C := PythonRunnerSource(tcrRpcClient);
  AssertContains(B, '__tool', 'python runner, executable: runs __tool');
  AssertLacks(C, '__tool', 'python runner, client: no __tool');
  AssertLacks(C, 'PASCLAW_BIN', 'python runner, client: no executable');
  AssertContains(C, 'def tool(name, args=None):', 'python runner, client: defines tool');
  AssertContains(C, 'socket', 'python runner, client: its own socket');
  AssertContains(C, '_pasclaw_run()', 'python runner, client: still runs the script');
  AssertEqStr(PythonRunnerPath('/a/b/exec-1.py'), '/a/b/pasclaw_run.py', 'the runner beside the script');
  AssertEqStr(PythonRunnerPath('C:\h\tmp\exec-1.py', tcrRpcClient), 'C:\h\tmp\pasclaw_run_rpc.py',
    'the client''s runner is another file');
  AssertEqStr(PrepareScriptBody('python', 'print(1)'#10, tcrRpcClient), 'print(1)'#10,
    'python: nothing is added to the script');

  { pascal: the unit }
  C := PascalToolClientUnitSource;
  AssertContains(C, 'unit pasclaw_tool;', 'pascal client: the same unit name');
  AssertContains(C, 'ssockets', 'pascal client: its own socket');
  AssertLacks(C, 'TProcess', 'pascal client: starts no program');
  AssertLacks(C, 'PASCLAW_BIN', 'pascal client: no executable');
  AssertTrue(BuildExecuteCodeArgv('pascal', '/x/s.pas', Argv), 'pascal argv');
  AssertContains(Argv[2], 'pascal', 'pascal, executable: its unit directory');
  AssertLacks(Argv[2], 'pascal-rpc', 'pascal, executable: not the client''s');
  AssertTrue(BuildExecuteCodeArgv('pascal', '/x/s.pas', Argv, tcrRpcClient), 'pascal argv, client');
  AssertContains(Argv[2], 'pascal-rpc', 'pascal, client: the client''s unit directory');

  { where the helper goes is the same on both routes }
  AssertEqStr(PrepareScriptBody('bash', 'echo 1'#10'echo 2'#10, tcrRpcClient),
    ScriptPrologue('bash', tcrRpcClient) + '; echo 1'#10'echo 2'#10, 'bash: on the first line');
  AssertEqStr(PrepareScriptBody('node', 'console.log(1)'#10, tcrRpcClient),
    'console.log(1)'#10 + NodeToolClientLine + #10, 'node: after the last line');
  AssertContains(PrepareScriptBody('php', 'echo 1;'#10, tcrRpcClient), PhpToolClientLine,
    'php: the client');

  { every source: ASCII, and no literal over FPC's limit was needed to hold it }
  Sl := TStringList.Create;
  try
    Sl.Add(BashToolClientSource); Sl.Add(PythonToolClientSource); Sl.Add(NodeToolClientLine);
    Sl.Add(PhpToolClientLine); Sl.Add(PowerShellToolClientLine); Sl.Add(PascalToolClientUnitSource);
    for i := 0 to Sl.Count - 1 do
    begin
      B := Sl[i];
      AssertTrue(Length(B) > 400, 'a client source is there');
      for j := 1 to Length(B) do
        if (Ord(B[j]) > 126) or ((Ord(B[j]) < 32) and (B[j] <> #10)) then
          Fail_('client source ' + IntToStr(i) + ' has a character outside ASCII at ' + IntToStr(j));
    end;
  finally
    Sl.Free;
  end;
  { the token never goes on a command line: read from the file by each }
  AssertContains(BashToolClientSource, 'PASCLAW_TOOL_RPC_INFO', 'bash client: reads the RPC file');
  AssertContains(BashToolClientSource, '/dev/tcp/', 'bash client: bash''s own sockets first');
  AssertContains(BashToolClientSource, 'devtcp python3 curl', 'bash client: the order');
  WriteLn('  ok: the helper for every language on both routes');
end;

{ ---- the RPC's additions ---- }

function Exchange(Port: Integer; const Send: string): string;
var
  C: TIdTCPClient;
begin
  C := TIdTCPClient.Create(nil);
  try
    C.Host := '127.0.0.1';
    C.Port := Port;
    C.ConnectTimeout := 5000;
    C.Connect;
    SetToolRPCTextEncoding(C.IOHandler);
    C.IOHandler.Write(Send);
    Result := Plain(C.IOHandler.AllData);
  finally
    C.Free;
  end;
end;

function OneLine(Port: Integer; const Send: string): string;
var
  C: TIdTCPClient;
begin
  C := TIdTCPClient.Create(nil);
  try
    C.Host := '127.0.0.1';
    C.Port := Port;
    C.ConnectTimeout := 5000;
    C.Connect;
    SetToolRPCTextEncoding(C.IOHandler);
    C.IOHandler.Write(Send);
    Result := Plain(C.IOHandler.ReadLn(LF, 30000));
  finally
    C.Free;
  end;
end;

function Fld(const Line, Key: string): string;
var
  O: TJsonObject;
begin
  O := TJsonObject.Parse(Line);
  if O = nil then Fail_('not a JSON reply: ' + Copy(Line, 1, 200));
  try
    if not O.Has(Key) then Exit('<absent>');
    Result := Plain(O.GetStr(Key, ''));
  finally
    O.Free;
  end;
end;

procedure TestServerProtocol;
var
  Reg: TToolRegistry;
  Srv: TToolRPCServer;
  Tok, R, Body: string;
  P: Integer;
begin
  Reg := MakeReg;
  Srv := TToolRPCServer.Create(Reg, JoinPath(JoinPath(GetHome, 'run'), 'tool-client-proto.json'));
  try
    Srv.Start;
    Tok := Srv.Token;
    P := Srv.Port;
    { as `pasclaw __tool` asks: unchanged }
    R := OneLine(P, '{"token":"' + Tok + '","name":"echo","args":{"text":"a"}}'#10);
    AssertEqStr(Fld(R, 'result'), 'echo:a', 'JSON reply, args object: as before');
    AssertEqStr(Fld(R, 'err'), '', 'JSON reply: an empty err, as before');
    R := OneLine(P, '{"token":"nope","name":"echo","args":{}}'#10);
    AssertEqStr(Fld(R, 'err'), 'invalid token', 'a wrong token: refused, as before');
    AssertEqStr(Fld(R, 'result'), '<absent>', 'a wrong token: no result');
    { args_text }
    R := OneLine(P, '{"token":"' + Tok + '","name":"echo","args_text":"{\"text\":\"' + Uni + '\"}"}'#10);
    AssertEqStr(Fld(R, 'result'), 'echo:' + Uni, 'args_text: parsed by the server, UTF-8 intact');
    R := OneLine(P, '{"token":"' + Tok + '","name":"echo","args_text":""}'#10);
    AssertEqStr(Fld(R, 'result'), 'echo:<none>', 'args_text empty: an empty object');
    R := OneLine(P, '{"token":"' + Tok + '","name":"echo","args_text":"nope nope"}'#10);
    AssertContains(Fld(R, 'err'), 'args is not valid JSON', 'args_text that is not JSON: said so');
    AssertContains(Fld(R, 'err'), 'nope nope', 'and it is shown');
    R := OneLine(P, '{"token":"' + Tok + '","name":"echo","args_text":"{\\\"text\\\":\\\"q\\\"}"}'#10);
    AssertEqStr(Fld(R, 'result'), 'echo:q', 'args_text with command-line escaped quotes: read without them');
    { raw reply + args_len }
    Body := '{"text":"' + Uni + '"}';
    R := Exchange(P, '{"token":"' + Tok + '","reply":"raw","name":"echo","args_len":' +
      IntToStr(Length(Body)) + '}'#10 + Body);
    AssertEqStr(R, 'ok'#10'echo:' + Uni + #10, 'raw reply: ok, the result, a newline, the end');
    R := Exchange(P, '{"token":"' + Tok + '","reply":"raw","name":"echo","args_len":0}'#10);
    AssertEqStr(R, 'ok'#10'echo:<none>'#10, 'raw, no arguments: an empty object');
    Body := #$EF#$BB#$BF'{"text":"bom"}';
    R := Exchange(P, '{"token":"' + Tok + '","reply":"raw","name":"echo","args_len":' +
      IntToStr(Length(Body)) + '}'#10 + Body);
    AssertEqStr(R, 'ok'#10'echo:bom'#10, 'raw: a byte order mark in the arguments is dropped');
    R := Exchange(P, '{"token":"' + Tok + '","reply":"raw","name":"fail","args_len":0}'#10);
    AssertEqStr(R, 'err'#10'boom: it failed, ' + Uni + #10, 'raw: err, the message');
    Body := '{"text":"x"}';
    R := Exchange(P, '{"token":"wrong","reply":"raw","name":"echo","args_len":' +
      IntToStr(Length(Body)) + '}'#10 + Body);
    AssertEqStr(R, 'err'#10'invalid token'#10, 'raw, wrong token: refused after the arguments were read past');
    R := Exchange(P, '{"token":"' + Tok + '","reply":"raw","name":"echo","args_len":99999999999}'#10);
    AssertEqStr(R, 'err'#10'arguments too large'#10, 'raw: an absurd length is refused, not waited for');
    Body := 'not json';
    R := Exchange(P, '{"token":"' + Tok + '","reply":"raw","name":"echo","args_len":' +
      IntToStr(Length(Body)) + '}'#10 + Body);
    AssertContains(R, 'err'#10'args is not valid JSON', 'raw: arguments that are not JSON');
    R := Exchange(P, '{"token":"' + Tok + '","reply":"raw","catalog":""}'#10);
    AssertContains(R, 'ok'#10, 'raw: the catalog');
    R := Exchange(P, '{"token":"' + Tok + '","reply":"raw","name":"big","args_len":0}'#10);
    AssertTrue(R = 'ok'#10 + BigText, 'raw: ' + IntToStr(Length(BigText)) + ' bytes come back as they are');
    { a refusal (a script sent to the background) }
    Srv.Refuse('not now');
    R := Exchange(P, '{"token":"' + Tok + '","reply":"raw","name":"echo","args_len":0}'#10);
    AssertEqStr(R, 'err'#10'not now'#10, 'raw: a refusing server says why');
    Srv.Stop;
  finally
    Srv.Free;
    Reg.Free;
  end;
  WriteLn('  ok: the tool RPC: raw reply, arguments as bytes and as text, token first');
end;

{ ---- the clients, for real ---- }

var
  GReg: TToolRegistry = nil;

{ A JSON string of S's bytes, as a request's body carries them. }
function JsonQ(const S: string): string;
var
  i: Integer;
begin
  Result := '"';
  for i := 1 to Length(S) do
    case S[i] of
      '"': Result := Result + '\"';
      '\': Result := Result + '\\';
      #10: Result := Result + '\n';
      #13: Result := Result + '\r';
      #9: Result := Result + '\t';
    else
      Result := Result + S[i];
    end;
  Result := Result + '"';
end;

function Run(const Lang, Code: string): string;
var
  Err: string;
begin
  Result := Plain(GReg.RunTool('execute_code',
    '{"code":' + JsonQ(Code) + ',"lang":' + JsonQ(Lang) + '}', Err));
  if Err <> '' then Result := 'TOOL-ERROR: ' + Plain(Err);
end;

function BigMd5: string;
begin
  Result := MD5Print(MD5String(BigText));
end;

(* What md5sum says of the echo tool's answer for Uni. A script's output
   comes back through this test's code page (no locale here), so text
   outside ASCII is compared by its digest, taken inside the script. *)
function UniMd5: string;
begin
  Result := MD5Print(MD5String('echo:' + Uni + #10));
end;

function HaveCmd(const Name: string): Boolean;
var
  O: string;
begin
  Result := RunOneShot('command -v ' + Name + ' >/dev/null 2>&1', O) = 0;
end;

(* A directory holding only what a slim image has: bash and coreutils. *)
function SlimPath: string;
const
  Names: array[0..9] of string = ('bash', 'cat', 'wc', 'md5sum', 'sed', 'env', 'sleep',
                                  'printf', 'tr', 'head');
var
  i: Integer;
  O: string;
begin
  Result := ExpandFileName(JoinPath(GetHome, 'slim-bin'));
  ForceDirectories(Result);
  for i := Low(Names) to High(Names) do
    RunOneShot('ln -sf "$(command -v ' + Names[i] + ')" "' + Result + '/' + Names[i] + '"', O);
end;

procedure TestBashClient(const Label_, Setup: string);
var
  R, Bad: string;
begin
  R := Run('bash', Setup + 'tool echo ''{"text":"ascii"}'''#10 +
    'tool echo ''{"text":"' + Uni + '"}'' | md5sum'#10);
  AssertContains(R, 'exit=0', Label_ + ': a call runs');
  AssertContains(R, 'echo:ascii', Label_ + ': the result');
  AssertContains(R, UniMd5, Label_ + ': non-ASCII there and back, byte for byte');
  AssertLacks(R, 'No such file', Label_ + ': no path error');
  R := Run('bash', Setup + 'printf ''%s'' ''{"text":"from stdin"}'' | tool echo --args-stdin'#10);
  AssertContains(R, 'echo:from stdin', Label_ + ': arguments on standard input');
  R := Run('bash', Setup + 'printf ''%s\n'' ''{"text":'' ''  "from a file"}'' > tc-args.json'#10 +
    'tool echo @tc-args.json'#10'tool echo --args-file tc-args.json'#10'rm -f tc-args.json'#10);
  AssertContains(R, 'echo:from a file'#10'echo:from a file', Label_ + ': arguments from a file, both forms');
  R := Run('bash', Setup + 'tool echo'#10);
  AssertContains(R, 'echo:<none>', Label_ + ': no arguments');
  R := Run('bash', Setup + 'tool big ''{}'' | md5sum'#10'tool big | wc -c'#10);
  AssertContains(R, BigMd5, Label_ + ': a ' + IntToStr(Length(BigText) div 1024) + ' KiB result, byte for byte');
  AssertContains(R, IntToStr(Length(BigText)), Label_ + ': its length');
  R := Run('bash', Setup + 'tool fail ''{}'''#10'echo "rc=$?"'#10);
  AssertContains(R, 'boom: it failed, ', Label_ + ': a tool error: its message');
  AssertContains(R, 'rc=1', Label_ + ': a tool error: exit 1');
  R := Run('bash', Setup + 'tool echo ''{nope''' + #10'echo "rc=$?"'#10);
  AssertContains(R, 'args is not valid JSON', Label_ + ': arguments that are not JSON');
  AssertContains(R, 'rc=1', Label_ + ': and exit 1');
  R := Run('bash', Setup + 'tool --catalog'#10'echo "rc=$?"'#10);
  AssertContains(R, 'rc=0', Label_ + ': the catalog');
  { a wrong token }
  Bad := JoinPath(GetHome, 'tc-badtoken.json');
  R := Run('bash', Setup + 'sed ''s/"token":"/"token":"00/'' "$PASCLAW_TOOL_RPC_INFO" > "' + Bad + '"'#10 +
    'PASCLAW_TOOL_RPC_INFO="' + Bad + '" tool echo ''{"text":"x"}'''#10'echo "rc=$?"'#10);
  AssertContains(R, 'invalid token', Label_ + ': a wrong token is refused');
  AssertLacks(R, 'echo:x', Label_ + ': and nothing ran');
  AssertContains(R, 'rc=1', Label_ + ': exit 1');
  { nobody listening }
  WriteFileText(Bad, '{"port":1,"token":"abc","pid":1}'#10);
  R := Run('bash', Setup + 'PASCLAW_TOOL_RPC_INFO="' + Bad + '" tool echo ''{"text":"x"}'''#10'echo "rc=$?"'#10);
  AssertContains(R, 'cannot reach PasClaw''s tool RPC at 127.0.0.1:1', Label_ + ': unreachable: one line saying so');
  AssertContains(R, 'network bridge or host', Label_ + ': and what to do');
  AssertContains(R, 'rc=2', Label_ + ': exit 2');
  AssertLacks(R, 'No such file', Label_ + ': not a path error');
  SysUtils.DeleteFile(Bad);
  WriteLn('  ok: bash client, ' + Label_);
end;

procedure TestClientsForReal;
var
  R, Slim, Bad, Q: string;
begin
  ExecuteCodeToolRoute := 'client';
  GReg := MakeReg;
  try
    AssertTrue(ExecuteCodeToolCallRoute = tcrRpcClient, 'the route is forced for these runs');
    Slim := SlimPath;
    { the report's situation: nothing to fall back on }
    R := Run('bash', 'echo "bin=$PASCLAW_BIN"'#10'command -v pasclaw || echo no-pasclaw'#10);
    AssertContains(R, 'no-pasclaw', 'no pasclaw on PATH in these runs');
    AssertLacks(R, 'build/pasclaw', 'PASCLAW_BIN is not this build''s executable');

    { bash and coreutils only: the default sandbox image }
    TestBashClient('bash and coreutils only (/dev/tcp)', 'export PATH="' + Slim + '"'#10);
    if HaveCmd('python3') then
      TestBashClient('python3 transport', 'export PASCLAW_TOOL_TRANSPORTS=python3'#10)
    else WriteLn('  skip: bash client by python3 (no python3)');
    if HaveCmd('curl') then
      TestBashClient('curl transport', 'export PASCLAW_TOOL_TRANSPORTS=curl'#10)
    else WriteLn('  skip: bash client by curl (no curl)');
    { the order: /dev/tcp is not there (forced), python3 hidden, curl hidden }
    R := Run('bash', 'export PATH="' + Slim + '"'#10'export PASCLAW_TOOL_TRANSPORTS="python3 curl"'#10 +
      'tool echo ''{"text":"x"}'''#10'echo "rc=$?"'#10);
    AssertContains(R, 'python3: not installed; curl: not installed', 'no transport: each is named');
    AssertContains(R, 'have bash, python3 or curl in the image', 'no transport: what to do');
    AssertContains(R, 'rc=2', 'no transport: exit 2');
    AssertLacks(R, 'echo:x', 'no transport: nothing ran');
    WriteLn('  ok: bash client with no transport says what is missing');

    Bad := JoinPath(GetHome, 'tc-dead.json');
    WriteFileText(Bad, '{"port":1,"token":"abc","pid":1}'#10);

    if CodeLangAvailable('python') then
    begin
      R := Run('python',
        'import hashlib, os'#10 +
        'print(hashlib.md5((tool("echo", {"text": "' + Uni + '"}) + "\n").encode("utf-8")).hexdigest())'#10 +
        'print(tool("echo", ''{"text": "as text"}''))'#10 +
        'print(tool("echo"))'#10 +
        'b = tool("big")'#10 +
        'print(hashlib.md5((b + "\n").encode("utf-8")).hexdigest())'#10 +
        'try:'#10'    tool("fail")'#10'except RuntimeError as e:'#10'    print("ERR", e)'#10 +
        'try:'#10'    tool("echo", "{nope")'#10'except RuntimeError as e:'#10'    print("ERR", e)'#10 +
        'print("cat", len(tool("--catalog")) >= 0)'#10 +
        'os.environ["PASCLAW_TOOL_RPC_INFO"] = r"' + Bad + '"'#10 +
        'try:'#10'    tool("echo")'#10'except RuntimeError as e:'#10'    print("ERR", e)'#10);
      AssertContains(R, 'exit=0', 'python client: runs');
      AssertContains(R, UniMd5, 'python client: a dict, non-ASCII intact');
      AssertContains(R, 'echo:as text', 'python client: a JSON string');
      AssertContains(R, 'echo:<none>', 'python client: no arguments');
      AssertContains(R, BigMd5, 'python client: the large result, byte for byte');
      AssertContains(R, 'ERR tool fail: boom: it failed, ', 'python client: a tool error raises with its message');
      AssertContains(R, 'ERR tool echo: args is not valid JSON', 'python client: bad arguments');
      AssertContains(R, 'ERR tool echo: cannot reach PasClaw''s tool RPC at 127.0.0.1:1', 'python client: unreachable');
      AssertLacks(R, 'No such file', 'python client: no path error');
      WriteLn('  ok: python client');
    end
    else WriteLn('  skip: python client (no python)');

    if CodeLangAvailable('node') then
    begin
      R := Run('node',
        'console.log(require("crypto").createHash("md5").update(tool("echo", {text: "' + Uni + '"}) + "\n").digest("hex"));'#10 +
        'console.log(tool("echo", ''{"text": "as text"}''));'#10 +
        'console.log(tool("echo"));'#10 +
        'console.log(require("crypto").createHash("md5").update(tool("big") + "\n").digest("hex"));'#10 +
        'try { tool("fail"); } catch (e) { console.log("ERR", e.message); }'#10 +
        'try { tool("echo", "{nope"); } catch (e) { console.log("ERR", e.message); }'#10 +
        'process.env.PASCLAW_TOOL_RPC_INFO = "' + Bad + '";'#10 +
        'try { tool("echo"); } catch (e) { console.log("ERR", e.message); }'#10);
      AssertContains(R, 'exit=0', 'node client: runs');
      AssertContains(R, UniMd5, 'node client: an object, non-ASCII intact');
      AssertContains(R, 'echo:as text', 'node client: a JSON string');
      AssertContains(R, 'echo:<none>', 'node client: no arguments');
      AssertContains(R, BigMd5, 'node client: the large result, byte for byte');
      AssertContains(R, 'ERR tool fail: boom: it failed, ', 'node client: a tool error throws with its message');
      AssertContains(R, 'ERR tool echo: args is not valid JSON', 'node client: bad arguments');
      AssertContains(R, 'ERR tool echo: cannot reach PasClaw''s tool RPC at 127.0.0.1:1', 'node client: unreachable');
      WriteLn('  ok: node client');
    end
    else WriteLn('  skip: node client (no node)');

    if CodeLangAvailable('php') then
    begin
      R := Run('php',
        'echo md5(tool("echo", ["text" => "' + Uni + '"]) . "\n"), "\n";'#10 +
        'echo tool("echo", ''{"text": "as text"}''), "\n";'#10 +
        'echo tool("echo"), "\n";'#10 +
        'echo md5(tool("big") . "\n"), "\n";'#10 +
        'try { tool("fail"); } catch (RuntimeException $e) { echo "ERR ", $e->getMessage(), "\n"; }'#10 +
        'try { tool("echo", "{nope"); } catch (RuntimeException $e) { echo "ERR ", $e->getMessage(), "\n"; }'#10 +
        'putenv("PASCLAW_TOOL_RPC_INFO=' + Bad + '");'#10 +
        'try { tool("echo"); } catch (RuntimeException $e) { echo "ERR ", $e->getMessage(), "\n"; }'#10);
      AssertContains(R, 'exit=0', 'php client: runs');
      AssertContains(R, UniMd5, 'php client: an array, non-ASCII intact');
      AssertContains(R, 'echo:as text', 'php client: a JSON string');
      AssertContains(R, 'echo:<none>', 'php client: no arguments');
      AssertContains(R, BigMd5, 'php client: the large result, byte for byte');
      AssertContains(R, 'ERR tool fail: boom: it failed, ', 'php client: a tool error throws with its message');
      AssertContains(R, 'ERR tool echo: args is not valid JSON', 'php client: bad arguments');
      AssertContains(R, 'ERR tool echo: cannot reach PasClaw''s tool RPC at 127.0.0.1:1', 'php client: unreachable');
      WriteLn('  ok: php client');
    end
    else WriteLn('  skip: php client (no php)');

    if CodeLangAvailable('pascal') then
    begin
      Q := '''';
      R := Run('pascal',
        'program t;'#10'uses SysUtils, md5;'#10'var s: string;'#10'begin'#10 +
        '  WriteLn(MD5Print(MD5String(tool(' + Q + 'echo' + Q + ', ' + Q + '{"text":"' + Uni + '"}' + Q + ') + #10)));'#10 +
        '  WriteLn(tool(' + Q + 'echo' + Q + '));'#10 +
        '  s := tool(' + Q + 'big' + Q + ') + #10;'#10 +
        '  WriteLn(MD5Print(MD5String(s)));'#10 +
        '  try tool(' + Q + 'fail' + Q + '); except on E: Exception do WriteLn(' + Q + 'ERR ' + Q + ', E.Message); end;'#10 +
        '  try tool(' + Q + 'echo' + Q + ', ' + Q + '{nope' + Q + '); except on E: Exception do WriteLn(' + Q + 'ERR ' + Q + ', E.Message); end;'#10 +
        'end.'#10);
      AssertContains(R, 'exit=0', 'pascal client: compiles and runs');
      AssertContains(R, UniMd5, 'pascal client: non-ASCII intact');
      AssertContains(R, 'echo:<none>', 'pascal client: no arguments');
      AssertContains(R, BigMd5, 'pascal client: the large result, byte for byte');
      AssertContains(R, 'ERR tool fail: boom: it failed, ', 'pascal client: a tool error raises with its message');
      AssertContains(R, 'ERR tool echo: args is not valid JSON', 'pascal client: bad arguments');
      WriteLn('  ok: pascal client');
    end
    else WriteLn('  skip: pascal client (no instantfpc)');

    if CodeLangAvailable('powershell') and HaveCmd('pwsh') then
    begin
      R := Run('powershell',
        '$u = [Text.UTF8Encoding]::new($false); $h = [Security.Cryptography.MD5]::Create()'#10 +
        '[BitConverter]::ToString($h.ComputeHash($u.GetBytes((tool echo ''{"text":"' + Uni + '"}'') + "`n"))).Replace("-", "").ToLower()'#10 +
        '''{"text":"piped"}'' | tool echo --args-stdin'#10 +
        'tool echo'#10 +
        '$b = tool big; "lines=$($b.Count)"'#10 +
        'tool fail; "rc=$LASTEXITCODE"'#10 +
        '$env:PASCLAW_TOOL_RPC_INFO = "' + Bad + '"; tool echo; "rc=$LASTEXITCODE"'#10'exit 0'#10);
      AssertContains(R, UniMd5, 'pwsh client: non-ASCII intact');
      AssertContains(R, 'echo:piped', 'pwsh client: piped arguments');
      AssertContains(R, 'echo:<none>', 'pwsh client: no arguments');
      AssertContains(R, 'lines=' + IntToStr(BigLines), 'pwsh client: the large result');
      AssertContains(R, 'boom: it failed, ', 'pwsh client: a tool error');
      AssertContains(R, 'rc=1', 'pwsh client: exit code 1');
      AssertContains(R, 'cannot reach PasClaw''s tool RPC at 127.0.0.1:1', 'pwsh client: unreachable');
      AssertContains(R, 'rc=2', 'pwsh client: exit code 2');
      WriteLn('  ok: pwsh client');
    end
    else WriteLn('  skip: pwsh client (no pwsh on PATH)');
    SysUtils.DeleteFile(Bad);
  finally
    ExecuteCodeToolRoute := '';
    FreeAndNil(GReg);
  end;
end;

{ ---- the same gates ---- }

type
  TGate = class(TInterfacedObject, IToolDispatcher)
    function DispatchTool(const Name, ArgsJSON: string; out ErrMsg: string): string;
  end;

function TGate.DispatchTool(const Name, ArgsJSON: string; out ErrMsg: string): string;
begin
  if Name = 'danger' then
  begin
    Result := '';
    ErrMsg := 'tool "danger" is not available in plan mode (stand-in gate)';
    Exit;
  end;
  Result := GReg.RunTool(Name, ArgsJSON, ErrMsg);
end;

function CaptureGate: IToolDispatcher;
begin
  Result := TGate.Create;
end;

procedure TestGates;
var
  Keep: TCaptureDispatcherFn;
  R: string;
begin
  ExecuteCodeToolRoute := 'client';
  GReg := MakeReg;
  Keep := GCaptureDispatcher;
  try
    { no dispatcher: the registry runs it (a harness) }
    GCaptureDispatcher := nil;
    GDangerRan := 0;
    R := Run('bash', 'tool danger ''{}'''#10);
    AssertContains(R, 'danger ran', 'no gate: the tool runs');
    AssertTrue(GDangerRan = 1, 'no gate: once');
    { with the loop's dispatcher: its gate answers, through every client }
    GCaptureDispatcher := @CaptureGate;
    GDangerRan := 0;
    R := Run('bash', 'tool danger ''{}'''#10'echo "rc=$?"'#10'tool echo ''{"text":"ok"}'''#10);
    AssertContains(R, 'not available in plan mode', 'bash client: the gate''s refusal reaches the script');
    AssertContains(R, 'rc=1', 'bash client: as a failed call');
    AssertContains(R, 'echo:ok', 'bash client: a tool the gate lets through still runs');
    if CodeLangAvailable('python') then
    begin
      R := Run('python', 'try:'#10'    tool("danger")'#10'except RuntimeError as e:'#10'    print("ERR", e)'#10);
      AssertContains(R, 'ERR tool danger: tool "danger" is not available in plan mode', 'python client: the gate''s refusal');
    end;
    if CodeLangAvailable('node') then
    begin
      R := Run('node', 'try { tool("danger"); } catch (e) { console.log("ERR", e.message); }'#10);
      AssertContains(R, 'not available in plan mode', 'node client: the gate''s refusal');
    end;
    if CodeLangAvailable('php') then
    begin
      R := Run('php', 'try { tool("danger"); } catch (RuntimeException $e) { echo "ERR ", $e->getMessage(), "\n"; }'#10);
      AssertContains(R, 'not available in plan mode', 'php client: the gate''s refusal');
    end;
    AssertTrue(GDangerRan = 0, 'the gated tool never ran, whichever client asked');
  finally
    GCaptureDispatcher := Keep;
    ExecuteCodeToolRoute := '';
    FreeAndNil(GReg);
  end;
  WriteLn('  ok: a client''s call meets the dispatcher''s gate, as __tool''s does');
end;

{ ---- a container backend that is not there ---- }

type
  TFakeContainer = class(TInterfacedObject, IShellBackend, IShellPathMapper,
                         IShellBackendImage)
  public
    Image: string;
    Has: string;            { what the probe finds: 'bash python3' }
    HasA, HasB: string;     { the same for sessions 'A' and 'B', when set }
    LastSession: string;
    BinCode: Integer;       { what `<exe> __tool` exits with there }
    ProbeFails: Boolean;
    Probes, BinProbes, Runs: Integer;
    LastCmd, LastEnv: string;
    function HasFor(const SessionId: string): string;
    function Name: string;
    function Describe: string;
    procedure StartSession(const SessionId: string);
    procedure CloseSession(const SessionId: string);
    function Exec(const SessionId, Cmd, WorkDir: string; ExtraEnv: TStringList;
      out Output: string): Integer;
    function HostToContainerPath(const HostPath: string): string;
    function ImageName: string;
  end;

function TFakeContainer.Name: string; begin Result := 'docker'; end;
function TFakeContainer.Describe: string; begin Result := 'docker (image=' + Image + ')'; end;
procedure TFakeContainer.StartSession(const SessionId: string); begin end;
procedure TFakeContainer.CloseSession(const SessionId: string); begin end;
function TFakeContainer.ImageName: string; begin Result := Image; end;

function TFakeContainer.HasFor(const SessionId: string): string;
begin
  Result := Has;
  if (SessionId = 'A') and (HasA <> '') then Result := HasA;
  if (SessionId = 'B') and (HasB <> '') then Result := HasB;
end;

function TFakeContainer.HostToContainerPath(const HostPath: string): string;
var
  Home: string;
begin
  { as on Windows: the home's tmp and run become fixed container paths }
  Home := ExpandFileName(GetHome);
  if Pos(Home, HostPath) = 1 then
    Result := '/pasclaw' + StringReplace(Copy(HostPath, Length(Home) + 1, MaxInt), '\', '/', [rfReplaceAll])
  else
    Result := 'C:/host' + StringReplace(HostPath, '\', '/', [rfReplaceAll]);
end;

function TFakeContainer.Exec(const SessionId, Cmd, WorkDir: string;
  ExtraEnv: TStringList; out Output: string): Integer;
var
  Sl: TStringList;
  i: Integer;
begin
  Output := '';
  if Pos('pc-probe-done', Cmd) > 0 then
  begin
    Inc(Probes);
    if ProbeFails then begin Output := 'docker: daemon not running'; Exit(-1); end;
    Sl := TStringList.Create;
    try
      Sl.Delimiter := ' ';
      Sl.DelimitedText := HasFor(SessionId);
      for i := 0 to Sl.Count - 1 do Output := Output + 'pc-has:' + Sl[i] + #10;
    finally
      Sl.Free;
    end;
    Output := Output + 'pc-probe-done'#10;
    Exit(0);
  end;
  if (ExtraEnv <> nil) and (ExtraEnv.IndexOf(ToolClientProbeEnv + '=1') >= 0) then
  begin
    Inc(BinProbes);
    AssertContains(Cmd, '/', 'the probe runs the executable by its path');
    if BinCode = 0 then Output := ToolClientProbeAnswer
    else Output := 'sh: 1: exec format error';
    Exit(BinCode);
  end;
  { python3 where this session's container has none: as sh says it }
  if (Copy(Cmd, 1, 8) = 'python3 ') and (Pos(' python3 ', ' ' + HasFor(SessionId) + ' ') = 0) then
  begin
    Output := 'sh: 1: python3: not found';
    Exit(127);
  end;
  Inc(Runs);
  LastCmd := Cmd;
  LastSession := SessionId;
  LastEnv := '';
  if ExtraEnv <> nil then LastEnv := ExtraEnv.Text;
  Output := 'ran in the container';
  Result := 0;
end;

procedure TestContainerBackend;
var
  F: TFakeContainer;
  B: IShellBackend;
  Reg: TToolRegistry;
  R, Err, D, Home: string;
  T: TTool;

  function Call(const Lang, Code: string): string;
  var
    A: TJsonObject;
  begin
    A := TJsonObject.Create;
    try
      A.PutStr('code', Code);
      if Lang <> '' then A.PutStr('lang', Lang);
      Result := Reg.RunTool('execute_code', A.ToJSON, Err);
    finally
      A.Free;
    end;
  end;

  function Desc: string;
  begin
    AssertTrue(Reg.FindStatic('execute_code', T), 'execute_code is registered');
    Result := T.Description;
  end;

begin
  Home := ExpandFileName(GetHome);
  SetExecuteCodeDefaultLang('auto');
  F := TFakeContainer.Create;
  B := F;
  F.Image := 'debian:bookworm-slim';
  F.Has := 'bash perl';
  F.BinCode := 126;
  Reg := MakeReg;
  SetActiveShellBackend(B);
  try
    { before anything ran there: python3 is assumed, as it was }
    AssertTrue(not BackendInterpretersKnown, 'nothing is known before a command ran there');
    AssertEqStr(AutoCodeLang, 'python', 'unknown image: Automatic assumes python3, as before');
    AssertContains(ScriptInterpretersNote, 'check an interpreter there', 'unknown image: the model is told to check');

    { the report's second half: a Python script, an image with only bash }
    R := Call('', 'import os'#10'import sys'#10'print(os.getcwd())'#10);
    AssertTrue(F.Probes = 1, 'the first script looks at the image once');
    AssertTrue(F.Runs = 0, 'slim image, Python with no lang: nothing is started');
    AssertContains(Err, 'runs bash here by default, and this script is Python', 'slim image: said in one line');
    AssertLacks(Err, 'call execute_code again with "lang":"python"', 'slim image: python is not offered');
    AssertEqStr(AutoCodeLang, 'bash', 'slim image: Automatic is bash');
    AssertEqStr(AvailableCodeLangs, 'bash', 'slim image: bash is the one language');
    AssertTrue(not CodeLangAvailable('python'), 'slim image: no python');
    AssertTrue(not CodeLangAvailable('node'), 'slim image: no node');
    D := Desc;
    AssertContains(D, 'Languages that run here: bash --', 'slim image: the description lists bash only');
    AssertContains(D, 'With no `lang` it runs as bash', 'slim image: and says the default is bash');
    AssertLacks(D, 'python3 foo.py', 'slim image: no python3 example');
    AssertContains(D, 'image debian:bookworm-slim', 'slim image: the image is named');
    AssertContains(D, 'Installed there: bash, perl', 'slim image: what is there');
    AssertContains(D, 'not installed: python3, node, php', 'slim image: what is not');
    AssertContains(ExecuteCodeSchema, '"enum":["bash","sh","powershell","pwsh","auto"]', 'slim image: the lang list offers no python');

    { asked for by name: one line, nothing started }
    R := Call('python', 'print(1)'#10);
    AssertEqStr(Err, 'execute_code: no python interpreter in the docker shell backend''s image ' +
      '(debian:bookworm-slim). Use "lang":"bash", or set shell_backend_docker.image in config.json ' +
      'to an image that has it (e.g. python:3.12-slim-bookworm) and restart PasClaw.',
      'python by name in a slim image');
    AssertTrue(F.Runs = 0, 'python by name: nothing is started');
    AssertTrue(F.Probes = 2, 'python by name: looked for once more (it may have been installed since)');
    R := Call('node', 'console.log(1)'#10);
    AssertContains(Err, 'no node interpreter in the docker shell backend''s image (debian:bookworm-slim)', 'node by name');
    AssertContains(Err, 'node:22-bookworm-slim', 'node: an image that has it');
    R := Call('php', 'echo 1;'#10);
    AssertContains(Err, 'no php interpreter in the docker shell backend''s image', 'php by name');
    R := Call('powershell', 'Write-Output 1'#10);
    AssertContains(Err, 'no powershell interpreter in the docker shell backend''s image', 'powershell by name');
    AssertTrue(F.Runs = 0, 'none of them started anything');

    { bash runs: with the client, and nothing of the host in the container }
    F.Probes := 0;
    R := Call('bash', 'tool echo ''{"text":"x"}'''#10);
    AssertEqStr(Err, '', 'bash in the slim image runs');
    AssertTrue(F.Runs = 1, 'bash: started');
    AssertTrue(F.Probes = 0, 'bash: the image is not looked at again (kept for the process)');
    {$IFDEF LINUX}
    AssertTrue(F.BinProbes = 1, 'a Linux host asks once whether its executable starts there');
    {$ENDIF}
    AssertLacks(F.LastEnv, 'PASCLAW_BIN', 'client route: PASCLAW_BIN is not sent to the container');
    AssertContains(F.LastEnv, 'PASCLAW_TOOL_RPC_INFO=/pasclaw/run/tool-rpc-', 'the RPC file, as the container sees it');
    AssertLacks(F.LastEnv, Home, 'no host path in the environment');
    AssertLacks(F.LastCmd, Home, 'no host path in the command');
    AssertContains(F.LastCmd, 'bash /pasclaw/tmp/exec-', 'the script, as the container sees it');
    AssertTrue(FileExists(JoinPath(JoinPath(Home, 'tmp'), BashToolClientFile)), 'the bash client is written beside the scripts');
    AssertEqStr(ReadFileText(JoinPath(JoinPath(Home, 'tmp'), BashToolClientFile)), BashToolClientSource, 'and is the client');
    AssertContains(ScriptPrologue('bash', tcrRpcClient), 'bash ''/pasclaw/tmp/' + BashToolClientFile + '''',
      'the script runs it by the container''s path');
    R := Call('bash', 'echo 2'#10);
    AssertTrue(F.BinProbes <= 1, 'the executable is not tried again');

    { another image is another backend: looked at afresh }
    F := TFakeContainer.Create;
    B := F;
    F.Image := 'python:3.12-slim-bookworm';
    F.Has := 'bash python3 perl';
    F.BinCode := 0;
    SetActiveShellBackend(B);
    AssertTrue(not BackendInterpretersKnown, 'a new image: nothing is known of it yet');
    R := Call('', 'import os'#10'import sys'#10'print(os.getcwd())'#10);
    AssertEqStr(Err, '', 'python image: Python with no lang runs');
    AssertTrue(F.Probes = 1, 'python image: looked at once');
    AssertTrue(F.Runs = 1, 'python image: started');
    AssertContains(F.LastCmd, 'python3 -X utf8 -u /pasclaw/tmp/pasclaw_run', 'python image: as python3, by container paths');
    AssertLacks(F.LastCmd, Home, 'python image: no host path in the command');
    AssertEqStr(AutoCodeLang, 'python', 'python image: Automatic is Python (the Docker row of the three cases)');
    AssertEqStr(AvailableCodeLangs, 'python, bash', 'python image: python and bash');
    D := Desc;
    AssertContains(D, 'Run a multi-line Python 3 script', 'python image: the description is Python''s');
    AssertContains(D, 'image python:3.12-slim-bookworm', 'python image: named');
    AssertContains(D, 'not installed: node, php, pwsh, instantfpc, fpc, curl, wget, git, jq, sqlite3',
      'python image: the model is told what the image lacks');
    {$IFDEF LINUX}
    { here the executable starts in the container: the old way, untouched }
    AssertTrue(ExecuteCodeToolCallRoute = tcrHostBinary, 'Linux host, executable starts there: the executable');
    AssertContains(F.LastEnv, 'PASCLAW_BIN=', 'and PASCLAW_BIN is sent, as before');
    AssertContains(F.LastCmd, 'pasclaw_run.py', 'with the usual runner');
    {$ELSE}
    AssertContains(F.LastCmd, 'pasclaw_run_rpc.py', 'not Linux: the client''s runner');
    {$ENDIF}
    R := Call('node', 'console.log(1)'#10);
    AssertContains(Err, 'Use "lang":"bash" or "lang":"python"', 'node missing, python there: both are offered');
    R := Call('pascal', 'begin end.'#10);
    AssertContains(Err, 'no pascal interpreter in the docker shell backend''s image', 'pascal by name');

    { pascal in an image that has it: the compiler's paths are the container's }
    F := TFakeContainer.Create;
    B := F;
    F.Image := 'img:fpc';
    F.Has := 'bash instantfpc fpc';
    F.BinCode := 126;
    SetActiveShellBackend(B);
    R := Call('pascal', 'begin WriteLn(1); end.'#10);
    AssertEqStr(Err, '', 'pascal where instantfpc is: runs');
    AssertContains(F.LastCmd, 'instantfpc', 'pascal: through instantfpc');
    AssertContains(F.LastCmd, '--set-cache=/pasclaw/tmp/', 'pascal: the cache directory, as the container sees it');
    AssertContains(F.LastCmd, '-Fu/pasclaw/tmp/pascal-rpc', 'pascal: the client''s unit directory, as the container sees it');
    AssertLacks(F.LastCmd, Home, 'pascal: no host path in the command');
    AssertEqStr(ReadFileText(JoinPath(JoinPath(JoinPath(Home, 'tmp'), 'pascal-rpc'), 'pasclaw_tool.pas')),
      PascalToolClientUnitSource, 'pascal: the client unit is written there');

    { a backend that does not answer teaches nothing }
    F := TFakeContainer.Create;
    B := F;
    F.Image := 'img:down';
    F.ProbeFails := True;
    F.BinCode := -1;
    SetActiveShellBackend(B);
    R := Call('python', 'print(1)'#10);
    AssertTrue(not BackendInterpretersKnown, 'a failed look: nothing is learned');
    AssertEqStr(Err, '', 'a failed look: the script is still sent, as before');
    AssertTrue(ExecuteCodeToolCallRoute = tcrRpcClient, 'an executable probe with no answer: the client, for this call');
    AssertTrue(F.BinProbes >= {$IFDEF LINUX}2{$ELSE}0{$ENDIF}, 'and it is asked again next time');
  finally
    SetActiveShellBackend(nil);
    Reg.Free;
  end;
  WriteLn('  ok: a container backend: the route, no host paths, what its image holds, a language that is not there');
end;

(* The answer itself: this program links the tools, so run with the probe's
   variable it says the line and exits before any test starts. *)
procedure TestExecProbeAnswer;
var
  O: string;
  Env: TStringList;
  Code: Integer;
begin
  Env := TStringList.Create;
  try
    Env.Add(ToolClientProbeEnv + '=1');
    Code := RunOneShotWithEnv('"' + ExpandFileName(ParamStr(0)) + '"', '', Env, O);
  finally
    Env.Free;
  end;
  AssertTrue(Code = 0, 'asked whether it starts, the program exits 0');
  AssertEqStr(Trim(O), ToolClientProbeAnswer, 'and says only the probe''s line (no test ran)');
  Code := RunOneShot('"/nowhere/PasClaw.exe"', O);
  AssertTrue((Code = 126) or (Code = 127), 'a path that is not there is 126 or 127 in the shell');
  WriteLn('  ok: the executable answers the "do you start here" probe and nothing else');
end;

(* The default image, and who an upgrade moves. A config that does not name
   an image follows the default; one that names the old default keeps it;
   and saving no longer writes the default out, so a config saved from now
   on follows a later change too. *)
procedure TestDefaultImage;
var
  C: TConfig;
  Path, Txt: string;
begin
  AssertEqStr(DefaultDockerShellImage, 'python:3.12-slim-bookworm', 'the default image');
  Path := JoinPath(GetHome, 'config.json');
  WriteFileText(Path, '{"shell_backend":"docker"}');
  C := LoadConfig;
  AssertEqStr(C.ShellBackendDocker.Image, DefaultDockerShellImage, 'no image named: the default');
  AssertTrue(C.ShellBackend = sbDocker, 'the docker backend is read');
  SaveConfig(C);
  Txt := ReadFileText(Path);
  AssertContains(Txt, 'shell_backend_docker', 'saved: the docker section is still written');
  AssertLacks(Txt, 'python:3.12', 'saved: the default image is not written out');
  AssertLacks(Txt, '"image"', 'saved: no image key at all');
  C := LoadConfig;
  AssertEqStr(C.ShellBackendDocker.Image, DefaultDockerShellImage, 'and read back it is the default');
  WriteFileText(Path, '{"shell_backend":"docker","shell_backend_docker":{"image":"debian:bookworm-slim","network":"bridge"}}');
  C := LoadConfig;
  AssertEqStr(C.ShellBackendDocker.Image, 'debian:bookworm-slim', 'the old default, named: kept');
  SaveConfig(C);
  AssertContains(ReadFileText(Path), 'debian:bookworm-slim', 'and still named after a save');
  SysUtils.DeleteFile(Path);
  WriteLn('  ok: the default image; a config that names the old one keeps it, one that names none moves');
end;

(* Each session has its own container (Codex review on #807): what a look
   inside one finds is that session's, and the image's answer -- what the
   model is told, and what a session that has not looked is taken to have
   -- comes only from a first look at a new container. *)
procedure TestSessionContainers;
const
  Py = 'import os'#10'import sys'#10'print(os.getcwd())'#10;
var
  F: TFakeContainer;
  B: IShellBackend;
  Reg: TToolRegistry;
  R, Err, D: string;
  T: TTool;
  i, P: Integer;

  function CallAs(const Session, Lang, Code: string): string;
  var
    A: TJsonObject;
  begin
    SetThreadShellSessionId(Session);
    A := TJsonObject.Create;
    try
      A.PutStr('code', Code);
      if Lang <> '' then A.PutStr('lang', Lang);
      Result := Reg.RunTool('execute_code', A.ToJSON, Err);
    finally
      A.Free;
      SetThreadShellSessionId('');
    end;
  end;

  function Desc: string;
  begin
    AssertTrue(Reg.FindStatic('execute_code', T), 'execute_code is registered');
    Result := T.Description;
  end;

begin
  SetExecuteCodeDefaultLang('auto');
  F := TFakeContainer.Create;
  B := F;
  F.Image := 'img:two-sessions';
  F.Has := 'bash python3';
  F.BinCode := 126;
  Reg := MakeReg;
  SetActiveShellBackend(B);
  try
    AssertTrue(BackendProbeScope = '', 'no scope outside a call');
    R := CallAs('A', '', Py);
    AssertEqStr(Err, '', 'A: Python runs');
    AssertEqStr(F.LastSession, 'A', 'in A''s container');
    AssertTrue(BackendProbeScope = '', 'the scope is put back after a call');
    AssertTrue(BackendSessionProbed('A'), 'A''s container has been looked at');
    AssertTrue(not BackendSessionProbed('B'), 'B''s has not');
    AssertTrue(BackendInterpretersKnown, 'the image is known from A''s new container');
    R := CallAs('B', '', Py);
    AssertEqStr(Err, '', 'B: Python runs');
    AssertTrue(F.Probes = 2, 'each session''s container is looked at once');
    R := CallAs('A', 'bash', 'echo 1'#10);
    R := CallAs('B', 'bash', 'echo 1'#10);
    AssertTrue(F.Probes = 2, 'and not again for a later script');

    { A installs node in its own container }
    F.HasA := 'bash python3 node';
    R := CallAs('A', 'node', 'console.log(1)'#10);
    AssertEqStr(Err, '', 'A installed node: node runs for A');
    AssertContains(F.LastCmd, 'node ', 'A: as node');
    AssertEqStr(F.LastSession, 'A', 'A: in A''s container');
    P := F.Runs;
    R := CallAs('B', 'node', 'console.log(1)'#10);
    AssertEqStr(Err, 'execute_code: no node interpreter in the docker shell backend''s image ' +
      '(img:two-sessions). Use "lang":"bash" or "lang":"python", or set shell_backend_docker.image ' +
      'in config.json to an image that has it (e.g. node:22-bookworm-slim) and restart PasClaw.',
      'B has no node: refused in one line, whatever A installed');
    AssertTrue(F.Runs = P, 'B: nothing was started');
    D := Desc;
    AssertContains(D, 'not installed: node', 'the description is the image''s: no node');
    AssertLacks(ExecuteCodeSchema, '"node"', 'the lang list is the image''s: no node');
    AssertEqStr(AvailableCodeLangs, 'python, bash', 'what the model is told runs: the image''s');
    AssertContains(ScriptInterpretersNote, 'not installed: node', 'the system note is the image''s');
    R := CallAs('A', 'node', 'console.log(2)'#10);
    AssertEqStr(Err, '', 'A still has node after B was refused');

    { B removes python3 from its own }
    F.HasB := 'bash';
    R := CallAs('B', 'python', 'print(1)'#10);
    AssertContains(R, 'exit=127', 'B removed python3: the run says so');
    AssertContains(R, 'python3 is not installed in the shell backend''s image', 'B: and what to do');
    P := F.Runs;
    R := CallAs('B', '', Py);
    AssertContains(Err, 'runs bash here by default, and this script is Python', 'B: Automatic is bash for B now');
    R := CallAs('B', 'python', 'print(1)'#10);
    AssertContains(Err, 'no python interpreter in the docker shell backend''s image', 'B: python by name is refused');
    AssertTrue(F.Runs = P, 'B: nothing was started');
    R := CallAs('A', '', Py);
    AssertEqStr(Err, '', 'A is unaffected: Python with no lang still runs');
    AssertContains(F.LastCmd, 'python3 ', 'A: as python3');
    AssertEqStr(AutoCodeLang, 'python', 'the image''s Automatic is still Python');
    AssertContains(Desc, 'Run a multi-line Python 3 script', 'the description is still Python''s');
    { a session nobody has looked at is taken to have what the image has }
    SetBackendProbeScope('C');
    AssertTrue(CodeLangAvailable('python') and not CodeLangAvailable('node'), 'a new session: the image''s answer');
    SetBackendProbeScope('B');
    AssertTrue(not CodeLangAvailable('python'), 'B''s scope: B''s answer');
    SetBackendProbeScope('A');
    AssertTrue(CodeLangAvailable('node'), 'A''s scope: A''s answer');
    RefreshExecuteCodeTool(Reg);
    AssertContains(Desc, 'not installed: node', 'a description rebuilt during A''s call is still the image''s');
    SetBackendProbeScope('');
    AssertTrue(not CodeLangAvailable('node'), 'no scope: the image''s');

    { A's container is made again: what was found in the old one is gone }
    NotifyShellSessionContainer('A');
    AssertTrue(not BackendSessionProbed('A'), 'A''s container restarted: its answer is forgotten');
    AssertTrue(BackendSessionProbed('B'), 'B''s is kept');
    F.HasA := '';
    P := F.Probes;
    R := CallAs('A', 'node', 'console.log(1)'#10);
    AssertContains(Err, 'no node interpreter', 'A''s new container has no node: refused');
    AssertTrue(F.Probes = P + 1, 'and it was looked at afresh, once');
    AssertTrue(BackendSessionProbed('A'), 'A is known again');
    { a container that already holds more at its first look (installed by a
      shell command before the first script): its session's, not the image's }
    NotifyShellSessionContainer('A');
    F.HasA := 'bash python3 node php';
    R := CallAs('A', 'php', 'echo 1;'#10);
    AssertEqStr(Err, '', 'A''s new container has php at first look: php runs for A');
    AssertContains(Desc, 'not installed: node, php', 'the image''s answer was set once and is not rewritten');
    R := CallAs('B', 'php', 'echo 1;'#10);
    AssertContains(Err, 'no php interpreter', 'and B is still refused');
    CloseShellSession('B');
    AssertTrue(not BackendSessionProbed('B'), 'a closed session''s answer is forgotten');

    { many sessions: the table does not grow without end }
    F.Has := 'bash';      { these containers hold less: theirs, not the image's }
    for i := 1 to 3 * BackendSeenMax do
      ProbeBackendInterpreters('s' + IntToStr(i));
    AssertTrue(BackendSeenCount <= BackendSeenMax, 'the table is bounded');
    AssertTrue(BackendSeenCount > 1, 'and holds the recent ones');
    AssertTrue(BackendSessionProbed('s' + IntToStr(3 * BackendSeenMax)), 'the newest session is there');
    AssertTrue(not BackendSessionProbed('s1'), 'the oldest is not');
    AssertTrue(BackendInterpretersKnown, 'the image''s answer outlives them');
    AssertEqStr(AvailableCodeLangs, 'python, bash', 'unchanged: it is not the entry that is dropped');
    AssertContains(Desc, 'not installed: node', 'and is still what the model is told');
  finally
    SetBackendProbeScope('');
    SetThreadShellSessionId('');
    SetActiveShellBackend(nil);
    Reg.Free;
  end;
  WriteLn('  ok: two sessions on one image: what one container gains or loses is not the other''s; a restarted container is looked at afresh');
end;

procedure TestProbeParsing;
var
  Found: string;
begin
  AssertContains(BackendProbeCommand, 'command -v "$c"', 'the probe uses command -v');
  AssertContains(BackendProbeCommand, 'python3', 'and asks about python3');
  AssertTrue(ParseBackendProbe('pc-has:bash'#10'pc-has:python3'#13#10'pc-probe-done'#10, Found), 'a finished probe');
  AssertEqStr(Found, ' bash python3 ', 'what it found');
  AssertTrue(not ParseBackendProbe('pc-has:bash'#10, Found), 'an unfinished probe teaches nothing');
  AssertTrue(not ParseBackendProbe('Error response from daemon', Found), 'nor does an error');
  AssertTrue(ParseBackendProbe('pc-has:rm'#10'pc-has:bash'#10'pc-has:bash'#10'[note]'#10'pc-probe-done', Found), 'noise is ignored');
  AssertEqStr(Found, ' bash ', 'only names that were asked about, once');
  AssertTrue(ParseBackendProbe('pc-probe-done', Found) and (Found = ' '), 'an image with none of them is still an answer');
  WriteLn('  ok: reading the image probe');
end;

var
  Pol: TSandboxPolicy;
begin
  Pol := Default(TSandboxPolicy);
  ConfigureSandbox(Pol, '');
  SetActiveShellBackend(nil);
  TestDecision;
  TestGenerated;
  TestProbeParsing;
  TestDefaultImage;
  TestExecProbeAnswer;
  TestServerProtocol;
  TestClientsForReal;
  TestGates;
  TestContainerBackend;
  TestSessionContainers;
  WriteLn(Format('tool_client_tests: all passed (%d checks)', [GChecks]));
end.
