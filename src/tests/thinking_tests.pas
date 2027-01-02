program thinking_tests;
(*
  Pins the thinking level (config.json "thinking"), below the gateway:

    - the default level sends, byte for byte, what was sent before the
      setting existed: every provider's request body for a fixed tool-using
      conversation, compared with thinking_default_golden.txt (printed by
      the same include compiled against main: scripts/gen-thinking-golden.sh)
      -- also with thinking text and reasoning blobs sitting on the messages;
    - Anthropic: which models take a budget, which adaptive thinking, which
      nothing; each level's parameters; max_tokens above the budget and no
      temperature beside thinking; the beta headers; "off"; a forced tool
      call; the round's thinking blocks handed back unmodified with the
      tool results (signature, redacted block), only for the turn in
      progress, only a blob this provider wrote; a tool round whose blocks
      are gone (history rewritten) goes without thinking rather than as a
      turn the API refuses; the step-down modes after a 400;
    - OpenAI-compatible: reasoning_effort for the models known to take it
      and nothing for the rest; "off"; the refusal that is retried without;
      reasoning_content read as thinking, streamed or not;
    - Gemini: thinkingBudget or thinkingLevel by model generation, with
      includeThoughts; thoughtSignature still on the functionCall; thought
      parts read as thinking, not as the answer; thoughts counted as output;
    - the relay envelope: the level and the reasoning blob go through;
    - the session store: thinking kept on its message; the reasoning blob
      kept only for the turn in progress;
    - the config key: its five values, the default left out of the file;
    - ModelThinkingSupport, what GET /v1/models reports per model: yes or
      no from each provider's own table, unknown for a relay or an entry
      that does not resolve;
    - the tool loop: each round's thinking delivered (streamed in pieces, or
      once after a round that was not streamed), kept on the round's
      message and in FinalThinking, capped, never in the content; the
      provider's reasoning blob kept with the tool round.

  thinking_e2e.py drives the real gateway over HTTP with stand-in models.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes,
  PasClaw.JSON,
  PasClaw.Config,
  PasClaw.Providers.Types,
  PasClaw.Providers.Intf,
  PasClaw.Providers.Anthropic,
  PasClaw.Providers.OpenAI,
  PasClaw.Providers.Gemini,
  PasClaw.Providers.Relay,
  PasClaw.Providers.Factory,
  PasClaw.Session.Store,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.ToolLoop;

{$I thinking_default_bodies.inc}

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Halt(1);
end;

procedure AssertTrue(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

procedure AssertEq(const Got, Want, Msg: string);
var
  D: Integer;
begin
  if Got = Want then Exit;
  if Length(Got) + Length(Want) < 600 then
    Fail_(Msg + ' (expected "' + Want + '" got "' + Got + '")');
  D := 1;
  while (D <= Length(Got)) and (D <= Length(Want)) and (Got[D] = Want[D]) do Inc(D);
  Fail_(Msg + ' (they part at byte ' + IntToStr(D) + ': expected "...' + Copy(Want, D - 80, 200) +
        '" got "...' + Copy(Got, D - 80, 200) + '")');
end;

procedure AssertHas(const Hay, Needle, Msg: string);
begin
  if Pos(Needle, Hay) = 0 then Fail_(Msg + ' (no "' + Needle + '" in "' + Copy(Hay, 1, 600) + '")');
end;

procedure AssertHasNot(const Hay, Needle, Msg: string);
begin
  if Pos(Needle, Hay) > 0 then Fail_(Msg + ' ("' + Needle + '" found)');
end;

function ReadText(const Path: string): string;
var
  F: TFileStream;
  B: TBytes;
begin
  F := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
  try
    SetLength(B, F.Size);
    if F.Size > 0 then F.ReadBuffer(B[0], F.Size);
  finally
    F.Free;
  end;
  SetString(Result, PAnsiChar(B), Length(B));
end;

{ S with every blank dropped, so a check does not depend on the JSON
  writer's spacing. }
function Squeeze(const S: string): string;
begin
  Result := StringReplace(S, ' ', '', [rfReplaceAll]);
end;

const
  CarryBlocks = '[{"type":"thinking","thinking":"I should write first.","signature":"SIG=="},' +
                '{"type":"redacted_thinking","data":"RED=="}]';

function WithLevel(const Level: string): TChatOptions;
begin
  Result := DefaultChatOptions;
  Result.ThinkingLevel := Level;
end;

{ ----------------------------------------------- default = as before -- }

procedure TestDefaultIsByteIdentical(const GoldenPath: string);
var
  Msgs: TMessageArray;
  Tools: TToolDefinitionArray;
  Golden, Now_: string;
  Betas: string;
  Sent: Boolean;
  O: TChatOptions;
  D: Integer;
begin
  Golden := ReadText(GoldenPath);
  AssertTrue(Length(Golden) > 5000, 'the golden file is there: ' + GoldenPath);
  DefaultConversation(Msgs, Tools);
  Now_ := DefaultBodies(Msgs, Tools, DefaultChatOptions);
  if Now_ <> Golden then
  begin
    D := 1;
    while (D <= Length(Now_)) and (D <= Length(Golden)) and (Now_[D] = Golden[D]) do Inc(D);
    Fail_('with no thinking level a request body differs from what main sent, at byte ' +
          IntToStr(D) + ': now "' + Copy(Now_, D - 60, 120) + '", main "' + Copy(Golden, D - 60, 120) + '"');
  end;

  { What the turn keeps beside its messages -- the thinking a reader sees,
    the reasoning blob -- changes nothing either: with the default level
    neither is ever sent. }
  Msgs[3].Thinking := 'I should write first.';
  Msgs[3].ReasoningCarry := 'anthropic:' + CarryBlocks;
  Msgs[1].Thinking := 'An earlier thought.';
  AssertEq(DefaultBodies(Msgs, Tools, DefaultChatOptions), Golden,
           'thinking and reasoning blobs on the messages are not sent with the default level');

  { "default" spelled out, and an unknown value, are the default }
  O := DefaultChatOptions;
  O.ThinkingLevel := NormalizeThinkingLevel('default');
  AssertEq(DefaultBodies(Msgs, Tools, O), Golden, '"default" is the empty level');
  O.ThinkingLevel := 'extreme';
  AssertEq(DefaultBodies(Msgs, Tools, O), Golden, 'an unknown level sends nothing');

  { and nothing rides outside the body }
  BuildRequestEx(Msgs, Tools, 'claude-sonnet-4-5', DefaultChatOptions, NoAnthropicServerTools,
                 atmFull, Betas, Sent);
  AssertTrue((Betas = '') and not Sent, 'no beta header and nothing to retry with the default level');
  WriteLn('  ok: the default level: every provider''s request is byte-identical to main''s');
end;

{ ---------------------------------------------------------- Anthropic -- }

procedure TestAnthropicModels;

  procedure Check(const Model, Family: string; Major, Minor: Integer; Style: TAnthropicThinkStyle);
  var
    F: string;
    Ma, Mi: Integer;
  begin
    AnthropicModelInfo(Model, F, Ma, Mi);
    AssertTrue((F = Family) and (Ma = Major) and (Mi = Minor),
               Format('%s reads as %s %d.%d, got %s %d.%d', [Model, Family, Major, Minor, F, Ma, Mi]));
    AssertTrue(AnthropicThinkStyle(Model) = Style, Model + ': its thinking style');
  end;

begin
  Check('claude-3-5-haiku-20241022', 'haiku', 3, 5, atsNone);
  Check('claude-3-7-sonnet-20250219', 'sonnet', 3, 7, atsBudget);
  Check('claude-sonnet-4-20250514', 'sonnet', 4, 0, atsBudget);
  Check('claude-opus-4-1-20250805', 'opus', 4, 1, atsBudget);
  Check('claude-sonnet-4-5-20250929', 'sonnet', 4, 5, atsBudget);
  Check('claude-haiku-4-5', 'haiku', 4, 5, atsBudget);
  Check('claude-opus-4-5@20251101', 'opus', 4, 5, atsBudget);
  Check('claude-sonnet-4-6', 'sonnet', 4, 6, atsAdaptive);
  Check('claude-opus-4-7', 'opus', 4, 7, atsAdaptive);
  Check('us.anthropic.claude-opus-4-8-v1', 'opus', 4, 8, atsAdaptive);
  Check('claude-opus-5', 'opus', 5, 0, atsAdaptive);
  Check('claude-haiku-5-5', 'haiku', 5, 5, atsAdaptive);
  Check('anthropic/claude-sonnet-5.6', 'sonnet', 5, 6, atsAdaptive);
  Check('claude-fable-5-2', 'fable', 5, 2, atsAdaptive);
  Check('gpt-5', '', 0, 0, atsNone);
  Check('my-finetune', '', 0, 0, atsNone);
  Check('claude-instant', '', 0, 0, atsNone);
  WriteLn('  ok: Anthropic model ids: family, version, and how each takes a thinking level');
end;

function AnthBody(const Msgs: TMessageArray; const Tools: TToolDefinitionArray;
                  const Model: string; const Opts: TChatOptions;
                  Mode: TAnthropicThinkMode; out Betas: string; out Sent: Boolean): string;
begin
  Result := BuildRequestEx(Msgs, Tools, Model, Opts, NoAnthropicServerTools, Mode, Betas, Sent);
end;

{ The object at Key of a request body, squeezed; '' when absent. }
function Field(const Body, Key: string): string;
var
  O: TJsonObject;
begin
  O := TJsonObject.Parse(Body);
  try
    Result := Squeeze(O.GetRaw(Key, ''));
  finally
    O.Free;
  end;
end;

procedure TestAnthropicLevels;
var
  Msgs: TMessageArray;
  Tools, NoTools: TToolDefinitionArray;
  Body, Plain, Betas: string;
  Sent: Boolean;
  O: TChatOptions;
begin
  DefaultConversation(Msgs, Tools);
  SetLength(Msgs, 3);            { a turn's first request: no tool round yet }
  SetLength(NoTools, 0);

  { ---- a budget model ---- }
  Plain := AnthBody(Msgs, Tools, 'claude-sonnet-4-5', DefaultChatOptions, atmFull, Betas, Sent);
  Body := AnthBody(Msgs, Tools, 'claude-sonnet-4-5', WithLevel('low'), atmFull, Betas, Sent);
  AssertEq(Field(Body, 'thinking'), '{"type":"enabled","budget_tokens":2048}', 'low on a budget model');
  AssertEq(Field(Body, 'max_tokens'), '8192', 'low leaves the default max_tokens: room enough');
  AssertEq(Betas, AnthropicInterleavedBeta, 'thinking between tool calls is a beta on the 4.x budget models');
  AssertTrue(Sent, 'there is something to retry without');
  Body := AnthBody(Msgs, Tools, 'claude-sonnet-4-5', WithLevel('medium'), atmFull, Betas, Sent);
  AssertEq(Field(Body, 'thinking'), '{"type":"enabled","budget_tokens":8192}', 'medium');
  AssertEq(Field(Body, 'max_tokens'), '16384', 'max_tokens makes room for the budget');
  Body := AnthBody(Msgs, Tools, 'claude-sonnet-4-5', WithLevel('high'), atmFull, Betas, Sent);
  AssertEq(Field(Body, 'thinking'), '{"type":"enabled","budget_tokens":16384}', 'high');
  AssertEq(Field(Body, 'max_tokens'), '24576', 'max_tokens stays above the budget');
  AssertEq(Field(Body, 'output_config'), '', 'no effort on a budget model');

  O := WithLevel('high');
  O.MaxTokens := 1000;
  O.Temperature := 0.7;
  Body := AnthBody(Msgs, Tools, 'claude-sonnet-4-5', O, atmFull, Betas, Sent);
  AssertEq(Field(Body, 'max_tokens'), '17384', 'a small cap keeps its room on top of the budget');
  AssertEq(Field(Body, 'temperature'), '', 'no temperature beside thinking');
  O.MaxTokens := 64000;
  Body := AnthBody(Msgs, Tools, 'claude-sonnet-4-5', O, atmFull, Betas, Sent);
  AssertEq(Field(Body, 'max_tokens'), '64000', 'a cap with room enough is left alone');
  O := DefaultChatOptions;
  O.Temperature := 0.7;
  AssertHas(Squeeze(AnthBody(Msgs, Tools, 'claude-sonnet-4-5', O, atmFull, Betas, Sent)),
            '"temperature":', 'and without a level the temperature is sent as before');

  Body := AnthBody(Msgs, Tools, 'claude-sonnet-4-5', WithLevel('off'), atmFull, Betas, Sent);
  AssertEq(Field(Body, 'thinking'), '{"type":"disabled"}', 'off on a budget model');
  AssertEq(Betas, '', 'off needs no beta');
  AssertEq(Field(Body, 'max_tokens'), '8192', 'off makes no room');

  Body := AnthBody(Msgs, Tools, 'claude-3-7-sonnet-20250219', WithLevel('high'), atmFull, Betas, Sent);
  AssertEq(Betas, '', '3.7 has no interleaved beta');
  AssertEq(Field(Body, 'thinking'), '{"type":"enabled","budget_tokens":16384}', '3.7 takes a budget');
  AnthBody(Msgs, NoTools, 'claude-sonnet-4-5', WithLevel('high'), atmFull, Betas, Sent);
  AssertEq(Betas, '', 'no tools, nothing to think between');

  { ---- adaptive models ---- }
  Body := AnthBody(Msgs, Tools, 'claude-opus-4-8', WithLevel('medium'), atmFull, Betas, Sent);
  AssertEq(Field(Body, 'thinking'), '{"type":"adaptive","display":"summarized"}', 'adaptive, with a summary to show');
  AssertEq(Field(Body, 'output_config'), '{"effort":"medium"}', 'the level is the effort');
  AssertEq(Betas, '', 'adaptive thinking interleaves without a header');
  AssertHasNot(Body, 'budget_tokens', 'no budget on an adaptive model');
  AssertEq(Field(Body, 'max_tokens'), '16384', 'room for thinking here too');
  Body := AnthBody(Msgs, Tools, 'claude-sonnet-4-6', WithLevel('high'), atmFull, Betas, Sent);
  AssertEq(Field(Body, 'thinking'), '{"type":"adaptive"}', '4.6 predates the display field');
  AssertEq(Field(Body, 'output_config'), '{"effort":"high"}', 'and takes the effort');
  Body := AnthBody(Msgs, Tools, 'claude-fable-5-2', WithLevel('low'), atmFull, Betas, Sent);
  AssertEq(Field(Body, 'thinking'), '{"type":"adaptive","display":"summarized"}', 'the newest models');
  AssertEq(Field(Body, 'output_config'), '{"effort":"low"}', 'low effort');

  Body := AnthBody(Msgs, Tools, 'claude-opus-4-8', WithLevel('off'), atmFull, Betas, Sent);
  AssertEq(Field(Body, 'thinking'), '{"type":"disabled"}', 'off where the model allows it');
  AssertEq(Field(Body, 'output_config'), '', 'and no effort then');
  Body := AnthBody(Msgs, Tools, 'claude-opus-5-6', WithLevel('off'), atmFull, Betas, Sent);
  AssertEq(Field(Body, 'thinking'), '', 'a model that cannot stop thinking is not told to');
  AssertEq(Field(Body, 'output_config'), '{"effort":"low"}', 'it gets the least effort instead');
  Body := AnthBody(Msgs, Tools, 'claude-fable-5-2', WithLevel('off'), atmFull, Betas, Sent);
  AssertEq(Field(Body, 'thinking') + Field(Body, 'output_config'), '{"effort":"low"}', 'likewise');

  { ---- nothing for a model this unit does not know ---- }
  Plain := AnthBody(Msgs, Tools, 'glm-4.6', DefaultChatOptions, atmFull, Betas, Sent);
  AssertEq(AnthBody(Msgs, Tools, 'glm-4.6', WithLevel('high'), atmFull, Betas, Sent), Plain,
           'an unknown model gets the request it always got');
  AssertTrue((Betas = '') and not Sent, 'and no header');
  Plain := AnthBody(Msgs, Tools, 'claude-3-5-sonnet-20241022', DefaultChatOptions, atmFull, Betas, Sent);
  AssertEq(AnthBody(Msgs, Tools, 'claude-3-5-sonnet-20241022', WithLevel('high'), atmFull, Betas, Sent), Plain,
           'a model older than extended thinking likewise');

  { ---- a forced tool call cannot think ---- }
  O := WithLevel('high');
  O.ToolChoice := 'required';
  Body := AnthBody(Msgs, Tools, 'claude-sonnet-4-5', O, atmFull, Betas, Sent);
  AssertEq(Field(Body, 'thinking'), '', 'no thinking beside a forced tool call');
  AssertEq(Field(Body, 'tool_choice'), '{"type":"any"}', 'the forced call stays');
  O.ToolChoice := 'none';
  Body := AnthBody(Msgs, Tools, 'claude-sonnet-4-5', O, atmFull, Betas, Sent);
  AssertHas(Field(Body, 'thinking'), 'enabled', 'tool_choice none can think');

  { ---- stepped down after a refusal ---- }
  Body := AnthBody(Msgs, Tools, 'claude-sonnet-4-5', WithLevel('high'), atmNoBetas, Betas, Sent);
  AssertTrue((Betas = '') and (Field(Body, 'thinking') <> ''), 'no betas: the header goes, thinking stays');
  Plain := AnthBody(Msgs, Tools, 'claude-sonnet-4-5', DefaultChatOptions, atmFull, Betas, Sent);
  AssertEq(AnthBody(Msgs, Tools, 'claude-sonnet-4-5', WithLevel('high'), atmOff, Betas, Sent), Plain,
           'off mode: the request as it is with no level');
  WriteLn('  ok: Anthropic: budget, adaptive + effort, off, unknown models, a forced tool call, the step-down modes');
end;

procedure TestAnthropicCarry;
var
  Msgs: TMessageArray;
  Tools: TToolDefinitionArray;
  Body, Betas, Plain: string;
  Sent: Boolean;
  Root, M, B: TJsonObject;
  Arr, C: TJsonArray;
begin
  DefaultConversation(Msgs, Tools);
  Msgs[3].ReasoningCarry := AnthropicCarryTag + ':' + CarryBlocks;
  Msgs[3].Thinking := 'I should write first.';
  Body := AnthBody(Msgs, Tools, 'claude-sonnet-4-5', WithLevel('medium'), atmFull, Betas, Sent);
  Root := TJsonObject.Parse(Body);
  try
    Arr := Root.ChildArray('messages');
    try
      M := Arr.ItemObject(3);
      try
        AssertEq(M.GetStr('role', ''), 'assistant', 'the tool round''s assistant turn');
        C := M.ChildArray('content');
        try
          AssertTrue(C.Count = 5, 'thinking, redacted thinking, text, two tool_use: ' + IntToStr(C.Count));
          B := C.ItemObject(0);
          try
            AssertTrue((B.GetStr('type', '') = 'thinking') and
                       (B.GetStr('thinking', '') = 'I should write first.') and
                       (B.GetStr('signature', '') = 'SIG=='),
                       'the thinking block goes back first, unmodified, signature and all');
          finally
            B.Free;
          end;
          B := C.ItemObject(1);
          try
            AssertTrue((B.GetStr('type', '') = 'redacted_thinking') and (B.GetStr('data', '') = 'RED=='),
                       'then the redacted block, as it came');
          finally
            B.Free;
          end;
          B := C.ItemObject(2);
          try
            AssertEq(B.GetStr('type', ''), 'text', 'then the turn''s text');
          finally
            B.Free;
          end;
          B := C.ItemObject(3);
          try
            AssertEq(B.GetStr('type', ''), 'tool_use', 'then its tool calls');
          finally
            B.Free;
          end;
        finally
          C.Free;
        end;
      finally
        M.Free;
      end;
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
  AssertHas(Field(Body, 'thinking'), '"enabled"', 'and thinking stays on for the tool round');
  AssertHasNot(Body, 'reasoning_carry', 'the blob''s own name is never on the wire');

  { the thinking a reader sees is not sent as text anywhere }
  Msgs[3].Thinking := 'READER-ONLY-TEXT';
  Body := AnthBody(Msgs, Tools, 'claude-sonnet-4-5', WithLevel('medium'), atmFull, Betas, Sent);
  AssertHasNot(Body, 'READER-ONLY-TEXT', 'TMessage.Thinking is for a reader, never sent');

  { a blob another provider wrote is not this one's to send: and then the
    tool round has no blocks, so the request goes without thinking }
  Msgs[3].ReasoningCarry := 'gemini:' + CarryBlocks;
  Plain := AnthBody(Msgs, Tools, 'claude-sonnet-4-5', DefaultChatOptions, atmFull, Betas, Sent);
  Body := AnthBody(Msgs, Tools, 'claude-sonnet-4-5', WithLevel('medium'), atmFull, Betas, Sent);
  AssertHasNot(Body, 'SIG==', 'another provider''s blob is not sent');
  AssertEq(Body, Plain, 'a tool round without its blocks goes without thinking, not as a turn the API refuses');
  AssertEq(Betas, '', 'and without the header');

  { the same when the history was rewritten under the turn (a compaction,
    a pruning pass, a fallback that answered a round): the blob is gone }
  Msgs[3].ReasoningCarry := '';
  AssertEq(AnthBody(Msgs, Tools, 'claude-sonnet-4-5', WithLevel('high'), atmFull, Betas, Sent), Plain,
           'a tool round whose blocks were dropped: no thinking for the rest of the turn');
  AssertTrue(not Sent, 'nothing about thinking was sent, so nothing to retry');

  { only the turn in progress hands blocks back: a new user message after
    the tool round makes it an earlier turn }
  Msgs[3].ReasoningCarry := AnthropicCarryTag + ':' + CarryBlocks;
  SetLength(Msgs, 8);
  Msgs[6] := MakeMessage(mrAssistant, 'Done.');
  Msgs[7] := MakeMessage(mrUser, 'Thanks. One more thing.');
  Body := AnthBody(Msgs, Tools, 'claude-sonnet-4-5', WithLevel('medium'), atmFull, Betas, Sent);
  AssertHasNot(Body, 'SIG==', 'an earlier turn''s blocks stay home');
  AssertHas(Field(Body, 'thinking'), '"enabled"', 'and the new turn thinks');
  SetLength(Msgs, 6);

  { ---- adaptive: the blocks go back with drop_block and its beta ---- }
  Body := AnthBody(Msgs, Tools, 'claude-opus-4-8', WithLevel('high'), atmFull, Betas, Sent);
  AssertEq(Field(Body, 'thinking'),
           '{"type":"adaptive","display":"summarized","block_binding":{"prefix_mismatch_behavior":"drop_block"}}',
           'adaptive: a block that no longer fits its conversation is dropped, not refused');
  AssertEq(Betas, AnthropicBindingBeta, 'which needs its beta header');
  AssertHas(Body, 'SIG==', 'and the blocks go back');
  Body := AnthBody(Msgs, Tools, 'claude-opus-4-8', WithLevel('high'), atmNoBetas, Betas, Sent);
  AssertEq(Field(Body, 'thinking'), '{"type":"adaptive","display":"summarized"}', 'without betas: no binding field');
  AssertHasNot(Body, 'SIG==', 'and the blocks stay home, where a stale one would be refused');
  AssertEq(Betas, '', 'no header');
  { an adaptive tool round without blocks still thinks: adaptive asks for none }
  Msgs[3].ReasoningCarry := '';
  Body := AnthBody(Msgs, Tools, 'claude-opus-4-8', WithLevel('high'), atmFull, Betas, Sent);
  AssertEq(Field(Body, 'thinking'), '{"type":"adaptive","display":"summarized"}', 'adaptive without blocks');
  AssertEq(Betas, '', 'no header without blocks');

  { budget, no betas: the blocks still go (the API wants them), the header not }
  Msgs[3].ReasoningCarry := AnthropicCarryTag + ':' + CarryBlocks;
  Body := AnthBody(Msgs, Tools, 'claude-sonnet-4-5', WithLevel('high'), atmNoBetas, Betas, Sent);
  AssertHas(Body, 'SIG==', 'a budget model''s blocks go back without the beta too');
  AssertEq(Betas, '', 'no header');
  WriteLn('  ok: Anthropic: the round''s thinking blocks go back unmodified, for the running turn only; ' +
          'a round without them does not think');
end;

type
  TChunks = class
    Texts, Thoughts: TStringList;
    constructor Create;
    destructor Destroy; override;
    procedure OnChunk(const C: TStreamChunk);
  end;

constructor TChunks.Create;
begin
  inherited Create;
  Texts := TStringList.Create;
  Thoughts := TStringList.Create;
end;

destructor TChunks.Destroy;
begin
  Texts.Free;
  Thoughts.Free;
  inherited;
end;

procedure TChunks.OnChunk(const C: TStreamChunk);
begin
  if C.Kind = 'text' then Texts.Add(C.Text)
  else if C.Kind = 'thinking' then Thoughts.Add(C.Text);
end;

function AEv(const Name, JSON: string): string;
begin
  Result := 'event: ' + Name + #10 + 'data: ' + JSON + #10#10;
end;

procedure TestAnthropicRead;
var
  K: TChunks;
  R: TLLMResponse;
  Failed, Content, SSE, Blob: string;
  Next: TAnthropicThinkMode;
  Remember: Boolean;
begin
  SSE :=
    AEv('message_start', '{"type":"message_start","message":{"model":"claude-x","usage":{"input_tokens":1,"output_tokens":1}}}') +
    AEv('content_block_start', '{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}') +
    AEv('content_block_delta', '{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"First "}}') +
    AEv('content_block_delta', '{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"thought."}}') +
    AEv('content_block_delta', '{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"S1"}}') +
    AEv('content_block_stop', '{"type":"content_block_stop","index":0}') +
    AEv('content_block_start', '{"type":"content_block_start","index":1,"content_block":{"type":"redacted_thinking","data":"R1"}}') +
    AEv('content_block_stop', '{"type":"content_block_stop","index":1}') +
    AEv('content_block_start', '{"type":"content_block_start","index":2,"content_block":{"type":"text","text":""}}') +
    AEv('content_block_delta', '{"type":"content_block_delta","index":2,"delta":{"type":"text_delta","text":"On it."}}') +
    AEv('content_block_stop', '{"type":"content_block_stop","index":2}') +
    AEv('content_block_start', '{"type":"content_block_start","index":3,"content_block":{"type":"thinking","thinking":"","signature":""}}') +
    AEv('content_block_delta', '{"type":"content_block_delta","index":3,"delta":{"type":"thinking_delta","thinking":"Second."}}') +
    AEv('content_block_delta', '{"type":"content_block_delta","index":3,"delta":{"type":"signature_delta","signature":"S2"}}') +
    AEv('content_block_stop', '{"type":"content_block_stop","index":3}') +
    AEv('content_block_start', '{"type":"content_block_start","index":4,"content_block":{"type":"tool_use","id":"t1","name":"noop","input":{}}}') +
    AEv('content_block_stop', '{"type":"content_block_stop","index":4}') +
    AEv('message_delta', '{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":9}}') +
    AEv('message_stop', '{"type":"message_stop"}');
  K := TChunks.Create;
  try
    R := ParseAnthropicStream(SSE, K.OnChunk, Failed, Content);
    AssertEq(Failed, '', 'no error');
    AssertEq(R.Content, 'On it.', 'thinking is not in the reply');
    AssertEq(R.Thinking, 'First thought.' + sLineBreak + sLineBreak + 'Second.',
             'the response''s thinking, blocks set apart');
    AssertTrue((K.Thoughts.Count = 4) and (K.Thoughts[0] = 'First ') and (K.Thoughts[1] = 'thought.') and
               (K.Thoughts[2] = sLineBreak + sLineBreak) and (K.Thoughts[3] = 'Second.'),
               'and streamed as thinking chunks as it came, a later block set apart');
    Blob := ReasoningCarryFor(AnthropicCarryTag, R.ReasoningCarry);
    AssertEq(Squeeze(Blob),
             '[{"type":"thinking","thinking":"Firstthought.","signature":"S1"},' +
             '{"type":"redacted_thinking","data":"R1"},' +
             '{"type":"thinking","thinking":"Second.","signature":"S2"}]',
             'the blocks to hand back: each thinking block with its signature, the redacted one as it came');
    AssertEq(ReasoningCarryFor('gemini', R.ReasoningCarry), '', 'tagged as this provider''s');
  finally
    K.Free;
  end;

  { what a 400 means for the next try }
  AssertTrue(ThinkingRefusal('{"error":{"message":"Unexpected value(s) `interleaved-thinking-2025-05-14` ' +
             'for the `anthropic-beta` header"}}', atmFull, True, Next, Remember) and
             (Next = atmNoBetas) and Remember, 'a refused beta header: again without betas, remembered');
  AssertTrue(ThinkingRefusal('thinking.block_binding: Extra inputs are not permitted', atmFull, True, Next, Remember)
             and (Next = atmNoBetas), 'a refused binding field: without betas');
  AssertTrue(ThinkingRefusal('thinking.budget_tokens: Input should be...', atmFull, False, Next, Remember)
             and (Next = atmOff) and Remember, 'a refused thinking field with no betas sent: without thinking');
  AssertTrue(ThinkingRefusal('"thinking.type.enabled" is not supported for this model', atmNoBetas, False, Next, Remember)
             and (Next = atmOff), 'still refused without betas: without thinking');
  AssertTrue(ThinkingRefusal('messages.5.content.0: Invalid `signature` in `thinking` block. The block is bound to ' +
             'a different conversation.', atmNoBetas, False, Next, Remember) and (Next = atmOff) and not Remember,
             'a block of this conversation refused: without thinking now, but not remembered for the model');
  AssertTrue(not ThinkingRefusal('prompt is too long: 250000 tokens > 200000 maximum', atmFull, True, Next, Remember),
             'a 400 about something else is the answer as it is');
  AssertTrue(not ThinkingRefusal('thinking is not supported', atmOff, False, Next, Remember),
             'nothing left to step down to');
  WriteLn('  ok: Anthropic: thinking read from a stream, the blocks kept to hand back; what a 400 steps down to');
end;

{ ------------------------------------------------------------- OpenAI -- }

procedure TestOpenAI;
var
  Msgs: TMessageArray;
  Tools: TToolDefinitionArray;
  Plain, Body, Failed: string;
  R: TLLMResponse;
  K: TChunks;

  procedure Eff(const Prov, Model, Level, Want: string);
  begin
    AssertEq(OpenAIReasoningEffort(Prov, Model, Level), Want,
             Format('reasoning_effort for %s / %s at "%s"', [Prov, Model, Level]));
  end;

begin
  Eff('openai', 'gpt-5-mini', 'high', 'high');
  Eff('openai', 'gpt-5', 'low', 'low');
  Eff('openai', 'gpt-5', 'off', 'minimal');
  Eff('openai', 'gpt-5-nano', 'off', 'minimal');
  Eff('openai', 'gpt-5.1', 'off', 'none');
  Eff('openai', 'gpt-5.2-codex', 'medium', 'medium');
  Eff('openai', 'gpt-5-chat-latest', 'high', '');
  Eff('openai', 'o3', 'medium', 'medium');
  Eff('openai', 'o4-mini', 'off', 'low');
  Eff('openai', 'o1-mini', 'high', '');
  Eff('openai', 'o1-preview', 'high', '');
  Eff('openai', 'gpt-4o', 'high', '');
  Eff('openai', 'omni-moderation', 'high', '');
  Eff('groq', 'openai/gpt-oss-120b', 'high', 'high');
  Eff('gemini-openai', 'models/gemini-2.5-flash', 'off', 'none');
  Eff('gemini-openai', 'gemini-2.5-pro', 'off', 'low');
  Eff('gemini-openai', 'gemini-3-flash-preview', 'medium', 'medium');
  Eff('xai', 'grok-3-mini', 'medium', 'high');
  Eff('xai', 'grok-4', 'high', '');
  Eff('deepseek', 'deepseek-reasoner', 'high', '');
  Eff('ollama', 'llama3.3', 'high', '');
  Eff('ollama', 'qwen3:1.7b', 'off', 'none');
  Eff('ollama', 'llama3.3', 'off', 'none');
  Eff('ollama', 'qwen3:1.7b', 'low', '');
  Eff('lmstudio', 'qwen3-1.7b', 'off', '');
  Eff('openrouter', 'anthropic/some-model', 'low', 'low');
  Eff('openrouter', 'meta/llama-3.3', 'off', '');
  Eff('openai', 'gpt-5', '', '');
  Eff('openai', 'gpt-5', 'default', '');

  DefaultConversation(Msgs, Tools);
  Msgs[3].Thinking := 'READER-ONLY-TEXT';
  Msgs[3].ReasoningCarry := 'anthropic:' + CarryBlocks;
  Plain := BuildOAIRequest(Msgs, Tools, 'gpt-5-mini', DefaultChatOptions, NoOpenAIServerTools);
  Body := BuildOAIRequestFor(Msgs, Tools, 'gpt-5-mini', WithLevel('high'), NoOpenAIServerTools, 'openai', True);
  AssertEq(Field(Body, 'reasoning_effort'), '"high"', 'the level is sent as reasoning_effort');
  AssertHasNot(Body, 'READER-ONLY-TEXT', 'thinking text is never sent back');
  AssertHasNot(Body, 'SIG==', 'nor another provider''s reasoning blob');
  AssertEq(BuildOAIRequestFor(Msgs, Tools, 'gpt-5-mini', WithLevel('high'), NoOpenAIServerTools, 'openai', False),
           Plain, 'the retry without the field is the request as it was');
  AssertEq(BuildOAIRequestFor(Msgs, Tools, 'llama3.3', WithLevel('high'), NoOpenAIServerTools, 'ollama', True),
           BuildOAIRequest(Msgs, Tools, 'llama3.3', DefaultChatOptions, NoOpenAIServerTools),
           'a model not known to take the field gets the request it always got');

  AssertTrue(RefusesReasoningEffort(400, '{"error":{"message":"Unknown parameter: ''reasoning_effort''."}}'),
             'a 400 naming the field');
  AssertTrue(RefusesReasoningEffort(422, 'Extra inputs are not permitted: reasoning_effort'), 'a 422 too');
  AssertTrue(not RefusesReasoningEffort(400, 'maximum context length is 8192 tokens'), 'another 400 is not');
  AssertTrue(not RefusesReasoningEffort(500, 'reasoning_effort'), 'nor a 500');

  R := Default(TLLMResponse);
  ParseOAIResponse('{"model":"m","choices":[{"finish_reason":"stop","message":{"role":"assistant",' +
                   '"content":"Four.","reasoning_content":"2+2 is 4."}}],"usage":{"prompt_tokens":1,"completion_tokens":7}}', R);
  AssertEq(R.Content, 'Four.', 'the reply');
  AssertEq(R.Thinking, '2+2 is 4.', 'reasoning_content is the thinking, apart from the reply');
  ParseOAIResponse('{"choices":[{"message":{"content":"Four.","reasoning":"OpenRouter spells it so."}}]}', R);
  AssertEq(R.Thinking, 'OpenRouter spells it so.', 'or `reasoning`');
  ParseOAIResponse('{"choices":[{"message":{"content":"Four."}}]}', R);
  AssertEq(R.Thinking, '', 'none when the server sends none');

  K := TChunks.Create;
  try
    R := ParseOAIStream(
      'data: {"choices":[{"index":0,"delta":{"reasoning_content":"Let me "}}]}' + #10#10 +
      'data: {"choices":[{"index":0,"delta":{"reasoning_content":"see."}}]}' + #10#10 +
      'data: {"choices":[{"index":0,"delta":{"content":"Four."}}]}' + #10#10 +
      'data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}' + #10#10 +
      'data: [DONE]' + #10#10, K.OnChunk, Failed);
    AssertEq(R.Thinking, 'Let me see.', 'a streamed response keeps its thinking too');
    AssertEq(R.Content, 'Four.', 'apart from the reply');
    AssertTrue(K.Thoughts.Count = 2, 'and passes it on as it comes');
  finally
    K.Free;
  end;
  WriteLn('  ok: OpenAI-compatible: reasoning_effort where it is known, the retry without it, reasoning read as thinking');
end;

{ ------------------------------------------------------------- Gemini -- }

procedure TestGemini;
var
  Msgs: TMessageArray;
  Tools: TToolDefinitionArray;
  Plain, Body: string;
  R: TLLMResponse;

  procedure Cfg(const Model, Level, Want: string);
  begin
    AssertEq(GeminiThinkingConfig(Model, Level), Want,
             Format('thinkingConfig for %s at "%s"', [Model, Level]));
  end;

begin
  Cfg('gemini-2.5-flash', 'low', '{"thinkingBudget":2048,"includeThoughts":true}');
  Cfg('gemini-2.5-flash', 'medium', '{"thinkingBudget":8192,"includeThoughts":true}');
  Cfg('gemini-2.5-pro', 'high', '{"thinkingBudget":24576,"includeThoughts":true}');
  Cfg('gemini-2.5-flash-lite', 'off', '{"thinkingBudget":0}');
  Cfg('gemini-2.5-pro', 'off', '{"thinkingBudget":128,"includeThoughts":true}');
  Cfg('gemini-3-flash-preview', 'low', '{"thinkingLevel":"low","includeThoughts":true}');
  Cfg('gemini-3-flash-preview', 'medium', '{"thinkingLevel":"medium","includeThoughts":true}');
  Cfg('gemini-3-flash-preview', 'off', '{"thinkingLevel":"minimal","includeThoughts":true}');
  Cfg('gemini-3-pro-preview', 'medium', '{"thinkingLevel":"high","includeThoughts":true}');
  Cfg('gemini-3-pro-preview', 'off', '{"thinkingLevel":"low","includeThoughts":true}');
  Cfg('gemini-3.5-pro', 'medium', '{"thinkingLevel":"medium","includeThoughts":true}');
  Cfg('vertex/gemini-3.5-flash', 'high', '{"thinkingLevel":"high","includeThoughts":true}');
  Cfg('gemini-2.0-flash', 'high', '');
  Cfg('gemini-1.5-pro', 'high', '');
  Cfg('gemma-3', 'high', '');
  Cfg('gemini-2.5-flash', '', '');
  Cfg('gemini-2.5-flash', 'default', '');

  DefaultConversation(Msgs, Tools);
  Msgs[3].Thinking := 'READER-ONLY-TEXT';
  Plain := BuildRequest(Msgs, Tools, 'gemini-3-flash-preview', DefaultChatOptions, NoGeminiServerTools);
  Body := BuildRequest(Msgs, Tools, 'gemini-3-flash-preview', WithLevel('high'), NoGeminiServerTools);
  AssertEq(Field(Body, 'generationConfig'), '{"thinkingConfig":{"thinkingLevel":"high","includeThoughts":true}}',
           'the level goes in generationConfig.thinkingConfig, with includeThoughts');
  AssertHas(Squeeze(Body), '"thoughtSignature":"SIG_A"', 'the functionCall''s thoughtSignature still goes back');
  AssertHasNot(Body, 'READER-ONLY-TEXT', 'thinking text is never sent back');
  Body := BuildRequest(Msgs, Tools, 'gemini-2.5-flash', WithLevel('low'), NoGeminiServerTools);
  AssertEq(Field(Body, 'generationConfig'), '{"thinkingConfig":{"thinkingBudget":2048,"includeThoughts":true}}',
           'a budget on 2.5');
  AssertEq(BuildRequest(Msgs, Tools, 'gemini-3-flash-preview', WithLevel('high'), NoGeminiServerTools, True),
           Plain, 'the retry without it is the request as it was');
  AssertEq(BuildRequest(Msgs, Tools, 'gemini-2.0-flash', WithLevel('high'), NoGeminiServerTools),
           BuildRequest(Msgs, Tools, 'gemini-2.0-flash', DefaultChatOptions, NoGeminiServerTools),
           'a model not known to think gets the request it always got');

  R := Default(TLLMResponse);
  ParseGeminiResponse('{"candidates":[{"finishReason":"STOP","content":{"parts":[' +
    '{"text":"I will write the file.","thought":true},' +
    '{"text":"Then read it back.","thought":true},' +
    '{"text":"On it."},' +
    '{"functionCall":{"name":"write_file","args":{"path":"a"}},"thoughtSignature":"SIG_Z"}]}}],' +
    '"usageMetadata":{"promptTokenCount":10,"candidatesTokenCount":7,"thoughtsTokenCount":30}}', R);
  AssertEq(R.Content, 'On it.', 'a thought summary is not the answer');
  AssertEq(R.Thinking, 'I will write the file.' + sLineBreak + sLineBreak + 'Then read it back.',
           'it is the thinking');
  AssertTrue((Length(R.ToolCalls) = 1) and (R.ToolCalls[0].ProviderSignature = 'SIG_Z'),
             'the call keeps its thoughtSignature');
  AssertTrue((R.Usage.InputTokens = 10) and (R.Usage.OutputTokens = 37),
             'thinking tokens are output the model wrote: counted once, with the answer''s');
  ParseGeminiResponse('{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Plain."}]}}],' +
    '"usageMetadata":{"promptTokenCount":3,"candidatesTokenCount":2}}', R);
  AssertTrue((R.Thinking = '') and (R.Content = 'Plain.') and (R.Usage.OutputTokens = 2),
             'a response without thoughts reads as before');

  AssertTrue(GeminiRefusedThinking(400, '{"error":{"message":"Thinking level is not supported for this model."}}'),
             'a 400 about thinking');
  AssertTrue(GeminiRefusedThinking(400, 'Unknown name "thinkingConfig"'), 'or naming the field');
  AssertTrue(not GeminiRefusedThinking(400, 'API key not valid'), 'another 400 is not');
  AssertTrue(not GeminiRefusedThinking(429, 'thinking'), 'nor a 429');
  WriteLn('  ok: Gemini: thinkingBudget or thinkingLevel by generation, includeThoughts, the signature kept, thoughts read apart and counted, the retry');
end;

{ -------------------------------------------------------------- relay -- }

procedure TestRelay;
var
  Msgs: TMessageArray;
  Tools: TToolDefinitionArray;
  Body: string;
begin
  DefaultConversation(Msgs, Tools);
  Msgs[3].Thinking := 'READER-ONLY-TEXT';
  Msgs[3].ReasoningCarry := 'anthropic:' + CarryBlocks;
  Body := BuildRelayRequestBody(Msgs, Tools, 'm', WithLevel('high'), 'r1');
  AssertEq(Field(Field(Body, 'options'), 'thinking_level'), '"high"', 'the level reaches the worker');
  AssertHas(Body, 'reasoning_carry', 'and the reasoning blob goes with its message');
  AssertHasNot(Body, 'READER-ONLY-TEXT', 'the reader''s thinking text does not');
  Body := BuildRelayRequestBody(Msgs, Tools, 'm', WithLevel('off'), 'r1');
  AssertEq(Field(Field(Body, 'options'), 'thinking_level'), '"off"', 'off too');
  Msgs[3].ReasoningCarry := '';
  Body := BuildRelayRequestBody(Msgs, Tools, 'm', DefaultChatOptions, 'r1');
  AssertHasNot(Body, 'thinking_level', 'nothing with the default level');
  AssertHasNot(Body, 'reasoning_carry', 'and no empty blob');
  WriteLn('  ok: the relay envelope carries the level and the reasoning blob');
end;

{ ----------------------------------------------- types, config, store -- }

procedure TestTypesAndConfig;
var
  C: TConfig;
  S, Long_: string;
begin
  AssertEq(NormalizeThinkingLevel(' High '), 'high', 'levels are lower case');
  AssertEq(NormalizeThinkingLevel('default'), '', 'default is the empty level');
  AssertEq(NormalizeThinkingLevel('max'), '', 'an unknown one too');
  AssertEq(ThinkingLevelName(''), 'default', 'and is spelled default');
  AssertTrue(IsThinkingLevelName('off') and IsThinkingLevelName('DEFAULT') and
             not IsThinkingLevelName('max') and not IsThinkingLevelName(''), 'the five names');
  SetConfiguredThinkingLevel('medium');
  AssertEq(ConfiguredThinkingLevel, 'medium', 'the configured level');
  SetConfiguredThinkingLevel('nonsense');
  AssertEq(ConfiguredThinkingLevel, '', 'nonsense is the default');

  Long_ := StringOfChar('x', MaxStoredThinkingChars + 500);
  S := CapThinking(Long_);
  AssertTrue((Length(S) = MaxStoredThinkingChars + Length(ThinkingTruncatedMark)) and
             (Copy(S, MaxStoredThinkingChars + 1, MaxInt) = ThinkingTruncatedMark),
             'kept thinking is cut at the cap, with the mark');
  AssertEq(CapThinking('short'), 'short', 'and left alone under it');
  AssertEq(ReasoningCarryFor('anthropic', 'anthropic:[1]'), '[1]', 'a provider''s own blob');
  AssertEq(ReasoningCarryFor('anthropic', 'anthropicx:[1]'), '', 'not a longer name''s');
  AssertEq(ReasoningCarryFor('', ':[1]'), '', 'nor nobody''s');

  C := TConfig.Create;
  try
    AssertEq(C.Thinking, '', 'the config default is "default"');
    AssertHasNot(C.ToJSON, '"thinking"', 'which is not written to the file');
    C.FromJSON('{"thinking":"high"}');
    AssertEq(C.Thinking, 'high', 'thinking: high');
    AssertHas(Squeeze(C.ToJSON), '"thinking":"high"', 'and written back');
    C.FromJSON('{"thinking":"off"}');
    AssertEq(C.Thinking, 'off', 'thinking: off');
    C.FromJSON('{"thinking":"extreme"}');
    AssertEq(C.Thinking, 'off', 'a value that is none of the five keeps what was');
    C.FromJSON('{"thinking":"default"}');
    AssertEq(C.Thinking, '', 'thinking: default');
    AssertHasNot(C.ToJSON, '"thinking"', 'default again leaves the key out');
  finally
    C.Free;
  end;
  WriteLn('  ok: the level''s names, the cap, the blob''s tag, and config.json''s "thinking"');
end;

procedure TestSessionStore;
var
  S: TSession;
  Id, Raw: string;
begin
  S := TSession.Create('');
  try
    Id := S.Meta.Id;
    SetLength(S.Messages, 6);
    S.Messages[0] := MakeMessage(mrUser, 'first');
    S.Messages[1] := MakeMessage(mrAssistant, 'calling');
    SetLength(S.Messages[1].ToolCalls, 1);
    S.Messages[1].ToolCalls[0].Id := 'a';
    S.Messages[1].ToolCalls[0].Kind := 'function';
    S.Messages[1].ToolCalls[0].Func.Name := 'noop';
    S.Messages[1].ToolCalls[0].Func.Arguments := '{}';
    S.Messages[1].Thinking := 'thought one';
    S.Messages[1].ReasoningCarry := 'anthropic:[{"type":"thinking","thinking":"t","signature":"OLD-SIG"}]';
    S.Messages[2] := MakeMessage(mrTool, 'ok');
    S.Messages[2].ToolCallId := 'a';
    S.Messages[3] := MakeMessage(mrUser, 'second');
    S.Messages[4] := S.Messages[1];
    S.Messages[4].Thinking := 'thought two';
    S.Messages[4].ReasoningCarry := 'anthropic:[{"type":"thinking","thinking":"t","signature":"LIVE-SIG"}]';
    S.Messages[5] := S.Messages[2];
    S.Save;
  finally
    S.Free;
  end;
  Raw := ReadText(SessionPath(Id));
  AssertHas(Raw, 'thought one', 'each round''s thinking is kept with its message');
  AssertHas(Raw, 'thought two', 'the later round''s too');
  AssertHas(Raw, 'LIVE-SIG', 'the turn in progress keeps its reasoning blob');
  AssertHasNot(Raw, 'OLD-SIG', 'an earlier turn''s blob is not kept: no provider is sent it again');
  S := TSession.Create(Id);
  try
    AssertTrue(Length(S.Messages) = 6, 'six messages back');
    AssertEq(S.Messages[1].Thinking, 'thought one', 'thinking read back');
    AssertEq(S.Messages[1].ReasoningCarry, '', 'the earlier blob is gone');
    AssertHas(S.Messages[4].ReasoningCarry, 'LIVE-SIG', 'the live one read back');
    AssertEq(S.Messages[0].Thinking, '', 'none where there was none');
  finally
    S.Free;
  end;
  DeleteSession(Id);
  WriteLn('  ok: the session keeps each round''s thinking; a reasoning blob only for the turn in progress');
end;

{ ----------------------------------------------------------- the loop -- }

type
  TFakeRound = record
    Thoughts: array of string;   { streamed in these pieces, or returned joined }
    Content: string;
    Tool: Boolean;               { the round calls noop }
    Carry: string;
  end;

  TFake = class(TInterfacedObject, ILLMProvider)
  public
    Streams: Boolean;
    Rounds: array of TFakeRound;
    Call: Integer;
    StreamCalls, ChatCalls: Integer;
    SeenLevels: string;
    SeenCarry: string;           { the carry on the history's tool rounds, per call }
    SeenThinking: Boolean;       { a message's Thinking reached a provider as content }
    (* The stream of round FailAt (0-based) shows FailThoughts and then
       fails with FailStatus, answering nothing: the loop's retry (Chat)
       or its fallback gets the round's scripted answer. -1 = none. *)
    FailAt: Integer;
    FailThoughts: array of string;
    FailStatus: Integer;
    constructor Create;
    function Answer(const Messages: array of TMessage; const Options: TChatOptions): TLLMResponse;
    function Chat(const Messages: array of TMessage; const Tools: array of TToolDefinition;
                  const Model: string; const Options: TChatOptions): TLLMResponse;
    function ChatStream(const Messages: array of TMessage; const Tools: array of TToolDefinition;
                        const Model: string; const Options: TChatOptions;
                        OnChunk: TStreamCallback): TLLMResponse;
    function GetDefaultModel: string;
    function GetName: string;
    function SupportsThinking: Boolean;
    function SupportsNativeSearch: Boolean;
    function SupportsStreaming: Boolean;
  end;

constructor TFake.Create;
begin
  inherited Create;
  FailAt := -1;
  FailStatus := 529;
end;

function TFake.Answer(const Messages: array of TMessage; const Options: TChatOptions): TLLMResponse;
var
  R: TFakeRound;
  i: Integer;
begin
  Result := Default(TLLMResponse);
  Result.StatusCode := 200;
  SeenLevels := SeenLevels + '[' + Options.ThinkingLevel + ']';
  for i := 0 to High(Messages) do
  begin
    if Length(Messages[i].ToolCalls) > 0 then
      SeenCarry := SeenCarry + '<' + Messages[i].ReasoningCarry + '>';
    if Pos('THOUGHT', Messages[i].Content) > 0 then SeenThinking := True;
  end;
  SeenCarry := SeenCarry + '|';
  if Call > High(Rounds) then
  begin
    Result.Content := 'out of script';
    Result.FinishReason := 'stop';
    Exit;
  end;
  R := Rounds[Call];
  Inc(Call);
  Result.Content := R.Content;
  for i := 0 to High(R.Thoughts) do Result.Thinking := Result.Thinking + R.Thoughts[i];
  Result.ReasoningCarry := R.Carry;
  if R.Tool then
  begin
    SetLength(Result.ToolCalls, 1);
    Result.ToolCalls[0].Id := 'call_' + IntToStr(Call);
    Result.ToolCalls[0].Kind := 'function';
    Result.ToolCalls[0].Func.Name := 'noop';
    Result.ToolCalls[0].Func.Arguments := '{}';
    Result.FinishReason := 'tool_calls';
  end
  else
    Result.FinishReason := 'stop';
end;

function TFake.Chat(const Messages: array of TMessage; const Tools: array of TToolDefinition;
                    const Model: string; const Options: TChatOptions): TLLMResponse;
begin
  Inc(ChatCalls);
  Result := Answer(Messages, Options);
end;

function TFake.ChatStream(const Messages: array of TMessage; const Tools: array of TToolDefinition;
                          const Model: string; const Options: TChatOptions;
                          OnChunk: TStreamCallback): TLLMResponse;
var
  C: TStreamChunk;
  i, N: Integer;
begin
  Inc(StreamCalls);
  N := Call;
  if N = FailAt then
  begin
    { thinks out loud, then breaks off: an overloaded stream }
    FailAt := -1;
    for i := 0 to High(FailThoughts) do
    begin
      C := Default(TStreamChunk);
      C.Kind := 'thinking';
      C.Text := FailThoughts[i];
      if Assigned(OnChunk) then OnChunk(C);
    end;
    Result := Default(TLLMResponse);
    Result.StatusCode := FailStatus;
    Result.Content := 'fake stream error: overloaded';
    Result.FinishReason := 'error';
    Exit;
  end;
  Result := Answer(Messages, Options);
  if (N <= High(Rounds)) and Assigned(OnChunk) then
  begin
    for i := 0 to High(Rounds[N].Thoughts) do
    begin
      C := Default(TStreamChunk);
      C.Kind := 'thinking';
      C.Text := Rounds[N].Thoughts[i];
      OnChunk(C);
    end;
    if Result.Content <> '' then
    begin
      C := Default(TStreamChunk);
      C.Kind := 'text';
      C.Text := Result.Content;
      OnChunk(C);
    end;
  end;
end;

function TFake.GetDefaultModel: string;      begin Result := 'fake'; end;
function TFake.GetName: string;              begin Result := 'fake'; end;
function TFake.SupportsThinking: Boolean;    begin Result := True;   end;
function TFake.SupportsNativeSearch: Boolean; begin Result := False; end;
function TFake.SupportsStreaming: Boolean;   begin Result := Streams; end;

type
  TSeen = class
    Thoughts: string;      { "^piece" for a round's first, "+piece" for the rest }
    Texts: string;
    procedure OnThought(const Delta: string; First: Boolean);
    procedure OnText(const S: string);
  end;

procedure TSeen.OnThought(const Delta: string; First: Boolean);
begin
  if First then Thoughts := Thoughts + '^' else Thoughts := Thoughts + '+';
  Thoughts := Thoughts + Delta;
end;

procedure TSeen.OnText(const S: string);
begin
  Texts := Texts + '{' + S + '}';
end;

function NoopTool(const ArgsJSON: string; out ErrMsg: string): string;
begin
  ErrMsg := '';
  Result := 'done';
end;

function FR(const Thoughts: array of string; const Content: string; Tool: Boolean;
            const Carry: string = ''): TFakeRound;
var
  i: Integer;
begin
  Result := Default(TFakeRound);
  SetLength(Result.Thoughts, Length(Thoughts));
  for i := 0 to High(Thoughts) do Result.Thoughts[i] := Thoughts[i];
  Result.Content := Content;
  Result.Tool := Tool;
  Result.Carry := Carry;
end;

procedure RunLoop(P: TFake; Seen: TSeen; AfterRound: Boolean; const Level: string;
                  out Loop: TToolLoopResult; const Fallback: ILLMProvider = nil);
var
  Prov: ILLMProvider;
  Reg: TToolRegistry;
  T: TTool;
  Cfg: TToolLoopConfig;
  Msgs: TMessageArray;
begin
  Prov := P;
  Reg := TToolRegistry.Create;
  try
    FillChar(T, SizeOf(T), 0);
    T.Name := 'noop'; T.Description := 'd'; T.Schema := '{"type":"object"}';
    T.Handler := @NoopTool; T.Category := tcReadOnly;
    Reg.Register(T);
    Cfg := Default(TToolLoopConfig);
    Cfg.Provider := Prov;
    Cfg.Registry := Reg;
    Cfg.Model := 'fake';
    Cfg.MaxIterations := 6;
    Cfg.Options := DefaultChatOptions;
    Cfg.Options.ThinkingLevel := Level;
    Cfg.DisableProgressLedger := True;
    if Seen <> nil then
    begin
      Cfg.OnThoughtDelta := Seen.OnThought;
      Cfg.OnText := Seen.OnText;
    end;
    Cfg.ThoughtsAfterRound := AfterRound;
    { an empty streamed turn is asked again once }
    Cfg.StreamReliability.EmptyRetryAttempts := 1;
    Cfg.StreamReliability.EmptyRetryBackoffMs := 1;
    { one quick retry on the same provider; or, with a fallback, none }
    Cfg.ProviderRetryBackoffMs := 1;
    if Fallback = nil then
      Cfg.ProviderRetryAttempts := 1
    else
    begin
      SetLength(Cfg.Fallbacks, 1);
      Cfg.Fallbacks[0] := Fallback;
    end;
    SetLength(Msgs, 1);
    Msgs[0] := MakeMessage(mrUser, 'go');
    AssertTrue(RunToolLoop(Cfg, Msgs, Loop), 'the loop runs');
  finally
    Reg.Free;
  end;
end;

procedure TestLoop;
var
  P: TFake;
  Hold: ILLMProvider;
  Seen: TSeen;
  Loop: TToolLoopResult;
  i, Rounds: Integer;
  Big: string;
begin
  { ---- streamed: every round's thinking, in pieces, each round's first marked ---- }
  P := TFake.Create;
  Hold := P;
  P.Streams := True;
  SetLength(P.Rounds, 3);
  P.Rounds[0] := FR(['THOUGHT one a ', 'THOUGHT one b'], 'calling', True, 'fake:blob-1');
  P.Rounds[1] := FR(['THOUGHT two'], '', True, 'fake:blob-2');
  P.Rounds[2] := FR(['THOUGHT three a ', 'THOUGHT three b'], 'the answer', False);
  Seen := TSeen.Create;
  try
    RunLoop(P, Seen, False, 'high', Loop);
    AssertEq(Seen.Thoughts,
             '^THOUGHT one a +THOUGHT one b^THOUGHT two^THOUGHT three a +THOUGHT three b',
             'every round''s thinking is delivered, in pieces, each round''s first marked');
    AssertTrue((P.StreamCalls = 3) and (P.ChatCalls = 0), 'the rounds were streamed');
    AssertEq(P.SeenLevels, '[high][high][high]', 'every round is asked at the loop''s level');
    AssertEq(Loop.Content, 'the answer', 'the reply is the answer');
    AssertTrue(Pos('THOUGHT', Loop.Content) = 0, 'thinking is never in the content');
    AssertTrue(Pos('THOUGHT', Seen.Texts) = 0, 'nor in what OnText got');
    AssertEq(Loop.FinalThinking, 'THOUGHT three a THOUGHT three b', 'what the answering round thought');
    Rounds := 0;
    for i := 0 to High(Loop.FinalMessages) do
    begin
      AssertTrue(Pos('THOUGHT', Loop.FinalMessages[i].Content) = 0,
                 'no message''s content carries thinking');
      if Length(Loop.FinalMessages[i].ToolCalls) > 0 then
      begin
        Inc(Rounds);
        if Rounds = 1 then
        begin
          AssertEq(Loop.FinalMessages[i].Thinking, 'THOUGHT one a THOUGHT one b', 'round 1''s thinking on its message');
          AssertEq(Loop.FinalMessages[i].ReasoningCarry, 'fake:blob-1', 'and the provider''s reasoning blob');
        end
        else
        begin
          AssertEq(Loop.FinalMessages[i].Thinking, 'THOUGHT two', 'round 2''s thinking on its message');
          AssertEq(Loop.FinalMessages[i].ReasoningCarry, 'fake:blob-2', 'and its blob');
        end;
      end
      else
        AssertEq(Loop.FinalMessages[i].Thinking, '', 'no thinking on a user or tool message');
    end;
    AssertTrue(Rounds = 2, 'two tool rounds in the history');
    AssertEq(P.SeenCarry, '|<fake:blob-1>|<fake:blob-1><fake:blob-2>|',
             'each later request has the earlier rounds'' blobs to hand back');
    AssertTrue(not P.SeenThinking, 'and no request has thinking as message text');
  finally
    Seen.Free;
  end;

  { ---- not shown live (the default level's way): once per round, after it ---- }
  P := TFake.Create;
  Hold := P;
  P.Streams := True;
  SetLength(P.Rounds, 2);
  P.Rounds[0] := FR(['THOUGHT one a ', 'THOUGHT one b'], '', True);
  P.Rounds[1] := FR(['THOUGHT two'], 'the answer', False);
  Seen := TSeen.Create;
  try
    RunLoop(P, Seen, True, '', Loop);
    AssertTrue((P.StreamCalls = 2) and (P.ChatCalls = 0),
               'ThoughtsAfterRound: the provider is called as with no callback -- ' +
               'streamed, as every call is, with nothing passed on live');
    AssertEq(Seen.Thoughts, '^THOUGHT one a THOUGHT one b^THOUGHT two',
             'what each response thought is passed on whole, marked first');
    AssertEq(Loop.FinalThinking, 'THOUGHT two', 'and kept');
    AssertEq(P.SeenLevels, '[][]', 'the default level asks for nothing');
  finally
    Seen.Free;
  end;

  { ---- a provider that does not stream: the same ---- }
  P := TFake.Create;
  Hold := P;
  P.Streams := False;
  SetLength(P.Rounds, 2);
  P.Rounds[0] := FR(['THOUGHT one'], '', True);
  P.Rounds[1] := FR([], 'the answer', False);
  Seen := TSeen.Create;
  try
    RunLoop(P, Seen, False, 'low', Loop);
    AssertEq(Seen.Thoughts, '^THOUGHT one', 'a round that thought is shown; one that did not shows none');
    AssertEq(Loop.FinalThinking, '', 'no thinking for the answer when the model returned none');
  finally
    Seen.Free;
  end;

  { ---- nobody listening: still kept ---- }
  P := TFake.Create;
  Hold := P;
  P.Streams := True;
  SetLength(P.Rounds, 2);
  P.Rounds[0] := FR(['THOUGHT one'], '', True);
  P.Rounds[1] := FR(['THOUGHT two'], 'the answer', False);
  RunLoop(P, nil, False, 'high', Loop);
  AssertTrue((P.StreamCalls = 2) and (P.ChatCalls = 0),
             'no callback: streamed all the same, shown to nobody');
  AssertEq(Loop.FinalThinking, 'THOUGHT two', 'kept without a listener');
  AssertEq(Loop.FinalMessages[1].Thinking, 'THOUGHT one', 'on the round''s message too');

  { ---- the cap ---- }
  Big := StringOfChar('t', MaxStoredThinkingChars * 2);
  P := TFake.Create;
  Hold := P;
  P.Streams := True;
  SetLength(P.Rounds, 2);
  P.Rounds[0] := FR([Big], '', True);
  P.Rounds[1] := FR([Big], 'the answer', False);
  Seen := TSeen.Create;
  try
    RunLoop(P, Seen, False, 'high', Loop);
    AssertTrue(Length(Seen.Thoughts) = 2 * (Length(Big) + 1), 'the listener gets all of it');
    AssertTrue(Length(Loop.FinalMessages[1].Thinking) = MaxStoredThinkingChars + Length(ThinkingTruncatedMark),
               'a round''s kept thinking is cut at the cap');
    AssertTrue(Copy(Loop.FinalMessages[1].Thinking, MaxStoredThinkingChars + 1, MaxInt) = ThinkingTruncatedMark,
               'with the truncation mark');
    AssertTrue(Length(Loop.FinalThinking) = MaxStoredThinkingChars + Length(ThinkingTruncatedMark),
               'the answer''s too');
  finally
    Seen.Free;
  end;
  Hold := nil;
  WriteLn('  ok: the loop: every round''s thinking delivered and kept, capped, never in the content; the blob kept');
end;

(* A stream that thinks out loud and then fails is not the round's answer:
   what it showed is not the thinking of the retry or the fallback that
   answered. *)
procedure TestLoopFailedStream;
var
  P, F: TFake;
  Hold, HoldF: ILLMProvider;
  Seen: TSeen;
  Loop: TToolLoopResult;
begin
  { ---- (a) the retry thought nothing: nothing is kept, and the listener
         is told the round's thinking is gone ---- }
  P := TFake.Create;
  Hold := P;
  P.Streams := True;
  P.FailAt := 0;
  SetLength(P.FailThoughts, 2);
  P.FailThoughts[0] := 'STALE a ';
  P.FailThoughts[1] := 'STALE b';
  SetLength(P.Rounds, 2);
  P.Rounds[0] := FR([], 'calling', True);
  P.Rounds[1] := FR(['THOUGHT two'], 'the answer', False);
  Seen := TSeen.Create;
  try
    RunLoop(P, Seen, False, 'high', Loop);
    AssertTrue((P.StreamCalls = 3) and (P.ChatCalls = 0),
               'the failed stream, its retry (streamed too, shown to nobody), then round two''s stream');
    AssertEq(Loop.Content, 'the answer', 'the turn answers');
    AssertEq(Loop.FinalMessages[1].Thinking, '',
             'a failed stream''s thinking is not saved as the thinking of the retry that answered');
    AssertEq(Seen.Thoughts, '^STALE a +STALE b^^THOUGHT two',
             'the listener saw the stream''s thinking, then an empty first piece taking it back, then round two''s');
    AssertEq(Loop.FinalThinking, 'THOUGHT two', 'round two is its own');
  finally
    Seen.Free;
  end;

  { ---- (b) the retry thought something else: that is kept, and passed
         on marked first, in the stale thinking's place ---- }
  P := TFake.Create;
  Hold := P;
  P.Streams := True;
  P.FailAt := 0;
  SetLength(P.FailThoughts, 1);
  P.FailThoughts[0] := 'STALE';
  SetLength(P.Rounds, 2);
  P.Rounds[0] := FR(['THOUGHT real'], '', True, 'fake:blob-real');
  P.Rounds[1] := FR([], 'the answer', False);
  Seen := TSeen.Create;
  try
    RunLoop(P, Seen, False, 'high', Loop);
    AssertEq(Loop.FinalMessages[1].Thinking, 'THOUGHT real', 'the answering retry''s thinking is the round''s');
    AssertEq(Loop.FinalMessages[1].ReasoningCarry, 'fake:blob-real', 'and its reasoning blob');
    AssertEq(Seen.Thoughts, '^STALE^^THOUGHT real',
             'the stream''s thinking is taken back when the retry starts, then the retry''s is passed on');
    AssertEq(Loop.FinalThinking, '', 'the answer thought nothing');
  finally
    Seen.Free;
  end;

  { ---- (c) the answering round itself: stream fails, the retry answers
         with no thinking ---- }
  P := TFake.Create;
  Hold := P;
  P.Streams := True;
  P.FailAt := 0;
  SetLength(P.FailThoughts, 1);
  P.FailThoughts[0] := 'STALE';
  SetLength(P.Rounds, 1);
  P.Rounds[0] := FR([], 'the answer', False);
  Seen := TSeen.Create;
  try
    RunLoop(P, Seen, False, 'high', Loop);
    AssertEq(Loop.Content, 'the answer', 'the retry''s answer');
    AssertEq(Loop.FinalThinking, '', 'the answer''s thinking is not the failed stream''s');
    AssertEq(Seen.Thoughts, '^STALE^', 'and the listener is told it is gone');
  finally
    Seen.Free;
  end;

  { ---- (d) a fallback provider answers instead ---- }
  P := TFake.Create;
  Hold := P;
  P.Streams := True;
  P.FailAt := 0;
  SetLength(P.FailThoughts, 1);
  P.FailThoughts[0] := 'STALE';
  SetLength(P.Rounds, 0);
  F := TFake.Create;
  HoldF := F;
  SetLength(F.Rounds, 1);
  F.Rounds[0] := FR(['THOUGHT fallback'], 'the fallback''s answer', False);
  Seen := TSeen.Create;
  try
    RunLoop(P, Seen, False, 'high', Loop, HoldF);
    AssertEq(Loop.Content, 'the fallback''s answer', 'the fallback answers');
    AssertEq(Loop.FinalThinking, 'THOUGHT fallback', 'with its own thinking kept');
    AssertEq(Seen.Thoughts, '^STALE^^THOUGHT fallback', 'the stale thinking taken back, the fallback''s passed on');
  finally
    Seen.Free;
  end;

  { ---- (e) a stream that only thought and said nothing is asked again
         (the empty-turn retry): the second asking's answer is the round ---- }
  P := TFake.Create;
  Hold := P;
  P.Streams := True;
  SetLength(P.Rounds, 2);
  P.Rounds[0] := FR(['STALE'], '', False);
  P.Rounds[1] := FR([], 'the answer', False);
  Seen := TSeen.Create;
  try
    RunLoop(P, Seen, False, 'high', Loop);
    AssertTrue((P.StreamCalls = 1) and (P.ChatCalls = 1), 'the empty stream, then asked again');
    AssertEq(Loop.Content, 'the answer', 'the second asking answers');
    AssertEq(Loop.FinalThinking, '', 'the empty stream''s thinking is not the answer''s');
    AssertEq(Seen.Thoughts, '^STALE^', 'and is taken back');
  finally
    Seen.Free;
  end;

  { ---- a stream that answers is still its own: nothing is sent twice ---- }
  P := TFake.Create;
  Hold := P;
  P.Streams := True;
  SetLength(P.Rounds, 1);
  P.Rounds[0] := FR(['THOUGHT a ', 'THOUGHT b'], 'the answer', False);
  Seen := TSeen.Create;
  try
    RunLoop(P, Seen, False, 'high', Loop);
    AssertEq(Seen.Thoughts, '^THOUGHT a +THOUGHT b', 'a stream that answered is not passed on again');
    AssertEq(Loop.FinalThinking, 'THOUGHT a THOUGHT b', 'and is kept');
  finally
    Seen.Free;
  end;
  Hold := nil;
  HoldF := nil;
  WriteLn('  ok: the loop: a stream that thought and then failed leaves nothing behind; the retry''s or fallback''s thinking takes its place');
end;

procedure TestModelSupport;
var
  C: TConfig;

  procedure Check(const Prov, Model: string; Want: TModelThinkingSupport; const What: string);
  begin
    AssertTrue(ModelThinkingSupport(C, Prov, Model) = Want, 'ModelThinkingSupport: ' + What);
  end;

begin
  C := TConfig.Create;
  try
    C.FromJSON('{"providers":[' +
      '{"name":"oa","kind":"openai","api_key":"k","model":"gpt-4o"},' +
      '{"name":"compat","kind":"openai-compat","api_key":"k","model":"gpt-5-mini"},' +
      '{"name":"openrouter","api_key":"k","model":"some/model"},' +
      '{"name":"claude","kind":"anthropic","api_key":"k","model":"claude-sonnet-4-5"},' +
      '{"name":"gem","kind":"gemini","api_key":"k","model":"gemini-2.5-flash"},' +
      '{"name":"rl","kind":"relay","model":"anything"}]}');
    Check('oa', 'gpt-5-mini', mtsYes, 'a model the OpenAI table has an effort for');
    Check('oa', 'gpt-4o', mtsNo, 'one it has none for');
    Check('oa', '', mtsNo, 'no model named: the entry''s own');
    Check('compat', '', mtsYes, 'an openai-compat entry''s own model');
    Check('compat', 'llama-3.3-70b', mtsNo, 'an unknown model on a compatible server gets nothing');
    Check('openrouter', 'anything/at-all', mtsYes, 'any model on OpenRouter');
    Check('claude', '', mtsYes, 'a Claude model with extended thinking');
    Check('claude', 'claude-3-5-haiku-20241022', mtsNo, 'a Claude model older than it');
    Check('gem', 'gemini-2.5-pro', mtsYes, 'a Gemini model that thinks');
    Check('gem', 'gemini-1.5-flash', mtsNo, 'one that does not');
    Check('rl', 'anything', mtsUnknown, 'a relay worker maps the level itself');
    Check('nobody', 'gpt-5', mtsUnknown, 'an entry that is not configured');
    AssertTrue(ModelThinkingSupport(nil, 'oa', 'gpt-5') = mtsUnknown, 'ModelThinkingSupport: no config');
    { the answer is the request builder's: a level is sent exactly where it says yes }
    AssertTrue((OpenAIReasoningEffort('openai', 'gpt-5-mini', 'low') <> '') and
               (OpenAIReasoningEffort('openai', 'gpt-4o', 'low') = ''),
               'ModelThinkingSupport agrees with what the builder sends');
  finally
    C.Free;
  end;
end;

var
  Golden: string;
begin
  Golden := ParamStr(1);
  if Golden = '' then Golden := 'src/tests/thinking_default_golden.txt';
  TestDefaultIsByteIdentical(Golden);
  TestAnthropicModels;
  TestAnthropicLevels;
  TestAnthropicCarry;
  TestAnthropicRead;
  TestOpenAI;
  TestGemini;
  TestRelay;
  TestTypesAndConfig;
  TestModelSupport;
  if GetEnvironmentVariable('PASCLAW_HOME') <> '' then
    TestSessionStore
  else
    WriteLn('  skip: the session store checks need PASCLAW_HOME set to a scratch directory');
  TestLoop;
  TestLoopFailedStream;
  WriteLn('thinking_tests: all checks passed');
end.
