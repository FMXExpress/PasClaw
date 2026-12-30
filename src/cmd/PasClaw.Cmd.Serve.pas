(*
  serve - Start the OpenAI-compatible API server.

    pasclaw serve                         # default bind/port from config
    pasclaw serve --addr 0.0.0.0 --port 8088
    pasclaw serve --no-tools              # disable built-in tool registry
    pasclaw serve --no-mcp                # skip MCP server discovery
    pasclaw serve --debug                 # log every request + response body
    pasclaw serve --max-iter 40           # raise the tool-loop cap (default 25)
    pasclaw serve --no-hashline           # raw fs_read; skip fs_edit_hashline + fs_grep
    pasclaw serve --mcp-port 8089         # also expose MCP on its own port
                                          # (default: mounted on /mcp on the
                                          # main port -- alongside /v1)
    pasclaw serve --mcp-allow-write       # let MCP clients call mutating
                                          # tools too (fs_write, shell, ...).
                                          # OFF by default -- a foreign MCP
                                          # host calling fs_write on the
                                          # operator's box is exactly the
                                          # bad outcome sandbox exists for.
    pasclaw serve --no-mcp-ask-agent      # do not offer the ask_agent MCP
                                          # tool. It is ON by default: an MCP
                                          # host asks PasClaw's agent and gets
                                          # its answer, after a full turn
                                          # (tools that write included, under
                                          # the permission rules) -- what
                                          # /v1/chat/completions already
                                          # reaches. Also
                                          # gateway.mcp_ask_agent=false;
                                          # --mcp-ask-agent is the explicit on.

  Exposes POST /v1/chat/completions on the configured port. Any client
  that speaks the OpenAI Chat Completions API (openai-python, openai-node,
  LangChain, autogen, LlamaIndex, the OpenAI Cookbook examples, etc.) can
  point at this server by setting:

    base_url = http://<addr>:<port>/v1
    api_key  = anything-nonempty       (the server doesn't enforce auth yet)

  Internally this is the same TGatewayServer the `gateway` subcommand
  uses -- `serve` just trims the surface to the OpenAI endpoints and
  prints copy-pasteable client config.
*)
unit PasClaw.Cmd.Serve;
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

function Cmd_Serve_Run(const Argv: array of string): Integer;

implementation

uses
  PasClaw.Workspaces,
  SysUtils,
  PasClaw.Config, PasClaw.CliUI, PasClaw.Logger,
  PasClaw.MCP.Disclosure,   { RegisterBuiltinDisclosureTools on the --no-mcp path }
  PasClaw.Gateway.RunFile,  { run/gateway.json -- how --attach finds us }
  PasClaw.Shell.Procs,      { StopAllAgentProcesses on the way out }
  PasClaw.Providers.Intf,
  PasClaw.Providers.Factory,
  PasClaw.Tools.Registry,
  PasClaw.Tools.FS,
  PasClaw.Tools.Shell,
  PasClaw.Tools.ExecuteCode,
  PasClaw.Tools.Memory,
  PasClaw.Tools.KB,
  PasClaw.Tools.DelphiBuild,
  PasClaw.Tools.SessionSearch,
  PasClaw.Tools.SendMessage,
  PasClaw.Agent.Advisor,          { advisor tool + --advisor / --no-advisor }
  PasClaw.Tools.Cron,             { cron tool -- gated on cron_tool_enabled }
  PasClaw.Projects.Tools,         { project / task -- the desktop board }
  PasClaw.Desktop.Screen,   { RegisterScreenTools }
  PasClaw.Tools.ComputerUse,   { RegisterComputerUseTools }
  PasClaw.Projects.Store,         { SetClaimLeaseMinutes }
  PasClaw.Agents.Tools,           { agent -- standing agents and their mailbox }
  PasClaw.Tools.WebSearch,
  PasClaw.Search.Factory,
  PasClaw.Tools.WebFetch,
  PasClaw.Tools.MemoryFetch,
  PasClaw.Tools.Vault,
  PasClaw.Tools.OutputCache,
  PasClaw.Tools.Sandbox,
  PasClaw.Shell.Backend,    { TShellBackendKind + StartShellSession /
                              SetCurrentSessionId / CloseShellSession --
                              one container per serve process }
  PasClaw.Shell.Backend.Factory,  { InstallShellBackend }
  PasClaw.Session.Store,    { NewSessionId for the shell session id }
  PasClaw.MCP.Bridge,
  PasClaw.Skills.Loader,
  PasClaw.Tools.DB,
  PasClaw.Skills.Manage,
  PasClaw.Skills.Disclosure,
  PasClaw.Cron.Scheduler,
  PasClaw.Stream.Reliability,
  PasClaw.Agent.SubagentBg,   { RegisterSubagentTools -- spawn on the served loop }
  PasClaw.Gateway.Server,
  PasClaw.Cmd.Gateway;        { StartGatewayListener -- a busy port is one line }

type
  TServeArgs = record
    Addr:           string;
    Port:           Integer;
    NoMCP:          Boolean;
    NoTools:        Boolean;
    Debug:          Boolean;
    MaxIter:        Integer;
    MaxIterSet:     Boolean;   { --max-iter was given: it wins over config's max_iterations }
    NoHashline:     Boolean;
    { Inbound MCP server: when MCPPort = 0 (default) the /mcp surface
      is mounted on the main listener at POST /mcp + POST /v1/mcp/rpc.
      When > 0 the gateway spins up a second listener bound to that
      port that serves /mcp ONLY -- useful when a heavy /v1/responses
      streaming load might otherwise compete with MCP requests for
      Indy worker threads. }
    MCPPort:        Integer;
    MCPAllowWrite:  Boolean;
    MCPAskAgent:    Boolean;   { ask_agent on /mcp: gateway.mcp_ask_agent (default
                                 on), --mcp-ask-agent / --no-mcp-ask-agent }
  end;

function ParseServe(const Argv: array of string; const Cfg: TConfig): TServeArgs;
var
  i: Integer;
begin
  Result.Addr          := Cfg.Gateway.BindAddr;
  Result.Port          := Cfg.Gateway.Port;
  Result.NoMCP         := False;
  Result.NoTools       := False;
  Result.Debug         := False;
  { --max-iter, else config's max_iterations, else the gateway's 25 }
  Result.MaxIter       := ResolveMaxIterations(False, 0, Cfg.MaxIterations, GatewayDefaultMaxIter);
  Result.MaxIterSet    := False;
  Result.NoHashline    := False;
  Result.MCPPort       := 0;
  Result.MCPAllowWrite := False;
  Result.MCPAskAgent   := Cfg.Gateway.MCPAskAgent;
  i := 0;
  while i <= High(Argv) do
  begin
    if Argv[i] = '--addr'         then begin if i < High(Argv) then Result.Addr := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--port'         then begin if i < High(Argv) then Result.Port := StrToIntDef(Argv[i + 1], Result.Port); Inc(i, 2); Continue; end;
    if Argv[i] = '--no-mcp'       then begin Result.NoMCP      := True; Inc(i); Continue; end;
    if Argv[i] = '--no-tools'     then begin Result.NoTools    := True; Inc(i); Continue; end;
    if (Argv[i] = '--debug') or (Argv[i] = '-d') then
                                      begin Result.Debug       := True; Inc(i); Continue; end;
    if Argv[i] = '--max-iter'     then begin if i < High(Argv) then begin Result.MaxIter := StrToIntDef(Argv[i + 1], Result.MaxIter); Result.MaxIterSet := True; end; Inc(i, 2); Continue; end;
    if Argv[i] = '--no-hashline'  then begin Result.NoHashline := True; Inc(i); Continue; end;
    if Argv[i] = '--mcp-port'     then begin if i < High(Argv) then Result.MCPPort := StrToIntDef(Argv[i + 1], 0); Inc(i, 2); Continue; end;
    if Argv[i] = '--mcp-allow-write' then begin Result.MCPAllowWrite := True; Inc(i); Continue; end;
    if Argv[i] = '--mcp-ask-agent'   then begin Result.MCPAskAgent   := True; Inc(i); Continue; end;
    if Argv[i] = '--no-mcp-ask-agent' then begin Result.MCPAskAgent  := False; Inc(i); Continue; end;
    Inc(i);
  end;
  if Result.MaxIter < 1 then Result.MaxIter := 1;
end;

{ Handler for a runtime workspace switch: repoint the sandbox at the new
  root. Unit-level, because a nested procedure cannot be assigned to a
  procedure-type variable. }
var
  { The process's tool registry while it lives, for RepointSandbox. }
  GSwitchRegistry: TToolRegistry = nil;

procedure RepointSandbox(const NewRoot: string; var Note: string);
var
  Cfg: TConfig;
begin
  ForceDirectories(NewRoot);
  Cfg := LoadConfig;
  ConfigureSandbox(Cfg.Sandbox, NewRoot);
  { The workspace's config may set restrict_to_workspace differently:
    execute_code's description follows what is now in force. }
  RefreshExecuteCodeTool(GSwitchRegistry);
end;

function Cmd_Serve_Run(const Argv: array of string): Integer;
var
  Cfg: TConfig;
  Args: TServeArgs;
  Provider: ILLMProvider;
  Err: string;
  Reg: TToolRegistry;
  MCPClients: TMCPClientList;
  Server, MCPServer: TGatewayServer;
  Scheduler: TCronScheduler;
  Skills: TSkillSpecArray;
  BaseURL: string;
  KindSelected: TShellBackendKind;
  BackendDesc, ShellSessionId, ProfileName: string;
  pi: Integer;
  AdvisorSpec: string;
  NoAdvisor: Boolean;
begin
  { Pre-scan for --profile so LoadConfig sees it. Same shape as
    Cmd.Gateway -- precedence stays CLI > PASCLAW_PROFILE > config.json
    field. PR #291. }
  ProfileName := '';
  for pi := 0 to High(Argv) - 1 do
    if Argv[pi] = '--profile' then
    begin
      ProfileName := Argv[pi + 1];
      Break;
    end;
  Cfg := LoadConfig(ProfileName);
  { Default the working directory to $PASCLAW_HOME/workspace (the operator's
    work area) rather than the launch CWD, so a relative write_file path lands
    somewhere predictable. An explicit sandbox.workspace still wins. }
  if Trim(Cfg.Sandbox.Workspace) <> '' then
    ConfigureSandbox(Cfg.Sandbox, '')
  else
  begin
    { Ensure the default work area exists so shell_exec can start there too. }
    ForceDirectories(IncludeTrailingPathDelimiter(GetHome) + ActiveWorkspaceName);
    ConfigureSandbox(Cfg.Sandbox, IncludeTrailingPathDelimiter(GetHome) + ActiveWorkspaceName);
    { serve mounts the same desktop routes as gateway, so a runtime switch
      must repoint the sandbox here too. }
    OnWorkspaceSwitched := RepointSandbox;
  end;
  ShellSessionId := '';
  Scheduler := nil;   { so the finally is safe if we Exit before starting it }
  try
    Args := ParseServe(Argv, Cfg);
    { The advisor: config, then --advisor / --no-advisor, for every request
      this process serves. }
    if not (ParseAdvisorFlags(Argv, AdvisorSpec, NoAdvisor, Err) and
            ApplyAdvisorFlags(Cfg, AdvisorSpec, NoAdvisor, Err)) then
    begin
      PrintErr(FormatCLIError(Err, 'pasclaw serve'));
      Exit(2);
    end;
    { Install the active shell backend so shell_exec / execute_code run on
      the backend the operator configured -- including docker. serve uses
      ONE container for the whole process (like the TUI): every /v1 request
      shares it, since the gateway has no per-request session lifecycle.
      That's coarser than per-tenant isolation but it does host the docker
      backend honestly instead of silently falling through to the host.
      Skip entirely when --no-tools (no shell dispatch at all). }
    if not Args.NoTools then
    begin
      try
        InstallShellBackend(Cfg, '', KindSelected, BackendDesc);
      except
        on E: Exception do
        begin
          PrintLn(Ansi.Red + '✗ ' + Ansi.Reset + E.Message);
          Exit(1);
        end;
      end;
      { Lazy docker: allocate this server's single session id and point every
        turn's shell_exec/execute_code at it, but DON'T spawn the container
        now -- TDockerShellBackend.Exec spawns (and health-probes) it on the
        first shell tool call. So serve starts instantly even when Docker is
        down/slow/wedged; only chats that use a shell tool pay the cost, and
        any Docker error surfaces as that tool's result. The finally below
        still tears the container down (no-op if it was never spawned). }
      if KindSelected = sbDocker then
      begin
        ShellSessionId := NewSessionId;
        SetCurrentSessionId(ShellSessionId);
      end;
    end;

    { Stream-reliability env-var overrides. Lets operators tune
      UC_EMPTY_RETRY_ATTEMPTS / UC_EMPTY_RETRY_BACKOFF_MS /
      UC_STREAM_IDLE_TIMEOUT_SEC / UC_TOOL_CALL_REPAIR per-run
      without rewriting config.json. Env wins over config; defaults
      from TConfig.Create win otherwise. }
    Cfg.StreamReliability := LoadStreamReliabilityFromEnv(Cfg.StreamReliability);

    if Args.Debug then
    begin
      SetLogLevel(llDebug);
      LogDebug('serve: --debug enabled (logging every request + body)');
    end;

    Provider := nil;
    if Cfg.DefaultProvider <> '' then
      if not NewDefaultProvider(Cfg, Provider, Err) then
        LogWarn('serve: no provider -- /v1/chat/completions will return 503 (%s)', [Err]);

    Reg := nil;
    if not Args.NoTools then
    begin
      Reg := TToolRegistry.Create;
      RegisterFSTools(Reg, (not Args.NoHashline) and Cfg.HashlineEnabled);
      RegisterShellTool(Reg);
      RegisterExecuteCodeTool(Reg);
      GSwitchRegistry := Reg;
      RegisterMemoryTools(Reg);
      RegisterKBTools(Reg);
      RegisterDelphiBuildTool(Reg);   { self-gates on a discovered RAD Studio }
      RegisterSessionSearchTool(Reg);
      if HasConfiguredWebSearchProvider(Cfg) then
        RegisterWebSearchTool(Reg)
      else
        LogWebSearchSkipOnce;
      if Cfg.WebFetchEnabled then RegisterWebFetchTool(Reg);
      if Cfg.WebFetchEnabled then RegisterMemoryFetchTool(Reg);
      { Off by default -- onboarding opt-in flips Cfg.VaultToolsEnabled.
        Without this branch, `pasclaw onboard` could report
        "vault_search / vault_get enabled" but the gateway / serve
        chat surface would still tell the user "no Code Vault tool". }
      if Cfg.VaultToolsEnabled then RegisterVaultTools(Reg);
      { OR-gate: byte cap OR reversible condensation both stash
        handles the model needs tool_output_get to retrieve. }
      if (Cfg.ToolOutputCap > 0) or Cfg.CondenseReversible then
        RegisterOutputCacheTool(Reg);
      { send_message self-gates on Cfg.Channels. Codex P2 on PR #230. }
      RegisterSendMessageTool(Reg);
      { advisor: listed while an advisor model is set (config.json's
        "advisor", or --advisor). }
      RegisterAdvisorTool(Reg, Cfg);
      { cron tool: opt-in (model-scheduled background jobs). Runs existing
        skills only; the running scheduler picks up its config edits live. }
      if Cfg.CronToolEnabled then RegisterCronTool(Reg);
      { project/task: opt-in, see Cmd.Gateway. }
      (* The SCREEN tool, always. It arranges windows in a browser --
         it does nothing at all without a desktop connected, and it is
         what the desktop shell's routing is built on. Gating it behind
         the board flag meant a fresh install answered "tile the open
         windows" with a model that had no way to do it. *)
      RegisterDesktopTool(Reg);
      { ui_tree / ui_click / ui_type: the desktop's own screen, read and
        worked by name. Listed only while a native desktop that offers its
        screen is connected (GET /v1/desktop/events?ui=1). }
      RegisterScreenTools(Reg);
      { screen_capture / screen_click / ...: the REAL screen. Nothing unless
        config.json's computer_use.enabled is on (off by default). }
      RegisterComputerUseTools(Reg, Cfg.ComputerUse);
      (* task/rule and agent: always for a standing agent's turn (a team
         is those tools; starting one is the opt-in), and for an ordinary
         chat's model only when its flag is on; project is every chat's.
         See Cmd.Gateway. *)
      RegisterProjectTools(Reg, not Cfg.DesktopToolsEnabled);
      RegisterAgentTools(Reg, not Cfg.AgentToolsEnabled);
      SetTeamActionsAllowed(Cfg.AgentToolsEnabled);
      SetClaimLeaseMinutes(Cfg.TeamsClaimLeaseMinutes);
      Skills := LoadSkillManifests(GetHome);
      { db_* connections first: RegisterSkills lists the db_* tools only when
        there is one. }
      SetDBConfigFromJSON(Cfg.DatabaseJSON);
      RegisterSkills(Reg, Skills);
      RegisterSkillManageTool(Reg, Cfg);
      RegisterSkillDisclosureTools(Reg, Cfg);
      if Length(Skills) > 0 then
        LogInfo('serve: loaded %d skill(s) from workspace/skills/', [Length(Skills)]);
    end;

    SetLength(MCPClients, 0);
    if (not Args.NoMCP) and (Reg <> nil) then
      MCPClients := ConnectMCPServers(Cfg, Reg)
    else if Reg <> nil then
      RegisterBuiltinDisclosureTools(Reg, Cfg);   { --no-mcp: tool_search only for built-in deferral }

    { Subagents (on by default): register spawn + background spawn tools so the
      served chat loop can fan out to the built-in general-purpose agent (and
      any configured subagents). No-op when subagents are disabled or there is
      no provider. Provider is captured at boot -- a later /v1/config provider
      swap won't repoint the subagent context (acceptable for v1). }
    if Reg <> nil then
      RegisterSubagentTools(Cfg, Provider, Reg, Cfg.DefaultModel);

    { Cron scheduler: serve had none before. Start it when crons exist OR
      the model can add them (cron_tool_enabled), so a cron the model
      schedules actually fires in this process. Codex P2 on PR #310. }
    Scheduler := nil;
    if (Reg <> nil) and ((Length(Cfg.Crons) > 0) or Cfg.CronToolEnabled) then
    begin
      Scheduler := TCronScheduler.Create(Cfg, Reg);
      { Its reloads after a config change keep this process's --profile. }
      Scheduler.Profile := ProfileName;
      Scheduler.Start;
    end;

    Server := TGatewayServer.Create(Cfg, Provider, Reg);
    Server.DebugIO := Args.Debug;
    Server.MaxIter := Args.MaxIter;
    Server.MaxIterPinned := Args.MaxIterSet;
    Server.SetMCPAllowMutating(Args.MCPAllowWrite);
    Server.SetMCPAskAgent(Args.MCPAskAgent);

    { Optional companion listener dedicated to /mcp. When MCPPort is
      0 the main listener already serves /mcp alongside /v1/* on one
      port -- "live alongside the OpenAI-compat API". When non-zero,
      we spin a second TGatewayServer in MCP-only mode on that port
      so heavy /v1/responses streaming load can't compete with MCP
      requests for Indy worker threads. Both listeners share the
      same tool registry so they see exactly the same memory_search
      / kb_search / session_search results -- one source of truth. }
    MCPServer := nil;
    if Args.MCPPort > 0 then
    begin
      MCPServer := TGatewayServer.Create(Cfg, Provider, Reg);
      MCPServer.DebugIO := Args.Debug;
      MCPServer.SetMCPAllowMutating(Args.MCPAllowWrite);
      MCPServer.SetMCPAskAgent(Args.MCPAskAgent);
      { Its ask_agent turns run on the main gateway: their permission asks
        are answered there, and its Stop is what waits for them. }
      MCPServer.SetMCPAskAgentHost(Server);
      MCPServer.SetMCPOnly(True);
    end;
    try
      (* A port that cannot be had is one line and exit 1, as for `pasclaw
         gateway`. It was an unhandled exception: on Windows the bare
         "Exception EIdCouldNotBindSocket ... Could not bind socket", and
         the MCP servers still connecting were cut off by the exit. *)
      if not StartGatewayListener(Server, Args.Addr, Args.Port, '', 'pasclaw serve') then
        Exit(1);
      { Same announcement `pasclaw gateway` makes -- see Cmd.Gateway. }
      WriteGatewayRunFile(GetHome, Args.Addr, Args.Port, GetEffectiveGatewayToken(Cfg), FormatVersion);
      InstallStopSignalHandler;   { Ctrl-C / SIGTERM -> WaitForStop returns -> the finally runs }
      if (MCPServer <> nil) and
         not StartGatewayListener(MCPServer, Args.Addr, Args.MCPPort, ' (--mcp-port)',
                                  'pasclaw serve') then
        Exit(1);

      BaseURL := Format('http://%s:%d/v1', [Args.Addr, Args.Port]);

      (* Startup banner. Grouped by what an operator actually needs to
         know, in descending order of consequence: identity, endpoints,
         exposure, then how to call it. The old form was a flat list of
         eight `key: value` lines in which "auth is off" appeared as
         just another [info] between two subsystem notices; anything
         security-relevant now gets its own block and its own colour. *)
      PrintLn;
      PrintLn(Ansi.Bold + '  PasClaw ' + FormatVersion + Ansi.Reset +
              Ansi.Dim + '  ready' + Ansi.Reset);
      PrintLn;
      PrintLn('  ' + Ansi.Dim + 'API  ' + Ansi.Reset + BaseURL +
              Ansi.Dim + '   OpenAI-compatible' + Ansi.Reset);
      if MCPServer <> nil then
        PrintLn(Format('  %sMCP  %shttp://%s:%d/mcp%s   dedicated listener%s',
                       [Ansi.Dim, Ansi.Reset, Args.Addr, Args.MCPPort,
                        Ansi.Dim, Ansi.Reset]))
      else
        PrintLn(Format('  %sMCP  %shttp://%s:%d/mcp%s   on the main port%s',
                       [Ansi.Dim, Ansi.Reset, Args.Addr, Args.Port,
                        Ansi.Dim, Ansi.Reset]));
      PrintLn('  ' + Ansi.Dim + 'Model' + Ansi.Reset + ' ' + Cfg.DefaultModel +
              Ansi.Dim + Format('   max %d iteration(s) per turn', [Args.MaxIter]) +
              Ansi.Reset);
      PrintLn;

      { Exposure block. Two independent switches an operator can get
        wrong, stated as what is currently true rather than as a flag
        reference. }
      (* No token (none set, or a ${VAR} marker whose variable is not
         set): no bearer is asked for. Who that leaves the API open to
         depends on the address -- this machine, or everyone who can
         reach it. *)
      case GatewayAuthState(Cfg) of
        gasOpen:
          begin
            PrintLn('  ' + Ansi.Yellow + 'Unauthenticated' + Ansi.Reset +
                    ' -- ' + NoTokenExposure(Args.Addr) + '.');
            PrintLn('  ' + Ansi.Dim +
                    'Set gateway.token in config.json or $PASCLAW_GATEWAY_TOKEN to require a bearer.' +
                    Ansi.Reset);
          end;
      else
        PrintLn('  ' + Ansi.Green + 'Bearer auth required' + Ansi.Reset +
                Ansi.Dim + ' on /v1/* and /mcp.' + Ansi.Reset);
      end;
      if Args.MCPAllowWrite then
        PrintLn('  ' + Ansi.Yellow + 'Mutating tools exposed' + Ansi.Reset +
                ' to MCP clients (--mcp-allow-write).')
      else
        PrintLn('  ' + Ansi.Dim +
                'MCP exposes read-only tools; --mcp-allow-write enables the rest.' +
                Ansi.Reset);
      if Args.MCPAskAgent then
        PrintLn('  ' + Ansi.Yellow + 'ask_agent on' + Ansi.Reset +
                ': MCP clients can run agent turns (--no-mcp-ask-agent turns it off).')
      else
        PrintLn('  ' + Ansi.Dim + 'ask_agent off (--no-mcp-ask-agent / gateway.mcp_ask_agent).' +
                Ansi.Reset);
      PrintLn;

      PrintLn('  ' + Ansi.Dim + 'Relay worker token ' + Ansi.Reset +
              Ansi.Cyan + Server.RelayToken + Ansi.Reset +
              Ansi.Dim + '   new each start; unlocks /v1/relay/* only' + Ansi.Reset);
      PrintLn;

      PrintLn('  ' + Ansi.Dim + 'Try it' + Ansi.Reset);
      PrintLn('    curl ' + BaseURL + '/chat/completions \');
      PrintLn('      -H "Content-Type: application/json" \');
      PrintLn('      -d ''{"model":"' + Cfg.DefaultModel +
              '","messages":[{"role":"user","content":"hi"}]}''');
      PrintLn('    ' + Ansi.Dim + 'python: OpenAI(base_url="' + BaseURL +
              '", api_key="sk-pasclaw")' + Ansi.Reset);
      PrintLn;
      PrintLn(Ansi.Dim + '  Ctrl-C to stop.' + Ansi.Reset);

      Server.WaitForStop;
    finally
      RemoveGatewayRunFile(GetHome);
      (* A stop that cannot finish (a turn still waiting on its model) is
         cut short: one signal is enough. See ArmStopWatchdog. *)
      if StopRequested then ArmStopWatchdog(StopGraceMs);
      (* What the agent's shells started -- a dev server left running with
         & or shell_background -- does not outlive the gateway. A command
         still running in a turn ends with it, so that turn can finish. *)
      StopAllAgentProcesses;
      Server.Stop;
      if MCPServer <> nil then MCPServer.Stop;
      Server.Free;
      if MCPServer <> nil then MCPServer.Free;
      { Stop the cron thread before tearing down the registry it fires
        jobs through (Free -> Destroy joins the thread). }
      if Scheduler <> nil then Scheduler.Free;
      FreeMCPClients(MCPClients);
      GSwitchRegistry := nil;
      if Reg <> nil then Reg.Free;
    end;

    Result := 0;
  finally
    { Tear down the one shell container (no-op for local / unset). }
    if ShellSessionId <> '' then CloseShellSession(ShellSessionId);
    Cfg.Free;
  end;
end;

end.
