program compact_window_tests;
(*
  The tool loop compacts by the model's context window, not a fixed 80K.

  Through RunToolLoop with a fake provider that answers the summariser
  and the turn, counting each:

    - a model whose provider list says 200K (a cached model list) is not
      compacted at ~100K -- the old fixed 80K did -- and is at ~165K;
    - the config's context_window beats the list: 128K compacts at
      ~110K;
    - with no window known it is 80K, as before;
    - an overflow refusal that states the limit is remembered for the
      model: the loop compacts and retries, KnownContextWindow reports
      the limit as learned, and ResolveLoopCompactOptions -- what the
      next turn and /v1/context use -- compacts below it from then on,
      even where the config claimed a bigger window.

  PASCLAW_HOME must point at a scratch home: the test writes a model
  list into its cache/models/.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils,
  PasClaw.Config,
  PasClaw.Providers.Intf,
  PasClaw.Providers.Types,
  PasClaw.Providers.Models,
  PasClaw.Agent.Compact,
  PasClaw.Agent.Mode,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.ToolLoop;

var Failures: Integer = 0;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if Cond then WriteLn('  ok   ', Msg)
  else begin WriteLn('  FAIL ', Msg); Inc(Failures); end;
end;

type
  { Answers the summariser with a short record and the turn with "done".
    OverflowFirst: the first turn call is refused with OverflowText. }
  TFakeProvider = class(TInterfacedObject, ILLMProvider)
  public
    TurnCalls, SummaryCalls, FlushCalls: Integer;
    OverflowFirst: Boolean;
    EntryName: string;   { what GetName answers; 'fake' when empty }
    OverflowText: string;
    function Chat(const Messages: array of TMessage;
                  const Tools:    array of TToolDefinition;
                  const Model:    string;
                  const Options:  TChatOptions): TLLMResponse;
    function GetDefaultModel: string;
    function GetName: string;
    function SupportsThinking: Boolean;
    function SupportsNativeSearch: Boolean;
    function SupportsStreaming: Boolean;
    function ChatStream(const Messages: array of TMessage;
                        const Tools:    array of TToolDefinition;
                        const Model:    string;
                        const Options:  TChatOptions;
                        OnChunk: TStreamCallback): TLLMResponse;
  end;

function TFakeProvider.Chat(const Messages: array of TMessage;
                            const Tools:    array of TToolDefinition;
                            const Model:    string;
                            const Options:  TChatOptions): TLLMResponse;
begin
  Result := Default(TLLMResponse);
  Result.StatusCode := 200;
  Result.FinishReason := 'stop';
  if (Length(Messages) = 1) and
     (Pos('Update the running record', Messages[0].Content) = 1) then
  begin
    Inc(SummaryCalls);
    Result.Content := 'Goal: test. Progress: long history.';
    Exit;
  end;
  if (Length(Messages) = 1) and
     (Pos('about to be summarised and dropped', Messages[0].Content) > 0) then
  begin
    Inc(FlushCalls);   { the memory flush; nothing to keep }
    Result.Content := 'NO_REPLY';
    Exit;
  end;
  Inc(TurnCalls);
  if OverflowFirst and (TurnCalls = 1) then
  begin
    Result.StatusCode := 400;
    Result.Content := OverflowText;
    Result.FinishReason := '';
    Exit;
  end;
  Result.Content := 'done';
end;

function TFakeProvider.ChatStream(const Messages: array of TMessage;
                                  const Tools:    array of TToolDefinition;
                                  const Model:    string;
                                  const Options:  TChatOptions;
                                  OnChunk: TStreamCallback): TLLMResponse;
begin
  Result := Chat(Messages, Tools, Model, Options);
end;

function TFakeProvider.GetDefaultModel: string;        begin Result := 'fake'; end;
function TFakeProvider.GetName: string;
begin
  if EntryName <> '' then Result := EntryName else Result := 'fake';
end;
function TFakeProvider.SupportsThinking: Boolean;      begin Result := False; end;
function TFakeProvider.SupportsNativeSearch: Boolean;  begin Result := False; end;
function TFakeProvider.SupportsStreaming: Boolean;     begin Result := False; end;

{ A history of N alternating messages ending on the user, each Chars long
  (~Chars/4 tokens by the estimate). }
function History(N, Chars: Integer): TMessageArray;
var
  i: Integer;
  R: TMsgRole;
begin
  Result := nil;
  SetLength(Result, N);
  for i := 0 to N - 1 do
  begin
    if (N - 1 - i) mod 2 = 0 then R := mrUser else R := mrAssistant;
    Result[i] := MakeMessage(R, 'm' + IntToStr(i) + ' ' + StringOfChar('x', Chars));
  end;
end;

{ One turn on Model over History(N, Chars); the fake's counts after. }
var
  { A tool with a description this long is registered for RunTurn's loop
    (0 = none): its definition goes out with the call. }
  BigToolChars: Integer = 0;
  { The loop's conversation and mode, for the memory flush. }
  RunSession: string = '';
  RunPlan: Boolean = False;

function NoopTool(const ArgsJSON: string; out ErrMsg: string): string;
begin
  ErrMsg := '';
  Result := 'ok';
end;

procedure RunTurn(const Model: string; ConfigWindow, N, Chars: Integer;
                  P: TFakeProvider);
var
  BigTool: TTool;
  Prov: ILLMProvider;
  Reg: TToolRegistry;
  Cfg: TToolLoopConfig;
  Loop: TToolLoopResult;
  Msgs: TMessageArray;
begin
  Prov := P;
  P._AddRef;   { the caller still reads it after Prov goes }
  Reg := TToolRegistry.Create;
  try
    if BigToolChars > 0 then
    begin
      BigTool := Default(TTool);
      BigTool.Name := 'big_tool';
      BigTool.Description := StringOfChar('d', BigToolChars);
      BigTool.Schema := '{"type":"object","properties":{}}';
      BigTool.Handler := NoopTool;
      BigTool.Category := tcReadOnly;
      Reg.Register(BigTool);
    end;
    Cfg := Default(TToolLoopConfig);
    Cfg.Provider      := Prov;
    Cfg.Registry      := Reg;
    Cfg.Model         := Model;
    Cfg.MaxIterations := 4;
    Cfg.ProviderRetryAttempts := 0;
    Cfg.CompactEnabled := True;
    Cfg.CompactOpts    := DefaultCompactOptions;
    Cfg.CompactOpts.WindowTokens := ConfigWindow;
    Cfg.DisableProgressLedger := True;
    Cfg.SteeringKey := RunSession;
    if RunPlan then Cfg.Mode := pmPlan;
    Msgs := History(N, Chars);
    RunToolLoop(Cfg, Msgs, Loop);
  finally
    Reg.Free;
  end;
end;

procedure SeedList;
var
  R: TModelDiscoveryResult;
begin
  R := Default(TModelDiscoveryResult);
  R.Ok := True;
  R.Source := 'live';
  R.FetchedAt := 1717700000;
  SetLength(R.Models, 1);
  R.Models[0].Id := 'listed-200k';
  R.Models[0].ContextWindow := 200000;
  SaveCachedModels('test.compact-window', R);
end;

procedure TestListedWindow;
var
  P: TFakeProvider;
begin
  WriteLn('a model its provider lists at 200K');
  P := TFakeProvider.Create;
  RunTurn('listed-200k', 0, 11, 36400, P);            { ~100K }
  Check(P.SummaryCalls = 0, 'is not compacted at ~100K (the old 80K would have)');
  Check(P.TurnCalls = 1, 'the turn ran once');
  P._Release;
  P := TFakeProvider.Create;
  RunTurn('listed-200k', 0, 33, 20000, P);            { ~165K }
  Check(P.SummaryCalls = 1, 'is compacted at ~165K');
  P._Release;
end;

procedure TestConfigWindowWins;
var
  P: TFakeProvider;
begin
  WriteLn('the config''s context_window beats the list');
  P := TFakeProvider.Create;
  RunTurn('listed-200k', 128000, 23, 20000, P);       { ~115K > 102.4K }
  Check(P.SummaryCalls = 1, 'a 128K config window compacts the 200K-listed model at ~115K');
  P._Release;
end;

procedure TestUnknownWindow;
var
  P: TFakeProvider;
begin
  WriteLn('no window known');
  P := TFakeProvider.Create;
  RunTurn('unlisted-model', 0, 15, 20000, P);         { ~75K }
  Check(P.SummaryCalls = 0, 'not compacted at ~75K');
  P._Release;
  P := TFakeProvider.Create;
  RunTurn('unlisted-model', 0, 17, 20000, P);         { ~85K }
  Check(P.SummaryCalls = 1, 'compacted at ~85K: 80K, as before');
  P._Release;
end;

procedure TestLearnedFromOverflow;
var
  P: TFakeProvider;
  Src: string;
  Opts: TCompactOptions;
begin
  WriteLn('an overflow refusal that states the limit');
  P := TFakeProvider.Create;
  P.OverflowFirst := True;
  P.OverflowText := '{"error":{"message":"This model''s maximum context length is ' +
                    '50000 tokens. However, your messages resulted in 60004 tokens.",' +
                    '"code":"context_length_exceeded"}}';
  RunTurn('small-server-model', 0, 13, 20000, P);     { ~65K, under 80K }
  Check(P.SummaryCalls = 1, 'is compacted reactively');
  Check(P.TurnCalls = 2, 'and the call retried');
  Check(KnownContextWindow('fake', 'small-server-model', Src) = 50000,
        'the model''s window is now known: 50000');
  Check(Src = 'learned', 'learned from the refusal');
  P._Release;

  Opts := DefaultCompactOptions;
  Check(ResolveLoopCompactOptions(Opts, 'fake', 'small-server-model', '').ThresholdTokens = 33616,
        'the next turn compacts at 50000 less its reserve');
  Opts.WindowTokens := 200000;
  Check(ResolveLoopCompactOptions(Opts, 'fake', 'small-server-model', '').ThresholdTokens = 33616,
        'even where the config claimed 200K: the server''s limit is the one it enforces');

  P := TFakeProvider.Create;
  RunTurn('small-server-model', 0, 15, 10000, P);     { ~37.5K: over 33.6K, under 50K }
  Check(P.SummaryCalls = 1, 'and a later turn at ~37.5K compacts before the limit');
  Check(P.TurnCalls = 1, 'without meeting the refusal again');
  P._Release;
end;

{ The same model id behind two providers with different limits: each
  provider's list and each provider's refusal count for it alone (the
  Codex P2 on #668). }
procedure TestPerProvider;
var
  R: TModelDiscoveryResult;
  P: TFakeProvider;
  Opts: TCompactOptions;
begin
  WriteLn('one model id, two endpoints');
  R := Default(TModelDiscoveryResult);
  R.Ok := True;
  R.Source := 'live';
  R.FetchedAt := 1717700000;
  SetLength(R.Models, 1);
  R.Models[0].Id := 'two-endpoint-model';
  R.Models[0].ContextWindow := 200000;
  SaveCachedModels('endpoint-big', R);
  R.Models[0].ContextWindow := 32000;
  SaveCachedModels('endpoint-small', R);
  Opts := DefaultCompactOptions;
  Check(ResolveLoopCompactOptions(Opts, 'endpoint-big', 'two-endpoint-model', '').ThresholdTokens = 160000,
        'the 200K endpoint compacts at 160K');
  Check(ResolveLoopCompactOptions(Opts, 'endpoint-small', 'two-endpoint-model', '').ThresholdTokens = 16000,
        'the 32K endpoint at 16K, not the other''s 160K');
  Check(ResolveLoopCompactOptions(Opts, 'endpoint-other', 'two-endpoint-model', '').ThresholdTokens = 16000,
        'an endpoint with no list of its own takes the smaller window');

  P := TFakeProvider.Create;
  P.EntryName := 'endpoint-big';
  RunTurn('two-endpoint-model', 0, 11, 36400, P);     { ~100K }
  Check(P.SummaryCalls = 0, 'a turn on the big endpoint is not compacted at ~100K');
  P._Release;
  P := TFakeProvider.Create;
  P.EntryName := 'endpoint-small';
  RunTurn('two-endpoint-model', 0, 11, 36400, P);
  Check(P.SummaryCalls = 1, 'the same turn on the small endpoint is');
  P._Release;

  { One endpoint's refusal teaches that endpoint only. }
  P := TFakeProvider.Create;
  P.EntryName := 'endpoint-refuses';
  P.OverflowFirst := True;
  P.OverflowText := '{"error":{"message":"This model''s maximum context length is ' +
                    '50000 tokens.","code":"context_length_exceeded"}}';
  RunTurn('unlisted-two-endpoint', 0, 13, 20000, P);
  P._Release;
  Check(ResolveLoopCompactOptions(Opts, 'endpoint-refuses', 'unlisted-two-endpoint', '').ThresholdTokens = 33616,
        'the endpoint that refused compacts below its 50K');
  Check(ResolveLoopCompactOptions(Opts, 'endpoint-fine', 'unlisted-two-endpoint', '').ThresholdTokens = 80000,
        'another endpoint serving the same id keeps 80K');
  Opts.WindowTokens := 200000;
  Check(ResolveLoopCompactOptions(Opts, 'endpoint-fine', 'unlisted-two-endpoint', '').ThresholdTokens = 160000,
        'and its configured window is not overridden by the other''s refusal');
  DeleteFile(ModelCachePath('endpoint-big'));
  DeleteFile(ModelCachePath('endpoint-small'));
end;

{ The trigger counts what the call sends, the tool definitions included
  (the Context panel's measure): a history under the threshold on its own
  compacts once the tools it goes out with put it over. }
procedure TestToolsCount;
var
  P: TFakeProvider;
begin
  WriteLn('the tool definitions count');
  P := TFakeProvider.Create;
  RunTurn('unlisted-model', 0, 15, 20400, P);         { ~76.5K, under 80K }
  Check(P.SummaryCalls = 0, 'a ~76.5K history with no tools is not compacted');
  P._Release;
  BigToolChars := 24000;                               { ~6K of tool definition }
  P := TFakeProvider.Create;
  RunTurn('unlisted-model', 0, 15, 20400, P);
  Check(P.SummaryCalls = 1, 'the same history sent with ~6K of tool definitions is');
  P._Release;
  BigToolChars := 0;
end;

(* The memory flush, from a real loop's compaction: a conversation's turns
   go to the flush before the summary; not in plan mode, and not for a loop
   with no conversation of its own. *)
procedure TestMemoryFlush;
var
  P: TFakeProvider;
begin
  WriteLn('the memory flush in the loop');
  RunSession := 'conv-window';
  P := TFakeProvider.Create;
  RunTurn('unlisted-model', 0, 15, 24000, P);         { ~90K, over 80K }
  Check((P.SummaryCalls = 1) and (P.FlushCalls = 1),
        'a conversation''s compaction flushes once (flush ' + IntToStr(P.FlushCalls) + ')');
  P._Release;
  RunPlan := True;
  P := TFakeProvider.Create;
  RunTurn('unlisted-model', 0, 15, 24000, P);
  Check((P.SummaryCalls = 1) and (P.FlushCalls = 0), 'plan mode: compacts, does not flush');
  P._Release;
  RunPlan := False;
  RunSession := '';
  P := TFakeProvider.Create;
  RunTurn('unlisted-model', 0, 15, 24000, P);
  Check((P.SummaryCalls = 1) and (P.FlushCalls = 0), 'no conversation of its own: no flush');
  P._Release;
end;

begin
  if GetEnvironmentVariable('PASCLAW_HOME') = '' then
  begin
    WriteLn('compact_window_tests: set PASCLAW_HOME to a scratch home');
    Halt(2);
  end;
  SeedList;
  TestListedWindow;
  TestConfigWindowWins;
  TestUnknownWindow;
  TestLearnedFromOverflow;
  TestPerProvider;
  TestToolsCount;
  TestMemoryFlush;
  DeleteFile(ModelCachePath('test.compact-window'));
  WriteLn;
  if Failures = 0 then WriteLn('compact_window_tests: OK')
  else begin WriteLn('compact_window_tests: ', Failures, ' failure(s)'); Halt(1); end;
end.
