program provider_retry_tests;
(*
  Covers the bounded same-provider retry added alongside the
  "a dead provider is not a model turn" guard, and the wait between
  tries: a provider's own Retry-After / RetryInfo when it asks for
  longer than our backoff, no retry when it asks for longer than
  ProviderRetryMaxWaitMs, and a Stop that doesn't sit out the wait.

  Two behaviours, and the second matters as much as the first:

    - an explicitly transient status (408 / 429 / 5xx) is retried up to
      ProviderRetryAttempts before anything else happens
    - status <= 0 is NOT retried, unless its error says the connection
      stalled or broke mid-call (libcurl's "Operation too slow", a read
      timeout, a reset): IsRetryableStatus counts every <= 0 as retryable,
      but most are permanent local misconfiguration -- a relay with no
      gateway, an unresolvable host -- and retrying buys latency and the
      identical failure. A stall is retried, bounded, and a 4xx never is.

  And every call is streamed when the provider streams, the retries too,
  with no callback that shows the text: bytes flow while a long answer is
  written (NoStreamCalls asks the old way).

  A counting fake provider makes the call count the assertion.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils,
  PasClaw.Config,
  PasClaw.Providers.Intf,
  PasClaw.Providers.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.ToolLoop;

var Failures: Integer = 0;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if Cond then WriteLn('  ok   ', Msg)
  else begin WriteLn('  FAIL ', Msg); Inc(Failures); end;
end;

type
  { Answers with a fixed status N times, then 200. Counts every call. }
  TFlakyProvider = class(TInterfacedObject, ILLMProvider)
  public
    Calls: Integer;
    FailStatus: Integer;
    FailTimes: Integer;
    RetryAfterMs: Integer;   { what each failure asks the caller to wait }
    FailText: string;        { each failure's Content; '' = 'transient' }
    Streams: Boolean;        { SupportsStreaming }
    StreamCalls: Integer;    { of Calls, how many came through ChatStream }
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

function TFlakyProvider.Chat(const Messages: array of TMessage;
                             const Tools:    array of TToolDefinition;
                             const Model:    string;
                             const Options:  TChatOptions): TLLMResponse;
begin
  Result := Default(TLLMResponse);
  Inc(Calls);
  if Calls <= FailTimes then
  begin
    Result.StatusCode := FailStatus;
    Result.Content    := 'transient';
    if FailText <> '' then Result.Content := FailText;
    Result.RetryAfterMs := RetryAfterMs;
    Exit;
  end;
  Result.StatusCode   := 200;
  Result.Content      := 'recovered';
  Result.FinishReason := 'stop';
end;

function TFlakyProvider.ChatStream(const Messages: array of TMessage;
                                   const Tools:    array of TToolDefinition;
                                   const Model:    string;
                                   const Options:  TChatOptions;
                                   OnChunk: TStreamCallback): TLLMResponse;
begin
  Inc(StreamCalls);
  Result := Chat(Messages, Tools, Model, Options);
end;

function TFlakyProvider.GetDefaultModel: string;    begin Result := 'fake'; end;
function TFlakyProvider.GetName: string;            begin Result := 'flaky'; end;
function TFlakyProvider.SupportsThinking: Boolean;     begin Result := False; end;
function TFlakyProvider.SupportsNativeSearch: Boolean; begin Result := False; end;
function TFlakyProvider.SupportsStreaming: Boolean;    begin Result := Streams; end;

type
  { ShouldCancel for the loop: says yes once CancelAfterMs has passed. }
  TCanceller = class
    Start: QWord;
    CancelAfterMs: Integer;
    function ShouldCancel: Boolean;
  end;

function TCanceller.ShouldCancel: Boolean;
begin
  Result := (CancelAfterMs >= 0) and (GetTickCount64 - Start >= QWord(CancelAfterMs));
end;

var
  LastElapsedMs: QWord;
  NextFailText: string;      { the next RunWith's FailText }
  NextStreams: Boolean;      { its provider streams }
  NextNoStream: Boolean;     { its loop asks the old way }
  LastStreamCalls: Integer;  { how many of its calls were streamed }

{ RetryAfterMs: what each failure asks for. MaxWaitMs: the loop's cap,
  0 = its default. CancelAfterMs: Stop after this long, -1 = never.
  LastElapsedMs is how long the loop took. }
function RunWith(FailStatus, FailTimes, Attempts, RetryAfterMs, MaxWaitMs,
                 CancelAfterMs: Integer;
                 out Calls: Integer; out Content: string): Boolean;
var
  P: TFlakyProvider;
  Prov: ILLMProvider;
  Reg: TToolRegistry;
  Cfg: TToolLoopConfig;
  Loop: TToolLoopResult;
  Msgs: TMessageArray;
  C: TCanceller;
begin
  P := TFlakyProvider.Create;
  P.FailStatus := FailStatus;
  P.FailTimes  := FailTimes;
  P.RetryAfterMs := RetryAfterMs;
  P.FailText := NextFailText;
  P.Streams := NextStreams;
  Prov := P;
  C := TCanceller.Create;
  C.CancelAfterMs := CancelAfterMs;
  Reg := TToolRegistry.Create;
  try
    Cfg := Default(TToolLoopConfig);
    Cfg.Provider      := Prov;
    Cfg.Registry      := Reg;
    Cfg.Model         := 'fake';
    Cfg.MaxIterations := 4;
    Cfg.ProviderRetryAttempts  := Attempts;
    Cfg.ProviderRetryBackoffMs := 1;   { keep the suite fast }
    Cfg.ProviderRetryMaxWaitMs := MaxWaitMs;
    Cfg.NoStreamCalls := NextNoStream;
    if CancelAfterMs >= 0 then Cfg.ShouldCancel := C.ShouldCancel;
    SetLength(Msgs, 1);
    Msgs[0] := MakeMessage(mrUser, 'go');
    C.Start := GetTickCount64;
    Result  := RunToolLoop(Cfg, Msgs, Loop);
    LastElapsedMs := GetTickCount64 - C.Start;
    Calls   := P.Calls;
    LastStreamCalls := P.StreamCalls;
    Content := Loop.Content;
  finally
    Reg.Free;
    C.Free;
  end;
end;

function RunOnce(FailStatus, FailTimes, Attempts: Integer;
                 out Calls: Integer; out Content: string): Boolean;
begin
  Result := RunWith(FailStatus, FailTimes, Attempts, 0, 0, -1, Calls, Content);
end;

procedure TestTransientIsRetried;
var Calls: Integer; C: string;
begin
  WriteLn('429 is retried');
  RunOnce(429, 1, 2, Calls, C);
  Check(Calls = 2, 'one 429 then success = 2 calls (got ' + IntToStr(Calls) + ')');
  Check(C = 'recovered', 'the recovered answer is what the caller sees');
end;

procedure TestRetryIsBounded;
var Calls: Integer; C: string;
begin
  WriteLn('retries are bounded');
  RunOnce(503, 99, 2, Calls, C);
  Check(Calls = 3, 'initial + 2 attempts = 3 calls (got ' + IntToStr(Calls) + ')');
end;

procedure TestPermanentIsNotRetried;
var Calls: Integer; C: string;
begin
  WriteLn('status <= 0 is not retried');
  RunOnce(-1, 99, 2, Calls, C);
  Check(Calls = 1, 'a permanent -1 is called exactly once (got ' +
                   IntToStr(Calls) + ')');
end;

procedure TestZeroAttemptsDisables;
var Calls: Integer; C: string;
begin
  WriteLn('attempts=0 disables');
  RunOnce(429, 99, 0, Calls, C);
  Check(Calls = 1, 'no retry when attempts is 0 (got ' + IntToStr(Calls) + ')');
end;

procedure TestProviderWaitIsHonoured;
var Calls: Integer; C: string;
begin
  WriteLn('a longer wait the provider asks for wins over the backoff');
  RunWith(429, 1, 2, 600, 0, -1, Calls, C);
  Check(Calls = 2, 'retried once (got ' + IntToStr(Calls) + ' calls)');
  Check(C = 'recovered', 'and recovered');
  Check(LastElapsedMs >= 550, 'after waiting the 600 ms asked for, not the 1 ms backoff (took ' +
        IntToStr(LastElapsedMs) + ' ms)');
end;

procedure TestTooLongWaitIsNotRetried;
var Calls: Integer; C: string;
begin
  WriteLn('a wait longer than the cap is not retried');
  { Just over the default 60 s cap. (The daily cap asks for 34363 s;
    a wait barely over the cap fails this in a minute should the cap
    break, where the real one would hang the suite for hours.) }
  RunWith(429, 99, 2, 61000, 0, -1, Calls, C);
  Check(Calls = 1, 'a 61 s wait with the default 60 s cap: 1 call (got ' +
        IntToStr(Calls) + ')');
  Check(LastElapsedMs < 2000, 'and no sleeping (took ' + IntToStr(LastElapsedMs) + ' ms)');
  RunWith(429, 99, 2, 500, 100, -1, Calls, C);
  Check(Calls = 1, 'a 500 ms wait over a 100 ms cap: 1 call (got ' + IntToStr(Calls) + ')');
end;

procedure TestStopDuringWait;
var Calls: Integer; C: string;
begin
  WriteLn('Stop does not sit out the wait');
  RunWith(429, 1, 2, 5000, 0, 300, Calls, C);
  Check(Calls = 1, 'cancelled during a 5 s wait: no second call (got ' +
        IntToStr(Calls) + ')');
  Check(LastElapsedMs < 2500, 'and the loop ended promptly (took ' +
        IntToStr(LastElapsedMs) + ' ms)');
end;

procedure TestStallIsRetried;
var Calls: Integer; C: string;
const
  Slow = 'anthropic error: status=-1 msg=Operation too slow. Less than 1 ' +
         'bytes/sec transferred the last 120 seconds';
begin
  WriteLn('a stalled or broken connection (status -1) is retried, bounded');
  NextFailText := Slow;
  RunOnce(-1, 1, 2, Calls, C);
  Check(Calls = 2, '"Operation too slow" then success = 2 calls (got ' + IntToStr(Calls) + ')');
  Check(C = 'recovered', 'and the turn goes on with the answer');
  RunOnce(-1, 99, 2, Calls, C);
  Check(Calls = 3, 'a stall that never clears: initial + 2 attempts = 3 calls (got ' +
        IntToStr(Calls) + ')');
  NextFailText := 'anthropic stream broke off: Socket Error # 104 Connection reset by peer.';
  RunOnce(-1, 1, 2, Calls, C);
  Check(Calls = 2, 'a connection reset mid-stream is retried (got ' + IntToStr(Calls) + ')');
  NextFailText := 'openai error: status=-1 msg=Read timed out.';
  RunOnce(-1, 1, 2, Calls, C);
  Check(Calls = 2, 'a read timeout is retried (got ' + IntToStr(Calls) + ')');
  NextFailText := 'relay: no gateway is running';
  RunOnce(-1, 99, 2, Calls, C);
  Check(Calls = 1, 'a -1 that says nothing of a stall is not (got ' + IntToStr(Calls) + ')');
  NextFailText := 'anthropic error 400: {"error":{"message":"request timed out in validation"}}';
  RunOnce(400, 99, 2, Calls, C);
  Check(Calls = 1, 'a 4xx is never retried, whatever its text says (got ' + IntToStr(Calls) + ')');
  NextFailText := '';
end;

procedure TestCallsAreStreamed;
var Calls: Integer; C: string;
begin
  WriteLn('every call streams when the provider can, with nothing shown');
  NextStreams := True;
  NextFailText := 'x: status=-1 msg=Operation too slow';
  RunOnce(-1, 1, 2, Calls, C);
  Check((Calls = 2) and (LastStreamCalls = 2),
        'the first call and its retry both go through ChatStream (' +
        IntToStr(LastStreamCalls) + ' of ' + IntToStr(Calls) + ')');
  Check(C = 'recovered', 'and the streamed retry answers');
  NextNoStream := True;
  RunOnce(429, 1, 2, Calls, C);
  Check((Calls = 2) and (LastStreamCalls = 0),
        'NoStreamCalls: plain calls only (' + IntToStr(LastStreamCalls) + ' streamed)');
  NextNoStream := False;
  NextStreams := False;
  RunOnce(429, 1, 2, Calls, C);
  Check(LastStreamCalls = 0, 'a provider that cannot stream is asked plainly');
  NextFailText := '';
end;

begin
  TestStallIsRetried;
  TestCallsAreStreamed;
  TestProviderWaitIsHonoured;
  TestTooLongWaitIsNotRetried;
  TestStopDuringWait;
  TestTransientIsRetried;
  TestRetryIsBounded;
  TestPermanentIsNotRetried;
  TestZeroAttemptsDisables;
  WriteLn;
  if Failures = 0 then WriteLn('provider_retry_tests: OK')
  else begin WriteLn('provider_retry_tests: ', Failures, ' failure(s)'); Halt(1); end;
end.
