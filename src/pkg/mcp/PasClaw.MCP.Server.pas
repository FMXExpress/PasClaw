(*
  PasClaw.MCP.Server - inbound MCP server core: dispatches JSON-RPC 2.0
  requests against a curated read-only slice of the tool registry so
  external runtimes (Claude Desktop, Cursor, Codex CLI, any MCP host)
  can consume PasClaw's memory_search / kb_search / session_search /
  SCARS live, against the SAME corpus the local CLI sees. Completes
  the "source of truth" story the static export commands started.

  This unit is TRANSPORT-AGNOSTIC: HandleRequest takes a single
  JSON-RPC request line and returns the response line. The HTTP route
  in PasClaw.Gateway.Server and the stdio loop in PasClaw.Cmd.MCP
  both call into it -- one source of truth for the protocol, two
  transports.

  Tool surface (read-only by default):

    - memory_search / memory_get / memory_fetch    : workspace/memory
                                                     (incl. SCARS.md)
    - kb_search / kb_get                           : knowledgebase corpus
    - session_search                               : past sessions
    - any other tcReadOnly tool registered in the parent registry

  Operators who want write tools exposed pass AllowMutating := True at
  Create. Off by default because letting a foreign MCP host call
  fs_write / shell on the operator's box is exactly the bad outcome
  the sandbox layer exists to prevent.

  ask_agent (SetAskAgent; the gateway commands offer it by default) is the
  one tool that is not a registry read: it asks PasClaw's agent a question
  and returns the agent's final answer, after a full turn with the agent's
  own tools, memory, workspace and AGENTS.md rules. See SetAskAgent for why
  it has its own switch.

  Implements just enough of the MCP spec for the read-corpus case, serving
  BOTH protocol eras from one dispatcher (the core was per-request stateless
  from day one, so the 2026-07-28 "stateless" revision mostly named what we
  already did):

    modern (2026-07-28, per-request _meta, no handshake):
    - server/discover             -> supportedVersions + capabilities + serverInfo
    - a declared _meta protocol version we don't serve gets
      UnsupportedProtocolVersionError (-32022) with the supported list
    legacy (2024-11-05, initialize handshake):
    - initialize                  -> serverInfo + capabilities
    - notifications/initialized   -> ack (no response, void)
    both eras:
    - ping                        -> {}
    - tools/list                  -> tool descriptors
    - tools/call                  -> dispatch via TToolRegistry

  resources/* and prompts/* are not advertised; a future revision can
  fold skills in as MCP prompts (a better fit than as tools, since a
  skill on its own without the parent LLM isn't directly callable).
*)
unit PasClaw.MCP.Server;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

uses
  SysUtils, Classes,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry;

const
  MCPServerProtocolVersion = '2024-11-05';   { legacy (initialize handshake) }
  MCPServerProtocolModern  = '2026-07-28';   { stateless (per-request _meta) }
  MCPServerName            = 'pasclaw';

  { ask_agent: the tool's name, how long a call waits by default and at
    most (seconds), and the namespace its conversations live in. }
  MCPAskAgentToolName      = 'ask_agent';
  MCPAskAgentDefaultTimeoutSec = 120;
  MCPAskAgentMaxTimeoutSec     = 600;
  MCPAskAgentSessionPrefix = 'mcp-';

type
  (* One ask_agent call, validated, as the host that runs the turn gets it.

     Agent    '' = PasClaw's default agent; otherwise a standing agent's name
              from the roster, which answers in its own conversation.
     Session  the conversation to run in when Agent is '': always a safe id
              in the MCPAskAgentSessionPrefix namespace -- a new one when the
              caller named none -- and '' when Agent is set.
     TimeoutSec  1..MCPAskAgentMaxTimeoutSec. The host must return within
              it, whatever the turn is doing. *)
  TMCPAskAgentRequest = record
    Question:   string;
    Agent:      string;
    Session:    string;
    TimeoutSec: Integer;
  end;

  (* The host side of ask_agent: run the turn, hand back its final answer
     (True), or say why there is none (False, Err). Called on the request's
     own thread; must never block past Req.TimeoutSec. *)
  TMCPAskAgentFn = function(const Req: TMCPAskAgentRequest;
                            out Answer, Err: string): Boolean of object;

  (* A registry tool that is another MCP server's (the bridge's server__tool),
     called for that server's own tools/call result. True when T is such a
     tool: ResultJSON is then the server's `result` object as it came
     (every content block, structuredContent, isError), or '' with ErrMsg
     when the call failed before there was one (the server unreachable, a
     JSON-RPC error). False: T is not one, and is run as a registry tool.
     Installed by PasClaw.MCP.Bridge (MCPRawToolCall below); a process
     without the bridge has none. *)
  TMCPRawToolCallFn = function(const T: TTool; const ArgsJSON: string;
    out ResultJSON, ErrMsg: string): Boolean;

  TMCPServerCore = class
  private
    FRegistry:      TToolRegistry;
    FAllowMutating: Boolean;
    FAllowList:     array of string;  { empty = "all tcReadOnly tools" }
    FVersion:       string;
    FAskAgent:      TMCPAskAgentFn;   { nil = ask_agent not offered }
    function IsExposed(const Name: string): Boolean;
    function NotExposedResponse(const Id, ToolName: string): string;
    function AskAgentExposed: Boolean;
    function HandleAskAgent(const ArgsJSON, Id: string; Modern: Boolean): string;
    function ToolResultResponse(const Id: string; const Texts: array of string;
                                IsError, Modern: Boolean): string;
    function HandleInitialize(const Params, Id: string): string;
    function HandleDiscover(const Id: string): string;
    function HandleToolsList(const Id: string; Modern: Boolean): string;
    function HandleToolsCall(const Params, Id: string; Modern: Boolean): string;
    function HandlePing(const Id: string): string;
    function ErrorResponse(const Id: string; Code: Integer;
                            const Message: string): string;
    function ErrorResponseData(const Id: string; Code: Integer;
                                const Message, DataJSON: string): string;
    function SuccessResponse(const Id, ResultJSON: string): string;
  public
    constructor Create(ARegistry: TToolRegistry; AAllowMutating: Boolean;
                       const AVersion: string);
    destructor Destroy; override;

    { Restrict exposure to a specific name list (in addition to the
      mutating gate). Empty array = "no name filter, expose whatever
      passes the mutating gate". Set this when the operator wants to
      narrow the MCP surface to e.g. just memory_search + kb_search. }
    procedure SetAllowList(const Names: array of string);

    (* Offer ask_agent, answered by Fn. nil takes it away; a core nobody
       calls this on (an embedder's) has none.

       Its own switch, not AllowMutating. `pasclaw gateway` and `pasclaw
       serve` turn it on by default, on every listener that serves /mcp;
       `--no-mcp-ask-agent`, or gateway.mcp_ask_agent=false in
       config.json, turns it off. Why on by default is safe:

       - It needs no protection of its own. The turn it starts can write
         files, run commands and send messages -- whatever the agent's
         tools do -- but that is exactly what /v1/chat/completions already
         reaches on the same listener, behind the same gate. Whoever can
         call /mcp can already run that turn there. The boundary is the
         gateway's, and it applies to every route alike: a token, or a
         loopback bind. A gateway with neither on a network address is
         open to its network already, and its startup line says so.
       - It is not the same grant as AllowMutating. AllowMutating hands the
         MCP host the raw write tools to call directly, past the agent;
         ask_agent hands it a question to the agent, whose turn still goes
         through the operator's permission rules, sandbox, plan/space modes
         and checkpoints exactly as a chat turn does. That difference is
         why one is on by default and the other stays opt-in, and why
         turning ask_agent on never lists the raw write tools.

       The SetAllowList filter still applies: with a name list set,
       ask_agent is offered only when the list names it. *)
    procedure SetAskAgent(Fn: TMCPAskAgentFn);

    { HandleRequest:
        ALine -- one JSON-RPC request line (newline-stripped).
        Returns the response line ('' for notifications which by spec
        get no response).
      Idempotent + thread-safe (TToolRegistry handles its own locking).
      Never raises; all errors land as JSON-RPC error responses. }
    function HandleRequest(const ALine: string): string; overload;
    { Transport-aware variant: HttpStatus is the HTTP status an HTTP binding
      should send with the response -- 400 for UnsupportedProtocolVersionError
      (per the 2026-07-28 Streamable HTTP rules), 200 otherwise. The stdio
      loop uses the plain overload and ignores it. }
    function HandleRequest(const ALine: string;
                           out HttpStatus: Integer): string; overload;

    property AllowMutating: Boolean read FAllowMutating;
  end;

(* The session an ask_agent call runs in, from the caller's "session"
   argument. '' -> a new id. Anything else is put in the
   MCPAskAgentSessionPrefix namespace (left as is when it already carries
   the prefix, so an id an earlier answer named comes back unchanged).

   The namespace is the point: an MCP host can continue its own
   conversations but cannot write a turn into the operator's chats or a
   standing agent's conversation by naming their ids. False with Err for
   an id that is not [A-Za-z0-9_-], or too long. Exposed for tests. *)
function MCPAskAgentSessionId(const Requested: string;
                              out Id, Err: string): Boolean;

(* ask_agent's inputSchema, as served by tools/list. Exposed for tests. *)
function MCPAskAgentSchema: string;

var
  { See TMCPRawToolCallFn. Set by PasClaw.MCP.Bridge's initialization. }
  MCPRawToolCall: TMCPRawToolCallFn = nil;

implementation

uses
  PasClaw.JSON,
  PasClaw.Logger,
  PasClaw.MCP.Result;   { CapToolResultBlobs }

const
  AskAgentDescription =
    'Ask PasClaw''s agent a question and get its final answer back. Unlike ' +
    'the other tools here this runs a full agent turn: the agent may use its ' +
    'own tools -- including ones that write files or run commands, under ' +
    'PasClaw''s permission rules -- along with its memory, workspace and ' +
    'AGENTS.md rules. A call starts a new conversation and names its session ' +
    'in the result; pass that as "session" to continue it. "agent" asks a ' +
    'standing agent from PasClaw''s roster instead, in its own conversation.';

var
  GAskSessionSeq: Integer = 0;

function MCPAskAgentSchema: string;
begin
  Result :=
    '{"type":"object","properties":{' +
      '"question":{"type":"string","description":' +
        '"What to ask. The agent''s final answer is returned as text."},' +
      '"agent":{"type":"string","description":' +
        '"Optional: the name of a standing agent from PasClaw''s roster to ask ' +
        'instead of the default agent. It answers with its own role, in its own ' +
        'conversation. Not together with session."},' +
      '"session":{"type":"string","description":' +
        '"Optional: continue an earlier ask_agent conversation -- the session ' +
        'id an earlier answer named. Leave out to start a new one."},' +
      '"timeout_sec":{"type":"integer","minimum":1,"maximum":' +
        IntToStr(MCPAskAgentMaxTimeoutSec) + ',"description":' +
        '"Optional: seconds to wait for the answer (default ' +
        IntToStr(MCPAskAgentDefaultTimeoutSec) + ', at most ' +
        IntToStr(MCPAskAgentMaxTimeoutSec) + '). When it runs out the call ' +
        'fails rather than hang."}' +
    '},"required":["question"]}';
end;

function MCPAskAgentSessionId(const Requested: string;
                              out Id, Err: string): Boolean;
var
  S: string;
  i, Seq: Integer;
  C: Char;
begin
  Id := '';
  Err := '';
  S := Trim(Requested);
  if S = '' then
  begin
    { Time for a person reading the session list, a sequence number and a
      random tail so two calls in the same millisecond -- or two gateways
      on one home -- do not share a conversation. }
    { AtomicIncrement is dcc64's intrinsic; its InterlockedIncrement lives
      in Winapi.Windows. }
    Seq := {$IFDEF FPC}InterlockedIncrement(GAskSessionSeq){$ELSE}AtomicIncrement(GAskSessionSeq){$ENDIF};
    Id := MCPAskAgentSessionPrefix +
          FormatDateTime('yyyymmdd-hhnnsszzz', Now) + '-' +
          IntToStr(Seq) + LowerCase(IntToHex(Random($10000), 4));
    Exit(True);
  end;
  { Stricter than the session store's IsSafeSessionId on purpose: no '.',
    so no ".log" / ".orig" sibling of a session can be named either. }
  for i := 1 to Length(S) do
  begin
    C := S[i];
    if not (((C >= 'a') and (C <= 'z')) or ((C >= 'A') and (C <= 'Z')) or
            ((C >= '0') and (C <= '9')) or (C = '-') or (C = '_')) then
    begin
      Err := 'session may only use letters, digits, "-" and "_"';
      Exit(False);
    end;
  end;
  if Copy(S, 1, Length(MCPAskAgentSessionPrefix)) = MCPAskAgentSessionPrefix then
    Id := S
  else
    Id := MCPAskAgentSessionPrefix + S;
  if Length(Id) > 100 then
  begin
    Id := '';
    Err := 'session id is too long (at most 100 characters)';
    Exit(False);
  end;
  Result := True;
end;

constructor TMCPServerCore.Create(ARegistry: TToolRegistry;
                                   AAllowMutating: Boolean;
                                   const AVersion: string);
begin
  inherited Create;
  FRegistry      := ARegistry;
  FAllowMutating := AAllowMutating;
  FVersion       := AVersion;
  if FVersion = '' then FVersion := '0.1';
  SetLength(FAllowList, 0);
  FAskAgent      := nil;
end;

destructor TMCPServerCore.Destroy;
begin
  { Registry is owned by the caller -- the gateway / cmd hands us a
    reference, lifetime tracks the gateway server itself. }
  inherited Destroy;
end;

procedure TMCPServerCore.SetAllowList(const Names: array of string);
var
  i: Integer;
begin
  SetLength(FAllowList, Length(Names));
  for i := 0 to High(Names) do FAllowList[i] := Names[i];
end;

procedure TMCPServerCore.SetAskAgent(Fn: TMCPAskAgentFn);
begin
  FAskAgent := Fn;
end;

function TMCPServerCore.AskAgentExposed: Boolean;
var
  i: Integer;
begin
  Result := Assigned(FAskAgent);
  if (not Result) or (Length(FAllowList) = 0) then Exit;
  for i := 0 to High(FAllowList) do
    if FAllowList[i] = MCPAskAgentToolName then Exit(True);
  Result := False;
end;

function TMCPServerCore.IsExposed(const Name: string): Boolean;
var
  T: TTool;
  i: Integer;
begin
  Result := False;
  if FRegistry = nil then Exit;
  if not FRegistry.Find(Name, T) then Exit;
  if (not FAllowMutating) and (T.Category <> tcReadOnly) then Exit;
  { A standing agent's tool asks the operator before an ordinary caller
    uses it, and an MCP client has no operator here to ask. }
  if T.AskOutsideAgents then Exit;
  if Length(FAllowList) > 0 then
  begin
    Result := False;
    for i := 0 to High(FAllowList) do
      if FAllowList[i] = Name then Exit(True);
  end
  else
    Result := True;
end;

(* The refusal of a tools/call for a tool this core does not serve: the
   JSON-RPC error -32601 its callers have always had, its message still
   starting "tool not exposed: <name>", now saying why, with the reason in
   error.data for a client to act on:

     unknown        no tool of that name
     not_read_only  a tool that is not read-only, on a core that serves only
                    read-only tools (every tool another MCP server provides
                    counts as not read-only); the gateway's --mcp-allow-write
                    (`pasclaw mcp stdio --allow-write`) serves them
     not_listed     the operator's allow-list leaves it out
     needs_operator a standing agent's tool, which asks the operator first,
                    and an MCP caller has no operator to ask *)
function TMCPServerCore.NotExposedResponse(const Id, ToolName: string): string;
var
  T: TTool;
  Reason, Why: string;
  Data: TJsonObject;
begin
  if (FRegistry = nil) or not FRegistry.Find(ToolName, T) then
  begin
    Reason := 'unknown';
    Why := 'no tool of that name';
  end
  else if (not FAllowMutating) and (T.Category <> tcReadOnly) then
  begin
    Reason := 'not_read_only';
    Why := 'it is not read-only, and this MCP server serves read-only tools ' +
           'only; the gateway serves the others when started with ' +
           '--mcp-allow-write (pasclaw mcp stdio: --allow-write)';
  end
  else if T.AskOutsideAgents then
  begin
    Reason := 'needs_operator';
    Why := 'it asks the operator before each use, and an MCP caller has ' +
           'nobody to ask';
  end
  else
  begin
    Reason := 'not_listed';
    Why := 'the operator''s MCP allow-list leaves it out';
  end;
  Data := TJsonObject.Create;
  try
    Data.PutStr('reason', Reason);
    Data.PutStr('tool', ToolName);
    Result := ErrorResponseData(Id, -32601,
      'tool not exposed: ' + ToolName + ' (' + Why + ')', Data.ToJSON);
  finally
    Data.Free;
  end;
end;

function TMCPServerCore.ErrorResponse(const Id: string; Code: Integer;
                                       const Message: string): string;
var
  Root, Err: TJsonObject;
begin
  Root := TJsonObject.Create;
  try
    Root.PutStr('jsonrpc', '2.0');
    { Id may be either a string or a number on the wire. We preserve
      what the client sent verbatim by emitting via PutRaw when the
      input looks numeric (no quotes / no "null"), otherwise as
      string. Empty = notification id (no response expected, but
      callers may still ask for one for trace symmetry). }
    if (Id = '') or (Id = 'null') then
      { Spec: error responses MUST carry id=null when the request id
        couldn't be determined. }
      Root.PutRaw('id', 'null')
    else
      Root.PutRaw('id', Id);
    Err := TJsonObject.Create;
    Err.PutInt('code',    Code);
    Err.PutStr('message', Message);
    Root.PutObject('error', Err);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

function TMCPServerCore.ErrorResponseData(const Id: string; Code: Integer;
                                          const Message, DataJSON: string): string;
var
  Root, Err: TJsonObject;
begin
  Root := TJsonObject.Create;
  try
    Root.PutStr('jsonrpc', '2.0');
    if (Id = '') or (Id = 'null') then
      Root.PutRaw('id', 'null')
    else
      Root.PutRaw('id', Id);
    Err := TJsonObject.Create;
    Err.PutInt('code',    Code);
    Err.PutStr('message', Message);
    if DataJSON <> '' then Err.PutRaw('data', DataJSON);
    Root.PutObject('error', Err);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

function TMCPServerCore.SuccessResponse(const Id, ResultJSON: string): string;
var
  Root: TJsonObject;
begin
  Root := TJsonObject.Create;
  try
    Root.PutStr('jsonrpc', '2.0');
    if (Id = '') or (Id = 'null') then
      Root.PutRaw('id', 'null')
    else
      Root.PutRaw('id', Id);
    Root.PutRaw('result', ResultJSON);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

function TMCPServerCore.HandleInitialize(const Params, Id: string): string;
var
  ResObj, Caps, ToolsCap, ServerInfo: TJsonObject;
begin
  { Params currently ignored. A future revision can negotiate
    protocolVersion / capabilities; for v1 we advertise the fixed
    tool surface. }
  if Params <> '' then ;  { silence unused-param hint on Delphi }

  ResObj := TJsonObject.Create;
  try
    ResObj.PutStr('protocolVersion', MCPServerProtocolVersion);
    Caps := TJsonObject.Create;
    ToolsCap := TJsonObject.Create;
    { listChanged: false -- we don't push notifications when the
      registry updates. Skill loaders fire at startup before we
      announce, so the list is stable for the session. }
    ToolsCap.PutBool('listChanged', False);
    Caps.PutObject('tools', ToolsCap);
    ResObj.PutObject('capabilities', Caps);
    ServerInfo := TJsonObject.Create;
    ServerInfo.PutStr('name',    MCPServerName);
    ServerInfo.PutStr('version', FVersion);
    ResObj.PutObject('serverInfo', ServerInfo);
    Result := SuccessResponse(Id, ResObj.ToJSON);
  finally
    ResObj.Free;
  end;
end;

function TMCPServerCore.HandleToolsList(const Id: string; Modern: Boolean): string;
var
  ResObj, ToolObj: TJsonObject;
  Arr: TJsonArray;
  Names: TStringArray;
  i: Integer;
  T: TTool;
begin
  ResObj := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    if FRegistry <> nil then
    begin
      Names := FRegistry.Names;
      for i := 0 to High(Names) do
      begin
        { ask_agent is ours while it is offered; a registry tool that
          happened to share the name must not be listed twice. }
        if Assigned(FAskAgent) and (Names[i] = MCPAskAgentToolName) then Continue;
        if not IsExposed(Names[i]) then Continue;
        if not FRegistry.Find(Names[i], T) then Continue;
        ToolObj := TJsonObject.Create;
        ToolObj.PutStr('name',        T.Name);
        ToolObj.PutStr('description', T.Description);
        { Schema is already a JSON object (string form). PutRaw keeps
          the nested shape intact -- PutStr would double-quote it. }
        if Trim(T.Schema) <> '' then
          ToolObj.PutRaw('inputSchema', T.Schema)
        else
          ToolObj.PutRaw('inputSchema', '{"type":"object"}');
        Arr.AddObject(ToolObj);
      end;
    end;
    if AskAgentExposed then
    begin
      ToolObj := TJsonObject.Create;
      ToolObj.PutStr('name',        MCPAskAgentToolName);
      ToolObj.PutStr('description', AskAgentDescription);
      ToolObj.PutRaw('inputSchema', MCPAskAgentSchema);
      Arr.AddObject(ToolObj);
    end;
    ResObj.PutArray('tools', Arr);
    { Modern (2026-07-28) result schema additionally requires resultType +
      cache directives; legacy clients get the unchanged 2024-11-05 shape. }
    if Modern then
    begin
      ResObj.PutStr('resultType', 'complete');
      ResObj.PutInt('ttlMs', 0);
      ResObj.PutStr('cacheScope', 'private');
    end;
    Result := SuccessResponse(Id, ResObj.ToJSON);
  finally
    ResObj.Free;
  end;
end;

function TMCPServerCore.HandleToolsCall(const Params, Id: string; Modern: Boolean): string;
var
  ParamsObj, ArgsObj, ResObj, ContentObj: TJsonObject;
  Arr: TJsonArray;
  ToolName, ArgsJSON, Output, Err, RawJSON: string;
  T: TTool;
  Handled: Boolean;
begin
  ToolName := '';
  ArgsJSON := '{}';

  ParamsObj := TJsonObject.Parse(Params);
  if ParamsObj = nil then
  begin
    Result := ErrorResponse(Id, -32602, 'invalid tools/call params');
    Exit;
  end;
  try
    ToolName := ParamsObj.GetStr('name', '');
    ArgsObj  := ParamsObj.ChildObject('arguments');
    if ArgsObj <> nil then
    try
      ArgsJSON := ArgsObj.ToJSON;
    finally
      ArgsObj.Free;
    end;
  finally
    ParamsObj.Free;
  end;

  if ToolName = '' then
  begin
    Result := ErrorResponse(Id, -32602, 'tools/call requires "name"');
    Exit;
  end;
  if Assigned(FAskAgent) and (ToolName = MCPAskAgentToolName) then
  begin
    if AskAgentExposed then
      Result := HandleAskAgent(ArgsJSON, Id, Modern)
    else
      Result := ErrorResponse(Id, -32601, 'tool not exposed: ' + ToolName);
    Exit;
  end;
  if not IsExposed(ToolName) then
  begin
    { -32601 is JSON-RPC "method not found"; MCP overloads it as
      "tool not exposed" since the wire shape is the same. }
    Result := NotExposedResponse(Id, ToolName);
    Exit;
  end;

  LogDebug('mcp-server: tools/call name=%s args=%s',
           [ToolName, Copy(ArgsJSON, 1, 200)]);
  (* Another MCP server's tool: that server's result is passed on as it
     came -- images, audio, embedded resources, resource links,
     structuredContent, isError -- where RunTool's text would keep only
     the text and turn an isError answer into an error string. Only a
     very large binary block is left out, with a note
     (CapToolResultBlobs). A call that failed with no result is a tool
     error below, as before. *)
  Handled := False;
  RawJSON := '';
  Output := '';
  if Assigned(MCPRawToolCall) and FRegistry.Find(ToolName, T) then
    Handled := MCPRawToolCall(T, ArgsJSON, RawJSON, Err);
  if Handled and (RawJSON <> '') then
  begin
    ResObj := JsonTryParse(CapToolResultBlobs(RawJSON));
    if ResObj <> nil then
    try
      if Modern and not ResObj.Has('resultType') then
        ResObj.PutStr('resultType', 'complete');
      Result := SuccessResponse(Id, ResObj.ToJSON);
      Exit;
    finally
      ResObj.Free;
    end;
    Err := 'the MCP server''s result is not a JSON object';
  end;
  if not Handled then
    Output := FRegistry.RunTool(ToolName, ArgsJSON, Err)
  else if Err = '' then
    Err := 'the MCP server gave no result';
  if Err <> '' then
  begin
    { Surface the tool error inside an isError result content block
      (per MCP) rather than a JSON-RPC error -- the spec distinguishes
      transport errors (JSON-RPC) from tool errors (isError content).
      Hosts render isError=true with a different glyph but keep the
      session alive, which is what we want for "memory index temporarily
      offline" style failures. }
    ResObj := TJsonObject.Create;
    try
      Arr := TJsonArray.Create;
      ContentObj := TJsonObject.Create;
      ContentObj.PutStr('type', 'text');
      ContentObj.PutStr('text', '[error] ' + Err);
      Arr.AddObject(ContentObj);
      ResObj.PutArray('content', Arr);
      ResObj.PutBool('isError', True);
      if Modern then ResObj.PutStr('resultType', 'complete');
      Result := SuccessResponse(Id, ResObj.ToJSON);
    finally
      ResObj.Free;
    end;
    Exit;
  end;

  ResObj := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    ContentObj := TJsonObject.Create;
    ContentObj.PutStr('type', 'text');
    ContentObj.PutStr('text', Output);
    Arr.AddObject(ContentObj);
    ResObj.PutArray('content', Arr);
    { Modern result schema requires resultType on call results too. }
    if Modern then ResObj.PutStr('resultType', 'complete');
    Result := SuccessResponse(Id, ResObj.ToJSON);
  finally
    ResObj.Free;
  end;
end;

function TMCPServerCore.ToolResultResponse(const Id: string;
  const Texts: array of string; IsError, Modern: Boolean): string;
var
  ResObj, ContentObj: TJsonObject;
  Arr: TJsonArray;
  i: Integer;
begin
  ResObj := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    for i := 0 to High(Texts) do
    begin
      ContentObj := TJsonObject.Create;
      ContentObj.PutStr('type', 'text');
      ContentObj.PutStr('text', Texts[i]);
      Arr.AddObject(ContentObj);
    end;
    ResObj.PutArray('content', Arr);
    if IsError then ResObj.PutBool('isError', True);
    if Modern then ResObj.PutStr('resultType', 'complete');
    Result := SuccessResponse(Id, ResObj.ToJSON);
  finally
    ResObj.Free;
  end;
end;

function TMCPServerCore.HandleAskAgent(const ArgsJSON, Id: string;
  Modern: Boolean): string;
(* Validate, hand the call to the host, shape what comes back.

   Every failure is a tool error (isError content), never a JSON-RPC
   error: the request was well formed, the tool just could not answer --
   the same split HandleToolsCall makes for a registry tool that fails.
   The host bounds the wait (TimeoutSec), so a call always ends. *)
var
  Args: TJsonObject;
  Req: TMCPAskAgentRequest;
  Requested, Answer, Err: string;
  Timeout: Int64;
  OK: Boolean;

  function Fail(const Msg: string): string;
  begin
    Result := ToolResultResponse(Id, ['[error] ask_agent: ' + Msg], True, Modern);
  end;

begin
  Req := Default(TMCPAskAgentRequest);
  Requested := '';
  Timeout := 0;
  Args := TJsonObject.Parse(ArgsJSON);
  if Args <> nil then
  try
    Req.Question := Trim(Args.GetStr('question', ''));
    Req.Agent    := Trim(Args.GetStr('agent', ''));
    Requested    := Trim(Args.GetStr('session', ''));
    Timeout      := Args.GetInt('timeout_sec', 0);
  finally
    Args.Free;
  end;

  if Req.Question = '' then
    Exit(Fail('"question" is required -- what should the agent be asked?'));
  if (Req.Agent <> '') and (Requested <> '') then
    Exit(Fail('pass "agent" or "session", not both: a standing agent always ' +
              'answers in its own conversation'));
  if Req.Agent = '' then
    if not MCPAskAgentSessionId(Requested, Req.Session, Err) then
      Exit(Fail(Err));
  if Timeout <= 0 then Timeout := MCPAskAgentDefaultTimeoutSec;
  if Timeout > MCPAskAgentMaxTimeoutSec then Timeout := MCPAskAgentMaxTimeoutSec;
  Req.TimeoutSec := Integer(Timeout);

  { Info, so the log shows that an MCP host ran a turn and where; the
    question itself only at debug, like every other call's arguments. }
  LogInfo('mcp-server: ask_agent agent=%s session=%s timeout=%ds',
          [Req.Agent, Req.Session, Req.TimeoutSec]);
  LogDebug('mcp-server: ask_agent question=%s', [Copy(Req.Question, 1, 200)]);
  Answer := '';
  Err := '';
  try
    OK := FAskAgent(Req, Answer, Err);
  except
    on E: Exception do
    begin
      OK := False;
      Err := 'internal error: ' + E.Message;
    end;
  end;
  if not OK then
  begin
    if Err = '' then Err := 'the agent did not answer';
    Exit(Fail(Err));
  end;
  { The answer first and alone, so a host that shows only the first block
    still shows the whole of it; the session after it, so the host's model
    can continue the conversation. A standing agent's conversation is its
    own, addressed by its name, so there is nothing to hand back. }
  if Req.Agent <> '' then
    Result := ToolResultResponse(Id, [Answer], False, Modern)
  else
    Result := ToolResultResponse(Id, [Answer,
      'session: ' + Req.Session + ' (pass it as "session" to continue this ' +
      'conversation)'], False, Modern);
end;

function TMCPServerCore.HandlePing(const Id: string): string;
var
  Empty: TJsonObject;
begin
  Empty := TJsonObject.Create;
  try
    Result := SuccessResponse(Id, Empty.ToJSON);
  finally
    Empty.Free;
  end;
end;

function ExtractIdRaw(Obj: TJsonObject): string;
{ The JSON literal of the request's id, echoed back unchanged: a numeric id
  stays numeric, a string id stays a string, anything else is null. Read
  from the PARSED object, so an "id" key nested inside params can't confuse
  it. }
begin
  Result := JsonIdLiteral(Obj);
end;

function TMCPServerCore.HandleDiscover(const Id: string): string;
(* server/discover -- the modern (2026-07-28 stateless) entry point. Modern
   servers MUST implement it; clients may call it to learn versions +
   capabilities up front, and dual-era clients use it as the stdio probe
   that distinguishes a modern server from a legacy one. *)
var
  ResObj, Caps, ToolsCap, Meta, ServerInfo: TJsonObject;
  Vers: TJsonArray;
begin
  ResObj := TJsonObject.Create;
  try
    ResObj.PutStr('resultType', 'complete');
    Vers := TJsonArray.Create;
    Vers.AddStr(MCPServerProtocolModern);
    Vers.AddStr(MCPServerProtocolVersion);   { dual-era: legacy still served }
    ResObj.PutArray('supportedVersions', Vers);
    Caps := TJsonObject.Create;
    ToolsCap := TJsonObject.Create;
    ToolsCap.PutBool('listChanged', False);
    Caps.PutObject('tools', ToolsCap);
    ResObj.PutObject('capabilities', Caps);
    Meta := TJsonObject.Create;
    ServerInfo := TJsonObject.Create;
    ServerInfo.PutStr('name',    MCPServerName);
    ServerInfo.PutStr('version', FVersion);
    Meta.PutObject('io.modelcontextprotocol/serverInfo', ServerInfo);
    ResObj.PutObject('_meta', Meta);
    { Required cache directives: ttlMs=0 + private -- our tool surface can
      change per process (skills/config), so tell clients not to cache. }
    ResObj.PutInt('ttlMs', 0);
    ResObj.PutStr('cacheScope', 'private');
    Result := SuccessResponse(Id, ResObj.ToJSON);
  finally
    ResObj.Free;
  end;
end;

function TMCPServerCore.HandleRequest(const ALine: string): string;
var
  Ignored: Integer;
begin
  Result := HandleRequest(ALine, Ignored);
end;

function TMCPServerCore.HandleRequest(const ALine: string;
                                      out HttpStatus: Integer): string;
var
  Obj, ParamsObj, MetaObj: TJsonObject;
  Method, Id, Params, ReqVer: string;
  Modern: Boolean;
begin
  Result := '';
  HttpStatus := 200;
  if Trim(ALine) = '' then Exit;

  Obj := nil;
  try
    Obj := TJsonObject.Parse(ALine);
  except
    Result := ErrorResponse('null', -32700, 'parse error');
    Exit;
  end;
  if Obj = nil then
  begin
    Result := ErrorResponse('null', -32700, 'parse error');
    Exit;
  end;
  try
    Method := Obj.GetStr('method', '');
    Id     := ExtractIdRaw(Obj);
    ReqVer := '';
    ParamsObj := Obj.ChildObject('params');
    Params := '';
    if ParamsObj <> nil then
    try
      Params := ParamsObj.ToJSON;
      { Modern (2026-07-28) requests declare their protocol version in
        params._meta on every request -- there is no handshake. ChildObject
        allocates a fresh wrapper; free it or every modern request leaks one. }
      MetaObj := ParamsObj.ChildObject('_meta');
      if MetaObj <> nil then
      try
        ReqVer := MetaObj.GetStr('io.modelcontextprotocol/protocolVersion', '');
      finally
        MetaObj.Free;
      end;
    finally
      ParamsObj.Free;
    end;
  finally
    Obj.Free;
  end;

  if Method = '' then
  begin
    Result := ErrorResponse(Id, -32600, 'invalid request: missing "method"');
    Exit;
  end;

  { Per-request version gate (modern era). A declared version we don't
    serve MUST get UnsupportedProtocolVersionError (-32022) listing what we
    do support, so the client can retry with a mutual version. Requests
    with no _meta version are legacy-era and flow through unchanged. }
  if (ReqVer <> '') and (ReqVer <> MCPServerProtocolModern)
     and (ReqVer <> MCPServerProtocolVersion) then
  begin
    { Streamable HTTP sends this JSON-RPC error with HTTP 400 so proxies /
      clients see a protocol failure, not a success. stdio ignores the hint. }
    HttpStatus := 400;
    Result := ErrorResponseData(Id, -32022, 'Unsupported protocol version',
      '{"supported":["' + MCPServerProtocolModern + '","' +
      MCPServerProtocolVersion + '"],"requested":"' + JsonEscape(ReqVer) + '"}');
    Exit;
  end;
  Modern := ReqVer = MCPServerProtocolModern;

  { Notifications: methods that start with "notifications/" carry no
    id, expect no response. Silence is the correct reply. }
  if (Id = 'null') and (Copy(Method, 1, Length('notifications/')) = 'notifications/') then
  begin
    LogDebug('mcp-server: notification %s', [Method]);
    Result := '';
    Exit;
  end;

  { Dual-era dispatch: server/discover + per-request _meta serve modern
    stateless clients; initialize keeps serving legacy (2024-11-05)
    handshake clients. tools/list & tools/call were stateless all along. }
  if      Method = 'initialize'      then Result := HandleInitialize(Params, Id)
  else if Method = 'server/discover' then Result := HandleDiscover(Id)
  else if Method = 'tools/list'      then Result := HandleToolsList(Id, Modern)
  else if Method = 'tools/call'      then Result := HandleToolsCall(Params, Id, Modern)
  else if Method = 'ping'            then Result := HandlePing(Id)
  else
    Result := ErrorResponse(Id, -32601, 'method not found: ' + Method);
end;

end.
