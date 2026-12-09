(*
  PasClaw.Providers.Models -- live `/v1/models` discovery + on-disk cache.

  Three providers / one shape, all driven off TProviderSpec.Family:

    pfOpenAI     GET <base>/v1/models with Bearer auth (or no auth for
                 Ollama/vLLM/LM Studio with asNone). Response shape:
                 { "data": [ { "id":"gpt-4o-mini", "created":<unix>,
                               "owned_by":"openai" }, ... ] }
                 Used by openai, openrouter, groq, deepseek, mistral,
                 xai, qwen, zhipu, cerebras, moonshot, ollama, vllm,
                 lmstudio, litellm -- anything pfOpenAI-family. Each row
                 in the catalog shares this parser.

    pfAnthropic  GET <base>/v1/models with x-api-key auth +
                 anthropic-version header. Response shape:
                 { "data": [ { "id":"claude-opus-4-7",
                               "display_name":"Claude Opus 4.7",
                               "created_at":"2026-...Z" }, ... ] }

    pfGemini     GET <base>/v1beta/models?key=<key>. Response shape:
                 { "models": [ { "name":"models/gemini-3-flash",
                                 "displayName":"Gemini 3 Flash",
                                 "supportedGenerationMethods":["generateContent",...] },
                               ... ] }
                 We strip the "models/" prefix to get the wire id, and
                 filter out entries that don't list "generateContent" --
                 catalog rows like embedding-only or counter-only
                 models would 404 the chat path anyway.

  Cache lives at $PASCLAW_HOME/cache/models/<provider-name>.json with
  a fetched_at timestamp; LoadCachedModels signals staleness so
  `pasclaw model show` can suggest a refresh and onboarding can decide
  whether to refetch silently in the background.

  Cache key is the operator-facing TProviderConfig.Name (NOT the
  catalog Spec.Kind), so two named providers sharing one Kind but
  pointing at different APIBase/keys -- supported by
  NewProviderFromConfig -- each get their own roster file and don't
  clobber one another (Codex P2 on PR #171).

  Discovery never raises. Failure modes:
    - HTTP non-2xx          Ok=False, Source='', ErrMsg=<status>
    - JSON parse error      Ok=False, ErrMsg=<parse>
    - Empty model list      Ok=True with Length=0 (caller's choice)
    - Placeholder family    Ok=False, ErrMsg='not supported'

  The catalog's static DefaultModel still wins when discovery fails --
  Tools.Memory's "fall back to FTS5" pattern, applied to onboarding's
  model picker.
*)
unit PasClaw.Providers.Models;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Config,
  PasClaw.Providers.Catalog;

type
  TModelInfo = record
    Id:        string;       { wire id used in the chat request }
    Display:   string;       { human label if the provider gives one,
                               else Id verbatim }
    CreatedAt: Int64;        { unix seconds; 0 when the provider doesn't
                               expose creation time. Used for sort order
                               in the onboarding picker -- newest first. }
    ContextWindow: Integer;  { input tokens the list says the model takes
                               (Gemini inputTokenLimit, OpenRouter /
                               Together context_length, Groq
                               context_window, Mistral max_context_length,
                               vLLM max_model_len, Anthropic
                               max_input_tokens); 0 when it doesn't say.
                               Compaction's threshold follows it
                               (KnownContextWindow). }
  end;
  TModelInfoArray = array of TModelInfo;

  TModelDiscoveryResult = record
    Ok:        Boolean;       { True iff Models is the authoritative list
                                from the provider -- even if Length=0 }
    Models:    TModelInfoArray;
    Source:    string;        { 'live' / 'cache' / 'fallback' -- used for
                                the show command's "(cached 3 days ago)"
                                style annotation }
    ErrMsg:    string;        { populated when Ok=False; safe to surface
                                to the operator }
    FetchedAt: Int64;         { unix seconds; the cache's "as of" date }
  end;

(* Returns the cache file path even when the file doesn't exist. Caller
   doesn't need to create $PASCLAW_HOME/cache/models/ first;
   SaveCachedModels handles that. *)
function ModelCachePath(const Provider: string): string;

(* Returns False when no cache exists. When True, Result.Ok=True,
   Result.Source='cache', Result.FetchedAt is the original fetch's
   timestamp. *)
function LoadCachedModels(const Provider: string;
                          out R: TModelDiscoveryResult): Boolean;

procedure SaveCachedModels(const Provider: string;
                           const R: TModelDiscoveryResult);

(* Live discovery against the provider's /v1/models (or equivalent).
   Pass the resolved APIBase + APIKey from the operator's TConfig --
   the catalog default is fine when the operator hasn't overridden.
   Times out after TimeoutSec seconds; returns Ok=False with ErrMsg
   populated on any failure. *)
function DiscoverModels(const Spec: TProviderSpec;
                        const APIBase, APIKey: string;
                        TimeoutSec: Integer = 10): TModelDiscoveryResult;

(* The list a family's model-list answer holds: the parser DiscoverModels
   runs on the body, without the fetch. Exposed for tests. *)
function ParseModelList(const Spec: TProviderSpec; const Body: string): TModelDiscoveryResult;

(* The provider's cached list (Source 'cache'); with none, or with Refresh,
   a live fetch, saved to the cache when it lists any models. One live
   fetch per provider at a time: a caller that finds a fetch of the same
   provider in flight waits for it and takes the list it saved, so two
   requests at once -- the web UI's chat roster and a Settings picker on
   the same page load -- cost the provider one call, not two. A Refresh
   always fetches (after any fetch in flight). A failed fetch is returned
   as it is; the caller decides whether an older cache beats it. *)
function CachedOrDiscoverModels(const Provider: string;
                                const Spec: TProviderSpec;
                                const APIBase, APIKey: string;
                                Refresh: Boolean = False): TModelDiscoveryResult;

(* Resolve an operator-facing Provider Name (from Cfg.Providers[]) into
   (catalog Spec, effective APIBase, APIKey) for /v1/models discovery.
   Mirrors the path NewProviderFromConfig walks -- normalises Kind
   ("openai-compat" → "openai" / lowercase / trim), falls back to Name
   when Kind is blank, looks up the catalog. Same resolution
   `pasclaw model refresh` uses; exposed here so the TUI's inline
   /model auto-refresh stays consistent with the CLI without
   duplicating the Codex P2 normalisation logic from PR #171. *)
function ResolveProviderSpecForName(const Cfg: TConfig; const Name: string;
                                    out Spec: TProviderSpec;
                                    out Base, Key: string;
                                    out ErrMsg: string): Boolean;

(* The context window, in tokens, for Model as Provider serves it, and
   who said so. Provider is the serving provider's config entry name
   (PasClaw.Providers.Intf.ProviderEntryName) -- the same model id can be
   two endpoints with two limits (two vLLM servers loaded with different
   max_model_len), so both sources are kept per provider:
     'learned'   an overflow error from this provider, in this process,
                 stated it (NoteContextLimit) -- the server's own limit,
                 so it beats a list (an Ollama or LM Studio model is often
                 loaded with less than its nominal window). Only this
                 provider's own refusal counts.
     'provider'  this provider's cached model list says it (the list
                 filed under its entry name in cache/models/, written
                 whenever a list is fetched: onboarding, the model picker,
                 `pasclaw model refresh`; re-read when a file there
                 changes). When this provider has no list naming the
                 model, the SMALLEST window any other cached list gives
                 it -- compacting early is safe, overflowing is not.
   Nothing is fetched here. 0 and Source '' when neither knows. Matched
   without case. *)
function KnownContextWindow(const Provider, Model: string; out Source: string): Integer;

(* Fetch Provider's model list again (Cfg gives its address and key) when
   it could give Model the context window nothing gives it now: there is
   no cached list, the cached one was saved before lists recorded windows
   (2026-12-01; it has no "windows" mark), or it does not name Model (saved
   before the model was released). A list that names the model with no
   window is that provider's answer -- OpenAI's never gives one -- and is
   not fetched again. At most once per provider in this process, never
   when the config's context_window is set, under the same per-provider
   lock as the model picker's fetch. Background: the fetch runs on its own
   thread and this returns at once (a turn never waits for it; the loop
   reads the window again every iteration); else it waits, up to
   TimeoutSec. True when a list came back while it waited. *)
function RefreshModelsForWindow(const Cfg: TConfig; const Provider, Model: string;
                                Background: Boolean = False;
                                TimeoutSec: Integer = 5): Boolean;

(* Remember Tokens as Model's window, as Provider serves it, for the rest
   of the process -- what an overflow error said
   (PasClaw.Agent.Compact.ParseContextLimit), so the next pass compacts
   before the limit instead of after it. Another provider serving the
   same model id is not affected. Tokens <= 0 is ignored. *)
procedure NoteContextLimit(const Provider, Model: string; Tokens: Integer);

(* Human-readable "5 days ago" / "23 minutes ago" / "just now" for
   the cache freshness annotation. Caps at "1+ year ago" so old
   caches don't get a misleading huge number. *)
function HumanAge(UnixSeconds: Int64): string;

implementation

uses
  DateUtils, SyncObjs,
  PasClaw.Utils,
  PasClaw.Logger,
  PasClaw.JSON,
  PasClaw.Providers.HTTP,
  PasClaw.Providers.Types,
  PasClaw.Providers.Factory;       { NormalizeProviderKind for the
                                     ResolveProviderSpecForName helper }

const
  CACHE_SUBDIR = 'cache';          { two-segment subpath so JoinPath gets
                                     the host PathDelim right -- same trap
                                     PR #169 fixed elsewhere }
  CACHE_LEAF   = 'models';
  ANTHROPIC_VERSION_HEADER_VALUE = '2023-06-01';

{ ============================ path helpers ============================ }

function CacheDir: string;
begin
  Result := JoinPath(JoinPath(GetHome, CACHE_SUBDIR), CACHE_LEAF);
end;

function ModelCachePath(const Provider: string): string;
begin
  Result := JoinPath(CacheDir, LowerCase(Provider) + '.json');
end;

{ ============================ cache IO ============================ }

(* The context window a model-list row states, under whichever name its
   provider uses; 0 when none. OpenRouter also nests it under
   top_provider. *)
function ListedWindow(Item: TJsonObject): Integer;
const
  Keys: array[0..6] of string = ('context_window', 'context_length',
    'max_context_length', 'max_model_len', 'max_input_tokens',
    'inputTokenLimit', 'max_context_window');
var
  i: Integer;
  N: Int64;
  Top: TJsonObject;
begin
  Result := 0;
  if Item = nil then Exit;
  for i := 0 to High(Keys) do
  begin
    N := Item.GetInt(Keys[i], 0);
    if (N > 0) and (N <= MaxInt) then Exit(Integer(N));
  end;
  Top := Item.ChildObject('top_provider');
  if Top <> nil then
  try
    N := Top.GetInt('context_length', 0);
    if (N > 0) and (N <= MaxInt) then Result := Integer(N);
  finally
    Top.Free;
  end;
end;

function SerializeCache(const R: TModelDiscoveryResult): string;
var
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  i: Integer;
begin
  Root := TJsonObject.Create;
  try
    Root.PutInt('fetched_at', R.FetchedAt);
    Arr := TJsonArray.Create;
    for i := 0 to High(R.Models) do
    begin
      Item := TJsonObject.Create;
      Item.PutStr('id', R.Models[i].Id);
      if R.Models[i].Display <> '' then
        Item.PutStr('display', R.Models[i].Display);
      if R.Models[i].CreatedAt > 0 then
        Item.PutInt('created_at', R.Models[i].CreatedAt);
      if R.Models[i].ContextWindow > 0 then
        Item.PutInt('context_window', R.Models[i].ContextWindow);
      Arr.AddObject(Item);
    end;
    Root.PutArray('models', Arr);
    { this list records windows: a model in it with none has none to give }
    Root.PutBool('windows', True);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

function DeserializeCache(const S: string; out R: TModelDiscoveryResult): Boolean;
var
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  i: Integer;
  M: TModelInfo;
begin
  Result := False;
  R := Default(TModelDiscoveryResult);
  try
    Root := TJsonObject.Parse(S);
  except
    Exit;
  end;
  if Root = nil then Exit;
  try
    R.FetchedAt := Root.GetInt('fetched_at', 0);
    Arr := Root.ChildArray('models');
    if Arr = nil then Exit;
    try
      SetLength(R.Models, Arr.Count);
      for i := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(i);
        if Item = nil then Continue;
        try
          M.Id        := Item.GetStr('id', '');
          M.Display   := Item.GetStr('display', M.Id);
          M.CreatedAt := Item.GetInt('created_at', 0);
          M.ContextWindow := ListedWindow(Item);
          R.Models[i] := M;
        finally
          Item.Free;
        end;
      end;
    finally
      Arr.Free;
    end;
    R.Ok     := True;
    R.Source := 'cache';
    Result   := True;
  finally
    Root.Free;
  end;
end;

function LoadCachedModels(const Provider: string;
                          out R: TModelDiscoveryResult): Boolean;
var
  Path, Body: string;
begin
  R := Default(TModelDiscoveryResult);
  Path := ModelCachePath(Provider);
  if not FileExists(Path) then Exit(False);
  try
    Body := ReadFileText(Path);
  except
    on E: Exception do
    begin
      LogDebug('model cache: read failed for %s -- %s', [Path, E.Message]);
      Exit(False);
    end;
  end;
  Result := DeserializeCache(Body, R);
end;

procedure SaveCachedModels(const Provider: string;
                           const R: TModelDiscoveryResult);
var
  Path: string;
begin
  Path := ModelCachePath(Provider);
  try
    EnsureDir(ExtractFilePath(Path));
    WriteFileText(Path, SerializeCache(R));
  except
    on E: Exception do
      LogDebug('model cache: write failed for %s -- %s', [Path, E.Message]);
  end;
end;

var
  GFetchLocksGuard: TCriticalSection = nil;
  GFetchLocks: TStringList = nil;     { lower-cased provider name -> TCriticalSection }

function FetchLockFor(const Provider: string): TCriticalSection;
var
  i: Integer;
begin
  GFetchLocksGuard.Enter;
  try
    i := GFetchLocks.IndexOf(LowerCase(Provider));
    if i < 0 then
      i := GFetchLocks.AddObject(LowerCase(Provider), TCriticalSection.Create);
    Result := TCriticalSection(GFetchLocks.Objects[i]);
  finally
    GFetchLocksGuard.Leave;
  end;
end;

function CachedOrDiscoverModels(const Provider: string;
                                const Spec: TProviderSpec;
                                const APIBase, APIKey: string;
                                Refresh: Boolean): TModelDiscoveryResult;
var
  Lock: TCriticalSection;
begin
  if (not Refresh) and LoadCachedModels(Provider, Result) then Exit;
  Lock := FetchLockFor(Provider);
  Lock.Enter;
  try
    { Another caller may have fetched and saved it while this one waited. }
    if (not Refresh) and LoadCachedModels(Provider, Result) then Exit;
    Result := DiscoverModels(Spec, APIBase, APIKey);
    if Result.Ok and (Length(Result.Models) > 0) then
      SaveCachedModels(Provider, Result);
  finally
    Lock.Leave;
  end;
end;

{ ============================ HTTP helpers ============================ }

function StripTrailingSlash(const S: string): string;
begin
  if (S <> '') and (S[Length(S)] = '/') then
    Result := Copy(S, 1, Length(S) - 1)
  else
    Result := S;
end;

function FetchURL(const URL: string; const Headers: array of THeaderPair;
                  TimeoutSec: Integer; out Body: string; out Status: Integer): Boolean;
var
  Resp: THTTPResult;
begin
  Result := False;
  Body   := '';
  Status := 0;
  try
    Resp := GetJSONURL(URL, Headers, TimeoutSec);
  except
    on E: Exception do
    begin
      Body := E.Message;
      Exit;
    end;
  end;
  Status := Resp.StatusCode;
  Body   := Resp.Body;
  { No HTTP answer at all (DNS, connect, TLS -- no TLS library included):
    the reason is in ErrorMsg, and the status is a bare -1. }
  if (Status <= 0) and (Resp.ErrorMsg <> '') then
    Body := Resp.ErrorMsg;
  Result := (Resp.StatusCode >= 200) and (Resp.StatusCode < 300);
end;

{ What a failed /models fetch reports: the status and the server's body
  for an HTTP answer; the transport's own reason when none came, rather
  than "→ -1". }
function FetchFailure(const URL: string; Status: Integer; const Body: string): string;
begin
  if Status <= 0 then
  begin
    Result := 'GET ' + URL + ' failed';
    if Body <> '' then Result := Result + ': ' + Body;
  end
  else
  begin
    Result := Format('GET %s → %d', [URL, Status]);
    if Body <> '' then Result := Result + ' (' + Body + ')';
  end;
end;

{ Parse an ISO-8601 timestamp to unix seconds. Returns 0 on any failure
  -- the caller treats 0 as "no creation time" which is the same fallback
  used by providers that don't surface created_at at all. We don't need
  millisecond accuracy; the field is only used for picker sort order. }
function ParseISO8601(const S: string): Int64;
var
  DT: TDateTime;
  Year, Month, Day, Hour, Min, Sec: Word;
  Tmp: string;
begin
  Result := 0;
  if Length(S) < 19 then Exit;
  try
    Tmp := Copy(S, 1, 19);
    Year  := StrToInt(Copy(Tmp, 1,  4));
    Month := StrToInt(Copy(Tmp, 6,  2));
    Day   := StrToInt(Copy(Tmp, 9,  2));
    Hour  := StrToInt(Copy(Tmp, 12, 2));
    Min   := StrToInt(Copy(Tmp, 15, 2));
    Sec   := StrToInt(Copy(Tmp, 18, 2));
    DT := EncodeDate(Year, Month, Day) +
          EncodeTime(Hour, Min, Sec, 0);
    Result := DateTimeToUnix(DT, {AInputIsUTC=} True);
  except
    Result := 0;
  end;
end;

{ Strip the "models/" namespace prefix Gemini wraps everything in. The
  chat path takes the bare id (e.g. "gemini-3-flash") but /v1beta/models
  reports it as "models/gemini-3-flash". }
function StripModelsPrefix(const S: string): string;
const
  PREFIX = 'models/';
begin
  if Pos(PREFIX, S) = 1 then
    Result := Copy(S, Length(PREFIX) + 1, MaxInt)
  else
    Result := S;
end;

{ ============================ family parsers ============================ }

procedure ParseOpenAIShape(const Body: string;
                           var R: TModelDiscoveryResult);
var
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  i, N: Integer;
  M: TModelInfo;
begin
  try
    Root := TJsonObject.Parse(Body);
  except
    on E: Exception do
    begin
      R.ErrMsg := 'JSON parse: ' + E.Message;
      Exit;
    end;
  end;
  if Root = nil then
  begin
    R.ErrMsg := 'empty response';
    Exit;
  end;
  try
    Arr := Root.ChildArray('data');
    if Arr = nil then
    begin
      R.ErrMsg := 'response has no "data" array';
      Exit;
    end;
    try
      N := Arr.Count;
      SetLength(R.Models, N);
      for i := 0 to N - 1 do
      begin
        Item := Arr.ItemObject(i);
        if Item = nil then Continue;
        try
          M.Id        := Item.GetStr('id', '');
          M.Display   := M.Id;             { OpenAI-shape never exposes display name }
          M.CreatedAt := Item.GetInt('created', 0);
          M.ContextWindow := ListedWindow(Item);
          R.Models[i] := M;
        finally
          Item.Free;
        end;
      end;
      R.Ok := True;
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
end;

procedure ParseAnthropicShape(const Body: string;
                              var R: TModelDiscoveryResult);
var
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  i, N: Integer;
  M: TModelInfo;
begin
  try
    Root := TJsonObject.Parse(Body);
  except
    on E: Exception do
    begin
      R.ErrMsg := 'JSON parse: ' + E.Message;
      Exit;
    end;
  end;
  if Root = nil then
  begin
    R.ErrMsg := 'empty response';
    Exit;
  end;
  try
    Arr := Root.ChildArray('data');
    if Arr = nil then
    begin
      R.ErrMsg := 'response has no "data" array';
      Exit;
    end;
    try
      N := Arr.Count;
      SetLength(R.Models, N);
      for i := 0 to N - 1 do
      begin
        Item := Arr.ItemObject(i);
        if Item = nil then Continue;
        try
          M.Id        := Item.GetStr('id', '');
          M.Display   := Item.GetStr('display_name', M.Id);
          M.CreatedAt := ParseISO8601(Item.GetStr('created_at', ''));
          M.ContextWindow := ListedWindow(Item);
          R.Models[i] := M;
        finally
          Item.Free;
        end;
      end;
      R.Ok := True;
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
end;

procedure ParseGeminiShape(const Body: string;
                           var R: TModelDiscoveryResult);
var
  Root, Item: TJsonObject;
  Arr, Methods: TJsonArray;
  i, j, N, Kept: Integer;
  M: TModelInfo;
  SupportsChat: Boolean;
  Method: string;
begin
  try
    Root := TJsonObject.Parse(Body);
  except
    on E: Exception do
    begin
      R.ErrMsg := 'JSON parse: ' + E.Message;
      Exit;
    end;
  end;
  if Root = nil then
  begin
    R.ErrMsg := 'empty response';
    Exit;
  end;
  try
    Arr := Root.ChildArray('models');
    if Arr = nil then
    begin
      R.ErrMsg := 'response has no "models" array';
      Exit;
    end;
    try
      N := Arr.Count;
      SetLength(R.Models, N);
      Kept := 0;
      for i := 0 to N - 1 do
      begin
        Item := Arr.ItemObject(i);
        if Item = nil then Continue;
        try
          { Filter to chat-capable rows. /v1beta/models lists embedders,
            counters, and aspirational previews alongside the chat models;
            anything missing generateContent in supportedGenerationMethods
            would 404 the chat path. }
          SupportsChat := False;
          Methods := Item.ChildArray('supportedGenerationMethods');
          if Methods <> nil then
          try
            for j := 0 to Methods.Count - 1 do
            begin
              Method := Methods.ItemStr(j, '');
              if SameText(Method, 'generateContent') then
              begin
                SupportsChat := True;
                Break;
              end;
            end;
          finally
            Methods.Free;
          end;
          if not SupportsChat then Continue;

          M.Id        := StripModelsPrefix(Item.GetStr('name', ''));
          M.Display   := Item.GetStr('displayName', M.Id);
          M.CreatedAt := 0;           { Gemini doesn't expose creation time }
          M.ContextWindow := ListedWindow(Item);
          R.Models[Kept] := M;
          Inc(Kept);
        finally
          Item.Free;
        end;
      end;
      SetLength(R.Models, Kept);
      R.Ok := True;
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
end;

{ ============================ family fetchers ============================ }

procedure FetchOpenAIFamily(const Spec: TProviderSpec;
                            const APIBase, APIKey: string;
                            TimeoutSec: Integer;
                            var R: TModelDiscoveryResult);
var
  URL, Body: string;
  Status: Integer;
  Headers: array of THeaderPair;
begin
  URL := StripTrailingSlash(APIBase) + '/v1/models';
  case Spec.Auth.Kind of
    asNone:
      SetLength(Headers, 0);
    asBearer:
      begin
        SetLength(Headers, 1);
        Headers[0] := MakeHeader('Authorization', 'Bearer ' + APIKey);
      end;
  else
    SetLength(Headers, 1);
    Headers[0] := MakeHeader(Spec.Auth.HeaderName, APIKey);
  end;

  if not FetchURL(URL, Headers, TimeoutSec, Body, Status) then
  begin
    R.ErrMsg := FetchFailure(URL, Status, Body);
    Exit;
  end;
  ParseOpenAIShape(Body, R);
end;

procedure FetchAnthropicFamily(const Spec: TProviderSpec;
                               const APIBase, APIKey: string;
                               TimeoutSec: Integer;
                               var R: TModelDiscoveryResult);
var
  URL, Body: string;
  Status: Integer;
  Headers: array of THeaderPair;
begin
  URL := StripTrailingSlash(APIBase) + '/v1/models';
  SetLength(Headers, 2);
  Headers[0] := MakeHeader('x-api-key', APIKey);
  Headers[1] := MakeHeader('anthropic-version', ANTHROPIC_VERSION_HEADER_VALUE);

  if not FetchURL(URL, Headers, TimeoutSec, Body, Status) then
  begin
    R.ErrMsg := FetchFailure(URL, Status, Body);
    Exit;
  end;
  ParseAnthropicShape(Body, R);
end;

procedure FetchGeminiFamily(const Spec: TProviderSpec;
                            const APIBase, APIKey: string;
                            TimeoutSec: Integer;
                            var R: TModelDiscoveryResult);
var
  URL, Body: string;
  Status: Integer;
  Headers: array of THeaderPair;
begin
  { Gemini takes the key via x-goog-api-key header -- same shape as the
    chat path so the Auth.HeaderName from the catalog applies. Path
    is /v1beta/models, NOT /v1/models. }
  URL := StripTrailingSlash(APIBase) + '/v1beta/models';
  SetLength(Headers, 1);
  Headers[0] := MakeHeader(Spec.Auth.HeaderName, APIKey);

  if not FetchURL(URL, Headers, TimeoutSec, Body, Status) then
  begin
    R.ErrMsg := FetchFailure(URL, Status, Body);
    Exit;
  end;
  ParseGeminiShape(Body, R);
end;

{ ============================ entry point ============================ }

function ParseModelList(const Spec: TProviderSpec; const Body: string): TModelDiscoveryResult;
begin
  Result := Default(TModelDiscoveryResult);
  case Spec.Family of
    pfAnthropic: ParseAnthropicShape(Body, Result);
    pfGemini:    ParseGeminiShape(Body, Result);
  else
    ParseOpenAIShape(Body, Result);
  end;
end;

function DiscoverModels(const Spec: TProviderSpec;
                        const APIBase, APIKey: string;
                        TimeoutSec: Integer): TModelDiscoveryResult;
var
  Base: string;
begin
  Result := Default(TModelDiscoveryResult);
  Result.FetchedAt := DateTimeToUnix(Now, {AInputIsUTC=} False);

  if Spec.Family = pfPlaceholder then
  begin
    Result.ErrMsg := 'discovery not supported for placeholder kind "' + Spec.Kind + '"';
    Exit;
  end;

  if (Spec.Auth.Kind <> asNone) and (Trim(APIKey) = '') then
  begin
    Result.ErrMsg := 'API key required for ' + Spec.DisplayName + ' /models endpoint';
    Exit;
  end;

  Base := APIBase;
  if Base = '' then Base := Spec.DefaultBase;
  if Base = '' then
  begin
    Result.ErrMsg := 'no API base -- set Cfg.Providers[].APIBase or the catalog DefaultBase';
    Exit;
  end;

  case Spec.Family of
    pfOpenAI:    FetchOpenAIFamily   (Spec, Base, APIKey, TimeoutSec, Result);
    pfAnthropic: FetchAnthropicFamily(Spec, Base, APIKey, TimeoutSec, Result);
    pfGemini:    FetchGeminiFamily   (Spec, Base, APIKey, TimeoutSec, Result);
  else
    Result.ErrMsg := 'unknown protocol family for ' + Spec.Kind;
    Exit;
  end;
  if Result.Ok then Result.Source := 'live';
end;

function HumanAge(UnixSeconds: Int64): string;
var
  Delta: Int64;
begin
  if UnixSeconds <= 0 then Exit('unknown');
  Delta := DateTimeToUnix(Now, False) - UnixSeconds;
  if Delta < 0 then Delta := 0;
  if Delta < 60 then
    Exit('just now')
  else if Delta < 3600 then
    Exit(Format('%d minute(s) ago', [Delta div 60]))
  else if Delta < 86400 then
    Exit(Format('%d hour(s) ago', [Delta div 3600]))
  else if Delta < 86400 * 365 then
    Exit(Format('%d day(s) ago', [Delta div 86400]))
  else
    Exit('over a year ago');
end;

function FindProviderConfigIdx(const Cfg: TConfig; const Name: string;
                               out Idx: Integer): Boolean;
var
  i: Integer;
begin
  for i := 0 to High(Cfg.Providers) do
    if SameText(Cfg.Providers[i].Name, Name) then
    begin
      Idx := i;
      Exit(True);
    end;
  Idx := -1;
  Result := False;
end;

function ResolveProviderSpecForName(const Cfg: TConfig; const Name: string;
                                    out Spec: TProviderSpec;
                                    out Base, Key: string;
                                    out ErrMsg: string): Boolean;
var
  Idx: Integer;
  Kind: string;
begin
  Result := False;
  ErrMsg := '';
  if not FindProviderConfigIdx(Cfg, Name, Idx) then
  begin
    ErrMsg := 'no provider entry for "' + Name +
              '" -- run `pasclaw auth login ' + Name + '` first';
    Exit;
  end;
  Kind := NormalizeProviderKind(Cfg.Providers[Idx].Kind);
  if Kind = '' then Kind := NormalizeProviderKind(Cfg.Providers[Idx].Name);
  if not LookupProvider(Kind, Spec) then
  begin
    ErrMsg := 'provider "' + Name + '" has unknown kind "' +
              Cfg.Providers[Idx].Kind + '"';
    Exit;
  end;
  Base := Cfg.Providers[Idx].APIBase;
  if Base = '' then Base := Spec.DefaultBase;
  Key := Cfg.Providers[Idx].APIKey;
  Result := True;
end;

{ ============================ context windows ============================ }

var
  GWindowGuard: TCriticalSection;
  GLearned:     TStringList;   { "provider|model" -> tokens (Objects), lowercase }
  GListed:      TStringList;   { "provider|model" -> tokens, from that provider's cached list }
  GListedAny:   TStringList;   { "model" -> the smallest window any cached list gives }
  GListedStamp: string;        { the cache files' names and ages it came from }
  GWindowFetched: TStringList; { providers whose list RefreshModelsForWindow fetched }

function WindowKey(const Provider, Model: string): string;
begin
  Result := LowerCase(Trim(Provider)) + '|' + LowerCase(Trim(Model));
end;

{ Names and ages of the cached lists, sorted, as one string: a change in
  any file -- or a file added or gone -- changes it. Paths into Files. }
function ListedStamp(Files: TStringList): string;
var
  SR: TSearchRec;
  Dt: TDateTime;
  Path: string;
begin
  Files.Clear;
  Files.Sorted := True;
  if FindFirst(JoinPath(CacheDir, '*.json'), faAnyFile, SR) = 0 then
  try
    repeat
      if (SR.Attr and faDirectory) <> 0 then Continue;
      Path := JoinPath(CacheDir, SR.Name);
      if not FileAge(Path, Dt) then Dt := 0;
      { The size too: a refresh in the same second as the last write
        has the same age. }
      Files.Add(Path + '|' + FloatToStr(Dt) + '|' + IntToStr(SR.Size));
    until FindNext(SR) <> 0;
  finally
    FindClose(SR);
  end;
  Result := Files.Text;
end;

procedure RebuildListed(Files: TStringList);
var
  i, j, W, Idx: Integer;
  Path, Body, Prov, Key: string;
  R: TModelDiscoveryResult;
begin
  GListed.Clear;
  GListedAny.Clear;
  for i := 0 to Files.Count - 1 do
  begin
    Path := Copy(Files[i], 1, Pos('|', Files[i]) - 1);
    { The list is filed under its provider's entry name (ModelCachePath). }
    Prov := ChangeFileExt(ExtractFileName(Path), '');
    try
      Body := ReadFileText(Path);
    except
      Continue;
    end;
    if not DeserializeCache(Body, R) then Continue;
    for j := 0 to High(R.Models) do
    begin
      W := R.Models[j].ContextWindow;
      if (W <= 0) or (R.Models[j].Id = '') then Continue;
      Key := WindowKey(Prov, R.Models[j].Id);
      if GListed.IndexOf(Key) < 0 then
        GListed.AddObject(Key, TObject(NativeInt(W)));
      Key := LowerCase(Trim(R.Models[j].Id));
      Idx := GListedAny.IndexOf(Key);
      if Idx < 0 then
        GListedAny.AddObject(Key, TObject(NativeInt(W)))
      else if W < Integer(NativeInt(GListedAny.Objects[Idx])) then
        GListedAny.Objects[Idx] := TObject(NativeInt(W));
    end;
  end;
end;

function KnownContextWindow(const Provider, Model: string; out Source: string): Integer;
var
  Key, Stamp: string;
  Files: TStringList;
  Idx: Integer;
begin
  Result := 0;
  Source := '';
  if Trim(Model) = '' then Exit;
  Key := WindowKey(Provider, Model);
  GWindowGuard.Enter;
  try
    Idx := GLearned.IndexOf(Key);
    if Idx >= 0 then
    begin
      Source := 'learned';
      Exit(Integer(NativeInt(GLearned.Objects[Idx])));
    end;
    Files := TStringList.Create;
    try
      Stamp := ListedStamp(Files);
      if Stamp <> GListedStamp then
      begin
        RebuildListed(Files);
        GListedStamp := Stamp;
      end;
    finally
      Files.Free;
    end;
    Idx := GListed.IndexOf(Key);
    if Idx >= 0 then
    begin
      Source := 'provider';
      Exit(Integer(NativeInt(GListed.Objects[Idx])));
    end;
    { This provider's own list does not name it: the smallest window any
      list gives the model, so a guess never compacts late. }
    Idx := GListedAny.IndexOf(LowerCase(Trim(Model)));
    if Idx >= 0 then
    begin
      Source := 'provider';
      Result := Integer(NativeInt(GListedAny.Objects[Idx]));
    end;
  finally
    GWindowGuard.Leave;
  end;
end;

procedure NoteContextLimit(const Provider, Model: string; Tokens: Integer);
var
  Key: string;
  Idx: Integer;
begin
  if (Trim(Model) = '') or (Tokens <= 0) then Exit;
  Key := WindowKey(Provider, Model);
  GWindowGuard.Enter;
  try
    Idx := GLearned.IndexOf(Key);
    if Idx >= 0 then GLearned.Objects[Idx] := TObject(NativeInt(Tokens))
    else GLearned.AddObject(Key, TObject(NativeInt(Tokens)));
  finally
    GWindowGuard.Leave;
  end;
end;

procedure FreeFetchLocks;
var
  i: Integer;
begin
  for i := 0 to GFetchLocks.Count - 1 do
    GFetchLocks.Objects[i].Free;
  FreeAndNil(GFetchLocks);
  FreeAndNil(GFetchLocksGuard);
end;

(* Provider's cached list could give Model a window it does not give now:
   none is cached, it was saved before lists recorded windows, or it does
   not name Model. *)
function CachedListMayGiveWindow(const Provider, Model: string): Boolean;
var
  Path: string;
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  i: Integer;
begin
  Result := True;
  Path := ModelCachePath(Provider);
  if not FileExists(Path) then Exit;
  Root := nil;
  try
    try
      Root := TJsonObject.Parse(ReadFileText(Path));
    except
      Root := nil;
    end;
    if (Root = nil) or not Root.GetBool('windows', False) then Exit;
    Arr := Root.ChildArray('models');
    if Arr = nil then Exit;
    try
      for i := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(i);
        if Item = nil then Continue;
        try
          if SameText(Trim(Item.GetStr('id', '')), Trim(Model)) then Exit(False);
        finally
          Item.Free;
        end;
      end;
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
end;

{ The fetch itself, under the model picker's per-provider lock: a fetch of
  the same list in flight is waited for, and what it saved is looked at
  again before fetching. }
function FetchListForWindow(const Provider, Model: string; const Spec: TProviderSpec;
                            const Base, Key: string; TimeoutSec: Integer): Boolean;
var
  Lock: TCriticalSection;
  R: TModelDiscoveryResult;
  Src: string;
begin
  Result := False;
  Lock := FetchLockFor(Provider);
  Lock.Enter;
  try
    if not CachedListMayGiveWindow(Provider, Model) then Exit;
    R := DiscoverModels(Spec, Base, Key, TimeoutSec);
    if R.Ok and (Length(R.Models) > 0) then
      SaveCachedModels(Provider, R);
  finally
    Lock.Leave;
  end;
  Result := R.Ok;
  if R.Ok then
    LogInfo('models: %s''s cached list gave %s no context window -- fetched it again (%d tokens now)',
            [Provider, Model, KnownContextWindow(Provider, Model, Src)])
  else
    LogDebug('models: %s''s list, fetched again for %s''s window: %s', [Provider, Model, R.ErrMsg]);
end;

var
  GWindowThreads: Integer = 0;   { background fetches running, under GWindowGuard }

type
  TWindowListThread = class(TThread)
  private
    FProvider, FModel, FBase, FKey: string;
    FSpec: TProviderSpec;
  protected
    procedure Execute; override;
  public
    constructor Create(const Provider, Model: string; const Spec: TProviderSpec;
                       const Base, Key: string);
  end;

constructor TWindowListThread.Create(const Provider, Model: string; const Spec: TProviderSpec;
                                     const Base, Key: string);
begin
  inherited Create(True);
  FreeOnTerminate := True;
  FProvider := Provider;
  FModel := Model;
  FSpec := Spec;
  FBase := Base;
  FKey := Key;
end;

procedure TWindowListThread.Execute;
begin
  try
    try
      FetchListForWindow(FProvider, FModel, FSpec, FBase, FKey, 10);
    except
      on E: Exception do
        LogDebug('models: fetching %s''s list for a window failed: %s', [FProvider, E.Message]);
    end;
  finally
    GWindowGuard.Enter;
    try
      Dec(GWindowThreads);
    finally
      GWindowGuard.Leave;
    end;
  end;
end;

function RefreshModelsForWindow(const Cfg: TConfig; const Provider, Model: string;
                                Background: Boolean; TimeoutSec: Integer): Boolean;
var
  Src, Base, Key, Err, P: string;
  Spec: TProviderSpec;
  T: TWindowListThread;
begin
  Result := False;
  P := LowerCase(Trim(Provider));
  if (Cfg = nil) or (Cfg.ContextWindow > 0) or (P = '') or (Trim(Model) = '') then Exit;
  if KnownContextWindow(Provider, Model, Src) > 0 then Exit;
  if not CachedListMayGiveWindow(Provider, Model) then Exit;
  GWindowGuard.Enter;
  try
    if GWindowFetched.IndexOf(P) >= 0 then Exit;
    { claimed before the fetch: a second caller meanwhile does not fetch too }
    GWindowFetched.Add(P);
  finally
    GWindowGuard.Leave;
  end;
  { resolved here, so the thread holds copies and never the config }
  if not ResolveProviderSpecForName(Cfg, Provider, Spec, Base, Key, Err) then Exit;
  if not Background then
    Exit(FetchListForWindow(Provider, Model, Spec, Base, Key, TimeoutSec));
  GWindowGuard.Enter;
  try
    Inc(GWindowThreads);
  finally
    GWindowGuard.Leave;
  end;
  T := TWindowListThread.Create(Provider, Model, Spec, Base, Key);
  T.Start;
end;

{ A background fetch still running at exit uses the locks and lists freed
  below: wait for it a little, and leave them be if it is still going. }
function WindowThreadsDone: Boolean;
var
  Waited: Integer;
  N: Integer;
begin
  Waited := 0;
  repeat
    GWindowGuard.Enter;
    try
      N := GWindowThreads;
    finally
      GWindowGuard.Leave;
    end;
    if N = 0 then Exit(True);
    Sleep(20);
    Inc(Waited, 20);
  until Waited >= 2000;
  Result := False;
end;

initialization
  GFetchLocksGuard := TCriticalSection.Create;
  GFetchLocks := TStringList.Create;
  GFetchLocks.Sorted := True;
  GFetchLocks.Duplicates := dupIgnore;
  GWindowGuard := TCriticalSection.Create;
  GLearned := TStringList.Create;
  GLearned.Sorted := True;
  GListed := TStringList.Create;
  GListed.Sorted := True;
  GListedAny := TStringList.Create;
  GListedAny.Sorted := True;
  GWindowFetched := TStringList.Create;
  GWindowFetched.Sorted := True;

finalization
  if WindowThreadsDone then
  begin
    FreeFetchLocks;
    FreeAndNil(GLearned);
    FreeAndNil(GListed);
    FreeAndNil(GListedAny);
    FreeAndNil(GWindowFetched);
    FreeAndNil(GWindowGuard);
  end;

end.
