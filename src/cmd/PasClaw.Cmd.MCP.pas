{ MCP -- list/add/remove/edit/test/show MCP server entries in config. }
unit PasClaw.Cmd.MCP;
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

function Cmd_MCP_Run(const Argv: array of string): Integer;

implementation

uses
  SysUtils,
  PasClaw.Config, PasClaw.CliUI,
  PasClaw.MCP.Types,
  PasClaw.MCP.StdioClient,
  PasClaw.MCP.HttpClient,
  PasClaw.MCP.Catalog,
  PasClaw.MCP.Hub,
  PasClaw.MCP.OAuth,
  PasClaw.MCP.Server,
  PasClaw.Logger,
  PasClaw.Tools.Registry,
  PasClaw.Tools.Memory,
  PasClaw.Memory.Facts.Embed,   { EnableBestFactEmbedder -- ONNX, else the static tier }
  PasClaw.Tools.KB,
  PasClaw.Tools.DB,
  PasClaw.Tools.SessionSearch,
  PasClaw.JSON,
  PasClaw.Providers.HTTP,      { PostRaw -- telling the running gateway }
  PasClaw.Gateway.RunFile;     { run/gateway.json -- is one running? }

procedure Help;
begin
  PrintLn('Usage: pasclaw mcp <list|add|remove|test|edit|show|catalog|search|install|auth|stdio> [args]');
  PrintLn('  add <name> <cmd> [args]   register a new MCP server');
  PrintLn('  remove <name>             delete an MCP server entry');
  PrintLn('  list                      list configured servers');
  PrintLn('  show <name>               show one server in detail');
  PrintLn('  test <name>               probe a server: negotiate the protocol');
  PrintLn('                            (server/discover, else initialize) + tools/list');
  PrintLn('  edit                      open config in $EDITOR');
  PrintLn('  catalog                   list public MCP servers (pasclaw.dev hub,');
  PrintLn('                            falls back to built-in 5 when offline)');
  PrintLn('  search <query>            search pasclaw.dev MCP registry');
  PrintLn('  install <name>            add from hub or catalog (reads auth from env)');
  PrintLn('  auth <name>               run the OAuth 2.1 + PKCE flow for an OAuth-only');
  PrintLn('                            MCP server (opens browser, captures callback)');
  PrintLn('  stdio [--allow-write]     run PasClaw as an MCP server over stdio.');
  PrintLn('                            Exposes memory_search / kb_search /');
  PrintLn('                            session_search (SCARS lives in workspace/memory),');
  PrintLn('                            plus db_query / db_tables / db_describe / db_info');
  PrintLn('                            when a "database" section is configured -- so');
  PrintLn('                            PasClaw acts as a database MCP server too.');
  PrintLn('                            To any host that spawns MCP servers as');
  PrintLn('                            subprocesses (Claude Desktop, Cursor, Codex CLI).');
  PrintLn('                            Read-only by default; --allow-write opts in to');
  PrintLn('                            mutating tools (incl. db_execute, still refused');
  PrintLn('                            on a readonly connection).');
  PrintLn('                            ask_agent (ask PasClaw''s agent, get its answer)');
  PrintLn('                            is not offered here -- the stdio server runs no');
  PrintLn('                            turns; the gateway''s /mcp offers it by default.');
end;

(* Tell the gateway running from this home, if one is, that its MCP servers
   changed in config.json: it applies them when no turn runs (POST
   /v1/mcp/apply). Says what it answered; quiet when none runs, as the next
   start reads the file. *)
procedure TellRunningGateway(Cfg: TConfig);
var
  Info: TGatewayRunInfo;
  R: THTTPResult;
  H: array of THeaderPair;
  Tok: string;
  O: TJsonObject;
  Applied: Boolean;
begin
  if not ReadGatewayRunFile(GetHome, Info) then Exit;
  Tok := GetEffectiveGatewayToken(Cfg);
  SetLength(H, 0);
  if Tok <> '' then
  begin
    SetLength(H, 1);
    H[0].Name := 'Authorization';
    H[0].Value := 'Bearer ' + Tok;
  end;
  R := PostRaw(GatewayBaseURL(Info) + '/v1/mcp/apply', 'application/json', '{}', H, 10, '',
               'application/json');
  if R.StatusCode = 200 then
  begin
    Applied := False;
    O := JsonTryParse(R.Body);
    if O <> nil then
    try
      Applied := O.GetBool('applied', False);
    finally
      O.Free;
    end;
    if Applied then
      PrintLn(Ansi.Dim + '  the running gateway applied it' + Ansi.Reset)
    else
      PrintLn(Ansi.Dim + '  the running gateway applies it when its running turns end' + Ansi.Reset);
  end
  else if R.StatusCode = 409 then
    PrintLn(Ansi.Dim + '  the running gateway (--no-mcp) takes it up when it restarts' + Ansi.Reset)
  else
    PrintLn(Ansi.Dim + '  the running gateway did not take the change (' +
            Trim(IntToStr(R.StatusCode) + ' ' + Copy(R.ErrorMsg, 1, 80)) +
            '): the MCP tab''s Refresh, or its restart, applies it' + Ansi.Reset);
end;

function DoList: Integer;
var
  Cfg: TConfig;
  i: Integer;
begin
  Cfg := LoadConfig;
  try
    if Length(Cfg.MCPServers) = 0 then
    begin
      PrintLn('(no MCP servers configured)');
      Exit(0);
    end;
    PrintLn(Ansi.Bold + 'name' + Ansi.Reset + '            cmd');
    for i := 0 to High(Cfg.MCPServers) do
      PrintLn(Format('%14s  %s %s', [Cfg.MCPServers[i].Name, Cfg.MCPServers[i].Cmd, Cfg.MCPServers[i].Args]));
    Result := 0;
  finally
    Cfg.Free;
  end;
end;

function DoAdd(const Argv: array of string): Integer;
var
  Cfg: TConfig;
  Args: string;
  i, n: Integer;
begin
  if Length(Argv) < 3 then begin Help; Exit(1); end;
  Cfg := LoadConfig;
  try
    Args := '';
    for i := 3 to High(Argv) do
    begin
      if Args <> '' then Args := Args + ' ';
      Args := Args + Argv[i];
    end;
    n := Length(Cfg.MCPServers);
    SetLength(Cfg.MCPServers, n + 1);
    Cfg.MCPServers[n].Name    := Argv[1];
    Cfg.MCPServers[n].Cmd     := Argv[2];
    Cfg.MCPServers[n].Args    := Args;
    Cfg.MCPServers[n].Enabled := True;
    { Code mode follows the config default unless the operator says
      otherwise. Leaving the record zero-initialised wrote
      "codemode": false into the file and pinned the server to
      classic exposure forever, whatever mcp_codemode_default said.
      (Codex P1 on #609.) }
    Cfg.MCPServers[n].CodeMode := Cfg.MCPCodeModeDefault;
    SaveConfig(Cfg);
    PrintLn(Ansi.Green + '✓ ' + Ansi.Reset + 'added MCP server ' + Argv[1]);
    TellRunningGateway(Cfg);
    Result := 0;
  finally
    Cfg.Free;
  end;
end;

function DoRemove(const Argv: array of string): Integer;
var
  Cfg: TConfig;
  i, dst: Integer;
begin
  if Length(Argv) < 2 then begin Help; Exit(1); end;
  Cfg := LoadConfig;
  try
    dst := 0;
    for i := 0 to High(Cfg.MCPServers) do
      if not SameText(Cfg.MCPServers[i].Name, Argv[1]) then
      begin
        Cfg.MCPServers[dst] := Cfg.MCPServers[i];
        Inc(dst);
      end;
    SetLength(Cfg.MCPServers, dst);
    SaveConfig(Cfg);
    PrintLn('removed ' + Argv[1]);
    TellRunningGateway(Cfg);
    Result := 0;
  finally
    Cfg.Free;
  end;
end;

function DoShow(const Argv: array of string): Integer;
var
  Cfg: TConfig;
  i: Integer;
begin
  if Length(Argv) < 2 then begin Help; Exit(1); end;
  Cfg := LoadConfig;
  try
    for i := 0 to High(Cfg.MCPServers) do
      if SameText(Cfg.MCPServers[i].Name, Argv[1]) then
      begin
        PrintLn('name:    ' + Cfg.MCPServers[i].Name);
        PrintLn('cmd:     ' + Cfg.MCPServers[i].Cmd);
        PrintLn('args:    ' + Cfg.MCPServers[i].Args);
        PrintLn('env:     ' + Cfg.MCPServers[i].Env);
        PrintLn('enabled: ' + BoolToStr(Cfg.MCPServers[i].Enabled, True));
        Exit(0);
      end;
    PrintLn('no such MCP server: ' + Argv[1]);
    Result := 1;
  finally
    Cfg.Free;
  end;
end;

function IsHttpUrl(const S: string): Boolean;
begin
  Result := (Length(S) >= 7) and
            ((LowerCase(Copy(S, 1, 7)) = 'http://') or
             ((Length(S) >= 8) and (LowerCase(Copy(S, 1, 8)) = 'https://')));
end;

function DoTest(const Argv: array of string): Integer;
var
  Cfg: TConfig;
  i, j: Integer;
  Client: TMCPBaseClient;
  Tools: TMCPToolArray;
  Err, Era: string;
begin
  if Length(Argv) < 2 then begin Help; Exit(1); end;
  Cfg := LoadConfig;
  try
    for i := 0 to High(Cfg.MCPServers) do
      if SameText(Cfg.MCPServers[i].Name, Argv[1]) then
      begin
        if IsHttpUrl(Cfg.MCPServers[i].Cmd) then
        begin
          PrintLn('Connecting HTTP MCP at ' + Cfg.MCPServers[i].Cmd + '...');
          Client := TMCPHttpClient.Create(Cfg.MCPServers[i].Name,
                                          Cfg.MCPServers[i].Cmd,
                                          Cfg.MCPServers[i].Args);
        end
        else
        begin
          PrintLn('Spawning ' + Cfg.MCPServers[i].Cmd + ' ' + Cfg.MCPServers[i].Args + '...');
          Client := TMCPStdioClient.Create(Cfg.MCPServers[i].Name,
                                           Cfg.MCPServers[i].Cmd,
                                           Cfg.MCPServers[i].Args,
                                           Cfg.MCPServers[i].Env);
        end;
        try
          if not Client.Connect(5000, Err) then
          begin
            PrintLn(Ansi.Red + '✗ ' + Err + Ansi.Reset);
            Exit(1);
          end;
          PrintLn(Ansi.Green + '✓ ' + Ansi.Reset + 'connected');
          PrintLn('  server:   ' + Client.ServerInfo.Name + ' ' + Client.ServerInfo.Version);
          { Which MCP revision this server speaks, and how that was settled
            (the server/discover probe, or initialize after it). }
          if Client.ServerInfo.Modern then Era := 'stateless' else Era := 'handshake';
          PrintLn('  protocol: ' + Client.ServerInfo.ProtocolVersion + ' (' + Era +
                  ', via ' + Client.ServerInfo.Negotiation + ')');
          if Client.ListTools(Tools, Err) then
          begin
            PrintLn(Format('  tools (%d):', [Length(Tools)]));
            for j := 0 to High(Tools) do
              PrintLn('    - ' + Tools[j].Name + '  ' + Tools[j].Description);
          end
          else
            PrintLn(Ansi.Yellow + '  tools/list failed: ' + Err + Ansi.Reset);
        finally
          Client.Free;
        end;
        Exit(0);
      end;
    PrintLn('no such MCP server: ' + Argv[1]);
    Result := 1;
  finally
    Cfg.Free;
  end;
end;

function DoEdit(const Argv: array of string): Integer;
begin
  PrintLn('open ' + GetConfigPath + ' in your editor (no shell-out yet).');
  Result := 0;
end;

function TransportLabel(const Entry: TMCPCatalogEntry): string;
{ Short tag for the catalog display. The bundled KnownMCPServers
  list leaves Transport empty (HTTP-only by convention); treat that
  as 'http' so the column never looks blank. Hub entries carry the
  literal transport string verbatim so a hub-marked 'sse' row shows
  up as sse -- helpful when debugging the rare older-spec server
  that doesn't quite speak Streamable HTTP. }
begin
  if Entry.Transport = '' then
    Result := 'http'
  else
    Result := LowerCase(Entry.Transport);
end;

function DoCatalog: Integer;
var
  Entries: TMCPCatalogEntryArray;
  i, Skipped: Integer;
  Auth, Source, HubErr: string;
begin
  if not ResolveMCPCatalog(Entries, Source, Skipped, HubErr) then
  begin
    { ResolveMCPCatalog always returns True today -- it falls back to
      KnownMCPServers on hub failure. Defensive branch for the
      future case where it might fail outright. }
    PrintLn(Ansi.Red + '✗ ' + Ansi.Reset + 'catalog unavailable: ' + HubErr);
    Exit(1);
  end;
  if Source = 'hub' then
    PrintLn(Ansi.Dim + '(showing ' + IntToStr(Length(Entries)) +
            ' from pasclaw.dev hub)' + Ansi.Reset)
  else if HubErr <> '' then
    PrintLn(Ansi.Yellow + '! ' + Ansi.Reset +
            'hub unreachable (' + HubErr +
            ') -- showing built-in ' + IntToStr(Length(Entries)) + ' entries')
  else
    PrintLn(Ansi.Dim + '(showing built-in ' + IntToStr(Length(Entries)) + ' entries)' + Ansi.Reset);
  if Skipped > 0 then
    PrintLn(Ansi.Dim + '  (' + IntToStr(Skipped) +
            ' hub entry/entries skipped -- malformed records on the registry)' +
            Ansi.Reset);
  PrintLn;
  if Length(Entries) = 0 then
  begin
    PrintLn('(catalog empty)');
    Exit(0);
  end;
  PrintLn(Ansi.Bold + 'name' + Ansi.Reset +
          '                       transport   env var          status');
  for i := 0 to High(Entries) do
  begin
    { Auth display branches on whether the projector knew enough to
      render it truthfully. Hub LIST summaries leave AuthKnown=False
      because /mcp?limit=N doesn't carry envSchema -- a blank EnvVar
      there means "not yet known", NOT "no auth needed". Telling the
      operator "(no auth)" in that case is the bug Codex caught:
      they'd think the server was credential-less and reach for it,
      then hit a 401 at first call. (See ProjectHubSummaryToCatalog
      in PasClaw.MCP.Hub.) }
    if not Entries[i].AuthKnown then
      Auth := Ansi.Dim + '(see install)' + Ansi.Reset
    else if Entries[i].EnvVar = '' then Auth := '(no auth)'
    else if GetEnvironmentVariable(Entries[i].EnvVar) <> '' then Auth := Ansi.Green + 'set' + Ansi.Reset
    else Auth := Ansi.Yellow + 'unset' + Ansi.Reset;
    PrintLn(Format('%24s   %-9s   %-15s  %s',
                    [Entries[i].Name, TransportLabel(Entries[i]),
                     Entries[i].EnvVar, Auth]));
    if Entries[i].Desc <> '' then
      PrintLn('                            ' + Ansi.Dim + Entries[i].Desc + Ansi.Reset);
  end;
  PrintLn;
  PrintLn(Ansi.Dim + 'Install one with: pasclaw mcp install <name>' + Ansi.Reset);
  Result := 0;
end;

function DoSearch(const Argv: array of string): Integer;
var
  Results: TMCPHubResultArray;
  ErrMsg, Summary: string;
  i: Integer;
begin
  if Length(Argv) < 2 then begin Help; Exit(1); end;
  PrintLn('Searching pasclaw.dev MCP registry: ' + Argv[1] + ' …');
  if not SearchMCPHub(Argv[1], 25, Results, ErrMsg) then
  begin
    PrintLn(Ansi.Red + '✗ ' + Ansi.Reset + 'search failed: ' + ErrMsg);
    Exit(1);
  end;
  if Length(Results) = 0 then
  begin
    PrintLn('(no matches)');
    Exit(0);
  end;
  PrintLn(Ansi.Bold + 'slug' + Ansi.Reset +
          '                       transport  name');
  for i := 0 to High(Results) do
  begin
    PrintLn(Format('%26s  %9s  %s',
            [Results[i].Slug, Results[i].Transport, Results[i].DisplayName]));
    Summary := Trim(Results[i].Summary);
    if Summary <> '' then
      PrintLn('                            ' + Ansi.Dim + Summary + Ansi.Reset);
  end;
  PrintLn;
  PrintLn(Ansi.Dim + 'Install with: ' + Ansi.Reset +
          Ansi.Bold + 'pasclaw mcp install <slug>' + Ansi.Reset);
  Result := 0;
end;

function DoInstall(const Argv: array of string): Integer;
var
  Cfg: TConfig;
  Entry: TMCPCatalogEntry;
  HeaderVal, HubErr: string;
  EnvSet, AuthOk, HubFound: Boolean;
  i, n: Integer;
begin
  if Length(Argv) < 2 then begin Help; Exit(1); end;
  { Try the pasclaw.dev hub first so any registered server is
    installable, not just the bundled 5. Fall back to the built-in
    catalog when the hub returns not-found OR is unreachable --
    network errors don't deny a built-in install that would
    otherwise work. }
  HubFound := GetMCPHubEntry(Argv[1], Entry, HubErr);
  if not HubFound then
  begin
    if not FindCatalogEntry(Argv[1], Entry) then
    begin
      PrintLn(Ansi.Red + '✗ ' + Ansi.Reset + 'no entry named "' + Argv[1] + '"');
      if HubErr <> '' then
        PrintLn(Ansi.Dim + '  pasclaw.dev hub: ' + HubErr + Ansi.Reset);
      PrintLn(Ansi.Dim + '  try: ' + Ansi.Reset +
              Ansi.Bold + 'pasclaw mcp catalog' + Ansi.Reset +
              Ansi.Dim + ' or ' + Ansi.Reset +
              Ansi.Bold + 'pasclaw mcp search <query>' + Ansi.Reset);
      Exit(1);
    end;
  end
  else
    PrintLn(Ansi.Dim + '  resolved from pasclaw.dev hub' + Ansi.Reset);

  HeaderVal := '';
  if CatalogEntryIsStdio(Entry) then
  begin
    { stdio binaries inherit the spawning shell's environment; if the
      hub flagged a required env var, surface it so the operator
      knows to set it before `pasclaw mcp test` / `serve` /
      `gateway`. No Authorization header juggling -- the binary
      handles auth internally. }
    if (Entry.EnvVar <> '') and (GetEnvironmentVariable(Entry.EnvVar) = '') then
    begin
      PrintLn(Ansi.Yellow + '! ' + Ansi.Reset + 'env var ' + Entry.EnvVar +
              ' is not set. Installing anyway; the stdio server may');
      PrintLn('  reject requests until you ' +
              Ansi.Bold + 'export ' + Entry.EnvVar + '=...' + Ansi.Reset +
              ' and re-spawn pasclaw.');
    end;
  end
  else if Entry.RequiresOAuth then
  begin
    { OAuth-only servers (Replicate today) install with no header -- the
      HTTP client reads the on-disk token store at request time. Prompt
      the user to run `mcp auth` so the next test/serve has a token. }
    if HasStoredTokens(Entry.Name) then
      PrintLn(Ansi.Dim + '  using existing OAuth tokens at ' +
              OAuthTokenPath(Entry.Name) + Ansi.Reset)
    else
      PrintLn(Ansi.Yellow + '! ' + Ansi.Reset +
              'OAuth required -- run `pasclaw mcp auth ' + Entry.Name +
              '` to authorize.');
  end
  else
  begin
    AuthOk := ResolveAuthHeader(Entry, HeaderVal, EnvSet);
    if (Entry.EnvVar <> '') and (not EnvSet) then
    begin
      PrintLn(Ansi.Yellow + '! ' + Ansi.Reset + 'env var ' + Entry.EnvVar +
              ' is not set. Installing anyway with an empty Authorization');
      PrintLn('  header -- set ' + Entry.EnvVar +
              ' and re-run `pasclaw mcp install ' + Entry.Name + '` to refresh it,');
      PrintLn('  or run `pasclaw mcp edit` to drop in the token by hand.');
      HeaderVal := '';
    end
    else if AuthOk and (HeaderVal <> '') then
      PrintLn(Ansi.Dim + '  using ' + Entry.EnvVar + ' from environment' + Ansi.Reset);
  end;

  Cfg := LoadConfig;
  try
    { Replace any prior install of this catalog entry rather than
      creating a duplicate (idempotent refresh after the user sets
      the env var). For stdio entries Cmd holds the executable and
      Args holds the joined argv tail; for HTTP / SSE / Streamable
      HTTP entries Cmd holds the URL and Args holds the Authorization
      header value. The ://-vs-not heuristic in PasClaw.MCP.Bridge.
      IsHttpUrl picks the right client at spawn time. }
    for i := 0 to High(Cfg.MCPServers) do
      if SameText(Cfg.MCPServers[i].Name, Entry.Name) then
      begin
        if CatalogEntryIsStdio(Entry) then
        begin
          Cfg.MCPServers[i].Cmd  := Entry.Cmd;
          Cfg.MCPServers[i].Args := Entry.CmdArgs;
        end
        else
        begin
          Cfg.MCPServers[i].Cmd  := Entry.URL;
          Cfg.MCPServers[i].Args := HeaderVal;
        end;
        Cfg.MCPServers[i].Enabled := True;
        SaveConfig(Cfg);
        PrintLn(Ansi.Green + '✓ ' + Ansi.Reset + 'updated MCP server ' + Entry.Name);
        TellRunningGateway(Cfg);
        Exit(0);
      end;

    n := Length(Cfg.MCPServers);
    SetLength(Cfg.MCPServers, n + 1);
    Cfg.MCPServers[n].Name := Entry.Name;
    { Code mode follows the config default unless the operator says
      otherwise. Leaving the record zero-initialised wrote
      "codemode": false into the file and pinned the server to
      classic exposure forever, whatever mcp_codemode_default said.
      (Codex P1 on #609.) }
    Cfg.MCPServers[n].CodeMode := Cfg.MCPCodeModeDefault;
    if CatalogEntryIsStdio(Entry) then
    begin
      Cfg.MCPServers[n].Cmd  := Entry.Cmd;
      Cfg.MCPServers[n].Args := Entry.CmdArgs;
    end
    else
    begin
      Cfg.MCPServers[n].Cmd  := Entry.URL;
      Cfg.MCPServers[n].Args := HeaderVal;
    end;
    Cfg.MCPServers[n].Enabled := True;
    SaveConfig(Cfg);
    PrintLn(Ansi.Green + '✓ ' + Ansi.Reset + 'installed MCP server ' + Entry.Name);
    TellRunningGateway(Cfg);
    PrintLn('  ' + Ansi.Dim + Entry.Desc + Ansi.Reset);
    PrintLn('  Test with: ' + Ansi.Bold + 'pasclaw mcp test ' + Entry.Name + Ansi.Reset);
    Result := 0;
  finally
    Cfg.Free;
  end;
end;

function DoAuth(const Argv: array of string): Integer;
{ pasclaw mcp auth <name>  -- run OAuth 2.1 + PKCE against the
  authorization server the configured MCP server advertises. The
  resulting tokens land in <home>/oauth/<name>.json; the HTTP MCP
  client picks them up automatically on the next request. }
var
  Cfg: TConfig;
  i: Integer;
  URL, ErrMsg, MetadataURL: string;
begin
  if Length(Argv) < 2 then begin Help; Exit(1); end;
  Cfg := LoadConfig;
  try
    { Client ID Metadata Document, when the operator hosts one; else DCR. }
    MetadataURL := Cfg.MCPOAuthClientMetadataURL;
    URL := '';
    for i := 0 to High(Cfg.MCPServers) do
      if SameText(Cfg.MCPServers[i].Name, Argv[1]) then
      begin
        URL := Cfg.MCPServers[i].Cmd;
        Break;
      end;
    if URL = '' then
    begin
      PrintLn(Ansi.Red + '✗ ' + Ansi.Reset + 'no such MCP server: ' + Argv[1]);
      PrintLn(Ansi.Dim + '  install it first with: ' + Ansi.Reset +
              Ansi.Bold + 'pasclaw mcp install ' + Argv[1] + Ansi.Reset);
      Exit(1);
    end;
    if not IsHttpUrl(URL) then
    begin
      PrintLn(Ansi.Red + '✗ ' + Ansi.Reset +
              'OAuth flow only applies to HTTP MCP servers; ' + Argv[1] +
              ' is ' + URL);
      Exit(1);
    end;
  finally
    Cfg.Free;
  end;

  if RunOAuthFlow(Argv[1], URL, ErrMsg, MetadataURL) then
  begin
    PrintLn(Ansi.Green + '✓ ' + Ansi.Reset + 'authorized ' + Argv[1] +
            ' -- tokens written to ' + OAuthTokenPath(Argv[1]));
    { Clear any pre-existing Args header on the server entry. Pre-OAuth
      installs of the same catalog name (e.g. an old `mcp install
      replicate` that wrote "Bearer r8_…" from REPLICATE_API_TOKEN)
      would otherwise short-circuit the HTTP client's auth resolver and
      send the stale token instead of the fresh OAuth one -- the exact
      symptom the user reported after a successful `mcp auth`. A
      successful auth run is the canonical "use OAuth for this server"
      signal, so the Args slot belongs to the OAuth token store now. }
    Cfg := LoadConfig;
    try
      for i := 0 to High(Cfg.MCPServers) do
        if SameText(Cfg.MCPServers[i].Name, Argv[1]) and
           (Cfg.MCPServers[i].Args <> '') then
        begin
          Cfg.MCPServers[i].Args := '';
          SaveConfig(Cfg);
          PrintLn(Ansi.Dim +
                  '  cleared stale Authorization header on the server entry' +
                  Ansi.Reset);
          TellRunningGateway(Cfg);
          Break;
        end;
    finally
      Cfg.Free;
    end;
    PrintLn('  Try it: ' + Ansi.Bold + 'pasclaw mcp test ' + Argv[1] + Ansi.Reset);
    Result := 0;
  end
  else
  begin
    PrintLn(Ansi.Red + '✗ ' + Ansi.Reset + 'OAuth flow failed: ' + ErrMsg);
    Result := 1;
  end;
end;

function DoStdio(const Argv: array of string): Integer;
{ Run PasClaw as an inbound MCP server over stdin/stdout. Newline-
  delimited JSON-RPC -- the same framing PasClaw.MCP.StdioClient
  uses when consuming external MCP servers.

  Loop: read one line from stdin, hand it to TMCPServerCore.HandleRequest,
  write the non-empty response back. EOF on stdin ends the loop and the
  process exits 0. Tool failures land as isError content (not transport
  errors) so the host keeps the session alive. Logs go to stderr only --
  stdout MUST stay clean JSON-RPC, otherwise the host's parser bails.

  Tool surface: the read-only slice of the HTTP /mcp route --
  memory_search / memory_get / kb_search / kb_get / session_search --
  plus the db_* tools when a "database" section is configured, which turns
  PasClaw into a cross-platform database MCP server (db_info / db_tables /
  db_describe / db_query read-only; db_execute only under --allow-write, and
  still refused on a readonly connection). SCARS lives inside
  workspace/memory/SCARS.md so it's reachable through memory_search; no
  separate "scars" tool to maintain.
  --allow-write also exposes the mutating tools (off by default). }
var
  i, NDb: Integer;
  AllowWrite: Boolean;
  Reg: TToolRegistry;
  Srv: TMCPServerCore;
  Cfg: TConfig;
  Line, Resp, WriteNote: string;
begin
  AllowWrite := False;
  for i := 1 to High(Argv) do
    if (Argv[i] = '--allow-write') or (Argv[i] = '--mcp-allow-write') then
      AllowWrite := True;

  { Stdio MCP runs without a chat provider -- we never call out to an
    LLM, we just expose corpora to the host. Register the read-only
    data tools directly; skip RegisterFSTools / RegisterShellTool /
    RegisterExecuteCodeTool (writes / shell-out / sandbox), keep the
    surface scoped to the "live source of truth" data. The HTTP
    --mcp-allow-write knob also tightens this -- but for stdio,
    register-only-what-we-want-to-expose stays a hard wall. }
  Reg := TToolRegistry.Create;
  try
    RegisterMemoryTools(Reg);
    { The fact store's semantic layer, same as the agent / TUI / gateway
      entrypoints. Without this an MCP-only host reads and writes facts
      with no vector column at all -- the rows are saved, but every recall
      is keyword-ranked and nothing an external client writes is reachable
      semantically until some other entrypoint backfills it. }
    EnableBestFactEmbedder(GetHome);
    RegisterKBTools(Reg);
    RegisterSessionSearchTool(Reg);
    { Database tools -- only when the operator configured a "database" section,
      so a host without one never sees always-erroring db_* tools. Registered
      here (not via RegisterSkills) to keep the tight, hand-picked surface. The
      read tools auto-expose (tcReadOnly); db_execute needs --allow-write AND a
      non-readonly connection. Logs to stderr; stdout stays clean JSON-RPC. }
    Cfg := LoadConfig;
    try
      if Trim(Cfg.DatabaseJSON) <> '' then
      begin
        RegisterDBTools(Reg);
        NDb := SetDBConfigFromJSON(Cfg.DatabaseJSON);
        if AllowWrite then WriteNote := ' (writes allowed)' else WriteNote := ' (read-only)';
        LogInfo('mcp stdio: exposing db_* tools for %d connection(s)%s', [NDb, WriteNote]);
      end;
    finally
      Cfg.Free;
    end;
    Srv := TMCPServerCore.Create(Reg, AllowWrite, '');
    try
      while not Eof(Input) do
      begin
        ReadLn(Input, Line);
        if Trim(Line) = '' then Continue;
        Resp := Srv.HandleRequest(Line);
        if Resp <> '' then
        begin
          WriteLn(Output, Resp);
          Flush(Output);
        end;
      end;
    finally
      Srv.Free;
    end;
  finally
    Reg.Free;
  end;
  Result := 0;
end;

function Cmd_MCP_Run(const Argv: array of string): Integer;
var
  Sub: string;
begin
  if Length(Argv) = 0 then begin Help; Exit(1); end;
  Sub := Argv[0];
  if      Sub = 'list'    then Result := DoList
  else if Sub = 'add'     then Result := DoAdd(Argv)
  else if Sub = 'remove'  then Result := DoRemove(Argv)
  else if Sub = 'show'    then Result := DoShow(Argv)
  else if Sub = 'test'    then Result := DoTest(Argv)
  else if Sub = 'edit'    then Result := DoEdit(Argv)
  else if Sub = 'catalog' then Result := DoCatalog
  else if Sub = 'search'  then Result := DoSearch(Argv)
  else if Sub = 'install' then Result := DoInstall(Argv)
  else if Sub = 'auth'    then Result := DoAuth(Argv)
  else if Sub = 'stdio'   then Result := DoStdio(Argv)
  else begin Help; Result := 1; end;
end;

end.
