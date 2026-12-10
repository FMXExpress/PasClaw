(*
  PasClaw.MCP.Directory -- the pasclaw.dev MCP directory, for the MCP
  pages of the clients (the web UI, Studio): what GET /v1/mcp/directory
  and GET /v1/mcp/directory/<slug> answer.

  The list is the registry's GET /mcp (PasClaw.MCP.Hub): slug, name,
  summary and transport for each server -- enough to show and search, not
  to add. A server's own record (GET /mcp/<slug>) is what adding needs:
  its URL or command, the variable its token is read from, its docs. It
  is answered in the shape GET /v1/mcp/catalog gives the bundled
  servers, so a client fills its Add form the same way from either.

  Cached, so the page opens at once and works offline: the list in
  memory and on disk (<home>/cache/mcp-directory.json), a server's record
  in memory, each for MCPDirectoryTTLSeconds. Refresh (the pages'
  Refresh button, ?refresh=1) reads the registry again whatever the
  cache's age. When the registry cannot be read the last list is given
  as it was (source "cache", stale), and with none the bundled servers
  (source "built-in"), with the reason in "error" either way.
*)
unit PasClaw.MCP.Directory;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

const
  MCPDirectoryTTLSeconds = 6 * 60 * 60;

(* {"servers":[{"slug","name","summary","transport","category","tags"}],
    "source":"hub"|"cache"|"built-in", "fetched_at":<unix s, 0 built-in>,
    "stale":<the registry could not be read>, "error":"<why>",
    "site":"<the registry's web site>", "ttl":<seconds>} *)
function MCPDirectoryListJSON(Refresh: Boolean): string;

(* One server, as GET /v1/mcp/catalog gives one (name, description,
   transport, cmd, args, env_var, auth_format, requires_oauth, docs) plus
   slug, display_name, description_markdown, install_snippet, category,
   tags, hub_transport and source. Status: 200; 400 a slug that is no
   slug; 404 none of that name; 422 a transport PasClaw cannot connect
   to; 502 the registry could not be read (and it is no bundled one). *)
function MCPDirectoryEntryJSON(const Slug: string; Refresh: Boolean;
                               out Status: Integer): string;

function MCPDirectoryCachePath: string;

{ The memory cache forgotten (the disk cache stays). }
procedure ForgetMCPDirectory;

implementation

uses
  SysUtils, Classes, SyncObjs, DateUtils,
  PasClaw.JSON,
  PasClaw.Utils,
  PasClaw.Config,
  PasClaw.Logger,
  PasClaw.MCP.Catalog,
  PasClaw.MCP.Hub;

var
  GLock: TCriticalSection;
  GServers: string = '';      { the list's servers array, '' none }
  GFetchedAt: Int64 = 0;
  GEntrySlugs: TStringList;   { a server's record, by slug }
  GEntryBodies: TStringList;
  GEntryAts: array of Int64;

function NowUnix: Int64;
begin
  Result := DateTimeToUnix(Now, False);
end;

function MCPDirectoryCachePath: string;
begin
  Result := JoinPath(JoinPath(GetHome, 'cache'), 'mcp-directory.json');
end;

procedure ForgetMCPDirectory;
begin
  GLock.Acquire;
  try
    GServers := '';
    GFetchedAt := 0;
    GEntrySlugs.Clear;
    GEntryBodies.Clear;
    SetLength(GEntryAts, 0);
  finally
    GLock.Release;
  end;
end;

function SplitTags(const S: string): TJsonArray;
var
  Rest, T: string;
  P: Integer;
begin
  Result := TJsonArray.Create;
  Rest := S;
  while Rest <> '' do
  begin
    P := Pos(',', Rest);
    if P = 0 then P := Length(Rest) + 1;
    T := Trim(Copy(Rest, 1, P - 1));
    Delete(Rest, 1, P);
    if T <> '' then Result.AddStr(T);
  end;
end;

function ServersFromHub(const R: TMCPHubResultArray): string;
var
  Arr, Tags: TJsonArray;
  Item: TJsonObject;
  i: Integer;
  T: string;
begin
  Arr := TJsonArray.Create;
  try
    for i := 0 to High(R) do
    begin
      Item := TJsonObject.Create;
      Item.PutStr('slug', R[i].Slug);
      Item.PutStr('name', R[i].DisplayName);
      Item.PutStr('summary', R[i].Summary);
      T := LowerCase(Trim(R[i].Transport));
      if T = '' then T := 'http';
      Item.PutStr('transport', T);
      Item.PutStr('category', R[i].Category);
      Tags := SplitTags(R[i].Tags);
      Item.PutArray('tags', Tags);
      Arr.AddObject(Item);
    end;
    Result := Arr.ToJSON;
  finally
    Arr.Free;
  end;
end;

function ServersFromBuiltIn: string;
var
  E: TMCPCatalogEntryArray;
  Arr, Tags: TJsonArray;
  Item: TJsonObject;
  i: Integer;
begin
  E := KnownMCPServers;
  Arr := TJsonArray.Create;
  try
    for i := 0 to High(E) do
    begin
      Item := TJsonObject.Create;
      Item.PutStr('slug', E[i].Name);
      Item.PutStr('name', E[i].Name);
      Item.PutStr('summary', E[i].Desc);
      if CatalogEntryIsStdio(E[i]) then Item.PutStr('transport', 'stdio')
      else Item.PutStr('transport', 'http');
      Item.PutStr('category', '');
      Tags := TJsonArray.Create;
      Item.PutArray('tags', Tags);
      Arr.AddObject(Item);
    end;
    Result := Arr.ToJSON;
  finally
    Arr.Free;
  end;
end;

function LoadDiskList(out Servers: string; out At: Int64): Boolean;
var
  Root: TJsonObject;
  Arr: TJsonArray;
  Path: string;
begin
  Result := False;
  Servers := '';
  At := 0;
  Path := MCPDirectoryCachePath;
  if not FileExists(Path) then Exit;
  Root := nil;
  try
    try
      Root := TJsonObject.Parse(ReadFileText(Path));
    except
      Exit;
    end;
    if Root = nil then Exit;
    Arr := Root.ChildArray('servers');
    if Arr = nil then Exit;
    try
      if Arr.Count = 0 then Exit;
      Servers := Arr.ToJSON;
    finally
      Arr.Free;
    end;
    At := Root.GetInt('fetched_at', 0);
    Result := True;
  finally
    Root.Free;
  end;
end;

procedure SaveDiskList(const Servers: string; At: Int64);
var
  Path: string;
begin
  Path := MCPDirectoryCachePath;
  try
    ForceDirectories(ExtractFileDir(Path));
    WriteFileText(Path, '{"fetched_at":' + IntToStr(At) + ',"servers":' + Servers + '}');
  except
    on E: Exception do
      LogWarn('mcp-directory: could not save the cache %s: %s', [Path, E.Message]);
  end;
end;

function ListReply(const Servers, Source: string; At: Int64; Stale: Boolean;
                   const Err: string): string;
var
  Root: TJsonObject;
begin
  Root := TJsonObject.Create;
  try
    Root.PutRaw('servers', Servers);
    Root.PutStr('source', Source);
    Root.PutInt('fetched_at', At);
    Root.PutBool('stale', Stale);
    Root.PutStr('error', Err);
    Root.PutStr('site', MCPHubSiteURL);
    Root.PutInt('ttl', MCPDirectoryTTLSeconds);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

function MCPDirectoryListJSON(Refresh: Boolean): string;
var
  Servers, Err: string;
  At, NowS: Int64;
  R: TMCPHubResultArray;
begin
  NowS := NowUnix;
  GLock.Acquire;
  try
    Servers := GServers;
    At := GFetchedAt;
  finally
    GLock.Release;
  end;
  { a restart keeps what was fetched: the page opens at once, and offline }
  if (Servers = '') and LoadDiskList(Servers, At) then
  begin
    GLock.Acquire;
    try
      if GServers = '' then
      begin
        GServers := Servers;
        GFetchedAt := At;
      end;
    finally
      GLock.Release;
    end;
  end;
  if (not Refresh) and (Servers <> '') and (NowS - At >= 0) and
     (NowS - At < MCPDirectoryTTLSeconds) then
    Exit(ListReply(Servers, 'hub', At, False, ''));

  Err := '';
  if SearchMCPHub('', 100, R, Err) and (Length(R) > 0) then
  begin
    Servers := ServersFromHub(R);
    At := NowS;
    GLock.Acquire;
    try
      GServers := Servers;
      GFetchedAt := At;
    finally
      GLock.Release;
    end;
    SaveDiskList(Servers, At);
    Exit(ListReply(Servers, 'hub', At, False, ''));
  end;
  if Err = '' then Err := 'the directory listed no servers';
  LogWarn('mcp-directory: the directory could not be read: %s', [Err]);
  if Servers <> '' then
    Result := ListReply(Servers, 'cache', At, True, Err)
  else
    Result := ListReply(ServersFromBuiltIn, 'built-in', 0, True, Err);
end;

function ValidSlug(const S: string): Boolean;
var
  i: Integer;
  C: Char;
begin
  Result := (S <> '') and (Length(S) <= 120);
  if not Result then Exit;
  for i := 1 to Length(S) do
  begin
    C := S[i];
    if not (((C >= 'a') and (C <= 'z')) or ((C >= 'A') and (C <= 'Z')) or
            ((C >= '0') and (C <= '9')) or (C = '-') or (C = '_') or (C = '.')) then
      Exit(False);
  end;
end;

function ErrorJSON(const Msg, Slug: string): string;
var
  Root: TJsonObject;
begin
  Root := TJsonObject.Create;
  try
    Root.PutStr('error', Msg);
    Root.PutStr('slug', Slug);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

{ A catalog entry in GET /v1/mcp/catalog's shape, and what the registry's
  record adds when there is one (Rec; nil for a bundled server). }
function EntryReply(const E: TMCPCatalogEntry; Rec: TJsonObject;
                    const Slug, Source: string): string;
var
  Root: TJsonObject;
  Tags, RecTags: TJsonArray;
  i: Integer;
begin
  Root := TJsonObject.Create;
  try
    Root.PutStr('slug', Slug);
    Root.PutStr('name', E.Name);
    Root.PutStr('description', E.Desc);
    if CatalogEntryIsStdio(E) then
    begin
      Root.PutStr('transport', 'stdio');
      Root.PutStr('cmd', E.Cmd);
      Root.PutStr('args', E.CmdArgs);
    end
    else
    begin
      Root.PutStr('transport', 'http');
      Root.PutStr('cmd', E.URL);
      Root.PutStr('args', '');
    end;
    Root.PutStr('env_var', E.EnvVar);
    Root.PutStr('auth_format', E.AuthFmt);
    Root.PutBool('requires_oauth', E.RequiresOAuth);
    Root.PutStr('docs', E.Docs);
    if Rec <> nil then
    begin
      Root.PutStr('display_name', Rec.GetStr('displayName', E.Name));
      Root.PutStr('description_markdown', Rec.GetStr('descriptionMarkdown', ''));
      Root.PutStr('install_snippet', Rec.GetStr('installSnippet', ''));
      Root.PutStr('category', Rec.GetStr('category', ''));
      Root.PutStr('hub_transport', LowerCase(Rec.GetStr('transport', '')));
      { copied: ChildArray only wraps the record's own array, which Rec
        frees -- moved into Root it would be freed twice }
      Tags := TJsonArray.Create;
      RecTags := Rec.ChildArray('tags');
      if RecTags <> nil then
      try
        for i := 0 to RecTags.Count - 1 do
          if RecTags.ItemStr(i, '') <> '' then Tags.AddStr(RecTags.ItemStr(i, ''));
      finally
        RecTags.Free;
      end;
      Root.PutArray('tags', Tags);
    end
    else
    begin
      Root.PutStr('display_name', E.Name);
      Root.PutStr('description_markdown', '');
      Root.PutStr('install_snippet', '');
      Root.PutStr('category', '');
      Root.PutStr('hub_transport', '');
      Tags := TJsonArray.Create;
      Root.PutArray('tags', Tags);
    end;
    Root.PutStr('source', Source);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

function CachedEntry(const Slug: string; out Body: string; out At: Int64): Boolean;
var
  i: Integer;
begin
  Result := False;
  Body := '';
  At := 0;
  GLock.Acquire;
  try
    i := GEntrySlugs.IndexOf(LowerCase(Slug));
    if i < 0 then Exit;
    Body := GEntryBodies[i];
    At := GEntryAts[i];
    Result := True;
  finally
    GLock.Release;
  end;
end;

procedure CacheEntry(const Slug, Body: string; At: Int64);
var
  i: Integer;
begin
  GLock.Acquire;
  try
    i := GEntrySlugs.IndexOf(LowerCase(Slug));
    if i < 0 then
    begin
      { a few hundred at most: past that, start again }
      if GEntrySlugs.Count >= 500 then
      begin
        GEntrySlugs.Clear;
        GEntryBodies.Clear;
        SetLength(GEntryAts, 0);
      end;
      GEntrySlugs.Add(LowerCase(Slug));
      GEntryBodies.Add(Body);
      SetLength(GEntryAts, Length(GEntryAts) + 1);
      i := High(GEntryAts);
    end
    else
      GEntryBodies[i] := Body;
    GEntryAts[i] := At;
  finally
    GLock.Release;
  end;
end;

function MCPDirectoryEntryJSON(const Slug: string; Refresh: Boolean;
                               out Status: Integer): string;
var
  Body, Err: string;
  At, NowS: Int64;
  Root: TJsonObject;
  E, B: TMCPCatalogEntry;
  Fresh: Boolean;
begin
  if not ValidSlug(Slug) then
  begin
    Status := 400;
    Exit(ErrorJSON('not a directory slug', Slug));
  end;
  NowS := NowUnix;
  Fresh := (not Refresh) and CachedEntry(Slug, Body, At) and (NowS - At >= 0) and
           (NowS - At < MCPDirectoryTTLSeconds);
  Err := '';
  if not Fresh then
  begin
    if FetchMCPHubEntryJSON(Slug, Body, Err) then
      CacheEntry(Slug, Body, NowS)
    else
      Body := '';
  end;

  if Body = '' then
  begin
    { the registry is out of reach, or has no such server: a bundled one
      is still known }
    if FindCatalogEntry(Slug, E) then
    begin
      Status := 200;
      Exit(EntryReply(E, nil, Slug, 'built-in'));
    end;
    if Err = 'not found' then
    begin
      Status := 404;
      Exit(ErrorJSON('no server called "' + Slug + '" in the directory', Slug));
    end;
    Status := 502;
    Exit(ErrorJSON('the directory could not be read: ' + Err, Slug));
  end;

  Root := nil;
  try
    try
      Root := TJsonObject.Parse(Body);
    except
      Root := nil;
    end;
    if Root = nil then
    begin
      Status := 502;
      Exit(ErrorJSON('the directory sent something that is not JSON', Slug));
    end;
    if not ProjectHubEntryToCatalog(Root, E, Err) then
    begin
      if Pos('not supported', Err) > 0 then
      begin
        Status := 422;
        Exit(ErrorJSON(Err + ' yet: PasClaw connects to http, sse, streamable-http and stdio servers', Slug));
      end;
      Status := 502;
      Exit(ErrorJSON(Err, Slug));
    end;
    { One PasClaw bundles: its sign-in is what PasClaw tested (Replicate
      is OAuth-only, whatever token variable a listing names) }
    if FindCatalogEntry(Slug, B) then
    begin
      E.EnvVar := B.EnvVar;
      E.AuthFmt := B.AuthFmt;
      E.RequiresOAuth := B.RequiresOAuth;
      if E.Docs = '' then E.Docs := B.Docs;
    end;
    Status := 200;
    Result := EntryReply(E, Root, Slug, 'hub');
  finally
    Root.Free;
  end;
end;

initialization
  GLock := TCriticalSection.Create;
  GEntrySlugs := TStringList.Create;
  GEntryBodies := TStringList.Create;

finalization
  GEntryBodies.Free;
  GEntrySlugs.Free;
  GLock.Free;

end.
