program running_stats_tests;
(*
  Session stats while a turn runs.

  meta.stats used to be written only when a turn ended, so a 35-minute
  turn showed no tokens and no cost until it was over. Now the tool loop
  hands its counters on after every model call (TToolLoopConfig.
  OnRunningStats), the CLI and the gateway add them to the session file
  (AddSessionFileStats), and the end of the turn adds only the rest
  (UnpersistedTurnStats).

  Pinned here:
    - the callback runs after every provider call, the step-limit wrap-up
      included, and the deltas it gets add up to the turn's totals;
    - a callback that says False (not written) gets the same counters
      again next time, summed with the new ones; one that raises costs
      the turn nothing;
    - UnpersistedTurnStats is the totals minus what was written, and all
      of it with no callback;
    - AddSessionFileStats adds to the file on disk, creates a file for a
      session that has none, and leaves a file it cannot read alone;
    - end to end: the stats on disk grow DURING the turn, and after the
      end-of-turn accumulate every token is counted exactly once.

  No network: the provider is a small ILLMProvider in this file.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes,
  PasClaw.Utils,
  PasClaw.Agent.Mode,
  PasClaw.Providers.Types,
  PasClaw.Providers.Intf,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Session.Store,
  PasClaw.Tools.ToolLoop;

const
  IN_PER_CALL  = 100;
  OUT_PER_CALL = 7;
  CACHE_READ   = 3;

var
  Failures: Integer = 0;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if not Cond then
  begin
    Inc(Failures);
    WriteLn('FAIL: ', Msg);
  end;
end;

procedure CheckEq(Got, Want: Int64; const Msg: string);
begin
  Check(Got = Want, Format('%s (got %d, want %d)', [Msg, Got, Want]));
end;

procedure CheckEqStr(const Got, Want, Msg: string);
begin
  Check(Got = Want, Format('%s (got "%s", want "%s")', [Msg, Got, Want]));
end;

type
  (* Calls a tool on its first ToolRounds calls, then answers. Records the
     stats on disk for WatchId at each call, so the test can see them grow
     while the turn is still running. *)
  TScriptProvider = class(TInterfacedObject, ILLMProvider)
  public
    ToolRounds: Integer;
    Calls: Integer;
    WatchId: string;
    SeenOnDisk: array of Int64;   { input tokens on disk when call i began }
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
function TScriptProvider.SupportsStreaming: Boolean;    begin Result := False; end;

function TScriptProvider.Chat(const Messages: array of TMessage;
                              const Tools: array of TToolDefinition;
                              const Model: string;
                              const Options: TChatOptions): TLLMResponse;
var
  S: TSession;
begin
  Inc(Calls);
  if WatchId <> '' then
  begin
    S := TSession.Create(WatchId);
    try
      SetLength(SeenOnDisk, Length(SeenOnDisk) + 1);
      SeenOnDisk[High(SeenOnDisk)] := S.Meta.Stats.InputTokens;
    finally
      S.Free;
    end;
  end;
  Result := Default(TLLMResponse);
  Result.StatusCode := 200;
  Result.Usage.InputTokens     := IN_PER_CALL;
  Result.Usage.OutputTokens    := OUT_PER_CALL;
  Result.Usage.CacheReadTokens := CACHE_READ;
  if (Calls <= ToolRounds) and (Options.ToolChoice <> 'none') then
  begin
    Result.Content := 'working';
    SetLength(Result.ToolCalls, 1);
    Result.ToolCalls[0].Id             := 'c' + IntToStr(Calls);
    Result.ToolCalls[0].Kind           := 'function';
    Result.ToolCalls[0].Func.Name      := 'fake_note';
    Result.ToolCalls[0].Func.Arguments := '{}';
    Result.FinishReason := 'tool_calls';
  end
  else
  begin
    Result.Content := 'all done';
    Result.FinishReason := 'stop';
  end;
end;

function TScriptProvider.ChatStream(const Messages: array of TMessage;
                                    const Tools: array of TToolDefinition;
                                    const Model: string;
                                    const Options: TChatOptions;
                                    OnChunk: TStreamCallback): TLLMResponse;
begin
  Result := Chat(Messages, Tools, Model, Options);
end;

type
  TRecorder = class
  public
    Calls: Integer;
    SumIn, SumOut, SumCacheRead, SumTools: Int64;
    RefuseCall: Integer;     { this call says False (not written) }
    RaiseCall: Integer;      { this call raises }
    FileId: string;          { '' = only count; else write to this session }
    function OnStats(const Usage: TUsageInfo; ToolCalls, TruncatedBytes: Int64): Boolean;
  end;

function TRecorder.OnStats(const Usage: TUsageInfo; ToolCalls, TruncatedBytes: Int64): Boolean;
var
  D: TSessionStats;
begin
  Inc(Calls);
  if Calls = RaiseCall then raise Exception.Create('disk full');
  if Calls = RefuseCall then Exit(False);
  Inc(SumIn, Usage.InputTokens);
  Inc(SumOut, Usage.OutputTokens);
  Inc(SumCacheRead, Usage.CacheReadTokens);
  Inc(SumTools, ToolCalls);
  Result := True;
  if FileId <> '' then
  begin
    D := Default(TSessionStats);
    D.InputTokens     := Usage.InputTokens;
    D.OutputTokens    := Usage.OutputTokens;
    D.CacheReadTokens := Usage.CacheReadTokens;
    D.ToolCalls       := ToolCalls;
    D.TruncationBytesSaved := TruncatedBytes;
    Result := AddSessionFileStats(FileId, D);
  end;
end;

function HandleFakeNote(const A: string; out E: string): string;
begin
  E := '';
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
  T.Category    := tcReadOnly;
  Result.Register(T);
end;

function RunTurn(Prov: TScriptProvider; Rec: TRecorder; MaxIter: Integer;
                 out Loop: TToolLoopResult): Boolean;
var
  Reg: TToolRegistry;
  IProv: ILLMProvider;
  Cfg: TToolLoopConfig;
  Msgs: array of TMessage;
begin
  Reg := MakeRegistry;
  IProv := Prov;
  try
    Cfg := Default(TToolLoopConfig);
    Cfg.Provider      := IProv;
    Cfg.Registry      := Reg;
    Cfg.Model         := 'fake';
    Cfg.MaxIterations := MaxIter;
    Cfg.Mode          := pmBuild;
    if Rec <> nil then Cfg.OnRunningStats := Rec.OnStats;
    SetLength(Msgs, 1);
    Msgs[0] := MakeMessage(mrUser, 'do the work');
    Result := RunToolLoop(Cfg, Msgs, Loop);
  finally
    Reg.Free;
  end;
end;

procedure TestEveryCall;
var
  Prov: TScriptProvider;
  Rec: TRecorder;
  Loop: TToolLoopResult;
  U: TUsageInfo;
  TC, TB: Int64;
begin
  Prov := TScriptProvider.Create;
  Prov._AddRef;   { the test reads it after the loop's own reference is gone }
  Prov.ToolRounds := 3;
  Rec := TRecorder.Create;
  try
    Check(RunTurn(Prov, Rec, 10, Loop), 'every: turn runs');
    CheckEq(Prov.Calls, 4, 'every: three tool rounds and the answer');
    CheckEq(Rec.Calls, 4, 'every: the callback ran after each of the 4 provider calls');
    CheckEq(Rec.SumIn, Loop.TotalUsage.InputTokens, 'every: input deltas add up to the total');
    CheckEq(Rec.SumOut, Loop.TotalUsage.OutputTokens, 'every: output deltas add up to the total');
    CheckEq(Rec.SumCacheRead, Loop.TotalUsage.CacheReadTokens, 'every: cache-read deltas add up');
    CheckEq(Rec.SumTools, Loop.ToolCallsDispatched, 'every: tool-call deltas add up');
    CheckEq(Loop.PersistedUsage.InputTokens, Loop.TotalUsage.InputTokens, 'every: all of it persisted');
    UnpersistedTurnStats(Loop, U, TC, TB);
    CheckEq(U.InputTokens + U.OutputTokens + U.CacheReadTokens + TC, 0,
            'every: nothing left for the end of the turn');
  finally
    Rec.Free;
  end;
end;

procedure TestRefusedAndRaised;
var
  Prov: TScriptProvider;
  Rec: TRecorder;
  Loop: TToolLoopResult;
  U: TUsageInfo;
  TC, TB: Int64;
begin
  Prov := TScriptProvider.Create;
  Prov._AddRef;   { the test reads it after the loop's own reference is gone }
  Prov.ToolRounds := 3;
  Rec := TRecorder.Create;
  Rec.RefuseCall := 2;
  Rec.RaiseCall  := 4;
  try
    Check(RunTurn(Prov, Rec, 10, Loop), 'refused: a raising callback does not fail the turn');
    CheckEq(Loop.TotalUsage.InputTokens, 4 * IN_PER_CALL, 'refused: totals as ever');
    { call 1 wrote 1 call's worth; 2 refused; 3 wrote calls 2+3; 4 raised }
    CheckEq(Rec.SumIn, 3 * IN_PER_CALL, 'refused: the refused call is handed on again with the next');
    UnpersistedTurnStats(Loop, U, TC, TB);
    CheckEq(U.InputTokens, IN_PER_CALL, 'refused: the raised call is left for the end of the turn');
    CheckEq(U.InputTokens + Rec.SumIn, Loop.TotalUsage.InputTokens, 'refused: persisted + rest = total');
  finally
    Rec.Free;
  end;
end;

procedure TestNoCallback;
var
  Prov: TScriptProvider;
  Loop: TToolLoopResult;
  U: TUsageInfo;
  TC, TB: Int64;
begin
  Prov := TScriptProvider.Create;
  Prov._AddRef;   { the test reads it after the loop's own reference is gone }
  Prov.ToolRounds := 2;
  Check(RunTurn(Prov, nil, 10, Loop), 'none: turn runs');
  UnpersistedTurnStats(Loop, U, TC, TB);
  CheckEq(U.InputTokens, Loop.TotalUsage.InputTokens, 'none: the end of the turn counts everything');
  CheckEq(TC, Loop.ToolCallsDispatched, 'none: tool calls too');
end;

procedure TestWrapUpCall;
var
  Prov: TScriptProvider;
  Rec: TRecorder;
  Loop: TToolLoopResult;
begin
  { The model wants a tool on every call: the step limit stops it and the
    wrap-up call (tools off) answers. That call's tokens are handed on too. }
  Prov := TScriptProvider.Create;
  Prov._AddRef;   { the test reads it after the loop's own reference is gone }
  Prov.ToolRounds := 1000;
  Rec := TRecorder.Create;
  try
    Check(RunTurn(Prov, Rec, 2, Loop), 'wrap: turn runs');
    Check(Loop.HitMaxIterations, 'wrap: stopped at the limit');
    CheckEq(Rec.SumIn, Loop.TotalUsage.InputTokens, 'wrap: the wrap-up call is handed on as well');
    CheckEq(Rec.Calls, Prov.Calls, 'wrap: one hand-over per provider call');
  finally
    Rec.Free;
  end;
end;

procedure TestAddSessionFileStats;
var
  Id: string;
  S: TSession;
  D: TSessionStats;
begin
  Id := 'running-stats-' + IntToStr(Random(MaxInt));
  S := TSession.Create(Id);
  try
    S.Messages := [MakeMessage(mrUser, 'hello')];
    S.Meta.Stats.InputTokens := 50;
    S.Meta.Stats.Turns := 2;
    S.Save;
  finally
    S.Free;
  end;
  D := Default(TSessionStats);
  D.InputTokens := 10; D.OutputTokens := 4; D.ToolCalls := 1;
  Check(AddSessionFileStats(Id, D), 'file: added');
  S := TSession.Create(Id);
  try
    CheckEq(S.Meta.Stats.InputTokens, 60, 'file: input added to what was there');
    CheckEq(S.Meta.Stats.OutputTokens, 4, 'file: output added');
    CheckEq(S.Meta.Stats.Turns, 2, 'file: turns untouched by a running update');
    CheckEq(Length(S.Messages), 1, 'file: the transcript is kept');
  finally
    S.Free;
  end;

  { no file yet: one is made }
  Id := 'running-stats-new-' + IntToStr(Random(MaxInt));
  Check(not FileExists(SessionPath(Id)), 'new: precondition, no file');
  Check(AddSessionFileStats(Id, D), 'new: added');
  S := TSession.Create(Id);
  try
    Check(S.MetaExists, 'new: the session now exists');
    CheckEq(S.Meta.Stats.InputTokens, 10, 'new: with the stats');
    Check(S.Meta.CreatedAt > 0, 'new: with a creation time');
    { no model given: none written }
    CheckEqStr(S.Meta.Model, '', 'new: no model when none given');
  finally
    S.Free;
  end;

  (* Model and provider: a new file gets them, so /v1/stats can put a
     first turn's running tokens in its by-model and by-provider
     breakdowns (it skips a session with no model). A file that names
     them already keeps its own; the end-of-turn save sets the current. *)
  Id := 'running-stats-model-' + IntToStr(Random(MaxInt));
  Check(AddSessionFileStats(Id, D, 'model-a', 'prov-a'), 'model: added');
  S := TSession.Create(Id);
  try
    CheckEqStr(S.Meta.Model, 'model-a', 'model: a new file names the model');
    CheckEqStr(S.Meta.Provider, 'prov-a', 'model: and the provider');
  finally
    S.Free;
  end;
  Check(AddSessionFileStats(Id, D, 'model-b', 'prov-b'), 'model: added again');
  S := TSession.Create(Id);
  try
    CheckEqStr(S.Meta.Model, 'model-a', 'model: an existing model is kept');
    CheckEqStr(S.Meta.Provider, 'prov-a', 'model: an existing provider is kept');
    CheckEq(S.Meta.Stats.InputTokens, 20, 'model: both adds counted');
  finally
    S.Free;
  end;

  { a file that does not parse is never overwritten }
  Id := 'running-stats-bad-' + IntToStr(Random(MaxInt));
  WriteFileText(SessionPath(Id), '{not json');
  Check(not AddSessionFileStats(Id, D), 'bad: refused');
  Check(ReadFileText(SessionPath(Id)) = '{not json', 'bad: left as it was');

  Check(not AddSessionFileStats('../escape', D), 'unsafe id refused');
end;

procedure TestEndToEnd;
var
  Prov: TScriptProvider;
  Rec: TRecorder;
  Loop: TToolLoopResult;
  Id: string;
  S: TSession;
  U: TUsageInfo;
  TC, TB: Int64;
  Before: Int64;
begin
  Id := 'running-stats-e2e-' + IntToStr(Random(MaxInt));
  S := TSession.Create(Id);
  try
    S.Messages := [MakeMessage(mrUser, 'earlier')];
    S.Meta.Stats.InputTokens := 1000;
    S.Meta.Stats.Turns := 1;
    S.Save;
  finally
    S.Free;
  end;
  Before := 1000;

  Prov := TScriptProvider.Create;
  Prov._AddRef;   { the test reads it after the loop's own reference is gone }
  Prov.ToolRounds := 3;
  Prov.WatchId := Id;
  Rec := TRecorder.Create;
  Rec.FileId := Id;
  try
    Check(RunTurn(Prov, Rec, 10, Loop), 'e2e: turn runs');
    CheckEq(Length(Prov.SeenOnDisk), 4, 'e2e: provider saw the file at each call');
    CheckEq(Prov.SeenOnDisk[0], Before, 'e2e: nothing written before the first call');
    CheckEq(Prov.SeenOnDisk[3], Before + 3 * IN_PER_CALL,
            'e2e: by the 4th call the first three are on disk -- while the turn runs');
  finally
    Rec.Free;
  end;

  { The end of the turn, as the gateway does it: load, add the rest, save. }
  S := TSession.Create(Id);
  try
    UnpersistedTurnStats(Loop, U, TC, TB);
    AccumulateTurnStats(S.Meta, U.InputTokens, U.OutputTokens, U.CacheReadTokens,
                        U.CacheCreatedTokens, TC, TB);
    S.Save;
  finally
    S.Free;
  end;
  S := TSession.Create(Id);
  try
    CheckEq(S.Meta.Stats.InputTokens, Before + Loop.TotalUsage.InputTokens,
            'e2e: every input token counted exactly once');
    CheckEq(S.Meta.Stats.OutputTokens, Loop.TotalUsage.OutputTokens,
            'e2e: every output token counted exactly once');
    CheckEq(S.Meta.Stats.ToolCalls, Loop.ToolCallsDispatched, 'e2e: tool calls once');
    CheckEq(S.Meta.Stats.Turns, 2, 'e2e: the turn counted once, at its end');
  finally
    S.Free;
  end;
end;

begin
  Randomize;
  TestEveryCall;
  TestRefusedAndRaised;
  TestNoCallback;
  TestWrapUpCall;
  TestAddSessionFileStats;
  TestEndToEnd;
  if Failures > 0 then
  begin
    WriteLn(Format('running_stats_tests: %d failure(s)', [Failures]));
    Halt(1);
  end;
  WriteLn('running_stats_tests: OK');
end.
