{
  PasClaw.Tools.Registry - register/lookup/dispatch built-in and skill-supplied
  tools. Thread-safety isn't critical for the CLI (single-process), but we keep
  the same API shape as pkg/tools/registry.go so a multi-channel gateway can
  use it later.
}
unit PasClaw.Tools.Registry;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes, SyncObjs,
  PasClaw.Utils,            { canonical TStringArray (Delphi side) }
  PasClaw.Tools.Types,
  PasClaw.Providers.Types,
  PasClaw.Permissions;   { TAskAnswer -- GAskOperator }

type
  {$IFNDEF FPC}
  { Delphi's RTL doesn't declare TStringArray (FPC's SysUtils does). Alias the
    one canonical definition in PasClaw.Utils so every unit's TStringArray is
    the SAME type identity -- otherwise dcc64 rejects cross-unit array passes
    (E2010/E2250). }
  TStringArray = PasClaw.Utils.TStringArray;
  {$ENDIF}

  (* A tool call routed through the SAME gates the agent loop applies --
     plan/space-mode refusal, hooks, preflight, promptware, the output cap
     -- rather than straight into Registry.RunTool.

     Exists for the execute_code tool RPC. A script's `pasclaw __tool`
     used to reach RunTool directly, so a plan-mode turn could mutate
     through a script and no hook ever saw the call. PasClaw.Tools.ToolLoop
     implements this over its own DispatchOneToolCall and installs
     GCaptureDispatcher; a tool handler that wants to dispatch on the
     loop's behalf calls it ON THE DISPATCHING THREAD (where the loop has
     published its config) and hands the result to whatever runs later on
     other threads. nil when no loop is dispatching -- a registry-only
     caller, such as a test harness, keeps the old RunTool path. *)
  IToolDispatcher = interface
    ['{2E7B4C1A-9D3F-4E6B-8A5C-1F0D7B3E9A21}']
    function DispatchTool(const Name, ArgsJSON: string; out ErrMsg: string): string;
  end;
  TCaptureDispatcherFn = function: IToolDispatcher;

  (* A dispatcher that can go on serving once the turn it was captured in
     has moved on: an execute_code script that was sent to the background
     keeps calling tools through it.

     The dispatcher a turn hands out holds that turn's ways of asking,
     stopping and reporting -- pointers into a request that ends with the
     turn. ForBackground gives a second dispatcher with the same registry,
     session, workspace and rules and none of those pointers:
       - Stopped answers whether the job has been stopped; a call made
         after that is refused, and a tool that polls for a cancel sees it;
       - a permission "ask" is put to GBackgroundAsk, in the job's name,
         when a surface has installed one; nobody is asked otherwise, and
         unanswered is refused;
       - the mode is the session's mode at the moment of each call, not
         the mode of the turn that started the script;
       - hooks that belong to one turn (TPasClawHook.TurnBound) are left
         out, the others run as before;
       - Note is told of every call: the tool, its arguments, and how it
         ended ('ok: N chars', 'refused: ...', 'error: ...'). *)
  TToolStoppedFn = function: Boolean of object;
  TToolCallNoteFn = procedure(const Name, ArgsJSON, Outcome: string) of object;
  IBackgroundableDispatcher = interface
    ['{5A0B6C2D-13F7-4B8E-9C41-7D2E8F6A0B93}']
    function ForBackground(const JobHandle: string; Stopped: TToolStoppedFn;
                           Note: TToolCallNoteFn): IToolDispatcher;
  end;
  (* Who puts a background job's permission question to a person: the
     gateway, over its event feed. Blocks until answered, the timeout, or
     Stopped says the job is over. aaNobody when nobody could be shown it. *)
  TBackgroundAskFn = function(const ToolName, ArgsJSON, Resource, Reason,
    JobHandle: string; Stopped: TToolStoppedFn): TAskAnswer of object;
  { A dispatcher with the same gates and no loop behind it: the rules in
    policies.json / config.json apply, plan and space mode do not (there is
    no turn), and an `ask` is refused -- nobody is there to answer. For a
    caller that dispatches on its own, such as a workflow run from cron,
    the web UI or an MCP client. Installed by PasClaw.Tools.ToolLoop. }
  THeadlessDispatcherFn = function(Reg: TObject): IToolDispatcher;

  (* The admission half of the gates, for a caller that must make the call
     itself -- a workflow's MCP node needs MCPCallStructured's JSON, which a
     text-only DispatchTool cannot hand back. Admit runs the mode gates, the
     permission rules (asking where there is someone to ask) and the
     BeforeToolCall hooks; Finish runs AfterToolResult and the promptware
     scan over the text. DispatchChecked is DispatchTool for a caller that must
     tell a refusal from a result -- a workflow, which would otherwise feed
     "refused: ..." to its next node as data. The loop's dispatcher
     implements both interfaces. *)
  IToolGate = interface
    ['{7C1D2E3F-4A5B-4C6D-9E8F-0A1B2C3D4E5F}']
    function Admit(const Name, ArgsJSON: string; out Refusal: string): Boolean;
    procedure Finish(const Name, ArgsJSON: string; var ResultText, ErrMsg: string);
    { Dispatch, through every gate, reporting a refusal as Refused (the
      refusal is the result) rather than as a successful call. }
    function DispatchChecked(const Name, ArgsJSON: string; out Refused: Boolean;
                             out ErrMsg: string): string;
  end;

  (* Tools whose set changes while the process runs -- saved workflows,
     each its own tool. Asked on every lookup, so a tool saved, approved or
     deleted by any process is there (or gone) on the next call with no
     restart; the source caches. Static tools win a name clash. *)
  TDynamicToolsFn = function: TToolList;
  { Named, so the field and a copy of it are one type under dcc64. }
  TDynamicToolsFnArray = array of TDynamicToolsFn;

  { TToolRegistry.UnregisterWhere's test: True for a tool to take back. }
  TToolOwnedTest = function(const T: TTool): Boolean of object;

  TToolRegistry = class
  private
    FTools: TToolList;
    FDeferLongTail: Boolean;
    { Set of tool names whose IsDeferred=True has been overridden by a
      tool_search reveal. Names are looked up case-sensitively (matches
      Find) and only consulted when filtering ToProviderDefs. Stored
      separately from FTools so a re-register from the MCP bridge's
      live-connect pass can replace the TTool record without us losing
      track of which names the model has already pulled. }
    FRevealed: TStringArray;
    { Background MCP loaders (PasClaw.MCP.Bridge) call Register after
      ConnectMCPServers has already returned; gateway worker threads
      may be reading the same array via Find / ToProviderDefs at the
      same time. One CS guards every method's data-access phase.
      RunTool releases the lock before invoking the handler so a slow
      tool (HTTP MCP call, shell-out) can't block parallel reads. }
    FLock:  TCriticalSection;
    FDynamic: TDynamicToolsFnArray;
    FBackgroundJobs: TObject;
    function IsRevealedLocked(const Name: string): Boolean;
    function DynamicTools: TToolList;
    procedure RegisterImpl(const T: TTool);
  public
    constructor Create;
    destructor  Destroy; override;
    { Register a tool. Defensively zeroes T.IsDeferred so legacy
      stack-built records (RegisterFSTools, RegisterShellTool, every
      TPasClawTool subclass) that never touched the new field don't
      get accidentally hidden from ToProviderDefs by stack garbage.
      The MCP bridge -- the only legitimate IsDeferred=True source --
      routes through RegisterDeferred instead, which preserves the
      explicit value. This mirrors the existing HandlerObj defensive
      clear: same risk shape, same fix shape. }
    procedure Register(const T: TTool);
    { Register a hidden back-compat alias (old tool name -> same handler).
      Dispatches normally via Find / RunTool but is skipped by
      ToProviderDefs, so the model only ever sees the new canonical name. }
    procedure RegisterHidden(const T: TTool);
    { Register a tool with an explicit IsDeferred override. Used by
      PasClaw.MCP.Bridge when Cfg.MCPProgressiveDisclosure is on so
      newly-registered MCP tools are stripped from ToProviderDefs
      until tool_search reveals them. Callers must NOT also set
      T.IsDeferred -- the Deferred parameter is authoritative. }
    procedure RegisterDeferred(const T: TTool; Deferred: Boolean);
    { Register a code-mode tool: dispatchable, never a provider schema,
      never surfaced by tool_search. See TTool.CodeMode. }
    procedure RegisterCodeMode(const T: TTool);
    { Register a standing agent's tool that an ordinary chat finds with
      tool_search and may call only with the operator's say-so. See
      TTool.AskOutsideAgents and AgentTurnProbe. }
    procedure RegisterAskOutsideAgents(const T: TTool);
    { When True, any tool matching ToolIsLongTail registers DEFERRED no
      matter which entry point it came through. Set once, by the disclosure
      registration, instead of asking ~10 call sites to remember: the spawn
      tools register AFTER disclosure runs, so a one-shot sweep missed them
      and the saving looked half-applied. Order-independence is the point. }
    property DeferLongTail: Boolean read FDeferLongTail write FDeferLongTail;
    (* The background-job coordinator whose tools are registered here
       (PasClaw.Agent.SubagentBg), or nil. Not owned. `spawn` on this
       registry runs through it, so a running spawn can be sent to the
       background. Held here rather than looked up by registry address:
       a registry freed and another made at the same address would have
       found the old one's coordinator. *)
    property BackgroundJobs: TObject read FBackgroundJobs write FBackgroundJobs;
    { Add a live source of tools (see TDynamicToolsFn). Adding the same
      source twice is a no-op. }
    procedure AddDynamicSource(Fn: TDynamicToolsFn);
    function  Find(const Name: string; out T: TTool): Boolean;
    { Find among the registered tools only, never asking a live source --
      for a live source itself, which would otherwise recurse. }
    function  FindStatic(const Name: string; out T: TTool): Boolean;
    function  Names: TStringArray;
    function  Count: Integer;
    function  ToProviderDefs: TToolDefinitionArray;
    function  RunTool(const Name, ArgsJSON: string; out ErrMsg: string): string;
    (* Take back every registered tool Owned says yes to -- an MCP server's
       own, when it is turned off, removed or started again with other
       settings. By owner, not by its "<name>__" prefix: that prefix is
       also the start of a server named "<name>__x"'s tools. Returns how
       many went. Revealed names stay revealed, so a server's tools that
       come back are not hidden again. Owned runs under the registry's
       lock and must not call back into it. *)
    function  UnregisterWhere(Owned: TToolOwnedTest): Integer;
    { Up to 3 similar registered names for an unknown-tool error ('' when
      nothing plausible). Public for tests. }
    function  SimilarToolNames(const Name: string): string;
    { Progressive-disclosure surface (PasClaw.MCP.Disclosure / tool_search).

      DeferredNames returns the registered tool names whose IsDeferred is
      still True (haven't been revealed yet) -- the source list a discovery
      tool uses to populate its name-only index.

      DeferredFind returns the full TTool for a deferred name so tool_search
      can hand the schema back to the model.

      Reveal moves the name into the revealed set so the NEXT ToProviderDefs
      call includes it -- the model can then invoke the tool through the
      normal tool-call path. Idempotent; calling on an undeclared name is
      a silent no-op so a model that calls tool_search with stale names
      can't wedge the registry. }
    function  DeferredNames: TStringArray;
    function  DeferredFind(const Name: string; out T: TTool): Boolean;
    procedure Reveal(const Name: string);
    { True once any deferred tool has been revealed (FRevealed non-empty).
      Lets tool_search distinguish "deferred set empty because all MCP tools
      are revealed + active" from "empty because none ever loaded". }
    function  AnyRevealed: Boolean;
    (* Code-mode surface. CodeModeNames lists every code-mode tool;
       CodeModeCatalog renders those whose name starts with
       "<ServerPrefix>__" (every one when '') as a JSON array of objects
       with name, server, description and schema -- what `code_catalog`
       and `tool --catalog` return to a script. *)
    function  CodeModeNames: TStringArray;
    function  CodeModeCatalog(const ServerPrefix: string): string;
  end;

var
  { Installed by PasClaw.Tools.ToolLoop at initialization. See IToolDispatcher. }
  GCaptureDispatcher: TCaptureDispatcherFn = nil;
  GHeadlessDispatcher: THeadlessDispatcherFn = nil;
  { Installed by the gateway while it runs; nil elsewhere. See
    IBackgroundableDispatcher. }
  GBackgroundAsk: TBackgroundAskFn = nil;

type
  { Ask the operator of the turn dispatching on this thread, through the
    same asker a permission rule's `ask` uses (the web UI's in-chat card,
    the TUI footer, the CLI prompt, ACP's request_permission). For a tool
    whose own work needs a yes -- workflow_save asks before a workflow
    becomes a tool. aaNobody when no turn is dispatching here or it has no
    asker; aaAllowSession without asking when the operator already allowed
    this tool on this resource for the session. }
  TAskOperatorFn = function(const ToolName, ArgsJSON, Resource, Reason: string): TAskAnswer;

var
  { Installed by PasClaw.Tools.ToolLoop, which sits above this unit. }
  GAskOperator: TAskOperatorFn = nil;

type
  TAgentTurnProbe = function: Boolean;

var
  (* Is the turn on this thread a standing agent's? Installed by
     PasClaw.Agents.Tools (which knows the calling agent); unset, nothing
     is an agent turn. *)
  AgentTurnProbe: TAgentTurnProbe = nil;

function IsAgentTurn: Boolean;

type
  (* Does this call need the operator's say-so beyond its permissions
     rules? '' = no; otherwise the reason, shown with the question. For a
     call that is not a whole tool's worth of power -- the desktop tool's
     team_up action, say, where tiling windows asks nothing. Installed by
     PasClaw.Projects.Tools; consulted by the tool loop's permission gate
     on a turn that is not a standing agent's, when no rule has spoken. *)
  TConsentProbe = function(const ToolName, ArgsJSON: string): string;

var
  ConsentProbe: TConsentProbe = nil;

(* Did the call running on this thread come through the tool loop's
   permission gate -- every rule satisfied, every question answered yes?
   Set by the dispatcher for exactly as long as the tool runs. A tool that
   needs the operator's say-so refuses a call that did not: PasClaw's MCP
   server calls RunTool directly, and there is no one there to ask. *)
procedure SetDispatchGatePassed(Value: Boolean);
function DispatchGatePassed: Boolean;

implementation

threadvar
  GGatePassed: Boolean;

procedure SetDispatchGatePassed(Value: Boolean);
begin
  GGatePassed := Value;
end;

function DispatchGatePassed: Boolean;
begin
  Result := GGatePassed;
end;

function IsAgentTurn: Boolean;
begin
  Result := Assigned(AgentTurnProbe) and AgentTurnProbe();
end;

{ An AskOutsideAgents tool, on a turn that is not a standing agent's:
  searchable rather than listed, the way a deferred tool is. }
function DeferredHere(const T: TTool): Boolean;
begin
  Result := T.AskOutsideAgents and not IsAgentTurn;
end;

constructor TToolRegistry.Create;
begin
  inherited Create;
  SetLength(FTools, 0);
  FLock := TCriticalSection.Create;
end;

destructor TToolRegistry.Destroy;
begin
  FLock.Free;
  inherited Destroy;
end;

procedure TToolRegistry.RegisterImpl(const T: TTool);
var
  i: Integer;
  Stored: TTool;
begin
  Stored := T;
  { Defensive zero: legacy callers build `T: TTool` on the stack and
    set Handler without ever touching the new HandlerObj field, which
    leaves it pointing at stack garbage. RunTool's
    `if Assigned(T.HandlerObj)` then either misroutes the call or
    crashes. If Handler is set, the caller intended function-pointer
    dispatch -- clear HandlerObj. TPasClawTool installs always set
    Handler := nil first, so this branch doesn't fire for them. }
  if Assigned(Stored.Handler) then
  begin
    TMethod(Stored.HandlerObj).Code := nil;
    TMethod(Stored.HandlerObj).Data := nil;
  end;
  { Long-tail deferral applied HERE so it cannot depend on registration
    order or on a call site remembering RegisterDeferred. }
  if FDeferLongTail and ToolIsLongTail(Stored.Name) then
    Stored.IsDeferred := True;
  { Same risk, same medicine, one field later: SerialOnly is read by the
    parallel batcher, and the same legacy callers that never touched
    HandlerObj do not touch it either -- it would be whatever the stack
    held. Derive it from the authoritative list instead of trusting the
    incoming record, so an unassigned field cannot decide whether a tool
    runs concurrently. ToolIsSerialOnly is the one place that knows. }
  Stored.SerialOnly := ToolIsSerialOnly(Stored.Name);
  FLock.Acquire;
  try
    for i := 0 to High(FTools) do
      if FTools[i].Name = Stored.Name then
      begin
        FTools[i] := Stored;
        Exit;
      end;
    SetLength(FTools, Length(FTools) + 1);
    FTools[High(FTools)] := Stored;
  finally
    FLock.Release;
  end;
end;

procedure TToolRegistry.Register(const T: TTool);
var
  Modified: TTool;
begin
  Modified := T;
  { Same risk shape as the HandlerObj defensive clear in RegisterImpl:
    legacy callers (RegisterFSTools, RegisterShellTool, every
    TPasClawTool subclass) build T: TTool on the stack and never
    touched the new IsDeferred field. Stack garbage there would let
    ToProviderDefs silently drop a core tool from the provider's
    tools array even when MCP progressive disclosure is off. Force
    False here; MCP -- the only legitimate IsDeferred=True path --
    goes through RegisterDeferred instead. }
  Modified.IsDeferred := False;
  { Same defensive clear for the Hidden alias flag -- legacy stack-built
    records never set it, so garbage there could silently drop a core tool
    from ToProviderDefs. Aliases go through RegisterHidden instead. }
  Modified.Hidden := False;
  Modified.CodeMode := False;
  Modified.AskOutsideAgents := False;
  RegisterImpl(Modified);
end;

procedure TToolRegistry.RegisterAskOutsideAgents(const T: TTool);
var
  Modified: TTool;
begin
  Modified := T;
  Modified.IsDeferred := False;
  Modified.Hidden     := False;
  Modified.CodeMode   := False;
  Modified.AskOutsideAgents  := True;
  RegisterImpl(Modified);
end;

procedure TToolRegistry.RegisterHidden(const T: TTool);
{ Register a back-compat alias: dispatches via Find / RunTool but is hidden
  from ToProviderDefs so the model only sees the new canonical name. }
var
  Modified: TTool;
begin
  Modified := T;
  Modified.IsDeferred := False;
  Modified.Hidden     := True;
  Modified.CodeMode   := False;
  Modified.AskOutsideAgents  := False;
  RegisterImpl(Modified);
end;

procedure TToolRegistry.RegisterDeferred(const T: TTool; Deferred: Boolean);
var
  Modified: TTool;
begin
  Modified := T;
  Modified.IsDeferred := Deferred;
  { Cleared like every other Register* does: aliases come only through
    RegisterHidden. The MCP bridge registers through here with a TTool
    built on the stack, and a garbage Hidden kept the tool out of
    ToProviderDefs for good -- absent with disclosure off, and never
    sent even after tool_search revealed it. }
  Modified.Hidden     := False;
  Modified.CodeMode   := False;
  Modified.AskOutsideAgents  := False;
  RegisterImpl(Modified);
end;

procedure TToolRegistry.RegisterCodeMode(const T: TTool);
var
  Modified: TTool;
begin
  Modified := T;
  { Deferred keeps it out of ToProviderDefs through the existing filter;
    CodeMode keeps it out of DeferredNames / DeferredFind so tool_search
    cannot list or reveal it, and makes the provider filter ignore a
    stale reveal. }
  Modified.IsDeferred := True;
  Modified.Hidden     := False;
  Modified.CodeMode   := True;
  Modified.AskOutsideAgents  := False;
  RegisterImpl(Modified);
end;

procedure TToolRegistry.AddDynamicSource(Fn: TDynamicToolsFn);
var
  i: Integer;
begin
  if not Assigned(Fn) then Exit;
  FLock.Acquire;
  try
    for i := 0 to High(FDynamic) do
      if @FDynamic[i] = @Fn then Exit;
    SetLength(FDynamic, Length(FDynamic) + 1);
    FDynamic[High(FDynamic)] := Fn;
  finally
    FLock.Release;
  end;
end;

{ Every live source's tools, minus any whose name a static tool has, and
  never deferred, hidden or code-mode. The sources are called OUTSIDE the
  lock: they read the disk. }
function TToolRegistry.DynamicTools: TToolList;
var
  Srcs: TDynamicToolsFnArray;
  Got: TToolList;
  i, j, k: Integer;
  Clash: Boolean;
begin
  Result := nil;
  FLock.Acquire;
  try
    Srcs := Copy(FDynamic);
  finally
    FLock.Release;
  end;
  for i := 0 to High(Srcs) do
  begin
    Got := Srcs[i]();
    for j := 0 to High(Got) do
    begin
      FLock.Acquire;
      try
        Clash := False;
        for k := 0 to High(FTools) do
          if FTools[k].Name = Got[j].Name then begin Clash := True; Break; end;
      finally
        FLock.Release;
      end;
      for k := 0 to High(Result) do
        if Result[k].Name = Got[j].Name then begin Clash := True; Break; end;
      if Clash then Continue;
      Got[j].IsDeferred := False;
      Got[j].Hidden := False;
      Got[j].CodeMode := False;
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := Got[j];
    end;
  end;
end;

function TToolRegistry.FindStatic(const Name: string; out T: TTool): Boolean;
var
  i: Integer;
begin
  FLock.Acquire;
  try
    for i := 0 to High(FTools) do
      if FTools[i].Name = Name then
      begin
        T := FTools[i];
        Exit(True);
      end;
    Result := False;
  finally
    FLock.Release;
  end;
end;

function TToolRegistry.Find(const Name: string; out T: TTool): Boolean;
var
  i: Integer;
  Dyn: TToolList;
begin
  FLock.Acquire;
  try
    for i := 0 to High(FTools) do
      if FTools[i].Name = Name then
      begin
        T := FTools[i];
        Exit(True);
      end;
    Result := False;
    if Length(FDynamic) = 0 then Exit;
  finally
    FLock.Release;
  end;
  Dyn := DynamicTools;
  for i := 0 to High(Dyn) do
    if Dyn[i].Name = Name then
    begin
      T := Dyn[i];
      Exit(True);
    end;
end;

function TToolRegistry.Names: TStringArray;
var
  i, k: Integer;
  Dyn: TToolList;
begin
  FLock.Acquire;
  try
    { Skip hidden back-compat aliases. Names feeds model-facing listings --
      the subagent '*' expansion (BuildFilteredRegistry), the MCP server's
      tools/list, the TUI/CLI tool rosters -- so an alias here would re-
      surface the old fs_* name the Hidden flag exists to suppress. Dispatch
      goes through Find (which still resolves hidden names), so back-compat
      is unaffected. }
    SetLength(Result, Length(FTools));
    k := 0;
    for i := 0 to High(FTools) do
      if not FTools[i].Hidden then
      begin
        Result[k] := FTools[i].Name;
        Inc(k);
      end;
    SetLength(Result, k);
  finally
    FLock.Release;
  end;
  Dyn := DynamicTools;
  for i := 0 to High(Dyn) do
  begin
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := Dyn[i].Name;
  end;
end;

function TToolRegistry.UnregisterWhere(Owned: TToolOwnedTest): Integer;
var
  i, j: Integer;
begin
  Result := 0;
  if not Assigned(Owned) then Exit;
  FLock.Acquire;
  try
    j := 0;
    for i := 0 to High(FTools) do
      if Owned(FTools[i]) then
        Inc(Result)
      else
      begin
        if j <> i then FTools[j] := FTools[i];
        Inc(j);
      end;
    SetLength(FTools, j);
  finally
    FLock.Release;
  end;
end;

function TToolRegistry.Count: Integer;
begin
  FLock.Acquire;
  try
    Result := Length(FTools);
  finally
    FLock.Release;
  end;
  Result := Result + Length(DynamicTools);
end;

function TToolRegistry.AnyRevealed: Boolean;
begin
  FLock.Acquire;
  try
    Result := Length(FRevealed) > 0;
  finally
    FLock.Release;
  end;
end;

function TToolRegistry.IsRevealedLocked(const Name: string): Boolean;
var
  i: Integer;
begin
  for i := 0 to High(FRevealed) do
    if FRevealed[i] = Name then Exit(True);
  Result := False;
end;

function TToolRegistry.ToProviderDefs: TToolDefinitionArray;
var
  i, k: Integer;
  Dyn: TToolList;
begin
  FLock.Acquire;
  try
    SetLength(Result, Length(FTools));
    k := 0;
    for i := 0 to High(FTools) do
    begin
      { Progressive-disclosure filter: skip tools the bridge marked
        deferred unless tool_search has since revealed the name. This
        keeps the provider's per-request `tools` array small (and the
        token bill low) while leaving the dispatcher unchanged. }
      if FTools[i].IsDeferred and (not IsRevealedLocked(FTools[i].Name)) then
        Continue;
      { Hidden back-compat aliases dispatch but never reach the model's
        tool list -- only the new canonical name is advertised. }
      if FTools[i].Hidden then
        Continue;
      { Code-mode tools are called from scripts, never as provider tools
        -- and a reveal recorded before a server flipped to code mode must
        not resurrect the schema. }
      if FTools[i].CodeMode then
        Continue;
      { A standing agent's tool on an ordinary chat's turn: listed once
        tool_search has revealed it, like a deferred one. }
      if DeferredHere(FTools[i]) and (not IsRevealedLocked(FTools[i].Name)) then
        Continue;
      Result[k].Name        := FTools[i].Name;
      Result[k].Description := FTools[i].Description;
      Result[k].Schema      := FTools[i].Schema;
      Inc(k);
    end;
    SetLength(Result, k);
  finally
    FLock.Release;
  end;
  Dyn := DynamicTools;
  for i := 0 to High(Dyn) do
  begin
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)].Name        := Dyn[i].Name;
    Result[High(Result)].Description := Dyn[i].Description;
    Result[High(Result)].Schema      := Dyn[i].Schema;
  end;
end;

function TToolRegistry.DeferredNames: TStringArray;
var
  i, k: Integer;
begin
  FLock.Acquire;
  try
    SetLength(Result, Length(FTools));
    k := 0;
    for i := 0 to High(FTools) do
      if (FTools[i].IsDeferred or DeferredHere(FTools[i])) and (not FTools[i].CodeMode)
         and (not IsRevealedLocked(FTools[i].Name)) then
      begin
        Result[k] := FTools[i].Name;
        Inc(k);
      end;
    SetLength(Result, k);
  finally
    FLock.Release;
  end;
end;

function TToolRegistry.CodeModeNames: TStringArray;
var
  i, k: Integer;
begin
  FLock.Acquire;
  try
    SetLength(Result, Length(FTools));
    k := 0;
    for i := 0 to High(FTools) do
      if FTools[i].CodeMode then
      begin
        Result[k] := FTools[i].Name;
        Inc(k);
      end;
    SetLength(Result, k);
  finally
    FLock.Release;
  end;
end;

function CodeModeServerOf(const Name: string): string;
var
  P: Integer;
begin
  P := Pos('__', Name);
  if P > 0 then Result := Copy(Name, 1, P - 1) else Result := '';
end;

function JsonQuote(const S: string): string;
var
  i: Integer;
  C: Char;
begin
  Result := '"';
  for i := 1 to Length(S) do
  begin
    C := S[i];
    case C of
      '"':  Result := Result + '\"';
      '\': Result := Result + '\\';
      #8:   Result := Result + '\b';
      #9:   Result := Result + '\t';
      #10:  Result := Result + '\n';
      #12:  Result := Result + '\f';
      #13:  Result := Result + '\r';
    else
      if Ord(C) < 32 then Result := Result + Format('\u%.4x', [Ord(C)])
      else Result := Result + C;
    end;
  end;
  Result := Result + '"';
end;

function TToolRegistry.CodeModeCatalog(const ServerPrefix: string): string;
var
  i: Integer;
  Srv, Schema: string;
  First: Boolean;
begin
  Result := '[';
  First := True;
  FLock.Acquire;
  try
    for i := 0 to High(FTools) do
    begin
      if not FTools[i].CodeMode then Continue;
      Srv := CodeModeServerOf(FTools[i].Name);
      if (ServerPrefix <> '') and (not SameText(Srv, ServerPrefix)) then Continue;
      Schema := Trim(FTools[i].Schema);
      if Schema = '' then Schema := '{}';
      if not First then Result := Result + ',';
      First := False;
      Result := Result + '{"name":' + JsonQuote(FTools[i].Name) +
                ',"server":' + JsonQuote(Srv) +
                ',"description":' + JsonQuote(FTools[i].Description) +
                ',"schema":' + Schema + '}';
    end;
  finally
    FLock.Release;
  end;
  Result := Result + ']';
end;

function TToolRegistry.DeferredFind(const Name: string; out T: TTool): Boolean;
var
  i: Integer;
begin
  FLock.Acquire;
  try
    for i := 0 to High(FTools) do
      if (FTools[i].Name = Name) and (FTools[i].IsDeferred or DeferredHere(FTools[i])) and
         (not FTools[i].CodeMode) then
      begin
        T := FTools[i];
        Exit(True);
      end;
    Result := False;
  finally
    FLock.Release;
  end;
end;

procedure TToolRegistry.Reveal(const Name: string);
var
  i: Integer;
begin
  if Name = '' then Exit;
  FLock.Acquire;
  try
    { Silently no-op when the name doesn't match a deferred entry --
      protects against a model that calls tool_search with stale names
      from a previous session. Also dedupe so a re-reveal doesn't grow
      FRevealed unbounded across a long session. }
    for i := 0 to High(FTools) do
      if (FTools[i].Name = Name) and (FTools[i].IsDeferred or DeferredHere(FTools[i])) then
      begin
        if not IsRevealedLocked(Name) then
        begin
          SetLength(FRevealed, Length(FRevealed) + 1);
          FRevealed[High(FRevealed)] := Name;
        end;
        Exit;
      end;
  finally
    FLock.Release;
  end;
end;

function TToolRegistry.SimilarToolNames(const Name: string): string;
{ Error-message helper: up to 3 registered (non-hidden -- Names already
  filters aliases) tool names that look like a typo/half-memory of Name,
  appended to the unknown-tool error so the model's next call is the
  right one instead of a guess. "Similar" = one contains the other, or a
  shared 4-char prefix -- cheap, and it catches the real cases
  (old fs_* era names, singular/plural slips, truncations). }
var
  All: TStringArray;
  i, Hits: Integer;
  L, C: string;
begin
  Result := '';
  L := LowerCase(Name);
  if L = '' then Exit;
  All := Names;
  Hits := 0;
  for i := 0 to High(All) do
  begin
    C := LowerCase(All[i]);
    if (Pos(L, C) > 0) or (Pos(C, L) > 0) or
       ((Length(L) >= 4) and (Copy(C, 1, 4) = Copy(L, 1, 4))) then
    begin
      if Result = '' then Result := ' -- did you mean: ' + All[i]
      else Result := Result + ', ' + All[i];
      Inc(Hits);
      if Hits >= 3 then Break;
    end;
  end;
  if Result <> '' then Result := Result + '?';
end;

function TToolRegistry.RunTool(const Name, ArgsJSON: string; out ErrMsg: string): string;
var
  T: TTool;
begin
  ErrMsg := '';
  { Snapshot T under the lock, then release it before dispatching.
    Handlers can sit on a network round-trip for tens of seconds (MCP
    HTTP), and holding the registry lock that long would serialise
    every concurrent gateway request through it. }
  if not Find(Name, T) then
  begin
    ErrMsg := 'unknown tool: ' + Name + SimilarToolNames(Name);
    Exit('');
  end;
  if (not Assigned(T.Handler)) and (not Assigned(T.HandlerObj)) then
  begin
    ErrMsg := 'tool "' + Name + '" has no handler';
    Exit('');
  end;
  { The question is asked at the tool loop's gate; a call that reached
    here some other way -- an MCP client, a script with no loop -- was
    never asked, and is not let through. A standing agent's own turn
    needs no question. }
  if T.AskOutsideAgents and not IsAgentTurn and not DispatchGatePassed then
  begin
    ErrMsg := 'tool "' + Name + '" needs the operator''s say-so, which a ' +
              'chat asks for; this call did not come through one';
    Exit('');
  end;
  try
    if Assigned(T.HandlerObj) then
      Result := T.HandlerObj(ArgsJSON, ErrMsg)
    else
      Result := T.Handler(ArgsJSON, ErrMsg);
  except
    on E: Exception do
    begin
      ErrMsg := E.ClassName + ': ' + E.Message;
      Result := '';
    end;
  end;
end;

end.
