program mcp_server_tests;
(*
  Covers PasClaw.MCP.Server -- the inbound MCP server core that exposes
  a curated read-only slice of the tool registry as MCP tools, so
  external runtimes (Claude Desktop, Cursor, Codex CLI, any MCP host)
  consume PasClaw's memory_search / kb_search / session_search live.

  Strategy: build a TToolRegistry with two synthetic tools (one
  tcReadOnly, one tcMutating), feed JSON-RPC request lines through
  TMCPServerCore.HandleRequest, parse the response, assert shape +
  values. No network, no real MCP host.

  Pins contracts the protocol surface needs:
    - initialize round-trip carries serverInfo + tools capability
    - notifications/initialized produces no response (notification)
    - tools/list filters out tcMutating by default
    - tools/list includes tcMutating when AllowMutating=true
    - tools/call dispatches into the registry and returns the result
      in the MCP "content[]" shape
    - tools/call against a mutating tool with AllowMutating=false
      returns method-not-found (tool not exposed)
    - tools/call against an unknown name returns method-not-found
    - tool failures land as isError=true with content (not a
      JSON-RPC error), so hosts keep the session alive
    - unknown methods return -32601 method-not-found
    - malformed JSON returns -32700 parse error with id=null
    - explicit SetAllowList narrows the surface further
    - request id type round-trips: numeric in -> numeric out,
      string in -> string out, missing -> null in error responses
    - ask_agent: on by default (gateway.mcp_ask_agent defaults true and
      round-trips only when turned off), listed once the host offers it,
      hidden and not callable when turned off -- AllowMutating does not
      bring it back; listed with its inputSchema; a missing question, agent+session together and a bad
      session id are tool errors that never reach the host; the answer
      comes back as text with the session to continue; the session is
      always in the mcp- namespace; timeout_sec is clamped; the allow
      list still applies; a host failure is a tool error
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes,
  PasClaw.JSON,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.DB,        { Phase 3: db_* tools projected over MCP }
  PasClaw.Config,          { gateway.mcp_ask_agent -- ask_agent's default }
  PasClaw.MCP.Server;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Halt(1);
end;

procedure AssertTrue(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

procedure AssertEqStr(const Got, Want, Msg: string);
begin
  if Got <> Want then
    Fail_(Msg + ' (got "' + Copy(Got, 1, 200) + '", want "' +
          Copy(Want, 1, 200) + '")');
end;

function StripSpaces(const S: string): string;
var
  i, k: Integer;
begin
  SetLength(Result, Length(S));
  k := 0;
  for i := 1 to Length(S) do
    if S[i] <> ' ' then
    begin
      Inc(k);
      Result[k] := S[i];
    end;
  SetLength(Result, k);
end;

procedure AssertContains(const Haystack, Needle, Msg: string);
begin
  { Strip ASCII spaces from both sides so tests aren't tied to the
    JSON serialiser's choice of whitespace ("a" : 1 vs "a":1). }
  if Pos(StripSpaces(Needle), StripSpaces(Haystack)) <= 0 then
    Fail_(Msg + ' (needle "' + Needle + '" missing from "' +
          Copy(Haystack, 1, 300) + '")');
end;

procedure AssertNotContains(const Haystack, Needle, Msg: string);
begin
  if Pos(StripSpaces(Needle), StripSpaces(Haystack)) > 0 then
    Fail_(Msg + ' (needle "' + Needle + '" was present in "' +
          Copy(Haystack, 1, 300) + '")');
end;

function MemoryHandler(const ArgsJSON: string; out ErrMsg: string): string;
{ Fake memory_search: echoes back the q field so we can verify the
  registry got the right arguments. }
var
  Obj: TJsonObject;
  Q: string;
begin
  ErrMsg := '';
  Q := '';
  Obj := TJsonObject.Parse(ArgsJSON);
  if Obj <> nil then
  try
    Q := Obj.GetStr('q', '');
  finally
    Obj.Free;
  end;
  Result := 'mem-result for q=' + Q;
end;

function FailingHandler(const ArgsJSON: string; out ErrMsg: string): string;
begin
  Result  := '';
  ErrMsg  := 'simulated tool failure';
  if ArgsJSON = '' then ;
end;

function ShellHandler(const ArgsJSON: string; out ErrMsg: string): string;
{ Fake mutating tool to verify the gate skips it by default. }
begin
  ErrMsg := '';
  Result := 'shell-result';
  if ArgsJSON = '' then ;
end;

procedure RegisterFakeTools(Reg: TToolRegistry);
var
  T: TTool;
begin
  T := Default(TTool);
  T.Name        := 'memory_search';
  T.Description := 'search workspace memory';
  T.Schema      := '{"type":"object","properties":{"q":{"type":"string"}}}';
  T.Category    := tcReadOnly;
  T.Handler     := MemoryHandler;
  Reg.Register(T);

  T := Default(TTool);
  T.Name        := 'session_search';
  T.Description := 'search past sessions';
  T.Schema      := '{"type":"object"}';
  T.Category    := tcReadOnly;
  T.Handler     := MemoryHandler;
  Reg.Register(T);

  T := Default(TTool);
  T.Name        := 'shell';
  T.Description := 'run a shell command';
  T.Schema      := '{"type":"object"}';
  T.Category    := tcMutating;
  T.Handler     := ShellHandler;
  Reg.Register(T);

  T := Default(TTool);
  T.Name        := 'broken_search';
  T.Description := 'always fails';
  T.Schema      := '{"type":"object"}';
  T.Category    := tcReadOnly;
  T.Handler     := FailingHandler;
  Reg.Register(T);
end;

procedure TestInitializeRoundTrip;
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Req, Resp: string;
begin
  Reg := TToolRegistry.Create;
  try
    RegisterFakeTools(Reg);
    Srv := TMCPServerCore.Create(Reg, False, '1.2.3');
    try
      Req := '{"jsonrpc":"2.0","id":1,"method":"initialize",' +
             '"params":{"protocolVersion":"2024-11-05",' +
             '"capabilities":{},"clientInfo":{"name":"t","version":"0"}}}';
      Resp := Srv.HandleRequest(Req);
      AssertContains(Resp, '"id":1', 'numeric id echoed as number');
      AssertContains(Resp, 'serverInfo',     'serverInfo present');
      AssertContains(Resp, '"name":"pasclaw"', 'server name = pasclaw');
      AssertContains(Resp, '"version":"1.2.3"', 'server version surfaced');
      AssertContains(Resp, 'protocolVersion', 'protocolVersion in result');
      AssertContains(Resp, '"tools":{',      'tools capability advertised');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

procedure TestInitializedNotificationHasNoResponse;
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Resp: string;
begin
  Reg := TToolRegistry.Create;
  try
    RegisterFakeTools(Reg);
    Srv := TMCPServerCore.Create(Reg, False, '');
    try
      Resp := Srv.HandleRequest(
        '{"jsonrpc":"2.0","method":"notifications/initialized"}');
      AssertEqStr(Resp, '', 'notification produces empty response');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

procedure TestToolsListFiltersMutating;
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Resp: string;
begin
  Reg := TToolRegistry.Create;
  try
    RegisterFakeTools(Reg);
    Srv := TMCPServerCore.Create(Reg, False, '');
    try
      Resp := Srv.HandleRequest(
        '{"jsonrpc":"2.0","id":2,"method":"tools/list"}');
      AssertContains(Resp, '"name":"memory_search"', 'memory_search exposed');
      AssertContains(Resp, '"name":"session_search"', 'session_search exposed');
      AssertContains(Resp, '"name":"broken_search"',  'broken_search exposed');
      AssertNotContains(Resp, '"name":"shell"',
                        'mutating shell tool filtered out by default');
      AssertContains(Resp, '"inputSchema"', 'inputSchema present');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

procedure TestToolsListWithMutatingAllowed;
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Resp: string;
begin
  Reg := TToolRegistry.Create;
  try
    RegisterFakeTools(Reg);
    Srv := TMCPServerCore.Create(Reg, True, '');  { allow mutating }
    try
      Resp := Srv.HandleRequest(
        '{"jsonrpc":"2.0","id":2,"method":"tools/list"}');
      AssertContains(Resp, '"name":"shell"',
                      'shell tool exposed when allow_mutating');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

(* A standing agent's tool (the board, the agents) asks the operator
   before an ordinary caller uses it, and an MCP client has no operator to
   ask: it is not exposed, even with mutating tools allowed. *)
procedure TestAskOutsideAgentsNotExposed;
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  T: TTool;
  Resp: string;
begin
  Reg := TToolRegistry.Create;
  try
    RegisterFakeTools(Reg);
    T := Default(TTool);
    T.Name        := 'agent_board';
    T.Description := 'a standing agent''s tool';
    T.Schema      := '{"type":"object"}';
    T.Category    := tcMutating;
    T.Handler     := ShellHandler;
    Reg.RegisterAskOutsideAgents(T);
    Srv := TMCPServerCore.Create(Reg, True, '');
    try
      Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":2,"method":"tools/list"}');
      AssertTrue(Pos('"name":"agent_board"', Resp) = 0, 'not listed to an MCP client');
      Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":3,"method":"tools/call",' +
        '"params":{"name":"agent_board","arguments":{}}}');
      AssertContains(Resp, 'not exposed', 'nor callable by one');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

procedure TestToolsCallHappyPath;
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Resp: string;
begin
  Reg := TToolRegistry.Create;
  try
    RegisterFakeTools(Reg);
    Srv := TMCPServerCore.Create(Reg, False, '');
    try
      Resp := Srv.HandleRequest(
        '{"jsonrpc":"2.0","id":3,"method":"tools/call",' +
        '"params":{"name":"memory_search","arguments":{"q":"SCARS"}}}');
      AssertContains(Resp, '"id":3',         'id echoed');
      AssertContains(Resp, '"content"',      'MCP content[] shape');
      AssertContains(Resp, '"type":"text"',  'content type = text');
      AssertContains(Resp, 'mem-result for q=SCARS',
                      'tool output reached MCP response');
      AssertNotContains(Resp, '"isError":true', 'no isError on happy path');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

procedure TestToolsCallToolErrorLandsAsIsError;
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Resp: string;
begin
  Reg := TToolRegistry.Create;
  try
    RegisterFakeTools(Reg);
    Srv := TMCPServerCore.Create(Reg, False, '');
    try
      Resp := Srv.HandleRequest(
        '{"jsonrpc":"2.0","id":4,"method":"tools/call",' +
        '"params":{"name":"broken_search","arguments":{}}}');
      AssertContains(Resp, '"isError":true',
                      'tool failures land as isError=true');
      AssertContains(Resp, 'simulated tool failure',
                      'error text surfaced as content');
      AssertNotContains(Resp, '"error":', 'no JSON-RPC error wrapper');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

procedure TestToolsCallMutatingGateBlocks;
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Resp: string;
begin
  Reg := TToolRegistry.Create;
  try
    RegisterFakeTools(Reg);
    Srv := TMCPServerCore.Create(Reg, False, '');
    try
      Resp := Srv.HandleRequest(
        '{"jsonrpc":"2.0","id":5,"method":"tools/call",' +
        '"params":{"name":"shell","arguments":{}}}');
      AssertContains(Resp, '"error"',          'JSON-RPC error returned');
      AssertContains(Resp, '"code":-32601',    'method-not-found code');
      AssertContains(Resp, 'tool not exposed', 'message identifies the gate');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

procedure TestToolsCallUnknownToolErrors;
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Resp: string;
begin
  Reg := TToolRegistry.Create;
  try
    RegisterFakeTools(Reg);
    Srv := TMCPServerCore.Create(Reg, False, '');
    try
      Resp := Srv.HandleRequest(
        '{"jsonrpc":"2.0","id":6,"method":"tools/call",' +
        '"params":{"name":"no_such_tool","arguments":{}}}');
      AssertContains(Resp, '"code":-32601',
                      'unknown tool -> method-not-found');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

procedure TestUnknownMethodErrors;
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Resp: string;
begin
  Reg := TToolRegistry.Create;
  try
    RegisterFakeTools(Reg);
    Srv := TMCPServerCore.Create(Reg, False, '');
    try
      Resp := Srv.HandleRequest(
        '{"jsonrpc":"2.0","id":"r1","method":"resources/list"}');
      AssertContains(Resp, '"code":-32601',
                      'unimplemented method -> method-not-found');
      AssertContains(Resp, '"id":"r1"', 'string id round-trips');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

procedure TestParseErrorReturnsNullId;
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Resp: string;
begin
  Reg := TToolRegistry.Create;
  try
    Srv := TMCPServerCore.Create(Reg, False, '');
    try
      Resp := Srv.HandleRequest('{not json}');
      AssertContains(Resp, '"code":-32700', 'parse-error code');
      AssertContains(Resp, '"id":null',     'id=null on parse error');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

procedure TestAllowListNarrowsSurface;
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Resp: string;
  Only: array of string;
begin
  Reg := TToolRegistry.Create;
  try
    RegisterFakeTools(Reg);
    Srv := TMCPServerCore.Create(Reg, False, '');
    try
      SetLength(Only, 1);
      Only[0] := 'memory_search';
      Srv.SetAllowList(Only);
      Resp := Srv.HandleRequest(
        '{"jsonrpc":"2.0","id":7,"method":"tools/list"}');
      AssertContains(Resp,    '"name":"memory_search"', 'allowlist keeps memory_search');
      AssertNotContains(Resp, '"name":"session_search"',
                        'allowlist drops session_search');
      AssertNotContains(Resp, '"name":"broken_search"',
                        'allowlist drops broken_search');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

procedure TestIdNestedInParamsDoesNotConfuseEcho;
(* Defends the id extraction against ids buried inside params -- the
   outer id is what gets echoed back, regardless of any "id"-named
   fields in the nested argument blob. With the old string-scanner
   implementation a request with params arriving BEFORE the outer
   id could echo back the inner id (Pos hit it first). The
   parsed-object lookup picks the top-level "id" unambiguously. *)
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Resp: string;
begin
  Reg := TToolRegistry.Create;
  try
    Srv := TMCPServerCore.Create(Reg, False, '');
    try
      Resp := Srv.HandleRequest(
        '{"jsonrpc":"2.0","params":{"id":"inner"},"id":99,"method":"ping"}');
      AssertContains(Resp, '"id":99', 'outer numeric id wins over nested string id');
      AssertNotContains(Resp, '"id":"inner"',
                        'nested id never leaks into the echo');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

procedure TestPingRoundTrip;
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Resp: string;
begin
  Reg := TToolRegistry.Create;
  try
    Srv := TMCPServerCore.Create(Reg, False, '');
    try
      Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":8,"method":"ping"}');
      AssertContains(Resp, '"id":8',   'numeric id echoed');
      AssertContains(Resp, '"result"', 'ping returns a result');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

(* Phase 3: PasClaw as a database MCP server. With a "database" connection
   configured, the db_* read tools project through the server core (tcReadOnly
   auto-exposed), db_execute stays hidden until --allow-write, and a tools/call
   into db_query returns real rows -- the whole point of the projection. *)
procedure TestDatabaseToolsProjected;
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Resp, Err, DbPath: string;
begin
  DbPath := IncludeTrailingPathDelimiter(GetTempDir(False)) + 'pasclaw_mcp_db_test.db';
  if FileExists(DbPath) then DeleteFile(DbPath);
  { full-mode SQLite connection so we can seed; path JSON-escaped for Windows }
  SetDBConfigFromJSON('[{"name":"main","driver":"sqlite","database":"' +
    StringReplace(DbPath, '\', '\\', [rfReplaceAll]) + '","mode":"full"}]');
  Reg := TToolRegistry.Create;
  try
    RegisterDBTools(Reg);
    { seed a table + row directly through the registry (not via MCP) }
    Reg.RunTool('db_execute', '{"sql":"CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"}', Err);
    AssertEqStr(Err, '', 'seed: create table');
    Reg.RunTool('db_execute', '{"sql":"INSERT INTO t (id,name) VALUES (1,''alice'')"}', Err);
    AssertEqStr(Err, '', 'seed: insert row');

    { read-only server (default): db read tools exposed, db_execute hidden }
    Srv := TMCPServerCore.Create(Reg, False, '');
    try
      Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":1,"method":"tools/list"}');
      AssertContains(Resp, '"name":"db_query"',    'db_query projected over MCP');
      AssertContains(Resp, '"name":"db_tables"',   'db_tables projected');
      AssertContains(Resp, '"name":"db_describe"', 'db_describe projected');
      AssertContains(Resp, '"name":"db_info"',     'db_info projected');
      AssertNotContains(Resp, '"name":"db_execute"',
                        'db_execute hidden without --allow-write');

      { a tools/call into db_query returns the real row }
      Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":2,"method":"tools/call",' +
        '"params":{"name":"db_query","arguments":{"sql":"SELECT name FROM t WHERE id=1"}}}');
      AssertContains(Resp, 'alice', 'db_query over MCP returns the row');
      AssertNotContains(Resp, '"isError":true', 'db_query happy path is not an error');
    finally
      Srv.Free;
    end;

    { --allow-write: db_execute now exposed (still mode-gated inside the tool) }
    Srv := TMCPServerCore.Create(Reg, True, '');
    try
      Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":3,"method":"tools/list"}');
      AssertContains(Resp, '"name":"db_execute"', 'db_execute exposed under --allow-write');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
    SetDBConfigFromJSON('');   { reset the process-global connection set }
    if FileExists(DbPath) then DeleteFile(DbPath);
  end;
end;

(* MCP 2026-07-28 stateless era: server/discover, per-request _meta version
   gate, and modern calls working with no initialize handshake. *)
procedure TestStatelessDiscoverAndVersionGate;
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Resp: string;
  HttpStatus: Integer;
begin
  Reg := TToolRegistry.Create;
  try
    RegisterFakeTools(Reg);
    Srv := TMCPServerCore.Create(Reg, False, '9.9.9');
    try
      { server/discover: DiscoverResult shape }
      Resp := Srv.HandleRequest(
        '{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{"_meta":{' +
        '"io.modelcontextprotocol/protocolVersion":"2026-07-28",' +
        '"io.modelcontextprotocol/clientInfo":{"name":"t","version":"0"}}}}');
      AssertContains(Resp, '"resultType":"complete"', 'discover: resultType complete');
      AssertContains(Resp, '2026-07-28', 'discover: modern version listed');
      AssertContains(Resp, '2024-11-05', 'discover: legacy version listed (dual-era)');
      AssertContains(Resp, 'supportedVersions', 'discover: supportedVersions present');
      AssertContains(Resp, 'io.modelcontextprotocol/serverInfo', 'discover: serverInfo meta key');
      AssertContains(Resp, '"name":"pasclaw"', 'discover: server name');
      AssertContains(Resp, '"version":"9.9.9"', 'discover: server version');
      AssertContains(Resp, '"tools":{', 'discover: tools capability');
      AssertContains(Resp, '"ttlMs":0', 'discover: ttlMs cache directive');
      AssertContains(Resp, '"cacheScope":"private"', 'discover: cacheScope directive');

      { modern tools/list with per-request _meta and NO initialize first --
        result carries the modern schema fields }
      Resp := Srv.HandleRequest(
        '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{"_meta":{' +
        '"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}');
      AssertContains(Resp, '"name":"memory_search"', 'stateless: tools/list works sans handshake');
      AssertContains(Resp, '"resultType":"complete"', 'stateless: modern list has resultType');
      AssertContains(Resp, '"ttlMs":0', 'stateless: modern list has ttlMs');
      AssertContains(Resp, '"cacheScope":"private"', 'stateless: modern list has cacheScope');

      { modern tools/call result carries resultType too }
      Resp := Srv.HandleRequest(
        '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{' +
        '"name":"memory_search","arguments":{"q":"x"},"_meta":{' +
        '"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}');
      AssertContains(Resp, 'mem-result for q=x', 'stateless: modern call dispatches');
      AssertContains(Resp, '"resultType":"complete"', 'stateless: modern call has resultType');

      { unsupported declared version -> -32022 with supported+requested,
        and the HTTP-binding status hint is 400 }
      Resp := Srv.HandleRequest(
        '{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{"_meta":{' +
        '"io.modelcontextprotocol/protocolVersion":"1900-01-01"}}}', HttpStatus);
      AssertContains(Resp, '-32022', 'version gate: UnsupportedProtocolVersionError code');
      AssertContains(Resp, '"supported"', 'version gate: supported list present');
      AssertContains(Resp, '"requested":"1900-01-01"', 'version gate: requested echoed');
      AssertTrue(HttpStatus = 400, 'version gate: HTTP status hint is 400');

      { no _meta version at all -> legacy era, still served, status 200,
        and NO modern-only fields leak into the legacy shape }
      Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":4,"method":"tools/list"}', HttpStatus);
      AssertContains(Resp, '"name":"memory_search"', 'legacy era: bare tools/list still works');
      AssertNotContains(Resp, 'resultType', 'legacy era: no modern fields in legacy list');
      AssertTrue(HttpStatus = 200, 'legacy era: HTTP status hint stays 200');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

{ ---- ask_agent ---- }

type
  { Stands in for the gateway: records what the core handed it, answers
    from the question, or fails when told to. }
  TFakeAskHost = class
  public
    Calls:    Integer;
    Last:     TMCPAskAgentRequest;
    FailWith: string;
    function Ask(const Req: TMCPAskAgentRequest; out Answer, Err: string): Boolean;
  end;

function TFakeAskHost.Ask(const Req: TMCPAskAgentRequest;
  out Answer, Err: string): Boolean;
begin
  Inc(Calls);
  Last := Req;
  Answer := '';
  Err := '';
  if FailWith <> '' then
  begin
    Err := FailWith;
    Exit(False);
  end;
  Answer := 'agent says: ' + Req.Question;
  Result := True;
end;

function AskCall(Srv: TMCPServerCore; const ArgsJSON: string): string;
begin
  Result := Srv.HandleRequest('{"jsonrpc":"2.0","id":41,"method":"tools/call",' +
    '"params":{"name":"ask_agent","arguments":' + ArgsJSON + '}}');
end;

(* On by default: the gateway commands want it unless gateway.mcp_ask_agent
   says false (the default is true, and only "false" is ever written back),
   and a core whose host offers it lists it. Turned off -- the host offers
   nothing -- it is neither listed nor callable, and AllowMutating, the other
   opt-in, does not bring it back: the two are separate grants. *)
procedure TestAskAgentOnByDefaultOffWhenTurnedOff;
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Host: TFakeAskHost;
  Cfg: TConfig;
  Resp: string;
  Mut: Boolean;
begin
  Cfg := TConfig.Create;
  try
    AssertTrue(Cfg.Gateway.MCPAskAgent, 'gateway.mcp_ask_agent defaults to on');
    AssertNotContains(Cfg.ToJSON, 'mcp_ask_agent', 'the default is not written out');
    Cfg.FromJSON('{"gateway":{"mcp_ask_agent":false}}');
    AssertTrue(not Cfg.Gateway.MCPAskAgent, 'gateway.mcp_ask_agent=false turns it off');
    AssertContains(Cfg.ToJSON, '"mcp_ask_agent":false', 'and "off" survives a save');
  finally
    Cfg.Free;
  end;

  Reg := TToolRegistry.Create;
  Host := TFakeAskHost.Create;
  try
    RegisterFakeTools(Reg);
    for Mut := False to True do
    begin
      Srv := TMCPServerCore.Create(Reg, Mut, '');
      try
        Srv.SetAskAgent(Host.Ask);   { what the gateway does by default }
        Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":1,"method":"tools/list"}');
        AssertContains(Resp, '"name":"ask_agent"', 'ask_agent listed when on');
        Srv.SetAskAgent(nil);        { --no-mcp-ask-agent }
        Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":1,"method":"tools/list"}');
        AssertContains(Resp, '"name":"memory_search"', 'the read tools are listed');
        AssertNotContains(Resp, 'ask_agent', 'ask_agent not listed when turned off');
        Resp := AskCall(Srv, '{"question":"hi"}');
        AssertContains(Resp, '"code":-32601', 'ask_agent not callable when turned off');
        AssertContains(Resp, 'tool not exposed: ask_agent', 'the gate names the tool');
      finally
        Srv.Free;
      end;
    end;
    AssertTrue(Host.Calls = 0, 'no call reached the host');
  finally
    Host.Free;
    Reg.Free;
  end;
end;

procedure TestAskAgentListedWhenOffered;
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Host: TFakeAskHost;
  Resp: string;
begin
  Reg := TToolRegistry.Create;
  Host := TFakeAskHost.Create;
  try
    RegisterFakeTools(Reg);
    Srv := TMCPServerCore.Create(Reg, False, '');
    try
      Srv.SetAskAgent(Host.Ask);
      Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":1,"method":"tools/list"}');
      AssertContains(Resp, '"name":"ask_agent"', 'ask_agent listed once offered');
      AssertContains(Resp, '"inputSchema":{"type":"object"', 'with an object inputSchema');
      AssertContains(Resp, '"question":{"type":"string"', 'question is a string property');
      AssertContains(Resp, '"timeout_sec":{"type":"integer"', 'timeout_sec is an integer property');
      AssertContains(Resp, '"agent":{"type":"string"', 'agent is a string property');
      AssertContains(Resp, '"session":{"type":"string"', 'session is a string property');
      AssertContains(Resp, '"required":["question"]', 'question is required');
      AssertContains(Resp, '"name":"memory_search"', 'the read tools are still listed');
      AssertNotContains(Resp, '"name":"shell"',
                        'offering ask_agent does not expose the mutating tools');
      AssertTrue(Host.Calls = 0, 'listing does not call the host');
    finally
      Srv.Free;
    end;
  finally
    Host.Free;
    Reg.Free;
  end;
end;

procedure TestAskAgentBadArgumentsAreToolErrors;
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Host: TFakeAskHost;
  Resp: string;
begin
  Reg := TToolRegistry.Create;
  Host := TFakeAskHost.Create;
  try
    Srv := TMCPServerCore.Create(Reg, False, '');
    try
      Srv.SetAskAgent(Host.Ask);
      Resp := AskCall(Srv, '{}');
      AssertContains(Resp, '"isError":true', 'missing question -> isError');
      AssertContains(Resp, '\"question\" is required', 'the error names the argument');
      AssertNotContains(Resp, '"error":', 'a tool error, not a JSON-RPC error');
      AssertContains(Resp, '"id":41', 'the call''s id is echoed');

      Resp := AskCall(Srv, '{"question":"   "}');
      AssertContains(Resp, '"isError":true', 'a blank question is a missing one');

      Resp := AskCall(Srv, '{"question":"q","agent":"helper","session":"s1"}');
      AssertContains(Resp, '"isError":true', 'agent and session together -> isError');
      AssertContains(Resp, 'not both', 'the error says why');

      Resp := AskCall(Srv, '{"question":"q","session":"../etc/passwd"}');
      AssertContains(Resp, '"isError":true', 'a path in session -> isError');
      Resp := AskCall(Srv, '{"question":"q","session":"a.log"}');
      AssertContains(Resp, '"isError":true', 'no dots: no .log/.orig sibling either');

      AssertTrue(Host.Calls = 0, 'no bad call reached the host');
    finally
      Srv.Free;
    end;
  finally
    Host.Free;
    Reg.Free;
  end;
end;

procedure TestAskAgentAnswersAndNamesItsSession;
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Host: TFakeAskHost;
  Resp, First: string;
begin
  Reg := TToolRegistry.Create;
  Host := TFakeAskHost.Create;
  try
    Srv := TMCPServerCore.Create(Reg, False, '');
    try
      Srv.SetAskAgent(Host.Ask);
      Resp := AskCall(Srv, '{"question":"what is the codeword?"}');
      AssertTrue(Host.Calls = 1, 'the host ran one turn');
      AssertEqStr(Host.Last.Question, 'what is the codeword?', 'the question reached the host');
      AssertEqStr(Host.Last.Agent, '', 'no agent asked for');
      AssertContains(Resp, 'agent says: what is the codeword?', 'the answer is the result text');
      AssertNotContains(Resp, '"isError"', 'an answer is not an error');
      AssertTrue(Copy(Host.Last.Session, 1, 4) = 'mcp-', 'a new conversation in the mcp- namespace');
      AssertContains(Resp, 'session: ' + Host.Last.Session, 'the result names the session');
      AssertTrue(Host.Last.TimeoutSec = MCPAskAgentDefaultTimeoutSec, 'default timeout');
      First := Host.Last.Session;

      AskCall(Srv, '{"question":"again"}');
      AssertTrue(Host.Last.Session <> First, 'each new call gets its own conversation');

      AskCall(Srv, '{"question":"q","session":"proj-1"}');
      AssertEqStr(Host.Last.Session, 'mcp-proj-1', 'a named session is put in the namespace');
      AskCall(Srv, '{"question":"q","session":"' + First + '"}');
      AssertEqStr(Host.Last.Session, First, 'an id an answer named comes back unchanged');

      AskCall(Srv, '{"question":"q","timeout_sec":99999}');
      AssertTrue(Host.Last.TimeoutSec = MCPAskAgentMaxTimeoutSec, 'timeout clamped to the maximum');
      AskCall(Srv, '{"question":"q","timeout_sec":7}');
      AssertTrue(Host.Last.TimeoutSec = 7, 'a timeout in range is kept');
      AskCall(Srv, '{"question":"q","timeout_sec":-3}');
      AssertTrue(Host.Last.TimeoutSec = MCPAskAgentDefaultTimeoutSec, 'a bad timeout -> the default');

      { A standing agent answers in its own conversation: no session. }
      Resp := AskCall(Srv, '{"question":"status?","agent":"helper"}');
      AssertEqStr(Host.Last.Agent, 'helper', 'the agent name reached the host');
      AssertEqStr(Host.Last.Session, '', 'no mcp- session for a standing agent');
      AssertContains(Resp, 'agent says: status?', 'its answer is the result text');
      AssertNotContains(Resp, 'session:', 'and no session to hand back');

      { Modern (2026-07-28) call results carry resultType. }
      Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":42,"method":"tools/call",' +
        '"params":{"name":"ask_agent","arguments":{"question":"m"},"_meta":{' +
        '"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}');
      AssertContains(Resp, 'agent says: m', 'modern call answers');
      AssertContains(Resp, '"resultType":"complete"', 'modern call has resultType');

      Host.FailWith := 'no provider configured';
      Resp := AskCall(Srv, '{"question":"q"}');
      AssertContains(Resp, '"isError":true', 'a host failure is a tool error');
      AssertContains(Resp, 'no provider configured', 'with the host''s reason');
    finally
      Srv.Free;
    end;
  finally
    Host.Free;
    Reg.Free;
  end;
end;

procedure TestAskAgentHonoursAllowList;
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Host: TFakeAskHost;
  Resp: string;
begin
  Reg := TToolRegistry.Create;
  Host := TFakeAskHost.Create;
  try
    RegisterFakeTools(Reg);
    Srv := TMCPServerCore.Create(Reg, False, '');
    try
      Srv.SetAskAgent(Host.Ask);
      Srv.SetAllowList(['memory_search']);
      Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":1,"method":"tools/list"}');
      AssertNotContains(Resp, 'ask_agent', 'an allow list without it hides ask_agent');
      Resp := AskCall(Srv, '{"question":"q"}');
      AssertContains(Resp, 'tool not exposed', 'and refuses the call');
      AssertTrue(Host.Calls = 0, 'without reaching the host');

      Srv.SetAllowList(['ask_agent']);
      Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":2,"method":"tools/list"}');
      AssertContains(Resp, '"name":"ask_agent"', 'an allow list naming it keeps it');
      AssertNotContains(Resp, '"name":"memory_search"', 'and only it');
    finally
      Srv.Free;
    end;
  finally
    Host.Free;
    Reg.Free;
  end;
end;

procedure TestNotExposedSaysWhy;
{ The refusal keeps its -32601 and "tool not exposed: <name>" and says why,
  with the reason in error.data for a client to act on. }
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  T: TTool;
  Resp: string;
begin
  Reg := TToolRegistry.Create;
  try
    RegisterFakeTools(Reg);
    T := Default(TTool);
    T.Name := 'agent_board'; T.Description := 'x'; T.Schema := '{"type":"object"}';
    T.Category := tcReadOnly; T.Handler := ShellHandler;
    Reg.RegisterAskOutsideAgents(T);
    Srv := TMCPServerCore.Create(Reg, False, '');
    try
      Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":5,"method":"tools/call",' +
        '"params":{"name":"shell","arguments":{}}}');
      AssertContains(Resp, '"code":-32601', 'not read-only: -32601 as before');
      AssertContains(Resp, 'tool not exposed: shell (it is not read-only', 'not read-only: the message says why');
      AssertContains(Resp, '--mcp-allow-write', 'not read-only: and names the switch');
      AssertContains(Resp, '"reason":"not_read_only"', 'not read-only: error.data.reason');
      AssertContains(Resp, '"tool":"shell"', 'not read-only: error.data.tool');
      Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":6,"method":"tools/call",' +
        '"params":{"name":"no_such_tool","arguments":{}}}');
      AssertContains(Resp, '"reason":"unknown"', 'unknown: its reason');
      AssertContains(Resp, 'tool not exposed: no_such_tool (no tool of that name)', 'unknown: its message');
      Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":7,"method":"tools/call",' +
        '"params":{"name":"agent_board","arguments":{}}}');
      AssertContains(Resp, '"reason":"needs_operator"', 'a standing agent''s tool: its reason');
      Srv.SetAllowList(['kb_search']);
      Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":8,"method":"tools/call",' +
        '"params":{"name":"memory_search","arguments":{}}}');
      AssertContains(Resp, '"reason":"not_listed"', 'allow-list: its reason');
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
end;

var
  GRawCalls: Integer = 0;
  GRawResult: string = '';
  GRawErr: string = '';

{ A stand-in for the bridge: answers for "srv__blocks" only. }
function FakeRawCall(const T: TTool; const ArgsJSON: string;
  out ResultJSON, ErrMsg: string): Boolean;
begin
  ResultJSON := '';
  ErrMsg := '';
  Result := T.Name = 'srv__blocks';
  if not Result then Exit;
  Inc(GRawCalls);
  ResultJSON := GRawResult;
  ErrMsg := GRawErr;
  if ArgsJSON = '' then ;
end;

function NeverHandler(const ArgsJSON: string; out ErrMsg: string): string;
begin
  ErrMsg := '';
  Result := 'RunTool ran (it should not have)';
  if ArgsJSON = '' then ;
end;

procedure TestRawResultPassedOn;
{ Another MCP server's tool: its own result object comes back whole --
  every block, structuredContent, isError -- not RunTool's text. }
const
  RAW = '{"content":[{"type":"text","text":"Found 2"},' +
        '{"type":"image","data":"iVBORw0KGgo=","mimeType":"image/png"},' +
        '{"type":"resource","resource":{"uri":"file:///notes.txt","mimeType":"text/plain","text":"the notes"}},' +
        '{"type":"resource_link","uri":"https://example.com/item/1","name":"item 1"}],' +
        '"structuredContent":{"count":2},"isError":true}';
var
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  T: TTool;
  Resp: string;
begin
  Reg := TToolRegistry.Create;
  MCPRawToolCall := FakeRawCall;
  try
    RegisterFakeTools(Reg);
    T := Default(TTool);
    T.Name := 'srv__blocks'; T.Description := 'x'; T.Schema := '{"type":"object"}';
    T.Category := tcMutating; T.Handler := NeverHandler;
    Reg.Register(T);
    Srv := TMCPServerCore.Create(Reg, True, '');
    try
      GRawResult := RAW; GRawErr := 'the tool said so';
      Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":9,"method":"tools/call",' +
        '"params":{"name":"srv__blocks","arguments":{"q":1}}}');
      AssertTrue(GRawCalls = 1, 'raw: called once');
      AssertNotContains(Resp, 'RunTool ran', 'raw: not through RunTool');
      AssertContains(Resp, '"result":' + RAW, 'raw: the server''s result, whole and in order');
      AssertNotContains(Resp, '"resultType"', 'raw: a legacy caller gets no resultType');
      { the modern era adds its resultType, keeps the rest }
      Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":10,"method":"tools/call",' +
        '"params":{"name":"srv__blocks","arguments":{},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}');
      AssertContains(Resp, '"resultType":"complete"', 'raw modern: resultType added');
      AssertContains(Resp, '"structuredContent"', 'raw modern: structuredContent kept');
      { a failure with no result: a tool error, as before }
      GRawResult := ''; GRawErr := 'mcp[srv] unreachable: down';
      Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":11,"method":"tools/call",' +
        '"params":{"name":"srv__blocks","arguments":{}}}');
      AssertContains(Resp, '"isError":true', 'raw failed: isError');
      AssertContains(Resp, '[error] mcp[srv] unreachable: down', 'raw failed: its message');
      { a huge image is left out with a note }
      GRawResult := '{"content":[{"type":"image","data":"' +
        StringOfChar('A', 4 * 1024 * 1024 + 8) + '","mimeType":"image/png"}]}';
      GRawErr := '';
      Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":12,"method":"tools/call",' +
        '"params":{"name":"srv__blocks","arguments":{}}}');
      AssertTrue(Length(Resp) < 4096, 'raw huge: the data is not passed on');
      AssertContains(Resp, 'left out: larger than the 3.0 MB this route passes on for one block', 'raw huge: a note says why');
      { any other tool still runs through the registry }
      Resp := Srv.HandleRequest('{"jsonrpc":"2.0","id":13,"method":"tools/call",' +
        '"params":{"name":"memory_search","arguments":{"q":"x"}}}');
      AssertContains(Resp, 'mem-result for q=x', 'other tools: RunTool as before');
    finally
      Srv.Free;
    end;
  finally
    MCPRawToolCall := nil;
    Reg.Free;
  end;
end;

begin
  TestInitializeRoundTrip;                  WriteLn('  ok: initialize');
  TestInitializedNotificationHasNoResponse; WriteLn('  ok: initialized notification (no response)');
  TestToolsListFiltersMutating;             WriteLn('  ok: tools/list filters mutating');
  TestToolsListWithMutatingAllowed;         WriteLn('  ok: tools/list with mutating allowed');
  TestAskOutsideAgentsNotExposed;           WriteLn('  ok: a standing agent''s tool is not exposed');
  TestToolsCallHappyPath;                   WriteLn('  ok: tools/call happy path');
  TestToolsCallToolErrorLandsAsIsError;     WriteLn('  ok: tools/call tool-error -> isError');
  TestToolsCallMutatingGateBlocks;          WriteLn('  ok: tools/call mutating gate blocks');
  TestToolsCallUnknownToolErrors;           WriteLn('  ok: tools/call unknown tool errors');
  TestUnknownMethodErrors;                  WriteLn('  ok: unknown method errors');
  TestParseErrorReturnsNullId;              WriteLn('  ok: parse error returns id=null');
  TestAllowListNarrowsSurface;              WriteLn('  ok: allowlist narrows surface');
  TestIdNestedInParamsDoesNotConfuseEcho;   WriteLn('  ok: id-in-params does not leak into echo');
  TestPingRoundTrip;                        WriteLn('  ok: ping round-trip');
  TestDatabaseToolsProjected;               WriteLn('  ok: db_* tools projected over MCP');
  TestStatelessDiscoverAndVersionGate;      WriteLn('  ok: 2026-07-28 stateless (discover + version gate)');
  TestAskAgentOnByDefaultOffWhenTurnedOff;  WriteLn('  ok: ask_agent on by default, hidden when turned off (AllowMutating does not bring it back)');
  TestAskAgentListedWhenOffered;            WriteLn('  ok: ask_agent listed with its inputSchema once offered');
  TestAskAgentBadArgumentsAreToolErrors;    WriteLn('  ok: ask_agent bad arguments are tool errors');
  TestAskAgentAnswersAndNamesItsSession;    WriteLn('  ok: ask_agent answers, names its mcp- session, clamps timeout');
  TestAskAgentHonoursAllowList;             WriteLn('  ok: ask_agent honours the allow list');
  TestNotExposedSaysWhy;                    WriteLn('  ok: a refusal says why (error.data.reason)');
  TestRawResultPassedOn;                    WriteLn('  ok: another MCP server''s result passed on whole');
  WriteLn('PASS');
end.
