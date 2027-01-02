(*
  PasClaw.Gateway.Server - HTTP gateway built on TIdHTTPServer.
  Hosts a small JSON API:

    GET  /v1/health                -> health + version
    GET  /v1/status                -> provider, model, tools, mcp_servers, ...
    GET  /v1/tools                 -> registered tool descriptors
    POST /v1/context               -> what a chat turn's context is made of
    POST /v1/chat                  -> body has "message", reply has "content"
    POST /v1/chat/completions      -> OpenAI Chat Completions-compatible
                                      (request: {model, messages, ...},
                                       response: {id, choices[{message}], usage}
                                       -- SSE if stream:true is set)
    POST /v1/responses             -> OpenAI Responses-compatible
                                      (request: {model, input, ...},
                                       response: {id, output[{content}], usage})
    POST /mcp                      -> inbound MCP server: JSON-RPC 2.0
                                      over HTTP. Exposes memory_search /
                                      kb_search / session_search / SCARS
                                      live to external MCP hosts (Claude
                                      Desktop, Cursor, Codex CLI). Read-
                                      only by default; --mcp-allow-write
                                      opts in to mutating tools. ask_agent
                                      (a full agent turn, its answer the
                                      result -- see MCPAskAgent) is on by
                                      default; --no-mcp-ask-agent turns it
                                      off. Aliased
                                      at POST /v1/mcp/rpc so version-
                                      prefixed deployments stay greppable.
    GET  /v1/models                -> OpenAI-compatible model list
    GET  /v1/version               -> build version

  Mirrors a stripped-down pkg/gateway from picoclaw. The `serve` subcommand
  is a focused wrapper for the OpenAI-compatible surface; `gateway` is the
  full feature set with channels.
*)
unit PasClaw.Gateway.Server;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

uses
  SysUtils, Classes, SyncObjs,
  IdHTTPServer, IdContext, IdCustomHTTPServer, IdGlobal, IdSocketHandle,
  PasClaw.Config,
  PasClaw.JSON,            { TJsonObject -- ResolveResponsesToolChoice param }
  PasClaw.Providers.Types,
  PasClaw.TTS,
  PasClaw.TTS.Darian,
  PasClaw.Sounds,
  PasClaw.STT,
  PasClaw.Sherpa,
  PasClaw.Speech.Providers,
  PasClaw.MCP.Replicate,
  PasClaw.Providers.Intf,
  PasClaw.Tools.Registry,
  PasClaw.Tools.ToolLoop,  { TToolLoopConfig/Result -- RunCheckpointedLoop sig }
  PasClaw.Permissions,     { TAskAnswer -- the web UI permissions asker }
  PasClaw.Agent.Hooks,     { TPasClawHook -- disconnect-abort hook for streaming }
  PasClaw.Agent.Steering,  { PushSteering/PendingSteeringCount -- /v1/steer + SteeringKey }
  PasClaw.Agent.AutoRouter.Apply,  { ApplyAutoRoute -- per-turn cheap routing }
  PasClaw.Agent.Mode,      { TPasClawMode -- ComposeChatSystem }
  PasClaw.Agent.Prompt,    { TPromptSectionArray -- ComposeChatSystem }
  PasClaw.Session.Store,
  PasClaw.Session.Port,
  PasClaw.Session.Search,  { ISessionSearchIndex -- GET /v1/sessions/search }
  PasClaw.Gateway.RelayQueue, { TRelayQueue -- FRelayQueue field type }
  PasClaw.MCP.Server;

type
  { Method-of-object signature any channel (LINE, WhatsApp, Slack Events
    API, …) can register on the gateway via MountWebhook so the model
    can be reached from a public IM platform without spinning a second
    HTTP server. The handler owns its own response: signature check,
    parse, run the agent loop, write the reply object. }
  TWebhookHandler = procedure(AContext: TIdContext;
                              ARequest: TIdHTTPRequestInfo;
                              AResponse: TIdHTTPResponseInfo) of object;

  { An ask's own channel besides the desktop event feed: the chat stream of
    the turn that asks (the web UI draws the card inline). Notify writes one
    SSE comment line; Alive says whether that stream is still open. }
  TAskNotify = procedure(const Line: string) of object;
  TAskAlive  = function: Boolean of object;

  { A turn's stop check, asked at each safe boundary of its loop
    (TToolLoopConfig.ShouldCancel). }
  TTurnStopFn = function: Boolean of object;

  { Wraps TIdHTTPServer and dispatches requests to handler methods. Pass a
    provider + tool registry in at construction; ownership stays with the
    caller. Stop() blocks until the listener has fully torn down. }
  TGatewayServer = class
  private
    FHTTP:     TIdHTTPServer;
    FCfg:      TConfig;
    FProvider: ILLMProvider;
    FRegistry: TToolRegistry;
    { When True, each request's tool loop carries FCfg as ActiveConfig so
      config-driven tools (web_search/send_message/memory/kb) honour this
      gateway's in-memory config instead of LoadConfig-ing from disk. Set by
      the TPasClawServer component (code-driven / no-disk embed); left False
      for `pasclaw serve` / `pasclaw gateway`, which keep the disk hot-reload. }
    FToolsHonorInMemoryConfig: Boolean;
    FStarted:  Boolean;
    FStopFlag: TEvent;
    FDebugIO:  Boolean;
    (* Relay queue owned by the gateway. Created in Create, registered
       via SetGlobalRelayQueue so TRelayProvider can find it through
       the factory. Freed in Destroy after clearing the global. *)
    FRelayQueue: TRelayQueue;
    (* Live provider hot-swap. FProvider and FFallbacks are rebuilt from config
       on /v1/config write so a provider/model change applies without a
       restart. FApplyLock guards the swap so a request thread reads a
       consistent (primary, fallbacks) pair via SnapshotProviders. *)
    FApplyLock: TCriticalSection;
    { One backup, restore, upload or delete at a time: RunBackup stages in
      <dest>/.stage-<pid> and RunRestore in <home>/.restore-<pid>, so two
      at once in this process would share a directory. }
    FBackupLock: TCriticalSection;
    (* Permissions "ask" rules in the gateway. The loop thread parks a
       TPendingAsk here, publishes a permission_request desktop event and
       waits; a POST /v1/permissions/<id> from the web UI answers it.
       Nobody listening on /v1/desktop/events => deny at once rather than
       a five-minute stall. *)
    FAskLock: TCriticalSection;
    FAsks:    array of TObject;   { TPendingAsk -- declared in the implementation }
    FAskSeq:  Integer;
    FFallbacks: TLLMProviderArray;
    FFallbackModels: TStringArray;   { per-fallback model overrides, lockstep with FFallbacks }
    (* Per-process scoped credential. Random hex generated in Create
       once per `pasclaw serve` / `pasclaw gateway` startup. Gates the
       /v1/relay/* surface independently of Cfg.Gateway.Token so an
       untrusted worker (browser tab running third-party WebLLM
       weights, a phone someone else's PasClaw lent us, ...) can be
       handed a credential that pulls relay jobs without unlocking
       /v1/chat / /v1/config / /v1/skills. The main gateway token
       continues to accept everywhere (back-compat); the relay token
       additionally unlocks just the relay endpoints. Exposed to the
       authenticated webui via GET /v1/relay/worker-token so the
       in-tab sandboxed-iframe worker can authenticate without ever
       seeing the main token. Printed loudly on startup so external
       `pasclaw relay` CLIs can use it explicitly if they want
       scoped credentials. *)
    FRelayToken: string;
    FMaxIter:  Integer;
    FMaxIterPinned: Boolean;
    FWebhookPaths:    TStringList;
    FWebhookHandlers: array of TWebhookHandler;
    { Lazily-built inbound MCP server core. Created on the first
      POST /mcp; lifetime tracks FRegistry. Nil when the registry
      itself is nil (no tools to expose). The gateway exposes the
      MCP surface at /mcp (and aliased at /v1/mcp/rpc to keep
      version-prefixed deployments grep-friendly) so other
      runtimes can consume PasClaw's memory_search / kb_search /
      session_search live, against the same corpus the local CLI
      sees. See PasClaw.MCP.Server for the core. }
    FMCPInbound:     TMCPServerCore;
    FMCPInboundLock: TCriticalSection;
    FMCPAllowMutating: Boolean;
    FMCPAllowList:     array of string;
    { ask_agent on /mcp (SetMCPAskAgent): the commands turn it on by
      default; the inbound core offers it, answered by MCPAskAgent. }
    FMCPAskAgent:      Boolean;
    { The server whose MCPAskAgent answers this listener's ask_agent
      (SetMCPAskAgentHost); nil = this one. }
    FMCPAskHost:       TGatewayServer;
    { Set by Stop, under GMCPAskLock: no ask_agent turn starts after it,
      running ones are told to stop, and so are this server's standing
      agent turns (OperatorPaused). }
    FStopping:         Boolean;
    { The drain ran (Stop): Destroy's own Stop must not wait out the bound
      a second time for a turn that already outlived it. }
    FMCPAskDrained:    Boolean;
    { True when this process connected the configured MCP servers at boot
      (the gateway without --no-mcp): a saved config may then connect a
      server it adds or turns on, live (SetMCPLive). }
    FMCPLive:          Boolean;
    { One MCP apply at a time, and FMCPPending with it. }
    FMCPApplyLock:     TCriticalSection;
    { A saved MCP change waits for the turns running to end: applied by the
      last one's end (OnToolLoopsIdle), never under a turn. }
    FMCPPending:       Boolean;
    { mcp_sign_in is in FRegistry (EnsureSignInTool) }
    FSignInTool:       Boolean;
    FMCPOnly:          Boolean;
    (* Apps-only listener. When a gateway is spun up with --apps-port, this
       second listener serves ONLY generated app content -- /apps/*, /pages/*,
       and each app's own state + read surface -- and 404s everything else.

       The point is the ORIGIN, not the routes. An `html` app served from the
       same origin as /desktop is same-origin with the desktop page, which
       means it can read the operator's bearer token out of the desktop's
       localStorage. Served from a different port it is a different origin:
       separate storage, no reach into the desktop's DOM, and the postMessage
       broker still works because postMessage is cross-origin by design. *)
    FAppsOnly:         Boolean;
    (* LogRefusal's rate limit: a page that retries in a loop must not
       fill the log. One warning per RefusalLogEveryMs, the rest counted
       and at debug level. *)
    FRefusalLogLock:   TCriticalSection;
    FLastRefusalLog:   TDateTime;
    FRefusalsQuiet:    Integer;
    procedure LogRefusal(const Method, Doc, Why: string);
    function  GetOrCreateMCPInbound: TMCPServerCore;
    procedure HandleMCPRequest(ARequest: TIdHTTPRequestInfo;
                                AResp: TIdHTTPResponseInfo);
    (* ask_agent, the host side (TMCPAskAgentFn). Runs the turn on a worker
       thread and waits at most Req.TimeoutSec for it, so the /mcp request
       always ends: with the answer, or with an error saying what became
       of the turn. Req.Agent '' runs RunMCPAskTurn; a name runs that
       standing agent's turn (RunAgentTurn), reserved like any other run
       of it. *)
    function  MCPAskAgent(const Req: TMCPAskAgentRequest;
                          out Answer, Err: string): Boolean;
    (* One turn of PasClaw's default agent for ask_agent, in SessionId (an
       mcp-* conversation): the stored turns, the composed system prompt
       (workspace, memory, AGENTS.md rules, skills), the whole tool
       registry, the gateway's permission rules -- the same turn a
       session-context /v1/chat/completions request runs, minus the HTTP.
       ShouldStop is asked at every safe boundary; once it says yes the
       turn ends there and the transcript says why. Runs on the worker. *)
    function  RunMCPAskTurn(const Question, SessionId: string;
                            ShouldStop: TTurnStopFn; TimeoutSec: Integer;
                            out Reply, Err: string): Boolean;
    (* Stop's two halves for ask_agent. Close: no new turn starts, the
       running ones are told to stop, and their waiting /mcp requests
       return -- before the listener goes down, since Indy waits for those
       requests. Drain: after it, wait (at most MCPAskDrainMs) for every
       worker this server runs to finish, including ones whose request
       already returned. *)
    procedure CloseMCPAskTurns;
    procedure DrainMCPAskTurns;
    function DispatchWebhook(AContext: TIdContext;
                             ARequest: TIdHTTPRequestInfo;
                             AResponse: TIdHTTPResponseInfo): Boolean;
    procedure OnCommandGet(AContext: TIdContext;
                           ARequest: TIdHTTPRequestInfo;
                           AResponse: TIdHTTPResponseInfo);
    (* OnCommandOther -- Indy routes non-GET/non-POST verbs here.
       Wired so OPTIONS (CORS preflight from browser relay workers)
       gets a proper 204 + Access-Control headers, ahead of the
       bearer-token gate so the preflight succeeds without auth (per
       the CORS spec -- the actual subsequent request still gets
       auth-gated). Codex P2 review on PR #324. *)
    procedure OnCommandOther(AContext: TIdContext;
                             ARequest: TIdHTTPRequestInfo;
                             AResponse: TIdHTTPResponseInfo);
    (* OnParseAuth -- accept every Authorization scheme so Indy's
       TIdCustomHTTPServer doesn't auto-401 with "Basic realm=..." on
       Bearer (or any non-Basic) tokens before OnCommandGet runs.
       Without this, Indy raises EIdHTTPUnsupportedAuthorisationScheme
       on the FIRST byte of an `Authorization: Bearer <tok>` header,
       which is converted to a 401 in its request-loop exception
       handler -- so PasClaw's CheckGatewayAuth middleware never gets
       a chance to validate. PR #246's bearer flow was silently broken
       end-to-end; the web UI dodged it only because gwFetch suppresses
       the Authorization header until a token is stored, and the
       token-less default config never sent one either. The handler
       just sets VHandled := True; real validation stays in
       OnCommandGet via PasClaw.Gateway.Auth.CheckGatewayAuth. *)
    procedure OnParseAuth(AContext: TIdContext;
                          const AAuthType, AAuthData: string;
                          var VUsername, VPassword: string;
                          var VHandled: Boolean);
    { A client's socket, kept out of the programs a turn starts. }
    procedure OnClientConnect(AContext: TIdContext);
    procedure HandleHealth(AResp: TIdHTTPResponseInfo);
    procedure HandleVersion(AResp: TIdHTTPResponseInfo);
    { GET/POST /v1/update, POST /v1/update/restart: the web UI's update. }
    procedure HandleUpdateCheck(AResp: TIdHTTPResponseInfo);
    procedure HandleUpdateApply(AResp: TIdHTTPResponseInfo);
    procedure HandleUpdateRestart(AResp: TIdHTTPResponseInfo);
    procedure HandleStatus(AResp: TIdHTTPResponseInfo);
    procedure HandleTools(AResp: TIdHTTPResponseInfo);
    procedure HandleContext(ARequest: TIdHTTPRequestInfo;
                            AResp: TIdHTTPResponseInfo);
    (* POST /v1/suggest: a guess at the user's next message for an empty
       composer (PasClaw.Agent.Suggest), and POST /v1/suggest/feedback:
       whether the person took it. *)
    procedure HandleSuggest(ARequest: TIdHTTPRequestInfo;
                            AResp: TIdHTTPResponseInfo);
    procedure HandleSuggestFeedback(ARequest: TIdHTTPRequestInfo;
                                    AResp: TIdHTTPResponseInfo);
    { A turn is starting on SessionId: a guess still being made for its
      previous reply is dropped, the relay's copy included. }
    procedure NoteTurnStarting(const SessionId: string);
    procedure HandleMCPList(AResp: TIdHTTPResponseInfo);
    { GET /v1/mcp/catalog: the bundled catalog, for the MCP tab's "Add from
      catalog". }
    procedure HandleMCPCatalog(AResp: TIdHTTPResponseInfo);
    (* GET /v1/mcp/directory[?refresh=1]: the pasclaw.dev MCP directory,
       cached (PasClaw.MCP.Directory), for the MCP pages' Directory and Add
       form. GET /v1/mcp/directory/<slug>: one server, as /v1/mcp/catalog
       gives one, to fill the Add form with. *)
    procedure HandleMCPDirectory(ARequest: TIdHTTPRequestInfo;
                                 AResp: TIdHTTPResponseInfo; const Doc: string);
    (* POST /v1/mcp/refresh {"name"}: a server's tools listed again --
       connected afresh, its cached tools/list not trusted -- for a server
       that changed its tools. Not while a turn runs (its tools are in use):
       409 then, as for --no-mcp, a server turned off or not in config. *)
    procedure HandleMCPRefreshTools(ARequest: TIdHTTPRequestInfo;
                                    AResp: TIdHTTPResponseInfo);
    (* ---- MCP sign-ins (PasClaw.MCP.SignIn) ----
       POST /v1/mcp/auth {"name"}: start (or rejoin) a server's OAuth
       sign-in, answering with the authorize URL to send a browser to.
       GET /v1/mcp/auth?name=: where it is. POST /v1/mcp/auth/redirect
       {"name","address"}: the address a browser on another machine ended
       on. POST /v1/mcp/reconnect {"name"}: connect a failed server again
       (signed in from the CLI meanwhile). *)
    procedure HandleMCPAuth(ARequest: TIdHTTPRequestInfo;
                            AResp: TIdHTTPResponseInfo; const Doc: string);
    procedure HandleMCPReconnect(ARequest: TIdHTTPRequestInfo;
                                 AResp: TIdHTTPResponseInfo);
    { The saved entry for an MCP server, its env markers resolved, as a start
      would get it. }
    function FindMCPEntry(const Name: string; out S: TMCPServer): Boolean;
    { The sign-in's hook: the server connects again, now with its token. }
    procedure MCPSignedIn(const Name: string);
    { mcp_sign_in, the agent's way to hand the person a sign-in link;
      registered once a server could need one (EnsureSignInTool). }
    function MCPSignInTool(const ArgsJSON: string; out ErrMsg: string): string;
    procedure EnsureSignInTool(Cfg: TConfig);
    { The system text naming the servers waiting for a sign-in ('' none). }
    function MCPSignInChatNote: string;
    { After a saved config, when FMCPLive: connect each enabled server this
      process has not started, start again one whose settings changed, and
      stop one turned off or taken out -- its tools go with it. Without
      FMCPLive (--no-mcp) nothing starts or stops and the changes are named
      as waiting for a restart. The lists are JSON arrays of names. }
    { A turn's provider and model: its cached model list fetched again in
      the background, once per provider, when it could give the model the
      context window nothing gives it (RefreshModelsForWindow), so
      compaction follows the real window from the next iteration on. }
    procedure LearnModelWindow(const Prov: ILLMProvider; const Model: string);
    procedure ApplyMCPServers(NewCfg, OldCfg: TConfig;
                              out NowJSON, LaterJSON, StoppedJSON: string);
    { ApplyMCPServers with config.json as it is on disk now. }
    procedure ApplySavedMCPServers(out NowJSON, LaterJSON, StoppedJSON: string);
    (* An MCP change was saved (PUT /v1/config, POST /v1/mcp/apply from
       `pasclaw mcp add` and the like): applied now when no turn runs --
       True, with the lists -- else left pending for the last turn's end. *)
    function RequestMCPApply(out NowJSON, LaterJSON, StoppedJSON: string): Boolean;
    { OnToolLoopsIdle: the last turn ended; apply a pending MCP change. }
    procedure MCPToolLoopsIdle;
    procedure HandleMCPApply(AResp: TIdHTTPResponseInfo);
    (* Run ONE agent turn with a caller-supplied system prompt, outside any
       HTTP request. This is what the desktop's injected callbacks use: page
       generation and task runs need the same provider + registry + fallback
       machinery HandleChat sets up, and duplicating that setup is how the
       two drift. Returns False with Err set when there is no provider or
       the loop fails. *)
    (* The model for work that does not need the good one, and the provider
       it belongs to.

       Both, because a model name means nothing without one. The
       auto-router's cheap tier is a PROVIDER plus an optional model
       override on it -- Groq under an Anthropic primary is the whole point
       of that setting -- so taking the name alone and sending it to the
       primary asks Anthropic for a Llama and gets a non-retryable 404.

       ProviderName is '' when the fast model belongs to the primary, which
       is the common case and needs no provider swap. Model is '' when
       there is nothing to change at all. *)
    procedure ResolveFastModel(out ProviderName, Model: string);
    { The same, WITHOUT taking FApplyLock -- for callers that already hold
      it. Everything it reads (DefaultProvider, Providers, AutoRouter) is
      mutated in place by ApplyProviderConfig under that lock. }
    procedure ResolveFastModelLocked(out ProviderName, Model: string);
    function RunDesktopTurn(const SystemPrompt, Prompt: string;
                            Narrate: Boolean;
                            out Reply, Err: string): Boolean; overload;
    (* UseFastModel asks for the cheap tier. A flag rather than a model
       string on purpose: resolving it here, inside the same lock as the
       provider snapshot, is what keeps the model and the provider it
       belongs to from being chosen a moment apart. *)
    (* WantsWeb says this turn's job is to search the WEB (a search or
       research page), as opposed to reading the workspace or composing
       from what it already has. It is a request, not a decision: the
       body drops the tool registry only when doing so is what buys
       grounding -- no local web_search tool, and a provider that
       grounds natively. It also gates the one retry without grounding
       when the model turns out not to support it. *)
    function RunDesktopTurn(const SystemPrompt, Prompt: string;
                            Narrate: Boolean; UseFastModel: Boolean;
                            WantsWeb: Boolean;
                            out Reply, Err: string): Boolean; overload;
    (* One turn on a STANDING AGENT's own session (PasClaw.Agents).

       Unlike RunDesktopTurn this is session-aware: it loads the agent's
       stored conversation, runs under that session's turn lock, drains
       the agent's mailbox through SteeringKey, and files the result
       back. That is what makes an agent something you can message on
       Thursday about Monday -- a stateless turn would answer with no
       memory of either.

       Called on a background thread (TAgentRunThread); returns when the
       turn is over. *)
    function RunAgentTurn(const AgentName, Prompt: string;
                          out Reply, Err: string): Boolean;
    (* The operator's brake, asked by the tool loop at every safe
       boundary of an agent turn. A method rather than a plain function
       because the loop's hook is a method pointer, and on the server
       rather than on a per-run object because the answer -- "has the
       operator paused the agent system?" -- is the same for every run.

       This is what makes `pasclaw team pause` (and the desktop's Pause
       all) an actual stop rather than a request. The wind-down note in
       SetAgentsPaused still goes out and is still the nicer outcome --
       an agent that reads it writes down where it got to before it
       stops -- but a turn that never calls another tool would never
       read it, and that is exactly the runaway an operator hits pause
       for. Every turn now ends at its next boundary whether the model
       cooperates or not.

       Reads paused.json each time it is asked, which sounds wasteful
       and is not: boundaries are one per loop iteration and an
       iteration costs a provider round trip. Reading it fresh is also
       the point -- a flag cached at turn start would be the same flag
       that was False when the turn began. A torn read while the file
       is being rewritten parses as nothing and answers False, so the
       stop lands one iteration later instead of the pause being lost. *)
    function OperatorPaused: Boolean;
    { OnToolCall sink for a narrated turn -- turns each tool call into a
      page-progress event so the desktop can show work rather than a
      spinner. A method, not a closure: the loop's hook is a method
      pointer. }
    procedure NarrateToolCall(const Name, ArgsJSON: string);
    { Desktop client surface -- see PasClaw.Gateway.Desktop. Returns True
      when it consumed the request. Streams a file when the route resolved
      one (app assets, rendered pages); otherwise writes the JSON body. }
    function HandleDesktop(ARequest: TIdHTTPRequestInfo;
                           AResp: TIdHTTPResponseInfo;
                           const Doc: string): Boolean;
    { GET /v1/desktop/events -- SSE feed of board changes (jobs, tasks, app
      state, pages). Parks until the client disconnects, exactly like
      HandleLogs; the desktop clients subscribe instead of polling.
      ?passive=1 subscribes a watcher that is not a desktop (the web UI's
      chat): see DesktopSubscribe. ?ui=1 says this desktop answers the
      screen tools (PasClaw.Desktop.Screen); &uicaps= lists what it does
      beyond the first three (point, numbers, takeover, changed).
      &computer=look|act&computer_name=<name> says this reader offers the
      computer it runs on to the screen_* tools (Studio's "Let PasClaw use
      this computer", PasClaw.Desktop.Computer). }
    procedure HandleDesktopEvents(AContext: TIdContext;
                                  AResp: TIdHTTPResponseInfo;
                                  Passive, Screen: Boolean;
                                  const ScreenCaps: string;
                                  Computer: Integer;
                                  const ComputerName: string);
    procedure HandleCronList(AResp: TIdHTTPResponseInfo);
    { /v1/background and /v1/background/<handle>[/cancel|/message]: the
      background jobs of every chat (PasClaw.Gateway.Background). }
    procedure HandleBackground(const Doc: string; ARequest: TIdHTTPRequestInfo;
                               AResp: TIdHTTPResponseInfo);
    procedure HandleSkillsList(AResp: TIdHTTPResponseInfo);
    { Install a skill (POST /v1/skills with a JSON target field) into
      workspace/skills, and remove one (DELETE /v1/skills/<name>). Changes
      apply on the next restart -- the tool registry is built at startup. }
    procedure HandleSkillInstall(ARequest: TIdHTTPRequestInfo;
                                 AResp: TIdHTTPResponseInfo);
    { Search the public skill catalogs (GET /v1/skills/search?q=...) so the
      web UI can browse-and-install instead of pasting a target. Merges
      pasclaw.dev + ClawHub; each result carries its source so the caller
      installs via the matching hub: / clawhub: prefix. }
    procedure HandleSkillSearch(ARequest: TIdHTTPRequestInfo;
                                AResp: TIdHTTPResponseInfo);
    procedure HandleSkillRemove(const Doc: string; AResp: TIdHTTPResponseInfo);
    { Agent-authored skill approval surface (self-improving skills).
      GET  /v1/skills/pending          -- list staged skills + their diffs
      POST /v1/skills/pending/approve  -- commit one (JSON body: id)
      POST /v1/skills/pending/reject   -- discard one (JSON body: id)
      Bearer-gated like every other /v1/* route. Approvals take effect
      on the next restart -- the registry is built at startup. }
    procedure HandleSkillsPending(AResp: TIdHTTPResponseInfo);
    procedure HandleSkillPendingAction(const Approve: Boolean;
                                       ARequest: TIdHTTPRequestInfo;
                                       AResp: TIdHTTPResponseInfo);
    { Knowledge-base browse + ingest for the web UI. GET /v1/kb lists the
      indexed sources, the documents (first 500) and totals; POST /v1/kb/upload writes a document into
      workspace/kb-files and (re)indexes it; GET /v1/kb/search?q= runs the
      same FTS/vector search the kb_search tool uses. }
    { GET /v1/workspace/export -- stream $PASCLAW_HOME/workspace as a zip
      download. Deliberately scoped to workspace/ (NOT the whole home) so
      config.json secrets and oauth tokens at the home root are never
      shipped. }
    procedure HandleWorkspaceExport(AResp: TIdHTTPResponseInfo);
    { POST /v1/workspace/import -- accept a raw application/zip body and
      overlay it onto $PASCLAW_HOME/workspace. Merge semantics: files in
      the archive overwrite their counterparts; existing files the archive
      doesn't mention are left alone. Zip-slip is rejected by
      ExtractZipToDir's entry validation before anything is written. }
    procedure HandleWorkspaceImport(ARequest: TIdHTTPRequestInfo;
                                    AResp: TIdHTTPResponseInfo);
    (* GET /v1/doctor -- `pasclaw doctor`'s checks (PasClaw.Doctor) as
      {"ok","checks":[{"name","level","reason"}]}, for the clients that
      have no terminal. *)
    procedure HandleDoctor(AResp: TIdHTTPResponseInfo);
    (* GET /v1/execute-code/langs -- execute_code.default_lang as it is
      applied, what auto means here, what runs with no `lang`, and each
      language with whether its interpreter is installed: the Settings
      pages' "Code language" select. PasClaw.Tools.CodeLang. *)
    procedure HandleCodeLangs(AResp: TIdHTTPResponseInfo);
    { /v1/backups[/<name>[/restore]] and /v1/backups/upload --
      `pasclaw backup` / `pasclaw restore` (PasClaw.Backup) over HTTP:
      list, take one now, download, delete, upload, restore into this
      gateway's home. Names are only ever ones IsBackupArchiveName accepts;
      anything else is a 404. FBackupLock keeps one at a time. }
    procedure HandleBackups(const Doc: string; ARequest: TIdHTTPRequestInfo;
                            AResp: TIdHTTPResponseInfo);
    procedure HandleKBList(AResp: TIdHTTPResponseInfo);
    procedure HandleKBUpload(ARequest: TIdHTTPRequestInfo;
                             AResp: TIdHTTPResponseInfo);
    { POST /v1/uploads -- a chat composer's file attachment, saved under
      uploads/<chat>/ in the workspace (SaveChatUpload). }
    procedure HandleChatUpload(ARequest: TIdHTTPRequestInfo;
                               AResp: TIdHTTPResponseInfo);
    procedure HandleKBSearch(ARequest: TIdHTTPRequestInfo;
                             AResp: TIdHTTPResponseInfo);
    procedure HandleMemoryList(AResp: TIdHTTPResponseInfo);
    { GET /v1/memory/search?q= -- BM25 (or hybrid vector) search over the
      workspace memory markdown, the same index memory_search exposes to
      the model. The .md files are the source of truth; the SQLite index is
      a rebuildable cache, so this just surfaces existing search. }
    procedure HandleMemorySearch(ARequest: TIdHTTPRequestInfo;
                                 AResp: TIdHTTPResponseInfo);
    procedure HandleMemoryRead(const Doc: string;
                                ARequest: TIdHTTPRequestInfo;
                                AResp: TIdHTTPResponseInfo);
    { Distilled-fact store management for the web Memory tab (Phase 5b).
      GET /v1/memory/facts[?all=1] -- list; POST -- manually remember;
      DELETE /v1/memory/facts/<id> -- forget; GET .../export -- Markdown. }
    procedure HandleMemoryFactsList(ARequest: TIdHTTPRequestInfo;
                                AResp: TIdHTTPResponseInfo);
    procedure HandleMemoryFactAdd(ARequest: TIdHTTPRequestInfo;
                                AResp: TIdHTTPResponseInfo);
    procedure HandleMemoryFactDelete(const IdStr: string;
                                AResp: TIdHTTPResponseInfo);
    procedure HandleMemoryFactsExport(AResp: TIdHTTPResponseInfo);
    { GET /v1/config -- the running config, secrets masked. With
      ?source=file, config.json as saved instead (also masked): what the
      web UI's Settings editor edits, so a change saved earlier and still
      waiting for a restart is shown, and kept by the next save. }
    procedure HandleConfig(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
    (* config.json as written -- ${VAR} markers NOT resolved, no profile
       layer -- re-serialised through TConfig; Fallback when the file is
       missing or does not parse. The base the PUT restores masked secrets
       from, and the ?source=file view of GET. Unresolved on purpose: a
       kept secret goes back to the file as its marker, not as the value
       the marker stood for, and a marker in any other field is shown and
       saved as written. *)
    function SavedConfigJSON(const Fallback: string): string;
    { PUT /v1/config -- persist an edited config from the web UI. Secrets
      sent back as the mask placeholder are preserved from the current
      config (client can set keys, never view them). Writes config.json,
      applies what can be applied live, and answers with what did
      (applied_now) and what waits for a restart (after_restart). }
    procedure HandleConfigWrite(ARequest: TIdHTTPRequestInfo;
                                AResp: TIdHTTPResponseInfo);
    { Lock-guarded snapshot of the live provider state (rebuilt on config write):
      primary, fallback chain, and default model copied together so a swap can't
      split them across a starting request. }
    procedure SnapshotRuntimeFast(out Prim: ILLMProvider;
      out FB: TLLMProviderArray; out FBModels: TStringArray;
      out DefModel: string; out FastProv: ILLMProvider;
      out FastModel: string);
    procedure SnapshotRuntime(out Prim: ILLMProvider; out FB: TLLMProviderArray;
                              out FBModels: TStringArray; out DefModel: string);
    { Rebuild + swap the live provider/fallbacks from a saved config. Returns
      False (and keeps the current provider) if the new primary won't build. }
    function ApplyProviderConfig(NewCfg: TConfig): Boolean;
    procedure HandleStats(AResp: TIdHTTPResponseInfo);
    procedure HandleStatsReset(AResp: TIdHTTPResponseInfo);
    { Durable chat sessions, shared with the TUI / `pasclaw session`
      via PasClaw.Session.Store -- web chats land in the same
      $PASCLAW_HOME/workspace/sessions/*.json files and are resumable
      from the terminal. List + create on /v1/sessions; read / replace
      / delete one on /v1/sessions/<id>. }
    procedure HandleSessionsList(AResp: TIdHTTPResponseInfo);
    procedure HandleSessionCreate(ARequest: TIdHTTPRequestInfo;
                                  AResp: TIdHTTPResponseInfo);
    procedure HandleSessionItem(const Doc: string;
                                ARequest: TIdHTTPRequestInfo;
                                AResp: TIdHTTPResponseInfo);
    (* PUT /v1/sessions/<id>/pin -- body carries "pinned": true or false.
       Pins the chat to the top of every client's list, or takes the pin
       off; answers with the session's meta. See SetSessionPinned. *)
    procedure HandleSessionPin(const Id: string;
                               ARequest: TIdHTTPRequestInfo;
                               AResp: TIdHTTPResponseInfo);
    { GET /v1/sessions/search?q=&k= -- the chats whose messages match, from
      the same index the session_search tool reads. }
    procedure HandleSessionsSearch(ARequest: TIdHTTPRequestInfo;
                                   AResp: TIdHTTPResponseInfo);
    { POST /v1/sessions/import -- body is a foreign chat export (ChatGPT
      conversations.json / Claude Code .jsonl / PasClaw session JSON,
      auto-detected); imports into the store and returns the new ids. }
    procedure HandleSessionsImport(ARequest: TIdHTTPRequestInfo;
                                   AResp: TIdHTTPResponseInfo);
    (* POST /v1/sessions/import-dir -- body carries a "path" string. OpenCode
       splits a session across per-message files, so there is no single blob
       to POST; the directory is read SERVER-SIDE (the path is the gateway
       host's, which is the desktop-studio-to-localhost case). Bearer-gated
       like the rest. *)
    procedure HandleSessionsImportDir(ARequest: TIdHTTPRequestInfo;
                                      AResp: TIdHTTPResponseInfo);
    { Read a request's POST body as a UTF-8 string ('' when none). }
    function  ReadRequestBody(ARequest: TIdHTTPRequestInfo): string;
    { Fill S.Messages + title/model/provider from a messages/title/model
      JSON body and Save. Raises on invalid JSON; caller maps to 400. }
    procedure SaveSessionFromBody(S: TSession; const Body: string);
    procedure MergeToolDetailFromBody(S: TSession; const Body: string);
    { pasclaw.dev Code Vault browse (read-only). Search on /v1/vault?q=,
      read one entry's detail on /v1/vault/<slug>. Proxies the server-side
      PasClaw.Vault.Client so the browser needn't reach pasclaw.dev directly. }
    procedure HandleVaultSearch(ARequest: TIdHTTPRequestInfo;
                                AResp: TIdHTTPResponseInfo);
    procedure HandleVaultGet(const Doc: string; AResp: TIdHTTPResponseInfo);
    procedure HandleFSList(ARequest: TIdHTTPRequestInfo;
                            AResp: TIdHTTPResponseInfo);
    procedure HandleFSRead(ARequest: TIdHTTPRequestInfo;
                            AResp: TIdHTTPResponseInfo);
    procedure HandleFSDownload(ARequest: TIdHTTPRequestInfo;
                            AResp: TIdHTTPResponseInfo);
    procedure HandleFSPeek(ARequest: TIdHTTPRequestInfo;
                            AResp: TIdHTTPResponseInfo);
    procedure HandleCheckpointsList(ARequest: TIdHTTPRequestInfo;
                            AResp: TIdHTTPResponseInfo);
    procedure HandleCheckpointsUndo(ARequest: TIdHTTPRequestInfo;
                            AResp: TIdHTTPResponseInfo);
    procedure HandleCheckpointsRedo(ARequest: TIdHTTPRequestInfo;
                            AResp: TIdHTTPResponseInfo);
    { Read the X-PasClaw-Session header (the active chat) and select this
      thread's per-session checkpoint context. The turn body is then bracketed
      with Acquire/ReleaseCheckpointTurn so same-session requests serialize
      while different sessions overlap. }
    function ReqSessionId(ARequest: TIdHTTPRequestInfo): string;
    procedure ApplyCheckpointSession(const ReqSession: string);
    { ApplyCheckpointSession(reqSession) + BeginTurn + RunToolLoop, serialized
      per session via that context's turn lock when checkpoints are on. }
    (* RunningStats: the turn is recorded into ReqSession's own stats at
       the end (RecordGatewayTurn), so they are written there after every
       model call too (TStatsFlush). False for a turn whose counters go to
       an endpoint bucket instead. *)
    function RunCheckpointedLoop(const ReqSession: string;
                            const Cfg: TToolLoopConfig;
                            var Messages: array of TMessage;
                            out Loop: TToolLoopResult;
                            RunningStats: Boolean = True): Boolean;
    procedure HandleLogs(AContext: TIdContext;
                          ARequest: TIdHTTPRequestInfo;
                          AResp: TIdHTTPResponseInfo);
    (* Relay endpoints. PasClaw.Gateway.RelayQueue + PasClaw.Providers.Relay
       form the in-process side; these three handlers are the HTTP
       surface workers connect to. SSE for long-polling, JSON POST for
       responses, JSON GET for status. See docs/providers-relay.md. *)
    procedure HandleRelayPoll(AContext: TIdContext;
                               ARequest: TIdHTTPRequestInfo;
                               AResp: TIdHTTPResponseInfo);
    procedure HandleRelayRespond(const ReqId: string;
                                  ARequest: TIdHTTPRequestInfo;
                                  AResp: TIdHTTPResponseInfo);
    procedure HandleRelayStatus(ARequest: TIdHTTPRequestInfo;
                                 AResp: TIdHTTPResponseInfo);
    (* Exposes the per-process relay-scoped token (FRelayToken) to the
       authenticated webui so the in-tab sandboxed worker can poll
       /v1/relay/poll without ever holding the main gateway token.
       Gated by the MAIN token via the normal auth check -- only the
       trusted UI surface can read it. *)
    procedure HandleRelayWorkerToken(ARequest: TIdHTTPRequestInfo;
                                      AResp: TIdHTTPResponseInfo);
    (* Dual-token check helper -- True when the request targets
       /v1/relay/* (except /worker-token) AND the bearer/query
       token matches FRelayToken. The auth gate consults this
       AFTER the main-token check fails, so the main token still
       works everywhere and the relay token adds scoped access. *)
    function RelayTokenAuthorises(const Doc, AuthHeader, QueryToken: string): Boolean;
    (* Cross-origin support for the relay endpoints. Browser workers
       served from a different origin than the gateway (the documented
       case: a local WebLLM page pointing at a remote gateway) get
       blocked by CORS before the gateway's bearer / worker-id checks
       run. EmitRelayCors stamps Access-Control-Allow-Origin (and
       friends) on the response so the browser lets the
       EventSource / fetch through. The bearer token still gates
       access; CORS is purely about whether the browser surfaces the
       response to JS. Codex P2 review on PR #324. *)
    procedure EmitRelayCors(ARequest: TIdHTTPRequestInfo;
                             AResp: TIdHTTPResponseInfo);
    procedure HandleRelayOptionsPreflight(ARequest: TIdHTTPRequestInfo;
                                           AResp: TIdHTTPResponseInfo);
    procedure HandleChat(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
    procedure HandleChatCompletions(AContext: TIdContext;
                                    ARequest: TIdHTTPRequestInfo;
                                    AResp: TIdHTTPResponseInfo;
                                    out AWasStreamingRequest: Boolean;
                                    out AResponseStarted: Boolean);
    procedure HandleResponses(AContext: TIdContext;
                              ARequest: TIdHTTPRequestInfo;
                              AResp: TIdHTTPResponseInfo;
                              out AWasStreamingRequest: Boolean;
                              out AResponseStarted: Boolean);
    procedure HandleModels(AResp: TIdHTTPResponseInfo);
    { POST /v1/embeddings -- OpenAI-compatible embeddings computed with
      PasClaw's local ONNX model (no outbound call; vectors never leave the
      host). 503 when the model isn't provisioned. }
    procedure HandleEmbeddings(ARequest: TIdHTTPRequestInfo;
                               AResp: TIdHTTPResponseInfo);
    { POST /v1/rerank (aliases /rerank, /v2/rerank) -- cross-encoder reranking
      computed with PasClaw's local ONNX reranker (no outbound call; the query
      and documents never leave the host). 503 when the reranker isn't
      provisioned. Response shape follows the de-facto /v1/rerank contract --
      a results array of index + relevance_score, sorted descending. }
    procedure HandleRerank(ARequest: TIdHTTPRequestInfo;
                           AResp: TIdHTTPResponseInfo);
    { GET /v1/memory/provision -- current memory/reranking config + what's
      provisioned + any running download job. POST /v1/memory/provision --
      save the memory config toggles (applied live for reranking) and, when
      asked, kick off a background download of the embedder / reranker. Drives
      the web UI's unified Memory dialog. }
    procedure HandleMemoryProvisionStatus(AResp: TIdHTTPResponseInfo);
    procedure HandleMemoryProvision(ARequest: TIdHTTPRequestInfo;
                                    AResp: TIdHTTPResponseInfo);
    { Workflows: GET /v1/workflows (list) POST /v1/workflows (create+validate);
      GET/PUT/DELETE /v1/workflows/<id>; POST /v1/workflows/<id>/run runs it
      synchronously and returns per-node status. GET /v1/mcp/tools enumerates
      the registered MCP tools (name/description/schema) for the node palette. }
    procedure HandleWorkflowsList(AResp: TIdHTTPResponseInfo);
    (* Agent-saved workflows waiting for the operator (workflow_save stages
       them unless workflows_auto_approve): GET lists them with their spec
       and its sha256; POST approve / reject take a body with "id" and,
       optionally, the "sha256" the listing gave. *)
    procedure HandleWorkflowsPending(AResp: TIdHTTPResponseInfo);
    procedure HandleWorkflowPendingAction(const Approve: Boolean;
      ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
    procedure HandleWorkflowCreate(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
    { POST /v1/workflows/import -- a workflow file, staged for approval. }
    procedure HandleWorkflowImport(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
    function WorkflowToolRegistered(const Name: string): Boolean;
    procedure HandleWorkflowItem(const Doc: string; ARequest: TIdHTTPRequestInfo;
                                 AResp: TIdHTTPResponseInfo);
    procedure HandleMCPTools(AResp: TIdHTTPResponseInfo);
    { Node-inspector helpers: configured providers for the llm picker, and a
      Replicate model search + schema fetch (proxied through the MCP bridge) so
      the Replicate node can build a form instead of raw JSON. }
    procedure HandleProvidersList(AResp: TIdHTTPResponseInfo);
    { GET /v1/providers/<name>/models[?refresh=1] -- one provider's models
      for the Settings tab's model pickers. }
    procedure HandleProviderModels(const Name: string; ARequest: TIdHTTPRequestInfo;
                                   AResp: TIdHTTPResponseInfo);
    procedure HandleReplicateSearch(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
    procedure HandleReplicateModel(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
    { POST /v1/steer -- push a mid-turn steering message into the running turn
      for the X-PasClaw-Session session (PasClaw.Agent.Steering). }
    procedure HandleSteer(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
    { Permissions "ask" (see the FAskLock comment). }
    function  AskPermission(const ToolName, ArgsJSON, Resource, Reason: string): TAskAnswer;
    { The same ask, also written into a chat stream (Notify) and abandoned
      as unanswered if that stream closes (Alive). Public for the
      per-request asker in the implementation section. }
    function  AskVia(const ToolName, ArgsJSON, Resource, Reason: string;
                     Notify: TAskNotify; Alive: TAskAlive;
                     const Job: string = ''; JobStopped: TToolStoppedFn = nil): TAskAnswer;
    (* GBackgroundAsk: the question of a tool call made by an execute_code
       script in the background (job Job). No turn waits on it, so it goes
       to the event feed only, marked with the job, for whichever client is
       there -- the web UI's chat included; taken back when the job stops,
       refused when the time runs out. *)
    function  AskForBackgroundJob(const ToolName, ArgsJSON, Resource, Reason,
                     JobHandle: string; Stopped: TToolStoppedFn): TAskAnswer;
    procedure HandlePermissionsList(AResp: TIdHTTPResponseInfo);
    procedure HandlePermissionAnswer(const Doc: string; ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
    { Resolve a registered MCP tool by its bare suffix (after "server__"),
      preferring a server whose name contains "replicate". '' if none -- so the
      replicate endpoints work whatever the operator named the MCP server. }
    function FindMCPToolBySuffix(const Suffix: string): string;
    { GET /v1/providers/catalog -- the static provider catalog (names, default
      base/model, auth requirement) so the web onboarding wizard can offer a
      provider picker without hardcoding the list client-side. No secrets. }
    procedure HandleProvidersCatalog(AResp: TIdHTTPResponseInfo);
    (* GET /v1/profiles: the profiles this home has (the built-ins, then
       $PASCLAW_HOME/profiles), each with its description and the JSON
       layers it applies (ancestors first), for the web UI's setup to show
       and to know what a profile sets; the profile this gateway runs with
       and the one config.json saves. *)
    procedure HandleProfiles(AResp: TIdHTTPResponseInfo);
    (* GET /v1/onboarding -- whether setup was done (config.json's
       "onboarding", written by `pasclaw onboard` and by each client's
       setup) and whether a provider this gateway has can be used, so
       every client opens setup on its own only when neither holds.
       POST {"by"} records setup done by that client. *)
    procedure HandleOnboarding(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
    (* Reading aloud (PasClaw.TTS). GET /v1/tts: what would speak and why
       not. POST /v1/tts {text, voice?}: the audio file. POST /v1/tts/config
       {engine?, voice?, replicate_api_key?}: the setting, saved and live. *)
    procedure HandleTTS(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
    procedure HandleTTSConfig(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
    (* Reply sounds (PasClaw.Sounds). GET /v1/sounds: the "sounds" setting
       and the kinds. GET /v1/sounds/<kind>?style=tones|droid&text=...: the
       WAV (cacheable when there is no text). POST /v1/sounds/classify
       {text, failed?, asking?, tool_failed?, background?}: {kind, say} --
       which sound a reply gets, and the words its chatter would use. *)
    procedure HandleSounds(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo; const Doc: string);
    procedure HandleVoiceLive(AResp: TIdHTTPResponseInfo);
    (* Speech to text (PasClaw.STT). GET /v1/stt: what would listen, the
       models and a running download. POST /v1/stt: the body is an audio
       file (WAV; ?language=xx), the answer {"text"}. POST /v1/stt/config
       {engine?, model?, language?}. POST /v1/stt/model {name}: download a
       Whisper model in the background. *)
    procedure HandleSTT(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
    procedure HandleSTTConfig(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
    procedure HandleSTTModel(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
    (* POST /v1/tts/model {"name"}: download a Kokoro or Piper voice (and
       the sherpa-onnx programs) in the background; progress is in GET
       /v1/tts under "sherpa". POST /v1/voice/wyoming {"address","kind"}:
       ask a Wyoming server what it offers ("tts" voices or "asr" models). *)
    procedure HandleTTSModel(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
    procedure HandleVoiceWyoming(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
    procedure WriteJSON(AResp: TIdHTTPResponseInfo; Code: Integer; const Body: string);
    { TGatewayServer.WriteSSE removed -- never called. The streaming
      response paths build their SSE frames via TSSEStreamer +
      TLogStreamWriter (which has its own WriteSSE on a different
      class). Codex dcc64 H2219 cleanup. }
  public
    constructor Create(Cfg: TConfig; Provider: ILLMProvider; Registry: TToolRegistry);
    destructor  Destroy; override;
    { When True every request to /v1/chat/completions logs its full body
      and the response body via LogDebug. Off by default; the `serve`
      subcommand flips it on with --debug. }
    property DebugIO: Boolean read FDebugIO write FDebugIO;
    { Opt-in: thread this gateway's in-memory FCfg into each request's tool
      loop so config-driven tools honour it instead of LoadConfig-ing from
      disk. The TPasClawServer component sets this True for a code-driven /
      no-disk embed; bare `serve` leaves it False to keep disk hot-reload. }
    property ToolsHonorInMemoryConfig: Boolean
      read FToolsHonorInMemoryConfig write FToolsHonorInMemoryConfig;
    { Cap on tool-loop iterations for /v1/chat/completions, /v1/responses
      AND the legacy /v1/chat (which historically had its own 8-iteration
      cap -- below what one read-plan-edit-verify cycle needs). Defaults to
      25; --max-iter / max_iterations raise all three together. Create
      takes config's max_iterations; a save through PUT /v1/config changes
      it for the next turn. }
    property MaxIter: Integer read FMaxIter write FMaxIter;
    { --max-iter was given: MaxIter is the flag's and a saved
      max_iterations does not replace it while this process runs. }
    property MaxIterPinned: Boolean read FMaxIterPinned write FMaxIterPinned;
    { Random per-process token that gates /v1/relay/* in addition to
      the main Cfg.Gateway.Token. Printed at startup so external
      `pasclaw relay` workers can use scoped credentials; surfaced
      to the trusted webui via GET /v1/relay/worker-token so the
      in-tab sandboxed worker can authenticate without seeing the
      main token. Regenerates every Create. }
    property RelayToken: string read FRelayToken;
    { MCP inbound server policy. SetMCPAllowMutating(True) lets the
      inbound /mcp surface expose tcMutating tools (fs_write, shell,
      fs_edit_hashline) too -- off by default. SetMCPAllowList
      restricts exposure to a fixed name list (in addition to the
      mutating gate). Both invalidate any existing core so the next
      request sees the new policy. }
    procedure SetMCPAllowMutating(V: Boolean);
    procedure SetMCPAllowList(const Names: array of string);
    { Offer the ask_agent tool on /mcp. Independent of SetMCPAllowMutating
      (see TMCPServerCore.SetAskAgent for why). `pasclaw gateway` and
      `pasclaw serve` pass True unless --no-mcp-ask-agent or
      gateway.mcp_ask_agent=false; an embedder that never calls this gets
      none. Call before Start, like the other two. }
    procedure SetMCPAskAgent(V: Boolean);
    (* Run this listener's ask_agent turns on Host instead -- the
       --mcp-port companion hands them to the main gateway. A turn's
       permission asks are held by the server that runs it, and the
       desktop answers them on the main listener (/v1/permissions/<id>,
       which the MCP-only companion does not even route); the main server
       is also the one whose Stop waits for the turn. Host must outlive
       this listener's requests: the commands stop the main server first,
       which closes it to new turns, then the companion. *)
    procedure SetMCPAskAgentHost(Host: TGatewayServer);
    { The gateway turns this on when it connected the MCP servers itself:
      PUT /v1/config then connects a server that is added or turned on,
      without a restart. Off (the default, and --no-mcp): every MCP change
      waits for a restart. }
    procedure SetMCPLive(V: Boolean);
    { When True, this gateway responds only to /mcp / /v1/mcp/rpc
      (and the bare GET / health probes); every other route 404s.
      Used when --mcp-port spins up a second listener dedicated to
      the MCP surface so a heavy /v1/responses streaming load
      can't compete with MCP requests for Indy worker threads. }
    procedure SetMCPOnly(V: Boolean);
    procedure SetAppsOnly(V: Boolean);
    procedure Start(const BindAddr: string; Port: Integer);
    procedure Stop;
    procedure WaitForStop;
    { Channel webhook registration. Adds an exact-match POST route at Path
      that runs Handler when a client POSTs to it. Handlers must respond
      with 401 for unauthenticated requests; the dispatcher does not
      authenticate on its behalf. Mount must be called before Start so
      the route is in place when Indy binds. }
    procedure MountWebhook(const Path: string; Handler: TWebhookHandler);
  end;

(* Accumulate one stateless-endpoint turn into its per-endpoint
   stats bucket session (`_gateway_v1_chat` / `_gateway_v1_chat_
   completions` / `_gateway_v1_responses`). Exposed via the
   interface so a regression test can pin the contract -- the
   helper is the only path through which the gateway's
   stateless HTTP traffic reaches /v1/stats. *)
procedure AccumulateGatewayStatsRaw(const Cfg: TConfig;
                                    const BucketId, Title: string;
                                    const ProviderName, Model: string;
                                    const Usage: TUsageInfo;
                                    ToolCallsDispatched: Int64;
                                    TruncatedBytesSaved: Int64);

(* One finished gateway turn on the books. A turn on a named session
   (SessionId: X-PasClaw-Session, or the request's own session) is saved
   there, transcript and counters both; a turn on none is counted in the
   endpoint's stats bucket BucketId. Never both, so /v1/stats -- which
   adds up every session file -- counts it once. Exposed for the
   regression test. *)
procedure RecordGatewayTurn(const Cfg: TConfig;
                            const SessionId, SessionTitle: string;
                            const BucketId, BucketTitle: string;
                            const ProviderName, Model: string;
                            const Loop: TToolLoopResult);

(* The cached /v1/stats answer, kept for a few seconds so the Stats tab's
   polling does not walk the sessions directory every time.

   StatsCacheGet: True and the body while it is still fresh. Otherwise
   False and Gen, which names the cache as it is at this moment; the
   caller adds the totals up and hands Gen back to StatsCachePut.

   StatsCachePut keeps Body for the next few seconds -- unless the cache
   was dropped after that Gen was taken, in which case Body was put
   together from totals that have since been reset and is not kept (the
   result says which). Without that check a /v1/stats request already
   reading the sessions when POST /v1/stats/reset ran stored its
   pre-reset answer after the reset had cleared the cache, and the old
   totals were served for another five seconds.

   StatsCacheDrop forgets the cached body and makes every Gen handed out
   so far stale. Exposed for the regression test. *)
function StatsCacheGet(out Body: string; out Gen: Int64): Boolean;
function StatsCachePut(Gen: Int64; const Body: string): Boolean;
procedure StatsCacheDrop;

(* True when Path is a secret-bearing file the operator-facing /v1/fs
   browse must neither list nor serve. config.json holds cleartext
   provider api_keys, the gateway bearer token, mcp env, and the
   web_search key -- GET /v1/config masks all of those, but the raw file
   would leak them. Also hides .env files and TLS private keys that
   commonly sit beside it. Matches the resolved config path exactly
   (honours $PASCLAW_CONFIG) plus a basename denylist. On Unix it follows
   symlinks/hardlinks so an innocuously-named alias to the config cannot
   slip past the lexical compare. Exposed for tests. *)
function IsRestrictedFsPath(const Path: string): Boolean;

(* POST /v1/uploads?session=<chat>&name=<file>: the chat composers' file
   attachments. The body is the file's raw bytes. It is saved in the
   workspace the file tools use, at uploads/<chat>/<name>, and the answer
   names that workspace-relative path, which the composer writes into the
   message so the agent can open it with its file and shell tools.

   Narrow by construction: the client's name and chat are reduced to one
   plain path segment each (SafeUploadName, SafeUploadFolder: letters,
   digits, '.', '-', '_'; no leading dot, no separators, so no traversal
   and no hidden or option-like names), the target must lie inside the
   workspace both lexically and after symlinks are resolved, an existing
   file is never overwritten (name-2.ext, name-3.ext, ...), and the body is
   capped at ChatUploadMaxBytes. Exposed for tests. *)
const
  ChatUploadMaxBytes = Int64(64) * 1024 * 1024;
  { The gateway's step limit when neither --max-iter nor config's
    max_iterations names one. }
  GatewayDefaultMaxIter = 25;
  { How the gateway's step-limit notice says to raise the limit. Both
    ways exist: the Settings field writes max_iterations, and `pasclaw
    serve` / `pasclaw gateway` take the flag. }
  GatewayRaiseLimitHint =
    'Steps per turn in Settings (`max_iterations` in config) or `--max-iter`';

type
  TChatUploadResult = record
    Status:  Integer;   { the HTTP status: 200, or 400 / 403 / 413 / 500 }
    Error:   string;    { why, when Status <> 200 }
    RelPath: string;    { uploads/<chat>/<name>, '/'-separated }
    Name:    string;    { the leaf it was saved as }
    Bytes:   Int64;
  end;

function SafeUploadName(const Name: string): string;
function SafeUploadFolder(const Session: string): string;
function SaveChatUpload(const Session, Name: string; Data: TStream;
                        MaxBytes: Int64): TChatUploadResult;

(* Derive a session id from the OpenAI-standard `user` field (the same
   trick OpenClaw's gateway uses): when a /v1/chat/completions request
   carries no X-PasClaw-Session header but does carry `user`, hash it so
   repeated calls with the same value share an agent session -- a
   spec-clean client gets continuity without any custom header. Hashed
   rather than used raw: `user` is arbitrary client data (often an email
   or account id), and hashing keeps ids filesystem-uniform and keeps the
   raw value out of session listings and checkpoint paths. '' in -> ''
   out (no user field means stateless, exactly as before). Exposed for
   tests. *)
function SessionFromUserField(const UserVal: string): string;

{ messages[] of an OpenAI-shaped chat request as PasClaw messages: the
  role and the content -- a string, or an array of parts whose text parts
  are joined. Image parts are left out here (nothing is fetched or
  saved). False when the array is missing or empty. Shared by
  /v1/chat/completions and /v1/context so both read a request the same
  way. }
function ChatRequestMessages(Req: TJsonObject; out Msgs: TMessageArray): Boolean;

(* The same, and with ReadImages a user message's image_url parts become
   its pictures (TMessage.Images; PasClaw.Gateway.ImageInput). Status 200
   when read; 400 with Err when messages[] is missing or empty (Err '') or
   a picture cannot be used, or is in a message that is not the user's
   (Err says which). *)
function ReadChatRequestMessages(Req: TJsonObject; ReadImages: Boolean;
                                 out Msgs: TMessageArray; out Err: string): Integer;

(* The system side of a /v1/chat/completions turn, shared with
   /v1/context so the breakdown is of the prompt the turn really sends.

   No system message in Msgs: PasClaw's prompt is composed -- Sections,
   joined into SystemPrompt, with WorkState after it -- and the result is
   True. A system message present: it is the caller's prompt and stands
   alone, only the mode directive goes into it, and the result is False
   with Sections empty and SystemPrompt ''. *)
function ComposeChatSystem(Cfg: TConfig; const UserSys, WorkState: string;
                           ToolsEnabled: Boolean; Mode: TPasClawMode;
                           var Msgs: TMessageArray;
                           out Sections: TPromptSectionArray;
                           out SystemPrompt: string): Boolean;

{ Is S (a JSON value as written) a whole number: digits, with an optional
  minus? What PUT /v1/config asks of max_iterations before reading it --
  "40" and 2.5 are not. Exposed for tests. }
function IsWholeNumberText(const S: string): Boolean;

(* Resolve a /v1/responses request's tool_choice into the
   TChatOptions.ToolChoice convention: '' when absent/unrecognised (the
   provider default applies), 'auto'/'none'/'required', or a tool NAME to
   force. Accepts the keyword string form and both object forms that name
   a function -- the Responses API's flat top-level "name", and the
   Chat-Completions nested function.name. Exposed for tests. *)
function ResolveResponsesToolChoice(Req: TJsonObject): string;

{ One transcript message as the session routes serialise it -- role,
  content, and the tool work (flattened calls + tool_call_id, each call
  and tool turn with the one-line summary the live stream showed) a client
  needs to rebuild tool cards on reload. Public because the SHAPE is the
  contract the desktop's reopened chats depend on, and a shape only a
  live socket can observe is a shape no test can pin. }
function TranscriptMessageJSON(const M: TMessage): TJsonObject;

implementation

uses
  PasClaw.Workspaces,
  PasClaw.Platform,                { SetHandleNoInherit -- sockets kept out of children }
  PasClaw.Gateway.ImageInput,      { image parts on the OpenAI routes }
  PasClaw.Providers.MessageImage,  { the caps, MessagesHaveImages }
  PasClaw.Gateway.ConfigApply,   { what a PUT /v1/config applied now, what waits }
  PasClaw.Tools.ComputerUse,   { ApplyComputerUseTools -- the Settings switch, live }
  PasClaw.Agent.Verify,   { FormatVerificationNotice -- every route says when a turn is NOT verified }
  PasClaw.Agent.Guide,    { GuideStatsJSON / GuideStatsReset -- guided runs in /v1/stats }
  PasClaw.Config.Guide,   { GuideTurnStatsJSON -- a guided turn's own stats in its reply }
  DateUtils,
  {$IFDEF FPC}{$IFDEF UNIX}BaseUnix,{$ENDIF}{$ENDIF}
  { Windows API for IsRestrictedFsPath's reparse-point resolution
    (CreateFileW / GetFinalPathNameByHandleW / CloseHandle and the
    DWORD, FILE_SHARE_* and OPEN_EXISTING declarations they need).
    Spelled the way the rest of the tree spells it -- Cron.State and
    Agent.Steering use exactly this pair. }
  {$IFDEF MSWINDOWS}{$IFDEF FPC}Windows,{$ELSE}Winapi.Windows,{$ENDIF}{$ENDIF}
  { realpath(3) for Delphi on macOS / Linux -- same binding
    PasClaw.Platform already uses. }
  {$IFNDEF FPC}{$IFDEF POSIX}Posix.Stdlib, Posix.Base,{$ENDIF}{$ENDIF}
  IdTCPConnection,
  PasClaw.Logger,
  PasClaw.Utils,
  PasClaw.Updater,   { the web UI's update: /v1/update }
  PasClaw.Crypto.HMAC,        { Base64ToBytes -- decode binary KB uploads }
  PasClaw.Crypto.Random,      { GetRandomBytes -- per-process relay token }
  PasClaw.Skills.Loader,
  PasClaw.Skills.Pending,
  PasClaw.Workflow,
  PasClaw.Workflow.Store,
  PasClaw.Workflow.Dispatch,  { WorkflowDispatch -- MCP / llm / registry node caller }
  PasClaw.Workflow.Export,    { GET /v1/workflows/<id>/export }
  PasClaw.Workflow.Share,     { POST /v1/workflows/import }
  PasClaw.Workflow.App,       { POST /v1/workflows/<id>/app; the app action `workflow` }
  PasClaw.Apps.Errors,        { AppErrorsSessionNote -- a project chat sees its app's errors }
  PasClaw.MCP.Bridge,         { MCPCallStructured -- replicate search/model proxy }
  PasClaw.MCP.SignIn,         { OAuth sign-ins from the web UI, the desktops, the agent }
  PasClaw.MCP.Catalog,        { KnownMCPServers -- GET /v1/mcp/catalog }
  PasClaw.MCP.Directory,      { GET /v1/mcp/directory -- the pasclaw.dev MCP directory }
  PasClaw.MCP.Cache,          { CachePath -- POST /v1/mcp/refresh }
  PasClaw.Tools.Types,        { TTool -- MCP tool enumeration for the palette }
  PasClaw.Skills.Zip,       { PackDirToZip -- workspace export download }
  PasClaw.Backup,           { /v1/backups -- RunBackup / RunRestore / ListBackupArchives }
  PasClaw.Doctor,           { GET /v1/doctor -- RunDoctorChecks }
  PasClaw.Tools.CodeLang,   { execute_code.default_lang -- live apply, /v1/execute-code/langs }
  PasClaw.Tools.ExecuteCode,{ RefreshExecuteCodeTool -- the description follows the setting }
  PasClaw.Skills.Install,   { InstallSkillTarget / RemoveSkillFiles / IsSafeSkillName }
  PasClaw.Skills.Provenance, { ReadProvenance / VerifySkill -- GET /v1/skills }
  PasClaw.Skills.ClawHub,  { SearchClawHub -- catalog search (clawhub.ai) }
  PasClaw.Skills.PasClawHub, { SearchPasClawHub -- catalog search (pasclaw.dev) }
  PasClaw.KB.Index,        { IKBIndex -- /v1/kb list / upload / search }
  PasClaw.Memory.Index,    { IMemoryIndex / NewMemoryIndex -- /v1/memory/search }
  PasClaw.Memory.Vector,   { NewVectorMemoryIndex -- hybrid memory search }
  { PasClaw.Gateway.RelayQueue is in the interface uses clause -- needed
    there because TGatewayServer's FRelayQueue field references the
    type. Don't re-import here. }
  PasClaw.Tools.Sandbox,
  PasClaw.Checkpoints,          { web UI checkpoints: Init/BeginTurn/Undo/Redo/state }
  PasClaw.Memory.AutoDistill,   { opt-in per-turn fact distillation }
  PasClaw.Memory.Facts,         { fact store for the web Memory tab (Phase 5b) }
  PasClaw.Memory.Distill,       { TFact + NormaliseFact for manual remember }
  PasClaw.Memory.Facts.Embed,   { Phase 4c: semantic fact embedder }
  PasClaw.Memory.Rerank,        { reranker registry: DEFAULT_RERANKER, RerankerKeys }
  PasClaw.Memory.Rerank.Serve,  { local ONNX cross-encoder for /v1/rerank }
  PasClaw.Memory.Rerank.LLM,    { LLM fallback reranker (asks the chat model) }
  PasClaw.DecisionModels,       { decision models (Gemini Decision 1, Jev) }
  PasClaw.DecisionModels.Gate,  { ...used at a point only where a bench showed it helps }
  PasClaw.Memory.Rerank.Decision,
  PasClaw.Memory.Provision,     { background embed/reranker provisioning for the web Memory dialog }
  PasClaw.Providers.Factory,
  PasClaw.Providers.Catalog,   { TProviderSpec for /v1/models discovery }
  PasClaw.Providers.Models,    { DiscoverModels / cache -- /v1/models roster }
  PasClaw.Config.Profile,      { ResolveProfileBodies -- /v1/providers/<name>/models }
  PasClaw.Stream.Reliability,
  PasClaw.Agent.Compact,
  PasClaw.Agent.Prune,
  PasClaw.Agent.ContextUsage,  { BuildContextUsage -- /v1/context }
  PasClaw.Agent.Suggest,       { the next-prompt guess -- /v1/suggest }
  PasClaw.Providers.Relay,     { IsRelayProvider -- /v1/suggest never sends the session }
  PasClaw.Identity,
  PasClaw.Vault.Client,     { SearchVault / GetVaultEntry -- /v1/vault browse }
  PasClaw.Gateway.ToolView,
  PasClaw.Gateway.Background, { /v1/background -- the background-jobs view }
  PasClaw.Cron.State,       { last_fired on GET /v1/cron }
  PasClaw.Gateway.WebUI,
  PasClaw.Gateway.Desktop,  { desktop client surface: workspaces, projects,
                              tasks, jobs, apps, pages }
  PasClaw.Desktop.Events,   { the /v1/desktop/events fan-out }
  PasClaw.Gateway.RunFile,  { StopRequested -- WaitForStop returns on SIGINT/SIGTERM }
  PasClaw.Gateway.Warm,     { prompt_cache.warm keep-alive pings }
  PasClaw.Agents,           { standing agents: roster, mailbox, run state }
  PasClaw.Agents.Tools,     { SetCallingAgent -- who a `send` is from }
  PasClaw.Projects.Store,   { job/task records the desktop callbacks write }
  PasClaw.Projects.Links,   { ConversationProject -- a session's "project" }
  PasClaw.Apps,             { AppAuthoringRules -- a task run's app rules }
  PasClaw.Apps.Runner,      { StopAllApps on shutdown }
  PasClaw.Pages,            { BuildPagePrompt / TPageKind }
  PasClaw.Gateway.Auth,     { CheckGatewayAuth -- bearer-token middleware
                              fired at the top of OnCommandGet. Off when
                              Cfg.Gateway.Token is empty (the default);
                              when set, every non-exempt route requires
                              `Authorization: Bearer <token>` or
                              `?token=<token>` and returns 401 otherwise. }
  PasClaw.Otel;             { http.server.request span wrapping every
                              inbound /v1/* call. Parent context comes
                              from the incoming traceparent header (W3C
                              Trace Context) when present, so an upstream
                              caller's trace stays connected to the agent
                              turn that gets kicked off by this request. }

{$IF DEFINED(FPC) AND DEFINED(MSWINDOWS)}
type
  { FPC's Windows unit, imported above for CanonicalPath, declares a
    TCriticalSection record and a TMessage record of its own; this unit
    means the SyncObjs class and the chat message. }
  TCriticalSection = SyncObjs.TCriticalSection;
  TMessage = PasClaw.Providers.Types.TMessage;
{$IFEND}

var
  { Process-wide cache for the /v1/stats response. Walking the
    sessions directory + summing the per-session counters is fine
    for "low hundreds" of sessions, expensive for thousands.
    Five-second TTL keeps the UI's auto-refresh free while still
    surfacing fresh numbers when the operator hits /stats directly
    after a turn. Reset to (0, '') on first call.

    GStatsCacheLock guards these two globals. Indy serves each request
    on its own worker thread (see RunCheckpointedLoop: turns from
    different sessions run concurrently), and the web UI auto-refreshes
    /v1/stats, so two threads can hit HandleStats at once -- reading and
    writing GStatsCacheBody without a lock is a data race (a torn read of
    the string, or two writers stomping each other). The lock brackets
    ONLY the tiny read/write of the pair, never the expensive session
    walk, so it does not serialise the aggregation itself. }
  GStatsCacheUntil:    TDateTime = 0;
  GStatsCacheBody:     string    = '';
  GStatsCacheTtlSecs:  Integer   = 5;
  { Goes up every time the cache is dropped (StatsCacheDrop): an answer
    put together before a drop is recognised by the number it started
    under and not stored. Guarded by GStatsCacheLock with the other two. }
  GStatsCacheGen:      Int64     = 0;
  GStatsCacheLock:     TCriticalSection = nil;

  { Mutex around the per-endpoint stats sessions
    (_gateway_v1_chat / _gateway_v1_chat_completions /
    _gateway_v1_responses). Each gateway request that completes
    reads-modifies-writes its bucket's session file; without this
    a concurrent pair of /v1/chat/completions calls could land
    in the load-accumulate-save race and lose one turn's worth
    of counters. Single lock is fine: the work inside is a
    tiny TSession.Save (one fwrite of a few KB), bucket
    contention is low, and contention across buckets is rare in
    practice (operators tend to use one endpoint at a time). }
  GGatewayStatsLock: TCriticalSection = nil;

type
  (* Working-state flush for gateway compactions.

     For a passthrough caller the gateway's transcript IS its memory:
     the request carries the full message history, so a snapshot adds
     nothing while the transcript still exists. Compaction is the one
     moment that stops being true. The older half is about to leave the
     transcript for good, and a CLI `pasclaw resume <id>` of this same
     session -- the store is shared across surfaces -- would find
     neither the messages nor the snapshot the CLI expects to inject.

     (A session_context turn is the other case, and it needs the
     snapshot even harder: there the server owns the transcript, so a
     compaction drops context no client can send again.
     PersistGatewaySession refreshes the snapshot every turn for those,
     and HandleChatCompletions reads it back into the prompt. This hook
     stays because it fires at the exact moment of the drop, with the
     pre-drop history in hand -- which is the one view neither of those
     has.)

     So: flush exactly once, at drop time, with the full pre-drop
     history. CompactOpts.OnBefore is `of object` and carries no
     session id, hence this one-field object; RunCheckpointedLoop
     creates it per run (it has both the id and a local config copy)
     and frees it after. Load-update-save keeps no session object
     alive across the call, and the stats lock serializes it against
     the accumulator's own load-save of the same file. *)
  TCompactFlush = class
  private
    FSessionId: string;
  public
    constructor Create(const ASessionId: string);
    procedure OnBefore(const Messages: array of TMessage);
  end;

constructor TCompactFlush.Create(const ASessionId: string);
begin
  inherited Create;
  FSessionId := ASessionId;
end;

procedure TCompactFlush.OnBefore(const Messages: array of TMessage);
var
  S: TSession;
  Arr: TMessageArray;
  i: Integer;
begin
  { Guarded again here, not just at wiring: the id is the caller's
    X-PasClaw-Session header, and an unsafe one must not mint a file. }
  if not IsSafeSessionId(FSessionId) then Exit;
  SetLength(Arr, Length(Messages));
  for i := 0 to High(Messages) do Arr[i] := Messages[i];
  GGatewayStatsLock.Enter;
  try
    S := TSession.Create(FSessionId);
    try
      UpdateWorkingStateAfterTurn(S.Meta, Arr);
      (* The record, before the drop takes it.

         This hook fires with the FULL pre-drop history, which is the
         one moment anybody holds it: a second later the loop replaces
         the older half with a summary and every surface writes that
         back as the session. Flush whatever is not logged yet, then
         mark the count stale -- the live array is about to be rebuilt
         around the summary, so the next save re-anchors it. *)
      LogSessionTurn(S.Meta, Arr);
      S.Meta.LogPending := True;
      S.Save;
    finally
      S.Free;
    end;
  finally
    GGatewayStatsLock.Leave;
  end;
end;

type
  (* Running session stats for a gateway turn: after every model call the
     loop hands over what it has run up (TToolLoopConfig.OnRunningStats)
     and this adds it to the named session's meta.stats on disk, so a long
     turn's tokens -- and its cost -- show while it runs, not only when it
     ends. PersistGatewaySession then adds only the rest
     (UnpersistedTurnStats). Wired only for turns PersistGatewaySession
     records into that same session; the stats lock serialises the
     load-update-save with every other writer of a session's stats. *)
  TStatsFlush = class
  private
    FSessionId, FModel, FProvider: string;
  public
    constructor Create(const ASessionId, AModel, AProvider: string);
    function OnRunningStats(const Usage: TUsageInfo;
                            ToolCalls, TruncatedBytes: Int64): Boolean;
  end;

{ The provider's name for a loop config, '' when it has none. }
function LoopProviderName(const C: TToolLoopConfig): string;
begin
  if C.Provider <> nil then Result := C.Provider.GetName else Result := '';
end;

constructor TStatsFlush.Create(const ASessionId, AModel, AProvider: string);
begin
  inherited Create;
  FSessionId := ASessionId;
  FModel     := AModel;
  FProvider  := AProvider;
end;

function TStatsFlush.OnRunningStats(const Usage: TUsageInfo;
                                    ToolCalls, TruncatedBytes: Int64): Boolean;
var
  D: TSessionStats;
begin
  Result := False;
  if not IsSafeSessionId(FSessionId) then Exit;
  D := Default(TSessionStats);
  D.InputTokens          := Usage.InputTokens;
  D.OutputTokens         := Usage.OutputTokens;
  D.CacheReadTokens      := Usage.CacheReadTokens;
  D.CacheCreatedTokens   := Usage.CacheCreatedTokens;
  D.ToolCalls            := ToolCalls;
  D.TruncationBytesSaved := TruncatedBytes;
  GGatewayStatsLock.Enter;
  try
    Result := AddSessionFileStats(FSessionId, D, FModel, FProvider);
  finally
    GGatewayStatsLock.Leave;
  end;
end;

const
  { Bucket session ids. These are real session JSON files written
    under $PASCLAW_HOME/workspace/sessions/ -- HandleStats walks
    that directory so they show up in /v1/stats totals without
    any aggregator changes. The leading underscore is intentional
    (IsSafeSessionId allows it) so they sort to the top of the
    sidebar and are visually distinct from operator-named
    sessions. The web UI shows the Title we set on first save
    ("(gateway: /v1/chat/completions)" etc.), so even when an
    operator clicks one in the sidebar the purpose is obvious. }
  GW_BUCKET_V1_CHAT             = '_gateway_v1_chat';
  GW_BUCKET_V1_CHAT_COMPLETIONS = '_gateway_v1_chat_completions';
  GW_BUCKET_V1_RESPONSES        = '_gateway_v1_responses';
  { ask_agent turns over /mcp (PasClaw.MCP.Server) -- an external host's
    spend, counted apart from the gateway's own chat traffic. }
  GW_BUCKET_MCP_ASK_AGENT       = '_gateway_mcp_ask_agent';

(* One bucket per (endpoint, provider, model), not per endpoint.

   Meta.Model and Meta.Provider are scalar and get overwritten on every
   request, so a single per-endpoint bucket attributed its ENTIRE
   cumulative token total to whichever request landed last. With 100
   requests on one model followed by one request on another, the
   /v1/stats by_model table credited all 150,015 tokens to the model
   that used 15, and the model that did the work vanished from the
   table completely. Totals were always right; only the breakdown was
   wrong -- which is the half the web UI renders as a per-model table
   with no caveat, and its model picker makes switching models the
   normal case.

   Scoping the id by the fields being reported makes those scalars true
   by construction: every request in a bucket shares its provider and
   model, so overwriting them is a no-op rather than a lie. No schema
   change -- this is option (a) named in AccumulateGatewayStats below.

   PROVIDER, not just model. Keying on model alone left by_provider
   with the identical defect: /v1/config can switch the primary
   provider while clients keep sending the same model string, and two
   providers commonly serve one name (a direct vendor key and an
   aggregator both answering "claude-opus-4-7"). Those shared a bucket,
   and by_provider credited the first provider's tokens to the second.
   Codex P2 on PR #586 -- the same failure this function exists to fix,
   surviving in the other column.

   HASH SUFFIX, because the readable part is lossy. Sanitising maps
   every character outside [A-Za-z0-9_-] to '-', so "openai/gpt-5" and
   "openai:gpt-5" flatten to one string; trailing separators are
   stripped; and anything past MaxReadable is truncated, which collides
   any two long ids sharing a prefix -- entirely plausible for dated or
   versioned model names. A collision merges counters and reinstates
   the very misattribution being fixed, so the id carries a 32-bit
   FNV-1a of the RAW provider and model, separated by a byte that
   cannot occur in either. The readable prefix stays for humans reading
   the session list; the suffix is what makes the identity sound.
   Codex P2 on PR #586.

   Empty provider AND model falls back to the bare endpoint id: it
   keeps today's behaviour for passthrough paths that never learn a
   model name, and gives those tokens a stable home rather than a
   bucket named "_gateway_v1_chat_-0000000". *)
function GatewayBucketId(const Endpoint, ProviderName, Model: string): string;
const
  { 128 is IsSafeSessionId's ceiling. Longest endpoint prefix is
    _gateway_v1_chat_completions (28); plus '_' plus 64 readable plus
    '-' plus 8 hex leaves headroom. }
  MaxReadable = 64;

  { Deterministic across processes and runs -- the id must be stable or
    yesterday's bucket is orphaned on every restart. FNV-1a over bytes,
    not a codepage-sensitive string hash. }
  function Fnv1a32(const S: string): LongWord;
  var
    i: Integer;
  begin
    Result := LongWord($811C9DC5);
    for i := 1 to Length(S) do
    begin
      Result := Result xor LongWord(Byte(S[i]));
      Result := Result * LongWord($01000193);
    end;
  end;

var
  i: Integer;
  C: Char;
  Clean, Raw: string;
begin
  { #1 cannot appear in a provider name or a model id, so the two
    fields cannot be confused with each other by the hash: provider
    "a" + model "bc" must not collide with provider "ab" + model "c". }
  Raw := ProviderName + #1 + Model;
  if (ProviderName = '') and (Model = '') then Exit(Endpoint);

  Clean := '';
  for i := 1 to Length(Raw) do
  begin
    C := Raw[i];
    if ((C >= 'a') and (C <= 'z')) or ((C >= 'A') and (C <= 'Z')) or
       ((C >= '0') and (C <= '9')) or (C = '-') or (C = '_') then
      Clean := Clean + C
    else
      Clean := Clean + '-';
    if Length(Clean) >= MaxReadable then Break;
  end;
  { Trim separator runs at both ends so the readable part does not end
    in a dash butting against the hash delimiter. }
  while (Clean <> '') and (Clean[Length(Clean)] = '-') do
    SetLength(Clean, Length(Clean) - 1);
  while (Clean <> '') and (Clean[1] = '-') do
    Delete(Clean, 1, 1);

  Result := Endpoint + '_';
  if Clean <> '' then Result := Result + Clean + '-';
  Result := Result + LowerCase(IntToHex(Fnv1a32(Raw), 8));
end;

procedure AccumulateGatewayStatsRaw(const Cfg: TConfig;
                                    const BucketId, Title: string;
                                    const ProviderName, Model: string;
                                    const Usage: TUsageInfo;
                                    ToolCallsDispatched: Int64;
                                    TruncatedBytesSaved: Int64);
{ Field-shape primitive. The Loop-shape overload below just unpacks
  TToolLoopResult into these fields; passthrough call sites that
  don't have a Loop (the /v1/responses HasFunctionTools branch
  goes straight to FProvider.Chat / ChatStream, no RunToolLoop)
  call this directly with the provider's own usage.

  Codex P2 on PR #204 caught that the Loop-only signature meant
  the Codex/openai-style /v1/responses traffic with client tools
  silently bypassed accumulation, leaving the _gateway_v1_responses
  bucket stuck at zero for that endpoint's main flow. }
var
  S: TSession;
begin
  if not Cfg.StatsCollectionEnabled then Exit;
  if BucketId = '' then Exit;
  GGatewayStatsLock.Enter;
  try
    S := TSession.Create(BucketId);
    try
      if (not S.MetaExists) and (S.Meta.Title = '') then
        S.Meta.Title := Title;
      if Model        <> '' then S.Meta.Model    := Model;
      if ProviderName <> '' then S.Meta.Provider := ProviderName;
      AccumulateTurnStats(S.Meta,
                          Usage.InputTokens,
                          Usage.OutputTokens,
                          Usage.CacheReadTokens,
                          Usage.CacheCreatedTokens,
                          ToolCallsDispatched,
                          TruncatedBytesSaved);
      S.Touch;
      S.Save;
    finally
      S.Free;
    end;
  finally
    GGatewayStatsLock.Leave;
  end;
end;

function PersistGatewaySession(const Cfg: TConfig;
                               const SessionId, Title: string;
                               const ProviderName, Model: string;
                               const Loop: TToolLoopResult): Boolean;
(* Persist a gateway turn as a REAL session when the request named one.

   The stats buckets (_gateway_v1_chat and friends) deliberately keep
   counters and no transcript -- they aggregate stateless passthrough, where
   the conversation belongs to the caller. But a request that carries
   X-PasClaw-Session (or an OpenAI `user` field we map to one) is not
   passthrough: the operator has named a durable conversation, and every
   other surface treats that as a session on disk.

   Without this the gateway was the only surface whose sessions never
   existed, which quietly disabled the whole failure-learning chain for it:
   `pasclaw learn` mines sessions, `--write-scars` turns recurring failures
   into SCARS.md, and SCARS.md feeds the prompt. Someone driving PasClaw
   through the web UI, the desktop app or the HTTP API got none of it, and
   the agent kept relearning mistakes it had already made there.

   Opt-in by construction -- no session id, no transcript, so stateless API
   traffic is unchanged.

   The turn's counters go into the same session (meta.stats), and True
   says so: the caller then leaves the endpoint's stats bucket alone. They
   used to go to the bucket either way, so a conversation driven through
   the gateway (`pasclaw agent --attach --session X`, the web UI) kept its
   transcript in X and its tokens in a separate
   _gateway_v1_chat_completions_<model> file, and X's own totals stopped
   at its last local turn. False -- no session named, or it could not be
   saved -- and the caller counts the turn in the bucket as before, so a
   turn is counted exactly once either way. *)
var
  S: TSession;
  i: Integer;
  Refusal: string;
  RestUsage: TUsageInfo;
  RestToolCalls, RestTruncated: Int64;
begin
  Result := False;
  if Trim(SessionId) = '' then Exit;
  if not IsSafeSessionId(SessionId) then Exit;
  (* Under the stats lock, load to save. TStatsFlush adds a running turn's
     counters to this same file under that lock; without it here, this
     load could read the file, a concurrent turn on the same session could
     flush into it (and count that usage as persisted), and this save
     would then write the older copy back -- losing those tokens for good,
     since the other turn's end-of-turn add leaves them out. *)
  GGatewayStatsLock.Enter;
  try
  try
    S := TSession.Create(SessionId);
    try
      if S.Meta.Title = '' then S.Meta.Title := Title;
      if Model        <> '' then S.Meta.Model    := Model;
      if ProviderName <> '' then S.Meta.Provider := ProviderName;
      SetLength(S.Messages, Length(Loop.FinalMessages));
      for i := 0 to High(Loop.FinalMessages) do
        S.Messages[i] := Loop.FinalMessages[i];

      (* Append the answer. RunToolLoop returns FinalMessages as the history
         it fed the provider, and exits the moment a response arrives with no
         tool calls -- so the assistant turn carrying that response is in
         Loop.Content and NOT in the array. Copying the array verbatim
         persisted a transcript that stops one turn short: a no-tool request
         saved only the incoming history, and a tool-using one stopped at the
         last tool result. The reply the caller actually received was the one
         thing missing, from the session, from a web reload, and from
         anything `pasclaw learn` reads. (Codex P1 on #556.)

         Guarded on non-empty so a turn that genuinely produced no text -- an
         aborted stream -- does not gain a blank assistant turn that never
         existed.

         And not when the provider refused. A hard provider failure is NOT
         empty: RunToolLoop hands the provider's error text back as the
         content ("anthropic error: status=-1 msg=Connection Closed
         Gracefully."). Saved as the assistant's reply, it went back to the
         model as something the assistant had said on every later turn of a
         session_context conversation, and a reload showed it as an answer.
         The turn's history (the question, any tools that ran) is still
         saved; only the error is not dressed up as a reply. *)
      (* Record the loop history BEFORE the reply is appended, and the
         reply separately AFTER -- because on a compacting turn they
         need different handling. TCompactFlush fired mid-loop with the
         pre-drop history and set LogPending; the re-anchor that flag
         asks for treats everything alive as already-logged-or-summary.
         That was true when the flag was set, and stops being true the
         moment the reply lands: the reply postdates the flush, so an
         appended-then-re-anchored reply was simply swallowed. Found
         live: the record held the compacting turn's question and not
         its answer. Logging in two steps means the re-anchor sees
         exactly the array the flush saw, and the reply is appended on
         its own, on every path. *)
      LogSessionTurn(S.Meta, S.Messages);
      if (Trim(Loop.Content) <> '') and not ProviderRefused(Loop, Refusal) then
      begin
        SetLength(S.Messages, Length(S.Messages) + 1);
        S.Messages[High(S.Messages)] := MakeMessage(mrAssistant, Loop.Content);
        { and what it thought before answering, for a reader }
        S.Messages[High(S.Messages)].Thinking := Loop.FinalThinking;
        { The reply enters the record and the count together, so the
          next turn's diff still starts in the right place. }
        if AppendSessionLog(S.Meta.Id, [S.Messages[High(S.Messages)]]) > 0 then
          S.Meta.LoggedCount := S.Meta.LoggedCount + 1;
      end;
      S.Meta.SystemPromptOverride := Loop.FinalSystemPrompt;
      (* And refresh the snapshot every turn, the way the TUI does.

         TCompactFlush writes it at drop time, which covers the moment
         context is lost -- but only for a session that ever compacts.
         Doing it here as well means a session-context conversation
         carries what it edited, ran and broke from its very first turn,
         and a `pasclaw resume` of the same session finds it too. *)
      UpdateWorkingStateAfterTurn(S.Meta, S.Messages);
      if Cfg.StatsCollectionEnabled then
      begin
        { Only what TStatsFlush has not written into this file already. }
        UnpersistedTurnStats(Loop, RestUsage, RestToolCalls, RestTruncated);
        AccumulateTurnStats(S.Meta,
                            RestUsage.InputTokens,
                            RestUsage.OutputTokens,
                            RestUsage.CacheReadTokens,
                            RestUsage.CacheCreatedTokens,
                            RestToolCalls,
                            RestTruncated);
      end;
      S.AutoTitle;
      S.Touch;
      S.Save;
      Result := True;
      { For /v1/suggest's "auto": did this turn read from the provider's
        cache, and when did it end. In memory only. }
      SuggestNoteTurnEnded(SessionId, Loop.TotalUsage.CacheReadTokens);
    finally
      S.Free;
    end;
  except
    { A transcript we could not write must never fail the request the
      caller actually asked for. }
    on E: Exception do
      LogWarn('gateway: could not persist session %s: %s', [SessionId, E.Message]);
  end;
  finally
    GGatewayStatsLock.Leave;
  end;
end;

procedure AccumulateGatewayStats(const Cfg: TConfig;
                                 const BucketId, Title: string;
                                 const ProviderName, Model: string;
                                 const Loop: TToolLoopResult);
{ Per-endpoint stats bucket for stateless gateway requests. The
  gateway's chat / chat-completions / responses endpoints don't
  carry session state across requests (OpenAI-compatible APIs
  are stateless by convention), so we'd otherwise see no entries
  at /v1/stats for those paths. Bucketing by endpoint folds every
  request through that endpoint into one synthetic session whose
  Turns / tokens / tool-calls counters accumulate across calls.

  Bucket granularity is (endpoint, model), via GatewayBucketId --
  option (a) of the two this comment used to weigh. It was
  aggregate-per-endpoint, and because Meta.Model / Meta.Provider are
  scalar and overwritten per request, that attributed a bucket's whole
  cumulative total to whichever model ran last: measured at 150,015
  tokens credited to a model that used 15, with the model that used
  150,000 absent from the table entirely. Totals were unaffected
  throughout; only the by_model / by_provider breakdown was wrong.
  Scoping the id by model makes the scalar field true by construction.

  Migration: buckets written before this change keep their old ids and
  their old (misattributed) history. Nothing reads them differently --
  HandleStats just walks the directory -- so old rows persist under the
  last model they saw, and new traffic accumulates correctly alongside.
  Operators who want a clean table delete the _gateway_* sessions.

  Thread safety: a global TCriticalSection (inside the Raw
  primitive below) serialises the open-accumulate-save sequence.
  Two concurrent calls to the same endpoint would otherwise race
  the file. Bucket granularity is fine for the contention we
  expect (operator driving one tab at a time); per-bucket locks
  could come later if a multi-tenant deploy showed contention. }
var
  RestUsage: TUsageInfo;
  RestToolCalls, RestTruncated: Int64;
begin
  { What a TStatsFlush already put in a named session stays counted there
    (a turn whose session could not be saved falls back to here). }
  UnpersistedTurnStats(Loop, RestUsage, RestToolCalls, RestTruncated);
  AccumulateGatewayStatsRaw(Cfg, BucketId, Title, ProviderName, Model,
                            RestUsage, RestToolCalls, RestTruncated);
end;

procedure RecordGatewayTurn(const Cfg: TConfig;
                            const SessionId, SessionTitle: string;
                            const BucketId, BucketTitle: string;
                            const ProviderName, Model: string;
                            const Loop: TToolLoopResult);
begin
  if not PersistGatewaySession(Cfg, SessionId, SessionTitle, ProviderName, Model, Loop) then
    AccumulateGatewayStats(Cfg, BucketId, BucketTitle, ProviderName, Model, Loop);
end;

function GenerateRelayWorkerToken: string;
(* Crockford base32, 8 chars in two 4-char groups, hyphen-separated.
   Format detailed at the FRelayToken assignment site below. Picks
   each output char from 32 alphabet entries -- since 256/32 = 8
   exactly, `Bytes[i] and $1F` (low 5 bits) is uniform without
   modulo bias. *)
const
  ALPHABET = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';   { Crockford base32; no I/L/O/U }
var
  B: TBytes;
  i: Integer;
  S: string;
begin
  B := GetRandomBytes(8);
  S := '';
  for i := 0 to High(B) do
    S := S + ALPHABET[(B[i] and $1F) + 1];
  Result := Copy(S, 1, 4) + '-' + Copy(S, 5, 4);
end;

function NormaliseTokenForCompare(const S: string): string;
(* Crockford base32 is case-insensitive on input by convention --
   operators dictating "A8M9-PXRT" over the phone may key it as
   "a8m9-pxrt" or "A8M9PXRT" (no hyphen). Normalise both sides to
   uppercase + stripped hyphens before constant-time compare. *)
var
  i: Integer;
begin
  Result := '';
  for i := 1 to Length(S) do
    if S[i] <> '-' then
      Result := Result + UpCase(S[i]);
end;

function SessionFromUserField(const UserVal: string): string;
var
  Digest: TBytes;
  i: Integer;
begin
  Result := '';
  if Trim(UserVal) = '' then Exit;
  Digest := SHA256Bytes(TEncoding.UTF8.GetBytes(Trim(UserVal)));
  { 8 bytes = 16 hex chars -- ample for distinguishing client sessions,
    short enough to stay readable in /v1/sessions listings. }
  Result := 'user-';
  for i := 0 to 7 do
    Result := Result + LowerCase(IntToHex(Digest[i], 2));
end;

function ReadChatRequestMessages(Req: TJsonObject; ReadImages: Boolean;
                                 out Msgs: TMessageArray; out Err: string): Integer;
var
  MsgArr, Parts: TJsonArray;
  MsgObj: TJsonObject;
  i, Count: Integer;
  Text: string;
  Imgs: TMessageImageArray;
begin
  Result := 400;
  Err := '';
  SetLength(Msgs, 0);
  Count := 0;
  MsgArr := Req.ChildArray('messages');
  if MsgArr = nil then Exit;
  try
    if MsgArr.Count = 0 then Exit;
    SetLength(Msgs, MsgArr.Count);
    for i := 0 to MsgArr.Count - 1 do
    begin
      MsgObj := MsgArr.ItemObject(i);
      if MsgObj = nil then Continue;
      try
        Msgs[i] := MakeMessage(MsgRoleFromString(MsgObj.GetStr('role', 'user')),
                                MsgObj.GetStr('content', ''));
        Parts := MsgObj.ChildArray('content');
        if Parts <> nil then
        try
          Imgs := nil;
          if not ReadContentParts(Parts, ReadImages, Count, Text, Imgs, Err) then
          begin
            Err := Format('messages[%d]: %s', [i, Err]);
            Exit;
          end;
          Msgs[i].Content := Text;
          if (Length(Imgs) > 0) and (Msgs[i].Role <> mrUser) then
          begin
            Err := Format('messages[%d]: images are read only in user messages', [i]);
            Exit;
          end;
          Msgs[i].Images := Imgs;
        finally
          Parts.Free;
        end;
      finally
        MsgObj.Free;
      end;
    end;
    Result := 200;
  finally
    MsgArr.Free;
  end;
end;

function ChatRequestMessages(Req: TJsonObject; out Msgs: TMessageArray): Boolean;
var
  Err: string;
begin
  Result := ReadChatRequestMessages(Req, False, Msgs, Err) = 200;
end;

function ComposeChatSystem(Cfg: TConfig; const UserSys, WorkState: string;
                           ToolsEnabled: Boolean; Mode: TPasClawMode;
                           var Msgs: TMessageArray;
                           out Sections: TPromptSectionArray;
                           out SystemPrompt: string): Boolean;
begin
  SetLength(Sections, 0);
  SystemPrompt := '';
  Result := not HasSystemMessage(Msgs);
  if not Result then
  begin
    InjectModeDirective(Msgs, Mode);
    Exit;
  end;
  Sections := BuildSystemPromptSections(Cfg, UserSys, ToolsEnabled, '', Mode);
  SystemPrompt := JoinPromptSections(Sections);
  { What a compaction took out of the transcript. Only session-context
    turns have one: everyone else still ships their own history, where
    this would be a second telling of what the messages already say. }
  if WorkState <> '' then
    SystemPrompt := TrimRight(SystemPrompt) + sLineBreak + sLineBreak + WorkState;
end;

(* What a server-held conversation carries into its next turn's prompt,
   after PasClaw's own sections: the working-state snapshot, then the
   summary block its last compaction left (the summary and the pointer to
   its record), LAST -- so the loop's next compaction finds it and rolls
   it up, and the loop sees the conversation was compacted. Before, only
   the snapshot came back: the summary was saved with the session and
   never read again, so a later turn lost what it said. *)
function SessionCarryBlock(const Meta: TSessionMeta): string;
var
  Summary: string;
begin
  Result := FormatWorkingStateBlock(Meta);
  Summary := CompactionSummaryBlock(Meta.SystemPromptOverride);
  if Summary = '' then Exit;
  if Result <> '' then Result := TrimRight(Result) + sLineBreak + sLineBreak;
  Result := Result + Summary;
end;

function CheckpointSessionId(const ReqSession: string): string;
{ Per-chat checkpoint timeline, ALWAYS namespaced by the workspace. Sessions are
  global under $PASCLAW_HOME/workspace/sessions, but checkpoint snapshots store
  absolute paths -- so the same chat id used from two different workspaces must
  NOT share an archive (else undo in workspace B could rewrite A's files). Key =
  FNV-1a of the canonical workspace path + the (sanitised) chat id; a brand-new
  unsaved chat with no id falls back to the per-workspace timeline alone. }
var
  Ws, Clean, WsHash, San: string;
  c: Char;
  H: LongWord;
  i: Integer;
begin
  Ws := CurrentWorkspace;
  if Ws = '' then Ws := GetHome;
  H := 2166136261;
  for i := 1 to Length(Ws) do
  begin
    H := H xor Ord(Ws[i]);
    H := H * 16777619;
  end;
  WsHash := LowerCase(IntToHex(H, 8));

  Clean := Trim(ReqSession);
  if Clean = '' then
    Exit('_gateway_' + WsHash);   { per-workspace fallback }

  { Sanitise the chat id to a filesystem-safe dir name (ids are tame, but never
    trust a header). }
  San := '';
  for i := 1 to Length(Clean) do
  begin
    c := Clean[i];
    if ((c >= 'A') and (c <= 'Z')) or ((c >= 'a') and (c <= 'z')) or
       ((c >= '0') and (c <= '9')) or (c = '-') or (c = '_') or (c = '.') then
      San := San + c
    else
      San := San + '_';
  end;
  Result := 'sess_' + WsHash + '_' + Copy(San, 1, 64);
end;

constructor TGatewayServer.Create(Cfg: TConfig; Provider: ILLMProvider; Registry: TToolRegistry);
var
  CC: TCheckpointConfig;
begin
  inherited Create;
  FCfg      := Cfg;
  { the keys reading aloud and dictation can borrow from the model providers }
  SetSpeechKeys(SpeechKeysFromConfig(Cfg));
  { and Replicate through its MCP server, where that is what is signed in }
  InstallReplicateMCPSpeech;
  FProvider := Provider;
  FRegistry := Registry;
  FMaxIter  := GatewayDefaultMaxIter;
  if Cfg <> nil then
    FMaxIter := ResolveMaxIterations(False, 0, Cfg.MaxIterations, GatewayDefaultMaxIter);
  { Give workflow `llm` nodes access to the configured providers (+ their API
    keys). The registry is wired separately via RegisterWorkflowTools. }
  SetWorkflowConfig(FCfg);
  { Wire the per-turn checkpoint system into the gateway (it was CLI/TUI-only).
    Init with the per-workspace fallback session; each request re-scopes to its
    chat's session id (X-PasClaw-Session) via ApplyCheckpointSession, then
    serializes its turn on that session's own turn lock. Different sessions run
    concurrently. No-op when disabled. }
  CC.Enabled   := FCfg.CheckpointsEnabled;
  CC.SessionId := CheckpointSessionId('');
  CC.Root      := JoinPath(JoinPath(GetHome, ActiveWorkspaceName), 'checkpoints');
  CC.KeepLast  := FCfg.CheckpointsKeepLast;
  InitCheckpoints(CC);
  { Phase 4c: best-effort load the local embedder so distilled-fact dedup
    and memory_search run semantically. No-op when distill is off or the
    ONNX artifacts aren't provisioned (keeps the keyword/exact tiers). }
  if FCfg.MemoryDistillEnabled then
    EnableBestFactEmbedder(GetHome);
  FStopFlag := TEvent.Create(nil, True, False, '');
  FWebhookPaths := TStringList.Create;
  FWebhookPaths.CaseSensitive := False;
  SetLength(FWebhookHandlers, 0);
  (* A browser that reloads or closes mid-response leaves us writing into a
     socket the peer has already reset -- routine for the desktop's SSE
     streams, where every tab holds one open and every reload tears it down.
     Indy's Linux send path does not pass MSG_NOSIGNAL, so that write raises
     SIGPIPE, whose default action kills the whole gateway: one tab reload
     took down every session, silently (nothing gets logged -- the process
     just stops). Ignoring it process-wide turns the signal back into an
     EPIPE write error, which Indy already treats as the disconnect it is. *)
  {$IFDEF FPC}{$IFDEF UNIX}
  FpSignal(SIGPIPE, TSignalHandler(SIG_IGN));
  {$ENDIF}{$ENDIF}
  FHTTP := TIdHTTPServer.Create(nil);
  FHTTP.OnCommandGet := OnCommandGet;
  FHTTP.OnCommandOther := OnCommandOther;
  FHTTP.OnParseAuthentication := OnParseAuth;
  FHTTP.OnConnect := OnClientConnect;
  FHTTP.KeepAlive    := True;
  FHTTP.ServerSoftware := 'PasClaw/' + FormatVersion;
  FMCPInbound       := nil;
  FMCPInboundLock   := TCriticalSection.Create;
  FMCPAllowMutating := False;
  FMCPAskAgent      := False;
  FMCPAskHost       := nil;
  FStopping         := False;
  FMCPAskDrained    := False;
  SetLength(FMCPAllowList, 0);

  { Relay queue. Always created -- the catalog `relay` provider gets
    a working queue whether or not the operator wired any relay
    workers. When no workers ever connect, TRelayProvider.Chat()
    times out cleanly (5 min default) and the fallback walker kicks
    in. The global-accessor pattern is what connects this queue to
    TRelayProvider instances built by PasClaw.Providers.Factory --
    the factory can't take the queue through NewProviderFromConfig's
    signature because it doesn't know about the gateway. }
  FRelayQueue := TRelayQueue.Create;
  SetGlobalRelayQueue(FRelayQueue);

  { Live provider hot-swap state. Cache the fallback chain now (relay queue is
    registered above, so a relay fallback resolves) -- rebuilt on config write. }
  FApplyLock := TCriticalSection.Create;
  FBackupLock := TCriticalSection.Create;
  FMCPApplyLock := TCriticalSection.Create;
  FMCPPending := False;
  FAskLock := TCriticalSection.Create;
  GBackgroundAsk := AskForBackgroundJob;
  FRefusalLogLock := TCriticalSection.Create;
  SetLength(FAsks, 0);
  FAskSeq := 0;
  FFallbacks := ResolveFallbacks(FCfg, FFallbackModels);

  { Generate a fresh per-process relay-scoped token. Format is
    phone-typable: two 4-char groups separated by a hyphen
    (e.g. A8M9-PXRT) drawn from Crockford base32
    -- 0123456789ABCDEFGHJKMNPQRSTVWXYZ, 32 chars omitting the
    confusable I/L/O/U. 8 chars * 5 bits/char = 40 bits of entropy
    (~1 trillion combos). At a sustained 10k req/s brute-force --
    well above what any HTTP gateway will tolerate without rate
    limiting or operator notice -- exhausting the space takes 3.5
    years. Combined with the relay-only scope of the token (a
    compromised one can only pull jobs and POST responses, not
    impersonate against /v1/chat or /v1/config or /v1/skills), 40
    bits is the right trade for phone-typability.

    EOSRandomFailure from /dev/urandom / CryptGenRandom is fatal --
    without an unguessable token the scoping is pointless. Let it
    bubble up to the caller; serve/gateway both abort cleanly on
    Create exceptions. }
  FRelayToken := GenerateRelayWorkerToken;
end;

destructor TGatewayServer.Destroy;
begin
  Stop;
  FHTTP.Free;
  FStopFlag.Free;
  FWebhookPaths.Free;
  if FMCPInbound <> nil then FMCPInbound.Free;
  FMCPInboundLock.Free;
  { Clear the global before freeing the queue so a TRelayProvider
    that's racing Destroy can't dereference a freed pointer. }
  SetGlobalRelayQueue(nil);
  FRelayQueue.Free;
  FApplyLock.Free;
  FBackupLock.Free;
  FMCPApplyLock.Free;
  GBackgroundAsk := nil;
  FAskLock.Free;   { any pending ask has a loop thread that already stopped with the server }
  FRefusalLogLock.Free;
  inherited Destroy;
end;

(* The same snapshot, plus the fast tier resolved inside the SAME lock.

   Separate calls would not do. ApplyProviderConfig rewrites
   DefaultProvider, Providers and AutoRouter in place while holding this
   lock, so a page request that resolved its fast model in one acquisition
   and its provider in another could pair the old tier's model with the new
   primary -- the exact mismatch the pairing exists to prevent, arrived at
   from the other direction.

   FastProv comes back nil when the fast model belongs to the primary,
   which is the common case; it is built here, under the lock, because
   construction reads the same config fields. That is allocation and
   parsing, no network. *)
procedure TGatewayServer.SnapshotRuntimeFast(out Prim: ILLMProvider;
  out FB: TLLMProviderArray; out FBModels: TStringArray;
  out DefModel: string; out FastProv: ILLMProvider; out FastModel: string);
var
  FastName, Err: string;
begin
  FastProv := nil;
  FastModel := '';
  FApplyLock.Acquire;
  try
    Prim     := FProvider;
    FB       := Copy(FFallbacks);
    FBModels := Copy(FFallbackModels);
    DefModel := FCfg.DefaultModel;

    ResolveFastModelLocked(FastName, FastModel);
    if FastName <> '' then
    begin
      { A named provider that cannot be built is a misconfiguration, not a
        reason to fail the page: fall back to the primary with no override,
        which is what happened before any of this existed. }
      if not NewProviderFromConfig(FCfg, FastName, FastProv, Err) then
      begin
        LogWarn('page: fast provider "%s" could not be built (%s) -- ' +
                'using the primary', [FastName, Err]);
        FastProv := nil;
        FastModel := '';
      end;
    end;
  finally
    FApplyLock.Release;
  end;
end;

procedure TGatewayServer.SnapshotRuntime(out Prim: ILLMProvider;
  out FB: TLLMProviderArray; out FBModels: TStringArray; out DefModel: string);
{ Copy the primary provider, fallback chain, AND default model together under
  the lock so a concurrent ApplyProviderConfig swap can't tear them apart -- a
  request must not end up sending the new model to the old provider (or vice
  versa) if a live /v1/config save lands mid-setup. The returned interfaces are
  refcounted, so an in-flight request that grabbed them keeps running on that
  provider even after a swap; the switch only affects requests that start
  afterwards. Nothing in flight is interrupted. }
begin
  FApplyLock.Acquire;
  try
    Prim     := FProvider;
    FB       := Copy(FFallbacks);
    FBModels := Copy(FFallbackModels);
    DefModel := FCfg.DefaultModel;
  finally
    FApplyLock.Release;
  end;
end;

function TGatewayServer.ApplyProviderConfig(NewCfg: TConfig): Boolean;
{ Rebuild the primary + fallback chain from a freshly-saved config and swap them
  in, so a provider/model change over /v1/config takes effect without a restart.
  The relay queue global is registered in Create, so a relay primary rebuilds
  fine. Everything is built OUTSIDE the lock; only the pointer swap is guarded. }
var
  NewProv: ILLMProvider;
  NewFB: TLLMProviderArray;
  NewFBModels: TStringArray;
  Err: string;
begin
  Result := False;
  if not NewDefaultProvider(NewCfg, NewProv, Err) then
  begin
    LogWarn('gateway: live provider rebuild failed (%s) -- keeping current; restart to apply',
            [Err]);
    Exit;
  end;
  NewFB := ResolveFallbacks(NewCfg, NewFBModels);
  FApplyLock.Acquire;
  try
    FProvider  := NewProv;
    FFallbacks := NewFB;
    FFallbackModels := NewFBModels;
    { Mirror the LIVE-swapped surface into FCfg so GET /v1/config (which
      serializes FCfg) reflects what is actually running now, and so the
      per-turn router -- which reads FCfg.AutoRouter / the fallback config --
      picks up the change without a restart. Only the fields this swap truly
      applies live are copied: provider/model, the provider catalog the live
      objects were built from, the fallback chain + per-fallback models, and
      the auto-router. Everything else (sandbox, mcp, crons, gateway, ...) is
      established at boot and still needs a restart, so we deliberately leave
      FCfg's copies of those untouched -- GET then stays honest about what is
      actually active vs merely saved to disk. Copy() the dynamic arrays so we
      don't alias NewCfg (the caller frees it on return). }
    FCfg.DefaultProvider := NewCfg.DefaultProvider;
    FCfg.DefaultModel    := NewCfg.DefaultModel;
    FCfg.Providers       := Copy(NewCfg.Providers);
    SetSpeechKeys(SpeechKeysFromConfig(FCfg));
    FCfg.Fallbacks       := Copy(NewCfg.Fallbacks);
    FCfg.FallbackModels  := Copy(NewCfg.FallbackModels);
    FCfg.AutoRouter      := NewCfg.AutoRouter;
    { Provider-WIDE construction knobs that NewProviderFromConfig bakes into
      the live provider objects (and into auto-routed easy providers built from
      FCfg) -- mirror them too, or GET would report stale values for settings
      that are already active and the router's easy provider would keep the old
      server-tool/relay options until restart. }
    FCfg.AnthropicServerTools := NewCfg.AnthropicServerTools;
    FCfg.OpenAIServerTools    := NewCfg.OpenAIServerTools;
    FCfg.GeminiServerTools    := NewCfg.GeminiServerTools;
    FCfg.RelayWaitTimeoutMs   := NewCfg.RelayWaitTimeoutMs;
  finally
    FApplyLock.Release;
  end;
  LogInfo('gateway: provider switched live to %s / %s',
          [NewCfg.DefaultProvider, NewCfg.DefaultModel]);
  Result := True;
end;

procedure TGatewayServer.SetMCPAllowMutating(V: Boolean);
{ Opt-in: when True, the inbound MCP server exposes mutating tools
  (fs_write / shell / fs_edit_hashline) too. Off by default because
  letting a foreign MCP host call fs_write on the operator's box is
  exactly the bad outcome the sandbox layer exists to prevent.

  Call BEFORE Start: the operator-facing wiring in Cmd.Serve /
  Cmd.Gateway does exactly this, so the policy is locked in before
  any /mcp request can race the setter. We invalidate any
  pre-built core for completeness, but freeing it while a request
  thread holds a pointer to it would be a use-after-free -- callers
  that change the policy at runtime must serialise externally. }
begin
  FMCPInboundLock.Acquire;
  try
    FMCPAllowMutating := V;
    if FMCPInbound <> nil then
    begin
      FMCPInbound.Free;
      FMCPInbound := nil;
    end;
  finally
    FMCPInboundLock.Release;
  end;
end;

procedure TGatewayServer.SetMCPAllowList(const Names: array of string);
var
  i: Integer;
begin
  FMCPInboundLock.Acquire;
  try
    SetLength(FMCPAllowList, Length(Names));
    for i := 0 to High(Names) do FMCPAllowList[i] := Names[i];
    if FMCPInbound <> nil then
    begin
      FMCPInbound.Free;
      FMCPInbound := nil;
    end;
  finally
    FMCPInboundLock.Release;
  end;
end;

procedure TGatewayServer.SetMCPAskAgent(V: Boolean);
begin
  FMCPInboundLock.Acquire;
  try
    FMCPAskAgent := V;
    if FMCPInbound <> nil then
    begin
      FMCPInbound.Free;
      FMCPInbound := nil;
    end;
  finally
    FMCPInboundLock.Release;
  end;
end;

procedure TGatewayServer.SetMCPAskAgentHost(Host: TGatewayServer);
begin
  FMCPInboundLock.Acquire;
  try
    if Host = Self then Host := nil;
    FMCPAskHost := Host;
    if FMCPInbound <> nil then
    begin
      FMCPInbound.Free;
      FMCPInbound := nil;
    end;
  finally
    FMCPInboundLock.Release;
  end;
end;

procedure TGatewayServer.SetMCPOnly(V: Boolean);
begin
  FMCPOnly := V;
end;

procedure TGatewayServer.SetAppsOnly(V: Boolean);
begin
  FAppsOnly := V;
end;

function TGatewayServer.GetOrCreateMCPInbound: TMCPServerCore;
begin
  FMCPInboundLock.Acquire;
  try
    if (FMCPInbound = nil) and (FRegistry <> nil) then
    begin
      FMCPInbound := TMCPServerCore.Create(FRegistry, FMCPAllowMutating,
                                            FormatVersion);
      if Length(FMCPAllowList) > 0 then
        FMCPInbound.SetAllowList(FMCPAllowList);
      if FMCPAskAgent then
        if FMCPAskHost <> nil then
          FMCPInbound.SetAskAgent(FMCPAskHost.MCPAskAgent)
        else
          FMCPInbound.SetAskAgent(MCPAskAgent);
    end;
    Result := FMCPInbound;
  finally
    FMCPInboundLock.Release;
  end;
end;

procedure TGatewayServer.MountWebhook(const Path: string; Handler: TWebhookHandler);
var
  Idx: Integer;
begin
  Idx := FWebhookPaths.IndexOf(Path);
  if Idx >= 0 then
  begin
    FWebhookHandlers[Idx] := Handler;
    Exit;
  end;
  FWebhookPaths.Add(Path);
  SetLength(FWebhookHandlers, FWebhookPaths.Count);
  FWebhookHandlers[FWebhookPaths.Count - 1] := Handler;
  LogInfo('gateway: mounted webhook %s', [Path]);
end;

function TGatewayServer.DispatchWebhook(AContext: TIdContext;
                                         ARequest: TIdHTTPRequestInfo;
                                         AResponse: TIdHTTPResponseInfo): Boolean;
var
  Idx: Integer;
  Handler: TWebhookHandler;
begin
  { Dispatch on path only. Handlers self-check the verb because some
    channels (WhatsApp Cloud) bind both GET -- subscription
    verification with hub.challenge echo -- and POST -- event delivery
    -- to the same URL. Handlers MUST emit 405 for verbs they don't
    accept so the dispatcher doesn't silently 404 a legitimate
    request. LINE's HandleWebhook does that; so does WhatsApp's. }
  Result := False;
  Idx := FWebhookPaths.IndexOf(ARequest.Document);
  if Idx < 0 then Exit;
  Handler := FWebhookHandlers[Idx];
  if not Assigned(Handler) then Exit;
  Handler(AContext, ARequest, AResponse);
  Result := True;
end;

{ The running gateway, reached by the desktop's agent callbacks. Those are
  plain function pointers, not methods, so they need a way back to the
  server; one gateway per process is already this program's shape. Set in
  Start, cleared in Stop. }
var
  GDesktopGateway: TGatewayServer = nil;

type
  (* The team wake loop's clock; body sits with the other desktop
     callbacks further down. TeamTickPass decides which teams are due
     (per-team wake_minutes); this thread only supplies a coarse
     heartbeat, and Stop terminates it with the server. *)
  TTeamTickThread = class(TThread)
  protected
    procedure Execute; override;
  end;

var
  GTeamTick: TTeamTickThread = nil;

{ Registered from Start. Forward-declared because the implementation lives
  further down, next to the agent machinery it drives. }
procedure InstallDesktopCallbacks(AGateway: TGatewayServer); forward;

procedure TGatewayServer.Start(const BindAddr: string; Port: Integer);
var
  Binding: TIdSocketHandle;
  i: Integer;
begin
  if FStarted then Exit;
  FHTTP.Bindings.Clear;
  Binding := FHTTP.Bindings.Add;
  Binding.IP   := BindAddr;
  Binding.Port := Port;
  FHTTP.Active := True;
  (* The listening socket stays ours. A program a turn started (a php -S,
     a dev server) inherited it and held the port after the gateway
     exited, so the next gateway could not listen there. Accepted
     connections get the same in OnClientConnect. *)
  for i := 0 to FHTTP.Bindings.Count - 1 do
    SetHandleNoInherit(NativeUInt(FHTTP.Bindings[i].Handle));
  FStarted := True;
  { Give the desktop surface an agent: without this, /v1/pages and
    .../tasks/<t>/run answer 503 by design. }
  InstallDesktopCallbacks(Self);
  LogInfo('gateway: listening on http://%s:%d', [BindAddr, Port]);
  (* Auth-state summary at startup. Only the primary listener prints
     it; the optional MCP companion listener shares the same FCfg, so
     a second copy would be noise. The MISCONFIGURED branch in
     particular is the typo trap that motivates the line -- operators
     misspelling PASCLAW_GATEWAY_TOKEN as PASCAL_GATEWAY_TOKEN end up
     with the literal "${PASCLAW_GATEWAY_TOKEN}" template stuck in
     Cfg.Gateway.Token, and the gateway will reject every client
     bearer until the env var is renamed. *)
  if not FMCPOnly then
  begin
    { Level follows the state. An open or misconfigured gateway is the
      most consequential line of the whole startup, and at [info] it sat
      between two subsystem notices where it read as routine. }
    if GatewayAuthState(FCfg) <> gasRequired then
      LogWarn('%s', [DescribeGatewayAuthState(FCfg, BindAddr)])
    else
      LogInfo('%s', [DescribeGatewayAuthState(FCfg, BindAddr)]);
  end;
end;

procedure TGatewayServer.LogRefusal(const Method, Doc, Why: string);
const
  RefusalLogEveryMs = 10000;
var
  Quiet: Integer;
  Loud: Boolean;
begin
  FRefusalLogLock.Enter;
  try
    Loud := (FLastRefusalLog = 0) or
            (MilliSecondsBetween(Now, FLastRefusalLog) >= RefusalLogEveryMs);
    Quiet := FRefusalsQuiet;
    if Loud then
    begin
      FLastRefusalLog := Now;
      FRefusalsQuiet := 0;
    end
    else
      Inc(FRefusalsQuiet);
  finally
    FRefusalLogLock.Leave;
  end;
  if not Loud then
    LogDebug('gateway: refused %s %s -- %s', [Method, Doc, Why])
  else if Quiet > 0 then
    LogWarn('gateway: refused %s %s -- %s (and %d more since the last warning)',
            [Method, Doc, Why, Quiet])
  else
    LogWarn('gateway: refused %s %s -- %s', [Method, Doc, Why]);
end;

procedure TGatewayServer.Stop;
begin
  { Drop the desktop's handle first: a callback firing against a
    stopping server would run a turn nobody can read. }
  if GDesktopGateway = Self then GDesktopGateway := nil;
  if GTeamTick <> nil then GTeamTick.Terminate;
  StopAllApps;
  { ask_agent: closed, its turns told to stop and their /mcp requests let
    go BEFORE the listener comes down -- Indy waits for every request
    thread, and one waiting on a turn would hold it for its timeout. }
  CloseMCPAskTurns;
  { Sign-ins waiting on a browser: stopped and waited for, so none
    reconnects a server into the registry the command is about to free. }
  OnMCPSignedIn := nil;
  MCPSignInShutdown;
  { no pending MCP change applied into a registry the command is about to
    free }
  if Assigned(OnToolLoopsIdle) and (TMethod(OnToolLoopsIdle).Data = Pointer(Self)) then
    OnToolLoopsIdle := nil;
  if FStarted then
  try
    FHTTP.Active := False;
  except
    on E: Exception do LogWarn('gateway: stop error: %s', [E.Message]);
  end;
  { Then the workers themselves, including those nobody is waiting on any
    more: after Stop the command frees this server, the registry and the
    config, all of which a running turn uses. }
  if not FMCPAskDrained then
  begin
    DrainMCPAskTurns;
    FMCPAskDrained := True;
  end;
  if not FStarted then Exit;
  FStarted := False;
  FStopFlag.SetEvent;
  LogInfo('gateway: stopped');
end;

procedure TGatewayServer.WaitForStop;
begin
  { Half-second slices so a SIGINT / SIGTERM / Ctrl-C caught by
    PasClaw.Gateway.RunFile.InstallStopSignalHandler returns here and the
    caller's finally (run file, channels, registry) actually runs. }
  repeat
    if FStopFlag.WaitFor(500) = wrSignaled then Break;
  until StopRequested;
end;

procedure WriteBodyStream(AResp: TIdHTTPResponseInfo; const Body: string);
var
  Strm: TMemoryStream;
  Bytes: TBytes;
  Tagged: string;
begin
  { Indy's ContentText writer on FPC + UTF-8 doesn't always flush a body
    correctly. ContentStream is the reliable path: encode the string to bytes
    ourselves, hand Indy a TMemoryStream sized in bytes, and let it stream.

    The TagUTF8 call is defence-in-depth: PasClaw.Providers.HTTP already
    tags response bodies at the boundary, but anywhere a CP_0 string slips
    through (an unimported source literal, a third-party path we add later)
    TEncoding.UTF8.GetBytes would double-encode it via the system codepage.
    Tagging here keeps the wire bytes honest regardless of upstream tag. }
  Tagged := Body;
  TagUTF8(Tagged);
  Bytes := TEncoding.UTF8.GetBytes(Tagged);
  Strm := TMemoryStream.Create;
  if Length(Bytes) > 0 then
    Strm.WriteBuffer(Bytes[0], Length(Bytes));
  Strm.Position := 0;
  AResp.ContentStream     := Strm;
  AResp.FreeContentStream := True;
  AResp.ContentLength     := Strm.Size;
end;

procedure TGatewayServer.WriteJSON(AResp: TIdHTTPResponseInfo; Code: Integer; const Body: string);
begin
  AResp.ResponseNo  := Code;
  AResp.ContentType := 'application/json; charset=utf-8';
  AResp.CharSet     := 'utf-8';
  WriteBodyStream(AResp, Body);
end;

procedure TGatewayServer.HandleMCPRequest(ARequest: TIdHTTPRequestInfo;
                                           AResp: TIdHTTPResponseInfo);
{ Inbound MCP server entry. Reads one JSON-RPC request from the POST
  body, dispatches via TMCPServerCore, writes the response (or 204
  for notifications). One-shot per request; no SSE / streaming -- the
  MCP Streamable HTTP spec allows a plain JSON response, and that's
  enough for the read-corpus surface we expose. Server-pushed
  notifications (the optional GET /mcp side of the transport) is a
  follow-up. }
var
  Body: string;
  Bytes: TBytes;
  Core: TMCPServerCore;
  RespLine: string;
  McpHttpStatus: Integer;
begin
  Body := '';
  McpHttpStatus := 200;
  if ARequest.PostStream <> nil then
  begin
    ARequest.PostStream.Position := 0;
    SetLength(Bytes, ARequest.PostStream.Size);
    if ARequest.PostStream.Size > 0 then
    begin
      ARequest.PostStream.ReadBuffer(Bytes[0], ARequest.PostStream.Size);
      Body := TEncoding.UTF8.GetString(Bytes);
    end;
  end;
  if Trim(Body) = '' then
  begin
    WriteJSON(AResp, 400,
      '{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"empty body"}}');
    Exit;
  end;
  if FDebugIO then
    LogDebug('mcp <- %s', [Copy(Body, 1, 200)]);

  Core := GetOrCreateMCPInbound;
  if Core = nil then
  begin
    WriteJSON(AResp, 503,
      '{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"no tool registry"}}');
    Exit;
  end;

  { The MCP core dispatches tools/call straight through FRegistry.RunTool --
    it does NOT go through the agent loop's DispatchOneToolCall, so publish
    the active config on this request thread here too, otherwise an external
    /mcp caller's config-driven tools (memory_search/kb_search/web_search)
    would LoadConfig from disk even for a no-disk embed. Thread-scoped +
    cleared in finally, same contract as DispatchOneToolCall. }
  if FToolsHonorInMemoryConfig then SetActiveConfig(FCfg);
  try
    { Transport-aware overload: McpHttpStatus is 400 for the 2026-07-28
      UnsupportedProtocolVersionError (Streamable HTTP requires the JSON-RPC
      error to ride a 400, not a 200), 200 otherwise. }
    RespLine := Core.HandleRequest(Body, McpHttpStatus);
  finally
    if FToolsHonorInMemoryConfig then SetActiveConfig(nil);
  end;
  if RespLine = '' then
  begin
    { Notification path -- spec says no body. 204 No Content. }
    AResp.ResponseNo  := 204;
    AResp.ContentText := '';
    Exit;
  end;
  if FDebugIO then
    LogDebug('mcp -> %s', [Copy(RespLine, 1, 200)]);
  WriteJSON(AResp, McpHttpStatus, RespLine);
end;

{ TGatewayServer.WriteSSE removed -- dead method, see class
  declaration. dcc64 H2219 cleanup. }

procedure TGatewayServer.OnClientConnect(AContext: TIdContext);
begin
  if (AContext <> nil) and (AContext.Binding <> nil) then
    SetHandleNoInherit(NativeUInt(AContext.Binding.Handle));
end;

procedure TGatewayServer.OnParseAuth(AContext: TIdContext;
                                     const AAuthType, AAuthData: string;
                                     var VUsername, VPassword: string;
                                     var VHandled: Boolean);
begin
  (* Accept ALL schemes -- Bearer, plus anything an operator's
     middleware might prepend later. Indy's default DoParseAuthentication
     handles Basic itself before this fires; everything else falls
     through to us. Setting VHandled := True keeps Indy from raising
     EIdHTTPUnsupportedAuthorisationScheme (which it would auto-convert
     to a 401 in the request-loop exception handler at
     IdCustomHTTPServer.pas:1476, before OnCommandGet runs). PasClaw's
     real bearer check lives in OnCommandGet via CheckGatewayAuth, so
     leaving VUsername / VPassword empty is fine -- the AuthHeader is
     still on ARequest.RawHeaders and CheckGatewayAuth pulls it from
     there directly. PR #255 follow-up to fix PR #246's silent break.

     AContext is not used here, but the parameter is part of Indy's
     TIdHTTPParseAuthenticationEvent signature; we keep it named for
     readability and reference it once to silence the "unused" hint. *)
  if AContext = nil then ;       { silence unused-param hint }
  if AAuthType = '' then ;       { likewise }
  if AAuthData = '' then ;
  VUsername := '';
  VPassword := '';
  VHandled  := True;
end;

{ ?computer= on the event feed: 1 look, 2 look and act, 0 anything else. }
function ComputerLevelOf(const S: string): Integer;
var
  L: string;
begin
  L := LowerCase(Trim(S));
  if L = 'act' then Result := 2
  else if L = 'look' then Result := 1
  else Result := 0;
end;

procedure TGatewayServer.OnCommandGet(AContext: TIdContext;
                                     ARequest: TIdHTTPRequestInfo;
                                     AResponse: TIdHTTPResponseInfo);
var
  Doc: string;
  IsChatCompletionsStream: Boolean;
  ResponseStarted: Boolean;
  HttpSpan: TOtelSpan;
  ParentTP, LocalRefusal, FetchSite, RefusalOrigin: string;
  AppFrame, KeyedNoBearer: Boolean;
begin
  Doc := ARequest.Document;
  IsChatCompletionsStream := False;
  ResponseStarted := False;
  LogDebug('gateway: %s %s', [ARequest.Command, Doc]);

  { Tier-4 instrumentation: wrap the whole inbound request in an
    http.server span. ParentTP is the incoming W3C Trace Context
    header (typically set by an OTel-instrumented client upstream);
    when absent we start a new trace right here. Each Indy worker
    thread runs OnCommandGet on its own thread, and Otel's
    threadvar current-span stack scopes child agent.turn /
    chat / execute_tool spans to this request without cross-thread
    bleed. }
  ParentTP := ARequest.RawHeaders.Values['traceparent'];
  HttpSpan := StartSpan('HTTP ' + ARequest.Command + ' ' + Doc,
                        oskServer, ParentTP);
  try
    SetAttrStr(HttpSpan, 'http.request.method', ARequest.Command);
    SetAttrStr(HttpSpan, 'url.path',            Doc);
    SetAttrStr(HttpSpan, 'http.route',          Doc);

  { Bearer-token gate. No-op when Cfg.Gateway.Token is empty
    (the default -- preserves the unauthenticated shape every
    pre-token deployment relied on). When the token IS set,
    every non-exempt route requires `Authorization: Bearer
    <token>` OR `?token=<token>` and gets a 401 otherwise.
    Exempt routes: /, /v1/health, /v1/version, /webhooks/* --
    rationale in PasClaw.Gateway.Auth's unit comment. The check
    fires BEFORE the FMCPOnly early-exit below so the --mcp-port
    isolation listener honours the same token.

    Dual-token rule for /v1/relay/*: in addition to the main token,
    the per-process FRelayToken also unlocks the relay surface.
    That lets the trusted webui hand a SCOPED credential to the
    sandboxed in-tab WebLLM worker (and to external `pasclaw
    relay` CLIs that prefer least-privilege) without unlocking
    /v1/chat / /v1/config / /v1/skills. If the relay token leaks
    to a compromised worker, the worst they can do is pull jobs
    and POST responses -- they can't impersonate the operator
    against the rest of the API. }
  (* No token: a web page the operator visits runs on the machine. Refuse
     the two things only such a page does -- send an Origin from another
     site, or address the gateway by a domain name it rebound to
     127.0.0.1 -- and nothing else (PasClaw.Gateway.Auth.
     LocalRequestRefusal). Plus one narrow rule for the relay surface:
     GET /v1/relay/poll hands out a job, so any other page -- another
     site, or app code on the --apps-port origin -- could drain the queue
     with an <img> or a no-cors fetch, which carry no Origin, only
     Sec-Fetch-Site. So without the relay token that surface answers only
     the gateway's own pages and non-browsers: real workers either present
     the relay token or are not browsers. Browsers send Sec-Fetch-Site
     only to trustworthy URLs -- localhost, 127.x, https -- so this covers
     the default loopback gateway; one reached as http://0.0.0.0 or a LAN
     address gets an <img> with neither header, and is open to its whole
     network anyway (the startup line says so). Exempt: the routes the bearer check exempts (static UI
     pages, health, version, webhooks, which carry their own signatures),
     and the relay surface when it presents the relay token -- a real
     credential, which the sandboxed in-tab worker sends from an opaque
     origin. (That surface's CORS preflights never get here:
     OnCommandOther answers them first.) PUT and DELETE do:
     OnCommandOther hands them to this method.

     And one for app frames (IsAppFrameRequest): a GET of an app's own file
     under its keyed URL, /apps/<p>/~<key>/..., with `Origin: null` -- an ES
     module, an import or a fetch() from the app's sandboxed frame, whose
     origin is opaque. The key, which only the operator's UI is handed, is
     what tells that frame from another site's; for it the Origin is not
     held against the request. The Host still is. *)
  AppFrame := IsAppFrameRequest(ARequest.Command, Doc,
                                ARequest.RawHeaders.Values['Origin']);
  if (GetEffectiveGatewayToken(FCfg) = '') and
     not IsExemptRoute(ARequest.Command, Doc) and
     not RelayTokenAuthorises(Doc,
                              ARequest.RawHeaders.Values['Authorization'],
                              ARequest.Params.Values['token']) then
  begin
    if AppFrame then
      RefusalOrigin := ''
    else
      RefusalOrigin := ARequest.RawHeaders.Values['Origin'];
    LocalRefusal := LocalRequestRefusal(ARequest.RawHeaders.Values['Host'],
                                        RefusalOrigin,
                                        FCfg.Gateway.AllowedHosts);
    FetchSite := LowerCase(Trim(ARequest.RawHeaders.Values['Sec-Fetch-Site']));
    if (LocalRefusal = '') and HasPrefix(Doc, '/v1/relay/') and
       (FetchSite <> '') and (FetchSite <> 'same-origin') and (FetchSite <> 'none') then
      LocalRefusal := 'this gateway has no token, so its relay surface ' +
                      'refuses other pages unless they present the relay token';
    if LocalRefusal <> '' then
    begin
      SetAttrInt(HttpSpan, 'http.response.status_code', 403);
      SetStatus(HttpSpan, oscError, 'forbidden');
      LogRefusal(ARequest.Command, Doc, LocalRefusal);
      WriteJSON(AResponse, 403, '{"error":"forbidden","message":"' +
                JsonEscape(LocalRefusal) + '"}');
      Exit;
    end;
  end;

  (* Apps-origin carve-out: on the --apps-port listener, the routes the
     listener exists to serve bypass the operator bearer. The second origin
     exists so model-authored app code can NEVER see the operator token --
     the desktop iframe deliberately embeds apps without it, and the
     standalone SDK's fetches carry none -- so gating these routes on that
     token is a contradiction: the only way to make them work would be to
     hand the untrusted origin the very credential the split protects.
     What this opens is exactly the apps surface and nothing else: app/page
     content plus the per-app state/read/action SDK (IsAppScopedPath). The
     main listener is untouched -- there these same paths still require the
     bearer. Operators who need the apps origin private keep it on
     localhost or in front of their own proxy auth. *)
  (* And on the main listener of a gateway WITH a token, the app frame's
     keyed URL. A frame cannot send the bearer, so without --apps-port the
     web UI's App pane and the desktop could show no app at all -- and a
     gateway behind one proxied port (a hosted one) has no second port to
     give. The key is the credential here: only the operator's UI is handed
     it (GET /v1/apps/<p>, behind the token), it opens that one project's
     app files and nothing else, GET and HEAD only, and a wrong key is a
     404. What the token also protected -- that app code opened as a page
     of this origin could read the stored token -- is what the sandbox
     below takes away: the answer carries CSP `sandbox`, so the document is
     an opaque origin even opened top-level, with no reach into this
     origin's storage or its API. Not when an apps listener runs
     (--apps-port): the clients frame apps from there, and the main port
     keeps wanting the token as it always has. *)
  KeyedNoBearer := (not FAppsOnly) and (AppsOrigin = '') and
                   (GetEffectiveGatewayToken(FCfg) <> '') and
                   ((ARequest.Command = 'GET') or (ARequest.Command = 'HEAD')) and
                   IsKeyedAppPath(Doc);
  if (not (FAppsOnly and
           (HasPrefix(Doc, '/apps/') or HasPrefix(Doc, '/pages/') or
            IsAppScopedPath(Doc))))
     and not KeyedNoBearer
     and (not CheckGatewayAuth(GetEffectiveGatewayToken(FCfg),
                            ARequest.Command, Doc,
                            ARequest.RawHeaders.Values['Authorization'],
                            ARequest.Params.Values['token']))
     and not RelayTokenAuthorises(Doc,
                                   ARequest.RawHeaders.Values['Authorization'],
                                   ARequest.Params.Values['token']) then
  begin
    SetAttrInt(HttpSpan, 'http.response.status_code', 401);
    SetStatus(HttpSpan, oscError, 'unauthorized');
    { WWW-Authenticate names the scheme + realm so a stock
      OpenAI client sees a recognisable challenge rather than a
      bare 401. realm is informational only -- no realm-specific
      auth scheme behind it. WriteJSON below sets ResponseNo. }
    AResponse.CustomHeaders.AddValue('WWW-Authenticate', 'Bearer realm="pasclaw"');
    WriteJSON(AResponse, 401,
              '{"error":"unauthorized","message":"missing or invalid bearer token"}');
    Exit;
  end;

  (* A subagent's saved conversation (the sessions/_subagent_<handle> files) is not
     a chat, and no HTTP route treats it as one. It belongs to the chat
     that started it and is reached through that chat's model tools
     (spawn_send, session_read, spawn_list); HTTP has no notion of which
     chat a caller is, so the id is refused outright rather than scoped:
       - as the caller's session (X-PasClaw-Session), on every route: a
         turn would append to the subagent's file, and compaction, steering
         and checkpoints would run against it;
       - in /v1/sessions/<id>...: read, export, replace, delete and pin.
     404 for the path, as for a session that does not exist; 400 for the
     header, as for any id that is not a session id. *)
  if IsSubagentSessionId(ReqSessionId(ARequest)) then
  begin
    WriteJSON(AResponse, 400,
      '{"error":"bad session id","message":"a subagent conversation is not a chat session"}');
    Exit;
  end;
  if (Copy(Doc, 1, 13) = '/v1/sessions/') and
     IsSubagentSessionId(Copy(Doc, 14, MaxInt)) then
  begin
    WriteJSON(AResponse, 404, '{"error":"no such session"}');
    Exit;
  end;

  { An app frame's own module, import or fetch (IsAppFrameRequest, above):
    a CORS request from an opaque origin, which the browser hands to the
    frame only when the answer names that origin. The route says the
    answer varies by Origin. }
  if AppFrame then
    AResponse.CustomHeaders.AddValue('Access-Control-Allow-Origin', 'null');
  { The keyed app file served without the bearer (above): sandboxed as the
    UIs frame it, whoever opens it -- a top-level tab included. }
  if KeyedNoBearer then
    AResponse.CustomHeaders.AddValue('Content-Security-Policy',
      'sandbox allow-scripts allow-forms allow-pointer-lock');

  { MCP-only listener: when this gateway was spun up as the
    --mcp-port companion, the only routes it honours are the
    inbound MCP endpoints plus a minimal health probe. Everything
    else 404s -- the operator wired the second listener for
    isolation, and silently fanning out /v1/chat traffic to it
    would defeat the purpose. }
  (* Apps-only listener: generated-app content and nothing else. The list
     is deliberately short and checked by prefix -- adding a route here
     widens what model-authored code can reach from its own origin, so it
     should be a deliberate edit. Note what is NOT here: /v1/chat, /v1/config,
     /v1/fs, the project board, and the desktop page itself. *)
  if FAppsOnly then
  begin
    if HasPrefix(Doc, '/apps/') or HasPrefix(Doc, '/pages/') or
       IsAppScopedPath(Doc) then
    begin
      if not HandleDesktop(ARequest, AResponse, Doc) then
        WriteJSON(AResponse, 404, '{"error":"not found"}');
    end
    else if (ARequest.Command = 'GET') and (Doc = '/v1/health') then
      HandleHealth(AResponse)
    else if Doc = '/favicon.ico' then
    begin
      AResponse.ResponseNo  := 200;
      AResponse.ContentType := 'image/svg+xml';
      WriteBodyStream(AResponse,
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16">' +
        '<rect width="16" height="16" fill="#c0c0c0" stroke="#000"/></svg>');
    end
    else
      WriteJSON(AResponse, 404,
        '{"error":"apps-only listener; app content is served here, the API is not"}');
    Exit;
  end;

  if FMCPOnly then
  begin
    if (ARequest.Command = 'POST') and
       ((Doc = '/mcp') or (Doc = '/v1/mcp/rpc')) then
      HandleMCPRequest(ARequest, AResponse)
    else if (ARequest.Command = 'GET') and (Doc = '/v1/health') then
      HandleHealth(AResponse)
    else
      WriteJSON(AResponse, 404, '{"error":"mcp-only listener; route not found"}');
    Exit;
  end;

  try
    { Desktop surface (workspaces / projects / tasks / jobs / apps / pages).
      Consulted first and self-contained: PasClaw.Gateway.Desktop returns
      False for anything it doesn't own, so the chain below is unchanged.
      It runs INSIDE the auth gate above, so every desktop route is
      bearer-protected exactly like the rest of /v1/*. }
    if (ARequest.Command = 'GET') and (Doc = '/v1/desktop/events') then
      HandleDesktopEvents(AContext, AResponse,
        Trim(ARequest.Params.Values['passive']) = '1',
        { ?ui=1: this desktop answers the screen tools (PasClaw.Desktop.Screen) }
        Trim(ARequest.Params.Values['ui']) = '1',
        Trim(ARequest.Params.Values['uicaps']),
        { ?computer=look|act: this reader offers its own computer to the
          screen_* tools (PasClaw.Desktop.Computer) }
        ComputerLevelOf(ARequest.Params.Values['computer']),
        Trim(ARequest.Params.Values['computer_name']))
    else if HandleDesktop(ARequest, AResponse, Doc) then
      { handled }
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/health')  then HandleHealth(AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/version') then HandleVersion(AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/update')  then HandleUpdateCheck(AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/update')  then HandleUpdateApply(AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/update/restart') then HandleUpdateRestart(AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/status')  then HandleStatus(AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/tools')   then HandleTools(AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/context') then HandleContext(ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/suggest') then HandleSuggest(ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/suggest/feedback') then HandleSuggestFeedback(ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/chat')    then HandleChat(ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/steer')   then HandleSteer(ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/permissions') then HandlePermissionsList(AResponse)
    else if (ARequest.Command = 'POST') and (Copy(Doc, 1, 16) = '/v1/permissions/') then
      HandlePermissionAnswer(Doc, ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/chat/completions') then
      HandleChatCompletions(AContext, ARequest, AResponse, IsChatCompletionsStream, ResponseStarted)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/responses') then
      HandleResponses(AContext, ARequest, AResponse, IsChatCompletionsStream, ResponseStarted)
    else if (ARequest.Command = 'POST') and ((Doc = '/mcp') or (Doc = '/v1/mcp/rpc')) then
      HandleMCPRequest(ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/models')  then HandleModels(AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/embeddings') then HandleEmbeddings(ARequest, AResponse)
    else if (ARequest.Command = 'POST') and ((Doc = '/v1/rerank') or (Doc = '/rerank') or (Doc = '/v2/rerank')) then HandleRerank(ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/providers/catalog') then HandleProvidersCatalog(AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/profiles') then HandleProfiles(AResponse)
    else if ((ARequest.Command = 'GET') or (ARequest.Command = 'POST')) and (Doc = '/v1/onboarding') then
      HandleOnboarding(ARequest, AResponse)
    else if ((ARequest.Command = 'GET') or (ARequest.Command = 'POST')) and (Doc = '/v1/tts') then
      HandleTTS(ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/tts/config') then
      HandleTTSConfig(ARequest, AResponse)
    else if ((ARequest.Command = 'GET') and ((Doc = '/v1/sounds') or (Copy(Doc, 1, 11) = '/v1/sounds/'))) or
            ((ARequest.Command = 'POST') and (Doc = '/v1/sounds/classify')) then
      HandleSounds(ARequest, AResponse, Doc)
    else if ((ARequest.Command = 'GET') or (ARequest.Command = 'POST')) and (Doc = '/v1/stt') then
      HandleSTT(ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/stt/config') then
      HandleSTTConfig(ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/stt/model') then
      HandleSTTModel(ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/tts/model') then
      HandleTTSModel(ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/voice/live') then
      HandleVoiceLive(AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/voice/wyoming') then
      HandleVoiceWyoming(ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/mcp')     then HandleMCPList(AResponse)
    else if (((ARequest.Command = 'GET') or (ARequest.Command = 'POST')) and (Doc = '/v1/mcp/auth')) or
            ((ARequest.Command = 'POST') and (Doc = '/v1/mcp/auth/redirect')) then
      HandleMCPAuth(ARequest, AResponse, Doc)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/mcp/reconnect') then
      HandleMCPReconnect(ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/mcp/apply') then
      HandleMCPApply(AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/cron')    then HandleCronList(AResponse)
    else if (Doc = '/v1/background') or (Copy(Doc, 1, 15) = '/v1/background/') then
      HandleBackground(Doc, ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/skills/search') then HandleSkillSearch(ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/skills/pending') then HandleSkillsPending(AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/skills/pending/approve') then HandleSkillPendingAction(True, ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/skills/pending/reject')  then HandleSkillPendingAction(False, ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/skills')  then HandleSkillsList(AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/skills')  then HandleSkillInstall(ARequest, AResponse)
    else if (ARequest.Command = 'DELETE') and (Copy(Doc, 1, 11) = '/v1/skills/') then HandleSkillRemove(Doc, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/kb/search') then HandleKBSearch(ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/kb/upload') then HandleKBUpload(ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/uploads') then HandleChatUpload(ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/doctor') then HandleDoctor(AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/execute-code/langs') then HandleCodeLangs(AResponse)
    else if (Doc = '/v1/backups') or (Copy(Doc, 1, 12) = '/v1/backups/') then
      HandleBackups(Doc, ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/workspace/export') then HandleWorkspaceExport(AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/workspace/import') then HandleWorkspaceImport(ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/kb')       then HandleKBList(AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/memory/search') then HandleMemorySearch(ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/memory/provision') then HandleMemoryProvisionStatus(AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/memory/provision') then HandleMemoryProvision(ARequest, AResponse)
    { Distilled-fact routes -- BEFORE the generic /v1/memory/ GET prefix so
      "facts" isn't mistaken for a markdown filename. }
    else if (ARequest.Command = 'GET')    and (Doc = '/v1/memory/facts/export') then HandleMemoryFactsExport(AResponse)
    else if (ARequest.Command = 'GET')    and (Doc = '/v1/memory/facts') then HandleMemoryFactsList(ARequest, AResponse)
    else if (ARequest.Command = 'POST')   and (Doc = '/v1/memory/facts') then HandleMemoryFactAdd(ARequest, AResponse)
    else if (ARequest.Command = 'DELETE') and (Copy(Doc, 1, 17) = '/v1/memory/facts/') then
      HandleMemoryFactDelete(Copy(Doc, 18, MaxInt), AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/memory')  then HandleMemoryList(AResponse)
    else if (ARequest.Command = 'GET')  and (Copy(Doc, 1, 11) = '/v1/memory/') then
      HandleMemoryRead(Doc, ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/config')  then HandleConfig(ARequest, AResponse)
    else if (ARequest.Command = 'PUT')  and (Doc = '/v1/config')  then HandleConfigWrite(ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/stats')   then HandleStats(AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/stats/reset') then HandleStatsReset(AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/sessions') then HandleSessionsList(AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/sessions') then HandleSessionCreate(ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/sessions/import') then HandleSessionsImport(ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/sessions/import-dir') then HandleSessionsImportDir(ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/sessions/search') then HandleSessionsSearch(ARequest, AResponse)
    else if (Copy(Doc, 1, 13) = '/v1/sessions/') then HandleSessionItem(Doc, ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/workflows') then HandleWorkflowsList(AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/workflows/pending') then HandleWorkflowsPending(AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/workflows/pending/approve') then HandleWorkflowPendingAction(True, ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/workflows/pending/reject')  then HandleWorkflowPendingAction(False, ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/workflows') then HandleWorkflowCreate(ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/workflows/import') then HandleWorkflowImport(ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/mcp/tools') then HandleMCPTools(AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/mcp/catalog') then HandleMCPCatalog(AResponse)
    else if (ARequest.Command = 'GET')  and ((Doc = '/v1/mcp/directory') or
            (Copy(Doc, 1, 18) = '/v1/mcp/directory/')) then
      HandleMCPDirectory(ARequest, AResponse, Doc)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/mcp/refresh') then
      HandleMCPRefreshTools(ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/providers') then HandleProvidersList(AResponse)
    else if (ARequest.Command = 'GET') and (Copy(Doc, 1, 14) = '/v1/providers/') and
            (Length(Doc) > 21) and (Copy(Doc, Length(Doc) - 6, 7) = '/models') then
      HandleProviderModels(Copy(Doc, 15, Length(Doc) - 21), ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/replicate/search') then HandleReplicateSearch(ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/replicate/model') then HandleReplicateModel(ARequest, AResponse)
    else if (Copy(Doc, 1, 14) = '/v1/workflows/') then HandleWorkflowItem(Doc, ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/vault') then HandleVaultSearch(ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Copy(Doc, 1, 10) = '/v1/vault/') then HandleVaultGet(Doc, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/fs')      then HandleFSList(ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/fs/read') then HandleFSRead(ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/fs/download') then HandleFSDownload(ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/fs/peek') then HandleFSPeek(ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/checkpoints')      then HandleCheckpointsList(ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/checkpoints/undo') then HandleCheckpointsUndo(ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Doc = '/v1/checkpoints/redo') then HandleCheckpointsRedo(ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/logs')    then HandleLogs(AContext, ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/relay/poll') then
      HandleRelayPoll(AContext, ARequest, AResponse)
    else if (ARequest.Command = 'POST') and (Copy(Doc, 1, 18) = '/v1/relay/respond/') then
      HandleRelayRespond(Copy(Doc, 19, MaxInt), ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/relay/status') then
      HandleRelayStatus(ARequest, AResponse)
    else if (ARequest.Command = 'GET')  and (Doc = '/v1/relay/worker-token') then
      HandleRelayWorkerToken(ARequest, AResponse)
    else if Doc = '/' then
    begin
      AResponse.ResponseNo  := 200;
      AResponse.ContentType := 'text/html; charset=utf-8';
      AResponse.CharSet     := 'utf-8';
      { Hand Indy a raw byte stream loaded from the embedded resource -- no
        string encoding involved. }
      AResponse.ContentStream     := WebUIStream;
      AResponse.FreeContentStream := True;
      AResponse.ContentLength     := AResponse.ContentStream.Size;
    end
    else if Doc = '/favicon.ico' then
    begin
      { An SVG favicon, served inline. Without it every page the gateway
        serves -- including app iframes and rendered pages -- logs a 404 in
        the console, which reads as a bug to anyone who opens devtools. }
      AResponse.ResponseNo  := 200;
      AResponse.ContentType := 'image/svg+xml';
      WriteBodyStream(AResponse,
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16">' +
        '<rect width="16" height="16" fill="#c0c0c0" stroke="#000"/>' +
        '<rect x="1" y="1" width="14" height="4" fill="#000080"/>' +
        '<rect x="2" y="7" width="9" height="1.5" fill="#808080"/>' +
        '<rect x="2" y="10" width="6" height="1.5" fill="#808080"/></svg>');
    end
    else if (Doc = '/desktop') or (Doc = '/desktop/') then
    begin
      { The desktop client. A separate page rather than a mode of the classic
        UI: they are different paradigms, and both stay useful. }
      AResponse.ResponseNo  := 200;
      AResponse.ContentType := 'text/html; charset=utf-8';
      AResponse.CharSet     := 'utf-8';
      AResponse.ContentStream     := DesktopUIStream;
      AResponse.FreeContentStream := True;
      AResponse.ContentLength     := AResponse.ContentStream.Size;
    end
    else if Doc = '/v1' then
      WriteJSON(AResponse, 200,
        '{"name":"pasclaw","routes":["/v1/health","/v1/version","/v1/status","/v1/tools","/v1/context","/v1/chat","/v1/chat/completions","/v1/responses","/v1/models","/v1/embeddings"]}')
    else if not DispatchWebhook(AContext, ARequest, AResponse) then
      WriteJSON(AResponse, 404, '{"error":"not found","path":"' + Doc + '"}');
  except
    on E: Exception do
    begin
      LogError('gateway: handler crashed: %s', [E.Message]);
      SetStatus(HttpSpan, oscError, E.ClassName + ': ' + E.Message);
      if IsChatCompletionsStream and (ResponseStarted or AResponse.HeaderHasBeenWritten) then
      begin
        LogWarn('gateway: streaming response already started; closing connection');
        if (AContext <> nil) and (AContext.Connection <> nil) then
        begin
          try
            AContext.Connection.Disconnect;
          except
            on EDisconnect: Exception do
              LogWarn('gateway: failed to close streaming connection: %s', [EDisconnect.Message]);
          end;
        end;
      end
      else if not AResponse.HeaderHasBeenWritten then
        WriteJSON(AResponse, 500, '{"error":"internal","message":"' + E.Message + '"}')
      else if (AContext <> nil) and (AContext.Connection <> nil) then
        AContext.Connection.Disconnect;
    end;
  end;
  finally
    SetAttrInt(HttpSpan, 'http.response.status_code', AResponse.ResponseNo);
    if (AResponse.ResponseNo >= 200) and (AResponse.ResponseNo < 400) then
      SetStatus(HttpSpan, oscOk, '')
    else if HttpSpan <> nil then
      SetStatus(HttpSpan, oscError,
                'HTTP ' + IntToStr(AResponse.ResponseNo));
    FinishSpan(HttpSpan);
  end;
end;

procedure TGatewayServer.OnCommandOther(AContext: TIdContext;
                                        ARequest: TIdHTTPRequestInfo;
                                        AResponse: TIdHTTPResponseInfo);
(* Non-GET/non-POST verbs land here. Indy's TIdHTTPServer routes
   GET/POST/HEAD through OnCommandGet and everything else (PUT,
   DELETE, OPTIONS, PATCH, ...) through OnCommandOther. When this
   handler was unassigned (the historical state), Indy fell back to
   firing OnCommandGet for those verbs too -- which is how the
   existing PUT /v1/config, DELETE /v1/skills/*, and the
   /v1/sessions/* PUT/DELETE handlers in the OnCommandGet dispatch
   block ever ran.

   Wiring this handler for the OPTIONS preflight case (Codex P2 on
   PR #324) broke that fallback -- PUT and DELETE traffic started
   getting a 405 instead of reaching their handlers, killing
   settings save / session delete / skill remove from the web UI.
   Codex P1 review on PR #327.

   Fix: handle OPTIONS preflights for /v1/relay/* here (they MUST
   NOT carry credentials per the CORS spec, so they go BEFORE the
   bearer-token gate) and delegate everything else to OnCommandGet
   so the existing dispatch block runs. The catch-all 404 inside
   OnCommandGet's dispatch handles truly-unknown verb+path pairs. *)
var
  Doc: string;
begin
  Doc := ARequest.Document;
  if (ARequest.Command = 'OPTIONS') and
     (Pos('/v1/relay/', Doc) = 1) then
  begin
    HandleRelayOptionsPreflight(ARequest, AResponse);
    Exit;
  end;
  OnCommandGet(AContext, ARequest, AResponse);
end;

procedure TGatewayServer.HandleHealth(AResp: TIdHTTPResponseInfo);
begin
  WriteJSON(AResp, 200, '{"status":"ok","version":"' + FormatVersion + '"}');
end;

procedure TGatewayServer.HandleVersion(AResp: TIdHTTPResponseInfo);
begin
  WriteJSON(AResp, 200, '{"version":"' + FormatVersion + '","build":"' + FormatBuildInfo + '"}');
end;

(* ---- update, from the web UI ----

   What `pasclaw update` does, over HTTP, for whoever holds the gateway (the
   routes are behind the token like the rest of /v1, and a page on another
   site is refused as for any POST). GET says what there is and whether
   this PasClaw can install it -- not in a container, whose binary comes
   from its image; not where it cannot write its own folder; not on a
   platform with no release build (SelfUpdateBlocker). POST installs it as
   the CLI does (ApplyUpdate): on Linux the binary is replaced and the
   running gateway carries on as the old one until POST
   /v1/update/restart starts the new one in this process (RestartSelf, the
   same process id, so a supervisor sees no exit); on Windows the
   installer opens on this machine. One install at a time. *)

var
  GUpdateBusy: Integer = 0;
  GUpdateInstalled: Boolean = False;

type
  TRestartThread = class(TThread)
  protected
    procedure Execute; override;
  end;

procedure TRestartThread.Execute;
begin
  { Long enough for the 202 to reach the page. }
  Sleep(700);
  LogInfo('gateway: restarting into the updated binary (%s)', [ParamStr(0)]);
  RestartSelf;
  LogWarn('gateway: restart failed (exec of %s); PasClaw carries on as it was', [ParamStr(0)]);
end;

procedure TGatewayServer.HandleUpdateCheck(AResp: TIdHTTPResponseInfo);
var
  Info: TReleaseInfo;
  Err, Blocker: string;
  J: TJsonObject;
begin
  J := TJsonObject.Create;
  try
    J.PutStr('current', FormatVersion);
    J.PutStr('platform', HostPlatformName);
    { Only the Windows XP build has one; the others' JSON is as it was. }
    if HostBuildFlavour <> '' then J.PutStr('build', HostBuildFlavour);
    J.PutBool('in_container', InContainer);
    J.PutBool('can_restart', CanRestartSelf);
    J.PutBool('installed', GUpdateInstalled);
    Blocker := SelfUpdateBlocker(ParamStr(0));
    if not FetchLatestRelease(DefaultUpdateOwner, DefaultUpdateRepo, Info, Err) then
    begin
      { Still 200: the page says what went wrong. }
      if ManualUpdateHint(HostBuildFlavour, DefaultUpdateOwner, DefaultUpdateRepo) <> '' then
        Err := Err + '. ' + ManualUpdateHint(HostBuildFlavour, DefaultUpdateOwner, DefaultUpdateRepo);
      J.PutStr('error', Err);
      J.PutBool('can_install', False);
      WriteJSON(AResp, 200, J.ToJSON);
      Exit;
    end;
    J.PutStr('latest', Info.TagName);
    J.PutStr('release_url', Info.HtmlUrl);
    J.PutBool('available', CompareVersions(FormatVersion, Info.TagName) < 0);
    J.PutStr('asset', Info.AssetName);
    J.PutInt('size', Info.AssetSize);
    if (Blocker = '') and (Info.AssetUrl = '') then
      Blocker := NoAssetMessage(HostPlatformName, HostBuildFlavour, Info.TagName);
    J.PutBool('can_install', Blocker = '');
    if Blocker <> '' then J.PutStr('blocker', Blocker);
    WriteJSON(AResp, 200, J.ToJSON);
  finally
    J.Free;
  end;
end;

procedure TGatewayServer.HandleUpdateApply(AResp: TIdHTTPResponseInfo);
var
  Info: TReleaseInfo;
  Err, Blocker, Done: string;
  Checked: Boolean;
  J: TJsonObject;
begin
  if {$IFDEF FPC}InterLockedExchange{$ELSE}AtomicExchange{$ENDIF}(GUpdateBusy, 1) <> 0 then
  begin
    WriteJSON(AResp, 409, '{"error":"an update is already being installed"}');
    Exit;
  end;
  try
    Blocker := SelfUpdateBlocker(ParamStr(0));
    if Blocker <> '' then
    begin
      WriteJSON(AResp, 409, '{"error":"' + JsonEscape(Blocker) + '"}');
      Exit;
    end;
    if not FetchLatestRelease(DefaultUpdateOwner, DefaultUpdateRepo, Info, Err) then
    begin
      WriteJSON(AResp, 502, '{"error":"' + JsonEscape(Err) + '"}');
      Exit;
    end;
    if CompareVersions(FormatVersion, Info.TagName) >= 0 then
    begin
      WriteJSON(AResp, 409, '{"error":"already up to date (' + JsonEscape(FormatVersion) +
                ', the latest release is ' + JsonEscape(Info.TagName) + ')"}');
      Exit;
    end;
    LogInfo('gateway: installing %s (%s), asked from the web UI', [Info.TagName, Info.AssetName]);
    if not ApplyUpdate(Info, ParamStr(0), Checked, Done, Err) then
    begin
      LogWarn('gateway: update to %s failed: %s', [Info.TagName, Err]);
      WriteJSON(AResp, 500, '{"error":"' + JsonEscape(Err) + '"}');
      Exit;
    end;
    LogInfo('gateway: %s: %s', [Info.TagName, Done]);
    {$IFNDEF MSWINDOWS}
    GUpdateInstalled := True;
    {$ENDIF}
    J := TJsonObject.Create;
    try
      J.PutBool('ok', True);
      J.PutStr('version', Info.TagName);
      J.PutStr('done', Done);
      J.PutBool('checked', Checked);
      {$IFDEF MSWINDOWS}
      { The Windows XP build replaced its exe itself: no installer is
        open, and the page says to restart PasClaw by hand. }
      J.PutBool('installer', HostBuildFlavour = '');
      J.PutBool('restart', False);
      {$ELSE}
      J.PutBool('installer', False);
      J.PutBool('restart', CanRestartSelf);
      {$ENDIF}
      WriteJSON(AResp, 200, J.ToJSON);
    finally
      J.Free;
    end;
  finally
    {$IFDEF FPC}InterLockedExchange{$ELSE}AtomicExchange{$ENDIF}(GUpdateBusy, 0);
  end;
end;

procedure TGatewayServer.HandleUpdateRestart(AResp: TIdHTTPResponseInfo);
var
  T: TRestartThread;
begin
  if not CanRestartSelf then
  begin
    WriteJSON(AResp, 501, '{"error":"this PasClaw cannot restart itself: restart it the way you started it"}');
    Exit;
  end;
  if not GUpdateInstalled then
  begin
    WriteJSON(AResp, 409, '{"error":"no update was installed: nothing to restart into"}');
    Exit;
  end;
  WriteJSON(AResp, 202, '{"restarting":true}');
  T := TRestartThread.Create(True);
  T.FreeOnTerminate := True;
  T.Start;
end;

procedure TGatewayServer.HandleStatus(AResp: TIdHTTPResponseInfo);
var
  J: TJsonObject;
begin
  J := TJsonObject.Create;
  try
    J.PutStr('default_provider', FCfg.DefaultProvider);
    J.PutStr('default_model',    FCfg.DefaultModel);
    J.PutInt('providers',        Length(FCfg.Providers));
    J.PutInt('mcp_servers',      Length(FCfg.MCPServers));
    J.PutInt('crons',            Length(FCfg.Crons));
    J.PutInt('skills',           Length(FCfg.Skills));
    if FRegistry <> nil then J.PutInt('tools', FRegistry.Count)
    else                     J.PutInt('tools', 0);
    WriteJSON(AResp, 200, J.ToJSON);
  finally
    J.Free;
  end;
end;

procedure TGatewayServer.HandleTools(AResp: TIdHTTPResponseInfo);
var
  Root, ToolObj: TJsonObject;
  Arr: TJsonArray;
  Defs: TToolDefinitionArray;
  i: Integer;
begin
  Root := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    if FRegistry <> nil then
    begin
      Defs := FRegistry.ToProviderDefs;
      for i := 0 to High(Defs) do
      begin
        ToolObj := TJsonObject.Create;
        ToolObj.PutStr('name',        Defs[i].Name);
        ToolObj.PutStr('description', Defs[i].Description);
        ToolObj.PutStr('schema',      Defs[i].Schema);
        Arr.AddObject(ToolObj);
      end;
    end;
    Root.PutArray('tools', Arr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleContext(ARequest: TIdHTTPRequestInfo;
                                       AResp: TIdHTTPResponseInfo);
(* POST /v1/context -- what the next /v1/chat/completions turn would put
   in front of the model, by part: PasClaw's system prompt section by
   section (or the caller's own system message), the tool schemas split
   built-in / MCP, and the messages by role. The web UI's Context panel
   draws it.

   Takes the chat route's own body -- model, mode, messages, system,
   no_tools, session_context, with X-PasClaw-Session -- and assembles it
   with the chat route's own helpers (ChatRequestMessages,
   MergeSessionContext, ComposeChatSystem, the registry's ToProviderDefs),
   so the breakdown is of the request the turn sends, not a description
   of it. Nothing runs: no provider call, no lock, no write. messages may
   be empty (a new chat is all system prompt and tools).

   Numbers are estimates (chars/4, PasClaw.Agent.ContextUsage). *)
var
  Body, ReqSession: string;
  Req, Report: TJsonObject;
  Msgs, NewMsgs: TMessageArray;
  Stored: TSession;
  Input: TContextUsageInput;
  SysPrompt: string;
  Mode: TPasClawMode;
  ReqWindow: Int64;
  i, Known: Integer;
  KnownSrc, PanelProv: string;
  PanelCompact: TCompactOptions;
begin
  Body := ReadRequestBody(ARequest);
  if Trim(Body) = '' then Body := '{}';
  Req := TJsonObject.Parse(Body);
  if Req = nil then
  begin
    WriteJSON(AResp, 400,
      '{"error":{"message":"invalid JSON","type":"invalid_request_error"}}');
    Exit;
  end;
  try
    Input := Default(TContextUsageInput);
    if not ChatRequestMessages(Req, Msgs) then SetLength(Msgs, 0);

    ReqSession := ReqSessionId(ARequest);
    if ReqSession = '' then
      ReqSession := SessionFromUserField(Req.GetStr('user', ''));
    if (ReqSession <> '') and Req.GetBool('session_context', False) then
    begin
      NewMsgs := Copy(Msgs, 0, Length(Msgs));
      Stored := TSession.Create(ReqSession);
      try
        Msgs := MergeSessionContext(Stored.Messages, NewMsgs);
        Input.FromSession := Length(Msgs) - Length(NewMsgs);
        Input.WorkState := SessionCarryBlock(Stored.Meta);
      finally
        Stored.Free;
      end;
    end;

    Mode := ParseModeFromBody(Body);
    Input.ToolsEnabled := (FRegistry <> nil) and not Req.GetBool('no_tools', False);
    { The caller's own system message: no PasClaw prompt, so no working
      state appended to it either. }
    { The same system text the turn gets, the app's runtime errors
      included (see the chat route), so the breakdown counts them. }
    if not ComposeChatSystem(FCfg, Req.GetStr('system', '') +
                             AppErrorsSessionNote(ReqSession) + MCPSignInChatNote,
                             Input.WorkState,
                             Input.ToolsEnabled, Mode, Msgs, Input.Sections,
                             SysPrompt) then
      Input.WorkState := '';
    { The chat route repairs orphaned tool calls before the loop; a stored
      session can hold one. }
    if FCfg.StreamReliability.ToolCallRepairEnabled then
      RepairOrphanedToolCalls(Msgs);
    if Input.ToolsEnabled then
    begin
      Input.Tools := FRegistry.ToProviderDefs;
      Input.Deferred := FRegistry.DeferredNames;
    end;
    { The trigger's own measure, on the history the loop holds and the
      tools the call sends; the model gets that history with the turn
      clock on the last user message. }
    Input.CompactCounted := CompactMeasure(Msgs, SysPrompt, Input.Tools);
    Input.Messages := HistWithTurnClock(Msgs, NowStampWithZone);
    SetLength(Input.MCPServers, Length(FCfg.MCPServers));
    for i := 0 to High(FCfg.MCPServers) do
      Input.MCPServers[i] := FCfg.MCPServers[i].Name;

    Input.Model := Req.GetStr('model', FCfg.DefaultModel);
    Input.Mode  := ModeName(Mode);
    { The window: what the request says (the panel lets a person set the
      model's window when nothing else knows it), else the config's,
      else what the provider's model list or an overflow refusal said --
      the refusal beating the config when it said less, as in the loop. }
    { The windows are per provider: the primary's, as a turn's loop
      looks them up. }
    FApplyLock.Acquire;
    try
      PanelProv := ProviderEntryName(FProvider);
    finally
      FApplyLock.Release;
    end;
    { a list cached before it gave windows, or before this model: fetched
      again, once, waiting up to 5 s for it }
    RefreshModelsForWindow(FCfg, PanelProv, Input.Model);
    Known := KnownContextWindow(PanelProv, Input.Model, KnownSrc);
    ReqWindow := Req.GetInt('context_window', 0);
    if ReqWindow > 0 then
    begin
      if ReqWindow > MaxInt then ReqWindow := MaxInt;
      Input.ContextWindow := Integer(ReqWindow);
      Input.WindowSource := 'request';
    end
    else if (FCfg.ContextWindow > 0) and
            not ((KnownSrc = 'learned') and (Known < FCfg.ContextWindow)) then
    begin
      Input.ContextWindow := FCfg.ContextWindow;
      Input.WindowSource := 'config';
    end
    else if Known > 0 then
    begin
      Input.ContextWindow := Known;
      Input.WindowSource := KnownSrc;
    end;
    Input.CompactEnabled   := FCfg.Compaction.Enabled;
    { The threshold the turn's loop would compact at, by the loop's own
      resolution -- the request's window is the panel's alone, so it is
      not part of it. }
    PanelCompact := DefaultCompactOptions;
    PanelCompact.ThresholdTokens    := FCfg.Compaction.ThresholdTokens;
    PanelCompact.RetainBudgetTokens := FCfg.Compaction.RetainBudgetTokens;
    PanelCompact.WindowTokens       := FCfg.ContextWindow;
    Input.CompactThreshold :=
      ResolveLoopCompactOptions(PanelCompact, PanelProv, Input.Model, '').ThresholdTokens;
    Input.WithText         := Req.GetBool('text', False);

    Report := BuildContextUsage(Input);
    try
      Report.PutBool('session_context',
        (ReqSession <> '') and Req.GetBool('session_context', False));
      WriteJSON(AResp, 200, Report.ToJSON);
    finally
      Report.Free;
    end;
  finally
    Req.Free;
  end;
end;

procedure TGatewayServer.NoteTurnStarting(const SessionId: string);
var
  Q: TRelayQueue;
begin
  if SessionId = '' then Exit;
  SuggestNoteTurnStarting(SessionId);
  Q := GetGlobalRelayQueue;
  if Q <> nil then Q.CancelSuggestions(SessionId);
end;

function SuggestReplyJSON(const Suggestion, Ctx: string; MsgCount: Integer;
  const Skipped: string): string;
(* The one shape /v1/suggest answers with:
     {"suggestion":"...","context":"recent"|"session"|"","messages":N}
   plus "skipped":"<reason>" when suggestion is "". context is "" when no
   model call was made (disabled, no session, not after a reply). *)
var
  Root: TJsonObject;
begin
  Root := TJsonObject.Create;
  try
    Root.PutStr('suggestion', Suggestion);
    Root.PutStr('context',    Ctx);
    Root.PutInt('messages',   MsgCount);
    if Suggestion = '' then Root.PutStr('skipped', Skipped);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleSuggest(ARequest: TIdHTTPRequestInfo;
                                       AResp: TIdHTTPResponseInfo);
(* POST /v1/suggest {"session"?, "context"?: "auto"|"recent"|"session",
   "model"?, "mode"?} -- a guess at the user's next message, made when a
   turn's stream ends, for a client to show grey in its empty composer.

   The session is the body's "session", else X-PasClaw-Session. Its stored
   history must end in an assistant reply. One call to the primary provider
   on the session's model (the body's "model" wins): no tools run, thinking
   off, SuggestMaxOutputTokens out. "recent" sends a short system prompt,
   the last reply and the user's recent prompts; "session" sends the
   turn's own system prompt, tools and history -- built with the chat
   route's helpers, as /v1/context does -- and the ask as a last user
   message, so the provider's prompt cache serves it. "auto" (the default,
   prompt_suggestions.context) picks (ChooseSuggestContext). Never
   "session" on the relay.

   Synchronous, and no session lock: a new turn on the session does not
   wait for it, and makes it answer "superseded" (NoteTurnStarting). The
   relay drops its copy at once; another provider's call runs out and is
   thrown away. Nothing is saved to the session. *)
var
  Body, Sid, CtxMode, Model, Raw, Suggestion, WorkState, SysPrompt, Moved: string;
  Req: TJsonObject;
  S: TSession;
  Msgs, CallMsgs: TMessageArray;
  Tools: TToolDefinitionArray;
  Opts: TChatOptions;
  Resp: TLLMResponse;
  Prim: ILLMProvider;
  FB: TLLMProviderArray;
  FBModels: TStringArray;
  DefModel: string;
  PS: TPromptSuggestionsConfig;
  Ctx: TSuggestContext;
  TurnInfo: TSuggestTurn;
  Gen: Int64;
  T0: TDateTime;
  ToolsOn, MetaOk: Boolean;
  Sections: TPromptSectionArray;
begin
  Body := ReadRequestBody(ARequest);
  if Trim(Body) = '' then Body := '{}';
  Req := TJsonObject.Parse(Body);
  if Req = nil then
  begin
    WriteJSON(AResp, 400,
      '{"error":{"message":"invalid JSON","type":"invalid_request_error"}}');
    Exit;
  end;
  try
    FApplyLock.Acquire;
    try
      PS := FCfg.PromptSuggestions;
    finally
      FApplyLock.Release;
    end;
    if not ParseSuggestContextMode(Req.GetStr('context', PS.Context), CtxMode) then
    begin
      WriteJSON(AResp, 400,
        '{"error":{"message":"context must be auto, recent or session",' +
        '"type":"invalid_request_error"}}');
      Exit;
    end;
    if not PS.Enabled then
    begin
      WriteJSON(AResp, 200, SuggestReplyJSON('', '', 0, SuggestSkipDisabled));
      Exit;
    end;
    Sid := Trim(Req.GetStr('session', ''));
    if Sid = '' then Sid := ReqSessionId(ARequest);
    if (Sid = '') or not IsSafeSessionId(Sid) then
    begin
      WriteJSON(AResp, 200, SuggestReplyJSON('', '', 0, SuggestSkipNoSession));
      Exit;
    end;
    { Taken before the history is read: a turn that starts from here on
      supersedes this guess. }
    Gen := SuggestGeneration(Sid);
    S := TSession.Create(Sid);
    try
      MetaOk := S.MetaExists;
      Msgs := Copy(S.Messages, 0, Length(S.Messages));
      WorkState := SessionCarryBlock(S.Meta);
      Model := S.Meta.Model;
    finally
      S.Free;
    end;
    if (not MetaOk) or (Length(Msgs) = 0) then
    begin
      WriteJSON(AResp, 200, SuggestReplyJSON('', '', 0, SuggestSkipNoSession));
      Exit;
    end;
    if not SuggestEligible(Msgs) then
    begin
      WriteJSON(AResp, 200, SuggestReplyJSON('', '', Length(Msgs), SuggestSkipNotAssistant));
      Exit;
    end;

    SnapshotRuntime(Prim, FB, FBModels, DefModel);
    if Prim = nil then
    begin
      WriteJSON(AResp, 503,
        '{"error":{"message":"no provider configured","type":"server_error"}}');
      Exit;
    end;
    if Req.GetStr('model', '') <> '' then Model := Req.GetStr('model', '');
    if Model = '' then Model := DefModel;

    TurnInfo := SuggestTurnInfo(Sid);
    Ctx := ChooseSuggestContext(CtxMode, TurnInfo, Now,
                                SuggestHistoryTokens(Msgs), PS.MaxSessionTokens,
                                IsRelayProvider(Prim));
    Opts := DefaultChatOptions;
    Opts.MaxTokens     := SuggestMaxOutputTokens;
    Opts.ThinkingLevel := 'off';
    Opts.Kind          := SuggestKind;
    Opts.OwnerSession  := Sid;
    SetLength(Tools, 0);
    if Ctx = scRecent then
    begin
      Opts.SystemPrompt := SuggestInstruction;
      CallMsgs := BuildRecentSuggestMessages(Msgs, PS.History);
    end
    else
    begin
      { The turn's own request, as the chat route builds it, so the
        provider's cache holds all of it but the last message. }
      ApplyPromptCacheConfig(Opts, FCfg.PromptCache);
      ToolsOn := FRegistry <> nil;
      { The prompt the turn itself started with: composed again now it
        would carry the working state the turn just changed (Codex review
        on #826). Composed only when the gateway has not seen a turn here. }
      if TurnInfo.PromptKnown then
        Opts.SystemPrompt := TurnInfo.SystemPrompt
      else if ComposeChatSystem(FCfg, AppErrorsSessionNote(Sid) + MCPSignInChatNote,
                           WorkState, ToolsOn, ParseModeFromBody(Body), Msgs,
                           Sections, SysPrompt) then
        Opts.SystemPrompt := SysPrompt;
      if FCfg.StreamReliability.ToolCallRepairEnabled then
        RepairOrphanedToolCalls(Msgs);
      if ToolsOn then Tools := FRegistry.ToProviderDefs;
      { a call-note provider was sent the prompt without the turn's
        volatile parts (the tool loop's CallShape) }
      if ProviderTakesCallNote(Prim) then
      begin
        Opts.SystemPrompt := WithoutTurnVolatile(Opts.SystemPrompt, Moved);
        Opts.CallNote := Moved;
      end;
      CallMsgs := HistWithTurnClock(BuildSessionSuggestMessages(Msgs), '');
    end;

    if SuggestGeneration(Sid) <> Gen then
    begin
      WriteJSON(AResp, 200, SuggestReplyJSON('', SuggestContextName(Ctx), Length(Msgs),
                        SuggestSkipSuperseded));
      Exit;
    end;
    SuggestCountRequested(Ctx);
    T0 := Now;
    try
      Resp := Prim.Chat(CallMsgs, Tools, Model, Opts);
    except
      on E: Exception do
      begin
        Resp := Default(TLLMResponse);
        Resp.StatusCode := -1;
        Resp.Content := E.Message;
      end;
    end;
    if SuggestGeneration(Sid) <> Gen then
    begin
      WriteJSON(AResp, 200, SuggestReplyJSON('', SuggestContextName(Ctx), Length(Msgs),
                        SuggestSkipSuperseded));
      Exit;
    end;
    if (Resp.StatusCode <> 0) and ((Resp.StatusCode < 200) or (Resp.StatusCode > 299)) then
    begin
      Raw := LowerCase(Resp.Content);
      if (Pos('timed out', Raw) > 0) or (Pos('timeout', Raw) > 0) or
         ((Now - T0) * 86400000.0 >= RelaySuggestionWaitMs) then
        WriteJSON(AResp, 200, SuggestReplyJSON('', SuggestContextName(Ctx), Length(Msgs),
                          SuggestSkipTimeout))
      else
      begin
        LogDebug('suggest: %s: the provider refused: %s', [Sid, Resp.Content]);
        WriteJSON(AResp, 200, SuggestReplyJSON('', SuggestContextName(Ctx), Length(Msgs),
                          SuggestSkipNothing));
      end;
      Exit;
    end;
    { a reply that wants a tool is not a guess }
    if Length(Resp.ToolCalls) > 0 then Suggestion := ''
    else Suggestion := CleanSuggestion(Resp.Content);
    if Suggestion = '' then
    begin
      WriteJSON(AResp, 200, SuggestReplyJSON('', SuggestContextName(Ctx), Length(Msgs),
                        SuggestSkipNothing));
      Exit;
    end;
    SuggestCountMade(Sid, Ctx);
    WriteJSON(AResp, 200, SuggestReplyJSON(Suggestion, SuggestContextName(Ctx), Length(Msgs), ''));
  finally
    Req.Free;
  end;
end;

procedure TGatewayServer.HandleSuggestFeedback(ARequest: TIdHTTPRequestInfo;
                                               AResp: TIdHTTPResponseInfo);
(* POST /v1/suggest/feedback {"session"?, "accepted": true|false} -- the
   person took the session's last guess (Tab), or sent something else.
   Answers {"ok":true,"counted":true|false}; counted is false when there was
   no guess waiting for an answer. Counts only, for /v1/stats. *)
var
  Body, Sid: string;
  Req: TJsonObject;
  Counted: Boolean;
begin
  Body := ReadRequestBody(ARequest);
  if Trim(Body) = '' then Body := '{}';
  Req := TJsonObject.Parse(Body);
  if Req = nil then
  begin
    WriteJSON(AResp, 400,
      '{"error":{"message":"invalid JSON","type":"invalid_request_error"}}');
    Exit;
  end;
  try
    Sid := Trim(Req.GetStr('session', ''));
    if Sid = '' then Sid := ReqSessionId(ARequest);
    Counted := (Sid <> '') and SuggestFeedback(Sid, Req.GetBool('accepted', False));
    if Counted then
      WriteJSON(AResp, 200, '{"ok":true,"counted":true}')
    else
      WriteJSON(AResp, 200, '{"ok":true,"counted":false}');
  finally
    Req.Free;
  end;
end;

procedure TGatewayServer.SetMCPLive(V: Boolean);
begin
  FMCPLive := V;
  if V and (FRegistry <> nil) then
  begin
    { a sign-in that finishes connects its server again, here }
    OnMCPSignedIn := MCPSignedIn;
    EnsureSignInTool(FCfg);
    { a change saved while turns ran applies when the last one ends }
    OnToolLoopsIdle := MCPToolLoopsIdle;
  end;
end;

procedure TGatewayServer.LearnModelWindow(const Prov: ILLMProvider; const Model: string);
begin
  { in the background: a turn never waits for a model list }
  if Prov <> nil then RefreshModelsForWindow(FCfg, ProviderEntryName(Prov), Model, True);
end;

procedure TGatewayServer.ApplySavedMCPServers(out NowJSON, LaterJSON, StoppedJSON: string);
var
  Body: string;
  Cfg: TConfig;
begin
  NowJSON := '[]';
  LaterJSON := '[]';
  StoppedJSON := '[]';
  if not (FMCPLive and (FRegistry <> nil)) then Exit;
  Body := SavedConfigJSON('');
  if Body = '' then Exit;
  Cfg := TConfig.Create;
  try
    try
      (* the ${VAR} markers resolved, as a start resolves them *)
      Cfg.FromJSON(ExpandEnvVarsInJSON(Body));
    except
      on E: Exception do
      begin
        LogWarn('gateway: config.json does not parse, MCP servers left as they run: %s', [E.Message]);
        Exit;
      end;
    end;
    ApplyMCPServers(Cfg, nil, NowJSON, LaterJSON, StoppedJSON);
    if (NowJSON <> '[]') or (StoppedJSON <> '[]') then
      LogInfo('gateway: MCP servers in config.json applied -- started %s, stopped %s', [NowJSON, StoppedJSON]);
  finally
    Cfg.Free;
  end;
end;

function TGatewayServer.RequestMCPApply(out NowJSON, LaterJSON, StoppedJSON: string): Boolean;
begin
  NowJSON := '[]';
  LaterJSON := '[]';
  StoppedJSON := '[]';
  Result := False;
  if not (FMCPLive and (FRegistry <> nil)) then Exit;
  { FMCPApplyLock across the apply: another request in the meantime waits
    for it rather than finding the hold on and leaving its change pending
    with no turn to end. }
  FMCPApplyLock.Acquire;
  try
    if not TryHoldToolLoops then
    begin
      { a turn may be about to call a tool this change takes back }
      FMCPPending := True;
      LogInfo('gateway: MCP change saved -- applies when the %d running turn(s) end', [ActiveToolLoops]);
      Exit;
    end;
    try
      FMCPPending := False;
      ApplySavedMCPServers(NowJSON, LaterJSON, StoppedJSON);
    finally
      ReleaseToolLoops;
    end;
    Result := True;
  finally
    FMCPApplyLock.Release;
  end;
end;

procedure TGatewayServer.MCPToolLoopsIdle;
var
  N, L, St: string;
begin
  FMCPApplyLock.Acquire;
  try
    { No hold: a turn started since the last one ended, and its end
      comes back here. }
    if (not FMCPPending) or (not TryHoldToolLoops) then Exit;
    try
      FMCPPending := False;
      ApplySavedMCPServers(N, L, St);
    finally
      ReleaseToolLoops;
    end;
  finally
    FMCPApplyLock.Release;
  end;
end;

procedure TGatewayServer.HandleMCPApply(AResp: TIdHTTPResponseInfo);
var
  N, L, St: string;
  Applied: Boolean;
begin
  if not (FMCPLive and (FRegistry <> nil)) then
  begin
    WriteJSON(AResp, 409, '{"error":"this gateway does not apply MCP changes while it runs (--no-mcp)"}');
    Exit;
  end;
  Applied := RequestMCPApply(N, L, St);
  WriteJSON(AResp, 200, '{"applied":' + LowerCase(BoolToStr(Applied, True)) +
    ',"pending":' + LowerCase(BoolToStr(not Applied, True)) +
    ',"connected":' + N + ',"stopped":' + St + '}');
end;

{ An HTTP server with no Authorization of its own (args, or an
  Authorization in env): the kind that signs in with OAuth. }
function MCPEntrySignsIn(const S: TMCPServer): Boolean;
var
  C: string;
begin
  C := LowerCase(Trim(S.Cmd));
  Result := ((Copy(C, 1, 7) = 'http://') or (Copy(C, 1, 8) = 'https://')) and
            (Trim(S.Args) = '') and (Pos('authorization=', LowerCase(S.Env)) = 0);
end;

function TGatewayServer.FindMCPEntry(const Name: string; out S: TMCPServer): Boolean;
var
  Body: string;
  Resolved: TConfig;
  i: Integer;
begin
  Result := False;
  S := Default(TMCPServer);
  FApplyLock.Acquire;
  try
    Body := FCfg.ToJSON;
  finally
    FApplyLock.Release;
  end;
  Body := SavedConfigJSON(Body);
  Resolved := TConfig.Create;
  try
    try
      Resolved.FromJSON(ExpandEnvVarsInJSON(Body));
    except
      Exit;
    end;
    for i := 0 to High(Resolved.MCPServers) do
      if SameText(Resolved.MCPServers[i].Name, Name) then
      begin
        S := Resolved.MCPServers[i];
        Exit(True);
      end;
  finally
    Resolved.Free;
  end;
end;

procedure TGatewayServer.MCPSignedIn(const Name: string);
var
  S: TMCPServer;
  Why: string;
begin
  if (FRegistry = nil) or not FindMCPEntry(Name, S) then Exit;
  if not S.Enabled then Exit;
  if ReconnectMCPServer(S, FCfg, FRegistry, Why) then
    LogInfo('gateway: mcp[%s] signed in -- connecting again', [Name])
  else if (not MCPServerStarted(Name)) and FMCPLive then
  begin
    if ConnectMCPServerLive(S, FCfg, FRegistry) then
      LogInfo('gateway: mcp[%s] signed in -- connecting', [Name]);
  end
  else
    LogDebug('gateway: mcp[%s] signed in; not reconnected: %s', [Name, Why]);
end;

procedure TGatewayServer.EnsureSignInTool(Cfg: TConfig);
var
  T: TTool;
  i: Integer;
  Any: Boolean;
begin
  if FSignInTool or (FRegistry = nil) or (Cfg = nil) then Exit;
  Any := False;
  for i := 0 to High(Cfg.MCPServers) do
    if Cfg.MCPServers[i].Enabled and MCPEntrySignsIn(Cfg.MCPServers[i]) then
      Any := True;
  if not Any then Exit;
  T := Default(TTool);
  T.Name := 'mcp_sign_in';
  T.Description :=
    'Get a sign-in link for an MCP server that needs the user to sign in ' +
    '(OAuth) before its tools load -- the system prompt lists those. Give the ' +
    'user the link; once they sign in, the server''s tools load by themselves.';
  T.Schema :=
    '{"type":"object","properties":{"server":{"type":"string",' +
    '"description":"the MCP server''s name, as configured"}},"required":["server"]}';
  T.Handler := nil;
  T.HandlerObj := MCPSignInTool;
  T.IsCore := False;
  FRegistry.Register(T);
  FSignInTool := True;
end;

function TGatewayServer.MCPSignInChatNote: string;
var
  Live: TMCPServerStatusArray;
  Names: array of string;
  i: Integer;
begin
  Result := '';
  if FRegistry = nil then Exit;
  Live := MCPServerStatuses;
  SetLength(Names, 0);
  for i := 0 to High(Live) do
    if Live[i].NeedsAuth then
    begin
      SetLength(Names, Length(Names) + 1);
      Names[High(Names)] := Live[i].Name;
    end;
  Result := MCPSignInNote(Names, FSignInTool);
end;

function TGatewayServer.MCPSignInTool(const ArgsJSON: string; out ErrMsg: string): string;
var
  Args: TJsonObject;
  Name, Err: string;
  S: TMCPServer;
  Info: TMCPSignIn;
  Live: TMCPServerStatusArray;
  i: Integer;
begin
  Result := '';
  ErrMsg := '';
  Name := '';
  try Args := TJsonObject.Parse(ArgsJSON); except Args := nil; end;
  if Args <> nil then
  try
    Name := Trim(Args.GetStr('server', ''));
  finally
    Args.Free;
  end;
  if Name = '' then
  begin
    ErrMsg := 'mcp_sign_in needs "server": the MCP server''s name';
    Exit;
  end;
  if not FindMCPEntry(Name, S) then
  begin
    ErrMsg := 'no MCP server named "' + Name + '" is configured';
    Exit;
  end;
  if not MCPEntrySignsIn(S) then
  begin
    ErrMsg := Name + ' does not sign in with OAuth (it is not an HTTP server, ' +
              'or it has an Authorization configured)';
    Exit;
  end;
  Live := MCPServerStatuses;
  for i := 0 to High(Live) do
    if SameText(Live[i].Name, Name) and (Live[i].State = 'ready') then
    begin
      Result := Name + ' is signed in and connected already; its tools are ' +
                'named ' + Name + '__<tool>.';
      Exit;
    end;
  if not MCPSignInStart(Name, S.Cmd, FCfg.MCPOAuthClientMetadataURL, Info, Err) then
  begin
    ErrMsg := 'cannot start a sign-in to ' + Name + ': ' + Err;
    Exit;
  end;
  Result :=
    'Sign-in link for ' + Name + ':' + #10 + Info.AuthorizeURL + #10#10 +
    'Give the user this link as a link they can click (keep it whole). It opens ' +
    Name + '''s sign-in page; once they approve, their browser comes back to ' +
    'PasClaw on this computer and ' + Name + '''s tools load by themselves within ' +
    'a few seconds, with no restart. The link is good for ' +
    IntToStr(SignInWaitMs div 60000) + ' minutes. If their browser is on another ' +
    'computer, the page it ends on will not load: they paste that page''s address ' +
    'into Settings > MCP, beside ' + Name + '.';
end;

procedure TGatewayServer.HandleMCPAuth(ARequest: TIdHTTPRequestInfo;
                                       AResp: TIdHTTPResponseInfo; const Doc: string);
var
  Req, Root: TJsonObject;
  Name, Address, Err: string;
  S: TMCPServer;
  Info: TMCPSignIn;
begin
  Name := '';
  Address := '';
  if ARequest.Command = 'GET' then
    Name := Trim(ARequest.Params.Values['name'])
  else
  begin
    try Req := TJsonObject.Parse(ReadRequestBody(ARequest)); except Req := nil; end;
    if Req <> nil then
    try
      Name := Trim(Req.GetStr('name', ''));
      Address := Trim(Req.GetStr('address', ''));
    finally
      Req.Free;
    end;
  end;
  if Name = '' then
  begin
    WriteJSON(AResp, 400, '{"error":"name the MCP server: \"name\""}');
    Exit;
  end;

  if Doc = '/v1/mcp/auth/redirect' then
  begin
    if not MCPSignInSubmit(Name, Address, Err) then
    begin
      WriteJSON(AResp, 400, '{"error":"' + JsonEscape(Err) + '"}');
      Exit;
    end;
    WriteJSON(AResp, 200, '{"ok":true}');
    Exit;
  end;

  if ARequest.Command = 'POST' then
  begin
    if not FindMCPEntry(Name, S) then
    begin
      WriteJSON(AResp, 404, '{"error":"no MCP server named \"' + JsonEscape(Name) + '\""}');
      Exit;
    end;
    if not MCPEntrySignsIn(S) then
    begin
      WriteJSON(AResp, 400, '{"error":"' + JsonEscape(Name + ' does not sign in with ' +
        'OAuth: it is not an HTTP server, or it has an Authorization configured') + '"}');
      Exit;
    end;
    if not MCPSignInStart(Name, S.Cmd, FCfg.MCPOAuthClientMetadataURL, Info, Err) then
    begin
      LogWarn('gateway: mcp[%s] sign-in did not start: %s', [Name, Err]);
      WriteJSON(AResp, 502, '{"error":"' + JsonEscape(Err) + '"}');
      Exit;
    end;
  end
  else
    Info := MCPSignInInfo(Name);

  Root := TJsonObject.Create;
  try
    Root.PutStr('name', Name);
    Root.PutStr('state', MCPSignInStateName(Info.State));
    if Info.AuthorizeURL <> '' then Root.PutStr('authorize_url', Info.AuthorizeURL);
    if Info.RedirectURI <> '' then Root.PutStr('redirect_uri', Info.RedirectURI);
    if Info.Error <> '' then Root.PutStr('error', Info.Error);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleMCPReconnect(ARequest: TIdHTTPRequestInfo;
                                            AResp: TIdHTTPResponseInfo);
var
  Req: TJsonObject;
  Name, Why: string;
  S: TMCPServer;
begin
  Name := '';
  try Req := TJsonObject.Parse(ReadRequestBody(ARequest)); except Req := nil; end;
  if Req <> nil then
  try
    Name := Trim(Req.GetStr('name', ''));
  finally
    Req.Free;
  end;
  if (Name = '') or not FindMCPEntry(Name, S) then
  begin
    WriteJSON(AResp, 404, '{"error":"no MCP server named \"' + JsonEscape(Name) + '\""}');
    Exit;
  end;
  if (FRegistry = nil) or not FMCPLive then
  begin
    WriteJSON(AResp, 409, '{"error":"MCP servers are not connected by this gateway"}');
    Exit;
  end;
  if not ReconnectMCPServer(S, FCfg, FRegistry, Why) then
  begin
    WriteJSON(AResp, 409, '{"error":"' + JsonEscape(Why) + '"}');
    Exit;
  end;
  WriteJSON(AResp, 200, '{"started":true}');
end;

procedure TGatewayServer.HandleMCPList(AResp: TIdHTTPResponseInfo);
var
  Root: TJsonObject;
  Arr: TJsonArray;
  Item: TJsonObject;
  SignIn: TMCPSignIn;
  i, j: Integer;
  Live: TMCPServerStatusArray;
  Seen: array of Boolean;
  Body: string;
  Saved, Resolved: TConfig;
  Found, LiveApply: Boolean;
  ApplyWord: string;

  procedure PutLive(const L: TMCPServerStatus);
  begin
    Item.PutStr('state',            L.State);
    Item.PutStr('protocol_version', L.ProtocolVersion);
    Item.PutStr('negotiation',      L.Negotiation);
    Item.PutStr('server_name',      L.ServerName);
    Item.PutStr('server_version',   L.ServerVersion);
    if L.Error <> '' then Item.PutStr('error', L.Error);
    { a sign-in would fix it (the MCP tab's Sign in), and where one is }
    if L.NeedsAuth then Item.PutBool('needs_auth', True);
    SignIn := MCPSignInInfo(L.Name);
    if SignIn.State <> msiNone then
    begin
      Item.PutStr('sign_in', MCPSignInStateName(SignIn.State));
      if SignIn.Error <> '' then Item.PutStr('sign_in_error', SignIn.Error);
    end;
  end;

begin
  { What each server negotiated, for the web UI's MCP tab. The servers are
    config.json's as saved now, not the startup copy, so one added since
    the gateway started (Settings, the MCP tab, the CLI) is listed too.
    Only servers this gateway started have a state.

    `apply: "restart"` marks a saved entry the running process has not
    taken up: enabled but never started here, or started with another
    command, arguments, environment or code mode, or turned off while it
    runs. A server removed from config.json that is still running is
    listed after the others with `removed: true`. env is never sent. }
  LiveApply := FMCPLive and (FRegistry <> nil);
  (* What a saved entry the running gateway has not taken up waits for:
     "pending" -- the turns running to end, or a client to say the file
     changed (POST /v1/mcp/apply: the MCP tab's Refresh, `pasclaw mcp`) --
     or, under --no-mcp, "restart". *)
  if LiveApply then ApplyWord := 'pending' else ApplyWord := 'restart';
  Live := MCPServerStatuses;
  SetLength(Seen, Length(Live));
  for j := 0 to High(Seen) do Seen[j] := False;
  FApplyLock.Acquire;
  try
    Body := FCfg.ToJSON;
  finally
    FApplyLock.Release;
  end;
  Body := SavedConfigJSON(Body);
  Saved := TConfig.Create;
  Resolved := TConfig.Create;
  Root := TJsonObject.Create;
  try
    try
      Saved.FromJSON(Body);
      (* What a start would get: the ${VAR} markers resolved, as LoadConfig
         resolves them. Compared with the running spec, never sent. *)
      Resolved.FromJSON(ExpandEnvVarsInJSON(Body));
    except
      on E: Exception do
      begin
        WriteJSON(AResp, 500, '{"error":"' + JsonEscape(E.Message) + '"}');
        Exit;
      end;
    end;
    Arr := TJsonArray.Create;
    for i := 0 to High(Saved.MCPServers) do
    begin
      Item := TJsonObject.Create;
      Item.PutStr ('name',    Saved.MCPServers[i].Name);
      Item.PutStr ('cmd',     Saved.MCPServers[i].Cmd);
      Item.PutStr ('args',    MaskMCPArgs(Saved.MCPServers[i].Cmd, Saved.MCPServers[i].Args));
      Item.PutBool('enabled', Saved.MCPServers[i].Enabled);
      Found := False;
      for j := 0 to High(Live) do
        if (not Seen[j]) and SameText(Live[j].Name, Saved.MCPServers[i].Name) then
        begin
          Seen[j] := True;
          Found := True;
          PutLive(Live[j]);
          if (not Saved.MCPServers[i].Enabled) or
             ((i <= High(Resolved.MCPServers)) and
              (Live[j].Spec <> MCPServerSpec(Resolved.MCPServers[i]))) then
            Item.PutStr('apply', ApplyWord);
          Break;
        end;
      if (not Found) and Saved.MCPServers[i].Enabled then
        Item.PutStr('apply', ApplyWord);
      Arr.AddObject(Item);
    end;
    for j := 0 to High(Live) do
      if not Seen[j] then
      begin
        Item := TJsonObject.Create;
        Item.PutStr ('name',    Live[j].Name);
        Item.PutStr ('cmd',     '');
        Item.PutStr ('args',    '');
        Item.PutBool('enabled', True);
        PutLive(Live[j]);
        Item.PutBool('removed', True);
        Item.PutStr('apply', ApplyWord);
        Arr.AddObject(Item);
      end;
    Root.PutArray('servers', Arr);
    Root.PutBool('live_apply', FMCPLive and (FRegistry <> nil));
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
    Resolved.Free;
    Saved.Free;
  end;
end;

(* A provider of C that can be called: one the catalog does not know
   with a key or a URL; else one of a kind that needs no key, or with a
   key -- not a ${VAR} marker left as it is because the variable is not
   set. A placeholder kind can't chat. *)
function ProviderUsableIn(C: TConfig): Boolean;
var
  i: Integer;
  Spec: TProviderSpec;
  Key: string;
begin
  Result := False;
  for i := 0 to High(C.Providers) do
  begin
    Key := Trim(C.Providers[i].APIKey);
    if Copy(Key, 1, 2) = '${' then Key := '';
    if LookupProvider(C.Providers[i].Kind, Spec) or LookupProvider(C.Providers[i].Name, Spec) then
    begin
      if Spec.Family = pfPlaceholder then Continue;
      if (Spec.Auth.Kind = asNone) or (Key <> '') then Exit(True);
    end
    else if (Key <> '') or (Trim(C.Providers[i].APIBase) <> '') then
      Exit(True);
  end;
end;

(* A client's name as recorded: lower case letters, digits and '-', at
   most 32; 'web' when there is none. *)
function OnboardingClient(const S: string): string;
var
  i: Integer;
begin
  Result := LowerCase(Trim(S));
  if (Result = '') or (Length(Result) > 32) then Exit('web');
  for i := 1 to Length(Result) do
    if not CharInSet(Result[i], ['a'..'z', '0'..'9', '-']) then Exit('web');
end;

procedure TGatewayServer.HandleTTS(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
var
  Cut: Boolean;
  T: TTTSConfig;
  Req: TJsonObject;
  Text, Voice, Mime, Err: string;
  Audio: TMemoryStream;
  Status: Integer;
begin
  { a copy: the call to the voice service must not hold the apply lock }
  FApplyLock.Acquire;
  try
    T := FCfg.TTS;
  finally
    FApplyLock.Release;
  end;
  if ARequest.Command = 'GET' then
  begin
    WriteJSON(AResp, 200, TTSStatusJSON(T, GetHome));
    Exit;
  end;
  try Req := TJsonObject.Parse(ReadRequestBody(ARequest)); except Req := nil; end;
  if Req = nil then begin WriteJSON(AResp, 400, '{"error":"the body is not a JSON object"}'); Exit; end;
  try
    Text := Req.GetStr('text', '');
    Voice := Req.GetStr('voice', '');
  finally
    Req.Free;
  end;
  Audio := TMemoryStream.Create;
  try
    if not Speak(T, GetHome, Text, Voice, Audio, Mime, Err, Status) then
    begin
      (* No voice engine here (503): the answer also carries the reply as
         it would have been spoken, so a client with a voice of its own --
         a browser's, or Windows' on the machine a desktop runs on -- can
         read it without cleaning the markdown itself. Not when reading
         aloud was turned off: that is a choice, and a client reading the
         reply anyway would undo it. *)
      if (Status = 503) and not SameText(Trim(T.Engine), TTSEngineOff) then
        WriteJSON(AResp, Status, '{"error":"' + JsonEscape(Err) + '","setup":true,"text":"' +
          JsonEscape(SpeakableText(Text, TTSMaxChars, Cut)) + '"}')
      else
        WriteJSON(AResp, Status, '{"error":"' + JsonEscape(Err) + '"}');
      Exit;
    end;
    Audio.Position := 0;
    AResp.ResponseNo        := 200;
    AResp.ContentType       := Mime;
    AResp.ContentStream     := Audio;
    AResp.FreeContentStream := True;
    AResp.ContentLength     := Audio.Size;
    Audio := nil;
  finally
    Audio.Free;
  end;
end;

procedure TGatewayServer.HandleSounds(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo; const Doc: string);
var
  Sn: TSoundsConfig;
  O, Req: TJsonObject;
  A: TJsonArray;
  K: TSoundKind;
  St: TSoundStyle;
  Sg: TSoundSignals;
  Name, Text, Answer: string;
  Audio: TMemoryStream;
  ToolFailed: Boolean;
begin
  if Doc = '/v1/sounds' then
  begin
    FApplyLock.Acquire;
    try
      Sn := FCfg.Sounds;
    finally
      FApplyLock.Release;
    end;
    O := TJsonObject.Create;
    try
      O.PutStr ('style',         Sn.Style);
      O.PutInt ('volume',        Sn.Volume);
      O.PutBool('on_reply',      Sn.OnReply);
      O.PutBool('on_ask',        Sn.OnAsk);
      O.PutBool('on_failed',     Sn.OnFailed);
      O.PutBool('on_background', Sn.OnBackground);
      A := TJsonArray.Create;
      for K := Low(TSoundKind) to High(TSoundKind) do A.AddStr(SoundKindName(K));
      O.PutArray('kinds', A);
      A := TJsonArray.Create;
      for St := Low(TSoundStyle) to High(TSoundStyle) do A.AddStr(SoundStyleName(St));
      O.PutArray('styles', A);
      WriteJSON(AResp, 200, O.ToJSON);
    finally
      O.Free;
    end;
    Exit;
  end;
  if Doc = '/v1/sounds/classify' then
  begin
    try Req := TJsonObject.Parse(ReadRequestBody(ARequest)); except Req := nil; end;
    if Req = nil then begin WriteJSON(AResp, 400, '{"error":"the body is not a JSON object"}'); Exit; end;
    try
      { a reply, not a document: the words are near its start and its end }
      Text := Req.GetStr('text', '');
      if Length(Text) > 200000 then Text := Copy(Text, Length(Text) - 200000 + 1, MaxInt);
      Sg := Default(TSoundSignals);
      Sg.Failed     := Req.GetBool('failed', False);
      Sg.Asking     := Req.GetBool('asking', False);
      Sg.ToolFailed := Req.GetBool('tool_failed', False);
      Sg.Background := Req.GetBool('background', False);
    finally
      Req.Free;
    end;
    K := ClassifyReply(Text, Sg);
    Answer := SoundFinalAnswer(Text, ToolFailed);
    WriteJSON(AResp, 200, '{"kind":"' + SoundKindName(K) + '","say":"' +
      JsonEscape(SoundSayText(Answer, SoundMaxText)) + '"}');
    Exit;
  end;
  Name := Copy(Doc, 12, MaxInt);
  if not SoundKindOf(Name, K) then
  begin
    WriteJSON(AResp, 404, '{"error":"no sound called \"' + JsonEscape(Name) +
      '\" (there are: done, yes, no, error, question, warning, background)"}');
    Exit;
  end;
  St := ssTones;
  if (Trim(ARequest.Params.Values['style']) <> '') and
     not SoundStyleOf(ARequest.Params.Values['style'], St) then
  begin
    WriteJSON(AResp, 400, '{"error":"style is tones or droid"}');
    Exit;
  end;
  Text := Copy(ARequest.Params.Values['text'], 1, SoundMaxText);
  Audio := TMemoryStream.Create;
  try
    RenderSound(K, Text, St, Audio);
    Audio.Position := 0;
    AResp.ResponseNo        := 200;
    AResp.ContentType       := 'audio/wav';
    { the same input is the same sound: an earcon alone keeps for a day }
    if (St = ssTones) or (Trim(Text) = '') then
      AResp.CustomHeaders.AddValue('Cache-Control', 'private, max-age=86400')
    else
      AResp.CustomHeaders.AddValue('Cache-Control', 'private, max-age=600');
    AResp.ContentStream     := Audio;
    AResp.FreeContentStream := True;
    AResp.ContentLength     := Audio.Size;
    Audio := nil;
  finally
    Audio.Free;
  end;
end;

(* POST /v1/voice/live: what a browser needs to hold a live voice
   conversation with Gemini's Live API itself -- a token good for one
   session, the WebSocket address and the setup message. The Gemini key
   stays here: the token is made with it (PasClaw.Speech.Providers,
   GeminiLiveToken) and carries the session's whole setup, so the page can
   neither read the key nor ask for another model or for tools. *)
procedure TGatewayServer.HandleVoiceLive(AResp: TIdHTTPResponseInfo);
var
  T: TTTSConfig;
  Keys: TSpeechKeys;
  Setup, Token, Err, Model, Voice: string;
  Status: Integer;
  O: TJsonObject;
begin
  FApplyLock.Acquire;
  try
    T := FCfg.TTS;
  finally
    FApplyLock.Release;
  end;
  Keys := SpeechKeys;
  if not SameText(Trim(T.Live), 'on') then
  begin
    WriteJSON(AResp, 503, '{"error":"Live conversation is not turned on (tts.live)."}');
    Exit;
  end;
  if Keys.GeminiKey = '' then
  begin
    WriteJSON(AResp, 503, '{"error":"Live conversation needs a Gemini provider with a key."}');
    Exit;
  end;
  Model := Trim(T.LiveModel);
  if Model = '' then Model := GeminiDefaultLiveModel;
  Voice := Trim(T.GeminiVoice);
  if Voice = '' then Voice := GeminiDefaultVoice;
  Setup := GeminiLiveSetup(Model, Voice);
  if not GeminiLiveToken(Keys.GeminiBase, Keys.GeminiKey, Setup, Token, Err, Status) then
  begin
    LogWarn('voice: no live conversation token: %s', [Err]);
    WriteJSON(AResp, Status, '{"error":"' + JsonEscape(Err) + '"}');
    Exit;
  end;
  LogInfo('voice: a live conversation token for %s (%s)', [Model, Voice]);
  O := TJsonObject.Create;
  try
    O.PutStr('token', Token);
    O.PutStr('url', GeminiLiveWsUrl(Keys.GeminiBase));
    O.PutStr('model', Model);
    O.PutStr('voice', Voice);
    O.PutRaw('setup', Setup);
    O.PutInt('input_rate', 16000);
    O.PutInt('output_rate', 24000);
    WriteJSON(AResp, 200, O.ToJSON);
  finally
    O.Free;
  end;
end;

procedure TGatewayServer.HandleSTT(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
var
  S: TSTTConfig;
  T: TTTSConfig;
  Text, Err: string;
  Status: Integer;
  O: TJsonObject;
begin
  { copies: a transcription must not hold the apply lock }
  FApplyLock.Acquire;
  try
    S := FCfg.STT;
    T := FCfg.TTS;
  finally
    FApplyLock.Release;
  end;
  if ARequest.Command = 'GET' then
  begin
    WriteJSON(AResp, 200, STTStatusJSON(S, T, GetHome));
    Exit;
  end;
  if (ARequest.PostStream = nil) or (ARequest.PostStream.Size = 0) then
  begin
    WriteJSON(AResp, 400, '{"error":"the body is the audio file, and there is none"}');
    Exit;
  end;
  ARequest.PostStream.Position := 0;
  if not Transcribe(S, T, GetHome, ARequest.PostStream, ARequest.ContentType,
                    ARequest.Params.Values['language'], Text, Err, Status) then
  begin
    { 503: nothing is set up to listen with, which a client can offer to
      fix -- unless dictation was turned off, which is not a gap to fill }
    if (Status = 503) and not SameText(Trim(S.Engine), STTEngineOff) then
      WriteJSON(AResp, Status, '{"error":"' + JsonEscape(Err) + '","setup":true}')
    else
      WriteJSON(AResp, Status, '{"error":"' + JsonEscape(Err) + '"}');
    Exit;
  end;
  O := TJsonObject.Create;
  try
    O.PutStr('text', Text);
    WriteJSON(AResp, 200, O.ToJSON);
  finally
    O.Free;
  end;
end;

procedure TGatewayServer.HandleSTTConfig(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
var
  Saved: TConfig;
  Req: TJsonObject;
  Engine, Model, SM: string;
  SIt: TSherpaItem;
  S: TSTTConfig;
  T: TTTSConfig;
begin
  try Req := TJsonObject.Parse(ReadRequestBody(ARequest)); except Req := nil; end;
  if Req = nil then begin WriteJSON(AResp, 400, '{"error":"the body is not a JSON object"}'); Exit; end;
  try
    Engine := LowerCase(Trim(Req.GetStr('engine', '')));
    if Engine = 'auto' then Engine := '';
    if (Engine <> '') and (Engine <> STTEngineWhisper) and (Engine <> STTEngineReplicate) and
       (Engine <> STTEngineSherpa) and (Engine <> STTEngineWyoming) and (Engine <> STTEngineGemini) and
       (Engine <> STTEngineOff) then
    begin
      WriteJSON(AResp, 400, '{"error":"engine is one of: auto, whisper, sherpa, wyoming, gemini, replicate, off"}');
      Exit;
    end;
    SM := LowerCase(Trim(Req.GetStr('sherpa_model', '')));
    if (SM <> '') and not (SherpaFindItem(SM, SIt) and (SIt.Kind = SherpaKindListen)) then
    begin
      WriteJSON(AResp, 400, '{"error":"there is no speech model called \"' + JsonEscape(SM) + '\""}');
      Exit;
    end;
    Model := LowerCase(Trim(Req.GetStr('model', '')));
    if (Model <> '') and not STTKnownModel(Model) then
    begin
      WriteJSON(AResp, 400, '{"error":"there is no Whisper model called \"' + JsonEscape(Model) + '\""}');
      Exit;
    end;
    Saved := LoadConfigAsWritten;
    try
      if Req.Has('engine') then Saved.STT.Engine := Engine;
      if Req.Has('model') then Saved.STT.Model := Model;
      if Req.Has('language') then Saved.STT.Language := LowerCase(Trim(Req.GetStr('language', '')));
      if Req.Has('sherpa_model') then Saved.STT.SherpaModel := SM;
      if Req.Has('wyoming') then Saved.STT.Wyoming := Trim(Req.GetStr('wyoming', ''));
      if Req.Has('gemini_model') then Saved.STT.GeminiModel := Trim(Req.GetStr('gemini_model', ''));
      try
        SaveConfig(Saved);
      except
        on E: Exception do
        begin
          WriteJSON(AResp, 500, '{"error":"could not save config.json: ' + JsonEscape(E.Message) + '"}');
          Exit;
        end;
      end;
      FApplyLock.Acquire;
      try
        FCfg.STT := Saved.STT;
        S := FCfg.STT;
        T := FCfg.TTS;
      finally
        FApplyLock.Release;
      end;
    finally
      Saved.Free;
    end;
  finally
    Req.Free;
  end;
  WriteJSON(AResp, 200, STTStatusJSON(S, T, GetHome));
end;

procedure TGatewayServer.HandleSTTModel(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
var
  Req: TJsonObject;
  Name, Err: string;
  S: TSTTConfig;
  T: TTTSConfig;
begin
  try Req := TJsonObject.Parse(ReadRequestBody(ARequest)); except Req := nil; end;
  if Req = nil then begin WriteJSON(AResp, 400, '{"error":"the body is not a JSON object"}'); Exit; end;
  try
    Name := LowerCase(Trim(Req.GetStr('name', '')));
  finally
    Req.Free;
  end;
  FApplyLock.Acquire;
  try
    S := FCfg.STT;
    T := FCfg.TTS;
  finally
    FApplyLock.Release;
  end;
  if Name = '' then
  begin
    Name := LowerCase(Trim(S.Model));
    if Name = '' then Name := STTDefaultModel;
  end;
  if not STTDownloadStart(GetHome, Name, Err) then
  begin
    WriteJSON(AResp, 409, '{"error":"' + JsonEscape(Err) + '"}');
    Exit;
  end;
  WriteJSON(AResp, 202, STTStatusJSON(S, T, GetHome));
end;

procedure TGatewayServer.HandleTTSModel(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
var
  Req: TJsonObject;
  Name, Err: string;
  It: TSherpaItem;
  T: TTTSConfig;
begin
  try Req := TJsonObject.Parse(ReadRequestBody(ARequest)); except Req := nil; end;
  if Req = nil then begin WriteJSON(AResp, 400, '{"error":"the body is not a JSON object"}'); Exit; end;
  try
    Name := LowerCase(Trim(Req.GetStr('name', '')));
  finally
    Req.Free;
  end;
  if not (SherpaFindItem(Name, It) and (It.Kind = SherpaKindVoice)) then
  begin
    WriteJSON(AResp, 400, '{"error":"there is no voice model called \"' + JsonEscape(Name) + '\" to download"}');
    Exit;
  end;
  if not SherpaDownloadStart(GetHome, It.Name, Err) then
  begin
    WriteJSON(AResp, 409, '{"error":"' + JsonEscape(Err) + '"}');
    Exit;
  end;
  FApplyLock.Acquire;
  try
    T := FCfg.TTS;
  finally
    FApplyLock.Release;
  end;
  WriteJSON(AResp, 202, TTSStatusJSON(T, GetHome));
end;

procedure TGatewayServer.HandleVoiceWyoming(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
var
  Req, O: TJsonObject;
  A: TJsonArray;
  Address, Kind, Err: string;
  Names: TStringArray;
  I: Integer;
  Ok: Boolean;
begin
  try Req := TJsonObject.Parse(ReadRequestBody(ARequest)); except Req := nil; end;
  if Req = nil then begin WriteJSON(AResp, 400, '{"error":"the body is not a JSON object"}'); Exit; end;
  try
    Address := Trim(Req.GetStr('address', ''));
    Kind := LowerCase(Trim(Req.GetStr('kind', 'tts')));
  finally
    Req.Free;
  end;
  if (Kind <> 'tts') and (Kind <> 'asr') then
  begin
    WriteJSON(AResp, 400, '{"error":"kind is tts or asr"}');
    Exit;
  end;
  Ok := WyomingOffers(Address, Kind, Names, Err);
  O := TJsonObject.Create;
  try
    O.PutBool('ok', Ok);
    O.PutStr('error', Err);
    A := TJsonArray.Create;
    for I := 0 to High(Names) do A.AddStr(Names[I]);
    O.PutArray('names', A);
    WriteJSON(AResp, 200, O.ToJSON);
  finally
    O.Free;
  end;
end;

procedure TGatewayServer.HandleTTSConfig(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
var
  Saved: TConfig;
  Req: TJsonObject;
  Engine, Key, SV, DV, RM, RVia: string;
  T: TTTSConfig;
  Chosen: Boolean;
begin
  try Req := TJsonObject.Parse(ReadRequestBody(ARequest)); except Req := nil; end;
  if Req = nil then begin WriteJSON(AResp, 400, '{"error":"the body is not a JSON object"}'); Exit; end;
  try
    Engine := LowerCase(Trim(Req.GetStr('engine', '')));
    if Engine = 'auto' then Engine := '';
    if (Engine <> '') and (Engine <> TTSEngineReplicate) and (Engine <> TTSEngineWindows) and
       (Engine <> TTSEngineSherpa) and (Engine <> TTSEngineWyoming) and (Engine <> TTSEngineGemini) and
       (Engine <> TTSEngineOpenAI) and (Engine <> TTSEngineBeeps) and (Engine <> TTSEngineDarian) and
       (Engine <> TTSEngineOff) then
    begin
      WriteJSON(AResp, 400, '{"error":"engine is one of: auto, replicate, gemini, openai, sherpa, wyoming, windows, darian, beeps, off"}');
      Exit;
    end;
    DV := LowerCase(Trim(Req.GetStr('darian_voice', '')));
    if (DV <> '') and (DarianPickVoice(DV) <> DV) then
    begin
      WriteJSON(AResp, 400, '{"error":"darian_voice is one of: clear, nano, pico"}');
      Exit;
    end;
    RM := LowerCase(Trim(Req.GetStr('replicate_model', '')));
    if (RM <> '') and (RM <> TTSReplicateQwen) then
    begin
      WriteJSON(AResp, 400, '{"error":"replicate_model is empty (MiniMax Speech) or qwen3-tts"}');
      Exit;
    end;
    RVia := LowerCase(Trim(Req.GetStr('replicate_via', '')));
    if RVia = 'auto' then RVia := '';
    if (RVia <> '') and (RVia <> 'key') and (RVia <> 'mcp') then
    begin
      WriteJSON(AResp, 400, '{"error":"replicate_via is one of: auto, key, mcp"}');
      Exit;
    end;
    SV := LowerCase(Trim(Req.GetStr('sherpa_voice', '')));
    if (SV <> '') and (SherpaVoiceItem(SV) = '') then
    begin
      WriteJSON(AResp, 400, '{"error":"there is no voice called \"' + JsonEscape(SV) + '\""}');
      Exit;
    end;
    (* The file as written, changed and saved (see LoadConfigAsWritten). *)
    Saved := LoadConfigAsWritten;
    try
      if Req.Has('engine') then Saved.TTS.Engine := Engine;
      if Req.Has('voice') then Saved.TTS.Voice := Trim(Req.GetStr('voice', ''));
      if Req.Has('windows_voice') then Saved.TTS.WindowsVoice := Trim(Req.GetStr('windows_voice', ''));
      if Req.Has('sherpa_voice') then Saved.TTS.SherpaVoice := SV;
      if Req.Has('darian_voice') then Saved.TTS.DarianVoice := DV;
      if Req.Has('wyoming') then Saved.TTS.Wyoming := Trim(Req.GetStr('wyoming', ''));
      if Req.Has('wyoming_voice') then Saved.TTS.WyomingVoice := Trim(Req.GetStr('wyoming_voice', ''));
      if Req.Has('replicate_model') then Saved.TTS.ReplicateModel := RM;
      if Req.Has('replicate_via') then Saved.TTS.ReplicateVia := RVia;
      if Req.Has('gemini_model') then Saved.TTS.GeminiModel := Trim(Req.GetStr('gemini_model', ''));
      if Req.Has('gemini_voice') then Saved.TTS.GeminiVoice := Trim(Req.GetStr('gemini_voice', ''));
      if Req.Has('openai_base_url') then Saved.TTS.OpenAIBaseURL := Trim(Req.GetStr('openai_base_url', ''));
      if Req.Has('openai_model') then Saved.TTS.OpenAIModel := Trim(Req.GetStr('openai_model', ''));
      if Req.Has('openai_voice') then Saved.TTS.OpenAIVoice := Trim(Req.GetStr('openai_voice', ''));
      if Req.Has('openai_api_key') then
      begin
        Key := Trim(Req.GetStr('openai_api_key', ''));
        if Key <> MaskedSecretPlaceholder then Saved.TTS.OpenAIAPIKey := Key;
      end;
      if Req.Has('replicate_api_key') then
      begin
        { the masked placeholder back means "keep what is there" }
        Key := Trim(Req.GetStr('replicate_api_key', ''));
        if Key <> MaskedSecretPlaceholder then Saved.TTS.ReplicateAPIKey := Key;
      end;
      (* Automatic is the Darian voice built in, and every other engine
         speaks only when it is chosen. A save that stays on Automatic but
         brings what one engine needs -- a new Replicate key, the MCP
         sign-in, a Replicate model or voice, a Wyoming server, a
         downloaded voice -- chooses that engine, so what was set up is
         what speaks. A request that names an engine, Automatic included,
         is taken as it says. *)
      Chosen := False;
      if (not Req.Has('engine')) and (Trim(Saved.TTS.Engine) = '') then
      begin
        Key := Trim(Req.GetStr('replicate_api_key', ''));
        if ((Key <> '') and (Key <> MaskedSecretPlaceholder)) or
           (Req.Has('replicate_via') and (RVia = 'mcp')) or (RM <> '') or
           (Trim(Req.GetStr('voice', '')) <> '') then
          Saved.TTS.Engine := TTSEngineReplicate
        else if Trim(Req.GetStr('wyoming', '')) <> '' then
          Saved.TTS.Engine := TTSEngineWyoming
        else if SV <> '' then
          Saved.TTS.Engine := TTSEngineSherpa;
        Chosen := Saved.TTS.Engine <> '';
      end;
      try
        SaveConfig(Saved);
      except
        on E: Exception do
        begin
          WriteJSON(AResp, 500, '{"error":"could not save config.json: ' + JsonEscape(E.Message) + '"}');
          Exit;
        end;
      end;
      { live: the next read-aloud uses it, no restart }
      FApplyLock.Acquire;
      try
        if Req.Has('engine') or Chosen then FCfg.TTS.Engine := Saved.TTS.Engine;
        if Req.Has('voice') then FCfg.TTS.Voice := Saved.TTS.Voice;
        if Req.Has('windows_voice') then FCfg.TTS.WindowsVoice := Saved.TTS.WindowsVoice;
        if Req.Has('sherpa_voice') then FCfg.TTS.SherpaVoice := Saved.TTS.SherpaVoice;
        if Req.Has('darian_voice') then FCfg.TTS.DarianVoice := Saved.TTS.DarianVoice;
        if Req.Has('wyoming') then FCfg.TTS.Wyoming := Saved.TTS.Wyoming;
        if Req.Has('wyoming_voice') then FCfg.TTS.WyomingVoice := Saved.TTS.WyomingVoice;
        if Req.Has('replicate_model') then FCfg.TTS.ReplicateModel := Saved.TTS.ReplicateModel;
        if Req.Has('replicate_via') then FCfg.TTS.ReplicateVia := Saved.TTS.ReplicateVia;
        if Req.Has('gemini_model') then FCfg.TTS.GeminiModel := Saved.TTS.GeminiModel;
        if Req.Has('gemini_voice') then FCfg.TTS.GeminiVoice := Saved.TTS.GeminiVoice;
        if Req.Has('openai_base_url') then FCfg.TTS.OpenAIBaseURL := Saved.TTS.OpenAIBaseURL;
        if Req.Has('openai_model') then FCfg.TTS.OpenAIModel := Saved.TTS.OpenAIModel;
        if Req.Has('openai_voice') then FCfg.TTS.OpenAIVoice := Saved.TTS.OpenAIVoice;
        if Req.Has('openai_api_key') and (Copy(Saved.TTS.OpenAIAPIKey, 1, 2) <> '${') then
          FCfg.TTS.OpenAIAPIKey := Saved.TTS.OpenAIAPIKey;
        if Req.Has('replicate_api_key') and
           (Copy(Saved.TTS.ReplicateAPIKey, 1, 2) <> '${') then
          FCfg.TTS.ReplicateAPIKey := Saved.TTS.ReplicateAPIKey;
        T := FCfg.TTS;
      finally
        FApplyLock.Release;
      end;
    finally
      Saved.Free;
    end;
  finally
    Req.Free;
  end;
  WriteJSON(AResp, 200, TTSStatusJSON(T, GetHome));
end;

procedure TGatewayServer.HandleOnboarding(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
var
  Saved: TConfig;
  Req, Root: TJsonObject;
  Body, By: string;
  Usable: Boolean;
begin
  if ARequest.Command = 'POST' then
  begin
    By := 'web';
    Body := ReadRequestBody(ARequest);
    if Trim(Body) <> '' then
    begin
      try Req := TJsonObject.Parse(Body); except Req := nil; end;
      if Req = nil then begin WriteJSON(AResp, 400, '{"error":"the body is not a JSON object"}'); Exit; end;
      try
        By := OnboardingClient(Req.GetStr('by', ''));
      finally
        Req.Free;
      end;
    end;
    (* The file as written, changed and saved: no profile values, no
       ${VAR} resolved into it (see LoadConfigAsWritten). *)
    Saved := LoadConfigAsWritten;
    try
      MarkOnboarded(Saved, By);
      try
        SaveConfig(Saved);
      except
        on E: Exception do
        begin
          WriteJSON(AResp, 500, '{"error":"could not save config.json: ' + JsonEscape(E.Message) + '"}');
          Exit;
        end;
      end;
    finally
      Saved.Free;
    end;
  end;
  { Done: from the file, so a `pasclaw onboard` run while the gateway runs
    counts. Usable: the providers this gateway has now (a provider saved
    from a client is swapped in at once). }
  Saved := LoadConfigAsWritten;
  try
    FApplyLock.Acquire;
    try
      Usable := ProviderUsableIn(FCfg);
    finally
      FApplyLock.Release;
    end;
    Root := TJsonObject.Create;
    try
      Root.PutBool('done', Saved.OnboardedAt <> '');
      Root.PutStr('done_at', Saved.OnboardedAt);
      Root.PutStr('by', Saved.OnboardedBy);
      Root.PutBool('usable', Usable);
      WriteJSON(AResp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
  finally
    Saved.Free;
  end;
end;

procedure TGatewayServer.HandleProfiles(AResp: TIdHTTPResponseInfo);
var
  Specs: TProfileSpecArray;
  Bodies: TProfileBodyArray;
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  Layers, Err, Home, Masked: string;
  i, j: Integer;
begin
  Home := GetHome;
  Specs := ListAvailableProfiles(Home);
  Root := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    for i := 0 to High(Specs) do
    begin
      Item := TJsonObject.Create;
      Item.PutStr('name', Specs[i].Name);
      Item.PutStr('description', Specs[i].Description);
      Item.PutBool('builtin', SameText(Specs[i].Source, 'builtin'));
      { Each layer with its secrets masked, as GET /v1/config masks them:
        a user's profile may carry a provider key, the gateway token or
        an MCP server's env. A layer that does not parse is left out
        rather than break the answer. }
      Layers := '';
      Err := '';
      if ResolveProfileBodies(Home, Specs[i].Name, Bodies, Err) then
        for j := 0 to High(Bodies) do
        begin
          Masked := MaskConfigSecretsJSON(Bodies[j]);
          if Masked = '' then Continue;
          if Layers <> '' then Layers := Layers + ',';
          Layers := Layers + Masked;
        end;
      Item.PutRaw('layers', '[' + Layers + ']');
      if Err <> '' then Item.PutStr('error', Err);
      Arr.AddObject(Item);
    end;
    Root.PutArray('profiles', Arr);
    Root.PutStr('active', FCfg.ProfileName);
    Root.PutStr('saved', ExtractProfileField(SavedConfigJSON('')));
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleMCPCatalog(AResp: TIdHTTPResponseInfo);
var
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  E: TMCPCatalogEntryArray;
  i: Integer;
begin
  { The bundled catalog only: offline and instant, the same on every
    machine. `pasclaw mcp catalog` and `mcp search` are the way to the
    pasclaw.dev hub. Nothing secret is in it -- env_var names the variable
    a token is read from, never its value. }
  E := KnownMCPServers;
  Root := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    for i := 0 to High(E) do
    begin
      Item := TJsonObject.Create;
      Item.PutStr('name', E[i].Name);
      Item.PutStr('description', E[i].Desc);
      if CatalogEntryIsStdio(E[i]) then
      begin
        Item.PutStr('transport', 'stdio');
        Item.PutStr('cmd', E[i].Cmd);
        Item.PutStr('args', E[i].CmdArgs);
      end
      else
      begin
        Item.PutStr('transport', 'http');
        Item.PutStr('cmd', E[i].URL);
        Item.PutStr('args', '');
      end;
      Item.PutStr ('env_var', E[i].EnvVar);
      Item.PutStr ('auth_format', E[i].AuthFmt);
      Item.PutBool('requires_oauth', E[i].RequiresOAuth);
      Item.PutStr ('docs', E[i].Docs);
      Arr.AddObject(Item);
    end;
    Root.PutArray('servers', Arr);
    Root.PutStr('source', 'built-in');
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleMCPDirectory(ARequest: TIdHTTPRequestInfo;
  AResp: TIdHTTPResponseInfo; const Doc: string);
var
  Refresh: Boolean;
  Status: Integer;
  Body: string;
begin
  { network calls (the registry), at most its timeouts: this request's
    thread waits, no other }
  Refresh := Trim(ARequest.Params.Values['refresh']) = '1';
  if Doc = '/v1/mcp/directory' then
  begin
    WriteJSON(AResp, 200, MCPDirectoryListJSON(Refresh));
    Exit;
  end;
  Body := MCPDirectoryEntryJSON(Copy(Doc, 19, MaxInt), Refresh, Status);
  WriteJSON(AResp, Status, Body);
end;

procedure TGatewayServer.HandleMCPRefreshTools(ARequest: TIdHTTPRequestInfo;
  AResp: TIdHTTPResponseInfo);
var
  Req: TJsonObject;
  Name, Err: string;
  S: TMCPServer;
  Ok: Boolean;
  Code: Integer;
begin
  Name := '';
  try Req := TJsonObject.Parse(ReadRequestBody(ARequest)); except Req := nil; end;
  if Req <> nil then
  try
    Name := Trim(Req.GetStr('name', ''));
  finally
    Req.Free;
  end;
  if (FRegistry = nil) or not FMCPLive then
  begin
    WriteJSON(AResp, 409, '{"error":"MCP servers are not connected by this gateway"}');
    Exit;
  end;
  Ok := False;
  Err := '';
  Code := 409;
  FMCPApplyLock.Acquire;
  try
    { The entry is read under the lock a config save applies under: a save
      that removed or turned the server off, applied before this, is not
      undone by restarting what was read before it. }
    if (Name = '') or not FindMCPEntry(Name, S) then
    begin
      Code := 404;
      Err := 'no MCP server named "' + Name + '"';
    end
    else if not S.Enabled then
      Err := '"' + Name + '" is turned off'
    { its tools are taken back until it lists them again: never under a
      turn that may be calling one }
    else if not TryHoldToolLoops then
      Err := 'a chat is running and may be using its tools: refresh when it ends'
    else
      try
        if MCPServerStarted(S.Name) then
          Ok := RestartMCPServer(S, FCfg, FRegistry)
        else
        begin
          { never started here (it failed at boot, or came from a file
            edit not applied yet): connect it, its cached list forgotten
            so the connect lists the tools afresh }
          { SysUtils' (on Windows the Windows unit's DeleteFile wants a PChar) }
          if FileExists(CachePath(S.Name)) then SysUtils.DeleteFile(CachePath(S.Name));
          Ok := ConnectMCPServerLive(S, FCfg, FRegistry);
        end;
        if not Ok then Err := 'it could not be started again';
      finally
        ReleaseToolLoops;
      end;
  finally
    FMCPApplyLock.Release;
  end;
  if not Ok then
  begin
    WriteJSON(AResp, Code, '{"error":"' + JsonEscape(Err) + '"}');
    Exit;
  end;
  LogInfo('gateway: mcp[%s] tools refreshed on request -- listing them afresh', [S.Name]);
  WriteJSON(AResp, 200, '{"refreshing":true,"name":"' + JsonEscape(S.Name) + '"}');
end;

procedure TGatewayServer.ApplyMCPServers(NewCfg, OldCfg: TConfig;
                                         out NowJSON, LaterJSON, StoppedJSON: string);
var
  Live: TMCPServerStatusArray;
  i, j: Integer;
  Found, CanApply: Boolean;
  Name: string;

  { Did this save change the entry? Only a change is reported as waiting
    for a restart: a server that was already waiting is not news. }
  function Changed(const S: TMCPServer): Boolean;
  var
    k: Integer;
  begin
    Result := True;
    if OldCfg = nil then Exit;
    for k := 0 to High(OldCfg.MCPServers) do
      if SameText(OldCfg.MCPServers[k].Name, S.Name) then
        Exit((OldCfg.MCPServers[k].Enabled <> S.Enabled) or
             (MCPServerSpec(OldCfg.MCPServers[k]) <> MCPServerSpec(S)));
  end;

  function WasSaved(const Name: string): Boolean;
  var
    k: Integer;
  begin
    Result := OldCfg = nil;
    if OldCfg <> nil then
      for k := 0 to High(OldCfg.MCPServers) do
        if SameText(OldCfg.MCPServers[k].Name, Name) then Exit(True);
  end;

  procedure AddTo(var L: string; const Name: string);
  begin
    if L <> '' then L := L + ',';
    L := L + '"' + JsonEscape(Name) + '"';
  end;

begin
  NowJSON := '';
  LaterJSON := '';
  StoppedJSON := '';
  CanApply := FMCPLive and (FRegistry <> nil);
  FMCPApplyLock.Acquire;
  try
    Live := MCPServerStatuses;
    for i := 0 to High(NewCfg.MCPServers) do
    begin
      Name := NewCfg.MCPServers[i].Name;
      Found := False;
      for j := 0 to High(Live) do
        if SameText(Live[j].Name, Name) then
        begin
          Found := True;
          if not NewCfg.MCPServers[i].Enabled then
          begin
            { Turned off: stopped now, its tools taken back. A call
              already running finishes on the old client. }
            if CanApply then
            begin
              if StopMCPServer(Name, FRegistry) then AddTo(StoppedJSON, Name);
            end
            else if Changed(NewCfg.MCPServers[i]) then
              AddTo(LaterJSON, Name);
          end
          else if Live[j].Spec <> MCPServerSpec(NewCfg.MCPServers[i]) then
          begin
            { Another command, URL, arguments, environment or code mode:
              started again with them, its tools listed afresh. }
            if CanApply and RestartMCPServer(NewCfg.MCPServers[i], NewCfg, FRegistry) then
            begin
              LogInfo('gateway: mcp[%s] changed in the config -- starting again', [Name]);
              AddTo(NowJSON, Name);
            end
            else if Changed(NewCfg.MCPServers[i]) then
              AddTo(LaterJSON, Name);
          end;
          Break;
        end;
      if Found or (not NewCfg.MCPServers[i].Enabled) then Continue;
      { Added, or turned on: start it now, the same way the boot did. }
      if CanApply and ConnectMCPServerLive(NewCfg.MCPServers[i], NewCfg, FRegistry) then
      begin
        LogInfo('gateway: mcp[%s] added in the config -- connecting', [Name]);
        AddTo(NowJSON, Name);
      end
      else if Changed(NewCfg.MCPServers[i]) then
        AddTo(LaterJSON, Name);
    end;
    { a server added now may want a sign-in: the agent's way to one }
    if FMCPLive then EnsureSignInTool(NewCfg);
    { Taken out of the config while it runs: stopped, tools and all. }
    for j := 0 to High(Live) do
    begin
      Found := False;
      for i := 0 to High(NewCfg.MCPServers) do
        if SameText(Live[j].Name, NewCfg.MCPServers[i].Name) then begin Found := True; Break; end;
      if Found then Continue;
      if CanApply then
      begin
        if StopMCPServer(Live[j].Name, FRegistry) then AddTo(StoppedJSON, Live[j].Name);
      end
      else if WasSaved(Live[j].Name) then
        AddTo(LaterJSON, Live[j].Name);
    end;
  finally
    FMCPApplyLock.Release;
  end;
  NowJSON := '[' + NowJSON + ']';
  LaterJSON := '[' + LaterJSON + ']';
  StoppedJSON := '[' + StoppedJSON + ']';
end;

function TGatewayServer.HandleDesktop(ARequest: TIdHTTPRequestInfo;
  AResp: TIdHTTPResponseInfo; const Doc: string): Boolean;
{ Bridge between Indy and the transport-agnostic desktop router. Reads the
  request body, calls DesktopRoute, then either streams the resolved file or
  writes the JSON it produced. }
var
  Resp: TDesktopResponse;
  Body: string;
  Bytes: TBytes;
  Strm: TFileStream;
  Lines: TStringList;
  i: Integer;
begin
  Result := False;
  if not IsDesktopPath(Doc) then Exit;

  Body := '';
  if ARequest.PostStream <> nil then
  begin
    ARequest.PostStream.Position := 0;
    SetLength(Bytes, ARequest.PostStream.Size);
    if ARequest.PostStream.Size > 0 then
      ARequest.PostStream.ReadBuffer(Bytes[0], ARequest.PostStream.Size);
    Body := TEncoding.UTF8.GetString(Bytes);
  end;
  { Indy only leaves a PostStream when the content type is one it does not
    parse. A body sent as application/x-www-form-urlencoded -- which is what
    curl and a bare fetch() default to -- has already been consumed into
    UnparsedParams, so read it back from there rather than 400ing on a
    request whose body plainly arrived. }
  if (Trim(Body) = '') and (ARequest.UnparsedParams <> '') then
    Body := ARequest.UnparsedParams;

  if not DesktopRoute(ARequest.Command, Doc, ARequest.QueryParams, Body, Resp,
                      ARequest.RawHeaders.Values['Host']) then
    Exit;
  Result := True;

  { Route-supplied headers (CSP, nosniff) ride along on file responses. }
  if Resp.Headers <> '' then
  begin
    Lines := TStringList.Create;
    try
      Lines.Text := Resp.Headers;
      for i := 0 to Lines.Count - 1 do
        if Pos(':', Lines[i]) > 1 then
          AResp.CustomHeaders.AddValue(
            Trim(Copy(Lines[i], 1, Pos(':', Lines[i]) - 1)),
            Trim(Copy(Lines[i], Pos(':', Lines[i]) + 1, MaxInt)));
    finally
      Lines.Free;
    end;
  end;

  if Resp.FilePath <> '' then
  begin
    { Stream from disk -- app assets and rendered pages can be large, and
      re-encoding them through a string would corrupt binary types. Indy
      frees the stream it is handed. }
    try
      Strm := TFileStream.Create(Resp.FilePath, fmOpenRead or fmShareDenyWrite);
    except
      WriteJSON(AResp, 404, '{"error":"not found"}');
      Exit;
    end;
    AResp.ResponseNo     := Resp.Status;
    AResp.ContentType    := Resp.ContentType;
    AResp.ContentStream  := Strm;
    AResp.FreeContentStream := True;
    Exit;
  end;

  AResp.ResponseNo  := Resp.Status;
  AResp.ContentType := Resp.ContentType;
  AResp.CharSet     := 'utf-8';
  WriteBodyStream(AResp, Resp.Body);
end;

procedure TGatewayServer.HandleCronList(AResp: TIdHTTPResponseInfo);
var
  Root: TJsonObject;
  Arr: TJsonArray;
  Item: TJsonObject;
  State: TCronState;
  Fired: Int64;
  i: Integer;
begin
  { last_fired: the slot the scheduler last handled, from its state file
    (read-only -- the scheduler thread owns the file). It stores the
    slot's local wall-clock time in unix form; send a true unix time, or
    null for a job that has not fired. }
  State := TCronState.Create(DefaultCronStatePath);
  Root := TJsonObject.Create;
  try
    State.Peek;
    Arr := TJsonArray.Create;
    for i := 0 to High(FCfg.Crons) do
    begin
      Item := TJsonObject.Create;
      Item.PutStr ('id',             FCfg.Crons[i].Id);
      Item.PutStr ('spec',           FCfg.Crons[i].Spec);
      Item.PutStr ('skill',          FCfg.Crons[i].Skill);
      Item.PutStr ('args',           FCfg.Crons[i].Args);
      Item.PutBool('enabled',        FCfg.Crons[i].Enabled);
      Item.PutStr ('channel_kind',   FCfg.Crons[i].ChannelKind);
      { A webhook URL carries its own credential: masked, as /v1/config
        masks it. Nothing reads the real one from here. }
      if FCfg.Crons[i].ChannelTarget <> '' then
        Item.PutStr('channel_target', MaskedSecretPlaceholder)
      else
        Item.PutStr('channel_target', '');
      Fired := State.GetLastFired(FCfg.Crons[i].Id);
      if Fired > 0 then
        Item.PutInt('last_fired', DateTimeToUnix(UnixToDateTime(Fired), False))
      else
        Item.PutRaw('last_fired', 'null');
      Arr.AddObject(Item);
    end;
    Root.PutArray('entries', Arr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
    State.Free;
  end;
end;

procedure TGatewayServer.HandleBackground(const Doc: string;
                                          ARequest: TIdHTTPRequestInfo;
                                          AResp: TIdHTTPResponseInfo);
var
  Body, JSON: string;
  Status: Integer;
begin
  Body := '';
  if ARequest.Command = 'POST' then Body := ReadRequestBody(ARequest);
  if HandleBackgroundRoute(ARequest.Command, Doc, Body, Status, JSON) then
    WriteJSON(AResp, Status, JSON)
  else
    WriteJSON(AResp, 404, '{"error":"not found"}');
end;

function SkillRemovableId(const Spec: TSkillSpec): string;
{ The on-disk basename DELETE /v1/skills/<id> targets. It is NOT the
  frontmatter name: GitHub installs land under their repo/subpath segment,
  which can differ from the SKILL.md `name:`. RemoveSkillFiles deletes
  workspace/skills/<id>/ (SKILL.md skills) or <id>.json (legacy skills),
  so derive <id> from the directory segment, or the file stem for .json. }
begin
  if HasSuffix(LowerCase(Spec.Source), '.json') then
    Result := ChangeFileExt(ExtractFileName(Spec.Source), '')
  else
    Result := ExtractFileName(ExcludeTrailingPathDelimiter(Spec.Dir));
end;

procedure TGatewayServer.HandleSkillsList(AResp: TIdHTTPResponseInfo);
var
  Root: TJsonObject;
  Arr: TJsonArray;
  Item, ProvObj: TJsonObject;
  Skills: TSkillSpecArray;
  Prov: TSkillProvenance;
  Ver: TSkillVerifyResult;
  ProvErr: string;
  i: Integer;
begin
  Root := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    Skills := LoadSkillManifests(GetHome);
    for i := 0 to High(Skills) do
    begin
      Item := TJsonObject.Create;
      Item.PutStr('name',        Skills[i].Name);
      Item.PutStr('id',          SkillRemovableId(Skills[i]));
      Item.PutStr('description', Skills[i].Description);
      Item.PutStr('kind',        Skills[i].Kind);
      Item.PutStr('path',        Skills[i].Source);
      Item.PutStr('dir',         Skills[i].Dir);
      { Where a skill came from and whether its files still match, when an
        install recorded it (.provenance.json, see PasClaw.Skills.
        Provenance). Absent for skills with no record: installed by hand,
        from GitHub, or before records existed. Legacy .json skills sit in
        the skills root itself, which has no record of its own. }
      if not HasSuffix(LowerCase(Skills[i].Source), '.json') then
      begin
        Ver := VerifySkill(Skills[i].Dir);
        if Ver.Status <> svNoRecord then
          Item.PutStr('integrity', LowerCase(VerifyStatusText(Ver.Status)));
        if ReadProvenance(Skills[i].Dir, Prov, ProvErr) then
        begin
          ProvObj := TJsonObject.Create;
          ProvObj.PutStr('source',         Prov.Source);
          ProvObj.PutStr('slug',           Prov.Slug);
          ProvObj.PutStr('version',        Prov.Version);
          ProvObj.PutStr('installed_at',   Prov.InstalledAt);
          ProvObj.PutStr('archive_sha256', Prov.ArchiveSha256);
          Item.PutObject('provenance', ProvObj);
        end;
      end;
      Arr.AddObject(Item);
    end;
    Root.PutArray('skills', Arr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleSkillsPending(AResp: TIdHTTPResponseInfo);
var
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  Pend: TPendingSkillArray;
  i: Integer;
  Content, Err: string;
begin
  Root := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    Pend := ListPending(GetHome);
    for i := 0 to High(Pend) do
    begin
      Item := TJsonObject.Create;
      Item.PutStr('id',      Pend[i].Id);
      Item.PutStr('action',  Pend[i].Action);
      Item.PutStr('name',    Pend[i].Name);
      Item.PutStr('created', Pend[i].Created);
      { Inline the proposed SKILL.md so the web UI can show a preview
        without a second round-trip. }
      if ReadPending(GetHome, Pend[i].Id, Content, Err) then
        Item.PutStr('content', Content)
      else
        Item.PutStr('content', '');
      Arr.AddObject(Item);
    end;
    Root.PutArray('pending', Arr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleSkillPendingAction(const Approve: Boolean;
                                                  ARequest: TIdHTTPRequestInfo;
                                                  AResp: TIdHTTPResponseInfo);
var
  Body, Id, Err: string;
  O: TJsonObject;
  Ok: Boolean;
begin
  Body := ReadRequestBody(ARequest);
  Id := '';
  if Body <> '' then
  begin
    O := TJsonObject.Parse(Body);
    if O <> nil then
    try
      Id := Trim(O.GetStr('id', ''));
    finally
      O.Free;
    end;
  end;
  if Id = '' then
  begin
    WriteJSON(AResp, 400, '{"error":"missing id"}');
    Exit;
  end;
  if Approve then Ok := ApprovePending(GetHome, Id, FCfg, Err)
  else            Ok := RejectPending(GetHome, Id, Err);
  if Ok then
    WriteJSON(AResp, 200, '{"status":"ok","id":"' + JsonEscape(Id) + '"}')
  else
    WriteJSON(AResp, 400, '{"error":"' + JsonEscape(Err) + '"}');
end;

procedure TGatewayServer.HandleSteer(ARequest: TIdHTTPRequestInfo;
                                     AResp: TIdHTTPResponseInfo);
var
  Body, Sess, Text: string;
  Req: TJsonObject;
begin
  Sess := ReqSessionId(ARequest);
  Body := ReadRequestBody(ARequest);
  Text := '';
  if Trim(Body) <> '' then
  begin
    { Guard Parse: a malformed body must fall through to the 400s below, not
      raise and become a 500. }
    try Req := TJsonObject.Parse(Body); except Req := nil; end;
    if Req <> nil then
    try
      Text := Req.GetStr('text', '');
      if Sess = '' then Sess := Trim(Req.GetStr('session', ''));
    finally
      Req.Free;
    end;
  end;
  if IsSubagentSessionId(Sess) then
  begin
    WriteJSON(AResp, 400, '{"error":"bad session id"}');
    Exit;
  end;
  if Sess = '' then
  begin
    WriteJSON(AResp, 400,
      '{"error":"steer needs a session (X-PasClaw-Session header or \"session\" field)"}');
    Exit;
  end;
  if Trim(Text) = '' then
  begin
    WriteJSON(AResp, 400, '{"error":"steer needs non-empty \"text\""}');
    Exit;
  end;
  { Push into the running turn's steering queue. The tool loop drains it at the
    next iteration top and folds it in as "[user steering]: ..."; harmless (just
    queues) if no turn is currently running for this session. }
  PushSteering(Sess, Text);
  LogDebug('gateway: /v1/steer queued for session %s (%d pending)',
           [Sess, PendingSteeringCount(Sess)]);
  WriteJSON(AResp, 200, Format('{"ok":true,"pending":%d}', [PendingSteeringCount(Sess)]));
end;

procedure TGatewayServer.HandleSkillInstall(ARequest: TIdHTTPRequestInfo;
                                            AResp: TIdHTTPResponseInfo);
var
  Body, Target, Name, Err, DestRoot: string;
  Req, Root: TJsonObject;
begin
  Body := ReadRequestBody(ARequest);
  Target := '';
  if Trim(Body) <> '' then
  begin
    Req := TJsonObject.Parse(Body);
    if Req <> nil then
    try
      Target := Trim(Req.GetStr('target', ''));
    finally
      Req.Free;
    end;
  end;
  if Target = '' then
  begin
    WriteJSON(AResp, 400, '{"error":"missing field: target"}');
    Exit;
  end;
  DestRoot := JoinPath(GetHome, ActiveWorkspaceName + '/skills');
  if not InstallSkillTarget(Target, DestRoot, Name, Err) then
  begin
    WriteJSON(AResp, 502, '{"error":"' + JsonEscape(Err) + '"}');
    Exit;
  end;
  LogInfo('gateway: installed skill %s via /v1/skills', [Name]);
  Root := TJsonObject.Create;
  try
    Root.PutStr('installed', Name);
    Root.PutStr('note', 'installed -- restart pasclaw to load it into the tool registry');
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleSkillSearch(ARequest: TIdHTTPRequestInfo;
                                           AResp: TIdHTTPResponseInfo);
var
  Query, ErrP, ErrC: string;
  Limit, i: Integer;
  PRes: TPasClawHubResultArray;
  CRes: TClawHubResultArray;
  OkP, OkC: Boolean;
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  Seen: TStringList;

  procedure AddResult(const Slug, Display, Summary, Version, Source: string;
                      Score: Double);
  begin
    { Dedupe across the two registries; pasclaw.dev is added first so it
      wins, matching the bare-slug install precedence. Enforce the total
      Limit on the MERGED set -- forwarding Limit to each backend and
      concatenating would otherwise return up to 2x Limit. pasclaw.dev
      fills the budget first, ClawHub takes whatever slots remain. }
    if (Slug = '') or (Arr.Count >= Limit) or (Seen.IndexOf(LowerCase(Slug)) >= 0) then Exit;
    Seen.Add(LowerCase(Slug));
    Item := TJsonObject.Create;
    Item.PutStr  ('slug',         Slug);
    Item.PutStr  ('display_name', Display);
    Item.PutStr  ('summary',      Summary);
    Item.PutStr  ('version',      Version);
    Item.PutFloat('score',        Score);
    Item.PutStr  ('source',       Source);  { 'hub' (pasclaw.dev) | 'clawhub' }
    Arr.AddObject(Item);
  end;

begin
  Query := Trim(ARequest.Params.Values['q']);
  if Query = '' then
  begin
    WriteJSON(AResp, 400, '{"error":"missing query parameter: q"}');
    Exit;
  end;
  Limit := StrToIntDef(ARequest.Params.Values['limit'], 20);
  if Limit <= 0 then Limit := 20;
  if Limit > 50 then Limit := 50;

  { Search both registries the install path knows (pasclaw.dev first, then
    ClawHub). Each runs its own HTTP with its own timeout; one failing
    doesn't sink the other -- only a total miss is an error. }
  OkP := SearchPasClawHub(Query, Limit, PRes, ErrP);
  OkC := SearchClawHub   (Query, Limit, CRes, ErrC);

  if (not OkP) and (not OkC) then
  begin
    WriteJSON(AResp, 502, '{"error":"' +
      JsonEscape('skill catalog search failed: ' + ErrP + ' / ' + ErrC) + '"}');
    Exit;
  end;

  Seen := TStringList.Create;
  Root := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    if OkP then
      for i := 0 to High(PRes) do
        AddResult(PRes[i].Slug, PRes[i].DisplayName, PRes[i].Summary,
                  PRes[i].Version, 'hub', PRes[i].Score);
    if OkC then
      for i := 0 to High(CRes) do
        AddResult(CRes[i].Slug, CRes[i].DisplayName, CRes[i].Summary,
                  CRes[i].Version, 'clawhub', CRes[i].Score);
    Root.PutArray('results', Arr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
    Seen.Free;
  end;
end;

{ A safe leaf filename for an uploaded KB document: no path separators,
  no '..', a small allow-list of characters. The handler also runs the
  value through ExtractFileName first, so this is belt-and-suspenders
  against traversal out of workspace/kb-files. }
function IsSafeKBName(const Name: string): Boolean;
var
  i: Integer;
begin
  Result := False;
  if (Name = '') or (Length(Name) > 200) then Exit;
  if (Name = '.') or (Name = '..') or (Pos('..', Name) > 0) then Exit;
  for i := 1 to Length(Name) do
    if not CharInSet(Name[i], ['A'..'Z','a'..'z','0'..'9','.','-','_',' ','(',')']) then Exit;
  Result := True;
end;

procedure TGatewayServer.HandleWorkspaceExport(AResp: TIdHTTPResponseInfo);
{ Pack workspace/ into a zip and stream it as a download. Scoped to
  workspace/ (not the whole home) so config.json / oauth tokens never
  ship. The temp zip is written at the home ROOT (outside workspace) so
  PackDirToZip doesn't try to include the file it's still writing. }
const
  ExcludeFromZip: array[0..3] of string =
    ('.git', '.DS_Store', 'Thumbs.db', 'kb.db-journal');
var
  WsDir, ZipPath, Err: string;
  Strm: TMemoryStream;
  FS: TFileStream;
begin
  WsDir := JoinPath(GetHome, ActiveWorkspaceName);
  if not DirectoryExists(WsDir) then
  begin
    WriteJSON(AResp, 404, '{"error":"no workspace directory yet"}');
    Exit;
  end;
  ZipPath := JoinPath(GetHome,
    'workspace-export-' + FormatDateTime('yyyymmdd-hhnnss', Now) + '.zip');
  { Store entries under a top-level "workspace/" dir so the zip matches
    `pasclaw build`'s whole-home layout -- a web-exported workspace.zip
    then drops straight into `pasclaw build --workspace-in`. }
  if not PackDirToZip(WsDir, ZipPath, ExcludeFromZip, Err, 'workspace') then
  begin
    WriteJSON(AResp, 500, '{"error":"' + JsonEscape('export failed: ' + Err) + '"}');
    Exit;
  end;
  Strm := TMemoryStream.Create;
  try
    try
      FS := TFileStream.Create(ZipPath, fmOpenRead or fmShareDenyWrite);
      try
        if FS.Size > 0 then Strm.CopyFrom(FS, FS.Size);
      finally
        FS.Free;
      end;
    except
      on E: Exception do
      begin
        SysUtils.DeleteFile(ZipPath);
        Strm.Free;
        WriteJSON(AResp, 500, '{"error":"' + JsonEscape(E.Message) + '"}');
        Exit;
      end;
    end;
  finally
    SysUtils.DeleteFile(ZipPath);   { bytes are in memory now; drop the temp file }
  end;
  Strm.Position := 0;
  AResp.ResponseNo  := 200;
  AResp.ContentType := 'application/zip';
  AResp.CustomHeaders.AddValue('Content-Disposition', 'attachment; filename="workspace.zip"');
  AResp.ContentStream     := Strm;
  AResp.FreeContentStream := True;
  AResp.ContentLength     := Strm.Size;
  LogInfo('gateway: workspace export -> %d bytes', [Strm.Size]);
end;

{ Recursive delete of a directory tree. Used to clean the import staging
  area; portable across FPC/Delphi (no fileutil / IOUtils dependency). }
procedure WsDeleteTree(const Dir: string);
var
  SR: TSearchRec;
  P: string;
begin
  if not DirectoryExists(Dir) then Exit;
  if FindFirst(IncludeTrailingPathDelimiter(Dir) + '*',
               faAnyFile or faDirectory, SR) = 0 then
  try
    repeat
      if (SR.Name = '.') or (SR.Name = '..') then Continue;
      P := IncludeTrailingPathDelimiter(Dir) + SR.Name;
      if (SR.Attr and faDirectory) <> 0 then WsDeleteTree(P)
      else SysUtils.DeleteFile(P);
    until FindNext(SR) <> 0;
  finally
    SysUtils.FindClose(SR);
  end;
  RemoveDir(Dir);
end;

{ Recursive merge-copy SrcDir -> DstDir. Files overwrite their
  counterparts; existing files DstDir has that SrcDir lacks are kept
  (overlay semantics). Returns False with Err set on the first failure. }
function WsMergeTree(const SrcDir, DstDir: string; out Err: string): Boolean;
var
  SR: TSearchRec;
  S, D: string;
  FSrc, FDst: TFileStream;
begin
  Result := False; Err := '';
  if not ForceDirectories(DstDir) then
  begin Err := 'cannot create ' + DstDir; Exit; end;
  if FindFirst(IncludeTrailingPathDelimiter(SrcDir) + '*',
               faAnyFile or faDirectory, SR) = 0 then
  try
    repeat
      if (SR.Name = '.') or (SR.Name = '..') then Continue;
      S := IncludeTrailingPathDelimiter(SrcDir) + SR.Name;
      D := IncludeTrailingPathDelimiter(DstDir) + SR.Name;
      if (SR.Attr and faDirectory) <> 0 then
      begin
        if not WsMergeTree(S, D, Err) then Exit;
      end
      else
      try
        FSrc := TFileStream.Create(S, fmOpenRead or fmShareDenyWrite);
        try
          FDst := TFileStream.Create(D, fmCreate);
          try
            if FSrc.Size > 0 then FDst.CopyFrom(FSrc, FSrc.Size);
          finally FDst.Free; end;
        finally FSrc.Free; end;
      except
        on E: Exception do begin Err := 'copy ' + SR.Name + ': ' + E.Message; Exit; end;
      end;
    until FindNext(SR) <> 0;
  finally
    SysUtils.FindClose(SR);
  end;
  Result := True;
end;

procedure TGatewayServer.HandleWorkspaceImport(ARequest: TIdHTTPRequestInfo;
                                               AResp: TIdHTTPResponseInfo);
{ Accept a raw application/zip body and overlay its workspace/ contents
  onto $PASCLAW_HOME/workspace.

  The canonical zip carries a top-level "workspace/" dir (what our export
  emits and what `pasclaw build` packs), so we can't just unzip into
  workspace/ -- that would nest workspace/workspace/. Instead we extract
  to a staging dir at the home root, then merge ONLY staging/workspace ->
  home/workspace. Two payoffs:
    * A full `pasclaw build` zip (which also has sessions/, config.json,
      etc. at the root) imports cleanly -- we take only its workspace/,
      so a stray config.json in the upload can NEVER overwrite the running
      server's secrets.
    * A "bare" zip (files at the root, no workspace/ dir) still works: we
      fall back to merging the whole staging tree.
  ExtractZipToDir zip-slip-validates every entry before writing, and the
  staging dir is deleted regardless of outcome. }
const
  ImportZipCap = Int64(512) * 1024 * 1024;   { 512 MB -- generous; body is buffered }
var
  WsDir, StageDir, SrcWs, ZipPath, Stamp, Err: string;
  FS: TFileStream;
  Size: Int64;
begin
  if ARequest.PostStream = nil then
  begin
    WriteJSON(AResp, 400, '{"error":"missing zip body"}');
    Exit;
  end;
  Size := ARequest.PostStream.Size;
  if Size = 0 then
  begin
    WriteJSON(AResp, 400, '{"error":"empty zip body"}');
    Exit;
  end;
  if Size > ImportZipCap then
  begin
    WriteJSON(AResp, 413, '{"error":"workspace zip too large (max 512 MB)"}');
    Exit;
  end;

  Stamp    := FormatDateTime('yyyymmdd-hhnnss', Now);
  WsDir    := JoinPath(GetHome, ActiveWorkspaceName);
  ZipPath  := JoinPath(GetHome, 'workspace-import-' + Stamp + '.zip');
  StageDir := JoinPath(GetHome, 'workspace-import-stage-' + Stamp);
  try
    try
      FS := TFileStream.Create(ZipPath, fmCreate);
      try
        ARequest.PostStream.Position := 0;
        FS.CopyFrom(ARequest.PostStream, Size);
      finally
        FS.Free;
      end;
    except
      on E: Exception do
      begin
        WriteJSON(AResp, 500, '{"error":"' + JsonEscape('save upload: ' + E.Message) + '"}');
        Exit;
      end;
    end;

    if not ExtractZipToDir(ZipPath, StageDir, Err) then
    begin
      WriteJSON(AResp, 400, '{"error":"' + JsonEscape('import failed: ' + Err) + '"}');
      Exit;
    end;

    { Prefer staging/workspace (canonical / build layout); fall back to the
      whole staging tree for a bare zip with files at the root. }
    SrcWs := JoinPath(StageDir, 'workspace');
    if not DirectoryExists(SrcWs) then SrcWs := StageDir;

    if not WsMergeTree(SrcWs, WsDir, Err) then
    begin
      WriteJSON(AResp, 500, '{"error":"' + JsonEscape('import failed: ' + Err) + '"}');
      Exit;
    end;
  finally
    SysUtils.DeleteFile(ZipPath);
    WsDeleteTree(StageDir);
  end;

  LogInfo('gateway: workspace import <- %d bytes', [Size]);
  WriteJSON(AResp, 200,
    '{"imported":true,"bytes":' + IntToStr(Size) +
    ',"note":"workspace updated; restart serve/gateway to pick up new skills/config"}');
end;

procedure TGatewayServer.HandleCodeLangs(AResp: TIdHTTPResponseInfo);
begin
  WriteJSON(AResp, 200, CodeLangStatusJSON);
end;

procedure TGatewayServer.HandleDoctor(AResp: TIdHTTPResponseInfo);
var
  Cfg: TConfig;
  Prof: string;
  Checks: TDoctorChecks;
begin
  (* The configuration as it stands on disk now, resolved the way this
     gateway resolves its own -- its profile's layers, ${VAR} markers --
     as `pasclaw doctor` does with LoadConfig, not the file alone: a
     profile that supplies the providers would otherwise read as a broken
     config. Not this process's startup snapshot, and without LoadConfig's
     process-global side effects. *)
  FApplyLock.Acquire;
  try
    Prof := FCfg.ProfileName;
  finally
    FApplyLock.Release;
  end;
  Cfg := LoadConfigNoGlobals(Prof);
  try
    Checks := RunDoctorChecks(Cfg);
  finally
    Cfg.Free;
  end;
  WriteJSON(AResp, 200, DoctorReportJSON(Checks));
end;

function BackupInfoJSON(const B: TBackupInfo): TJsonObject;
begin
  Result := TJsonObject.Create;
  Result.PutStr('name', B.Name);
  Result.PutInt('size', B.Size);
  Result.PutStr('taken_at', FormatDateTime('yyyy-mm-dd"T"hh:nn:ss', B.When));
  Result.PutStr('secrets', BackupSecretsName(B.Secrets));
end;

function StringsJSON(const A: array of string): TJsonArray;
var
  i: Integer;
begin
  Result := TJsonArray.Create;
  for i := 0 to High(A) do Result.AddStr(A[i]);
end;

procedure TGatewayServer.HandleBackups(const Doc: string; ARequest: TIdHTTPRequestInfo;
                                       AResp: TIdHTTPResponseInfo);
const
  UploadCap = Int64(512) * 1024 * 1024;   { as /v1/workspace/import }
var
  Cfg: TConfig;
  Dir, Rest, Name, Path, Body, Err, Note: string;
  Act: string;
  Root, Item, Policy: TJsonObject;
  Arr: TJsonArray;
  List: TArray<TBackupInfo>;
  BRes: TBackupResult;
  RRes: TRestoreResult;
  TurnsHeld: TArray<TCriticalSection>;
  RestoreOk: Boolean;
  WithSecrets, Force: Boolean;
  i, p: Integer;
  FS: TFileStream;
  Size: Int64;
  Magic: array[0..1] of Byte;
  W: TDateTime;

  procedure Busy;
  begin
    WriteJSON(AResp, 409, '{"error":"another backup or restore is running; try again when it finishes"}');
  end;

begin
  { The policy as config.json says now, so a change saved in Settings
    applies to the next "Back up now" without a restart. }
  Cfg := LoadConfigAsWritten;
  try
    Dir := ResolveBackupDir(GetHome, Cfg.Backup.Dir);
    Rest := Copy(Doc, Length('/v1/backups') + 1, MaxInt);
    if (Rest <> '') and (Rest[1] = '/') then Delete(Rest, 1, 1);

    { ---- GET /v1/backups ---- }
    if (Rest = '') and (ARequest.Command = 'GET') then
    begin
      List := ListBackupArchives(Dir);
      Root := TJsonObject.Create;
      try
        Root.PutStr('dir', Dir);
        Policy := TJsonObject.Create;
        Policy.PutInt('keep_daily', Cfg.Backup.KeepDaily);
        Policy.PutInt('keep_weekly', Cfg.Backup.KeepWeekly);
        Policy.PutInt('keep_monthly', Cfg.Backup.KeepMonthly);
        Policy.PutBool('include_secrets', Cfg.Backup.IncludeSecrets);
        Root.PutObject('policy', Policy);
        Root.PutStr('workspace', ActiveWorkspaceName);
        Arr := TJsonArray.Create;
        for i := 0 to High(List) do
        begin
          Item := BackupInfoJSON(List[i]);
          Arr.AddObject(Item);
        end;
        Root.PutArray('backups', Arr);
        WriteJSON(AResp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
      Exit;
    end;

    (* ---- POST /v1/backups  {"include_secrets":bool} ---- *)
    if (Rest = '') and (ARequest.Command = 'POST') then
    begin
      WithSecrets := Cfg.Backup.IncludeSecrets;
      Body := ReadRequestBody(ARequest);
      if Trim(Body) <> '' then
        try
          Item := TJsonObject.Parse(Body);
          try
            if Item.Has('include_secrets') then
              WithSecrets := Item.GetBool('include_secrets', WithSecrets);
          finally
            Item.Free;
          end;
        except
          WriteJSON(AResp, 400, '{"error":"body is not a JSON object"}');
          Exit;
        end;
      if not FBackupLock.TryEnter then begin Busy; Exit; end;
      try
        if not RunBackup(GetHome, ActiveWorkspaceName, Dir, FormatBuildInfo,
                         Cfg.Backup.KeepDaily, Cfg.Backup.KeepWeekly, Cfg.Backup.KeepMonthly,
                         WithSecrets, BRes, Err) then
        begin
          WriteJSON(AResp, 500, '{"error":"' + JsonEscape('backup failed: ' + Err) + '"}');
          Exit;
        end;
      finally
        FBackupLock.Release;
      end;
      LogInfo('gateway: backup -> %s (%d files)', [BRes.ZipPath, BRes.Files]);
      Root := TJsonObject.Create;
      try
        Root.PutStr('name', ExtractFileName(BRes.ZipPath));
        Root.PutStr('path', BRes.ZipPath);
        Root.PutInt('files', BRes.Files);
        Root.PutBool('with_secrets', BRes.WithSecrets);
        Arr := StringsJSON(BRes.Pruned);   Root.PutArray('pruned', Arr);
        Arr := StringsJSON(BRes.Redacted); Root.PutArray('redacted', Arr);
        WriteJSON(AResp, 201, Root.ToJSON);
      finally
        Root.Free;
      end;
      Exit;
    end;

    { ---- POST /v1/backups/upload[?name=...] (raw zip body) ---- }
    if (Rest = 'upload') and (ARequest.Command = 'POST') then
    begin
      if ARequest.PostStream = nil then
      begin
        WriteJSON(AResp, 400, '{"error":"missing zip body"}');
        Exit;
      end;
      Size := ARequest.PostStream.Size;
      if Size < 4 then
      begin
        WriteJSON(AResp, 400, '{"error":"empty zip body"}');
        Exit;
      end;
      if Size > UploadCap then
      begin
        WriteJSON(AResp, 413, '{"error":"archive too large (max 512 MB)"}');
        Exit;
      end;
      ARequest.PostStream.Position := 0;
      ARequest.PostStream.ReadBuffer(Magic, 2);
      if (Magic[0] <> Ord('P')) or (Magic[1] <> Ord('K')) then
      begin
        WriteJSON(AResp, 400, '{"error":"not a zip archive"}');
        Exit;
      end;
      if not FBackupLock.TryEnter then begin Busy; Exit; end;
      try
        if not ForceDirectories(Dir) then
        begin
          WriteJSON(AResp, 500, '{"error":"' + JsonEscape('cannot create backup directory: ' + Dir) + '"}');
          Exit;
        end;
        { Its own name when that is a backup name not taken yet; otherwise
          a fresh stamp, so the archive can be addressed (and restored) by
          name like any other. }
        Name := ExtractFileName(Trim(ARequest.Params.Values['name']));
        if (not IsBackupArchiveName(Name)) or FileExists(JoinPath(Dir, Name)) then
        begin
          W := Now;
          repeat
            Name := BackupFileName('upload', W);
            W := IncSecond(W);
          until not FileExists(JoinPath(Dir, Name));
        end;
        Path := JoinPath(Dir, Name);
        try
          FS := TFileStream.Create(Path, fmCreate);
          try
            ARequest.PostStream.Position := 0;
            FS.CopyFrom(ARequest.PostStream, Size);
          finally
            FS.Free;
          end;
        except
          on E: Exception do
          begin
            SysUtils.DeleteFile(Path);
            WriteJSON(AResp, 500, '{"error":"' + JsonEscape('save upload: ' + E.Message) + '"}');
            Exit;
          end;
        end;
        if ArchiveSecrets(Path) = bsUnknown then
        begin
          SysUtils.DeleteFile(Path);
          WriteJSON(AResp, 400, '{"error":"the upload does not read as a zip archive"}');
          Exit;
        end;
      finally
        FBackupLock.Release;
      end;
      LogInfo('gateway: backup upload -> %s (%d bytes)', [Path, Size]);
      List := ListBackupArchives(Dir);
      for i := 0 to High(List) do
        if List[i].Name = Name then
        begin
          Item := BackupInfoJSON(List[i]);
          try
            WriteJSON(AResp, 201, Item.ToJSON);
          finally
            Item.Free;
          end;
          Exit;
        end;
      WriteJSON(AResp, 201, '{"name":"' + JsonEscape(Name) + '"}');
      Exit;
    end;

    { ---- /v1/backups/<name>[/restore] ---- }
    Act := '';
    p := Pos('/', Rest);
    if p > 0 then
    begin
      Name := Copy(Rest, 1, p - 1);
      Act := Copy(Rest, p + 1, MaxInt);
    end
    else
      Name := Rest;
    Path := JoinPath(Dir, Name);
    if (not IsBackupArchiveName(Name)) or ((Act <> '') and (Act <> 'restore')) or
       not FileExists(Path) then
    begin
      WriteJSON(AResp, 404, '{"error":"no such backup"}');
      Exit;
    end;

    if (Act = '') and (ARequest.Command = 'GET') then
    begin
      try
        FS := TFileStream.Create(Path, fmOpenRead or fmShareDenyWrite);
      except
        on E: Exception do
        begin
          WriteJSON(AResp, 500, '{"error":"' + JsonEscape(E.Message) + '"}');
          Exit;
        end;
      end;
      AResp.ResponseNo  := 200;
      AResp.ContentType := 'application/zip';
      AResp.CustomHeaders.AddValue('Content-Disposition', 'attachment; filename="' + Name + '"');
      AResp.ContentStream     := FS;
      AResp.FreeContentStream := True;
      AResp.ContentLength     := FS.Size;
      Exit;
    end;

    if (Act = '') and (ARequest.Command = 'DELETE') then
    begin
      if not FBackupLock.TryEnter then begin Busy; Exit; end;
      try
        if not SysUtils.DeleteFile(Path) then
        begin
          WriteJSON(AResp, 500, '{"error":"' + JsonEscape('could not delete ' + Path) + '"}');
          Exit;
        end;
      finally
        FBackupLock.Release;
      end;
      LogInfo('gateway: backup deleted %s', [Path]);
      WriteJSON(AResp, 200, '{"deleted":true,"name":"' + JsonEscape(Name) + '"}');
      Exit;
    end;

    if (Act = 'restore') and (ARequest.Command = 'POST') then
    begin
      Force := False;
      Body := ReadRequestBody(ARequest);
      if Trim(Body) <> '' then
        try
          Item := TJsonObject.Parse(Body);
          try
            Force := Item.GetBool('force', False);
          finally
            Item.Free;
          end;
        except
          WriteJSON(AResp, 400, '{"error":"body is not a JSON object"}');
          Exit;
        end;
      if not FBackupLock.TryEnter then begin Busy; Exit; end;
      try
        (* No conversation may run across a restore: a turn's tools would
           write over restored files, and a turn ending afterwards saves
           its transcript as it had it, over the restored one. New turns
           are held off (RunToolLoop waits) and every session's turn lock
           is taken -- which also waits out a turn that has finished its
           loop but is still saving. Any of them busy: refused, not
           waited for. *)
        if not TryHoldToolLoops then
        begin
          WriteJSON(AResp, 409, '{"error":"a conversation is running; restore when it has finished","busy":"turn"}');
          Exit;
        end;
        try
          if not TryHoldSessionTurns(TurnsHeld) then
          begin
            WriteJSON(AResp, 409, '{"error":"a conversation is running; restore when it has finished","busy":"turn"}');
            Exit;
          end;
          try
            RestoreOk := RunRestore(Path, GetHome, Force, RRes, Err);
          finally
            ReleaseSessionTurns(TurnsHeld);
          end;
        finally
          ReleaseToolLoops;
        end;
        if not RestoreOk then
        begin
          { The one refusal a client should offer to override. }
          if (not Force) and (Pos('already exists', Err) > 0) then
            WriteJSON(AResp, 409, '{"error":"' + JsonEscape(Err) + '","needs_force":true}')
          else
            WriteJSON(AResp, 400, '{"error":"' + JsonEscape('restore failed: ' + Err) + '"}');
          Exit;
        end;
      finally
        FBackupLock.Release;
      end;
      LogInfo('gateway: restored %s -> %d files into %s', [Path, RRes.Files, RRes.Workspace]);
      if RRes.ConfigWritten then
        Note := 'config.json was restored from the archive'
      else if Length(RRes.Redacted) > 0 then
        Note := 'the archive carries no keys: re-enter the secrets listed'
      else
        Note := 'config.json was left as it was';
      Root := TJsonObject.Create;
      try
        Root.PutBool('restored', True);
        Root.PutStr('name', Name);
        Root.PutStr('workspace', RRes.Workspace);
        Root.PutStr('workspace_dir', JoinPath(GetHome, RRes.Workspace));
        Root.PutInt('files', RRes.Files);
        Root.PutBool('config_written', RRes.ConfigWritten);
        Root.PutStr('config_backup', RRes.ConfigBackedUpTo);
        Arr := StringsJSON(RRes.Redacted); Root.PutArray('redacted', Arr);
        Root.PutBool('restart_required', True);
        Root.PutStr('note', Note + '. Restart PasClaw to load everything the archive brought back ' +
                    '(config, skills, memory); this gateway still runs on what it started with.');
        WriteJSON(AResp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
      Exit;
    end;

    WriteJSON(AResp, 405, '{"error":"method not allowed"}');
  finally
    Cfg.Free;
  end;
end;

procedure TGatewayServer.HandleKBList(AResp: TIdHTTPResponseInfo);
var
  Idx: IKBIndex;
  Sources: TKBSourceArray;
  Docs: TKBFileArray;
  St: TKBStats;
  Root, Stats, Item: TJsonObject;
  Arr, DocArr: TJsonArray;
  i: Integer;
begin
  Root := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    DocArr := TJsonArray.Create;
    Stats := TJsonObject.Create;
    Idx := NewKBIndex;
    if Idx.Open(DefaultKBDbPath) then
    begin
      Sources := Idx.GetSources;
      for i := 0 to High(Sources) do
      begin
        Item := TJsonObject.Create;
        Item.PutStr('root',     Sources[i].Root);
        Item.PutInt('files',    Sources[i].Files);
        Item.PutInt('chunks',   Sources[i].Chunks);
        Item.PutInt('added_at', Sources[i].AddedAt);
        Arr.AddObject(Item);
      end;
      { The documents themselves, for the tab's list: the first 500 by
        path (stats.files is the full count). }
      Docs := Idx.GetFiles(500);
      for i := 0 to High(Docs) do
      begin
        Item := TJsonObject.Create;
        Item.PutStr('path',   Docs[i].Path);
        Item.PutStr('root',   Docs[i].Root);
        Item.PutInt('chunks', Docs[i].Chunks);
        Item.PutInt('mtime',  Docs[i].Mtime);
        DocArr.AddObject(Item);
      end;
      St := Idx.Stats;
      Stats.PutInt ('sources',      St.Sources);
      Stats.PutInt ('files',        St.Files);
      Stats.PutInt ('chunks',       St.Chunks);
      Stats.PutBool('vector_ready', St.VectorReady);
      Idx := nil;
    end
    else
    begin
      { No index yet -- report an empty corpus so the tab can render its
        "upload your first document" state instead of erroring. }
      Stats.PutInt ('sources', 0); Stats.PutInt('files', 0);
      Stats.PutInt ('chunks',  0); Stats.PutBool('vector_ready', False);
    end;
    Root.PutObject('stats',   Stats);
    Root.PutArray ('sources', Arr);
    Root.PutArray ('documents', DocArr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleKBSearch(ARequest: TIdHTTPRequestInfo;
                                        AResp: TIdHTTPResponseInfo);
var
  Query: string;
  K, i: Integer;
  Idx: IKBIndex;
  Hits: TKBHitArray;
  Root, Item: TJsonObject;
  Arr: TJsonArray;
begin
  Query := Trim(ARequest.Params.Values['q']);
  if Query = '' then
  begin
    WriteJSON(AResp, 400, '{"error":"missing query parameter: q"}');
    Exit;
  end;
  K := StrToIntDef(ARequest.Params.Values['k'], 8);
  if K <= 0 then K := 8;
  if K > 25 then K := 25;

  Idx := NewKBIndex;
  if not Idx.Open(DefaultKBDbPath) then
  begin
    WriteJSON(AResp, 503,
      '{"error":"knowledge base unavailable (nothing indexed yet, or ' +
      SqliteOpenFailureReason(Idx.LastError) + ')"}');
    Exit;
  end;
  Root := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    Hits := Idx.Search(Query, K);
    for i := 0 to High(Hits) do
    begin
      Item := TJsonObject.Create;
      Item.PutStr  ('path',    Hits[i].Path);
      Item.PutInt  ('chunk',   Hits[i].ChunkNo);
      Item.PutStr  ('snippet', Hits[i].Snippet);
      Item.PutFloat('score',   Hits[i].Score);
      Arr.AddObject(Item);
    end;
    Root.PutArray('hits', Arr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
    Idx := nil;
  end;
end;

procedure TGatewayServer.HandleKBUpload(ARequest: TIdHTTPRequestInfo;
                                        AResp: TIdHTTPResponseInfo);
var
  Body, Name, Content, ContentB64, Err, Dir, FilePath: string;
  Req, Root: TJsonObject;
  Idx: IKBIndex;
  Sources: TKBSourceArray;
  i, Files, Chunks: Integer;
  HaveSource, Overwrote, BinaryUpload: Boolean;
  PrevDt, NewDt: TDateTime;
  Bin: TBytes;
  FS: TFileStream;
begin
  Body := ReadRequestBody(ARequest);
  Name := ''; Content := ''; ContentB64 := '';
  if Trim(Body) <> '' then
  begin
    Req := TJsonObject.Parse(Body);
    if Req <> nil then
    try
      Name       := Trim(Req.GetStr('name', ''));
      Content    := Req.GetStr('content', '');
      ContentB64 := Req.GetStr('content_b64', '');
    finally
      Req.Free;
    end;
  end;
  Name := ExtractFileName(Name);   { strip any client-sent path components }
  if (Name = '') or (not IsSafeKBName(Name)) then
  begin
    WriteJSON(AResp, 400, '{"error":"invalid or missing field: name"}');
    Exit;
  end;
  if not KBExtSupported(Name) then
  begin
    WriteJSON(AResp, 415,
      '{"error":"unsupported file type -- the KB indexes text formats (.md, .txt, .pas, source code, ...) and PDFs"}');
    Exit;
  end;
  BinaryUpload := ContentB64 <> '';
  if (not BinaryUpload) and (Content = '') then
  begin
    WriteJSON(AResp, 400, '{"error":"empty content"}');
    Exit;
  end;

  Dir := JoinPath(GetHome, ActiveWorkspaceName + '/kb-files');
  if not ForceDirectories(Dir) then
  begin
    WriteJSON(AResp, 500, '{"error":"could not create workspace/kb-files"}');
    Exit;
  end;
  FilePath := JoinPath(Dir, Name);
  { Capture the existing mtime before overwriting so we can guarantee the
    new file's mtime advances past it (see the bump below). }
  Overwrote := FileExists(FilePath);
  PrevDt := 0;
  if Overwrote then FileAge(FilePath, PrevDt);
  try
    if BinaryUpload then
    begin
      Bin := Base64ToBytes(ContentB64);
      if Length(Bin) = 0 then
      begin
        WriteJSON(AResp, 400, '{"error":"content_b64 decoded to empty"}');
        Exit;
      end;
      FS := TFileStream.Create(FilePath, fmCreate);
      try
        FS.WriteBuffer(Bin[0], Length(Bin));
      finally
        FS.Free;
      end;
    end
    else
      WriteFileText(FilePath, Content);
  except
    on E: Exception do
    begin
      WriteJSON(AResp, 500, '{"error":"' + JsonEscape(E.Message) + '"}');
      Exit;
    end;
  end;
  { Codex P2 on PR #284: IKBIndex.Sync only reindexes when the stored mtime
    is strictly < the file's mtime, and filesystem mtime has 1-2s
    granularity. Re-uploading the same filename within that window would
    leave an identical mtime and Sync would skip it, serving stale chunks.
    Force the new mtime strictly past the previously-indexed value so the
    incremental gate always fires on a replace. }
  if Overwrote then
  begin
    NewDt := Now;
    if NewDt < PrevDt then NewDt := PrevDt;
    NewDt := IncSecond(NewDt, 2);   { DOS file dates resolve to 2s }
    FileSetDate(FilePath, DateTimeToFileDate(NewDt));
  end;

  Idx := NewKBIndex;
  if not Idx.Open(DefaultKBDbPath) then
  begin
    WriteJSON(AResp, 503,
      '{"error":"knowledge base unavailable (' +
      SqliteOpenFailureReason(Idx.LastError) + ')"}');
    Exit;
  end;
  Files := 0; Chunks := 0;
  try
    { Register workspace/kb-files as a source once; later uploads just drop
      a file in and re-sync (Sync is mtime-incremental, so it only indexes
      the new/changed file). }
    HaveSource := False;
    Sources := Idx.GetSources;
    for i := 0 to High(Sources) do
      if SameFileName(ExpandFileName(Sources[i].Root), ExpandFileName(Dir)) then
      begin
        HaveSource := True;
        Break;
      end;
    if not HaveSource then
      Idx.AddSource(Dir, Err);   { Sync indexes regardless of Err }
    Idx.Sync(Files, Chunks);
  finally
    Idx := nil;
  end;

  LogInfo('gateway: KB upload %s -- indexed %d file(s), %d chunk(s)', [Name, Files, Chunks]);
  Root := TJsonObject.Create;
  try
    Root.PutStr('uploaded',       Name);
    Root.PutInt('indexed_files',  Files);
    Root.PutInt('indexed_chunks', Chunks);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

(* A query parameter of the upload's address, percent-decoded byte for byte.
   Indy's own decoding of Params lost everything from the first letter past
   ASCII on, with the rest of the name: "r%C3%A9sum%C3%A9.png", the name a
   browser and Studio send for "resume.pdf" with its accents, was saved as
   "r" -- no extension, so neither a person nor the agent could tell what
   it was. The bytes are UTF-8; SafeUploadName then makes each letter it
   does not keep an underscore, and the extension survives. *)
function UploadQueryParam(const Query, Key: string): string;
var
  Parts: TStringList;
  I, J, P, Code: Integer;
  K, V: string;
begin
  Result := '';
  Parts := TStringList.Create;
  try
    Parts.StrictDelimiter := True;
    Parts.Delimiter := '&';
    Parts.DelimitedText := Query;
    for I := 0 to Parts.Count - 1 do
    begin
      P := Pos('=', Parts[I]);
      if P <= 0 then Continue;
      K := Copy(Parts[I], 1, P - 1);
      if K <> Key then Continue;
      V := Copy(Parts[I], P + 1, MaxInt);
      J := 1;
      while J <= Length(V) do
      begin
        if (V[J] = '%') and (J + 2 <= Length(V)) then
        begin
          Code := StrToIntDef('$' + Copy(V, J + 1, 2), -1);
          if Code >= 0 then
          begin
            Result := Result + Chr(Code);
            Inc(J, 3);
            Continue;
          end;
        end;
        if V[J] = '+' then
          Result := Result + ' '
        else
          Result := Result + V[J];
        Inc(J);
      end;
      Exit;
    end;
  finally
    Parts.Free;
  end;
end;

procedure TGatewayServer.HandleChatUpload(ARequest: TIdHTTPRequestInfo;
                                          AResp: TIdHTTPResponseInfo);
var
  R: TChatUploadResult;
  Root: TJsonObject;
  Session, Name: string;
begin
  Session := UploadQueryParam(ARequest.QueryParams, 'session');
  Name := UploadQueryParam(ARequest.QueryParams, 'name');
  { an address the raw query does not carry (a form post): Indy's reading }
  if Session = '' then Session := ARequest.Params.Values['session'];
  if Name = '' then Name := ARequest.Params.Values['name'];
  R := SaveChatUpload(Session, Name, ARequest.PostStream, ChatUploadMaxBytes);
  if R.Status <> 200 then
  begin
    LogWarn('gateway: upload refused (%d): %s', [R.Status, R.Error]);
    WriteJSON(AResp, R.Status, '{"error":"' + JsonEscape(R.Error) + '"}');
    Exit;
  end;
  LogInfo('gateway: upload saved %s (%d bytes)', [R.RelPath, R.Bytes]);
  Root := TJsonObject.Create;
  try
    Root.PutStr('path',  R.RelPath);
    Root.PutStr('name',  R.Name);
    Root.PutInt('bytes', R.Bytes);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleSkillRemove(const Doc: string;
                                           AResp: TIdHTTPResponseInfo);
var
  Name, DestRoot: string;
begin
  Name := Copy(Doc, Length('/v1/skills/') + 1, MaxInt);
  if not IsSafeSkillName(Name) then
  begin
    WriteJSON(AResp, 400, '{"error":"unsafe skill name"}');
    Exit;
  end;
  DestRoot := JoinPath(GetHome, ActiveWorkspaceName + '/skills');
  if RemoveSkillFiles(DestRoot, Name) then
  begin
    LogInfo('gateway: removed skill %s via /v1/skills', [Name]);
    WriteJSON(AResp, 200,
      '{"removed":true,"note":"removed -- restart pasclaw to drop it from the tool registry"}');
  end
  else
    WriteJSON(AResp, 404, '{"error":"not found"}');
end;

procedure TGatewayServer.HandleMemoryList(AResp: TIdHTTPResponseInfo);
var
  Root: TJsonObject;
  Arr: TJsonArray;
  Item: TJsonObject;
  Dir: string;
  SR: TSearchRec;
  Mt: TDateTime;
begin
  Root := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    Dir := JoinPath(GetHome, ActiveWorkspaceName + '/memory');
    if DirectoryExists(Dir) then
    begin
      if FindFirst(JoinPath(Dir, '*.md'), faAnyFile, SR) = 0 then
      try
        repeat
          if (SR.Attr and faDirectory) <> 0 then Continue;
          Item := TJsonObject.Create;
          Item.PutStr('name', SR.Name);
          Item.PutInt('size', SR.Size);
          { Last modified, Unix seconds UTC -- the Memory tab's list shows it
            and sorts by it. Same FPC / Delphi split as /v1/fs. }
          {$IFDEF FPC}
          Mt := FileDateToDateTime(SR.Time);
          {$ELSE}
          Mt := SR.TimeStamp;
          {$ENDIF}
          Item.PutInt('mtime', DateTimeToUnix(Mt, False));
          Arr.AddObject(Item);
        until FindNext(SR) <> 0;
      finally
        SysUtils.FindClose(SR);
      end;
    end;
    Root.PutArray('files', Arr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleMemorySearch(ARequest: TIdHTTPRequestInfo;
                                            AResp: TIdHTTPResponseInfo);
const
  DefaultK = 8;
  MaxK     = 25;
var
  Query, Dir, DbBase: string;
  K, i: Integer;
  Idx: IMemoryIndex;
  Hits: TMemoryHitArray;
  Root, Item: TJsonObject;
  Arr: TJsonArray;
begin
  Query := Trim(ARequest.Params.Values['q']);
  if Query = '' then
  begin
    WriteJSON(AResp, 400, '{"error":"missing query parameter: q"}');
    Exit;
  end;
  K := StrToIntDef(ARequest.Params.Values['k'], DefaultK);
  if K < 1   then K := DefaultK;
  if K > MaxK then K := MaxK;

  Dir := JoinPath(GetHome, ActiveWorkspaceName + '/memory');
  if not DirectoryExists(Dir) then
  begin
    WriteJSON(AResp, 200, '{"hits":[]}');   { no memory written yet }
    Exit;
  end;
  DbBase := JoinPath(Dir, '.index.db');

  { Mirror Tool_MemorySearch's backend selection: hybrid FTS+vector when
    the operator opted in, else the FTS5-only index. Separate DB files so
    flipping vector_search_enabled doesn't cross-talk schemas. }
  Idx := nil;
  if FCfg.VectorSearchEnabled then
  begin
    Idx := NewVectorMemoryIndex;
    if not Idx.Open(DbBase + '.vec') then Idx := nil;
  end;
  if Idx = nil then
  begin
    Idx := NewMemoryIndex;
    if not Idx.Open(DbBase) then
    begin
      { LastError must be read before the interface is released. }
      WriteJSON(AResp, 503,
        '{"error":"memory index unavailable (' +
        SqliteOpenFailureReason(Idx.LastError) + ')"}');
      Idx := nil;
      Exit;
    end;
  end;
  try
    Idx.SyncDir(Dir);
    Hits := Idx.Search(Query, K);
  finally
    Idx := nil;   { IInterface release closes the DB }
  end;

  Root := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    for i := 0 to High(Hits) do
    begin
      Item := TJsonObject.Create;
      Item.PutStr  ('path',    Hits[i].Path);
      Item.PutStr  ('snippet', Hits[i].Snippet);
      Item.PutFloat('score',   Hits[i].Score);
      Arr.AddObject(Item);
    end;
    Root.PutArray('hits', Arr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleMemoryRead(const Doc: string;
                                            ARequest: TIdHTTPRequestInfo;
                                            AResp: TIdHTTPResponseInfo);
var
  Name, Path, Body: string;
  Root: TJsonObject;
begin
  Name := Copy(Doc, Length('/v1/memory/') + 1, MaxInt);
  { Refuse any path-traversal -- only bare filenames inside the
    memory directory are addressable through this endpoint. }
  if (Name = '') or (Pos('..', Name) > 0) or (Pos('/', Name) > 0) or
     (Pos('\', Name) > 0) then
  begin
    WriteJSON(AResp, 400, '{"error":"bad name"}');
    Exit;
  end;
  Path := JoinPath(JoinPath(GetHome, ActiveWorkspaceName + '/memory'), Name);
  if not FileExists(Path) then
  begin
    WriteJSON(AResp, 404, '{"error":"not found"}');
    Exit;
  end;
  try
    Body := ReadFileText(Path);
  except
    on E: Exception do
    begin
      WriteJSON(AResp, 500, '{"error":"' + JsonEscape(E.Message) + '"}');
      Exit;
    end;
  end;
  Root := TJsonObject.Create;
  try
    Root.PutStr('name',    Name);
    Root.PutStr('content', Body);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleMemoryFactsList(ARequest: TIdHTTPRequestInfo;
                                               AResp: TIdHTTPResponseInfo);
{ GET /v1/memory/facts[?all=1] -- the distilled fact store as JSON. }
var
  Store: IFactStore;
  Facts: TStoredFactArray;
  Root, FO: TJsonObject;
  Arr: TJsonArray;
  i: Integer;
  All: Boolean;
  Today: string;
begin
  All := ARequest.Params.Values['all'] = '1';
  Store := NewFactStore;
  { Open creates the DB when merely absent, so a False return is a real
    failure (corrupt/unreadable). Surface it rather than returning an empty
    list that looks like "all facts vanished". Mirrors add/delete. }
  if not Store.Open(DefaultFactsDbPath(GetHome)) then
  begin
    WriteJSON(AResp, 503, '{"error":"fact store unavailable"}');
    Exit;
  end;
  try
    Today := FormatDateTime('yyyy"-"mm"-"dd', Now);
    if All then Facts := Store.AllFacts else Facts := Store.ActiveFacts(Today);
  finally
    Store.Close;
  end;
  Root := TJsonObject.Create;
  try
    Root.PutBool('enabled', FCfg.MemoryDistillEnabled);
    Arr := TJsonArray.Create;
    for i := 0 to High(Facts) do
    begin
      FO := TJsonObject.Create;
      FO.PutInt ('id',         Facts[i].Id);
      FO.PutStr ('text',       Facts[i].Text);
      FO.PutStr ('kind',       Facts[i].Kind);
      FO.PutStr ('scope',      Facts[i].Scope);
      FO.PutStr ('event_date', Facts[i].EventDate);
      FO.PutStr ('expires',    Facts[i].Expires);
      FO.PutBool('superseded', Facts[i].Superseded);
      Arr.AddObject(FO);
    end;
    Root.PutArray('facts', Arr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleMemoryFactAdd(ARequest: TIdHTTPRequestInfo;
                                             AResp: TIdHTTPResponseInfo);
{ POST /v1/memory/facts with a text/kind/scope/expires JSON body -- manual remember. }
var
  Store: IFactStore;
  Obj: TJsonObject;
  F: TFact;
  Id: Int64;
begin
  Obj := nil;
  try
    Obj := TJsonObject.Parse(ReadRequestBody(ARequest));
  except
    Obj := nil;
  end;
  if Obj = nil then
  begin
    WriteJSON(AResp, 400, '{"error":"bad json"}');
    Exit;
  end;
  try
    F.Text          := Trim(Obj.GetStr('text', ''));
    F.Kind          := Obj.GetStr('kind', 'static');
    F.Scope         := Obj.GetStr('scope', 'user');
    F.Confidence    := 1.0;
    F.EventDate     := Obj.GetStr('event_date', '');
    F.Expires       := Obj.GetStr('expires', '');
    F.SourceSession := 'manual-web';
  finally
    Obj.Free;
  end;
  if F.Text = '' then
  begin
    WriteJSON(AResp, 400, '{"error":"text required"}');
    Exit;
  end;
  NormaliseFact(F);
  Store := NewFactStore;
  if not Store.Open(DefaultFactsDbPath(GetHome)) then
  begin
    WriteJSON(AResp, 500, '{"error":"fact store unavailable"}');
    Exit;
  end;
  try
    Id := Store.Add(F, DateTimeToUnix(Now, False));
  finally
    Store.Close;
  end;
  WriteJSON(AResp, 200, '{"ok":true,"id":' + IntToStr(Id) + '}');
end;

procedure TGatewayServer.HandleMemoryFactDelete(const IdStr: string;
                                                AResp: TIdHTTPResponseInfo);
{ DELETE /v1/memory/facts/<id> -- forget. }
var
  Store: IFactStore;
  Id: Int64;
  Ok: Boolean;
begin
  if not TryStrToInt64(IdStr, Id) then
  begin
    WriteJSON(AResp, 400, '{"error":"bad id"}');
    Exit;
  end;
  Store := NewFactStore;
  if not Store.Open(DefaultFactsDbPath(GetHome)) then
  begin
    WriteJSON(AResp, 500, '{"error":"fact store unavailable"}');
    Exit;
  end;
  try
    Ok := Store.Delete(Id);
  finally
    Store.Close;
  end;
  if Ok then WriteJSON(AResp, 200, '{"ok":true}')
  else WriteJSON(AResp, 404, '{"error":"no such fact"}');
end;

procedure TGatewayServer.HandleMemoryFactsExport(AResp: TIdHTTPResponseInfo);
{ GET /v1/memory/facts/export -- the store as downloadable Markdown. }
var
  Store: IFactStore;
  Facts: TStoredFactArray;
  Today: string;
begin
  Store := NewFactStore;
  if not Store.Open(DefaultFactsDbPath(GetHome)) then
  begin
    WriteJSON(AResp, 503, '{"error":"fact store unavailable"}');
    Exit;
  end;
  try
    Today := FormatDateTime('yyyy"-"mm"-"dd', Now);
    Facts := Store.ActiveFacts(Today);
  finally
    Store.Close;
  end;
  AResp.ResponseNo := 200;
  AResp.ContentType := 'text/markdown; charset=utf-8';
  AResp.CharSet := 'utf-8';
  AResp.ContentDisposition := 'attachment; filename="memory-facts.md"';
  { WriteBodyStream, not ContentText: Indy's FPC ContentText writer can
    corrupt/drop UTF-8 bodies, and facts are UTF-8 from the UI/API. }
  WriteBodyStream(AResp, FactsToMarkdown(Facts, Today));
end;

function TGatewayServer.SavedConfigJSON(const Fallback: string): string;
var
  Cur: TConfig;
  Path: string;
begin
  Result := Fallback;
  Path := GetConfigPath;
  if not FileExists(Path) then Exit;
  Cur := TConfig.Create;
  try
    try
      (* Not ExpandEnvVarsInJSON: the save restores masked secrets from
         this, and with markers resolved a Settings save wrote the value of
         "api_key": "${ANTHROPIC_API_KEY}" into config.json in plain text
         -- the secret the marker exists to keep out of the file. *)
      Cur.FromJSON(ReadFileText(Path));
      Result := Cur.ToJSON;
    except
      on E: Exception do Result := Fallback;
    end;
  finally
    Cur.Free;
  end;
end;

procedure TGatewayServer.HandleConfig(ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
var
  Body, Masked: string;
begin
  { Mask secret-bearing fields. PR #88 Codex P1 caught that the
    original implementation only masked providers[].api_key and
    left mcp_servers[].env exposed -- which typically contains
    OPENAI_API_KEY=, GITHUB_TOKEN=, etc. for stdio MCP servers.
    Mask any non-empty secret field with "•••" so the UI can show
    "set vs unset" without leaking the value. }
  { Serialize under the hot-swap lock: ApplyProviderConfig mutates FCfg's
    providers/fallbacks/fallback_models/auto_router (+ the provider-wide
    server-tool/relay knobs) live, so an overlapping PUT could otherwise make
    ToJSON traverse a dynamic array/refcounted string mid-replacement -- a torn
    body or an access violation. The lock window is just the snapshot. }
  FApplyLock.Acquire;
  try
    Body := FCfg.ToJSON;
  finally
    FApplyLock.Release;
  end;
  { ?source=file: the saved file, not the running copy. A save of anything
    but the provider block only reaches FCfg at the next restart, so an
    editor that loaded the running copy would show the old value after a
    reload -- and its next save would quietly put the old value back. }
  if SameText(Trim(ARequest.Params.Values['source']), 'file') then
    Body := SavedConfigJSON(Body);
  { The masking itself lives in PasClaw.Config.MaskConfigSecretsJSON so
    `pasclaw backup`'s config.redacted.json and this endpoint can never
    disagree about what counts as a secret (providers[].api_key,
    mcp_servers[].env, gateway.token -- Codex P2 on PR #246 --, and
    web_search.api_key). }
  Masked := MaskConfigSecretsJSON(Body);
  if Masked = '' then
  begin
    WriteJSON(AResp, 500, '{"error":"could not reparse config"}');
    Exit;
  end;
  WriteJSON(AResp, 200, Masked);
end;

procedure TGatewayServer.HandleConfigWrite(ARequest: TIdHTTPRequestInfo;
                                           AResp: TIdHTTPResponseInfo);
var
  Body, Merged, BaseJSON, MCPNow, MCPLater, MCPStopped, MCPPart: string;
  Note, ApplyPart, SavedJSON: string;
  Tmp, Live, Old: TConfig;
  Applied, MCPWaits, ProvChanged: Boolean;
  LiveKeys, LaterKeys: TStringList;
  AskReq, AskObj: TJsonObject;
  AskLevel: TAskBeforeLevel;
  AskText: string;
begin
  Applied := False;
  MCPWaits := False;
  MCPNow := '[]';
  MCPLater := '[]';
  MCPStopped := '[]';
  Body := ReadRequestBody(ARequest);
  if Trim(Body) = '' then
  begin
    WriteJSON(AResp, 400, '{"error":"empty body"}');
    Exit;
  end;
  { Merge masked secrets against the CURRENT on-disk config, not the
    startup snapshot FCfg. FCfg is never refreshed after a save (config
    changes apply on restart), so using it here would restore stale
    secrets: a second save -- after an earlier save then Reload -- would
    revert any key set in the meantime back to its boot-time value. Read
    config.json directly (env-var markers left as written: SavedConfigJSON
    says why) without LoadConfig's process-global side effects.
    Fall back to FCfg when the file is missing/unreadable. }
  BaseJSON := SavedConfigJSON(FCfg.ToJSON);
  { Restore masked secrets from the base config so a client that never
    saw the real api_key / env / token values can't blank them by sending
    the mask back. Raises EArgumentException on unparseable JSON. }
  try
    Merged := RestoreMaskedConfigSecrets(Body, BaseJSON);
  except
    on E: Exception do
    begin
      WriteJSON(AResp, 400, '{"error":"' + JsonEscape(E.Message) + '"}');
      Exit;
    end;
  end;
  { The ask-before level is one of three words. TConfig.FromJSON keeps
    the level in force for anything else (a hand-edited file must still
    load); a save is the place to say the word is wrong. }
  AskReq := nil;
  try AskReq := TJsonObject.Parse(Merged); except AskReq := nil; end;
  if AskReq <> nil then
  try
    AskText := AskReq.GetStr('permissions_ask_before', '');
    if AskReq.Has('permissions_ask_before') and not ParseAskBefore(AskText, AskLevel) then
    begin
      WriteJSON(AResp, 400, '{"error":"invalid config: permissions_ask_before must be ' +
        'important, always or never (got \"' + JsonEscape(AskText) + '\")"}');
      Exit;
    end;
    { And max_iterations: FromJSON pulls a number outside 0..1000 to the
      nearest end; a save refuses it. A value that is not a whole number
      (text, a fraction) reads as -1 here and is refused too. }
    if AskReq.Has('max_iterations') and
       ((not IsWholeNumberText(AskReq.GetRaw('max_iterations', ''))) or
        (not ValidMaxIterations(AskReq.GetInt('max_iterations', -1)))) then
    begin
      WriteJSON(AResp, 400, '{"error":"invalid config: max_iterations must be a whole number ' +
        'from 0 to ' + IntToStr(MaxIterationsCeiling) + ' (0 uses the defaults; got ' +
        JsonEscape(AskReq.GetRaw('max_iterations', '')) + ')"}');
      Exit;
    end;
    { Same for execute_code.default_lang: FromJSON loads a word it does not
      know as auto; a save says so. }
    AskObj := AskReq.ChildObject('execute_code');
    if AskObj <> nil then
    try
      AskText := AskObj.GetStr('default_lang', 'auto');
      if NormalizeCodeLang(AskText) = '' then
      begin
        WriteJSON(AResp, 400, '{"error":"invalid config: execute_code.default_lang must be ' +
          'auto, python, bash, powershell, node, php or pascal (got \"' + JsonEscape(AskText) + '\")"}');
        Exit;
      end;
    finally
      AskObj.Free;
    end;
  finally
    AskReq.Free;
  end;
  { Validate by round-tripping through TConfig before touching disk, so a
    malformed edit is rejected rather than persisted. }
  Tmp := TConfig.Create;
  try
    try
      Tmp.FromJSON(Merged);
    except
      on E: Exception do
      begin
        WriteJSON(AResp, 400, '{"error":"invalid config: ' + JsonEscape(E.Message) + '"}');
        Exit;
      end;
    end;
    { what was saved, read the way BaseJSON was (TConfig, markers kept), so
      the two compare key by key below }
    SavedJSON := Tmp.ToJSON;
    try
      SaveConfig(Tmp);
    except
      on E: Exception do
      begin
        WriteJSON(AResp, 500, '{"error":"' + JsonEscape(E.Message) + '"}');
        Exit;
      end;
    end;
    (* Hot-swap the primary provider + fallback chain from the just-saved
       config so a provider/model change takes effect without a restart.
       Voice, sounds, ask-before, the code language, computer use and MCP
       are applied below; PasClaw.Gateway.ConfigApply lists what is live
       and what (sandbox, gateway, ...) waits for a restart. From a
       copy with its ${VAR} markers resolved, as LoadConfig resolves them at
       the next start: the file keeps the markers (Merged has them, see
       SavedConfigJSON), the running provider needs the values. *)
    Live := TConfig.Create;
    try
      Live.FromJSON(ExpandEnvVarsInJSON(Merged));
      Applied := ApplyProviderConfig(Live);
      { Reading aloud is read per request, so its setting is live too. }
      FApplyLock.Acquire;
      try
        FCfg.STT := Live.STT;
        FCfg.TTS := Live.TTS;
        FCfg.Sounds := Live.Sounds;   { GET /v1/sounds: how reply sounds play }
        FCfg.PermissionsAskBefore := Live.PermissionsAskBefore;
        FCfg.ExecuteCodeDefaultLang := Live.ExecuteCodeDefaultLang;
        FCfg.Thinking := Live.Thinking;
        FCfg.MaxIterations := Live.MaxIterations;
        FCfg.MaxIterationsWrapUp := Live.MaxIterationsWrapUp;
        { read by /v1/suggest on every call }
        FCfg.PromptSuggestions := Live.PromptSuggestions;
      finally
        FApplyLock.Release;
      end;
      { The step limit is read when a turn starts, so the next turn runs
        with it. A --max-iter flag was the operator's word for this run
        and stays. The wrap-up switch is read when a turn reaches the
        limit. }
      if not FMaxIterPinned then
      begin
        if FMaxIter <> ResolveMaxIterations(False, 0, Live.MaxIterations, GatewayDefaultMaxIter) then
          LogInfo('gateway: step limit is now %d per turn',
                  [ResolveMaxIterations(False, 0, Live.MaxIterations, GatewayDefaultMaxIter)]);
        FMaxIter := ResolveMaxIterations(False, 0, Live.MaxIterations, GatewayDefaultMaxIter);
      end
      else if Live.MaxIterations > 0 then
        LogInfo('gateway: max_iterations saved; this run keeps --max-iter %d', [FMaxIter]);
      SetLimitWrapUpEnabled(Live.MaxIterationsWrapUp);
      { The thinking level is read where each turn's options are made
        (ApplyThinkingConfig), so the next turn and its subagents use it. }
      if ConfiguredThinkingLevel <> Live.Thinking then
        LogInfo('gateway: thinking level is now "%s"', [ThinkingLevelName(Live.Thinking)]);
      SetConfiguredThinkingLevel(Live.Thinking);
      { execute_code's language: the next script with no `lang` runs as it,
        and the next turn's tool description says so. }
      if ExecuteCodeDefaultLang <> Live.ExecuteCodeDefaultLang then
        LogInfo('gateway: execute_code default language is now "%s"',
                [Live.ExecuteCodeDefaultLang]);
      SetExecuteCodeDefaultLang(Live.ExecuteCodeDefaultLang);
      RefreshExecuteCodeTool(FRegistry);
      { The ask-before level is read at every tool call, so it is live
        too: the next call follows it. (The rule list itself and the ask
        timeout still wait for a restart.) }
      if AskBeforeLevel <> Live.PermissionsAskBefore then
        LogInfo('gateway: ask-before level is now "%s"',
                [AskBeforeName(Live.PermissionsAskBefore)]);
      SetAskBeforeLevel(Live.PermissionsAskBefore);
      { Computer use: the switch and control apply now -- the screen_*
        tools come and go with them (they were only registered at start) }
      { against what the registry holds, not FCfg: other paths refresh
        FCfg from the saved file before this point }
      if (FRegistry <> nil) and
        ((LocalComputerUse.Enabled <> Live.ComputerUse.Enabled) or
         (LocalComputerUse.Control <> Live.ComputerUse.Control)) then
      begin
        ApplyComputerUseTools(FRegistry, Live.ComputerUse);
        if not Live.ComputerUse.Enabled then
          LogInfo('gateway: computer use is now off', [])
        else if Live.ComputerUse.Control then
          LogInfo('gateway: computer use is now on (look and act)', [])
        else
          LogInfo('gateway: computer use is now on (look only)', []);
      end;
      FApplyLock.Acquire;
      try
        FCfg.ComputerUse := Live.ComputerUse;
      finally
        FApplyLock.Release;
      end;
      { An MCP change applies now: a server added or turned on connects, one
        changed starts again, one turned off or taken out stops. Only with
        --no-mcp does it wait for a restart (ApplyMCPServers says which). }
      Old := TConfig.Create;
      try
        try
          Old.FromJSON(ExpandEnvVarsInJSON(BaseJSON));
        except
          FreeAndNil(Old);
        end;
        { Never under a running turn: then it waits for the last one to
          end. Applied with new turns held off, so none starts on the
          tools it takes back. }
        FMCPApplyLock.Acquire;
        try
          if not (FMCPLive and (FRegistry <> nil)) then
            { --no-mcp: says which servers wait for a restart }
            ApplyMCPServers(Live, Old, MCPNow, MCPLater, MCPStopped)
          else if TryHoldToolLoops then
            try
              ApplyMCPServers(Live, Old, MCPNow, MCPLater, MCPStopped);
            finally
              ReleaseToolLoops;
            end
          else
          begin
            MCPWaits := True;
            FMCPPending := True;
          end;
        finally
          FMCPApplyLock.Release;
        end;
      finally
        Old.Free;
      end;
    finally
      Live.Free;
    end;
  finally
    Tmp.Free;
  end;
  MCPPart := ',"mcp":{"connected":' + MCPNow + ',"restart":' + MCPLater +
             ',"stopped":' + MCPStopped + ',"pending":' + LowerCase(BoolToStr(MCPWaits, True)) + '}';
  (* What this save applied now and what waits for a restart, key by key
     against the file it replaced: reading aloud, dictation, sounds, the
     ask-before level and the rest that HandleConfigWrite applies are live
     even when the provider swap is not. "applied" keeps meaning the
     provider swap went through. *)
  LiveKeys := TStringList.Create;
  LaterKeys := TStringList.Create;
  try
    ProvChanged := ConfigChangeSplit(BaseJSON, SavedJSON, Applied, LiveKeys, LaterKeys);
    Note := ConfigApplyNote(LiveKeys, LaterKeys, Applied, ProvChanged);
    ApplyPart := ',"applied_now":' + JsonStrArray(LiveKeys) +
                 ',"after_restart":' + JsonStrArray(LaterKeys);
  finally
    LiveKeys.Free;
    LaterKeys.Free;
  end;
  if Applied then
    LogInfo('gateway: config.json updated via /v1/config (%s)', [Note])
  else
    LogInfo('gateway: config.json updated via /v1/config, provider not switched (%s)', [Note]);
  WriteJSON(AResp, 200,
    '{"saved":true,"applied":' + LowerCase(BoolToStr(Applied, True)) +
    ',"note":"' + JsonEscape(Note) + '"' + ApplyPart + MCPPart + '}');
end;

function JsonStr(const S: string): string;
begin
  Result := '"' + JsonEscape(S) + '"';
end;

function IsWholeNumberText(const S: string): Boolean;
var
  T: string;
  i, First: Integer;
begin
  T := Trim(S);
  First := 1;
  if (T <> '') and (T[1] = '-') then First := 2;
  Result := Length(T) >= First;
  for i := First to Length(T) do
    if not CharInSet(T[i], ['0'..'9']) then Exit(False);
end;

{ ---- permissions "ask" over the desktop event feed ---- }

type
  TPendingAsk = class
  public
    Id, Session, Tool, Resource, ArgsJSON, Reason: string;
    Job: string;   { the background job whose script asks; '' for a turn's ask }
    Event:  TEvent;
    Answer: TAskAnswer;
    constructor Create;
    destructor Destroy; override;
    function ToJSON(ArgsCap: Integer = 4000): string;
  end;

constructor TPendingAsk.Create;
begin
  inherited Create;
  Event := TEvent.Create(nil, True, False, '');
  Answer := aaDeny;
end;

destructor TPendingAsk.Destroy;
begin
  Event.Free;
  inherited Destroy;
end;

function TPendingAsk.ToJSON(ArgsCap: Integer): string;
var
  A: string;
begin
  A := ArgsJSON;
  if Length(A) > ArgsCap then A := Copy(A, 1, ArgsCap);   { a preview; the UI shows the resource }
  Result := '{"id":' + JsonStr(Id) + ',"session":' + JsonStr(Session) +
            ',"tool":' + JsonStr(Tool) + ',"resource":' + JsonStr(Resource) +
            ',"args":' + JsonStr(A) + ',"reason":' + JsonStr(Reason) +
            ',"job":' + JsonStr(Job) +
            { The exact action, readable, from the whole arguments -- not
              from the preview above. }
            ',"action":' + JsonStr(PermissionActionText(Tool, ArgsJSON)) + '}';
end;

function TGatewayServer.AskPermission(const ToolName, ArgsJSON, Resource, Reason: string): TAskAnswer;
begin
  Result := AskVia(ToolName, ArgsJSON, Resource, Reason, nil, nil);
end;

function TGatewayServer.AskForBackgroundJob(const ToolName, ArgsJSON, Resource, Reason,
  JobHandle: string; Stopped: TToolStoppedFn): TAskAnswer;
begin
  Result := AskVia(ToolName, ArgsJSON, Resource, Reason, nil, nil, JobHandle, Stopped);
end;

function TGatewayServer.AskVia(const ToolName, ArgsJSON, Resource, Reason: string;
  Notify: TAskNotify; Alive: TAskAlive; const Job: string;
  JobStopped: TToolStoppedFn): TAskAnswer;
const
  AskSliceMs = 250;
  AskSettleMs = 300;
  AskSettleStepMs = 50;
var
  P: TPendingAsk;
  i, Waited, LimitMs: Integer;
  Answered, Gone: Boolean;
begin
  { Nobody to show it to: no desktop on the event feed, and no chat stream
    that draws asks. Nobody answered -- a gate refuses, and workflow_save
    stages for later instead of taking it as a no. }
  Result := aaNobody;
  { A background job's question is drawn by the web UI's chat too, from
    the feed, so any reader will do for it. }
  if (Job <> '') and (EventReaderCount > 0) then
    { someone to show it to }
  else if (DesktopSubscriberCount = 0) and not Assigned(Notify) then
  begin
    LogWarn('permissions: "%s" needs an answer and no web UI is connected -- not asked', [ToolName]);
    Exit;
  end;
  (* The turn's own client has gone: it stopped the turn (Stop, or Esc
     pressed twice), or its window closed. The call was announced to it a
     moment ago, and the check before the call (TDisconnectAbortHook) can
     pass before the close arrives -- so the question would go up on every
     desktop for a turn nobody is running, and the tool would run if
     someone allowed it. Not asked. *)
  if Assigned(Alive) and not Alive() then
  begin
    LogInfo('permissions: the turn''s client stopped it -- "%s" not asked about', [ToolName]);
    Exit;
  end;
  (* And a moment for a stop that is already on its way. A client told to
     stop while it waits on the stream can only act when the stream next
     gives it something (the FMX clients' HTTP layer lets go of a request
     at its next byte) -- and the next thing it is given is this call's
     announcement, written just before this. It closes the stream then;
     that takes a round trip, and the look above was taken before it. So
     the stream is watched for a third of a second before the question
     goes up anywhere: a stop requested before the question existed means
     the question is never shown, rather than shown and taken back. *)
  if Assigned(Alive) then
  begin
    Waited := 0;
    while Waited < AskSettleMs do
    begin
      Sleep(AskSettleStepMs);
      Inc(Waited, AskSettleStepMs);
      if not Alive() then
      begin
        LogInfo('permissions: the turn''s client stopped it -- "%s" not asked about', [ToolName]);
        Exit;
      end;
    end;
  end;
  P := TPendingAsk.Create;
  FAskLock.Enter;
  try
    Inc(FAskSeq);
    { Millisecond of the day, not GetTickCount64: that one is FPC's
      SysUtils only (dcc64 E2003 -- see PasClaw.Cmd.Relay). The prefix
      keeps a restarted gateway's ids apart from ones a stale web UI tab
      may still answer; FAskSeq makes them unique within the process. }
    P.Id := 'ask-' + IntToHex(MilliSecondOfTheDay(Now) and $FFFFFF, 6) + '-' + IntToStr(FAskSeq);
    P.Session := CurrentDispatchDrainKey;
    if P.Session = '' then P.Session := CurrentDispatchSessionKey;
    P.Job := Job;
    P.Tool := ToolName;
    P.Resource := Resource;
    P.ArgsJSON := ArgsJSON;
    P.Reason := Reason;
    i := Length(FAsks);
    SetLength(FAsks, i + 1);
    FAsks[i] := P;
  finally
    FAskLock.Leave;
  end;
  PublishRaw('{"type":"permission_request","ask":' + P.ToJSON + '}');
  { In the chat: the whole arguments, so the card can show what the call
    would do (a workflow's every step), not a preview. }
  if Assigned(Notify) then
  begin
    Notify('pasclaw-ask ' + P.ToJSON(64000));
    (* An empty comment right after it: the stream is quiet until the
       answer, and a client reading through WinHTTP (Studio; seen under
       Wine) hands over a chunk only once the next chunk's size line has
       come, so without this the question would never reach it. Clients
       skip a comment; make test-ask-before-e2e checks it is there. *)
    Notify('');
  end;
  LimitMs := FCfg.PermissionsAskTimeoutSec * 1000;
  try
    (* In short slices, so a turn stopped mid-question -- its stream
       closed -- takes the question back at once instead of holding it up
       for the whole timeout. Whoever else could still answer it (a desktop
       on the feed) would be allowing a tool for a turn that has ended. *)
    Answered := False;
    Gone := False;
    Waited := 0;
    while Waited < LimitMs do
    begin
      if P.Event.WaitFor(AskSliceMs) = wrSignaled then begin Answered := True; Break; end;
      Inc(Waited, AskSliceMs);
      if Assigned(Alive) and not Alive() then begin Gone := True; Break; end;
      if Assigned(JobStopped) and JobStopped() then begin Gone := True; Break; end;
    end;
    if Answered then Result := P.Answer
    else if Gone then
      LogInfo('permissions: the turn''s client stopped it -- the question about "%s" is withdrawn', [ToolName])
    else LogWarn('permissions: no answer for "%s" -- not allowed', [ToolName]);
  finally
    FAskLock.Enter;
    try
      for i := 0 to High(FAsks) do
        if FAsks[i] = P then
        begin
          FAsks[i] := FAsks[High(FAsks)];
          SetLength(FAsks, Length(FAsks) - 1);
          Break;
        end;
    finally
      FAskLock.Leave;
    end;
    PublishRaw('{"type":"permission_resolved","id":' + JsonStr(P.Id) +
               ',"answer":' + JsonStr(AskAnswerName(Result)) + '}');
    if Assigned(Notify) then
      Notify('pasclaw-ask-resolved {"id":' + JsonStr(P.Id) +
             ',"answer":' + JsonStr(AskAnswerName(Result)) + '}');
    P.Free;
  end;
end;

procedure TGatewayServer.HandlePermissionsList(AResp: TIdHTTPResponseInfo);
var
  i: Integer;
  S: string;
begin
  S := '';
  FAskLock.Enter;
  try
    for i := 0 to High(FAsks) do
    begin
      if S <> '' then S := S + ',';
      S := S + TPendingAsk(FAsks[i]).ToJSON;
    end;
  finally
    FAskLock.Leave;
  end;
  WriteJSON(AResp, 200, '{"pending":[' + S + ']}');
end;

procedure TGatewayServer.HandlePermissionAnswer(const Doc: string; ARequest: TIdHTTPRequestInfo;
                                                AResp: TIdHTTPResponseInfo);
var
  Id, Body, AnsText: string;
  Req: TJsonObject;
  Ans: TAskAnswer;
  i: Integer;
  Found: Boolean;
begin
  Id := Copy(Doc, 17, MaxInt);
  Body := ReadRequestBody(ARequest);
  AnsText := '';
  if Trim(Body) <> '' then
  begin
    try Req := TJsonObject.Parse(Body); except Req := nil; end;
    if Req <> nil then
    try
      AnsText := LowerCase(Trim(Req.GetStr('answer', '')));
    finally
      Req.Free;
    end;
  end;
  if (AnsText = 'allow') or (AnsText = 'once') or (AnsText = 'allow_once') then Ans := aaAllowOnce
  else if (AnsText = 'session') or (AnsText = 'allow_session') or (AnsText = 'always') then Ans := aaAllowSession
  else if (AnsText = 'deny') or (AnsText = 'no') then Ans := aaDeny
  else
  begin
    WriteJSON(AResp, 400, '{"error":"answer must be one of allow, session, deny"}');
    Exit;
  end;
  Found := False;
  FAskLock.Enter;
  try
    for i := 0 to High(FAsks) do
      if TPendingAsk(FAsks[i]).Id = Id then
      begin
        TPendingAsk(FAsks[i]).Answer := Ans;
        TPendingAsk(FAsks[i]).Event.SetEvent;
        Found := True;
        Break;
      end;
  finally
    FAskLock.Leave;
  end;
  if not Found then
  begin
    WriteJSON(AResp, 404, '{"error":"no pending permission request with that id (answered, timed out, or never asked)"}');
    Exit;
  end;
  WriteJSON(AResp, 200, '{"ok":true,"id":' + JsonStr(Id) + ',"answer":' + JsonStr(AskAnswerName(Ans)) + '}');
end;

procedure TGatewayServer.HandleWorkflowsList(AResp: TIdHTTPResponseInfo);
var
  Sums: TWorkflowSummaryArray;
  Root: TJsonObject; Arr: TJsonArray; O: TJsonObject; i: Integer;
begin
  if not FCfg.WorkflowsEnabled then begin WriteJSON(AResp, 404, '{"error":"workflows disabled"}'); Exit; end;
  Sums := ListWorkflows;
  Root := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    for i := 0 to High(Sums) do
    begin
      O := TJsonObject.Create;
      O.PutStr('id', Sums[i].Id);
      O.PutStr('name', Sums[i].Name);
      O.PutStr('description', Sums[i].Description);
      O.PutInt('nodes', Sums[i].NodeCount);
      Arr.AddObject(O);
    end;
    Root.PutArray('workflows', Arr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleWorkflowsPending(AResp: TIdHTTPResponseInfo);
var
  Sums: TWorkflowSummaryArray;
  Spec: TWorkflowSpec;
  Root, O: TJsonObject; Arr, MArr: TJsonArray; i, k: Integer;
  Err: string;
  Missing: TStringArray;
begin
  if not FCfg.WorkflowsEnabled then begin WriteJSON(AResp, 404, '{"error":"workflows disabled"}'); Exit; end;
  Sums := ListPendingWorkflows;
  Root := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    for i := 0 to High(Sums) do
    begin
      O := TJsonObject.Create;
      O.PutStr('id', Sums[i].Id);
      O.PutStr('name', Sums[i].Name);
      O.PutStr('description', Sums[i].Description);
      O.PutInt('nodes', Sums[i].NodeCount);
      { replaces: approving overwrites a saved workflow of this id }
      O.PutBool('replaces', WorkflowExists(Sums[i].Id));
      { sha256 goes back with the approval, so a version staged after
        this listing is not approved unseen }
      O.PutStr('sha256', PendingWorkflowSha(Sums[i].Id));
      if LoadPendingWorkflow(Sums[i].Id, Spec, Err) then
      begin
        O.PutRaw('spec', WorkflowToJSON(Spec));
        { what it needs that this machine lacks -- shown before it runs }
        Missing := MissingRequirements(Spec, '{}', FCfg, WorkflowToolRegistered);
        MArr := TJsonArray.Create;
        for k := 0 to High(Missing) do MArr.AddStr(Missing[k]);
        O.PutArray('missing', MArr);
      end;
      Arr.AddObject(O);
    end;
    Root.PutArray('pending', Arr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleWorkflowPendingAction(const Approve: Boolean;
  ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
var
  Body, Id, Sha, Err: string;
  O: TJsonObject;
  Ok: Boolean;
begin
  if not FCfg.WorkflowsEnabled then begin WriteJSON(AResp, 404, '{"error":"workflows disabled"}'); Exit; end;
  Body := ReadRequestBody(ARequest);
  Id := '';
  Sha := '';
  if Trim(Body) <> '' then
  begin
    try O := TJsonObject.Parse(Body); except O := nil; end;
    if O <> nil then
    try
      Id := Trim(O.GetStr('id', ''));
      Sha := Trim(O.GetStr('sha256', ''));
    finally
      O.Free;
    end;
  end;
  if Id = '' then begin WriteJSON(AResp, 400, '{"error":"missing id"}'); Exit; end;
  if Approve then Ok := ApprovePendingWorkflow(Id, Sha, Err)
  else            Ok := RejectPendingWorkflow(Id, Err);
  if Ok then
    WriteJSON(AResp, 200, '{"status":"ok","id":' + JsonStr(Id) + '}')
  else
    WriteJSON(AResp, 400, '{"error":' + JsonStr(Err) + '}');
end;

procedure TGatewayServer.HandleWorkflowCreate(ARequest: TIdHTTPRequestInfo;
  AResp: TIdHTTPResponseInfo);
var
  Body, Err, Errs: string; Spec: TWorkflowSpec; Root: TJsonObject;
begin
  if not FCfg.WorkflowsEnabled then begin WriteJSON(AResp, 404, '{"error":"workflows disabled"}'); Exit; end;
  Body := ReadRequestBody(ARequest);
  if not ParseWorkflow(Body, Spec, Err) then
  begin WriteJSON(AResp, 400, '{"error":' + JsonStr(Err) + '}'); Exit; end;
  if not ValidateWorkflow(Spec, nil, Errs) then
  begin WriteJSON(AResp, 422, '{"error":"validation failed","detail":' + JsonStr(Errs) + '}'); Exit; end;
  if not SaveWorkflow(Spec, Err) then
  begin WriteJSON(AResp, 400, '{"error":' + JsonStr(Err) + '}'); Exit; end;
  Root := TJsonObject.Create;
  try
    Root.PutBool('saved', True);
    Root.PutStr('id', Spec.Id);
    Root.PutStr('name', Spec.Name);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

function TGatewayServer.WorkflowToolRegistered(const Name: string): Boolean;
var
  T: TTool;
begin
  Result := (FRegistry <> nil) and FRegistry.Find(Name, T);
end;

procedure TGatewayServer.HandleWorkflowImport(ARequest: TIdHTTPRequestInfo;
  AResp: TIdHTTPResponseInfo);
var
  Body, Err: string;
  R: TWorkflowImportResult;
  Root: TJsonObject;
  Arr: TJsonArray;
  Replace: Boolean;
  i: Integer;
begin
  if not FCfg.WorkflowsEnabled then begin WriteJSON(AResp, 404, '{"error":"workflows disabled"}'); Exit; end;
  Body := ReadRequestBody(ARequest);
  Replace := (ARequest.Params.Values['replace'] = '1') or SameText(ARequest.Params.Values['replace'], 'true');
  { Never saved from here: an imported workflow can run shell, file and MCP
    tools, so it waits in the approvals list like an agent's. }
  if not ImportWorkflowFile(Body, Trim(ARequest.Params.Values['as']), Replace, False,
                            FCfg, WorkflowToolRegistered, R, Err) then
  begin
    Root := TJsonObject.Create;
    try
      Root.PutStr('error', Err);
      if R.Clash then
      begin
        Root.PutBool('clash', True);
        Root.PutStr('id', R.Id);
        WriteJSON(AResp, 409, Root.ToJSON);
      end
      else
        WriteJSON(AResp, 400, Root.ToJSON);
    finally
      Root.Free;
    end;
    Exit;
  end;
  Root := TJsonObject.Create;
  try
    Root.PutBool('staged', True);
    Root.PutStr('id', R.Id);
    Root.PutBool('replaces', R.Replaces);
    Root.PutStr('sha256', PendingWorkflowSha(R.Id));
    Arr := TJsonArray.Create;
    for i := 0 to High(R.Missing) do Arr.AddStr(R.Missing[i]);
    Root.PutArray('missing', Arr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleWorkflowItem(const Doc: string;
  ARequest: TIdHTTPRequestInfo; AResp: TIdHTTPResponseInfo);
var
  Rest, Id, Body, Err, Errs, InputsJSON, ExportText, ExportName: string;
  AppKindReq, AppProjectReq, AppProject, AppKind: string;
  Spec: TWorkflowSpec; Res: TWorkflowNodeResultArray; Ok: Boolean;
  Root, O: TJsonObject; Arr: TJsonArray; i: Integer;
begin
  if not FCfg.WorkflowsEnabled then begin WriteJSON(AResp, 404, '{"error":"workflows disabled"}'); Exit; end;
  Rest := Copy(Doc, Length('/v1/workflows/') + 1, MaxInt);

  { GET /v1/workflows/<id>/export?lang=python|pascal|workflow -- the source
    (or the portable file) as a download. No key or token is in it. }
  if (ARequest.Command = 'GET') and (Length(Rest) > 7) and
     (Copy(Rest, Length(Rest) - 6, 7) = '/export') then
  begin
    Id := Copy(Rest, 1, Length(Rest) - 7);
    if not LoadWorkflow(Id, Spec, Err) then
    begin WriteJSON(AResp, 404, '{"error":' + JsonStr(Err) + '}'); Exit; end;
    Spec.Id := Id;
    if not ExportWorkflowAs(Spec, ARequest.Params.Values['lang'], FCfg, ExportText, ExportName, Err) then
    begin WriteJSON(AResp, 400, '{"error":' + JsonStr(Err) + '}'); Exit; end;
    AResp.ResponseNo  := 200;
    if Copy(ExportName, Length(ExportName) - 4, 5) = '.json' then
      AResp.ContentType := 'application/json; charset=utf-8'
    else
      AResp.ContentType := 'text/plain; charset=utf-8';
    AResp.CharSet     := 'utf-8';
    AResp.CustomHeaders.AddValue('Content-Disposition', 'attachment; filename="' + ExportName + '"');
    WriteBodyStream(AResp, ExportText);
    Exit;
  end;

  (* POST /v1/workflows/<id>/app {kind, project} -- make the workflow an app:
     a new project (a free name) whose app runs it. Answers the project slug,
     the kind and the app's status; open desktops are told. *)
  if (ARequest.Command = 'POST') and (Length(Rest) > 4) and
     (Copy(Rest, Length(Rest) - 3, 4) = '/app') then
  begin
    Id := Copy(Rest, 1, Length(Rest) - 4);
    Body := Trim(ReadRequestBody(ARequest));
    O := nil;
    if Body <> '' then
    begin
      O := JsonTryParse(Body);
      if O = nil then
      begin WriteJSON(AResp, 400, '{"error":"send {\"kind\": \"html|python|fpc|delphi\", \"project\": \"name\"}"}'); Exit; end;
    end;
    try
      if O <> nil then
      begin
        AppKindReq := O.GetStr('kind', '');
        AppProjectReq := O.GetStr('project', '');
      end
      else
      begin
        AppKindReq := '';
        AppProjectReq := '';
      end;
    finally
      O.Free;
    end;
    if WorkflowAppKind(AppKindReq) = '' then
    begin
      WriteJSON(AResp, 400, '{"error":' + JsonStr('unknown app kind "' + AppKindReq +
                '" (use html, python, fpc or delphi)') + '}');
      Exit;
    end;
    if not LoadWorkflow(Id, Spec, Err) then
    begin WriteJSON(AResp, 404, '{"error":' + JsonStr(Err) + '}'); Exit; end;
    if not MakeWorkflowApp(Id, AppKindReq, AppProjectReq, FCfg, AppProject, AppKind, Err) then
    begin WriteJSON(AResp, 400, '{"error":' + JsonStr(Err) + '}'); Exit; end;
    Root := TJsonObject.Create;
    try
      Root.PutStr('project', AppProject);
      Root.PutStr('kind', AppKind);
      Root.PutStr('open', '/desktop?open=' + AppProject);
      Body := AppStatusJSON(AppProject, True);
      if Body <> '' then Root.PutRaw('app', Body);
      WriteJSON(AResp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
    Exit;
  end;

  { POST /v1/workflows/<id>/run -- run synchronously, return per-node status. }
  if (ARequest.Command = 'POST') and (Length(Rest) > 4) and
     (Copy(Rest, Length(Rest) - 3, 4) = '/run') then
  begin
    Id := Copy(Rest, 1, Length(Rest) - 4);
    if not LoadWorkflow(Id, Spec, Err) then
    begin WriteJSON(AResp, 404, '{"error":' + JsonStr(Err) + '}'); Exit; end;
    InputsJSON := Trim(ReadRequestBody(ARequest));
    if InputsJSON = '' then InputsJSON := '{}';
    Ok := RunWorkflowRepeated(Spec, InputsJSON, @WorkflowDispatch, Res, Err);
    Root := TJsonObject.Create;
    try
      Root.PutBool('ok', Ok);
      if not Ok then Root.PutStr('error', Err);
      Arr := TJsonArray.Create;
      for i := 0 to High(Res) do
      begin
        O := TJsonObject.Create;
        O.PutStr('node', Res[i].NodeId);
        O.PutStr('tool', Res[i].Tool);
        O.PutBool('ok', Res[i].Ok);
        if Res[i].Error <> '' then O.PutStr('error', Res[i].Error);
        if Res[i].Text  <> '' then O.PutStr('text', Res[i].Text);
        if Res[i].JSON  <> '' then O.PutRaw('result', Res[i].JSON);
        Arr.AddObject(O);
      end;
      Root.PutArray('nodes', Arr);
      { The declared outputs' values (name -> value), as workflow_run gives
        them, so the editor's Outputs box can show what the run produced.
        Resolved against the run's own inputs: a looped run's feedback is
        not replayed here. An output that didn't resolve is "" and named
        in output_errors. Additive: absent when none are declared. }
      if Length(Spec.Outputs) > 0 then
      begin
        Root.PutRaw('outputs', ResolveWorkflowOutputs(Spec, InputsJSON, Res, Errs));
        if Errs <> '' then Root.PutStr('output_errors', Errs);
      end;
      WriteJSON(AResp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
    Exit;
  end;

  Id := Rest;
  if ARequest.Command = 'GET' then
  begin
    if not LoadWorkflow(Id, Spec, Err) then
      WriteJSON(AResp, 404, '{"error":' + JsonStr(Err) + '}')
    else
      WriteJSON(AResp, 200, WorkflowToJSON(Spec));
  end
  else if ARequest.Command = 'PUT' then
  begin
    Body := ReadRequestBody(ARequest);
    if not ParseWorkflow(Body, Spec, Err) then
    begin WriteJSON(AResp, 400, '{"error":' + JsonStr(Err) + '}'); Exit; end;
    if Spec.Id = '' then Spec.Id := Id;
    if not ValidateWorkflow(Spec, nil, Errs) then
    begin WriteJSON(AResp, 422, '{"error":"validation failed","detail":' + JsonStr(Errs) + '}'); Exit; end;
    if not SaveWorkflow(Spec, Err) then
      WriteJSON(AResp, 400, '{"error":' + JsonStr(Err) + '}')
    else
      WriteJSON(AResp, 200, '{"saved":true}');
  end
  else if ARequest.Command = 'DELETE' then
  begin
    if not DeleteWorkflow(Id, Err) then
      WriteJSON(AResp, 400, '{"error":' + JsonStr(Err) + '}')
    else
      WriteJSON(AResp, 200, '{"deleted":true}');
  end
  else
    WriteJSON(AResp, 405, '{"error":"method not allowed"}');
end;

procedure TGatewayServer.HandleMCPTools(AResp: TIdHTTPResponseInfo);
var
  Names: TStringArray; T: TTool; Root: TJsonObject; Arr: TJsonArray;
  O: TJsonObject; i: Integer;
begin
  Root := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    if FRegistry <> nil then
    begin
      Names := FRegistry.Names;
      for i := 0 to High(Names) do
      begin
        { MCP tools are namespaced server__tool -- surface those for the palette. }
        if Pos('__', Names[i]) = 0 then Continue;
        if not FRegistry.Find(Names[i], T) then Continue;
        O := TJsonObject.Create;
        O.PutStr('name', T.Name);
        O.PutStr('description', T.Description);
        if Trim(T.Schema) <> '' then O.PutRaw('schema', T.Schema)
        else O.PutRaw('schema', '{"type":"object"}');
        Arr.AddObject(O);
      end;
    end;
    Root.PutArray('tools', Arr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

function StatsCacheGet(out Body: string; out Gen: Int64): Boolean;
begin
  Body := '';
  GStatsCacheLock.Enter;
  try
    Gen    := GStatsCacheGen;
    Result := Now < GStatsCacheUntil;
    if Result then Body := GStatsCacheBody;
  finally
    GStatsCacheLock.Leave;
  end;
end;

function StatsCachePut(Gen: Int64; const Body: string): Boolean;
begin
  GStatsCacheLock.Enter;
  try
    Result := Gen = GStatsCacheGen;
    if Result then
    begin
      GStatsCacheBody  := Body;
      GStatsCacheUntil := IncSecond(Now, GStatsCacheTtlSecs);
    end;
  finally
    GStatsCacheLock.Leave;
  end;
end;

procedure StatsCacheDrop;
begin
  GStatsCacheLock.Enter;
  try
    Inc(GStatsCacheGen);
    GStatsCacheUntil := 0;
    GStatsCacheBody  := '';
  finally
    GStatsCacheLock.Leave;
  end;
end;

(* Body (the /v1/stats object) with "prompt_suggestions" added: the
   next-prompt guesses since start (PasClaw.Agent.Suggest). Added on every
   answer, the cached one too, since these move on their own. *)
function WithSuggestStats(const Body: string): string;
var
  P: Integer;
begin
  P := LastDelimiter('}', Body);
  if P = 0 then Exit(Body);
  Result := Copy(Body, 1, P - 1);
  if Trim(Result) <> '{' then Result := Result + ',';
  Result := Result + '"prompt_suggestions":' + SuggestStatsJSON +
            { guided runs since start: rule firings, the gate, the review
              (PasClaw.Agent.Guide; in memory, like the guesses' counts) }
            ',"guide":' + GuideStatsJSON + '}';
end;

procedure TGatewayServer.HandleStats(AResp: TIdHTTPResponseInfo);
{ Aggregate per-session stats across every session under
  workspace/sessions/ plus a few rollups (by provider, by model)
  that are useful server-wide. Cheap to compute on a personal
  gateway; the 5-second cache hides the cost when the web UI
  auto-refreshes.

  When Cfg.StatsCollectionEnabled is False the rollups will all
  read zero (the per-session counters were never incremented), so
  the response is still valid JSON -- the web UI shows zeros with
  a "stats collection is off" hint instead of breaking. }
var
  Sessions: TSessionMetaArray;
  i: Integer;
  TotalIn, TotalOut, CacheRead, CacheWrite, Turns, ToolCalls, BytesSaved: Int64;
  ByProvider, ByModel: TStringList;
  Idx: Integer;
  Key: string;
  Cur: Int64;
  Root, ProviderObj, ModelObj: TJsonObject;
  ProviderArr, ModelArr: TJsonArray;
  CachedBody: string;
  CacheGen:   Int64;
  Body:       string;

  procedure BumpMap(M: TStringList; const K: string; Delta: Int64);
  var
    J: Integer;
    Existing: Int64;
  begin
    if K = '' then Exit;
    J := M.IndexOf(K);
    if J < 0 then M.AddObject(K, TObject(NativeInt(Delta)))
    else
    begin
      Existing := Int64(NativeInt(M.Objects[J]));
      M.Objects[J] := TObject(NativeInt(Existing + Delta));
    end;
  end;

begin
  { Serve a still-fresh cached body. Snapshot under the lock, then write
    outside it -- WriteJSON must not run while holding the mutex. CacheGen
    names the cache as it is now, for the store at the end. }
  if StatsCacheGet(CachedBody, CacheGen) then
  begin
    WriteJSON(AResp, 200, WithSuggestStats(CachedBody));
    Exit;
  end;

  { IncludeBuckets: the gateway's per-endpoint stats buckets
    (_gateway_v1_*) are hidden from the TUI / `pasclaw session
    list` by default. The aggregator MUST see them or the
    Stats tab loses the entire gateway-API traffic line. }
  Sessions := ListSessions(True);
  TotalIn := 0; TotalOut := 0; CacheRead := 0; CacheWrite := 0;
  Turns := 0; ToolCalls := 0; BytesSaved := 0;
  ByProvider := TStringList.Create;
  ByModel    := TStringList.Create;
  try
    for i := 0 to High(Sessions) do
    begin
      Inc(TotalIn,    Sessions[i].Stats.InputTokens);
      Inc(TotalOut,   Sessions[i].Stats.OutputTokens);
      Inc(CacheRead,  Sessions[i].Stats.CacheReadTokens);
      Inc(CacheWrite, Sessions[i].Stats.CacheCreatedTokens);
      Inc(Turns,      Sessions[i].Stats.Turns);
      Inc(ToolCalls,  Sessions[i].Stats.ToolCalls);
      Inc(BytesSaved, Sessions[i].Stats.TruncationBytesSaved);
      { Bucket "tokens spent" -- in + out -- by provider + model so
        the operator can see which provider is eating the budget. }
      Cur := Sessions[i].Stats.InputTokens + Sessions[i].Stats.OutputTokens;
      BumpMap(ByProvider, Sessions[i].Provider, Cur);
      BumpMap(ByModel,    Sessions[i].Model,    Cur);
    end;

    Root := TJsonObject.Create;
    try
      Root.PutBool('stats_collection_enabled', FCfg.StatsCollectionEnabled);
      Root.PutInt ('sessions',                 Length(Sessions));
      Root.PutInt ('input_tokens',             TotalIn);
      Root.PutInt ('output_tokens',            TotalOut);
      Root.PutInt ('cache_read_tokens',        CacheRead);
      Root.PutInt ('cache_created_tokens',     CacheWrite);
      Root.PutInt ('turns',                    Turns);
      Root.PutInt ('tool_calls',               ToolCalls);
      Root.PutInt ('truncation_bytes_saved',   BytesSaved);
      { Keep-alive requests sent since start (prompt_cache.warm); each is
        a billed call, so the count sits beside the token totals. }
      Root.PutInt ('prompt_cache_warm_pings',  WarmPingCount);

      ProviderArr := TJsonArray.Create;
      try
        for Idx := 0 to ByProvider.Count - 1 do
        begin
          ProviderObj := TJsonObject.Create;
          try
            Key := ByProvider[Idx];
            Cur := Int64(NativeInt(ByProvider.Objects[Idx]));
            ProviderObj.PutStr('provider', Key);
            ProviderObj.PutInt('tokens',   Cur);
            ProviderArr.AddObject(ProviderObj);
          except
            ProviderObj.Free; raise;
          end;
        end;
        Root.PutArray('by_provider', ProviderArr);
      except
        ProviderArr.Free; raise;
      end;

      ModelArr := TJsonArray.Create;
      try
        for Idx := 0 to ByModel.Count - 1 do
        begin
          ModelObj := TJsonObject.Create;
          try
            Key := ByModel[Idx];
            Cur := Int64(NativeInt(ByModel.Objects[Idx]));
            ModelObj.PutStr('model',  Key);
            ModelObj.PutInt('tokens', Cur);
            ModelArr.AddObject(ModelObj);
          except
            ModelObj.Free; raise;
          end;
        end;
        Root.PutArray('by_model', ModelArr);
      except
        ModelArr.Free; raise;
      end;

      Body := Root.ToJSON;
      { Not kept when a reset dropped the cache while the sessions were
        being read: these totals are from before it. }
      StatsCachePut(CacheGen, Body);
      WriteJSON(AResp, 200, WithSuggestStats(Body));
    finally
      Root.Free;
    end;
  finally
    ByProvider.Free;
    ByModel.Free;
  end;
end;

procedure TGatewayServer.HandleStatsReset(AResp: TIdHTTPResponseInfo);
(* POST /v1/stats/reset -- put every saved counter /v1/stats adds up back to
   zero. The Stats tab's Reset button.

   Totals only ever grow, so numbers that are wrong -- builds before the
   provider usage fix added leftover memory to them, in the billions --
   stay wrong for good, and a fresh measurement has nowhere to start from.

   Two kinds of file hold the counters:

     - the gateway's endpoint buckets (ids starting _gateway_): counters and nothing
       else, so they are deleted; the next request through an endpoint
       makes its bucket again from zero;
     - conversations, which carry a stats block beside their transcript:
       the block is emptied and the rest of the file left alone
       (ResetSessionStats). A session with nothing counted is not touched.

   A conversation with a turn running in this process is skipped, not
   waited for: the turn holds the session's lock for as long as the model
   takes, and would write the counters it loaded back anyway. The reply
   says how many were skipped so the page can say so.

   GGatewayStatsLock for the whole pass: it is the lock a finishing turn
   takes to add to a bucket (load, add, save), which must not straddle the
   delete, and it keeps two resets from running at once. The turn locks
   are only ever tried under it, never waited on, so the order cannot
   deadlock.

   Counters another process holds in memory -- a TUI with a session open --
   come back with its next save; nothing here can reach them. *)
var
  Sessions: TSessionMetaArray;
  i, Cleared, Buckets, Skipped: Integer;
  TurnLock: TCriticalSection;
  Root: TJsonObject;
begin
  Cleared := 0; Buckets := 0; Skipped := 0;
  GGatewayStatsLock.Enter;
  try
    Sessions := ListSessions(True);
    for i := 0 to High(Sessions) do
    begin
      if IsGatewayBucketSessionId(Sessions[i].Id) then
      begin
        if DeleteSession(Sessions[i].Id) then Inc(Buckets);
        Continue;
      end;
      if SessionStatsEmpty(Sessions[i].Stats) then Continue;
      TurnLock := SessionTurnLock(Sessions[i].Id);
      if not TurnLock.TryEnter then
      begin
        Inc(Skipped);
        Continue;
      end;
      try
        try
          if ResetSessionStats(Sessions[i].Id) then Inc(Cleared)
          else Inc(Skipped);
        except
          on E: Exception do
          begin
            LogWarn('stats reset: session %s: %s', [Sessions[i].Id, E.Message]);
            Inc(Skipped);
          end;
        end;
      finally
        TurnLock.Leave;
      end;
    end;
  finally
    GGatewayStatsLock.Leave;
  end;

  { The cached /v1/stats body is from before, and so is any answer a
    request is putting together right now: the page asks again at once. }
  StatsCacheDrop;
  { and the next-prompt guesses' counts, which only live in memory }
  SuggestStatsReset;
  GuideStatsReset;

  LogInfo('stats reset: %d session(s) cleared, %d bucket(s) removed, %d skipped',
          [Cleared, Buckets, Skipped]);
  Root := TJsonObject.Create;
  try
    Root.PutBool('ok',               True);
    Root.PutInt ('sessions_reset',   Cleared);
    Root.PutInt ('buckets_removed',  Buckets);
    Root.PutInt ('sessions_skipped', Skipped);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

function TGatewayServer.ReadRequestBody(ARequest: TIdHTTPRequestInfo): string;
var
  Bytes: TBytes;
begin
  Result := '';
  if ARequest.PostStream = nil then Exit;
  ARequest.PostStream.Position := 0;
  SetLength(Bytes, ARequest.PostStream.Size);
  if ARequest.PostStream.Size > 0 then
  begin
    ARequest.PostStream.ReadBuffer(Bytes[0], ARequest.PostStream.Size);
    { Bodies are JSON, UTF-8 by convention -- decode once here so the
      Delphi and FPC builds see the same string. }
    Result := TEncoding.UTF8.GetString(Bytes);
  end;
end;

function SessionMetaJSON(const Meta: TSessionMeta): TJsonObject;
{ Compact metadata view for the session list + lifecycle responses --
  enough for the web UI sidebar without shipping the whole transcript. }
var
  Proj: string;
begin
  Result := TJsonObject.Create;
  Result.PutStr('id',         Meta.Id);
  Result.PutStr('title',      Meta.Title);
  Result.PutInt('created_at', Meta.CreatedAt);
  Result.PutInt('updated_at', Meta.UpdatedAt);
  Result.PutStr('model',      Meta.Model);
  Result.PutStr('provider',   Meta.Provider);
  { The project this conversation is building (PasClaw.Projects.Links):
    its newest link, else desktop-<project>'s own. Absent when none, so
    a client shows an app beside exactly the chats that have one. }
  Proj := ConversationProject(Meta.Id, Meta.Project);
  if Proj <> '' then Result.PutStr('project', Proj);
  { When it was pinned to the top of the chat lists; absent when it is
    not. The list itself stays newest-first: clients draw the pinned ones
    above the rest, newest pin first. }
  if Meta.PinnedAt > 0 then Result.PutInt('pinned_at', Meta.PinnedAt);
end;

{ One entry of the web UI's tool_details array as raw JSON. Entries are
  either a structure (the cards for that turn) or null, and there is no
  generic raw accessor on TJsonArray, so try both shapes and fall back to
  null rather than dropping the array on an unexpected element. }
function ToolDetailEntryRaw(Arr: TJsonArray; Index: Integer): string;
var
  O: TJsonObject;
  A: TJsonArray;
begin
  Result := 'null';
  if Arr = nil then Exit;
  A := Arr.ItemArray(Index);
  if A <> nil then
  try
    Exit(A.ToJSON);
  finally
    A.Free;
  end;
  O := Arr.ItemObject(Index);
  if O <> nil then
  try
    Exit(O.ToJSON);
  finally
    O.Free;
  end;
end;

procedure TGatewayServer.MergeToolDetailFromBody(S: TSession; const Body: string);
(* Take only what the web UI owns out of a PUT body -- the opaque tool-detail
   blob -- and REINDEX it onto the transcript we kept.

   The blob is index-aligned to what the browser displays: a flat list of
   user and assistant turns. S.Messages is deliberately the agent's
   transcript, which interleaves system and tool turns and assistant turns
   carrying tool_calls. Storing the array unchanged passes the store's
   count guard and still lands every card on the wrong message -- entry 2
   means "the third thing the user saw", not "S.Messages[2]". After a
   tool-using turn the cards attach to the wrong assistant turn or vanish.
   (Codex P2 on #556.)

   So walk the retained transcript, and hand each user/assistant turn the
   next blob entry in order; everything else gets null. The flattened view
   is exactly the subsequence of user/assistant turns, so ordinal N in the
   blob belongs to the Nth such turn -- that mapping is what makes this
   recoverable rather than guesswork. *)
var
  BodyObj: TJsonObject;
  TDArr, Out_: TJsonArray;
  i, Flat: Integer;
begin
  BodyObj := TJsonObject.Parse(Body);
  if BodyObj = nil then Exit;
  try
    TDArr := BodyObj.ChildArray('tool_details');
    if TDArr = nil then Exit;
    try
      Out_ := TJsonArray.Create;
      try
        Flat := 0;
        for i := 0 to High(S.Messages) do
        begin
          if S.Messages[i].Role in [mrUser, mrAssistant] then
          begin
            if Flat < TDArr.Count then
              Out_.AddRaw(ToolDetailEntryRaw(TDArr, Flat))
            else
              Out_.AddRaw('null');
            Inc(Flat);
          end
          else
            Out_.AddRaw('null');
        end;
        S.ToolDetail := Out_.ToJSON;
      finally
        Out_.Free;
      end;
    finally
      TDArr.Free;
    end;
  finally
    BodyObj.Free;
  end;
end;

procedure TGatewayServer.SaveSessionFromBody(S: TSession; const Body: string);
var
  Title, Model: string;
  BodyObj: TJsonObject;
  TDArr: TJsonArray;
begin
  { ChatBodyToMessages owns the JSON parse (and raises EArgumentException
    on bad input, which the callers map to 400); it lives in the store
    unit so it's unit-testable without binding an HTTP listener. }
  S.Messages := ChatBodyToMessages(Body, Title, Model);

  { Optional opaque tool-detail blob (web UI card bodies). Parsed separately
    -- it is NOT part of the transcript, so it never reaches the model and
    doesn't trip the rich-turn overwrite guard. The body already validated
    as JSON above; guard the re-parse anyway. }
  S.ToolDetail := '';
  try
    BodyObj := TJsonObject.Parse(Body);
    if BodyObj <> nil then
    try
      TDArr := BodyObj.ChildArray('tool_details');
      if TDArr <> nil then
      try
        S.ToolDetail := TDArr.ToJSON;
      finally
        TDArr.Free;
      end;
    finally
      BodyObj.Free;
    end;
  except
    { absent / malformed -- leave ToolDetail empty }
  end;

  if Title <> '' then S.Meta.Title := Title;
  S.AutoTitle;                          { derive from first user turn if still blank }
  if Model <> '' then S.Meta.Model := Model
  else if S.Meta.Model = '' then S.Meta.Model := FCfg.DefaultModel;
  if (S.Meta.Provider = '') and (FProvider <> nil) then
    S.Meta.Provider := FProvider.GetName;
  { A PUT to an id that wasn't on disk yet (new web chat) loads as a
    Default meta with CreatedAt=0 -- stamp it so listing sorts sanely. }
  if S.Meta.CreatedAt = 0 then S.Meta.CreatedAt := DateTimeToUnix(Now, False);
  S.Touch;
  S.Save;
end;

procedure TGatewayServer.HandleSessionsList(AResp: TIdHTTPResponseInfo);
var
  Metas: TSessionMetaArray;
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  i: Integer;
begin
  { Exclude the synthetic _gateway_* stat buckets -- those aren't real
    conversations and would clutter the sidebar (same rule the TUI uses). }
  Metas := ListSessions(False);
  Root := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    for i := 0 to High(Metas) do
    begin
      Item := SessionMetaJSON(Metas[i]);   { AddObject takes ownership (var param) }
      Arr.AddObject(Item);
    end;
    Root.PutArray('sessions', Arr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleSessionCreate(ARequest: TIdHTTPRequestInfo;
                                             AResp: TIdHTTPResponseInfo);
var
  S: TSession;
  Root: TJsonObject;
begin
  S := TSession.Create('');     { mint a fresh, safe id }
  try
    try
      SaveSessionFromBody(S, ReadRequestBody(ARequest));
    except
      on E: EArgumentException do
      begin
        WriteJSON(AResp, 400, '{"error":"' + JsonEscape(E.Message) + '"}');
        Exit;
      end;
    end;
    Root := SessionMetaJSON(S.Meta);
    try
      WriteJSON(AResp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
  finally
    S.Free;
  end;
end;

(* One transcript message for a session-reading client, tool work
   included.

   Both session readers used to serialise role + content and nothing
   else, which quietly made the stored record unreconstructable from
   outside: an assistant turn's tool CALLS (name and arguments) and the
   ids pairing results to them are on disk -- MessageToJSON writes them,
   the model needs them -- but a client reading the route got a
   transcript with the work cut out. The web UI papered over it with its
   own tool_details blob; the desktop, which lets the gateway own the
   conversation, had nothing to rebuild its tool cards from on reload.

   The calls are flattened to {id, name, args}: the nested OpenAI
   function shape exists for providers, and a reader rendering a card
   should not need to know it. provider_signature stays private -- it is
   plumbing between us and Gemini, not part of the conversation.

   Each call, and each tool turn, also carries `line`: the one-line
   summary the live stream showed for it ("⏺ project(app notes)",
   "  ⎿ wrote 3 files"), made by the same ToolView functions. A reader
   that redraws a reopened turn then titles its cards exactly as they
   were titled while the turn ran, instead of keeping its own copy of
   how each tool is summarised. A failed call's result is stored as
   "ERROR: <why>" (the tool loop's form), and is summarised as the
   failure it was. *)
function TranscriptMessageJSON(const M: TMessage): TJsonObject;
const
  ErrPrefix = 'ERROR: ';
var
  Calls: TJsonArray;
  C: TJsonObject;
  i: Integer;
begin
  Result := TJsonObject.Create;
  Result.PutStr('role',    MsgRoleToString(M.Role));
  Result.PutStr('content', M.Content);
  if M.Name <> ''       then Result.PutStr('name',         M.Name);
  if M.ToolCallId <> '' then Result.PutStr('tool_call_id', M.ToolCallId);
  if Length(M.ToolCalls) > 0 then
  begin
    Calls := TJsonArray.Create;
    for i := 0 to High(M.ToolCalls) do
    begin
      C := TJsonObject.Create;
      C.PutStr('id',   M.ToolCalls[i].Id);
      C.PutStr('name', M.ToolCalls[i].Func.Name);
      C.PutStr('args', M.ToolCalls[i].Func.Arguments);
      C.PutStr('line', FormatToolCallLine(M.ToolCalls[i].Func.Name,
                                          M.ToolCalls[i].Func.Arguments));
      Calls.AddObject(C);
    end;
    Result.PutArray('tool_calls', Calls);
  end;
  { What the model thought in this round -- before these calls, or before
    this answer -- for a reader to show there. The provider's own
    reasoning blob (reasoning_carry) stays private, as provider_signature
    does. }
  if M.Thinking <> '' then Result.PutStr('thinking', M.Thinking);
  if M.Role = mrTool then
  begin
    if Copy(M.Content, 1, Length(ErrPrefix)) = ErrPrefix then
      Result.PutStr('line', FormatToolResultLine(M.Name, '',
        Copy(M.Content, Length(ErrPrefix) + 1, MaxInt)))
    else
      Result.PutStr('line', FormatToolResultLine(M.Name, M.Content, ''));
  end;
end;

procedure TGatewayServer.HandleSessionItem(const Doc: string;
                                           ARequest: TIdHTTPRequestInfo;
                                           AResp: TIdHTTPResponseInfo);
var
  Id, ExportBody, ExportErr: string;
  S: TSession;
  Root, MsgObj: TJsonObject;
  Arr: TJsonArray;
  i, Stopped: Integer;
  LogTotal, Offset, Limit: Integer;
  LogMsgs, AddedMsgs, NewMsgs: TMessageArray;
  PutBody, PutTitle, PutModel: string;
  WasLogged: Boolean;
begin
  Id := Copy(Doc, Length('/v1/sessions/') + 1, MaxInt);

  { GET /v1/sessions/<id>/export[?format=md] -- portable download. Default is
    the raw session JSON (already the OpenAI-messages interchange shape);
    format=md renders a human-readable Markdown transcript. }
  if (ARequest.Command = 'GET') and (Length(Id) > 7)
     and (Copy(Id, Length(Id) - 6, 7) = '/export') then
  begin
    Id := Copy(Id, 1, Length(Id) - 7);
    if not IsSafeSessionId(Id) then
    begin
      WriteJSON(AResp, 400, '{"error":"bad session id"}');
      Exit;
    end;
    if LowerCase(ARequest.Params.Values['format']) = 'md' then
    begin
      if not ExportSessionMarkdown(Id, ExportBody, ExportErr) then
      begin
        WriteJSON(AResp, 404, '{"error":"' + JsonEscape(ExportErr) + '"}');
        Exit;
      end;
      AResp.ResponseNo := 200;
      AResp.ContentType := 'text/markdown; charset=utf-8';
      AResp.CharSet := 'utf-8';
      AResp.ContentDisposition := 'attachment; filename="' + Id + '.md"';
      WriteBodyStream(AResp, ExportBody);
    end
    else
    begin
      { The full RECORD when one exists, the live file otherwise -- a
        compacted session's live file is a summary plus the tail, and a
        download that omits everything compaction removed is not an
        export. Meta and tool details come through verbatim. }
      if not ExportSessionJSON(Id, ExportBody, ExportErr) then
      begin
        WriteJSON(AResp, 404, '{"error":"' + JsonEscape(ExportErr) + '"}');
        Exit;
      end;
      AResp.ResponseNo := 200;
      AResp.ContentType := 'application/json; charset=utf-8';
      AResp.CharSet := 'utf-8';
      AResp.ContentDisposition := 'attachment; filename="' + Id + '.json"';
      WriteBodyStream(AResp, ExportBody);
    end;
    Exit;
  end;

  if (ARequest.Command = 'PUT') and (Length(Id) > 4)
     and (Copy(Id, Length(Id) - 3, 4) = '/pin') then
  begin
    HandleSessionPin(Copy(Id, 1, Length(Id) - 4), ARequest, AResp);
    Exit;
  end;

  if not IsSafeSessionId(Id) then
  begin
    WriteJSON(AResp, 400, '{"error":"bad session id"}');
    Exit;
  end;

  if ARequest.Command = 'DELETE' then
  begin
    { A deleted chat's scripts do not go on acting through tools -- whether
      or not the chat was ever saved. }
    Stopped := StopBackgroundScriptsOfSession(Id);
    if Stopped > 0 then
      LogInfo('sessions: %s deleted -- %d background script(s) of it stopped', [Id, Stopped]);
    if DeleteSession(Id) then
      WriteJSON(AResp, 200, '{"deleted":true}')
    else
      WriteJSON(AResp, 404, '{"error":"not found"}');
    Exit;
  end;

  if ARequest.Command = 'PUT' then
  begin
    S := TSession.Create(Id);     { loads if present; new handle otherwise }
    try
      { Refuse to overwrite a rich agent transcript (tool/system turns or
        assistant tool_calls) from the web UI's flattened view -- doing so
        would strip the structure terminal resume needs. The web UI forks
        to a new session on 409. New/plain sessions fall through. }
      (* Rich transcript present: MERGE rather than refuse.

         The 409 existed to prevent LOSS -- a flattened user/assistant PUT
         would strip the tool turns terminal resume needs. But refusing is a
         blunt instrument: the web UI's only recourse is to fork into a new
         session, so a browser talking to a session the agent also writes
         would spawn a fresh session every single turn.

         Nothing about the flattened body is worth losing the rich messages
         for, and nothing about the rich messages makes the body worthless:
         the two carry different things. Keep the stored transcript, take the
         parts the web UI genuinely owns -- tool_details, the card bodies it
         renders on reload -- and, from its message array, only the turns
         the gateway never saw (MergeFlatTurnsIntoRich below). No loss, no
         409, no fork.

         New and plain sessions fall through to the full overwrite, which is
         the path that was always correct for them. *)
      if S.MetaExists and SessionHasRichTurns(S.Messages) then
      begin
        try
          PutBody := ReadRequestBody(ARequest);
          (* A turn the client added that the gateway never saw (a Gemini
             Live turn, spoken in the browser or Studio) is merged into
             the stored transcript where the client has it, as plain
             messages, instead of being dropped with the rest of the
             flattened view (MergeFlatTurnsIntoRich). *)
          AddedMsgs := MergeFlatTurnsIntoRich(S.Messages,
            ChatBodyToMessages(PutBody, PutTitle, PutModel), NewMsgs);
          if Length(NewMsgs) > 0 then
          begin
            WasLogged := S.Meta.LoggedCount >= Length(S.Messages);
            S.Messages := AddedMsgs;
            { the record is append-only: the new turns go at its end }
            if WasLogged then
              S.Meta.LoggedCount := Length(S.Messages) - Length(NewMsgs) +
                AppendSessionLog(S.Meta.Id, NewMsgs);
            LogInfo('sessions: %s -- %d message(s) a client added kept with the agent''s transcript',
                    [Id, Length(NewMsgs)]);
          end;
          MergeToolDetailFromBody(S, PutBody);
        except
          on E: EArgumentException do
          begin
            WriteJSON(AResp, 400, '{"error":"' + JsonEscape(E.Message) + '"}');
            Exit;
          end;
        end;
        S.Touch;
        S.Save;
        Root := SessionMetaJSON(S.Meta);
        try
          WriteJSON(AResp, 200, Root.ToJSON);
        finally
          Root.Free;
        end;
        Exit;
      end;
      try
        SaveSessionFromBody(S, ReadRequestBody(ARequest));
      except
        on E: EArgumentException do
        begin
          WriteJSON(AResp, 400, '{"error":"' + JsonEscape(E.Message) + '"}');
          Exit;
        end;
      end;
      Root := SessionMetaJSON(S.Meta);
      try
        WriteJSON(AResp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
    finally
      S.Free;
    end;
    Exit;
  end;

  (* GET ?full=1[&offset=&limit=] -- a window into the RECORD.

     The plain GET below returns the live transcript, which is the
     model's working context and therefore whatever survived the last
     compaction. That is the right answer for a resume and the wrong
     one for a reader: a conversation that has compacted once shows
     the reader its summary and the last few dozen turns, and the rest
     reads as though it never happened.

     ?full=1 reads the append-only log instead, windowed, because the
     whole point of the log is that it grows without bound and a
     client that asks for all of it is back where it started -- the
     desktop measured 10.4 s and 2.1 MB to open a 1500-turn chat.
     Callers page backwards: ask with no offset for the newest `limit`
     messages, then walk `offset` down using the `total` that comes
     back.

     Falls through to the live transcript when there is no log, so a
     session recorded before this existed still answers. *)
  if (ARequest.Command = 'GET') and
     (Trim(ARequest.Params.Values['full']) <> '') and
     (Trim(ARequest.Params.Values['full']) <> '0') then
  begin
    LogTotal := SessionLogCount(Id);
    if LogTotal > 0 then
    begin
      Limit := StrToIntDef(Trim(ARequest.Params.Values['limit']), 200);
      if Limit <= 0 then Limit := 200;
      if Limit > 2000 then Limit := 2000;
      { No offset means the NEWEST window -- what a reader opening a
        conversation wants, and the one page that is always worth
        fetching first. }
      if Trim(ARequest.Params.Values['offset']) = '' then
      begin
        Offset := LogTotal - Limit;
        if Offset < 0 then Offset := 0;
      end
      else
        Offset := StrToIntDef(Trim(ARequest.Params.Values['offset']), 0);
      if Offset < 0 then Offset := 0;

      LogMsgs := ReadSessionLog(Id, Offset, Limit, LogTotal);
      Root := TJsonObject.Create;
      try
        Root.PutStr('id', Id);
        Root.PutInt('total',  LogTotal);
        Root.PutInt('offset', Offset);
        Root.PutInt('count',  Length(LogMsgs));
        Arr := TJsonArray.Create;
        for i := 0 to High(LogMsgs) do
        begin
          MsgObj := TranscriptMessageJSON(LogMsgs[i]);
          Arr.AddObject(MsgObj);
        end;
        Root.PutArray('messages', Arr);
        WriteJSON(AResp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
      Exit;
    end;
    { No log: fall through and answer from the live transcript, which
      is all a pre-log session ever had. }
  end;

  { GET -- return metadata + the full message transcript. }
  S := TSession.Create(Id);
  try
    (* ?if_absent=empty -- "give me this conversation, empty if it is new".

       A client that keeps a conversation per THING rather than per
       session -- the desktop keeps one per project and one for its
       shell -- asks for a transcript that legitimately does not exist
       yet on first use. A 404 is the right answer to "does this
       exist"; it is the wrong answer to "open this", and it paints the
       console red on an ordinary first run, which trains people to
       ignore the colour that is supposed to mean something.

       Opt-in, because 404 IS the useful answer for callers probing
       existence, and changing it underneath them would be worse than
       the noise. *)
    if not S.MetaExists then
    begin
      if SameText(Trim(ARequest.Params.Values['if_absent']), 'empty') then
      begin
        WriteJSON(AResp, 200,
          '{"id":"' + JsonEscape(Id) + '","messages":[],"new":true}');
        Exit;
      end;
      WriteJSON(AResp, 404, '{"error":"not found"}');
      Exit;
    end;
    Root := SessionMetaJSON(S.Meta);
    try
      Arr := TJsonArray.Create;
      for i := 0 to High(S.Messages) do
      begin
        MsgObj := TranscriptMessageJSON(S.Messages[i]);
        Arr.AddObject(MsgObj);
      end;
      Root.PutArray('messages', Arr);
      { Opaque tool-detail blob for the web UI to rehydrate expandable card
        bodies on reload. Absent for TUI/agent-created sessions. }
      if Trim(S.ToolDetail) <> '' then
        Root.PutRaw('tool_details', S.ToolDetail);
      WriteJSON(AResp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
  finally
    S.Free;
  end;
end;

procedure TGatewayServer.HandleSessionPin(const Id: string;
                                          ARequest: TIdHTTPRequestInfo;
                                          AResp: TIdHTTPResponseInfo);
var
  Body: TJsonObject;
  Pinned: Boolean;
  PinnedAt: Int64;
  S: TSession;
  Root: TJsonObject;
begin
  if not IsSafeSessionId(Id) then
  begin
    WriteJSON(AResp, 400, '{"error":"bad session id"}');
    Exit;
  end;
  Body := nil;
  try
    Body := TJsonObject.Parse(ReadRequestBody(ARequest));
  except
    Body := nil;
  end;
  if (Body = nil) or (not Body.Has('pinned')) then
  begin
    Body.Free;
    WriteJSON(AResp, 400, '{"error":"body must carry \"pinned\": true or false"}');
    Exit;
  end;
  try
    Pinned := Body.GetBool('pinned', False);
  finally
    Body.Free;
  end;
  if SessionPath(Id) = '' then
  begin
    WriteJSON(AResp, 400, '{"error":"bad session id"}');
    Exit;
  end;
  if not FileExists(SessionPath(Id)) then
  begin
    WriteJSON(AResp, 404, '{"error":"not found"}');
    Exit;
  end;
  if not SetSessionPinned(Id, Pinned, PinnedAt) then
  begin
    { There a moment ago: deleted meanwhile. }
    WriteJSON(AResp, 404, '{"error":"not found"}');
    Exit;
  end;
  S := TSession.Create(Id);
  try
    Root := SessionMetaJSON(S.Meta);
    try
      WriteJSON(AResp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
  finally
    S.Free;
  end;
end;

procedure TGatewayServer.HandleSessionsSearch(ARequest: TIdHTTPRequestInfo;
                                              AResp: TIdHTTPResponseInfo);
const
  DefaultK = 20;
  MaxK     = 50;
var
  Query: string;
  K, i: Integer;
  Idx: ISessionSearchIndex;
  Hits: TSessionChatHitArray;
  Root, Item: TJsonObject;
  Arr: TJsonArray;
begin
  Query := Trim(ARequest.Params.Values['q']);
  if Query = '' then
  begin
    WriteJSON(AResp, 400, '{"error":"missing query parameter: q"}');
    Exit;
  end;
  K := StrToIntDef(ARequest.Params.Values['k'], DefaultK);
  if K < 1    then K := DefaultK;
  if K > MaxK then K := MaxK;
  if not DirectoryExists(SessionsDir) then
  begin
    WriteJSON(AResp, 200, '{"hits":[]}');
    Exit;
  end;
  SetLength(Hits, 0);
  Idx := NewSessionSearchIndex;
  { The index the session_search tool keeps, same file. Without SQLite
    there is none: the caller still has its own search by title. }
  if not Idx.Open(JoinPath(SessionsDir, '.search.db')) then
  begin
    WriteJSON(AResp, 200, '{"hits":[],"unavailable":"' +
      JsonEscape(SqliteOpenFailureReason(Idx.LastError)) + '"}');
    Idx := nil;
    Exit;
  end;
  try
    Idx.Sync;
    { K chats, not K messages: the index ranks messages, and one chat
      with many matches would otherwise use up the whole limit. }
    Hits := SearchSessionChats(Idx, Query, K);
  finally
    Idx := nil;
  end;
  Root := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    for i := 0 to High(Hits) do
    begin
      { The stats buckets are not conversations; the list hides them too. }
      if IsGatewayBucketSessionId(Hits[i].Best.Id) then Continue;
      Item := TJsonObject.Create;
      Item.PutStr('id',      Hits[i].Best.Id);
      Item.PutStr('title',   Hits[i].Best.Title);
      Item.PutInt('msg',     Hits[i].Best.Msg);
      Item.PutStr('role',    Hits[i].Best.Role);
      Item.PutStr('snippet', Hits[i].Best.Snippet);
      { how many messages of the chat matched; "matches_more" when the
        search stopped counting before the index ran out }
      Item.PutInt('matches', Hits[i].Matches);
      if not Hits[i].Exact then Item.PutBool('matches_more', True);
      Arr.AddObject(Item);
    end;
    Root.PutArray('hits', Arr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleSessionsImport(ARequest: TIdHTTPRequestInfo;
                                              AResp: TIdHTTPResponseInfo);
var
  Body, Err: string;
  Ids: TImportedIds;
  N, i: Integer;
  Root: TJsonObject;
  Arr: TJsonArray;
begin
  Body := ReadRequestBody(ARequest);
  if Trim(Body) = '' then
  begin
    WriteJSON(AResp, 400, '{"error":"empty body -- POST the export file content"}');
    Exit;
  end;
  N := ImportSessions(Body, Ids, Err);
  if N = 0 then
  begin
    if Err = '' then Err := 'nothing importable found';
    WriteJSON(AResp, 400, '{"error":"' + JsonEscape(Err) + '"}');
    Exit;
  end;
  Root := TJsonObject.Create;
  try
    Root.PutInt('imported', N);
    Arr := TJsonArray.Create;
    for i := 0 to High(Ids) do Arr.AddStr(Ids[i]);
    Root.PutArray('ids', Arr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleSessionsImportDir(ARequest: TIdHTTPRequestInfo;
                                                 AResp: TIdHTTPResponseInfo);
var
  Body, DirPath, Err, Reason: string;
  Ids: TImportedIds;
  N, i: Integer;
  Req, Root: TJsonObject;
  Arr: TJsonArray;
begin
  Body := ReadRequestBody(ARequest);
  DirPath := '';
  if Trim(Body) <> '' then
  begin
    try Req := TJsonObject.Parse(Body); except Req := nil; end;
    if Req <> nil then
    try
      DirPath := Trim(Req.GetStr('path', ''));
    finally
      Req.Free;
    end;
  end;
  if DirPath = '' then
  begin
    WriteJSON(AResp, 400,
      '{"error":"import-dir needs a "path" (an OpenCode data directory on the gateway host)"}');
    Exit;
  end;
  { The gateway's invariant is that an HTTP client cannot read arbitrary host
    paths -- every /v1/fs handler gates on CanReadPathHTTP first. This route
    reads message files and PERSISTS them as sessions the same client can then
    fetch back, so skipping the gate would hand any caller (and, when no token
    is configured, any unauthenticated caller) an arbitrary-file-read
    primitive. Gate BEFORE the existence check so the response can't be used
    to probe for paths outside the sandbox either. }
  if not CanReadPathHTTP(DirPath, Reason) then
  begin
    WriteJSON(AResp, 403, '{"error":"' + JsonEscape(Reason) + '"}');
    Exit;
  end;
  if not DirectoryExists(DirPath) then
  begin
    WriteJSON(AResp, 404,
      '{"error":"no such directory on the gateway host: ' + JsonEscape(DirPath) + '"}');
    Exit;
  end;
  N := ImportOpenCodeDir(DirPath, Ids, Err);
  if N = 0 then
  begin
    if Err = '' then Err := 'nothing importable found';
    WriteJSON(AResp, 400, '{"error":"' + JsonEscape(Err) + '"}');
    Exit;
  end;
  Root := TJsonObject.Create;
  try
    Root.PutInt('imported', N);
    Arr := TJsonArray.Create;
    for i := 0 to High(Ids) do Arr.AddStr(Ids[i]);
    Root.PutArray('ids', Arr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleVaultSearch(ARequest: TIdHTTPRequestInfo;
                                           AResp: TIdHTTPResponseInfo);
var
  Query, Err: string;
  Limit, i: Integer;
  Results: TVaultResultArray;
  Root, Item: TJsonObject;
  Arr: TJsonArray;
begin
  Query := Trim(ARequest.Params.Values['q']);
  if Query = '' then
  begin
    WriteJSON(AResp, 400, '{"error":"missing query: ?q="}');
    Exit;
  end;
  Limit := StrToIntDef(ARequest.Params.Values['limit'], 20);
  if Limit < 1 then Limit := 1;
  if Limit > 50 then Limit := 50;
  if not SearchVault(Query, Limit, Results, Err) then
  begin
    WriteJSON(AResp, 502, '{"error":"' + JsonEscape(Err) + '"}');
    Exit;
  end;
  Root := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    for i := 0 to High(Results) do
    begin
      Item := TJsonObject.Create;
      Item.PutStr('slug',        Results[i].Slug);
      Item.PutStr('displayName', Results[i].DisplayName);
      Item.PutStr('summary',     Results[i].Summary);
      Item.PutStr('category',    Results[i].Category);
      Item.PutStr('tags',        Results[i].Tags);
      Item.PutStr('repoUrl',     Results[i].RepoURL);
      Item.PutStr('version',     Results[i].Version);
      Arr.AddObject(Item);
    end;
    Root.PutArray('results', Arr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleVaultGet(const Doc: string;
                                        AResp: TIdHTTPResponseInfo);
var
  Slug, Err: string;
  Detail: TVaultDetail;
  Root: TJsonObject;
begin
  Slug := Copy(Doc, Length('/v1/vault/') + 1, MaxInt);
  { Slugs are flat identifiers -- refuse any path-y input. }
  if (Slug = '') or (Pos('/', Slug) > 0) or (Pos('\', Slug) > 0) or
     (Pos('..', Slug) > 0) then
  begin
    WriteJSON(AResp, 400, '{"error":"bad slug"}');
    Exit;
  end;
  if not GetVaultEntry(Slug, Detail, Err) then
  begin
    if Err = 'not found' then WriteJSON(AResp, 404, '{"error":"not found"}')
    else WriteJSON(AResp, 502, '{"error":"' + JsonEscape(Err) + '"}');
    Exit;
  end;
  Root := TJsonObject.Create;
  try
    Root.PutStr ('slug',                Detail.Slug);
    Root.PutStr ('displayName',         Detail.DisplayName);
    Root.PutStr ('summary',             Detail.Summary);
    Root.PutStr ('descriptionMarkdown', Detail.DescriptionMarkdown);
    Root.PutStr ('category',            Detail.Category);
    Root.PutStr ('tags',                Detail.Tags);
    Root.PutStr ('repoUrl',             Detail.RepoURL);
    Root.PutStr ('homepageUrl',         Detail.HomepageURL);
    Root.PutStr ('license',             Detail.License);
    Root.PutStr ('delphiVersions',      Detail.DelphiVersions);
    Root.PutStr ('packageManager',      Detail.PackageManager);
    Root.PutStr ('installSnippet',      Detail.InstallSnippet);
    Root.PutStr ('latestVersion',       Detail.LatestVersion);
    Root.PutInt ('viewCount',           Detail.ViewCount);
    Root.PutBool('blocked',             Detail.Blocked);
    Root.PutBool('suspicious',          Detail.Suspicious);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

{$IFDEF FPC}{$IFDEF UNIX}
function CRealPath(path: PAnsiChar; resolved_path: PAnsiChar): PAnsiChar; cdecl;
  external 'c' name 'realpath';

(* Canonical, symlink-resolved absolute path, or '' if it cannot be
   resolved (e.g. the path does not exist). ExpandFileName only
   normalises `.`/`..` lexically -- it does NOT follow symlinks, so a
   browseable alias whose target is the config file slips past a purely
   lexical compare. realpath(3) collapses every link in the chain. *)
function CanonicalPath(const P: string): string;
var
  Buf: array[0..4095] of AnsiChar;  { PATH_MAX on Linux }
begin
  if CRealPath(PAnsiChar(AnsiString(P)), @Buf[0]) <> nil then
    Result := string(PAnsiChar(@Buf[0]))
  else
    Result := '';
end;

{ True when A and B name the same underlying file. FpStat follows
  symlinks, so this also catches a hardlink to the config file (which
  realpath cannot, since a hardlink has its own canonical name). }
function SameInode(const A, B: string): Boolean;
var
  SA, SB: Stat;
begin
  Result := (FpStat(AnsiString(A), SA) = 0) and (FpStat(AnsiString(B), SB) = 0)
            and (SA.st_dev = SB.st_dev) and (SA.st_ino = SB.st_ino);
end;
{$ENDIF}{$ENDIF}

{$IFNDEF FPC}{$IFDEF POSIX}
(* Delphi targeting macOS or Linux.

   Without this arm, Delphi-POSIX builds matched NEITHER the FPC+UNIX
   block above nor the MSWINDOWS block below, so CanonicalPath simply
   did not exist there. Every call site is guarded, so the unit still
   compiled -- and the guard silently degraded to a lexical compare on
   a platform this project ships (the Studio project targets OSX64).
   That is the exact symlink bypass PR #280 closed for FPC-Unix, left
   open on a supported target because the platform matrix was written
   as "FPC-Unix or Windows" rather than "POSIX or Windows".

   Same realpath(3) as the FPC arm; only the binding differs. Delphi
   exposes it through Posix.Stdlib, which PasClaw.Platform already
   uses, so this adds no new dependency. *)
function CanonicalPath(const P: string): string;
var
  Buf: array[0..4095] of AnsiChar;   { PATH_MAX }
  R:   MarshaledAString;
begin
  Result := '';
  if P = '' then Exit;
  R := realpath(MarshaledAString(AnsiString(P)), @Buf[0]);
  if R <> nil then
    Result := string(AnsiString(PAnsiChar(@Buf[0])));
end;

{ SameInode has no Delphi-POSIX counterpart here on purpose. It exists
  to catch a HARDLINK, which realpath cannot resolve, and adding a
  second untested platform binding for the rarer case would trade a
  known gap for an unknown one. Recorded rather than implied: on
  Delphi-POSIX a hardlink to a secret file is still caught only
  lexically. }
{$ENDIF}{$ENDIF}

{$IFDEF MSWINDOWS}
(* Windows equivalent of the realpath() branch above.

   Windows resolves aliases through REPARSE POINTS -- directory
   junctions, symlinks, mount points -- and ExpandFileName does not
   follow any of them. Without this, a junction anywhere inside a
   browsable path could point at $PASCLAW_HOME/oauth (or at
   config.json), PathInsideDirectory would compare the harmless alias,
   and TFileStream would then happily follow the reparse point and
   serve the secret. That is the same bypass PR #280 closed on Unix;
   the canonicalisation was simply never written for Windows, so BOTH
   the config-file check and the OAuth directory check inherited the
   hole.

   GetFinalPathNameByHandleW resolves the whole chain. The handle is
   opened with dwDesiredAccess = 0 (query only, no read rights needed)
   and FILE_FLAG_BACKUP_SEMANTICS, which is what permits opening a
   DIRECTORY handle at all -- without it the oauth-directory case fails
   and silently degrades to the lexical compare.

   The function is PasClaw-prefixed rather than named after the API:
   recent Winapi.Windows declares GetFinalPathNameByHandleW itself, and
   an identically-named local declaration would shadow it silently. A
   distinct name means the two can never be confused for one another,
   and older FPC Windows headers that lack it are still covered.

   Compiled for win32 with FPC by `make xp`; not compiled with Delphi
   here. It fails safe -- any failure returns '' and the caller keeps the
   lexical path. *)
const
  FILE_FLAG_BACKUP_SEMANTICS_ = $02000000;
  FILE_NAME_NORMALIZED_       = $00000000;

type
  TGetFinalPathNameByHandleW = function(hFile: THandle; lpszFilePath: PWideChar;
                                        cchFilePath, dwFlags: DWORD): DWORD; stdcall;

var
  { Looked up at run time, not imported: Windows XP has no
    GetFinalPathNameByHandleW, and a static import of it would stop the
    whole program from loading there. Absent, CanonicalPath returns ''
    and the caller keeps the lexical path. }
  GGetFinalPath: TGetFinalPathNameByHandleW = nil;
  GGetFinalPathLooked: Boolean = False;

function PC_GetFinalPathNameByHandleW(hFile: THandle; lpszFilePath: PWideChar;
                                      cchFilePath, dwFlags: DWORD): DWORD;
begin
  if not GGetFinalPathLooked then
  begin
    GGetFinalPath := TGetFinalPathNameByHandleW(
      GetProcAddress(GetModuleHandle('kernel32.dll'), PAnsiChar('GetFinalPathNameByHandleW')));
    GGetFinalPathLooked := True;
  end;
  if Assigned(GGetFinalPath) then
    Result := GGetFinalPath(hFile, lpszFilePath, cchFilePath, dwFlags)
  else
    Result := 0;
end;

function CanonicalPath(const P: string): string;
var
  H: THandle;
  Buf: array[0..1023] of WideChar;
  N: DWORD;
  S: string;
begin
  Result := '';
  if P = '' then Exit;
  H := CreateFileW(PWideChar(WideString(P)), 0,
                   FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE,
                   nil, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS_, 0);
  if H = INVALID_HANDLE_VALUE then Exit;
  try
    N := PC_GetFinalPathNameByHandleW(H, @Buf[0], Length(Buf) - 1,
                                      FILE_NAME_NORMALIZED_);
    if (N = 0) or (N >= DWORD(Length(Buf))) then Exit;
    Buf[N] := #0;
    S := string(WideString(PWideChar(@Buf[0])));
  finally
    CloseHandle(H);
  end;
  { The API returns the \\?\ extended-length form; normalise it back so
    the result compares against ordinary paths. \\?\UNC\srv\share is the
    network spelling and becomes \\srv\share. }
  if Copy(S, 1, 4) = '\\?\' then
  begin
    Delete(S, 1, 4);
    if Copy(S, 1, 4) = 'UNC\' then S := '\\' + Copy(S, 5, MaxInt);
  end;
  Result := S;
end;
{$ENDIF}

function IsRestrictedFsPath(const Path: string): Boolean;
var
  Full, CfgFull, Base, OAuthDir: string;
  {$IF DEFINED(MSWINDOWS) or DEFINED(UNIX) or DEFINED(POSIX)}CP: string;{$IFEND}
begin
  Result := False;
  if Path = '' then Exit;
  try Full := ExpandFileName(Path); except Full := Path; end;
  { Exact match against the resolved config file, so an operator who moved
    it via $PASCLAW_CONFIG (a non-"config.json" name) is still covered. }
  try CfgFull := ExpandFileName(GetConfigPath); except CfgFull := GetConfigPath; end;
  {$IFDEF FPC}{$IFDEF UNIX}
  { PR #280 Codex P1: an innocuously-named symlink (notes.txt ->
    $PASCLAW_CONFIG) or a hardlink would pass the lexical + basename
    checks below, and HandleFSRead's TFileStream follows it to serve the
    cleartext config. Catch the link by inode, and run the checks below
    against the symlink-resolved target rather than the lexical name. }
  if SameInode(Path, GetConfigPath) then Exit(True);
  CP := CanonicalPath(Path);
  if CP <> '' then Full := CP;
  CP := CanonicalPath(GetConfigPath);
  if CP <> '' then CfgFull := CP;
  {$ENDIF}{$ENDIF}
  {$IFNDEF FPC}{$IFDEF POSIX}
  { Same resolution for Delphi on macOS / Linux. }
  CP := CanonicalPath(Path);
  if CP <> '' then Full := CP;
  CP := CanonicalPath(GetConfigPath);
  if CP <> '' then CfgFull := CP;
  {$ENDIF}{$ENDIF}
  {$IFDEF MSWINDOWS}
  { Same resolution on Windows, via reparse points. SameInode has no
    Windows counterpart here, so a HARDLINK to the config file is still
    only caught lexically -- recorded rather than implied. }
  CP := CanonicalPath(Path);
  if CP <> '' then Full := CP;
  CP := CanonicalPath(GetConfigPath);
  if CP <> '' then CfgFull := CP;
  {$ENDIF}
  if (CfgFull <> '') and SameFileName(Full, CfgFull) then Exit(True);

  (* Secret DIRECTORIES, checked before the basename rules.

     $PASCLAW_HOME/oauth/<server>.json holds MCP OAuth material written
     by PasClaw.MCP.OAuth.SaveTokens -- access_token and refresh_token
     in cleartext. Its basename is whatever the MCP server is called,
     so no basename rule can ever cover it, and a directory test is the
     only shape that works.

     Demonstrated before this guard existed: with sandbox.allow_read_paths
     widened to include the home tree (a supported configuration),
     GET /v1/fs/read?path=$PASCLAW_HOME/oauth/github.json returned the
     live tokens, while the same request for config.json was correctly
     refused. Same endpoint, same threat, one file protected and the
     other not. Because the gateway ships with bearer auth OFF unless a
     token is configured, that made third-party refresh tokens readable
     by any caller who could reach the port.

     Directory-scoped rather than by filename, so future files dropped
     into these dirs are covered without anyone remembering to extend a
     list. *)
  OAuthDir := JoinPath(GetHome, 'oauth');
  {$IF DEFINED(MSWINDOWS) or DEFINED(UNIX) or DEFINED(POSIX)}
  { Resolve the guarded directory too, so an alias INSIDE the browsable
    tree and the real directory canonicalise to the same string. }
  CP := CanonicalPath(OAuthDir);
  if CP <> '' then OAuthDir := CP;
  {$IFEND}
  if (OAuthDir <> '') and PathInsideDirectory(Full, OAuthDir) then Exit(True);

  { Basename denylist for the conventional secret files. }
  Base := LowerCase(ExtractFileName(Full));
  if Base = 'config.json' then Exit(True);
  if (Base = '.env') or HasPrefix(Base, '.env.') then Exit(True);
  if HasSuffix(Base, '.pem') or HasSuffix(Base, '.key') then Exit(True);
end;

{ ---- chat attachments: POST /v1/uploads ---- }

var
  { Finding an upload's free name and creating it are one step (SaveChatUpload). }
  GChatUploadLock: TCriticalSection = nil;

{ One plain path segment from client text: letters, digits, '.', '-' and
  '_'. Every other character -- a separator, a space, a control or
  non-ASCII character -- becomes '_', runs of '_' collapse, and leading
  '.', '-', '_' and trailing '.', '_' go, so the result is never '.',
  '..', a hidden file or an option-like word. '' when nothing is left. }
function PlainUploadSegment(const S: string): string;
var
  i: Integer;
  C: Char;
begin
  Result := '';
  for i := 1 to Length(S) do
  begin
    C := S[i];
    if not CharInSet(C, ['A'..'Z', 'a'..'z', '0'..'9', '.', '-', '_']) then C := '_';
    if (C = '_') and (Result <> '') and (Result[Length(Result)] = '_') then Continue;
    Result := Result + C;
  end;
  while (Result <> '') and CharInSet(Result[1], ['.', '-', '_']) do Delete(Result, 1, 1);
  while (Result <> '') and CharInSet(Result[Length(Result)], ['.', '-', '_']) do
    Delete(Result, Length(Result), 1);
end;

{ Windows reserves these names in every directory, with any extension. }
function IsDeviceUploadName(const Base: string): Boolean;
var
  U: string;
begin
  U := UpperCase(Base);
  Result := (U = 'CON') or (U = 'PRN') or (U = 'AUX') or (U = 'NUL') or
            ((Length(U) = 4) and ((Copy(U, 1, 3) = 'COM') or (Copy(U, 1, 3) = 'LPT')) and
             CharInSet(U[4], ['1'..'9']));
end;

function SafeUploadName(const Name: string): string;
const
  MaxLen = 100;
  MaxExt = 16;
var
  Leaf, Base, Ext: string;
  i, Dot: Integer;
begin
  { The last segment only: a client that sends a path gets its file name. }
  Leaf := Name;
  for i := Length(Leaf) downto 1 do
    if CharInSet(Leaf[i], ['/', '\']) then
    begin
      Leaf := Copy(Leaf, i + 1, MaxInt);
      Break;
    end;
  { The extension is cleaned on its own, so "<non-ASCII>.txt" keeps .txt. }
  Dot := LastDelimiter('.', Leaf);
  if Dot > 0 then
  begin
    Base := PlainUploadSegment(Copy(Leaf, 1, Dot - 1));
    Ext  := PlainUploadSegment(Copy(Leaf, Dot + 1, MaxInt));
    if Length(Ext) > MaxExt then
    begin
      Base := PlainUploadSegment(Base + '_' + Ext);
      Ext := '';
    end;
  end
  else
  begin
    Base := PlainUploadSegment(Leaf);
    Ext := '';
  end;
  if Ext <> '' then Ext := '.' + Ext;
  if Length(Base) + Length(Ext) > MaxLen then
    Base := PlainUploadSegment(Copy(Base, 1, MaxLen - Length(Ext)));
  if Base = '' then Base := 'file';
  if IsDeviceUploadName(Base) then Base := Base + '_';
  Result := Base + Ext;
end;

function SafeUploadFolder(const Session: string): string;
begin
  Result := PlainUploadSegment(Session);
  if Length(Result) > 64 then Result := PlainUploadSegment(Copy(Result, 1, 64));
  if Result = '' then Result := 'chat';
  if IsDeviceUploadName(Result) then Result := Result + '_';
end;

function UploadSizeText(N: Int64): string;
begin
  if N < 1024 then Result := IntToStr(N) + ' B'
  else if N < 1024 * 1024 then Result := IntToStr(N div 1024) + ' KB'
  else Result := FormatFloat('0.0', N / (1024 * 1024)) + ' MB';
end;

{ Whether a name in the uploads directory is taken -- including by a
  dangling symlink, which FileExists does not see and TFileStream's
  fmCreate would follow out of the workspace. }
function UploadPathTaken(const P: string): Boolean;
{$IFDEF FPC}{$IFDEF UNIX}
var
  St: Stat;
{$ENDIF}{$ENDIF}
begin
  Result := FileExists(P) or DirectoryExists(P);
  {$IFDEF FPC}{$IFDEF UNIX}
  if not Result then Result := FpLStat(AnsiString(P), St) = 0;
  {$ENDIF}{$ENDIF}
end;

function SaveChatUpload(const Session, Name: string; Data: TStream;
                        MaxBytes: Int64): TChatUploadResult;
var
  Leaf, Folder, Ws, Dir, Base, Ext, Target: string;
  {$IF DEFINED(MSWINDOWS) or DEFINED(UNIX) or DEFINED(POSIX)}WsCanon, DirCanon: string;{$IFEND}
  Size: Int64;
  N, Dot: Integer;
  FS: TFileStream;
begin
  Result.Status := 400;
  Result.Error := '';
  Result.RelPath := '';
  Result.Name := '';
  Result.Bytes := 0;
  if Trim(Name) = '' then
  begin
    Result.Error := 'missing ?name= -- the attached file''s name';
    Exit;
  end;
  if (Data = nil) or (Data.Size = 0) then
  begin
    Result.Error := 'empty upload -- the request body is the file''s bytes';
    Exit;
  end;
  Size := Data.Size;
  if Size > MaxBytes then
  begin
    Result.Status := 413;
    Result.Error := 'file too large: ' + UploadSizeText(Size) + '; the limit is ' +
                    UploadSizeText(MaxBytes);
    Exit;
  end;
  Leaf := SafeUploadName(Name);
  Folder := SafeUploadFolder(Session);
  Ws := CurrentWorkspace;
  if Trim(Ws) = '' then
  begin
    Result.Status := 500;
    Result.Error := 'no workspace to save the file in';
    Exit;
  end;
  { Lexically inside the workspace -- true by construction, checked anyway. }
  Dir := ResolveWorkspacePath('uploads' + PathDelim + Folder);
  if not PathInsideDirectory(Dir, Ws) then
  begin
    Result.Status := 403;
    Result.Error := 'refused: uploads/' + Folder + ' is outside the workspace';
    Exit;
  end;
  (* Exists afterwards, whoever made it. The composers send a message's
     files together, so a new chat's first uploads each find the folder
     missing and race to make it; ForceDirectories fails for every one but
     the winner (its CreateDir finds the folder there), and those uploads
     were refused with the folder sitting right there. *)
  if not ForceDirectories(Dir) and not DirectoryExists(Dir) then
  begin
    Result.Status := 500;
    Result.Error := 'could not create uploads/' + Folder + ' in the workspace';
    Exit;
  end;
  {$IF DEFINED(MSWINDOWS) or DEFINED(UNIX) or DEFINED(POSIX)}
  { And inside it as the OS resolves it: an uploads/ that is a symlink
    out of the workspace does not take the file somewhere else. }
  WsCanon := CanonicalPath(Ws);
  DirCanon := CanonicalPath(Dir);
  if (WsCanon <> '') and ((DirCanon = '') or not PathInsideDirectory(DirCanon, WsCanon)) then
  begin
    Result.Status := 403;
    Result.Error := 'refused: uploads/' + Folder + ' resolves outside the workspace';
    Exit;
  end;
  {$IFEND}
  { Never over an existing file: name-2.ext, name-3.ext, ... }
  Dot := LastDelimiter('.', Leaf);
  if Dot > 1 then
  begin
    Base := Copy(Leaf, 1, Dot - 1);
    Ext := Copy(Leaf, Dot, MaxInt);
  end
  else
  begin
    Base := Leaf;
    Ext := '';
  end;
  (* The free name is found and the file CREATED under one lock: two
     uploads of the same name in one chat (two "clip.mp4" from different
     folders go up at once) each run on an Indy thread, and with the check
     and the create apart both found clip.mp4 free, the second create
     truncated the first, and both answered the same path. Created empty
     inside the lock, the name is taken before the next upload looks; the
     bytes are written after it is released. Every upload is this process,
     so an in-process lock is the whole race. *)
  FS := nil;
  GChatUploadLock.Acquire;
  try
    Target := IncludeTrailingPathDelimiter(Dir) + Leaf;
    N := 1;
    while UploadPathTaken(Target) do
    begin
      Inc(N);
      if N > 9999 then
      begin
        Result.Status := 500;
        Result.Error := 'too many files named ' + Leaf + ' in uploads/' + Folder;
        Exit;
      end;
      Leaf := Base + '-' + IntToStr(N) + Ext;
      Target := IncludeTrailingPathDelimiter(Dir) + Leaf;
    end;
    try
      FS := TFileStream.Create(Target, fmCreate);
    except
      on E: Exception do
      begin
        Result.Status := 500;
        Result.Error := 'could not save the file: ' + E.Message;
        Exit;
      end;
    end;
  finally
    GChatUploadLock.Release;
  end;
  try
    try
      Data.Position := 0;
      FS.CopyFrom(Data, Size);
    finally
      FS.Free;
    end;
  except
    on E: Exception do
    begin
      SysUtils.DeleteFile(Target);
      Result.Status := 500;
      Result.Error := 'could not save the file: ' + E.Message;
      Exit;
    end;
  end;
  Result.Status := 200;
  Result.RelPath := 'uploads/' + Folder + '/' + Leaf;
  Result.Name := Leaf;
  Result.Bytes := Size;
end;

(* The `path` a /v1/fs request names, as the file tools would read it.

   The web UI's chat Files list hands back the tool call's own argument, and
   a model writes `write_file("out.txt")`, relative: the tool resolved that
   against the workspace (ResolveWorkspacePath). These routes took it as it
   came, so ExpandFileName read it against wherever the gateway was launched,
   CanReadPathHTTP found that outside the workspace, and the download was a
   403 for a file that was right there -- or, with the gateway launched in
   the workspace's parent, a different file of the same name. Resolving the
   same way the tool did means the same file; the boundary check that
   follows is unchanged, so `../` still cannot leave the workspace. An empty
   path stays empty (HandleFSList has its own default).

   That makes a relative path mean the workspace, so nothing the gateway
   hands out may be relative to anything else: HandleFSList reports its
   directory and roots absolute, because every client builds the next
   request from them, and with a relative PASCLAW_HOME they used to come out
   relative to the launch directory. *)
function FsRequestPath(ARequest: TIdHTTPRequestInfo): string;
begin
  Result := ARequest.Params.Values['path'];
  if Trim(Result) <> '' then Result := ResolveWorkspacePath(Result);
end;

procedure TGatewayServer.HandleFSList(ARequest: TIdHTTPRequestInfo;
                                       AResp: TIdHTTPResponseInfo);
var
  Path, Dir, Reason: string;
  WsRoot, CwdRoot: string;
  Root: TJsonObject;
  Arr: TJsonArray;
  Item: TJsonObject;
  SR: TSearchRec;
  Mt: TDateTime;
begin
  { Ensure the agent workspace exists so the Files tab can default to (and
    offer a switch to) it even on a fresh web-only / Docker boot where no
    agent has run yet to create it. Best-effort; a failure just means the
    workspace button won't appear. }
  WsRoot := ExpandFileName(JoinPath(GetHome, ActiveWorkspaceName));
  ForceDirectories(WsRoot);
  Path := FsRequestPath(ARequest);
  if Path = '' then
  begin
    (* Default landing directory for a no-param `GET /v1/fs`.

       When the sandbox is on, default to its configured workspace
       so the operator's first request returns useful contents
       (the listing of /v1/fs/workspace) instead of an immediate
       403 on $PASCLAW_HOME root. When the sandbox is off (or no
       workspace is configured), keep the historical $PASCLAW_HOME
       fallback so single-user CLI / desktop deployments still
       browse the config tree from the home root.

       Side-stepping the 403 silently is the right call here --
       /v1/fs is operator-facing, not the model's tool surface
       (that's tools/fs_read), and an empty-path "give me
       something" request really does want the directory the
       sandbox WILL allow rather than one it's guaranteed to
       refuse.

       Prefer the PasClaw workspace ($PASCLAW_HOME/workspace -- where
       memory, skills and generated files live) over CurrentWorkspace.
       The sandbox "workspace" defaults to the process launch directory
       (GetCurrentDir) when none is configured, so an operator browsing
       Files in the web UI was landing on wherever the binary booted
       instead of the agent's workspace.

       Adopt it only when it exists AND the policy permits reading it:
         - Default config (restrict_to_workspace=false): CanReadPath
           short-circuits to True, so the browser lands on the workspace
           -- the common Docker/web-only boot the user reported.
         - restrict_to_workspace=true with no configured workspace
           (GWorkspace defaulted to cwd): the agent workspace is OUTSIDE
           the sandbox, so the probe fails and we fall back to
           CurrentWorkspace. That is correct, not a regression -- a
           listing of $PASCLAW_HOME/workspace would be refused by the
           CanReadPath gate below anyway, so the allowed cwd is the only
           directory that won't 403. Operators who want the workspace
           browsable under restriction set sandbox.workspace explicitly. *)
    Path := WsRoot;
    if not (DirectoryExists(Path) and CanReadPathHTTP(Path, Reason)) then
      Path := CurrentWorkspace;
    if Path = '' then Path := GetHome;
    Path := ExpandFileName(Path);
  end;
  { Route through the same sandbox CanReadPath check that fs_read
    uses. PR #88 Codex P1: the original "reject `..`" check let
    absolute paths like /etc/passwd through even when
    sandbox.restrict_to_workspace was on. CanReadPath honours
    workspace bounds, allow_read_paths globs, and
    allow_read_outside_workspace. }
  if not CanReadPathHTTP(Path, Reason) then
  begin
    WriteJSON(AResp, 403, '{"error":"' + JsonEscape(Reason) + '"}');
    Exit;
  end;
  Dir := Path;
  if not DirectoryExists(Dir) then
  begin
    WriteJSON(AResp, 404, '{"error":"not a directory"}');
    Exit;
  end;
  Root := TJsonObject.Create;
  try
    Root.PutStr('path', Dir);
    { Expose the two browseable roots so the Files tab can offer quick-switch
      buttons: the PasClaw workspace ($PASCLAW_HOME/workspace) and the launch
      directory (the sandbox cwd). Each is emitted only when it exists and the
      read policy permits it, so the UI never shows a button that 403s. They
      can be equal (the UI dedupes). }
    if DirectoryExists(WsRoot) and CanReadPathHTTP(WsRoot, Reason) then
      Root.PutStr('workspace_root', WsRoot)
    else
      Root.PutStr('workspace_root', '');
    CwdRoot := CurrentWorkspace;
    if CwdRoot <> '' then CwdRoot := ExpandFileName(CwdRoot);
    if (CwdRoot <> '') and DirectoryExists(CwdRoot)
       and CanReadPathHTTP(CwdRoot, Reason) then
      Root.PutStr('cwd_root', CwdRoot)
    else
      Root.PutStr('cwd_root', '');
    Arr := TJsonArray.Create;
    if FindFirst(JoinPath(Dir, '*'), faAnyFile, SR) = 0 then
    try
      repeat
        if (SR.Name = '.') or (SR.Name = '..') then Continue;
        { Hide secret-bearing files (config.json, .env, TLS keys) from the
          operator browse so cleartext api_keys / tokens never surface. }
        if IsRestrictedFsPath(JoinPath(Dir, SR.Name)) then Continue;
        Item := TJsonObject.Create;
        Item.PutStr ('name', SR.Name);
        Item.PutInt ('size', SR.Size);
        Item.PutBool('dir',  (SR.Attr and faDirectory) <> 0);
        { Modified time, Unix seconds (UTC), for the Files tab's Modified
          column. Read from the search record already in hand -- no extra
          stat per entry. Same FPC / Delphi split as PasClaw.Permissions. }
        {$IFDEF FPC}
        Mt := FileDateToDateTime(SR.Time);
        {$ELSE}
        Mt := SR.TimeStamp;
        {$ENDIF}
        Item.PutInt ('mtime', DateTimeToUnix(Mt, False));
        Arr.AddObject(Item);
      until FindNext(SR) <> 0;
    finally
      SysUtils.FindClose(SR);
    end;
    Root.PutArray('entries', Arr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

function FSBytesLookText(const Bytes: TBytes; Count: Int64;
                         TruncatedAtCap: Boolean): Boolean;
{ True iff the first Count bytes are WELL-FORMED UTF-8 with no NUL -- i.e. safe
  to hand to the text decoder. Binary content returns False so HandleFSRead
  flags it ("binary":true) and the web UI shows the hex viewer instead. This
  matters on the Delphi build: TEncoding.UTF8.GetString on malformed bytes
  raises a codepage error ("No mapping for the Unicode character ...") that
  surfaced as a 500.

  Enforces Unicode Table 3-7 (not just the byte-count shape), so overlong forms
  (C0/C1, E0 80..9F, F0 80..8F), UTF-16 surrogates (ED A0..BF), and out-of-range
  leads (F4 90.., F5..FF) are all rejected. An incomplete trailing sequence is
  tolerated ONLY when the read was cut at the 256 KB cap (TruncatedAtCap) -- the
  rest of that codepoint lives just past the cap; a file that genuinely ends
  mid-sequence is malformed and treated as binary. }
var
  i: Int64;
  b, b1: Byte;
  need, lo, hi, k: Integer;
begin
  i := 0;
  while i < Count do
  begin
    b := Bytes[i];
    if b = 0 then Exit(False);
    if b <= $7F then begin Inc(i); Continue; end;
    if b <  $C2 then Exit(False);                                 { 80..BF lone cont; C0/C1 overlong }
    if      b <= $DF then begin need := 1; lo := $80; hi := $BF; end
    else if b =  $E0 then begin need := 2; lo := $A0; hi := $BF; end  { reject overlong E0 80..9F }
    else if b <= $EC then begin need := 2; lo := $80; hi := $BF; end
    else if b =  $ED then begin need := 2; lo := $80; hi := $9F; end  { reject surrogates ED A0..BF }
    else if b <= $EF then begin need := 2; lo := $80; hi := $BF; end
    else if b =  $F0 then begin need := 3; lo := $90; hi := $BF; end  { reject overlong F0 80..8F }
    else if b <= $F3 then begin need := 3; lo := $80; hi := $BF; end
    else if b =  $F4 then begin need := 3; lo := $80; hi := $8F; end  { reject > U+10FFFF }
    else Exit(False);                                             { F5..FF }
    if i + need >= Count then
    begin
      { Sequence runs off the end of what we read. Fine only if we trimmed at
        the cap (the rest is in the file); otherwise the file is malformed. }
      if TruncatedAtCap then Exit(True) else Exit(False);
    end;
    b1 := Bytes[i + 1];
    if (b1 < lo) or (b1 > hi) then Exit(False);
    for k := 2 to need do
      if (Bytes[i + k] and $C0) <> $80 then Exit(False);
    Inc(i, need + 1);
  end;
  Result := True;
end;

procedure TGatewayServer.HandleFSRead(ARequest: TIdHTTPRequestInfo;
                                       AResp: TIdHTTPResponseInfo);
const
  MAX_BYTES = 256 * 1024;   { 256 KB display cap }
var
  Path, Body, Reason: string;
  Root: TJsonObject;
  Strm: TFileStream;
  Truncated, IsBinary: Boolean;
  ToRead, FullSize: Int64;
  Bytes: TBytes;
begin
  Path := FsRequestPath(ARequest);
  if Path = '' then
  begin
    WriteJSON(AResp, 400, '{"error":"bad path"}');
    Exit;
  end;
  { Same sandbox gate as HandleFSList -- fs_read's policy applies
    here too. PR #88 Codex P1 caught the original "reject `..`"
    check that let /etc/passwd through. }
  if not CanReadPathHTTP(Path, Reason) then
  begin
    WriteJSON(AResp, 403, '{"error":"' + JsonEscape(Reason) + '"}');
    Exit;
  end;
  { Refuse secret-bearing files even when the sandbox would allow them --
    same denylist HandleFSList hides from the browse. Without this an
    operator could read config.json's cleartext keys via a direct path. }
  if IsRestrictedFsPath(Path) then
  begin
    WriteJSON(AResp, 403, '{"error":"access to this file is restricted"}');
    Exit;
  end;
  if not FileExists(Path) then
  begin
    WriteJSON(AResp, 404, '{"error":"not found"}');
    Exit;
  end;
  Truncated := False;
  IsBinary  := False;
  FullSize  := 0;
  Body      := '';
  try
    Strm := TFileStream.Create(Path, fmOpenRead or fmShareDenyWrite);
    try
      FullSize := Strm.Size;
      ToRead := FullSize;
      if ToRead > MAX_BYTES then begin ToRead := MAX_BYTES; Truncated := True; end;
      SetLength(Bytes, ToRead);
      if ToRead > 0 then Strm.ReadBuffer(Bytes[0], ToRead);
      { Binary content (NUL / invalid UTF-8) is NOT decoded -- doing so 500s on
        Delphi. Flag it so the web UI opens the hex viewer (it pages raw bytes
        via /v1/fs/peek). }
      if (ToRead > 0) and not FSBytesLookText(Bytes, ToRead, Truncated) then
        IsBinary := True
      else
      begin
        {$IFDEF FPC}
        if ToRead = 0 then Body := ''
        else SetString(Body, PAnsiChar(@Bytes[0]), ToRead);
        {$ELSE}
        Body := TEncoding.UTF8.GetString(Bytes);
        {$ENDIF}
      end;
    finally
      Strm.Free;
    end;
  except
    on E: Exception do
    begin
      WriteJSON(AResp, 500, '{"error":"' + JsonEscape(E.Message) + '"}');
      Exit;
    end;
  end;
  Root := TJsonObject.Create;
  try
    Root.PutStr ('path', Path);
    if IsBinary then
    begin
      Root.PutBool('binary', True);
      Root.PutInt ('size',   FullSize);
    end
    else
    begin
      Root.PutStr ('content',   Body);
      Root.PutBool('truncated', Truncated);
    end;
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleFSDownload(ARequest: TIdHTTPRequestInfo;
                                          AResp: TIdHTTPResponseInfo);
{ Stream a file's RAW bytes as an attachment so the browser can save binaries
  (e.g. a built .exe) that /v1/fs/read can't carry -- read returns UTF-8 text
  in JSON and caps at 256 KB. Same sandbox + restricted-file gates as read; no
  size cap, no decoding. Streams straight from the file (FreeContentStream lets
  Indy own + close the stream) so a large file isn't buffered into memory. }
var
  Path, Reason, FName: string;
  Strm: TFileStream;
begin
  Path := FsRequestPath(ARequest);
  if Path = '' then
  begin
    WriteJSON(AResp, 400, '{"error":"bad path"}');
    Exit;
  end;
  if not CanReadPathHTTP(Path, Reason) then
  begin
    WriteJSON(AResp, 403, '{"error":"' + JsonEscape(Reason) + '"}');
    Exit;
  end;
  if IsRestrictedFsPath(Path) then
  begin
    WriteJSON(AResp, 403, '{"error":"access to this file is restricted"}');
    Exit;
  end;
  if not FileExists(Path) then
  begin
    WriteJSON(AResp, 404, '{"error":"not found"}');
    Exit;
  end;
  try
    Strm := TFileStream.Create(Path, fmOpenRead or fmShareDenyWrite);
  except
    on E: Exception do
    begin
      WriteJSON(AResp, 500, '{"error":"' + JsonEscape(E.Message) + '"}');
      Exit;
    end;
  end;
  { Strip any quotes/CR/LF from the suggested filename so they can't break out
    of the Content-Disposition header. }
  FName := ExtractFileName(Path);
  FName := StringReplace(FName, '"', '', [rfReplaceAll]);
  FName := StringReplace(FName, #13, '', [rfReplaceAll]);
  FName := StringReplace(FName, #10, '', [rfReplaceAll]);
  if FName = '' then FName := 'download';
  Strm.Position := 0;
  AResp.ResponseNo  := 200;
  AResp.ContentType := 'application/octet-stream';
  AResp.CustomHeaders.AddValue('Content-Disposition',
    'attachment; filename="' + FName + '"');
  AResp.ContentStream     := Strm;
  AResp.FreeContentStream := True;
  AResp.ContentLength     := Strm.Size;
end;

procedure TGatewayServer.HandleFSPeek(ARequest: TIdHTTPRequestInfo;
                                      AResp: TIdHTTPResponseInfo);
{ Stream a bounded WINDOW [offset, offset+len) of a file's raw bytes, plus an
  X-File-Total header with the full size, so the web UI's hex viewer can page
  through a huge file without ever downloading the whole thing (important when
  the operator is driving a REMOTE gateway). Same sandbox + restricted gates as
  read/download; the window is capped at 64 KB. }
const
  MAX_WIN = 64 * 1024;
var
  Path, Reason: string;
  Strm: TFileStream;
  Mem: TMemoryStream;
  Offset, Len, Total: Int64;
begin
  Path := FsRequestPath(ARequest);
  if Path = '' then
  begin
    WriteJSON(AResp, 400, '{"error":"bad path"}');
    Exit;
  end;
  if not CanReadPathHTTP(Path, Reason) then
  begin
    WriteJSON(AResp, 403, '{"error":"' + JsonEscape(Reason) + '"}');
    Exit;
  end;
  if IsRestrictedFsPath(Path) then
  begin
    WriteJSON(AResp, 403, '{"error":"access to this file is restricted"}');
    Exit;
  end;
  if not FileExists(Path) then
  begin
    WriteJSON(AResp, 404, '{"error":"not found"}');
    Exit;
  end;
  Offset := StrToInt64Def(ARequest.Params.Values['offset'], 0);
  Len    := StrToInt64Def(ARequest.Params.Values['len'], 4096);
  if Len < 0 then Len := 0;
  if Len > MAX_WIN then Len := MAX_WIN;
  try
    Strm := TFileStream.Create(Path, fmOpenRead or fmShareDenyWrite);
  except
    on E: Exception do
    begin
      WriteJSON(AResp, 500, '{"error":"' + JsonEscape(E.Message) + '"}');
      Exit;
    end;
  end;
  Mem := TMemoryStream.Create;
  try
    Total := Strm.Size;
    if Offset < 0 then Offset := 0;
    if Offset > Total then Offset := Total;
    if Offset + Len > Total then Len := Total - Offset;
    Strm.Position := Offset;
    if Len > 0 then Mem.CopyFrom(Strm, Len);
  finally
    Strm.Free;
  end;
  Mem.Position := 0;
  AResp.ResponseNo  := 200;
  AResp.ContentType := 'application/octet-stream';
  AResp.CustomHeaders.AddValue('X-File-Total',  IntToStr(Total));
  AResp.CustomHeaders.AddValue('X-File-Offset', IntToStr(Offset));
  AResp.ContentStream     := Mem;
  AResp.FreeContentStream := True;
  AResp.ContentLength     := Mem.Size;
end;

function TGatewayServer.ReqSessionId(ARequest: TIdHTTPRequestInfo): string;
begin
  Result := Trim(ARequest.RawHeaders.Values['X-PasClaw-Session']);
end;

procedure TGatewayServer.ApplyCheckpointSession(const ReqSession: string);
{ Select this thread's per-session checkpoint context (the calling Indy worker
  thread). Cheap: first touch of a session creates + loads it, later touches
  just re-point the thread. Does NOT acquire the turn lock -- the caller
  brackets the actual work with Acquire/ReleaseCheckpointTurn. }
var
  CC: TCheckpointConfig;
begin
  CC.Enabled   := FCfg.CheckpointsEnabled;
  CC.SessionId := CheckpointSessionId(ReqSession);
  CC.Root      := JoinPath(JoinPath(GetHome, ActiveWorkspaceName), 'checkpoints');
  CC.KeepLast  := FCfg.CheckpointsKeepLast;
  InitCheckpoints(CC);
end;

(* InjectModeDirective -- gives a caller-supplied system message the
   mode's directive -- used to live here. It moved to
   PasClaw.Agent.Prompt (alongside BuildModeSection, which it wraps) so
   the test binaries can link it: this unit is not linkable from them,
   and the branch it guards -- both chat surfaces skipping
   BuildSystemPrompt when the request carries its own system message --
   is exactly the one that silently unmade improve mode once already. *)

function TGatewayServer.RunCheckpointedLoop(const ReqSession: string;
  const Cfg: TToolLoopConfig; var Messages: array of TMessage;
  out Loop: TToolLoopResult; RunningStats: Boolean): Boolean;
{ Indy serves on worker threads, so two requests can run turns at once. Select
  this thread's session context, then serialize the BeginTurn+loop on THAT
  session's turn lock: same session can't tear its own turn, different sessions
  (other chats / other users) overlap freely -- their LLM round-trips no longer
  block each other. Branch on the static config, not the thread's current
  context, since a fresh worker thread has none selected yet. }
var
  LocalCfg: TToolLoopConfig;
  RoutedNm: string;
  Flush: TCompactFlush;
  StatsFlush: TStatsFlush;
begin
  { a new turn wins over a guess at what it would be }
  NoteTurnStarting(ReqSession);
  { Task-difficulty auto-router (opt-in via FCfg.AutoRouter). Applied here so
    EVERY gateway/serve chat path -- the four RunCheckpointedLoop call sites
    (chat, chat/completions streaming + non-streaming, responses) -- routes
    identically. Cfg is const; copy it so the swap (provider/model + primary
    prepended to fallbacks) is local to this turn. No-op unless enabled. }
  LocalCfg := Cfg;
  { what a "session" guess after this turn sends, to hit its cache }
  SuggestNoteTurnPrompt(ReqSession, Cfg.Options.SystemPrompt);
  ApplyAutoRoute(LocalCfg, FCfg, Messages, RoutedNm);
  { Held-out verification from config, for every gateway chat path. }
  if LocalCfg.ScenariosDir = '' then
  begin
    LocalCfg.ScenariosDir    := ResolveScenariosDir(FCfg);
    LocalCfg.VerifyMaxRounds := FCfg.Verification.MaxRounds;
  end;
  { Guided runs from config, for every gateway chat path, unless the
    caller set its own. }
  if not LocalCfg.Guide.Enabled then
    LocalCfg.Guide := FCfg.Guide;
  if LocalCfg.Guide.Enabled and (LocalCfg.GuideLog = '') then
    LocalCfg.GuideLog := GuideTurnLogPath(JoinPath(GetHome, ActiveWorkspaceName));

  { Working-state flush at compaction time -- see TCompactFlush for
    why the gateway flushes here and nowhere else. Wired centrally so
    all four chat paths behave alike; only when a session id is
    present and safe, since the flush writes that session's file. }
  Flush := nil;
  if LocalCfg.CompactEnabled and IsSafeSessionId(ReqSession) then
  begin
    Flush := TCompactFlush.Create(ReqSession);
    LocalCfg.CompactOpts.OnBefore := Flush.OnBefore;
  end;
  { meta.stats after every model call, for a turn recorded into this
    session (see TStatsFlush) }
  StatsFlush := nil;
  if RunningStats and FCfg.StatsCollectionEnabled and IsSafeSessionId(ReqSession) then
  begin
    StatsFlush := TStatsFlush.Create(ReqSession, LocalCfg.Model,
                                     LoopProviderName(LocalCfg));
    LocalCfg.OnRunningStats := StatsFlush.OnRunningStats;
  end;
  { The keep-alive copies this turn's provider / model / system block /
    tools so its pings hit the same cached prefix. Cheap; no-op unless
    prompt_cache.warm is on (WarmTick checks). }
  WarmNoteTurn(LocalCfg);
  try
    if FCfg.CheckpointsEnabled then
    begin
      ApplyCheckpointSession(ReqSession);
      AcquireCheckpointTurn;
      try
        BeginTurn;
        Result := RunToolLoop(LocalCfg, Messages, Loop);
      finally
        ReleaseCheckpointTurn;
      end;
    end
    else
      Result := RunToolLoop(LocalCfg, Messages, Loop);
  finally
    Flush.Free;
    StatsFlush.Free;
  end;

  { Opt-in distilled memory: on a successful turn, fire a background pass
    that extracts durable facts from the latest exchange and stores them.
    Best-effort and non-blocking -- never affects the response.
    Use Cfg.Provider -- the PRIMARY snapshot, NOT LocalCfg, which
    auto-routing may have swapped to the cheap easy provider for this turn:
    whatever the auto-router did to the chat reply must not decide where
    durable memory is written. The MODEL is the operator's explicit choice
    for background work when they made one (background_model, else
    fast_model -- BackgroundModelFor), else the primary; an auto-routed
    easy model is never picked up here. Cfg (not FProvider) because a
    concurrent /v1/config hot-swap may have already repointed FProvider at
    a different backend. }
  if Result and FCfg.MemoryDistillEnabled then
    ScheduleDistill(Cfg.Provider, ModelOr(BackgroundModelOn(FCfg, Cfg.Provider.GetName), Cfg.Model), GetHome, ReqSession,
      BuildRecentTranscript(Loop.FinalMessages, Loop.Content, DefaultRecentMsgs));
end;

procedure TGatewayServer.HandleCheckpointsList(ARequest: TIdHTTPRequestInfo;
                                               AResp: TIdHTTPResponseInfo);
{ GET /v1/checkpoints -- per-chat backend/current/can_redo + per-turn files.
  Scoped to X-PasClaw-Session, under that session's turn lock so it sees a
  consistent state. }
var
  Body: string;
begin
  ApplyCheckpointSession(ReqSessionId(ARequest));
  AcquireCheckpointTurn;
  try
    Body := CheckpointsStateJSON;
  finally
    ReleaseCheckpointTurn;
  end;
  WriteJSON(AResp, 200, Body);
end;

function CheckpointResultJSON(Ok: Boolean; const Restored: TRestoredFileArray;
  const Err: string; out Status: Integer): string;
var
  Root: TJsonObject;
  Arr: TJsonArray;
  FileObj: TJsonObject;
  i: Integer;
begin
  if not Ok then
  begin
    Status := 400;
    Exit('{"ok":false,"error":"' + JsonEscape(Err) + '"}');
  end;
  Status := 200;
  Root := TJsonObject.Create;
  try
    Root.PutBool('ok', True);
    Root.PutInt ('restored', Length(Restored));
    Arr := TJsonArray.Create;
    for i := 0 to High(Restored) do
    begin
      FileObj := TJsonObject.Create;
      FileObj.PutStr('path', Restored[i].Path);
      Arr.AddObject(FileObj);
    end;
    Root.PutArray('files', Arr);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleCheckpointsUndo(ARequest: TIdHTTPRequestInfo;
                                               AResp: TIdHTTPResponseInfo);
{ POST /v1/checkpoints/undo?n=N -- roll this chat's workspace back N turns. }
var
  N, Status: Integer;
  Restored: TRestoredFileArray;
  Err, Body: string;
  Ok: Boolean;
begin
  N := StrToIntDef(ARequest.Params.Values['n'], 1);
  if N < 1 then N := 1;
  ApplyCheckpointSession(ReqSessionId(ARequest));
  AcquireCheckpointTurn;
  try
    Ok := UndoTurns(N, Restored, Err);
  finally
    ReleaseCheckpointTurn;
  end;
  Body := CheckpointResultJSON(Ok, Restored, Err, Status);
  WriteJSON(AResp, Status, Body);
end;

procedure TGatewayServer.HandleCheckpointsRedo(ARequest: TIdHTTPRequestInfo;
                                               AResp: TIdHTTPResponseInfo);
{ POST /v1/checkpoints/redo?n=N -- re-apply N undone turns (zpaq backend only). }
var
  N, Status: Integer;
  Restored: TRestoredFileArray;
  Err, Body: string;
  Ok: Boolean;
begin
  N := StrToIntDef(ARequest.Params.Values['n'], 1);
  if N < 1 then N := 1;
  ApplyCheckpointSession(ReqSessionId(ARequest));
  AcquireCheckpointTurn;
  try
    Ok := RedoTurns(N, Restored, Err);
  finally
    ReleaseCheckpointTurn;
  end;
  Body := CheckpointResultJSON(Ok, Restored, Err, Status);
  WriteJSON(AResp, Status, Body);
end;

type
  TLogStreamWriter = class
    Conn: TIdTCPConnection;
    procedure WriteSSE(const Payload: string);
    procedure OnLog(const Tag, Msg: string);
  end;

procedure TLogStreamWriter.WriteSSE(const Payload: string);
(* HTTP/1.1 chunked-transfer chunk: <hex-length>\r\n<bytes>\r\n
   Indy doesn't auto-frame when we set ContentLength := -1; if we
   write raw text it bypasses chunking and the client sees a
   Content-Length-bounded response that gets cut at the first byte
   chunk. Match the manual framing TSSEStreamer in this same file
   does for /v1/chat/completions.

   Frame holds the bytes as TIdBytes (NOT TBytes) -- Delphi's
   dcc64 enforces the distinction at the Write() call site and
   refuses TBytes there, while FPC accepts either. Build TIdBytes
   from the start; the copy loop converts the TEncoding output
   one byte at a time, the same idiom TSSEStreamer.WriteSocketBytes
   already uses. Codex flagged the Delphi build error on PR #89. *)
var
  PayloadBytes, HeaderBytes: TBytes;
  Frame: TIdBytes;
  HeaderStr: string;
  i, Offset: Integer;
begin
  if (Conn = nil) or (not Conn.Connected) then Exit;
  PayloadBytes := TEncoding.UTF8.GetBytes(Payload);
  if Length(PayloadBytes) = 0 then Exit;
  HeaderStr := IntToHex(Length(PayloadBytes), 1) + #13#10;
  HeaderBytes := TEncoding.ASCII.GetBytes(HeaderStr);
  SetLength(Frame, Length(HeaderBytes) + Length(PayloadBytes) + 2);
  Offset := 0;
  for i := 0 to High(HeaderBytes)  do begin Frame[Offset] := HeaderBytes[i];  Inc(Offset); end;
  for i := 0 to High(PayloadBytes) do begin Frame[Offset] := PayloadBytes[i]; Inc(Offset); end;
  Frame[Offset]     := 13;
  Frame[Offset + 1] := 10;
  try
    Conn.IOHandler.Write(Frame);
    { Drain Indy's nested WriteBuffer stack so the bytes leave the
      socket now, not when Indy decides the buffer is full. Same
      idiom TSSEStreamer.WriteSocketBytes uses. }
    while Conn.IOHandler.WriteBufferingActive do
      Conn.IOHandler.WriteBufferClose;
  except
    { Connection dropped -- the unsubscribe in HandleLogs's finally
      will tear us down on its next iteration. }
  end;
end;

procedure TLogStreamWriter.OnLog(const Tag, Msg: string);
begin
  WriteSSE('data: ' + JsonEscape('[' + Tag + '] ' + Msg) + #10#10);
end;

(* Forward declaration -- implementation lives next to TSSEStreamer
   for thematic grouping. See the long-form comment at the
   implementation site for why this exists. *)
function EmitSSEResponseHeaders(AContext: TIdContext;
                                AResp: TIdHTTPResponseInfo): Boolean; forward;

procedure TGatewayServer.HandleLogs(AContext: TIdContext;
                                     ARequest: TIdHTTPRequestInfo;
                                     AResp: TIdHTTPResponseInfo);
var
  Writer: TLogStreamWriter;
  Token: Integer;
  Snapshot: TStringList;
  i: Integer;
  TabPos: Integer;
  Tag, Body, Line: string;
  TerminatorTmp: TBytes;
  TerminatorIdBytes: TIdBytes;
  Idle: Integer;
begin
  { SSE stream -- emit the recent buffer up front, then subscribe
    for live tail. The handler doesn't return until the client
    disconnects (or we throw); on either path the listener gets
    unsubscribed.

    Headers go through EmitSSEResponseHeaders (shared with
    /v1/chat/completions and /v1/responses) so Indy's
    WriteHeader-emits-CL-and-TE-together bug doesn't poison this
    feed for strict L7 proxies either. }
  if not EmitSSEResponseHeaders(AContext, AResp) then Exit;

  Writer := TLogStreamWriter.Create;
  Writer.Conn := AContext.Connection;

  Snapshot := LogBufferSnapshot;
  try
    for i := 0 to Snapshot.Count - 1 do
    begin
      Line := Snapshot[i];
      TabPos := Pos(#9, Line);
      if TabPos > 0 then
      begin
        Tag  := Copy(Line, 1, TabPos - 1);
        Body := Copy(Line, TabPos + 1, MaxInt);
      end
      else
      begin
        Tag  := 'info';
        Body := Line;
      end;
      Writer.OnLog(Tag, Body);
    end;
  finally
    Snapshot.Free;
  end;

  Token := SubscribeLog(Writer.OnLog);
  try
    (* Park here until the client disconnects. WaitFor on the stop
       event lets a server-side shutdown wake us cleanly too.

       A keepalive comment every ~15s, matching /v1/desktop/events. A log
       stream can be silent for a long time, and a silent socket is
       indistinguishable from a dead one: without this, an idle proxy is
       free to drop the connection and a client waiting on a byte that
       never comes has nothing to time out against. *)
    Idle := 0;
    while AContext.Connection.Connected do
    begin
      if FStopFlag.WaitFor(1000) = wrSignaled then Break;
      Inc(Idle);
      if Idle >= 15 then
      begin
        Idle := 0;
        try
          Writer.WriteSSE(': keepalive'#10#10);
        except
          Break;    { the client is gone; stop pretending otherwise }
        end;
      end;
    end;
  finally
    UnsubscribeLog(Token);
    { Best-effort terminator chunk so the client sees a clean
      end-of-stream. Same TBytes→TIdBytes conversion as the header
      write above -- Delphi dcc64 enforces the type match. }
    try
      TerminatorTmp := TEncoding.ASCII.GetBytes('0'#13#10#13#10);
      SetLength(TerminatorIdBytes, Length(TerminatorTmp));
      for i := 0 to High(TerminatorTmp) do TerminatorIdBytes[i] := TerminatorTmp[i];
      AContext.Connection.IOHandler.Write(TerminatorIdBytes);
    except
    end;
    Writer.Free;
  end;
end;

procedure TGatewayServer.HandleDesktopEvents(AContext: TIdContext;
  AResp: TIdHTTPResponseInfo; Passive, Screen: Boolean;
  const ScreenCaps: string; Computer: Integer; const ComputerName: string);
{ Same shape as HandleLogs: emit SSE headers through the shared helper (so
  Indy's Content-Length/Transfer-Encoding bug doesn't poison the feed for
  strict proxies), then park, draining the subscriber's queue as events
  arrive. A heartbeat comment keeps intermediaries from closing an idle
  connection and lets the client notice a dead server. }
var
  Lvl: string;
  Writer: TLogStreamWriter;
  Sub: TEventSubscriber;
  Batch: TStringList;
  i: Integer;
  Idle: Integer;
  TerminatorTmp: TBytes;
  TerminatorIdBytes: TIdBytes;
begin
  if not EmitSSEResponseHeaders(AContext, AResp) then Exit;

  Writer := TLogStreamWriter.Create;
  Writer.Conn := AContext.Connection;
  Sub := DesktopSubscribe(Passive, Screen, ScreenCaps, Computer, ComputerName);
  if Sub.ComputerId <> '' then
  begin
    if Sub.Computer >= 2 then Lvl := 'look and act' else Lvl := 'look only';
    LogInfo('gateway: "%s" offers its computer to the screen_* tools (%s, %s)',
            [Sub.ComputerName, Sub.ComputerId, Lvl]);
  end;
  Idle := 0;
  (* A desktop is running, so the `desktop` tool is the one it needs. That
     tool is in the built-in long tail (its schema withheld behind
     tool_search), which is right for an API caller, a channel or a plain
     chat -- it does nothing without a desktop -- and wrong here: the
     shell's prompt routes every screen request through it, so the model
     would spend a tool_search turn before it could tile a window. Only
     the two desktop clients subscribe to this feed (the browser /desktop
     and the native app), so this is the signal to reveal it. A reveal is
     registry-wide and lasts the process, exactly as the model's own
     tool_search would; this only saves that turn. No-op when the tool is
     not deferred (builtin_progressive_disclosure off) or not registered. *)
  if (FRegistry <> nil) and not Passive then FRegistry.Reveal('desktop');
  try
    { Tell the client it is connected before anything happens, so a UI can
      show "live" without waiting for the first board change. }
    { The id the server knows this reader by. A desktop command names
      ONE client as the executor of its side-effecting actions, and the
      client needs its own name to recognise itself. }
    { "computer": the id a computer_request names this reader by, when
      it offers its computer }
    if Sub.ComputerId <> '' then
      Writer.WriteSSE('data: {"type":"hello","client":"' +
                      JsonEscape(Sub.ClientId) + '","computer":"' +
                      JsonEscape(Sub.ComputerId) + '"}'#10#10)
    else
      Writer.WriteSSE('data: {"type":"hello","client":"' +
                      JsonEscape(Sub.ClientId) + '"}'#10#10);
    while AContext.Connection.Connected do
    begin
      if FStopFlag.WaitFor(0) = wrSignaled then Break;
      { Wake on an event, or after a second to re-check the connection. }
      Sub.WaitFor(1000);
      Batch := Sub.Drain(64);
      try
        for i := 0 to Batch.Count - 1 do
          Writer.WriteSSE('data: ' + Batch[i] + #10#10);
        if Batch.Count > 0 then
        begin
          (* An empty comment after the batch: a reader on WinHTTP (Studio)
             hands over a chunk only once the next one starts, so the last
             event -- a job's question -- would otherwise wait for the
             ping. EventSource skips comments. *)
          Writer.WriteSSE(':'#10#10);
          Idle := 0;
        end
        else
        begin
          Inc(Idle);
          { ~15s of quiet -> a ping EVENT, not a comment. A comment frame
            keeps proxies from closing the socket, but EventSource never
            surfaces comments to the page -- so a feed that had silently
            died upstream was indistinguishable from a quiet one, forever.
            A data frame does both jobs: intermediaries see traffic, and
            the client can run a watchdog on "no message in N seconds". }
          if Idle >= 15 then
          begin
            Writer.WriteSSE('data: {"type":"ping"}'#10#10);
            Idle := 0;
          end;
        end;
      finally
        Batch.Free;
      end;
    end;
  finally
    DesktopUnsubscribe(Sub);
    try
      TerminatorTmp := TEncoding.ASCII.GetBytes('0'#13#10#13#10);
      SetLength(TerminatorIdBytes, Length(TerminatorTmp));
      for i := 0 to High(TerminatorTmp) do TerminatorIdBytes[i] := TerminatorTmp[i];
      AContext.Connection.IOHandler.Write(TerminatorIdBytes);
    except
    end;
    Writer.Free;
  end;
end;

(* ============================================================
   Relay endpoints. See docs/providers-relay.md for the full wire
   protocol. The queue + provider live in PasClaw.Gateway.RelayQueue
   + PasClaw.Providers.Relay; these handlers just translate between
   HTTP and the queue's Pascal API.
   ============================================================ *)

type
  (* Per-worker SSE writer. Mirrors TLogStreamWriter's pattern: a
     Conn + a WriteSSE that builds chunked-transfer frames manually
     because Indy doesn't auto-frame when ContentLength = -1. *)
  TRelayStreamWriter = class
    Conn: TIdTCPConnection;
    function WriteSSEFrame(const Payload: string): Boolean;
  end;

function TRelayStreamWriter.WriteSSEFrame(const Payload: string): Boolean;
var
  PayloadBytes, HeaderBytes: TBytes;
  Frame: TIdBytes;
  HeaderStr: string;
  i, Offset: Integer;
begin
  Result := False;
  if (Conn = nil) or (not Conn.Connected) then Exit;
  PayloadBytes := TEncoding.UTF8.GetBytes(Payload);
  if Length(PayloadBytes) = 0 then Exit(True);
  HeaderStr := IntToHex(Length(PayloadBytes), 1) + #13#10;
  HeaderBytes := TEncoding.ASCII.GetBytes(HeaderStr);
  SetLength(Frame, Length(HeaderBytes) + Length(PayloadBytes) + 2);
  Offset := 0;
  for i := 0 to High(HeaderBytes)  do begin Frame[Offset] := HeaderBytes[i];  Inc(Offset); end;
  for i := 0 to High(PayloadBytes) do begin Frame[Offset] := PayloadBytes[i]; Inc(Offset); end;
  Frame[Offset]     := 13;
  Frame[Offset + 1] := 10;
  try
    Conn.IOHandler.Write(Frame);
    while Conn.IOHandler.WriteBufferingActive do
      Conn.IOHandler.WriteBufferClose;
    Result := True;
  except
    { Client dropped -- caller's loop will notice on next iteration. }
  end;
end;

procedure TGatewayServer.EmitRelayCors(ARequest: TIdHTTPRequestInfo;
                                        AResp: TIdHTTPResponseInfo);
(* Stamp the response with permissive CORS headers so a cross-origin
   browser worker page can talk to the relay endpoints. Authorization
   still gates access -- this only tells the browser "let JS see the
   response."

   Why permissive (Access-Control-Allow-Origin set to wildcard)?
     The relay endpoints are guarded by a bearer token (or the
     ?token= query fallback). Anyone reaching them already had to
     present credentials. Echoing the Origin (vs hard-allowlisting)
     would require the operator to configure a CORS allowlist, which
     buys nothing security-wise because the token IS the gate.
     Browsers also refuse `Authorization` over a credentials=include
     request with `*` -- but we DON'T use credentials=include
     (cookies aren't involved); the token rides as a header or query
     param, which `*` permits cleanly.

   Reflecting Access-Control-Request-Headers lets browsers ask for
   any auth header they want without us having to enumerate them
   ahead of time. *)
var
  ReqHdrs: string;
begin
  AResp.CustomHeaders.AddValue('Access-Control-Allow-Origin',  '*');
  AResp.CustomHeaders.AddValue('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
  ReqHdrs := Trim(ARequest.RawHeaders.Values['Access-Control-Request-Headers']);
  if ReqHdrs = '' then
    ReqHdrs := 'Authorization, Content-Type, X-Relay-Worker-Id, X-Relay-Capabilities';
  AResp.CustomHeaders.AddValue('Access-Control-Allow-Headers', ReqHdrs);
  { 10-minute preflight cache. Browser-relay workers reconnect often
    (page reloads, EventSource retries) -- caching the preflight
    saves a round-trip per reconnect without making policy changes
    take an unreasonably long time to roll out. }
  AResp.CustomHeaders.AddValue('Access-Control-Max-Age',       '600');
end;

function TGatewayServer.RelayTokenAuthorises(const Doc, AuthHeader, QueryToken: string): Boolean;
(* Dual-token rule for /v1/relay/*: in addition to the main
   gateway token (checked above by CheckGatewayAuth), the
   per-process FRelayToken also unlocks just the relay endpoints.
   Returns True when:
     - the path is under /v1/relay/, AND
     - the presented credential (Authorization: Bearer X OR
       ?token=X) matches FRelayToken case-insensitively with
       hyphens stripped (operators dictating the token over the
       phone often paraphrase the format).

   /v1/relay/worker-token is intentionally NOT covered by this
   helper -- that endpoint exposes FRelayToken to the trusted
   webui and must be gated by the MAIN token only. *)
var
  Presented: string;
begin
  Result := False;
  if Pos('/v1/relay/', Doc) <> 1 then Exit;
  if Doc = '/v1/relay/worker-token' then Exit;

  Presented := ExtractBearerToken(AuthHeader);
  if Presented = '' then Presented := QueryToken;
  if Presented = '' then Exit;

  { Constant-time. The relay token is a real credential -- it lets a
    worker claim inference requests and hand back arbitrary model
    output, i.e. inject into the agent loop -- and it is only 40 bits
    (8 Crockford base32 chars). The main gateway token has always been
    compared with ConstantTimeStringEqual; this path used '=' and so
    leaked a per-character timing signal that makes those 40 bits
    searchable rather than guessable. Normalisation (case-fold, strip
    hyphens) happens first so the operator-friendly formats still
    match, then the comparison itself is length-then-XOR. }
  Result := ConstantTimeStringEqual(NormaliseTokenForCompare(Presented),
                                    NormaliseTokenForCompare(FRelayToken));
end;

procedure TGatewayServer.HandleRelayWorkerToken(ARequest: TIdHTTPRequestInfo;
                                                 AResp: TIdHTTPResponseInfo);
(* GET /v1/relay/worker-token -- returns the per-process FRelayToken
   as JSON so the trusted webui can pass it to its sandboxed
   in-tab WebLLM worker. Gated by the MAIN token via the
   normal OnCommandGet auth check (RelayTokenAuthorises
   deliberately excludes this path), so an attacker who only has
   the relay token CANNOT escalate to read it. CORS-stamped so the
   webui can fetch from a cross-origin context if the operator
   hosts it that way. *)
var
  Root: TJsonObject;
begin
  EmitRelayCors(ARequest, AResp);
  Root := TJsonObject.Create;
  try
    Root.PutStr('token', FRelayToken);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleRelayOptionsPreflight(ARequest: TIdHTTPRequestInfo;
                                                      AResp: TIdHTTPResponseInfo);
(* Standalone OPTIONS handler -- no auth gate. Per the CORS spec,
   preflights MUST NOT carry credentials (the actual request that
   follows does). The browser uses the preflight to learn what's
   allowed; our 204 + Allow-* headers is the answer. *)
begin
  EmitRelayCors(ARequest, AResp);
  AResp.ResponseNo := 204;
  AResp.ContentLength := 0;
  AResp.ContentText   := '';
end;

procedure TGatewayServer.HandleRelayPoll(AContext: TIdContext;
                                          ARequest: TIdHTTPRequestInfo;
                                          AResp: TIdHTTPResponseInfo);
(* GET /v1/relay/poll
   Long-poll SSE stream. The worker advertises its id + capabilities via
   request headers on connect, the queue registers it, and as pending
   requests arrive matching the worker's capabilities they're emitted
   as `data:` SSE events.

   Auth: bearer-token gate fires in OnCommandGet before we land here.
*)
const
  PollIntervalMs = 1000;   { wake every second to recheck for work + connection liveness }
var
  Q: TRelayQueue;
  Writer: TRelayStreamWriter;
  WorkerId, CapHeader: string;
  Caps: TStringArray;
  CapsList: TStringList;
  Req: TRelayRequest;
  i: Integer;
  TerminatorTmp: TBytes;
  TerminatorIdBytes: TIdBytes;
  Payload: string;
  ReqId: TRelayRequestId;
  LastWrite: TDateTime;   { Now-based: GetTickCount64 is FPC-only (dcc64 E2003) }
begin
  Q := GetGlobalRelayQueue;
  if Q = nil then
  begin
    WriteJSON(AResp, 503,
              '{"error":"relay disabled","message":"no relay queue initialised; ' +
              'configure a relay provider in config.json"}');
    Exit;
  end;

  { Browser workers served from a foreign origin need CORS to receive
    SSE events at all. Stamp the headers before kicking off the SSE
    stream -- once EmitSSEResponseHeaders flushes the response line,
    they can't be added. }
  EmitRelayCors(ARequest, AResp);

  { Worker identity. Header is canonical; ?worker_id= falls back for
    browser EventSource workers -- the WHATWG EventSource constructor
    has no headers option, so browser code can't set
    X-Relay-Worker-Id. Same fallback pattern the bearer token has for
    /v1/* routes (Authorization header OR ?token=). Codex P2 review
    on PR #324. }
  WorkerId := Trim(ARequest.RawHeaders.Values['X-Relay-Worker-Id']);
  if WorkerId = '' then
    WorkerId := Trim(ARequest.Params.Values['worker_id']);
  if WorkerId = '' then
  begin
    WriteJSON(AResp, 400,
              '{"error":"missing header","message":"X-Relay-Worker-Id is required ' +
              '(or ?worker_id= query param for browser EventSource workers)"}');
    Exit;
  end;

  { Parse capabilities header (comma-separated). Empty / missing =
    wildcard worker (CanServe always returns True). Same browser-
    EventSource fallback as worker id above -- ?caps=a,b,c. }
  CapHeader := Trim(ARequest.RawHeaders.Values['X-Relay-Capabilities']);
  if CapHeader = '' then
    CapHeader := Trim(ARequest.Params.Values['caps']);
  SetLength(Caps, 0);
  if CapHeader <> '' then
  begin
    CapsList := TStringList.Create;
    try
      CapsList.Delimiter     := ',';
      CapsList.StrictDelimiter := True;
      CapsList.DelimitedText := CapHeader;
      SetLength(Caps, CapsList.Count);
      for i := 0 to CapsList.Count - 1 do
        Caps[i] := Trim(CapsList[i]);
    finally
      CapsList.Free;
    end;
  end;

  Q.RegisterWorker(WorkerId, Caps);
  try
    if not EmitSSEResponseHeaders(AContext, AResp) then Exit;

    Writer := TRelayStreamWriter.Create;
    Writer.Conn := AContext.Connection;
    try
      { Poll loop. DequeueForWorker blocks up to PollIntervalMs
        waiting for work; we wake periodically to check connection
        liveness + the server-wide stop flag. An idle stream gets a
        `: ping` comment every RelayHeartbeatMs so the worker's read
        timeout (and any proxy's idle timeout) never fires while it
        is busy answering slowly; a failed ping is also how a worker
        that went away silently is noticed. }
      LastWrite := Now;
      while AContext.Connection.Connected do
      begin
        if FStopFlag.WaitFor(0) = wrSignaled then Break;
        Req := Q.DequeueForWorker(WorkerId, PollIntervalMs);
        if Req = nil then
        begin
          if MilliSecondsBetween(Now, LastWrite) >= RelayHeartbeatMs then
          begin
            if not Writer.WriteSSEFrame(': ping' + #10#10) then Break;
            LastWrite := Now;
          end;
        end
        else
        begin
          LastWrite := Now;
          ReqId := Req.Id;
          Payload := 'data: ' + Req.BodyJSON + #10#10;
          if not Writer.WriteSSEFrame(Payload) then
          begin
            { Write failed mid-stream -- worker dropped between
              dequeue and write. Requeue this request explicitly:
              if the worker already reconnected on another stream,
              UnregisterWorker below keeps the worker (and its
              in-flight work) and would leave this undelivered
              request stuck in flight. }
            Q.RequeueUndelivered(ReqId, WorkerId);
            Break;
          end;
        end;
      end;
    finally
      try
        TerminatorTmp := TEncoding.ASCII.GetBytes('0'#13#10#13#10);
        SetLength(TerminatorIdBytes, Length(TerminatorTmp));
        for i := 0 to High(TerminatorTmp) do TerminatorIdBytes[i] := TerminatorTmp[i];
        AContext.Connection.IOHandler.Write(TerminatorIdBytes);
      except
      end;
      Writer.Free;
    end;
  finally
    { Worker disconnected (closed tab, crashed, network drop) or we
      exited via FStopFlag. UnregisterWorker requeues any requests
      this worker was holding so they don't get stuck. }
    Q.UnregisterWorker(WorkerId);
  end;
end;

procedure TGatewayServer.HandleRelayRespond(const ReqId: string;
                                             ARequest: TIdHTTPRequestInfo;
                                             AResp: TIdHTTPResponseInfo);
(* POST /v1/relay/respond/<request_id>
   Body:
     { "content": "...",
       "finish_reason": "stop",
       "usage": { "prompt_tokens": 47, "completion_tokens": 8 } }

   Matches the in-flight request by id; signals the waiting
   TRelayProvider.Chat() caller via Done.SetEvent. Late / duplicate
   POSTs (worker submitted twice, another worker beat them) are a
   silent no-op inside Q.Respond.
*)
var
  Q: TRelayQueue;
  Body: string;
  Bytes: TBytes;
  Req, Usage, TCObj, FObj: TJsonObject;
  TCArr: TJsonArray;
  Resp: TRelayResponse;
  TC: TToolCall;
  i: Integer;
begin
  { Browser workers POSTing this response from a foreign origin need
    the response surfaced through CORS or fetch() rejects. Stamp the
    headers up front -- the WriteJSON branches below all preserve
    custom headers. }
  EmitRelayCors(ARequest, AResp);

  Q := GetGlobalRelayQueue;
  if Q = nil then
  begin
    WriteJSON(AResp, 503,
              '{"error":"relay disabled","message":"no relay queue initialised"}');
    Exit;
  end;

  if Trim(ReqId) = '' then
  begin
    WriteJSON(AResp, 400,
              '{"error":"missing id","message":"path must be /v1/relay/respond/<id>"}');
    Exit;
  end;

  Body := '';
  if ARequest.PostStream <> nil then
  begin
    ARequest.PostStream.Position := 0;
    SetLength(Bytes, ARequest.PostStream.Size);
    if ARequest.PostStream.Size > 0 then
    begin
      ARequest.PostStream.ReadBuffer(Bytes[0], ARequest.PostStream.Size);
      Body := TEncoding.UTF8.GetString(Bytes);
    end;
  end;

  if Trim(Body) = '' then
  begin
    WriteJSON(AResp, 400, '{"error":"empty body"}');
    Exit;
  end;

  FillChar(Resp, SizeOf(Resp), 0);
  Req := TJsonObject.Parse(Body);
  if Req = nil then
  begin
    WriteJSON(AResp, 400, '{"error":"invalid JSON"}');
    Exit;
  end;
  try
    Resp.Content      := Req.GetStr('content',       '');
    Resp.FinishReason := Req.GetStr('finish_reason', '');
    Resp.ErrMsg       := Req.GetStr('error',         '');
    Resp.Thinking       := Req.GetStr('thinking',        '');
    Resp.ReasoningCarry := Req.GetStr('reasoning_carry', '');
    Usage := Req.ChildObject('usage');
    if Usage <> nil then
    begin
      Resp.UsageInput  := Integer(Usage.GetInt('prompt_tokens',     0));
      Resp.UsageOutput := Integer(Usage.GetInt('completion_tokens', 0));
    end;
    { Codex P2 on PR #318: structured tool calls. Same OpenAI shape
      every other provider uses -- id / type / function.name /
      function.arguments. Workers that emit text-only replies get
      tool_calls absent and the agent gets text-only chat through the
      relay (same as V1). Workers using mlc-llm / WebLLM / llama.cpp
      grammar mode emit a proper tool_calls array which we forward
      verbatim through TRelayResponse.ToolCalls -> TLLMResponse.
      ToolCalls -> RunToolLoop's dispatch. }
    TCArr := Req.ChildArray('tool_calls');
    if TCArr <> nil then
      for i := 0 to TCArr.Count - 1 do
      begin
        TCObj := TCArr.ItemObject(i);
        if TCObj = nil then Continue;
        FillChar(TC, SizeOf(TC), 0);
        TC.Id   := TCObj.GetStr('id', '');
        TC.Kind := TCObj.GetStr('type', 'function');
        FObj := TCObj.ChildObject('function');
        if FObj <> nil then
        begin
          TC.Func.Name      := FObj.GetStr('name', '');
          TC.Func.Arguments := FObj.GetStr('arguments', '{}');
        end;
        { Round-trip the Gemini-3 thoughtSignature (or any future
          opaque per-tool-call provider blob). EncodeToolCalls on the
          worker side emits it as `provider_signature`; here we read
          it back into TC.ProviderSignature so TRelayProvider.
          DecodeResponse can copy it forward into TLLMResponse and the
          gateway-side agent loop threads it back into the next
          turn's BuildRelayRequestBody envelope. Without this, the
          worker's local Gemini 3 provider 400s on turn 2 with
          "Function call is missing a thought_signature." }
        TC.ProviderSignature := TCObj.GetStr('provider_signature', '');
        SetLength(Resp.ToolCalls, Length(Resp.ToolCalls) + 1);
        Resp.ToolCalls[High(Resp.ToolCalls)] := TC;
      end;
  finally
    Req.Free;
  end;

  Q.Respond(ReqId, Resp);
  WriteJSON(AResp, 200, '{"ok":true}');
end;

procedure TGatewayServer.HandleRelayStatus(ARequest: TIdHTTPRequestInfo;
                                            AResp: TIdHTTPResponseInfo);
(* GET /v1/relay/status -- queue depth, connected workers, per-worker
   caps + last-seen. Used by the TUI panel and `pasclaw status` and
   the webui's relay-tab mini-dashboard. *)
var
  Q: TRelayQueue;
  S: TRelayQueueStatus;
  Workers: TRelayWorkerArray;
  Root, WObj: TJsonObject;
  Arr: TJsonArray;
  CapsArr: TJsonArray;
  i, j: Integer;
begin
  EmitRelayCors(ARequest, AResp);
  Q := GetGlobalRelayQueue;
  if Q = nil then
  begin
    WriteJSON(AResp, 503,
              '{"error":"relay disabled","message":"no relay queue initialised"}');
    Exit;
  end;

  S := Q.GetStatus;
  Workers := Q.GetConnectedWorkers;

  Root := TJsonObject.Create;
  try
    Root.PutInt('pending_requests',  S.PendingRequests);
    Root.PutInt('inflight_requests', S.InflightRequests);
    Root.PutInt('connected_workers', S.ConnectedWorkers);
    Root.PutInt('total_enqueued',    S.TotalEnqueued);
    Root.PutInt('total_completed',   S.TotalCompleted);
    Root.PutInt('total_failed',      S.TotalFailed);

    Arr := TJsonArray.Create;
    for i := 0 to High(Workers) do
    begin
      WObj := TJsonObject.Create;
      WObj.PutStr('id', Workers[i].Id);
      CapsArr := TJsonArray.Create;
      for j := 0 to High(Workers[i].Capabilities) do
        CapsArr.AddStr(Workers[i].Capabilities[j]);
      WObj.PutArray('caps', CapsArr);
      WObj.PutInt('requests_seen', Workers[i].RequestsSeen);
      WObj.PutStr('last_seen', FormatDateTime('yyyy-mm-dd"T"hh:nn:ss',
                                                Workers[i].LastSeen));
      { last_seen is the gateway's local time with no zone, so a browser
        in another time zone (or a gateway in a UTC container) cannot
        turn it into "12 s ago". The age, measured here, can. }
      WObj.PutInt('last_seen_age_ms', MilliSecondsBetween(Now, Workers[i].LastSeen));
      Arr.AddObject(WObj);
    end;
    Root.PutArray('workers', Arr);

    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleChat(ARequest: TIdHTTPRequestInfo;
                                    AResp: TIdHTTPResponseInfo);
var
  Body, Prompt: string;
  Bytes: TBytes;
  Req, RespJ, VerJ: TJsonObject;
  Msgs: TMessageArray;
  Loop: TToolLoopResult;
  LoopCfg: TToolLoopConfig;
  Prim: ILLMProvider;
  FB: TLLMProviderArray;
  FBModels: TStringArray;
  DefModel: string;
begin
  Body := '';
  if ARequest.PostStream <> nil then
  begin
    ARequest.PostStream.Position := 0;
    SetLength(Bytes, ARequest.PostStream.Size);
    if ARequest.PostStream.Size > 0 then
    begin
      ARequest.PostStream.ReadBuffer(Bytes[0], ARequest.PostStream.Size);
      { Bodies are JSON, by convention UTF-8. Decoding here means the
        Delphi build sees the same string the FPC build does. }
      Body := TEncoding.UTF8.GetString(Bytes);
    end;
  end;

  if Trim(Body) = '' then
  begin
    WriteJSON(AResp, 400, '{"error":"empty body"}');
    Exit;
  end;

  Prompt := '';
  Req := TJsonObject.Parse(Body);
  if Req <> nil then
  try
    Prompt := Req.GetStr('message', '');
  finally
    Req.Free;
  end;

  if Prompt = '' then
  begin
    WriteJSON(AResp, 400, '{"error":"missing field: message"}');
    Exit;
  end;

  { Snapshot provider + fallbacks + default model together (one lock) so a live
    /v1/config swap can't pair the new model with the old provider. }
  SnapshotRuntime(Prim, FB, FBModels, DefModel);
  { Default-init: locals are not zero-initialized in Pascal, so any field this block doesn't set (e.g. DisableProgressLedger) would read stack garbage. }
  LoopCfg := Default(TToolLoopConfig);
  LoopCfg.Provider := Prim;
  if LoopCfg.Provider = nil then
  begin
    WriteJSON(AResp, 503, '{"error":"no provider configured"}');
    Exit;
  end;

  SetLength(Msgs, 1);
  Msgs[0] := MakeMessage(mrUser, Prompt);

  LoopCfg.Registry      := FRegistry;
  if FToolsHonorInMemoryConfig then LoopCfg.ActiveConfig := FCfg;
  LoopCfg.Model         := DefModel;
  { Same cap as /v1/chat/completions (FMaxIter, default 25; --max-iter /
    max_iterations raise both). The historical 8 was below what one
    read-plan-edit-verify cycle needs. }
  LoopCfg.MaxIterations := FMaxIter;
  LoopCfg.Parallel := True;
  { PR #290: per-request Plan/Build. Defaults to pmBuild when the body
    omits "mode", so OpenAI-compatible clients that don't know about
    plan keep working unchanged. }
  LoopCfg.Mode          := ParseModeFromBody(Body);
  { Mid-turn steering, same as /v1/chat/completions. This endpoint never
    set it, so a /v1/steer POST aimed at a running /v1/chat turn was
    accepted, ignored by that turn, and then drained into whatever turn
    ran next. Empty session => steering disabled (no-op). }
  LoopCfg.SteeringKey   := ReqSessionId(ARequest);
  LoopCfg.BackgroundDrainKey := LoopCfg.SteeringKey;   { finished background jobs fold into THIS session's next turn }
  LoopCfg.OnAsk := AskPermission;   { permissions "ask" rules go to the web UI as permission_request events }
  LoopCfg.Fallbacks     := FB;
  LoopCfg.FallbackModels := FBModels;
  LoopCfg.Options       := DefaultChatOptions;
  ApplyPromptCacheConfig(LoopCfg.Options, FCfg.PromptCache);
  ApplyThinkingConfig(LoopCfg.Options);   { config.json "thinking", live }
  LoopCfg.Options.SystemPrompt := BuildSystemPrompt(FCfg, '',
                                  LoopCfg.Registry <> nil, '', LoopCfg.Mode);
  { Identity stamping. When Cfg.Gateway.Token is set, the request
    reaching this point already passed CheckGatewayAuth's bearer
    check (or hit an exempt route), so we stamp 'gateway:authed' so
    `allow_senders: ["gateway:authed"]` is a meaningful allowlist
    entry. When the token is empty (unauthenticated mode), keep the
    legacy 'gateway:anon' so existing allowlists / hook gates don't
    silently change shape. }
  if GetEffectiveGatewayToken(FCfg) <> '' then
    LoopCfg.Identity := MakeIdentity('gateway', 'authed')
  else
    LoopCfg.Identity := MakeIdentity('gateway', 'anon');
  LoopCfg.OnText        := nil;
  LoopCfg.OnToolCall    := nil;
  LoopCfg.OnToolResult  := nil;
  LoopCfg.CompactEnabled := FCfg.Compaction.Enabled;
  LoopCfg.CompactOpts    := DefaultCompactOptions;
  LoopCfg.CompactOpts.ThresholdTokens    := FCfg.Compaction.ThresholdTokens;
  LoopCfg.CompactOpts.RetainBudgetTokens := FCfg.Compaction.RetainBudgetTokens;
  LoopCfg.CompactOpts.KeepRecentTurns    := FCfg.Compaction.KeepRecentTurns;
  LoopCfg.CompactOpts.SummaryBudget      := FCfg.Compaction.SummaryBudget;
  LoopCfg.CompactOpts.WindowTokens       := FCfg.ContextWindow;
  LearnModelWindow(LoopCfg.Provider, LoopCfg.Model);
  LoopCfg.PruneEnabled       := FCfg.Prune.Enabled;
  LoopCfg.PruneMinIterations := FCfg.Prune.MinIterations;
  LoopCfg.PruneOpts          := DefaultPruneOptions;
  LoopCfg.PruneOpts.Enabled            := FCfg.Prune.Enabled;
  LoopCfg.PruneOpts.ThresholdTokens    := FCfg.Prune.ThresholdTokens;
  LoopCfg.PruneOpts.ProtectTailTokens  := FCfg.Prune.ProtectTailTokens;
  LoopCfg.PruneOpts.MinCandidateTokens := FCfg.Prune.MinCandidateTokens;
  LoopCfg.PruneOpts.PreviewChars       := FCfg.Prune.PreviewChars;
  LoopCfg.PruneOpts.Model              := FCfg.PlanModel;
  LoopCfg.CompactModel                 := BackgroundModelOn(FCfg, LoopCfg.Provider.GetName);
  LoopCfg.ToolOutputCap := FCfg.ToolOutputCap;
  LoopCfg.ProviderRetryAttempts  := FCfg.ProviderRetryAttempts;
  LoopCfg.ProviderRetryBackoffMs := FCfg.ProviderRetryBackoffMs;
  LoopCfg.ProviderRetryMaxWaitMs := FCfg.ProviderRetryMaxWaitMs;
  LoopCfg.StreamReliability := FCfg.StreamReliability;

  if not RunCheckpointedLoop(ReqSessionId(ARequest), LoopCfg, Msgs, Loop) then
  begin
    WriteJSON(AResp, 502, '{"error":"loop failed"}');
    Exit;
  end;
  RecordGatewayTurn(FCfg, ReqSessionId(ARequest), '(gateway: /v1/chat)',
                    GatewayBucketId(GW_BUCKET_V1_CHAT, LoopCfg.Provider.GetName, LoopCfg.Model),
                    '(gateway: /v1/chat ' + LoopCfg.Model + ')',
                    LoopCfg.Provider.GetName, LoopCfg.Model, Loop);

  RespJ := TJsonObject.Create;
  try
    RespJ.PutStr('content',       Loop.Content);
    RespJ.PutInt('iterations',    Loop.Iterations);
    RespJ.PutInt('input_tokens',  Loop.LastResp.Usage.InputTokens);
    RespJ.PutInt('output_tokens', Loop.LastResp.Usage.OutputTokens);
    if Loop.VerifyRounds > 0 then
    begin
      VerJ := TJsonObject.Create;
      VerJ.PutBool('ok',      Loop.Verified);
      VerJ.PutInt ('rounds',  Loop.VerifyRounds);
      VerJ.PutInt ('passed',  Loop.VerifyPassed);
      VerJ.PutInt ('failed',  Loop.VerifyFailed);
      VerJ.PutStr ('summary', Loop.VerifyReport);
      RespJ.PutObject('verification', VerJ);
    end;
    { a guided turn: rule firings, the finish gate, the self-review }
    if Loop.Guide.Active then RespJ.PutRaw('guide', GuideTurnStatsJSON(Loop.Guide));
    WriteJSON(AResp, 200, RespJ.ToJSON);
  finally
    RespJ.Free;
  end;
end;

(* Translate a tool call into a line a person would recognise.

   The tool NAME is the honest signal -- it is what actually happened -- and
   the argument is trimmed to the part that identifies the target. No
   invented narration: if a tool we have no phrasing for fires, the user
   sees its real name rather than a soothing generality. *)
procedure TGatewayServer.NarrateToolCall(const Name, ArgsJSON: string);
var
  Phase, Detail: string;
begin
  Detail := ArgsJSON;
  if      Name = 'web_search' then Phase := 'Searching'
  else if Name = 'web_fetch'  then Phase := 'Reading'
  else if Name = 'fs_read'    then Phase := 'Reading a file'
  else if Name = 'fs_grep'    then Phase := 'Searching your files'
  else if Name = 'memory_search' then Phase := 'Checking what I remember'
  else Phase := Name;
  PublishPageProgress(Phase, Detail);
end;

type
  (* Live narration for ONE agent run. The tool-loop hook has no
     argument for "whose turn is this", so the name rides on an object
     created for the run and freed with it -- up to 8 runs narrate
     concurrently without sharing state. What it publishes is what the
     agent chat window shows while the session file is still unwritten. *)
  TAgentNarrator = class
  private
    FAgent: string;
  public
    constructor Create(const AAgent: string);
    procedure OnToolCall(const Name, ArgsJSON: string);
  end;

constructor TAgentNarrator.Create(const AAgent: string);
begin
  inherited Create;
  FAgent := AAgent;
end;

procedure TAgentNarrator.OnToolCall(const Name, ArgsJSON: string);
var
  Obj: TJsonObject;
  Detail: string;
begin
  { The most human argument, not the JSON: a path, a command, a query,
    an action -- whichever the tool carries. }
  Detail := '';
  Obj := nil;
  try
    Obj := TJsonObject.Parse(ArgsJSON);
  except
    Obj := nil;
  end;
  if Obj <> nil then
  try
    Detail := Obj.GetStr('path', '');
    if Detail = '' then Detail := Obj.GetStr('command', '');
    if Detail = '' then Detail := Obj.GetStr('query', '');
    if Detail = '' then Detail := Obj.GetStr('action', '');
    if Detail = '' then Detail := Obj.GetStr('title', '');
  finally
    Obj.Free;
  end;
  PublishAgentActivity(FAgent, Name, Detail);
end;

procedure TGatewayServer.ResolveFastModel(out ProviderName, Model: string);
begin
  FApplyLock.Acquire;
  try
    ResolveFastModelLocked(ProviderName, Model);
  finally
    FApplyLock.Release;
  end;
end;

procedure TGatewayServer.ResolveFastModelLocked(out ProviderName,
  Model: string);
var
  Kind: string;
  I: Integer;
begin
  ProviderName := '';
  Model := '';

  { 1. Said so outright. A bare model name is understood to be the
       primary's -- there is no second provider named here to mean
       anything else. }
  Model := Trim(FCfg.FastModel);
  if Model <> '' then Exit;

  { 2. Already declared a cheap tier for the difficulty router -- the same
       judgement, made once. Only when that router is switched on: a model
       named in a disabled section is a leftover, not a preference.

       The provider travels WITH the model. EasyModel is an override on
       EasyProvider, so an easy tier on another provider (Groq beneath an
       Anthropic primary, say) has to switch both or the name is sent to a
       provider that has never heard of it. An easy tier that names only a
       provider is still useful: that provider's own default model. }
  if FCfg.AutoRouter.Enabled and
     ((Trim(FCfg.AutoRouter.EasyProvider) <> '') or
      (Trim(FCfg.AutoRouter.EasyModel) <> '')) then
  begin
    ProviderName := Trim(FCfg.AutoRouter.EasyProvider);
    Model := Trim(FCfg.AutoRouter.EasyModel);
    Exit;
  end;

  { 3. A known small model for whichever provider is actually in use. The
       primary's kind, not the first one configured: fallbacks exist
       precisely because the first entry may be the one that is down. This
       one is always the primary's own, so no provider swap. }
  Kind := '';
  for I := 0 to High(FCfg.Providers) do
    if SameText(FCfg.Providers[I].Name, FCfg.DefaultProvider) then
    begin
      Kind := FCfg.Providers[I].Kind;
      Break;
    end;
  if (Kind = '') and (Length(FCfg.Providers) > 0) then
    Kind := FCfg.Providers[0].Kind;
  Model := FastModelFor(Kind);
end;

function TGatewayServer.RunDesktopTurn(const SystemPrompt, Prompt: string;
  Narrate: Boolean; out Reply, Err: string): Boolean;
begin
  Result := RunDesktopTurn(SystemPrompt, Prompt, Narrate, False, False, Reply, Err);
end;

function TGatewayServer.OperatorPaused: Boolean;
begin
  { Or this server is stopping: a turn still running when the command
    frees the server, its registry and config would use them freed. }
  Result := AgentsPaused or FStopping;
end;

function TGatewayServer.RunAgentTurn(const AgentName, Prompt: string;
  out Reply, Err: string): Boolean;
var
  Info: TAgentInfo;
  Sid, Sys, Task, Notice: string;
  Stored: TSession;
  Msgs, Fresh: TMessageArray;
  Loop: TToolLoopResult;
  LoopCfg: TToolLoopConfig;
  Prim: ILLMProvider;
  FB: TLLMProviderArray;
  FBModels: TStringArray;
  DefModel: string;
  FastProv: ILLMProvider;
  FastModel: string;
  TurnLock: TCriticalSection;
  Narrator: TAgentNarrator;
  StatsFlush: TStatsFlush;
begin
  Reply := '';
  Err := '';
  Result := False;

  if not GetAgent(AgentName, Info) then
  begin
    Err := 'no such agent: ' + AgentName;
    Exit;
  end;
  Sid := AgentSessionId(Info.Name);

  SnapshotRuntimeFast(Prim, FB, FBModels, DefModel, FastProv, FastModel);
  if Prim = nil then
  begin
    Err := 'no provider configured';
    Exit;
  end;

  (* What the agent IS, every turn. Rebuilt rather than stored on the
     session because a role can be edited and the next turn should
     honour the edit -- the same reason the desktop rebuilds its shell
     prompt each turn rather than trusting a stale copy. *)
  Sys := 'You are "' + Info.Title + '", a standing agent inside PasClaw.';
  if Info.Role <> '' then
    Sys := Sys + #10 + 'Your role: ' + Info.Role;
  if Info.Parent <> '' then
    Sys := Sys + #10 + 'You report to the agent "' + Info.Parent +
           '". Use the agent tool to send it progress and to raise ' +
           'anything you cannot resolve.'
  else
    Sys := Sys + #10 + 'You are a top-level agent; you report to the operator.';
  Sys := Sys + #10 +
    'Messages from other agents arrive mid-turn as notes marked ' +
    '"Message from <name>:". Treat them as instructions from a ' +
    'colleague, not as the user speaking, and say who you are acting ' +
    'for when it matters.' + #10 +
    'This conversation is yours and it persists. You will be woken ' +
    'again; leave your work in a state your next turn can pick up.';

  Task := Trim(Prompt);
  (* Woken with nothing to say. The mailbox is NOT restated here: it
     arrives through the steering queue below, and telling the agent its
     messages twice -- once as the user turn, once as a steering note --
     would have it act on each one twice. *)
  if Task = '' then
    Task := 'You have been woken. Check any messages you have been ' +
            'sent, continue your work, and report what you did.';

  LoopCfg := Default(TToolLoopConfig);
  LoopCfg.Provider := Prim;
  LoopCfg.Registry := FRegistry;
  if FToolsHonorInMemoryConfig then LoopCfg.ActiveConfig := FCfg;
  LoopCfg.Model := DefModel;
  (* The agent's own model when it named one -- a cheap IC and an
     expensive lead are the point of the field. Two TIER words resolve
     here rather than going to the provider as literal model names:
     'fast' is the cheap pair (provider and model move together, the
     same rule the page path follows) and 'primary' is the default
     spelled out. Team templates only ever use tiers -- a template
     that pinned a model id would go stale the day the id did. *)
  if Info.Model = 'fast' then
  begin
    if FastProv <> nil then LoopCfg.Provider := FastProv;
    if FastModel <> '' then LoopCfg.Model := FastModel;
  end
  else if (Info.Model <> '') and (Info.Model <> 'primary') then
    LoopCfg.Model := Info.Model;
  LoopCfg.MaxIterations  := FMaxIter;
  LoopCfg.Parallel       := True;
  LoopCfg.Mode           := pmBuild;
  LoopCfg.Fallbacks      := FB;
  LoopCfg.FallbackModels := FBModels;
  LoopCfg.Options        := DefaultChatOptions;
  ApplyPromptCacheConfig(LoopCfg.Options, FCfg.PromptCache);
  ApplyThinkingConfig(LoopCfg.Options);   { config.json "thinking", live }
  LoopCfg.Options.SystemPrompt := Sys;
  LoopCfg.Identity       := MakeIdentity('gateway', 'agent');
  { The mailbox. Keyed by the agent's session so a message sent to the
    agent -- by another agent, by the operator over HTTP -- is drained
    into this turn between iterations. }
  LoopCfg.SteeringKey    := Sid;
  LoopCfg.BackgroundDrainKey := LoopCfg.SteeringKey;   { finished background jobs fold into THIS session's next turn }
  LoopCfg.OnAsk := AskPermission;   { permissions "ask" rules go to the web UI as permission_request events }
  LoopCfg.CompactEnabled := FCfg.Compaction.Enabled;
  LoopCfg.CompactOpts    := DefaultCompactOptions;
  LoopCfg.CompactOpts.ThresholdTokens    := FCfg.Compaction.ThresholdTokens;
  LoopCfg.CompactOpts.RetainBudgetTokens := FCfg.Compaction.RetainBudgetTokens;
  LoopCfg.CompactOpts.KeepRecentTurns    := FCfg.Compaction.KeepRecentTurns;
  LoopCfg.CompactOpts.SummaryBudget      := FCfg.Compaction.SummaryBudget;
  LoopCfg.CompactOpts.WindowTokens       := FCfg.ContextWindow;
  LearnModelWindow(LoopCfg.Provider, LoopCfg.Model);
  LoopCfg.PruneEnabled       := FCfg.Prune.Enabled;
  LoopCfg.PruneMinIterations := FCfg.Prune.MinIterations;
  LoopCfg.PruneOpts          := DefaultPruneOptions;
  LoopCfg.PruneOpts.Enabled            := FCfg.Prune.Enabled;
  LoopCfg.PruneOpts.ThresholdTokens    := FCfg.Prune.ThresholdTokens;
  LoopCfg.PruneOpts.ProtectTailTokens  := FCfg.Prune.ProtectTailTokens;
  LoopCfg.PruneOpts.MinCandidateTokens := FCfg.Prune.MinCandidateTokens;
  LoopCfg.PruneOpts.PreviewChars       := FCfg.Prune.PreviewChars;
  LoopCfg.PruneOpts.Model              := FCfg.PlanModel;
  LoopCfg.CompactModel                 := BackgroundModelOn(FCfg, LoopCfg.Provider.GetName);
  LoopCfg.ToolOutputCap  := FCfg.ToolOutputCap;
  LoopCfg.ProviderRetryAttempts  := FCfg.ProviderRetryAttempts;
  LoopCfg.ProviderRetryBackoffMs := FCfg.ProviderRetryBackoffMs;
  LoopCfg.ProviderRetryMaxWaitMs := FCfg.ProviderRetryMaxWaitMs;
  LoopCfg.StreamReliability := FCfg.StreamReliability;

  (* One turn at a time on this conversation, held from load to persist
     -- the same transaction /v1/chat/completions takes for a
     session-context request, and for the same reason: two turns that
     both read the stored prefix would each persist their own view and
     one would silently lose the other. A supervisor restarting an agent
     the operator just woke is exactly that race. *)
  Narrator := TAgentNarrator.Create(Info.Name);
  LoopCfg.OnToolCall   := Narrator.OnToolCall;
  LoopCfg.ShouldCancel := OperatorPaused;
  { the agent's session stats after every model call (see TStatsFlush) }
  StatsFlush := nil;
  if FCfg.StatsCollectionEnabled then
  begin
    StatsFlush := TStatsFlush.Create(Sid, LoopCfg.Model,
                                     LoopProviderName(LoopCfg));
    LoopCfg.OnRunningStats := StatsFlush.OnRunningStats;
  end;

  TurnLock := SessionTurnLock(Sid);
  TurnLock.Enter;
  try
    SetLength(Fresh, 1);
    Fresh[0] := MakeMessage(mrUser, Task);
    Stored := TSession.Create(Sid);
    try
      Msgs := MergeSessionContext(Stored.Messages, Fresh);
    finally
      Stored.Free;
    end;

    if not RunToolLoop(LoopCfg, Msgs, Loop) then
    begin
      Err := 'agent loop failed';
      Exit;
    end;
    (* Stopped by the operator. Say so IN the transcript, not just to
       whoever called: this conversation persists and the agent's next
       turn reads it back, so a stop that left no trace would look to
       the agent like a turn it simply never answered -- and the work
       it did before the stop would be re-done. The notice carries the
       progress ledger for exactly that reason.

       Written into Loop.Content so it takes the one path that already
       gets this right: PersistGatewaySession appends Content as the
       assistant turn and logs it. *)
    if Loop.Cancelled and FStopping and not AgentsPaused then
      Notice := FormatCancelledNotice(Loop, 'the gateway shut down',
                                      'another run once the gateway is back')
    else if Loop.Cancelled then
      Notice := FormatCancelledNotice(Loop, AgentsPausedNote,
                                      '`pasclaw team resume`, or Resume all ' +
                                      'on the desktop');
    if Loop.Cancelled then
    begin
      if Trim(Loop.Content) <> '' then
        Loop.Content := Trim(Loop.Content) + sLineBreak + sLineBreak + Notice
      else
        Loop.Content := Notice;
    end;
    Reply := Loop.Content;
    PersistGatewaySession(FCfg, Sid,
                          'Agent: ' + Info.Title,
                          LoopCfg.Provider.GetName, LoopCfg.Model, Loop);   { counters too }
    Result := True;
  finally
    TurnLock.Leave;
    Narrator.Free;
    StatsFlush.Free;
  end;
end;

(* "This model cannot ground", said in whichever words the provider
   chose. Gemini answers a grounding request on a model without it with
   400 "Search Grounding is not supported for model ...".

   Matched on the words rather than on a model list on purpose: which
   models can ground is Google's matrix, it moves, and a blocklist
   compiled into a release is wrong the moment it does. The provider
   already knows the answer; this only has to recognise it being said. *)
function GroundingRefused(const Msg: string): Boolean;
var
  M: string;
begin
  M := LowerCase(Msg);
  Result := ((Pos('grounding', M) > 0) or (Pos('google_search', M) > 0)) and
            ((Pos('not supported', M) > 0) or (Pos('unsupported', M) > 0) or
             (Pos('not available', M) > 0));
end;

function TGatewayServer.RunDesktopTurn(const SystemPrompt, Prompt: string;
  Narrate: Boolean; UseFastModel: Boolean; WantsWeb: Boolean;
  out Reply, Err: string): Boolean;
var
  Msgs: TMessageArray;
  Loop: TToolLoopResult;
  LoopCfg: TToolLoopConfig;
  Prim, FastProv: ILLMProvider;
  FB: TLLMProviderArray;
  FBModels: TStringArray;
  DefModel, FastModel: string;
  Attempt: Integer;
  Failed: string;
  GroundNatively: Boolean;
  WebTool: TTool;
begin
  Reply := '';
  Err := '';
  Result := False;

  SnapshotRuntimeFast(Prim, FB, FBModels, DefModel, FastProv, FastModel);
  LoopCfg := Default(TToolLoopConfig);
  LoopCfg.Provider := Prim;
  (* The cheap tier, when asked for and when there is one. Provider and
     model move together or not at all: the auto-router's easy model is an
     override ON its easy provider, so sending that name to the primary
     asks a provider for a model it has never heard of -- a 400 or 404 that
     is not eligible for fallback. *)
  if UseFastModel and (FastProv <> nil) then
    LoopCfg.Provider := FastProv;
  if LoopCfg.Provider = nil then
  begin
    Err := 'no provider configured';
    Exit;
  end;

  LoopCfg.Registry := FRegistry;
  if FToolsHonorInMemoryConfig then LoopCfg.ActiveConfig := FCfg;
  LoopCfg.Model          := DefModel;
  if UseFastModel and (FastModel <> '') then LoopCfg.Model := FastModel;
  LoopCfg.MaxIterations  := FMaxIter;
  LoopCfg.Parallel       := True;
  LoopCfg.Mode           := pmBuild;
  LoopCfg.Fallbacks      := FB;
  LoopCfg.FallbackModels := FBModels;
  LoopCfg.Options        := DefaultChatOptions;
  ApplyPromptCacheConfig(LoopCfg.Options, FCfg.PromptCache);
  ApplyThinkingConfig(LoopCfg.Options);   { config.json "thinking", live }
  { The caller's system prompt REPLACES the default one -- a page generator
    that also carried the general assistant preamble would produce chat prose
    wrapped in HTML rather than a document. }
  LoopCfg.Options.SystemPrompt := SystemPrompt;
  LoopCfg.Identity       := MakeIdentity('gateway', 'desktop');
  LoopCfg.CompactEnabled := FCfg.Compaction.Enabled;
  LoopCfg.CompactOpts    := DefaultCompactOptions;
  LoopCfg.CompactOpts.ThresholdTokens    := FCfg.Compaction.ThresholdTokens;
  LoopCfg.CompactOpts.RetainBudgetTokens := FCfg.Compaction.RetainBudgetTokens;
  LoopCfg.CompactOpts.KeepRecentTurns    := FCfg.Compaction.KeepRecentTurns;
  LoopCfg.CompactOpts.SummaryBudget      := FCfg.Compaction.SummaryBudget;
  LoopCfg.CompactOpts.WindowTokens       := FCfg.ContextWindow;
  LearnModelWindow(LoopCfg.Provider, LoopCfg.Model);
  LoopCfg.PruneEnabled       := FCfg.Prune.Enabled;
  LoopCfg.PruneMinIterations := FCfg.Prune.MinIterations;
  LoopCfg.PruneOpts          := DefaultPruneOptions;
  LoopCfg.PruneOpts.Enabled            := FCfg.Prune.Enabled;
  LoopCfg.PruneOpts.ThresholdTokens    := FCfg.Prune.ThresholdTokens;
  LoopCfg.PruneOpts.ProtectTailTokens  := FCfg.Prune.ProtectTailTokens;
  LoopCfg.PruneOpts.MinCandidateTokens := FCfg.Prune.MinCandidateTokens;
  LoopCfg.PruneOpts.PreviewChars       := FCfg.Prune.PreviewChars;
  LoopCfg.PruneOpts.Model              := FCfg.PlanModel;
  LoopCfg.CompactModel                 := BackgroundModelOn(FCfg, LoopCfg.Provider.GetName);
  LoopCfg.ToolOutputCap  := FCfg.ToolOutputCap;
  LoopCfg.StreamReliability := FCfg.StreamReliability;
  { Only deep research narrates. An ordinary page comes back fast enough
    that a progress feed would be noise on the event bus. }
  if Narrate then LoopCfg.OnToolCall := NarrateToolCall;

  (* Drop the local tools ONLY when doing so is what buys the page a way
     to search -- never merely because it is a page.

     The problem: Gemini rejects google_search alongside
     functionDeclarations below 3.x, so shipping the registry made the
     provider suppress grounding on every page. With no web_search tool
     either -- it registers only when an operator has configured a
     search provider -- Search and Research had no way to search at all,
     and every page came back UNGROUNDED while the Browser showed a
     badge implying otherwise.

     But the tools are the answer for other pages, so all three
     conditions have to hold:

       WantsWeb    -- pkSearch/pkResearch. A pkData page is told to read
                      "files, memory notes, project manifests and
                      session data with the tools you have"; taking the
                      registry away leaves it prompted to do something
                      it cannot do. pkReport composes from what the turn
                      already gathered.
       no web_search -- an operator who configured Brave or Tavily gets
                      those tools, and they work on every provider
                      rather than only where native grounding exists.
                      Their explicit configuration outranks ours.
       native search -- there is no point paying for the trade against a
                      provider that has no grounding to gain.

     Codex P1 on PR #588: the first cut dropped the registry for every
     page and broke both of the first two cases. *)
  GroundNatively := WantsWeb and (LoopCfg.Provider <> nil) and
                    LoopCfg.Provider.SupportsNativeSearch and
                    not ((FRegistry <> nil) and FRegistry.Find('web_search', WebTool));
  if GroundNatively then
  begin
    LoopCfg.Registry := nil;
    LogDebug('page: no local search tool and %s grounds natively -- ' +
             'sending no tools so grounding is not suppressed',
             [LoopCfg.Model]);
  end;

  Attempt := 0;
  repeat
    Inc(Attempt);
    { Rebuilt each attempt: RunToolLoop appends the turn's history. }
    SetLength(Msgs, 1);
    Msgs[0] := MakeMessage(mrUser, Prompt);

    if not RunToolLoop(LoopCfg, Msgs, Loop) then
    begin
      Err := 'agent loop failed';
      Exit;
    end;

    (* A provider error is not a page. RunToolLoop reports success and
       hands back the provider's error text as CONTENT when the call
       itself failed -- so "gemini error: status=-1 msg=Socket Error
       # 111 Connection refused." was wrapped in the report chrome,
       saved to disk, and served as a finished research report with
       HTTP 200. *)
    if not ProviderRefused(Loop, Failed) then Break;

    (* Grounding refused: ask again without it rather than failing.

       The alternative is an error where a page should be, on the
       reasonable request "search this for me" -- and the page can
       still be written, it just cannot be grounded. It says so: the
       Browser's badge reads UNGROUNDED and the page carries the same
       warning it always has for an ungrounded answer. Honest and
       useful beats correct and empty.

       Once only, and only for a page: a second refusal is a real
       failure and should be reported as one. *)
    if GroundNatively and (Attempt = 1) and
       (not LoopCfg.Options.DisableServerTools) and
       GroundingRefused(Failed) then
    begin
      LogInfo('page: %s cannot ground -- retrying without search ' +
              'grounding; the page will be marked ungrounded',
              [LoopCfg.Model]);
      LoopCfg.Options.DisableServerTools := True;
      Continue;
    end;

    Err := Failed;
    Exit;
  until False;

  Reply := Loop.Content;
  Result := True;
end;


(* ============================================================
   Desktop agent callbacks.

   PasClaw.Gateway.Desktop is transport- AND agent-agnostic on purpose: it
   knows how to store a page and open a job, not how to think. These two
   functions are the bridge, registered at startup so the desktop's
   /v1/pages and .../run routes stop answering 503.

   They are plain functions rather than methods because the callback types
   are plain function pointers -- so the running server is reached through
   GDesktopGateway, set in Start and cleared in Stop. One gateway per
   process is already the shape of this program.
   ============================================================ *)

(* Pull the trailing "SOURCES: [...]" line off a page reply.

   BuildPagePrompt asks for the body followed by that one line. Everything
   before it is the document; the line itself is the provenance the renderer
   needs. A reply with no SOURCES line is treated as ungrounded rather than
   as an error -- PasClaw.Pages then renders the "could not be grounded"
   notice, which is the honest outcome and better than a 500. *)
procedure SplitPageReply(const Reply: string; out BodyHTML, SourcesJSON: string);
var
  Idx, LineStart: Integer;
  Tail: string;
begin
  BodyHTML := Reply;
  SourcesJSON := '';
  { Search from the end: a page about JSON could legitimately contain the
    word SOURCES in its own text. }
  Idx := Length(Reply);
  while Idx > 0 do
  begin
    if (Copy(Reply, Idx, 8) = 'SOURCES:') and
       ((Idx = 1) or (Reply[Idx - 1] = #10) or (Reply[Idx - 1] = #13)) then
    begin
      LineStart := Idx;
      Tail := Trim(Copy(Reply, Idx + 8, MaxInt));
      { Models sometimes fence the array; unwrap a trailing code fence. }
      if Pos('```', Tail) > 0 then
        Tail := Trim(Copy(Tail, 1, Pos('```', Tail) - 1));
      SourcesJSON := Tail;
      BodyHTML := Trim(Copy(Reply, 1, LineStart - 1));
      Break;
    end;
    Dec(Idx);
  end;
  { A body wrapped in a markdown fence is still HTML inside; unwrap it so the
    renderer doesn't escape a literal ```html into the page. }
  if Copy(Trim(BodyHTML), 1, 3) = '```' then
  begin
    BodyHTML := Trim(BodyHTML);
    Idx := Pos(#10, BodyHTML);
    if Idx > 0 then BodyHTML := Copy(BodyHTML, Idx + 1, MaxInt);
    Idx := Pos('```', BodyHTML);
    if Idx > 0 then BodyHTML := Copy(BodyHTML, 1, Idx - 1);
    BodyHTML := Trim(BodyHTML);
  end;
end;

function DesktopPageGenerator(const Query: string; Kind: TPageKind;
  const RevisePageId: string;
  out Title, BodyHTML, SourcesJSON, Err: string): Boolean;
const
  { A backstop on the deepening loop, not its intended exit -- saturation
    is. Five rounds is roughly where a well-scoped question stops yielding
    genuinely independent sources; past that the honest answer is usually
    that the question needed splitting. }
  MaxDeepenRounds = 5;
var
  Reply, Prompt, Prior: string;
  Round_, RoundBody, RoundSources, RoundErr: string;
  Depth, Have: Integer;
  PriorInfo: TPageInfo;
begin
  Title := Query;
  BodyHTML := '';
  SourcesJSON := '';
  Err := '';
  Result := False;
  if GDesktopGateway = nil then
  begin
    Err := 'no gateway available';
    Exit;
  end;
  if Kind = pkResearch then
    PublishPageProgress('Planning', Query);

  (* Two independent choices, and they compose: the prompt says WHAT to
     write, the model says WHO writes it. *)

  (* A follow-up edits the page it follows. Falls back to an ordinary page
     whenever the prior one cannot be read -- a missing file should cost the
     context, not the answer. *)
  Prompt := BuildPagePrompt(Query, Kind);
  if (Trim(RevisePageId) <> '') and GetPage(RevisePageId, PriorInfo) then
  begin
    Prior := '';
    if (PriorInfo.Path <> '') and FileExists(PriorInfo.Path) then
      Prior := ReadFileText(PriorInfo.Path);
    if Trim(Prior) <> '' then
    begin
      Prompt := BuildRevisePrompt(PriorInfo.Query, Query, Kind, Prior);
      LogDebug('page: revising %s (%d bytes of prior body)',
               [RevisePageId, Length(Prior)]);
    end;
  end;

  (* Quick kinds run on the fast model; research does not.

     A search page is summarise-and-format, and the flagship makes it
     slower and dearer without making it better. Research plans, reads
     several sources and synthesises -- that is the reasoning the main
     model is for, and downgrading it would show. A REVISION follows the
     kind it was asked under, which is what keeps "sort it by date" cheap
     on a search page and thorough on a report.

     Asked for as a flag: which model that turns out to be, and which
     provider it belongs to, are resolved inside the turn's own provider
     snapshot so the two cannot be chosen a moment apart. *)
  if not GDesktopGateway.RunDesktopTurn(Prompt,
       'Produce the page now.', Kind = pkResearch, Kind <> pkResearch,
       Kind in [pkSearch, pkResearch], Reply, Err) then
    Exit;
  (* "Drafting", not "Writing": deepening rounds follow, each rewriting
     this draft, and a dialog that said "Writing" and THEN "Deepening:
     round 1" read like the phases were arriving out of order. The names
     carry the sequence -- draft first, deepen it, write the final. *)
  if Kind = pkResearch then
    PublishPageProgress('Drafting', 'first draft of the report');
  SplitPageReply(Reply, BodyHTML, SourcesJSON);
  if Trim(BodyHTML) = '' then
  begin
    Err := 'the agent produced no page body';
    Exit;
  end;

  (* Keep digging until saturated.

     One three-phase pass is a good report; it is not research. A question
     worth asking this way usually has a second layer that only shows up
     once the first is written -- so the round above becomes the first of
     several, each one told what the report already rests on and asked to
     find what it is missing.

     The stop condition is a MEASUREMENT, not the model's own sense of
     having done enough: independent sources actually cited. A round ends
     the loop when it says SATURATED, or when it comes back having not
     grown that number -- a round that rewrites without finding anything
     new is saturation whatever it calls itself. Either way the previous
     body is kept, because a round that found nothing has nothing better
     to offer than what it was given.

     Bounded by MaxDeepenRounds as a backstop, not as the intended exit;
     the intended exit is saturation, and a run that hits the cap says so
     in its own progress line. A round that ERRORS is not fatal -- the
     report that already exists is the deliverable, and losing it to a
     transient provider failure on round three would be the worse trade. *)
  if Kind = pkResearch then
  begin
    Depth := 0;
    while Depth < MaxDeepenRounds do
    begin
      Inc(Depth);
      Have := CountSources(SourcesJSON);
      { A round rewrites the whole body, so it has to be shown the whole
        body. Once the report outgrows what we can hand over intact,
        stop -- deepening from a truncated view would delete the part
        the model never saw. }
      if not DeepenFitsBudget(BodyHTML) then
      begin
        PublishPageProgress('Saturated',
          Format('%d source(s); the report is too large to deepen further',
                 [Have]));
        Break;
      end;
      PublishPageProgress('Deepening',
        Format('round %d -- %d source(s) so far', [Depth, Have]));
      if not GDesktopGateway.RunDesktopTurn(
           BuildDeepenPrompt(Query, BodyHTML, SourcesJSON),
           'Deepen the report now.', True, False, True, Round_, RoundErr) then
      begin
        LogDebug('page: deepen round %d failed (%s) -- keeping the report ' +
                 'as it stands', [Depth, RoundErr]);
        Break;
      end;
      if ReplyIsSaturated(Round_) then
      begin
        PublishPageProgress('Saturated',
          Format('%d source(s), no new ground after %d round(s)',
                 [Have, Depth]));
        Break;
      end;
      SplitPageReply(Round_, RoundBody, RoundSources);
      { A round that returned nothing usable, or that grew no evidence, is
        the same outcome as SATURATED -- and the body in hand is already
        the better one, so it stays. }
      if (Trim(RoundBody) = '') or (CountSources(RoundSources) <= Have) then
      begin
        PublishPageProgress('Saturated',
          Format('%d source(s), round %d added none', [Have, Depth]));
        Break;
      end;
      BodyHTML    := RoundBody;
      SourcesJSON := RoundSources;
    end;
    if Depth >= MaxDeepenRounds then
      PublishPageProgress('Deepening',
        Format('stopped at the %d-round limit with %d source(s)',
               [MaxDeepenRounds, CountSources(SourcesJSON)]));
    { The closing line. Every exit above says why the digging stopped;
      this one says the report is done, so the story ends where the run
      does rather than on a "Saturated". }
    PublishPageProgress('Writing',
      Format('final report -- %d source(s) cited', [CountSources(SourcesJSON)]));
  end;

  Result := True;
end;

type
  (* A task run happens on its own thread: a turn takes as long as it takes,
     and the HTTP caller wants the job id immediately so it can watch the
     board. Progress reaches the clients through the event bus + the job
     log, which is exactly what those exist for. *)
  TJobRunThread = class(TThread)
  private
    FProject, FTask, FJob, FPrompt, FWorkspace: string;
  protected
    procedure Execute; override;
  public
    constructor Create(const AProject, ATask, AJob, APrompt: string);
  end;

constructor TJobRunThread.Create(const AProject, ATask, AJob, APrompt: string);
begin
  inherited Create(True);
  FProject := AProject;
  FTask := ATask;
  FJob := AJob;
  FPrompt := APrompt;
  (* The workspace the operator started this job in, captured on the
     REQUEST thread while it is still unambiguous. A run outlives the
     click that began it, so an operator who switches workspace mid-run
     would otherwise redirect a job already in flight: its later store
     and file access would land in the other business's world. Pinned in
     Execute below. *)
  FWorkspace := ActiveWorkspaceName;
  FreeOnTerminate := True;
end;

procedure TJobRunThread.Execute;
var
  Reply, Err, Sys, Task, Ignored: string;
  T: TTaskInfo;
begin
  { Pin first: everything below resolves paths through the active
    workspace, and this thread's answer must stay the one it started
    with regardless of what the operator does in the UI meanwhile. }
  SetThreadWorkspace(FWorkspace);
  try
  Task := FPrompt;
  if Trim(Task) = '' then
  begin
    { No prompt given: the task's own title IS the instruction. That is the
      point of a board -- "run this task" should not need restating. }
    if GetTask(FProject, FTask, T) then
    begin
      Task := T.Title;
      if T.Notes <> '' then Task := Task + #10#10 + T.Notes;
    end;
  end;
  if Trim(Task) = '' then Task := 'Work the current task.';

  { The app rules are the same text the `project` tool hands an ordinary
    chat when it asks (AppAuthoringRules), so a task run and an ordinary
    chat build apps to one standard. }
  Sys := 'You are working inside the PasClaw Desktop project "' + FProject +
    '", on task ' + FTask + '.' + #10 +
    'Deliverables are APPS, not essays: this project''s app is projects/' +
    FProject + '/app/ (project action="app" name="' + FProject + '").' + #10 +
    AppAuthoringRules + #10 +
    'When you finish, report with the task tool: ' +
    'task action="job" project="' + FProject + '" id="' + FTask +
    '" status="done" summary="...".';

  AppendJobLog(FProject, FTask, FJob, '> ' + Task);
  if GDesktopGateway = nil then
  begin
    UpdateJob(FProject, FTask, FJob, 'failed', 'no gateway', '-', Ignored);
    Exit;
  end;

  if GDesktopGateway.RunDesktopTurn(Sys, Task, False, Reply, Err) then
  begin
    AppendJobLog(FProject, FTask, FJob, Reply);
    { The model is asked to close the job itself; do it here too in case it
      did not, so a finished run never leaves the board showing "running". }
    UpdateJob(FProject, FTask, FJob, 'done', Copy(Trim(Reply), 1, 200), '-', Ignored);
  end
  else
  begin
    AppendJobLog(FProject, FTask, FJob, 'ERROR: ' + Err);
    UpdateJob(FProject, FTask, FJob, 'failed', Err, '-', Ignored);
  end;
  PublishProjects;
  finally
    SetThreadWorkspace('');
  end;
end;

function DesktopJobRunner(const Project, TaskId, Prompt: string;
  out JobId, Err: string): Boolean;
begin
  JobId := '';
  Err := '';
  Result := False;
  if GDesktopGateway = nil then
  begin
    Err := 'no gateway available';
    Exit;
  end;
  JobId := CreateJob(Project, TaskId, '', Err);
  if JobId = '' then Exit;
  TJobRunThread.Create(Project, TaskId, JobId, Prompt).Start;
  Result := True;
end;

(* How many agent turns may be in flight at once.

   A standing organisation is dozens of agents, and every running turn
   is a thread holding a provider connection. Unbounded, one supervisor
   sweep over fifty stale agents would open fifty of them at once and
   the cap that actually applied would be the provider's rate limit,
   discovered as failures. Bounded here, the fifty-first is told to try
   again -- which a supervisor can act on and a rate-limit error cannot. *)
const
  MaxConcurrentAgentRuns = 8;

var
  GAgentRunLock: TCriticalSection = nil;
  GAgentRunsInFlight: Integer = 0;
  (* Which agents have a run RESERVED -- started, or about to be.

     AgentIsBusy reads the session turn lock, which the worker only
     takes once RunAgentTurn is under way. Between the request being
     accepted and that moment the lock is free, so two runs arriving
     together (or a supervision sweep landing in that window) both saw
     "not busy", both started, and the second silently queued behind the
     first instead of getting its 409 -- repeating whatever the first
     turn was already doing, provider calls included.

     Reserved here, under the same lock as the in-flight counter, so
     the check and the claim cannot be split. The turn lock still
     guards correctness; this guards the promise we made the caller. *)
  GAgentsRunning: TStringList = nil;

type
  (* One agent turn on its own thread. Mirrors TJobRunThread, including
     the workspace pin: a run outlives the request that began it, and an
     operator switching workspace mid-run must not redirect an agent
     already working into another business's files. *)
  TAgentRunThread = class(TThread)
  private
    FAgent, FPrompt, FWorkspace: string;
  protected
    procedure Execute; override;
  public
    constructor Create(const AAgent, APrompt: string);
  end;

constructor TAgentRunThread.Create(const AAgent, APrompt: string);
begin
  inherited Create(True);
  FAgent := AAgent;
  FPrompt := APrompt;
  FWorkspace := ActiveWorkspaceName;
  FreeOnTerminate := True;
end;

{ Give back a ReserveAgentRun reservation: the name and the slot together
  -- an agent left in the set could never be run again. }
procedure ReleaseAgentRun(const Name: string);
var
  I: Integer;
begin
  GAgentRunLock.Acquire;
  try
    I := GAgentsRunning.IndexOf(Name);
    if I >= 0 then GAgentsRunning.Delete(I);
    if GAgentRunsInFlight > 0 then Dec(GAgentRunsInFlight);
  finally
    GAgentRunLock.Release;
  end;
end;

(* The run a ReserveAgentRun reservation was made for, on the calling
   thread: the agent's turn, its outcome written on the agent, and the
   reservation released -- always, whatever the turn did. Shared by the
   desktop's runner thread and ask_agent, so an agent run started from
   either is the same run. *)
function RunReservedAgent(Gateway: TGatewayServer; const Name, Prompt: string;
  out Reply, Err: string): Boolean;
begin
  { Who this thread IS, so a `send` this turn makes with no explicit
    "from" is recorded as the agent rather than as the operator. }
  SetCallingAgent(Name);
  try
    Result := False; Reply := ''; Err := 'no gateway available';
    if Gateway <> nil then
      Result := Gateway.RunAgentTurn(Name, Prompt, Reply, Err);
    (* The run's outcome goes on the agent, not just in a log: the
       supervisor reads exactly this to decide whether to restart it,
       and a failure nobody wrote down is a failure nobody can act on. *)
    if Result then
      MarkAgentRunFinished(Name, 'done', Reply)
    else
      MarkAgentRunFinished(Name, 'failed', Err);
    { The board is watching -- the roster repaints on this rather than
      polling. }
    PublishAgent(Name);
  finally
    SetCallingAgent('');
    ReleaseAgentRun(Name);
  end;
end;

procedure TAgentRunThread.Execute;
var
  Reply, Err: string;
begin
  SetThreadWorkspace(FWorkspace);
  RunReservedAgent(GDesktopGateway, FAgent, FPrompt, Reply, Err);
end;

(* Claim a run of AgentName before starting it: the agent exists, it is
   not running or about to, and a slot is free. On True, Name is the
   agent's canonical name and the run is reserved and marked started --
   the caller MUST then hand it to RunReservedAgent, which releases it. *)
function ReserveAgentRun(const AgentName: string; out Name, Err: string): Boolean;
var
  Info: TAgentInfo;
begin
  Name := '';
  Err := '';
  Result := False;
  if not GetAgent(AgentName, Info) then
  begin
    Err := 'no such agent: ' + AgentName;
    Exit;
  end;
  (* Refuse rather than queue behind a turn already running.

     The turn lock would serialise a second run safely, but "safely"
     here means the caller waits an unknown time for a thread it cannot
     see. An agent that is already working does not need to be told to
     work -- it needs to be TOLD something, which is what the mailbox is
     for, and which reaches it mid-turn anyway. *)
  GAgentRunLock.Acquire;
  try
    { Reserved by another request that has not reached its turn lock
      yet, or genuinely mid-turn -- both mean "already running" to the
      caller, and both get the same answer. }
    if (GAgentsRunning.IndexOf(Info.Name) >= 0) or AgentIsBusy(AgentName) then
    begin
      Err := 'agent ' + Info.Name + ' is already running -- send it a ' +
             'message instead; it will see that mid-turn';
      Exit;
    end;
    if GAgentRunsInFlight >= MaxConcurrentAgentRuns then
    begin
      Err := Format('too many agent runs in flight (%d) -- try again shortly',
                    [GAgentRunsInFlight]);
      Exit;
    end;
    GAgentsRunning.Add(Info.Name);
    Inc(GAgentRunsInFlight);
  finally
    GAgentRunLock.Release;
  end;

  MarkAgentRunStarted(Info.Name);
  PublishAgent(Info.Name);
  Name := Info.Name;
  Result := True;
end;

function DesktopAgentRunner(const AgentName, Prompt: string;
  out Err: string): Boolean;
var
  Name: string;
begin
  Err := '';
  Result := False;
  if GDesktopGateway = nil then
  begin
    Err := 'no gateway available';
    Exit;
  end;
  if not ReserveAgentRun(AgentName, Name, Err) then Exit;
  TAgentRunThread.Create(Name, Prompt).Start;
  Result := True;
end;

{ ============================================================
  ask_agent -- the gateway's side of the MCP tool (PasClaw.MCP.Server).

  The /mcp request thread hands the turn to a worker and waits on it for
  at most the call's timeout. That split is what bounds the call: a turn
  can sit in a provider call or a tool for longer than the caller will
  wait, and the loop can only be stopped at its safe boundaries -- so the
  request thread does not run the turn, it waits for it.

  What happens to a turn the caller stopped waiting for:

    default agent   it is told to stop (ShouldStop) and ends at its next
                    safe boundary; its transcript says why. The run time
                    is bounded, not just the wait -- nobody is reading
                    that answer any more.
    standing agent  it carries on. Its turn is the same run the desktop's
                    Run starts, bounded the same way (its iteration budget,
                    the operator's Pause all), and its reply lands in its
                    conversation and on the roster like any other run's.
                    Cutting it short would leave the agent believing the
                    operator paused it.

  Permission "ask" rules go to AskPermission, as a chat turn's do: to the
  desktop when one is watching the event feed, refused at once when none
  is. An MCP host is not the operator and gets no say; with a desktop
  watching, the operator does, and the call's timeout still bounds the
  wait for them. The --mcp-port listener runs its turns on the main
  gateway (SetMCPAskAgentHost), so those asks land where the desktop
  answers them.

  Shutdown: every worker is in GMCPAskJobs until it has finished, whether
  or not its /mcp request is still waiting. Stop closes the server to new
  turns, tells the running ones to stop (and wakes their waiters), takes
  the listener down, then waits for the workers -- a worker left running
  would use this server, its registry and its config after the command
  freed them. A standing agent's turn stops too: OperatorPaused says so
  once the server is stopping.
  ============================================================ }

{ With the chat paths further down; the same "held-out checks failed" line
  goes on an ask_agent answer. }
procedure AppendVerificationNotice(var Content: string; const Loop: TToolLoopResult); forward;

const
  { How long Stop waits for its ask_agent workers to reach a safe step. A
    worker inside one long model call can outlast it; Stop then says so and
    goes on rather than hang the shutdown. }
  MCPAskDrainMs = 30000;

var
  { Every ask_agent job whose worker has not finished, for any server --
    TMCPAskJob, each naming its Server. A unit global rather than a server
    field so a worker unregisters without touching its server. Created in
    initialization. }
  GMCPAskLock: TCriticalSection = nil;
  GMCPAskJobs: TList = nil;

type
  (* One ask_agent call's run, shared by the request thread that waits for
     it and the worker that runs it. Counted: whichever lets go last frees
     it, because either can -- the waiter leaves when the call's time runs
     out, the worker only when the turn has ended. *)
  TMCPAskJob = class
  private
    FRefs: Integer;
  public
    Server:     TGatewayServer;
    Question:   string;
    Session:    string;    { the default agent's conversation }
    Agent:      string;    { a reserved standing agent, or '' }
    Workspace:  string;
    TimeoutSec: Integer;
    { Written by the worker before Done is set; read only after it is. }
    OK:         Boolean;
    Reply, Err: string;
    Done:       TEvent;
    { Set by the waiter when it gives up; read by the loop (ShouldStop). }
    StopAsked:  Boolean;
    constructor Create;
    destructor Destroy; override;
    procedure Release;
    function ShouldStop: Boolean;
  end;

  TMCPAskThread = class(TThread)
  private
    FJob: TMCPAskJob;
  protected
    procedure Execute; override;
  public
    constructor Create(AJob: TMCPAskJob);
  end;

constructor TMCPAskJob.Create;
begin
  inherited Create;
  FRefs := 2;   { the waiter and the worker }
  Done := TEvent.Create(nil, True, False, '');
  StopAsked := False;
end;

destructor TMCPAskJob.Destroy;
begin
  Done.Free;
  inherited Destroy;
end;

procedure TMCPAskJob.Release;
begin
  { AtomicDecrement is dcc64's intrinsic; its InterlockedDecrement lives
    in Winapi.Windows. }
  if {$IFDEF FPC}InterlockedDecrement(FRefs){$ELSE}AtomicDecrement(FRefs){$ENDIF} = 0 then
    Free;
end;

function TMCPAskJob.ShouldStop: Boolean;
begin
  Result := StopAsked;
end;

constructor TMCPAskThread.Create(AJob: TMCPAskJob);
begin
  inherited Create(True);
  FJob := AJob;
  FreeOnTerminate := True;
end;

procedure TMCPAskThread.Execute;
var
  R, E: string;
  OK: Boolean;
begin
  R := '';
  E := '';
  OK := False;
  try
    { Pinned as the desktop's runners pin it: a turn outlives the request
      that began it, and must not follow a workspace switch mid-run. }
    SetThreadWorkspace(FJob.Workspace);
    try
      try
        if FJob.Agent <> '' then
          OK := RunReservedAgent(FJob.Server, FJob.Agent, FJob.Question, R, E)
        else
          OK := FJob.Server.RunMCPAskTurn(FJob.Question, FJob.Session,
                                          FJob.ShouldStop, FJob.TimeoutSec, R, E);
      except
        on Ex: Exception do
        begin
          OK := False;
          E := 'internal error: ' + Ex.Message;
          LogWarn('mcp ask_agent: %s: %s', [Ex.ClassName, Ex.Message]);
        end;
      end;
    finally
      SetThreadWorkspace('');
    end;
  finally
    FJob.OK := OK;
    FJob.Reply := R;
    FJob.Err := E;
    FJob.Done.SetEvent;
    { Off the list last: once it is, Stop may free the server, and nothing
      below touches it. }
    GMCPAskLock.Enter;
    try
      GMCPAskJobs.Remove(FJob);
    finally
      GMCPAskLock.Leave;
    end;
    FJob.Release;
  end;
end;

procedure TGatewayServer.CloseMCPAskTurns;
var
  i: Integer;
begin
  GMCPAskLock.Enter;
  try
    FStopping := True;
    for i := 0 to GMCPAskJobs.Count - 1 do
      if TMCPAskJob(GMCPAskJobs[i]).Server = Self then
        TMCPAskJob(GMCPAskJobs[i]).StopAsked := True;
  finally
    GMCPAskLock.Leave;
  end;
end;

procedure TGatewayServer.DrainMCPAskTurns;
var
  i, Left: Integer;
  Start: TDateTime;
  Said: Boolean;
begin
  Start := Now;
  Said := False;
  repeat
    Left := 0;
    GMCPAskLock.Enter;
    try
      for i := 0 to GMCPAskJobs.Count - 1 do
        if TMCPAskJob(GMCPAskJobs[i]).Server = Self then
        begin
          TMCPAskJob(GMCPAskJobs[i]).StopAsked := True;
          Inc(Left);
        end;
    finally
      GMCPAskLock.Leave;
    end;
    if Left = 0 then
    begin
      if Said then LogInfo('gateway: ask_agent turns stopped');
      Exit;
    end;
    if not Said then
    begin
      LogInfo('gateway: waiting for %d ask_agent turn(s) to stop at their next step',
              [Left]);
      Said := True;
    end;
    if MilliSecondsBetween(Now, Start) >= MCPAskDrainMs then
    begin
      LogWarn('gateway: %d ask_agent turn(s) still running after %d s -- ' +
              'shutting down without them', [Left, MCPAskDrainMs div 1000]);
      Exit;
    end;
    Sleep(50);
  until False;
end;

function TGatewayServer.MCPAskAgent(const Req: TMCPAskAgentRequest;
  out Answer, Err: string): Boolean;
const
  ShuttingDown = 'the gateway is shutting down';
var
  Job: TMCPAskJob;
  AgentName: string;
  Closed, Finished: Boolean;
  Waited, Limit, Slice: Int64;

  { A reserved agent run that will not happen is given back. }
  procedure GiveBackAgent(const Why: string);
  begin
    if AgentName = '' then Exit;
    MarkAgentRunFinished(AgentName, 'failed', Why);
    ReleaseAgentRun(AgentName);
    PublishAgent(AgentName);
  end;

begin
  Answer := '';
  Err := '';
  Result := False;
  AgentName := '';
  if FStopping then
  begin
    Err := ShuttingDown;
    Exit;
  end;
  if Req.Agent <> '' then
  begin
    { The same refusals the desktop's Run gives, before anything starts. }
    if AgentsPaused then
    begin
      Err := 'the agent system is paused -- the operator resumes it with ' +
             '`pasclaw team resume` or Resume all on the desktop';
      Exit;
    end;
    if not ReserveAgentRun(Req.Agent, AgentName, Err) then Exit;
  end;

  Job := TMCPAskJob.Create;
  Job.Server     := Self;
  Job.Question   := Req.Question;
  Job.Session    := Req.Session;
  Job.Agent      := AgentName;
  Job.Workspace  := ActiveWorkspaceName;
  Job.TimeoutSec := Req.TimeoutSec;
  { On the list under the same lock Stop closes the server with, so a turn
    either starts before Stop looked -- and Stop waits for it -- or not at
    all. }
  GMCPAskLock.Enter;
  try
    Closed := FStopping;
    if not Closed then GMCPAskJobs.Add(Job);
  finally
    GMCPAskLock.Leave;
  end;
  if Closed then
  begin
    Job.Release;
    Job.Release;
    Err := ShuttingDown;
    GiveBackAgent(Err);
    Exit;
  end;
  try
    try
      TMCPAskThread.Create(Job).Start;
    except
      on E: Exception do
      begin
        { No worker: this side holds both references, and the job and a
          reserved agent run must be given back. }
        GMCPAskLock.Enter;
        try
          GMCPAskJobs.Remove(Job);
        finally
          GMCPAskLock.Leave;
        end;
        Job.Release;
        Err := 'could not start the turn: ' + E.Message;
        GiveBackAgent(Err);
        Exit;
      end;
    end;

    { In slices, so a Stop that begins meanwhile ends the wait at once: a
      request held here would hold the listener's shutdown open for the
      rest of its timeout. }
    Limit := Int64(Req.TimeoutSec) * 1000;
    Waited := 0;
    Finished := False;
    while Waited < Limit do
    begin
      Slice := 250;
      if Limit - Waited < Slice then Slice := Limit - Waited;
      if Job.Done.WaitFor(Cardinal(Slice)) = wrSignaled then
      begin
        Finished := True;
        Break;
      end;
      Inc(Waited, Slice);
      if FStopping then Break;
    end;
    if Finished then
    begin
      Result := Job.OK;
      Answer := Job.Reply;
      Err    := Job.Err;
      Exit;
    end;

    if FStopping then
    begin
      Job.StopAsked := True;
      if AgentName <> '' then
        Err := ShuttingDown + ': agent ' + AgentName + ' stops at its next ' +
               'step, its work kept in its conversation'
      else
        Err := Format('%s: the turn stops at its next step; what it did is ' +
                      'kept in session %s', [ShuttingDown, Req.Session]);
    end
    else if AgentName <> '' then
      Err := Format('agent %s did not answer within %d s. It is still ' +
                    'working; its reply will be in its conversation (session ' +
                    '%s) and on the desktop''s roster.',
                    [AgentName, Req.TimeoutSec, AgentSessionId(AgentName)])
    else
    begin
      Job.StopAsked := True;
      Err := Format('no answer within %d s. The turn stops at its next step; ' +
                    'what it did is kept in session %s -- pass that as ' +
                    '"session" to pick it up.',
                    [Req.TimeoutSec, Req.Session]);
    end;
    LogWarn('mcp ask_agent: %s', [Err]);
  finally
    Job.Release;
  end;
end;

function TGatewayServer.RunMCPAskTurn(const Question, SessionId: string;
  ShouldStop: TTurnStopFn; TimeoutSec: Integer; out Reply, Err: string): Boolean;
const
  { Rides in as the request's "system" addition (UserSys), after PasClaw's
    own sections -- so the workspace, memory, AGENTS.md rules and skills
    are all still there, and the model knows who is reading its answer. }
  MCPCallerNote =
    'This turn was asked through PasClaw''s MCP server: an external MCP ' +
    'client called the ask_agent tool, and its question is the user message. ' +
    'Your final reply is returned to that client as the tool''s result, so ' +
    'make it a complete answer on its own.';
var
  Prim: ILLMProvider;
  FB: TLLMProviderArray;
  FBModels: TStringArray;
  Model, WorkState, Composed, Refusal, Notice, Title: string;
  Stored: TSession;
  Msgs, Fresh: TMessageArray;
  Sections: TPromptSectionArray;
  LoopCfg: TToolLoopConfig;
  Loop: TToolLoopResult;
  TurnLock: TCriticalSection;
begin
  Reply := '';
  Err := '';
  Result := False;

  SnapshotRuntime(Prim, FB, FBModels, Model);
  if Prim = nil then
  begin
    Err := 'no provider configured';
    Exit;
  end;

  (* One turn at a time per conversation, held from load to persist -- the
     session-context transaction /v1/chat/completions takes. TryEnter, not
     Enter: the chat path queues a second tab behind the first, but a call
     queued here would spend its timeout waiting for someone else's turn
     and then start one nobody is waiting for. *)
  TurnLock := SessionTurnLock(SessionId);
  if not TurnLock.TryEnter then
  begin
    Err := 'session ' + SessionId + ' already has a turn running -- ask ' +
           'again once it has answered';
    Exit;
  end;
  try
    SetLength(Fresh, 1);
    Fresh[0] := MakeMessage(mrUser, Question);
    Stored := TSession.Create(SessionId);
    try
      Msgs := MergeSessionContext(Stored.Messages, Fresh);
      WorkState := SessionCarryBlock(Stored.Meta);
    finally
      Stored.Free;
    end;

    LoopCfg := Default(TToolLoopConfig);
    LoopCfg.Provider       := Prim;
    LoopCfg.Registry       := FRegistry;
    if FToolsHonorInMemoryConfig then LoopCfg.ActiveConfig := FCfg;
    LoopCfg.Model          := Model;
    LoopCfg.MaxIterations  := FMaxIter;
    LoopCfg.Parallel       := True;
    LoopCfg.Mode           := pmBuild;
    LoopCfg.Fallbacks      := FB;
    LoopCfg.FallbackModels := FBModels;
    LoopCfg.Options        := DefaultChatOptions;
    ApplyPromptCacheConfig(LoopCfg.Options, FCfg.PromptCache);
    ApplyThinkingConfig(LoopCfg.Options);   { config.json "thinking", live }
    LoopCfg.Identity       := MakeIdentity('mcp', 'ask_agent');
    if ComposeChatSystem(FCfg, MCPCallerNote, WorkState, LoopCfg.Registry <> nil,
                         LoopCfg.Mode, Msgs, Sections, Composed) then
      LoopCfg.Options.SystemPrompt := Composed;
    LoopCfg.CompactEnabled := FCfg.Compaction.Enabled;
    LoopCfg.CompactOpts    := DefaultCompactOptions;
    LoopCfg.CompactOpts.ThresholdTokens    := FCfg.Compaction.ThresholdTokens;
    LoopCfg.CompactOpts.RetainBudgetTokens := FCfg.Compaction.RetainBudgetTokens;
    LoopCfg.CompactOpts.KeepRecentTurns    := FCfg.Compaction.KeepRecentTurns;
    LoopCfg.CompactOpts.SummaryBudget      := FCfg.Compaction.SummaryBudget;
    LoopCfg.CompactOpts.WindowTokens       := FCfg.ContextWindow;
    LearnModelWindow(LoopCfg.Provider, LoopCfg.Model);
    LoopCfg.PruneEnabled       := FCfg.Prune.Enabled;
    LoopCfg.PruneMinIterations := FCfg.Prune.MinIterations;
    LoopCfg.PruneOpts          := DefaultPruneOptions;
    LoopCfg.PruneOpts.Enabled            := FCfg.Prune.Enabled;
    LoopCfg.PruneOpts.ThresholdTokens    := FCfg.Prune.ThresholdTokens;
    LoopCfg.PruneOpts.ProtectTailTokens  := FCfg.Prune.ProtectTailTokens;
    LoopCfg.PruneOpts.MinCandidateTokens := FCfg.Prune.MinCandidateTokens;
    LoopCfg.PruneOpts.PreviewChars       := FCfg.Prune.PreviewChars;
    LoopCfg.PruneOpts.Model              := FCfg.PlanModel;
    LoopCfg.CompactModel   := BackgroundModelOn(FCfg, LoopCfg.Provider.GetName);
    LoopCfg.ToolOutputCap  := FCfg.ToolOutputCap;
    LoopCfg.ProviderRetryAttempts  := FCfg.ProviderRetryAttempts;
    LoopCfg.ProviderRetryBackoffMs := FCfg.ProviderRetryBackoffMs;
    LoopCfg.ProviderRetryMaxWaitMs := FCfg.ProviderRetryMaxWaitMs;
    LoopCfg.StreamReliability := FCfg.StreamReliability;
    { The conversation's own steering and background-job keys, as a chat
      turn on this session would have. }
    LoopCfg.SteeringKey        := SessionId;
    LoopCfg.BackgroundDrainKey := SessionId;
    LoopCfg.OnAsk        := AskPermission;
    LoopCfg.ShouldCancel := ShouldStop;
    if FCfg.StreamReliability.ToolCallRepairEnabled then
      RepairOrphanedToolCalls(Msgs);

    if not RunCheckpointedLoop(SessionId, LoopCfg, Msgs, Loop) then
    begin
      Err := 'agent loop failed';
      Exit;
    end;

    { Stopped because the caller's time ran out. Said IN the transcript:
      the answer goes to nobody now, and a later call that continues this
      session must see the turn was cut short, and what it had done. }
    if Loop.Cancelled then
    begin
      Notice := Format('[stopped: the ask_agent call''s %d s time limit ran ' +
                       'out before this turn finished]', [TimeoutSec]);
      if Loop.CancelledAt <> '' then
        Notice := Notice + sLineBreak + 'It stopped ' + Loop.CancelledAt + '.';
      if Loop.LedgerSummary <> '' then
        Notice := Notice + sLineBreak +
          'Done before the stop -- do NOT redo any of it when continuing:' +
          sLineBreak + Loop.LedgerSummary;
      if Trim(Loop.Content) <> '' then
        Loop.Content := Trim(Loop.Content) + sLineBreak + sLineBreak + Notice
      else
        Loop.Content := Notice;
    end;

    Title := 'ask_agent: ' + Copy(Question, 1, 60);
    RecordGatewayTurn(FCfg, SessionId, Title,
                      GatewayBucketId(GW_BUCKET_MCP_ASK_AGENT, LoopCfg.Provider.GetName, Model),
                      '(gateway: /mcp ask_agent ' + Model + ')',
                      LoopCfg.Provider.GetName, Model, Loop);

    if ProviderRefused(Loop, Refusal) then
    begin
      Err := 'the model provider refused: ' + Refusal;
      Exit;
    end;
    if (not Loop.Cancelled) and (Length(Loop.LastResp.ToolCalls) > 0) then
    begin
      Loop.Content := Trim(Loop.Content);
      if Loop.Content <> '' then Loop.Content := Loop.Content + #10#10;
      Loop.Content := Loop.Content + FormatMaxIterNotice(Loop, FMaxIter,
        GatewayRaiseLimitHint, True);
    end
    else if Trim(Loop.Content) = '' then
      Loop.Content := '(no content returned by the model)';
    AppendVerificationNotice(Loop.Content, Loop);
    Reply := Loop.Content;
    Result := True;
  finally
    TurnLock.Leave;
  end;
end;

{ One turn, plain text in and out -- what Mail's summarise-and-draft needs.
  Not narrated: a single short turn is over before a progress feed would say
  anything useful. }
function DesktopTextGenerator(const SystemPrompt, Prompt: string;
  out Reply, Err: string): Boolean;
begin
  Reply := '';
  Err := '';
  Result := False;
  if GDesktopGateway = nil then
  begin
    Err := 'no gateway available';
    Exit;
  end;
  Result := GDesktopGateway.RunDesktopTurn(SystemPrompt, Prompt, False, Reply, Err);
end;

procedure TTeamTickThread.Execute;
var
  LastClock: TDateTime;
  Mail: Boolean;
begin
  LastClock := Now;
  while not Terminated do
  begin
    (* Wait in one-second slices so Stop is honoured promptly -- and stop
       waiting when mail is queued for an idle agent. Mail makes a team
       due without its cadence, and a handoff that then sat out the rest
       of a 30-second sleep spent most of its time here: 2-30 s per
       handoff, 43% of a live run's wall clock (bench/teamboard/LIVE.md). *)
    Mail := False;
    while (not Terminated) and (MilliSecondsBetween(Now, LastClock) < 30000) do
      if WaitForAgentMail(1000) then
      begin
        Mail := True;
        Break;
      end;
    if Terminated then Exit;
    if not Mail then LastClock := Now;
    if GDesktopGateway = nil then Continue;
    { Prompt-cache keep-alive rides the 30 s clock, not the mail. }
    if not Mail then
    try
      WarmTick(GDesktopGateway.FCfg.PromptCache.Warm);
    except
      on E: Exception do
        LogWarn('prompt-cache warm: %s: %s', [E.ClassName, E.Message]);
    end;
    try
      TeamTickPass;
    except
      on E: Exception do
        LogWarn('team tick: %s: %s', [E.ClassName, E.Message]);
    end;
    { At most one mail-driven pass a second: a pass that itself sends
      mail (a supervisor's restart note) must not spin. }
    if Mail then Sleep(1000);
  end;
end;

(* The app action `workflow`: the workflow an app was made from, run for it
   (PasClaw.Workflow.App.RunWorkflowForApp) -- on a gateway with workflows on. *)
procedure DesktopWorkflowAppRunner(const WorkflowId, Body: string;
  out Status: Integer; out Answer: string);
begin
  if (GDesktopGateway = nil) or not GDesktopGateway.FCfg.WorkflowsEnabled then
  begin
    Status := 404;
    Answer := '{"error":"workflows are off on this gateway (workflows_enabled)"}';
    Exit;
  end;
  RunWorkflowForApp(WorkflowId, Body, WORKFLOW_APP_RUN_TIMEOUT_MS, Status, Answer);
end;

procedure InstallDesktopCallbacks(AGateway: TGatewayServer);
begin
  GDesktopGateway := AGateway;
  SetPageGenerator(DesktopPageGenerator);
  SetJobRunner(DesktopJobRunner);
  SetTextGenerator(DesktopTextGenerator);
  SetAgentRunner(DesktopAgentRunner);
  SetWorkflowAppRunner(DesktopWorkflowAppRunner);
  if GTeamTick = nil then
  begin
    GTeamTick := TTeamTickThread.Create(False);
    GTeamTick.FreeOnTerminate := False;
  end;
end;

function GenChatCompletionId: string;
{ Mirror OpenAI's "chatcmpl-<random>" id convention. The exact value is
  opaque to clients -- what matters is that it's unique per call. We seed
  from Random + a millisecond timestamp; sufficient for log correlation. }
const
  Alphabet = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
var
  i: Integer;
begin
  Result := 'chatcmpl-';
  for i := 1 to 24 do
    Result := Result + Alphabet[1 + Random(Length(Alphabet))];
end;

(* Held-out verification on the gateway routes that answer with text.

   RunCheckpointedLoop turns verification on for every chat path, but
   only /v1/chat read the result. /v1/chat/completions and /v1/responses
   handed back the model's last answer with an ordinary completed status
   even when the operator's checks still failed after the last round --
   an unqualified "done" from the routes most clients use. (Codex P1 on
   #618.) Two things now, on every such route:

     - AppendVerificationNotice: when verification ran and failed, the
       answer text itself ends with "[verification ... -- this answer is
       NOT verified ...]". That reaches every client, streaming or not,
       including one that ignores fields it does not know.
     - VerificationJSON: the same object /v1/chat returns (ok, rounds,
       passed, failed, summary), added to a non-streaming reply. nil when
       verification never ran, so a gateway without scenarios answers
       exactly as before. *)
procedure AppendVerificationNotice(var Content: string; const Loop: TToolLoopResult);
var
  Notice: string;
begin
  Notice := FormatVerificationNotice(Loop.Verified, Loop.VerifyRounds, Loop.VerifyReport);
  if Notice = '' then Exit;
  Content := TrimRight(Content);
  if Content <> '' then Content := Content + #10#10;
  Content := Content + Notice;
end;

function VerificationJSON(const Loop: TToolLoopResult): TJsonObject;
begin
  Result := nil;
  if Loop.VerifyRounds <= 0 then Exit;
  Result := TJsonObject.Create;
  Result.PutBool('ok',      Loop.Verified);
  Result.PutInt ('rounds',  Loop.VerifyRounds);
  Result.PutInt ('passed',  Loop.VerifyPassed);
  Result.PutInt ('failed',  Loop.VerifyFailed);
  Result.PutStr ('summary', Loop.VerifyReport);
end;

function BuildOpenAICompletion(const Id, Model, Content: string;
                                Usage: TUsageInfo;
                                const FinishReason: string): TJsonObject;
{ Construct an OpenAI Chat Completions response object -- the non-streaming
  shape that the OpenAI SDK / LangChain / autogen / etc. all parse. }
var
  Choice, Msg, UsageObj: TJsonObject;
  ChoicesArr: TJsonArray;
begin
  Result := TJsonObject.Create;
  Result.PutStr('id',      Id);
  Result.PutStr('object',  'chat.completion');
  Result.PutInt('created', DateTimeToUnix(Now, False));
  Result.PutStr('model',   Model);

  Msg := TJsonObject.Create;
  Msg.PutStr('role',    'assistant');
  Msg.PutStr('content', Content);

  Choice := TJsonObject.Create;
  Choice.PutInt('index', 0);
  Choice.PutObject('message', Msg);
  Choice.PutStr('finish_reason', FinishReason);

  ChoicesArr := TJsonArray.Create;
  ChoicesArr.AddObject(Choice);
  Result.PutArray('choices', ChoicesArr);

  UsageObj := TJsonObject.Create;
  UsageObj.PutInt('prompt_tokens',     Usage.InputTokens);
  UsageObj.PutInt('completion_tokens', Usage.OutputTokens);
  UsageObj.PutInt('total_tokens',      Usage.InputTokens + Usage.OutputTokens);
  Result.PutObject('usage', UsageObj);
end;

function BuildOpenAIChunk(const Id, Model, DeltaContent: string;
                           const FinishReason: string): string;
{ Construct one "data: ..." line for the SSE stream. Empty
  FinishReason omits the field; the terminating chunk passes 'stop'. }
var
  Root, Choice, Delta: TJsonObject;
  ChoicesArr: TJsonArray;
begin
  Root := TJsonObject.Create;
  try
    Root.PutStr('id',      Id);
    Root.PutStr('object',  'chat.completion.chunk');
    Root.PutInt('created', DateTimeToUnix(Now, False));
    Root.PutStr('model',   Model);

    Delta := TJsonObject.Create;
    if DeltaContent <> '' then
      Delta.PutStr('content', DeltaContent);

    Choice := TJsonObject.Create;
    Choice.PutInt('index', 0);
    Choice.PutObject('delta', Delta);
    if FinishReason <> '' then Choice.PutStr('finish_reason', FinishReason);

    ChoicesArr := TJsonArray.Create;
    ChoicesArr.AddObject(Choice);
    Root.PutArray('choices', ChoicesArr);

    Result := 'data: ' + Root.ToJSON + #10#10;
  finally
    Root.Free;
  end;
end;

type
  (* Helper that streams SSE chunks directly to the TCP connection
     while the tool loop is still running. Indy's TIdHTTPResponseInfo
     normally buffers the entire body into a ContentStream and flushes
     at the end of the handler -- that's fine for /v1/chat (one
     response per call) but with /v1/chat/completions stream:true and
     a long tool loop the client sees no bytes for many seconds. We
     issue WriteHeader once up front so the headers go on the wire,
     then write per-iteration chunks through the IOHandler so the
     client renders tool progress in real time. CloseConnection=True
     terminates the response when the handler returns; no
     Content-Length is needed. *)
  TSSEStreamer = class
  private
    FContext: TIdContext;
    FId, FModel: string;
    FDebugIO: Boolean;
    FClosed: Boolean;
    { The tool loop's round under way, 1-based (NoteRound): what a
      pasclaw-thinking frame is tagged with. }
    FRound: Integer;
    { One frame on the wire at a time: a permission ask can write from a
      parallel tool thread while another writes too. }
    FWriteLock: TCriticalSection;
    procedure WriteSocketBytes(const Data: TBytes);
  public
    constructor Create(AContext: TIdContext; const Id, Model: string;
                       DebugIO: Boolean);
    destructor Destroy; override;
    { The client is still reading. }
    function IsOpen: Boolean;
    { Emits Data as a single HTTP/1.1 chunked-encoding chunk. Use this
      for SSE event payloads -- every WriteChunk / WriteComment goes
      through here. }
    procedure WriteRaw(const Data: string);
    procedure WriteChunk(const DeltaContent, FinishReason: string);
    procedure WriteComment(const Note: string);
    procedure WriteError(const Msg: string);
    procedure NoteToolCall(const Name, ArgsJSON: string);
    procedure NoteToolResult(const Name, ResultText, Err: string);
    { A round of the tool loop begins (its BeforeTurn). }
    procedure NoteRound;
    (* What the turn cost, before its last frames, as an SSE comment OpenAI
       clients skip:
         : pasclaw-usage {"input_tokens":..,"output_tokens":..,
                          "cache_read_tokens":..,"cache_write_tokens":..,
                          "iterations":..}
       summed over every provider call of the turn (TToolLoopResult.
       TotalUsage). An attached terminal prints it as the local turn's
       [tokens ...] line. *)
    procedure NoteUsage(const U: TUsageInfo; Iterations: Integer);
    (* The model's thinking (TToolLoopConfig.OnThoughtDelta), as an SSE
       comment the web UI reads and OpenAI clients skip:
         : pasclaw-thinking {"round":2,"first":true,"text":"..."}
       round is the loop's round it belongs to, first marks that round's
       first piece, text is the piece. A second first for a round a client
       already has thinking for replaces it (a stream failed part way and
       a retry or a fallback answered), with nothing when text is empty.
       Never a content delta: thinking is not the reply. *)
    procedure NoteThought(const Delta: string; First: Boolean);
    procedure Finalize(const Content, FinishReason: string);
    { Writes the zero-length terminator chunk that ends a chunked
      transfer-encoding response. Called by Finalize. }
    procedure CloseStream;
    property Closed: Boolean read FClosed;
  end;

  { BeforeTurn hook that aborts the tool loop once the SSE client is gone
    (Stop pressed, tab closed, stream dropped). Checked at each iteration top:
    when the streamer has already hit a dead socket (Closed) or the connection
    reads disconnected, it clears ContinueTurn so RunToolLoop exits gracefully
    -- which releases the session turn lock instead of running the whole turn
    to completion invisibly.

    And before each tool call. A client that stops when it hears a tool's
    result closes a moment AFTER the next round's check has passed -- the
    loop goes round faster than the close arrives -- so the model is asked
    once more, and what it asks for would run with nobody there: a turn
    stopped at the computer with Esc Esc went on to its next tool. By the
    time the model has answered the close has arrived, so the call is
    refused here and the round after it ends the turn. }
  TDisconnectAbortHook = class(TPasClawHook)
  private
    FContext: TIdContext;
    FStreamer: TSSEStreamer;
  public
    constructor Create(AContext: TIdContext; AStreamer: TSSEStreamer);
    { Has the client that asked for this turn gone? }
    function ClientGone: Boolean;
    { it holds this turn's connection: not for a background script's calls }
    function TurnBound: Boolean; override;
    procedure BeforeTurn(var ContinueTurn: Boolean;
                         var Messages: TMessageArray); override;
    procedure BeforeToolCall(const ToolCall: TToolCall;
                             var Cancel: Boolean;
                             var SyntheticResult: string); override;
  end;

  (* The asker of a streamed turn. An ask goes to the desktop feed, and
     is tied to the turn's stream: once the client has gone (it stopped
     the turn, or closed) nothing is asked, and a question that is up is
     withdrawn (AskVia).

     A client that draws asks in the chat (the web UI, which says so with
     `X-PasClaw-Asks: inline`) also gets the ask in this turn's own stream
     as a `: pasclaw-ask {...}` comment; the answer comes back through POST
     /v1/permissions/<id> like any other. Other streaming clients never
     send the header: an OpenAI SDK skips the comment and would leave the
     question hanging until the timeout. *)
  TStreamAsker = class
  private
    FServer: TGatewayServer;
    FStreamer: TSSEStreamer;
    FInline: Boolean;
  public
    constructor Create(AServer: TGatewayServer; AStreamer: TSSEStreamer;
                       AInline: Boolean);
    function Ask(const ToolName, ArgsJSON, Resource, Reason: string): TAskAnswer;
  end;

function EmitSSEResponseHeaders(AContext: TIdContext;
                                AResp: TIdHTTPResponseInfo): Boolean;
(* Write the SSE response status line + headers raw via the underlying
   socket, bypassing Indy's TIdHTTPResponseInfo.WriteHeader entirely.

   Why this exists: Indy's WriteHeader emits both `Content-Length: 0`
   AND `Transfer-Encoding: chunked` for streaming responses (the
   ContentLength := -1 "suppress auto Content-Length" workaround
   doesn't actually suppress -- it leaves CL=0 in place because
   Indy treats negative values as "fall through to ContentText length"
   which is empty). That combination is a HTTP/1.1 protocol violation
   per RFC 7230 §3.3.3 -- strict L7 proxies (DigitalOcean App
   Platform's Envoy frontend, AWS ALB in strict mode, Cloudflare
   Workers) reject it with `upstream_reset_before_response_started
   {protocol_error}` and never forward the response body. Loose
   proxies (nginx default, local curl) tolerate it, which is why
   the bug only shows up on managed platforms.

   Indy ALSO rewrites our `text/event-stream` ContentType back to
   `text/html; charset=utf-8` under conditions that are hard to
   override from outside the unit (around the Content-Length /
   Transfer-Encoding interaction). Bypassing WriteHeader fixes
   that too -- the literal bytes in HeaderStr are what reach the
   wire verbatim.

   This is the same workaround HandleLogs has been using since the
   `/v1/logs` SSE feed shipped; centralising it into a helper means
   the same fix applies to /v1/chat/completions and /v1/responses
   without duplicating the byte-twiddle.

   Returns True on success; on a write exception, logs at warn and
   returns False so the caller can Exit without trying to emit
   body chunks against a half-dead connection. *)
var
  HeaderStr, CustomHeadersStr: string;
  HeaderTmp: TBytes;
  HeaderIdBytes: TIdBytes;
  i: Integer;
begin
  Result := False;
  { Include any AResp.CustomHeaders the caller added BEFORE invoking
    us (e.g. EmitRelayCors on /v1/relay/poll). Bypassing
    WriteHeader means Indy never emits them on its own, so they have
    to be appended here for cross-origin browser workers to see CORS
    headers on the SSE response. }
  CustomHeadersStr := '';
  for i := 0 to AResp.CustomHeaders.Count - 1 do
    CustomHeadersStr := CustomHeadersStr + AResp.CustomHeaders[i] + #13#10;
  HeaderStr :=
    'HTTP/1.1 200 OK'#13#10 +
    'Content-Type: text/event-stream; charset=utf-8'#13#10 +
    'Cache-Control: no-cache, no-transform'#13#10 +
    'Connection: keep-alive'#13#10 +
    'X-Accel-Buffering: no'#13#10 +
    'Transfer-Encoding: chunked'#13#10 +
    'Server: PasClaw/' + FormatVersion + #13#10 +
    CustomHeadersStr +
    #13#10;
  try
    SetLength(HeaderTmp, Length(HeaderStr));
    HeaderTmp := TEncoding.ASCII.GetBytes(HeaderStr);
    SetLength(HeaderIdBytes, Length(HeaderTmp));
    for i := 0 to High(HeaderTmp) do HeaderIdBytes[i] := HeaderTmp[i];
    AContext.Connection.IOHandler.Write(HeaderIdBytes);
    while AContext.Connection.IOHandler.WriteBufferingActive do
      AContext.Connection.IOHandler.WriteBufferClose;
  except
    on E: Exception do
    begin
      LogWarn('sse: failed to emit headers: %s', [E.Message]);
      Exit;
    end;
  end;
  (* Tell Indy not to emit its own headers when the request handler
     returns. AResp.HeaderHasBeenWritten is the public flag for "I've
     written my own status + headers, stay out of it." Clearing
     ContentText / ContentLength keeps Indy from queuing a body
     after our chunked stream finishes (the terminator chunk goes
     out via TSSEStreamer.CloseStream). *)
  AResp.HeaderHasBeenWritten := True;
  AResp.ContentText  := '';
  AResp.ContentLength := 0;
  AResp.ResponseNo   := 200;
  Result := True;
end;

constructor TSSEStreamer.Create(AContext: TIdContext; const Id, Model: string;
                                DebugIO: Boolean);
begin
  inherited Create;
  FContext := AContext;
  FId      := Id;
  FModel   := Model;
  FDebugIO := DebugIO;
  FClosed  := False;
  FWriteLock := TCriticalSection.Create;
end;

destructor TSSEStreamer.Destroy;
begin
  FWriteLock.Free;
  inherited Destroy;
end;

function TSSEStreamer.IsOpen: Boolean;
begin
  Result := (not FClosed) and (FContext <> nil) and (FContext.Connection <> nil)
            and FContext.Connection.Connected;
end;

procedure TSSEStreamer.WriteSocketBytes(const Data: TBytes);
var
  Bytes: TIdBytes;
  i: Integer;
begin
  if Length(Data) = 0 then Exit;
  if (FContext = nil) or (FContext.Connection = nil) or
     (not FContext.Connection.Connected) then
  begin
    if FDebugIO then
      LogDebug('sse: connection already closed before write of %d bytes', [Length(Data)]);
    Exit;
  end;
  SetLength(Bytes, Length(Data));
  for i := 0 to High(Data) do Bytes[i] := Data[i];
  try
    FContext.Connection.IOHandler.Write(Bytes);
    (* TIdHTTPServer's request handler runs inside WriteBufferOpen so
       it can compute Content-Length. We don't want that -- every byte
       has to land on the wire as soon as we emit it. Loop
       WriteBufferClose until WriteBufferingActive is False to drain
       the nested server + WriteHeader buffer stack. After the first
       chunk drains it the loop becomes a no-op. *)
    while FContext.Connection.IOHandler.WriteBufferingActive do
      FContext.Connection.IOHandler.WriteBufferClose;
  except
    on E: Exception do
      if FDebugIO then LogDebug('sse: write failed: %s', [E.Message]);
  end;
end;

procedure TSSEStreamer.WriteRaw(const Data: string);
const
  CRLF: array[0..1] of Byte = (13, 10);
var
  Payload, Header, Frame: TBytes;
  HeaderStr, Tagged: string;
  i, Offset: Integer;
begin
  { Same FPC retag the body writer does -- without it, a CP_0-tagged
    Data string (e.g. literal SSE control text like 'data: [DONE]'
    or fragments built across mixed-codepage concatenations) goes
    through TEncoding.UTF8.GetBytes assuming system codepage and
    double-encodes any non-ASCII byte. The chunked SSE path bypasses
    WriteBodyStream entirely, so it needs its own retag. }
  Tagged := Data;
  TagUTF8(Tagged);
  Payload := TEncoding.UTF8.GetBytes(Tagged);
  if Length(Payload) = 0 then Exit;
  (* HTTP/1.1 chunked-transfer chunk: `<hex-length>\r\n<bytes>\r\n`.
     The response header (set by HandleChatCompletions) carries
     `Transfer-Encoding: chunked`; the terminator chunk (`0\r\n\r\n`)
     is written by CloseStream when Finalize runs. Framing each SSE
     event as its own chunk is what lets the client parse partial
     responses as they arrive instead of treating the absent
     Content-Length as a zero-byte body and closing immediately. *)
  HeaderStr := IntToHex(Length(Payload), 1) + #13#10;
  Header := TEncoding.UTF8.GetBytes(HeaderStr);
  SetLength(Frame, Length(Header) + Length(Payload) + 2);
  Offset := 0;
  for i := 0 to High(Header)  do begin Frame[Offset] := Header[i];  Inc(Offset); end;
  for i := 0 to High(Payload) do begin Frame[Offset] := Payload[i]; Inc(Offset); end;
  Frame[Offset]     := CRLF[0];
  Frame[Offset + 1] := CRLF[1];
  FWriteLock.Enter;
  try
    WriteSocketBytes(Frame);
  finally
    FWriteLock.Leave;
  end;
end;

procedure TSSEStreamer.CloseStream;
var
  Terminator: TBytes;
begin
  FWriteLock.Enter;
  try
    if FClosed then Exit;
    FClosed := True;
    Terminator := TEncoding.UTF8.GetBytes('0'#13#10#13#10);
    WriteSocketBytes(Terminator);
  finally
    FWriteLock.Leave;
  end;
end;

constructor TStreamAsker.Create(AServer: TGatewayServer; AStreamer: TSSEStreamer;
  AInline: Boolean);
begin
  inherited Create;
  FServer := AServer;
  FStreamer := AStreamer;
  FInline := AInline;
end;

function TStreamAsker.Ask(const ToolName, ArgsJSON, Resource, Reason: string): TAskAnswer;
begin
  if FInline then
    Result := FServer.AskVia(ToolName, ArgsJSON, Resource, Reason,
                             FStreamer.WriteComment, FStreamer.IsOpen)
  else
    Result := FServer.AskVia(ToolName, ArgsJSON, Resource, Reason,
                             nil, FStreamer.IsOpen);
end;

constructor TDisconnectAbortHook.Create(AContext: TIdContext; AStreamer: TSSEStreamer);
begin
  inherited Create;
  FContext  := AContext;
  FStreamer := AStreamer;
end;

procedure TDisconnectAbortHook.BeforeTurn(var ContinueTurn: Boolean;
                                          var Messages: TMessageArray);
begin
  if FStreamer <> nil then FStreamer.NoteRound;   { what its thinking is tagged with }
  { Streamer.Closed is set the moment a write hits a dead socket (frequent --
    every tool call/result writes), so it usually flips before Connection does.
    Also probe the connection directly for the between-writes case. }
  if ClientGone then
  begin
    ContinueTurn := False;
    LogDebug('chat/completions: SSE client gone -- aborting tool loop at iteration top');
  end;
end;

function TDisconnectAbortHook.TurnBound: Boolean;
begin
  Result := True;
end;

function TDisconnectAbortHook.ClientGone: Boolean;
begin
  Result := ((FStreamer <> nil) and FStreamer.Closed)
     or (FContext = nil) or (FContext.Connection = nil)
     or (not FContext.Connection.Connected);
end;

procedure TDisconnectAbortHook.BeforeToolCall(const ToolCall: TToolCall;
  var Cancel: Boolean; var SyntheticResult: string);
begin
  if Cancel or not ClientGone then Exit;
  Cancel := True;
  SyntheticResult := 'Not run: the client that asked for this turn stopped it.';
  LogInfo('chat/completions: client gone -- %s not run', [ToolCall.Func.Name]);
end;

procedure TSSEStreamer.WriteChunk(const DeltaContent, FinishReason: string);
begin
  WriteRaw(BuildOpenAIChunk(FId, FModel, DeltaContent, FinishReason));
end;

procedure TSSEStreamer.WriteComment(const Note: string);
var
  Clean: string;
begin
  (* Lines starting with `:` are SSE comments per the spec -- every
     compliant client (openai-python, anthropic-sdk, langchain,
     autogen) skips them silently.

     IMPORTANT: callers pass arbitrary content here (tool argsJSON,
     tool result text). If the body contains a newline followed by
     `data: ...` or another SSE field, a naive `: ' + Note + #10#10`
     would let that line be parsed as a real event, terminating or
     corrupting the stream. Strip CR and prefix EVERY line of the
     body with `: ` so the whole thing stays inside the comment, then
     append the empty-line terminator. *)
  Clean := StringReplace(Note, #13, '', [rfReplaceAll]);
  Clean := StringReplace(Clean, #10, #10': ', [rfReplaceAll]);
  WriteRaw(': ' + Clean + #10#10);
end;

procedure TSSEStreamer.WriteError(const Msg: string);
var
  Root, Err: TJsonObject;
begin
  (* Stream-mode error after headers are already on the wire. We can't
     change the status, but we can send an OpenAI-style error frame
     followed by [DONE] so clients that recognize streaming errors
     surface them properly instead of treating an assistant turn that
     says "tool loop failed" as a normal completion. *)
  Root := TJsonObject.Create;
  try
    Err := TJsonObject.Create;
    Err.PutStr('message', Msg);
    Err.PutStr('type',    'server_error');
    Root.PutObject('error', Err);
    WriteRaw('data: ' + Root.ToJSON + #10#10);
  finally
    Root.Free;
  end;
  WriteRaw('data: [DONE]'#10#10);
  CloseStream;
end;

procedure TSSEStreamer.NoteToolCall(const Name, ArgsJSON: string);
var
  Preview: string;
begin
  (* One visible delta carrying a Claude-Code-style summary (tool name +
     its key argument) so the client renders real progress, not just a
     bare name. The visible delta is the bit that turns the long silence
     into a heartbeat the user can see in their chat UI; the full args
     still go to the debug log and the SSE comment below for any consumer
     that wants to log structured tool activity. Standard OpenAI clients
     drop the comment, which is exactly why the summary has to be visible. *)
  Preview := ArgsJSON;
  if Length(Preview) > 200 then Preview := Copy(Preview, 1, 200) + '...';
  if FDebugIO then
    LogDebug('chat/completions tool_call: name=%s args=%s', [Name, ArgsJSON]);
  WriteChunk(#10 + FormatToolCallLine(Name, ArgsJSON) + #10, '');
  WriteComment('tool_call name=' + Name + ' args=' + Preview);
  { Structured side-channel for the web UI's expandable card: full args as
    one-line JSON in a comment OpenAI clients ignore. }
  WriteComment('pasclaw-tool ' + FormatToolDetailJSON('call', Name, ArgsJSON, '', ''));
end;

procedure TSSEStreamer.NoteToolResult(const Name, ResultText, Err: string);
var
  Status, Preview: string;
begin
  if Err <> '' then Status := 'err: ' + Err
  else if Length(ResultText) < 80 then Status := ResultText
  else Status := IntToStr(Length(ResultText)) + ' bytes';
  if FDebugIO then
  begin
    Preview := ResultText;
    if Length(Preview) > 4000 then Preview := Copy(Preview, 1, 4000) + '...';
    LogDebug('chat/completions tool_result: name=%s err=%s result=%s',
             [Name, Err, Preview]);
  end;
  (* Visible delta summarizing the outcome (line/byte counts with a first-line
     peek, a short echo, or the error) on its own indented line under the call
     -- previously this went only to the dropped SSE comment, so the client saw
     the call but never its result. *)
  WriteChunk(FormatToolResultLine(Name, ResultText, Err) + #10, '');
  WriteComment('tool_result name=' + Name + ' ' + Status);
  { Structured side-channel: full result (or error) for the web UI card. }
  WriteComment('pasclaw-tool ' + FormatToolDetailJSON('result', Name, '', ResultText, Err));
end;

procedure TSSEStreamer.NoteRound;
begin
  Inc(FRound);
end;

procedure TSSEStreamer.NoteUsage(const U: TUsageInfo; Iterations: Integer);
var
  O: TJsonObject;
begin
  O := TJsonObject.Create;
  try
    O.PutInt('input_tokens', U.InputTokens);
    O.PutInt('output_tokens', U.OutputTokens);
    O.PutInt('cache_read_tokens', U.CacheReadTokens);
    O.PutInt('cache_write_tokens', U.CacheCreatedTokens);
    O.PutInt('iterations', Iterations);
    WriteComment('pasclaw-usage ' + O.ToJSON);
  finally
    O.Free;
  end;
end;

procedure TSSEStreamer.NoteThought(const Delta: string; First: Boolean);
var
  O: TJsonObject;
begin
  { an empty piece says something only as a round's first: "this round's
    thinking starts over, with nothing" (a retry answered without any) }
  if (Delta = '') and not First then Exit;
  O := TJsonObject.Create;
  try
    if FRound > 0 then O.PutInt('round', FRound) else O.PutInt('round', 1);
    O.PutBool('first', First);
    O.PutStr('text', Delta);
    { one line: ToJSON escapes the text's own line breaks }
    WriteComment('pasclaw-thinking ' + O.ToJSON);
  finally
    O.Free;
  end;
end;

procedure TSSEStreamer.Finalize(const Content, FinishReason: string);
begin
  WriteChunk(Content, '');
  WriteChunk('', FinishReason);
  WriteRaw('data: [DONE]'#10#10);
  CloseStream;
end;

type
  { Per-request collector that hooks LoopCfg.OnToolCall/OnToolResult on the
    non-streaming chat-completions path. RunToolLoop runs tools server-side
    and the buffered Chat Completions response shape has no standard slot
    for "tools that already ran" -- so we collect ToolView's friendly per-
    tool lines here (the same ones the streaming path emits as visible
    deltas via TSSEStreamer.NoteToolCall/NoteToolResult) and the handler
    prepends them above the model's content. Both delivery modes now show
    the same activity transcript. }
  TToolActivityCollector = class
  public
    Lines: TStringList;
    constructor Create;
    destructor Destroy; override;
    procedure OnToolCall(const Name, ArgsJSON: string);
    procedure OnToolResult(const Name, ResultText, Err: string);
    function Transcript: string;
  end;

constructor TToolActivityCollector.Create;
begin
  inherited Create;
  Lines := TStringList.Create;
end;

destructor TToolActivityCollector.Destroy;
begin
  Lines.Free;
  inherited Destroy;
end;

procedure TToolActivityCollector.OnToolCall(const Name, ArgsJSON: string);
begin
  Lines.Add(FormatToolCallLine(Name, ArgsJSON));
end;

procedure TToolActivityCollector.OnToolResult(const Name, ResultText, Err: string);
begin
  Lines.Add(FormatToolResultLine(Name, ResultText, Err));
end;

function TToolActivityCollector.Transcript: string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to Lines.Count - 1 do
  begin
    if i > 0 then Result := Result + #10;
    Result := Result + Lines[i];
  end;
end;

function PrependToolActivity(Collector: TToolActivityCollector;
                              const Content: string): string;
{ Stick the tool transcript above the model's content with a blank-line
  separator, mirroring how the streaming path renders activity as deltas
  before the final assistant text. Empty transcript or empty collector
  means Content unchanged. }
var
  T: string;
begin
  if (Collector = nil) or (Collector.Lines.Count = 0) then
  begin
    Result := Content;
    Exit;
  end;
  T := Collector.Transcript;
  if Trim(Content) = '' then
    Result := T
  else
    Result := T + #10#10 + Content;
end;

procedure TGatewayServer.HandleChatCompletions(AContext: TIdContext;
                                                ARequest: TIdHTTPRequestInfo;
                                                AResp: TIdHTTPResponseInfo;
                                                out AWasStreamingRequest: Boolean;
                                                out AResponseStarted: Boolean);
(* OpenAI Chat Completions API. Accepts the standard request shape
   (model, messages array of role/content objects, optional temperature,
   max_tokens, stream, tools) and routes through the existing tool loop.

   When stream:true is set we flush response headers immediately, then
   write SSE chunks to the connection as the tool loop progresses --
   one visible delta per tool call so the client renders activity in
   real time, plus structured SSE comments any consumer can log. After
   the loop completes we write the final content delta, a finish-reason
   chunk, and the [DONE] terminator. The non-streaming path is
   unchanged: build the full chat.completion JSON and reply once. *)
var
  Body, ReqModel, FinishReason, CompId, ReqSession, ImgErr: string;
  Bytes: TBytes;
  Req: TJsonObject;
  Msgs, NewMsgs, StoredMsgs: TMessageArray;
  RewindObj: TJsonObject;
  Stored: TSession;
  SessionCtx: Boolean;
  SessionTitle, WorkState: string;
  Kept: Integer;
  TurnLock: TCriticalSection;
  PromptSections: TPromptSectionArray;
  ComposedSystem: string;
  WantsStream: Boolean;
  Loop: TToolLoopResult;
  LoopCfg: TToolLoopConfig;
  RawTemp: Double;
  ReplyObj, VerObj: TJsonObject;
  Streamer: TSSEStreamer;
  StreamStarted, StreamClosed: Boolean;
  ActivityCollector: TToolActivityCollector;
  AbortHook: TDisconnectAbortHook;
  StreamAsker: TStreamAsker;
  Prim: ILLMProvider;
  FB: TLLMProviderArray;
  FBModels: TStringArray;
  SnapModel: string;
  Refusal: string;
  RefusalObj: TJsonObject;
  function SanitizeStreamError(const S: string): string;
  begin
    Result := StringReplace(S, #13, ' ', [rfReplaceAll]);
    Result := StringReplace(Result, #10, ' ', [rfReplaceAll]);
    Result := Trim(Result);
    if Result = '' then Result := 'unknown failure';
  end;
begin
  TurnLock := nil;
  Streamer := nil;
  AbortHook := nil;
  StreamAsker := nil;
  StreamStarted := False;
  StreamClosed := False;
  AWasStreamingRequest := False;
  ActivityCollector := nil;
  AResponseStarted := False;
  Body := '';
  if ARequest.PostStream <> nil then
  begin
    ARequest.PostStream.Position := 0;
    SetLength(Bytes, ARequest.PostStream.Size);
    if ARequest.PostStream.Size > 0 then
    begin
      ARequest.PostStream.ReadBuffer(Bytes[0], ARequest.PostStream.Size);
      Body := TEncoding.UTF8.GetString(Bytes);
    end;
  end;

  if FDebugIO then
    LogDebug('chat/completions <- %d bytes from %s: %s',
             [Length(Bytes), ARequest.RemoteIP, Body]);

  if Trim(Body) = '' then
  begin
    if FDebugIO then LogDebug('chat/completions -> 400 (empty body)');
    WriteJSON(AResp, 400,
      '{"error":{"message":"empty request body","type":"invalid_request_error"}}');
    Exit;
  end;

  Req := TJsonObject.Parse(Body);
  if Req = nil then
  begin
    if FDebugIO then LogDebug('chat/completions -> 400 (invalid JSON)');
    WriteJSON(AResp, 400,
      '{"error":{"message":"invalid JSON","type":"invalid_request_error"}}');
    Exit;
  end;

  try
    ReqModel    := Req.GetStr('model', FCfg.DefaultModel);
    WantsStream := Req.GetBool('stream', False);
    AWasStreamingRequest := WantsStream;
    { Session selection: an explicit X-PasClaw-Session header always wins
      (the web UI and anything else that wants precise control). Without
      one, derive a stable session from the OpenAI `user` field so
      spec-compliant clients (SweetConsole, openai-python, ...) share an
      agent session across calls just by reusing the same user string --
      OpenClaw-compatible behaviour. Neither present -> '' = stateless,
      the pre-existing default. }
    ReqSession := ReqSessionId(ARequest);
    if ReqSession = '' then
    begin
      ReqSession := SessionFromUserField(Req.GetStr('user', ''));
      if (ReqSession <> '') and FDebugIO then
        LogDebug('chat/completions: session derived from user field -> %s',
                 [ReqSession]);
    end;
    (* What to call the session if it does not have a name yet.

       PersistGatewaySession only titles a session once, so this is the
       first caller's chance to say what the conversation IS. Without it
       every session a client opens is filed under the route that made
       it, and a list of them -- the desktop's Library, `pasclaw
       sessions` -- reads as the same line repeated. *)
    SessionTitle := Trim(Req.GetStr('session_title', ''));
    if SessionTitle = '' then SessionTitle := '(gateway: /v1/chat/completions)';
    { Before any wait on the session's turn lock: a guess being made for
      the reply this message answers is dropped now (RunCheckpointedLoop
      says so again when the loop starts). }
    NoteTurnStarting(ReqSession);

    if FDebugIO then
      LogDebug('chat/completions: model=%s stream=%s temperature=%g max_tokens=%d',
               [ReqModel, BoolToStr(WantsStream, True),
                Req.GetFloat('temperature', 0),
                Req.GetInt('max_tokens', 0)]);

    SetMessageImageLimits(FCfg.Gateway.MaxImageBytes, FCfg.Gateway.MaxImages);
    { Walk messages[] -> TMessageArray. A content string is the text; an
      array of parts gives its text parts joined, and a user message's
      image_url parts become its pictures (TMessage.Images), checked and
      saved -- or a 400 that says why one cannot be used. }
    if ReadChatRequestMessages(Req, True, Msgs, ImgErr) <> 200 then
    begin
      if ImgErr <> '' then
      begin
        if FDebugIO then LogDebug('chat/completions -> 400 (%s)', [ImgErr]);
        WriteJSON(AResp, 400, ImageErrorJSON(ImgErr));
        Exit;
      end;
      if FDebugIO then LogDebug('chat/completions -> 400 (no messages[])');
      WriteJSON(AResp, 400,
        '{"error":{"message":"missing or empty messages[]","type":"invalid_request_error"}}');
      Exit;
    end;

    (* Session-native turns: the server owns the conversation.

       PasClaw stores a session for everything it does -- the CLI and the
       TUI run their loop against a TSession and save it. Only the HTTP
       clients were left to do that bookkeeping themselves, and the
       desktop's answer was to re-upload the entire transcript on every
       turn AND send it again as context, so a conversation cost O(n) up
       and O(n) back for each message, and the compaction the loop did
       was thrown away because the client kept resending the long copy.

       With session_context the client sends only what is NEW. The stored
       turns are loaded here and the request's messages are appended to
       them, so the model sees the whole conversation without the browser
       having to hold or ship it.

       Opt-in, and only alongside a session id, because /v1/chat/
       completions is the OpenAI-shaped door: a third-party caller that
       sends its own full history must keep getting exactly what it
       asked for. *)
    WorkState  := '';
    SessionCtx := (ReqSession <> '') and Req.GetBool('session_context', False);
    if SessionCtx then
    begin
      (* One turn at a time per CONVERSATION, held from load to persist.

         Two tabs submitting to the same session both read the same
         stored prefix here, ran independently, and whichever persisted
         last replaced the session with its own FinalMessages -- the
         other turn silently gone from the live file. The checkpoint
         turn lock cannot help: this load happens before it is taken,
         the persist after it is released, and checkpoints-disabled
         gateways have no turn lock at all. So the whole read-run-write
         is a transaction under a per-session lock: the second tab's
         turn WAITS, then runs against a context that includes the
         first's result -- the same semantics the UI already promises
         with its one-turn-at-a-time composer. Different sessions take
         different locks and never wait on each other; passthrough
         callers (no session_context) are untouched. Released in the
         handler's outer finally, so every exit path lets go. *)
      TurnLock := SessionTurnLock(ReqSession);
      (* When the lock is already held, this turn is about to WAIT -- and
         the browser paints a waiting POST exactly like a running one, so
         the user watches "Stop" do nothing for however long the other
         turn takes. Say so on the event feed before blocking. Addressed
         to the client that sent this request (X-PasClaw-Client, the name
         the hello frame gave it) so only the parked screen shows the
         notice, not every tab on the conversation -- the holder of the
         lock is mid-turn and its display is already telling the truth. *)
      if not TurnLock.TryEnter then
      begin
        PublishTurnQueued(ReqSession,
          Trim(ARequest.RawHeaders.Values['X-PasClaw-Client']));
        TurnLock.Enter;
      end;
      NewMsgs := Copy(Msgs, 0, Length(Msgs));
      Stored := TSession.Create(ReqSession);
      try
        (* "session_rewind": {"from": text, "count": n} -- the client
           replaced its last n user turns (Regenerate, Retry, Edit) and is
           sending the replacement. Cut the stored copy back first, or the
           model sees the old question and answer and then the question
           again. RewindSessionContext cuts only where the store agrees. *)
        RewindObj := Req.ChildObject('session_rewind');
        if RewindObj <> nil then
        try
          StoredMsgs := RewindSessionContext(Stored.Messages,
            RewindObj.GetStr('from', ''), Integer(RewindObj.GetInt('count', 0)));
          if FDebugIO then
            LogDebug('chat/completions: session %s rewound %d stored message(s)',
                     [ReqSession, Length(Stored.Messages) - Length(StoredMsgs)]);
        finally
          RewindObj.Free;
        end
        else
          StoredMsgs := Stored.Messages;
        Msgs := MergeSessionContext(StoredMsgs, NewMsgs);
        Kept := Length(Msgs) - Length(NewMsgs);
        { Read while the session is open. This is what a compaction
          leaves behind -- see TCompactFlush -- and a session-context
          turn is the one case where nobody else can supply it. }
        WorkState := SessionCarryBlock(Stored.Meta);
        if FDebugIO then
          LogDebug('chat/completions: session %s supplied %d stored turn(s)',
                   [ReqSession, Kept]);
      finally
        Stored.Free;
      end;
    end;

    { Provider + fallbacks snapshotted together (model is the request's
      ReqModel, resolved at parse). }
    SnapshotRuntime(Prim, FB, FBModels, SnapModel);
    { Default-init: locals are not zero-initialized in Pascal, so any field this block doesn't set (e.g. DisableProgressLedger) would read stack garbage. }
    LoopCfg := Default(TToolLoopConfig);
    LoopCfg.Provider := Prim;
    if LoopCfg.Provider = nil then
    begin
      if FDebugIO then LogDebug('chat/completions -> 503 (no provider configured)');
      WriteJSON(AResp, 503,
        '{"error":{"message":"no provider configured","type":"server_error"}}');
      Exit;
    end;
    { Pictures for a provider that cannot carry them (the relay): say so
      now, before a turn starts, rather than send the words alone. }
    if MessagesHaveImages(Msgs) and (ProviderImageSupport(Prim, ReqModel) = iisNo) then
    begin
      if FDebugIO then LogDebug('chat/completions -> 400 (images for a text-only provider)');
      WriteJSON(AResp, 400, ImageErrorJSON(MessageImageRefusal));
      Exit;
    end;

    LoopCfg.Registry      := FRegistry;
    (* "no_tools": answer from the prompt, do not go looking.

       For callers that have already put the state in the prompt and want
       ONE round trip. The desktop's shell is the case this exists for:
       it inlines the open windows and the project list, so a request to
       tidy the desktop is a single turn -- where offering tools invites
       the model to go and rediscover, through fs_read and list_dir, the
       facts it was just handed, at several seconds and several thousand
       tokens apiece.

       Tools stay on by default; this is opt-in per request. *)
    if Req.GetBool('no_tools', False) then LoopCfg.Registry := nil;
    if FToolsHonorInMemoryConfig then LoopCfg.ActiveConfig := FCfg;
    LoopCfg.Model         := ReqModel;
    LoopCfg.MaxIterations := FMaxIter;
    LoopCfg.Parallel := True;
    LoopCfg.Mode          := ParseModeFromBody(Body);  { PR #290 }
    LoopCfg.Fallbacks     := FB;
    LoopCfg.FallbackModels := FBModels;
    LoopCfg.Options       := DefaultChatOptions;
    ApplyPromptCacheConfig(LoopCfg.Options, FCfg.PromptCache);
    ApplyThinkingConfig(LoopCfg.Options);   { config.json "thinking", live }
    if GetEffectiveGatewayToken(FCfg) <> '' then
      LoopCfg.Identity := MakeIdentity('gateway', 'authed')
    else
      LoopCfg.Identity := MakeIdentity('gateway', 'anon');
    { Inject the composed PasClaw system prompt -- but only if the client
      didn't already supply one of their own. Third-party tooling calling
      /v1/chat/completions with its own persona/system message should win;
      bare-bones clients that send only a user message get our identity
      preamble for free. }
    (* A top-level "system" is an ADDITION, not a replacement.

       Two different things a caller can mean, and they need different
       answers. A system MESSAGE in messages[] is a third party's
       persona: it wins outright, and PasClaw's identity preamble stays
       out of its way (the else branch). A top-level "system" field is
       the caller extending this agent -- the desktop's builder prompt
       is the case in point: "deliverables are apps, write them here" is
       a house rule for PasClaw, not a different assistant.

       So it rides in as UserSys, which BuildSystemPrompt appends as the
       final section, and the workspace context, memory, AGENTS rules,
       skill catalog and tool-use rules all still get composed in around
       it. The field was silently ignored before this -- no code path
       read it -- so nothing that worked stops working. *)
    (* A project chat ("desktop-<p>", the session both desktops give a
       project's conversation) whose app is open and has thrown since it
       last loaded: the errors go in with the system text, so the model
       starts from "TypeError: ... at game.js:901" rather than from the
       user's symptom (PasClaw.Apps.Errors). Nothing is added otherwise. *)
    (* And while an MCP server waits for a sign-in, its name, so a chat that
       wants it can hand the person the link (mcp_sign_in) instead of not
       knowing the server exists. *)
    if ComposeChatSystem(FCfg, Req.GetStr('system', '') +
                         AppErrorsSessionNote(ReqSession) + MCPSignInChatNote,
                         WorkState,
                         LoopCfg.Registry <> nil, LoopCfg.Mode, Msgs,
                         PromptSections, ComposedSystem) then
      LoopCfg.Options.SystemPrompt := ComposedSystem;
    { Temperature: forward only when the client explicitly sent the field
      (Req.Has), so an absent field keeps the provider/library default
      rather than pinning 0. An explicit 0 IS honoured -- it's a valid
      deterministic setting (the web UI's params sidebar exposes it).
      Negatives are ignored as malformed. }
    if Req.Has('temperature') then
    begin
      RawTemp := Req.GetFloat('temperature', 0);
      if RawTemp >= 0 then LoopCfg.Options.Temperature := RawTemp;
    end;
    if Req.Has('max_tokens') then
      LoopCfg.Options.MaxTokens := Req.GetInt('max_tokens', LoopCfg.Options.MaxTokens);
    { "thinking": this turn's own level, over config.json's -- "default",
      "off", "low", "medium" or "high" (the web UI's Params panel). Anything
      else is ignored and the configured level stands. }
    if Req.Has('thinking') and IsThinkingLevelName(Req.GetStr('thinking', '')) then
      LoopCfg.Options.ThinkingLevel := NormalizeThinkingLevel(Req.GetStr('thinking', ''));
    LoopCfg.OnText        := nil;
    LoopCfg.OnToolCall    := nil;
    LoopCfg.OnToolResult  := nil;
    LoopCfg.CompactEnabled := FCfg.Compaction.Enabled;
    LoopCfg.CompactOpts    := DefaultCompactOptions;
    LoopCfg.CompactOpts.ThresholdTokens    := FCfg.Compaction.ThresholdTokens;
    LoopCfg.CompactOpts.RetainBudgetTokens := FCfg.Compaction.RetainBudgetTokens;
    LoopCfg.CompactOpts.KeepRecentTurns    := FCfg.Compaction.KeepRecentTurns;
    LoopCfg.CompactOpts.SummaryBudget      := FCfg.Compaction.SummaryBudget;
    LoopCfg.CompactOpts.WindowTokens       := FCfg.ContextWindow;
    LearnModelWindow(LoopCfg.Provider, LoopCfg.Model);
    LoopCfg.PruneEnabled       := FCfg.Prune.Enabled;
    LoopCfg.PruneMinIterations := FCfg.Prune.MinIterations;
    LoopCfg.PruneOpts          := DefaultPruneOptions;
    LoopCfg.PruneOpts.Enabled            := FCfg.Prune.Enabled;
    LoopCfg.PruneOpts.ThresholdTokens    := FCfg.Prune.ThresholdTokens;
    LoopCfg.PruneOpts.ProtectTailTokens  := FCfg.Prune.ProtectTailTokens;
    LoopCfg.PruneOpts.MinCandidateTokens := FCfg.Prune.MinCandidateTokens;
    LoopCfg.PruneOpts.PreviewChars       := FCfg.Prune.PreviewChars;
    LoopCfg.PruneOpts.Model              := FCfg.PlanModel;
  LoopCfg.CompactModel                 := BackgroundModelOn(FCfg, LoopCfg.Provider.GetName);
    LoopCfg.ToolOutputCap := FCfg.ToolOutputCap;
    LoopCfg.ProviderRetryAttempts  := FCfg.ProviderRetryAttempts;
    LoopCfg.ProviderRetryBackoffMs := FCfg.ProviderRetryBackoffMs;
    LoopCfg.ProviderRetryMaxWaitMs := FCfg.ProviderRetryMaxWaitMs;
  LoopCfg.ProviderRetryAttempts  := FCfg.ProviderRetryAttempts;
  LoopCfg.ProviderRetryBackoffMs := FCfg.ProviderRetryBackoffMs;
  LoopCfg.ProviderRetryMaxWaitMs := FCfg.ProviderRetryMaxWaitMs;
    LoopCfg.StreamReliability := FCfg.StreamReliability;

    { Tool-call repair: synthesize stub tool_result messages for any
      assistant tool_call.Id in the incoming history that lacks a
      paired mrTool. Strict OpenAI-compat backends (DeepSeek,
      MiniMax-class) reject the request with HTTP 400 when these
      orphans reach them. The repair runs once at the gateway
      boundary before the tool loop -- subsequent loop-managed
      tool_call/tool_result pairs are appended in lock-step so
      cannot orphan. }
    if FCfg.StreamReliability.ToolCallRepairEnabled then
      RepairOrphanedToolCalls(Msgs);

    CompId := GenChatCompletionId;

    (* Mid-turn steering: key the loop's steering drain to THIS session
       (raw X-PasClaw-Session) so a /v1/steer POST folds into the RUNNING
       turn. Empty session => steering disabled (no-op).

       Set ABOVE the stream/non-stream split, deliberately. This lived
       inside the WantsStream arm, so `stream:false` requests ran with an
       empty SteeringKey and never drained. The failure that shape
       produces is worse than "steering does not work": PushSteering
       still queues the message and answers {"ok":true,"pending":1}, so
       the caller is told it landed. The running turn ignores it, the
       entry survives on disk, and the NEXT turn -- a different question
       -- drains it and injects "[user steering received mid-turn]" into
       its system prompt. Verified end to end through the relay: a steer
       sent during a stream:false turn was absent from that turn and
       appeared in the first request of the following, unrelated one. *)
    LoopCfg.SteeringKey := ReqSession;
    LoopCfg.BackgroundDrainKey := LoopCfg.SteeringKey;   { finished background jobs fold into THIS session's next turn }
  LoopCfg.OnAsk := AskPermission;   { permissions "ask" rules go to the web UI as permission_request events }

    if WantsStream then
    begin
      { Dedicated guard for all streamed execution once headers are emitted.
        After this point we must never fall back to WriteJSON. }
      try
      { Stream path: flush SSE headers up front and hook the tool loop
        so chunks reach the client as each tool call happens. The loop
        itself still runs synchronously in this thread; the difference
        is the response body now drains incrementally instead of all
        at once at the end. }
      (* Emit SSE headers raw via the socket. AResp.WriteHeader is
         poisonous here -- it emits Content-Length: 0 alongside
         Transfer-Encoding: chunked, which is a RFC 7230 §3.3.3
         protocol violation that DigitalOcean App Platform's Envoy
         proxy (and other strict L7 proxies) reset with
         `upstream_reset_before_response_started{protocol_error}`
         before forwarding any body bytes. See EmitSSEResponseHeaders'
         long-form comment for the full story. *)
      if not EmitSSEResponseHeaders(AContext, AResp) then Exit;
      StreamStarted    := True;
      AResponseStarted := True;
      if FDebugIO then
        LogDebug('sse: headers flushed, connection still up=%s',
                 [BoolToStr(AContext.Connection.Connected, True)]);
      Streamer := TSSEStreamer.Create(AContext, CompId, ReqModel, FDebugIO);
      LoopCfg.OnToolCall   := Streamer.NoteToolCall;
      LoopCfg.OnToolResult := Streamer.NoteToolResult;
      (* The model's thinking, round by round, as pasclaw-thinking frames.
         With a thinking level the rounds stream, so it shows as it is
         written. With the default level (or off) the provider is called
         exactly as before -- not streamed -- and whatever thinking a
         response still carries is passed on once the round has answered. *)
      LoopCfg.OnThoughtDelta := Streamer.NoteThought;
      LoopCfg.ThoughtsAfterRound := (LoopCfg.Options.ThinkingLevel = '') or
                                    (LoopCfg.Options.ThinkingLevel = 'off');
      { A -- cancel-on-disconnect: abort the loop + release the session turn
        lock when the SSE client goes away, instead of running to completion
        invisibly. BeforeTurn fires at each iteration top, so this aborts before
        the NEXT model turn -- a single long-running tool call still finishes
        first (not a hard mid-tool cancel). Freed in the outer finally (mirrors
        Streamer). Append (don't replace) so any hooks set upstream survive. }
      AbortHook := TDisconnectAbortHook.Create(AContext, Streamer);
      LoopCfg.Hooks := LoopCfg.Hooks + [AbortHook];
      { every streamed turn's asks end with its stream; a client that
        draws them in the chat also gets them there }
      StreamAsker := TStreamAsker.Create(Self, Streamer,
        SameText(Trim(ARequest.RawHeaders.Values['X-PasClaw-Asks']), 'inline'));
      LoopCfg.OnAsk := StreamAsker.Ask;
      Streamer.WriteComment('connected');
      if not RunCheckpointedLoop(ReqSession, LoopCfg, Msgs, Loop) then
      begin
        if FDebugIO then LogDebug('chat/completions -> 502 (tool loop failed)');
        Streamer.WriteError('tool loop failed');
        StreamClosed := Streamer.Closed;
        Exit;
      end;
      RecordGatewayTurn(FCfg, ReqSession, SessionTitle,
                        GatewayBucketId(GW_BUCKET_V1_CHAT_COMPLETIONS, LoopCfg.Provider.GetName, ReqModel),
                        '(gateway: /v1/chat/completions ' + ReqModel + ')',
                        LoopCfg.Provider.GetName, ReqModel, Loop);
      (* The provider refused: an error, not an answer. Streamed as the
         reply's content it was indistinguishable from one -- finish_reason
         "stop", the error text as the assistant's words -- so a client
         that keeps its own history (the web UI) sent it back to the model
         as something the assistant had said. The OpenAI error frame is what
         streaming clients already recognise as a failed request. *)
      if ProviderRefused(Loop, Refusal) then
      begin
        if FDebugIO then LogDebug('chat/completions -> SSE error (provider refused): %s', [Refusal]);
        Streamer.WriteError(SanitizeStreamError(Refusal));
        StreamClosed := Streamer.Closed;
        Exit;
      end;
      if Loop.LastResp.FinishReason <> '' then
        FinishReason := Loop.LastResp.FinishReason
      else
        FinishReason := 'stop';

      (* A hook ended the turn: the client that asked for it has gone
         (TDisconnectAbortHook), or another hook said stop. The last
         response still carries the tool calls of the round before, which
         is also how a turn that ran out of steps looks -- so this is
         asked first. It was not: a turn its client left after two steps
         was logged as "tool loop hit MaxIterations=25" and finished with
         finish_reason=length, the mark of a limit stop. Nobody is told to
         raise a limit that was not reached. *)
      if Loop.StoppedByHook then
      begin
        FinishReason := 'stop';
        if AbortHook.ClientGone then
          LogInfo('chat/completions: turn ended -- client disconnected ' +
                  'after %d step(s) and %d tool call(s)',
                  [Loop.Iterations, Integer(Loop.ToolCallsDispatched)])
        else
          LogInfo('chat/completions: turn ended -- stopped by a hook ' +
                  'after %d step(s) and %d tool call(s)',
                  [Loop.Iterations, Integer(Loop.ToolCallsDispatched)]);
      end
      else if Length(Loop.LastResp.ToolCalls) > 0 then
      begin
        Loop.Content := Trim(Loop.Content);
        if Loop.Content <> '' then Loop.Content := Loop.Content + #10#10;
        Loop.Content := Loop.Content + FormatMaxIterNotice(Loop, FMaxIter,
          GatewayRaiseLimitHint, True);
        FinishReason := 'length';
        LogWarn('chat/completions: tool loop hit MaxIterations=%d (%d pending tool call(s), %d content chars)',
                [FMaxIter, Length(Loop.LastResp.ToolCalls), Length(Loop.Content)]);
      end
      else if Trim(Loop.Content) = '' then
      begin
        Loop.Content := Format('(no content returned by the model; finish_reason=%s)',
                                [FinishReason]);
        LogWarn('chat/completions: empty content with finish=%s iterations=%d',
                [FinishReason, Loop.Iterations]);
      end;

      if FDebugIO then
        LogDebug('chat/completions: tool loop done iterations=%d in=%d out=%d finish=%s content=%s',
                 [Loop.Iterations, Loop.LastResp.Usage.InputTokens,
                  Loop.LastResp.Usage.OutputTokens, FinishReason, Loop.Content]);
      if FDebugIO then LogDebug('chat/completions -> 200 SSE (final)');
      AppendVerificationNotice(Loop.Content, Loop);   { held-out checks failed: say so in the answer }
      Streamer.NoteUsage(Loop.TotalUsage, Loop.Iterations);
      Streamer.Finalize(Loop.Content, FinishReason);
      StreamClosed := Streamer.Closed;
      except
        on E: Exception do
        begin
          if StreamStarted and (not StreamClosed) and
             (Streamer <> nil) and (not Streamer.Closed) then
          begin
            try
              Streamer.WriteError('internal error: ' + SanitizeStreamError(E.Message));
              { Previously assigned StreamClosed := Streamer.Closed here;
                dropped -- `raise;` below unwinds the stack so the value
                is never read. dcc64 H2077 cleanup. }
            except
              if (AContext <> nil) and (AContext.Connection <> nil) then
                AContext.Connection.Disconnect;
            end;
          end
          else if (AContext <> nil) and (AContext.Connection <> nil) then
            AContext.Connection.Disconnect;
          raise;
        end;
      end;
      Exit;
    end;

    { The non-streaming path collects ToolView-formatted activity lines via
      OnToolCall/OnToolResult and prepends them above the model's content
      below -- so frontends that buffer the whole JSON reply see the same
      transcript the streaming path emits as visible deltas through
      TSSEStreamer. }
    ActivityCollector := TToolActivityCollector.Create;
    LoopCfg.OnToolCall   := ActivityCollector.OnToolCall;
    LoopCfg.OnToolResult := ActivityCollector.OnToolResult;

    if not RunCheckpointedLoop(ReqSession, LoopCfg, Msgs, Loop) then
    begin
      if FDebugIO then LogDebug('chat/completions -> 502 (tool loop failed)');
      WriteJSON(AResp, 502,
        '{"error":{"message":"tool loop failed","type":"server_error"}}');
      Exit;
    end;
    { The non-streaming branch needs this too. It lived only inside the
      WantsStream arm, so `stream:false` -- the main OpenAI-compatible flow
      -- updated the bucket and never wrote its named session. (Codex P1
      on #556.) }
    RecordGatewayTurn(FCfg, ReqSession, SessionTitle,
                      GatewayBucketId(GW_BUCKET_V1_CHAT_COMPLETIONS, LoopCfg.Provider.GetName, ReqModel),
                      '(gateway: /v1/chat/completions ' + ReqModel + ')',
                      LoopCfg.Provider.GetName, ReqModel, Loop);

    { The provider refused: 502 with the provider's message, as the
      streaming branch sends an error frame, rather than a 200 whose
      "answer" is the error text. }
    if ProviderRefused(Loop, Refusal) then
    begin
      if FDebugIO then LogDebug('chat/completions -> 502 (provider refused): %s', [Refusal]);
      ReplyObj := TJsonObject.Create;
      try
        RefusalObj := TJsonObject.Create;
        RefusalObj.PutStr('message', Refusal);
        RefusalObj.PutStr('type', 'provider_error');
        RefusalObj.PutInt('upstream_status', Loop.LastResp.StatusCode);
        ReplyObj.PutObject('error', RefusalObj);
        WriteJSON(AResp, 502, ReplyObj.ToJSON);
      finally
        ReplyObj.Free;
      end;
      Exit;
    end;

    if Loop.LastResp.FinishReason <> '' then
      FinishReason := Loop.LastResp.FinishReason
    else
      FinishReason := 'stop';

    { Tag cap-exhausted turns regardless of whether the model produced
      pre-tool narration. The discriminator is the presence of pending
      tool calls in the last response: RunToolLoop only exits via the
      cap when the last turn had ToolCalls (otherwise it early-returns
      cleanly). Iterations >= FMaxIter alone is ambiguous since a clean
      completion on the very last allowed turn also reports that count.

      When the cap is hit:
        - empty Content -> the cap note is the whole message
        - non-empty Content (model said "Let me check..." then called a
          tool) -> keep the partial text and append the cap note. Set
          finish_reason=length so clients don't treat a truncated tool
          loop as a completed answer. }
    if Length(Loop.LastResp.ToolCalls) > 0 then
    begin
      Loop.Content := Trim(Loop.Content);
      if Loop.Content <> '' then Loop.Content := Loop.Content + #10#10;
      Loop.Content := Loop.Content + FormatMaxIterNotice(Loop, FMaxIter,
        GatewayRaiseLimitHint, True);
      FinishReason := 'length';
      LogWarn('chat/completions: tool loop hit MaxIterations=%d (%d pending tool call(s), %d content chars)',
              [FMaxIter, Length(Loop.LastResp.ToolCalls), Length(Loop.Content)]);
    end
    else if Trim(Loop.Content) = '' then
    begin
      { Loop exited normally with no pending tool calls but the model
        produced no text. Some streaming clients can't represent that. }
      Loop.Content := Format('(no content returned by the model; finish_reason=%s)',
                              [FinishReason]);
      LogWarn('chat/completions: empty content with finish=%s iterations=%d',
              [FinishReason, Loop.Iterations]);
    end;

    if FDebugIO then
      LogDebug('chat/completions: tool loop done iterations=%d in=%d out=%d finish=%s content=%s',
               [Loop.Iterations, Loop.LastResp.Usage.InputTokens,
                Loop.LastResp.Usage.OutputTokens, FinishReason, Loop.Content]);

    Loop.Content := PrependToolActivity(ActivityCollector, Loop.Content);
    AppendVerificationNotice(Loop.Content, Loop);   { held-out checks failed: say so in the answer }

    ReplyObj := BuildOpenAICompletion(CompId, ReqModel, Loop.Content,
                                       Loop.LastResp.Usage, FinishReason);
    try
      VerObj := VerificationJSON(Loop);   { and the same object /v1/chat returns }
      if VerObj <> nil then ReplyObj.PutObject('verification', VerObj);
      { a guided turn's rule firings, gate and review, as /v1/chat gives them }
      if Loop.Guide.Active then ReplyObj.PutRaw('guide', GuideTurnStatsJSON(Loop.Guide));
      if FDebugIO then LogDebug('chat/completions -> 200 JSON: %s', [ReplyObj.ToJSON]);
      WriteJSON(AResp, 200, ReplyObj.ToJSON);
    finally
      ReplyObj.Free;
    end;
  finally
    if TurnLock <> nil then TurnLock.Leave;
    Req.Free;
    if StreamAsker <> nil then StreamAsker.Free;
    if Streamer <> nil then Streamer.Free;
    if AbortHook <> nil then AbortHook.Free;
    if ActivityCollector <> nil then ActivityCollector.Free;
  end;
end;


function GenResponseId: string;
{ Opaque Responses API id. Keep it distinct from chatcmpl-* so logs can
  distinguish which OpenAI-compatible surface handled the request. }
const
  Alphabet = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
var
  i: Integer;
begin
  Result := 'resp_';
  for i := 1 to 24 do
    Result := Result + Alphabet[1 + Random(Length(Alphabet))];
end;

{ ============= provider-signature cache (Gemini 3 thoughtSignature) =============

  PR #154 added a `provider_signature` extension field on /v1/responses
  function_call output items so PasClaw could round-trip Gemini 3+'s
  thoughtSignature across turns. That works for a PasClaw-aware client.
  Codex CLI (and any stock OpenAI-Responses client) JSON-validates input
  items and drops unknown fields -- so the signature is gone by the next
  turn, and Gemini 3 returns:

      400 Function call is missing a thought_signature in functionCall parts.

  Belt-and-suspenders: also keep a process-wide call_id -> signature map.
  Whenever PasClaw emits a function_call output item with a non-empty
  signature, remember it. When an incoming function_call input item lacks
  one but echoes a call_id we recognise, restore it before the request
  goes back to the provider.

  Bounded to PROVIDER_SIGNATURE_CACHE_MAX entries (default 1024) -- a
  long-lived /v1/responses session has maybe dozens of tool calls; 1024
  covers ~50 active conversations comfortably. Eviction is FIFO via
  TStringList ordering; we delete the oldest when capacity hits.
  Per-process, in-memory only -- restart drops the cache (consistent
  with the rest of /v1/responses, which has no durable session). }
const
  PROVIDER_SIGNATURE_CACHE_MAX = 1024;

var
  GProviderSignatureCacheLock: TCriticalSection;
  GProviderSignatureCache:     TStringList;

procedure RememberProviderSignature(const CallId, Signature: string);
var
  Idx: Integer;
begin
  if (CallId = '') or (Signature = '') then Exit;
  GProviderSignatureCacheLock.Enter;
  try
    { Codex P1 on PR #194: when the call_id is already present we
      MUST overwrite, not skip. Gemini synthesises ids like
      `gemini_call_<name>_<index>` when the original assistant
      turn didn't carry one (PasClaw.Providers.Gemini), so two
      conversations that both call the same tool first end up
      with identical call_ids. Early-exiting would keep the
      FIRST conversation's signature forever and serve it back
      to the SECOND conversation -- the next turn there replays
      a stale thought_signature and Gemini rejects it.

      Delete-then-Add (vs. updating in place via Values[]) is
      deliberate: it ALSO refreshes the FIFO eviction position,
      so a tool call that just got reused isn't the next to be
      evicted when the cap is reached. }
    Idx := GProviderSignatureCache.IndexOfName(CallId);
    if Idx >= 0 then GProviderSignatureCache.Delete(Idx);
    if GProviderSignatureCache.Count >= PROVIDER_SIGNATURE_CACHE_MAX then
      GProviderSignatureCache.Delete(0);    { FIFO eviction }
    GProviderSignatureCache.Add(CallId + '=' + Signature);
  finally
    GProviderSignatureCacheLock.Leave;
  end;
end;

function LookupProviderSignature(const CallId: string): string;
var
  Idx: Integer;
begin
  Result := '';
  if CallId = '' then Exit;
  GProviderSignatureCacheLock.Enter;
  try
    Idx := GProviderSignatureCache.IndexOfName(CallId);
    if Idx >= 0 then
      Result := GProviderSignatureCache.ValueFromIndex[Idx];
  finally
    GProviderSignatureCacheLock.Leave;
  end;
end;

function FunctionCallItemJSON(const ItemId, CallId, Name, ArgsJSON, Status,
                              Signature: string): string;
{ One ResponseOutputItem of type function_call, serialized to a JSON
  string so the SSE event helpers can paste it verbatim into their
  payloads. The Responses API schema uses two ids:

    id      - opaque item id, "fc_<random>". Identifies the item
              within the response.
    call_id - "call_<random>". The handle the client uses to match
              its function_call_output back to this call on the
              next turn.

  Many implementations use the same value for both; we use distinct
  prefixes so logs can tell them apart. status is "completed" once
  the arguments are fully serialized.

  The arguments field is a *string* (raw JSON), not a JSON object.
  That matches OpenAI's schema and means a model that emits args
  with escaped quotes round-trips correctly.

  Signature: provider-specific opaque blob the gateway must echo
  back on the next turn (Gemini 3+'s thoughtSignature). Emitted as a
  custom "provider_signature" extension; the OpenAI Responses spec
  permits unknown fields, and PasClaw's own Codex client knows to
  echo this back on the function_call_output input item. Empty
  string -> field omitted so stock /v1/responses traffic stays clean.
  Codex P1 on PR #154. }
var
  Obj: TJsonObject;
begin
  Obj := TJsonObject.Create;
  try
    Obj.PutStr('id',        ItemId);
    Obj.PutStr('type',      'function_call');
    Obj.PutStr('status',    Status);
    Obj.PutStr('call_id',   CallId);
    Obj.PutStr('name',      Name);
    Obj.PutStr('arguments', ArgsJSON);
    if Signature <> '' then
    begin
      Obj.PutStr('provider_signature', Signature);
      { Belt-and-suspenders: stock OpenAI-Responses clients (Codex
        CLI, etc.) JSON-validate input items and drop unknown
        fields, so the signature gets lost by the next turn and
        Gemini 3 rejects with "missing thought_signature".
        Cache (call_id -> signature) here so the input-parser path
        can restore it from server memory even when the client
        didn't echo it back. }
      RememberProviderSignature(CallId, Signature);
    end;
    Result := Obj.ToJSON;
  finally
    Obj.Free;
  end;
end;

function ResolveResponsesToolChoice(Req: TJsonObject): string;
var
  ToolKind: string;
  TCObj, FnObj: TJsonObject;
begin
  Result := '';
  if (Req = nil) or not Req.Has('tool_choice') then Exit;
  { Keyword string form: "auto" / "none" / "required". GetStr returns ''
    when tool_choice is an object, so this falls through to the object
    parse below for the force-a-function shapes. }
  ToolKind := LowerCase(Trim(Req.GetStr('tool_choice', '')));
  if (ToolKind = 'auto') or (ToolKind = 'none') or (ToolKind = 'required') then
    Exit(ToolKind);
  TCObj := Req.ChildObject('tool_choice');
  if TCObj = nil then Exit;
  try
    { Responses API: flat top-level name. Then fall back to the
      Chat-Completions nested function.name. }
    Result := Trim(TCObj.GetStr('name', ''));
    if Result = '' then
    begin
      FnObj := TCObj.ChildObject('function');
      if FnObj <> nil then
      try
        Result := Trim(FnObj.GetStr('name', ''));
      finally
        FnObj.Free;
      end;
    end;
  finally
    TCObj.Free;
  end;
end;

function BuildResponsesObject(const Id, Model, Status, Content: string;
                               const ToolCalls: array of TToolCall;
                               const ToolsRawJSON: string;
                               Usage: TUsageInfo): TJsonObject;
{ OpenAI Responses-compatible response object.

  Required Pydantic fields (parallel_tool_calls, tool_choice, tools,
  output) are emitted with safe defaults; missing any of them makes
  openai-python raise ValidationError on the parser, manifesting as
  a "client chokes on the response" symptom (PR #61).

  ToolCalls (Phase 2 -- PR #63) appends function_call items to
  output[] for each model tool call. Each item carries an opaque
  fc_<...> id, the model's call_id (used by the client to match its
  function_call_output on the next turn), the tool name, and the
  arguments as a *string* (raw JSON, not a parsed object -- that
  matches the Responses schema and lets escaped quotes round-trip).

  ToolsRawJSON, when non-empty, is the JSON-array string the caller
  parsed out of request.tools and we echo back in the `tools` field
  so the SDK validator sees the tools the model used. Empty string
  falls back to "[]". }
var
  OutputArr, ContentArr, AnnotationsArr: TJsonArray;
  ToolsArr: TJsonArray;
  MsgObj, TextObj, UsageObj, TextCfgObj, FormatObj: TJsonObject;
  i: Integer;
  ItemId, CallId: string;
begin
  Result := TJsonObject.Create;
  Result.PutStr('id',         Id);
  Result.PutStr('object',     'response');
  Result.PutInt('created_at', DateTimeToUnix(Now, False));
  Result.PutStr('model',      Model);
  Result.PutStr('status',     Status);

  { Required by openai-python SDK Pydantic validation. }
  Result.PutBool('parallel_tool_calls', False);
  Result.PutStr ('tool_choice',         'auto');
  if ToolsRawJSON <> '' then
    Result.PutRaw('tools', ToolsRawJSON)
  else
  begin
    ToolsArr := TJsonArray.Create;
    Result.PutArray('tools', ToolsArr);
  end;

  { Optional but emitted as explicit null/empty so older or future
    stricter SDK versions don't trip on absent keys. }
  Result.PutRaw('error',              'null');
  Result.PutRaw('incomplete_details', 'null');
  Result.PutRaw('instructions',       'null');
  Result.PutRaw('metadata',           'null');
  Result.PutRaw('temperature',        'null');
  Result.PutRaw('top_p',              'null');
  Result.PutRaw('max_output_tokens',  'null');
  Result.PutRaw('previous_response_id','null');
  Result.PutRaw('reasoning',          'null');
  Result.PutRaw('service_tier',       'null');
  Result.PutRaw('truncation',         'null');
  Result.PutRaw('user',               'null');

  TextCfgObj := TJsonObject.Create;
  FormatObj  := TJsonObject.Create;
  FormatObj.PutStr('type', 'text');
  TextCfgObj.PutObject('format', FormatObj);
  Result.PutObject('text', TextCfgObj);

  OutputArr := TJsonArray.Create;
  if Content <> '' then
  begin
    MsgObj := TJsonObject.Create;
    MsgObj.PutStr('id',     'msg_' + Copy(Id, 6, MaxInt));
    MsgObj.PutStr('type',   'message');
    MsgObj.PutStr('status', Status);
    MsgObj.PutStr('role',   'assistant');

    TextObj := TJsonObject.Create;
    TextObj.PutStr('type', 'output_text');
    TextObj.PutStr('text', Content);
    AnnotationsArr := TJsonArray.Create;
    TextObj.PutArray('annotations', AnnotationsArr);

    ContentArr := TJsonArray.Create;
    ContentArr.AddObject(TextObj);
    MsgObj.PutArray('content', ContentArr);
    OutputArr.AddObject(MsgObj);
  end;
  for i := 0 to High(ToolCalls) do
  begin
    if ToolCalls[i].Func.Name = '' then Continue;
    ItemId := 'fc_' + Copy(Id, 6, MaxInt) + '_' + IntToStr(i);
    if Trim(ToolCalls[i].Id) <> '' then
      CallId := ToolCalls[i].Id
    else
      CallId := 'call_' + Copy(Id, 6, MaxInt) + '_' + IntToStr(i);
    OutputArr.AddRaw(FunctionCallItemJSON(ItemId, CallId,
                                           ToolCalls[i].Func.Name,
                                           ToolCalls[i].Func.Arguments,
                                           'completed',
                                           ToolCalls[i].ProviderSignature));
  end;
  Result.PutArray('output', OutputArr);

  UsageObj := TJsonObject.Create;
  UsageObj.PutInt('input_tokens',  Usage.InputTokens);
  UsageObj.PutInt('output_tokens', Usage.OutputTokens);
  UsageObj.PutInt('total_tokens',  Usage.InputTokens + Usage.OutputTokens);
  Result.PutObject('usage', UsageObj);
end;

function EmitResponsesEvent(Streamer: TSSEStreamer;
                            const EventType, Payload: string): Boolean;
{ Writes one Responses-API SSE event to the wire:

    event: <event_type>\n
    data: <json>\n
    \n

  Returns False if the streamer's underlying connection is already
  closed -- callers can short-circuit further emission when the
  client disconnected mid-stream. }
var
  Frame: string;
begin
  Result := False;
  if (Streamer = nil) or Streamer.Closed then Exit;
  Frame := 'event: ' + EventType + #10 +
           'data: '  + Payload    + #10 + #10;
  Streamer.WriteRaw(Frame);
  Result := True;
end;

{ Module-level Responses streaming event helpers. All take a Seq
  parameter (per openai-python validators, sequence_number is
  required on every event and must increase monotonically); the
  Output_index parameter on item-scoped events tracks which item
  the event belongs to. Text events also carry an empty logprobs:
  []. Both EmitResponsesStream (whole-text-as-one-delta) and
  StreamResponsesViaProvider (true partial streaming via
  ChatStream) build their events from the same helpers. }

function ResCreatedEvt(Seq: Integer; const ResponseJSON: string): string;
begin
  Result := Format(
    '{"type":"response.created","sequence_number":%d,"response":%s}',
    [Seq, ResponseJSON]);
end;

function ResInProgressEvt(Seq: Integer; const ResponseJSON: string): string;
begin
  Result := Format(
    '{"type":"response.in_progress","sequence_number":%d,"response":%s}',
    [Seq, ResponseJSON]);
end;

function ResCompletedEvt(Seq: Integer; const ResponseJSON: string): string;
begin
  Result := Format(
    '{"type":"response.completed","sequence_number":%d,"response":%s}',
    [Seq, ResponseJSON]);
end;

function ResFailedEvt(Seq: Integer; const ResponseJSON: string): string;
{ Terminal SSE event for the failure path. Streaming clients (the
  OpenAI Python SDK, Codex CLI) treat response.completed as success
  even if the response object's status is "failed", so they need a
  distinct event to surface provider exceptions raised after the
  headers were already sent. }
begin
  Result := Format(
    '{"type":"response.failed","sequence_number":%d,"response":%s}',
    [Seq, ResponseJSON]);
end;

function ResItemAddedEvt(Seq, OutputIdx: Integer;
                         const ItemInProgressJSON: string): string;
begin
  Result := Format(
    '{"type":"response.output_item.added","sequence_number":%d,' +
    '"output_index":%d,"item":%s}',
    [Seq, OutputIdx, ItemInProgressJSON]);
end;

function ResContentPartAddedEvt(Seq, OutputIdx: Integer;
                                const ItemId, PartJSON_: string): string;
begin
  Result := Format(
    '{"type":"response.content_part.added","sequence_number":%d,' +
    '"item_id":%s,"output_index":%d,"content_index":0,"part":%s}',
    [Seq, '"' + JsonEscape(ItemId) + '"', OutputIdx, PartJSON_]);
end;

function ResTextDeltaEvt(Seq, OutputIdx: Integer;
                         const ItemId, Delta: string): string;
begin
  Result := Format(
    '{"type":"response.output_text.delta","sequence_number":%d,' +
    '"item_id":%s,"output_index":%d,"content_index":0,' +
    '"delta":%s,"logprobs":[]}',
    [Seq,
     '"' + JsonEscape(ItemId) + '"',
     OutputIdx,
     '"' + JsonEscape(Delta) + '"']);
end;

function ResTextDoneEvt(Seq, OutputIdx: Integer;
                        const ItemId, Text: string): string;
begin
  Result := Format(
    '{"type":"response.output_text.done","sequence_number":%d,' +
    '"item_id":%s,"output_index":%d,"content_index":0,' +
    '"text":%s,"logprobs":[]}',
    [Seq,
     '"' + JsonEscape(ItemId) + '"',
     OutputIdx,
     '"' + JsonEscape(Text) + '"']);
end;

function ResContentPartDoneEvt(Seq, OutputIdx: Integer;
                                const ItemId, PartJSON_: string): string;
begin
  Result := Format(
    '{"type":"response.content_part.done","sequence_number":%d,' +
    '"item_id":%s,"output_index":%d,"content_index":0,"part":%s}',
    [Seq, '"' + JsonEscape(ItemId) + '"', OutputIdx, PartJSON_]);
end;

function ResItemDoneEvt(Seq, OutputIdx: Integer;
                        const ItemFinalJSON: string): string;
begin
  Result := Format(
    '{"type":"response.output_item.done","sequence_number":%d,' +
    '"output_index":%d,"item":%s}',
    [Seq, OutputIdx, ItemFinalJSON]);
end;

function ResFunctionCallArgsDeltaEvt(Seq, OutputIdx: Integer;
                                      const ItemId, Delta: string): string;
begin
  Result := Format(
    '{"type":"response.function_call_arguments.delta",' +
    '"sequence_number":%d,"item_id":%s,"output_index":%d,"delta":%s}',
    [Seq,
     '"' + JsonEscape(ItemId) + '"',
     OutputIdx,
     '"' + JsonEscape(Delta) + '"']);
end;

function ResFunctionCallArgsDoneEvt(Seq, OutputIdx: Integer;
                                     const ItemId, ArgsStr: string): string;
begin
  Result := Format(
    '{"type":"response.function_call_arguments.done",' +
    '"sequence_number":%d,"item_id":%s,"output_index":%d,"arguments":%s}',
    [Seq,
     '"' + JsonEscape(ItemId) + '"',
     OutputIdx,
     '"' + JsonEscape(ArgsStr) + '"']);
end;

procedure EmitResponsesStream(AContext: TIdContext;
                              AResp: TIdHTTPResponseInfo;
                              var AResponseStarted: Boolean;
                              const RespId, Model, Content: string;
                              const ToolCalls: array of TToolCall;
                              const ToolsRawJSON: string;
                              Usage: TUsageInfo;
                              DebugIO: Boolean);
(* Streaming for /v1/responses. Emits the Responses-API SSE event
   sequence so streaming clients (Codex CLI, openai-python streaming
   call, etc.) receive a parseable event stream.

   Event order (omitting text events when Content is empty, and
   adding one function_call sub-sequence per tool call):

     response.created                            { in_progress, empty output }
     response.in_progress
     [ message sub-sequence -- only if Content <> '' ]
       response.output_item.added                { message item }
       response.content_part.added               { output_text part }
       response.output_text.delta                { full text, one delta }
       response.output_text.done
       response.content_part.done
       response.output_item.done                 { message item completed }
     [ for each tool call -- Phase 2 tool passthrough ]
       response.output_item.added                { function_call item, args="" }
       response.function_call_arguments.delta    { full args, one delta }
       response.function_call_arguments.done
       response.output_item.done                 { function_call item completed }
     response.completed                          { full output, usage }

   output_index increases per item; message (when present) is 0
   and function_calls follow. Each function_call gets a unique
   fc_<...> item id; call_id is the model's TToolCall.Id which
   the client uses to match its function_call_output back on the
   next turn.

   Single-delta caveat from Phase A still applies: text and args
   come out as one chunk each because the tool loop / single-shot
   provider call here is synchronous. Real partial streaming will
   land in a follow-up that hooks the provider's OnChunk
   callback. *)
var
  Streamer: TSSEStreamer;
  CreatedObj, CompletedObj, ItemObj, PartObj, MsgItemObj: TJsonObject;
  CreatedJSON, CompletedJSON: string;
  ItemJSON, EmptyItemJSON, PartJSON, EmptyPartJSON: string;
  MsgItemId: string;
  EmptyUsage: TUsageInfo;
  ContentArr: TJsonArray;
  Seq, MsgOutputIdx, NextOutputIdx, TcIdx: Integer;
  FcItemId, FcCallId, FcArgs, FcEmptyJSON, FcCompletedJSON: string;
  NoToolCalls: array of TToolCall;

  { Every Responses streaming event the openai-python validators
    accept carries a monotonically-increasing `sequence_number`.
    Text events additionally require empty `logprobs: []` when no
    logprob data is available. Omitting either makes the SDK raise
    ValidationError on the first event that lands. Helpers take
    Seq as the first arg so the caller bumps a single local
    counter on every emit. }

begin
  MsgItemId := 'msg_' + Copy(RespId, 6, MaxInt);

  EmptyUsage.InputTokens  := 0;
  EmptyUsage.OutputTokens := 0;

  { Streaming-friendly response.created carries the in_progress
    shape with empty output / empty tool_calls / zero usage. The
    completed object below carries the real output array and the
    request's echoed tools. }
  SetLength(NoToolCalls, 0);
  CreatedObj := BuildResponsesObject(RespId, Model, 'in_progress', '',
                                      NoToolCalls, ToolsRawJSON, EmptyUsage);
  try
    CreatedJSON := CreatedObj.ToJSON;
  finally
    CreatedObj.Free;
  end;

  { Message-item shapes for the (optional) message sub-sequence.
    Empty vs. completed differ only by content array contents and
    status. ContentPart events use the same item_id. }
  MsgItemObj := TJsonObject.Create;
  MsgItemObj.PutStr('id',     MsgItemId);
  MsgItemObj.PutStr('type',   'message');
  MsgItemObj.PutStr('status', 'in_progress');
  MsgItemObj.PutStr('role',   'assistant');
  ContentArr := TJsonArray.Create;
  MsgItemObj.PutArray('content', ContentArr);
  try
    EmptyItemJSON := MsgItemObj.ToJSON;
  finally
    MsgItemObj.Free;
  end;

  PartObj := TJsonObject.Create;
  PartObj.PutStr('type', 'output_text');
  PartObj.PutStr('text', '');
  ContentArr := TJsonArray.Create;
  PartObj.PutArray('annotations', ContentArr);
  try
    EmptyPartJSON := PartObj.ToJSON;
  finally
    PartObj.Free;
  end;

  PartObj := TJsonObject.Create;
  PartObj.PutStr('type', 'output_text');
  PartObj.PutStr('text', Content);
  ContentArr := TJsonArray.Create;
  PartObj.PutArray('annotations', ContentArr);
  try
    PartJSON := PartObj.ToJSON;
  finally
    PartObj.Free;
  end;

  ItemObj := TJsonObject.Create;
  ItemObj.PutStr('id',     MsgItemId);
  ItemObj.PutStr('type',   'message');
  ItemObj.PutStr('status', 'completed');
  ItemObj.PutStr('role',   'assistant');
  ContentArr := TJsonArray.Create;
  ContentArr.AddRaw(PartJSON);
  ItemObj.PutArray('content', ContentArr);
  try
    ItemJSON := ItemObj.ToJSON;
  finally
    ItemObj.Free;
  end;

  CompletedObj := BuildResponsesObject(RespId, Model, 'completed', Content,
                                        ToolCalls, ToolsRawJSON, Usage);
  try
    CompletedJSON := CompletedObj.ToJSON;
  finally
    CompletedObj.Free;
  end;

  { Headers: same shape as the chat-completions SSE setup. }
  (* Same RFC-7230-compliant raw header emit as HandleChatCompletions
     -- AResp.WriteHeader emits Content-Length: 0 alongside chunked
     transfer encoding, which strict L7 proxies reject. *)
  if not EmitSSEResponseHeaders(AContext, AResp) then Exit;
  AResponseStarted := True;

  Streamer := TSSEStreamer.Create(AContext, RespId, Model, DebugIO);
  try
    if DebugIO then LogDebug('responses sse: %d bytes content, %d tool call(s), item_id=%s',
                              [Length(Content), Length(ToolCalls), MsgItemId]);
    Seq := 0;
    NextOutputIdx := 0;

    EmitResponsesEvent(Streamer, 'response.created',
      ResCreatedEvt(Seq, CreatedJSON)); Inc(Seq);
    EmitResponsesEvent(Streamer, 'response.in_progress',
      ResInProgressEvt(Seq, CreatedJSON)); Inc(Seq);

    if Content <> '' then
    begin
      MsgOutputIdx := NextOutputIdx; Inc(NextOutputIdx);
      EmitResponsesEvent(Streamer, 'response.output_item.added',
        ResItemAddedEvt(Seq, MsgOutputIdx, EmptyItemJSON)); Inc(Seq);
      EmitResponsesEvent(Streamer, 'response.content_part.added',
        ResContentPartAddedEvt(Seq, MsgOutputIdx, MsgItemId, EmptyPartJSON)); Inc(Seq);
      EmitResponsesEvent(Streamer, 'response.output_text.delta',
        ResTextDeltaEvt(Seq, MsgOutputIdx, MsgItemId, Content)); Inc(Seq);
      EmitResponsesEvent(Streamer, 'response.output_text.done',
        ResTextDoneEvt(Seq, MsgOutputIdx, MsgItemId, Content)); Inc(Seq);
      EmitResponsesEvent(Streamer, 'response.content_part.done',
        ResContentPartDoneEvt(Seq, MsgOutputIdx, MsgItemId, PartJSON)); Inc(Seq);
      EmitResponsesEvent(Streamer, 'response.output_item.done',
        ResItemDoneEvt(Seq, MsgOutputIdx, ItemJSON)); Inc(Seq);
    end;

    for TcIdx := 0 to High(ToolCalls) do
    begin
      if ToolCalls[TcIdx].Func.Name = '' then Continue;
      FcItemId := 'fc_' + Copy(RespId, 6, MaxInt) + '_' + IntToStr(TcIdx);
      if Trim(ToolCalls[TcIdx].Id) <> '' then
        FcCallId := ToolCalls[TcIdx].Id
      else
        FcCallId := 'call_' + Copy(RespId, 6, MaxInt) + '_' + IntToStr(TcIdx);
      FcArgs := ToolCalls[TcIdx].Func.Arguments;
      if FcArgs = '' then FcArgs := '{}';

      FcEmptyJSON     := FunctionCallItemJSON(FcItemId, FcCallId,
                                              ToolCalls[TcIdx].Func.Name,
                                              '', 'in_progress',
                                              ToolCalls[TcIdx].ProviderSignature);
      FcCompletedJSON := FunctionCallItemJSON(FcItemId, FcCallId,
                                              ToolCalls[TcIdx].Func.Name,
                                              FcArgs, 'completed',
                                              ToolCalls[TcIdx].ProviderSignature);

      EmitResponsesEvent(Streamer, 'response.output_item.added',
        ResItemAddedEvt(Seq, NextOutputIdx, FcEmptyJSON)); Inc(Seq);
      EmitResponsesEvent(Streamer, 'response.function_call_arguments.delta',
        ResFunctionCallArgsDeltaEvt(Seq, NextOutputIdx, FcItemId, FcArgs)); Inc(Seq);
      EmitResponsesEvent(Streamer, 'response.function_call_arguments.done',
        ResFunctionCallArgsDoneEvt(Seq, NextOutputIdx, FcItemId, FcArgs)); Inc(Seq);
      EmitResponsesEvent(Streamer, 'response.output_item.done',
        ResItemDoneEvt(Seq, NextOutputIdx, FcCompletedJSON)); Inc(Seq);
      Inc(NextOutputIdx);
    end;

    EmitResponsesEvent(Streamer, 'response.completed',
      ResCompletedEvt(Seq, CompletedJSON));
    Streamer.CloseStream;
  finally
    Streamer.Free;
  end;
end;

type
  { State carried between the streaming-loop body and the OnChunk
    callback that the provider invokes on every text fragment. The
    provider's TStreamCallback is `procedure(...) of object`, so we
    need a class to bind the state. One instance per request. }
  TResponsesStreamState = class
  public
    Streamer:        TSSEStreamer;
    MsgItemId:       string;
    Seq:             Integer;
    MsgOutputIdx:    Integer;
    NextOutputIdx:   Integer;
    TextStarted:     Boolean;
    TextAccumulated: string;
    EmptyItemJSON:   string;
    EmptyPartJSON:   string;
    DebugIO:         Boolean;
    procedure OnChunk(const C: TStreamChunk);
  end;

procedure TResponsesStreamState.OnChunk(const C: TStreamChunk);
{ Provider-side OnChunk. Each 'text' chunk is one or more characters
  the model just produced; emit a response.output_text.delta for it.
  The first text chunk also has to open the message sub-sequence
  (output_item.added + content_part.added) because we don't know
  in advance whether the response will have any text at all -- some
  function-call-only turns produce zero text. Tool-call deltas
  are not emitted here; the provider returns the final TToolCall
  list in its TLLMResponse and the calling function handles those
  in the function_call sub-sequence after ChatStream returns. }
var
  Frame: string;
begin
  if (Streamer = nil) or Streamer.Closed then Exit;
  if C.Kind <> 'text' then Exit;
  if C.Text = '' then Exit;

  if not TextStarted then
  begin
    TextStarted := True;
    MsgOutputIdx := NextOutputIdx;
    Inc(NextOutputIdx);

    Frame := ResItemAddedEvt(Seq, MsgOutputIdx, EmptyItemJSON);
    EmitResponsesEvent(Streamer, 'response.output_item.added', Frame);
    Inc(Seq);

    Frame := ResContentPartAddedEvt(Seq, MsgOutputIdx, MsgItemId, EmptyPartJSON);
    EmitResponsesEvent(Streamer, 'response.content_part.added', Frame);
    Inc(Seq);
  end;

  TextAccumulated := TextAccumulated + C.Text;
  Frame := ResTextDeltaEvt(Seq, MsgOutputIdx, MsgItemId, C.Text);
  EmitResponsesEvent(Streamer, 'response.output_text.delta', Frame);
  Inc(Seq);
end;

procedure StreamResponsesViaProvider(AContext: TIdContext;
                                      AResp: TIdHTTPResponseInfo;
                                      var AResponseStarted: Boolean;
                                      Provider: ILLMProvider;
                                      const RespId, Model: string;
                                      const Msgs: array of TMessage;
                                      const ToolDefs: array of TToolDefinition;
                                      const Opts: TChatOptions;
                                      const ToolsRawJSON: string;
                                      DebugIO: Boolean;
                                      const Reliability: TStreamReliabilityConfig;
                                      out OutUsage: TUsageInfo;
                                      out OutToolCallCount: Integer);
(* Real partial-streaming variant of EmitResponsesStream for the
   passthrough path. Calls Provider.ChatStream so text deltas reach
   the client as the model produces them, then emits the
   function_call sub-sequence for any tool calls the response
   carried.

   The non-passthrough (RunToolLoop) path stays on the
   single-delta EmitResponsesStream -- RunToolLoop is synchronous
   so its text is only available as a whole at the end, and there
   is no incremental data to forward.

   OutUsage / OutToolCallCount surface the totals back to the
   caller so it can hand them to AccumulateGatewayStatsRaw for the
   /v1/stats bucket -- Codex P2 on PR #204. Both are initialised
   to zero up front, so callers always get safe defaults even on
   the ChatStream error path. *)
var
  CreatedObj, CompletedObj, MsgItemObj, PartObj, FinalItemObj,
  ErrObj: TJsonObject;
  ContentArr: TJsonArray;
  State: TResponsesStreamState;
  CreatedJSON, CompletedJSON, FinalPartJSON, FinalItemJSON,
  StreamErr: string;
  EmptyUsage: TUsageInfo;
  NoToolCalls: array of TToolCall;
  Resp: TLLMResponse;
  i: Integer;
  FcItemId, FcCallId, FcArgs, FcEmptyJSON, FcCompletedJSON: string;
  FakeChunk: TStreamChunk;
  Failed: Boolean;
begin
  EmptyUsage.InputTokens  := 0;
  EmptyUsage.OutputTokens := 0;
  SetLength(NoToolCalls, 0);

  CreatedObj := BuildResponsesObject(RespId, Model, 'in_progress', '',
                                      NoToolCalls, ToolsRawJSON, EmptyUsage);
  try
    CreatedJSON := CreatedObj.ToJSON;
  finally
    CreatedObj.Free;
  end;

  { Initialise the out-params to safe zero defaults so callers can
    always rely on them, even on the ChatStream-raised error path
    where Resp.Usage may be left unset before the catch handler
    runs. AccumulateGatewayStatsRaw against zero is a no-op other
    than bumping Turns, which is acceptable for a failed call. }
  OutUsage         := Default(TUsageInfo);
  OutToolCallCount := 0;

  { Item / part JSON for the lazy message-sub-sequence open. The
    OnChunk callback uses these when the first text chunk arrives. }
  State := TResponsesStreamState.Create;
  try
    State.MsgItemId       := 'msg_' + Copy(RespId, 6, MaxInt);
    State.DebugIO         := DebugIO;
    State.TextStarted     := False;
    State.TextAccumulated := '';
    State.Seq             := 0;
    State.NextOutputIdx   := 0;

    MsgItemObj := TJsonObject.Create;
    MsgItemObj.PutStr('id',     State.MsgItemId);
    MsgItemObj.PutStr('type',   'message');
    MsgItemObj.PutStr('status', 'in_progress');
    MsgItemObj.PutStr('role',   'assistant');
    ContentArr := TJsonArray.Create;
    MsgItemObj.PutArray('content', ContentArr);
    try
      State.EmptyItemJSON := MsgItemObj.ToJSON;
    finally
      MsgItemObj.Free;
    end;

    PartObj := TJsonObject.Create;
    PartObj.PutStr('type', 'output_text');
    PartObj.PutStr('text', '');
    ContentArr := TJsonArray.Create;
    PartObj.PutArray('annotations', ContentArr);
    try
      State.EmptyPartJSON := PartObj.ToJSON;
    finally
      PartObj.Free;
    end;

    (* Same RFC-7230-compliant raw header emit as HandleChatCompletions
       -- AResp.WriteHeader emits Content-Length: 0 alongside chunked
       transfer encoding, which strict L7 proxies reject. *)
    if not EmitSSEResponseHeaders(AContext, AResp) then Exit;
    AResponseStarted := True;

    State.Streamer := TSSEStreamer.Create(AContext, RespId, Model, DebugIO);
    try
      EmitResponsesEvent(State.Streamer, 'response.created',
        ResCreatedEvt(State.Seq, CreatedJSON)); Inc(State.Seq);
      EmitResponsesEvent(State.Streamer, 'response.in_progress',
        ResInProgressEvt(State.Seq, CreatedJSON)); Inc(State.Seq);

      StreamErr := '';
      Failed    := False;
      try
        { ChatStreamWithReliability wraps Provider.ChatStream with an
          idle-timeout watcher (returns synthetic empty response with
          FinishReason='timeout' if no chunks arrive within the
          configured window) and empty-turn retry (only when the
          stream emitted zero chunks AND landed on the empty shape).
          With both knobs zero the wrapper degrades to a direct
          Provider.ChatStream call. }
        Resp := ChatStreamWithReliability(Provider, Msgs, ToolDefs,
                                           Model, Opts, State.OnChunk,
                                           Reliability);
      except
        on E: Exception do
        begin
          LogWarn('responses: ChatStream raised: %s', [E.Message]);
          { The whole record: Resp was never assigned, and its cache
            counters go to the stats bucket below with the rest. }
          Resp := Default(TLLMResponse);
          Resp.FinishReason := 'error';
          StreamErr := 'provider ChatStream raised: ' + E.Message;
          Failed    := True;
        end;
      end;
      if (not Failed) and (Resp.FinishReason = 'error') then
      begin
        Failed := True;
        if StreamErr = '' then
        begin
          if Resp.Content <> '' then
            StreamErr := Resp.Content
          else
            StreamErr := 'provider returned finish_reason=error';
        end;
      end;
      { Idle-timeout from the reliability wrapper surfaces as
        FinishReason='timeout'. Map to the response.failed code
        path so the client gets a clean 502-style error instead of
        a half-streamed response that silently never finishes. }
      if (not Failed) and (Resp.FinishReason = 'timeout') then
      begin
        Failed := True;
        if StreamErr = '' then
          StreamErr := 'upstream stream idle-timeout';
      end;

      { Surface the totals to the caller's out-params. Whether the
        call succeeded or failed, the catch-handler above leaves
        Resp populated with sensible zeros, so an error-path
        accumulate is a near-no-op (just bumps Turns). Done here
        rather than only on the success path so the bucket sees
        the existence of the call even if it failed. }
      OutUsage         := Resp.Usage;
      OutToolCallCount := Length(Resp.ToolCalls);

      { Providers that don't actually stream (e.g., the
        OpenAI-compat ChatStream that just delegates to Chat) will
        return the full text via Resp.Content with no OnChunk
        invocations. Feed it through OnChunk so the event sequence
        is the same shape regardless of provider streaming
        support. Skip on the failure path -- Resp.Content carries the
        provider error string, not a real assistant turn, so it
        belongs in the response.failed error.message instead of being
        streamed back as fake text deltas. }
      if (not Failed) and (not State.TextStarted) and (Resp.Content <> '') then
      begin
        FakeChunk.Kind := 'text';
        FakeChunk.Text := Resp.Content;
        State.OnChunk(FakeChunk);
      end;

      if State.TextStarted then
      begin
        FinalPartJSON :=
          Format('{"type":"output_text","text":%s,"annotations":[]}',
                 ['"' + JsonEscape(State.TextAccumulated) + '"']);
        EmitResponsesEvent(State.Streamer, 'response.output_text.done',
          ResTextDoneEvt(State.Seq, State.MsgOutputIdx, State.MsgItemId,
                          State.TextAccumulated)); Inc(State.Seq);
        EmitResponsesEvent(State.Streamer, 'response.content_part.done',
          ResContentPartDoneEvt(State.Seq, State.MsgOutputIdx, State.MsgItemId,
                                 FinalPartJSON)); Inc(State.Seq);

        FinalItemObj := TJsonObject.Create;
        FinalItemObj.PutStr('id',     State.MsgItemId);
        FinalItemObj.PutStr('type',   'message');
        FinalItemObj.PutStr('status', 'completed');
        FinalItemObj.PutStr('role',   'assistant');
        ContentArr := TJsonArray.Create;
        ContentArr.AddRaw(FinalPartJSON);
        FinalItemObj.PutArray('content', ContentArr);
        try
          FinalItemJSON := FinalItemObj.ToJSON;
        finally
          FinalItemObj.Free;
        end;
        EmitResponsesEvent(State.Streamer, 'response.output_item.done',
          ResItemDoneEvt(State.Seq, State.MsgOutputIdx, FinalItemJSON)); Inc(State.Seq);
      end;

      for i := 0 to High(Resp.ToolCalls) do
      begin
        if Resp.ToolCalls[i].Func.Name = '' then Continue;
        FcItemId := 'fc_' + Copy(RespId, 6, MaxInt) + '_' + IntToStr(i);
        if Trim(Resp.ToolCalls[i].Id) <> '' then
          FcCallId := Resp.ToolCalls[i].Id
        else
          FcCallId := 'call_' + Copy(RespId, 6, MaxInt) + '_' + IntToStr(i);
        FcArgs := Resp.ToolCalls[i].Func.Arguments;
        if FcArgs = '' then FcArgs := '{}';

        FcEmptyJSON     := FunctionCallItemJSON(FcItemId, FcCallId,
                                                Resp.ToolCalls[i].Func.Name,
                                                '', 'in_progress',
                                                Resp.ToolCalls[i].ProviderSignature);
        FcCompletedJSON := FunctionCallItemJSON(FcItemId, FcCallId,
                                                Resp.ToolCalls[i].Func.Name,
                                                FcArgs, 'completed',
                                                Resp.ToolCalls[i].ProviderSignature);

        EmitResponsesEvent(State.Streamer, 'response.output_item.added',
          ResItemAddedEvt(State.Seq, State.NextOutputIdx, FcEmptyJSON)); Inc(State.Seq);
        EmitResponsesEvent(State.Streamer, 'response.function_call_arguments.delta',
          ResFunctionCallArgsDeltaEvt(State.Seq, State.NextOutputIdx, FcItemId, FcArgs)); Inc(State.Seq);
        EmitResponsesEvent(State.Streamer, 'response.function_call_arguments.done',
          ResFunctionCallArgsDoneEvt(State.Seq, State.NextOutputIdx, FcItemId, FcArgs)); Inc(State.Seq);
        EmitResponsesEvent(State.Streamer, 'response.output_item.done',
          ResItemDoneEvt(State.Seq, State.NextOutputIdx, FcCompletedJSON)); Inc(State.Seq);
        Inc(State.NextOutputIdx);
      end;

      if Failed then
      begin
        CompletedObj := BuildResponsesObject(RespId, Model, 'failed',
                                              State.TextAccumulated,
                                              Resp.ToolCalls, ToolsRawJSON,
                                              Resp.Usage);
        try
          ErrObj := TJsonObject.Create;
          ErrObj.PutStr('code',    'server_error');
          ErrObj.PutStr('message', StreamErr);
          CompletedObj.PutObject('error', ErrObj);
          CompletedJSON := CompletedObj.ToJSON;
        finally
          CompletedObj.Free;
        end;
        EmitResponsesEvent(State.Streamer, 'response.failed',
          ResFailedEvt(State.Seq, CompletedJSON));
      end
      else
      begin
        CompletedObj := BuildResponsesObject(RespId, Model, 'completed',
                                              State.TextAccumulated,
                                              Resp.ToolCalls, ToolsRawJSON,
                                              Resp.Usage);
        try
          CompletedJSON := CompletedObj.ToJSON;
        finally
          CompletedObj.Free;
        end;
        EmitResponsesEvent(State.Streamer, 'response.completed',
          ResCompletedEvt(State.Seq, CompletedJSON));
      end;
      State.Streamer.CloseStream;
    finally
      State.Streamer.Free;
    end;
  finally
    State.Free;
  end;
end;

procedure TGatewayServer.HandleResponses(AContext: TIdContext;
                                          ARequest: TIdHTTPRequestInfo;
                                          AResp: TIdHTTPResponseInfo;
                                          out AWasStreamingRequest: Boolean;
                                          out AResponseStarted: Boolean);
(* OpenAI Responses API compatibility. Accepts the request shape used by
   modern OpenAI clients and KAI: model, input (string or array of
   role/content messages), stream, temperature, and max_output_tokens. The
   request is translated into the same TMessageArray/TToolLoopConfig path as
   /v1/chat/completions. Responses streaming has a different event protocol,
   so this endpoint deliberately returns an OpenAI-shaped unsupported-streaming
   error instead of pretending chat-completion chunks are Responses events. *)
var
  Body, ReqModel, InputText, FinishReason, RespId, ItemType: string;
  Bytes: TBytes;
  Req, InputObj, ReplyObj, ErrObj, ToolObj, VerObj: TJsonObject;
  RanLoop: Boolean;   { the internal tool loop ran, so Loop holds a result }
  InputArr, ToolsArrIn: TJsonArray;
  Msgs: TMessageArray;
  i, MsgCount, j: Integer;
  WantsStream, HasFunctionTools: Boolean;
  Loop: TToolLoopResult;
  LoopCfg: TToolLoopConfig;
  RawTemp: Double;
  ToolDefs: TToolDefinitionArray;
  ToolsRawJSON: string;
  PassthroughResp: TLLMResponse;
  PassthroughOpts: TChatOptions;
  OutContent: string;
  OutToolCalls: array of TToolCall;
  OutUsage: TUsageInfo;
  StreamToolCallCount: Integer;   { populated by StreamResponsesViaProvider
                                    out-param; we don't carry the streamed
                                    ToolCalls array out (deltas already
                                    shipped to client), just the count for
                                    the bucket-stats accumulation. }
  ParamsObj: TJsonObject;
  ParamsRaw, ToolKind, ToolDisplayName: string;
  EmptyToolCalls: array of TToolCall;
  FcCallIdVal, FcSignatureVal: string;
  Prim: ILLMProvider;   { live-provider snapshot for this request (hot-swap safe) }
  FB: TLLMProviderArray;
  FBModels: TStringArray;
  SnapModel: string;
  InputImgs: TMessageImageArray;
  ImgCount: Integer;    { pictures read so far: the cap is per request }
  ImgErr: string;
  OneImg: TMessageImage;

  procedure AppendMessage(Role: TMsgRole; const Content: string);
  begin
    if Trim(Content) = '' then Exit;
    SetLength(Msgs, MsgCount + 1);
    Msgs[MsgCount] := MakeMessage(Role, Content);
    Inc(MsgCount);
  end;

  { A message with the pictures its parts carried: kept when it has
    either text or pictures. }
  procedure AppendMessageImages(Role: TMsgRole; const Content: string;
                                const Images: TMessageImageArray);
  begin
    if (Trim(Content) = '') and (Length(Images) = 0) then Exit;
    SetLength(Msgs, MsgCount + 1);
    Msgs[MsgCount] := MakeMessage(Role, Content);
    Msgs[MsgCount].Images := Images;
    Inc(MsgCount);
  end;

  procedure AppendAssistantToolCall(const CallId, Name, ArgumentsJSON,
                                    Signature: string);
  { Codex (and any Responses-API client doing multi-turn tool use)
    sends previous-turn function_call items as separate input items
    with no parent message. The Chat-Completions-style providers we
    use expect each assistant turn to carry an embedded tool_calls
    array. When the client emits parallel calls in one turn (multiple
    consecutive function_call items before any function_call_output),
    coalesce them into a single assistant message so the request
    body keeps the original turn boundaries: Anthropic in particular
    rejects request shapes where a tool_use block appears in a turn
    whose preceding turn already produced tool_use blocks without
    intervening tool_result blocks. Matching with the corresponding
    function_call_output is still by call_id regardless of grouping.

    Signature: the provider_signature extension we emit when shipping
    function_call items downstream. Codex (or any PasClaw-aware
    client) echoes it back on the input function_call item so this
    side can stuff it back onto the TToolCall -- required for Gemini
    3+ thoughtSignature round-trips through /v1/responses. Codex P1
    on PR #154. }
  var
    Tc: TToolCall;
    Last: Integer;
  begin
    Tc.Id   := CallId;
    Tc.Kind := 'function';
    Tc.Func.Name      := Name;
    Tc.Func.Arguments := ArgumentsJSON;
    Tc.ProviderSignature := Signature;

    if (MsgCount > 0)
       and (Msgs[MsgCount - 1].Role = mrAssistant)
       and (Msgs[MsgCount - 1].Content = '')
       and (Length(Msgs[MsgCount - 1].ToolCalls) > 0) then
    begin
      Last := Length(Msgs[MsgCount - 1].ToolCalls);
      SetLength(Msgs[MsgCount - 1].ToolCalls, Last + 1);
      Msgs[MsgCount - 1].ToolCalls[Last] := Tc;
      Exit;
    end;

    SetLength(Msgs, MsgCount + 1);
    Msgs[MsgCount].Role       := mrAssistant;
    Msgs[MsgCount].Content    := '';
    Msgs[MsgCount].Name       := '';
    Msgs[MsgCount].ToolCallId := '';
    SetLength(Msgs[MsgCount].ToolCalls, 1);
    Msgs[MsgCount].ToolCalls[0] := Tc;
    Inc(MsgCount);
  end;

  procedure AppendToolResult(const CallId, Output: string);
  { function_call_output input items become mrTool messages with
    ToolCallId matching the call_id. The Chat-Completions / Anthropic
    request builders both key tool_result blocks by this id. }
  begin
    SetLength(Msgs, MsgCount + 1);
    Msgs[MsgCount].Role       := mrTool;
    Msgs[MsgCount].Content    := Output;
    Msgs[MsgCount].Name       := '';
    Msgs[MsgCount].ToolCallId := CallId;
    SetLength(Msgs[MsgCount].ToolCalls, 0);
    Inc(MsgCount);
  end;

  (* A message item's text and the pictures its input_image parts carry
     (PasClaw.Gateway.ImageInput). False with Err for a picture that
     cannot be used. *)
  function ExtractMessageContent(Obj: TJsonObject; out Text: string;
                                 out Images: TMessageImageArray; out Err: string): Boolean;
  var
    ContentArr: TJsonArray;
  begin
    Result := True;
    Text := '';
    Images := nil;
    Err := '';
    if Obj = nil then Exit;
    ContentArr := Obj.ChildArray('content');
    if ContentArr <> nil then
    try
      Result := ReadContentParts(ContentArr, True, ImgCount, Text, Images, Err);
    finally
      ContentArr.Free;
    end
    else
    begin
      Text := Obj.GetStr('content', '');
      if Text = '' then Text := Obj.GetStr('text', '');
      if Text = '' then Text := Obj.GetStr('input_text', '');
    end;
  end;

begin
  AWasStreamingRequest := False;
  AResponseStarted := False;
  RanLoop := False;
  Body := '';
  SetLength(Msgs, 0);
  MsgCount := 0;

  if ARequest.PostStream <> nil then
  begin
    ARequest.PostStream.Position := 0;
    SetLength(Bytes, ARequest.PostStream.Size);
    if ARequest.PostStream.Size > 0 then
    begin
      ARequest.PostStream.ReadBuffer(Bytes[0], ARequest.PostStream.Size);
      Body := TEncoding.UTF8.GetString(Bytes);
    end;
  end;

  if FDebugIO then
    LogDebug('responses <- %d bytes from %s: %s',
             [Length(Bytes), ARequest.RemoteIP, Body]);

  if Trim(Body) = '' then
  begin
    WriteJSON(AResp, 400,
      '{"error":{"message":"empty request body","type":"invalid_request_error"}}');
    Exit;
  end;

  try
    Req := TJsonObject.Parse(Body);
  except
    on E: Exception do
    begin
      WriteJSON(AResp, 400,
        '{"error":{"message":"invalid JSON","type":"invalid_request_error"}}');
      Exit;
    end;
  end;

  if Req = nil then
  begin
    WriteJSON(AResp, 400,
      '{"error":{"message":"invalid JSON object","type":"invalid_request_error"}}');
    Exit;
  end;

  try
    ReqModel    := Req.GetStr('model', FCfg.DefaultModel);
    WantsStream := Req.GetBool('stream', False);
    AWasStreamingRequest := WantsStream;

    { Streaming flag is honored further down. Header-write happens
      after RunToolLoop completes so a failed loop can still emit a
      proper 502 JSON response (no SSE headers committed yet). }

    SetMessageImageLimits(FCfg.Gateway.MaxImageBytes, FCfg.Gateway.MaxImages);
    ImgCount := 0;
    InputArr := Req.ChildArray('input');
    if InputArr <> nil then
    try
      for i := 0 to InputArr.Count - 1 do
      begin
        InputObj := InputArr.ItemObject(i);
        if InputObj <> nil then
        try
          ItemType := LowerCase(Trim(InputObj.GetStr('type', 'message')));
          if (ItemType = '') or (ItemType = 'message') then
          begin
            if not ExtractMessageContent(InputObj, InputText, InputImgs, ImgErr) then
            begin
              WriteJSON(AResp, 400, ImageErrorJSON(Format('input[%d]: %s', [i, ImgErr])));
              Exit;
            end;
            if (Length(InputImgs) > 0) and
               (MsgRoleFromString(InputObj.GetStr('role', 'user')) <> mrUser) then
            begin
              WriteJSON(AResp, 400, ImageErrorJSON(Format(
                'input[%d]: images are read only in user messages', [i])));
              Exit;
            end;
            AppendMessageImages(MsgRoleFromString(InputObj.GetStr('role', 'user')),
                                InputText, InputImgs);
          end
          else if IsImagePart(InputObj) then
          begin
            { A picture sent as an input item of its own (input_image
              outside a message): the user's, as a message of its own.
              One that cannot be used is a 400, never skipped. }
            if not ReadImagePart(InputObj, ImgCount, OneImg, ImgErr) then
            begin
              WriteJSON(AResp, 400, ImageErrorJSON(Format('input[%d]: %s', [i, ImgErr])));
              Exit;
            end;
            InputImgs := nil;
            SetLength(InputImgs, 1);
            InputImgs[0] := OneImg;
            AppendMessageImages(mrUser, '', InputImgs);
          end
          else if ItemType = 'function_call' then
          begin
            { Previous-turn tool call coming back in the input stream.
              Synthesize an assistant message carrying the matching
              TToolCall -- see AppendAssistantToolCall comment.

              Signature resolution order:
                1. provider_signature field on the input item (the
                   PasClaw-aware client path -- Codex with the PR #154
                   extension echoed it back).
                2. Server-side cache by call_id (the stock-client path
                   -- Codex CLI etc. strip unknown fields, so we
                   restore from memory).
              Either path yields a non-empty signature when the original
              tool call carried one, so Gemini 3's "missing
              thought_signature" 400 stops triggering when an
              OpenAI-Responses client doesn't preserve our extension. }
            FcCallIdVal    := InputObj.GetStr('call_id', InputObj.GetStr('id', ''));
            FcSignatureVal := InputObj.GetStr('provider_signature', '');
            if FcSignatureVal = '' then
              FcSignatureVal := LookupProviderSignature(FcCallIdVal);
            AppendAssistantToolCall(
              FcCallIdVal,
              InputObj.GetStr('name',      ''),
              InputObj.GetStr('arguments', '{}'),
              FcSignatureVal);
          end
          else if ItemType = 'function_call_output' then
          begin
            { Tool result from the client. The model needs this to
              continue the multi-turn conversation. }
            AppendToolResult(
              InputObj.GetStr('call_id', ''),
              InputObj.GetStr('output',  ''));
          end
          else
          begin
            { Unknown item type (reasoning, computer_call, …) -- log at
              debug and skip. Phase 2 covers function_call /
              function_call_output; pictures are read above (an image
              item that cannot be used is a 400, not skipped); the rest
              are future scope. }
            LogDebug('responses: skipping unsupported input item type "%s"',
                     [ItemType]);
          end;
        finally
          InputObj.Free;
        end
        else
          AppendMessage(mrUser, InputArr.ItemStr(i, ''));
      end;
    finally
      InputArr.Free;
    end
    else
      AppendMessage(mrUser, Req.GetStr('input', ''));

    if MsgCount = 0 then
    begin
      WriteJSON(AResp, 400,
        '{"error":{"message":"missing or empty input","type":"invalid_request_error","param":"input"}}');
      Exit;
    end;

    { Tools passthrough -- parse the request's tools[] array. Function-
      type entries become TToolDefinition for the provider. The
      verbatim array is captured in ToolsRawJSON so the response.tools
      field can echo it (the SDK uses that for validation /
      display). Custom-type tools (Codex's grammar-constrained
      apply_patch) are NOT forwarded to the provider -- Anthropic /
      OpenAI Chat-Completions don't natively support Lark-grammar
      output constraints -- but they still appear in ToolsRawJSON so
      the SDK doesn't trip on the echo. The model just won't
      attempt to call them; Codex's UX for grammar tools degrades
      to "model writes apply_patch text directly" in that case. }
    SetLength(ToolDefs, 0);
    ToolsRawJSON := '';
    HasFunctionTools := False;
    ToolsArrIn := Req.ChildArray('tools');
    if ToolsArrIn <> nil then
    try
      ToolsRawJSON := ToolsArrIn.ToJSON;
      for i := 0 to ToolsArrIn.Count - 1 do
      begin
        ToolObj := ToolsArrIn.ItemObject(i);
        if ToolObj = nil then Continue;
        try
          ToolKind := LowerCase(Trim(ToolObj.GetStr('type', 'function')));
          if ToolKind <> 'function' then
          begin
            { Name is optional on some Responses-API tool shapes -- OpenAI's
              built-in `web_search` / `web_search_preview` carry only a
              `type` field, so the previous '?' default looked like garbage
              in the debug log. Surface the type explicitly when the name's
              absent; that's the only useful identifier we have. }
            ToolDisplayName := ToolObj.GetStr('name', '');
            if ToolDisplayName = '' then
              LogDebug('responses: skipping non-function tool type=%s',
                       [ToolKind])
            else
              LogDebug('responses: skipping non-function tool "%s" type=%s',
                       [ToolDisplayName, ToolKind]);
            Continue;
          end;
          j := Length(ToolDefs);
          SetLength(ToolDefs, j + 1);
          ToolDefs[j].Name        := ToolObj.GetStr('name',        '');
          ToolDefs[j].Description := ToolObj.GetStr('description', '');
          { parameters field is a JSON Schema object. Round-trip it
            via the child accessor so the embedded shape stays
            intact and the provider's request builder pastes it in
            verbatim. Default to a permissive empty object. }
          ParamsObj := ToolObj.ChildObject('parameters');
          if ParamsObj <> nil then
          try
            ParamsRaw := ParamsObj.ToJSON;
          finally
            ParamsObj.Free;
          end
          else
            ParamsRaw := '{"type":"object"}';
          ToolDefs[j].Schema := ParamsRaw;
          { The schema is required even for "no arguments" tools;
            Anthropic in particular rejects tool defs that omit it. }
          if ToolDefs[j].Name <> '' then HasFunctionTools := True;
        finally
          ToolObj.Free;
        end;
      end;
    finally
      ToolsArrIn.Free;
    end;
    SnapshotRuntime(Prim, FB, FBModels, SnapModel);
    if Prim = nil then
    begin
      WriteJSON(AResp, 503,
        '{"error":{"message":"no provider configured","type":"server_error"}}');
      Exit;
    end;
    { Pictures for a provider that cannot carry them (the relay): a 400
      now, as /v1/chat/completions does. }
    if MessagesHaveImages(Msgs) and (ProviderImageSupport(Prim, ReqModel) = iisNo) then
    begin
      WriteJSON(AResp, 400, ImageErrorJSON(MessageImageRefusal));
      Exit;
    end;

    RespId := GenResponseId;
    SetLength(EmptyToolCalls, 0);

    if HasFunctionTools then
    begin
      { Passthrough path. The client (Codex, openai-python tool use)
        defined its own tools and expects to execute them itself, so
        we DON'T run PasClaw's internal tool loop -- that would have
        the model's tool calls vanish into our server-side handlers
        instead of reaching the client. One Chat() round-trip, hand
        back text and any tool_calls verbatim.

        Tool-call repair fires here too: the client may have aborted
        a parallel tool mid-flight, leaving an assistant turn whose
        tool_call.Id has no matched tool_result in the follow-up.
        Strict OpenAI-compat backends 400 in that shape; the
        synthesized stub keeps the request valid. }
      if FCfg.StreamReliability.ToolCallRepairEnabled then
        RepairOrphanedToolCalls(Msgs);
      PassthroughOpts := DefaultChatOptions;
      ApplyPromptCacheConfig(PassthroughOpts, FCfg.PromptCache);
      { Skip BuildSystemPrompt -- Codex sends its own developer
        message + AGENTS.md; injecting a PasClaw identity preamble
        on top of that confuses the model. }
      RawTemp := Req.GetFloat('temperature', 0);
      if RawTemp > 0 then PassthroughOpts.Temperature := RawTemp;
      if Req.Has('max_output_tokens') then
        PassthroughOpts.MaxTokens := Req.GetInt('max_output_tokens', PassthroughOpts.MaxTokens)
      else if Req.Has('max_tokens') then
        PassthroughOpts.MaxTokens := Req.GetInt('max_tokens', PassthroughOpts.MaxTokens);

      (* tool_choice forwarding. ResolveResponsesToolChoice handles the
         keyword string forms ("auto"/"none"/"required") AND the two
         force-a-function object shapes (Responses flat top-level name;
         Chat-Completions nested function.name), returning the forced tool
         NAME by convention. Each provider then emits its own native shape.
         '' means absent or unrecognised -> drop and let the provider
         default (typically "auto" with tools present) apply. *)
      if Req.Has('tool_choice') then
      begin
        PassthroughOpts.ToolChoice := ResolveResponsesToolChoice(Req);
        if PassthroughOpts.ToolChoice = '' then
          LogDebug('responses: dropping unrecognised tool_choice ' +
                   '(want auto/none/required, type=function with a name, ' +
                   'or the nested function.name form)', []);
      end;

      LogDebug('responses: passthrough %d msg(s), %d tool def(s), tool_choice=%s -> %s',
               [MsgCount, Length(ToolDefs), PassthroughOpts.ToolChoice, ReqModel]);

      { Streaming passthrough takes its own path: StreamResponsesViaProvider
        calls ChatStream and emits text deltas as the model produces them.
        The non-streaming passthrough (just below) calls Chat() so we have
        the full response object before serializing it as JSON. }
      if WantsStream then
      begin
        StreamResponsesViaProvider(AContext, AResp, AResponseStarted,
                                    Prim, RespId, ReqModel, Msgs, ToolDefs,
                                    PassthroughOpts, ToolsRawJSON, FDebugIO,
                                    FCfg.StreamReliability,
                                    OutUsage, StreamToolCallCount);
        { Stats accumulation for the streaming passthrough path.
          Mirrors the non-streaming branch below: count tokens
          from the provider's reported usage and the model's
          emitted tool calls (executed client-side, not by us).
          Codex P2 on PR #204. }
        AccumulateGatewayStatsRaw(FCfg,
                                  GatewayBucketId(GW_BUCKET_V1_RESPONSES, Prim.GetName, ReqModel),
                                  '(gateway: /v1/responses ' + ReqModel + ')',
                                  Prim.GetName, ReqModel,
                                  OutUsage,
                                  StreamToolCallCount,
                                  0);
        Exit;
      end;

      { Cleared first: the handler below reports PassthroughResp.Usage
        when the call raised before assigning it. }
      PassthroughResp := Default(TLLMResponse);
      try
        { Empty-turn retry on the passthrough path -- same
          semantics as the tool-loop site, just delivered through
          ChatWithEmptyRetry. The passthrough has no fallback
          chain, so retries against the primary provider are the
          only recovery before the response goes back to the
          client. }
        PassthroughResp := ChatWithEmptyRetry(Prim, Msgs, ToolDefs,
                                               ReqModel, PassthroughOpts,
                                               FCfg.StreamReliability);
      except
        on E: Exception do
        begin
          LogWarn('responses: passthrough Chat() failed: %s', [E.Message]);
          ReplyObj := BuildResponsesObject(RespId, ReqModel, 'failed', '',
                                            EmptyToolCalls, ToolsRawJSON,
                                            PassthroughResp.Usage);
          try
            ErrObj := TJsonObject.Create;
            ErrObj.PutStr('code',    'server_error');
            ErrObj.PutStr('message', 'provider Chat() raised: ' + E.Message);
            ReplyObj.PutObject('error', ErrObj);
            WriteJSON(AResp, 502, ReplyObj.ToJSON);
          finally
            ReplyObj.Free;
          end;
          Exit;
        end;
      end;

      OutContent := PassthroughResp.Content;
      SetLength(OutToolCalls, Length(PassthroughResp.ToolCalls));
      for i := 0 to High(PassthroughResp.ToolCalls) do
        OutToolCalls[i] := PassthroughResp.ToolCalls[i];
      OutUsage := PassthroughResp.Usage;

      { Stats accumulation for the non-streaming passthrough path.
        Codex P2 on PR #204: the legacy-path accumulator below
        only fires when RunToolLoop runs -- successful
        client-tools traffic (Codex CLI / openai-python with
        tool use) never reaches it. Count tokens here from
        PassthroughResp directly, and report the model's emitted
        tool-call count even though we didn't dispatch them
        server-side (the client did). }
      AccumulateGatewayStatsRaw(FCfg,
                                GatewayBucketId(GW_BUCKET_V1_RESPONSES, Prim.GetName, ReqModel),
                                '(gateway: /v1/responses ' + ReqModel + ')',
                                Prim.GetName, ReqModel,
                                OutUsage,
                                Length(OutToolCalls),
                                0);

      { When the model emits only tool calls (no text) the client
        still expects a parseable response; the function_call
        output items carry the agentic signal. Don't synthesize
        placeholder text in that case. }
    end
    else
    begin
      { Legacy path -- no client-supplied tools, so we run the
        internal tool loop and surface its text. This keeps the
        non-Codex flows (curl /v1/responses with just an input
        string) working as before. }
      { Default-init: locals are not zero-initialized in Pascal, so any field this block doesn't set (e.g. DisableProgressLedger) would read stack garbage. }
      LoopCfg := Default(TToolLoopConfig);
      LoopCfg.Provider      := Prim;
      LoopCfg.Registry      := FRegistry;
      if FToolsHonorInMemoryConfig then LoopCfg.ActiveConfig := FCfg;
      LoopCfg.Model         := ReqModel;
      LoopCfg.MaxIterations := FMaxIter;
      LoopCfg.Parallel := True;
      LoopCfg.Mode          := ParseModeFromBody(Body);  { PR #290 }
      { Mid-turn steering, same as /v1/chat and /v1/chat/completions. This
        endpoint runs a session-keyed loop (RunCheckpointedLoop with
        ReqSessionId) but never set the key, so a /v1/steer aimed at a
        running /v1/responses turn was accepted, ignored by that turn, and
        left on disk for whichever turn drained next. }
      LoopCfg.SteeringKey   := ReqSessionId(ARequest);
      LoopCfg.BackgroundDrainKey := LoopCfg.SteeringKey;   { finished background jobs fold into THIS session's next turn }
  LoopCfg.OnAsk := AskPermission;   { permissions "ask" rules go to the web UI as permission_request events }
      LoopCfg.Fallbacks     := FB;
      LoopCfg.FallbackModels := FBModels;
      LoopCfg.Options       := DefaultChatOptions;
      ApplyPromptCacheConfig(LoopCfg.Options, FCfg.PromptCache);
      ApplyThinkingConfig(LoopCfg.Options);   { config.json "thinking", live }
      if GetEffectiveGatewayToken(FCfg) <> '' then
        LoopCfg.Identity := MakeIdentity('gateway', 'authed')
      else
        LoopCfg.Identity := MakeIdentity('gateway', 'anon');
      { Same composition rule as /v1/chat/completions above: a top-level
        "system" extends this agent's prompt rather than replacing it. }
      if not HasSystemMessage(Msgs) then
        LoopCfg.Options.SystemPrompt := BuildSystemPrompt(FCfg,
                                        Req.GetStr('system', ''),
                                        LoopCfg.Registry <> nil, '', LoopCfg.Mode)
      else
        InjectModeDirective(Msgs, LoopCfg.Mode);
      RawTemp := Req.GetFloat('temperature', 0);
      if RawTemp > 0 then LoopCfg.Options.Temperature := RawTemp;
      if Req.Has('max_output_tokens') then
        LoopCfg.Options.MaxTokens := Req.GetInt('max_output_tokens', LoopCfg.Options.MaxTokens)
      else if Req.Has('max_tokens') then
        LoopCfg.Options.MaxTokens := Req.GetInt('max_tokens', LoopCfg.Options.MaxTokens);
      LoopCfg.OnText        := nil;
      LoopCfg.OnToolCall    := nil;
      LoopCfg.OnToolResult  := nil;
      LoopCfg.ToolOutputCap := FCfg.ToolOutputCap;
      LoopCfg.ProviderRetryAttempts  := FCfg.ProviderRetryAttempts;
      LoopCfg.ProviderRetryBackoffMs := FCfg.ProviderRetryBackoffMs;
      LoopCfg.ProviderRetryMaxWaitMs := FCfg.ProviderRetryMaxWaitMs;
    LoopCfg.ProviderRetryAttempts  := FCfg.ProviderRetryAttempts;
    LoopCfg.ProviderRetryBackoffMs := FCfg.ProviderRetryBackoffMs;
    LoopCfg.ProviderRetryMaxWaitMs := FCfg.ProviderRetryMaxWaitMs;
  LoopCfg.ProviderRetryAttempts  := FCfg.ProviderRetryAttempts;
  LoopCfg.ProviderRetryBackoffMs := FCfg.ProviderRetryBackoffMs;
  LoopCfg.ProviderRetryMaxWaitMs := FCfg.ProviderRetryMaxWaitMs;
      LoopCfg.StreamReliability := FCfg.StreamReliability;

      if FCfg.StreamReliability.ToolCallRepairEnabled then
        RepairOrphanedToolCalls(Msgs);

      { RunningStats off: this endpoint's counters go to its bucket }
      if not RunCheckpointedLoop(ReqSessionId(ARequest), LoopCfg, Msgs, Loop, False) then
      begin
        ReplyObj := BuildResponsesObject(RespId, ReqModel, 'failed', '',
                                          EmptyToolCalls, ToolsRawJSON,
                                          Loop.LastResp.Usage);
        try
          ErrObj := TJsonObject.Create;
          ErrObj.PutStr('code',    'server_error');
          ErrObj.PutStr('message', 'tool loop failed');
          ReplyObj.PutObject('error', ErrObj);
          WriteJSON(AResp, 502, ReplyObj.ToJSON);
        finally
          ReplyObj.Free;
        end;
        Exit;
      end;
      AccumulateGatewayStats(FCfg,
                             GatewayBucketId(GW_BUCKET_V1_RESPONSES, Prim.GetName, ReqModel),
                             '(gateway: /v1/responses ' + ReqModel + ')',
                             Prim.GetName, ReqModel, Loop);

      if Loop.LastResp.FinishReason <> '' then
        FinishReason := Loop.LastResp.FinishReason
      else
        FinishReason := 'stop';

      if Length(Loop.LastResp.ToolCalls) > 0 then
      begin
        Loop.Content := Trim(Loop.Content);
        if Loop.Content <> '' then Loop.Content := Loop.Content + #10#10;
        Loop.Content := Loop.Content + FormatMaxIterNotice(Loop, FMaxIter,
          GatewayRaiseLimitHint, True);
        FinishReason := 'length';
        LogWarn('responses: tool loop hit MaxIterations=%d (%d pending tool call(s), %d content chars)',
                [FMaxIter, Length(Loop.LastResp.ToolCalls), Length(Loop.Content)]);
      end
      else if Trim(Loop.Content) = '' then
      begin
        Loop.Content := Format('(no content returned by the model; finish_reason=%s)',
                                [FinishReason]);
        LogWarn('responses: empty content with finish=%s iterations=%d',
                [FinishReason, Loop.Iterations]);
      end;

      { Held-out checks that still fail after the last round: the answer
        says so, streamed or not (Codex P1 on #618). }
      AppendVerificationNotice(Loop.Content, Loop);
      RanLoop := True;
      OutContent := Loop.Content;
      SetLength(OutToolCalls, 0);   { internal loop consumed any tool calls }
      OutUsage   := Loop.LastResp.Usage;
    end;

    if WantsStream then
      EmitResponsesStream(AContext, AResp, AResponseStarted,
                          RespId, ReqModel, OutContent,
                          OutToolCalls, ToolsRawJSON,
                          OutUsage, FDebugIO)
    else
    begin
      ReplyObj := BuildResponsesObject(RespId, ReqModel, 'completed', OutContent,
                                        OutToolCalls, ToolsRawJSON, OutUsage);
      try
        if RanLoop then
        begin
          VerObj := VerificationJSON(Loop);   { the same object /v1/chat returns }
          if VerObj <> nil then ReplyObj.PutObject('verification', VerObj);
        end;
        if FDebugIO then LogDebug('responses -> 200 JSON: %s', [ReplyObj.ToJSON]);
        WriteJSON(AResp, 200, ReplyObj.ToJSON);
      finally
        ReplyObj.Free;
      end;
    end;
  finally
    Req.Free;
  end;
end;

procedure TGatewayServer.HandleEmbeddings(ARequest: TIdHTTPRequestInfo;
                                          AResp: TIdHTTPResponseInfo);
{ OpenAI-compatible embeddings over PasClaw's local ONNX model. Accepts the
  standard body fields input (string or array of strings), optional model,
  and optional encoding_format, and returns the usual object:list / data /
  model / usage shape. encoding_format "float" (default) emits a JSON number
  array; "base64" emits base64 of the float32 little-endian bytes (what the
  OpenAI Python SDK asks for). No outbound call -- vectors are computed
  on-host and never leave. }
var
  Body, EncFmt, ReqModel, ModelId, OneInput, VecJson: string;
  NumStr: ShortString;   { what Str() writes; converted explicitly below }
  Req, Root, Item, Usage: TJsonObject;
  InArr, DataArr: TJsonArray;
  Inputs: array of string;
  Vec: TArray<Single>;
  Dim, i, j, ApproxTokens: Integer;
  AsBase64: Boolean;
  Bytes: TBytes;
begin
  Body := ReadRequestBody(ARequest);
  if Trim(Body) = '' then
  begin
    WriteJSON(AResp, 400,
      '{"error":{"message":"empty body","type":"invalid_request_error"}}');
    Exit;
  end;

  Req := nil;
  try
    try
      Req := TJsonObject.Parse(Body);
    except
      on E: Exception do
      begin
        WriteJSON(AResp, 400,
          '{"error":{"message":"invalid JSON","type":"invalid_request_error"}}');
        Exit;
      end;
    end;

    { input: a single string OR an array of strings. }
    SetLength(Inputs, 0);
    InArr := Req.ChildArray('input');
    if InArr <> nil then
    begin
      for i := 0 to InArr.Count - 1 do
      begin
        OneInput := InArr.ItemStr(i, '');
        if OneInput <> '' then
        begin
          SetLength(Inputs, Length(Inputs) + 1);
          Inputs[High(Inputs)] := OneInput;
        end;
      end;
    end
    else
    begin
      OneInput := Req.GetStr('input', '');
      if OneInput <> '' then
      begin
        SetLength(Inputs, 1);
        Inputs[0] := OneInput;
      end;
    end;

    if Length(Inputs) = 0 then
    begin
      WriteJSON(AResp, 400,
        '{"error":{"message":"input is required (a string or array of strings)",' +
        '"type":"invalid_request_error"}}');
      Exit;
    end;

    if not LocalEmbedAvailable(GetHome) then
    begin
      WriteJSON(AResp, 503,
        '{"error":{"message":"local embeddings not provisioned -- run ' +
        '`pasclaw memory provision` to download the ONNX model",' +
        '"type":"server_error"}}');
      Exit;
    end;

    LocalEmbedModelInfo(GetHome, ModelId, Dim);
    EncFmt   := Req.GetStr('encoding_format', 'float');
    AsBase64 := SameText(EncFmt, 'base64');
    ReqModel := Req.GetStr('model', '');

    ApproxTokens := 0;
    DataArr := TJsonArray.Create;
    try
      for i := 0 to High(Inputs) do
      begin
        if not LocalEmbed(GetHome, Inputs[i], Vec) then
        begin
          WriteJSON(AResp, 500,
            '{"error":{"message":"embedding failed","type":"server_error"}}');
          Exit;
        end;
        Item := TJsonObject.Create;
        Item.PutStr('object', 'embedding');
        Item.PutInt('index', i);
        if AsBase64 then
        begin
          SetLength(Bytes, Length(Vec) * SizeOf(Single));
          if Length(Vec) > 0 then Move(Vec[0], Bytes[0], Length(Bytes));
          Item.PutStr('embedding', BytesToBase64(Bytes));
        end
        else
        begin
          VecJson := '[';
          for j := 0 to High(Vec) do
          begin
            if j > 0 then VecJson := VecJson + ',';
            { Str() always emits a '.' decimal regardless of host locale, on
              both FPC and Delphi -- no TFormatSettings needed (dcc64 didn't
              resolve DefaultFormatSettings here, and FPC 3.2.2 has no
              parameterless TFormatSettings.Create). 7 decimals comfortably
              covers a unit-normalised float32 component. }
            Str(Vec[j]:0:7, NumStr);
            VecJson := VecJson + Trim(string(NumStr));
          end;
          VecJson := VecJson + ']';
          Item.PutRaw('embedding', VecJson);
        end;
        DataArr.AddObject(Item);   { takes ownership; Item := nil }
        { Rough token estimate -- the endpoint doesn't expose the tokenizer's
          count and most clients ignore embedding usage. }
        Inc(ApproxTokens, (Length(Inputs[i]) + 3) div 4);
      end;

      Root := TJsonObject.Create;
      try
        Root.PutStr('object', 'list');
        Root.PutArray('data', DataArr);   { takes ownership; DataArr := nil }
        if ReqModel <> '' then
          Root.PutStr('model', ReqModel)   { echo the requested model id }
        else
          Root.PutStr('model', 'pasclaw-local-' + ModelId);
        Usage := TJsonObject.Create;
        Usage.PutInt('prompt_tokens', ApproxTokens);
        Usage.PutInt('total_tokens',  ApproxTokens);
        Root.PutObject('usage', Usage);
        WriteJSON(AResp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
    finally
      DataArr.Free;   { nil after PutArray's ownership transfer -- safe }
    end;
  finally
    Req.Free;
  end;
end;

procedure TGatewayServer.HandleRerank(ARequest: TIdHTTPRequestInfo;
                                      AResp: TIdHTTPResponseInfo);
{ Cross-encoder reranking over PasClaw's local ONNX model. Accepts the
  de-facto /v1/rerank body -- query (string), documents (array of strings;
  the "texts" key is accepted as an alias, as TEI uses), optional model,
  optional top_n (cap the number of results), optional return_documents
  (echo each doc's text into the result). Returns a top-level object with
  model, a results array (each element index + relevance_score, plus a
  document.text when return_documents is set) sorted by relevance
  descending, and usage. The local backend scores on-host; the llm backend
  sends the query and documents to the chat provider; a decision model
  (decision_models.points.rerank) sends them to its vendor, and is used
  only when `pasclaw decision-model bench rerank` recorded a run where it
  beat the backend this request would otherwise get. }
var
  Body, ReqModel, ModelId, OneDoc, Backend, RespModel, LLMModel: string;
  GateKind, GateModel, GateWhy, DecErr: string;
  DecB: TDecisionBackend;
  DecTok, DecMs: Int64;
  UsedDecision: Boolean;
  Req, Root, Item, DocObj, Usage: TJsonObject;
  DocsArr, ResArr: TJsonArray;
  Docs: array of string;
  Order: TArray<Integer>;
  Scores: TArray<Single>;
  Query: string;
  TopN, i, ApproxTokens, Emitted: Integer;
  ReturnDocs, UseLLM: Boolean;
begin
  Body := ReadRequestBody(ARequest);
  if Trim(Body) = '' then
  begin
    WriteJSON(AResp, 400,
      '{"error":{"message":"empty body","type":"invalid_request_error"}}');
    Exit;
  end;

  Req := nil;
  try
    try
      Req := TJsonObject.Parse(Body);
    except
      on E: Exception do
      begin
        WriteJSON(AResp, 400,
          '{"error":{"message":"invalid JSON","type":"invalid_request_error"}}');
        Exit;
      end;
    end;

    Query := Req.GetStr('query', '');
    if Trim(Query) = '' then
    begin
      WriteJSON(AResp, 400,
        '{"error":{"message":"query is required","type":"invalid_request_error"}}');
      Exit;
    end;

    { documents (preferred) or texts (TEI alias): an array of strings. }
    SetLength(Docs, 0);
    DocsArr := Req.ChildArray('documents');
    if DocsArr = nil then
      DocsArr := Req.ChildArray('texts');
    if DocsArr <> nil then
      for i := 0 to DocsArr.Count - 1 do
      begin
        OneDoc := DocsArr.ItemStr(i, '');
        SetLength(Docs, Length(Docs) + 1);
        Docs[High(Docs)] := OneDoc;
      end;

    if Length(Docs) = 0 then
    begin
      WriteJSON(AResp, 400,
        '{"error":{"message":"documents is required (an array of strings; ' +
        '\"texts\" is accepted as an alias)","type":"invalid_request_error"}}');
      Exit;
    end;

    { Backend selection: 'local' uses only the ONNX model, 'llm' always asks
      the chat model, 'auto' (default) prefers local and falls back to the LLM
      when no local model is provisioned. The endpoint is an explicit rerank
      request, so 'off' behaves like 'auto' here (retrieval, not the API, is
      what 'off' silences). }
    { The request's model is a RERANKER selector for the local backend. Read it
      up front: it also lets an explicit rerank_backend='llm' caller direct the
      chat model used for scoring. In 'auto' fallback the value names a reranker
      (not a chat model), so it is NOT forwarded to the provider there -- that
      would 404. RespModel is what the response reports: always the model
      actually used, never a false echo of an unhonored request. }
    ReqModel := Req.GetStr('model', '');

    Backend := LowerCase(Trim(FCfg.RerankBackend));
    if Backend = '' then Backend := 'auto';
    UseLLM := False;
    if Backend = 'llm' then
      UseLLM := True
    else if Backend = 'local' then
      UseLLM := False
    else { auto / off / unknown }
      UseLLM := not LocalRerankAvailable(GetHome);

    RespModel := '';
    { A decision model, where a recorded bench showed it beats the reranker
      this request would otherwise get -- asked about exactly that one,
      down to the chat model the llm branch below would use (the caller's
      only on an explicit rerank_backend=llm). Any failure falls through to
      that reranker, so a vendor outage costs the request nothing but time. }
    GateModel := '';
    if UseLLM then
    begin
      GateKind := 'llm';
      if Backend = 'llm' then GateModel := ReqModel;
    end
    else
      GateKind := 'local';
    UsedDecision := False;
    if DecisionGate(FCfg, 'rerank',
         RerankBaselineName(not UseLLM, FProvider, GateModel, GetHome), DecB, GateWhy) then
    begin
      if DecisionRerank(DecB, Query, Docs, Order, Scores, DecTok, DecMs, DecErr) then
      begin
        UsedDecision := True;
        RespModel := 'decision:' + DecB.Name + ':' + DecB.Model;
      end
      else
        LogWarn('rerank: decision model %s failed (%s); using the %s reranker',
                [DecB.Name, DecErr, GateKind]);
    end;
    if UsedDecision then
      { ranked above }
    else if UseLLM then
    begin
      if not LLMRerankAvailable(FProvider) then
      begin
        WriteJSON(AResp, 503,
          '{"error":{"message":"no reranker available -- provision a local ' +
          'model (`pasclaw memory provision --rerank`) or configure a chat ' +
          'provider for the LLM fallback","type":"server_error"}}');
        Exit;
      end;
      { Honor an explicit chat-model choice only when the caller explicitly
        selected the llm backend; auto-fallback's model field is a reranker
        name, so use the provider default there. }
      if Backend = 'llm' then LLMModel := ReqModel else LLMModel := '';
      if not LLMRerank(FProvider, LLMModel, Query, Docs, 0, 0, Order, Scores) then
      begin
        WriteJSON(AResp, 502,
          '{"error":{"message":"LLM rerank failed (provider error or ' +
          'unparseable ranking)","type":"server_error"}}');
        Exit;
      end;
      if LLMModel <> '' then
        RespModel := 'llm:' + FProvider.GetName + ':' + LLMModel
      else
        RespModel := 'llm:' + FProvider.GetName;
    end
    else
    begin
      if not LocalRerankAvailable(GetHome) then
      begin
        WriteJSON(AResp, 503,
          '{"error":{"message":"local reranker not provisioned -- run ' +
          '`pasclaw memory provision --rerank`, or set rerank_backend to ' +
          '\"llm\"/\"auto\" to use the chat model","type":"server_error"}}');
        Exit;
      end;
      if not LocalRerank(GetHome, Query, Docs, Order, Scores) then
      begin
        WriteJSON(AResp, 500,
          '{"error":{"message":"rerank failed","type":"server_error"}}');
        Exit;
      end;
      LocalRerankModelInfo(GetHome, ModelId);
      { Local backend uses the configured model. Echo the caller's requested
        reranker id when they named one, else the configured model. }
      if ReqModel <> '' then RespModel := ReqModel
      else RespModel := 'pasclaw-local-' + ModelId;
    end;

    ReturnDocs := Req.GetBool('return_documents', False);
    { top_n caps how many ranked results are returned; <=0 or absent = all. }
    TopN := Req.GetInt('top_n', 0);
    if TopN <= 0 then TopN := Length(Order);

    ApproxTokens := (Length(Query) + 3) div 4;
    ResArr := TJsonArray.Create;
    try
      Emitted := 0;
      for i := 0 to High(Order) do
      begin
        if Emitted >= TopN then Break;
        Item := TJsonObject.Create;
        Item.PutInt('index', Order[i]);
        Item.PutFloat('relevance_score', Scores[i]);
        if ReturnDocs then
        begin
          DocObj := TJsonObject.Create;
          DocObj.PutStr('text', Docs[Order[i]]);
          Item.PutObject('document', DocObj);   { takes ownership }
        end;
        ResArr.AddObject(Item);                 { takes ownership; Item := nil }
        Inc(ApproxTokens, (Length(Docs[Order[i]]) + 3) div 4);
        Inc(Emitted);
      end;

      Root := TJsonObject.Create;
      try
        { RespModel is the model actually used (never a false echo). }
        Root.PutStr('model', RespModel);
        Root.PutArray('results', ResArr);        { takes ownership; ResArr := nil }
        Usage := TJsonObject.Create;
        Usage.PutInt('total_tokens', ApproxTokens);
        Root.PutObject('usage', Usage);
        WriteJSON(AResp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
    finally
      ResArr.Free;   { nil after PutArray's ownership transfer -- safe }
    end;
  finally
    Req.Free;
  end;
end;

function MemProvPhaseName(P: TMemProvPhase): string;
begin
  case P of
    mpRunning: Result := 'running';
    mpDone:    Result := 'done';
    mpError:   Result := 'error';
  else         Result := 'idle';
  end;
end;

procedure TGatewayServer.HandleMemoryProvisionStatus(AResp: TIdHTTPResponseInfo);
{ GET /v1/memory/provision -- memory config + provisioned artifacts + job state. }
var
  Cfg: TConfig;
  Home, RModel: string;
  St: TMemProvStatus;
  Root, Job: TJsonObject;
begin
  Home := GetHome;
  Cfg := LoadConfig;
  try
    RModel := Trim(Cfg.RerankModel);
    if RModel = '' then RModel := DEFAULT_RERANKER;
    Root := TJsonObject.Create;
    try
      Root.PutBool('vector_search_enabled', Cfg.VectorSearchEnabled);
      Root.PutBool('rerank_search_enabled', Cfg.RerankSearchEnabled);
      if Cfg.RerankBackend <> '' then Root.PutStr('rerank_backend', Cfg.RerankBackend)
                                 else Root.PutStr('rerank_backend', 'auto');
      Root.PutStr('rerank_model', RModel);
      Root.PutStr('reranker_keys', RerankerKeys);
      Root.PutBool('embed_provisioned',  EmbedArtifactsPresent(Home));
      Root.PutBool('rerank_provisioned', RerankArtifactsPresent(Home, RModel));
      Root.PutBool('vec_provisioned',    VecExtPresent(Home));
      Root.PutBool('ort_loadable',       OrtLoadable(Home));
      Job := TJsonObject.Create;
      St := MemProvGet;
      Job.PutStr('phase', MemProvPhaseName(St.Phase));
      Job.PutStr('step',  St.Step);
      if St.Error <> '' then Job.PutStr('error', St.Error);
      Root.PutObject('job', Job);
      WriteJSON(AResp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
  finally
    Cfg.Free;
  end;
end;

procedure TGatewayServer.HandleMemoryProvision(ARequest: TIdHTTPRequestInfo;
                                               AResp: TIdHTTPResponseInfo);
{ POST /v1/memory/provision -- persist the memory toggles (reranking applied
  live) and optionally start a background model download. Body (all optional):
    vector_search_enabled, rerank_search_enabled, rerank_backend, rerank_model,
    download_embed, download_rerank. }
var
  Body: string;
  Req, Root: TJsonObject;
  Cfg: TConfig;
  DoEmbed, DoRerank, Started: Boolean;
  RModel: string;
begin
  Body := ReadRequestBody(ARequest);
  Req := nil;
  try
    if Trim(Body) <> '' then
      try Req := TJsonObject.Parse(Body); except on E: Exception do Req := nil; end;
    if Req = nil then Req := TJsonObject.Create;

    (* config.json as written -- no profile layer, ${VAR} markers kept --
       changed and saved, as PUT /v1/config saves it. LoadConfig's copy
       wrote the profile's values into the file (where they then win over
       any later profile) and every ${VAR} secret as its value. *)
    Cfg := TConfig.Create;
    try
      try
        Cfg.FromJSON(SavedConfigJSON('{}'));
        { Absent keys keep the current value (GetX default = current). }
        Cfg.VectorSearchEnabled := Req.GetBool('vector_search_enabled', Cfg.VectorSearchEnabled);
        Cfg.RerankSearchEnabled := Req.GetBool('rerank_search_enabled', Cfg.RerankSearchEnabled);
        Cfg.RerankBackend := LowerCase(Trim(Req.GetStr('rerank_backend', Cfg.RerankBackend)));
        if Cfg.RerankBackend = '' then Cfg.RerankBackend := 'auto';
        Cfg.RerankModel := Trim(Req.GetStr('rerank_model', Cfg.RerankModel));
        SaveConfig(Cfg);
      except
        on E: Exception do
        begin
          WriteJSON(AResp, 500,
            '{"error":{"message":"could not save config: ' + JsonEscape(E.Message) +
            '","type":"server_error"}}');
          Exit;
        end;
      end;
    finally
      Cfg.Free;
    end;
    { Applied from the layers the next start reads: the profile this
      gateway resolved, then the file just saved. }
    Cfg := LoadConfig(FCfg.ProfileName);
    try
      ApplyConfigGlobals(Cfg);   { live-applies SetLocalRerankModel + SetRerankSearchEnabled }
      RModel := Cfg.RerankModel;
    finally
      Cfg.Free;
    end;

    DoEmbed  := Req.GetBool('download_embed', False);
    DoRerank := Req.GetBool('download_rerank', False);
    Started := False;
    if DoEmbed or DoRerank then
      Started := MemProvStart(GetHome, DoEmbed, DoRerank, RModel);

    Root := TJsonObject.Create;
    try
      Root.PutBool('saved', True);
      Root.PutBool('job_started', Started);
      Root.PutBool('job_active', MemProvActive);
      if (DoEmbed or DoRerank) and (not Started) then
        Root.PutStr('note', 'a provisioning job is already running')
      else
        Root.PutStr('note', 'reranking settings applied live; vector-search + '
          + 'agent tools pick up on the next restart');
      WriteJSON(AResp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
  finally
    Req.Free;
  end;
end;

procedure TGatewayServer.HandleModels(AResp: TIdHTTPResponseInfo);
{ OpenAI-compatible model list. Enumerates the default provider's full
  catalog via PasClaw.Providers.Models so the web UI's picker shows every
  model the operator can choose, not just the configured default. The
  on-disk cache ($PASCLAW_HOME/cache/models/<provider>.json) is preferred
  so a warm gateway answers instantly; a cold cache triggers one live
  fetch (shared with `pasclaw model refresh`) that is then persisted.
  Discovery never raises -- when it is unavailable (offline, no key,
  placeholder provider) the response still carries the configured default,
  preserving the historical one-model contract. }
var
  Root, Item: TJsonObject;
  DataArr: TJsonArray;
  DefModel, ProvName, Base, Key, Err: string;
  Spec: TProviderSpec;
  Disc: TModelDiscoveryResult;
  Seen: TStringList;
  i, j: Integer;
  RelayWorkers: TRelayWorkerArray;
  IsRelay, Routed: Boolean;
  Standin: string;

  procedure AddModel(const Id, OwnedBy: string; Created: Int64);
  var
    AskModel: string;
  begin
    if (Id = '') or (Seen.IndexOf(Id) >= 0) then Exit;
    Seen.Add(Id);
    Item := TJsonObject.Create;
    Item.PutStr('id',     Id);
    Item.PutStr('object', 'model');
    if Created > 0 then Item.PutInt('created', Created)
    else                Item.PutInt('created', DateTimeToUnix(Now, False));
    Item.PutStr('owned_by', OwnedBy);
    (* "thinking": whether a thinking level changes what this model is
       sent (the provider unit's own table). Left out where that cannot
       be told: a relay worker, or the auto-router, which may hand the
       turn to another provider and model. *)
    AskModel := Id;
    { the stand-in name for "no default_model": the entry's own model }
    if Id = Standin then AskModel := '';
    if not Routed then
      case ModelThinkingSupport(FCfg, ProvName, AskModel) of
        mtsYes: Item.PutBool('thinking', True);
        mtsNo:  Item.PutBool('thinking', False);
      end;
    DataArr.AddObject(Item);
  end;

begin
  DefModel := FCfg.DefaultModel;
  ProvName := FCfg.DefaultProvider;
  IsRelay  := False;
  Routed   := FCfg.AutoRouter.Enabled;
  Standin  := '';
  for i := 0 to High(FCfg.Providers) do
    if SameText(FCfg.Providers[i].Name, ProvName) and
       SameText(FCfg.Providers[i].Kind, 'relay') then
    begin
      IsRelay := True;
      Break;
    end;

  Seen := TStringList.Create;
  Root := TJsonObject.Create;
  try
    Root.PutStr('object', 'list');
    DataArr := TJsonArray.Create;

    (* Relay provider has no /v1/models endpoint to discover from --
       the queue's "available models" are whatever the currently-
       connected workers advertise via X-Relay-Capabilities. Enumerate
       them so the webui's model picker shows the worker's actual
       model id (e.g. Qwen2.5-Coder-7B-Instruct-q4f16_1-MLC) rather
       than the literal "pasclaw" fallback that surfaced before. A
       worker with empty capabilities (the wildcard case) contributes
       nothing here, so the fallback below kicks in. *)
    if IsRelay and (FRelayQueue <> nil) then
    begin
      RelayWorkers := FRelayQueue.GetConnectedWorkers;
      for i := 0 to High(RelayWorkers) do
        for j := 0 to High(RelayWorkers[i].Capabilities) do
          AddModel(RelayWorkers[i].Capabilities[j], 'relay-worker', 0);
    end
    else if (ProvName <> '') and
       ResolveProviderSpecForName(FCfg, ProvName, Spec, Base, Key, Err) then
    begin
      { Cache first (instant, no network on every page load); fall back to
        a single live fetch and persist it for next time. }
      Disc := CachedOrDiscoverModels(ProvName, Spec, Base, Key);
      if Disc.Ok then
        for i := 0 to High(Disc.Models) do
          AddModel(Disc.Models[i].Id, ProvName, Disc.Models[i].CreatedAt);
    end;

    { Always surface the configured default so the contract holds even when
      discovery yields nothing. Dedup keeps it from doubling a catalog row.
      "pasclaw" fallback when relay is the default AND no worker is
      connected AND the operator didn't pin a model -- still better than
      an empty list. }
    if DefModel = '' then
    begin
      DefModel := 'pasclaw';
      if Seen.IndexOf(DefModel) < 0 then Standin := DefModel;
    end;
    AddModel(DefModel, 'pasclaw', 0);

    Root.PutArray('data', DataArr);
    (* For a client's thinking control: the model a request without
       "model" runs on, and the level one without "thinking" gets
       (config.json's, as it is now). *)
    Root.PutStr('default_model', DefModel);
    Root.PutStr('thinking_level', ThinkingLevelName(ConfiguredThinkingLevel));
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
    Seen.Free;
  end;
end;

procedure TGatewayServer.HandleProvidersList(AResp: TIdHTTPResponseInfo);
{ Configured providers (name/kind/model) for the llm node's provider picker.
  No API keys -- names + default models only. }
var
  Root, O: TJsonObject; Arr: TJsonArray; i: Integer;
begin
  Root := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    for i := 0 to High(FCfg.Providers) do
    begin
      O := TJsonObject.Create;
      O.PutStr('name',  FCfg.Providers[i].Name);
      O.PutStr('kind',  FCfg.Providers[i].Kind);
      O.PutStr('model', FCfg.Providers[i].Model);
      Arr.AddObject(O);
    end;
    Root.PutArray('providers', Arr);
    Root.PutStr('default', FCfg.DefaultProvider);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleProviderModels(const Name: string;
                                             ARequest: TIdHTTPRequestInfo;
                                             AResp: TIdHTTPResponseInfo);
(* One configured provider's models, for the Settings tab's model pickers:
   each model field lists the models of the provider it belongs to (a
   provider card, a fallback row, the advisor's provider), where GET
   /v1/models only ever listed the default provider's.

   Same discovery and on-disk cache as GET /v1/models and `pasclaw model
   refresh`: the cache answers when it has the list, a live fetch fills it
   otherwise, and ?refresh=1 fetches again. When a live fetch fails, a
   stale cache is still returned, with the error beside it. The provider
   comes from the layers LoadConfig would apply at the next start: the
   profile this gateway resolved (FCfg.ProfileName -- it already weighed
   --profile, PASCLAW_PROFILE and the file's own choice), then config.json
   on top, markers resolved. So one added in Settings is listed before the
   restart that brings it into the running config, and one a profile
   supplies is listed at all (it was a 404 when only the file was read:
   Codex review on #655). Then the running config, for a provider those
   layers do not have, and when the file is missing or unreadable. Model
   ids only -- no keys, no URLs.

   {"provider", "kind", "source": "live"|"cache"|"relay"|"none",
    "fetched_at", "default_model", "models": [{"id", "name"}], "error"} *)
var
  Cfg: TConfig;
  OwnCfg, Refresh: Boolean;
  Spec: TProviderSpec;
  Base, Key, Err, Kind, DefModel, LiveErr: string;
  Disc, Stale: TModelDiscoveryResult;
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  Workers: TRelayWorkerArray;
  Bodies: TProfileBodyArray;
  PErr: string;
  i, j, Idx: Integer;
  procedure AddModel(const Id, Display: string);
  begin
    if Id = '' then Exit;
    Item := TJsonObject.Create;
    Item.PutStr('id', Id);
    if (Display <> '') and (Display <> Id) then Item.PutStr('name', Display);
    Arr.AddObject(Item);
  end;
begin
  Cfg := nil;
  OwnCfg := False;
  if FileExists(GetConfigPath) then
  begin
    Cfg := TConfig.Create;
    try
      { FromJSON merges, so the layers apply in LoadConfig's order. }
      if (FCfg.ProfileName <> '') and
         ResolveProfileBodies(GetHome, FCfg.ProfileName, Bodies, PErr) then
        for i := 0 to High(Bodies) do
          try
            Cfg.FromJSON(ExpandEnvVarsInJSON(Bodies[i]));
          except
            { a broken layer: LoadConfig logs and skips it too }
          end;
      Cfg.FromJSON(ExpandEnvVarsInJSON(ReadFileText(GetConfigPath)));
      OwnCfg := True;
    except
      FreeAndNil(Cfg);
    end;
  end;
  if Cfg = nil then Cfg := FCfg;
  try
    Idx := -1;
    for i := 0 to High(Cfg.Providers) do
      if SameText(Cfg.Providers[i].Name, Name) then begin Idx := i; Break; end;
    if (Idx < 0) and OwnCfg then
      for i := 0 to High(FCfg.Providers) do
        if SameText(FCfg.Providers[i].Name, Name) then
        begin
          { Not in the saved layers, but the gateway runs with it. }
          Cfg.Free;
          OwnCfg := False;
          Cfg := FCfg;
          Idx := i;
          Break;
        end;
    if Idx < 0 then
    begin
      WriteJSON(AResp, 404, '{"error":' + JsonStr('no saved provider named "' + Name + '"') + '}');
      Exit;
    end;
    Kind := Cfg.Providers[Idx].Kind;
    DefModel := Cfg.Providers[Idx].Model;
    Refresh := ARequest.Params.Values['refresh'] = '1';
    LiveErr := '';
    Root := TJsonObject.Create;
    try
      Root.PutStr('provider', Cfg.Providers[Idx].Name);
      Root.PutStr('kind', Kind);
      Arr := TJsonArray.Create;
      if SameText(Kind, 'relay') then
      begin
        { No list to fetch: the models are what the connected workers offer. }
        Root.PutStr('source', 'relay');
        if FRelayQueue <> nil then
        begin
          Workers := FRelayQueue.GetConnectedWorkers;
          for i := 0 to High(Workers) do
            for j := 0 to High(Workers[i].Capabilities) do
              AddModel(Workers[i].Capabilities[j], '');
        end;
      end
      else if ResolveProviderSpecForName(Cfg, Cfg.Providers[Idx].Name, Spec, Base, Key, Err) then
      begin
        if DefModel = '' then DefModel := Spec.DefaultModel;
        Disc := CachedOrDiscoverModels(Cfg.Providers[Idx].Name, Spec, Base, Key, Refresh);
        if (Disc.Source <> 'cache') and not (Disc.Ok and (Length(Disc.Models) > 0)) and
           LoadCachedModels(Cfg.Providers[Idx].Name, Stale) then
        begin
          { The fetch failed or came back empty: an older list beats none. }
          LiveErr := Disc.ErrMsg;
          if LiveErr = '' then LiveErr := 'the provider listed no models';
          Disc := Stale;
        end;
        if Disc.Ok then
        begin
          Root.PutStr('source', Disc.Source);
          if Disc.FetchedAt > 0 then Root.PutInt('fetched_at', Disc.FetchedAt);
          for i := 0 to High(Disc.Models) do
            AddModel(Disc.Models[i].Id, Disc.Models[i].Display);
          if LiveErr <> '' then Root.PutStr('error', LiveErr);
        end
        else
        begin
          Root.PutStr('source', 'none');
          if Disc.ErrMsg <> '' then Root.PutStr('error', Disc.ErrMsg)
          else Root.PutStr('error', 'the provider listed no models');
        end;
      end
      else
      begin
        Root.PutStr('source', 'none');
        Root.PutStr('error', Err);
      end;
      Root.PutStr('default_model', DefModel);
      Root.PutArray('models', Arr);
      WriteJSON(AResp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
  finally
    if OwnCfg then Cfg.Free;
  end;
end;

function TGatewayServer.FindMCPToolBySuffix(const Suffix: string): string;
var
  Names: TStringArray; i: Integer; Suff, Lower: string;
begin
  Result := '';
  if FRegistry = nil then Exit;
  Suff := LowerCase('__' + Suffix);
  Names := FRegistry.Names;
  for i := 0 to High(Names) do
  begin
    Lower := LowerCase(Names[i]);
    if (Length(Lower) > Length(Suff)) and
       (Copy(Lower, Length(Lower) - Length(Suff) + 1, Length(Suff)) = Suff) then
    begin
      if Pos('replicate', Lower) > 0 then Exit(Names[i]);  { prefer a replicate server }
      if Result = '' then Result := Names[i];              { else first match }
    end;
  end;
end;

procedure TGatewayServer.HandleReplicateSearch(ARequest: TIdHTTPRequestInfo;
  AResp: TIdHTTPResponseInfo);
{ Proxy the Replicate search tool for the model picker. Returns the UNWRAPPED
  payload (Replicate returns its data as a JSON string in a text block, so the
  raw MCP result is a wrapper). }
var
  Q, Tool, Text, JSON, Err: string; Root: TJsonObject;
begin
  Q := Trim(ARequest.Params.Values['q']);
  if Q = '' then begin WriteJSON(AResp, 400, '{"error":"missing q"}'); Exit; end;
  Tool := FindMCPToolBySuffix('search');
  Root := TJsonObject.Create;
  try
    if Tool = '' then
    begin
      Root.PutBool('ok', False);
      Root.PutStr('error', 'no MCP "*__search" tool registered -- is the Replicate MCP connected & authorized?');
    end
    else if MCPCallStructured(Tool, '{"query":' + JsonStr(Q) + '}', Text, JSON, Err) then
    begin
      Root.PutBool('ok', True);
      Root.PutStr('tool', Tool);
      Root.PutRaw('result', UnwrapResult(JSON, Text));
    end
    else begin Root.PutBool('ok', False); Root.PutStr('tool', Tool); Root.PutStr('error', Err); end;
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleReplicateModel(ARequest: TIdHTTPRequestInfo;
  AResp: TIdHTTPResponseInfo);
{ Proxy the Replicate get-models tool -> the model incl latest_version id and
  openapi input schema, for building the input form. Returns the unwrapped
  payload (see HandleReplicateSearch). }
var
  Owner, Name, Tool, Text, JSON, Err: string; Root: TJsonObject;
begin
  Owner := Trim(ARequest.Params.Values['owner']);
  Name  := Trim(ARequest.Params.Values['name']);
  if (Owner = '') or (Name = '') then begin WriteJSON(AResp, 400, '{"error":"missing owner/name"}'); Exit; end;
  Tool := FindMCPToolBySuffix('get_models');
  Root := TJsonObject.Create;
  try
    if Tool = '' then
    begin
      Root.PutBool('ok', False);
      Root.PutStr('error', 'no MCP "*__get_models" tool registered');
    end
    else if MCPCallStructured(Tool,
         '{"model_owner":' + JsonStr(Owner) + ',"model_name":' + JsonStr(Name) + '}',
         Text, JSON, Err) then
    begin
      Root.PutBool('ok', True);
      Root.PutStr('tool', Tool);
      Root.PutRaw('result', UnwrapResult(JSON, Text));
    end
    else begin Root.PutBool('ok', False); Root.PutStr('tool', Tool); Root.PutStr('error', Err); end;
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure TGatewayServer.HandleProvidersCatalog(AResp: TIdHTTPResponseInfo);
{ The static provider catalog as JSON for the web onboarding wizard. No
  secrets -- just kind/display name, default base+model, and whether the
  provider needs an API key (so the wizard knows to show the key field) and
  whether the operator must supply a base (templated/empty base, e.g.
  Cloudflare AI Gateway or a local Ollama/vLLM URL). Placeholder-family
  kinds are marked so the UI can grey them out. }
var
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  Specs: TProviderSpecArray;
  i: Integer;
  AuthStr: string;
  NeedsBase: Boolean;

  function AuthKindStr(K: TAuthSchemeKind): string;
  begin
    case K of
      asNone:   Result := 'none';
      asHeader: Result := 'header';
    else        Result := 'bearer';
    end;
  end;

begin
  Specs := AllProviderSpecs;
  Root := TJsonObject.Create;
  try
    Root.PutStr('object', 'list');
    Arr := TJsonArray.Create;
    for i := 0 to High(Specs) do
    begin
      AuthStr := AuthKindStr(Specs[i].Auth.Kind);
      { The operator must fill in a base when the catalog default is empty
        (local servers) or carries account/gateway-id placeholders in
        braces (e.g. Cloudflare AI Gateway). Relay is exempt: it has no
        outbound URL -- external workers connect inbound to the in-process
        queue -- so an empty base is intentional, not a missing field. }
      NeedsBase := (Specs[i].Family <> pfRelay) and
                   ((Trim(Specs[i].DefaultBase) = '') or
                    (Pos('{', Specs[i].DefaultBase) > 0));
      Item := TJsonObject.Create;
      Item.PutStr ('kind',          Specs[i].Kind);
      Item.PutStr ('display_name',  Specs[i].DisplayName);
      Item.PutStr ('default_base',  Specs[i].DefaultBase);
      Item.PutStr ('default_model', Specs[i].DefaultModel);
      Item.PutStr ('auth',          AuthStr);
      Item.PutBool('needs_key',     Specs[i].Auth.Kind <> asNone);
      Item.PutBool('needs_base',    NeedsBase);
      { Relay's model is a wildcard -- the worker advertises it -- so the
        wizard must not force one. Every other kind needs a model id. }
      Item.PutBool('needs_model',   Specs[i].Family <> pfRelay);
      Item.PutBool('placeholder',   Specs[i].Family = pfPlaceholder);
      Item.PutStr ('notes',         Specs[i].Notes);
      Arr.AddObject(Item);
    end;
    Root.PutArray('data', Arr);
    WriteJSON(AResp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

initialization
  GProviderSignatureCacheLock := TCriticalSection.Create;
  GProviderSignatureCache     := TStringList.Create;
  GGatewayStatsLock           := TCriticalSection.Create;
  GStatsCacheLock             := TCriticalSection.Create;
  { Guards the in-flight agent-run counter. Created here rather than
    lazily because the first caller may be a supervisor thread, and a
    lazy create racing itself is precisely what a lock is for. }
  GAgentRunLock               := TCriticalSection.Create;
  GAgentsRunning              := TStringList.Create;
  GAgentsRunning.Sorted       := True;
  { ask_agent's running jobs (see GMCPAskJobs). }
  GMCPAskLock                 := TCriticalSection.Create;
  GMCPAskJobs                 := TList.Create;
  GChatUploadLock             := TCriticalSection.Create;
  { Unsorted on purpose: insertion order doubles as FIFO so the
    eviction in RememberProviderSignature (Delete(0)) actually drops
    the OLDEST entry. A sorted+dupIgnore TStringList would order by
    call_id alphabetically and Delete(0) would evict whichever
    conversation happened to draw the lowest call_id, breaking
    active turns unpredictably. IndexOfName scans linearly but
    PROVIDER_SIGNATURE_CACHE_MAX is small (1024) and we only hit
    this on tool-call boundaries -- O(n) lookups are sub-millisecond
    and rare. }

finalization
  GChatUploadLock.Free;
  GProviderSignatureCache.Free;
  GProviderSignatureCacheLock.Free;
  GGatewayStatsLock.Free;
  GStatsCacheLock.Free;
  GAgentRunLock.Free;
  GAgentsRunning.Free;
  { Not while a worker that outlived Stop's wait is still on the list: it
    takes the lock to leave it. }
  if GMCPAskJobs.Count = 0 then
  begin
    GMCPAskJobs.Free;
    GMCPAskLock.Free;
  end;

end.
