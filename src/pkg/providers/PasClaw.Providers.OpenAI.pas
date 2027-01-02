{
  PasClaw.Providers.OpenAI - OpenAI Chat Completions client and the
  shared implementation for every OpenAI-compatible provider (Groq,
  DeepSeek, Together, OpenRouter, Ollama, vLLM, Mistral, etc.). Catalog
  entries in PasClaw.Providers.Catalog point here with their own base
  URL + auth scheme; this unit doesn't know which provider it's being
  used for beyond the display name it was created with.

  Endpoint: POST <api_base>/v1/chat/completions
  Auth:     Authorization: Bearer <key>  (default; override via TAuthScheme)
}
unit PasClaw.Providers.OpenAI;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Providers.Types,
  PasClaw.Providers.Intf,
  PasClaw.Providers.HTTP,
  PasClaw.Providers.Catalog;

type
  (* Opt-in OpenAI server-side tool toggles. Mirrors
     PasClaw.Config.TOpenAIServerToolsConfig -- kept here so the
     provider unit doesn't have to USE the config unit. *)
  TOpenAIServerTools = record
    WebSearch: Boolean;
  end;

  TOpenAIProvider = class(TProviderBase, ILLMProvider)
  private
    FAPIKey:       string;
    FAPIBase:      string;
    FChatPath:     string;   { path appended to FAPIBase for chat; default
                               '/v1/chat/completions'. Perplexity et al.
                               omit the /v1 segment. }
    FDefaultModel: string;
    FAuth:         TAuthScheme;
    FDisplayName:  string;   { surface in GetName / log lines }
    FServerTools:  TOpenAIServerTools;
    function BuildAuthHeaders: TArray<THeaderPair>;
  public
    { Backwards-compatible constructor: assumes Bearer auth, the
      'openai' display name, and no server-side tools. Existing call
      sites stay byte-identical. }
    constructor Create(const APIKey, APIBase, DefaultModel: string); overload;
    { Catalog-aware constructor used by the factory. DisplayName surfaces
      in GetName (so 'groq' returns 'groq', not 'openai'); Auth controls
      how the API key is sent (Bearer / none / custom header).
      ServerTools turns on web_search_options on the request body. }
    constructor Create(const APIKey, APIBase, DefaultModel, DisplayName: string;
                       const Auth: TAuthScheme;
                       const ServerTools: TOpenAIServerTools;
                       const ChatPath: string = '/v1/chat/completions'); overload;
    function Chat(const Messages: array of TMessage;
                  const Tools:    array of TToolDefinition;
                  const Model:    string;
                  const Options:  TChatOptions): TLLMResponse;
    function ChatStream(const Messages: array of TMessage;
                        const Tools:    array of TToolDefinition;
                        const Model:    string;
                        const Options:  TChatOptions;
                        OnChunk: TStreamCallback): TLLMResponse;
    function GetDefaultModel: string;
    function GetName: string;
    function SupportsThinking: Boolean;
    function SupportsNativeSearch: Boolean;
    function SupportsStreaming: Boolean;
  end;

{ Default-initialised TOpenAIServerTools (everything off). Use in
  tests / embedders that don't care about the server-tool surface. }
function NoOpenAIServerTools: TOpenAIServerTools;

(* Exposed for tests + audit / logging embedders that want to see the
   wire body without hitting the network. Pure; same code path Chat
   executes.

   ServerTools.WebSearch emits an empty `web_search_options` object as
   a top-level request field. Only OpenAI's search-capable models
   (gpt-5-search-api, the deprecated gpt-4o-search-preview /
   gpt-4o-mini-search-preview) act on it; on other models / non-OpenAI
   endpoints the field is silently ignored. *)
function BuildOAIRequest(const Messages: array of TMessage;
                         const Tools:    array of TToolDefinition;
                         const Model:    string;
                         const Options:  TChatOptions;
                         const ServerTools: TOpenAIServerTools): string;
procedure ParseOAIResponse(const Body: string; var Resp: TLLMResponse);

(* BuildOAIRequest for a named provider entry, with the thinking level
   (TChatOptions.ThinkingLevel) sent as `reasoning_effort` where
   OpenAIReasoningEffort has a value for that provider and model.
   AllowEffort False leaves it out whatever the level: the retry after a
   server refused the field. With an empty level the body is exactly
   BuildOAIRequest's. *)
function BuildOAIRequestFor(const Messages: array of TMessage;
                            const Tools:    array of TToolDefinition;
                            const Model:    string;
                            const Options:  TChatOptions;
                            const ServerTools: TOpenAIServerTools;
                            const ProviderName: string;
                            AllowEffort: Boolean): string;

(* The `reasoning_effort` a thinking level becomes for this provider entry
   and model, or '' to send nothing -- which is the answer for every model
   not known to take the field, since a server that does not know it
   refuses the whole request:
     the o-series (not o1-mini / o1-preview), gpt-5 and later (not the
       -chat models), gpt-oss, gemini-2.5 and gemini-3 through an
       OpenAI-compatible route, grok-3-mini; any model on OpenRouter,
       which drops the field for a model that does not reason.
   "off" is the least the model takes: "none" (gpt-5.1 and later,
   gemini-2.5-flash), "minimal" (gpt-5), else "low"; nothing on OpenRouter. *)
function OpenAIReasoningEffort(const ProviderName, Model, Level: string): string;

{ A 400's body names reasoning_effort as what it will not take. Pure. }
function RefusesReasoningEffort(Status: Integer; const Body: string): Boolean;

(* A whole Chat Completions SSE stream, as text, read the way ChatStream
   reads it as it arrives: text pieces to OnChunk, the rest put together
   into one response. Failed is the message of an error the server sent
   inside the stream, else ''. Pure, for tests. *)
function ParseOAIStream(const SSE: string; OnChunk: TStreamCallback;
                        out Failed: string): TLLMResponse;

implementation

uses
  PasClaw.Utils,                 { Utf8Scrub -- the request body is valid UTF-8 }
  SyncObjs,                      { TCriticalSection -- who refused reasoning_effort }
  PasClaw.JSON,
  PasClaw.Logger,
  PasClaw.Providers.ToolImage,   { a screenshot a tool returned, as an image_url }
  PasClaw.Providers.MessageImage,   { a picture the person attached, as an image_url }
  PasClaw.Providers.Stream;

function NoOpenAIServerTools: TOpenAIServerTools;
begin
  Result.WebSearch := False;
end;

constructor TOpenAIProvider.Create(const APIKey, APIBase, DefaultModel: string);
var
  Bearer: TAuthScheme;
begin
  Bearer.Kind       := asBearer;
  Bearer.HeaderName := '';
  Create(APIKey, APIBase, DefaultModel, 'openai', Bearer, NoOpenAIServerTools);
end;

constructor TOpenAIProvider.Create(const APIKey, APIBase, DefaultModel, DisplayName: string;
                                    const Auth: TAuthScheme;
                                    const ServerTools: TOpenAIServerTools;
                                    const ChatPath: string);
begin
  inherited Create;
  FAPIKey := APIKey;
  if APIBase <> '' then FAPIBase := APIBase else FAPIBase := 'https://api.openai.com';
  if ChatPath <> '' then FChatPath := ChatPath else FChatPath := '/v1/chat/completions';
  if DefaultModel <> '' then FDefaultModel := DefaultModel else FDefaultModel := 'gpt-4o-mini';
  if DisplayName <> '' then FDisplayName := DisplayName else FDisplayName := 'openai';
  FAuth := Auth;
  FServerTools := ServerTools;
end;

function TOpenAIProvider.BuildAuthHeaders: TArray<THeaderPair>;
begin
  case FAuth.Kind of
    asNone:
      SetLength(Result, 0);
    asHeader:
      begin
        if (FAuth.HeaderName = '') or (FAPIKey = '') then
        begin
          SetLength(Result, 0);
          Exit;
        end;
        SetLength(Result, 1);
        Result[0] := MakeHeader(FAuth.HeaderName, FAPIKey);
      end;
  else
    { asBearer is the default -- and the safety net for any future enum
      value we forget to handle here. Skip emitting the header when the
      key is empty (local providers misconfigured as Bearer still work). }
    if FAPIKey = '' then
      SetLength(Result, 0)
    else
    begin
      SetLength(Result, 1);
      Result[0] := MakeHeader('Authorization', 'Bearer ' + FAPIKey);
    end;
  end;
end;

function TOpenAIProvider.GetDefaultModel: string;     begin Result := FDefaultModel; end;
function TOpenAIProvider.GetName: string;             begin Result := FDisplayName;  end;
function TOpenAIProvider.SupportsThinking: Boolean;   begin Result := False; end;
function TOpenAIProvider.SupportsNativeSearch: Boolean; begin Result := False; end;
function TOpenAIProvider.SupportsStreaming: Boolean;  begin Result := True; end;

function OpenAIReasoningEffort(const ProviderName, Model, Level: string): string;
var
  M, L, P: string;
  i: Integer;

  function Starts(const Prefix: string): Boolean;
  begin
    Result := Copy(M, 1, Length(Prefix)) = Prefix;
  end;

begin
  Result := '';
  L := NormalizeThinkingLevel(Level);
  if L = '' then Exit;
  P := LowerCase(Trim(ProviderName));
  M := LowerCase(Trim(Model));
  { "openai/gpt-5", "models/gemini-2.5-pro": the name after the last slash }
  for i := Length(M) downto 1 do
    if M[i] = '/' then
    begin
      M := Copy(M, i + 1, MaxInt);
      Break;
    end;
  if (Starts('o1') or Starts('o3') or Starts('o4')) and
     ((Length(M) = 2) or (M[3] = '-')) then
  begin
    if Starts('o1-mini') or Starts('o1-preview') then Exit;
    if L = 'off' then Result := 'low' else Result := L;
  end
  else if Starts('gpt-5') and (Pos('-chat', M) = 0) then
  begin
    if L <> 'off' then Result := L
    else if (Length(M) > 6) and (M[6] = '.') then Result := 'none'
    else if (Length(M) = 5) or (M[6] = '-') then Result := 'minimal'
    else Result := 'low';
  end
  else if Starts('gpt-oss') then
  begin
    if L = 'off' then Result := 'low' else Result := L;
  end
  else if Starts('gemini-2.5') or Starts('gemini-3') then
  begin
    if L <> 'off' then Result := L
    else if Starts('gemini-2.5-flash') then Result := 'none'
    else Result := 'low';
  end
  else if Starts('grok-3-mini') then
  begin
    if (L = 'off') or (L = 'low') then Result := 'low' else Result := 'high';
  end
  else if (P = 'openrouter') and (L <> 'off') then
    Result := L
  else if (P = 'ollama') and (L = 'off') then
    { Ollama takes "none" as "do not think" on any model: a thinking model
      (qwen3, deepseek-r1) answers without its reasoning, one that does not
      think ignores it. The other levels stay unsent: Ollama does not say
      which models think, and "high" here is how PasClaw asks whether a
      model does. }
    Result := 'none';
end;

function RefusesReasoningEffort(Status: Integer; const Body: string): Boolean;
var
  L: string;
begin
  L := LowerCase(Body);
  Result := ((Status = 400) or (Status = 422)) and
            ((Pos('reasoning_effort', L) > 0) or (Pos('reasoning effort', L) > 0));
end;

var
  (* The servers and models that refused reasoning_effort, for the life of
     the process: "<base>|<model>". The next request to one goes without. *)
  GNoEffort: TStringList = nil;
  GNoEffortLock: TCriticalSection = nil;

function EffortRefused(const Key: string): Boolean;
begin
  GNoEffortLock.Enter;
  try
    Result := GNoEffort.IndexOf(Key) >= 0;
  finally
    GNoEffortLock.Leave;
  end;
end;

procedure NoteEffortRefused(const Key: string);
begin
  GNoEffortLock.Enter;
  try
    if GNoEffort.IndexOf(Key) < 0 then GNoEffort.Add(Key);
  finally
    GNoEffortLock.Leave;
  end;
end;

function BuildOAIRequest(const Messages: array of TMessage;
                         const Tools:    array of TToolDefinition;
                         const Model:    string;
                         const Options:  TChatOptions;
                         const ServerTools: TOpenAIServerTools): string;
begin
  Result := BuildOAIRequestFor(Messages, Tools, Model, Options, ServerTools,
                               'openai', True);
end;

function BuildOAIRequestFor(const Messages: array of TMessage;
                            const Tools:    array of TToolDefinition;
                            const Model:    string;
                            const Options:  TChatOptions;
                            const ServerTools: TOpenAIServerTools;
                            const ProviderName: string;
                            AllowEffort: Boolean): string;
var
  Root, M, ToolObj, FObj, TCObj, TCFnObj, EmptyParams, WSO: TJsonObject;
  MsgArr, ToolArr, TCArr: TJsonArray;
  i, j: Integer;
  Sys, Effort: string;
  ToolImages: TToolImageArray;
  PendingImages: array of Integer;

  (* Pictures the tool results just written carry (a screenshot). Chat
     Completions takes a picture only in a user message, and a tool
     message must directly follow the assistant's tool_calls, so they go
     out as one user message once the run of tool results has ended. *)
  procedure FlushToolImages;
  var
    UM, Part, Url: TJsonObject;
    Parts: TJsonArray;
    k: Integer;
  begin
    if Length(PendingImages) = 0 then Exit;
    UM := TJsonObject.Create;
    UM.PutStr('role', 'user');
    Parts := TJsonArray.Create;
    Part := TJsonObject.Create;
    Part.PutStr('type', 'text');
    Part.PutStr('text', 'The image(s) the tool result(s) above refer to. Attached by PasClaw, ' +
                        'not written by the user.');
    Parts.AddObject(Part);
    for k := 0 to High(PendingImages) do
    begin
      Part := TJsonObject.Create;
      Part.PutStr('type', 'image_url');
      Url := TJsonObject.Create;
      Url.PutStr('url', 'data:' + ToolImages[PendingImages[k]].Mime + ';base64,' +
                        ToolImages[PendingImages[k]].Data);
      Part.PutObject('image_url', Url);
      Parts.AddObject(Part);
    end;
    UM.PutArray('content', Parts);
    MsgArr.AddObject(UM);
    SetLength(PendingImages, 0);
  end;

  (* A user message with pictures the person attached (TMessage.Images):
     content as parts, the text and then an image_url part per picture,
     each a data URL -- the same shape the screenshots above go out in. *)
  procedure PutUserParts(Dest: TJsonObject; const Msg: TMessage);
  var
    Parts: TJsonArray;
    Part, Url: TJsonObject;
    Imgs: TLoadedImageArray;
    Missing, k: Integer;
    Text: string;
  begin
    Imgs := LoadMessageImages(Msg, Missing);
    Text := Msg.Content;
    if Missing > 0 then
      Text := TrimRight(Text + sLineBreak + sLineBreak + MessageImageMissingNote(Missing));
    if Length(Imgs) = 0 then
    begin
      Dest.PutStr('content', Text);
      Exit;
    end;
    Parts := TJsonArray.Create;
    if Text <> '' then
    begin
      Part := TJsonObject.Create;
      Part.PutStr('type', 'text');
      Part.PutStr('text', Text);
      Parts.AddObject(Part);
    end;
    for k := 0 to High(Imgs) do
    begin
      Part := TJsonObject.Create;
      Part.PutStr('type', 'image_url');
      Url := TJsonObject.Create;
      Url.PutStr('url', 'data:' + Imgs[k].Mime + ';base64,' + Imgs[k].Data);
      Part.PutObject('image_url', Url);
      Parts.AddObject(Part);
    end;
    Dest.PutArray('content', Parts);
  end;

begin
  PendingImages := nil;
  Root := TJsonObject.Create;
  try
    Root.PutStr('model', Model);
    { Hold the output-token floor when the caller left MaxTokens at 0.
      api.openai.com would default to the model max if the field were
      omitted, but OpenAI-COMPATIBLE backends routed through this same
      builder (DeepSeek, MiniMax, some local servers) default to a SMALL
      completion budget when it's absent -- omitting would silently shrink
      their output below the historical 8192. Substituting the floor keeps
      those backends at their prior behaviour. (Uncapping api.openai.com
      specifically is a possible follow-up once compat-backend defaults are
      audited.) }
    if Options.MaxTokens > 0 then
      Root.PutInt('max_tokens', Options.MaxTokens)
    else
      Root.PutInt('max_tokens', DefaultOutputTokenFloor);
    if Options.Temperature > 0 then Root.PutFloat('temperature', Options.Temperature);
    { Prompt cache anchor. OpenAI's automatic prefix cache buckets
      by `prompt_cache_key` so two threads with similar prefixes
      don't accidentally share state and one thread's cache survives
      load-balancer reshuffles. Empty key (e.g. the one-shot path
      that doesn't have a session) falls back to OpenAI's content-
      hash bucketing -- slightly less stable but still functional. }
    if Options.CacheEnabled and (Options.CacheKey <> '') then
      Root.PutStr('prompt_cache_key', Options.CacheKey);
    { The thinking level, for a model known to take it. Nothing with the
      default level, and nothing for a model that is not known. }
    Effort := '';
    if AllowEffort then
      Effort := OpenAIReasoningEffort(ProviderName, Model, Options.ThinkingLevel);
    if Effort <> '' then Root.PutStr('reasoning_effort', Effort);

    (* Server-side web search. Empty object is the documented
       "enable with defaults" form; the user_location refinement and
       Responses-API-only fields (search_context_size, domain filters,
       etc.) aren't exposed yet -- operators who need them can drop
       to the Responses API directly. Field is a no-op on models that
       don't recognise it (everything except OpenAI's *-search-api /
       *-search-preview families).
       Ref: https://developers.openai.com/api/docs/guides/tools-web-search *)
    if ServerTools.WebSearch then
    begin
      WSO := TJsonObject.Create;
      Root.PutObject('web_search_options', WSO);
    end;

    Sys := Options.SystemPrompt;

    MsgArr := TJsonArray.Create;
    if Sys <> '' then
    begin
      M := TJsonObject.Create;
      M.PutStr('role',    'system');
      M.PutStr('content', Sys);
      MsgArr.AddObject(M);
    end;

    ToolImages := ToolImagesToSend(Messages);
    for i := 0 to High(Messages) do
    begin
      if (Messages[i].Role = mrSystem) and (Sys <> '') then
        Continue;  { already added above }

      if Messages[i].Role <> mrTool then FlushToolImages;

      M := TJsonObject.Create;
      M.PutStr('role', MsgRoleToString(Messages[i].Role));
      { a screenshot that newer ones replaced says so in its text }
      if Messages[i].Role = mrTool then
        M.PutStr('content', ToolImageText(Messages, ToolImages, i))
      else if (Messages[i].Role = mrUser) and (Length(Messages[i].Images) > 0) then
        PutUserParts(M, Messages[i])
      else
        M.PutStr('content', Messages[i].Content);

      if Messages[i].Role = mrTool then
      begin
        M.PutStr('tool_call_id', Messages[i].ToolCallId);
        j := ToolImageFor(ToolImages, i);
        if j >= 0 then
        begin
          SetLength(PendingImages, Length(PendingImages) + 1);
          PendingImages[High(PendingImages)] := j;
        end;
      end;

      if Length(Messages[i].ToolCalls) > 0 then
      begin
        TCArr := TJsonArray.Create;
        for j := 0 to High(Messages[i].ToolCalls) do
        begin
          TCObj := TJsonObject.Create;
          TCObj.PutStr('id',   Messages[i].ToolCalls[j].Id);
          TCObj.PutStr('type', 'function');
          FObj := TJsonObject.Create;
          FObj.PutStr('name',      Messages[i].ToolCalls[j].Func.Name);
          FObj.PutStr('arguments', Messages[i].ToolCalls[j].Func.Arguments);
          TCObj.PutObject('function', FObj);
          TCArr.AddObject(TCObj);
        end;
        M.PutArray('tool_calls', TCArr);
      end;

      MsgArr.AddObject(M);
    end;
    FlushToolImages;
    Root.PutArray('messages', MsgArr);

    if Length(Tools) > 0 then
    begin
      ToolArr := TJsonArray.Create;
      for i := 0 to High(Tools) do
      begin
        ToolObj := TJsonObject.Create;
        ToolObj.PutStr('type', 'function');
        FObj := TJsonObject.Create;
        FObj.PutStr('name', Tools[i].Name);
        if Tools[i].Description <> '' then FObj.PutStr('description', Tools[i].Description);
        if Tools[i].Schema <> '' then
          FObj.PutRaw('parameters', Tools[i].Schema)
        else
        begin
          EmptyParams := TJsonObject.Create;
          FObj.PutObject('parameters', EmptyParams);
        end;
        ToolObj.PutObject('function', FObj);
        ToolArr.AddObject(ToolObj);
      end;
      Root.PutArray('tools', ToolArr);

      (* tool_choice maps to the OpenAI Chat Completions schema:
           "auto" / "none" / "required" -- emitted as a string field;
           a specific tool NAME -- emitted as the object form
           {"type":"function","function":{"name":<name>}}.
         Empty means "do not emit; provider default applies". By
         convention any ToolChoice value that isn't one of the three
         keywords (and isn't empty) is treated as a function name to
         force -- see TChatOptions.ToolChoice. *)
      if (Options.ToolChoice = 'auto') or (Options.ToolChoice = 'none') or
         (Options.ToolChoice = 'required') then
        Root.PutStr('tool_choice', Options.ToolChoice)
      else if Options.ToolChoice <> '' then
      begin
        TCObj := TJsonObject.Create;
        TCFnObj := TJsonObject.Create;
        TCFnObj.PutStr('name', Options.ToolChoice);
        TCObj.PutStr('type', 'function');
        TCObj.PutObject('function', TCFnObj);
        Root.PutObject('tool_choice', TCObj);
      end;
    end;

    (* Utf8Scrub: a tool result cut through a character (or a file read
       that was never UTF-8) must not make the whole request invalid JSON
       -- the provider answers 400 and the turn stops. *)
    Result := Utf8Scrub(Root.ToJSON);
  finally
    Root.Free;
  end;
end;

procedure ParseOAIResponse(const Body: string; var Resp: TLLMResponse);
var
  Obj, Choice, Msg, FObj, TCObj, Usage, PromptDetails: TJsonObject;
  Choices, TCArr: TJsonArray;
  i: Integer;
  TC: TToolCall;
begin
  Resp.Content := '';
  Resp.Thinking := '';
  SetLength(Resp.ToolCalls, 0);
  { Every counter, not only the ones this body happens to carry: a reply
    with no `usage`, or one without prompt_tokens_details, must read as
    zero and not as whatever Resp held before. }
  Resp.Usage := Default(TUsageInfo);
  if Trim(Body) = '' then Exit;
  Obj := TJsonObject.Parse(Body);
  if Obj = nil then Exit;
  try
    Resp.Model := Obj.GetStr('model', '');
    Choices := Obj.ChildArray('choices');
    if Choices <> nil then
    try
      if Choices.Count > 0 then
      begin
        Choice := Choices.ItemObject(0);
        if Choice <> nil then
        try
          Resp.FinishReason := Choice.GetStr('finish_reason', '');
          Msg := Choice.ChildObject('message');
          if Msg <> nil then
          try
            Resp.Content := Msg.GetStr('content', '');
            { What a reasoning model thought, where the server says:
              reasoning_content (DeepSeek, vLLM) or reasoning (OpenRouter).
              For a reader, never the reply, and never sent back. }
            Resp.Thinking := Msg.GetStr('reasoning_content', '');
            if Resp.Thinking = '' then Resp.Thinking := Msg.GetStr('reasoning', '');
            TCArr := Msg.ChildArray('tool_calls');
            if TCArr <> nil then
            try
              for i := 0 to TCArr.Count - 1 do
              begin
                TCObj := TCArr.ItemObject(i);
                if TCObj = nil then Continue;
                try
                  TC.Id   := TCObj.GetStr('id', '');
                  TC.Kind := TCObj.GetStr('type', 'function');
                  FObj := TCObj.ChildObject('function');
                  if FObj <> nil then
                  try
                    TC.Func.Name      := FObj.GetStr('name', '');
                    TC.Func.Arguments := FObj.GetStr('arguments', '{}');
                  finally
                    FObj.Free;
                  end;
                  SetLength(Resp.ToolCalls, Length(Resp.ToolCalls) + 1);
                  Resp.ToolCalls[High(Resp.ToolCalls)] := TC;
                finally
                  TCObj.Free;
                end;
              end;
            finally
              TCArr.Free;
            end;
          finally
            Msg.Free;
          end;
        finally
          Choice.Free;
        end;
      end;
    finally
      Choices.Free;
    end;
    Usage := Obj.ChildObject('usage');
    if Usage <> nil then
    try
      Resp.Usage.InputTokens  := Usage.GetInt('prompt_tokens',     0);
      Resp.Usage.OutputTokens := Usage.GetInt('completion_tokens', 0);
      { OpenAI's automatic cache hits surface as `cached_tokens`
        inside `prompt_tokens_details`. The number is already
        included in `prompt_tokens` (cached tokens are billed
        at 50% rather than excluded), so we report it as cache
        reads but do NOT subtract from InputTokens -- the agent UI
        is then free to compute "uncached prompt = input - read"
        and show savings. }
      PromptDetails := Usage.ChildObject('prompt_tokens_details');
      if PromptDetails <> nil then
      try
        Resp.Usage.CacheReadTokens := PromptDetails.GetInt('cached_tokens', 0);
      finally
        PromptDetails.Free;
      end;
    finally
      Usage.Free;
    end;
  finally
    Obj.Free;
  end;
end;

function TOpenAIProvider.Chat(const Messages: array of TMessage;
                              const Tools:    array of TToolDefinition;
                              const Model:    string;
                              const Options:  TChatOptions): TLLMResponse;
var
  Body, URL, UseModel, EffortKey: string;
  Resp: THTTPResult;
  Headers: TArray<THeaderPair>;
  ServerTools: TOpenAIServerTools;
  SentEffort: Boolean;
begin
  (* A function's record result is not cleared for it: the plain fields
     (the token counters, the status) hold whatever the caller's memory
     held. Everything below sets only what the reply carries, so a failed
     call, or a reply with no cache figures, handed those leftovers back
     as usage -- and the gateway and the CLI added them to the stored
     totals, in the billions. Start from an empty response. *)
  Result := Default(TLLMResponse);
  if Model <> '' then UseModel := Model else UseModel := FDefaultModel;
  URL  := FAPIBase + FChatPath;
  { A caller can force server tools off for one call (the reranker sets this so
    a rank-these-docs prompt never triggers provider-side web search). }
  if Options.DisableServerTools then
    ServerTools := NoOpenAIServerTools
  else
    ServerTools := FServerTools;
  EffortKey := FAPIBase + '|' + UseModel;
  SentEffort := (not EffortRefused(EffortKey)) and
                (OpenAIReasoningEffort(FDisplayName, UseModel, Options.ThinkingLevel) <> '');
  Body := BuildOAIRequestFor(Messages, Tools, UseModel, Options, ServerTools,
                             FDisplayName, SentEffort);

  Headers := BuildAuthHeaders;

  LogDebug('%s POST %s (model=%s, body=%d bytes)', [FDisplayName, URL, UseModel, Length(Body)]);
  { provider_timeout_seconds (600 by default) read timeout: a high-effort model on a complex one-shot task
    can take 2-3 minutes to emit a reasoning preamble + a multi-KB
    tool-call body. 120s was tight for that and broke bench cells
    where a slow Claude subagent took ~130s to publish its first
    reply to the localhost stub. The 600s ceiling covers slow-think
    scenarios without affecting the happy path -- the read returns
    as soon as the body lands; the timeout is a ceiling, not a wait. }
  Resp := PostJSON(URL, Body, Headers, ProviderTimeoutSeconds);
  (* A server that does not know reasoning_effort refuses the request and
     names the field. Ask once more without it, and leave it out for this
     server and model from now on. *)
  if SentEffort and RefusesReasoningEffort(Resp.StatusCode, Resp.Body) then
  begin
    LogWarn('%s: %s refused reasoning_effort (%d) -- sending without it from now on',
            [FDisplayName, UseModel, Resp.StatusCode]);
    NoteEffortRefused(EffortKey);
    Body := BuildOAIRequestFor(Messages, Tools, UseModel, Options, ServerTools,
                               FDisplayName, False);
    Resp := PostJSON(URL, Body, Headers, ProviderTimeoutSeconds);
  end;

  Result.StatusCode := Resp.StatusCode;
  if (Resp.StatusCode >= 200) and (Resp.StatusCode < 300) then
    ParseOAIResponse(Resp.Body, Result)
  else
  begin
    if Resp.Body <> '' then
      Result.Content := Format('%s error %d: %s', [FDisplayName, Resp.StatusCode, Resp.Body])
    else
      Result.Content := Format('%s error: status=%d msg=%s', [FDisplayName, Resp.StatusCode, Resp.ErrorMsg]);
    Result.FinishReason := 'error';
    Result.RetryAfterMs := RetryAfterHeaderMs(Resp.RespHeaders);
  end;
end;

type
  (* One streamed Chat Completions response, put back together. Chunks
     carry choices[0].delta: content pieces (passed on as they come), and
     tool_calls pieces keyed by index -- the id and name once, the
     arguments in fragments. finish_reason arrives on the last choice
     chunk; usage on a final chunk with no choices (stream_options.
     include_usage). The result has the same shape Chat returns. *)
  TOAIStreamAcc = class
    OnChunk: TStreamCallback;
    Resp: TLLMResponse;
    Done: Boolean;
    Failed: string;          { an error object sent inside the stream }
    procedure OnEvent(const Event, Data: string);
  end;

procedure TOAIStreamAcc.OnEvent(const Event, Data: string);
var
  Obj, Choice, Delta, TCObj, FObj, Usage, Details, Err: TJsonObject;
  Choices, TCArr: TJsonArray;
  i, Idx: Integer;
  Text: string;
  C: TStreamChunk;
begin
  if Trim(Data) = '' then Exit;
  if Trim(Data) = '[DONE]' then
  begin
    Done := True;
    Exit;
  end;
  try
    Obj := TJsonObject.Parse(Data);
  except
    Exit;   { a line we cannot read is skipped, not fatal }
  end;
  if Obj = nil then Exit;
  try
    Err := Obj.ChildObject('error');
    if Err <> nil then
    try
      Failed := Err.GetStr('message', Data);
      Exit;
    finally
      Err.Free;
    end;
    if Obj.GetStr('model', '') <> '' then Resp.Model := Obj.GetStr('model', '');
    Choices := Obj.ChildArray('choices');
    if Choices <> nil then
    try
      if Choices.Count > 0 then
      begin
        Choice := Choices.ItemObject(0);
        if Choice <> nil then
        try
          if Choice.GetStr('finish_reason', '') <> '' then
            Resp.FinishReason := Choice.GetStr('finish_reason', '');
          Delta := Choice.ChildObject('delta');
          if Delta <> nil then
          try
            { Reasoning models on compatible servers stream their reasoning
              as reasoning_content (DeepSeek, vLLM) or reasoning
              (OpenRouter): passed on as thinking, not part of the reply. }
            Text := Delta.GetStr('reasoning_content', '');
            if Text = '' then Text := Delta.GetStr('reasoning', '');
            if Text <> '' then Resp.Thinking := Resp.Thinking + Text;
            if (Text <> '') and Assigned(OnChunk) then
            begin
              C := Default(TStreamChunk);
              C.Kind := 'thinking';
              C.Text := Text;
              OnChunk(C);
            end;
            Text := Delta.GetStr('content', '');
            if Text <> '' then
            begin
              Resp.Content := Resp.Content + Text;
              if Assigned(OnChunk) then
              begin
                C := Default(TStreamChunk);
                C.Kind := 'text';
                C.Text := Text;
                OnChunk(C);
              end;
            end;
            TCArr := Delta.ChildArray('tool_calls');
            if TCArr <> nil then
            try
              for i := 0 to TCArr.Count - 1 do
              begin
                TCObj := TCArr.ItemObject(i);
                if TCObj = nil then Continue;
                try
                  Idx := Integer(TCObj.GetInt('index', i));
                  if Idx < 0 then Idx := 0;
                  if Idx > 255 then Continue;   { not a real call index }
                  while Length(Resp.ToolCalls) <= Idx do
                  begin
                    SetLength(Resp.ToolCalls, Length(Resp.ToolCalls) + 1);
                    Resp.ToolCalls[High(Resp.ToolCalls)] := Default(TToolCall);
                    Resp.ToolCalls[High(Resp.ToolCalls)].Kind := 'function';
                  end;
                  if TCObj.GetStr('id', '') <> '' then
                    Resp.ToolCalls[Idx].Id := TCObj.GetStr('id', '');
                  if TCObj.GetStr('type', '') <> '' then
                    Resp.ToolCalls[Idx].Kind := TCObj.GetStr('type', '');
                  FObj := TCObj.ChildObject('function');
                  if FObj <> nil then
                  try
                    { The name comes once, or in pieces; a server that
                      repeats the whole name on every chunk must not
                      double it. }
                    Text := FObj.GetStr('name', '');
                    if (Text <> '') and (Text <> Resp.ToolCalls[Idx].Func.Name) then
                      Resp.ToolCalls[Idx].Func.Name := Resp.ToolCalls[Idx].Func.Name + Text;
                    Resp.ToolCalls[Idx].Func.Arguments :=
                      Resp.ToolCalls[Idx].Func.Arguments + FObj.GetStr('arguments', '');
                  finally
                    FObj.Free;
                  end;
                finally
                  TCObj.Free;
                end;
              end;
            finally
              TCArr.Free;
            end;
          finally
            Delta.Free;
          end;
        finally
          Choice.Free;
        end;
      end;
    finally
      Choices.Free;
    end;
    Usage := Obj.ChildObject('usage');
    if Usage <> nil then
    try
      Resp.Usage.InputTokens  := Usage.GetInt('prompt_tokens',     0);
      Resp.Usage.OutputTokens := Usage.GetInt('completion_tokens', 0);
      Details := Usage.ChildObject('prompt_tokens_details');
      if Details <> nil then
      try
        Resp.Usage.CacheReadTokens := Details.GetInt('cached_tokens', 0);
      finally
        Details.Free;
      end;
    finally
      Usage.Free;
    end;
  finally
    Obj.Free;
  end;
end;

function ParseOAIStream(const SSE: string; OnChunk: TStreamCallback;
                        out Failed: string): TLLMResponse;
var
  Acc: TOAIStreamAcc;
  P: TSSEParseStream;
  B: TBytes;
  i: Integer;
begin
  Acc := TOAIStreamAcc.Create;
  P := TSSEParseStream.Create(Acc.OnEvent);
  try
    Acc.OnChunk := OnChunk;
    Acc.Resp := Default(TLLMResponse);
    {$IFDEF FPC}
    SetLength(B, Length(SSE));
    if Length(SSE) > 0 then Move(SSE[1], B[0], Length(SSE));
    {$ELSE}
    B := TEncoding.UTF8.GetBytes(SSE);
    {$ENDIF}
    if Length(B) > 0 then P.Write(B[0], Length(B));
    P.Finish;
    Result := Acc.Resp;
    Failed := Acc.Failed;
    for i := 0 to High(Result.ToolCalls) do
      if Trim(Result.ToolCalls[i].Func.Arguments) = '' then
        Result.ToolCalls[i].Func.Arguments := '{}';
  finally
    P.Free;
    Acc.Free;
  end;
end;

function TOpenAIProvider.ChatStream(const Messages: array of TMessage;
                                    const Tools:    array of TToolDefinition;
                                    const Model:    string;
                                    const Options:  TChatOptions;
                                    OnChunk: TStreamCallback): TLLMResponse;
var
  Body, URL, UseModel, ErrMsg, Raw, EffortKey: string;
  Acc: TOAIStreamAcc;
  Status, Events, i: Integer;
  C: TStreamChunk;
  ServerTools: TOpenAIServerTools;
  SentEffort: Boolean;

  { The same request Chat sends, streamed, with the token counts on the
    last chunk so a streamed turn reports usage as a plain one does. }
  function StreamBody(AllowEffort: Boolean): string;
  var
    Root, SO: TJsonObject;
  begin
    Result := BuildOAIRequestFor(Messages, Tools, UseModel, Options, ServerTools,
                                 FDisplayName, AllowEffort);
    Root := TJsonObject.Parse(Result);
    try
      Root.PutBool('stream', True);
      SO := TJsonObject.Create;
      SO.PutBool('include_usage', True);
      Root.PutObject('stream_options', SO);
      Result := Root.ToJSON;
    finally
      Root.Free;
    end;
  end;

begin
  if Model <> '' then UseModel := Model else UseModel := FDefaultModel;
  URL := FAPIBase + FChatPath;
  if Options.DisableServerTools then
    ServerTools := NoOpenAIServerTools
  else
    ServerTools := FServerTools;
  EffortKey := FAPIBase + '|' + UseModel;
  SentEffort := (not EffortRefused(EffortKey)) and
                (OpenAIReasoningEffort(FDisplayName, UseModel, Options.ThinkingLevel) <> '');
  Body := StreamBody(SentEffort);

  Acc := TOAIStreamAcc.Create;
  try
    Acc.OnChunk := OnChunk;
    Acc.Resp := Default(TLLMResponse);
    LogDebug('%s POST %s stream (model=%s, body=%d bytes)',
             [FDisplayName, URL, UseModel, Length(Body)]);
    { Same ceiling as Chat (provider_timeout_seconds): it bounds each read, and a stream that
      is producing tokens never waits that long between them. }
    PostSSE(URL, Body, BuildAuthHeaders, ProviderTimeoutSeconds, Acc.OnEvent, Status, ErrMsg, Raw, Events);
    { As Chat: refused over reasoning_effort, asked again without it. }
    if SentEffort and RefusesReasoningEffort(Status, ErrMsg + ' ' + Raw) then
    begin
      LogWarn('%s: %s refused reasoning_effort (%d) -- sending without it from now on',
              [FDisplayName, UseModel, Status]);
      NoteEffortRefused(EffortKey);
      Body := StreamBody(False);
      Acc.Resp := Default(TLLMResponse);
      Acc.Failed := '';
      Acc.Done := False;
      PostSSE(URL, Body, BuildAuthHeaders, ProviderTimeoutSeconds, Acc.OnEvent, Status, ErrMsg, Raw, Events);
    end;
    Result := Acc.Resp;
    Result.StatusCode := Status;
    if (Status < 200) or (Status >= 300) then
    begin
      if ((Status = 400) or (Status = 422)) and
         (Pos('stream', LowerCase(ErrMsg + ' ' + Raw)) > 0) then
      begin
        { A server that does not take the streaming fields (stream_options
          is newer than stream) refuses the request, naming them. Nothing
          was shown yet: ask again the plain way and hand the reply on
          whole. Any other 400 (a context overflow, a bad argument) is the
          answer as it is. }
        LogDebug('%s refused the streamed request (%d) -- asking without streaming',
                 [FDisplayName, Status]);
        Result := Chat(Messages, Tools, Model, Options);
        if (Result.StatusCode >= 200) and (Result.StatusCode < 300) and
           Assigned(OnChunk) and (Result.Content <> '') then
        begin
          C := Default(TStreamChunk);
          C.Kind := 'text';
          C.Text := Result.Content;
          OnChunk(C);
        end;
      end
      else
      begin
        if ErrMsg <> '' then
          Result.Content := Format('%s error %d: %s', [FDisplayName, Status, ErrMsg])
        else if Raw <> '' then
          Result.Content := Format('%s error %d: %s', [FDisplayName, Status, Raw])
        else
          Result.Content := Format('%s error: status=%d', [FDisplayName, Status]);
        Result.FinishReason := 'error';
        SetLength(Result.ToolCalls, 0);
      end;
    end
    else if (Acc.Failed = '') and (Events > 0) and (not Acc.Done) and
            (Acc.Resp.FinishReason = '') then
    begin
      { The stream ended with neither a finish_reason nor [DONE]: the
        connection broke, or stalled past the wait, in the middle of the
        answer. What arrived is not the answer. No status -- the loop asks
        again, as for any transport failure. }
      if ErrMsg = '' then ErrMsg := 'the connection closed before the answer ended';
      Result.StatusCode := -1;
      Result.Content := Format('%s stream broke off: %s', [FDisplayName, ErrMsg]);
      Result.FinishReason := 'error';
      SetLength(Result.ToolCalls, 0);
    end
    else if Acc.Failed <> '' then
    begin
      { The server reported an error inside the stream: the turn failed,
        whatever arrived before it. }
      Result.StatusCode := 502;
      Result.Content := Format('%s stream error: %s', [FDisplayName, Acc.Failed]);
      Result.FinishReason := 'error';
      SetLength(Result.ToolCalls, 0);
    end
    else if (Events = 0) and (Trim(Raw) <> '') then
    begin
      { No events at all: the server ignored `stream` and answered with one
        ordinary JSON body. Read it as Chat would. }
      ParseOAIResponse(Raw, Result);
      if Assigned(OnChunk) and (Result.Content <> '') then
      begin
        C := Default(TStreamChunk);
        C.Kind := 'text';
        C.Text := Result.Content;
        OnChunk(C);
      end;
    end
    else
      for i := 0 to High(Result.ToolCalls) do
        if Trim(Result.ToolCalls[i].Func.Arguments) = '' then
          Result.ToolCalls[i].Func.Arguments := '{}';   { as Chat reads a bare call }
    if Assigned(OnChunk) then
    begin
      C := Default(TStreamChunk);
      C.Kind := 'done';
      OnChunk(C);
    end;
  finally
    Acc.Free;
  end;
end;

initialization
  GNoEffortLock := TCriticalSection.Create;
  GNoEffort := TStringList.Create;

finalization
  GNoEffort.Free;
  GNoEffortLock.Free;

end.
