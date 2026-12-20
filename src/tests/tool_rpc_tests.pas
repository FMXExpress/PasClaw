program tool_rpc_tests;
(*
  Covers PasClaw.Tools.RPC -- the per-call tool-callback server an
  execute_code script uses to reach back into the parent PasClaw's
  registry.

  Post-Codex-P1+P2 (PR #206): the server is no longer a singleton
  bound to a global registry. Each Tool_ExecuteCode invocation
  constructs its own TToolRPCServer bound to ITS registry, on a
  unique info-file path, and tells the spawned script via env
  PASCLAW_TOOL_RPC_INFO. Tests drive the server directly via the
  exposed constructor.

  We pin:
    - Construct/Start writes the per-instance info file at the
      caller-chosen path
    - The file goes away on Stop, freeing the port + cleaning up
    - A valid request dispatches through the registry we bound
      this instance to (not some global)
    - A bad token is rejected without dispatching
    - An unknown tool surfaces a clean error
    - DiscoverRunningRPC fails with an actionable error when the
      PASCLAW_TOOL_RPC_INFO env var is missing -- matches what a
      `pasclaw __tool` call from outside a script would see
    - BindIP moves the listener off loopback and AdvertiseHost puts
      that address in the discovery file, which is what lets the
      callback cross a container's network namespace; an address this
      host does not own degrades to loopback instead of failing; and
      the real `pasclaw __tool` binary dials what was advertised
      (Codex P1 on #609)

  Two concurrent server instances (simulating parent + subagent
  execute_codes running in parallel) get distinct ports + tokens
  and dispatch to their OWN registry -- that's the heart of the
  P1+P2 fix and the most important regression guard here.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes,
  IdTCPClient, IdGlobal,
  PasClaw.Platform,
  PasClaw.Config,
  PasClaw.Utils,
  PasClaw.JSON,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.RPC;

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

procedure AssertEqInt(Got, Want: Int64; const Msg: string);
begin
  if Got <> Want then
    Fail_(Msg + ' (got ' + IntToStr(Got) + ', want ' + IntToStr(Want) + ')');
end;

procedure AssertTrue(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

procedure AssertContains(const Haystack, Needle, Msg: string);
begin
  if Pos(Needle, Haystack) <= 0 then
    Fail_(Msg + ' (needle "' + Needle + '" missing)');
end;

{ Two distinct tool handlers so we can prove a request dispatched
  through registry A returns A's result, not B's -- the core P1
  contract.

  These need to be module-level functions; they're registered as
  ordinary TToolHandlers (not method-of-object) and the registry
  invokes them via @-reference. }
function EchoA(const ArgsJSON: string; out ErrMsg: string): string;
begin
  ErrMsg := '';
  Result := 'from-A:' + ArgsJSON;
end;

function EchoB(const ArgsJSON: string; out ErrMsg: string): string;
begin
  ErrMsg := '';
  Result := 'from-B:' + ArgsJSON;
end;

{ A result far over Indy's 16 KB default line length: the reply is one
  JSON line, and `__tool` raised "Max line length exceeded" on it. }
function BigTool(const ArgsJSON: string; out ErrMsg: string): string;
begin
  ErrMsg := '';
  Result := 'big:' + DupStr('0123456789', 10000) + ':end';
end;

function FailingTool(const ArgsJSON: string; out ErrMsg: string): string;
begin
  ErrMsg := 'failing tool said no';
  Result := '';
end;

function MakeRegistryWith(Handler: TToolHandler; const ToolName: string): TToolRegistry;
var
  T: TTool;
begin
  Result := TToolRegistry.Create;
  T.Name        := ToolName;
  T.Description := 'test';
  T.Schema      := '{"type":"object"}';
  T.Handler     := Handler;
  T.HandlerObj  := nil;
  T.IsCore      := True;
  T.Category    := tcReadOnly;
  Result.Register(T);
end;

function MakeFailingRegistry: TToolRegistry;
var
  T: TTool;
begin
  Result := TToolRegistry.Create;
  T.Name        := 'failing';
  T.Description := 'always fails';
  T.Schema      := '{"type":"object"}';
  T.Handler     := @FailingTool;
  T.HandlerObj  := nil;
  T.IsCore      := True;
  T.Category    := tcReadOnly;
  Result.Register(T);
end;

function CallRPC(Port: Integer; const RequestJSON: string): string;
var
  Client: TIdTCPClient;
begin
  Result := '';
  Client := TIdTCPClient.Create(nil);
  try
    Client.Host := '127.0.0.1';
    Client.Port := Port;
    Client.ConnectTimeout := 3000;
    Client.Connect;
    try
      Client.IOHandler.WriteLn(RequestJSON);
      Result := Client.IOHandler.ReadLn(LF, 5000);
    finally
      try Client.Disconnect; except end;
    end;
  finally
    Client.Free;
  end;
end;

function ResponseErr(const Resp: string): string;
var
  Obj: TJsonObject;
begin
  Result := '';
  try
    Obj := TJsonObject.Parse(Resp);
  except
    Obj := nil;
  end;
  if Obj = nil then Exit;
  try
    Result := Obj.GetStr('err', '');
  finally
    Obj.Free;
  end;
end;

function ResponseResult(const Resp: string): string;
var
  Obj: TJsonObject;
begin
  Result := '';
  try
    Obj := TJsonObject.Parse(Resp);
  except
    Obj := nil;
  end;
  if Obj = nil then Exit;
  try
    Result := Obj.GetStr('result', '');
  finally
    Obj.Free;
  end;
end;

function TestInfoPath(const Suffix: string): string;
begin
  Result := JoinPath(JoinPath(GetHome, 'run'),
                     'tool-rpc-test-' + Suffix + '.json');
end;

procedure TestStartWritesInfoStopRemovesIt;
var
  Reg: TToolRegistry;
  Srv: TToolRPCServer;
  P: string;
begin
  Reg := MakeRegistryWith(@EchoA, 'echo');
  try
    P := TestInfoPath('start-stop');
    Srv := TToolRPCServer.Create(Reg, P);
    try
      Srv.Start;
      AssertTrue(FileExists(P), 'info file written on Start');
      AssertTrue(Srv.Port > 0, 'kernel assigned a non-zero port');
      AssertEqInt(Length(Srv.Token), 32, 'token is 32 hex chars');
      Srv.Stop;
      AssertTrue(not FileExists(P), 'info file deleted on Stop');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

procedure TestValidRequestRoundTrips;
var
  Reg: TToolRegistry;
  Srv: TToolRPCServer;
  Req, ArgsObj: TJsonObject;
  Resp, RText: string;
begin
  Reg := MakeRegistryWith(@EchoA, 'echo');
  try
    Srv := TToolRPCServer.Create(Reg, TestInfoPath('valid'));
    try
      Srv.Start;
      Req := TJsonObject.Create;
      try
        Req.PutStr('token', Srv.Token);
        Req.PutStr('name',  'echo');
        ArgsObj := TJsonObject.Parse('{"hello":"world"}');
        Req.PutObject('args', ArgsObj);
        Resp := CallRPC(Srv.Port, Req.ToJSON);
      finally
        Req.Free;
      end;
      AssertEqStr(ResponseErr(Resp), '', 'no err in response');
      RText := ResponseResult(Resp);
      AssertContains(RText, 'from-A:', 'result came from registry A');
      AssertContains(RText, '"hello"', 'args survived round trip');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

procedure TestRefusedServerAnswersTheRefusal;
{ Refuse (an execute_code script sent to the background): an authenticated
  call is answered with the refusal and never reaches the tool; before it,
  the same call ran. A bad token is still "invalid token". }
var
  Reg: TToolRegistry;
  Srv: TToolRPCServer;
  Ok, Refused, BadTok: string;
begin
  Reg := MakeRegistryWith(@EchoA, 'echo');
  try
    Srv := TToolRPCServer.Create(Reg, TestInfoPath('refused'));
    try
      Srv.Start;
      Ok := CallRPC(Srv.Port, '{"token":"' + Srv.Token + '","name":"echo","args":{}}');
      AssertEqStr(ResponseErr(Ok), '', 'before Refuse the call runs');
      Srv.Refuse('sent to the background: no tool calls');
      AssertEqStr(Srv.Refusal, 'sent to the background: no tool calls', 'Refusal reads back');
      Refused := CallRPC(Srv.Port, '{"token":"' + Srv.Token + '","name":"echo","args":{}}');
      AssertEqStr(ResponseErr(Refused), 'sent to the background: no tool calls',
                  'after Refuse the call is answered with the refusal');
      AssertTrue(Pos('from-A:', Refused) = 0, 'the tool did not run: ' + Refused);
      Refused := CallRPC(Srv.Port, '{"token":"' + Srv.Token + '","catalog":""}');
      AssertEqStr(ResponseErr(Refused), 'sent to the background: no tool calls',
                  'the catalog is refused too');
      BadTok := CallRPC(Srv.Port, '{"token":"nope","name":"echo","args":{}}');
      AssertEqStr(ResponseErr(BadTok), 'invalid token', 'a bad token is still a bad token');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

procedure TestBadTokenRejected;
var
  Reg: TToolRegistry;
  Srv: TToolRPCServer;
  Req, ArgsObj: TJsonObject;
  Resp: string;
begin
  Reg := MakeRegistryWith(@EchoA, 'echo');
  try
    Srv := TToolRPCServer.Create(Reg, TestInfoPath('badtoken'));
    try
      Srv.Start;
      Req := TJsonObject.Create;
      try
        Req.PutStr('token', 'definitely-not-the-real-token');
        Req.PutStr('name',  'echo');
        ArgsObj := TJsonObject.Parse('{}');
        Req.PutObject('args', ArgsObj);
        Resp := CallRPC(Srv.Port, Req.ToJSON);
      finally
        Req.Free;
      end;
      AssertContains(ResponseErr(Resp), 'invalid token',
                     'bad token rejected with clear message');
      AssertEqStr(ResponseResult(Resp), '',
                  'no result leaked when token rejected');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

procedure TestUnknownToolSurfaces;
var
  Reg: TToolRegistry;
  Srv: TToolRPCServer;
  Req, ArgsObj: TJsonObject;
  Resp: string;
begin
  Reg := MakeRegistryWith(@EchoA, 'echo');
  try
    Srv := TToolRPCServer.Create(Reg, TestInfoPath('unknown'));
    try
      Srv.Start;
      Req := TJsonObject.Create;
      try
        Req.PutStr('token', Srv.Token);
        Req.PutStr('name',  'this_tool_does_not_exist');
        ArgsObj := TJsonObject.Parse('{}');
        Req.PutObject('args', ArgsObj);
        Resp := CallRPC(Srv.Port, Req.ToJSON);
      finally
        Req.Free;
      end;
      AssertContains(ResponseErr(Resp), 'unknown tool',
                     'unknown tool error surfaces');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

procedure TestFailingToolErrorPropagates;
var
  Reg: TToolRegistry;
  Srv: TToolRPCServer;
  Req, ArgsObj: TJsonObject;
  Resp: string;
begin
  Reg := MakeFailingRegistry;
  try
    Srv := TToolRPCServer.Create(Reg, TestInfoPath('failing'));
    try
      Srv.Start;
      Req := TJsonObject.Create;
      try
        Req.PutStr('token', Srv.Token);
        Req.PutStr('name',  'failing');
        ArgsObj := TJsonObject.Parse('{}');
        Req.PutObject('args', ArgsObj);
        Resp := CallRPC(Srv.Port, Req.ToJSON);
      finally
        Req.Free;
      end;
      AssertContains(ResponseErr(Resp), 'failing tool said no',
                     'tool-side ErrMsg propagated verbatim');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

procedure TestTwoServersDispatchToTheirOwnRegistries;
{ The heart of Codex P1 + P2. Two TToolRPCServer instances bound
  to DIFFERENT registries run concurrently (simulating parent and
  subagent execute_codes). Each request must dispatch through the
  registry that server was bound to -- A's request returns from-A,
  B's returns from-B. Pre-fix the global singleton would have
  routed both requests through whichever registry registered
  execute_code last. }
var
  RegA, RegB: TToolRegistry;
  SrvA, SrvB: TToolRPCServer;
  Req, ArgsObj: TJsonObject;
  RespA, RespB: string;
begin
  RegA := MakeRegistryWith(@EchoA, 'shared_name');
  RegB := MakeRegistryWith(@EchoB, 'shared_name');
  try
    SrvA := TToolRPCServer.Create(RegA, TestInfoPath('iso-A'));
    SrvB := TToolRPCServer.Create(RegB, TestInfoPath('iso-B'));
    try
      SrvA.Start;
      SrvB.Start;
      { Distinct ports + distinct tokens prove the instances are
        independent at the wire level. }
      AssertTrue(SrvA.Port <> SrvB.Port,
                 'each server got its own port');
      AssertTrue(SrvA.Token <> SrvB.Token,
                 'each server got its own token');

      { Hit A with A's token; expect from-A. }
      Req := TJsonObject.Create;
      try
        Req.PutStr('token', SrvA.Token);
        Req.PutStr('name',  'shared_name');
        ArgsObj := TJsonObject.Parse('{}');
        Req.PutObject('args', ArgsObj);
        RespA := CallRPC(SrvA.Port, Req.ToJSON);
      finally
        Req.Free;
      end;
      AssertContains(ResponseResult(RespA), 'from-A:',
                     'server A dispatched through registry A');

      { Hit B with B's token; expect from-B. Same tool name, different
        registry, different result. }
      Req := TJsonObject.Create;
      try
        Req.PutStr('token', SrvB.Token);
        Req.PutStr('name',  'shared_name');
        ArgsObj := TJsonObject.Parse('{}');
        Req.PutObject('args', ArgsObj);
        RespB := CallRPC(SrvB.Port, Req.ToJSON);
      finally
        Req.Free;
      end;
      AssertContains(ResponseResult(RespB), 'from-B:',
                     'server B dispatched through registry B');

      { Cross-token attack: hit A's port with B's token. A's token
        check rejects it -- prevents a subagent's script from
        guessing the parent's port and trying to dispatch with the
        subagent's own credentials. }
      Req := TJsonObject.Create;
      try
        Req.PutStr('token', SrvB.Token);
        Req.PutStr('name',  'shared_name');
        ArgsObj := TJsonObject.Parse('{}');
        Req.PutObject('args', ArgsObj);
        RespA := CallRPC(SrvA.Port, Req.ToJSON);
      finally
        Req.Free;
      end;
      AssertContains(ResponseErr(RespA), 'invalid token',
                     'cross-instance token reuse rejected');
    finally
      SrvA.Free;
      SrvB.Free;
    end;
  finally
    RegA.Free;
    RegB.Free;
  end;
end;

function CallRPCAt(const Host: string; Port: Integer;
                   const RequestJSON: string): string;
{ CallRPC, but you choose the address -- the whole point of these two
  tests is which address the server is on. }
var
  Client: TIdTCPClient;
begin
  Result := '';
  Client := TIdTCPClient.Create(nil);
  try
    Client.Host := Host;
    Client.Port := Port;
    Client.ConnectTimeout := 3000;
    Client.Connect;
    try
      Client.IOHandler.WriteLn(RequestJSON);
      Result := Client.IOHandler.ReadLn(LF, 5000);
    finally
      try Client.Disconnect; except end;
    end;
  finally
    Client.Free;
  end;
end;

function InfoField(const Path, Key: string): string;
var
  Obj: TJsonObject;
begin
  Result := '';
  try
    Obj := TJsonObject.Parse(ReadFileText(Path));
  except
    Obj := nil;
  end;
  if Obj = nil then Exit;
  try
    Result := Obj.GetStr(Key, '');
  finally
    Obj.Free;
  end;
end;

{$IFDEF UNIX}
function FirstNonLoopbackIPv4: string;
{ `hostname -I` prints this host's addresses. '' when there is nothing but
  loopback, in which case the bind test below can't say anything and skips. }
var
  Out_, Tok: string;
  i, Code: Integer;
begin
  Result := '';
  Code := RunOneShot('hostname -I 2>/dev/null || true', '', Out_);
  if Code < 0 then Exit;
  Tok := '';
  for i := 1 to Length(Out_) + 1 do
    if (i <= Length(Out_)) and (Out_[i] > ' ') then
      Tok := Tok + Out_[i]
    else
    begin
      { IPv4 only: Indy wants the binding family to match, and a
        link-local v6 would need a scope id. }
      if (Pos('.', Tok) > 0) and (Pos(':', Tok) = 0) and
         (Copy(Tok, 1, 4) <> '127.') then
        Exit(Tok);
      Tok := '';
    end;
end;
{$ENDIF}

procedure TestAdvertisedHostReachesTheServer;
(* The Docker callback fix (Codex P1 on #609), in miniature.

   A container's 127.0.0.1 is the container, so a server on the host's
   loopback is unreachable from it and the parent has to listen somewhere
   the container can get to and say so in the discovery file. Proven here
   with this host's own non-loopback address standing in for the bridge
   gateway: the server moves there, loopback goes dead, and the info file
   carries the address a caller has to dial instead. *)
var
  Reg: TToolRegistry;
  Srv: TToolRPCServer;
  IP, Resp: string;
  LoopbackRefused: Boolean;
begin
  {$IFDEF UNIX}
  IP := FirstNonLoopbackIPv4;
  {$ELSE}
  IP := '';
  {$ENDIF}
  if IP = '' then
  begin
    WriteLn('  skipping advertised-host test: no non-loopback address here');
    Exit;
  end;
  Reg := MakeRegistryWith(@EchoA, 'echo');
  try
    Srv := TToolRPCServer.Create(Reg, TestInfoPath('advertise'));
    try
      Srv.BindIP        := IP;
      Srv.AdvertiseHost := IP;
      Srv.Start;
      AssertEqStr(InfoField(Srv.InfoPath, 'host'), IP,
                  'the info file names the host to dial');
      LoopbackRefused := False;
      try
        CallRPCAt('127.0.0.1', Srv.Port, '{"token":"x"}');
      except
        LoopbackRefused := True;
      end;
      AssertTrue(LoopbackRefused,
                 'the server really moved off loopback -- otherwise this ' +
                 'test would pass with the old hardcoded 127.0.0.1 client');
      Resp := CallRPCAt(IP, Srv.Port,
                        '{"token":"' + Srv.Token + '","name":"echo","args":{}}');
      AssertEqStr(ResponseErr(Resp), '', 'no error from the advertised address');
      AssertContains(ResponseResult(Resp), 'from-A:',
                     'and it dispatches through the bound registry');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
  WriteLn('  ok: BindIP moves the listener and AdvertiseHost records it');
end;

procedure TestUnbindableBindIPFallsBackToLoopback;
(* Docker Desktop: the backend names the daemon's bridge gateway, which
   lives in Desktop's VM and is not an address this host owns. Binding it
   fails, and the server must carry on on loopback -- which is what
   host.docker.internal forwards to there -- instead of failing the whole
   execute_code call. 203.0.113.1 is TEST-NET-3: reserved for documentation,
   so nothing here can own it. (Deliberately NOT 192.0.2.x -- this sandbox
   hands the container an address out of TEST-NET-1, and an address that
   happened to be local would stop testing the fallback silently.) *)
var
  Reg: TToolRegistry;
  Srv: TToolRPCServer;
  Resp: string;
begin
  Reg := MakeRegistryWith(@EchoA, 'echo');
  try
    Srv := TToolRPCServer.Create(Reg, TestInfoPath('fallback'));
    try
      Srv.BindIP := '203.0.113.1';
      Srv.Start;   { must not raise }
      AssertTrue(Srv.Port > 0, 'the server is listening somewhere');
      Resp := CallRPCAt('127.0.0.1', Srv.Port,
                        '{"token":"' + Srv.Token + '","name":"echo","args":{}}');
      AssertContains(ResponseResult(Resp), 'from-A:',
                     'and it is loopback, serving as usual');
      AssertEqStr(InfoField(Srv.InfoPath, 'host'), '',
                  'no advertised host when none was asked for');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
  WriteLn('  ok: an unbindable BindIP degrades to loopback');
end;

procedure TestToolClientDialsTheAdvertisedHost;
(* The other half: `pasclaw __tool` has to read that host out of the
   discovery file. It used to dial a hardcoded 127.0.0.1, so under the
   Docker backend every `tool ...` call in an execute_code script failed
   to connect -- and with code mode on, that is the only way the MCP
   tools are reachable at all.

   Runs the real binary as a child process on purpose: FPC's RTL
   snapshots envp at startup, so PASCLAW_TOOL_RPC_INFO has to be in the
   environment the client STARTS with, exactly as a spawned script gets
   it. *)
var
  Reg: TToolRegistry;
  Srv: TToolRPCServer;
  IP, Out_, Bin: string;
  Env: TStringList;
  Code: Integer;
begin
  {$IFDEF UNIX}
  Bin := ExpandFileName('build/pasclaw');
  IP  := FirstNonLoopbackIPv4;
  if (IP = '') or (not FileExists(Bin)) then
  begin
    WriteLn('  skipping __tool dial test: needs build/pasclaw and a ' +
            'non-loopback address');
    Exit;
  end;
  Reg := MakeRegistryWith(@EchoA, 'echo');
  try
    Srv := TToolRPCServer.Create(Reg, TestInfoPath('dial'));
    try
      Srv.BindIP        := IP;
      Srv.AdvertiseHost := IP;
      Srv.Start;
      Env := TStringList.Create;
      try
        Env.Add('PASCLAW_TOOL_RPC_INFO=' + Srv.InfoPath);
        Code := RunOneShotWithEnv('"' + Bin + '" __tool echo ''{"q":1}''',
                                  '', Env, Out_);
      finally
        Env.Free;
      end;
      AssertEqInt(Code, 0, '__tool exited cleanly: ' + Copy(Out_, 1, 300));
      AssertContains(Out_, 'from-A:',
                     '__tool reached a server that is NOT on its loopback');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
  WriteLn('  ok: `pasclaw __tool` dials the advertised host');
  {$ELSE}
  WriteLn('  skipping __tool dial test: POSIX-only harness');
  {$ENDIF}
end;

{ Bytes as a string, untagged: what the program holds UTF-8 text as. }
function RawText(const B: array of Byte): string;
var
  i: Integer;
begin
  SetLength(Result, Length(B));
  for i := 0 to High(B) do Result[i + 1] := Char(B[i]);
end;

{ S's bytes in an untagged string. Command output comes back tagged UTF-8;
  comparing it with an untagged needle (or printing it) converts one of
  them through this process's code page, which has no locale here. }
function Plain(const S: string): string;
begin
  SetLength(Result, Length(S));
  if Length(S) > 0 then Move(S[1], Result[1], Length(S));
end;

procedure AssertHasBytes(const Haystack, Needle, Msg: string);
begin
  if Pos(Plain(Needle), Plain(Haystack)) <= 0 then
    Fail_(Msg + ' (bytes "' + Plain(Needle) + '" missing from "' + Copy(Plain(Haystack), 1, 300) + '")');
end;

function JoinArgs(const A: TArray<string>): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(A) do Result := Result + '[' + A[i] + ']';
end;

procedure CheckSplit(const CmdLine: string; const Want: array of string);
var
  Got: TArray<string>;
  W: string;
  i: Integer;
begin
  Got := SplitWindowsCommandLine(CmdLine);
  W := '';
  for i := 0 to High(Want) do W := W + '[' + Want[i] + ']';
  AssertEqStr(JoinArgs(Got), W, 'split of ' + CmdLine);
end;

procedure TestWindowsCommandLine;
(* What `pasclaw.exe` reads its arguments with on Windows, and what it
   quotes a child's with. Delphi's ParamStr dropped every quote, so
   '{\"limit\":2}' from PowerShell arrived as {\limit\:2} and no JSON
   reached `__tool`. The cases are the C runtime's documented ones. *)
const
  Tricky: array[0..15] of string = (
    '', 'plain', 'a b', '{"limit":2}', '{"q": "a b", "n": [1, 2]}',
    'C:\a b\', 'C:\a b\\', 'x\"y', '\\server\share\', 'tab'#9'x', '"', '\',
    '\\"\\', 'quote at end"', 'x "y" z', '-');
var
  i: Integer;
  Line: string;
  Got: TArray<string>;
begin
  CheckSplit('pasclaw.exe __tool x {\"limit\":2}', ['pasclaw.exe', '__tool', 'x', '{"limit":2}']);
  CheckSplit('pasclaw.exe __tool x "{\"limit\":2}"', ['pasclaw.exe', '__tool', 'x', '{"limit":2}']);
  CheckSplit('"C:\Program Files\PasClaw\pasclaw.exe" a', ['C:\Program Files\PasClaw\pasclaw.exe', 'a']);
  CheckSplit('p "abc" d e', ['p', 'abc', 'd', 'e']);
  CheckSplit('p a\\\b d"e f"g h', ['p', 'a\\\b', 'de fg', 'h']);
  CheckSplit('p a\\\"b c d', ['p', 'a\"b', 'c', 'd']);
  CheckSplit('p a\\\\"b c" d e', ['p', 'a\\b c', 'd', 'e']);
  CheckSplit('p a"b"" c d', ['p', 'ab" c d']);
  CheckSplit('p "" x', ['p', '', 'x']);
  CheckSplit('  p   a'#9'b  ', ['p', 'a', 'b']);
  CheckSplit('', []);
  { PowerShell's --% with tripled quotes: what the agent tried last }
  CheckSplit('p {"""limit""":2}', ['p', '{"limit":2}']);
  { every tricky argument survives the quoting PasClaw gives a child }
  Line := 'prog.exe';
  for i := 0 to High(Tricky) do Line := Line + ' ' + WindowsQuoteArg(Tricky[i]);
  Got := SplitWindowsCommandLine(Line);
  AssertEqInt(Length(Got), Length(Tricky) + 1, 'every argument back: ' + Line);
  for i := 0 to High(Tricky) do
    AssertEqStr(Got[i + 1], Tricky[i], 'argument ' + IntToStr(i) + ' round-trips through ' + Line);
  AssertEqStr(WindowsQuoteArg('plain'), 'plain', 'a plain word is not quoted');
  AssertEqStr(WindowsQuoteArg('C:\a b\'), '"C:\a b\\"', 'a trailing backslash is doubled before the closing quote');
  AssertEqStr(WindowsQuoteArg(''), '""', 'an empty argument is kept');
  WriteLn('  ok: Windows command lines split and quote by the C runtime''s rules');
end;

procedure TestToolClientArgsAndLongLines;
(* The real `pasclaw __tool` (TOOL_RPC_BIN: another build of it, a
   Windows one under Wine): a reply over 16 KB, a request over 16 KB,
   arguments from a file (UTF-8, UTF-16), --args-file, standard input
   (--args-stdin, the PowerShell `tool` helper's way), text outside
   ASCII both ways, the hint on
   JSON that does not parse, and no [info] lines from the child. *)
var
  Reg: TToolRegistry;
  Srv: TToolRPCServer;
  T: TTool;
  Bin, Dir, Out_, Blob, F, Uni, CLocale: string;
  Env: TStringList;
  Code: Integer;
  B: TBytes;
  FS: TFileStream;
  Bom: array[0..1] of Byte;

  { The child's stdout and stderr through a file, read back as raw bytes:
    RunOneShotWithEnv decodes output to UTF-8, and assigning that here
    converts it through this process's code page, which has no locale --
    a check mark would be lost in the test, not in `__tool`. }
  function Run(const Cmd: string; const ExtraEnv: string = ''): Integer;
  var
    Ignored, OutFile: string;
    FS: TFileStream;
  begin
    Env.Clear;
    Env.Add('PASCLAW_TOOL_RPC_INFO=' + Srv.InfoPath);
    Env.Add('PASCLAW_PROFILE=stock');
    if ExtraEnv <> '' then Env.Add(ExtraEnv);
    OutFile := JoinPath(Dir, 'tool-out.txt');
    DeleteFile(OutFile);
    Result := RunOneShotWithEnv('{ ' + Cmd + '; } > ''' + OutFile + ''' 2>&1', '', Env, Ignored);
    Out_ := '';
    if FileExists(OutFile) then
    begin
      FS := TFileStream.Create(OutFile, fmOpenRead);
      try
        SetLength(Out_, FS.Size);
        if FS.Size > 0 then FS.ReadBuffer(Out_[1], FS.Size);
      finally
        FS.Free;
      end;
    end;
  end;

begin
  {$IFDEF UNIX}
  Bin := GetEnvironmentVariable('TOOL_RPC_BIN');
  { LC_ALL=C for this build only: Wine reads it too, to decode the
    Windows child's command line, which Windows itself never does }
  if Bin = '' then CLocale := 'LC_ALL=C' else CLocale := '';
  if Bin = '' then Bin := ExpandFileName('build/pasclaw');
  if not FileExists(Bin) then
  begin
    WriteLn('  skipping __tool args test: needs build/pasclaw');
    Exit;
  end;
  Dir := ExpandFileName(JoinPath(GetHome, 'run'));
  ForceDirectories(Dir);
  Reg := MakeRegistryWith(@EchoA, 'echo');
  Env := TStringList.Create;
  try
    T.Name := 'big'; T.Description := 'test'; T.Schema := '{"type":"object"}';
    T.Handler := @BigTool; T.HandlerObj := nil; T.IsCore := True; T.Category := tcReadOnly;
    Reg.Register(T);
    Srv := TToolRPCServer.Create(Reg, TestInfoPath('args'));
    try
      Srv.Start;

      Code := Run('"' + Bin + '" __tool big ''{}''');
      AssertEqInt(Code, 0, 'a reply over 16 KB: exit 0: ' + Copy(Out_, 1, 300));
      AssertContains(Out_, ':end', 'a reply over 16 KB arrives whole');
      AssertTrue(Length(Out_) > 100000, 'a reply over 16 KB arrives whole (' + IntToStr(Length(Out_)) + ' bytes)');
      AssertTrue(Pos('[info]', Out_) = 0, 'no [info] lines from a tool call: ' + Copy(Out_, 1, 200));

      { plain bytes, as the program holds text: a literal outside ASCII, or
        a string tagged UTF-8, is converted through the test's code page on
        its way into the command line and loses the check mark. The Linux
        child runs under LC_ALL=C, where its stdout turned the text to "?". }
      Uni := RawText([$68, $C3, $A9, $6C, $6C, $6F, $20, $E2, $9C, $93]);   { héllo ✓ }
      Code := Run('"' + Bin + '" __tool echo ''{"q":"' + Uni + '"}''', CLocale);
      AssertEqInt(Code, 0, 'non-ASCII: exit 0: ' + Out_);
      AssertHasBytes(Out_, Uni, 'text outside ASCII goes there and back');

      F := JoinPath(Dir, 'args-utf8.json');
      Blob := DupStr('abcdefghij', 4000);
      WriteFileText(F, '{"blob":"' + Blob + '","n":1}');
      Code := Run('"' + Bin + '" __tool echo @' + F);
      AssertEqInt(Code, 0, '@file: exit 0: ' + Copy(Out_, 1, 300));
      AssertContains(Out_, Blob, 'a request over 16 KB, from @file, reaches the tool');

      Code := Run('"' + Bin + '" __tool echo --args-file ' + F);
      AssertContains(Out_, Blob, '--args-file reads the same file');

      { UTF-16 LE with its BOM: Windows PowerShell 5.1's `>` }
      F := JoinPath(Dir, 'args-utf16.json');
      B := TEncoding.Unicode.GetBytes(UnicodeString('{"q":"wide ') + WideChar($2713) + UnicodeString('"}'));
      Bom[0] := $FF;
      Bom[1] := $FE;
      FS := TFileStream.Create(F, fmCreate);
      try
        FS.WriteBuffer(Bom, 2);
        FS.WriteBuffer(B[0], Length(B));
      finally
        FS.Free;
      end;
      Code := Run('"' + Bin + '" __tool echo @' + F);
      AssertHasBytes(Out_, 'wide ' + RawText([$E2, $9C, $93]), 'a UTF-16 file is read as text');

      { --args-stdin, as the PowerShell `tool` helper pipes it: text
        outside ASCII, under LC_ALL=C too, where stdout turned it to "?",
        and a byte order mark is skipped }
      Code := Run('printf ''%s'' ''{"q":"from stdin ' + Uni + '"}'' | "' + Bin + '" __tool echo --args-stdin', CLocale);
      AssertEqInt(Code, 0, '--args-stdin: exit 0: ' + Out_);
      AssertHasBytes(Out_, 'from stdin ' + Uni, '--args-stdin reads standard input as UTF-8');
      Code := Run('printf ''\357\273\277%s'' ''{"q":"bom"}'' | "' + Bin + '" __tool echo --args-stdin');
      AssertEqInt(Code, 0, '--args-stdin after a byte order mark: exit 0: ' + Out_);
      AssertContains(Out_, 'bom', '--args-stdin drops a byte order mark');

      (* '{\"q\":\"x\"}' with its backslashes: a single-quoted PowerShell
         string keeps them, and the `tool` helper pipes it as it is *)
      Code := Run('"' + Bin + '" __tool echo ''{\"q\":\"escaped\"}''');
      AssertEqInt(Code, 0, 'quotes escaped with backslashes: exit 0: ' + Out_);
      AssertContains(Out_, 'escaped', 'and read without them');
      Code := Run('printf ''%s'' ''{\"q\":\"piped\"}'' | "' + Bin + '" __tool echo --args-stdin');
      AssertEqInt(Code, 0, 'the same on standard input: exit 0: ' + Out_);
      AssertContains(Out_, 'piped', 'read without them too');

      (* what Windows made of '{\"limit\":2}' before *)
      Code := Run('"' + Bin + '" __tool echo ''{\limit\:2}''');
      AssertEqInt(Code, 2, 'JSON that does not parse exits 2');
      AssertContains(Out_, '@args.json', 'and says how else to pass it: ' + Out_);

      Code := Run('"' + Bin + '" __tool echo @' + JoinPath(Dir, 'no-such.json'));
      AssertEqInt(Code, 2, 'a missing @file exits 2');
      AssertContains(Out_, 'no arguments file', 'and names it: ' + Out_);
    finally
      Srv.Free;
    end;
  finally
    Env.Free;
    Reg.Free;
  end;
  WriteLn('  ok: `pasclaw __tool`: long lines both ways, @file / --args-file / --args-stdin, UTF-16, non-ASCII, the hint, no [info]');
  {$ELSE}
  WriteLn('  skipping __tool args test: POSIX-only harness');
  {$ENDIF}
end;

procedure TestDiscoverFailsWithoutEnvVar;
{ DiscoverRunningRPC reads PASCLAW_TOOL_RPC_INFO. The Makefile
  target doesn't set it, so a fresh test run sees an empty env var
  and bails with an actionable ErrMsg. If a contributor's shell
  has the var set from outside, we skip the assertion (rare; would
  only happen during interactive debugging). }
var
  P: Integer;
  Tok, Host, Err: string;
begin
  if GetEnvironmentVariable('PASCLAW_TOOL_RPC_INFO') <> '' then
  begin
    WriteLn('  skipping discover-no-env test: PASCLAW_TOOL_RPC_INFO is set');
    Exit;
  end;
  AssertTrue(not DiscoverRunningRPC(P, Tok, Host, Err),
             'discovery returns False with no env var set');
  AssertContains(Err, 'PASCLAW_TOOL_RPC_INFO',
                 'ErrMsg names the missing env var');
end;

begin
  TestStartWritesInfoStopRemovesIt;
  TestValidRequestRoundTrips;
  TestRefusedServerAnswersTheRefusal;
  TestBadTokenRejected;
  TestUnknownToolSurfaces;
  TestFailingToolErrorPropagates;
  TestTwoServersDispatchToTheirOwnRegistries;
  TestDiscoverFailsWithoutEnvVar;
  TestAdvertisedHostReachesTheServer;
  TestUnbindableBindIPFallsBackToLoopback;
  TestToolClientDialsTheAdvertisedHost;
  TestWindowsCommandLine;
  TestToolClientArgsAndLongLines;
  WriteLn('tool_rpc_tests: OK');
end.
