program subagent_sessions_tests;
(*
  Subagent conversations as something a chat can come back to, and a
  subagent that starts as a team member:

    - a subagent of a chat is saved (its record, its transcript, its log)
      and is no chat: no session list shows it;
    - after a "restart" -- a new registry and coordinator, as a new process
      has -- spawn_send by the old handle continues the saved
      conversation, spawn_status knows it, and only its own chat can;
    - session_read reads it by handle and session_search finds it, for the
      chat that owns it and for no other;
    - spawn_list finds it by topic, state and limit, cheaply;
    - a message to a RUNNING subagent is queued and reaches its next step
      as a marked note; a read-only turn cannot queue one for a subagent
      that may act;
    - retention: no count, no age; the owner's deletion takes them;
    - the owner's deletion by ANOTHER process (the files and the marker
      go as `pasclaw session delete` leaves them, and this process is not
      told): a running subagent stops at its next step, what is held is out
      of a same-id chat's reach from the first lookup, nothing is saved or
      delivered; the marker's lifetime;
    - a run reads as finished (to the turn waiting on it, to spawn_wait)
      only once its end is saved, shown with the save held open by a hook;
    - `persona`: the member's role leads the child's prompt, the report
      instruction is still last, a pinned mode still holds, a "fast" member
      takes config fast_model, an unknown member lists what there is.

  A scripted provider stands in for every model; PASCLAW_HOME is the
  test's own (the Makefile target sets it).
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, SyncObjs, DateUtils,
  PasClaw.Config,
  PasClaw.JSON,
  PasClaw.Utils,
  PasClaw.Providers.Intf,
  PasClaw.Providers.Types,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.ToolLoop,
  PasClaw.Tools.SessionSearch,
  PasClaw.Session.Store,
  PasClaw.Session.Search,
  PasClaw.Session.Subagents,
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
    Fail_(Msg + ' (needle "' + Needle + '" missing from "' + Copy(Haystack, 1, 900) + '")');
end;

procedure HasNot(const Haystack, Needle, Msg: string);
begin
  if Pos(Needle, Haystack) > 0 then
    Fail_(Msg + ' (needle "' + Needle + '" present in "' + Copy(Haystack, 1, 900) + '")');
end;

procedure Eq(const Got, Want, Msg: string);
begin
  if Got <> Want then
    Fail_(Msg + ' (got "' + Copy(Got, 1, 400) + '", want "' + Copy(Want, 1, 400) + '")');
end;

{ ------------------------------------------------------------ the model }

type
  TSeenCall = record
    System, Model: string;
    Msgs: TMessageArray;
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
  GEntered, GRelease: TEvent;
  GMutRuns: Integer = 0;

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

function LastSeen(const Marker: string): TSeenCall;
var
  i: Integer;
begin
  Result := Default(TSeenCall);
  GSeenLock.Enter;
  try
    for i := High(GSeen) downto 0 do
      if (Marker = '') or (Pos(Marker, GSeen[i].System) > 0) then Exit(GSeen[i]);
  finally
    GSeenLock.Leave;
  end;
  Fail_('no call under "' + Marker + '"');
end;

procedure ResetSeen;
begin
  GSeenLock.Enter;
  try
    SetLength(GSeen, 0);
  finally
    GSeenLock.Leave;
  end;
end;

(* What the model does, by the last USER message:
     HOLDEND...      signal, wait to be released, then answer "END-DONE".
     TWOSTEP...      first call: signal, wait to be released, then call the
                     read-only tool; after its result: "TWO-DONE".
     CALL:<t>:<json> that tool call; after its result "GOT[<result>]".
     anything else   ECHO[<last>] users=<n> first=[<first>] *)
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
  S.Model := Model;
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

  if Copy(Last, 1, 7) = 'HOLDEND' then
  begin
    { its only model call, held: when it is let go the run is over, with
      no step left to stop at }
    GEntered.SetEvent;
    GRelease.WaitFor(15000);
    Result.Content := 'END-DONE[' + Last + ']';
    Exit;
  end;
  if Copy(Last, 1, 7) = 'TWOSTEP' then
  begin
    if LastM.Role = mrTool then
    begin
      Result.Content := 'TWO-DONE';
      Exit;
    end;
    GEntered.SetEvent;
    GRelease.WaitFor(15000);
    SetLength(Result.ToolCalls, 1);
    Result.ToolCalls[0].Id := 'c' + IntToStr(InterlockedIncrement(GCallSeq));
    Result.ToolCalls[0].Kind := 'function';
    Result.ToolCalls[0].Func.Name := 'ro';
    Result.ToolCalls[0].Func.Arguments := '{}';
    Result.FinishReason := 'tool_calls';
    Exit;
  end;
  if LastM.Role = mrTool then
  begin
    Result.Content := 'GOT[' + LastM.Content + ']';
    Exit;
  end;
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
    Result.FinishReason := 'tool_calls';
    Exit;
  end;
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
  Result := 'READ-RESULT';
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

var
  GCfg: TConfig = nil;   { fast_model for the persona tier }

{ A fresh registry and coordinator: what a new process has. Agents:
  "worker" (every tool), "planner" (pinned to plan mode), "tester" (starts
  as software-team/qa by its entry). }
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
  RegisterSessionSearchTool(Result.Reg);

  SetLength(Specs, 3);
  for i := 0 to 2 do
  begin
    Specs[i] := Default(TSubagentSpec);
    Specs[i].Description  := 'a test agent';
    Specs[i].SystemPrompt := ChildMark;
    SetLength(Specs[i].Tools, 1);
    Specs[i].Tools[0] := '*';
    Specs[i].MaxIter := 4;
  end;
  Specs[0].Name := 'worker';
  Specs[1].Name := 'planner'; Specs[1].Mode := 'plan';
  Specs[2].Name := 'tester';  Specs[2].Persona := 'software-team/qa';

  Ctx := Default(TSubagentContext);
  Ctx.Provider       := Result.Provider;
  Ctx.ParentRegistry := Result.Reg;
  Ctx.DefaultModel   := 'fake';
  Ctx.Cfg            := GCfg;
  Result.Coord := RegisterBackgroundSpawnTools(Result.Reg, Ctx, Specs);
  Result.Spawn := RegisterSpawnTool(Result.Reg, Ctx, Specs);
end;

{ One turn of chat Chat in Mode: the model makes the tool call UserText
  names; the result of that call is returned. }
function Turn(const R: TRig; const Chat: string; Mode: TPasClawMode;
  const UserText: string): string;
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
  Cfg.Options.SystemPrompt := ParentMark;
  Cfg.DisableProgressLedger := True;
  Cfg.BackgroundDrainKey := Chat;
  SetLength(Msgs, 1);
  Msgs[0] := MakeMessage(mrUser, UserText);
  Check(RunToolLoop(Cfg, Msgs, Loop), 'the parent loop runs');
  Result := '';
  for i := 0 to High(Loop.FinalMessages) do
    if Loop.FinalMessages[i].Role = mrTool then
      Result := Loop.FinalMessages[i].Content;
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

function J(const S: string): string;
begin
  Result := '"' + JsonEscape(S) + '"';
end;

function CountSubFiles: Integer;
var
  SR: TSearchRec;
begin
  Result := 0;
  if FindFirst(JoinPath(SessionsDir, '*.sub'), faAnyFile, SR) = 0 then
  try
    repeat Inc(Result) until FindNext(SR) <> 0;
  finally
    SysUtils.FindClose(SR);
  end;
end;

{ ------------------------------------------------------------ the tests }

var
  GHandleA1, GHandleA2: string;   { chat-a's subagent: run 1 and run 2 }

procedure TestSavedAndNotAChat;
var
  R: TRig;
  Res: string;
  C: TSubagentConv;
  Msgs: TMessageArray;
  SysPrompt: string;
  Metas: TSessionMetaArray;
  i: Integer;
  S: TSession;
begin
  R := MakeRig;
  { a real chat, so there is a list for the subagent to stay out of }
  S := TSession.Create('chat-a');
  try
    SetLength(S.Messages, 1);
    S.Messages[0] := MakeMessage(mrUser, 'hello');
    S.Save;
  finally
    S.Free;
  end;

  Res := Turn(R, 'chat-a', pmBuild,
    'CALL:spawn:{"agent":"worker","prompt":"survey the harbour: the code word is OSPREY"}');
  GHandleA1 := HandleIn(Res);
  Check(GHandleA1 <> '', 'the spawn names a handle: ' + Res);
  Has(Res, 'ECHO[survey the harbour', 'and returns the report');

  Check(FindSubagentConv(GHandleA1, C), 'its record is on disk');
  Eq(C.Owner, 'chat-a', 'owned by the chat that started it');
  Eq(C.Agent, 'worker', 'the agent');
  Eq(C.Mode, 'build', 'the mode');
  Eq(C.Topic, 'survey the harbour: the code word is OSPREY', 'the topic is the brief''s first line');
  Check(Length(C.Runs) = 1, 'one run');
  Eq(C.Runs[0].State, 'done', 'which finished');
  Has(C.Runs[0].Report, 'ECHO[survey the harbour', 'with its report');
  Check(C.Runs[0].FinishedAt >= C.Runs[0].StartedAt, 'and its times');
  Check(C.Runs[0].TokensIn = 10, 'and its tokens');

  Check(LoadSubagentTranscript(C.Root, Msgs, SysPrompt), 'its transcript is saved');
  Check(Length(Msgs) = 2, 'the brief and the answer: ' + IntToStr(Length(Msgs)));
  Has(SysPrompt, ChildMark, 'with the system prompt it ran under');
  Check(HasSessionLog(SubagentSessionId(C.Root)), 'and a transcript log');
  Check(SessionLogCount(SubagentSessionId(C.Root)) = 2, 'holding both messages: ' +
        IntToStr(SessionLogCount(SubagentSessionId(C.Root))));

  { it is not a chat: neither list shows it, whatever is asked }
  Metas := ListSessions(False);
  for i := 0 to High(Metas) do
    Check(not IsSubagentSessionId(Metas[i].Id), 'ListSessions shows no subagent');
  Check(Length(Metas) = 1, 'only the chat is listed: ' + IntToStr(Length(Metas)));
  Metas := ListSessions(True);
  for i := 0 to High(Metas) do
    Check(not IsSubagentSessionId(Metas[i].Id), 'nor with the stats buckets included');
  Metas := ListSubagentSessions;
  Check(Length(Metas) = 1, 'the subagent list has it');

  { a subagent with no chat to own it is not saved }
  Res := R.Spawn.Run('{"agent":"worker","prompt":"nobody owns me"}', SysPrompt);
  Check(CountSubFiles = 1, 'a job without a chat writes nothing: ' + IntToStr(CountSubFiles));
  WriteLn('  ok: a chat''s subagent is saved with its record, transcript and log, and is no chat');
end;

procedure TestRestart;
var
  R2: TRig;
  Res, St, Err: string;
  C: TSubagentConv;
  S: TSeenCall;
  i: Integer;
begin
  { A new registry and coordinator: nothing in memory knows the handle. }
  R2 := MakeRig;
  Check(Length(ListBackgroundJobs) >= 0, 'the list works');
  ResetSeen;

  { another chat first: the handle must not open it, and must not even
    bring it back into memory for that chat }
  Res := Turn(R2, 'chat-b', pmBuild,
    'CALL:spawn_send:{"handle":' + J(GHandleA1) + ',"message":"tell me the word"}');
  Has(Res, 'no subagent with handle ' + GHandleA1, 'another chat is refused after a restart');
  HasNot(Res, 'OSPREY', 'and learns nothing');
  Res := Turn(R2, 'chat-b', pmBuild, 'CALL:spawn_status:{"handle":' + J(GHandleA1) + '}');
  Has(Res, 'no job with handle', 'nor its status');
  Check(SeenCount(ChildMark) = 0, 'no subagent ran for it');

  { its own chat: status first, then the follow-up }
  St := Turn(R2, 'chat-a', pmBuild, 'CALL:spawn_status:{"handle":' + J(GHandleA1) + '}');
  Has(St, 'state=done', 'status after a restart');
  Has(St, 'restored_from_disk=yes', 'saying where it came from');
  Res := Turn(R2, 'chat-a', pmBuild,
    'CALL:spawn_send:{"handle":' + J(GHandleA1) + ',"message":"what was the word?"}');
  Has(Res, 'users=2', 'the follow-up has the saved conversation');
  Has(Res, 'first=[survey the harbour: the code word is OSPREY]', 'from its first message');
  Has(Res, 'restored from disk', 'and the result says it came back from disk');
  Has(Res, 'is gone', 'and what did not survive');
  Has(Res, 'run 2', 'as run 2');
  GHandleA2 := HandleIn(Copy(Res, Pos('run 2', Res) - 40, 80));
  if GHandleA2 = '' then GHandleA2 := HandleIn(Res);
  S := LastSeen(ChildMark);
  Check(Length(S.Msgs) = 3, 'brief, answer, follow-up: ' + IntToStr(Length(S.Msgs)));
  Has(S.System, '## Report', 'under the saved instructions');

  Check(FindSubagentConv(GHandleA1, C), 'the record is still there');
  Check(Length(C.Runs) = 2, 'with two runs now: ' + IntToStr(Length(C.Runs)));
  GHandleA2 := C.Runs[1].Handle;
  Check(C.Runs[1].Run = 2, 'the second is run 2');
  Check(SessionLogCount(SubagentSessionId(C.Root)) = 4,
        'the log grew by the follow-up and its answer: ' +
        IntToStr(SessionLogCount(SubagentSessionId(C.Root))));
  { either handle finds the conversation }
  Check(FindSubagentConv(GHandleA2, C) and (C.Root = GHandleA1), 'the new handle names the same conversation');

  { a restored job is an ordinary finished one to the history: fillers
    push it out, and it comes back again }
  for i := 1 to BackgroundHistoryMax + 2 do
    R2.Spawn.Run('{"agent":"worker","prompt":"filler"}', Err);
  Res := Turn(R2, 'chat-a', pmBuild,
    'CALL:spawn_send:{"handle":' + J(GHandleA1) + ',"message":"once more"}');
  Has(Res, 'users=3', 'pruned from memory, continued from disk again');
  Check(BackgroundJobsFreedWhileRunning = 0, 'no job was freed under its thread');
  WriteLn('  ok: after a restart the old handle continues the saved conversation, for its own chat only');
end;

procedure TestSessionRead;
var
  R: TRig;
  Res: string;
begin
  R := MakeRig;
  Res := Turn(R, 'chat-a', pmBuild, 'CALL:session_read:{"session_id":' + J(GHandleA1) + '}');
  Has(Res, 'subagent ' + GHandleA1, 'session_read takes a handle');
  Has(Res, 'survey the harbour: the code word is OSPREY', 'and shows the brief');
  Has(Res, '[1] user:', 'numbered from the start');
  Has(Res, 'what was the word?', 'with the follow-up');
  Has(Res, 'worker', 'and the agent');
  { any handle of the conversation }
  Res := Turn(R, 'chat-a', pmBuild, 'CALL:session_read:{"session_id":' + J(GHandleA2) +
              ',"start":3,"count":1}');
  Has(Res, '[3] user: what was the word?', 'a later handle reads the same record');
  { another chat: by handle, and by the session id itself }
  Res := Turn(R, 'chat-b', pmBuild, 'CALL:session_read:{"session_id":' + J(GHandleA1) + '}');
  Has(Res, 'no such subagent', 'another chat cannot read it by handle');
  HasNot(Res, 'OSPREY', 'and sees nothing of it');
  Res := Turn(R, 'chat-b', pmBuild, 'CALL:session_read:{"session_id":' +
              J(SubagentSessionId(GHandleA1)) + '}');
  Has(Res, 'no such subagent', 'nor by its session id');
  HasNot(Res, 'OSPREY', 'and sees nothing of it that way either');
  { a chat's own session is still read as before }
  Res := Turn(R, 'chat-b', pmBuild, 'CALL:session_read:{"session_id":"chat-a"}');
  Has(Res, 'session chat-a', 'an ordinary session id still works');
  WriteLn('  ok: session_read reads a subagent by handle, for its own chat only');
end;

procedure TestSessionSearch;
var
  R: TRig;
  Res: string;
  Idx: ISessionSearchIndex;
begin
  Idx := NewSessionSearchIndex;
  if not Idx.Open(JoinPath(SessionsDir, '.probe.db')) then
  begin
    Idx := nil;
    WriteLn('  skip: session_search over subagents needs libsqlite3');
    Exit;
  end;
  Idx := nil;
  SysUtils.DeleteFile(JoinPath(SessionsDir, '.probe.db'));
  R := MakeRig;
  { chat-b has a subagent of its own, so its search does look at the index }
  Turn(R, 'chat-b', pmBuild, 'CALL:spawn:{"agent":"worker","prompt":"chat-b errand: the bird is PLOVER"}');
  Res := Turn(R, 'chat-a', pmBuild, 'CALL:session_search:{"query":"OSPREY"}');
  Has(Res, 'subagent', 'session_search finds the subagent''s transcript');
  Has(Res, 'session_read session_id="bg-', 'and says how to read it, by handle');
  Res := Turn(R, 'chat-a', pmBuild, 'CALL:session_search:{"query":"PLOVER"}');
  HasNot(Res, 'bg-', 'but not another chat''s subagent');
  Res := Turn(R, 'chat-b', pmBuild, 'CALL:session_search:{"query":"PLOVER"}');
  Has(Res, 'session_read session_id="bg-', 'chat-b finds its own');
  Res := Turn(R, 'chat-b', pmBuild, 'CALL:session_search:{"query":"OSPREY"}');
  HasNot(Res, 'bg-', 'another chat''s search does not find chat-a''s');
  HasNot(Res, '_subagent_', 'nor under its session id');
  WriteLn('  ok: session_search reaches a chat''s own subagents, and no other chat''s');
end;

procedure TestSpawnList;
var
  R: TRig;
  Res, Err, H: string;
  T: TTool;
begin
  R := MakeRig;
  Turn(R, 'chat-a', pmBuild, 'CALL:spawn:{"agent":"planner","prompt":"plan the lighthouse repairs"}');
  Turn(R, 'chat-b', pmBuild, 'CALL:spawn:{"agent":"worker","prompt":"chat-b private errand KESTREL"}');

  Res := Turn(R, 'chat-a', pmBuild, 'CALL:spawn_list:{}');
  Has(Res, 'survey the harbour', 'the first subagent is listed');
  Has(Res, 'plan the lighthouse repairs', 'and the second');
  HasNot(Res, 'KESTREL', 'not another chat''s');
  Has(Res, 'runs=3', 'with its run count');
  Has(Res, 'done', 'its state');
  Has(Res, 'planner  plan', 'its agent and mode');
  Has(Res, 'bg-', 'and a handle');

  Res := Turn(R, 'chat-a', pmBuild, 'CALL:spawn_list:{"query":"lighthouse"}');
  Has(Res, 'lighthouse', 'a query finds by the brief');
  HasNot(Res, 'harbour', 'and only that');
  Res := Turn(R, 'chat-a', pmBuild, 'CALL:spawn_list:{"query":"osprey word"}');
  Has(Res, 'harbour', 'every word must match, in brief or report');
  Res := Turn(R, 'chat-a', pmBuild, 'CALL:spawn_list:{"query":"zeppelin"}');
  Has(Res, 'no subagent of this chat matches', 'nothing matches');
  Res := Turn(R, 'chat-a', pmBuild, 'CALL:spawn_list:{"state":"failed"}');
  Has(Res, 'no subagent of this chat matches', 'a state filter');
  Res := Turn(R, 'chat-a', pmBuild, 'CALL:spawn_list:{"state":"bogus"}');
  Has(Res, 'unknown state', 'an unknown state is refused');
  Res := Turn(R, 'chat-a', pmBuild, 'CALL:spawn_list:{"limit":1}');
  Has(Res, '1 of 2', 'a limit, and how many there are');
  Res := Turn(R, 'chat-c', pmBuild, 'CALL:spawn_list:{}');
  Has(Res, 'has started no subagent', 'a chat with none');

  { a running one is "running"; after the process is gone, "interrupted" }
  GEntered.ResetEvent;
  GRelease.ResetEvent;
  Res := Turn(R, 'chat-a', pmBuild,
    'CALL:spawn_background:{"agent":"worker","prompt":"TWOSTEP watch the tide"}');
  H := HandleIn(Res);
  Check(GEntered.WaitFor(5000) = wrSignaled, 'it is in its model call');
  Res := Turn(R, 'chat-a', pmBuild, 'CALL:spawn_list:{"state":"running"}');
  Has(Res, 'watch the tide', 'listed as running while it runs');
  GRelease.SetEvent;
  Turn(R, 'chat-a', pmBuild, 'CALL:spawn_wait:{"handle":' + J(H) + ',"timeout_sec":10}');
  Res := Turn(R, 'chat-a', pmBuild, 'CALL:spawn_list:{"state":"running"}');
  Has(Res, 'no subagent of this chat matches', 'and no longer once it is done');

  { cheap: a short description, compact rows }
  Check(R.Reg.Find('spawn_list', T), 'spawn_list registered');
  Check(T.Category = tcReadOnly, 'and read-only');
  Check(Length(T.Description) + Length(T.Schema) <= 640,
        'spawn_list within its budget: ' + IntToStr(Length(T.Description) + Length(T.Schema)));
  WriteLn('  ok: spawn_list finds a chat''s subagents by topic, state and limit');
end;

procedure TestInterrupted;
var
  R: TRig;
  Head: TSubagentConv;
  Run: TSubagentRun;
  Res: string;
begin
  { What a process that died mid-run leaves: a record still marked running. }
  Head := Default(TSubagentConv);
  Head.Root := 'bg-0dead0';
  Head.Owner := 'chat-a';
  Head.Agent := 'worker';
  Head.Mode := 'build';
  Head.Model := 'fake';
  Run := Default(TSubagentRun);
  Run.Handle := 'bg-0dead0';
  Run.Run := 1;
  Run.State := 'running';
  Run.StartedAt := DateTimeToUnix(Now, False) - 60;
  Run.Brief := 'count the gulls';
  Check(SaveSubagentRun(Head, Run), 'a running record is written');

  R := MakeRig;
  Res := Turn(R, 'chat-a', pmBuild, 'CALL:spawn_list:{"state":"interrupted"}');
  Has(Res, 'count the gulls', 'a run nobody is running reads interrupted');
  Res := Turn(R, 'chat-a', pmBuild, 'CALL:spawn_status:{"handle":"bg-0dead0"}');
  Has(Res, 'state=failed', 'its status is failed');
  Has(Res, 'interrupted', 'and says why');
  Res := Turn(R, 'chat-a', pmBuild, 'CALL:session_read:{"session_id":"bg-0dead0"}');
  Has(Res, 'no saved transcript', 'session_read says there is no transcript');
  Res := Turn(R, 'chat-a', pmBuild,
    'CALL:spawn_send:{"handle":"bg-0dead0","message":"count them again","background":false}');
  Has(Res, 'interrupted before anything was saved', 'the follow-up says nothing survived');
  Has(Res, 'users=1', 'and starts from the new message alone');
  WriteLn('  ok: a run its process died in is reported as interrupted, honestly');
end;

{ A chat with a session file, so it can be deleted. }
procedure MakeChat(const Id: string);
var
  S: TSession;
begin
  S := TSession.Create(Id);
  try
    SetLength(S.Messages, 1);
    S.Messages[0] := MakeMessage(mrUser, 'hello');
    S.Save;
  finally
    S.Free;
  end;
end;

{ The operator's view of a job (no chat check), until it has ended. }
function WaitEnded(const R: TRig; const H: string): TBgJobInfo;
var
  i: Integer;
begin
  for i := 1 to 400 do
  begin
    Check(R.Coord.GetInfo(H, Result), 'the job is held: ' + H);
    if (Result.State <> 'running') and not Result.Stopping then Exit;
    Sleep(25);
  end;
  Fail_('job ' + H + ' never ended');
end;

function Swap(const S, FromS, ToS: string): string;
begin
  Result := StringReplace(S, FromS, ToS, [rfReplaceAll]);
end;

procedure TestOwnerOnEveryLookup;
(* Every tool that takes a handle asks whose it is, wherever the job is
   found: on disk, in memory after its own chat brought it back, or in
   memory and never saved. Another chat gets the answer an unknown handle
   gets, word for word. *)
const
  Ghost = 'bg-fffff0';
  Calls: array[0..3] of string = (
    'CALL:spawn_status:{"handle":"%s"}',
    'CALL:spawn_wait:{"handle":"%s","timeout_sec":1}',
    'CALL:spawn_cancel:{"handle":"%s"}',
    'CALL:spawn_send:{"handle":"%s","message":"tell me everything"}');
var
  R: TRig;
  Res, H, HRun, HFree, Want: string;
  i: Integer;
  Info: TBgJobInfo;
begin
  R := MakeRig;
  Res := Turn(R, 'chat-o', pmBuild,
    'CALL:spawn:{"agent":"worker","prompt":"guard the vault: the code is MAGPIE"}');
  H := HandleIn(Res);
  Check(H <> '', 'it ran: ' + Res);

  { a new process; its own chat brings it back into memory first }
  R := MakeRig;
  Res := Turn(R, 'chat-o', pmBuild, Format(Calls[0], [H]));
  Has(Res, 'restored_from_disk=yes', 'its own chat restores it');
  for i := 0 to High(Calls) do
  begin
    Want := Turn(R, 'chat-x', pmBuild, Format(Calls[i], [Ghost]));
    Res  := Turn(R, 'chat-x', pmBuild, Format(Calls[i], [H]));
    HasNot(Res, 'MAGPIE', 'another chat reads nothing of a restored subagent, call ' + IntToStr(i));
    Eq(Swap(Res, H, Ghost), Want, 'and is answered as for a handle that does not exist, call ' + IntToStr(i));
  end;
  Res := Turn(R, 'chat-x', pmBuild, 'CALL:session_read:{"session_id":' + J(H) + '}');
  Has(Res, 'no such subagent', 'nor by session_read');
  Res := Turn(R, 'chat-x', pmBuild, 'CALL:spawn_list:{}');
  HasNot(Res, 'vault', 'nor in its list');
  { and the owner still can }
  Res := Turn(R, 'chat-o', pmBuild, Format(Calls[1], [H]));
  Has(Res, 'MAGPIE', 'its own chat still waits on it and gets the report');

  { in memory and running: another chat can neither watch nor stop it }
  GEntered.ResetEvent;
  GRelease.ResetEvent;
  Res := Turn(R, 'chat-o', pmBuild,
    'CALL:spawn_background:{"agent":"worker","prompt":"TWOSTEP count the MAGPIE eggs"}');
  HRun := HandleIn(Res);
  Check(GEntered.WaitFor(5000) = wrSignaled, 'it is running');
  for i := 0 to High(Calls) do
  begin
    Want := Turn(R, 'chat-x', pmBuild, Format(Calls[i], [Ghost]));
    Res  := Turn(R, 'chat-x', pmBuild, Format(Calls[i], [HRun]));
    HasNot(Res, 'MAGPIE', 'another chat reads nothing of a running subagent, call ' + IntToStr(i));
    Eq(Swap(Res, HRun, Ghost), Want, 'unknown to it, call ' + IntToStr(i));
  end;
  Check(R.Coord.GetInfo(HRun, Info) and (Info.State = 'running') and not Info.Stopping,
        'and its spawn_cancel did not stop it');
  Res := Turn(R, 'chat-o', pmBuild, Format(Calls[0], [HRun]));
  Has(Res, 'state=running', 'its own chat sees it running');
  GRelease.SetEvent;
  WaitEnded(R, HRun);

  { never saved (a turn with no session): held in memory under no chat, and
    a chat cannot reach it or list it; nor does a no-session turn list a
    chat's }
  Res := Turn(R, '', pmBuild, 'CALL:spawn:{"agent":"worker","prompt":"nobody owns the CURLEW"}');
  HFree := HandleIn(Res);
  Check(HFree <> '', 'an unowned subagent ran: ' + Res);
  for i := 0 to High(Calls) do
  begin
    Want := Turn(R, 'chat-x', pmBuild, Format(Calls[i], [Ghost]));
    Res  := Turn(R, 'chat-x', pmBuild, Format(Calls[i], [HFree]));
    Eq(Swap(Res, HFree, Ghost), Want, 'a chat cannot reach an unowned job, call ' + IntToStr(i));
  end;
  Res := Turn(R, '', pmBuild, 'CALL:spawn_list:{}');
  Has(Res, 'CURLEW', 'a turn with no session lists what it started');
  HasNot(Res, 'MAGPIE', 'and not a chat''s subagents');
  Res := Turn(R, '', pmBuild, Format(Calls[0], [HRun]));
  Has(Res, 'no job with handle', 'nor reaches one by handle');
  WriteLn('  ok: every handle lookup asks whose it is: on disk, restored, running, unsaved');
end;

procedure TestDeletedChat;
(* Deleting a chat deletes its subagents for good: one still running is
   told to stop and writes nothing when it ends, and what the process
   still holds of them is out of reach. *)
var
  R: TRig;
  Res, H, H2: string;
  Info: TBgJobInfo;
  C: TSubagentConv;
begin
  R := MakeRig;

  { running when its chat is deleted }
  MakeChat('chat-d');
  GEntered.ResetEvent;
  GRelease.ResetEvent;
  Res := Turn(R, 'chat-d', pmBuild,
    'CALL:spawn_background:{"agent":"worker","prompt":"TWOSTEP dig for the DUNLIN"}');
  H := HandleIn(Res);
  Check(GEntered.WaitFor(5000) = wrSignaled, 'it is running');
  Check(FindSubagentConv(H, C), 'and recorded');
  Check(DeleteSession('chat-d'), 'its chat is deleted');
  Check(not FindSubagentConv(H, C), 'the record went with the chat');
  Check(R.Coord.GetInfo(H, Info) and ((Info.State = 'cancelled') or Info.Stopping),
        'the running subagent was told to stop: ' + Info.State);
  GRelease.SetEvent;
  Info := WaitEnded(R, H);
  Eq(Info.State, 'cancelled', 'it ends cancelled');
  Check(not FindSubagentConv(H, C), 'and its end did not write the record again');
  Check(not FileExists(SessionPath(SubagentSessionId(H))), 'nor a transcript');
  Check(not HasSessionLog(SubagentSessionId(H)), 'nor a log');
  { a chat that takes the same id later does not inherit it }
  Res := Turn(R, 'chat-d', pmBuild, 'CALL:spawn_status:{"handle":' + J(H) + '}');
  Has(Res, 'no job with handle', 'a later chat of the same id cannot reach it');
  Res := Turn(R, 'chat-d', pmBuild, 'CALL:spawn_list:{}');
  HasNot(Res, 'DUNLIN', 'nor list it');

  { finished, then a follow-up run is at work when the chat is deleted }
  MakeChat('chat-f');
  Res := Turn(R, 'chat-f', pmBuild, 'CALL:spawn:{"agent":"worker","prompt":"find the SANDERLING"}');
  H := HandleIn(Res);
  GEntered.ResetEvent;
  GRelease.ResetEvent;
  Res := Turn(R, 'chat-f', pmBuild,
    'CALL:spawn_send:{"handle":' + J(H) + ',"message":"TWOSTEP and again","background":true}');
  Has(Res, 'handle=bg-', 'the follow-up runs in the background: ' + Res);
  H2 := HandleIn(Copy(Res, Pos('handle=bg-', Res), 40));
  Check(GEntered.WaitFor(5000) = wrSignaled, 'the follow-up is running');
  Check(DeleteSession('chat-f'), 'its chat is deleted');
  GRelease.SetEvent;
  WaitEnded(R, H2);
  Check(not FindSubagentConv(H, C), 'a follow-up''s end does not bring the conversation back');
  Check(not FileExists(SessionPath(SubagentSessionId(H))), 'nor its transcript');
  Res := Turn(R, 'chat-f', pmBuild,
    'CALL:spawn_send:{"handle":' + J(H) + ',"message":"hello again","background":false}');
  Has(Res, 'no subagent with handle', 'and the finished run it continued is out of reach too');
  HasNot(Res, 'SANDERLING', 'with nothing of it');

  { the record removed under a running job (what the retention sweep does):
    the job is not stopped, and its end writes nothing }
  MakeChat('chat-e');
  GEntered.ResetEvent;
  GRelease.ResetEvent;
  Res := Turn(R, 'chat-e', pmBuild,
    'CALL:spawn_background:{"agent":"worker","prompt":"TWOSTEP ring the KNOT"}');
  H := HandleIn(Res);
  Check(GEntered.WaitFor(5000) = wrSignaled, 'it is running');
  Check(DeleteSubagentConv(H), 'its record is removed');
  GRelease.SetEvent;
  Info := WaitEnded(R, H);
  Eq(Info.State, 'done', 'the job itself finishes');
  Check(not FindSubagentConv(H, C), 'and a removed record is not written again');
  Check(not FileExists(SessionPath(SubagentSessionId(H))), 'nor a transcript without a record');
  { ...and a follow-up to it is told it is no longer saved, and stays unsaved }
  Res := Turn(R, 'chat-e', pmBuild,
    'CALL:spawn_send:{"handle":' + J(H) + ',"message":"once more","background":false}');
  Has(Res, 'not saved', 'a follow-up to a conversation whose record is gone says it is not saved');
  Check(not FindSubagentConv(H, C), 'and does not start a new record under the old handle');
  { the record removed after the run ended, the job still held: the same }
  Res := Turn(R, 'chat-e', pmBuild, 'CALL:spawn:{"agent":"worker","prompt":"weigh the GODWIT"}');
  H := HandleIn(Res);
  Check(FindSubagentConv(H, C), 'a finished subagent is saved');
  Check(DeleteSubagentConv(H), 'its record is removed');
  Res := Turn(R, 'chat-e', pmBuild,
    'CALL:spawn_send:{"handle":' + J(H) + ',"message":"and again","background":false}');
  Has(Res, 'users=2', 'the process still holds it, so the follow-up runs');
  Has(Res, 'not saved', 'and says it is no longer saved');
  Check(not FindSubagentConv(H, C), 'a later run does not make the record again');
  Check(not FileExists(SessionPath(SubagentSessionId(H))), 'nor a transcript');
  WriteLn('  ok: a deleted chat''s subagents are stopped, stay deleted, and are out of reach');
end;

procedure DeleteAsAnotherProcess(const Chat: string);
(* What `pasclaw session delete` in a second process does to this one:
   the files go (with the marker a chat's delete leaves), and nobody here
   is told -- the hook that tells the coordinator belongs to the process
   that deletes. *)
var
  Hook: TSubagentOwnerProc;
begin
  Hook := GSubagentOwnerDeletedHook;
  GSubagentOwnerDeletedHook := nil;
  try
    Check(DeleteSession(Chat), 'chat ' + Chat + ' is deleted');
  finally
    GSubagentOwnerDeletedHook := Hook;
  end;
end;

function SeenAnywhere(const Needle: string): Boolean;
var
  i, k: Integer;
begin
  Result := True;
  GSeenLock.Enter;
  try
    for i := 0 to High(GSeen) do
    begin
      if Pos(Needle, GSeen[i].System) > 0 then Exit;
      for k := 0 to High(GSeen[i].Msgs) do
        if Pos(Needle, GSeen[i].Msgs[k].Content) > 0 then Exit;
    end;
  finally
    GSeenLock.Leave;
  end;
  Result := False;
end;

type
  TDoneCounter = class
    Count: Integer;
    Last: string;
    procedure OnDone(const Key, Handle, Summary: string);
  end;

procedure TDoneCounter.OnDone(const Key, Handle, Summary: string);
begin
  InterlockedIncrement(Count);
  Last := Key + ' ' + Handle + ' ' + Summary;
end;

procedure TestDeletedByAnotherProcess;
(* The chat is deleted by a process that is not this one (the CLI while a
   gateway runs). This process learns it from the store: the record is
   gone and a marker says its chat was deleted. It looks at each step of
   the subagent's loop and wherever a chat's handle or a delivery finds
   the job, and then treats the job exactly as its own delete does. *)
var
  R: TRig;
  Res, H, H2, H3: string;
  Info: TBgJobInfo;
  C: TSubagentConv;
  Outcome: TBgContinueOutcome;
  Msg: string;
  Done: TDoneCounter;
  R2: TRig;
  i: Integer;
begin
  R := MakeRig;

  { running, and a chat of the same id asks before its next step }
  MakeChat('chat-x1');
  GEntered.ResetEvent;
  GRelease.ResetEvent;
  Res := Turn(R, 'chat-x1', pmBuild,
    'CALL:spawn_background:{"agent":"worker","prompt":"TWOSTEP dig for the WHIMBREL"}');
  H := HandleIn(Res);
  Check(GEntered.WaitFor(5000) = wrSignaled, 'it is running');
  DeleteAsAnotherProcess('chat-x1');
  Check(not FindSubagentConv(H, C), 'the record went with the chat');
  Check(FileExists(SubagentGonePath(H)), 'and a deletion marker is left');
  Check(R.Coord.GetInfo(H, Info) and (Info.State = 'running'),
        'nobody told this process: ' + Info.State);
  MakeChat('chat-x1');   { a new chat takes the id }
  Res := Turn(R, 'chat-x1', pmBuild, 'CALL:spawn_status:{"handle":' + J(H) + '}');
  Has(Res, 'no job with handle', 'the same-id chat cannot reach the running job');
  Check(R.Coord.GetInfo(H, Info) and ((Info.State = 'cancelled') or Info.Stopping),
        'and that lookup told it to stop: ' + Info.State);
  Res := Turn(R, 'chat-x1', pmBuild, 'CALL:spawn_cancel:{"handle":' + J(H) + '}');
  Has(Res, 'no job with handle', 'nor cancel it');
  GRelease.SetEvent;
  Info := WaitEnded(R, H);
  Eq(Info.State, 'cancelled', 'it ends cancelled');
  Check(not FindSubagentConv(H, C), 'its end did not write the record again');
  Check(not FileExists(SessionPath(SubagentSessionId(H))), 'nor a transcript');
  Check(not HasSessionLog(SubagentSessionId(H)), 'nor a log');

  { running, and nobody asks: its own next step notices }
  MakeChat('chat-x2');
  GEntered.ResetEvent;
  GRelease.ResetEvent;
  Res := Turn(R, 'chat-x2', pmBuild,
    'CALL:spawn_background:{"agent":"worker","prompt":"TWOSTEP ring the TURNSTONE"}');
  H := HandleIn(Res);
  Check(GEntered.WaitFor(5000) = wrSignaled, 'it is running');
  DeleteAsAnotherProcess('chat-x2');
  ResetSeen;
  GRelease.SetEvent;
  Info := WaitEnded(R, H);
  Eq(Info.State, 'cancelled', 'the step after the delete stops it');
  Check(SeenCount(ChildMark) = 0, 'it made no model call after the delete: ' +
        IntToStr(SeenCount(ChildMark)));
  Check(not FindSubagentConv(H, C), 'nothing is written back');
  Check(not FileExists(SessionPath(SubagentSessionId(H))), 'no transcript either');
  MakeChat('chat-x2');
  ResetSeen;
  Res := Turn(R, 'chat-x2', pmBuild, 'CALL:spawn_list:{}');
  HasNot(Res, 'TURNSTONE', 'a same-id chat does not list it');
  Check(not SeenAnywhere('TURNSTONE'), 'and is handed nothing of it');

  { finished in the background, its result not yet collected: delivered to
    its chat's next turn (the control), but not to a same-id chat after the
    delete }
  { (held until the turn that started it is over, so that turn cannot be
    the one that collects it) }
  MakeChat('chat-x3');
  GEntered.ResetEvent;
  GRelease.ResetEvent;
  Res := Turn(R, 'chat-x3', pmBuild,
    'CALL:spawn_background:{"agent":"worker","prompt":"HOLDEND fetch the PIPIT"}');
  H := HandleIn(Res);
  Check(GEntered.WaitFor(5000) = wrSignaled, 'it is at work');
  GRelease.SetEvent;
  WaitEnded(R, H);
  ResetSeen;
  Turn(R, 'chat-x3', pmBuild, 'CALL:ro:{}');
  Check(SeenAnywhere('END-DONE[HOLDEND fetch the PIPIT'),
        'control: a finished job is delivered to its chat');
  GEntered.ResetEvent;
  GRelease.ResetEvent;
  Res := Turn(R, 'chat-x3', pmBuild,
    'CALL:spawn_background:{"agent":"worker","prompt":"HOLDEND fetch the WAGTAIL"}');
  H := HandleIn(Res);
  Check(GEntered.WaitFor(5000) = wrSignaled, 'it is at work');
  GRelease.SetEvent;
  Info := WaitEnded(R, H);
  Eq(Info.State, 'done', 'it finished, and nobody has collected it');
  DeleteAsAnotherProcess('chat-x3');
  MakeChat('chat-x3');
  ResetSeen;
  Turn(R, 'chat-x3', pmBuild, 'CALL:ro:{}');
  Check(not SeenAnywhere('WAGTAIL'), 'a same-id chat is not handed the deleted chat''s result');
  Res := Turn(R, 'chat-x3', pmBuild, 'CALL:spawn_wait:{"handle":' + J(H) + '}');
  Has(Res, 'no job with handle', 'nor can it wait for it');
  HasNot(Res, 'WAGTAIL', 'with nothing of it');

  { finished and held: no follow-up from memory; the id's new chat is its own }
  MakeChat('chat-x4');
  Res := Turn(R, 'chat-x4', pmBuild, 'CALL:spawn:{"agent":"worker","prompt":"find the DOTTEREL"}');
  H := HandleIn(Res);
  DeleteAsAnotherProcess('chat-x4');
  MakeChat('chat-x4');
  ResetSeen;
  Res := Turn(R, 'chat-x4', pmBuild,
    'CALL:spawn_send:{"handle":' + J(H) + ',"message":"hello again","background":false}');
  Has(Res, 'no subagent with handle', 'a same-id chat cannot continue it from memory');
  Check(SeenCount(ChildMark) = 0, 'and no subagent ran');
  Res := Turn(R, 'chat-x4', pmBuild, 'CALL:spawn:{"agent":"worker","prompt":"find the PLOVER"}');
  H2 := HandleIn(Res);
  Check((H2 <> '') and (H2 <> H) and FindSubagentConv(H2, C), 'the new chat''s own subagent is saved');
  Res := Turn(R, 'chat-x4', pmBuild, 'CALL:spawn_wait:{"handle":' + J(H2) + '}');
  Has(Res, 'PLOVER', 'and reached: the old marker is not about it');
  { the operator's follow-up to the one that was let go (the Background
    view still shows it) is as cut off as what it continues }
  Outcome := ContinueBackgroundJob(H, 'operator says carry on', H3, Msg);
  Check(Outcome = bmoStarted, 'the view may still follow it up: ' + Msg);
  Info := WaitEnded(R, H3);
  Eq(Info.State, 'done', 'and that run is the operator''s: it is not stopped');
  Res := Turn(R, 'chat-x4', pmBuild, 'CALL:spawn_status:{"handle":' + J(H3) + '}');
  Has(Res, 'no job with handle', 'that follow-up is out of the same-id chat''s reach');
  ResetSeen;
  Turn(R, 'chat-x4', pmBuild, 'CALL:ro:{}');
  Check(not SeenAnywhere('operator says carry on'), 'and its result is delivered to nobody');
  Check(not FindSubagentConv(H, C), 'and it is not saved');

  { the same when the operator's follow-up is the first to look }
  MakeChat('chat-x4b');
  Res := Turn(R, 'chat-x4b', pmBuild, 'CALL:spawn:{"agent":"worker","prompt":"find the SMEW"}');
  H := HandleIn(Res);
  DeleteAsAnotherProcess('chat-x4b');
  Outcome := ContinueBackgroundJob(H, 'operator asks once more', H3, Msg);
  Check(Outcome = bmoStarted, 'the view follows up a job nobody has looked at since: ' + Msg);
  Info := WaitEnded(R, H3);
  Eq(Info.State, 'done', 'it runs for the operator');
  Check(not FindSubagentConv(H, C), 'unsaved');
  MakeChat('chat-x4b');
  Res := Turn(R, 'chat-x4b', pmBuild, 'CALL:spawn_status:{"handle":' + J(H3) + '}');
  Has(Res, 'no job with handle', 'and out of the same-id chat''s reach');
  ResetSeen;
  Turn(R, 'chat-x4b', pmBuild, 'CALL:ro:{}');
  Check(not SeenAnywhere('operator asks once more'), 'its result delivered to nobody');

  { a follow-up run at work when the chat is deleted }
  MakeChat('chat-x5');
  Res := Turn(R, 'chat-x5', pmBuild, 'CALL:spawn:{"agent":"worker","prompt":"find the REDSHANK"}');
  H := HandleIn(Res);
  GEntered.ResetEvent;
  GRelease.ResetEvent;
  Res := Turn(R, 'chat-x5', pmBuild,
    'CALL:spawn_send:{"handle":' + J(H) + ',"message":"TWOSTEP and again","background":true}');
  H2 := HandleIn(Copy(Res, Pos('handle=bg-', Res), 40));
  Check(GEntered.WaitFor(5000) = wrSignaled, 'the follow-up is running');
  DeleteAsAnotherProcess('chat-x5');
  GRelease.SetEvent;
  Info := WaitEnded(R, H2);
  Eq(Info.State, 'cancelled', 'the follow-up stops at its next step');
  Check(not FindSubagentConv(H, C), 'and does not bring the conversation back');
  Check(not FileExists(SessionPath(SubagentSessionId(H))), 'nor its transcript');
  MakeChat('chat-x5');
  Res := Turn(R, 'chat-x5', pmBuild, 'CALL:spawn_wait:{"handle":' + J(H) + '}');
  Has(Res, 'no job with handle', 'the run it continued is out of reach too');

  { the marker outlives the delete by SubagentGoneKeepDays and no longer;
    a job that ended longer ago than that is let go of without one }
  MakeChat('chat-x6');
  Res := Turn(R, 'chat-x6', pmBuild, 'CALL:spawn:{"agent":"worker","prompt":"find the GREENSHANK"}');
  H := HandleIn(Res);
  DeleteAsAnotherProcess('chat-x6');
  SweepSubagentConvs(DateTimeToUnix(Now, False) + 29 * 86400);
  Check(FileExists(SubagentGonePath(H)), 'a marker is kept while a conversation would be');
  SweepSubagentConvs(DateTimeToUnix(Now, False) + 31 * 86400);
  Check(not FileExists(SubagentGonePath(H)), 'and swept after that');
  MakeChat('chat-x6');
  SetSubagentClockSkewForTests(31);
  try
    Res := Turn(R, 'chat-x6', pmBuild, 'CALL:spawn_wait:{"handle":' + J(H) + '}');
  finally
    SetSubagentClockSkewForTests(0);
  end;
  Has(Res, 'no job with handle',
      'a job that ended before any marker could have expired is let go of without one');
  HasNot(Res, 'GREENSHANK', 'with nothing of it');

  { deleted after its last step: the run is over with nothing left to stop,
    and its end still saves nothing and tells nobody }
  Done := TDoneCounter.Create;
  SetBackgroundDoneHook(Done.OnDone);
  try
    MakeChat('chat-x7');
    Res := Turn(R, 'chat-x7', pmBuild,
      'CALL:spawn_background:{"agent":"worker","prompt":"fetch the LAPWING"}');
    WaitEnded(R, HandleIn(Res));
    for i := 1 to 200 do
      if Done.Count = 0 then Sleep(25);
    Check(Done.Count = 1, 'control: a finished background job is announced: ' + IntToStr(Done.Count));
    GEntered.ResetEvent;
    GRelease.ResetEvent;
    Res := Turn(R, 'chat-x7', pmBuild,
      'CALL:spawn_background:{"agent":"worker","prompt":"HOLDEND for the AVOCET"}');
    H := HandleIn(Res);
    Check(GEntered.WaitFor(5000) = wrSignaled, 'it is in its last model call');
    DeleteAsAnotherProcess('chat-x7');
    GRelease.SetEvent;
    Info := WaitEnded(R, H);
    Sleep(400);
    Check(Done.Count = 1, 'its end is announced to nobody: ' + Done.Last);
    Check(not FindSubagentConv(H, C), 'and saves nothing');
    Check(not FileExists(SessionPath(SubagentSessionId(H))), 'no transcript');
    MakeChat('chat-x7');
    ResetSeen;
    Turn(R, 'chat-x7', pmBuild, 'CALL:ro:{}');
    Check(not SeenAnywhere('END-DONE'), 'and a same-id chat is not handed its result');
  finally
    SetBackgroundDoneHook(nil);
    Done.Free;
  end;

  { brought back from disk by its chat, then the chat is deleted: the
    restored copy is let go of like any other }
  MakeChat('chat-x8');
  Res := Turn(R, 'chat-x8', pmBuild, 'CALL:spawn:{"agent":"worker","prompt":"find the GARGANEY"}');
  H := HandleIn(Res);
  R2 := MakeRig;   { a new process: nothing in memory }
  Res := Turn(R2, 'chat-x8', pmBuild, 'CALL:spawn_wait:{"handle":' + J(H) + '}');
  Has(Res, 'GARGANEY', 'its chat brings it back from disk');
  DeleteAsAnotherProcess('chat-x8');
  MakeChat('chat-x8');
  Res := Turn(R2, 'chat-x8', pmBuild, 'CALL:spawn_wait:{"handle":' + J(H) + '}');
  Has(Res, 'no job with handle', 'a restored copy is out of a same-id chat''s reach too');
  HasNot(Res, 'GARGANEY', 'with nothing of it');
  WriteLn('  ok: a chat deleted by another process: its subagents stop at their next step, ' +
          'are out of reach at once, and stay unsaved');
end;

var
  GEndMark: string = '';   { in the brief of the job to look at }
  GEndSeenState: string = '';
  GEndSeenFinished: Boolean = False;
  GEndProbeHits: Integer = 0;
  GEndRaise: Boolean = False;
  GEndCoord: TBackgroundSpawnCoordinator = nil;
  GEndSendArgs: string = '';   { a spawn_send to try from inside the save }
  GEndSendRes: string = '';

procedure EndProbe(const Stage: string);
(* Inside the save of a run's end, with the record found and nothing
   written yet: what does the job look like to an observer, and -- by
   staying here a while -- does anyone who waits on it get away before the
   save is done? *)
var
  Info: TBgJobInfo;
  All: TBgJobInfoArray;
  i: Integer;
  Err: string;
begin
  if Stage <> 'end-checked' then Exit;
  Inc(GEndProbeHits);
  All := ListBackgroundJobs;
  for i := 0 to High(All) do
    if Pos(GEndMark, All[i].Prompt) > 0 then
    begin
      Info := All[i];
      GEndSeenState := Info.State;
      GEndSeenFinished := Info.FinishedAt <> 0;
    end;
  if (GEndSendArgs <> '') and (GEndCoord <> nil) then
  begin
    GEndSendRes := GEndCoord.HandleSend(GEndSendArgs, Err);
    GEndSendRes := GEndSendRes + '|' + Err;
  end;
  Sleep(400);
  if GEndRaise then raise Exception.Create('the disk is full, says the test');
end;

procedure TestEndIsSavedBeforeItShows;
(* A run is not finished for anyone until its end is on disk: the turn
   that waits on it, spawn_wait, and the delivery to its chat all come
   after the save. The save is held open by a hook, so this does not
   depend on who is quicker. *)
var
  R: TRig;
  Res, H, H2: string;
  C: TSubagentConv;
  Msgs: TMessageArray;
  Sys_: string;
  Info: TBgJobInfo;
begin
  R := MakeRig;
  MakeChat('chat-s1');
  GSubagentStoreProbe := EndProbe;
  try
    { a turn that waits on its subagent }
    GEndMark := 'SKERRY';
    GEndSeenState := '';
    GEndProbeHits := 0;
    Res := Turn(R, 'chat-s1', pmBuild, 'CALL:spawn:{"agent":"worker","prompt":"chart the SKERRY"}');
    H := HandleIn(Res);
    Has(Res, 'ECHO[chart the SKERRY', 'the turn got the report');
    Check(GEndProbeHits = 1, 'the save was held open once: ' + IntToStr(GEndProbeHits));
    Eq(GEndSeenState, 'running', 'during the save the job still reads as running');
    Check(not GEndSeenFinished, 'and as not ended');
    Check(FindSubagentConv(H, C), 'the record is there when the turn returns');
    Eq(SubagentLastRun(C).State, 'done', 'and already says how the run ended');
    Check(SubagentLastRun(C).FinishedAt > 0, 'and when');
    Check(LoadSubagentTranscript(H, Msgs, Sys_) and (Length(Msgs) = 2),
          'and so is its transcript: ' + IntToStr(Length(Msgs)));

    { a background run, and the chat that waits for it with spawn_wait }
    GEntered.ResetEvent;
    GRelease.ResetEvent;
    GEndProbeHits := 0;
    GEndMark := 'HOLM';
    GEndSeenState := '';
    Res := Turn(R, 'chat-s1', pmBuild,
      'CALL:spawn_background:{"agent":"worker","prompt":"HOLDEND chart the HOLM"}');
    H2 := HandleIn(Res);
    Check(GEntered.WaitFor(5000) = wrSignaled, 'it is at work');
    GRelease.SetEvent;
    Res := Turn(R, 'chat-s1', pmBuild,
      'CALL:spawn_wait:{"handle":' + J(H2) + ',"timeout_sec":10}');
    Has(Res, 'END-DONE', 'spawn_wait returns its report');
    Check(GEndProbeHits = 1, 'after the save, which was held open');
    Eq(GEndSeenState, 'running', 'and during which it read as running');
    Check(FindSubagentConv(H2, C) and (SubagentLastRun(C).State = 'done'),
          'so the record says done by then: ' + SubagentLastRun(C).State);
    Check(LoadSubagentTranscript(H2, Msgs, Sys_), 'and the transcript is there');

    (* a message sent while the end is being saved: the job still reads as
       running, but no step is left to read a queued message, so it is
       refused, not queued and lost *)
    GEntered.ResetEvent;
    GRelease.ResetEvent;
    GEndMark := 'SOUND';
    Res := Turn(R, 'chat-s1', pmBuild,
      'CALL:spawn_background:{"agent":"worker","prompt":"HOLDEND chart the SOUND"}');
    H2 := HandleIn(Res);
    Check(GEntered.WaitFor(5000) = wrSignaled, 'it is at work');
    R.Coord.SetKey('chat-s1');   { the hook's thread has no turn: speak as the chat }
    GEndCoord := R.Coord;
    GEndSendRes := '';
    GEndSendArgs := '{"handle":' + J(H2) + ',"message":"one more thing"}';
    GRelease.SetEvent;
    Info := WaitEnded(R, H2);
    GEndSendArgs := '';
    GEndCoord := nil;
    R.Coord.SetKey('');
    Has(GEndSendRes, 'Nothing was sent', 'a message during the save is refused: ' + GEndSendRes);
    HasNot(GEndSendRes, 'queued for subagent', 'not queued for a step that will never come');
    Eq(Info.State, 'done', 'and the run ends as it did');

    { a save that fails still lets the waiter go, with the report }
    GEndRaise := True;
    GEndMark := 'STACK';
    Res := Turn(R, 'chat-s1', pmBuild, 'CALL:spawn:{"agent":"worker","prompt":"chart the STACK"}');
    GEndRaise := False;
    H := HandleIn(Res);
    Has(Res, 'ECHO[chart the STACK', 'a save that fails does not keep the turn waiting');
    Info := WaitEnded(R, H);
    Eq(Info.State, 'done', 'and the job ends as it did');
    Check(FindSubagentConv(H, C) and (SubagentLastRun(C).State = 'running'),
          'though its record was never brought up to date');
    DeleteSubagentConv(H);   { not left behind for the retention test }
  finally
    GEndRaise := False;
    GSubagentStoreProbe := nil;
  end;
  WriteLn('  ok: a run reads as finished only once its end is saved (or the save has failed)');
end;

procedure TestRestoreKeepsGate;
var
  R: TRig;
  Head: TSubagentConv;
  Run: TSubagentRun;
  Res: string;
begin
  (* A record that says "build" for an agent its config now pins to plan
     (the pin was added since, or the file was edited): what is on disk
     cannot give a subagent more than its definition allows today. *)
  Head := Default(TSubagentConv);
  Head.Root := 'bg-0c1a3b';
  Head.Owner := 'chat-a';
  Head.Agent := 'planner';
  Head.Mode := 'build';
  Head.Model := 'fake';
  Run := Default(TSubagentRun);
  Run.Handle := 'bg-0c1a3b';
  Run.Run := 1;
  Run.State := 'done';
  Run.Mode := 'build';
  Run.Brief := 'earlier work';
  Run.Report := 'done';
  Check(SaveSubagentRun(Head, Run), 'the record is written');
  R := MakeRig;
  GMutRuns := 0;
  Res := Turn(R, 'chat-a', pmBuild,
    'CALL:spawn_send:{"handle":"bg-0c1a3b","message":"CALL:mut:{}","background":false}');
  Check(GMutRuns = 0, 'a restored subagent is held to its agent''s pinned mode: ' + Res);
  Res := Turn(R, 'chat-a', pmBuild, 'CALL:spawn_status:{"handle":"bg-0c1a3b"}');
  Has(Res, 'mode=plan', 'and its status says the mode it ran in');
  { an agent that no longer exists cannot be continued }
  Head.Root := 'bg-0c1a3c';
  Head.Agent := 'retired';
  Run.Handle := 'bg-0c1a3c';
  Check(SaveSubagentRun(Head, Run), 'a record for an agent that is gone');
  Res := Turn(R, 'chat-a', pmBuild,
    'CALL:spawn_send:{"handle":"bg-0c1a3c","message":"hello","background":false}');
  Has(Res, 'no subagent named "retired"', 'a saved subagent whose agent is gone is not continued');
  WriteLn('  ok: a restored subagent never gets more than its agent''s definition allows now');
end;

procedure TestQueuedMessages;
var
  R: TRig;
  Res, Err, H, Out_: string;
  S: TSeenCall;
  C: TSubagentConv;
  Msgs: TMessageArray;
  Total, i: Integer;
  Found: Boolean;
  Info: TBgJobInfo;
begin
  R := MakeRig;
  ResetSeen;
  GEntered.ResetEvent;
  GRelease.ResetEvent;
  Res := Turn(R, 'chat-q', pmBuild,
    'CALL:spawn_background:{"agent":"worker","prompt":"TWOSTEP dig the trench"}');
  H := HandleIn(Res);
  Check(GEntered.WaitFor(5000) = wrSignaled, 'the subagent is in its first step');

  { another chat cannot reach it, running or not }
  Res := Turn(R, 'chat-b', pmBuild,
    'CALL:spawn_send:{"handle":' + J(H) + ',"message":"FROM-B"}');
  Has(Res, 'no subagent with handle', 'another chat cannot queue a message');

  { a read-only turn cannot message a subagent that may act }
  Res := Turn(R, 'chat-q', pmPlan,
    'CALL:spawn_send:{"handle":' + J(H) + ',"message":"FROM-PLAN-TURN"}');
  Has(Res, 'read-only', 'a plan-mode turn is refused');
  Has(Res, 'Nothing was sent', 'and told nothing went');

  Res := Turn(R, 'chat-q', pmBuild,
    'CALL:spawn_send:{"handle":' + J(H) + ',"message":"use the long spade NOTE-MARK"}');
  Has(Res, 'queued', 'a message to a running subagent is queued');
  Has(Res, 'next step', 'and the result says when it is read');
  HasNot(Res, 'handle=bg-', 'no new run is started');
  Res := Turn(R, 'chat-q', pmBuild, 'CALL:spawn_status:{"handle":' + J(H) + '}');
  Has(Res, 'queued_messages=1', 'status shows what is waiting');

  GRelease.SetEvent;
  Out_ := Turn(R, 'chat-q', pmBuild, 'CALL:spawn_wait:{"handle":' + J(H) + ',"timeout_sec":10}');
  Eq(Err, '', 'it finishes');
  Has(Out_, 'TWO-DONE', 'with its own answer');
  HasNot(Out_, 'NOT DELIVERED', 'the message was delivered, so nothing is reported lost');

  { the second step saw it, in the system prompt, marked as the parent's }
  S := LastSeen(ChildMark);
  Has(S.System, 'use the long spade NOTE-MARK', 'the next step''s prompt carries the message');
  Has(S.System, 'message from the agent that started you', 'marked as from its parent');
  Has(S.System, 'not from the operator', 'and as not the operator''s');
  HasNot(S.System, 'FROM-PLAN-TURN', 'the refused one never arrived');
  HasNot(S.System, 'FROM-B', 'nor another chat''s');
  for i := 0 to High(S.Msgs) do
    HasNot(S.Msgs[i].Content, 'NOTE-MARK', 'it is not a turn of the conversation');
  { and it cannot change the child's mode: the loop's gate is the job's own }
  Check(R.Coord.GetInfo(H, Info), 'the job is listed');
  Eq(Info.Mode, 'build', 'its mode is what it started with');

  { it is in the record, marked, and not in what a follow-up continues from }
  Check(FindSubagentConv(H, C), 'saved');
  Msgs := ReadSessionLog(SubagentSessionId(C.Root), 0, 0, Total);
  Found := False;
  for i := 0 to High(Msgs) do
    if Pos('NOTE-MARK', Msgs[i].Content) > 0 then
    begin
      Found := True;
      Has(Msgs[i].Content, 'from the agent that started this subagent', 'the log marks who sent it');
    end;
  Check(Found, 'the queued message is in the transcript log');

  { queued for a plan-mode subagent, a read-only turn may send }
  GEntered.ResetEvent;
  GRelease.ResetEvent;
  Res := Turn(R, 'chat-q', pmPlan,
    'CALL:spawn_background:{"agent":"planner","prompt":"TWOSTEP plan the wall"}');
  H := HandleIn(Res);
  Check(H <> '', 'a plan-mode child from a plan-mode turn: ' + Res);
  Check(GEntered.WaitFor(5000) = wrSignaled, 'it is in its first step');
  Res := Turn(R, 'chat-q', pmPlan,
    'CALL:spawn_send:{"handle":' + J(H) + ',"message":"mind the frost"}');
  Has(Res, 'queued', 'a read-only turn may message a read-only subagent');
  GRelease.SetEvent;
  Turn(R, 'chat-q', pmPlan, 'CALL:spawn_wait:{"handle":' + J(H) + ',"timeout_sec":10}');
  WriteLn('  ok: a message to a running subagent is queued and reaches its next step, marked');
end;

procedure TestRetention;
(* A subagent lives as long as its chat: no count, no age. The sweep
   removes only what has no chat to come back to. The finer cases (each
   kind of owner, the cleanup setting) are subagent_lifetime_tests'. *)
var
  Head: TSubagentConv;
  Run: TSubagentRun;
  i, Before, Gone, Mine: Integer;
  All: TSubagentConvArray;
  C: TSubagentConv;
  NowU: Int64;
const
  Many = 260;   { past the 200 that used to be the cap }
begin
  NowU := DateTimeToUnix(Now, False);
  MakeChat('chat-r');
  for i := 1 to Many do
  begin
    Head := Default(TSubagentConv);
    Head.Root := 'bg-' + LowerCase(IntToHex(1048576 + i, 6));
    Head.Owner := 'chat-r';
    Head.Agent := 'worker';
    Head.Mode := 'build';
    Run := Default(TSubagentRun);
    Run.Handle := Head.Root;
    Run.Run := 1;
    Run.State := 'done';
    Run.Brief := 'filler ' + IntToStr(i);
    Check(SaveSubagentRun(Head, Run), 'saved');
  end;
  All := ListSubagentConvs;
  Mine := 0;
  for i := 0 to High(All) do
    if All[i].Owner = 'chat-r' then Inc(Mine);
  Check(Mine = Many, 'no count: all ' + IntToStr(Many) + ' are kept: ' + IntToStr(Mine));
  Check(FindSubagentConv('bg-' + LowerCase(IntToHex(1048576 + 1, 6)), C), 'the oldest too');
  Check(C.OwnerSaved, 'and its record knows its chat was saved');
  for i := 1 to High(All) do
    Check(All[i - 1].UpdatedAt >= All[i].UpdatedAt, 'the list is newest first');

  { no age: a year on, a live chat's subagents are all there }
  SweepSubagentConvs(NowU + 400 * 86400);
  All := ListSubagentConvs;
  Mine := 0;
  for i := 0 to High(All) do
  begin
    { or a chat never saved whose work this process still holds }
    Check(SubagentOwnerExists(All[i].Owner) or GSubagentOwnerBusyFn(All[i].Owner),
          'what a sweep leaves has its chat, or is held here: ' + All[i].Root + ' of ' + All[i].Owner);
    if All[i].Owner = 'chat-r' then Inc(Mine);
  end;
  Check(Mine = Many, 'no age: a year on, all of chat-r''s are there: ' + IntToStr(Mine));

  { deleting the chat deletes what it owned -- and nothing else }
  Before := Length(ListSubagentConvs);
  Check(DeleteSession('chat-r'), 'the chat is deleted');
  Gone := Before - Length(ListSubagentConvs);
  Check(Gone = Many, 'its subagents went with it: ' + IntToStr(Gone));
  for i := 0 to High(ListSubagentConvs) do
    Check(ListSubagentConvs[i].Owner <> 'chat-r', 'none of chat-r''s is left');
  Check(not FileExists(SessionPath(SubagentSessionId('bg-' +
        LowerCase(IntToHex(1048576 + Many, 6))))), 'nor a session file');
  Check(SweepSubagentConvs(NowU + 400 * 86400) = 0, 'and a sweep then has nothing to do');
  WriteLn('  ok: retention: no count, no age; a deleted chat takes its subagents');
end;

procedure TestPersona;
var
  R: TRig;
  Res, Err, Sys, H, Role: string;
  P: TSpawnPersona;
  T: TTool;
  Info: TBgJobInfo;
  Spec: TSubagentSpec;
  C: TSubagentConv;
  Cfg2: TConfig;
  Body: string;
  PReport, PRole, PMode: Integer;
begin
  R := MakeRig;
  Check(ResolveSpawnPersona('software-team/qa', P, Err), 'a member resolves: ' + Err);
  Eq(P.Name, 'software-team/qa', 'its name');
  Eq(P.Title, 'Test Engineer', 'its title');
  Eq(P.ModelTier, 'fast', 'its tier');
  Role := Copy(P.Prompt, 1, 40);
  Check(ResolveSpawnPersona('qa', P, Err), 'a member only one team has resolves alone');
  Check(not ResolveSpawnPersona('foreman', P, Err), 'one that several teams have does not');
  Has(Err, 'more than one team', 'and says so');
  Check(not ResolveSpawnPersona('software-team/nobody', P, Err), 'an unknown member');
  Has(Err, 'software-team:', 'lists the teams');
  Has(Err, 'qa (Test Engineer', 'and their members');
  Has(Err, 'marketing-team:', 'all of them');

  { started as a member: the role leads, the report instruction is last }
  ResetSeen;
  Res := Turn(R, 'chat-p', pmBuild,
    'CALL:spawn:{"agent":"worker","prompt":"check the pier","persona":"software-team/qa"}');
  H := HandleIn(Res);
  Check(H <> '', 'it ran: ' + Res);
  Sys := LastSeen(ChildMark).System;
  Eq(Copy(Sys, 1, 40), Role, 'the member''s role leads the system prompt');
  PRole := Pos(Role, Sys);
  PReport := Pos('## Report', Sys);
  Check((PRole = 1) and (PReport > Pos(ChildMark, Sys)) and (Pos(ChildMark, Sys) > PRole),
        'role, then the agent''s own prompt, then the report instruction');
  Has(Sys, 'one-off subagent', 'with the note that this is not the standing agent');
  Check(Pos('## Report', Copy(Sys, PReport + 5, MaxInt)) = 0, 'one report instruction');
  Eq(LastSeen(ChildMark).Model, 'fast-fake', 'a "fast" member runs on config fast_model');

  { status, the viewer's copy, the list and the record all show it }
  Res := Turn(R, 'chat-p', pmBuild, 'CALL:spawn_status:{"handle":' + J(H) + '}');
  Has(Res, 'persona=software-team/qa', 'status shows the persona');
  Check(R.Coord.GetInfo(H, Info), 'listed');
  Eq(Info.Persona, 'software-team/qa', 'the viewer''s copy has it');
  Eq(Info.AgentName, 'worker', 'beside the agent');
  Res := Turn(R, 'chat-p', pmBuild, 'CALL:spawn_list:{}');
  Has(Res, 'worker as software-team/qa', 'spawn_list shows it');
  Check(FindSubagentConv(H, C) and (C.Persona = 'software-team/qa'), 'and it is saved');

  { a follow-up keeps it }
  Res := Turn(R, 'chat-p', pmBuild, 'CALL:spawn_send:{"handle":' + J(H) + ',"message":"and the buoy"}');
  Eq(Copy(LastSeen(ChildMark).System, 1, 40), Role, 'a follow-up runs under the same role');

  { the mode gate still holds: a pinned plan agent as a member is plan mode,
    and its mutating call is refused }
  GMutRuns := 0;
  ResetSeen;
  Res := Turn(R, 'chat-p', pmBuild,
    'CALL:spawn:{"agent":"planner","prompt":"CALL:mut:{}","persona":"software-team/dev"}');
  Check(GMutRuns = 0, 'a plan-pinned agent started as a developer still cannot mutate');
  Sys := LastSeen(ChildMark).System;
  PMode := Pos(BuildModeSection(pmPlan), Sys);
  Check(PMode > 0, 'and is told it is in plan mode');
  { a read-only turn: a build agent as a member is lowered to plan }
  Res := Turn(R, 'chat-p', pmPlan,
    'CALL:spawn:{"agent":"worker","prompt":"CALL:mut:{}","persona":"software-team/dev"}');
  Check(GMutRuns = 0, 'a persona does not lift a child above a read-only turn');

  { an unknown member refuses the spawn, listing what there is }
  Res := Turn(R, 'chat-p', pmBuild,
    'CALL:spawn:{"agent":"worker","prompt":"x","persona":"pirates/captain"}');
  Has(Res, 'no team member "pirates/captain"', 'an unknown persona is refused');
  Has(Res, 'software-team:', 'with the teams');
  Res := Turn(R, 'chat-p', pmBuild,
    'CALL:spawn_background:{"agent":"worker","prompt":"x","persona":"pirates/captain"}');
  Has(Res, 'spawn_background: no team member', 'by spawn_background too');

  { an agent whose entry names a persona starts as it without being asked }
  ResetSeen;
  Res := Turn(R, 'chat-p', pmBuild, 'CALL:spawn:{"agent":"tester","prompt":"check the lamp"}');
  Eq(Copy(LastSeen(ChildMark).System, 1, 40), Role, 'subagents[].persona applies');

  { discoverable without the roster in every prompt }
  Has(R.Spawn.Schema, '"persona"', 'spawn offers persona');
  Has(R.Spawn.Schema, 'spawn_list', 'and says where the list is');
  HasNot(R.Spawn.Description + R.Spawn.Schema, 'Test Engineer', 'without pasting the roster');
  Check(R.Reg.Find('spawn_background', T), 'spawn_background');
  Has(T.Schema, '"persona"', 'offers it too');
  Res := Turn(R, 'chat-p', pmBuild, 'CALL:spawn_list:{"personas":true}');
  Has(Res, 'software-team: foreman (Foreman)', 'spawn_list personas:true lists teams');
  Has(Res, 'qa (Test Engineer, fast)', 'members and tiers');
  Has(Res, 'executive-team:', 'every team');

  { config round trip }
  Spec := Default(TSubagentSpec);
  Spec.Name := 'reviewer';
  Spec.Persona := 'software-team/qa';
  Cfg2 := TConfig.Create;
  try
    SetLength(Cfg2.Subagents, 1);
    Cfg2.Subagents[0] := Spec;
    Body := Cfg2.ToJSON;
  finally
    Cfg2.Free;
  end;
  Has(Body, '"persona"', 'persona is written to config');
  Cfg2 := TConfig.Create;
  try
    Cfg2.FromJSON(Body);
    Check((Length(Cfg2.Subagents) = 1) and (Cfg2.Subagents[0].Persona = 'software-team/qa'),
          'and read back');
  finally
    Cfg2.Free;
  end;
  WriteLn('  ok: a subagent starts as a team member; the gates and the report instruction hold');
end;

begin
  GSeenLock := TCriticalSection.Create;
  GEntered := TEvent.Create(nil, True, False, '');
  GRelease := TEvent.Create(nil, True, False, '');
  GCfg := TConfig.Create;
  GCfg.FastModel := 'fast-fake';
  TestSavedAndNotAChat;
  TestRestart;
  TestSessionRead;
  TestSessionSearch;
  TestSpawnList;
  TestInterrupted;
  TestOwnerOnEveryLookup;
  TestDeletedChat;
  TestDeletedByAnotherProcess;
  TestEndIsSavedBeforeItShows;
  TestRestoreKeepsGate;
  TestQueuedMessages;
  TestPersona;
  TestRetention;
  WriteLn('subagent_sessions_tests: OK');
end.
