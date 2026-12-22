program limit_wrapup_tests;
(*
  The step-limit wrap-up in RunToolLoop.

  A turn that reaches MaxIterations while the model still wants tools used
  to end on a tool result: the last round's tools ran, and the model never
  read what they returned or said a word about where it had got to. Now it
  gets one more call, tools switched off, to write that down.

  What is pinned here:
    - the extra call: exactly one, tool_choice "none", the instruction as
      the last message, the tool list still declared, and a history in
      which every tool call has its result;
    - its text becomes the answer and its tokens are counted; the caller's
      text callbacks get it once, and only after it is accepted -- a
      wrap-up that is rejected or stopped shows a streaming caller nothing;
    - HitMaxIterations stays True, with WrapUpDone beside it;
    - off (the loop's own switch, config, an embedder's config) is the old
      behaviour, call for call;
    - a wrap-up that fails -- the model calls a tool anyway, an error, no
      text, an exception, a context overflow, a stop while it is written --
      is the old behaviour too, and never a second attempt;
    - a turn the operator stopped gets no wrap-up call at all;
    - a subagent hands its parent the summary and says it stopped short;
    - the notice after a summary is one line;
    - Gemini is told "no calls" in its own words.

  No network, no keys: the provider is a small ILLMProvider in this file.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes,
  PasClaw.Config,
  PasClaw.Agent.Mode,
  PasClaw.Providers.Types,
  PasClaw.Providers.Intf,
  PasClaw.Providers.Gemini,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Agent.Subagent,
  PasClaw.Tools.ToolLoop;

const
  CAP = 4;
  SUMMARY = 'Done: read the two files. Left: the patch. Next: edit main.pas line 12.';
  { What every scripted call reports, so the totals are easy to predict. }
  { What a model that ignores tool_choice none writes before its tool call. }
  TEXT_BEFORE_TOOL = 'Let me just check one more file first.';
  IN_PER_CALL  = 10;
  OUT_PER_CALL = 5;

procedure Fail_(const Msg: string);
begin WriteLn('FAIL: ' + Msg); Halt(1); end;

procedure AssertTrue(Cond: Boolean; const Msg: string);
begin if not Cond then Fail_(Msg); end;

procedure AssertEqS(const Got, Want, Msg: string);
begin
  if Got <> Want then
    Fail_(Msg + ' (got "' + Got + '", want "' + Want + '")');
end;

procedure AssertEqI(Got, Want: Integer; const Msg: string);
begin
  if Got <> Want then
    Fail_(Format('%s (got %d, want %d)', [Msg, Got, Want]));
end;

function Has(const Hay, Needle: string): Boolean;
begin Result := Pos(Needle, Hay) > 0; end;

(* Every assistant tool call is answered by a tool message before the next
   message that is not a tool result. The rule all four wire formats share,
   and the one a limit stop is most likely to break. *)
function HistoryValid(const M: array of TMessage; out Why: string): Boolean;
var
  i, j, k: Integer;
  Found: Boolean;
begin
  Why := '';
  for i := 0 to High(M) do
    if (M[i].Role = mrAssistant) and (Length(M[i].ToolCalls) > 0) then
      for j := 0 to High(M[i].ToolCalls) do
      begin
        Found := False;
        k := i + 1;
        while (k <= High(M)) and (M[k].Role = mrTool) do
        begin
          if M[k].ToolCallId = M[i].ToolCalls[j].Id then Found := True;
          Inc(k);
        end;
        if not Found then
        begin
          Why := 'tool call ' + M[i].ToolCalls[j].Id + ' has no result';
          Exit(False);
        end;
      end;
  Result := True;
end;

(* ----- The scripted model. It asks for a tool on every call that lets it;
   what it does on a call with tools switched off is the case under test.
   It records what each call was sent. ----- *)
type
  TWrapMode = (wmSummary, wmToolAnyway, wmError, wmOverflow, wmEmpty, wmRaise);

  TScriptProvider = class(TInterfacedObject, ILLMProvider)
  public
    Mode: TWrapMode;
    Streams: Boolean;
    AnswerAtCall: Integer;         { > 0: that call is a plain answer, no tool }
    Calls: Integer;
    WrapCalls: Integer;            { calls that arrived with tools off }
    LastChoice: string;            { tool_choice of the last call }
    LastToolCount: Integer;        { tools declared on the last call }
    LastUserText: string;          { the last message of the last call }
    LastRole: TMsgRole;
    LastValid: Boolean;            { was the last call's history valid? }
    LastWhy: string;
    ChoiceBeforeWrap: string;      { tool_choice of the ordinary calls }
    function Answer(const Messages: array of TMessage;
                    const Tools: array of TToolDefinition;
                    const Options: TChatOptions): TLLMResponse;
    function Chat(const Messages: array of TMessage;
                  const Tools: array of TToolDefinition;
                  const Model: string;
                  const Options: TChatOptions): TLLMResponse;
    function GetDefaultModel: string;
    function GetName: string;
    function SupportsThinking: Boolean;
    function SupportsNativeSearch: Boolean;
    function SupportsStreaming: Boolean;
    function ChatStream(const Messages: array of TMessage;
                        const Tools: array of TToolDefinition;
                        const Model: string;
                        const Options: TChatOptions;
                        OnChunk: TStreamCallback): TLLMResponse;
  end;

function TScriptProvider.GetDefaultModel: string; begin Result := 'fake'; end;
function TScriptProvider.GetName: string;         begin Result := 'fake'; end;
function TScriptProvider.SupportsThinking: Boolean;     begin Result := False; end;
function TScriptProvider.SupportsNativeSearch: Boolean; begin Result := False; end;
function TScriptProvider.SupportsStreaming: Boolean;    begin Result := Streams; end;

function TScriptProvider.Answer(const Messages: array of TMessage;
                                const Tools: array of TToolDefinition;
                                const Options: TChatOptions): TLLMResponse;
var
  WantsTool: Boolean;
begin
  Inc(Calls);
  LastChoice    := Options.ToolChoice;
  LastToolCount := Length(Tools);
  LastUserText  := '';
  LastRole      := mrSystem;
  if Length(Messages) > 0 then
  begin
    LastRole     := Messages[High(Messages)].Role;
    LastUserText := Messages[High(Messages)].Content;
  end;
  LastValid := HistoryValid(Messages, LastWhy);

  Result := Default(TLLMResponse);
  Result.StatusCode := 200;
  Result.Usage.InputTokens  := IN_PER_CALL;
  Result.Usage.OutputTokens := OUT_PER_CALL;

  WantsTool := True;
  if (AnswerAtCall > 0) and (Calls = AnswerAtCall) then
  begin
    Result.Content := 'all done';
    Result.FinishReason := 'stop';
    Exit;
  end;
  if Options.ToolChoice = 'none' then
  begin
    Inc(WrapCalls);
    case Mode of
      wmSummary:
        begin
          Result.Content := SUMMARY;
          Result.FinishReason := 'stop';
          Exit;
        end;
      wmToolAnyway:
        begin
          { Ignores the setting: writes some text, then asks for a tool. }
          Result.Content := TEXT_BEFORE_TOOL;
          SetLength(Result.ToolCalls, 1);
          Result.ToolCalls[0].Id             := 'c' + IntToStr(Calls);
          Result.ToolCalls[0].Kind           := 'function';
          Result.ToolCalls[0].Func.Name      := 'fake_note';
          Result.ToolCalls[0].Func.Arguments := '{}';
          Result.FinishReason := 'tool_calls';
          Exit;
        end;
      wmError:
        begin
          Result.StatusCode := 500;
          Result.Content := 'upstream is down';
          Exit;
        end;
      wmOverflow:
        begin
          Result.StatusCode := 400;
          Result.Content := 'prompt is too long: 250000 tokens > 200000 maximum';
          Exit;
        end;
      wmEmpty:
        begin
          Result.Content := '   ';
          Result.FinishReason := 'stop';
          Exit;
        end;
      wmRaise:
        raise Exception.Create('socket fell over');
    end;
  end
  else
    ChoiceBeforeWrap := Options.ToolChoice;

  if WantsTool then
  begin
    Result.Content := 'thinking';
    SetLength(Result.ToolCalls, 1);
    Result.ToolCalls[0].Id             := 'c' + IntToStr(Calls);
    Result.ToolCalls[0].Kind           := 'function';
    Result.ToolCalls[0].Func.Name      := 'fake_note';
    Result.ToolCalls[0].Func.Arguments := '{}';
    Result.FinishReason := 'tool_calls';
  end;
end;

function TScriptProvider.Chat(const Messages: array of TMessage;
                              const Tools: array of TToolDefinition;
                              const Model: string;
                              const Options: TChatOptions): TLLMResponse;
begin
  Result := Answer(Messages, Tools, Options);
end;

(* Streams the text in two pieces, the way a real provider would. *)
function TScriptProvider.ChatStream(const Messages: array of TMessage;
                                    const Tools: array of TToolDefinition;
                                    const Model: string;
                                    const Options: TChatOptions;
                                    OnChunk: TStreamCallback): TLLMResponse;
var
  C: TStreamChunk;
  Half: Integer;
begin
  Result := Answer(Messages, Tools, Options);
  if (Result.Content = '') or not Assigned(OnChunk) then Exit;
  Half := Length(Result.Content) div 2;
  C := Default(TStreamChunk);
  C.Kind := 'text';
  C.Text := Copy(Result.Content, 1, Half);
  OnChunk(C);
  C.Text := Copy(Result.Content, Half + 1, MaxInt);
  OnChunk(C);
end;

(* ----- What the caller's callbacks were handed. ----- *)
type
  TSink = class
  public
    Texts: TStringList;      { one entry per OnText }
    Round: string;           { the deltas of the round being written }
    AllDeltas: string;       { every delta of the turn, in order }
    Rounds: Integer;         { how many rounds of deltas began }
    constructor Create;
    destructor Destroy; override;
    procedure OnText(const S: string);
    procedure OnDelta(const Delta: string; First: Boolean);
  end;

constructor TSink.Create;
begin inherited Create; Texts := TStringList.Create; end;

destructor TSink.Destroy;
begin Texts.Free; inherited; end;

procedure TSink.OnText(const S: string);
begin Texts.Add(S); end;

procedure TSink.OnDelta(const Delta: string; First: Boolean);
begin
  if First then begin Round := ''; Inc(Rounds); end;
  Round := Round + Delta;
  AllDeltas := AllDeltas + Delta;
end;

type
  TBrake = class
  public
    Asked, TripAfter: Integer;
    function Cancel: Boolean;
  end;

function TBrake.Cancel: Boolean;
begin
  Result := Asked >= TripAfter;
  Inc(Asked);
end;

var
  GToolRuns: Integer = 0;

function HandleFakeNote(const A: string; out E: string): string;
begin
  E := '';
  Inc(GToolRuns);
  Result := 'noted';
end;

function MakeRegistry: TToolRegistry;
var
  T: TTool;
begin
  Result := TToolRegistry.Create;
  T := Default(TTool);
  T.Name        := 'fake_note';
  T.Description := 'write a note';
  T.Schema      := '{"type":"object"}';
  T.Handler     := HandleFakeNote;
  T.HandlerObj  := nil;
  T.IsCore      := False;
  T.Category    := tcReadOnly;
  Result.Register(T);
end;

function BaseConfig(Reg: TToolRegistry; Prov: ILLMProvider): TToolLoopConfig;
begin
  Result := Default(TToolLoopConfig);
  Result.Provider      := Prov;
  Result.Registry      := Reg;
  Result.Model         := 'fake';
  Result.MaxIterations := CAP;
  Result.Mode          := pmBuild;
end;

(* Run one capped turn and hand back what happened. *)
procedure RunCapped(Prov: TScriptProvider; var Cfg: TToolLoopConfig;
                    out Loop: TToolLoopResult);
var
  Msgs: array of TMessage;
begin
  GToolRuns := 0;
  SetLength(Msgs, 1);
  Msgs[0] := MakeMessage(mrUser, 'fix the bug in main.pas');
  AssertTrue(RunToolLoop(Cfg, Msgs, Loop), 'a capped turn is still a successful call');
end;

(* The old outcome, field for field: what a limit stop looked like before
   there was a wrap-up, and what every off or failed case must still be. *)
procedure AssertOldBehaviour(const Loop: TToolLoopResult; const What: string);
var
  Notice: string;
begin
  AssertTrue(Loop.HitMaxIterations, What + ': still a limit stop');
  AssertTrue(not Loop.WrapUpDone, What + ': no summary claimed');
  AssertTrue(not Loop.Cancelled, What + ': not a cancel');
  AssertEqS(Loop.Content, 'thinking', What + ': content is the last tool-calling reply');
  AssertEqI(Loop.Iterations, CAP, What + ': iterations');
  AssertEqI(Length(Loop.PendingToolNames), 1, What + ': pending tool names kept');
  AssertEqI(GToolRuns, CAP, What + ': the tool ran once a round and no more');
  Notice := FormatMaxIterNotice(Loop, CAP, '--max-iter', True);
  AssertTrue(Has(Notice, '[stopped: hit the tool-call limit of 4 iteration(s)'),
    What + ': the long notice');
  AssertTrue(Has(Notice, 'It was mid-way through: fake_note.'),
    What + ': the notice still names what it was doing');
end;

(* ----- limit hit -> one extra call, tools off -> its text is the answer ----- *)
procedure TestWrapUpAtTheLimit;
var
  Reg: TToolRegistry;
  Prov: TScriptProvider;
  IProv: ILLMProvider;
  Sink: TSink;
  Cfg: TToolLoopConfig;
  Loop: TToolLoopResult;
  Why: string;
  i: Integer;
begin
  Reg := MakeRegistry;
  Prov := TScriptProvider.Create;
  IProv := Prov;
  Sink := TSink.Create;
  try
    Cfg := BaseConfig(Reg, IProv);
    Cfg.OnText := Sink.OnText;
    RunCapped(Prov, Cfg, Loop);

    AssertEqI(Prov.Calls, CAP + 1, 'exactly one call beyond the limit');
    AssertEqI(Prov.WrapCalls, 1, 'and only that one had tools off');
    AssertEqS(Prov.LastChoice, 'none', 'the wrap-up call says tool_choice none');
    AssertEqS(Prov.ChoiceBeforeWrap, '', 'the ordinary calls were left alone');
    AssertEqI(Prov.LastToolCount, 1,
      'the tool list is still declared: the history holds calls to it');
    AssertTrue(Prov.LastRole = mrUser, 'the instruction is a user message');
    AssertEqS(Prov.LastUserText, LimitWrapUpInstruction,
      'and it is the last thing the model reads, word for word');
    AssertTrue(Prov.LastValid,
      'every tool call on the wrap-up request has its result: ' + Prov.LastWhy);

    AssertEqS(Loop.Content, SUMMARY, 'the summary is the answer');
    AssertTrue(Loop.HitMaxIterations, 'the turn is still flagged unfinished');
    AssertTrue(Loop.WrapUpDone, 'and says a summary was written');
    AssertTrue(not Loop.Cancelled, 'not a cancel');
    AssertEqI(Loop.Iterations, CAP, 'the wrap-up is not counted as a step');
    AssertEqI(GToolRuns, CAP, 'no tool ran for the wrap-up');
    AssertEqI(Integer(Loop.ToolCallsDispatched), CAP, 'dispatch count unchanged');
    AssertEqI(Length(Loop.PendingToolNames), 1, 'what it was doing is still recorded');
    AssertEqS(Loop.PendingToolNames[0], 'fake_note', 'by name');
    AssertTrue(Length(Loop.LastResp.ToolCalls) > 0,
      'LastResp stays the tool-calling reply -- the gateway reads a limit ' +
      'stop off its pending calls');

    { The history handed back: valid, and without the instruction. }
    AssertTrue(HistoryValid(Loop.FinalMessages, Why), 'final history valid: ' + Why);
    AssertTrue(Loop.FinalMessages[High(Loop.FinalMessages)].Role = mrTool,
      'it ends on the last tool result; the caller adds the answer');
    for i := 0 to High(Loop.FinalMessages) do
      AssertTrue(not Has(Loop.FinalMessages[i].Content, '[step limit reached]'),
        'the instruction is not kept in the history');

    { Delivered like any round's text: OnText, once, after the CAP rounds. }
    AssertEqI(Sink.Texts.Count, CAP + 1, 'one OnText per round plus the summary');
    AssertEqS(Sink.Texts[CAP], SUMMARY, 'the last one is the summary');

    { usage is counted }
    AssertEqI(Loop.TotalUsage.InputTokens, (CAP + 1) * IN_PER_CALL,
      'input tokens include the wrap-up call');
    AssertEqI(Loop.TotalUsage.OutputTokens, (CAP + 1) * OUT_PER_CALL,
      'output tokens include the wrap-up call');
  finally
    Sink.Free;
    Reg.Free;
  end;
  WriteLn('  ok: limit hit -> one tools-off call -> its text is the answer');
end;

(* ----- a streaming caller: nothing of the wrap-up is shown until it is
   accepted, and then it is shown exactly once -----

   The wrap-up call used to be streamed straight through OnTextDelta. Text
   that arrived before the model went on to call a tool, or before the
   operator pressed Stop, had already reached the user by the time the
   answer was thrown away -- on screen, and in neither Loop.Content nor the
   saved conversation. *)
procedure TestStreamingCallerSeesOnlyAnAcceptedWrapUp;
var
  Reg: TToolRegistry;
  Prov: TScriptProvider;
  IProv: ILLMProvider;
  Sink: TSink;
  Brake: TBrake;
  Cfg: TToolLoopConfig;
  Loop: TToolLoopResult;
begin
  { accepted: delivered once, as deltas, and not again whole }
  Reg := MakeRegistry;
  Prov := TScriptProvider.Create;
  Prov.Streams := True;
  IProv := Prov;
  Sink := TSink.Create;
  try
    Cfg := BaseConfig(Reg, IProv);
    Cfg.OnText := Sink.OnText;
    Cfg.OnTextDelta := Sink.OnDelta;
    RunCapped(Prov, Cfg, Loop);
    AssertEqI(Prov.Calls, CAP + 1, 'one wrap-up call');
    AssertTrue(Loop.WrapUpDone, 'summary written');
    AssertEqS(Sink.Round, SUMMARY, 'the last round of deltas is the summary');
    AssertEqI(Sink.Rounds, CAP + 1, 'it is a round of its own, after the steps');
    AssertTrue(Pos(SUMMARY, Sink.AllDeltas) > 0, 'the summary is in what was streamed');
    AssertEqI(Length(Sink.AllDeltas) - Length(StringReplace(Sink.AllDeltas, SUMMARY, '', [rfReplaceAll])),
              Length(SUMMARY), 'exactly once');
    AssertEqI(Sink.Texts.Count, 0,
      'and it is not sent a second time whole through OnText');
  finally
    Sink.Free;
    Reg.Free;
  end;

  { text, then a tool call despite tool_choice none: nothing delivered }
  Reg := MakeRegistry;
  Prov := TScriptProvider.Create;
  Prov.Streams := True;
  Prov.Mode := wmToolAnyway;
  IProv := Prov;
  Sink := TSink.Create;
  try
    Cfg := BaseConfig(Reg, IProv);
    Cfg.OnText := Sink.OnText;
    Cfg.OnTextDelta := Sink.OnDelta;
    RunCapped(Prov, Cfg, Loop);
    AssertEqI(Prov.WrapCalls, 1, 'tool anyway: the wrap-up was tried');
    AssertOldBehaviour(Loop, 'streaming, tool anyway');
    AssertTrue(Pos(TEXT_BEFORE_TOOL, Sink.AllDeltas) = 0,
      'tool anyway: the rejected call''s text never reached the delta callback');
    AssertEqI(Sink.Rounds, CAP, 'tool anyway: no round of deltas beyond the steps');
    AssertEqI(Sink.Texts.Count, 0, 'tool anyway: nothing through OnText either');
    AssertTrue(Pos(TEXT_BEFORE_TOOL, Loop.Content) = 0, 'tool anyway: nor is it the content');
  finally
    Sink.Free;
    Reg.Free;
  end;

  { the operator stops while the summary is written: nothing delivered }
  Reg := MakeRegistry;
  Prov := TScriptProvider.Create;
  Prov.Streams := True;
  IProv := Prov;
  Sink := TSink.Create;
  Brake := TBrake.Create;
  Brake.TripAfter := CAP * 2;
  try
    Cfg := BaseConfig(Reg, IProv);
    Cfg.OnText := Sink.OnText;
    Cfg.OnTextDelta := Sink.OnDelta;
    Cfg.ShouldCancel := Brake.Cancel;
    RunCapped(Prov, Cfg, Loop);
    AssertEqI(Prov.WrapCalls, 1, 'stopped: the wrap-up call was made');
    AssertOldBehaviour(Loop, 'streaming, stopped during the wrap-up');
    AssertTrue(Pos(SUMMARY, Sink.AllDeltas) = 0,
      'stopped: the dropped summary never reached the delta callback');
    AssertEqI(Sink.Rounds, CAP, 'stopped: no round of deltas beyond the steps');
    AssertEqI(Sink.Texts.Count, 0, 'stopped: nothing through OnText either');
  finally
    Brake.Free;
    Sink.Free;
    Reg.Free;
  end;
  WriteLn('  ok: a streaming caller sees an accepted wrap-up once, and nothing of a ' +
          'rejected or stopped one');
end;

(* ----- wrap-up disabled -> old behaviour, three ways to say so ----- *)
procedure TestDisabled;
var
  Reg: TToolRegistry;
  Prov: TScriptProvider;
  IProv: ILLMProvider;
  Cfg: TToolLoopConfig;
  Loop: TToolLoopResult;
  Emb: TConfig;
begin
  { the loop's own switch }
  Reg := MakeRegistry;
  Prov := TScriptProvider.Create;
  IProv := Prov;
  try
    Cfg := BaseConfig(Reg, IProv);
    Cfg.DisableLimitWrapUp := True;
    RunCapped(Prov, Cfg, Loop);
    AssertEqI(Prov.Calls, CAP, 'loop switch: no call beyond the limit');
    AssertEqI(Prov.WrapCalls, 0, 'loop switch: nothing with tools off');
    AssertOldBehaviour(Loop, 'loop switch');
    AssertEqI(Loop.TotalUsage.InputTokens, CAP * IN_PER_CALL, 'loop switch: usage as before');
  finally
    Reg.Free;
  end;

  { max_iterations_wrapup: false, as LoadConfig applies it }
  Reg := MakeRegistry;
  Prov := TScriptProvider.Create;
  IProv := Prov;
  try
    AssertTrue(LimitWrapUpEnabled, 'on until a config says otherwise');
    SetLimitWrapUpEnabled(False);
    try
      Cfg := BaseConfig(Reg, IProv);
      RunCapped(Prov, Cfg, Loop);
    finally
      SetLimitWrapUpEnabled(True);
    end;
    AssertEqI(Prov.Calls, CAP, 'config off: no call beyond the limit');
    AssertOldBehaviour(Loop, 'config off');
  finally
    Reg.Free;
  end;

  { an embedder's in-memory config wins over the process-wide setting }
  Reg := MakeRegistry;
  Prov := TScriptProvider.Create;
  IProv := Prov;
  Emb := TConfig.Create;
  try
    AssertTrue(Emb.MaxIterationsWrapUp, 'a fresh config has it on');
    Emb.MaxIterationsWrapUp := False;
    Cfg := BaseConfig(Reg, IProv);
    Cfg.ActiveConfig := Emb;
    RunCapped(Prov, Cfg, Loop);
    AssertEqI(Prov.Calls, CAP, 'embedder config off: no call beyond the limit');
    AssertOldBehaviour(Loop, 'embedder config off');
  finally
    Emb.Free;
    Reg.Free;
  end;
  WriteLn('  ok: disabled (loop switch / config / embedder config) -> old behaviour');
end;

(* ----- the config key round-trips, and only the opt-out is written ----- *)
procedure TestConfigKey;
var
  C: TConfig;
  J: string;
begin
  C := TConfig.Create;
  try
    AssertTrue(not Has(C.ToJSON, 'max_iterations_wrapup'),
      'the default is not written out');
    C.FromJSON('{"max_iterations_wrapup": false}');
    AssertTrue(not C.MaxIterationsWrapUp, 'false is read');
    J := C.ToJSON;
    AssertTrue(Has(J, '"max_iterations_wrapup"'), 'and written back');
  finally
    C.Free;
  end;
  C := TConfig.Create;
  try
    C.FromJSON(J);
    AssertTrue(not C.MaxIterationsWrapUp, 'and survives the round trip');
  finally
    C.Free;
  end;
  WriteLn('  ok: max_iterations_wrapup reads, writes and round-trips');
end;

(* ----- wrap-up failure -> old behaviour, one attempt ----- *)
procedure TestFailureFallsBack;
const
  Names: array[TWrapMode] of string =
    ('summary', 'the model calls a tool anyway', 'a provider error',
     'a context overflow', 'no text', 'an exception');
var
  Reg: TToolRegistry;
  Prov: TScriptProvider;
  IProv: ILLMProvider;
  Sink: TSink;
  Cfg: TToolLoopConfig;
  Loop: TToolLoopResult;
  M: TWrapMode;
  Why: string;
begin
  for M := wmToolAnyway to wmRaise do
  begin
    Reg := MakeRegistry;
    Prov := TScriptProvider.Create;
    Prov.Mode := M;
    IProv := Prov;
    Sink := TSink.Create;
    try
      Cfg := BaseConfig(Reg, IProv);
      Cfg.OnText := Sink.OnText;
      { Compaction, retries and fallbacks all on: none of them may turn a
        failed wrap-up into a second one. }
      Cfg.CompactEnabled := True;
      Cfg.ProviderRetryAttempts := 3;
      Cfg.ProviderRetryBackoffMs := 1;
      SetLength(Cfg.Fallbacks, 1);
      Cfg.Fallbacks[0] := IProv;
      RunCapped(Prov, Cfg, Loop);

      AssertEqI(Prov.WrapCalls, 1, Names[M] + ': the wrap-up is tried exactly once');
      AssertEqI(Prov.Calls, CAP + 1, Names[M] + ': and nothing is retried after it');
      AssertOldBehaviour(Loop, Names[M]);
      AssertEqI(Sink.Texts.Count, CAP,
        Names[M] + ': nothing from the failed call is shown as text');
      AssertTrue(HistoryValid(Loop.FinalMessages, Why), Names[M] + ': history valid: ' + Why);
      AssertTrue(Loop.FinalMessages[High(Loop.FinalMessages)].Role = mrTool,
        Names[M] + ': the refused tool call is not in the history');
      { The tokens of a call that answered were spent, summary or not. }
      if M in [wmToolAnyway, wmError, wmOverflow, wmEmpty] then
        AssertEqI(Loop.TotalUsage.InputTokens, (CAP + 1) * IN_PER_CALL,
          Names[M] + ': its tokens are still counted')
      else
        AssertEqI(Loop.TotalUsage.InputTokens, CAP * IN_PER_CALL,
          Names[M] + ': a call that never answered adds nothing');
    finally
      Sink.Free;
      Reg.Free;
    end;
  end;
  WriteLn('  ok: a failed wrap-up (tool call / error / overflow / empty / exception) ' +
          '-> old behaviour, tried once');
end;

(* ----- a user stop -> no wrap-up ----- *)
procedure TestStopGetsNoWrapUp;
var
  Reg: TToolRegistry;
  Prov: TScriptProvider;
  IProv: ILLMProvider;
  Brake: TBrake;
  Cfg: TToolLoopConfig;
  Loop: TToolLoopResult;
begin
  { Stopped at the last boundary of the last round: the very place a
    wrap-up would otherwise start. }
  Reg := MakeRegistry;
  Prov := TScriptProvider.Create;
  IProv := Prov;
  Brake := TBrake.Create;
  Brake.TripAfter := CAP * 2 - 1;
  try
    Cfg := BaseConfig(Reg, IProv);
    Cfg.ShouldCancel := Brake.Cancel;
    RunCapped(Prov, Cfg, Loop);
    AssertTrue(Loop.Cancelled, 'the turn was stopped');
    AssertTrue(not Loop.HitMaxIterations, 'a stop is not a limit stop');
    AssertTrue(not Loop.WrapUpDone, 'no summary');
    AssertEqI(Prov.Calls, CAP, 'no call after the stop');
    AssertEqI(Prov.WrapCalls, 0, 'and none with tools off');
  finally
    Brake.Free;
    Reg.Free;
  end;

  { Stopped earlier: the same, with fewer calls. }
  Reg := MakeRegistry;
  Prov := TScriptProvider.Create;
  IProv := Prov;
  Brake := TBrake.Create;
  Brake.TripAfter := 3;   { boundary 2 of round 2 }
  try
    Cfg := BaseConfig(Reg, IProv);
    Cfg.ShouldCancel := Brake.Cancel;
    RunCapped(Prov, Cfg, Loop);
    AssertTrue(Loop.Cancelled, 'stopped mid-turn');
    AssertEqI(Prov.Calls, 2, 'two rounds, then nothing');
    AssertEqI(Prov.WrapCalls, 0, 'no wrap-up for a stopped turn');
  finally
    Brake.Free;
    Reg.Free;
  end;

  { Stopped while the summary was being written: it is dropped, and the
    turn is the plain limit stop. }
  Reg := MakeRegistry;
  Prov := TScriptProvider.Create;
  IProv := Prov;
  Brake := TBrake.Create;
  Brake.TripAfter := CAP * 2;   { the first ask after both boundaries of every round }
  try
    Cfg := BaseConfig(Reg, IProv);
    Cfg.ShouldCancel := Brake.Cancel;
    RunCapped(Prov, Cfg, Loop);
    AssertEqI(Prov.WrapCalls, 1, 'the wrap-up call was made');
    AssertOldBehaviour(Loop, 'stopped during the wrap-up');
  finally
    Brake.Free;
    Reg.Free;
  end;
  WriteLn('  ok: a stopped turn gets no wrap-up; a stop during it drops the summary');
end;

(* ----- a turn that finishes inside its budget is untouched ----- *)
procedure TestCleanFinishUntouched;
var
  Reg: TToolRegistry;
  Prov: TScriptProvider;
  IProv: ILLMProvider;
  Cfg: TToolLoopConfig;
  Loop: TToolLoopResult;
begin
  Reg := MakeRegistry;
  Prov := TScriptProvider.Create;
  Prov.AnswerAtCall := CAP;   { tool rounds, then a plain answer on the LAST allowed step }
  IProv := Prov;
  try
    Cfg := BaseConfig(Reg, IProv);
    RunCapped(Prov, Cfg, Loop);
    AssertEqI(Prov.Calls, CAP, 'answering on the last step costs no extra call');
    AssertEqI(Prov.WrapCalls, 0, 'nothing with tools off');
    AssertTrue(not Loop.HitMaxIterations, 'not a limit stop');
    AssertTrue(not Loop.WrapUpDone, 'no summary');
    AssertEqS(Loop.Content, 'all done', 'its own answer');
    AssertEqS(FormatMaxIterNotice(Loop, CAP, '--max-iter', True), '', 'and no notice');
  finally
    Reg.Free;
  end;
  WriteLn('  ok: a turn that answers on its last step is left alone');
end;

(* ----- the notice after a summary is one line ----- *)
procedure TestShortNotice;
var
  Loop: TToolLoopResult;
  S: string;
begin
  Loop := Default(TToolLoopResult);
  Loop.HitMaxIterations := True;
  Loop.WrapUpDone := True;
  Loop.Content := SUMMARY;
  Loop.Iterations := 25;
  Loop.LedgerSummary := 'Files written: a.pas';
  SetLength(Loop.PendingToolNames, 1);
  Loop.PendingToolNames[0] := 'fs_write';

  S := FormatMaxIterNotice(Loop, 25, '`--max-iter` on `pasclaw serve`', True);
  AssertEqS(S, '[stopped at the 25-step limit -- reply "continue" to carry on, ' +
               'or raise the limit (`--max-iter` on `pasclaw serve`)]',
    'resumable: one line, the stop and the two ways on');
  AssertTrue(not Has(S, #10), 'one line');
  AssertTrue(not Has(S, 'Files written'), 'the summary covers what was done');

  S := FormatMaxIterNotice(Loop, 25, '', True);
  AssertEqS(S, '[stopped at the 25-step limit -- reply "continue" to carry on]',
    'no raise clause when the caller has none');

  S := FormatMaxIterNotice(Loop, 25, '--max-iterations N', False);
  AssertEqS(S, '[stopped at the 25-step limit -- this turn does not carry ' +
               'over; raise the limit (--max-iterations N) and re-run to finish]',
    'stateless: no continue to promise');
  AssertTrue(not Has(S, 'continue'), 'and it does not offer one');

  { What a subagent hands its parent: the summary, then that it stopped. }
  S := LoopResultText(Loop);
  AssertTrue(Copy(S, 1, Length(SUMMARY)) = SUMMARY, 'the summary comes first');
  AssertTrue(Has(S, '[stopped at the 25-step limit before finishing'),
    'then the line that says it is unfinished');

  { Without a summary, both are what they were. }
  Loop.WrapUpDone := False;
  AssertTrue(Has(FormatMaxIterNotice(Loop, 25, '', True), '[stopped: hit the tool-call limit'),
    'no summary: the long notice');
  AssertEqS(LoopResultText(Loop), SUMMARY, 'no summary: LoopResultText adds nothing');
  WriteLn('  ok: the notice after a summary is one line; LoopResultText marks it unfinished');
end;

(* ----- a subagent returns the summary ----- *)
procedure TestSubagentReturnsSummary;
var
  Parent: TToolRegistry;
  Prov: TScriptProvider;
  Ctx: TSubagentContext;
  Specs: TSubagentSpecArray;
  Tool: TSpawnTool;
  T: TTool;
  Err, Res: string;
begin
  Parent := TToolRegistry.Create;
  T := Default(TTool);
  T.Name        := 'fake_note';
  T.Description := 'write a note';
  T.Schema      := '{"type":"object"}';
  T.Handler     := HandleFakeNote;
  T.Category    := tcReadOnly;
  Parent.Register(T);

  Prov := TScriptProvider.Create;
  Ctx := Default(TSubagentContext);
  Ctx.Provider := Prov;
  Ctx.ParentRegistry := Parent;
  Ctx.DefaultModel := 'fake';

  SetLength(Specs, 1);
  Specs[0].Name    := 'general-purpose';
  Specs[0].Tools   := ['*'];
  Specs[0].MaxIter := 3;

  Tool := TSpawnTool.Create(Ctx, Specs);
  try
    GToolRuns := 0;
    Res := Tool.Run('{"agent":"general-purpose","prompt":"look into it"}', Err);
    AssertEqS(Err, '', 'a subagent that hit its limit is not an error');
    AssertEqI(Prov.Calls, 4, 'three steps and the wrap-up');
    AssertEqI(GToolRuns, 3, 'its tool ran three times');
    AssertTrue(Copy(Res, 1, Length(SUMMARY)) = SUMMARY,
      'the parent reads the subagent''s own summary first');
    AssertTrue(Has(Res, '[stopped at the 3-step limit before finishing'),
      'and is told it did not finish');
    AssertTrue(not Has(Res, '(no final answer'), 'not the no-answer note');
  finally
    Tool.Free;
    Parent.Free;
  end;
  WriteLn('  ok: a subagent returns its summary plus the limit line');
end;

(* ----- Gemini: tool_choice none in its own words ----- *)
procedure TestGeminiNone;
var
  Msgs: array of TMessage;
  Tools: array of TToolDefinition;
  Opts: TChatOptions;
  Body: string;
begin
  SetLength(Msgs, 1);
  Msgs[0] := MakeMessage(mrUser, 'hi');
  SetLength(Tools, 1);
  Tools[0] := Default(TToolDefinition);
  Tools[0].Name := 'fake_note';
  Tools[0].Description := 'write a note';
  Tools[0].Schema := '{"type":"object"}';

  Opts := DefaultChatOptions;
  Body := BuildRequest(Msgs, Tools, 'gemini-x', Opts);
  AssertTrue(not Has(Body, 'function_calling_config'), 'nothing sent by default');

  Opts.ToolChoice := 'none';
  Body := BuildRequest(Msgs, Tools, 'gemini-x', Opts);
  AssertTrue(Has(Body, '"function_calling_config"'), 'none: a function calling config');
  AssertTrue(Has(StringReplace(Body, ' ', '', [rfReplaceAll]), '"function_calling_config":{"mode":"NONE"}'), 'none: mode NONE (' + Body + ')');
  AssertTrue(Has(Body, 'functionDeclarations'), 'none: the declarations stay');

  Opts.ToolChoice := 'required';
  Body := BuildRequest(Msgs, Tools, 'gemini-x', Opts);
  AssertTrue(not Has(Body, 'function_calling_config'), 'the other values are still not sent');

  SetLength(Tools, 0);
  Opts.ToolChoice := 'none';
  Body := BuildRequest(Msgs, Tools, 'gemini-x', Opts);
  AssertTrue(not Has(Body, 'function_calling_config'), 'no tools, nothing to switch off');
  WriteLn('  ok: Gemini sends mode NONE for tool_choice none');
end;

begin
  TestWrapUpAtTheLimit;
  TestStreamingCallerSeesOnlyAnAcceptedWrapUp;
  TestDisabled;
  TestConfigKey;
  TestFailureFallsBack;
  TestStopGetsNoWrapUp;
  TestCleanFinishUntouched;
  TestShortNotice;
  TestSubagentReturnsSummary;
  TestGeminiNone;
  WriteLn('PASS');
end.
