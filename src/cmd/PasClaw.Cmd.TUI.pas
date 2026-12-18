(*
  TUI - full-terminal interactive chat front-end.

    pasclaw tui [--provider P] [--model M]
*)
unit PasClaw.Cmd.TUI;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

function Cmd_TUI_Run(const Argv: array of string): Integer;

implementation

uses
  SysUtils,
  PasClaw.Config,
  PasClaw.CliUI,
  PasClaw.Logger,
  PasClaw.Providers.Intf,
  PasClaw.Providers.Factory,
  PasClaw.Tools.Registry,
  PasClaw.Tools.FS,
  PasClaw.Tools.Shell,
  PasClaw.Tools.ComputerUse,       { RegisterComputerUseTools }
  PasClaw.Tools.ExecuteCode,
  PasClaw.Tools.Memory,
  PasClaw.Memory.Facts.Embed,      { Phase 4c: semantic fact embedder }
  PasClaw.Tools.KB,
  PasClaw.Tools.DelphiBuild,
  PasClaw.Tools.SessionSearch,
  PasClaw.Tools.SendMessage,
  PasClaw.Tools.WebSearch,
  PasClaw.Search.Factory,
  PasClaw.Tools.WebFetch,
  PasClaw.Tools.MemoryFetch,
  PasClaw.MCP.Disclosure,    { RegisterBuiltinDisclosureTools on the --no-mcp path }
  PasClaw.Tools.Worktree,
  PasClaw.Cmd.Attach,        { --attach: the terminal as a gateway client }
  PasClaw.Client.Api,        { TChatTurnOptions -- what an attached turn asks for }
  PasClaw.Tools.OutputCache,
  PasClaw.Tools.Sandbox,
  PasClaw.Shell.Backend,           { StartShellSession / SetCurrentSessionId
                                     -- same session-lifecycle hooks as Cmd.Agent }
  PasClaw.Shell.Backend.Factory,   { InstallShellBackend }
  PasClaw.MCP.Bridge,
  PasClaw.MCP.Elicit,        { the line REPL answers MCP elicitation at the keyboard }
  PasClaw.Skills.Loader,
  PasClaw.Tools.DB,
  PasClaw.Skills.Manage,
  PasClaw.Skills.Disclosure,
  PasClaw.Agent.Subagent,
  PasClaw.Agent.SubagentBg,
  PasClaw.Agent.Advisor,           { advisor tool + --advisor / --no-advisor }
  PasClaw.Session.Store,           { NewSessionId -- stable per-launch id for
                                     the TUI's single shell container }
  PasClaw.TUI;

type
  TTUIArgs = record
    Model:           string;
    Provider:        string;
    Session:         string;
    Theme:           string;
    NoMCP:           Boolean;
    NoTools:         Boolean;
    NoHashline:      Boolean;
    BackendOverride: string;
    Profile:         string;   { --profile <name>; PR #291 }
    Attach:          Boolean;  { --attach: client of the running gateway (line mode) }
    Advisor:         string;   { --advisor <[provider:]model> }
    NoAdvisor:       Boolean;  { --no-advisor }
  end;

function ParseArgs(const Argv: array of string; var A: TTUIArgs): Boolean;
var
  i: Integer;
begin
  Result := True;
  { Whole-record zero first, as DefaultAgentArgs does: Attach was never
    assigned here, so it held whatever the caller's stack did -- and a
    stray True sent a plain `pasclaw tui` looking for a gateway. }
  A := Default(TTUIArgs);
  A.Model := ''; A.Provider := ''; A.Session := ''; A.Theme := '';
  A.NoMCP := False; A.NoTools := False; A.NoHashline := False;
  A.BackendOverride := '';
  A.Profile := '';
  A.Advisor := ''; A.NoAdvisor := False;
  i := 0;
  while i <= High(Argv) do
  begin
    if Argv[i] = '--model'        then begin if i = High(Argv) then Exit(False); A.Model    := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--provider'     then begin if i = High(Argv) then Exit(False); A.Provider := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--session'      then begin if i = High(Argv) then Exit(False); A.Session  := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--backend'      then begin if i = High(Argv) then Exit(False); A.BackendOverride := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--theme'        then begin if i = High(Argv) then Exit(False); A.Theme    := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--no-mcp'       then begin A.NoMCP      := True; Inc(i); Continue; end;
    if Argv[i] = '--no-tools'     then begin A.NoTools    := True; Inc(i); Continue; end;
    if Argv[i] = '--no-hashline'  then begin A.NoHashline := True; Inc(i); Continue; end;
    if Argv[i] = '--attach'       then begin A.Attach     := True; Inc(i); Continue; end;
    if Argv[i] = '--profile'      then begin if i = High(Argv) then Exit(False); A.Profile  := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--advisor'      then begin if i = High(Argv) then Exit(False); A.Advisor  := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--no-advisor'   then begin A.NoAdvisor  := True; Inc(i); Continue; end;
    Inc(i);
  end;
end;

function Cmd_TUI_Run(const Argv: array of string): Integer;
var
  Cfg: TConfig;
  A: TTUIArgs;
  Provider: ILLMProvider;
  Err: string;
  Reg: TToolRegistry;
  MCPClients: TMCPClientList;
  Skills: TSkillSpecArray;
  Model, Name: string;
  TUIInst: TTUI;
  SubCtx: TSubagentContext;
  SubSpecs: TSubagentSpecArray;
  Spawn: TSpawnTool;
  BgCoord: TBackgroundSpawnCoordinator;
  KindSelected: TShellBackendKind;
  BackendDesc: string;
  ShellSessionId: string;
  AttachURL, AttachReason, AttachWarn, Unsupported: string;
  AttachFail: Boolean;
  Turn: TChatTurnOptions;
begin
  if not ParseArgs(Argv, A) then Exit(1);
  Cfg := LoadConfig(A.Profile);
  { Attach mode: the running gateway owns the session and this terminal
    is its client. v1 is the line client (PasClaw.Cmd.Attach) on both
    builds -- the full-screen panes against a remote session list are a
    later step -- so nothing below (backend, registry, provider) runs. }
  if ResolveAttach(Cfg, A.Attach, AttachURL, AttachReason, AttachWarn, AttachFail) then
  begin
    if AttachWarn <> '' then PrintLn(Ansi.Yellow + '! ' + Ansi.Reset + AttachWarn);
    try
      { The two TUI flags a gateway turn can carry are forwarded; the rest
        are refused by name rather than dropped (see AttachTurnOptions in
        Cmd.Agent). --theme is cosmetic and the attached TUI is a line
        REPL, so it is simply unused. (Codex P1 on #613.) }
      Turn := Default(TChatTurnOptions);
      Turn.Model   := A.Model;
      Turn.NoTools := A.NoTools;
      Unsupported := '';
      if A.Provider <> '' then Unsupported := Unsupported + '--provider, ';
      if A.NoMCP then Unsupported := Unsupported + '--no-mcp, ';
      if A.NoHashline then Unsupported := Unsupported + '--no-hashline, ';
      if A.BackendOverride <> '' then Unsupported := Unsupported + '--backend, ';
      if A.Profile <> '' then Unsupported := Unsupported + '--profile, ';
      if (A.Advisor <> '') or A.NoAdvisor then Unsupported := Unsupported + '--advisor/--no-advisor, ';
      if Unsupported <> '' then
      begin
        SetLength(Unsupported, Length(Unsupported) - 2);
        PrintErr(AttachUnsupportedRefusal(Unsupported));
        Exit(2);
      end;
      Result := RunAttached(Cfg, AttachURL, A.Session, '', False, Turn);
    finally
      Cfg.Free;
    end;
    Exit;
  end
  else if AttachFail then
  begin
    PrintLn(Ansi.Red + '✗ ' + Ansi.Reset + AttachReason);
    Cfg.Free;
    Exit(1);
  end;
  { The advisor: config, then --advisor / --no-advisor; /advisor in the
    chat changes it from there. }
  if not ApplyAdvisorFlags(Cfg, A.Advisor, A.NoAdvisor, Err) then
  begin
    PrintErr(FormatCLIError(Err, 'pasclaw tui'));
    Cfg.Free;
    Exit(2);
  end;
  ConfigureSandbox(Cfg.Sandbox, '');
  { Docker backend: the TUI runs ONE container for its whole process,
    not one per chat session. The container is a workspace sandbox --
    every TUI session shares the same bind-mounted workspace, and
    shell_exec/execute_code pick their container via the process-wide
    GetCurrentSessionId -- so there's nothing per-conversation to
    isolate and no per-switch container handoff to get wrong. We spawn
    it once below (before the full-screen UI, so a slow first-time image
    pull doesn't freeze the alt-screen) and tear it down on exit. }
  try
    InstallShellBackend(Cfg, A.BackendOverride, KindSelected, BackendDesc);
  except
    on E: Exception do
    begin
      PrintLn(Ansi.Red + '✗ ' + Ansi.Reset + E.Message);
      Exit(1);
    end;
  end;
  try
    { Spawn the one TUI container up front (no-op for the local backend).
      A docker spawn blocks while the image pulls on first use, which is
      why it happens here -- before TTUI.Run enters the alt-screen -- and
      surfaces failures as a clean console error rather than a frozen UI.
      The id is unique per launch so a leaked container from a previous
      run can't collide on the docker name. SetCurrentSessionId points
      shell_exec/execute_code at this container for every turn. }
    ShellSessionId := '';
    if KindSelected = sbDocker then
    begin
      ShellSessionId := NewSessionId;
      PrintLn(Ansi.Dim + 'starting docker container for this session...' + Ansi.Reset);
      try
        StartShellSession(ShellSessionId);
      except
        on E: Exception do
        begin
          PrintLn(Ansi.Red + '✗ ' + Ansi.Reset + E.Message);
          Exit(1);
        end;
      end;
      SetCurrentSessionId(ShellSessionId);
    end;

    if A.Provider <> '' then Name := A.Provider else Name := Cfg.DefaultProvider;
    Provider := nil;
    if Name <> '' then
      if not NewProviderFromConfig(Cfg, Name, Provider, Err) then
        LogWarn('tui: provider unavailable (%s)', [Err]);

    { Loaded whatever --no-tools says: the manifests feed two things, and
      only one of them needs a registry. /name in the chat input expands a
      prompt skill into the turn's message -- no tool involved -- so with
      the load inside the block below, `tui --no-tools` reported every
      prompt skill as an unknown command. The agent REPL already loads its
      slash skills on their own. (Codex P2 on #614.) }
    Skills := LoadSkillManifests(GetHome);

    Reg := nil;
    if not A.NoTools then
    begin
      Reg := TToolRegistry.Create;
      RegisterFSTools(Reg, (not A.NoHashline) and Cfg.HashlineEnabled);
      RegisterShellTool(Reg);
      RegisterExecuteCodeTool(Reg);
      RegisterMemoryTools(Reg);
      RegisterKBTools(Reg);
      RegisterDelphiBuildTool(Reg);   { self-gates on a discovered RAD Studio }
      RegisterSessionSearchTool(Reg);
      if HasConfiguredWebSearchProvider(Cfg) then
        RegisterWebSearchTool(Reg)
      else
        LogWebSearchSkipOnce;
      if Cfg.WebFetchEnabled then RegisterWebFetchTool(Reg);
      { memory_fetch shares the WebFetch gate -- same HTTP path,
        same SSRF semantics, no point exposing one without the other. }
      if Cfg.WebFetchEnabled then RegisterMemoryFetchTool(Reg);
      if Cfg.Worktree.Enabled then RegisterWorktreeTools(Reg);
      { tool_output_get is only useful when the truncation feature is
        on -- otherwise the model sees a tool it'd only call against
        non-existent handles. Pair the registration with the cap. }
      { OR-gate: byte cap OR reversible condensation both stash
        handles the model needs tool_output_get to retrieve. }
      if (Cfg.ToolOutputCap > 0) or Cfg.CondenseReversible then
        RegisterOutputCacheTool(Reg);
      { send_message self-gates on Cfg.Channels being non-empty.
        Codex P2 on PR #230: every chat surface (CLI, TUI, Serve,
        Gateway, embedder) builds its own registry and must register
        this tool independently, otherwise the documented channel-
        notification tool is silently missing on the surface the
        operator actually uses. }
      RegisterSendMessageTool(Reg);
      { advisor: listed while an advisor model is set (config, --advisor,
        /advisor). }
      RegisterAdvisorTool(Reg, Cfg);
      { screen_capture / screen_click / ...: the REAL screen. Nothing unless
        config.json's computer_use.enabled is on (off by default). }
      RegisterComputerUseTools(Reg, Cfg.ComputerUse);
      { db_* connections first: RegisterSkills lists the db_* tools only when
        there is one. }
      SetDBConfigFromJSON(Cfg.DatabaseJSON);
      RegisterSkills(Reg, Skills);
      RegisterSkillManageTool(Reg, Cfg);
      RegisterSkillDisclosureTools(Reg, Cfg);
    end;

    SetLength(MCPClients, 0);
    {$IFDEF FPC}
    { The FPC TUI is a line REPL with a person at the keyboard, so legacy
      servers are told at initialize that it can answer elicitation. The
      rich Delphi TUI cannot show a form, so it declares nothing. }
    SetMCPProcessElicitationHandler(ConsoleElicitationHandler);
    {$ENDIF}
    if (Reg <> nil) and (not A.NoMCP) then
      MCPClients := ConnectMCPServers(Cfg, Reg)
    else if Reg <> nil then
      RegisterBuiltinDisclosureTools(Reg, Cfg);   { --no-mcp: tool_search only for built-in deferral }

    if A.Model <> '' then Model := A.Model else Model := Cfg.DefaultModel;

    { Subagents: register sync `spawn` + the background quartet
      (spawn_background / status / wait / cancel) when config.json
      declares any. Registered AFTER MCP connect -- same ordering
      as Cmd.Agent -- so subagent tool allowlists can include
      MCP-bridged tools. The TUI gets the coordinator reference so
      StartTurn can bind it to the active session each turn. }
    Spawn   := nil;
    BgCoord := nil;
    SubSpecs := ResolveSubagentSpecs(Cfg);   { configured + built-in general-purpose; empty when disabled }
    if (Reg <> nil) and (Provider <> nil) then
    begin
      SubCtx.Provider       := Provider;
      SubCtx.Fallbacks      := ResolveFallbacks(Cfg, SubCtx.FallbackModels);
      SubCtx.ParentRegistry := Reg;
      SubCtx.DefaultModel   := Model;
      SubCtx.PromptCache    := Cfg.PromptCache;
      SubCtx.Cfg            := Cfg;
      { `spawn` needs a subagent to spawn; the background coordinator
        also carries shell_background and the handle verbs, which are
        shell tools and must not disappear with subagents. (Codex P2 on
        #619.) }
      if Length(SubSpecs) > 0 then
        Spawn := RegisterSpawnTool(Reg, SubCtx, SubSpecs);
      BgCoord := RegisterBackgroundSpawnTools(Reg, SubCtx, SubSpecs);
    end;

    TUIInst := TTUI.Create(Provider, Reg, Model);
    TUIInst.Skills := Skills;   { prompt skills as /name in the chat input }
    TUIInst.ProviderName       := A.Provider;   { '' = default provider }
    TUIInst.PromptCacheEnabled := Cfg.PromptCache.Enabled;
    TUIInst.PromptCacheTTL     := Cfg.PromptCache.TTL;
    TUIInst.SessionId          := A.Session;
    TUIInst.ThemeName          := A.Theme;
    TUIInst.RenderMarkdownEnabled := Cfg.RenderMarkdown;
    TUIInst.CheckpointsEnabled    := Cfg.CheckpointsEnabled;
    TUIInst.CheckpointsKeepLast   := Cfg.CheckpointsKeepLast;
    TUIInst.MemoryDistillEnabled  := Cfg.MemoryDistillEnabled;
    { Phase 4c: best-effort load the semantic fact embedder (no-op when
      distill off or ONNX unprovisioned). }
    if Cfg.MemoryDistillEnabled then
      EnableBestFactEmbedder(GetHome);
    TUIInst.BgCoordinator      := BgCoord;
    { Completions of spawn_background / shell_background jobs flash in the
      footer. Installed and cleared through SetBackgroundDoneHook, which
      takes the same lock the dispatch does -- so the clear below WAITS
      for a job thread already inside BackgroundDone, and no new call can
      start, before the object it is a method of is freed. Assigning the
      hook variable directly left a window between the dispatcher's
      Assigned test and its call where exactly that happened, on any
      ordinary TUI shutdown with a job still finishing. (Codex P2 on
      #610.) }
    SetBackgroundDoneHook(TUIInst.BackgroundDone);
    try
      TUIInst.Run;
    finally
      SetBackgroundDoneHook(nil);
      TUIInst.Free;
      FreeMCPClients(MCPClients);
      { Spawn owned here (same shape as Cmd.Agent); BgCoord is NOT
        freed here -- PasClaw.Agent.SubagentBg's finalization reaps
        coordinators, and a double-free would race its teardown of
        still-running job threads. }
      if Spawn <> nil then Spawn.Free;
      if Reg <> nil then Reg.Free;
    end;
    Result := 0;
  finally
    { Tear down the TUI container here, not in the inner TUIInst.Run
      finally: this covers every path after a successful StartShellSession
      -- including a raise during provider/registry/MCP setup before
      TTUI.Run -- so a --rm docker container can't be orphaned. No-op for
      local / when none was started. }
    if ShellSessionId <> '' then CloseShellSession(ShellSessionId);
    Cfg.Free;
  end;
end;

end.
