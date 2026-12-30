(*
  Gateway - starts the HTTP gateway, and optionally the Telegram channel
  alongside it. Blocks until SIGINT / Ctrl-C, then shuts down cleanly.

    pasclaw gateway                                 # just the HTTP API
    pasclaw gateway --telegram --token <BOT_TOKEN>  # API + Telegram bot
    pasclaw gateway --addr 0.0.0.0 --port 8088      # listen on all ifaces

  The HTTP API is documented in src/pkg/gateway/PasClaw.Gateway.Server.pas.
*)
unit PasClaw.Cmd.Gateway;
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

uses
  PasClaw.Gateway.Server;

function Cmd_Gateway_Run(const Argv: array of string): Integer;

(* Start one of a gateway's listeners. A port that cannot be had -- in use,
   a bad address, or no TCP/IP at all (a Windows XP live CD answered
   WSAESOCKTNOSUPPORT) -- is a one-line error naming the address, the port
   and What (the flag, e.g. ' (--mcp-port)'), and False: the caller exits
   1. Not an unhandled-exception dump. When this home's run file names a
   PasClaw that is still serving on that port, the error says so. Cmd is
   the command the error is filed under. Shared with `pasclaw serve`. *)
function StartGatewayListener(Srv: TGatewayServer; const Addr: string;
  Port: Integer; const What, Cmd: string): Boolean;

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
  PasClaw.Tools.Cron,             { cron tool -- gated on cron_tool_enabled }
  PasClaw.Projects.Tools,         { project / task -- the desktop board }
  PasClaw.Desktop.Screen,   { RegisterScreenTools }
  PasClaw.Tools.ComputerUse,   { RegisterComputerUseTools }
  PasClaw.Projects.Store,         { SetClaimLeaseMinutes }
  PasClaw.Agents.Tools,           { agent -- standing agents and their mailbox }
  PasClaw.Gateway.Desktop,        { SetAppsOrigin -- the apps listener's origin }
  PasClaw.Apps,                   { SetFrameParentOrigin -- who may frame apps }
  PasClaw.Tools.WebSearch,
  PasClaw.Search.Factory,
  PasClaw.Tools.WebFetch,
  PasClaw.Tools.MemoryFetch,
  PasClaw.Tools.Vault,
  PasClaw.Tools.OutputCache,
  PasClaw.Tools.Sandbox,
  PasClaw.Shell.Backend,    { TShellBackendKind + StartShellSession /
                              SetCurrentSessionId / CloseShellSession --
                              one container per gateway process }
  PasClaw.Shell.Backend.Factory,  { InstallShellBackend }
  PasClaw.Session.Store,    { NewSessionId for the shell session id }
  PasClaw.MCP.Bridge,
  PasClaw.Skills.Loader,
  PasClaw.Tools.DB,
  PasClaw.Skills.Manage,
  PasClaw.Skills.Disclosure,
  PasClaw.Cron.Scheduler,
  PasClaw.Stream.Reliability,
  PasClaw.Agent.SubagentBg,   { RegisterSubagentTools -- spawn on the gateway loop }
  PasClaw.Agent.Advisor,      { advisor tool + --advisor / --no-advisor }
  PasClaw.Channels.Telegram,
  PasClaw.Channels.LINE,
  PasClaw.Channels.WhatsApp,
  PasClaw.Channels.Matrix,
  PasClaw.Channels.IRC,
  {$IFNDEF FREEPASCALOS}     { FreePascalOS: no OpenSSL for SMTP/IMAP over TLS }
  PasClaw.Channels.Email,
  {$ENDIF}
  PasClaw.Config.Profile,   { ResolveProfileName -- the boot-vs-binding check }
  PasClaw.Utils;            { ReadFileText }

type
  TGwArgs = record
    Addr:        string;
    Port:        Integer;
    Telegram:    Boolean;
    Token:       string;
    Line:        Boolean;
    LineToken:   string;
    LineSecret:  string;
    WhatsApp:    Boolean;
    WAToken:     string;
    WAPhoneId:   string;
    WAVerify:    string;
    WASecret:    string;
    Matrix:      Boolean;
    MatrixHome:  string;
    MatrixToken: string;
    IRC:         Boolean;
    IRCServer:   string;
    IRCPort:     Integer;
    IRCNick:     string;
    IRCChannel:  string;
    IRCPassword: string;
    Email:       Boolean;
    NoMCP:       Boolean;
    { --max-iter N: the step limit of one turn, as on `pasclaw serve`.
      Not given, config's max_iterations decides, else the gateway's 25. }
    MaxIter:     Integer;
    MaxIterSet:  Boolean;
    NoTools:     Boolean;
    NoHashline:  Boolean;
    { Inbound MCP server. Same shape as Cmd.Serve -- 0 means /mcp is
      mounted on the main listener alongside /v1/*; >0 spawns a
      second listener bound to that port serving /mcp only. Both
      share the gateway's tool registry so memory_search /
      kb_search / session_search are one source of truth. }
    MCPPort:        Integer;
    { --apps-port: a second listener that serves generated app content from
      its OWN ORIGIN, so an app cannot read the desktop's stored token. }
    AppsPort:       Integer;
    MCPAllowWrite:  Boolean;
    { Offer the ask_agent tool on /mcp (an MCP host asks the agent and
      gets its answer): gateway.mcp_ask_agent, default on; --mcp-ask-agent
      / --no-mcp-ask-agent override it. Independent of --mcp-allow-write;
      see TMCPServerCore.SetAskAgent. }
    MCPAskAgent:    Boolean;
  end;

var
  { The profile this gateway process actually booted under. Only used to
    tell the operator when a runtime switch lands somewhere that wanted a
    different one -- see RepointSandbox. }
  GBootProfile: string = '';

var
  { The process's tool registry while it lives, for RepointSandbox. }
  GSwitchRegistry: TToolRegistry = nil;

procedure RepointSandbox(const NewRoot: string; var Note: string);
var
  Cfg: TConfig;
  Bound, Running: string;
begin
  ForceDirectories(NewRoot);
  Cfg := LoadConfig;
  ConfigureSandbox(Cfg.Sandbox, NewRoot);
  { The workspace's config may set restrict_to_workspace differently:
    execute_code's description follows what is now in force. }
  RefreshExecuteCodeTool(GSwitchRegistry);
  (* A workspace can name the profile it works under, but a profile is
     resolved once at boot: it decides the tool list and the model, which
     in-flight requests are already holding. Rather than swap those
     underneath them, say plainly that the binding is not in effect --
     silently running business B under business A's profile is the
     failure worth avoiding. *)
  Bound := ResolveProfileName(ReadFileText(GetConfigPath), '');
  if (Bound <> '') and (Bound <> GBootProfile) then
  begin
    if GBootProfile = '' then Running := '(none)' else Running := GBootProfile;
    LogWarn('workspace: this workspace is bound to profile "%s" but the ' +
            'gateway is running under "%s" -- restart the gateway (or run ' +
            'a second one) for the binding to take effect',
            [Bound, Running]);
    { And to whoever switched: the log is not where a click looks. }
    if GBootProfile = '' then Running := 'no profile'
    else Running := 'the "' + GBootProfile + '" profile';
    Note := Format('this workspace works under the "%s" profile, but the ' +
                   'gateway started under %s -- restart it for the profile ' +
                   'to apply', [Bound, Running]);
  end;
end;

function ParseGw(const Argv: array of string; const Cfg: TConfig): TGwArgs;
var
  i: Integer;
begin
  Result.Addr       := Cfg.Gateway.BindAddr;
  Result.Port       := Cfg.Gateway.Port;
  Result.Telegram   := False;
  Result.Token      := GetEnvironmentVariable('PASCLAW_TELEGRAM_TOKEN');
  Result.Line       := False;
  Result.LineToken  := GetEnvironmentVariable('PASCLAW_LINE_TOKEN');
  Result.LineSecret := GetEnvironmentVariable('PASCLAW_LINE_SECRET');
  Result.WhatsApp   := False;
  Result.WAToken    := GetEnvironmentVariable('PASCLAW_WHATSAPP_TOKEN');
  Result.WAPhoneId  := GetEnvironmentVariable('PASCLAW_WHATSAPP_PHONE_ID');
  Result.WAVerify   := GetEnvironmentVariable('PASCLAW_WHATSAPP_VERIFY_TOKEN');
  Result.WASecret   := GetEnvironmentVariable('PASCLAW_WHATSAPP_APP_SECRET');
  Result.Matrix     := False;
  Result.MatrixHome := GetEnvironmentVariable('PASCLAW_MATRIX_HOMESERVER');
  Result.MatrixToken := GetEnvironmentVariable('PASCLAW_MATRIX_TOKEN');
  Result.IRC        := False;
  Result.Email      := False;
  Result.IRCServer  := GetEnvironmentVariable('PASCLAW_IRC_SERVER');
  Result.IRCPort    := StrToIntDef(GetEnvironmentVariable('PASCLAW_IRC_PORT'), 6667);
  Result.IRCNick    := GetEnvironmentVariable('PASCLAW_IRC_NICK');
  Result.IRCChannel := GetEnvironmentVariable('PASCLAW_IRC_CHANNEL');
  Result.IRCPassword := GetEnvironmentVariable('PASCLAW_IRC_PASSWORD');
  Result.NoMCP         := False;
  Result.MaxIter       := 0;
  Result.MaxIterSet    := False;
  Result.NoTools       := False;
  Result.NoHashline    := False;
  Result.MCPPort       := 0;
  Result.AppsPort      := 0;
  Result.MCPAllowWrite := False;
  Result.MCPAskAgent   := Cfg.Gateway.MCPAskAgent;
  i := 0;
  while i <= High(Argv) do
  begin
    if Argv[i] = '--addr'         then begin if i < High(Argv) then Result.Addr     := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--port'         then begin if i < High(Argv) then Result.Port     := StrToIntDef(Argv[i + 1], Result.Port); Inc(i, 2); Continue; end;
    if Argv[i] = '--telegram'     then begin Result.Telegram   := True; Inc(i); Continue; end;
    if Argv[i] = '--token'        then begin if i < High(Argv) then Result.Token    := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--line'         then begin Result.Line       := True; Inc(i); Continue; end;
    if Argv[i] = '--line-token'   then begin if i < High(Argv) then Result.LineToken  := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--line-secret'  then begin if i < High(Argv) then Result.LineSecret := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--whatsapp'         then begin Result.WhatsApp  := True; Inc(i); Continue; end;
    if Argv[i] = '--whatsapp-token'   then begin if i < High(Argv) then Result.WAToken   := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--whatsapp-phone'   then begin if i < High(Argv) then Result.WAPhoneId := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--whatsapp-verify'  then begin if i < High(Argv) then Result.WAVerify  := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--whatsapp-secret'  then begin if i < High(Argv) then Result.WASecret  := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--matrix'          then begin Result.Matrix      := True; Inc(i); Continue; end;
    if Argv[i] = '--matrix-homeserver' then begin if i < High(Argv) then Result.MatrixHome  := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--matrix-token'    then begin if i < High(Argv) then Result.MatrixToken := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--irc'             then begin Result.IRC         := True; Inc(i); Continue; end;
    if Argv[i] = '--irc-server'      then begin if i < High(Argv) then Result.IRCServer   := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--irc-port'        then begin if i < High(Argv) then Result.IRCPort     := StrToIntDef(Argv[i + 1], Result.IRCPort); Inc(i, 2); Continue; end;
    if Argv[i] = '--irc-nick'        then begin if i < High(Argv) then Result.IRCNick     := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--irc-channel'     then begin if i < High(Argv) then Result.IRCChannel  := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--irc-password'    then begin if i < High(Argv) then Result.IRCPassword := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--email'        then begin Result.Email      := True; Inc(i); Continue; end;
    if Argv[i] = '--no-mcp'       then begin Result.NoMCP      := True; Inc(i); Continue; end;
    if Argv[i] = '--max-iter'     then begin if i < High(Argv) then begin Result.MaxIter := StrToIntDef(Argv[i + 1], 0); Result.MaxIterSet := Result.MaxIter >= 1; end; Inc(i, 2); Continue; end;
    if Argv[i] = '--no-tools'     then begin Result.NoTools    := True; Inc(i); Continue; end;
    if Argv[i] = '--no-hashline'  then begin Result.NoHashline := True; Inc(i); Continue; end;
    if Argv[i] = '--mcp-port'     then begin if i < High(Argv) then Result.MCPPort := StrToIntDef(Argv[i + 1], 0); Inc(i, 2); Continue; end;
    if Argv[i] = '--apps-port'    then begin if i < High(Argv) then Result.AppsPort := StrToIntDef(Argv[i + 1], 0); Inc(i, 2); Continue; end;
    if Argv[i] = '--mcp-allow-write' then begin Result.MCPAllowWrite := True; Inc(i); Continue; end;
    if Argv[i] = '--mcp-ask-agent'   then begin Result.MCPAskAgent   := True; Inc(i); Continue; end;
    if Argv[i] = '--no-mcp-ask-agent' then begin Result.MCPAskAgent  := False; Inc(i); Continue; end;
    Inc(i);
  end;
end;

function StartGatewayListener(Srv: TGatewayServer; const Addr: string;
  Port: Integer; const What, Cmd: string): Boolean;
var
  Info: TGatewayRunInfo;
  Why: string;
begin
  Result := False;
  try
    Srv.Start(Addr, Port);
    Result := True;
  except
    on E: Exception do
    begin
      Why := StringReplace(StringReplace(Trim(E.Message), #13#10, ' -- ', [rfReplaceAll]),
                           #10, ' -- ', [rfReplaceAll]);
      { The usual reason: a gateway or `serve` of this home is still up
        (a desktop or Studio started one, or an earlier run never exited).
        Our own run file is skipped -- the main listener writes one before
        a second listener fails. }
      if ReadGatewayRunFile(GetHome, Info) and (Info.Port = Port) and
         (Info.Pid <> CurrentProcessId) then
        Why := Why + Format(' -- PasClaw (pid %d) is already serving on this port; ' +
                            'stop it, or pick another port', [Info.Pid]);
      PrintErr(FormatCLIError(Format('cannot listen on %s:%d%s: %s',
        [Addr, Port, What, Why]), Cmd));
    end;
  end;
end;

function StartListener(Srv: TGatewayServer; const Addr: string; Port: Integer;
  const What: string): Boolean;
begin
  Result := StartGatewayListener(Srv, Addr, Port, What, 'pasclaw gateway');
end;

function Cmd_Gateway_Run(const Argv: array of string): Integer;
var
  Cfg: TConfig;
  Args: TGwArgs;
  Provider: ILLMProvider;
  Err: string;
  Reg: TToolRegistry;
  MCPClients: TMCPClientList;
  Server, MCPServer, AppsServer: TGatewayServer;
  Telegram: TTelegramChannel;
  Line: TLineBot;
  WhatsApp: TWhatsAppBot;
  Matrix:   TMatrixBot;
  IRC:      TIRCBot;
  {$IFNDEF FREEPASCALOS}
  Email:    TEmailChannel;
  {$ENDIF}
  Scheduler: TCronScheduler;
  Skills: TSkillSpecArray;
  KindSelected: TShellBackendKind;
  BackendDesc, ShellSessionId: string;
  ProfileName: string;
  pi: Integer;
  AdvisorSpec: string;
  NoAdvisor: Boolean;
begin
  { Pre-scan for --profile so LoadConfig sees it. Profile selection
    has its own precedence chain (CLI > PASCLAW_PROFILE > config.json
    "profile" field); passing '' here lets LoadConfig fall through to
    the env/config-json layers. PR #291. }
  ProfileName := '';
  for pi := 0 to High(Argv) - 1 do
    if Argv[pi] = '--profile' then
    begin
      ProfileName := Argv[pi + 1];
      Break;
    end;
  Cfg := LoadConfig(ProfileName);
  { What this process actually resolved, so a later workspace switch can
    say whether the new workspace's binding is in effect. }
  GBootProfile := ResolveProfileName(ReadFileText(GetConfigPath), ProfileName);
  { Default the working directory to $PASCLAW_HOME/workspace -- the dir the
    web UI Files tab browses -- rather than the launch CWD, so a relative
    write_file("index.html") lands where the operator sees it. An explicit
    sandbox.workspace still wins. }
  if Trim(Cfg.Sandbox.Workspace) <> '' then
    ConfigureSandbox(Cfg.Sandbox, '')
  else
  begin
    { Ensure the default work area exists so shell_exec can start there too. }
    ForceDirectories(IncludeTrailingPathDelimiter(GetHome) + ActiveWorkspaceName);
    ConfigureSandbox(Cfg.Sandbox, IncludeTrailingPathDelimiter(GetHome) + ActiveWorkspaceName);
  end;
  { A runtime workspace switch must repoint the sandbox too, or the Files
    browser and shell cwd keep serving the OLD workspace. Mirrors the
    startup logic: an explicit sandbox.workspace still wins. }
  if Trim(Cfg.Sandbox.Workspace) = '' then
    OnWorkspaceSwitched := RepointSandbox;
  ShellSessionId := '';
  try
    Args := ParseGw(Argv, Cfg);
    { The advisor: config, then --advisor / --no-advisor, for every request
      this process serves. }
    if not (ParseAdvisorFlags(Argv, AdvisorSpec, NoAdvisor, Err) and
            ApplyAdvisorFlags(Cfg, AdvisorSpec, NoAdvisor, Err)) then
    begin
      PrintErr(FormatCLIError(Err, 'pasclaw gateway'));
      Exit(2);
    end;
    { Install the configured shell backend so shell_exec / execute_code run
      where the operator asked -- including docker. The gateway uses ONE
      container for the whole process (like the TUI): every request /
      channel message shares it, since there's no per-request session
      lifecycle here. That's coarser than per-tenant isolation but it hosts
      the docker backend honestly instead of falling through to the host.
      Skipped under --no-tools (no shell dispatch). }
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
      { Lazy docker (PR #286): allocate the gateway's single session id and
        point shell_exec/execute_code at it, but spawn the container on first
        use (TDockerShellBackend.Exec) instead of here -- the gateway starts
        instantly even when Docker is down/slow, and Docker errors surface on
        the first shell tool call. The finally still tears it down (no-op if
        never spawned). }
      if KindSelected = sbDocker then
      begin
        ShellSessionId := NewSessionId;
        SetCurrentSessionId(ShellSessionId);
      end;
    end;

    { Stream-reliability env-var overrides -- see Cmd.Serve for the
      same shape. Env wins over config; defaults from TConfig.Create
      win otherwise. }
    Cfg.StreamReliability := LoadStreamReliabilityFromEnv(Cfg.StreamReliability);

    Provider := nil;
    if Cfg.DefaultProvider <> '' then
      if not NewDefaultProvider(Cfg, Provider, Err) then
        LogWarn('gateway: no provider -- /v1/chat will return 503 (%s)', [Err]);

    Reg := nil;
    if not Args.NoTools then
    begin
      Reg := TToolRegistry.Create;
      RegisterFSTools(Reg, not Args.NoHashline);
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
        "vault_search / vault_get enabled" but the gateway / web UI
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
      if Cfg.CronToolEnabled then RegisterCronTool(Reg);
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
      (* project -- every chat's: it builds the user's apps (action="app")
         and carries the app rules. task/rule -- the BOARD -- and agent,
         the mailbox between standing agents: a standing agent always has
         them, since a team is those tools and starting one is the
         operator's opt-in. The flags decide whether an ORDINARY chat's
         model has those too -- managing the board, creating colleagues --
         which stays opt-in; off, it finds them with tool_search and is
         asked before it uses one. *)
      RegisterProjectTools(Reg, not Cfg.DesktopToolsEnabled);
      RegisterAgentTools(Reg, not Cfg.AgentToolsEnabled);
      { Same flag gates the desktop tool's team_up: seeding standing
        agents is agent-tool territory, not window management. }
      SetTeamActionsAllowed(Cfg.AgentToolsEnabled);
      { How long an agent's claim on a task lasts untouched; the team tick
        hands back what a dead run was holding. }
      SetClaimLeaseMinutes(Cfg.TeamsClaimLeaseMinutes);
      Skills := LoadSkillManifests(GetHome);
      { db_* connections first: RegisterSkills lists the db_* tools only when
        there is one. }
      SetDBConfigFromJSON(Cfg.DatabaseJSON);
      RegisterSkills(Reg, Skills);
      RegisterSkillManageTool(Reg, Cfg);
      RegisterSkillDisclosureTools(Reg, Cfg);
      if Length(Skills) > 0 then
        LogInfo('gateway: loaded %d skill(s) from workspace/skills/', [Length(Skills)]);
    end;

    SetLength(MCPClients, 0);
    if (not Args.NoMCP) and (Reg <> nil) then
      MCPClients := ConnectMCPServers(Cfg, Reg)
    else if Reg <> nil then
      { --no-mcp skipped the only call that registers tool_search and
        defers the built-in long tail, so every request carried all 36
        tool schemas (28.5 KB) instead of 19 (15.7 KB). Same fix the
        CLI's ConnectMCP already had. The --no-mcp entry registers it
        only for built-in deferral and without MCP-server state (Codex
        P2 on #615). }
      RegisterBuiltinDisclosureTools(Reg, Cfg);

    { Subagents (on by default): register spawn + background spawn tools so the
      gateway chat loop (web UI / /v1/chat / OpenAI-compat) can fan out to the
      built-in general-purpose agent (and any configured subagents). No-op when
      disabled or no provider. Provider captured at boot -- a later /v1/config
      provider swap won't repoint the subagent context (acceptable for v1). }
    if Reg <> nil then
      RegisterSubagentTools(Cfg, Provider, Reg, Cfg.DefaultModel);

    { The scheduler always runs in the gateway: besides the crons (and
      the ones the cron tool or the settings page add later), it runs the
      nightly maintenance pass (maintenance.auto, at maintenance.at), and
      a setting turned on later has to find it running. A tick is a
      config mtime check every 30 s. With --no-tools there is no registry:
      it still runs, for the pass, and says so for a skill job.

      It re-reads config.json under the profile this process booted with,
      so the pass runs with the gateway's settings, not the bare file's.
      Made here, started once the listeners are up (below): a gateway
      that cannot bind its port exits without having begun a pass. }
    Scheduler := TCronScheduler.Create(Cfg, Reg);
    Scheduler.Profile := GBootProfile;
    Scheduler.NightlyMaintenance := True;

    Server := TGatewayServer.Create(Cfg, Provider, Reg);
    { Create took config's max_iterations; the flag wins over it. }
    if Args.MaxIterSet then
    begin
      Server.MaxIter := Args.MaxIter;
      Server.MaxIterPinned := True;
    end;
    Server.SetMCPAllowMutating(Args.MCPAllowWrite);
    Server.SetMCPAskAgent(Args.MCPAskAgent);
    { This process connects the MCP servers, so a server a saved config
      adds or turns on can connect at once (PUT /v1/config). }
    Server.SetMCPLive((not Args.NoMCP) and (Reg <> nil));
    { Optional /mcp companion listener. See the long-form comment in
      Cmd.Serve for the same wiring -- one source of truth for the
      tool registry, two HTTP listeners when isolation matters. }
    MCPServer := nil;
    if Args.MCPPort > 0 then
    begin
      MCPServer := TGatewayServer.Create(Cfg, Provider, Reg);
      MCPServer.SetMCPAllowMutating(Args.MCPAllowWrite);
      MCPServer.SetMCPAskAgent(Args.MCPAskAgent);
      { Its ask_agent turns run on the main gateway: their permission asks
        are answered there, and its Stop is what waits for them. }
      MCPServer.SetMCPAskAgentHost(Server);
      MCPServer.SetMCPOnly(True);
    end;
    (* Optional apps origin. Generated apps are model-authored code; served
       from the main port they are same-origin with /desktop and can read the
       operator's token out of its localStorage. A second port is a second
       origin, which is the actual fix -- separate storage, no reach into the
       desktop's DOM, and postMessage still crosses freely. *)
    AppsServer := nil;
    if Args.AppsPort > 0 then
    begin
      AppsServer := TGatewayServer.Create(Cfg, Provider, Reg);
      AppsServer.SetAppsOnly(True);
    end;
    Telegram := nil;
    Line     := nil;
    WhatsApp := nil;
    Matrix   := nil;
    IRC      := nil;
    {$IFNDEF FREEPASCALOS}
    Email    := nil;
    {$ENDIF}
    try
      if Args.Line then
      begin
        if (Args.LineToken = '') or (Args.LineSecret = '') then
        begin
          LogError('line: need both --line-token / $PASCLAW_LINE_TOKEN and ' +
                   '--line-secret / $PASCLAW_LINE_SECRET');
          Exit(1);
        end;
        Line := TLineBot.Create(Args.LineToken, Args.LineSecret,
                                Cfg, Provider, Reg);
        Server.MountWebhook('/webhooks/line', Line.HandleWebhook);
      end;

      if Args.WhatsApp then
      begin
        if (Args.WAToken = '') or (Args.WAPhoneId = '') or
           (Args.WAVerify = '') or (Args.WASecret = '') then
        begin
          LogError('whatsapp: need all four -- --whatsapp-token / ' +
                   '$PASCLAW_WHATSAPP_TOKEN, --whatsapp-phone / ' +
                   '$PASCLAW_WHATSAPP_PHONE_ID, --whatsapp-verify / ' +
                   '$PASCLAW_WHATSAPP_VERIFY_TOKEN, --whatsapp-secret / ' +
                   '$PASCLAW_WHATSAPP_APP_SECRET');
          Exit(1);
        end;
        WhatsApp := TWhatsAppBot.Create(Args.WAToken, Args.WAPhoneId,
                                         Args.WAVerify, Args.WASecret,
                                         Cfg, Provider, Reg);
        Server.MountWebhook('/webhooks/whatsapp', WhatsApp.HandleWebhook);
      end;

      if Args.Matrix then
      begin
        if (Args.MatrixHome = '') or (Args.MatrixToken = '') then
        begin
          LogError('matrix: need --matrix-homeserver / $PASCLAW_MATRIX_HOMESERVER ' +
                   'and --matrix-token / $PASCLAW_MATRIX_TOKEN');
          Exit(1);
        end;
        Matrix := TMatrixBot.Create(Args.MatrixHome, Args.MatrixToken,
                                     Cfg, Provider, Reg);
        Matrix.Start;
      end;

      if Args.IRC then
      begin
        if (Args.IRCServer = '') or (Args.IRCNick = '') then
        begin
          LogError('irc: need --irc-server / $PASCLAW_IRC_SERVER and ' +
                   '--irc-nick / $PASCLAW_IRC_NICK');
          Exit(1);
        end;
        IRC := TIRCBot.Create(Args.IRCServer, Args.IRCPort,
                               Args.IRCNick, Args.IRCChannel, Args.IRCPassword,
                               Cfg, Provider, Reg);
        IRC.Start;
      end;

      if Args.Email then
      begin
        {$IFDEF FREEPASCALOS}
        LogError('email: the email channel is not available on FreePascalOS ' +
                 '(SMTP and IMAP over TLS need OpenSSL, which it does not have)');
        Exit(1);
        {$ELSE}
        Email := TEmailChannel.Create(Cfg, Provider, Reg);
        Email.Spawn;  { runs Email.Run on a dedicated TThread }
        {$ENDIF}
      end;

      if not StartListener(Server, Args.Addr, Args.Port, '') then Exit(1);
      { Announce ourselves to clients on this machine: `pasclaw status`,
        `pasclaw agent --attach`, `pasclaw tui --attach` read this file.
        Removed in the finally below; a crash leaves it, and readers
        treat a dead pid as absent. }
      WriteGatewayRunFile(GetHome, Args.Addr, Args.Port, GetEffectiveGatewayToken(Cfg), FormatVersion);
      InstallStopSignalHandler;   { Ctrl-C / SIGTERM -> WaitForStop returns -> the finally runs }
      if (MCPServer <> nil) and
         not StartListener(MCPServer, Args.Addr, Args.MCPPort, ' (--mcp-port)') then Exit(1);
      if AppsServer <> nil then
      begin
        if not StartListener(AppsServer, Args.Addr, Args.AppsPort, ' (--apps-port)') then Exit(1);
        { The desktop needs to know where to point its iframes. Publishing it
          here rather than letting the client guess means a mismatch is a
          visible configuration error, not a silent fallback to the insecure
          same-origin arrangement. }
        SetAppsOrigin(Format('http://%s:%d', [Args.Addr, Args.AppsPort]));
        { ...and tell the app listener which origin may frame its content,
          or its own frame-ancestors rule would lock the desktop out of
          displaying the apps it owns. Both follow the name the browser
          used: a desktop opened as localhost frames apps from
          localhost:<apps-port>, one opened by LAN address from that
          address. The --addr forms are the fallback for a request with
          no Host. }
        SetAppsPort(Args.AppsPort);
        SetFrameParentOrigin(Format('http://%s:%d', [Args.Addr, Args.Port]));
        SetFrameParentPort(Args.Port);
      end;

      { Every listener is up: the crons and the nightly pass may start. }
      Scheduler.Start;

      PrintLn(Ansi.Bold + 'Gateway up.' + Ansi.Reset);
      PrintLn(Format('  http://%s:%d/v1/health', [Args.Addr, Args.Port]));
      PrintLn(Format('  http://%s:%d/v1/tools',  [Args.Addr, Args.Port]));
      PrintLn(Format('  POST http://%s:%d/v1/chat   {"message":"..."}',
                     [Args.Addr, Args.Port]));
      if AppsServer <> nil then
        PrintLn(Format('  http://%s:%d/apps/   (apps origin -- generated apps served here)',
                       [Args.Addr, Args.AppsPort]));
      if MCPServer <> nil then
        PrintLn(Format('  POST http://%s:%d/mcp   (dedicated MCP listener)',
                       [Args.Addr, Args.MCPPort]))
      else
        PrintLn(Format('  POST http://%s:%d/mcp   (alongside /v1/*)',
                       [Args.Addr, Args.Port]));
      if Args.MCPAskAgent then
        PrintLn('    ' + Ansi.Yellow + 'ask_agent on' + Ansi.Reset +
                ' -- MCP clients can run agent turns (--no-mcp-ask-agent turns it off)');
      if Args.Line then
        PrintLn(Format('  POST http://%s:%d/webhooks/line   (LINE platform)',
                       [Args.Addr, Args.Port]));
      if Args.WhatsApp then
        PrintLn(Format('  ANY http://%s:%d/webhooks/whatsapp   (WhatsApp Cloud)',
                       [Args.Addr, Args.Port]));
      if Args.Matrix then
        PrintLn('  matrix sync ' + Args.MatrixHome + '  (Matrix homeserver)');
      if Args.IRC then
        PrintLn(Format('  irc %s:%d %s joining %s',
                       [Args.IRCServer, Args.IRCPort, Args.IRCNick, Args.IRCChannel]));
      PrintLn('');
      PrintLn(Ansi.Bold + 'Relay worker token: ' + Ansi.Reset +
              Ansi.Cyan + Server.RelayToken + Ansi.Reset +
              Ansi.Dim + '   (regenerated each start; unlocks /v1/relay/* only)' + Ansi.Reset);
      PrintLn(Ansi.Dim + 'Press Ctrl-C to stop.' + Ansi.Reset);

      if Args.Telegram then
      begin
        if Args.Token = '' then
        begin
          LogError('telegram: no token; set PASCLAW_TELEGRAM_TOKEN or pass --token');
          Exit(1);
        end;
        Telegram := TTelegramChannel.Create(Args.Token, Cfg, Provider, Reg);
        { This command blocks in Telegram.Run, not in Server.WaitForStop, so
          the Ctrl-C / SIGTERM flag has to reach the channel itself. }
        Telegram.StopCheck := StopRequested;
        LogInfo('telegram: Ctrl-C stops the gateway once the current long-poll ' +
                'returns (up to 25 s); a second Ctrl-C kills it at once');
        { Long-poll runs on the current thread and blocks; for Phase 5 we
          accept that the HTTP listener and Telegram coexist (Indy listens on
          its own threads), so we just call Telegram.Run last. }
        Telegram.Run;
      end
      else
        Server.WaitForStop;
    finally
      if Telegram <> nil then Telegram.Free;
      if Line     <> nil then Line.Free;
      if WhatsApp <> nil then WhatsApp.Free;
      if Matrix   <> nil then begin Matrix.RequestStop; Matrix.WaitForStop; Matrix.Free; end;
      if IRC      <> nil then IRC.Free;
      {$IFNDEF FREEPASCALOS}
      if Email    <> nil then begin Email.Stop; Email.Free; end;
      {$ENDIF}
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
      if AppsServer <> nil then AppsServer.Free;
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
