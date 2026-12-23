program local_model_win_tests;
(*
  A real model through the local-model engine (docs/local-models.md), on
  64-bit Windows -- or under 64-bit Wine, which is how it is run from Linux.
  Needs what PasClaw does not ship: a folder with the llama.cpp DLLs and a
  GGUF file.

    local_model_win_tests <dll folder> <model.gguf>
        the folder check; a load through the host (off the main thread);
        the tokenizer; one answer, streamed, with tokens and speeds measured;
        a generation cancelled part-way; the benchmark; unload; a model file
        that is not one; a DLL folder that is empty.

    local_model_win_tests <dll folder> <model.gguf> serve <gateway> <token> <n>
        loads the model and serves it to the gateway as a relay worker,
        exactly as Studio does, until n requests were answered (or 10
        minutes passed). Prints each one.

  Built with Delphi only: msbuild local_model_win_tests.dproj
  /p:Config=Release /p:Platform=Win64. Exit code 0 = all passed.
*)
{$APPTYPE CONSOLE}

uses
  System.SysUtils,
  System.Classes,
  PasClaw.Client.LocalModel,
  PasClaw.Client.LocalModel.Host,
  PasClaw.Client.LocalModel.Llama,
  PasClaw.Client.LocalModel.Worker;

var
  Failures: Integer = 0;

type
  (* The pieces of an answer as the engine hands them over. *)
  TPieces = class
    Text: string;
    procedure Add(const Piece: string);
  end;

procedure TPieces.Add(const Piece: string);
begin
  if Text <> '' then Text := Text + '|';
  Text := Text + Piece;
end;

procedure Check(Cond: Boolean; const Name: string);
begin
  if Cond then
    WriteLn('  ok: ', Name)
  else
  begin
    Inc(Failures);
    WriteLn('FAIL: ', Name);
  end;
end;

function WaitLoad(H: TLocalModelHost): TLocalHostStatus;
begin
  { the load is on a thread of the host's; this is the UI's timer }
  while H.Status.State = lhLoading do Sleep(50);
  H.WaitIdle;
  Result := H.Status;
end;

type
  TCanceller = class(TThread)
  public
    Host: TLocalModelHost;
    procedure Execute; override;
  end;

procedure TCanceller.Execute;
var
  Waited: Integer;
begin
  Waited := 0;
  while (Host.Status.LiveTokens < 5) and (Waited < 120000) do
  begin
    Sleep(10);
    Inc(Waited, 10);
  end;
  Host.Cancel;
end;

function Options(const DllDir, Model: string): TLocalLoadOptions;
var
  Src: string;
begin
  Result.NCtx := 2048;
  Result.NGpuLayers := 0;
  Result.NThreads := 0;
  Result.ChatFormat := ResolveChatFormat('', ExtractFileName(Model), Src);
  Result.DllDir := DllDir;
  { LM_ENGINE_LOG=1 lets llama.cpp's own log through: it is where the reason
    for a model that will not load is written }
  Result.EngineLog := GetEnvironmentVariable('LM_ENGINE_LOG') = '1';
  WriteLn('  chat format: ', Result.ChatFormat, ' (', Src, ')');
end;

procedure RunTests(const DllDir, Model: string);
var
  H: TLocalModelHost;
  S: TLocalHostStatus;
  Dll: TLocalDllCheck;
  Msgs: TLocalMsgs;
  Text, Err, Verdict: string;
  St: TLocalGenStats;
  PP, TG: Double;
  C: TCanceller;
  P: TPieces;
  Stops: TLocalStrings;
  Total, Free_: Int64;
  O: TLocalLoadOptions;
begin
  Check(LocalEngineSupported, 'this build has the engine');
  Dll := CheckLlamaDir(DllDir);
  WriteLn('  ', Dll.Message);
  Check(Dll.Ok, 'the DLL folder is complete');
  if LocalSystemMemory(Total, Free_) then
  begin
    LocalRamCheck(0, 2048, Free_, Total, Verdict);
    WriteLn('  memory: ', LocalBytesText(Total), ' total, ', LocalBytesText(Free_), ' free');
  end;
  Check(Total > 0, 'memory is read');

  H := TLocalModelHost.Create(CreateLlamaEngine, True);
  try
    { a folder with no DLLs: refused, with the reason, before anything loads }
    O := Options(ExtractFilePath(ParamStr(0)) + 'no-such-folder', Model);
    H.LoadAsync(Model, O);
    S := WaitLoad(H);
    Check((S.State = lhEmpty) and (Pos('llama.dll', S.Error) > 0),
      'an empty DLL folder is refused: ' + S.Error);

    Check(H.LoadAsync(Model, Options(DllDir, Model)), 'load starts');
    S := WaitLoad(H);
    Check(S.State = lhReady, 'the model loaded: ' + S.Error);
    if S.State <> lhReady then Exit;
    WriteLn('  loaded ', S.ModelId, ' (', LocalBytesText(S.FileBytes), ') in ', S.LoadMs,
      ' ms, n_ctx ', S.NCtx, ', engine ', H.Engine.EngineName);

    Check(H.Engine.CountTokens('Hello, world!') in [2..8], 'the tokenizer counts: ' +
      IntToStr(H.Engine.CountTokens('Hello, world!')));

    SetLength(Msgs, 2);
    Msgs[0] := LocalMsg('system', 'You are a helpful assistant. Answer briefly.');
    Msgs[1] := LocalMsg('user', 'What is the capital of France?');
    Check(H.Run(Msgs, 48, 0, 'Test', Text, St, Err), 'a reply is generated: ' + Err);
    WriteLn('  reply: ', StringReplace(Text, #10, ' ', [rfReplaceAll]));
    LocalSpeeds(St.PromptTokens, St.ReplyTokens, St.FirstTokenMs, St.TotalMs, PP, TG);
    WriteLn(Format('  prompt %d tokens, reply %d tokens, first token after %d ms, total %d ms',
      [St.PromptTokens, St.ReplyTokens, St.FirstTokenMs, St.TotalMs]));
    WriteLn('  prompt ', LocalSpeedText(PP), ', generation ', LocalSpeedText(TG),
      ', finish: ', St.FinishReason);
    Check(Pos('paris', LowerCase(Text)) > 0, 'and it is the right one');
    Check((St.PromptTokens > 10) and (St.ReplyTokens > 0) and (St.ReplyTokens <= 48),
      'tokens are counted');
    Check((St.FirstTokenMs > 0) and (St.TotalMs >= St.FirstTokenMs) and (TG > 0),
      'speeds are measured');

    { a second turn, with history: the context is reused without trouble }
    SetLength(Msgs, 4);
    Msgs[2] := LocalMsg('assistant', Text);
    Msgs[3] := LocalMsg('user', 'And of Italy?');
    Check(H.Run(Msgs, 48, 0, 'Test', Text, St, Err), 'a second turn: ' + Err);
    WriteLn('  reply: ', StringReplace(Text, #10, ' ', [rfReplaceAll]));
    Check(Pos('rome', LowerCase(Text)) > 0, 'with the conversation in mind');

    (* With a stop word set, a piece that could be its start is held back
       until the next one shows it is not: here every ' <'. The vendored
       streaming loop then sent the held piece twice and dropped the one
       after it, so 'a < b' arrived as 'a < <'. *)
    SetLength(Msgs, 1);
    Msgs[0] := LocalMsg('user', 'Repeat this line exactly, with nothing before or after it:' +
      #10 + 'if a < b then c < d');
    P := TPieces.Create;
    SetLength(Stops, 1);
    Stops[0] := '<|im_end|>';
    H.Engine.StopWords := Stops;
    try
      Text := H.Engine.Generate(Msgs, 48, 0, P.Add, St);
      WriteLn('  pieces: ', StringReplace(P.Text, #10, ' ', [rfReplaceAll]));
      Check(StringReplace(P.Text, '|', '', [rfReplaceAll]) = Text, 'the pieces are the answer');
    finally
      H.Engine.StopWords := nil;
      P.Free;
    end;
    WriteLn('  reply: ', StringReplace(Text, #10, ' ', [rfReplaceAll]));
    Check(Pos('a < b', Text) > 0, 'the token after a held-back one arrives');
    Check(Pos('< <', Text) = 0, 'and the held-back one arrives once');

    { cancel }
    SetLength(Msgs, 1);
    Msgs[0] := LocalMsg('user', 'Count from 1 to 200, one number per line.');
    C := TCanceller.Create(True);
    C.Host := H;
    C.Start;
    Check(not H.Run(Msgs, 400, 0, 'Test', Text, St, Err) and (Err = 'cancelled'),
      'a generation is cancelled part-way: ' + Err);
    C.WaitFor;
    C.Free;
    WriteLn('  cancelled after ', St.ReplyTokens, ' tokens');
    Check((St.ReplyTokens >= 5) and (St.ReplyTokens < 400), 'well before its limit');
    Check(H.Status.State = lhReady, 'and the model is ready again');

    Check(H.BenchmarkAsync, 'benchmark starts');
    H.WaitIdle;
    S := H.Status;
    Check(S.HasBench and (S.BenchReplyPerSec > 0), 'benchmark: ' + S.BenchError);
    WriteLn('  benchmark: ', S.BenchReplyTokens, ' tokens, prompt ',
      LocalSpeedText(S.BenchPromptPerSec), ', generation ', LocalSpeedText(S.BenchReplyPerSec));

    H.UnloadAsync;
    H.WaitIdle;
    Check(H.Status.State = lhEmpty, 'unloaded');

    { a file that is not a model }
    H.LoadAsync(ParamStr(0), Options(DllDir, Model));
    S := WaitLoad(H);
    Check((S.State = lhEmpty) and (S.Error <> ''), 'a file that is not a model is refused: ' + S.Error);

    { and the real one loads again after that }
    H.LoadAsync(Model, Options(DllDir, Model));
    S := WaitLoad(H);
    Check(S.State = lhReady, 'the model loads again');
  finally
    H.Free;
  end;
end;

procedure Serve(const DllDir, Model, Gateway, Token: string; Want: Integer);
var
  H: TLocalModelHost;
  W: TLocalRelayWorker;
  S: TLocalHostStatus;
  WS: TLocalWorkerStatus;
  Seen, Waited: Integer;
  Last: string;
begin
  H := TLocalModelHost.Create(CreateLlamaEngine, True);
  W := TLocalRelayWorker.Create(H);
  try
    H.LoadAsync(Model, Options(DllDir, Model));
    S := WaitLoad(H);
    Check(S.State = lhReady, 'the model loaded: ' + S.Error);
    if S.State <> lhReady then Exit;
    Check(W.Start(Gateway, Token, 'win-test'), 'the worker starts');
    Seen := 0;
    Waited := 0;
    Last := '';
    while (Seen < Want) and (Waited < 600000) do
    begin
      Sleep(100);
      Inc(Waited, 100);
      WS := W.Status;
      if LocalWorkerStateText(WS) <> Last then
      begin
        Last := LocalWorkerStateText(WS);
        WriteLn('  worker: ', Last);
      end;
      if WS.Served + WS.Failed > Seen then
      begin
        Seen := WS.Served + WS.Failed;
        S := H.Status;
        WriteLn(Format('  request %d: served %d, failed %d; prompt %d tokens, reply %d tokens, %s; %s',
          [Seen, WS.Served, WS.Failed, S.Last.PromptTokens, S.Last.ReplyTokens,
           LocalSpeedText(S.LastReplyPerSec), WS.LastError]));
      end;
    end;
    WS := W.Status;
    Check(WS.Served >= Want, Format('%d requests served (%d failed)', [WS.Served, WS.Failed]));
    W.Stop;
    Check(W.Status.State = lwStopped, 'the worker stopped');
  finally
    W.Free;
    H.Free;
  end;
end;

begin
  try
    if ParamCount < 2 then
    begin
      WriteLn('usage: local_model_win_tests <dll folder> <model.gguf> [serve <gateway> <token> <n>]');
      Halt(2);
    end;
    if (ParamCount >= 6) and SameText(ParamStr(3), 'serve') then
      Serve(ParamStr(1), ParamStr(2), ParamStr(4), ParamStr(5), StrToIntDef(ParamStr(6), 1))
    else
      RunTests(ParamStr(1), ParamStr(2));
  except
    on E: Exception do
    begin
      Inc(Failures);
      WriteLn('FAIL: exception ', E.ClassName, ': ', E.Message);
    end;
  end;
  if Failures > 0 then
  begin
    WriteLn(Failures, ' failure(s)');
    Halt(1);
  end;
  WriteLn('local_model_win_tests: OK');
end.
