{
  PasClaw.MCP.Bridge - register MCP tools into the PasClaw tool registry
  so the agent loop can invoke them transparently. Tools are namespaced
  "<server>__<tool>" to avoid clashes with built-ins or between servers.

  Two-layer boot for fast startup with multiple servers:

    1. Cache pass (synchronous, instant).
       Each enabled MCP server's tools/list response from the previous
       boot lives at <home>/mcp-cache/<server>.json. ConnectMCPServers
       reads each cache and registers the tools with a "still loading"
       dispatch (server state = lsLoading). The model sees the tools
       immediately on the first chat completion; a *call* to one before
       the live connect finishes waits for that connect to settle (up
       to LoadingCallWaitMs) and then goes through, or reports the
       connect's error.

    2. Network pass (one TThread per server, parallel).
       Each TMCPLoader creates the real client, runs Connect + ListTools,
       saves a fresh cache, and atomically swaps the live Client into
       its server-state object (lsReady). Tools newly seen vs the cache
       get fresh dispatch objects registered into the (thread-safe)
       TToolRegistry; stale ones stay in the registry but their state
       flips to lsFailed so calls surface "no longer exposed".

       A failed connect leaves the cached tools registered but the
       server state goes lsFailed + Error, so CallTool surfaces the
       connect error rather than silently looking like "loading"
       forever.

  Dispatch uses TTool.HandlerObj (method-of-object) so each registered
  tool carries its server+tool context implicitly -- no fixed slot table,
  no per-slot handler boilerplate, no MaxBindings cap. Replicate's
  catalog can be as big as it wants.

  FreeMCPClients gives each loader a bounded wait to finish (so the
  common case frees cleanly), but a loader still blocked inside a network
  Connect/ListTools is abandoned to the OS (FreeOnTerminate) rather than
  hanging the app's exit -- its Terminated checks keep it from touching
  the registry/state after teardown begins.

  Refresh TTL: a tools/list cache younger than MCPRefreshTTLSeconds is
  reused as-is. The loader still connects (so tool calls work) but skips
  the expensive tools/list; only a stale/absent cache pays the full
  refresh. This is what keeps a quick start+exit cheap.
}
unit PasClaw.MCP.Bridge;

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
  PasClaw.Config,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.MCP.Types,
  PasClaw.MCP.StdioClient,
  PasClaw.MCP.HttpClient;

type
  TMCPClientList = array of TThread;

{ Connect every enabled MCP server from the config and register their tools
  into Reg. Cached tools become visible immediately; live connects happen
  in background threads. Returns the list of loader threads -- pass it back
  to FreeMCPClients to drain on shutdown. }
function ConnectMCPServers(Cfg: TConfig; Reg: TToolRegistry): TMCPClientList;

{ Connect the enabled servers in Servers the same way, for servers that do
  not come from the config (an editor's session/new under `pasclaw acp`).
  Cfg supplies the shared MCP settings only: its MCPServers list is neither
  read nor changed, and tool_search's disclosure tools are left as the
  configured list registered them. code_catalog is registered when one of
  Servers is in code mode. }
function ConnectMCPServerList(const Servers: array of TMCPServer; Cfg: TConfig;
                              Reg: TToolRegistry): TMCPClientList;
procedure FreeMCPClients(var Clients: TMCPClientList);

{ Connect one more server into a process that is already running: the
  gateway, when a saved config adds a server or turns one on. Same as the
  boot path (cached tools first, the live connect on a thread of its own),
  and the loader is drained by the next FreeMCPClients, whatever list that
  is given. Only ever adds: False, and nothing started, when Server is
  disabled or a server of that name was already started in this process --
  its state, client and registered tools stay as they are until a restart. }
function ConnectMCPServerLive(const Server: TMCPServer; Cfg: TConfig;
                              Reg: TToolRegistry): Boolean;

{ True when a server of this name was started in this process. }
function MCPServerStarted(const Name: string): Boolean;

(* Connect again a server this process started whose connect failed --
   after its sign-in, say: the token the first connect lacked is there
   now. The same loader as the boot (tools/list, the cache, registration
   into Reg) on a thread of its own, into the server's existing state, so
   the tools it registers land beside any the cache put there and a call
   waiting on it sees the new outcome. Server is the entry to connect with
   (the saved one). False, nothing started, when the server is not one
   this process started (ConnectMCPServerLive starts those) or it is not
   failed (connecting or ready already); Why says which. *)
function ReconnectMCPServer(const Server: TMCPServer; Cfg: TConfig;
                            Reg: TToolRegistry; out Why: string): Boolean;

(* Stop a server this process started -- turned off, or taken out of the
   config -- and take its tools out of Reg. A call already on its client
   finishes there, and the client is freed after the last one; a call
   after this is told the server is off. False when no such server runs. *)
function StopMCPServer(const Name: string; Reg: TToolRegistry): Boolean;

(* Start a server this process started (or stopped) again with Server's
   settings: its command, URL, arguments, environment or code mode
   changed, or it was turned back on. Its tools are taken out of Reg and
   listed afresh from the new connection, not the cache; a call already on
   the old client finishes there. A connect still running for the old
   settings is discarded when it ends. False when it was never started
   here (ConnectMCPServerLive starts those). *)
function RestartMCPServer(const Server: TMCPServer; Cfg: TConfig;
                          Reg: TToolRegistry): Boolean;

{ What a server was (or would be) started with -- command, arguments,
  environment and code mode -- as one string to compare a saved entry
  against the running one. Never shown: it holds the env values. }
function MCPServerSpec(const S: TMCPServer): string;

{ Invoke a bridged MCP tool by its namespaced registry name (e.g.
  `replicate__create_prediction`) and return BOTH the flattened text and the
  raw result-object JSON. The workflow engine uses this to feed one tool's
  structured output into the next. Returns False (with ErrMsg) when the server
  is unknown / still connecting / failed, or the call errors. }
function MCPCallStructured(const NamespacedName, ArgsJSON: string;
  out ResultText, ResultJSON, ErrMsg: string): Boolean;

type
  { One connected (or connecting) MCP server as this process sees it. }
  TMCPServerStatus = record
    Name:            string;   { the configured mcp_servers[].name }
    State:           string;   { connecting | ready | failed }
    ProtocolVersion: string;   { negotiated revision; '' until connected }
    Negotiation:     string;   { "server/discover" or "initialize (probe: ...)" }
    ServerName:      string;   { serverInfo.name the server reported }
    ServerVersion:   string;
    Error:           string;   { why the connect failed (State = failed) }
    NeedsAuth:       Boolean;  { failed for want of a sign-in (OAuth) }
    Spec:            string;   { MCPServerSpec of what it was started with;
                                 holds env values -- compare it, never send it }
  end;
  TMCPServerStatusArray = array of TMCPServerStatus;

{ The servers ConnectMCPServers started in this process, with what each
  negotiated. Empty in a process that connected none (`--no-mcp`, a CLI
  command that never connects). The gateway's GET /v1/mcp reads this. }
function MCPServerStatuses: TMCPServerStatusArray;

implementation

uses
  SyncObjs,
  PasClaw.Logger,
  PasClaw.MCP.Cache,
  PasClaw.MCP.Compact,
  PasClaw.MCP.Disclosure,
  PasClaw.MCP.Server;    { MCPRawToolCall: installed below }

const
  { The loader's connect timeout, and so how long a tool call waits for
    its server's connect to settle. }
  MCPConnectTimeoutMs = 30 * 1000;
  LoadingCallWaitMs   = MCPConnectTimeoutMs;

type
  TMCPLoadState = (lsLoading, lsReady, lsFailed);

  TMCPServerState = class;

  { One per registered MCP tool. Holds enough context for the registry
    to dispatch through HandlerObj without consulting any global table.
    Owned by its TMCPServerState. }
  TMCPToolDispatch = class
  private
    FState:    TMCPServerState;
    FToolName: string;
  public
    constructor Create(State: TMCPServerState; const ToolName: string);
    function Handler(const ArgsJSON: string; out ErrMsg: string): string;
  end;

  { Per-server shared state. One instance per MCP server entry; every
    tool dispatched for that server reads its live Client + State from
    here. Also owns the list of TMCPToolDispatch instances created on
    its behalf -- they outlive any single tools/list call so the
    registry's HandlerObj pointers stay valid for the process lifetime. }
  TMCPServerState = class
  private
    FLock:        TCriticalSection;
    FName:        string;
    FClient:      TMCPBaseClient;
    FState:      TMCPLoadState;
    FError:       string;
    FDispatchLock: TCriticalSection;  { guards FDispatches concurrent grow/scan }
    FDispatches:  TList;              { TList of TMCPToolDispatch -- owned }
    FCompact:     Boolean;            { snapshot of Cfg.MCPCompactResults }
    FInfo:        TMCPServerInfo;     { what the live client negotiated }
    FSettled:     TEvent;             { set once the connect is ready or failed }
    FSpec:        string;             { MCPServerSpec it was started with }
    FNeedsAuth:   Boolean;            { failed: a 401 that a sign-in fixes }
    FGen:         Integer;            { bumped by Retire: a loader started for an
                                        earlier one throws its result away }
    FInFlight:    Integer;            { calls on a client right now }
    FRetired:     TList;              { clients taken out while a call was on
                                        them -- the last call frees them }
    FRemoved:     Boolean;            { stopped: turned off or out of the config }
    FSwapLock:    TCriticalSection;   { a loader's registration against Retire's
                                        taking the tools back }
    procedure EndCall;
  public
    constructor Create(const AName: string; ACompact: Boolean = False);
    destructor  Destroy; override;
    procedure SetReady(C: TMCPBaseClient);
    procedure SetFailed(const Err: string; NeedsAuth: Boolean = False);
    { Failed, with no client: back to connecting for another loader.
      False when it is not in that state. }
    function  ResetForReconnect(const Spec: string): Boolean;
    function  CallTool(const ToolName, ArgsJSON: string;
                       out ErrMsg: string): string;
    { Structured variant used by the workflow engine: returns the raw result
      object JSON alongside the flattened text. Same state guards as CallTool. }
    function  CallToolStructured(const ToolName, ArgsJSON: string;
                       out ResultText, ResultJSON, ErrMsg: string): Boolean;
    function  FindDispatchFor(const ToolName: string): TMCPToolDispatch;
    function  AddDispatch(const ToolName: string): TMCPToolDispatch;
    function  Status: TMCPServerStatus;
    { The generation a loader settles; True while no Retire came since. }
    function  Gen: Integer;
    function  IsCurrent(G: Integer): Boolean;
    { Settle a connect of generation G. False, nothing changed, when the
      server was stopped or started again since: the caller keeps C. }
    function  SetReadyGen(C: TMCPBaseClient; G: Integer): Boolean;
    procedure SetFailedGen(const Err: string; NeedsAuth: Boolean; G: Integer);
    { Off with the client (freed now, or by the last call on it) and a new
      generation. Removed: off for good, calls refused; else connecting
      again with Spec, calls waiting for it. Returns the new generation. }
    function  Retire(const Spec: string; Removed: Boolean): Integer;
    function  Removed: Boolean;
    { True for a registered tool this server's dispatch answers: the
      registry's UnregisterWhere test. A server named "<name>__x" has
      tools under this one's prefix, and keeps them. }
    function  OwnsTool(const T: TTool): Boolean;
    property Name: string read FName;
  end;

  TMCPLoader = class(TThread)
  private
    FCfg:    TMCPServer;
    FDeferred: Boolean;   { snapshot of Cfg.MCPProgressiveDisclosure -- TMCPLoader
                            mirrors the flag at create time so the loader thread
                            doesn't have to hold a TConfig reference. }
    FCodeMode: Boolean;   { snapshot of ServerCfg.CodeMode, same reason }
    FGen:     Integer;    { the server's generation it connects for }
    FForceList: Boolean;  { list the tools live, never from the cache: the
                            settings changed, so the cached list may not be
                            this server's any more }
    FReg:    TToolRegistry;
    FState:  TMCPServerState;
    FClient: TMCPBaseClient;
    FDone:   TEvent;   { signalled when Execute returns -- lets shutdown
                         bound its wait instead of a 30s-connect WaitFor }
    FRegLock: TCriticalSection;  { held across the registry mutation so
                                   shutdown can flush an in-progress
                                   registration before freeing FReg }
  protected
    procedure Execute; override;
  public
    constructor Create(const ServerCfg: TMCPServer; Reg: TToolRegistry;
                       State: TMCPServerState; Deferred: Boolean;
                       ForceList: Boolean = False);
    destructor  Destroy; override;
    property DoneEvent: TEvent read FDone;
    { Block until the loader is not mid-registration. After this returns,
      with Terminated already set, the loader will not touch FReg again --
      so the caller can free the registry and abandon the thread safely. }
    procedure FlushPendingRegistration;
  end;

const
  { TTL for the live tools/list refresh. A cache younger than this is
    reused as-is (the loader still connects, so tool calls work, but skips
    the expensive tools/list -- Replicate returns thousands of tools). }
  MCPRefreshTTLSeconds = 12 * 60 * 60;

var
  GStates: TList;  { TList of TMCPServerState -- owned; freed in FreeMCPClients }
  { Guards GStates' list itself: ConnectMCPServerLive adds to it from a
    gateway request thread while tool calls and GET /v1/mcp walk it. The
    states it holds are freed only at teardown, so a pointer read under the
    lock stays good after it. }
  GStatesLock: TCriticalSection;
  { Loaders ConnectMCPServerLive started; FreeMCPClients drains them with
    the list it is given. Guarded by GStatesLock. }
  GLateLoaders: TList;

constructor TMCPServerState.Create(const AName: string; ACompact: Boolean);
begin
  inherited Create;
  FLock         := TCriticalSection.Create;
  FDispatchLock := TCriticalSection.Create;
  FDispatches   := TList.Create;
  FCompact := ACompact;
  FName   := AName;
  FClient := nil;
  FState  := lsLoading;
  FError  := '';
  FSettled := TEvent.Create(nil, True, False, '');
  FRetired  := TList.Create;
  FSwapLock := TCriticalSection.Create;
end;

destructor TMCPServerState.Destroy;
var
  i: Integer;
begin
  if FClient <> nil then begin FClient.Free; FClient := nil; end;
  for i := 0 to FRetired.Count - 1 do
    TMCPBaseClient(FRetired[i]).Free;
  FRetired.Free;
  FSwapLock.Free;
  for i := 0 to FDispatches.Count - 1 do
    TMCPToolDispatch(FDispatches[i]).Free;
  FDispatches.Free;
  FDispatchLock.Free;
  FLock.Free;
  FSettled.Free;
  inherited Destroy;
end;

procedure TMCPServerState.SetReady(C: TMCPBaseClient);
begin
  FLock.Acquire;
  try
    FClient := C;
    FState  := lsReady;
    FError  := '';
    FNeedsAuth := False;
    if C <> nil then FInfo := C.ServerInfo;
  finally
    FLock.Release;
  end;
  FSettled.SetEvent;
end;

function TMCPServerState.Status: TMCPServerStatus;
begin
  FLock.Acquire;
  try
    Result.Name := FName;
    case FState of
      lsLoading: Result.State := 'connecting';
      lsReady:   Result.State := 'ready';
    else
      Result.State := 'failed';
    end;
    Result.ProtocolVersion := FInfo.ProtocolVersion;
    Result.Negotiation     := FInfo.Negotiation;
    Result.ServerName      := FInfo.Name;
    Result.ServerVersion   := FInfo.Version;
    Result.Error           := FError;
    Result.NeedsAuth       := FNeedsAuth and (FState = lsFailed);
    Result.Spec            := FSpec;
  finally
    FLock.Release;
  end;
end;

{ The state of a server of this name, or nil. A stopped one (StopMCPServer)
  only with IncludeRemoved: to the rest of the process it is not running. }
function FindServerState(const Name: string; IncludeRemoved: Boolean): TMCPServerState;
var
  i: Integer;
begin
  Result := nil;
  if GStates = nil then Exit;
  GStatesLock.Acquire;
  try
    for i := 0 to GStates.Count - 1 do
      if SameText(TMCPServerState(GStates[i]).Name, Name) and
         (IncludeRemoved or not TMCPServerState(GStates[i]).Removed) then
        Exit(TMCPServerState(GStates[i]));
  finally
    GStatesLock.Release;
  end;
end;

function MCPServerStatuses: TMCPServerStatusArray;
var
  i, n: Integer;
begin
  SetLength(Result, 0);
  if GStates = nil then Exit;
  GStatesLock.Acquire;
  try
    SetLength(Result, GStates.Count);
    n := 0;
    for i := 0 to GStates.Count - 1 do
      if not TMCPServerState(GStates[i]).Removed then
      begin
        Result[n] := TMCPServerState(GStates[i]).Status;
        Inc(n);
      end;
    SetLength(Result, n);
  finally
    GStatesLock.Release;
  end;
end;

function MCPServerStarted(const Name: string): Boolean;
begin
  Result := FindServerState(Name, False) <> nil;
end;

function MCPServerSpec(const S: TMCPServer): string;
begin
  Result := S.Cmd + #1 + S.Args + #1 + S.Env + #1 + BoolToStr(S.CodeMode, True);
end;

procedure TMCPServerState.SetFailed(const Err: string; NeedsAuth: Boolean);
begin
  FLock.Acquire;
  try
    FState := lsFailed;
    FError := Err;
    FNeedsAuth := NeedsAuth;
    { Keep FClient as-is -- if a prior connect had succeeded and the
      refresh subsequently failed, calls can still go through the old
      session until the next FreeMCPClients. The MCP HTTP client will
      surface its own error if the session has gone stale. }
  finally
    FLock.Release;
  end;
  FSettled.SetEvent;
end;

function TMCPServerState.Gen: Integer;
begin
  FLock.Acquire;
  try
    Result := FGen;
  finally
    FLock.Release;
  end;
end;

function TMCPServerState.IsCurrent(G: Integer): Boolean;
begin
  Result := Gen = G;
end;

function TMCPServerState.Removed: Boolean;
begin
  FLock.Acquire;
  try
    Result := FRemoved;
  finally
    FLock.Release;
  end;
end;

function TMCPServerState.OwnsTool(const T: TTool): Boolean;
var
  M: TMethod;
begin
  { HandlerObj is a method of an object, so a set one's Data is a live
    object; MCP tools point it at their TMCPToolDispatch. }
  M := TMethod(T.HandlerObj);
  Result := (M.Code <> nil) and (M.Data <> nil) and
            (TObject(M.Data) is TMCPToolDispatch) and
            (TMCPToolDispatch(M.Data).FState = Self);
end;

function TMCPServerState.SetReadyGen(C: TMCPBaseClient; G: Integer): Boolean;
begin
  FLock.Acquire;
  try
    Result := G = FGen;
  finally
    FLock.Release;
  end;
  if Result then SetReady(C);
end;

procedure TMCPServerState.SetFailedGen(const Err: string; NeedsAuth: Boolean; G: Integer);
begin
  if IsCurrent(G) then SetFailed(Err, NeedsAuth);
end;

function TMCPServerState.Retire(const Spec: string; Removed: Boolean): Integer;
var
  Old: TMCPBaseClient;
begin
  Old := nil;
  FLock.Acquire;
  try
    Inc(FGen);
    Result := FGen;
    if FClient <> nil then
    begin
      { a call on it holds the pointer: the last one frees it (EndCall) }
      if FInFlight > 0 then FRetired.Add(FClient) else Old := FClient;
      FClient := nil;
    end;
    FSpec := Spec;
    FNeedsAuth := False;
    FInfo := Default(TMCPServerInfo);
    FRemoved := Removed;
    if Removed then
    begin
      FState := lsFailed;
      FError := 'turned off or removed';
    end
    else
    begin
      FState := lsLoading;
      FError := '';
      { a call that arrives now waits for the new connect, as at boot }
      FSettled.ResetEvent;
    end;
  finally
    FLock.Release;
  end;
  if Removed then FSettled.SetEvent;
  { outside the lock: a stdio client's Free ends its process }
  if Old <> nil then Old.Free;
end;

procedure TMCPServerState.EndCall;
var
  Done: TList;
  i: Integer;
begin
  Done := nil;
  FLock.Acquire;
  try
    Dec(FInFlight);
    if (FInFlight = 0) and (FRetired.Count > 0) then
    begin
      Done := FRetired;
      FRetired := TList.Create;
    end;
  finally
    FLock.Release;
  end;
  if Done <> nil then
  begin
    for i := 0 to Done.Count - 1 do
      TMCPBaseClient(Done[i]).Free;
    Done.Free;
  end;
end;

function TMCPServerState.ResetForReconnect(const Spec: string): Boolean;
begin
  FLock.Acquire;
  try
    { only a failed connect, and never under a client a call may hold }
    Result := (FState = lsFailed) and (FClient = nil);
    if not Result then Exit;
    FState := lsLoading;
    FError := '';
    FNeedsAuth := False;
    FSpec := Spec;
    { a call that arrives now waits for this connect, as at boot }
    FSettled.ResetEvent;
  finally
    FLock.Release;
  end;
end;

function TMCPServerState.CallTool(const ToolName, ArgsJSON: string;
                                  out ErrMsg: string): string;
var
  Dummy: string;
begin
  Result := '';
  CallToolStructured(ToolName, ArgsJSON, Result, Dummy, ErrMsg);
end;

function TMCPServerState.CallToolStructured(const ToolName, ArgsJSON: string;
  out ResultText, ResultJSON, ErrMsg: string): Boolean;
var
  C: TMCPBaseClient;
  Compacted: string;
  S: TMCPLoadState;
  E: string;
begin
  Result := False;
  ResultText := '';
  ResultJSON := '';
  ErrMsg := '';
  FLock.Acquire;
  try
    C := FClient;
    S := FState;
    E := FError;
  finally
    FLock.Release;
  end;
  if S = lsLoading then
  begin
    { A tool listed from the cache can be called before the live connect
      has finished: a one-shot run's first reply comes in a second, an npx
      server takes several to start. Answering "retry in a moment" left
      the model to guess when; wait for the connect to settle instead --
      no longer than the connect itself may take -- and go on with
      whatever it settled to. }
    FSettled.WaitFor(LoadingCallWaitMs);
    FLock.Acquire;
    try
      C := FClient;
      S := FState;
      E := FError;
    finally
      FLock.Release;
    end;
  end;
  case S of
    lsLoading:
      begin
        ErrMsg := Format('mcp[%s] still connecting -- retry in a moment', [FName]);
        Exit;
      end;
    lsFailed:
      if C = nil then
      begin
        ErrMsg := Format('mcp[%s] unreachable: %s', [FName, E]);
        Exit;
      end;
    lsReady: ;
  end;
  { The client again, counted while the call is on it: a Retire since the
    read above (the server turned off, or started again with other
    settings) took it away, and one now keeps it alive until EndCall. }
  FLock.Acquire;
  try
    C := FClient;
    if C <> nil then Inc(FInFlight)
    else if FRemoved then ErrMsg := Format('mcp[%s] was turned off or removed', [FName])
    else if FState = lsLoading then ErrMsg := Format('mcp[%s] is starting again -- retry in a moment', [FName])
    else ErrMsg := Format('mcp[%s] client missing (internal bridge bug)', [FName]);
  finally
    FLock.Release;
  end;
  if C = nil then Exit;
  try
    Result := C.CallToolStructured(ToolName, ArgsJSON, ResultText, ResultJSON, ErrMsg);
  finally
    EndCall;
  end;
  if (not Result) and (ErrMsg = '') then ErrMsg := 'mcp call failed';
  { A tool result is re-sent on every later turn, so a row-shaped answer pays
    its JSON key repetition once per turn for the rest of the conversation.
    Rectangular results become a table; everything else is returned untouched
    (PasClaw.MCP.Compact holds the refusal rules).

    Only ResultText moves. ResultJSON keeps the server's original object, so
    structured consumers -- workflow chaining off structuredContent, the
    Studio result cards -- are unaffected. }
  if Result and FCompact and CompactifyResultText(ResultText, Compacted) then
    ResultText := Compacted;
end;

function TMCPServerState.FindDispatchFor(const ToolName: string): TMCPToolDispatch;
var
  i: Integer;
begin
  Result := nil;
  FDispatchLock.Acquire;
  try
    for i := 0 to FDispatches.Count - 1 do
      if TMCPToolDispatch(FDispatches[i]).FToolName = ToolName then
        Exit(TMCPToolDispatch(FDispatches[i]));
  finally
    FDispatchLock.Release;
  end;
end;

function TMCPServerState.AddDispatch(const ToolName: string): TMCPToolDispatch;
begin
  Result := TMCPToolDispatch.Create(Self, ToolName);
  FDispatchLock.Acquire;
  try
    FDispatches.Add(Result);
  finally
    FDispatchLock.Release;
  end;
end;

constructor TMCPToolDispatch.Create(State: TMCPServerState; const ToolName: string);
begin
  inherited Create;
  FState    := State;
  FToolName := ToolName;
end;

function TMCPToolDispatch.Handler(const ArgsJSON: string;
                                   out ErrMsg: string): string;
begin
  Result := FState.CallTool(FToolName, ArgsJSON, ErrMsg);
end;

function MCPCallStructured(const NamespacedName, ArgsJSON: string;
  out ResultText, ResultJSON, ErrMsg: string): Boolean;
var
  i, P: Integer;
  St, Found: TMCPServerState;
  Prefix, Bare: string;
begin
  Result := False;
  ResultText := '';
  ResultJSON := '';
  ErrMsg := '';
  if GStates = nil then
  begin
    ErrMsg := 'no MCP servers connected';
    Exit;
  end;
  { Match against the longest applicable server prefix. Server names can
    themselves contain underscores, so probe FName + '__' rather than
    splitting on the first '__'. The lookup holds GStatesLock; the call
    does not (a state is never freed while the process serves calls). }
  Found := nil;
  Bare := '';
  GStatesLock.Acquire;
  try
    for i := 0 to GStates.Count - 1 do
    begin
      St := TMCPServerState(GStates[i]);
      Prefix := St.Name + '__';
      if (Length(NamespacedName) > Length(Prefix)) and
         (Copy(NamespacedName, 1, Length(Prefix)) = Prefix) then
      begin
        Bare := Copy(NamespacedName, Length(Prefix) + 1, MaxInt);
        Found := St;
        Break;
      end;
    end;
  finally
    GStatesLock.Release;
  end;
  if Found <> nil then
  begin
    Result := Found.CallToolStructured(Bare, ArgsJSON, ResultText, ResultJSON, ErrMsg);
    Exit;
  end;
  { Fallback: no exact server-prefix match. This happens when a synthesized
    name (e.g. the replicate node's replicate__create_predictions) assumes a
    server name the operator didn't use. Resolve by the BARE tool name -- the
    part after the first '__' -- against any connected server that registered
    it, so a renamed Replicate MCP still runs. }
  P := Pos('__', NamespacedName);
  if P > 0 then
  begin
    Bare := Copy(NamespacedName, P + 2, MaxInt);
    GStatesLock.Acquire;
    try
      for i := 0 to GStates.Count - 1 do
      begin
        St := TMCPServerState(GStates[i]);
        if St.FindDispatchFor(Bare) <> nil then
        begin
          Found := St;
          Break;
        end;
      end;
    finally
      GStatesLock.Release;
    end;
    if Found <> nil then
    begin
      Result := Found.CallToolStructured(Bare, ArgsJSON, ResultText, ResultJSON, ErrMsg);
      Exit;
    end;
  end;
  ErrMsg := Format('no MCP tool named "%s" (no server prefix or bare-name match)', [NamespacedName]);
end;

function IsHttpUrl(const S: string): Boolean;
begin
  Result := (Length(S) >= 7) and
            ((LowerCase(Copy(S, 1, 7)) = 'http://') or
             ((Length(S) >= 8) and (LowerCase(Copy(S, 1, 8)) = 'https://')));
end;

{ mcp_servers[].env, `KEY=value` pairs separated by `;`, as the lines a
  child's environment takes. The caller frees the list. }
function MCPEnvLines(const Env: string): TStringList;
var
  Rest, Part: string;
  p: Integer;
begin
  Result := TStringList.Create;
  Rest := Env;
  while Rest <> '' do
  begin
    p := Pos(';', Rest);
    if p > 0 then begin Part := Copy(Rest, 1, p - 1); Rest := Copy(Rest, p + 1, MaxInt); end
    else begin Part := Rest; Rest := ''; end;
    Part := Trim(Part);
    if Pos('=', Part) > 1 then Result.Add(Part);
  end;
end;

{ The Authorization header for an HTTP server: what `mcp install` put in
  args, else an `Authorization` variable in env (docs/mcp.md). }
function HttpAuthOf(const S: TMCPServer): string;
var
  L: TStringList;
begin
  Result := S.Args;
  if Result <> '' then Exit;
  L := MCPEnvLines(S.Env);
  try
    Result := L.Values['Authorization'];
  finally
    L.Free;
  end;
end;

function NamespacedToolName(const Server, Tool: string): string;
begin
  Result := Server + '__' + Tool;
end;

procedure RegisterToolViaDispatch(Reg: TToolRegistry;
                                   const Server: string;
                                   const Tool: TMCPTool;
                                   Dispatch: TMCPToolDispatch;
                                   Deferred: Boolean;
                                   CodeMode: Boolean = False);
var
  Entry: TTool;
begin
  { Zeroed first: a stack record keeps whatever was there in every field
    not set below (Hidden, Category, ...), and the registry reads them. }
  Entry := Default(TTool);
  Entry.Name        := NamespacedToolName(Server, Tool.Name);
  Entry.Description := '[mcp:' + Server + '] ' + Tool.Description;
  Entry.Schema      := Tool.Schema;
  { Object-method dispatch -- no static slot indirection, no MaxBindings
    cap. The registry zeros Handler when HandlerObj is set elsewhere;
    here we point Handler at nil and rely on RunTool's "if Assigned
    HandlerObj" branch. }
  Entry.Handler     := nil;
  Entry.HandlerObj  := Dispatch.Handler;
  Entry.IsCore      := False;
  { RegisterDeferred drives progressive disclosure (Cfg.MCPProgressiveDisclosure):
    the dispatcher still resolves the tool, but ToProviderDefs strips it
    from the per-request `tools` array until tool_search reveals the
    name. The two-layer boot (cache then live connect) re-registers the
    same name -- the Deferred flag flows from the same Cfg field both
    times, so a tool revealed mid-session stays revealed (the registry's
    FRevealed set is keyed on name, not on TTool identity). The Deferred
    parameter is authoritative; do NOT set Entry.IsDeferred here, the
    plain Register clears it defensively for legacy stack-garbage
    safety. }
  { Code mode wins over deferral: the tool is reachable from scripts only
    and never becomes a schema, revealed or not. }
  if CodeMode then
    Reg.RegisterCodeMode(Entry)
  else
    Reg.RegisterDeferred(Entry, Deferred);
end;

{ ============================================================
  TMCPLoader -- one per MCP server, runs Connect+ListTools async.
  ============================================================ }

constructor TMCPLoader.Create(const ServerCfg: TMCPServer; Reg: TToolRegistry;
                              State: TMCPServerState; Deferred: Boolean;
                              ForceList: Boolean);
begin
  inherited Create({CreateSuspended=}True);
  FreeOnTerminate := False;
  FCfg    := ServerCfg;
  FDeferred := Deferred;
  FCodeMode := ServerCfg.CodeMode;
  FGen      := State.Gen;
  FForceList := ForceList;
  FReg    := Reg;
  FState  := State;
  FClient := nil;
  FDone   := TEvent.Create(nil, {ManualReset=}True, {InitialState=}False, '');
  FRegLock := TCriticalSection.Create;
end;

procedure TMCPLoader.FlushPendingRegistration;
begin
  FRegLock.Acquire;
  FRegLock.Release;
end;

destructor TMCPLoader.Destroy;
begin
  { Execute either transferred FClient to FState (and nulled FClient
    here) or failed before reaching that point -- in which case the
    client is still ours to free. }
  if FClient <> nil then begin FClient.Free; FClient := nil; end;
  FDone.Free;
  FRegLock.Free;
  inherited Destroy;
end;

{$IFDEF MSWINDOWS}
{ ole32 imports -- declared locally instead of pulling in Windows /
  Winapi.ActiveX so the bridge stays cross-compiler-friendly. WinHTTP
  (which System.Net.HttpClient uses under PASCLAW_NETHTTP) needs COM
  initialised on any thread that issues a request -- without it the
  WinHTTP proxy/cert/cred plumbing can't talk to the OS providers and
  every request fails with WINHTTP_NAME_NOT_RESOLVED (12007) even
  though main-thread requests against the same host succeed fine.
  Indy on FPC doesn't care, but the call is cheap and consistent. }
const
  COINIT_MULTITHREADED = $0;
function CoInitializeEx(pvReserved: Pointer; dwCoInit: LongWord): Integer; stdcall;
  external 'ole32.dll' name 'CoInitializeEx';
procedure CoUninitialize; stdcall;
  external 'ole32.dll' name 'CoUninitialize';
{$ENDIF}

procedure TMCPLoader.Execute;
var
  Tools: TMCPToolArray;
  Err: string;
  Dispatch: TMCPToolDispatch;
  i: Integer;
  Age: Int64;
begin
  try
  {$IFDEF MSWINDOWS}
  CoInitializeEx(nil, COINIT_MULTITHREADED);
  try
  {$ENDIF}
  try
    if IsHttpUrl(FCfg.Cmd) then
      FClient := TMCPHttpClient.Create(FCfg.Name, FCfg.Cmd, HttpAuthOf(FCfg))
    else
      FClient := TMCPStdioClient.Create(FCfg.Name, FCfg.Cmd, FCfg.Args, FCfg.Env);
    if Terminated then Exit;
    if not FClient.Connect(MCPConnectTimeoutMs, Err) then
    begin
      LogWarn('mcp[%s] connect failed: %s', [FCfg.Name, Err]);
      FState.SetFailedGen(Err, FClient.NeedsAuth, FGen);
      Exit;
    end;
    if Terminated then Exit;

    { TTL gate: a cache younger than MCPRefreshTTLSeconds is still good.
      Connect above established the live session so tool calls work --
      reuse the tools we already registered at startup and skip the
      expensive tools/list (Replicate's catalog is thousands of tools). }
    Age := CacheAgeSeconds(FCfg.Name);
    if (not FForceList) and (Age >= 0) and (Age < MCPRefreshTTLSeconds) then
    begin
      LogInfo('mcp[%s] cache fresh (%ds old < %ds TTL) -- reusing cached tools, skipping live tools/list',
              [FCfg.Name, Age, Int64(MCPRefreshTTLSeconds)]);
      { The client never listed these, but building a request can need
        their schemas (HTTP mirrors x-mcp-header arguments into headers). }
      if LoadCachedTools(FCfg.Name, Tools) then FClient.SetKnownTools(Tools);
      { stopped or started again meanwhile: the client goes with the loader }
      if FState.SetReadyGen(FClient, FGen) then FClient := nil;
      Exit;
    end;

    if not FClient.ListTools(Tools, Err) then
    begin
      LogWarn('mcp[%s] tools/list failed: %s', [FCfg.Name, Err]);
      FState.SetFailedGen(Err, FClient.NeedsAuth, FGen);
      Exit;
    end;
    LogInfo('mcp[%s] live connect OK (%d tools, MCP %s via %s)',
            [FCfg.Name, Length(Tools), FClient.ServerInfo.ProtocolVersion,
             FClient.ServerInfo.Negotiation]);
    { Cheap early-out before taking the lock. }
    if Terminated then Exit;

    { Registry mutation is the one shutdown-sensitive step: it writes FReg,
      which the caller frees right after FreeMCPClients returns. Hold
      FRegLock across the whole re-register + SetReady so a concurrent
      shutdown's FlushPendingRegistration blocks until we finish (bounded
      by registration time -- CPU only, no network), then re-check
      Terminated INSIDE the lock: if shutdown began before we acquired it,
      skip touching FReg entirely. Together with FreeMCPClients setting
      Terminated before the flush, this guarantees an abandoned loader
      never writes a freed registry. }
    FRegLock.Acquire;
    FState.FSwapLock.Acquire;
    try
      if Terminated then Exit;
      { Stopped or started again with other settings while this connected:
        its tools are not this server's now, and the client goes with the
        loader. Checked under FSwapLock, which Retire's take-back holds. }
      if not FState.IsCurrent(FGen) then
      begin
        LogDebug('mcp[%s] a connect for earlier settings finished -- discarded', [FCfg.Name]);
        Exit;
      end;
      { The cache too, only now: written before the check, a list that
        came in late for earlier settings replaced the new one's, and the
        next start registered the old tools from it (fresh, so not listed
        again). }
      SaveCachedTools(FCfg.Name, Tools);

      { Always re-register every live tool. Reuse the existing
        dispatch object (created in the cache pass) when one is
        present so HandlerObj pointer stability holds -- only the
        description and schema on the TTool entry change. Skipping
        re-registration when a cached entry exists would leave the
        registry stuck on yesterday's (possibly stale) description
        and inputSchema while the model continued to dispatch via
        the (live, working) dispatch object. Codex P2 on PR #141.
        FindDispatchFor + Register are both O(N); for several
        thousand tools that's an O(N²) one-time cost in the loader
        thread -- acceptable, but if it ever becomes noticeable
        promote FDispatches to a sorted TStringList. }
      for i := 0 to High(Tools) do
      begin
        Dispatch := FState.FindDispatchFor(Tools[i].Name);
        if Dispatch = nil then
          Dispatch := FState.AddDispatch(Tools[i].Name);
        RegisterToolViaDispatch(FReg, FCfg.Name, Tools[i], Dispatch, FDeferred, FCodeMode);
      end;

      { Ownership transferred to FState; clear ours so Destroy doesn't
        double-free. }
      if FState.SetReadyGen(FClient, FGen) then FClient := nil;
    finally
      FState.FSwapLock.Release;
      FRegLock.Release;
    end;
  except
    on E: Exception do
    begin
      (* Terminated: the process is shutting down and FreeMCPClients gave
         up waiting for this connect. The exit goes on around it -- units
         finalise, their state is freed -- so what it trips over is the
         teardown, not the server: a `serve` whose port was taken died
         that way, and "loader crashed: Access violation" sent the reader
         to the MCP server. *)
      if Terminated then
        LogDebug('mcp[%s] connect cut off by shutdown: %s', [FCfg.Name, E.Message])
      else
        LogWarn('mcp[%s] loader crashed: %s', [FCfg.Name, E.Message]);
      FState.SetFailedGen(E.Message, False, FGen);
    end;
  end;
  {$IFDEF MSWINDOWS}
  finally
    CoUninitialize;
  end;
  {$ENDIF}
  finally
    { Always signal completion so a bounded shutdown wait can proceed. }
    FDone.SetEvent;
  end;
end;

{ ============================================================
  Boot path.
  ============================================================ }

{ The per-server half of both entry points: state, cached tools, loader. }
function ConnectEach(const Servers: array of TMCPServer; Cfg: TConfig;
                     Reg: TToolRegistry; out AnyCodeMode: Boolean): TMCPClientList;
var
  i, j: Integer;
  CachedTools: TMCPToolArray;
  Loader: TMCPLoader;
  State: TMCPServerState;
  Dispatch: TMCPToolDispatch;
  CachedCount, CachedRegistered: Integer;
begin
  SetLength(Result, 0);
  CachedRegistered := 0;
  AnyCodeMode := False;
  for i := 0 to High(Servers) do
  begin
    if not Servers[i].Enabled then Continue;
    if Servers[i].CodeMode then AnyCodeMode := True;

    State := TMCPServerState.Create(Servers[i].Name, Cfg.MCPCompactResults);
    State.FSpec := MCPServerSpec(Servers[i]);
    GStatesLock.Acquire;
    try
      GStates.Add(State);
    finally
      GStatesLock.Release;
    end;

    { Cache pass: register cached tools with the state in lsLoading. }
    CachedCount := 0;
    if LoadCachedTools(Servers[i].Name, CachedTools) then
    begin
      for j := 0 to High(CachedTools) do
      begin
        Dispatch := State.AddDispatch(CachedTools[j].Name);
        RegisterToolViaDispatch(Reg, Servers[i].Name,
                                CachedTools[j], Dispatch,
                                Cfg.MCPProgressiveDisclosure,
                                Servers[i].CodeMode);
        Inc(CachedCount);
      end;
      if CachedCount > 0 then
        LogInfo('mcp[%s] cache hit: %d tool(s) registered (connecting in background)',
                [Servers[i].Name, CachedCount]);
      Inc(CachedRegistered, CachedCount);
    end;

    Loader := TMCPLoader.Create(Servers[i], Reg, State,
                                 Cfg.MCPProgressiveDisclosure);
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := Loader;
    Loader.Start;
  end;
  if CachedRegistered > 0 then
    LogDebug('mcp: %d cached tool(s) registered across %d server(s); waiting on background refresh',
             [CachedRegistered, Length(Result)]);
end;

function ConnectMCPServerList(const Servers: array of TMCPServer; Cfg: TConfig;
                              Reg: TToolRegistry): TMCPClientList;
var
  AnyCodeMode: Boolean;
begin
  Result := ConnectEach(Servers, Cfg, Reg, AnyCodeMode);
  if AnyCodeMode then RegisterCodeCatalogTool(Reg);
end;

function ConnectMCPServers(Cfg: TConfig; Reg: TToolRegistry): TMCPClientList;
var
  AnyCodeMode: Boolean;
begin
  Result := ConnectEach(Cfg.MCPServers, Cfg, Reg, AnyCodeMode);
  { Register tool_search whenever progressive disclosure is on. The
    discovery tool is the only path the model has to load schemas
    for the deferred MCP tools registered above. No-op when
    Cfg.MCPProgressiveDisclosure is False; safe even when zero MCP
    servers are configured (reports "No deferred tools" on every
    call). One registration point so every caller -- Cmd.Agent,
    Cmd.Serve, Cmd.Gateway, Cmd.TUI, the long-running TAgent -- gets
    it for free. }
  RegisterMCPDisclosureTools(Reg, Cfg);
  { code_catalog: the model's way to read a code-mode server's tools
    without a script. Registered whenever any enabled server is in code
    mode, independent of the disclosure flags. }
  if AnyCodeMode then RegisterCodeCatalogTool(Reg);
end;

function ConnectMCPServerLive(const Server: TMCPServer; Cfg: TConfig;
                              Reg: TToolRegistry): Boolean;
var
  One: array of TMCPServer;
  Started: TMCPClientList;
  i: Integer;
begin
  Result := False;
  if (Reg = nil) or (not Server.Enabled) or (Trim(Server.Name) = '') then Exit;
  if MCPServerStarted(Server.Name) then Exit;
  { stopped earlier in this process: its state comes back to life }
  if FindServerState(Server.Name, True) <> nil then
    Exit(RestartMCPServer(Server, Cfg, Reg));
  SetLength(One, 1);
  One[0] := Server;
  Started := ConnectMCPServerList(One, Cfg, Reg);
  GStatesLock.Acquire;
  try
    for i := 0 to High(Started) do GLateLoaders.Add(Started[i]);
  finally
    GStatesLock.Release;
  end;
  Result := Length(Started) > 0;
end;

function ReconnectMCPServer(const Server: TMCPServer; Cfg: TConfig;
                            Reg: TToolRegistry; out Why: string): Boolean;
var
  State: TMCPServerState;
  Loader: TMCPLoader;
begin
  Result := False;
  Why := '';
  if (Reg = nil) or (GStates = nil) then
  begin
    Why := 'MCP servers are not connected in this process';
    Exit;
  end;
  State := FindServerState(Server.Name, False);
  if State = nil then
  begin
    Why := Server.Name + ' was not started in this process';
    Exit;
  end;
  if not State.ResetForReconnect(MCPServerSpec(Server)) then
  begin
    Why := Server.Name + ' is connecting or connected already';
    Exit;
  end;
  LogInfo('mcp[%s] connecting again', [Server.Name]);
  Loader := TMCPLoader.Create(Server, Reg, State, Cfg.MCPProgressiveDisclosure);
  GStatesLock.Acquire;
  try
    GLateLoaders.Add(Loader);
  finally
    GStatesLock.Release;
  end;
  Loader.Start;
  Result := True;
end;

function StopMCPServer(const Name: string; Reg: TToolRegistry): Boolean;
var
  State: TMCPServerState;
  Taken: Integer;
begin
  Result := False;
  State := FindServerState(Name, False);
  if State = nil then Exit;
  Taken := 0;
  State.FSwapLock.Acquire;
  try
    State.Retire(State.Status.Spec, True);
    if Reg <> nil then Taken := Reg.UnregisterWhere(State.OwnsTool);
  finally
    State.FSwapLock.Release;
  end;
  LogInfo('mcp[%s] stopped -- %d tool(s) taken back', [State.Name, Taken]);
  Result := True;
end;

function RestartMCPServer(const Server: TMCPServer; Cfg: TConfig;
                          Reg: TToolRegistry): Boolean;
var
  State: TMCPServerState;
  Loader: TMCPLoader;
  Taken: Integer;
begin
  Result := False;
  if (Reg = nil) or (Cfg = nil) or (not Server.Enabled) then Exit;
  State := FindServerState(Server.Name, True);
  if State = nil then Exit;
  State.FSwapLock.Acquire;
  try
    State.Retire(MCPServerSpec(Server), False);
    { whatever name they went under -- a rename by case included }
    Taken := Reg.UnregisterWhere(State.OwnsTool);
  finally
    State.FSwapLock.Release;
  end;
  LogInfo('mcp[%s] starting again with its saved settings -- %d tool(s) taken back until it lists them',
          [Server.Name, Taken]);
  { created after the Retire: it connects for the new generation }
  Loader := TMCPLoader.Create(Server, Reg, State, Cfg.MCPProgressiveDisclosure, True);
  GStatesLock.Acquire;
  try
    GLateLoaders.Add(Loader);
  finally
    GStatesLock.Release;
  end;
  Loader.Start;
  if Server.CodeMode then RegisterCodeCatalogTool(Reg);
  Result := True;
end;

procedure FreeMCPClients(var Clients: TMCPClientList);
const
  { Per-loader budget. A finished or fresh-cache loader signals DoneEvent
    almost immediately; only one still blocked in a network call waits the
    full budget before being abandoned. Bounds exit instead of a 30s
    connect WaitFor. }
  ShutdownWaitMs = 1000;
var
  i, j: Integer;
  Loader: TMCPLoader;
  Abandoned: Boolean;
begin
  Abandoned := False;
  { Servers connected after boot are drained with the boot list. }
  GStatesLock.Acquire;
  try
    if GLateLoaders.Count > 0 then
    begin
      i := Length(Clients);
      SetLength(Clients, i + GLateLoaders.Count);
      for j := 0 to GLateLoaders.Count - 1 do
        Clients[i + j] := TThread(GLateLoaders[j]);
      GLateLoaders.Clear;
    end;
  finally
    GStatesLock.Release;
  end;
  for i := 0 to High(Clients) do
    if Clients[i] <> nil then
    begin
      Loader := TMCPLoader(Clients[i]);
      { Order matters: set Terminated, THEN flush. After the flush returns,
        any registration that was in flight has finished and -- because
        Terminated is now set and the registration block re-checks it under
        FRegLock -- the loader will never write FReg again. Only then is it
        safe for the abandon branch to let the caller free the registry.
        The flush blocks at most for a registration pass (CPU only); it
        never waits on the network. }
      Loader.Terminate;
      Loader.FlushPendingRegistration;
      if Loader.DoneEvent.WaitFor(ShutdownWaitMs) = wrSignaled then
      begin
        Loader.WaitFor;
        Loader.Free;
      end
      else
      begin
        { Still blocked in a network call (Connect/ListTools -- neither
          touches FReg). Don't hang the app on exit: hand the thread to the
          OS (FreeOnTerminate) and abandon it. The flush above + the
          Terminated re-check guarantee it can't write the about-to-be-freed
          registry; it self-frees when the call returns. }
        Loader.FreeOnTerminate := True;
        Abandoned := True;
      end;
    end;
  SetLength(Clients, 0);

  { Server states (and their owned dispatch objects + clients) are
    referenced from the registry via HandlerObj pointers; freeing them
    here invalidates those entries, but the caller is tearing the whole
    agent down so the registry is going too.

    When a loader was abandoned, skip this: that loader still references
    its TMCPServerState, so freeing it would risk a use-after-free. The
    process is exiting, so the leak is reclaimed by the OS momentarily. }
  if not Abandoned then
  begin
    GStatesLock.Acquire;
    try
      for i := 0 to GStates.Count - 1 do
        TMCPServerState(GStates[i]).Free;
      GStates.Clear;
    finally
      GStatesLock.Release;
    end;
  end;
end;

(* PasClaw.MCP.Server's MCPRawToolCall: a server__tool's own tools/call
   result, for the gateway's /mcp to pass on whole. T is one when its
   HandlerObj is a TMCPToolDispatch's, as OwnsTool reads it. *)
function BridgeRawToolCall(const T: TTool; const ArgsJSON: string;
  out ResultJSON, ErrMsg: string): Boolean;
var
  M: TMethod;
  D: TMCPToolDispatch;
  Text: string;
begin
  ResultJSON := '';
  ErrMsg := '';
  M := TMethod(T.HandlerObj);
  Result := (M.Code <> nil) and (M.Data <> nil) and
            (TObject(M.Data) is TMCPToolDispatch);
  if not Result then Exit;
  D := TMCPToolDispatch(M.Data);
  { False with ResultJSON set is an isError result: passed on as it is }
  D.FState.CallToolStructured(D.FToolName, ArgsJSON, Text, ResultJSON, ErrMsg);
end;

initialization
  MCPRawToolCall := BridgeRawToolCall;
  GStates := TList.Create;
  GStatesLock := TCriticalSection.Create;
  GLateLoaders := TList.Create;

finalization
  GLateLoaders.Free;
  GStatesLock.Free;
  GStates.Free;

end.
