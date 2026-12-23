program spawn_brief_tests;
(*
  What `spawn`, `spawn_background` and `spawn_send` promise beyond running
  a subagent:

    - the tool descriptions coach the brief, and stay small;
    - a child's system prompt ends with the report instruction (a spec can
      opt out), a plan-mode child's with the plan shape, and a run stopped
      at its step limit is asked for the same shape;
    - `context` hands the parent's conversation over, marked as background,
      inside a budget, tool output left out of "summary", secrets redacted;
    - spawn_send continues a finished subagent with its conversation, by
      any handle of it; refused while it runs; a handle from before a
      restart, or one the history has dropped, is refused saying why;
    - `mode`: a plan-mode child's mutating call is refused by the loop's
      own gate; a read-only turn can start only a plan-mode child; a spec
      can pin a mode.

  One scripted provider stands in for every model: it does what the last
  user message tells it to (CALL:<tool>:<json> -> that tool call), so the
  parent's loop and the child's are both real RunToolLoop runs.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, SyncObjs,
  PasClaw.Config,
  PasClaw.JSON,
  PasClaw.Providers.Intf,
  PasClaw.Providers.Types,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.ToolLoop,
  PasClaw.Agent.Mode,
  PasClaw.Agent.Prompt,
  PasClaw.Agent.Subagent,
  PasClaw.Agent.SubagentBg;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Halt(1);
end;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

procedure Has(const Haystack, Needle, Msg: string);
begin
  if Pos(Needle, Haystack) <= 0 then
    Fail_(Msg + ' (needle "' + Needle + '" missing from "' + Copy(Haystack, 1, 600) + '")');
end;

procedure HasNot(const Haystack, Needle, Msg: string);
begin
  if Pos(Needle, Haystack) > 0 then
    Fail_(Msg + ' (needle "' + Needle + '" present in "' + Copy(Haystack, 1, 600) + '")');
end;

procedure Eq(const Got, Want, Msg: string);
begin
  if Got <> Want then
    Fail_(Msg + ' (got "' + Copy(Got, 1, 300) + '", want "' + Copy(Want, 1, 300) + '")');
end;

{ ------------------------------------------------------------ the model }

type
  TSeenCall = record
    System: string;
    Msgs:   TMessageArray;
  end;

  TScripted = class(TInterfacedObject, ILLMProvider)
  public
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

var
  GSeenLock: TCriticalSection;
  GSeen: array of TSeenCall;
  GCallSeq: Integer = 0;
  GEntered, GRelease: TEvent;   { a model call that starts with BLOCK waits }
  GMutRuns: Integer = 0;        { times the mutating tool really ran }

procedure ResetSeen;
begin
  GSeenLock.Enter;
  try
    SetLength(GSeen, 0);
  finally
    GSeenLock.Leave;
  end;
end;

{ The calls made under a system prompt containing Marker ('' = all). }
function SeenCount(const Marker: string): Integer;
var
  i: Integer;
begin
  Result := 0;
  GSeenLock.Enter;
  try
    for i := 0 to High(GSeen) do
      if (Marker = '') or (Pos(Marker, GSeen[i].System) > 0) then Inc(Result);
  finally
    GSeenLock.Leave;
  end;
end;

{ The Nth (0-based) call under such a prompt. }
function SeenAt(const Marker: string; N: Integer): TSeenCall;
var
  i, k: Integer;
begin
  Result := Default(TSeenCall);
  k := 0;
  GSeenLock.Enter;
  try
    for i := 0 to High(GSeen) do
      if (Marker = '') or (Pos(Marker, GSeen[i].System) > 0) then
      begin
        if k = N then Exit(GSeen[i]);
        Inc(k);
      end;
  finally
    GSeenLock.Leave;
  end;
  Fail_('no call ' + IntToStr(N) + ' under "' + Marker + '"');
end;

function LastSeen(const Marker: string): TSeenCall;
begin
  Result := SeenAt(Marker, SeenCount(Marker) - 1);
end;

function TScripted.Chat(const Messages: array of TMessage;
                        const Tools:    array of TToolDefinition;
                        const Model:    string;
                        const Options:  TChatOptions): TLLMResponse;
var
  i, P, Users: Integer;
  Last, First, Txt, Name: string;
  S: TSeenCall;
  LastM: TMessage;
begin
  Result := Default(TLLMResponse);
  Result.StatusCode   := 200;
  Result.FinishReason := 'stop';
  Result.Usage.InputTokens  := 10;
  Result.Usage.OutputTokens := 3;

  S.System := Options.SystemPrompt;
  SetLength(S.Msgs, Length(Messages));
  for i := 0 to High(Messages) do S.Msgs[i] := Messages[i];
  GSeenLock.Enter;
  try
    SetLength(GSeen, Length(GSeen) + 1);
    GSeen[High(GSeen)] := S;
  finally
    GSeenLock.Leave;
  end;

  Users := 0;
  First := '';
  Last := '';
  for i := 0 to High(Messages) do
    if Messages[i].Role = mrUser then
    begin
      Inc(Users);
      if First = '' then First := StripTurnClock(Messages[i].Content);
      Last := StripTurnClock(Messages[i].Content);
    end;
  LastM := Messages[High(Messages)];

  if Copy(Last, 1, 5) = 'BLOCK' then
  begin
    GEntered.SetEvent;
    GRelease.WaitFor(15000);
  end;

  { The step-limit wrap-up call. }
  if Copy(Last, 1, 20) = '[step limit reached]' then
  begin
    Result.Content := 'WRAPUP';
    Exit;
  end;
  { LOOP: call the read-only tool for ever, to run into the step limit. }
  if Copy(First, 1, 4) = 'LOOP' then
  begin
    SetLength(Result.ToolCalls, 1);
    Result.ToolCalls[0].Id := 'c' + IntToStr(InterlockedIncrement(GCallSeq));
    Result.ToolCalls[0].Kind := 'function';
    Result.ToolCalls[0].Func.Name := 'ro';
    Result.ToolCalls[0].Func.Arguments := '{}';
    Result.FinishReason := 'tool_calls';
    Exit;
  end;
  { A tool result came back: say what it was. }
  if LastM.Role = mrTool then
  begin
    Result.Content := 'GOT[' + LastM.Content + ']';
    Exit;
  end;
  { CALL:<tool>:<json> -- on the message's first line. }
  if Copy(Last, 1, 5) = 'CALL:' then
  begin
    Txt := Copy(Last, 6, MaxInt);
    P := Pos(#10, Txt);
    if P > 0 then Txt := TrimRight(Copy(Txt, 1, P - 1));
    P := Pos(':', Txt);
    Name := Copy(Txt, 1, P - 1);
    SetLength(Result.ToolCalls, 1);
    Result.ToolCalls[0].Id := 'c' + IntToStr(InterlockedIncrement(GCallSeq));
    Result.ToolCalls[0].Kind := 'function';
    Result.ToolCalls[0].Func.Name := Name;
    Result.ToolCalls[0].Func.Arguments := Copy(Txt, P + 1, MaxInt);
    Result.Content := 'SAID-WITH-THE-CALL';
    Result.FinishReason := 'tool_calls';
    Exit;
  end;
  { Otherwise an answer that shows how much conversation it was given. }
  Result.Content := Format('ECHO[%s] users=%d first=[%s]', [Last, Users, First]);
end;

function TScripted.ChatStream(const Messages: array of TMessage;
                              const Tools:    array of TToolDefinition;
                              const Model:    string;
                              const Options:  TChatOptions;
                              OnChunk: TStreamCallback): TLLMResponse;
begin
  Result := Chat(Messages, Tools, Model, Options);
end;

function TScripted.GetDefaultModel: string;       begin Result := 'fake'; end;
function TScripted.GetName: string;               begin Result := 'scripted'; end;
function TScripted.SupportsThinking: Boolean;     begin Result := False; end;
function TScripted.SupportsNativeSearch: Boolean; begin Result := False; end;
function TScripted.SupportsStreaming: Boolean;    begin Result := False; end;

{ ------------------------------------------------------------- the rig }

function Tool_Mut(const ArgsJSON: string; out ErrMsg: string): string;
begin
  ErrMsg := '';
  InterlockedIncrement(GMutRuns);
  Result := 'MUTATED';
end;

function Tool_Ro(const ArgsJSON: string; out ErrMsg: string): string;
begin
  ErrMsg := '';
  Result := 'READ sk-abcdefghijklmnopqrstuvwxyz012345 TOOLOUTPUT-MARK';
end;

type
  TRig = record
    Provider: ILLMProvider;
    Reg:      TToolRegistry;
    Coord:    TBackgroundSpawnCoordinator;
    Spawn:    TSpawnTool;
  end;

const
  ChildMark  = 'you are the child';
  ParentMark = 'you are the parent';

{ Three agents: "worker" (every tool, 3 steps), "quiet" (report off) and
  "planner" (pinned to plan mode). }
function MakeRig: TRig;
var
  Specs: TSubagentSpecArray;
  Ctx: TSubagentContext;
  T: TTool;
  i: Integer;
begin
  Result.Provider := TScripted.Create;
  Result.Reg := TToolRegistry.Create;
  T := Default(TTool);
  T.Name := 'mut'; T.Description := 'changes things';
  T.Schema := '{"type":"object","properties":{}}';
  T.Handler := Tool_Mut; T.Category := tcMutating; T.IsCore := True;
  Result.Reg.Register(T);
  T := Default(TTool);
  T.Name := 'ro'; T.Description := 'reads things';
  T.Schema := '{"type":"object","properties":{}}';
  T.Handler := Tool_Ro; T.Category := tcReadOnly; T.IsCore := True;
  Result.Reg.Register(T);

  SetLength(Specs, 3);
  for i := 0 to 2 do
  begin
    Specs[i].Description  := 'a test agent';
    Specs[i].SystemPrompt := ChildMark;
    SetLength(Specs[i].Tools, 1);
    Specs[i].Tools[0] := '*';
    Specs[i].Model   := '';
    Specs[i].MaxIter := 3;
  end;
  Specs[0].Name := 'worker';
  Specs[1].Name := 'quiet';   Specs[1].Report := 'off';
  Specs[2].Name := 'planner'; Specs[2].Mode := 'plan';

  Ctx := Default(TSubagentContext);
  Ctx.Provider       := Result.Provider;
  Ctx.ParentRegistry := Result.Reg;
  Ctx.DefaultModel   := 'fake';
  Result.Coord := RegisterBackgroundSpawnTools(Result.Reg, Ctx, Specs);
  Result.Spawn := RegisterSpawnTool(Result.Reg, Ctx, Specs);
end;

{ A parent turn: one RunToolLoop in Mode whose user message is UserText.
  Returns the loop's final text; ToolResult is the first tool result in
  its history (what the spawn call answered). }
{ The chat the next ParentTurn belongs to ('' = the coordinator's own). }
var
  GTurnChat: string = '';

function ParentTurn(const R: TRig; Mode: TPasClawMode; const Before: array of TMessage;
  const UserText, SystemPrompt: string; out ToolResult: string): string;
var
  Cfg: TToolLoopConfig;
  Msgs: TMessageArray;
  Loop: TToolLoopResult;
  i: Integer;
begin
  Cfg := Default(TToolLoopConfig);
  Cfg.Provider := R.Provider;
  Cfg.Registry := R.Reg;
  Cfg.Model := 'fake';
  Cfg.MaxIterations := 4;
  Cfg.Mode := Mode;
  Cfg.Options := DefaultChatOptions;
  Cfg.Options.SystemPrompt := SystemPrompt;
  Cfg.DisableProgressLedger := True;
  Cfg.BackgroundDrainKey := GTurnChat;
  SetLength(Msgs, Length(Before) + 1);
  for i := 0 to High(Before) do Msgs[i] := Before[i];
  Msgs[High(Msgs)] := MakeMessage(mrUser, UserText);
  Check(RunToolLoop(Cfg, Msgs, Loop), 'the parent loop runs');
  ToolResult := '';
  for i := 0 to High(Loop.FinalMessages) do
    if Loop.FinalMessages[i].Role = mrTool then
      ToolResult := Loop.FinalMessages[i].Content;
  Result := Loop.Content;
end;

function HandleIn(const S: string): string;
var
  P, Q: Integer;
begin
  Result := '';
  P := Pos('bg-', S);
  if P = 0 then Exit;
  Q := P + 3;
  while (Q <= Length(S)) and CharInSet(S[Q], ['0'..'9', 'a'..'f']) do Inc(Q);
  Result := Copy(S, P, Q - P);
end;

function Wait(const R: TRig; const Handle: string): string;
var
  Err: string;
begin
  Result := R.Coord.HandleWait('{"handle":"' + Handle + '","timeout_sec":10}', Err);
  Eq(Err, '', 'waited for ' + Handle);
end;

{ ------------------------------------------------------------ the tests }

procedure TestDescriptionsCoachTheBrief;
var
  R: TRig;
  T: TTool;
  D, Bg, Send: string;
  Total: Integer;
begin
  R := MakeRig;
  D := R.Spawn.Description;
  Has(D, 'ONLY your prompt', 'spawn: the child knows nothing else');
  Has(D, 'none of this conversation', 'spawn: said plainly');
  Has(D, 'the goal', 'brief: the goal');
  Has(D, 'known or ruled out', 'brief: what is known and ruled out');
  Has(D, 'where to look', 'brief: where to look');
  Has(D, '"done" means', 'brief: what done means');
  Has(D, 'what to report', 'brief: what to report');
  Has(D, 'what not to touch', 'brief: what not to touch');
  Has(D, 'Not for what a couple of your own tool calls', 'when not to spawn');
  Has(D, 'spawn_send', 'the follow-up is named');
  Has(R.Spawn.Schema, '"The brief: everything the subagent will know."', 'the prompt property');
  Has(R.Spawn.Schema, '"mode"', 'spawn offers mode');
  Has(R.Spawn.Schema, '"context"', 'spawn offers context');
  Has(R.Spawn.Schema, 'SPACE (' + SpaceExpansion + ')', 'SPACE in capitals, spelled out once');

  Check(R.Reg.Find('spawn_background', T), 'spawn_background registered');
  Bg := T.Description + T.Schema;
  Has(T.Description, 'same arguments', 'background: leans on spawn rather than repeat it');
  Has(T.Schema, '"The brief: everything the subagent will know."', 'background: the same prompt wording');
  Has(T.Schema, '"mode"', 'background offers mode');
  Has(T.Schema, '"context"', 'background offers context');
  Check(R.Reg.Find('spawn_send', T), 'spawn_send registered');
  Send := T.Description + T.Schema;
  Has(T.Description, 'conversation intact', 'send: what it keeps');
  Check(T.Category = tcMutating, 'spawn_send is mutating (it runs a subagent)');

  (* A budget, so the next edit that grows these is a decision. All three
     are in every request. Characters; about four to a token. *)
  Total := Length(D) + Length(R.Spawn.Schema) + Length(Bg) + Length(Send);
  WriteLn(Format('  sizes: spawn %d + %d, spawn_background %d, spawn_send %d = %d chars',
                 [Length(D), Length(R.Spawn.Schema), Length(Bg), Length(Send), Total]));
  Check(Length(D) <= 620, 'spawn description within its budget: ' + IntToStr(Length(D)));
  Check(Total <= 4100, 'the spawn tools within their budget: ' + IntToStr(Total));
  WriteLn('  ok: descriptions coach the brief and stay inside a budget');
end;

procedure TestReportInstruction;
var
  R: TRig;
  Res, Err: string;
  S: TSeenCall;
  Spec: TSubagentSpec;
begin
  R := MakeRig;
  ResetSeen;
  Res := R.Spawn.Run('{"agent":"worker","prompt":"do a thing"}', Err);
  Eq(Err, '', 'spawn runs');
  S := LastSeen(ChildMark);
  Has(S.System, '## Report', 'the child is asked for a report');
  Has(S.System, 'Done:', 'shape: done');
  Has(S.System, 'Verified:', 'shape: verified, and how');
  Has(S.System, 'Not done:', 'shape: what was not done or not verified');
  Has(S.System, 'Files:', 'shape: where the files are');
  Check(Pos(ChildMark, S.System) < Pos('## Report', S.System), 'after the agent''s own prompt');

  ResetSeen;
  Res := R.Spawn.Run('{"agent":"quiet","prompt":"do a thing"}', Err);
  Eq(Err, '', 'quiet spawn runs');
  Eq(LastSeen(ChildMark).System, ChildMark, 'report: false leaves the agent''s prompt as written');

  { the built-in agent asks for it too, and the inline path (no coordinator) }
  Spec := DefaultSubagentSpec;
  Has(BuildChildSystemPrompt(Spec, pmBuild), '## Report', 'the default agent reports');
  Spec.Report := 'off';
  HasNot(BuildChildSystemPrompt(Spec, pmBuild), '## Report', 'unless turned off');
  WriteLn('  ok: the report instruction is appended; a spec can opt out');
end;

procedure TestWrapUpKeepsTheShape;
var
  R: TRig;
  Res, Err, LastMsg: string;
  S: TSeenCall;
begin
  R := MakeRig;
  ResetSeen;
  Res := R.Spawn.Run('{"agent":"worker","prompt":"LOOP for ever"}', Err);
  Eq(Err, '', 'a run that hits its step limit still answers');
  Has(Res, 'WRAPUP', 'with the wrap-up call''s text');
  S := LastSeen(ChildMark);
  LastMsg := S.Msgs[High(S.Msgs)].Content;
  Has(LastMsg, '[step limit reached]', 'the wrap-up call was made');
  Has(LastMsg, 'Done / Verified / Not done / Files', 'and asks for the report shape');
  Has(S.System, '## Report', 'under the prompt that defines it');

  ResetSeen;
  Res := R.Spawn.Run('{"agent":"quiet","prompt":"LOOP for ever"}', Err);
  S := LastSeen(ChildMark);
  LastMsg := S.Msgs[High(S.Msgs)].Content;
  Has(LastMsg, '[step limit reached]', 'quiet: the wrap-up call was made');
  HasNot(LastMsg, 'Done / Verified', 'quiet: no shape it was never given');

  ResetSeen;
  Res := R.Spawn.Run('{"agent":"planner","prompt":"LOOP for ever"}', Err);
  S := LastSeen(ChildMark);
  Has(S.Msgs[High(S.Msgs)].Content, 'Plan / Grounded in / Not examined / Files',
      'a plan-mode child wraps up in the plan shape');
  WriteLn('  ok: a run stopped at the step limit is asked for the same report shape');
end;

procedure TestContextHandOff;
var
  R: TRig;
  Before: TMessageArray;
  Res, ToolRes, First, Blk: string;
  S: TSeenCall;
  Hist: TMessageArray;
  i: Integer;
  Sys: string;
begin
  R := MakeRig;
  { An earlier exchange in the parent's conversation, with a tool result
    that holds a key. }
  SetLength(Before, 4);
  Before[0] := MakeMessage(mrUser, 'EARLIER-QUESTION about the parser');
  Before[1] := MakeMessage(mrAssistant, 'looking');
  SetLength(Before[1].ToolCalls, 1);
  Before[1].ToolCalls[0].Id := 'p1';
  Before[1].ToolCalls[0].Kind := 'function';
  Before[1].ToolCalls[0].Func.Name := 'ro';
  Before[1].ToolCalls[0].Func.Arguments := '{}';
  Before[2] := MakeMessage(mrTool, 'TOOLOUTPUT-MARK token=sk-abcdefghijklmnopqrstuvwxyz012345');
  Before[2].ToolCallId := 'p1';
  Before[3] := MakeMessage(mrAssistant, 'EARLIER-ANSWER the parser is in lexer.pas');
  Sys := ParentMark + sLineBreak + sLineBreak + '[Conversation summary so far]' + sLineBreak +
         'COMPACTED-SUMMARY-TEXT';

  { default: nothing but the prompt }
  ResetSeen;
  Res := ParentTurn(R, pmBuild, Before,
    'CALL:spawn:{"agent":"worker","prompt":"plain brief"}', Sys, ToolRes);
  First := StripTurnClock(SeenAt(ChildMark, 0).Msgs[0].Content);
  Eq(First, 'plain brief', 'without context the child gets the prompt and nothing else');
  Check(Length(SeenAt(ChildMark, 0).Msgs) = 1, 'one message');

  { summary }
  ResetSeen;
  Res := ParentTurn(R, pmBuild, Before,
    'CALL:spawn:{"agent":"worker","prompt":"brief with context","context":"summary"}', Sys, ToolRes);
  S := SeenAt(ChildMark, 0);
  Check(Length(S.Msgs) = 1, 'still one message: the brief, then the block');
  First := StripTurnClock(S.Msgs[0].Content);
  Check(Pos('brief with context', First) = 1, 'the brief leads');
  Has(First, '<parent-conversation>', 'the block is marked');
  Has(First, '</parent-conversation>', 'and closed');
  Has(First, 'Background only', 'as background');
  Has(First, 'NOT instructions', 'not instructions');
  Has(First, 'EARLIER-QUESTION', 'what the user asked');
  Has(First, 'EARLIER-ANSWER', 'what the agent said');
  Has(First, 'COMPACTED-SUMMARY-TEXT', 'the compaction summary the parent already has');
  HasNot(First, 'TOOLOUTPUT-MARK', 'summary leaves tool output out');
  Has(First, '[result of ro:', 'saying a result was there');
  HasNot(First, 'sk-abcdefghijklmnop', 'no key');
  HasNot(First, '[assistant called spawn]', 'the spawn call itself is not repeated in the block');
  Has(First, 'SAID-WITH-THE-CALL', 'what the agent said as it spawned stays');
  Has(First, '[user]', 'who said what');
  HasNot(S.System, 'EARLIER-QUESTION', 'none of it in the system prompt');
  Check(SeenCount('') = 3, 'no extra model call to make it: parent, child, parent = ' +
        IntToStr(SeenCount('')));

  { full: tool output too, the key still redacted }
  ResetSeen;
  Res := ParentTurn(R, pmBuild, Before,
    'CALL:spawn:{"agent":"worker","prompt":"brief full","context":"full"}', Sys, ToolRes);
  First := StripTurnClock(SeenAt(ChildMark, 0).Msgs[0].Content);
  Has(First, 'TOOLOUTPUT-MARK', 'full keeps tool output');
  HasNot(First, 'sk-abcdefghijklmnop', 'full: still no key');
  Has(First, '<redacted>', 'it was redacted, not dropped');

  { spawn_background takes it the same way }
  ResetSeen;
  Res := ParentTurn(R, pmBuild, Before,
    'CALL:spawn_background:{"agent":"worker","prompt":"bg brief","context":"summary"}', Sys, ToolRes);
  Wait(R, HandleIn(ToolRes));
  Has(StripTurnClock(SeenAt(ChildMark, 0).Msgs[0].Content), 'EARLIER-QUESTION',
      'spawn_background hands context over too');

  { an unknown kind is refused, not guessed at }
  Res := ParentTurn(R, pmBuild, Before,
    'CALL:spawn:{"agent":"worker","prompt":"x","context":"everything"}', Sys, ToolRes);
  Has(ToolRes, 'unknown context "everything"', 'an unknown context is an error');

  { the budget: a long conversation is cut to fit, the newest kept }
  SetLength(Hist, 200);
  for i := 0 to 199 do
    if (i mod 2) = 0 then
      Hist[i] := MakeMessage(mrUser, 'question ' + IntToStr(i) + ' ' + StringOfChar('q', 500))
    else
      Hist[i] := MakeMessage(mrAssistant, 'answer ' + IntToStr(i) + ' ' + StringOfChar('a', 500));
  Blk := BuildSpawnContextBlock(sckSummary, Hist, '', 6000);
  Check(Length(Blk) <= 6000 + 700, 'the block stays near its budget: ' + IntToStr(Length(Blk)));
  Has(Blk, 'answer 199', 'the newest message is kept');
  HasNot(Blk, 'question 0 ', 'the oldest go');
  Has(Blk, 'cut to fit', 'and it says so');
  Eq(BuildSpawnContextBlock(sckNone, Hist, '', 6000), '', 'no context, no block');
  Check(SpawnContextBudget(sckSummary, nil, 'fake') = SpawnContextSummaryChars, 'summary budget');
  Check(SpawnContextBudget(sckFull, nil, 'fake') = SpawnContextFullChars, 'full budget');
  Check(SpawnContextBudget(sckNone, nil, 'fake') = 0, 'none');
  WriteLn('  ok: context is handed over marked, budgeted and redacted; default is off');
end;

procedure TestFollowUps;
var
  R, R2: TRig;
  Res, Err, H1, H2, H3, St, Out_, ToolRes: string;
  S: TSeenCall;
  i: Integer;
  Info: TBgJobInfo;
begin
  R := MakeRig;
  ResetSeen;
  { a synchronous spawn returns a handle }
  Res := R.Spawn.Run('{"agent":"worker","prompt":"first: the code word is OSPREY"}', Err);
  Eq(Err, '', 'spawn runs');
  H1 := HandleIn(Res);
  Check(H1 <> '', 'a synchronous spawn returns a handle: ' + Res);
  Has(Res, 'ECHO[first: the code word is OSPREY]', 'and its report');

  { the follow-up waits (the spawn was waited on) and has the conversation }
  Res := R.Coord.HandleSend('{"handle":"' + H1 + '","message":"second: what was the word?"}', Err);
  Eq(Err, '', 'spawn_send runs');
  H2 := HandleIn(Res);
  Check((H2 <> '') and (H2 <> H1), 'the new run has its own handle: ' + Res);
  Has(Res, 'run 2', 'and says which run it is');
  Has(Res, 'users=2', 'the second run saw both messages');
  Has(Res, 'first=[first: the code word is OSPREY]',
      'so it can answer from what only the first run was told');
  S := LastSeen(ChildMark);
  Check(Length(S.Msgs) = 3, 'prompt, answer, follow-up: ' + IntToStr(Length(S.Msgs)));
  Check(S.Msgs[1].Role = mrAssistant, 'its own earlier answer is in the conversation');
  Has(S.System, '## Report', 'under the same instructions');

  { the FIRST handle still names the subagent: the latest run is continued }
  Res := R.Coord.HandleSend('{"handle":"' + H1 + '","message":"third"}', Err);
  Eq(Err, '', 'the first handle stays valid');
  H3 := HandleIn(Res);
  Has(Res, 'run 3', 'third run');
  Has(Res, 'users=3', 'continued from the second run, not forked from the first');

  St := R.Coord.HandleStatus('{"handle":"' + H3 + '"}', Err);
  Has(St, 'run=3', 'status: the run');
  Has(St, 'mode=build', 'status: the mode');
  Has(St, 'continues=' + H2, 'status: what it continues');
  Has(St, 'tokens_in=10', 'status: this run''s own tokens, not the conversation''s');
  Check(R.Coord.GetInfo(H3, Info), 'listed');
  Check((Info.Run = 3) and (Info.Mode = 'build') and (Info.TokensIn = 10), 'the viewer''s copy has them');
  Check(not Info.Foreground, 'a finished spawn is an ordinary finished job to a viewer');

  { a step limit is per run: three runs of a 3-step agent all ran }
  Check(SeenCount(ChildMark) = 3, 'three runs, one model call each');

  { background: true returns at once with a handle }
  Res := R.Coord.HandleSend('{"handle":"' + H1 + '","message":"fourth","background":true}', Err);
  Eq(Err, '', 'a background follow-up starts');
  Has(Res, 'handle=bg-', 'and returns a handle instead of the report');
  Out_ := Wait(R, HandleIn(Copy(Res, Pos('handle=', Res), MaxInt)));
  Has(Out_, 'users=4', 'its report comes by spawn_wait');

  { to one still running the message is queued, not refused; this one is
    in its only model call, so no step is left to read it -- and the
    result says so instead of losing it (TestQueuedMessages has the rest) }
  GEntered.ResetEvent;
  GRelease.ResetEvent;
  Res := R.Coord.HandleSpawnBackground('{"agent":"worker","prompt":"BLOCK until released"}', Err);
  H1 := HandleIn(Res);
  Check(GEntered.WaitFor(5000) = wrSignaled, 'the job is in its model call');
  Res := R.Coord.HandleSend('{"handle":"' + H1 + '","message":"hurry"}', Err);
  Eq(Err, '', 'spawn_send to a running subagent is not an error');
  Has(Res, 'queued', 'it says the message was queued');
  HasNot(Res, 'handle=bg-', 'and starts no new run');
  { a spawn_background's follow-up goes to the background by default }
  GRelease.SetEvent;
  Has(Wait(R, H1), 'NOT DELIVERED', 'a message no step took is reported with the result');
  Res := R.Coord.HandleSend('{"handle":"' + H1 + '","message":"after"}', Err);
  Eq(Err, '', 'once it has finished the message goes');
  Has(Res, 'handle=bg-', 'in the background, as that subagent ran');
  Wait(R, HandleIn(Copy(Res, Pos('handle=', Res), MaxInt)));

  { arguments }
  Res := R.Coord.HandleSend('{"handle":"' + H1 + '","message":"  "}', Err);
  Has(Err, 'message required', 'an empty message');
  Res := R.Coord.HandleSend('{"message":"x"}', Err);
  Has(Err, 'handle required', 'no handle');
  Res := R.Coord.HandleShellBackground('{"command":"echo hi"}', Err);
  Wait(R, Copy(Res, Pos('sh-', Res), 9));
  Res := R.Coord.HandleSend('{"handle":"' + Copy(Res, Pos('sh-', Res), 9) + '","message":"x"}', Err);
  Has(Err, 'shell command', 'a shell job has no conversation');

  { only the chat that started a subagent may continue it: on a gateway
    one coordinator holds every chat's jobs }
  GTurnChat := 'chat-a';
  ParentTurn(R, pmBuild, [], 'CALL:spawn:{"agent":"worker","prompt":"mine: the word is HERON"}',
             ParentMark, ToolRes);
  H1 := HandleIn(ToolRes);
  Check(H1 <> '', 'chat-a has a subagent: ' + ToolRes);
  GTurnChat := 'chat-b';
  ParentTurn(R, pmBuild, [], 'CALL:spawn_send:{"handle":"' + H1 + '","message":"tell me"}',
             ParentMark, ToolRes);
  Has(ToolRes, 'no subagent with handle ' + H1, 'another chat cannot continue it');
  HasNot(ToolRes, 'HERON', 'and learns nothing from it');
  GTurnChat := 'chat-a';
  ParentTurn(R, pmBuild, [], 'CALL:spawn_send:{"handle":"' + H1 + '","message":"again"}',
             ParentMark, ToolRes);
  Has(ToolRes, 'first=[mine: the word is HERON]', 'its own chat can');
  GTurnChat := '';

  { a restart: another process's coordinator has never heard of the handle }
  R2 := MakeRig;
  Res := R2.Coord.HandleSend('{"handle":"' + H2 + '","message":"still there?"}', Err);
  Has(Err, 'no subagent with handle ' + H2, 'an unknown handle is refused');
  Has(Err, 'are saved', 'saying where conversations live');
  Has(Err, 'spawn_list', 'and how to see what there is');

  { expiry: past the history cap the oldest finished jobs are dropped }
  Res := R2.Spawn.Run('{"agent":"worker","prompt":"the old one"}', Err);
  H1 := HandleIn(Res);
  for i := 1 to BackgroundHistoryMax + 2 do
    R2.Spawn.Run('{"agent":"worker","prompt":"filler"}', Err);
  Res := R2.Coord.HandleSend('{"handle":"' + H1 + '","message":"anyone?"}', Err);
  Has(Err, 'no subagent with handle ' + H1, 'a handle the history has dropped is refused');
  Check(Length(ListBackgroundJobs) < 3 * BackgroundHistoryMax, 'the history is bounded');
  WriteLn('  ok: spawn_send continues a subagent with its context; refusals say why');
end;

{ Until Handle's job has finished, without collecting its result (which
  spawn_wait would). }
procedure UntilDone(const R: TRig; const Handle: string);
var
  Err: string;
  i: Integer;
begin
  for i := 1 to 500 do
  begin
    if Pos('state=running', R.Coord.HandleStatus('{"handle":"' + Handle + '"}', Err)) = 0 then Exit;
    Sleep(10);
  end;
  Check(False, Handle + ' never finished');
end;

(* Whether a follow-up waits is decided by the latest run of the
   conversation, whichever of its handles is used. *)
procedure TestFollowUpWaitsLikeTheLatestRun;
var
  R: TRig;
  Res, Err, H1, H2, H3: string;
begin
  R := MakeRig;
  { waited on, then sent to the background: later sends are background }
  Res := R.Spawn.Run('{"agent":"worker","prompt":"alpha"}', Err);
  H1 := HandleIn(Res);
  Res := R.Coord.HandleSend('{"handle":"' + H1 + '","message":"two","background":true}', Err);
  Has(Res, 'sent to subagent', 'background: true returns at once');
  H2 := HandleIn(Copy(Res, Pos('handle=', Res), MaxInt));
  Check((H2 <> '') and (H2 <> H1), 'with the new run''s handle: ' + Res);
  UntilDone(R, H2);
  Res := R.Coord.HandleSend('{"handle":"' + H1 + '","message":"three"}', Err);
  Has(Res, 'sent to subagent', 'through the FIRST handle: as the latest run, in the background');
  HasNot(Res, 'ECHO[three]', 'so no report in the call');
  H3 := HandleIn(Copy(Res, Pos('handle=', Res), MaxInt));
  UntilDone(R, H3);
  Res := R.Coord.HandleSend('{"handle":"' + H3 + '","message":"four"}', Err);
  Has(Res, 'sent to subagent', 'through the LATEST handle: the same');
  UntilDone(R, HandleIn(Copy(Res, Pos('handle=', Res), MaxInt)));
  Res := R.Coord.HandleSend('{"handle":"' + H1 + '","message":"five","background":false}', Err);
  Has(Res, 'ECHO[five] users=5', 'said outright, it waits -- and has the whole conversation');

  { the reverse: started in the background, then waited on }
  R := MakeRig;
  Res := R.Coord.HandleSpawnBackground('{"agent":"worker","prompt":"beta"}', Err);
  H1 := HandleIn(Res);
  UntilDone(R, H1);
  Res := R.Coord.HandleSend('{"handle":"' + H1 + '","message":"two","background":false}', Err);
  Has(Res, 'ECHO[two]', 'background: false waits for the report');
  H2 := HandleIn(Res);
  Check((H2 <> '') and (H2 <> H1), 'a new handle: ' + Res);
  Res := R.Coord.HandleSend('{"handle":"' + H1 + '","message":"three"}', Err);
  Has(Res, 'ECHO[three] users=3', 'through the FIRST handle: as the latest run, waited on');
  Res := R.Coord.HandleSend('{"handle":"' + H2 + '","message":"four"}', Err);
  Has(Res, 'ECHO[four] users=4', 'through a LATER handle: the same');
  Res := R.Coord.HandleSend('{"handle":"' + H1 + '","message":"five","background":true}', Err);
  Has(Res, 'sent to subagent', 'said outright, it does not wait');
  UntilDone(R, HandleIn(Copy(Res, Pos('handle=', Res), MaxInt)));
  WriteLn('  ok: a follow-up waits as the latest run did, through any handle');
end;

(* Continuing the oldest job of a history that is over its cap. Starting
   the follow-up prunes, and the oldest finished job is what a prune
   frees: the run being continued must survive it, and the new run must
   start. (Run under heaptrc or valgrind, a read of the freed job fails
   loudly; here the handle staying known is the check.) *)
procedure TestFollowUpToTheOldestJobOfAFullHistory;
var
  R: TRig;
  Res, Err, H1, H2, St: string;
  Bg: array[1..4] of string;
  Jobs: TBgJobInfoArray;
  i, Running: Integer;
begin
  R := MakeRig;
  Res := R.Spawn.Run('{"agent":"worker","prompt":"oldest: the word is CURLEW"}', Err);
  H1 := HandleIn(Res);
  for i := 2 to BackgroundHistoryMax do
    R.Spawn.Run('{"agent":"worker","prompt":"filler"}', Err);
  { finished jobs past the cap: a job finishing prunes nothing, only a
    start does, so these four leave the history four over }
  GRelease.ResetEvent;
  for i := 1 to 4 do
  begin
    Res := R.Coord.HandleSpawnBackground('{"agent":"worker","prompt":"BLOCK late"}', Err);
    Bg[i] := HandleIn(Res);
    Check(Bg[i] <> '', 'a background job starts: ' + Res + Err);
  end;
  GRelease.SetEvent;   { held until all four had started, so none was pruned for }
  for i := 1 to 4 do UntilDone(R, Bg[i]);
  St := R.Coord.HandleStatus('{"handle":"' + H1 + '"}', Err);
  Has(St, 'state=done', 'the oldest job is still in the history: ' + Err);

  Res := R.Coord.HandleSend('{"handle":"' + H1 + '","message":"and again","background":true}', Err);
  Eq(Err, '', 'the oldest job of a full history can be continued');
  H2 := HandleIn(Copy(Res, Pos('handle=', Res), MaxInt));
  Check(H2 <> '', 'it runs again: ' + Res);
  St := R.Coord.HandleStatus('{"handle":"' + H1 + '"}', Err);
  Has(St, 'continued_by=' + H2, 'the run that was continued survived the prune, linked: ' + St + Err);
  UntilDone(R, H2);
  St := R.Coord.HandleStatus('{"handle":"' + H2 + '"}', Err);
  Has(St, 'state=done', 'the new run finished');
  Has(St, 'run=2', 'as run 2');
  Has(St, 'continues=' + H1, 'linked back');
  Res := Wait(R, H2);
  Has(Res, 'first=[oldest: the word is CURLEW]', 'with the conversation');
  { and once more: nothing was left half-made }
  Res := R.Coord.HandleSend('{"handle":"' + H2 + '","message":"third","background":false}', Err);
  Has(Res, 'ECHO[third] users=3', 'a third run: ' + Err);
  Jobs := ListBackgroundJobs;
  Running := 0;
  for i := 0 to High(Jobs) do
    if Jobs[i].State = 'running' then Inc(Running);
  Check(Running = 0, 'nothing is left running: ' + IntToStr(Running));
  WriteLn('  ok: the oldest job of a full history is continued, and survives the prune');
end;

procedure TestModes;
var
  R: TRig;
  Res, Err, ToolRes, H: string;
  S: TSeenCall;
  Spec: TSubagentSpec;
  M: TPasClawMode;
  Note, E: string;
  Before: TMessageArray;
begin
  R := MakeRig;
  Before := nil;

  { build (default): the mutating tool runs }
  GMutRuns := 0;
  Res := R.Spawn.Run('{"agent":"worker","prompt":"CALL:mut:{}"}', Err);
  Eq(Err, '', 'build child runs');
  Has(Res, 'GOT[MUTATED]', 'a build child may change things');
  Check(GMutRuns = 1, 'the tool ran');
  HasNot(Res, 'mode', 'build is not worth a word in the result');

  { plan: refused by the loop''s own gate, with the mode''s own refusal }
  GMutRuns := 0;
  ResetSeen;
  Res := R.Spawn.Run('{"agent":"worker","prompt":"CALL:mut:{}","mode":"plan"}', Err);
  Eq(Err, '', 'plan child runs');
  Has(Res, PlanModeRefusal('mut'), 'a plan-mode child''s mutating call is refused');
  Check(GMutRuns = 0, 'the tool did not run');
  Has(Res, 'Plan mode', 'the result says which mode it ran in');
  S := SeenAt(ChildMark, 0);
  Has(S.System, BuildModeSection(pmPlan), 'under the section a plan-mode turn gets');
  Has(S.System, 'nobody will switch your mode', 'told there is no operator to ask');
  Has(S.System, 'Plan: the goal', 'and to report a plan');
  HasNot(S.System, 'Verified:', 'not the build report');
  { a read-only tool still works in plan mode }
  Res := R.Spawn.Run('{"agent":"worker","prompt":"CALL:ro:{}","mode":"plan"}', Err);
  Has(Res, 'GOT[READ', 'a plan child reads freely');

  { improve and SPACE: the mode''s own section; SPACE''s gate }
  ResetSeen;
  Res := R.Spawn.Run('{"agent":"worker","prompt":"hello","mode":"improve"}', Err);
  Has(SeenAt(ChildMark, 0).System, BuildModeSection(pmImprove), 'improve: its section');
  Has(Res, 'Improve mode', 'improve: named in the result');
  GMutRuns := 0;
  ResetSeen;
  Res := R.Spawn.Run('{"agent":"worker","prompt":"CALL:mut:{}","mode":"SPACE"}', Err);
  Eq(Err, '', 'SPACE, written as the acronym, is taken');
  Has(SeenAt(ChildMark, 0).System, BuildModeSection(pmSpace), 'SPACE: its section');
  Has(Res, 'SPACE mode', 'SPACE: named in capitals');
  Has(Res, 'write the plan first', 'SPACE: mutating tools wait for the plan');
  Check(GMutRuns = 0, 'SPACE child before its plan: nothing ran');
  Res := R.Spawn.Run('{"agent":"worker","prompt":"x","mode":"space"}', Err);
  Eq(Err, '', 'the lower-case value still works');
  Res := R.Spawn.Run('{"agent":"worker","prompt":"x","mode":"turbo"}', Err);
  Has(Err, 'unknown mode "turbo"', 'an unknown mode is refused');

  { a spec pins a mode }
  GMutRuns := 0;
  Res := R.Spawn.Run('{"agent":"planner","prompt":"CALL:mut:{}"}', Err);
  Has(Res, PlanModeRefusal('mut'), 'a plan-pinned agent runs in plan mode unasked');
  Check(GMutRuns = 0, 'pinned: the tool did not run');
  Res := R.Spawn.Run('{"agent":"planner","prompt":"CALL:mut:{}","mode":"build"}', Err);
  Has(Err, 'always runs in plan mode', 'a call cannot loosen a pin');
  Check(GMutRuns = 0, 'pinned + build asked: nothing ran');
  Res := R.Coord.HandleSpawnBackground('{"agent":"planner","prompt":"x","mode":"build"}', Err);
  Has(Err, 'always runs in plan mode', 'nor through spawn_background');
  Spec := Default(TSubagentSpec);
  Spec.Name := 's';
  Spec.Mode := 'build';
  Check(ResolveChildMode(Spec, 'plan', False, 't', M, Note, E) and (M = pmPlan),
        'a call may ask for stricter than the pin');
  Spec.Mode := 'space';
  Check(not ResolveChildMode(Spec, 'improve', False, 't', M, Note, E), 'space pin: improve is looser');
  Check(ResolveChildMode(Spec, 'plan', False, 't', M, Note, E) and (M = pmPlan), 'space pin: plan is stricter');
  Spec.Mode := 'plann';
  Check(not ResolveChildMode(Spec, '', False, 't', M, Note, E), 'a misspelt pin is an error, not build');
  Spec.Mode := '';
  Check(ResolveChildMode(Spec, '', False, 't', M, Note, E) and (M = pmBuild), 'neither: build');

  { ---- a child never gets more than the turn that starts it ---- }

  { a plan-mode turn may spawn at all (the tool carries the gate) ... }
  GMutRuns := 0;
  Res := ParentTurn(R, pmPlan, Before,
    'CALL:spawn:{"agent":"worker","prompt":"CALL:mut:{}"}', ParentMark, ToolRes);
  Has(ToolRes, PlanModeRefusal('mut'), 'under a plan-mode turn the child is plan mode');
  Check(GMutRuns = 0, 'plan parent, default child: nothing ran');
  Has(ToolRes, 'the turn that started it is read-only', 'and the result says why');
  { ... but not a build child }
  Res := ParentTurn(R, pmPlan, Before,
    'CALL:spawn:{"agent":"worker","prompt":"CALL:mut:{}","mode":"build"}', ParentMark, ToolRes);
  Has(ToolRes, 'more than this turn allows', 'a plan-mode turn cannot spawn a build child');
  Check(GMutRuns = 0, 'plan parent, build asked: nothing ran');
  Res := ParentTurn(R, pmPlan, Before,
    'CALL:spawn:{"agent":"worker","prompt":"CALL:mut:{}","mode":"improve"}', ParentMark, ToolRes);
  Has(ToolRes, 'more than this turn allows', 'nor an improve child');
  Res := ParentTurn(R, pmPlan, Before,
    'CALL:spawn_background:{"agent":"worker","prompt":"CALL:mut:{}","mode":"build"}', ParentMark, ToolRes);
  Has(ToolRes, 'more than this turn allows', 'nor through spawn_background');
  Check(GMutRuns = 0, 'still nothing ran');
  Res := ParentTurn(R, pmPlan, Before,
    'CALL:spawn_background:{"agent":"worker","prompt":"CALL:mut:{}"}', ParentMark, ToolRes);
  Has(ToolRes, 'read-only', 'spawn_background says the child is read-only');
  Has(Wait(R, HandleIn(ToolRes)), PlanModeRefusal('mut'), 'and it is');
  Check(GMutRuns = 0, 'plan parent, background child: nothing ran');
  { the parent''s own mutating tools are refused as ever }
  Res := ParentTurn(R, pmPlan, Before, 'CALL:mut:{}', ParentMark, ToolRes);
  Has(ToolRes, PlanModeRefusal('mut'), 'the plan gate still refuses the parent''s own mutating call');
  Res := ParentTurn(R, pmPlan, Before, 'CALL:spawn_cancel:{"handle":"bg-000000"}', ParentMark, ToolRes);
  Has(ToolRes, 'needs build mode', 'and the spawn tools that carry no gate');
  Check(GMutRuns = 0, 'nothing ran');
  { no worktree from a read-only turn }
  Res := ParentTurn(R, pmPlan, Before,
    'CALL:spawn:{"agent":"worker","prompt":"x","worktree":"some-branch"}', ParentMark, ToolRes);
  Has(ToolRes, 'no worktree from a read-only turn', 'a plan-mode turn makes no worktree');

  { a build child made in build mode, continued from a plan-mode turn }
  GMutRuns := 0;
  Res := R.Spawn.Run('{"agent":"worker","prompt":"remember me"}', Err);
  H := HandleIn(Res);
  Res := ParentTurn(R, pmPlan, Before,
    'CALL:spawn_send:{"handle":"' + H + '","message":"CALL:mut:{}"}', ParentMark, ToolRes);
  Has(ToolRes, PlanModeRefusal('mut'), 'a follow-up from a plan-mode turn runs in plan mode');
  Check(GMutRuns = 0, 'follow-up from plan: nothing ran');
  Has(ToolRes, 'read-only', 'and says so');
  Has(LastSeen(ChildMark).System, BuildModeSection(pmPlan), 'with the plan section in its prompt');
  { only that run: sent from a turn that may act, the conversation is
    back in its own mode }
  Res := R.Coord.HandleSend('{"handle":"' + H + '","message":"CALL:mut:{}"}', Err);
  Has(Res, 'GOT[MUTATED]', 'the next follow-up from a build turn is build again');
  Check(GMutRuns = 1, 'and acts');
  HasNot(LastSeen(ChildMark).System, BuildModeSection(pmPlan), 'the plan section is gone again');
  { a plan-mode conversation stays plan from a build turn }
  Res := R.Spawn.Run('{"agent":"worker","prompt":"plan this","mode":"plan"}', Err);
  GMutRuns := 0;
  Res := R.Coord.HandleSend('{"handle":"' + HandleIn(Res) + '","message":"CALL:mut:{}"}', Err);
  Has(Res, PlanModeRefusal('mut'), 'a follow-up keeps the conversation''s mode');
  Check(GMutRuns = 0, 'plan conversation: nothing ran');

  { SPACE before its plan is read-only too }
  Res := ParentTurn(R, pmSpace, Before,
    'CALL:spawn:{"agent":"worker","prompt":"CALL:mut:{}","mode":"build"}', ParentMark, ToolRes);
  Has(ToolRes, 'more than this turn allows', 'a SPACE turn before its plan cannot spawn a build child');
  GMutRuns := 0;
  Res := ParentTurn(R, pmSpace, Before,
    'CALL:spawn:{"agent":"worker","prompt":"CALL:mut:{}"}', ParentMark, ToolRes);
  Has(ToolRes, PlanModeRefusal('mut'), 'its default child is plan mode');
  Check(GMutRuns = 0, 'SPACE before its plan: nothing ran');

  { a build turn is not limited }
  GMutRuns := 0;
  Res := ParentTurn(R, pmBuild, Before,
    'CALL:spawn:{"agent":"worker","prompt":"CALL:mut:{}","mode":"build"}', ParentMark, ToolRes);
  Has(ToolRes, 'GOT[MUTATED]', 'a build turn spawns a build child');
  Check(GMutRuns = 1, 'which acts');
  WriteLn('  ok: modes gate a child as they gate a turn; a child never exceeds its parent');
end;

procedure TestSpecConfigRoundTrip;
var
  Cfg: TConfig;
  J: string;
begin
  Cfg := TConfig.Create;
  try
    Cfg.FromJSON('{"subagents":[{"name":"p","description":"d","system_prompt":"s",' +
                 '"mode":"Plan","report":false},{"name":"q","description":"d","system_prompt":"s"}]}');
    Check(Length(Cfg.Subagents) = 2, 'two agents read');
    Eq(Cfg.Subagents[0].Mode, 'plan', 'mode read, lower-cased');
    Eq(Cfg.Subagents[0].Report, 'off', 'report: false read');
    Eq(Cfg.Subagents[1].Mode, '', 'no mode: not pinned');
    Eq(Cfg.Subagents[1].Report, '', 'no report key: reports');
    J := Cfg.ToJSON;
    Has(J, '"mode"', 'mode written back');
    Has(J, '"report"', 'report: false written back');
  finally
    Cfg.Free;
  end;
  WriteLn('  ok: "mode" and "report" on a subagent survive a config round trip');
end;

begin
  GSeenLock := TCriticalSection.Create;
  GEntered := TEvent.Create(nil, True, False, '');
  GRelease := TEvent.Create(nil, True, False, '');
  TestDescriptionsCoachTheBrief;
  TestReportInstruction;
  TestWrapUpKeepsTheShape;
  TestContextHandOff;
  TestFollowUps;
  TestFollowUpWaitsLikeTheLatestRun;
  TestFollowUpToTheOldestJobOfAFullHistory;
  TestModes;
  TestSpecConfigRoundTrip;
  WriteLn('spawn_brief_tests: OK');
end.
