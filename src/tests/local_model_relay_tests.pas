program local_model_relay_tests;
(*
  The local model served to a real gateway (docs/local-models.md), with the
  echo engine in place of llama.cpp -- everything else is what Studio runs:
  PasClaw.Client.LocalModel.Worker over PasClaw.Client.Api's HTTP.

  The test starts the gateway itself (PASCLAW_TEST_BIN, on PASCLAW_TEST_PORT,
  home PASCLAW_TEST_HOME, with a token), so it can also take it away:

    - a worker with the wrong token says why and can be stopped;
    - one click: the saved config gets a relay provider "local", the default
      provider, model and context window follow, live, with no restart;
    - the worker shows in /v1/relay/status with the model it serves, and
      holds the gateway's relay-only token, which opens nothing else;
    - a chat turn through /v1/chat/completions is answered by the engine,
      and again; the counts and the last speed follow;
    - the request reaching the engine has the gateway's system prompt and
      the user's message, and is cut to the model's window;
    - an answer cut off at its token limit is delivered once, not retried;
    - an engine that fails answers the gateway with an error at once (the
      turn fails in seconds, not after the relay timeout), and the next
      turn works;
    - the gateway going away: the worker waits and connects again when it
      is back, and serves;
    - Stop during a generation ends it and the thread;
    - switching back restores what the config had before.
*)
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF FPC}{$IFDEF UNIX}
  cthreads,
  {$ENDIF}{$ENDIF}
  SysUtils, Classes, DateUtils, Process,
  {$IFDEF UNIX}BaseUnix,{$ENDIF}
  PasClaw.JSON,
  PasClaw.Client.Api,
  PasClaw.Client.LocalModel,
  PasClaw.Client.LocalModel.Host,
  PasClaw.Client.LocalModel.Worker;

const
  TOKEN = 'local-model-test-token';

var
  Failures: Integer = 0;
  Bin, Home, Port, Base: string;
  Gateway: TProcess;

procedure Check(Cond: Boolean; const Name: string);
begin
  if not Cond then
  begin
    Inc(Failures);
    WriteLn('FAIL: ', Name);
  end;
end;

(* Something already answering on the port would be asked instead of the
   gateway this test starts: a run that was killed can leave one behind. *)
function PortAnswers: Boolean;
var
  C: TPasClawClient;
  Body, Err: string;
begin
  C := TPasClawClient.Create(Base);
  try
    C.Token := TOKEN;
    C.TimeoutMs := 1500;
    Result := C.RelayStatus(Body, Err) or (Pos('401', Err) > 0) or
      (Pos('nauthor', Err) > 0);
  finally
    C.Free;
  end;
end;

procedure StartGateway;
var
  I: Integer;
  C: TPasClawClient;
  Body, Err: string;
begin
  Gateway := TProcess.Create(nil);
  Gateway.Executable := Bin;
  Gateway.Parameters.Add('gateway');
  Gateway.Parameters.Add('--port');
  Gateway.Parameters.Add(Port);
  Gateway.Parameters.Add('--no-mcp');
  for I := 1 to GetEnvironmentVariableCount do
    if (Pos('PASCLAW_', GetEnvironmentString(I)) <> 1) then
      Gateway.Environment.Add(GetEnvironmentString(I));
  Gateway.Environment.Add('PASCLAW_HOME=' + Home);
  Gateway.Environment.Add('PASCLAW_GATEWAY_TOKEN=' + TOKEN);
  Gateway.Options := [poNoConsole, poStderrToOutPut];
  Gateway.Execute;
  C := TPasClawClient.Create(Base);
  try
    C.Token := TOKEN;
    C.TimeoutMs := 2000;
    for I := 1 to 80 do
    begin
      if C.RelayStatus(Body, Err) then Break;
      Sleep(250);
    end;
  finally
    C.Free;
  end;
end;

procedure StopGateway;
var
  Waited: Integer;
begin
  if Gateway = nil then Exit;
  Gateway.Terminate(0);
  (* A gateway with a relay request still waiting takes its time over a
     polite stop; the test does not wait for that. *)
  Waited := 0;
  while Gateway.Running and (Waited < 5000) do
  begin
    Sleep(50);
    Inc(Waited, 50);
  end;
  {$IFDEF UNIX}
  if Gateway.Running then FpKill(Gateway.ProcessID, SIGKILL);
  {$ENDIF}
  Gateway.WaitOnExit;
  FreeAndNil(Gateway);
end;

function WaitState(W: TLocalRelayWorker; S: TLocalWorkerState; Ms: Integer): Boolean;
var
  Waited: Integer;
begin
  Waited := 0;
  while (W.Status.State <> S) and (Waited < Ms) do
  begin
    Sleep(20);
    Inc(Waited, 20);
  end;
  Result := W.Status.State = S;
end;

(* A turn of the gateway's agent, from a client of its own. *)
function Ask(const Text: string; out Err: string): string;
var
  C: TPasClawClient;
begin
  C := TPasClawClient.Create(Base);
  try
    C.Token := TOKEN;
    C.TimeoutMs := 40000;
    Result := C.Chat('[{"role":"user","content":"' + Text + '"}]', '', nil);
    Err := C.LastError;
  finally
    C.Free;
  end;
end;

type
  TStopper = class(TThread)
  public
    W: TLocalRelayWorker;
    StopMs: Int64;
    procedure Execute; override;
  end;

procedure TStopper.Execute;
var
  T0: TDateTime;
begin
  if WaitState(W, lwWorking, 15000) then Sleep(300);
  T0 := Now;
  W.Stop;
  StopMs := MilliSecondsBetween(Now, T0);
end;

procedure Run;
var
  E: TFakeLocalEngine;
  H: TLocalModelHost;
  W: TLocalRelayWorker;
  C: TPasClawClient;
  O: TLocalLoadOptions;
  S: TLocalWorkerStatus;
  Cfg, Prev, Reply, Err, Body, Back, Scoped: string;
  C2: TPasClawClient;
  W2: TLocalRelayWorker;
  T0: TDateTime;
  St: TStopper;
  Connects: Integer;
begin
  E := TFakeLocalEngine.Create;
  H := TLocalModelHost.Create(E, True);
  W := TLocalRelayWorker.Create(H);
  C := TPasClawClient.Create(Base);
  try
    C.Token := TOKEN;
    W.BackoffScale := 0.2;
    Check(not W.Start(Base, TOKEN, 'studio-test'), 'no model: the worker does not start');

    O.NCtx := 2048;
    O.NGpuLayers := 0;
    O.NThreads := 0;
    O.ChatFormat := 'chatml';
    O.DllDir := '';
    O.EngineLog := False;
    H.LoadAsync('/models/Echo-Model-Q4_K_M.gguf', O);
    H.WaitIdle;
    Check(H.Status.ModelId = 'echo-model-q4_k_m', 'model id');

    { the wrong token }
    Check(W.Start(Base, 'not-the-token', 'studio-test'), 'worker starts');
    Check(WaitState(W, lwWaiting, 8000), 'a refused token is not "online"');
    S := W.Status;
    Check(S.LastError <> '', 'and the reason is kept: ' + S.LastError);
    Check(Pos('Trying again', LocalWorkerStateText(S)) > 0, 'the text says it will retry');
    T0 := Now;
    W.Stop;
    Check(MilliSecondsBetween(Now, T0) < 3000, 'stop while waiting is prompt');
    Check(W.Status.State = lwStopped, 'stopped');

    { one click: the gateway's config }
    Check(C.SavedConfig(Cfg, Err), 'saved config read: ' + Err);
    Check(not ConfigUsesLocalModel(Cfg, 'echo-model-q4_k_m'), 'not on the local model before');
    Cfg := ConfigWithLocalModel(Cfg, 'echo-model-q4_k_m', 2048, Prev);
    Check(C.SaveConfig(Cfg, Reply, Err), 'config saved: ' + Err);
    Check(C.SavedConfig(Back, Err) and ConfigUsesLocalModel(Back, 'echo-model-q4_k_m'),
      'the saved config is on the local model');
    Check(JsonReadInt(Back, 'context_window', 0) = 2048, 'with the model''s window');

    { serving }
    Check(W.Start(Base, TOKEN, 'studio-test'), 'worker starts with the token');
    Check(WaitState(W, lwOnline, 8000), 'online: ' + W.Status.LastError);
    Check(Pos('Serving echo-model-q4_k_m', LocalWorkerStateText(W.Status)) = 1, 'online text');
    { with the gateway's relay-only token, not the user's }
    Check(W.Status.Scoped, 'the worker connected with the relay-only token');
    Check(C.RelayWorkerToken(Scoped, Err) and (Scoped <> '') and (Scoped <> TOKEN),
      'which is not the user''s token: ' + Err);
    C2 := TPasClawClient.Create(Base);
    try
      C2.Token := Scoped;
      Check(C2.RelayStatus(Body, Err), 'it opens the relay: ' + Err);
      Check(not C2.SavedConfig(Body, Err), 'and not the config');
    finally
      C2.Free;
    end;
    Sleep(300);
    Check(C.RelayStatus(Body, Err), 'relay status: ' + Err);
    Check(Pos('studio-test', Body) > 0, 'the gateway lists the worker: ' + Body);
    Check(Pos('echo-model-q4_k_m', Body) > 0, 'with its model');

    Reply := Ask('ping pong', Err);
    Check(Pos('You said:', Reply) > 0, 'the turn was answered by the engine: [' + Reply + '] ' + Err);
    Check(Pos('ping pong', Reply) > 0, 'with the user''s words: ' + Reply);
    S := W.Status;
    Check((S.Served = 1) and (S.Failed = 0), 'one served');
    Check(S.LastTokens > 0, 'tokens of the last answer');
    Check(E.LastPromptCount >= 2, 'the engine got a system prompt and the message');
    Check(H.Status.Last.PromptTokens > 0, 'prompt tokens measured');
    WriteLn('  gateway prompt for one user message: ', H.Status.Last.PromptTokens,
      ' echo-tokens (words), ', E.LastPromptCount, ' messages, dropped ', H.Status.LastDropped);
    Reply := Ask('second question', Err);
    Check(Pos('second question', Reply) > 0, 'a second turn: ' + Reply + Err);
    Check(W.Status.Served = 2, 'two served');

    { an answer cut off at its token limit is one answer: the gateway is
      not sent back for another try at a tool call the model cannot make }
    E.CutShort := True;
    Reply := Ask('a long answer', Err);
    Check(Pos('a long answer', Reply) > 0, 'a cut-off answer is delivered: ' + Reply + Err);
    Sleep(500);
    Check(W.Status.Served = 3, 'and asked for once, not retried: ' + IntToStr(W.Status.Served));
    Check(H.Status.Last.FinishReason = 'length', 'though the host knows it was cut');
    E.CutShort := False;

    { the engine failing: an error at once, not the gateway's timeout }
    E.FailGenerate := 'the model fell over';
    T0 := Now;
    Reply := Ask('this will fail', Err);
    Check(SecondsBetween(Now, T0) < 30, 'a failed request is answered promptly');
    Check(Pos('You said:', Reply) = 0, 'and is not an answer: ' + Reply);
    Check(W.Status.Failed >= 1, 'counted as failed');
    Check(Pos('fell over', W.Status.LastError) > 0, 'with the reason: ' + W.Status.LastError);
    E.FailGenerate := '';
    Reply := Ask('after the failure', Err);
    Check(Pos('after the failure', Reply) > 0, 'the next turn works: ' + Reply + Err);

    { the gateway goes away and comes back }
    Connects := W.Status.Connects;
    StopGateway;
    Check(WaitState(W, lwWaiting, 10000), 'gateway gone: waiting');
    Check(W.Status.LastError <> '', 'with a reason');
    StartGateway;
    Check(WaitState(W, lwOnline, 20000), 'gateway back: online again: ' + W.Status.LastError);
    Check(W.Status.Connects > Connects, 'by connecting again');
    Sleep(300);
    Reply := Ask('after the restart', Err);
    Check(Pos('after the restart', Reply) > 0, 'and serves: ' + Reply + Err);

    { stop in the middle of a generation: forty words at 200 ms is eight
      seconds of work that must not be waited for }
    E.DelayMs := 200;
    St := TStopper.Create(True);
    St.W := W;
    St.Start;
    T0 := Now;
    Reply := Ask('one two three four five six seven eight nine ten eleven twelve ' +
      'thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty ' +
      'a b c d e f g h i j k l m n o p q r s lastword', Err);
    St.WaitFor;
    Check(St.StopMs < 2500, 'Stop ends the generation instead of waiting for it: ' +
      IntToStr(St.StopMs) + ' ms');
    St.Free;
    Check(W.Status.State = lwStopped, 'stopped mid-generation');
    Check(not W.Running, 'the thread is gone');
    Check(H.Status.State = lhReady, 'the model is still loaded and idle');
    Check(Pos('lastword', Reply) = 0, 'the turn did not get a whole answer');
    Check(SecondsBetween(Now, T0) < 10,
      'and the gateway was told at once, not left to its timeout: ' +
      IntToStr(SecondsBetween(Now, T0)) + ' s');
    E.DelayMs := 0;

    (* Two connections under one name: a Studio that was closed and opened
       again before the gateway noticed the first had gone. The gateway
       forgets a worker by its id when a connection ends, so the second one
       must not share the first one's or it is forgotten with it. *)
    W2 := TLocalRelayWorker.Create(H);
    try
      W2.BackoffScale := 0.05;
      Check(W.Start(Base, TOKEN, 'studio-test'), 'first worker back');
      Check(WaitState(W, lwOnline, 15000), 'first worker online');
      Check(W2.Start(Base, TOKEN, 'studio-test'), 'second worker, same name');
      Check(WaitState(W2, lwOnline, 15000), 'second worker online');
      W.Stop;
      Sleep(1500);   { the gateway's poll loop looks once a second }
      Reply := Ask('still here', Err);
      Check(Pos('You said: still here', Reply) > 0,
        'the worker that stayed still gets the work: ' + Reply + ' ' + Err);
      W2.Stop;
    finally
      W2.Free;
    end;

    { switch back }
    Check(C.SavedConfig(Cfg, Err), 'config read again');
    Back := ConfigWithoutLocalModel(Cfg, Prev);
    Check(C.SaveConfig(Back, Reply, Err), 'config restored: ' + Err);
    Check(C.SavedConfig(Cfg, Err) and not ConfigUsesLocalModel(Cfg, 'echo-model-q4_k_m'),
      'the gateway is off the local model');
    Check(JsonReadInt(Cfg, 'context_window', 0) = JsonReadInt(Prev, 'context_window', 0),
      'the window is what it was');
  finally
    C.Free;
    W.Free;
    H.Free;
  end;
end;

begin
  Bin := GetEnvironmentVariable('PASCLAW_TEST_BIN');
  Home := GetEnvironmentVariable('PASCLAW_TEST_HOME');
  Port := GetEnvironmentVariable('PASCLAW_TEST_PORT');
  if (Bin = '') or (Home = '') or (Port = '') then
  begin
    WriteLn('local_model_relay_tests: set PASCLAW_TEST_BIN, PASCLAW_TEST_HOME and PASCLAW_TEST_PORT');
    Halt(2);
  end;
  Base := 'http://127.0.0.1:' + Port;
  (* A fresh config: a run before this one may have left the gateway on the
     local model. The relay wait is cut from five minutes to twenty seconds
     so that a worker which wrongly says nothing fails this test in a minute
     or two instead of half an hour. *)
  ForceDirectories(Home);
  with TStringList.Create do
    try
      Text := '{"relay_wait_timeout_ms":20000}';
      SaveToFile(IncludeTrailingPathDelimiter(Home) + 'config.json');
    finally
      Free;
    end;
  if PortAnswers then
  begin
    WriteLn('FAIL: something already answers on ', Base, ' (a gateway left by an earlier run?)');
    Halt(1);
  end;
  StartGateway;
  try
    try
      Run;
    except
      on E: Exception do
      begin
        Inc(Failures);
        WriteLn('FAIL: exception ', E.ClassName, ': ', E.Message);
      end;
    end;
  finally
    StopGateway;
  end;
  if Failures > 0 then
  begin
    WriteLn(Failures, ' failure(s)');
    Halt(1);
  end;
  WriteLn('local_model_relay_tests: OK');
end.
