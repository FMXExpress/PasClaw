program local_model_win_tests;
(*
  A real model through the local-model engine (docs/local-models.md), on
  64-bit Windows -- or under 64-bit Wine, which is how it is run from Linux.
  Needs what PasClaw does not ship: a folder with the llama.cpp DLLs and a
  GGUF file.

    local_model_win_tests <dll folder> <model.gguf> [question] [expected]
        the folder check; a load through the host (off the main thread);
        which chat format the engine took; the tokenizer; one answer,
        streamed, with tokens and speeds measured; a second turn that reads
        only what is new; a stop word; a generation cancelled part-way; the
        benchmark; unload; a model file that is not one; a DLL folder that
        is empty. LM_CHAT_FORMAT names a chat format in place of the
        model's own; LM_ENGINE_LOG=1 lets llama.cpp's log through.

    local_model_win_tests check <dll folder>
        what the folder check says of a folder, and nothing else.

    local_model_win_tests rawload <dll folder>
        loads the library from the folder without the folder check first:
        what the load itself says of a folder the check would have refused.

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
  PasClaw.Client.LocalModel.LlamaApi,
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
  Result.ChatFormat := ResolveChatFormat(GetEnvironmentVariable('LM_CHAT_FORMAT'), Src);
  Result.DllDir := DllDir;
  { LM_ENGINE_LOG=1 lets llama.cpp's own log through: it is where the reason
    for a model that will not load is written }
  Result.EngineLog := GetEnvironmentVariable('LM_ENGINE_LOG') = '1';
  if Model = '' then Exit;
  WriteLn('  chat format asked for: ', Result.ChatFormat, ' (', Src, ')');
end;

(* LM_SHOW_PROMPT=1: the conversation as the model is given it. *)
procedure ShowPrompt(Engine: TLocalEngine; const Msgs: TLocalMsgs);
begin
  if GetEnvironmentVariable('LM_SHOW_PROMPT') = '1' then
    WriteLn('  prompt text: ', StringReplace(Engine.PromptText(Msgs), #10, '\n',
      [rfReplaceAll]));
end;

procedure RunTests(const DllDir, Model, Question, Expected: string);
var
  First: Integer;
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
    Check((S.State = lhEmpty) and (Pos('llama.dll is not in', S.Error) > 0),
      'an empty DLL folder is refused: ' + S.Error);

    Check(H.LoadAsync(Model, Options(DllDir, Model)), 'load starts');
    S := WaitLoad(H);
    Check(S.State = lhReady, 'the model loaded: ' + S.Error);
    if S.State <> lhReady then Exit;
    WriteLn('  loaded ', S.ModelId, ' (', LocalBytesText(S.FileBytes), ') in ', S.LoadMs,
      ' ms, n_ctx ', S.NCtx, ', engine ', H.Engine.EngineName);
    WriteLn('  library: ', LlamaBuildSeen);
    WriteLn('  chat format used: ', S.ChatFormat);
    Check(S.ChatFormat <> '', 'the engine says how it writes the conversation out');

    Check(H.Engine.CountTokens('Hello, world!') in [2..8], 'the tokenizer counts: ' +
      IntToStr(H.Engine.CountTokens('Hello, world!')));

    SetLength(Msgs, 2);
    Msgs[0] := LocalMsg('system', 'You are a helpful assistant. Answer briefly.');
    Msgs[1] := LocalMsg('user', Question);
    ShowPrompt(H.Engine, Msgs);
    Check(H.Run(Msgs, 64, 0, 'Test', Text, St, Err), 'a reply is generated: ' + Err);
    WriteLn('  question: ', Question);
    WriteLn('  reply: ', StringReplace(Text, #10, ' ', [rfReplaceAll]));
    LocalSpeeds(LocalPromptRead(St), St.ReplyTokens, St.FirstTokenMs, St.TotalMs, PP, TG);
    WriteLn(Format('  prompt %d tokens (%d read), reply %d tokens, first token after %d ms, total %d ms',
      [St.PromptTokens, LocalPromptRead(St), St.ReplyTokens, St.FirstTokenMs, St.TotalMs]));
    WriteLn('  prompt ', LocalSpeedText(PP), ', generation ', LocalSpeedText(TG),
      ', finish: ', St.FinishReason);
    Check(Pos(LowerCase(Expected), LowerCase(Text)) > 0, 'and it is the right one (' + Expected + ')');
    Check((Pos('<think>', Text) = 0) and (Pos('</think>', Text) = 0) and (Pos('<|', Text) = 0),
      'with no thinking and no markers in it');
    Check(Text = Trim(Text), 'and no white space around it');
    First := St.PromptTokens;
    Check((St.PromptTokens > 10) and (St.ReplyTokens > 0) and (St.ReplyTokens <= 64),
      'tokens are counted');
    Check((St.FirstTokenMs > 0) and (St.TotalMs >= St.FirstTokenMs) and (TG > 0),
      'speeds are measured');

    { a second turn, with history: the context is reused without trouble }
    SetLength(Msgs, 4);
    Msgs[2] := LocalMsg('assistant', Text);
    Msgs[3] := LocalMsg('user', 'And what is the capital of Italy?');
    ShowPrompt(H.Engine, Msgs);
    Check(H.Run(Msgs, 64, 0, 'Test', Text, St, Err), 'a second turn: ' + Err);
    WriteLn('  reply: ', StringReplace(Text, #10, ' ', [rfReplaceAll]));
    Check(Pos('rome', LowerCase(Text)) > 0, 'with the conversation in mind');
    WriteLn(Format('  second turn: prompt %d tokens, %d of them read', [St.PromptTokens,
      LocalPromptRead(St)]));
    Check(St.PromptTokens > First, 'its prompt is the longer one');
    (* LM_NO_REUSE=1 for a model that cannot forget part of what it read
       (one with recurrent layers): llama.cpp says so and all is read again *)
    if GetEnvironmentVariable('LM_NO_REUSE') = '1' then
      Check(LocalPromptRead(St) = St.PromptTokens, 'all of it read again, as asked for this model')
    else
      Check(LocalPromptRead(St) < St.PromptTokens,
        'and the start of it, which the model had read, was not read again');

    (* A stop word ends the answer where it would begin, and is not part of
       it. With one set, a piece that could be its start is held back until
       the next piece settles it; what the listener hears is still exactly
       the answer. *)
    SetLength(Msgs, 1);
    Msgs[0] := LocalMsg('user', 'Write the numbers from 1 to 9 separated by commas, like this: 1, 2, 3 and so on. Nothing else.');
    P := TPieces.Create;
    SetLength(Stops, 2);
    Stops[0] := '<|im_end|>';
    Stops[1] := ', 6';
    H.Engine.StopWords := Stops;
    try
      H.Engine.ResetCancel;
      Text := H.Engine.Generate(Msgs, 48, 0, P.Add, St);
      WriteLn('  pieces: ', StringReplace(P.Text, #10, ' ', [rfReplaceAll]));
      Check(StringReplace(P.Text, '|', '', [rfReplaceAll]) = Text, 'the pieces are the answer');
    finally
      H.Engine.StopWords := nil;
      P.Free;
    end;
    WriteLn('  reply: ', StringReplace(Text, #10, ' ', [rfReplaceAll]), '  (finish: ', St.FinishReason, ')');
    Check(Pos('4, 5', Text) > 0, 'the answer runs up to the stop word');
    Check((Pos('6', Text) = 0) and (St.FinishReason = 'stop'), 'and ends there, without it');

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

procedure CheckFolder(const DllDir: string);
var
  Dll: TLocalDllCheck;
  I: Integer;
begin
  Dll := CheckLlamaDir(DllDir);
  WriteLn('  ok: ', Dll.Ok, ', llama.dll present: ', Dll.Present, ', wrong build: ', Dll.WrongBuild,
    ', needs the C++ runtime: ', Dll.NeedsRuntime);
  Write('  CPU backends:');
  for I := 0 to High(Dll.CpuBackends) do Write(' ', Dll.CpuBackends[I]);
  WriteLn;
  WriteLn('  message: ', Dll.Message);
end;

procedure RawLoad(const DllDir: string);
begin
  try
    LlamaLoad(DllDir, nil);
    WriteLn('  loaded: ', LlamaBuildSeen);
  except
    on E: Exception do
    begin
      WriteLn('  refused: ', E.Message);
      WriteLn('  seen: ', LlamaBuildSeen);
    end;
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
      WriteLn('usage: local_model_win_tests <dll folder> <model.gguf> [question] [expected]');
      WriteLn('       local_model_win_tests <dll folder> <model.gguf> serve <gateway> <token> <n>');
      WriteLn('       local_model_win_tests check <dll folder>');
      WriteLn('       local_model_win_tests rawload <dll folder>');
      Halt(2);
    end;
    if SameText(ParamStr(1), 'check') then
      CheckFolder(ParamStr(2))
    else if SameText(ParamStr(1), 'rawload') then
      RawLoad(ParamStr(2))
    else if (ParamCount >= 6) and SameText(ParamStr(3), 'serve') then
      Serve(ParamStr(1), ParamStr(2), ParamStr(4), ParamStr(5), StrToIntDef(ParamStr(6), 1))
    else if ParamCount >= 4 then
      RunTests(ParamStr(1), ParamStr(2), ParamStr(3), ParamStr(4))
    else
      RunTests(ParamStr(1), ParamStr(2), 'What is the capital of France?', 'Paris');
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
