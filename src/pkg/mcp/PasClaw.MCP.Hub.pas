(*
  PasClaw.MCP.Hub -- pasclaw.dev MCP registry client + the resolver
  that prefers hub entries over the built-in 5-entry catalog with a
  fast offline fallback.

  Endpoints (base: https://pasclaw.dev/api/public/v1, or
  PASCLAW_MCP_HUB_URL when set):

    GET /mcp?q=<query>&limit=<n>
       {"results":[{"slug":"…","displayName":"…","summary":"…",
                    "category":"…","tags":[…],"transport":"http",
                    "endpointUrl":"…","repoUrl":"…",
                    "homepageUrl":"…"}]}

    GET /mcp/<slug>
       {"slug":"…", … full entry detail including transport,
        endpointUrl, command, args[], envSchema[], tools[], repoUrl,
        homepageUrl, installSnippet, viewCount, moderation}

  PasClaw's existing TMCPCatalogEntry shape is HTTP-only (URL +
  EnvVar + AuthFmt). For v1 we filter the hub response down to
  transport=="http" entries and map their fields onto that record;
  stdio-transport entries are skipped with a debug log. Adding
  stdio support means extending TMCPCatalogEntry to carry command
  + args -- separate change.

  Offline behaviour: ResolveMCPCatalog tries the hub with a 5s
  timeout; on ANY failure (DNS, TLS, 5xx, parse error) it returns
  the bundled KnownMCPServers list with Source = 'builtin' so the
  caller can print "(offline)" / "(hub)" attribution. Search has
  no fallback -- it's an explicit hub query.
*)
unit PasClaw.MCP.Hub;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

uses
  SysUtils,
  PasClaw.JSON,
  PasClaw.MCP.Catalog;

type
  TMCPHubResult = record
    Slug:        string;
    DisplayName: string;
    Summary:     string;
    Category:    string;
    Tags:        string;
    Transport:   string;
    EndpointURL: string;
    RepoURL:     string;
    HomepageURL: string;
  end;
  TMCPHubResultArray = array of TMCPHubResult;

{ Search the pasclaw.dev MCP registry. Hub-only -- no fallback, since
  search needs the live registry to be useful (the bundled 5-entry
  list is too small to be worth searching). }
function SearchMCPHub(const Query: string; Limit: Integer;
                     out Results: TMCPHubResultArray;
                     out ErrMsg: string): Boolean;

{ Resolve the MCP catalog: try the hub first, fall back to the
  bundled KnownMCPServers list on failure. Source = 'hub' when the
  hub returned results, 'builtin' when we fell back, 'empty' when
  the hub returned an empty result set (treated as builtin
  fallback). All hub entries with transport != 'http' are skipped
  in v1; the count surfaces in HubSkipped for the caller's log
  line. }
function ResolveMCPCatalog(out Entries: TMCPCatalogEntryArray;
                           out Source: string;
                           out HubSkipped: Integer;
                           out HubErr: string): Boolean;

{ Look up a single hub entry by slug and project it onto the
  catalog record shape. Used by `pasclaw mcp install <slug>` so any
  hub-registered server is installable, not just the bundled 5.
  Returns False with ErrMsg = 'not found' (404) when the slug
  isn't on the hub. Non-HTTP transports surface ErrMsg = 'transport
  <kind> not supported yet' so the user gets a useful message
  rather than a generic install failure. }
function GetMCPHubEntry(const Slug: string;
                        out Entry: TMCPCatalogEntry;
                        out ErrMsg: string): Boolean;

(* Project a list-endpoint summary record. The /mcp?limit=N response
   carries only four fields per result -- slug, displayName, summary,
   transport -- enough to populate `pasclaw mcp catalog` rows but NOT
   enough to install (no endpointUrl, no command, no args). Use this
   for catalog browsing; `mcp install <slug>` then fetches the
   per-slug detail and calls ProjectHubEntryToCatalog for the full
   shape.

   Returns False only when the entry is structurally unusable for
   display (missing slug). Unknown transports DO project; the catalog
   display tags them so the operator can see what's available even
   if our HTTP / stdio client can't yet route them. Install-time
   rejection lives in ProjectHubEntryToCatalog. *)
function ProjectHubSummaryToCatalog(Root: TJsonObject;
                                     out Entry: TMCPCatalogEntry;
                                     out ErrMsg: string): Boolean;

{ Project a per-slug detail record onto a TMCPCatalogEntry the
  install command can consume. Requires endpointUrl (for HTTP /
  SSE / Streamable HTTP) or command (for stdio). Used by
  GetMCPHubEntry which fetches /mcp/<slug>. Unknown / unsupported
  transports return False with ErrMsg naming the kind. }
function ProjectHubEntryToCatalog(Root: TJsonObject;
                                   out Entry: TMCPCatalogEntry;
                                   out ErrMsg: string): Boolean;

{ The registry's API base: https://pasclaw.dev/api/public/v1, or
  PASCLAW_MCP_HUB_URL when set (a self-hosted registry; the tests' fake). }
function MCPHubBaseURL: string;

{ The registry's web site, for a server's page: the API base without its
  /api/public/v1 (https://pasclaw.dev). }
function MCPHubSiteURL: string;

{ GET /mcp/<slug> as it came: the per-server record, for a caller that
  wants more of it than the catalog projection (its description, its
  install snippet). ErrMsg 'not found' on a 404. }
function FetchMCPHubEntryJSON(const Slug: string;
                              out Body, ErrMsg: string): Boolean;

implementation

uses
  PasClaw.Logger,
  PasClaw.Providers.HTTP;

const
  DefaultHubBaseURL = 'https://pasclaw.dev/api/public/v1';
  ListEndpoint      = '/mcp';
  GetEndpoint       = '/mcp/';
  CatalogTimeoutSec = 5;    { short -- keep `mcp catalog` snappy }
  SearchTimeoutSec  = 15;
  GetTimeoutSec     = 15;

function MCPHubBaseURL: string;
begin
  Result := Trim(GetEnvironmentVariable('PASCLAW_MCP_HUB_URL'));
  if Result = '' then Result := DefaultHubBaseURL;
  while (Result <> '') and (Result[Length(Result)] = '/') do
    SetLength(Result, Length(Result) - 1);
end;

function MCPHubSiteURL: string;
const
  ApiPath = '/api/public/v1';
begin
  Result := MCPHubBaseURL;
  if (Length(Result) > Length(ApiPath)) and
     SameText(Copy(Result, Length(Result) - Length(ApiPath) + 1, MaxInt), ApiPath) then
    SetLength(Result, Length(Result) - Length(ApiPath));
end;

function UrlEncode(const S: string): string;
var
  i: Integer;
  C: Char;
begin
  Result := '';
  for i := 1 to Length(S) do
  begin
    C := S[i];
    if ((C >= 'A') and (C <= 'Z')) or
       ((C >= 'a') and (C <= 'z')) or
       ((C >= '0') and (C <= '9')) or
       (C = '-') or (C = '_') or (C = '.') or (C = '~') then
      Result := Result + C
    else
      Result := Result + Format('%%%2.2X', [Ord(C)]);
  end;
end;

function CommaJoinArray(Arr: TJsonArray): string;
var
  i: Integer;
  S: string;
begin
  Result := '';
  if Arr = nil then Exit;
  for i := 0 to Arr.Count - 1 do
  begin
    S := Arr.ItemStr(i, '');
    if S = '' then Continue;
    if Result <> '' then Result := Result + ', ';
    Result := Result + S;
  end;
end;

function DoGetJSON(const URL: string; TimeoutSec: Integer;
                   out Body, ErrMsg: string): Boolean;
var
  Headers: array of THeaderPair;
  Resp: THTTPResult;
begin
  Result := False;
  ErrMsg := '';
  SetLength(Headers, 0);
  Resp := GetJSONURL(URL, Headers, TimeoutSec);
  if (Resp.StatusCode < 200) or (Resp.StatusCode >= 300) then
  begin
    if Resp.StatusCode = 404 then ErrMsg := 'not found'
    else if Resp.ErrorMsg <> '' then ErrMsg := Format('http %d: %s', [Resp.StatusCode, Resp.ErrorMsg])
    else ErrMsg := Format('http %d', [Resp.StatusCode]);
    Exit;
  end;
  Body := Resp.Body;
  Result := True;
end;

function SearchMCPHub(const Query: string; Limit: Integer;
                     out Results: TMCPHubResultArray;
                     out ErrMsg: string): Boolean;
var
  URL, Body, S: string;
  Root: TJsonObject;
  Arr, TagsArr: TJsonArray;
  Item: TJsonObject;
  i: Integer;
  Res: TMCPHubResult;
begin
  Result := False;
  ErrMsg := '';
  SetLength(Results, 0);
  if Limit <= 0 then Limit := 25;
  if Limit > 100 then Limit := 100;

  URL := MCPHubBaseURL + ListEndpoint + '?limit=' + IntToStr(Limit);
  if Trim(Query) <> '' then
    URL := URL + '&q=' + UrlEncode(Query);
  LogDebug('mcp-hub: GET %s', [URL]);
  if not DoGetJSON(URL, SearchTimeoutSec, Body, ErrMsg) then Exit;

  Root := nil;
  try
    try
      Root := TJsonObject.Parse(Body);
    except
      on E: Exception do
      begin
        ErrMsg := 'malformed JSON response: ' + E.Message;
        Exit;
      end;
    end;
    if Root = nil then
    begin
      ErrMsg := 'malformed JSON response';
      Exit;
    end;
    Arr := Root.ChildArray('results');
    if Arr = nil then Exit(True);
    try
      for i := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(i);
        if Item = nil then Continue;
        try
          S := Item.GetStr('slug', '');
          if S = '' then Continue;
          Res.Slug        := S;
          Res.DisplayName := Item.GetStr('displayName', S);
          Res.Summary     := Item.GetStr('summary', '');
          Res.Category    := Item.GetStr('category', '');
          Res.Transport   := Item.GetStr('transport', '');
          Res.EndpointURL := Item.GetStr('endpointUrl', '');
          Res.RepoURL     := Item.GetStr('repoUrl', '');
          Res.HomepageURL := Item.GetStr('homepageUrl', '');
          TagsArr := Item.ChildArray('tags');
          if TagsArr <> nil then
          try
            Res.Tags := CommaJoinArray(TagsArr);
          finally
            TagsArr.Free;
          end
          else
            Res.Tags := '';
          SetLength(Results, Length(Results) + 1);
          Results[High(Results)] := Res;
        finally
          Item.Free;
        end;
      end;
    finally
      Arr.Free;
    end;
    Result := True;
  finally
    Root.Free;
  end;
end;

function FindFirstEnvVar(EnvSchema: TJsonArray): string;
{ Pull the first required env-var name out of envSchema. The
  registry entry shape isn't fully nailed in the OpenAPI summary,
  so we tolerate either an object with name + required keys, or
  just name (required defaulting to True). Used to populate the
  TMCPCatalogEntry.EnvVar field. }
var
  i: Integer;
  Item: TJsonObject;
  Name: string;
  Required: Boolean;
begin
  Result := '';
  if EnvSchema = nil then Exit;
  for i := 0 to EnvSchema.Count - 1 do
  begin
    Item := EnvSchema.ItemObject(i);
    if Item = nil then Continue;
    try
      Name := Item.GetStr('name', '');
      Required := Item.GetBool('required', True);
      if Required and (Name <> '') then
      begin
        Result := Name;
        Exit;
      end;
    finally
      Item.Free;
    end;
  end;
end;

function ContainsWhitespace(const S: string): Boolean;
var
  i: Integer;
begin
  Result := False;
  for i := 1 to Length(S) do
    if (S[i] = ' ') or (S[i] = #9) then Exit(True);
end;

function QuoteForSplitArgs(const S: string): string;
{ Wrap an arg in double quotes when it carries whitespace so the
  round-trip through PasClaw.MCP.StdioClient.SplitArgs gives the same
  argv on the other side. SplitArgs honors paired single + double
  quotes; if the arg itself contains double quotes we fall back to
  single-quote wrap (and vice versa). Arg with BOTH quote kinds is
  exotic enough that we let the worse-of-two outcomes through (double-
  quote wrap; the inner double quote terminates early). The MCP
  servers we route here ship short flag-shaped argv, so the both-
  quote case never occurs in practice. }
begin
  if not ContainsWhitespace(S) then
    Exit(S);
  if Pos('"', S) = 0 then
    Result := '"' + S + '"'
  else if Pos('''', S) = 0 then
    Result := '''' + S + ''''
  else
    Result := '"' + S + '"';
end;

function JoinHubArgs(Arr: TJsonArray): string;
{ Flatten a hub args[] string array into the space-joined form
  TMCPServer.Args stores. Hub entries spell each argv slot as its own
  string ("npx", "-y", "@modelcontextprotocol/server-github"); the
  installed config holds them as one space-separated token because
  PasClaw.Platform.TStdioProcess.Spawn re-tokenises via SplitArgs
  (same convention the by-hand `pasclaw mcp add` path uses).

  Args containing whitespace get quote-wrapped so the SplitArgs
  round-trip rebuilds the original argv -- without that a hub
  arg like "--prompt say hello" would re-split into three slots and
  the spawned binary would see a broken flag. }
var
  i: Integer;
  S: string;
begin
  Result := '';
  if Arr = nil then Exit;
  for i := 0 to Arr.Count - 1 do
  begin
    S := Arr.ItemStr(i, '');
    if S = '' then Continue;
    if Result <> '' then Result := Result + ' ';
    Result := Result + QuoteForSplitArgs(S);
  end;
end;

function ProjectHubSummaryToCatalog(Root: TJsonObject;
                                     out Entry: TMCPCatalogEntry;
                                     out ErrMsg: string): Boolean;
(* Lenient projector for /mcp?limit=N list responses. The list
   endpoint returns only the four summary fields per result:
   slug, displayName, summary, transport. We populate Name +
   Transport + Desc + (when present) Docs and leave URL / Cmd /
   CmdArgs / EnvVar empty -- the catalog command displays just
   name + transport + summary, and install fetches the full
   detail per slug via GetMCPHubEntry anyway, so the missing
   install-time fields aren't a problem here.

   Rejection is narrow: only missing slug is fatal (a record we
   can't even identify). Unknown transports DO project so the
   operator sees what's in the registry; install-time strict
   transport validation is in ProjectHubEntryToCatalog. *)
begin
  Result := False;
  FillChar(Entry, SizeOf(Entry), 0);
  Entry.Name := Root.GetStr('slug', '');
  if Entry.Name = '' then
  begin
    ErrMsg := 'hub entry missing slug';
    Exit;
  end;
  Entry.Transport := LowerCase(Root.GetStr('transport', 'http'));
  Entry.Desc      := Root.GetStr('summary', '');
  { Detail-endpoint extras (homepageUrl / repoUrl) aren't in the
    list response; they're a no-op when absent. }
  Entry.Docs      := Root.GetStr('homepageUrl', '');
  if Entry.Docs = '' then Entry.Docs := Root.GetStr('repoUrl', '');
  Result := True;
end;

function ProjectHubEntryToCatalog(Root: TJsonObject;
                                   out Entry: TMCPCatalogEntry;
                                   out ErrMsg: string): Boolean;
{ Map one hub-registry record onto a TMCPCatalogEntry the install
  command can consume. Three transports are accepted:

    "http"              -- single POST per request; the default.
    "sse"   / "stream"  -- HTTP endpoint that streams responses as
                            text/event-stream. PasClaw.MCP.HttpClient
                            speaks the MCP Streamable HTTP transport,
                            which Accepts both `application/json` and
                            `text/event-stream` responses, so SSE rows
                            from the hub install and connect through
                            the same code path as plain HTTP. Older
                            "long-lived GET + paired POST" SSE flavors
                            aren't implemented; if a particular SSE
                            server uses that older shape it will fail
                            at connect-time with a clear HTTP error
                            instead of being silently dropped at
                            install-time.
    "stdio"             -- spawn the listed command. The hub publishes
                            command + args[]; we map them into
                            TMCPCatalogEntry.Cmd and CmdArgs so the
                            install path can write a normal
                            TMCPServer row.

  Any other transport value is rejected with a clear ErrMsg so the
  caller can log "transport <x> not supported" rather than the prior
  generic "v1 is HTTP-only" message that confused even the operators
  whose entries WERE HTTP under the hood. }
var
  Transport, Slug, URL, Cmd: string;
  EnvArr, ArgsArr: TJsonArray;
begin
  Result := False;
  FillChar(Entry, SizeOf(Entry), 0);
  Slug := Root.GetStr('slug', '');
  if Slug = '' then
  begin
    ErrMsg := 'hub entry missing slug';
    Exit;
  end;
  Transport := LowerCase(Root.GetStr('transport', 'http'));

  Entry.Name := Slug;
  Entry.Desc := Root.GetStr('summary', '');
  Entry.Docs := Root.GetStr('homepageUrl', '');
  if Entry.Docs = '' then Entry.Docs := Root.GetStr('repoUrl', '');

  EnvArr := Root.ChildArray('envSchema');
  if EnvArr <> nil then
  try
    Entry.EnvVar := FindFirstEnvVar(EnvArr);
  finally
    EnvArr.Free;
  end;

  if (Transport = 'http') or (Transport = 'sse') or
     (Transport = 'streamable-http') or (Transport = 'stream') then
  begin
    URL := Root.GetStr('endpointUrl', '');
    if URL = '' then
    begin
      ErrMsg := 'hub entry missing endpointUrl';
      Exit;
    end;
    { Preserve the hub's transport name verbatim so `pasclaw mcp catalog`
      can flag SSE entries to the user -- the install / connect path
      treats them identically (TMCPHttpClient already accepts both
      application/json and text/event-stream responses), but knowing
      it's SSE up front helps debug the rare older-spec server that
      doesn't speak Streamable HTTP. }
    Entry.Transport := Transport;
    Entry.URL       := URL;
    if Entry.EnvVar <> '' then
      Entry.AuthFmt := 'Bearer %s';   { sane default; hub may carry an explicit format later }
    { Detail endpoint walked envSchema above -- EnvVar / AuthFmt are
      authoritative for HTTP rows from this point. Mark the auth
      posture as known so `mcp catalog` can render it truthfully. }
    Entry.AuthKnown := True;
    Result := True;
    Exit;
  end;

  if Transport = 'stdio' then
  begin
    Cmd := Root.GetStr('command', '');
    if Cmd = '' then
    begin
      ErrMsg := 'hub stdio entry missing command';
      Exit;
    end;
    Entry.Transport := 'stdio';
    Entry.Cmd       := Cmd;
    ArgsArr := Root.ChildArray('args');
    if ArgsArr <> nil then
    try
      Entry.CmdArgs := JoinHubArgs(ArgsArr);
    finally
      ArgsArr.Free;
    end;
    { stdio binaries read env vars themselves at spawn time -- AuthFmt
      doesn't apply. We still propagate EnvVar so the install command
      can warn the operator when the binary's required token isn't
      set in their shell. envSchema was walked above; EnvVar is
      authoritative even when blank. }
    Entry.AuthKnown := True;
    Result := True;
    Exit;
  end;

  ErrMsg := Format('transport %s not supported', [Transport]);
end;

function FetchMCPHubEntryJSON(const Slug: string;
                              out Body, ErrMsg: string): Boolean;
var
  URL: string;
begin
  Body := '';
  URL := MCPHubBaseURL + GetEndpoint + UrlEncode(Slug);
  LogDebug('mcp-hub: GET %s', [URL]);
  Result := DoGetJSON(URL, GetTimeoutSec, Body, ErrMsg);
end;

function GetMCPHubEntry(const Slug: string;
                        out Entry: TMCPCatalogEntry;
                        out ErrMsg: string): Boolean;
var
  URL, Body: string;
  Root: TJsonObject;
begin
  Result := False;
  ErrMsg := '';
  FillChar(Entry, SizeOf(Entry), 0);

  URL := MCPHubBaseURL + GetEndpoint + UrlEncode(Slug);
  LogDebug('mcp-hub: GET %s', [URL]);
  if not DoGetJSON(URL, GetTimeoutSec, Body, ErrMsg) then Exit;

  Root := nil;
  try
    try
      Root := TJsonObject.Parse(Body);
    except
      on E: Exception do
      begin
        ErrMsg := 'malformed JSON response: ' + E.Message;
        Exit;
      end;
    end;
    if Root = nil then
    begin
      ErrMsg := 'malformed JSON response';
      Exit;
    end;
    Result := ProjectHubEntryToCatalog(Root, Entry, ErrMsg);
  finally
    Root.Free;
  end;
end;

function ResolveMCPCatalog(out Entries: TMCPCatalogEntryArray;
                           out Source: string;
                           out HubSkipped: Integer;
                           out HubErr: string): Boolean;
var
  URL, Body: string;
  Root: TJsonObject;
  Arr: TJsonArray;
  Item: TJsonObject;
  i: Integer;
  Entry: TMCPCatalogEntry;
  ProjectErr: string;
begin
  { Result := False removed -- dead write per dcc64 H2077. The two
    success exits (hub fetch produced entries; builtin fallback) both
    explicitly set Result := True before returning. No code path
    leaves the function without one of those assignments. }
  Source := '';
  HubSkipped := 0;
  HubErr := '';
  SetLength(Entries, 0);

  URL := MCPHubBaseURL + ListEndpoint + '?limit=100';
  LogDebug('mcp-hub: GET %s', [URL]);

  if DoGetJSON(URL, CatalogTimeoutSec, Body, HubErr) then
  begin
    Root := nil;
    try
      try
        Root := TJsonObject.Parse(Body);
      except
        on E: Exception do
        begin
          HubErr := 'malformed JSON response: ' + E.Message;
          Root := nil;
        end;
      end;
      if Root <> nil then
      begin
        Arr := Root.ChildArray('results');
        if Arr <> nil then
        try
          for i := 0 to Arr.Count - 1 do
          begin
            Item := Arr.ItemObject(i);
            if Item = nil then Continue;
            try
              (* List endpoint returns a slim per-row summary:
                 just slug + displayName + summary + transport.
                 endpointUrl / command / args / envSchema only show
                 up in the per-slug detail. Use the summary projector
                 for catalog DISPLAY; install-time detail gets
                 fetched by GetMCPHubEntry per-slug and validated by
                 ProjectHubEntryToCatalog at that point. *)
              if ProjectHubSummaryToCatalog(Item, Entry, ProjectErr) then
              begin
                SetLength(Entries, Length(Entries) + 1);
                Entries[High(Entries)] := Entry;
              end
              else
              begin
                Inc(HubSkipped);
                LogDebug('mcp-hub: skipped %s -- %s',
                         [Item.GetStr('slug', '?'), ProjectErr]);
              end;
            finally
              Item.Free;
            end;
          end;
        finally
          Arr.Free;
        end;
      end;
    finally
      Root.Free;
    end;

    if Length(Entries) > 0 then
    begin
      Source := 'hub';
      Result := True;
      Exit;
    end;
    { Hub responded but returned nothing usable -- fall through to
      builtin so the user still gets the 5 bundled entries. Keep
      HubErr empty since this isn't really an error. }
  end;

  Entries := KnownMCPServers;
  Source := 'builtin';
  Result := True;
end;

end.
