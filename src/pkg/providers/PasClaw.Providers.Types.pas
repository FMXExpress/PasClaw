{
  PasClaw.Providers.Types - protocol type records shared by every LLM provider.
  Mirrors pkg/providers/protocoltypes in picoclaw.
}
unit PasClaw.Providers.Types;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

type
  { Role for a chat message. }
  TMsgRole = (mrSystem, mrUser, mrAssistant, mrTool);

  { One function-call requested by the model. }
  TFunctionCall = record
    Name:      string;
    Arguments: string;   { raw JSON }
  end;

  TToolCall = record
    Id:       string;
    Kind:     string;    { "function" for now }
    Func:     TFunctionCall;
    { Opaque provider-specific blob the assistant must echo back
      when sending the matching function/tool result. Currently used
      only by Gemini 3+ (the `thoughtSignature` on functionCall
      parts) -- Gemini 3 rejects the follow-up request with a 400
      "Function call is missing a thought_signature" if it's
      dropped. Empty for other providers and for Gemini 2.x. }
    ProviderSignature: string;
  end;

  (* A picture a person attached to a user message (an image part sent to
     /v1/chat/completions or /v1/responses). The bytes are NOT here: they
     are in Path, a file PasClaw saved in its own chat-images directory
     (PasClaw.Providers.MessageImage), so a session file keeps a short
     reference, never megabytes of base64. A provider reads the file when
     it builds a request, and only from that directory. *)
  TMessageImage = record
    Mime: string;   { image/png, image/jpeg, image/gif or image/webp }
    Path: string;   { the saved file }
  end;
  TMessageImageArray = array of TMessageImage;

  { A chat message. The Content field holds plain text; ToolCalls and
    ToolCallId are non-empty for assistant tool-call responses and tool-result
    inputs respectively. }
  TMessage = record
    Role:       TMsgRole;
    Content:    string;
    Name:       string;
    ToolCallId: string;
    ToolCalls:  array of TToolCall;
    (* What the model thought in the round that produced this assistant
       message, for a reader: shown in the chat before the round's tool
       cards, kept with the transcript, capped (CapThinking). It is never
       sent to a model, spoken or copied as the reply. '' when the model
       returned none. *)
    Thinking:   string;
    (* The round's reasoning as the provider wants it back, opaque to
       everyone else: "<provider>:" and then that provider's own blob.
       Anthropic's is the JSON array of the thinking and redacted_thinking
       blocks, signatures included, that came before the tool calls; its
       API wants them back unchanged with the tool results. A provider
       sends back only a blob it wrote (ReasoningCarryFor). Gemini's
       thoughtSignature stays on the tool call (ProviderSignature). *)
    ReasoningCarry: string;
    (* Pictures attached to a user message, oldest first; empty for every
       other message and in every session written before they existed. *)
    Images:     TMessageImageArray;
    (* The turn clock this user message went out with, without the
       "[current date/time: ...]" wrapper; '' for every other message and
       in every session written before it existed. Recorded once, the
       first time the message is sent (StampTurnClock), and sent with it
       on every later request, so a message that has been sent never
       changes: the request history is append-only across turns and a
       provider's prefix cache keeps matching. Not part of Content, so
       the transcript a person reads shows no stamp. *)
    Clock:      string;
  end;

  { A tool exposed to the model (OpenAI-compatible function shape; Anthropic
    translates this at the edge). }
  TToolDefinition = record
    Name:        string;
    Description: string;
    Schema:      string;   { JSON schema for parameters }
  end;

  TToolDefinitionArray = array of TToolDefinition;
  TMessageArray        = array of TMessage;
  TToolCallArray       = array of TToolCall;

  TUsageInfo = record
    InputTokens:        Integer;
    OutputTokens:       Integer;
    CacheReadTokens:    Integer;
    CacheCreatedTokens: Integer;
  end;

  TLLMResponse = record
    Content:    string;
    ToolCalls:  array of TToolCall;
    FinishReason: string;
    Usage:      TUsageInfo;
    Model:      string;
    { HTTP status code from the upstream provider. 0 means "not set"
      (older providers that haven't been updated to populate it).
      Used by the tool loop's provider-fallback logic to detect
      retryable errors (429 / 5xx) and walk the configured fallback
      chain. Successful responses set StatusCode := 200; non-HTTP
      errors (DNS, TLS, socket) set StatusCode := -1. }
    StatusCode: Integer;
    { How long the provider asked the caller to wait before trying again,
      in milliseconds: a Retry-After header, or Gemini's RetryInfo. 0 when
      it named none. The tool loop's same-provider retry waits at least
      this long, and doesn't retry at all when it is longer than
      provider_retry_max_wait_ms -- a daily quota asks for hours. }
    RetryAfterMs: Integer;
    { The thinking this response carried, as text for a reader (a stream
      passes it on as "thinking" chunks too). Not part of Content. }
    Thinking:     string;
    { See TMessage.ReasoningCarry: what the next request must hand back. }
    ReasoningCarry: string;
  end;

  TStreamChunk = record
    Kind:     string;     { "text" | "thinking" | "tool_call" | "usage" | "done";
                            "thinking" is the model's reasoning as it streams --
                            not part of the reply, never in Content }
    Text:     string;
    ToolCall: TToolCall;
    Usage:    TUsageInfo;
  end;

  { Generic chat options handed to a provider. Anything provider-specific is
    JSON-encoded into the Extra field rather than baking another type alias. }
  TChatOptions = record
    Temperature:   Double;
    MaxTokens:     Integer;
    Stream:        Boolean;
    SystemPrompt:  string;
    ThinkingLevel: string;   { How hard the model should think:
                                 ""       -- send nothing: the provider's own
                                             default, as before the setting
                                 "off"    -- turned off where the provider
                                             and model allow it
                                 "low" / "medium" / "high"
                               Each provider maps it to its own parameters
                               and sends nothing for a model it does not
                               know. Config's "default" is "" here
                               (NormalizeThinkingLevel). }
    ToolChoice:    string;   { Tool-selection control. Recognised values:
                                 ""         -- do not emit; provider default
                                               (typically "auto" with tools)
                                 "auto"     -- model decides
                                 "none"     -- must not call a tool
                                 "required" -- must call some tool
                                 <tool name> -- force that specific tool.
                               Any non-empty value that isn't one of the three
                               keywords is treated as a tool/function NAME to
                               force; each provider emits its native object
                               shape (OpenAI type=function with function.name,
                               Anthropic type=tool with name). Gemini sends
                               "none" (function_calling_config mode NONE)
                               and ignores the rest. }
    (* Prompt caching. When CacheEnabled, the Anthropic builder tags
       the system prompt and the trailing tools-array entry with an
       ephemeral cache_control breakpoint; the OpenAI builder emits
       prompt_cache_key so the back-end keys its automatic cache on
       a stable session id. Defaults: enabled, default TTL, empty
       key (no key = no OpenAI cache anchor, falls back to automatic
       prefix matching). CacheTTL accepts "" / "5m" / "1h" -- "1h"
       passes through as the Anthropic extended-TTL hint; other
       values are emitted verbatim. CacheKey should be stable across
       turns of the same conversation (e.g. the session id) so the
       cache prefix lines up. *)
    CacheEnabled:  Boolean;
    CacheTTL:      string;
    CacheKey:      string;
    (* Suppress provider-side "server tools" (e.g. Gemini google_search
       grounding) for THIS call, regardless of the provider's configured
       defaults. Set by callers whose task must not trigger web grounding --
       notably the LLM reranker, where grounding makes Gemini return empty
       text (parts:[{text:""}] + groundingMetadata) for a rank-these-passages
       prompt. Off by default; providers without server tools ignore it. *)
    DisableServerTools: Boolean;
    (* What this one call should tell the model and no later call will:
       the turn's clock, the progress ledger, the turn's working state and
       the working directory's current listing. Only a provider that says
       it takes it (ICallNote) is given it, and it puts it AFTER the cached
       prefix of the request -- the Anthropic builder as a last text block
       of the last user message, past the last cache breakpoint -- so the
       system prompt and the history stay byte-identical from call to call
       and from turn to turn. Every other provider is called as before,
       with these in the system prompt and the history (the tool loop
       decides; see PasClaw.Tools.ToolLoop). *)
    CallNote:      string;
    Extra:         string;   { provider-specific JSON object }
    (* What kind of call this is: '' for an ordinary one, 'suggestion' for
       the gateway's guess at the user's next message (POST /v1/suggest,
       PasClaw.Agent.Suggest). Only the relay reads it: it marks the
       envelope ("kind" in its options), hands such a request out only when
       no ordinary one is waiting for the same worker, waits for it at most
       20 s and drops it when a new turn starts on OwnerSession. Every other
       provider ignores both fields. *)
    Kind:          string;
    OwnerSession:  string;
  end;

const
  { Output-token floor for providers that REQUIRE max_tokens (Anthropic)
    or where omitting it is unsafe (OpenAI-compatible backends -- DeepSeek,
    MiniMax, some local servers -- default to a SMALL completion budget
    when the field is absent). Used to substitute a value when a caller
    leaves TChatOptions.MaxTokens at 0 ("provider default"). 8192 is the
    long-standing pasclaw/picoclaw/nanobot value, so this preserves the
    exact prior behaviour for those providers. Providers whose own default
    is already generous (Gemini) omit the field entirely instead. }
  DefaultOutputTokenFloor = 8192;

  { The most thinking text kept per round (TMessage.Thinking). }
  MaxStoredThinkingChars = 12 * 1024;
  ThinkingTruncatedMark  = ' [thinking truncated]';
  (* Headers of the system prompt's parts that change from turn to turn,
     as their makers write them, so the tool loop can move them out of the
     cached prefix for a provider that takes a call note (ICallNote):
     PasClaw.Session.Store.FormatWorkingStateBlock's header and the line of
     PasClaw.Agent.Prompt.BuildWorkspaceSection that lists the working
     directory. *)
  WorkingStateHeader     = '## Working state from prior turns';
  WorkspaceListingLabel  = 'Top-level entries: ';
  DefaultProviderTimeoutSeconds = 600;
  MinProviderTimeoutSeconds     = 30;

(* A thinking level as TChatOptions carries it: "off", "low", "medium" or
   "high", lower case; "" for "default", an empty value, or anything else. *)
function NormalizeThinkingLevel(const S: string): string;
{ The same as config.json spells it: "default" for "". }
function ThinkingLevelName(const Level: string): string;
{ S is one of the five values config.json's "thinking" takes. }
function IsThinkingLevelName(const S: string): Boolean;
(* The thinking level the running process is configured with (config.json's
   "thinking"): what a main agent loop and its subagents start from. Set
   when the config loads and when the gateway saves a new one, read where a
   loop's options are made. Background work (compaction, pruning, the
   advisor, distilling, routing) does not read it. *)
procedure SetConfiguredThinkingLevel(const Level: string);
function ConfiguredThinkingLevel: string;
(* The longest a provider request waits for the next bytes of its answer,
   in seconds (config.json's "provider_timeout_seconds", default
   DefaultProviderTimeoutSeconds). A request that is not streamed gets
   nothing until the whole answer is written, so this is how long a big
   answer may take; a streamed one never waits that long between pieces.
   Values under MinProviderTimeoutSeconds are raised to it; 0 restores the
   default. Set when the config loads. *)
procedure SetProviderTimeoutSeconds(Seconds: Integer);
function ProviderTimeoutSeconds: Integer;
{ S cut to MaxStoredThinkingChars, with ThinkingTruncatedMark when cut. }
function CapThinking(const S: string): string;
(* Blob without its "<provider>:" tag when Provider wrote it, else ''. *)
function ReasoningCarryFor(const Provider, Blob: string): string;

function MsgRoleToString(R: TMsgRole): string;
function MsgRoleFromString(const S: string): TMsgRole;
function DefaultChatOptions: TChatOptions;
function MakeMessage(Role: TMsgRole; const Content: string): TMessage;

implementation

var
  { 0 default, 1 off, 2 low, 3 medium, 4 high: an integer, so a read on one
    thread and a write on another never meet half way. }
  GThinkingLevel: Integer = 0;

const
  ThinkingLevels: array[0..4] of string = ('', 'off', 'low', 'medium', 'high');

var
  GProviderTimeoutSec: Integer = DefaultProviderTimeoutSeconds;

procedure SetProviderTimeoutSeconds(Seconds: Integer);
begin
  if Seconds <= 0 then Seconds := DefaultProviderTimeoutSeconds
  else if Seconds < MinProviderTimeoutSeconds then Seconds := MinProviderTimeoutSeconds;
  GProviderTimeoutSec := Seconds;
end;

function ProviderTimeoutSeconds: Integer;
begin
  Result := GProviderTimeoutSec;
end;

function NormalizeThinkingLevel(const S: string): string;
var
  L: string;
  i: Integer;
begin
  L := LowerCase(Trim(S));
  for i := 1 to High(ThinkingLevels) do
    if L = ThinkingLevels[i] then Exit(L);
  Result := '';
end;

function ThinkingLevelName(const Level: string): string;
begin
  Result := NormalizeThinkingLevel(Level);
  if Result = '' then Result := 'default';
end;

function IsThinkingLevelName(const S: string): Boolean;
var
  L: string;
begin
  L := LowerCase(Trim(S));
  Result := (L = 'default') or (NormalizeThinkingLevel(L) <> '');
end;

procedure SetConfiguredThinkingLevel(const Level: string);
var
  L: string;
  i, N: Integer;
begin
  L := NormalizeThinkingLevel(Level);
  N := 0;
  for i := 1 to High(ThinkingLevels) do
    if L = ThinkingLevels[i] then N := i;
  GThinkingLevel := N;
end;

function ConfiguredThinkingLevel: string;
var
  N: Integer;
begin
  N := GThinkingLevel;
  if (N < 0) or (N > High(ThinkingLevels)) then N := 0;
  Result := ThinkingLevels[N];
end;

function CapThinking(const S: string): string;
begin
  if Length(S) <= MaxStoredThinkingChars then Exit(S);
  Result := Copy(S, 1, MaxStoredThinkingChars) + ThinkingTruncatedMark;
end;

function ReasoningCarryFor(const Provider, Blob: string): string;
var
  Tag: string;
begin
  Result := '';
  Tag := Provider + ':';
  if (Provider <> '') and (Length(Blob) > Length(Tag)) and
     (Copy(Blob, 1, Length(Tag)) = Tag) then
    Result := Copy(Blob, Length(Tag) + 1, MaxInt);
end;

function MsgRoleToString(R: TMsgRole): string;
begin
  case R of
    mrSystem:    Result := 'system';
    mrUser:      Result := 'user';
    mrAssistant: Result := 'assistant';
    mrTool:      Result := 'tool';
  else
    Result := 'user';
  end;
end;

function MsgRoleFromString(const S: string): TMsgRole;
begin
  if      S = 'system'    then Result := mrSystem
  else if S = 'assistant' then Result := mrAssistant
  else if S = 'tool'      then Result := mrTool
  else                         Result := mrUser;
end;

function DefaultChatOptions: TChatOptions;
begin
  { Temperature defaults to 0 ("not set"). The Anthropic and OpenAI
    request builders only emit the `temperature` field when this is
    > 0, so a caller that never picks a value lets the provider use
    its server-side default. This avoids hitting Anthropic's
    "`temperature` is deprecated for this model" 400 on the newer
    Claude models, which reject the field outright. }
  Result.Temperature   := 0;
  { 0 = "let the provider decide" (mirrors how Temperature=0 above means
    "unset"). A hard 8192 default here was SENT to the provider as the
    output ceiling on every call -- and since Gemini/OpenAI cap generation
    at whatever max_tokens they receive, a model asked to emit a whole
    source file would truncate mid-write at 8192 (observed live: Gemini
    3.5 Flash narrating a game, hitting finish=length / MALFORMED_FUNCTION_
    CALL, and producing nothing on disk). With 0, the request builders
    omit max_tokens for providers whose own default is generous (Gemini),
    so the model gets its full output budget; providers that require the
    field or default low (Anthropic; OpenAI-compatible backends) substitute
    DefaultOutputTokenFloor, preserving the prior 8192 behaviour. Callers
    still override per-call via --max-tokens or the gateway's max_tokens
    request field. See PR #41 for the original 4096->8192 fs_write fallout. }
  Result.MaxTokens     := 0;
  Result.Stream        := False;
  Result.SystemPrompt  := '';
  Result.ThinkingLevel := '';
  Result.ToolChoice    := '';
  { Prompt caching on by default -- Anthropic and OpenAI both no-op
    silently when the prefix is too short to be worth caching, so
    flipping this on costs nothing for short prompts and saves ~10x
    on long ones. Disable per-call via TPromptCacheConfig.Enabled
    (config.json) when you want to A/B without it. }
  Result.CacheEnabled  := True;
  Result.CacheTTL      := '';
  Result.CacheKey      := '';
  Result.Extra         := '';
  Result.CallNote      := '';
  Result.Kind          := '';
  Result.OwnerSession  := '';
  { Explicit, because a function Result is NOT zero-initialised in Pascal.
    Left unset this read stack garbage, so provider grounding was enabled or
    suppressed at random per call -- observed on the wire as a plain agent
    turn emitting disable_server_tools=true with no caller having set it.
    A privacy-relevant flag must never be luck. }
  Result.DisableServerTools := False;
end;

function MakeMessage(Role: TMsgRole; const Content: string): TMessage;
begin
  Result.Role       := Role;
  Result.Content    := Content;
  Result.Name       := '';
  Result.ToolCallId := '';
  SetLength(Result.ToolCalls, 0);
  Result.Thinking   := '';
  Result.ReasoningCarry := '';
  SetLength(Result.Images, 0);
end;

end.
