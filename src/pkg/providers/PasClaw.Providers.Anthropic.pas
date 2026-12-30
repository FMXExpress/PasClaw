{
  PasClaw.Providers.Anthropic - Anthropic Messages API client.
  Mirrors pkg/providers/anthropic_messages in picoclaw.

  Endpoint: POST <api_base>/v1/messages
  Auth:     x-api-key: <key>, anthropic-version: 2023-06-01
}
unit PasClaw.Providers.Anthropic;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Providers.Types,
  PasClaw.Providers.Intf;

type
  (* Opt-in toggles for Anthropic-side server tools. Mirrors
     PasClaw.Config.TAnthropicServerToolsConfig -- kept in this unit so
     PasClaw.Providers.Anthropic doesn't have to USE the config unit
     (the providers/config dependency direction is currently
     config → providers, and inverting that would pull TConfig into
     every provider unit test). *)
  TAnthropicServerTools = record
    WebSearch:        Boolean;
    WebSearchMaxUses: Integer;
    WebFetch:         Boolean;
    WebFetchMaxUses:  Integer;
  end;

  TAnthropicProvider = class(TProviderBase, ILLMProvider, ICallNote)
  private
    FAPIKey:  string;
    FAPIBase: string;
    FDefaultModel: string;
    FServerTools: TAnthropicServerTools;
  public
    constructor Create(const APIKey, APIBase, DefaultModel: string;
                       const ServerTools: TAnthropicServerTools);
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
    { Yes: TChatOptions.CallNote goes after the last cache breakpoint. }
    function TakesCallNote: Boolean;
  end;

{ Default-initialised TAnthropicServerTools (everything off). Use in
  tests / embedders that don't care about the server-tool surface. }
function NoAnthropicServerTools: TAnthropicServerTools;

type
  (* How a model takes a thinking level (TChatOptions.ThinkingLevel):
       atsNone     -- a model this unit does not know, or one older than
                      extended thinking: nothing is sent
       atsBudget   -- thinking {type: enabled, budget_tokens}: the 3.7 and
                      4.0 to 4.5 models
       atsAdaptive -- thinking {type: adaptive} with output_config.effort:
                      4.6 and later, where a budget is deprecated or refused *)
  TAnthropicThinkStyle = (atsNone, atsBudget, atsAdaptive);
  (* How much of the thinking surface a request uses. A 400 that names it
     steps down: atmFull -> atmNoBetas (no anthropic-beta header and
     nothing that needs one) -> atmOff (nothing about thinking at all). *)
  TAnthropicThinkMode = (atmFull, atmNoBetas, atmOff);

const
  { anthropic-beta values this unit sends, and only with a thinking level. }
  AnthropicInterleavedBeta = 'interleaved-thinking-2025-05-14';
  AnthropicBindingBeta     = 'thinking-binding-controls-2026-08-01';
  { TMessage.ReasoningCarry's tag for a blob this provider wrote. }
  AnthropicCarryTag = 'anthropic';

(* Family ("opus", "sonnet", "haiku", "fable", "mythos") and version of a
   Claude model id, in either spelling: claude-opus-4-7, claude-sonnet-4-5-
   20250929, claude-3-7-sonnet-20250219, with or without a platform's prefix
   or suffix. Family '' and 0.0 for a name that is not one. *)
procedure AnthropicModelInfo(const Model: string; out Family: string;
                             out Major, Minor: Integer);
function AnthropicThinkStyle(const Model: string): TAnthropicThinkStyle;

(* BuildRequest, plus what the request needs outside its body. Betas is the
   anthropic-beta header's value ('' for none); SentThinking says the body
   or the header carries something a thinking level put there, so a 400
   that names it can be tried again without (ThinkingRefusal). With an
   empty ThinkingLevel the body is exactly BuildRequest's of before the
   setting, Betas is '' and SentThinking False. *)
function BuildRequestEx(const Messages: array of TMessage;
                        const Tools:    array of TToolDefinition;
                        const Model:    string;
                        const Options:  TChatOptions;
                        const ServerTools: TAnthropicServerTools;
                        Mode: TAnthropicThinkMode;
                        out Betas: string;
                        out SentThinking: Boolean): string;

(* Whether a 400's body blames what a thinking level added, and how to ask
   again: Next is the mode to retry in. Remember is False for a refusal
   that is about this conversation's blocks (a signature), not the model,
   so the next conversation starts in full again. Pure. *)
function ThinkingRefusal(const Body: string; Mode: TAnthropicThinkMode;
                         HadBetas: Boolean; out Next: TAnthropicThinkMode;
                         out Remember: Boolean): Boolean;

{ Exposed so tests + embedders can render the wire body without
  hitting the network. Pure function; doesn't depend on the provider
  instance. Same code path Chat / ChatStream execute.

  ServerTools.WebSearch / WebFetch append the corresponding
  Anthropic server-side tool entries (web_search_20260209 /
  web_fetch_20260209) to the tools array. When a server tool is
  active, any caller-supplied tool with a colliding name (web_search,
  web_fetch) is silently dropped so the request doesn't 400 with
  "tools[*].name: duplicate". }
function BuildRequest(const Messages: array of TMessage;
                      const Tools:    array of TToolDefinition;
                      const Model:    string;
                      const Options:  TChatOptions;
                      const ServerTools: TAnthropicServerTools): string;

(* Build the follow-up request body for a stop_reason: "pause_turn"
   continuation. Takes the prior request body and the response body
   that returned pause_turn, appends a new assistant turn to the
   request's messages[] carrying the response's content array
   verbatim, and serialises the result. Anthropic detects the
   trailing server_tool_use block and resumes the server-side
   sampling loop where it paused. Returns '' on parse failure.

   Exposed for tests; production callers reach it via Chat() which
   runs the bounded continuation loop. *)
function ContinuePausedTurn(const ReqBody, RespBody: string): string;

(* A whole Messages API SSE stream, as text, read the way ChatStream reads
   it as it arrives: text pieces to OnChunk (text blocks joined with a line
   break, as Chat joins them), the rest put together into one response.
   Failed is the message of an `error` event, else ''. ContentJSON is the
   content array as Anthropic sent it -- text, tool_use, server tool
   blocks, thinking with its signature, citations -- for a pause_turn
   continuation. Pure, for tests. *)
function ParseAnthropicStream(const SSE: string; OnChunk: TStreamCallback;
                              out Failed, ContentJSON: string): TLLMResponse;

implementation

uses
  PasClaw.Utils,                 { Utf8Scrub -- the request body is valid UTF-8 }
  SyncObjs,                      { TCriticalSection -- what a model's API takes }
  PasClaw.JSON,
  PasClaw.Providers.HTTP,
  PasClaw.Providers.Stream,
  PasClaw.Providers.ToolImage,   { a screenshot a tool returned, as an image block }
  PasClaw.Providers.MessageImage,   { a picture the person attached, as an image block }
  PasClaw.Logger;

function NoAnthropicServerTools: TAnthropicServerTools;
begin
  Result.WebSearch        := False;
  Result.WebSearchMaxUses := 0;
  Result.WebFetch         := False;
  Result.WebFetchMaxUses  := 0;
end;

constructor TAnthropicProvider.Create(const APIKey, APIBase, DefaultModel: string;
                                      const ServerTools: TAnthropicServerTools);
begin
  inherited Create;
  FAPIKey := APIKey;
  if APIBase <> '' then FAPIBase := APIBase else FAPIBase := 'https://api.anthropic.com';
  if DefaultModel <> '' then FDefaultModel := DefaultModel else FDefaultModel := 'claude-opus-4-7';
  FServerTools := ServerTools;
end;

function TAnthropicProvider.GetDefaultModel: string;
begin
  Result := FDefaultModel;
end;

function TAnthropicProvider.GetName: string;
begin
  Result := 'anthropic';
end;

function TAnthropicProvider.SupportsThinking: Boolean;
begin
  Result := True;
end;

function TAnthropicProvider.SupportsNativeSearch: Boolean;
begin
  Result := False;
end;

function TAnthropicProvider.SupportsStreaming: Boolean;
begin
  Result := True;
end;

function TAnthropicProvider.TakesCallNote: Boolean;
begin
  Result := True;
end;

function RoleForAnthropic(R: TMsgRole): string;
begin
  case R of
    mrAssistant: Result := 'assistant';
    mrTool:      Result := 'user';   { tool result is delivered as user turn with tool_result content }
  else           Result := 'user';
  end;
end;

(* Build a fresh ephemeral cache_control object (with optional
   ttl="1h") for attaching to a content block / tool entry. Caller
   takes ownership via PutObject. The TTL field is optional --
   Anthropic's default cache TTL is 5 minutes and we pass that
   through implicitly by omitting the field; only "1h" (extended
   TTL beta) is recognised and emitted. *)
function MakeCacheControl(const TTL: string): TJsonObject;
begin
  Result := TJsonObject.Create;
  Result.PutStr('type', 'ephemeral');
  if TTL = '1h' then Result.PutStr('ttl', '1h');
end;

(* A cache breakpoint on the last block of a message's content: the
   request's prefix up to and including that block is written to (or read
   from) the cache. Not on an empty text block, which the API refuses to
   mark. Arr keeps the block; the view taken here is only freed. *)
procedure MarkLastBlock(Arr: TJsonArray; const TTL: string);
var
  B, CC: TJsonObject;
begin
  if (Arr = nil) or (Arr.Count = 0) then Exit;
  B := Arr.ItemObject(Arr.Count - 1);
  if B = nil then Exit;
  try
    if (B.GetStr('type', '') = 'text') and (B.GetStr('text', '') = '') then Exit;
    CC := MakeCacheControl(TTL);
    B.PutObject('cache_control', CC);
  finally
    B.Free;
  end;
end;

function ServerToolCollides(const Name: string;
                            const ServerTools: TAnthropicServerTools): Boolean;
{ True iff Name is one of the user-tool names that would duplicate a
  server-side tool we're about to emit. Anthropic rejects a tools
  array with two entries sharing a name; we drop the user entry in
  favour of the server-side one (Claude runs the latter on its own
  infrastructure, no round-trip needed). }
begin
  Result := (ServerTools.WebSearch and SameText(Name, 'web_search'))
         or (ServerTools.WebFetch  and SameText(Name, 'web_fetch'));
end;

function CountEffectiveTools(const Tools: array of TToolDefinition;
                              const ServerTools: TAnthropicServerTools): Integer;
{ How many user tools survive the collision filter, plus the server
  tools that will be appended. Used to pick the last-tool index for
  the cache_control breakpoint. }
var
  i: Integer;
begin
  Result := 0;
  for i := 0 to High(Tools) do
    if not ServerToolCollides(Tools[i].Name, ServerTools) then
      Inc(Result);
  if ServerTools.WebSearch then Inc(Result);
  if ServerTools.WebFetch  then Inc(Result);
end;

procedure AnthropicModelInfo(const Model: string; out Family: string;
                             out Major, Minor: Integer);
const
  Families: array[0..4] of string = ('opus', 'sonnet', 'haiku', 'fable', 'mythos');
var
  M: string;
  f, p, q, C: Integer;

  function IsDigit(Idx: Integer): Boolean;
  begin
    Result := (Idx >= 1) and (Idx <= Length(M)) and CharInSet(M[Idx], ['0'..'9']);
  end;

  { A one- or two-digit number at Idx (a longer run is a date); 0 and Idx
    left alone when there is none. }
  function ShortNum(var Idx: Integer): Integer;
  var
    k: Integer;
  begin
    Result := 0;
    k := Idx;
    while IsDigit(k) do Inc(k);
    if (k = Idx) or (k - Idx > 2) then Exit;
    Result := StrToIntDef(Copy(M, Idx, k - Idx), 0);
    Idx := k;
  end;

begin
  Family := '';
  Major := 0;
  Minor := 0;
  M := LowerCase(Model);
  C := Pos('claude', M);
  if C = 0 then Exit;
  for f := 0 to High(Families) do
  begin
    p := Pos(Families[f], M);
    if p < C then Continue;
    Family := Families[f];
    { claude-opus-4-7: the version follows the family }
    q := p + Length(Family);
    if (q <= Length(M)) and CharInSet(M[q], ['-', '.']) and IsDigit(q + 1) then
    begin
      Inc(q);
      Major := ShortNum(q);
      if (Major > 0) and (q <= Length(M)) and CharInSet(M[q], ['-', '.']) and
         IsDigit(q + 1) then
      begin
        Inc(q);
        Minor := ShortNum(q);
      end;
    end;
    { claude-3-7-sonnet: it comes before }
    if Major = 0 then
    begin
      q := C + Length('claude');
      if (q < p) and CharInSet(M[q], ['-', '.']) and IsDigit(q + 1) then
      begin
        Inc(q);
        Major := ShortNum(q);
        if (Major > 0) and (q < p) and CharInSet(M[q], ['-', '.']) and IsDigit(q + 1) then
        begin
          Inc(q);
          Minor := ShortNum(q);
        end;
      end;
    end;
    Exit;
  end;
end;

function AnthropicThinkStyle(const Model: string): TAnthropicThinkStyle;
var
  Family: string;
  Major, Minor: Integer;
begin
  AnthropicModelInfo(Model, Family, Major, Minor);
  if Family = '' then Exit(atsNone);
  { the Fable and Mythos models think adaptively whatever their number }
  if (Family = 'fable') or (Family = 'mythos') then Exit(atsAdaptive);
  if (Major > 4) or ((Major = 4) and (Minor >= 6)) then Exit(atsAdaptive);
  if (Major = 4) or ((Major = 3) and (Minor >= 7)) then Exit(atsBudget);
  Result := atsNone;
end;

(* An adaptive-thinking model that takes thinking {type: disabled}. The rest
   refuse it; "off" lowers their effort instead. *)
function AdaptiveCanDisable(const Model: string): Boolean;
var
  Family: string;
  Major, Minor: Integer;
begin
  AnthropicModelInfo(Model, Family, Major, Minor);
  Result :=
    ((Family = 'opus')   and (Major = 4) and (Minor >= 6)) or
    ((Family = 'sonnet') and (Major = 4) and (Minor >= 6)) or
    ((Family = 'opus')   and (Major = 5) and (Minor = 0)) or
    ((Family = 'sonnet') and (Major = 5) and (Minor = 0)) or
    ((Family = 'haiku')  and (Major = 5) and (Minor = 5));
end;

{ Tokens a level sets aside for thinking: the budget where the model takes
  one, and the room added to max_tokens either way. }
function ThinkingRoom(const Level: string): Integer;
begin
  if      Level = 'low'  then Result := 2048
  else if Level = 'high' then Result := 16384
  else                        Result := 8192;
end;

function BuildRequest(const Messages: array of TMessage;
                      const Tools:    array of TToolDefinition;
                      const Model:    string;
                      const Options:  TChatOptions;
                      const ServerTools: TAnthropicServerTools): string;
var
  Betas: string;
  Sent: Boolean;
begin
  Result := BuildRequestEx(Messages, Tools, Model, Options, ServerTools,
                           atmFull, Betas, Sent);
end;

function BuildRequestEx(const Messages: array of TMessage;
                        const Tools:    array of TToolDefinition;
                        const Model:    string;
                        const Options:  TChatOptions;
                        const ServerTools: TAnthropicServerTools;
                        Mode: TAnthropicThinkMode;
                        out Betas: string;
                        out SentThinking: Boolean): string;
var
  Root, Block, ToolObj, Thinking, Msg, EmptyInput, SysBlock, CC: TJsonObject;
  ImgPart, ImgSrc, Binding, OutCfg: TJsonObject;
  MsgArr, ToolArr, ContentArr, SysArr, ImgParts, CarryArr: TJsonArray;
  i, j, k, Emitted, LastIdx, ImgIdx, MaxTok, Room, TurnStart, Major, Minor: Integer;
  Sys, Level, Family, Carry: string;
  ToolImages: TToolImageArray;
  UserImgs: TLoadedImageArray;
  Missing: Integer;
  UserText: string;
  Style: TAnthropicThinkStyle;
  ThinkOn, SendCarry, AnyCarry, ForcedTool, NoteHere: Boolean;
  LastMsg, LastAsst, PrevMark: Integer;
begin
  Betas := '';
  SentThinking := False;
  (* What the thinking level asks of THIS model. '' (config's "default")
     leaves the request exactly as it was before the setting. *)
  Level := NormalizeThinkingLevel(Options.ThinkingLevel);
  Style := atsNone;
  if (Level <> '') and (Mode <> atmOff) then Style := AnthropicThinkStyle(Model);
  AnthropicModelInfo(Model, Family, Major, Minor);
  { A forced tool call and thinking cannot go together: the API refuses
    the pair, so the forced call wins and this request does not think. }
  ForcedTool := (Options.ToolChoice <> '') and (Options.ToolChoice <> 'auto') and
                (Options.ToolChoice <> 'none');
  if ForcedTool then Style := atsNone;
  ThinkOn := (Style <> atsNone) and (Level <> 'off');
  (* The turn in progress starts after the last user message. Only its
     assistant turns hand their thinking blocks back: the API asks for
     them with the tool results of the turn still running, and blocks of
     earlier turns may be left out (oldest first), which they are -- the
     history before this turn is not sent the way it was first sent (the
     per-turn clock moves, a client resends its own copy). *)
  TurnStart := -1;
  for i := 0 to High(Messages) do
    if Messages[i].Role = mrUser then TurnStart := i;
  SendCarry := ThinkOn;
  { With a budget the API wants the blocks on every tool-calling assistant
    turn of the running turn. One without them (a fallback answered it, the
    level changed mid-turn, the history was rewritten) means this request
    goes without thinking rather than with a turn the API would refuse. }
  if ThinkOn and (Style = atsBudget) then
    for i := TurnStart + 1 to High(Messages) do
      if (Messages[i].Role = mrAssistant) and (Length(Messages[i].ToolCalls) > 0) and
         (ReasoningCarryFor(AnthropicCarryTag, Messages[i].ReasoningCarry) = '') then
      begin
        ThinkOn := False;
        SendCarry := False;
        Style := atsNone;
        Break;
      end;
  { Adaptive models check that a block comes back in the conversation that
    made it, and this history is not append-only between rounds (the
    system prompt gains its progress notes). With the binding beta the API
    drops a block that fails instead of refusing the request; without the
    beta the blocks stay home. }
  if (Style = atsAdaptive) and (Mode <> atmFull) then SendCarry := False;
  AnyCarry := False;
  if SendCarry then
    for i := TurnStart + 1 to High(Messages) do
      if (Messages[i].Role = mrAssistant) and (Length(Messages[i].ToolCalls) > 0) and
         (ReasoningCarryFor(AnthropicCarryTag, Messages[i].ReasoningCarry) <> '') then
        AnyCarry := True;

  Root := TJsonObject.Create;
  try
    Root.PutStr('model',      Model);
    { max_tokens is REQUIRED by the Anthropic API, so a 0 ("provider
      default") must become a concrete value -- substitute the floor,
      which is the historical 8192 default and safe for every Claude model
      pasclaw talks to. }
    if Options.MaxTokens > 0 then
      MaxTok := Options.MaxTokens
    else
      MaxTok := DefaultOutputTokenFloor;
    { Thinking is paid out of max_tokens, and a budget must stay under it:
      make room, so the answer keeps what it had. }
    Room := ThinkingRoom(Level);
    if ThinkOn and (MaxTok < Room + 4096) then MaxTok := MaxTok + Room;
    Root.PutInt('max_tokens', MaxTok);
    { No temperature beside thinking: the API takes only its default there. }
    if (Options.Temperature > 0) and not ThinkOn then
      Root.PutFloat('temperature', Options.Temperature);

    { System prompt: prefer Options.SystemPrompt, else first system message. }
    Sys := Options.SystemPrompt;
    for i := 0 to High(Messages) do
      if (Messages[i].Role = mrSystem) and (Sys = '') then
        Sys := Messages[i].Content;

    (* Where the cache breakpoints of the messages go, and the call note.

       The prefix the API caches is tools, then system, then messages, up
       to a block marked with cache_control. Tools and system carry a mark
       each (below); with only those two every call of a turn sent its
       whole history uncached -- the history is most of a long turn's input.
       So two more, on the last blocks that stay as they are:

         - the last block of the last message (a tool result, the user's
           text): this call's whole prefix is written to the cache, and
         - the last block of the user message before the last assistant
           turn: the mark the previous call put on ITS last message, so
           this call reads back what that one wrote however many blocks
           this round added (the API only looks back about 20 blocks
           from a mark for an earlier entry).

       That is four, the most the API takes. The call note (the turn's
       clock, the progress ledger, the working state: what changes from
       call to call) goes AFTER the last mark, as one more text block of
       the last user message, so nothing in front of a mark ever changes.
       A request that does not end with the user's turn (a prefilled
       assistant) has nowhere after the history for it: it joins the
       system prompt. *)
    LastMsg := -1;
    for i := High(Messages) downto 0 do
      if Messages[i].Role <> mrSystem then
      begin
        LastMsg := i;
        Break;
      end;
    NoteHere := (Options.CallNote <> '') and (LastMsg >= 0) and
                (Messages[LastMsg].Role in [mrUser, mrTool]);
    if (Options.CallNote <> '') and not NoteHere then
    begin
      if Sys <> '' then Sys := Sys + sLineBreak + sLineBreak;
      Sys := Sys + Options.CallNote;
    end;
    LastAsst := -1;
    for i := LastMsg - 1 downto 0 do
      if Messages[i].Role = mrAssistant then
      begin
        LastAsst := i;
        Break;
      end;
    PrevMark := -1;
    for i := LastAsst - 1 downto 0 do
      if Messages[i].Role in [mrUser, mrTool] then
      begin
        PrevMark := i;
        Break;
      end;
    if (LastMsg >= 0) and not (Messages[LastMsg].Role in [mrUser, mrTool]) then
      LastMsg := -1;   { no mark on an assistant turn }
    if Sys <> '' then
    begin
      if Options.CacheEnabled then
      begin
        (* Block form is required to attach cache_control. Anthropic
           accepts system as either a plain string or an array of
           text blocks (each with optional cache_control). Tagging
           the system prompt caches everything up to the tools array
           on the next turn -- biggest single-breakpoint win for
           multi-turn chats. *)
        SysArr   := TJsonArray.Create;
        SysBlock := TJsonObject.Create;
        SysBlock.PutStr('type', 'text');
        SysBlock.PutStr('text', Sys);
        CC := MakeCacheControl(Options.CacheTTL);
        SysBlock.PutObject('cache_control', CC);
        SysArr.AddObject(SysBlock);
        Root.PutArray('system', SysArr);
      end
      else
        Root.PutStr('system', Sys);
    end;

    if Style = atsBudget then
    begin
      SentThinking := True;
      Thinking := TJsonObject.Create;
      if ThinkOn then
      begin
        Thinking.PutStr('type', 'enabled');
        Thinking.PutInt('budget_tokens', Room);
        { Thinking between tool calls is a beta on the 4.0 to 4.5 models. }
        if (Mode = atmFull) and (Major = 4) and (Length(Tools) > 0) then
          Betas := AnthropicInterleavedBeta;
      end
      else
        Thinking.PutStr('type', 'disabled');
      Root.PutObject('thinking', Thinking);
    end
    else if Style = atsAdaptive then
    begin
      SentThinking := True;
      if ThinkOn then
      begin
        Thinking := TJsonObject.Create;
        Thinking.PutStr('type', 'adaptive');
        { What it thought comes back as a summary to show; 4.6 does that
          unasked and predates the field. }
        if not ((Major = 4) and (Minor = 6)) then
          Thinking.PutStr('display', 'summarized');
        if AnyCarry then
        begin
          Binding := TJsonObject.Create;
          Binding.PutStr('prefix_mismatch_behavior', 'drop_block');
          Thinking.PutObject('block_binding', Binding);
          Betas := AnthropicBindingBeta;
        end;
        Root.PutObject('thinking', Thinking);
        OutCfg := TJsonObject.Create;
        OutCfg.PutStr('effort', Level);
        Root.PutObject('output_config', OutCfg);
      end
      else if AdaptiveCanDisable(Model) then
      begin
        Thinking := TJsonObject.Create;
        Thinking.PutStr('type', 'disabled');
        Root.PutObject('thinking', Thinking);
      end
      else
      begin
        { A model whose thinking cannot be turned off: the least of it. }
        OutCfg := TJsonObject.Create;
        OutCfg.PutStr('effort', 'low');
        Root.PutObject('output_config', OutCfg);
      end;
    end;

    ToolImages := ToolImagesToSend(Messages);
    MsgArr := TJsonArray.Create;
    for i := 0 to High(Messages) do
    begin
      if Messages[i].Role = mrSystem then Continue;
      Msg := TJsonObject.Create;
      Msg.PutStr('role', RoleForAnthropic(Messages[i].Role));
      ContentArr := TJsonArray.Create;
      if Messages[i].Role = mrTool then
      begin
        Block := TJsonObject.Create;
        Block.PutStr('type',        'tool_result');
        Block.PutStr('tool_use_id', Messages[i].ToolCallId);
        ImgIdx := ToolImageFor(ToolImages, i);
        if ImgIdx >= 0 then
        begin
          { a picture the tool returned (a screenshot): the text, then
            the image, as the tool_result's content blocks }
          ImgParts := TJsonArray.Create;
          ImgPart := TJsonObject.Create;
          ImgPart.PutStr('type', 'text');
          ImgPart.PutStr('text', Messages[i].Content);
          ImgParts.AddObject(ImgPart);
          ImgPart := TJsonObject.Create;
          ImgPart.PutStr('type', 'image');
          ImgSrc := TJsonObject.Create;
          ImgSrc.PutStr('type',       'base64');
          ImgSrc.PutStr('media_type', ToolImages[ImgIdx].Mime);
          ImgSrc.PutStr('data',       ToolImages[ImgIdx].Data);
          ImgPart.PutObject('source', ImgSrc);
          ImgParts.AddObject(ImgPart);
          Block.PutArray('content', ImgParts);
        end
        else
          { a screenshot that newer ones replaced: said so, in its text }
          Block.PutStr('content',   ToolImageText(Messages, ToolImages, i));
        ContentArr.AddObject(Block);
      end
      else if Length(Messages[i].ToolCalls) > 0 then
      begin
        (* The thinking that came before these calls, block for block as
           the API sent it (signatures, redacted blocks), ahead of the
           turn's text and tool_use blocks, where it was. *)
        Carry := '';
        if SendCarry and (i > TurnStart) then
          Carry := ReasoningCarryFor(AnthropicCarryTag, Messages[i].ReasoningCarry);
        if Carry <> '' then
        begin
          try
            CarryArr := TJsonArray.Parse(Carry);
          except
            CarryArr := nil;
          end;
          if CarryArr <> nil then
          try
            for k := 0 to CarryArr.Count - 1 do
            begin
              { ItemObject is a view of CarryArr's own block: add a copy }
              Block := CarryArr.ItemObject(k);
              if Block <> nil then
              try
                ContentArr.AddRaw(Block.ToJSON);
              finally
                Block.Free;
              end;
            end;
          finally
            CarryArr.Free;
          end;
        end;
        if Messages[i].Content <> '' then
        begin
          Block := TJsonObject.Create;
          Block.PutStr('type', 'text');
          Block.PutStr('text', Messages[i].Content);
          ContentArr.AddObject(Block);
        end;
        for j := 0 to High(Messages[i].ToolCalls) do
        begin
          Block := TJsonObject.Create;
          Block.PutStr('type', 'tool_use');
          Block.PutStr('id',   Messages[i].ToolCalls[j].Id);
          Block.PutStr('name', Messages[i].ToolCalls[j].Func.Name);
          if Messages[i].ToolCalls[j].Func.Arguments <> '' then
            Block.PutRaw('input', Messages[i].ToolCalls[j].Func.Arguments)
          else
          begin
            EmptyInput := TJsonObject.Create;
            Block.PutObject('input', EmptyInput);
          end;
          ContentArr.AddObject(Block);
        end;
      end
      else
      begin
        { Pictures the person attached (TMessage.Images): image blocks,
          ahead of the text as Anthropic's guide puts them. An empty text
          block is refused, so a message that is only pictures has none. }
        UserImgs := nil;
        Missing := 0;
        if Messages[i].Role = mrUser then
          UserImgs := LoadMessageImages(Messages[i], Missing);
        for k := 0 to High(UserImgs) do
        begin
          ImgPart := TJsonObject.Create;
          ImgPart.PutStr('type', 'image');
          ImgSrc := TJsonObject.Create;
          ImgSrc.PutStr('type',       'base64');
          ImgSrc.PutStr('media_type', UserImgs[k].Mime);
          ImgSrc.PutStr('data',       UserImgs[k].Data);
          ImgPart.PutObject('source', ImgSrc);
          ContentArr.AddObject(ImgPart);
        end;
        UserText := Messages[i].Content;
        if Missing > 0 then
          UserText := TrimRight(UserText + sLineBreak + sLineBreak + MessageImageMissingNote(Missing));
        if (UserText <> '') or (Length(UserImgs) = 0) then
        begin
          Block := TJsonObject.Create;
          Block.PutStr('type', 'text');
          Block.PutStr('text', UserText);
          ContentArr.AddObject(Block);
        end;
      end;
      if Options.CacheEnabled and ((i = LastMsg) or (i = PrevMark)) then
        MarkLastBlock(ContentArr, Options.CacheTTL);
      if NoteHere and (i = LastMsg) then
      begin
        Block := TJsonObject.Create;
        Block.PutStr('type', 'text');
        Block.PutStr('text', Options.CallNote);
        ContentArr.AddObject(Block);
      end;
      Msg.PutArray('content', ContentArr);
      MsgArr.AddObject(Msg);
    end;
    Root.PutArray('messages', MsgArr);

    if (Length(Tools) > 0) or ServerTools.WebSearch or ServerTools.WebFetch then
    begin
      ToolArr := TJsonArray.Create;
      LastIdx := CountEffectiveTools(Tools, ServerTools) - 1;
      Emitted := 0;
      for i := 0 to High(Tools) do
      begin
        { When Cfg flips on a server-side equivalent, suppress the
          user-registered tool with the same name. Two entries called
          "web_search" in the tools array would 400 with "duplicate
          tool name"; we keep the server-side one (Claude executes it
          on Anthropic's infrastructure, no round-trip via PasClaw). }
        if ServerToolCollides(Tools[i].Name, ServerTools) then Continue;

        ToolObj := TJsonObject.Create;
        ToolObj.PutStr('name', Tools[i].Name);
        if Tools[i].Description <> '' then ToolObj.PutStr('description', Tools[i].Description);
        if Tools[i].Schema <> '' then
          ToolObj.PutRaw('input_schema', Tools[i].Schema)
        else
        begin
          EmptyInput := TJsonObject.Create;
          ToolObj.PutObject('input_schema', EmptyInput);
        end;
        { Tag the LAST effective tool entry with cache_control --
          Anthropic caches up to and including the tagged block, so
          a single breakpoint on the trailing tool covers the entire
          tools array as a stable prefix. Combined with the
          system-prompt breakpoint above we use 2 of Anthropic's
          4-breakpoint budget; the remaining two are reserved for
          compaction summaries or higher-layer hints later. }
        if Options.CacheEnabled and (Emitted = LastIdx) then
        begin
          CC := MakeCacheControl(Options.CacheTTL);
          ToolObj.PutObject('cache_control', CC);
        end;
        ToolArr.AddObject(ToolObj);
        Inc(Emitted);
      end;

      { Server-side tools -- Claude executes web_search / web_fetch on
        Anthropic's infrastructure. The tool entries are versioned
        type strings, not the user-tool name+input_schema shape; no
        beta header is required for the _20260209 versions. Dynamic
        filtering of search results activates automatically.
        See: https://platform.claude.com/docs/en/agents-and-tools/tool-use/overview }
      if ServerTools.WebSearch then
      begin
        ToolObj := TJsonObject.Create;
        ToolObj.PutStr('type', 'web_search_20260209');
        ToolObj.PutStr('name', 'web_search');
        if ServerTools.WebSearchMaxUses > 0 then
          ToolObj.PutInt('max_uses', ServerTools.WebSearchMaxUses);
        if Options.CacheEnabled and (Emitted = LastIdx) then
        begin
          CC := MakeCacheControl(Options.CacheTTL);
          ToolObj.PutObject('cache_control', CC);
        end;
        ToolArr.AddObject(ToolObj);
        Inc(Emitted);
      end;
      if ServerTools.WebFetch then
      begin
        ToolObj := TJsonObject.Create;
        ToolObj.PutStr('type', 'web_fetch_20260209');
        ToolObj.PutStr('name', 'web_fetch');
        if ServerTools.WebFetchMaxUses > 0 then
          ToolObj.PutInt('max_uses', ServerTools.WebFetchMaxUses);
        if Options.CacheEnabled and (Emitted = LastIdx) then
        begin
          CC := MakeCacheControl(Options.CacheTTL);
          ToolObj.PutObject('cache_control', CC);
        end;
        ToolArr.AddObject(ToolObj);
        Inc(Emitted);
      end;

      Root.PutArray('tools', ToolArr);

      (* tool_choice mapping (Anthropic Messages API):
          "auto"     -> {"type":"auto"}     (model decides; Anthropic default)
          "required" -> {"type":"any"}      (must call one of the tools)
          "none"     -> {"type":"none"}     (must not call any tool; needed
                                              because omitting the field with
                                              a non-empty tools array still
                                              lets the model call them)
          <tool name> -> {"type":"tool","name":<name>}  (force that tool)
        Empty string means "don't emit; let provider default apply". By
        convention any non-keyword, non-empty value is a tool name to
        force -- see TChatOptions.ToolChoice. *)
      if (Options.ToolChoice = 'auto')
         or (Options.ToolChoice = 'required')
         or (Options.ToolChoice = 'none') then
      begin
        ToolObj := TJsonObject.Create;
        if Options.ToolChoice = 'auto' then
          ToolObj.PutStr('type', 'auto')
        else if Options.ToolChoice = 'required' then
          ToolObj.PutStr('type', 'any')
        else
          ToolObj.PutStr('type', 'none');
        Root.PutObject('tool_choice', ToolObj);
      end
      else if Options.ToolChoice <> '' then
      begin
        ToolObj := TJsonObject.Create;
        ToolObj.PutStr('type', 'tool');
        ToolObj.PutStr('name', Options.ToolChoice);
        Root.PutObject('tool_choice', ToolObj);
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

procedure ParseResponse(const Body: string; var Resp: TLLMResponse);
var
  Obj, Block, Usage, InputObj: TJsonObject;
  Arr: TJsonArray;
  InputArr: TJsonArray;
  i: Integer;
  Kind, Text, Carry: string;
  TC: TToolCall;
begin
  Resp.Content := '';
  Resp.FinishReason := '';
  Resp.Model := '';
  Resp.Usage.InputTokens := 0;
  Resp.Usage.OutputTokens := 0;
  Resp.Thinking := '';
  Resp.ReasoningCarry := '';
  Carry := '';
  SetLength(Resp.ToolCalls, 0);
  if Trim(Body) = '' then Exit;
  Obj := TJsonObject.Parse(Body);
  if Obj = nil then Exit;
  try
    Resp.Model        := Obj.GetStr('model',       '');
    Resp.FinishReason := Obj.GetStr('stop_reason', '');
    Arr := Obj.ChildArray('content');
    if Arr <> nil then
    try
      for i := 0 to Arr.Count - 1 do
      begin
        Block := Arr.ItemObject(i);
        if Block = nil then Continue;
        try
          Kind := Block.GetStr('type', '');
          if Kind = 'text' then
          begin
            Text := Block.GetStr('text', '');
            if Resp.Content <> '' then Resp.Content := Resp.Content + sLineBreak;
            Resp.Content := Resp.Content + Text;
          end
          else if Kind = 'tool_use' then
          begin
            TC.Id        := Block.GetStr('id',   '');
            TC.Kind      := 'function';
            TC.Func.Name := Block.GetStr('name', '');
            InputObj := Block.ChildObject('input');
            if InputObj <> nil then
            try
              TC.Func.Arguments := InputObj.ToJSON;
            finally
              InputObj.Free;
            end
            else
            begin
              InputArr := Block.ChildArray('input');
              if InputArr <> nil then
              try
                TC.Func.Arguments := InputArr.ToJSON;
              finally
                InputArr.Free;
              end
              else
                TC.Func.Arguments := '{}';
            end;
            SetLength(Resp.ToolCalls, Length(Resp.ToolCalls) + 1);
            Resp.ToolCalls[High(Resp.ToolCalls)] := TC;
          end
          else if (Kind = 'thinking') or (Kind = 'redacted_thinking') then
          begin
            { Its text for a reader (never the reply), and the block as it
              came -- signature, redacted data -- to hand back with the
              tool results (TMessage.ReasoningCarry). }
            if Kind = 'thinking' then
            begin
              Text := Block.GetStr('thinking', '');
              if (Text <> '') and (Resp.Thinking <> '') then
                Resp.Thinking := Resp.Thinking + sLineBreak + sLineBreak;
              Resp.Thinking := Resp.Thinking + Text;
            end;
            if Carry <> '' then Carry := Carry + ',';
            Carry := Carry + Block.ToJSON;
          end;
        finally
          Block.Free;
        end;
      end;
    finally
      Arr.Free;
    end;
    if Carry <> '' then
      Resp.ReasoningCarry := AnthropicCarryTag + ':[' + Carry + ']';
    Usage := Obj.ChildObject('usage');
    if Usage <> nil then
    try
      Resp.Usage.InputTokens        := Usage.GetInt('input_tokens',  0);
      Resp.Usage.OutputTokens       := Usage.GetInt('output_tokens', 0);
      Resp.Usage.CacheReadTokens    := Usage.GetInt('cache_read_input_tokens',     0);
      Resp.Usage.CacheCreatedTokens := Usage.GetInt('cache_creation_input_tokens', 0);
    finally
      Usage.Free;
    end;
  finally
    Obj.Free;
  end;
end;

const
  { Cap on continuation rounds for stop_reason: "pause_turn". Server-side
    web tools (web_search_20260209 / web_fetch_20260209) run inside an
    Anthropic-side sampling loop with a default 10-iteration ceiling;
    when that ceiling hits, the API returns pause_turn with the partial
    assistant content and expects the client to re-POST with the prior
    assistant turn appended verbatim. Five rounds is enough headroom for
    multi-search agentic queries while still bounding spend if Anthropic
    ever pause_turn'd unboundedly. }
  PAUSE_TURN_MAX_CONTINUATIONS = 5;

function SafeParseObject(const S: string): TJsonObject;
{ TJsonObject.Parse raises EPasClawJSON on malformed input rather than
  returning nil; ContinuePausedTurn needs nil-on-failure semantics so
  a bad body short-circuits to "return original" instead of crashing. }
begin
  Result := nil;
  try
    Result := TJsonObject.Parse(S);
  except
    Result := nil;
  end;
end;

{ ReqBody with an assistant turn appended whose content is ContentRaw (a
  JSON array), or '' when ReqBody does not parse. }
function AppendAssistantContent(const ReqBody, ContentRaw: string): string;
var
  Req, AssistantMsg: TJsonObject;
  MsgArr: TJsonArray;
begin
  Result := '';
  if Trim(ContentRaw) = '' then Exit;
  Req := SafeParseObject(ReqBody);
  if Req = nil then Exit;
  try
    MsgArr := Req.ChildArray('messages');
    if MsgArr = nil then Exit;
    try
      AssistantMsg := TJsonObject.Create;
      AssistantMsg.PutStr('role', 'assistant');
      AssistantMsg.PutRaw('content', ContentRaw);
      MsgArr.AddObject(AssistantMsg);
    finally
      MsgArr.Free;
    end;
    Result := Req.ToJSON;
  finally
    Req.Free;
  end;
end;

function ContinuePausedTurn(const ReqBody, RespBody: string): string;
{ Build the follow-up request body for a pause_turn continuation:
  take the prior response's content array verbatim and append it to
  the request's messages[] as a new assistant turn. Anthropic detects
  the trailing server_tool_use block and resumes the server-side
  loop from where it paused. Adding any user message in between (or
  re-rendering the assistant content as text-only) would break the
  resume detection.
  Returns the new wire body, or '' on parse failure (caller surfaces
  the prior response unchanged). }
var
  Resp: TJsonObject;
  ContentArr: TJsonArray;
  ContentRaw: string;
begin
  Result := '';
  Resp := SafeParseObject(RespBody);
  if Resp = nil then Exit;
  try
    ContentArr := Resp.ChildArray('content');
    if ContentArr = nil then Exit;
    try
      ContentRaw := ContentArr.ToJSON;
    finally
      ContentArr.Free;
    end;
  finally
    Resp.Free;
  end;
  Result := AppendAssistantContent(ReqBody, ContentRaw);
end;

function ThinkingRefusal(const Body: string; Mode: TAnthropicThinkMode;
                         HadBetas: Boolean; out Next: TAnthropicThinkMode;
                         out Remember: Boolean): Boolean;
var
  L: string;
begin
  Result := False;
  Next := Mode;
  Remember := True;
  if Mode = atmOff then Exit;
  L := LowerCase(Body);
  { The header, or the field that needs it: ask again without either. }
  if HadBetas and (Mode = atmFull) and
     ((Pos('anthropic-beta', L) > 0) or (Pos('beta', L) > 0) or
      (Pos('block_binding', L) > 0) or (Pos('interleaved', L) > 0)) then
  begin
    Next := atmNoBetas;
    Exit(True);
  end;
  if (Pos('thinking', L) > 0) or (Pos('budget_tokens', L) > 0) or
     (Pos('output_config', L) > 0) or (Pos('effort', L) > 0) or
     (Pos('signature', L) > 0) then
  begin
    Next := atmOff;
    { A block of this conversation that the API will not take back says
      nothing about the model. }
    Remember := (Pos('signature', L) = 0) and (Pos('conversation', L) = 0);
    Exit(True);
  end;
end;

var
  (* What a model's API turned out to take, for the life of the process:
     "<base>|<model>=<ord mode>". A refusal that a retry without the
     refused part got past is not met again on every request. *)
  GThinkModes: TStringList = nil;
  GThinkLock: TCriticalSection = nil;

function KnownThinkMode(const Key: string): TAnthropicThinkMode;
var
  V: Integer;
begin
  Result := atmFull;
  GThinkLock.Enter;
  try
    V := StrToIntDef(GThinkModes.Values[Key], 0);
  finally
    GThinkLock.Leave;
  end;
  if (V >= Ord(Low(TAnthropicThinkMode))) and (V <= Ord(High(TAnthropicThinkMode))) then
    Result := TAnthropicThinkMode(V);
end;

procedure NoteThinkMode(const Key: string; Mode: TAnthropicThinkMode);
begin
  GThinkLock.Enter;
  try
    GThinkModes.Values[Key] := IntToStr(Ord(Mode));
  finally
    GThinkLock.Leave;
  end;
  LogWarn('anthropic: %s refused part of the thinking request; ' +
          'sending it without from now on (mode %d)', [Key, Ord(Mode)]);
end;

{ The request's headers: the key, the API version, and the betas a thinking
  level asked for. }
function AnthropicHeaders(const APIKey, Betas: string): TArray<THeaderPair>;
var
  N: Integer;
begin
  N := 2;
  {$IFDEF PASCLAW_C2W}
  Inc(N);
  {$ENDIF}
  if Betas <> '' then Inc(N);
  SetLength(Result, N);
  Result[0] := MakeHeader('x-api-key',         APIKey);
  Result[1] := MakeHeader('anthropic-version', '2023-06-01');
  N := 2;
  {$IFDEF PASCLAW_C2W}
  { Browser (container2wasm) deployment only: Anthropic returns the CORS
    headers the in-browser Fetch proxy needs only when the caller opts in via
    this header. Excluded from normal builds so the server-side wire is
    byte-identical to before. }
  Result[N] := MakeHeader('anthropic-dangerous-direct-browser-access', 'true');
  Inc(N);
  {$ENDIF}
  if Betas <> '' then Result[N] := MakeHeader('anthropic-beta', Betas);
end;

function TAnthropicProvider.Chat(const Messages: array of TMessage;
                                 const Tools:    array of TToolDefinition;
                                 const Model:    string;
                                 const Options:  TChatOptions): TLLMResponse;
var
  Body, NextBody, URL, UseModel, Betas, ModeKey: string;
  Resp: THTTPResult;
  Headers: TArray<THeaderPair>;
  RoundResp: TLLMResponse;
  Continuations, i: Integer;
  Mode, NextMode: TAnthropicThinkMode;
  SentThinking, Stepped, Remember, RememberAll: Boolean;
  ServerTools: TAnthropicServerTools;
begin
  (* A function's record result is not cleared for it, and the loop below
     ADDS each round's usage to Result.Usage: left as it came, the sum
     started from whatever the caller's memory held, and a refused call
     returned that memory as its usage. Start from an empty response. *)
  Result := Default(TLLMResponse);
  if Model <> '' then UseModel := Model else UseModel := FDefaultModel;
  URL  := FAPIBase + '/v1/messages';
  { A caller can force server tools off for one call (the reranker sets this so
    a rank-these-docs prompt never triggers provider-side web search / fetch). }
  if Options.DisableServerTools then
    ServerTools := NoAnthropicServerTools
  else
    ServerTools := FServerTools;
  ModeKey := FAPIBase + '|' + UseModel;
  Mode := KnownThinkMode(ModeKey);
  Body := BuildRequestEx(Messages, Tools, UseModel, Options, ServerTools,
                         Mode, Betas, SentThinking);
  Headers := AnthropicHeaders(FAPIKey, Betas);
  Stepped := False;
  RememberAll := True;

  Continuations := 0;
  while True do
  begin
    LogDebug('anthropic POST %s (model=%s, body=%d bytes, continuation=%d)',
             [URL, UseModel, Length(Body), Continuations]);
    { The longest wait for the reply (provider_timeout_seconds): a request
      that is not streamed gets no bytes until the whole answer is written,
      and a big one written by a model thinking hard takes minutes. }
    Resp := PostJSON(URL, Body, Headers, ProviderTimeoutSeconds);
    Result.StatusCode := Resp.StatusCode;

    (* A 400 that names what the thinking level added -- a model or an
       endpoint that does not take the header, the field, or a block
       handed back: ask again without that part, so the turn goes on. *)
    if (Resp.StatusCode = 400) and SentThinking and (Continuations = 0) and
       ThinkingRefusal(Resp.Body, Mode, Betas <> '', NextMode, Remember) then
    begin
      LogWarn('anthropic: 400 on the thinking request (%s) -- trying without',
              [Copy(Resp.Body, 1, 200)]);
      Mode := NextMode;
      Stepped := True;
      RememberAll := RememberAll and Remember;
      Body := BuildRequestEx(Messages, Tools, UseModel, Options, ServerTools,
                             Mode, Betas, SentThinking);
      Headers := AnthropicHeaders(FAPIKey, Betas);
      Continue;
    end;

    if (Resp.StatusCode < 200) or (Resp.StatusCode >= 300) then
    begin
      if Resp.Body <> '' then
        Result.Content := Format('anthropic error %d: %s', [Resp.StatusCode, Resp.Body])
      else
        Result.Content := Format('anthropic error: status=%d msg=%s', [Resp.StatusCode, Resp.ErrorMsg]);
      Result.FinishReason := 'error';
      Result.RetryAfterMs := RetryAfterHeaderMs(Resp.RespHeaders);
      Exit;
    end;

    if Stepped and RememberAll and (Continuations = 0) then
      NoteThinkMode(ModeKey, Mode);
    Stepped := False;

    Finalize(RoundResp);
    FillChar(RoundResp, SizeOf(RoundResp), 0);
    ParseResponse(Resp.Body, RoundResp);

    { Aggregate text across continuation rounds. Tool calls and usage
      come from the FINAL round (the only round that returns control
      to PasClaw); intermediate pause_turn rounds carry server-side
      activity only and have no client ToolCalls to surface. }
    if RoundResp.Content <> '' then
    begin
      if Result.Content <> '' then Result.Content := Result.Content + sLineBreak;
      Result.Content := Result.Content + RoundResp.Content;
    end;
    Result.FinishReason := RoundResp.FinishReason;
    Result.Model        := RoundResp.Model;
    { Thinking for a reader, across the rounds as the text is; the blocks
      to hand back are the last round's, and only a request made with a
      thinking level keeps them -- without one nothing is sent back. }
    if RoundResp.Thinking <> '' then
    begin
      if Result.Thinking <> '' then Result.Thinking := Result.Thinking + sLineBreak + sLineBreak;
      Result.Thinking := Result.Thinking + RoundResp.Thinking;
    end;
    if NormalizeThinkingLevel(Options.ThinkingLevel) <> '' then
      Result.ReasoningCarry := RoundResp.ReasoningCarry;
    Result.Usage.InputTokens        := Result.Usage.InputTokens        + RoundResp.Usage.InputTokens;
    Result.Usage.OutputTokens       := Result.Usage.OutputTokens       + RoundResp.Usage.OutputTokens;
    Result.Usage.CacheReadTokens    := Result.Usage.CacheReadTokens    + RoundResp.Usage.CacheReadTokens;
    Result.Usage.CacheCreatedTokens := Result.Usage.CacheCreatedTokens + RoundResp.Usage.CacheCreatedTokens;
    SetLength(Result.ToolCalls, Length(RoundResp.ToolCalls));
    for i := 0 to High(RoundResp.ToolCalls) do
      Result.ToolCalls[i] := RoundResp.ToolCalls[i];

    if RoundResp.FinishReason <> 'pause_turn' then Exit;

    if Continuations >= PAUSE_TURN_MAX_CONTINUATIONS then
    begin
      LogWarn('anthropic pause_turn cap (%d) reached; returning partial answer',
              [PAUSE_TURN_MAX_CONTINUATIONS]);
      Exit;
    end;

    NextBody := ContinuePausedTurn(Body, Resp.Body);
    if NextBody = '' then
    begin
      LogWarn('anthropic pause_turn: continuation body build failed; returning partial answer');
      Exit;
    end;
    Body := NextBody;
    Inc(Continuations);
  end;
end;

type
  { One content block of a streamed message, as it is put together. }
  TAnthBlock = class
    Kind: string;
    Start: string;        { the content_block as content_block_start sent it }
    Text: string;         { text_delta, or thinking_delta for a thinking block }
    PartialJson: string;  { input_json_delta fragments }
    Signature: string;    { signature_delta, for a thinking block }
    Citations: string;    { citations_delta citations, JSON objects joined by ',' }
  end;

  (* One streamed answer, put back together, every bit of state its own --
     no globals, so concurrent streams never meet. Content carries across
     pause_turn rounds the way Chat joins them; the rest is per round. *)
  TAnthropicStreamAcc = class
  private
    FBlocks: TList;
    function Block(Index: Integer): TAnthBlock;
    procedure Emit(const Text: string);
    procedure EmitThought(const Text: string);
    function InputOf(B: TAnthBlock): string;
  public
    OnChunk: TStreamCallback;
    Content: string;
    Thought: string;         { thinking across the rounds, as it streamed }
    Round: TLLMResponse;     { this round: model, stop reason, usage, tool calls }
    Failed, FailedType: string;
    Stopped: Boolean;        { this round's message_stop arrived }
    constructor Create;
    destructor Destroy; override;
    procedure NewRound;
    procedure OnEvent(const Event, Data: string);
    function ContentJSON: string;
    { This round's thinking and redacted_thinking blocks as the API sent
      them, tagged for TMessage.ReasoningCarry; '' when it had none. }
    function Carry: string;
  end;

constructor TAnthropicStreamAcc.Create;
begin
  inherited Create;
  FBlocks := TList.Create;
end;

destructor TAnthropicStreamAcc.Destroy;
begin
  NewRound;
  FBlocks.Free;
  inherited;
end;

procedure TAnthropicStreamAcc.NewRound;
var
  i: Integer;
begin
  for i := 0 to FBlocks.Count - 1 do TObject(FBlocks[i]).Free;
  FBlocks.Clear;
  Round := Default(TLLMResponse);
  Stopped := False;
end;

function TAnthropicStreamAcc.Block(Index: Integer): TAnthBlock;
begin
  if (Index >= 0) and (Index < FBlocks.Count) then
    Result := TAnthBlock(FBlocks[Index])
  else
    Result := nil;
end;

procedure TAnthropicStreamAcc.Emit(const Text: string);
var
  C: TStreamChunk;
begin
  if Text = '' then Exit;
  Content := Content + Text;
  if Assigned(OnChunk) then
  begin
    C := Default(TStreamChunk);
    C.Kind := 'text';
    C.Text := Text;
    OnChunk(C);
  end;
end;

{ Thinking as it streams: passed on as a "thinking" chunk, never added to
  the reply's text (Chat drops it there too). }
procedure TAnthropicStreamAcc.EmitThought(const Text: string);
var
  C: TStreamChunk;
begin
  if Text = '' then Exit;
  Thought := Thought + Text;
  if not Assigned(OnChunk) then Exit;
  C := Default(TStreamChunk);
  C.Kind := 'thinking';
  C.Text := Text;
  OnChunk(C);
end;

{ A tool block's input as Chat reports it: the object, re-serialised. }
function TAnthropicStreamAcc.InputOf(B: TAnthBlock): string;
var
  O, In_: TJsonObject;
begin
  Result := '{}';
  if Trim(B.PartialJson) <> '' then
  begin
    try
      O := TJsonObject.Parse(B.PartialJson);
    except
      O := nil;
    end;
    if O <> nil then
    try
      Result := O.ToJSON;
    finally
      O.Free;
    end;
    Exit;
  end;
  { No fragments: the input the block started with, if any. }
  try
    O := TJsonObject.Parse(B.Start);
  except
    O := nil;
  end;
  if O <> nil then
  try
    In_ := O.ChildObject('input');
    if In_ <> nil then
    try
      Result := In_.ToJSON;
    finally
      In_.Free;
    end;
  finally
    O.Free;
  end;
end;

procedure TAnthropicStreamAcc.OnEvent(const Event, Data: string);
var
  Root, Sub, Usage, D, Cit: TJsonObject;
  Kind, DeltaKind, T: string;
  B: TAnthBlock;
  Tc: TToolCall;
  Idx: Integer;
begin
  if Trim(Data) = '' then Exit;
  try
    Root := TJsonObject.Parse(Data);
  except
    Exit;   { a line we cannot read is skipped, not fatal }
  end;
  if Root = nil then Exit;
  try
    Kind := Root.GetStr('type', Event);

    if Kind = 'message_start' then
    begin
      Sub := Root.ChildObject('message');
      if Sub <> nil then
      try
        Round.Model := Sub.GetStr('model', Round.Model);
        Usage := Sub.ChildObject('usage');
        if Usage <> nil then
        try
          Round.Usage.InputTokens        := Usage.GetInt('input_tokens', 0);
          Round.Usage.OutputTokens       := Usage.GetInt('output_tokens', 0);
          Round.Usage.CacheReadTokens    := Usage.GetInt('cache_read_input_tokens', 0);
          Round.Usage.CacheCreatedTokens := Usage.GetInt('cache_creation_input_tokens', 0);
        finally
          Usage.Free;
        end;
      finally
        Sub.Free;
      end;
    end

    else if Kind = 'content_block_start' then
    begin
      Idx := Integer(Root.GetInt('index', FBlocks.Count));
      Sub := Root.ChildObject('content_block');
      if Sub <> nil then
      try
        B := TAnthBlock.Create;
        B.Kind := Sub.GetStr('type', '');
        B.Start := Sub.ToJSON;
        while FBlocks.Count < Idx do FBlocks.Add(TAnthBlock.Create);   { a gap: keep indexes }
        if Idx < FBlocks.Count then
        begin
          TObject(FBlocks[Idx]).Free;
          FBlocks[Idx] := B;
        end
        else
          FBlocks.Add(B);
        if B.Kind = 'text' then
        begin
          { Chat joins text blocks -- and pause_turn rounds -- with a line
            break; so does the stream, at the block's start. }
          if Content <> '' then Emit(sLineBreak);
          T := Sub.GetStr('text', '');
          B.Text := T;
          Emit(T);
        end
        else if B.Kind = 'thinking' then
        begin
          { A later thinking block is a new paragraph of it. }
          if Thought <> '' then EmitThought(sLineBreak + sLineBreak);
          T := Sub.GetStr('thinking', '');
          B.Text := T;
          B.Signature := Sub.GetStr('signature', '');
          EmitThought(T);
        end;
      finally
        Sub.Free;
      end;
    end

    else if Kind = 'content_block_delta' then
    begin
      B := Block(Integer(Root.GetInt('index', -1)));
      D := Root.ChildObject('delta');
      if (B <> nil) and (D <> nil) then
      begin
        DeltaKind := D.GetStr('type', '');
        if DeltaKind = 'text_delta' then
        begin
          T := D.GetStr('text', '');
          B.Text := B.Text + T;
          Emit(T);
        end
        else if DeltaKind = 'input_json_delta' then
          B.PartialJson := B.PartialJson + D.GetStr('partial_json', '')
        else if DeltaKind = 'thinking_delta' then
        begin
          { Kept for a continuation, and passed on as thinking -- not as
            reply text, which Chat leaves it out of. }
          T := D.GetStr('thinking', '');
          B.Text := B.Text + T;
          EmitThought(T);
        end
        else if DeltaKind = 'signature_delta' then
          B.Signature := B.Signature + D.GetStr('signature', '')
        else if DeltaKind = 'citations_delta' then
        begin
          Cit := D.ChildObject('citation');
          if Cit <> nil then
          try
            if B.Citations <> '' then B.Citations := B.Citations + ',';
            B.Citations := B.Citations + Cit.ToJSON;
          finally
            Cit.Free;
          end;
        end;
      end;
      D.Free;
    end

    else if Kind = 'content_block_stop' then
    begin
      B := Block(Integer(Root.GetInt('index', -1)));
      if (B <> nil) and (B.Kind = 'tool_use') then
      begin
        Sub := TJsonObject.Parse(B.Start);
        try
          Tc := Default(TToolCall);
          Tc.Id := Sub.GetStr('id', '');
          Tc.Kind := 'function';
          Tc.Func.Name := Sub.GetStr('name', '');
          Tc.Func.Arguments := InputOf(B);
        finally
          Sub.Free;
        end;
        SetLength(Round.ToolCalls, Length(Round.ToolCalls) + 1);
        Round.ToolCalls[High(Round.ToolCalls)] := Tc;
      end;
    end

    else if Kind = 'message_delta' then
    begin
      D := Root.ChildObject('delta');
      if D <> nil then
      try
        Round.FinishReason := D.GetStr('stop_reason', Round.FinishReason);
      finally
        D.Free;
      end;
      Usage := Root.ChildObject('usage');
      if Usage <> nil then
      try
        { Cumulative; newer API versions repeat the input counts here. }
        Round.Usage.OutputTokens := Usage.GetInt('output_tokens', Round.Usage.OutputTokens);
        if Usage.GetInt('input_tokens', 0) > 0 then
          Round.Usage.InputTokens := Usage.GetInt('input_tokens', 0);
        if Usage.GetInt('cache_read_input_tokens', 0) > 0 then
          Round.Usage.CacheReadTokens := Usage.GetInt('cache_read_input_tokens', 0);
        if Usage.GetInt('cache_creation_input_tokens', 0) > 0 then
          Round.Usage.CacheCreatedTokens := Usage.GetInt('cache_creation_input_tokens', 0);
      finally
        Usage.Free;
      end;
    end

    else if Kind = 'error' then
    begin
      Sub := Root.ChildObject('error');
      if Sub <> nil then
      try
        Failed := Sub.GetStr('message', Data);
        FailedType := Sub.GetStr('type', '');
      finally
        Sub.Free;
      end
      else
        Failed := Data;
    end

    else if Kind = 'message_stop' then
      Stopped := True;
    { ping carries nothing to keep. }
  finally
    Root.Free;
  end;
end;

{ The round's content array, block by block as Anthropic sent it, for the
  assistant turn a pause_turn continuation re-sends. }
function TAnthropicStreamAcc.ContentJSON: string;
var
  i: Integer;
  B: TAnthBlock;
  O: TJsonObject;
begin
  Result := '';
  for i := 0 to FBlocks.Count - 1 do
  begin
    B := TAnthBlock(FBlocks[i]);
    if B.Start = '' then Continue;
    try
      O := TJsonObject.Parse(B.Start);
    except
      Continue;
    end;
    if O = nil then Continue;
    try
      if B.Kind = 'text' then
      begin
        O.PutStr('text', B.Text);
        if B.Citations <> '' then O.PutRaw('citations', '[' + B.Citations + ']');
      end
      else if (B.Kind = 'tool_use') or (B.Kind = 'server_tool_use') or
              (B.Kind = 'mcp_tool_use') then
        O.PutRaw('input', InputOf(B))
      else if B.Kind = 'thinking' then
      begin
        O.PutStr('thinking', B.Text);
        O.PutStr('signature', B.Signature);
      end;
      if Result <> '' then Result := Result + ',';
      Result := Result + O.ToJSON;
    finally
      O.Free;
    end;
  end;
  Result := '[' + Result + ']';
end;

function TAnthropicStreamAcc.Carry: string;
var
  i: Integer;
  B: TAnthBlock;
  O: TJsonObject;
begin
  Result := '';
  for i := 0 to FBlocks.Count - 1 do
  begin
    B := TAnthBlock(FBlocks[i]);
    if (B.Start = '') or ((B.Kind <> 'thinking') and (B.Kind <> 'redacted_thinking')) then
      Continue;
    try
      O := TJsonObject.Parse(B.Start);
    except
      Continue;
    end;
    if O = nil then Continue;
    try
      if B.Kind = 'thinking' then
      begin
        O.PutStr('thinking', B.Text);
        O.PutStr('signature', B.Signature);
      end;
      if Result <> '' then Result := Result + ',';
      Result := Result + O.ToJSON;
    finally
      O.Free;
    end;
  end;
  if Result <> '' then Result := AnthropicCarryTag + ':[' + Result + ']';
end;

function ParseAnthropicStream(const SSE: string; OnChunk: TStreamCallback;
                              out Failed, ContentJSON: string): TLLMResponse;
var
  Acc: TAnthropicStreamAcc;
  P: TSSEParseStream;
  B: TBytes;
begin
  Acc := TAnthropicStreamAcc.Create;
  P := TSSEParseStream.Create(Acc.OnEvent);
  try
    Acc.OnChunk := OnChunk;
    Acc.NewRound;
    {$IFDEF FPC}
    SetLength(B, Length(SSE));
    if Length(SSE) > 0 then Move(SSE[1], B[0], Length(SSE));
    {$ELSE}
    B := TEncoding.UTF8.GetBytes(SSE);
    {$ENDIF}
    if Length(B) > 0 then P.Write(B[0], Length(B));
    P.Finish;
    Result := Acc.Round;
    Result.Content := Acc.Content;
    Result.Thinking := Acc.Thought;
    Result.ReasoningCarry := Acc.Carry;
    Failed := Acc.Failed;
    ContentJSON := Acc.ContentJSON;
  finally
    P.Free;
    Acc.Free;
  end;
end;

function TAnthropicProvider.ChatStream(const Messages: array of TMessage;
                                       const Tools:    array of TToolDefinition;
                                       const Model:    string;
                                       const Options:  TChatOptions;
                                       OnChunk: TStreamCallback): TLLMResponse;
var
  Body, NextBody, URL, UseModel, ErrMsg, Raw, Betas, ModeKey: string;
  Headers: TArray<THeaderPair>;
  Opts: TChatOptions;
  Status, Events, Continuations, i: Integer;
  Acc: TAnthropicStreamAcc;
  Plain: TLLMResponse;
  C: TStreamChunk;
  Mode, NextMode: TAnthropicThinkMode;
  SentThinking, Stepped, Remember, RememberAll: Boolean;
  ServerTools: TAnthropicServerTools;

  { The same request Chat sends, streamed; '' when it cannot be made. }
  function StreamBody: string;
  var
    Root: TJsonObject;
  begin
    Result := BuildRequestEx(Messages, Tools, UseModel, Opts, ServerTools,
                             Mode, Betas, SentThinking);
    Root := TJsonObject.Parse(Result);
    if Root = nil then Exit('');
    try
      Root.PutBool('stream', True);
      Result := Root.ToJSON;
    finally
      Root.Free;
    end;
  end;

begin
  if Model <> '' then UseModel := Model else UseModel := FDefaultModel;
  URL := FAPIBase + '/v1/messages';

  Opts := Options;
  Opts.Stream := True;
  if Opts.DisableServerTools then
    ServerTools := NoAnthropicServerTools
  else
    ServerTools := FServerTools;
  ModeKey := FAPIBase + '|' + UseModel;
  Mode := KnownThinkMode(ModeKey);
  Body := StreamBody;
  if Body = '' then
  begin
    Result := Chat(Messages, Tools, UseModel, Options);
    Exit;
  end;
  Headers := AnthropicHeaders(FAPIKey, Betas);
  Stepped := False;
  RememberAll := True;

  Result := Default(TLLMResponse);
  Acc := TAnthropicStreamAcc.Create;
  try
    Acc.OnChunk := OnChunk;
    Continuations := 0;
    while True do
    begin
      Acc.NewRound;
      LogDebug('anthropic SSE POST %s (model=%s, body=%d bytes, continuation=%d)',
               [URL, UseModel, Length(Body), Continuations]);
      { provider_timeout_seconds bounds each wait for the next bytes; a
        stream that is being written never waits that long between them. }
      PostSSE(URL, Body, Headers, ProviderTimeoutSeconds, Acc.OnEvent, Status,
              ErrMsg, Raw, Events);
      Result.StatusCode := Status;

      { As Chat: a 400 that names what the thinking level added is asked
        again without that part. }
      if (Status = 400) and SentThinking and (Continuations = 0) and
         ThinkingRefusal(ErrMsg + Raw, Mode, Betas <> '', NextMode, Remember) then
      begin
        LogWarn('anthropic: 400 on the thinking request (%s) -- trying without',
                [Copy(ErrMsg + Raw, 1, 200)]);
        Mode := NextMode;
        RememberAll := RememberAll and Remember;
        NextBody := StreamBody;
        if NextBody <> '' then
        begin
          Stepped := True;
          Body := NextBody;
          Headers := AnthropicHeaders(FAPIKey, Betas);
          Continue;
        end;
      end;

      if (Status < 200) or (Status >= 300) then
      begin
        if ErrMsg <> '' then
          Result.Content := Format('anthropic error %d: %s', [Status, ErrMsg])
        else if Raw <> '' then
          Result.Content := Format('anthropic error %d: %s', [Status, Raw])
        else
          Result.Content := Format('anthropic error: status=%d', [Status]);
        Result.FinishReason := 'error';
        SetLength(Result.ToolCalls, 0);
        Break;
      end;

      if Stepped and RememberAll and (Continuations = 0) then
        NoteThinkMode(ModeKey, Mode);
      Stepped := False;

      if (Acc.Failed = '') and (Events > 0) and not Acc.Stopped then
      begin
        { The stream ended before its message_stop: the connection broke,
          or stalled past the wait, in the middle of the answer (a body cut
          short can end without an error from the transport). What arrived
          is not the answer. No status -- the loop asks again, as for any
          transport failure. }
        if ErrMsg = '' then ErrMsg := 'the connection closed before message_stop';
        Result.StatusCode := -1;
        Result.Content := 'anthropic stream broke off: ' + ErrMsg;
        Result.FinishReason := 'error';
        SetLength(Result.ToolCalls, 0);
        Break;
      end;

      if Acc.Failed <> '' then
      begin
        { An error event inside a 200 stream (overloaded, api_error): the
          turn failed, whatever arrived before it. overloaded_error is
          Anthropic's 529, which the loop retries like any 5xx. }
        if Acc.FailedType = 'overloaded_error' then Result.StatusCode := 529
        else Result.StatusCode := 500;
        Result.Content := 'anthropic stream error: ' + Acc.Failed;
        Result.FinishReason := 'error';
        SetLength(Result.ToolCalls, 0);
        Break;
      end;

      if (Events = 0) and (Trim(Raw) <> '') then
      begin
        { No events: something between us and the API answered with one
          JSON body. Read it as Chat would, and pass its text on whole. }
        Plain := Default(TLLMResponse);
        ParseResponse(Raw, Plain);
        Acc.Round := Plain;
        if Plain.Thinking <> '' then
        begin
          if Acc.Thought <> '' then Acc.Thought := Acc.Thought + sLineBreak + sLineBreak;
          Acc.Thought := Acc.Thought + Plain.Thinking;
        end;
        if Plain.Content <> '' then
        begin
          if Acc.Content <> '' then
          begin
            C := Default(TStreamChunk);
            C.Kind := 'text';
            C.Text := sLineBreak;
            Acc.Content := Acc.Content + sLineBreak;
            if Assigned(OnChunk) then OnChunk(C);
          end;
          Acc.Content := Acc.Content + Plain.Content;
          if Assigned(OnChunk) then
          begin
            C := Default(TStreamChunk);
            C.Kind := 'text';
            C.Text := Plain.Content;
            OnChunk(C);
          end;
        end;
      end;

      { As Chat: text across every round, usage summed, the stop reason,
        model and tool calls of the last round. }
      Result.Content := Acc.Content;
      Result.Thinking := Acc.Thought;
      { the blocks to hand back: only for a request made with a level }
      Result.ReasoningCarry := '';
      if NormalizeThinkingLevel(Options.ThinkingLevel) <> '' then
      begin
        if (Events = 0) and (Trim(Raw) <> '') then
          Result.ReasoningCarry := Plain.ReasoningCarry
        else
          Result.ReasoningCarry := Acc.Carry;
      end;
      Result.FinishReason := Acc.Round.FinishReason;
      Result.Model := Acc.Round.Model;
      Inc(Result.Usage.InputTokens,        Acc.Round.Usage.InputTokens);
      Inc(Result.Usage.OutputTokens,       Acc.Round.Usage.OutputTokens);
      Inc(Result.Usage.CacheReadTokens,    Acc.Round.Usage.CacheReadTokens);
      Inc(Result.Usage.CacheCreatedTokens, Acc.Round.Usage.CacheCreatedTokens);
      SetLength(Result.ToolCalls, Length(Acc.Round.ToolCalls));
      for i := 0 to High(Acc.Round.ToolCalls) do
        Result.ToolCalls[i] := Acc.Round.ToolCalls[i];

      if Acc.Round.FinishReason <> 'pause_turn' then Break;
      if Continuations >= PAUSE_TURN_MAX_CONTINUATIONS then
      begin
        LogWarn('anthropic pause_turn cap (%d) reached; returning partial answer',
                [PAUSE_TURN_MAX_CONTINUATIONS]);
        Break;
      end;
      { Resume the server-side loop: the round's content, block for block,
        as the next assistant turn -- what Chat sends from the JSON body. }
      if (Events = 0) and (Trim(Raw) <> '') then
        NextBody := ContinuePausedTurn(Body, Raw)
      else
        NextBody := AppendAssistantContent(Body, Acc.ContentJSON);
      if NextBody = '' then
      begin
        LogWarn('anthropic pause_turn: continuation body build failed; returning partial answer');
        Break;
      end;
      Body := NextBody;
      Inc(Continuations);
    end;
  finally
    Acc.Free;
  end;
  if Assigned(OnChunk) then
  begin
    C := Default(TStreamChunk);
    C.Kind := 'done';
    OnChunk(C);
  end;
end;

initialization
  GThinkLock := TCriticalSection.Create;
  GThinkModes := TStringList.Create;

finalization
  GThinkModes.Free;
  GThinkLock.Free;

end.
