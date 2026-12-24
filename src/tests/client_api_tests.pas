program client_api_tests;
(*
  Exercises PasClaw.Client.Api against a LIVE gateway -- the shared client the
  FireMonkey desktop (desktop/) and Studio drive the gateway through. Point it
  at a running server:

    PASCLAW_TEST_GATEWAY=http://127.0.0.1:8088 build/client_api_tests

  Skips (exit 0) when that variable is unset, so `make test` on a machine with
  no gateway running stays green. The FMX client itself needs Delphi and is
  not compiled here; this covers the half of it that isn't UI.
*)
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF FPC}{$IFDEF UNIX}
  cthreads,   { Indy uses TThread; FPC/Linux needs the pthreads driver first }
  {$ENDIF}{$ENDIF}
  SysUtils, Classes, DateUtils, Sockets, PasClaw.JSON, PasClaw.Providers.HTTP, PasClaw.Client.Api;

var Failures: Integer = 0;

type
  { Cancels a client's requests from another thread after a delay, as
    closing the desktop does. }
  TCanceller = class(TThread)
  private
    FClient: TPasClawClient;
    FDelayMs: Integer;
  protected
    procedure Execute; override;
  public
    constructor Create(AClient: TPasClawClient; ADelayMs: Integer);
  end;

  { Catches OnTrace so the assertions can look at what was reported. A class
    because the callback is a method pointer. }
  TTracer = class
  public
    Count: Integer;
    LastOrigin, LastMethod, LastPath, LastNote: string;
    LastStatus, LastMillis: Integer;
    procedure Note(const Origin, Method, Path: string;
      Status, Millis: Integer; const ANote: string);
  end;

type
  { Hears an upload's progress, and cancels it once CancelAt bytes are out
    when CancelAt is set. }
  TUploadProbe = class
  public
    Calls: Integer;
    LastSent, LastTotal, CancelAt: Int64;
    procedure Note(Sent, Total: Int64; var Cancel: Boolean);
  end;

procedure TUploadProbe.Note(Sent, Total: Int64; var Cancel: Boolean);
begin
  Inc(Calls);
  LastSent := Sent;
  LastTotal := Total;
  if (CancelAt > 0) and (Sent >= CancelAt) then Cancel := True;
end;

procedure TTracer.Note(const Origin, Method, Path: string;
  Status, Millis: Integer; const ANote: string);
begin
  Inc(Count);
  LastOrigin := Origin;
  LastMethod := Method;
  LastPath   := Path;
  LastStatus := Status;
  LastMillis := Millis;
  LastNote   := ANote;
end;

type
  { Listens on the chat gateway's event feed. The gateway holds an "ask"
    only while some desktop listens, so the held-call test needs one. }
  TWatch = class(TThread)
  private
    FC: TPasClawClient;
  protected
    procedure Execute; override;
  public
    Hello: Boolean;
    AskLine: string;
    ClientId, CommandRaw, CommandTarget: string;
    constructor Create(AC: TPasClawClient);
    procedure OnEv(const Ev: TDesktopEvent; var Stop: Boolean);
  end;

  { One session turn, on its own thread: a held call blocks it. }
  TTurnThread = class(TThread)
  protected
    procedure Execute; override;
  public
    Client: TPasClawClient;
    Turn: TSessionTurn;
    Reply, Err: string;
  end;

constructor TWatch.Create(AC: TPasClawClient);
begin
  inherited Create(True);
  FC := AC;
  FreeOnTerminate := False;
end;

procedure TWatch.OnEv(const Ev: TDesktopEvent; var Stop: Boolean);
begin
  Stop := Terminated;
  if Ev.EvType = 'hello' then
  begin
    Hello := True;
    ClientId := Ev.Id;
  end;
  if Ev.EvType = 'desktop-command' then
  begin
    CommandTarget := Ev.Id;
    CommandRaw := Ev.Raw;
  end;
  if Ev.EvType = 'permission_request' then AskLine := Ev.Line;
end;

procedure TWatch.Execute;
begin
  FC.WatchEvents(OnEv);
end;

procedure TTurnThread.Execute;
begin
  Reply := Client.ChatTurn(Turn, nil, nil, Err);
end;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Inc(Failures);
end;

constructor TCanceller.Create(AClient: TPasClawClient; ADelayMs: Integer);
begin
  FClient := AClient;
  FDelayMs := ADelayMs;
  inherited Create(False);
end;

procedure TCanceller.Execute;
begin
  Sleep(FDelayMs);
  FClient.CancelAll;
end;

(* A port that takes connections and never answers: the kernel completes
   the handshake for a listening socket nobody accepts on, so a request
   connects and then waits on a reply that does not come. *)
function SilentListener(out Port: Word): TSocket;
var
  A: TInetSockAddr;
  L: TSockLen;
begin
  Result := fpSocket(AF_INET, SOCK_STREAM, 0);
  FillChar(A, SizeOf(A), 0);
  A.sin_family := AF_INET;
  A.sin_port := 0;
  A.sin_addr.s_addr := htonl($7F000001);
  fpBind(Result, @A, SizeOf(A));
  fpListen(Result, 4);
  L := SizeOf(A);
  fpGetSockName(Result, @A, @L);
  Port := ntohs(A.sin_port);
end;

{ JSON with the space between tokens taken out -- one writer puts it in,
  the other does not -- and the strings left exactly as they were. }
function JsonSquash(const S: string): string;
var
  I: Integer;
  InStr, Esc: Boolean;
begin
  Result := '';
  InStr := False;
  Esc := False;
  for I := 1 to Length(S) do
  begin
    if InStr then
    begin
      Result := Result + S[I];
      if Esc then Esc := False
      else if S[I] = '\' then Esc := True
      else if S[I] = '"' then InStr := False;
    end
    else if S[I] = '"' then
    begin
      InStr := True;
      Result := Result + S[I];
    end
    else if S[I] > ' ' then
      Result := Result + S[I];
  end;
end;

procedure ExpectTrue(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

procedure ExpectStr(const Got, Want, Msg: string);
begin
  if Got <> Want then
    Fail_(Msg + ' -- got "' + Got + '", want "' + Want + '"');
end;

procedure ExpectInt(Got, Want: Integer; const Msg: string);
begin
  if Got <> Want then
    Fail_(Msg + ' -- got ' + IntToStr(Got) + ', want ' + IntToStr(Want));
end;

{ The messages of the newest request the fake model saw (one JSON array per
  line of its log), and their system message. }
function LastModelRequest(const LogPath: string; out System_: string): string;
var
  L: TStringList;
  Arr: TJsonArray;
  First: TJsonObject;
begin
  Result := '';
  System_ := '';
  if not FileExists(LogPath) then Exit;
  L := TStringList.Create;
  try
    L.LoadFromFile(LogPath);
    if L.Count = 0 then Exit;
    Result := L[L.Count - 1];
  finally
    L.Free;
  end;
  Arr := TJsonArray.Parse(Result);
  if Arr = nil then Exit;
  try
    if Arr.Count = 0 then Exit;
    First := Arr.ItemObject(0);
    if First = nil then Exit;
    try
      if First.GetStr('role', '') = 'system' then
        System_ := First.GetStr('content', '');
    finally
      First.Free;
    end;
  finally
    Arr.Free;
  end;
end;

type
  { Hears a chat stream, and asks to stop once StopAfterTools tool events
    have come (0 never). }
  TStreamProbe = class
    Chunks, Empties, Tools, StopAfterTools: Integer;
    Seen: string;
    procedure Chunk(const Chunk: string; var Abort: Boolean);
    procedure Tool(const Kind, Name, Detail: string; IsErr: Boolean);
  end;

procedure TStreamProbe.Chunk(const Chunk: string; var Abort: Boolean);
begin
  if Chunk = '' then Inc(Empties) else Inc(Chunks);
  Abort := (StopAfterTools > 0) and (Tools >= StopAfterTools);
end;

procedure TStreamProbe.Tool(const Kind, Name, Detail: string; IsErr: Boolean);
begin
  Inc(Tools);
  Seen := Seen + Kind + ':' + Name + ' ';
end;

(* Stopping a turn that only runs tools. The stream asks the chunk callback
   at each tool line, not only when words of the reply come, so Stop does
   not have to wait for a reply that a turn of tool calls never writes. *)
procedure TestStreamStop;
const
  CallA = ': pasclaw-tool {"t":"call","name":"screen_do","args":"{}"}'#10#10;
  ResA  = ': pasclaw-tool {"t":"result","name":"screen_do","result":"Stopped"}'#10#10;
  CallB = ': pasclaw-tool {"t":"call","name":"list_dir","args":"{}"}'#10#10;
  ResB  = ': pasclaw-tool {"t":"result","name":"list_dir","result":"d a"}'#10#10;
  Words = 'data: {"choices":[{"delta":{"content":"done"}}]}'#10#10;
var
  P: TStreamProbe;
  Stopped: Boolean;
  Text: string;
begin
  P := TStreamProbe.Create;
  try
    Text := ChatStreamFeed(CallA + ResA + CallB + ResB + Words, P.Chunk, P.Tool, Stopped);
    ExpectTrue(not Stopped, 'a stream nobody stops runs to its end');
    ExpectStr(Text, 'done', 'with its words');
    ExpectInt(P.Tools, 4, 'and every tool event');
    ExpectInt(P.Empties, 4, 'the callback is asked once at each tool line');
    ExpectInt(P.Chunks, 1, 'and once for the words');
  finally
    P.Free;
  end;
  P := TStreamProbe.Create;
  try
    P.StopAfterTools := 2;
    Text := ChatStreamFeed(CallA + ResA + CallB + ResB + Words, P.Chunk, P.Tool, Stopped);
    ExpectTrue(Stopped, 'a stop asked for at a tool result lands there');
    ExpectStr(P.Seen, 'call:screen_do result:screen_do ',
      'nothing after it is heard, though it came in the same read');
    ExpectStr(Text, '', 'nor its words');
  finally
    P.Free;
  end;
  P := TStreamProbe.Create;
  try
    P.StopAfterTools := 1;
    ChatStreamFeed(': keepalive'#10#10, P.Chunk, P.Tool, Stopped);
    ExpectTrue(not Stopped, 'a keepalive asks too, and goes on when the answer is no');
    ExpectInt(P.Empties, 1, 'once');
    P.Tools := 1;
    ChatStreamFeed(': keepalive'#10#10 + Words, P.Chunk, P.Tool, Stopped);
    ExpectTrue(Stopped, 'and a stop lands at a keepalive, during a long tool call');
    ExpectInt(P.Chunks, 0, 'before any words');
  finally
    P.Free;
  end;
  P := TStreamProbe.Create;
  try
    P.StopAfterTools := 1;
    P.Tools := 1;                 { a stop already asked for when words come }
    P.Seen := '';
    ChatStreamFeed(Words + CallB + ResB, P.Chunk, P.Tool, Stopped);
    ExpectTrue(Stopped, 'a stop at the words of a reply');
    ExpectStr(P.Seen, '', 'hears no tool event that came in the same read');
  finally
    P.Free;
  end;
  Text := ChatStreamFeed(CallA + Words, nil, nil, Stopped);
  ExpectTrue((not Stopped) and (Text = 'done'), 'a caller with no callbacks still gets the text');
end;

(* Real turns against a gateway with a fake model (client_api_fake_model.py)
   and an "ask" rule on list_dir: what a session turn sends, what the
   gateway supplies, a call held for an answer through Needs you, and a
   steer that reaches the model in the middle of a turn. *)
procedure TestChatGateway(const Base, LogPath: string);
const
  MARK = 'HOUSE-RULE-MARKER: deliverables are apps';
var
  CC, CT, CW: TPasClawClient;
  W: TWatch;
  T: TTurnThread;
  Turn: TSessionTurn;
  Reply, Err, Req, Sys, Hist: string;
  N: TNeedsYou;
  I, Pending: Integer;
  Started: Boolean;
  Acts: TDesktopActions;
  Found, Paused: Boolean;
  SetupDone, SetupUsable: Boolean;
  Ag: TAgentRow;
  AM: TAgentMessageRow;
  TT: TTeamTemplateRow;
  TS: TTeamStatusRow;
  FI: TTeamFeedItem;
  Feed: TTeamFeed;
  Up: TTeamUpResult;
  Delivered, Stopping, Team, Proj: string;
begin
  CC := TPasClawClient.Create(Base);
  CT := TPasClawClient.Create(Base);
  CW := TPasClawClient.Create(Base);
  { a provider with a key: usable, so no client opens setup by itself }
  ExpectTrue(CC.Onboarding(SetupDone, SetupUsable) and SetupUsable,
             'the chat gateway''s provider can be used');
  W := TWatch.Create(CW);
  T := nil;
  Started := False;
  try
    { One turn of a conversation the gateway keeps. }
    Turn := Default(TSessionTurn);
    Turn.Session := 'desktop-client-api';
    Turn.Title := 'Desktop: client-api';
    Turn.Text := 'hello there';
    Turn.System := MARK;
    Reply := CC.ChatTurn(Turn, nil, nil, Err);
    { The model echoes the message, and the gateway stamps the time on it. }
    ExpectTrue(Pos('answer to hello there', Reply) = 1, 'a session turn is answered: ' +
               Reply + Err);
    Req := LastModelRequest(LogPath, Sys);
    ExpectTrue(Pos(MARK, Sys) > 0, 'the system field reaches the model');
    { Composed INTO the gateway's prompt, not in place of it: a system
      message would have been the whole prompt. }
    ExpectTrue(Pos(MARK, Sys) > 1, 'after the gateway''s own prompt, not instead of it');

    { The second sends only its own message; the gateway supplies the first. }
    Turn.Text := 'and again';
    Reply := CC.ChatTurn(Turn, nil, nil, Err);
    ExpectTrue(Pos('answer to and again', Reply) = 1, 'a second turn is answered: ' + Reply);
    Req := LastModelRequest(LogPath, Sys);
    ExpectTrue((Pos('hello there', Req) > 0) and (Pos('answer to hello there', Req) > 0),
               'and the model sees the turn before it, from the gateway''s store');
    Hist := CC.SessionHistory('desktop-client-api');
    ExpectTrue((Pos('hello there', Hist) > 0) and (Pos('answer to and again', Hist) > 0),
               'both turns are filed in the session');
    ExpectTrue(Pos(MARK, Hist) = 0, 'and the system field is not filed as a turn');

    { Not ASCII: what a reply is made of. }
    Turn.Text := 'accents please';
    Reply := CC.ChatTurn(Turn, nil, nil, Err);
    ExpectTrue(Pos('caf'#$C3#$A9' '#$E2#$80#$94' na'#$C3#$AF've, 5 '#$E2#$82#$AC, Reply) = 1,
               'accents, a dash and a euro sign arrive whole: ' + Reply + Err);

    { A call held for an answer, and a steer sent while it waits. }
    W.Start;
    Started := True;
    for I := 1 to 50 do
    begin
      if W.Hello then Break;
      Sleep(100);
    end;
    ExpectTrue(W.Hello, 'the event feed says hello');
    T := TTurnThread.Create(True);
    T.Client := CT;
    T.Turn := Turn;
    T.Turn.Session := 'desktop-client-api-held';
    T.Turn.Text := 'list the files';
    T.Start;
    N := Default(TNeedsYou);
    for I := 1 to 100 do
    begin
      N := CC.NeedsYou;
      if Length(N.Asks) > 0 then Break;
      Sleep(100);
    end;
    ExpectInt(Length(N.Asks), 1, 'the list_dir call is held for an answer');
    if Length(N.Asks) = 1 then
    begin
      ExpectStr(AskSummary(N.Asks[0].Tool, N.Asks[0].Resource, N.Asks[0].Args),
                'list_dir: .', 'and Needs you says what it would do');
      ExpectTrue(CC.Steer('desktop-client-api-held', 'also make it blue', Pending, Err),
                 'a steer for the running turn is taken: ' + Err);
      ExpectInt(Pending, 1, 'and queued');
      ExpectTrue(CC.AnswerAsk(N.Asks[0].Id, 'allow', Err),
                 'allowing the call lets the turn go on: ' + Err);
    end;
    T.WaitFor;
    { after the call's own narration line }
    ExpectTrue(Pos('answer to list the files', T.Reply) > 0,
               'the turn finishes once the call has run: ' + T.Reply + T.Err);
    Req := LastModelRequest(LogPath, Sys);
    ExpectTrue(Pos('also make it blue', Sys) > 0,
               'the steer reached the model in the middle of the turn');
    ExpectTrue(Pos('list_dir', W.AskLine) = 1,
               'the held call''s event named it: ' + W.AskLine);
    ExpectInt(NeedsYouCount(CC.NeedsYou), 0, 'and nothing waits any more');

    { The desktop tool: the gateway sends the command to every desktop and
      names one -- the only one listening here -- to run its effects. }
    Turn.Session := 'desktop-shell';
    Turn.Text := 'tile the windows';
    Reply := CC.ChatTurn(Turn, nil, nil, Err);
    for I := 1 to 30 do
    begin
      if W.CommandRaw <> '' then Break;
      Sleep(100);
    end;
    ExpectTrue(W.ClientId <> '', 'the hello names this reader');
    ExpectStr(W.CommandTarget, W.ClientId, 'a desktop command names this desktop to run it');
    Acts := ParseDesktopActions(W.CommandRaw);
    ExpectInt(Length(Acts), 2, 'with the actions the model asked for');
    if Length(Acts) = 2 then
    begin
      ExpectStr(Acts[0].Do_, 'tile', 'tile first');
      ExpectTrue((Acts[1].Key = 'app:notes') and (Acts[1].At = 'right') and
                 (Acts[1].Size = 'half'), 'then place, with its key, region and size');
    end;

    { ---- standing agents ---- }
    ExpectTrue(CC.CreateAgent('client-api-probe', 'answers questions', '', Err),
               'an agent is made: ' + Err);
    Found := False;
    for Ag in CC.Agents do
      if Ag.Name = 'client-api-probe' then Found := True;
    ExpectTrue(Found, 'and listed');
    ExpectTrue(CC.SendToAgent('client-api-probe', 'hello agent', Delivered, Err) and
               (Delivered <> ''), 'a message to it is taken: ' + Err);
    Found := False;
    for AM in CC.AgentMessages('client-api-probe') do
      if (AM.Text = 'hello agent') and (AM.From = 'operator') then Found := True;
    ExpectTrue(Found, 'and in its record, from the operator');
    ExpectTrue(CC.AgentsPaused(Paused) and not Paused, 'agents start unpaused');
    ExpectTrue(CC.PauseAgents(True, Stopping, Err), 'the brake goes on: ' + Err);
    ExpectTrue(CC.AgentsPaused(Paused) and Paused, 'and reads back');
    ExpectTrue(not CC.WakeAgent('client-api-probe', Err) and (Err <> ''),
               'a paused system wakes no one');
    ExpectTrue(CC.PauseAgents(False, Stopping, Err), 'and comes off: ' + Err);
    ExpectTrue(CC.SuperviseAgents(True, Stopping, I, Err), 'supervise answers a dry pass: ' + Err);
    ExpectTrue(CC.RetireAgent('client-api-probe', Err), 'an agent is retired: ' + Err);
    Found := False;
    for Ag in CC.Agents do
      if Ag.Name = 'client-api-probe' then Found := True;
    ExpectTrue(not Found, 'and gone from the roster');

    { ---- a team ---- }
    Found := False;
    for TT in CC.TeamTemplates do
      if TT.Name = 'software-team' then Found := True;
    ExpectTrue(Found, 'the software team is a template');
    ExpectTrue(CC.TeamUp('software-team', 'a tiny counter app', '', Up, Err),
               'a team goes up on a goal: ' + Err);
    Team := Up.Team;
    Proj := Up.Project;
    ExpectStr(Team, 'software-team', 'the team');
    ExpectTrue(Proj <> '', 'on a project it made for the goal');
    ExpectTrue(Up.Title <> '', 'with its title');
    ExpectTrue(Length(Up.Leads) > 0, 'and the lead the shell talks to next');
    Found := False;
    for TS in CC.TeamStatus do
      if (TS.Name = Team) and (TS.Project = Proj) and TS.Enabled then Found := True;
    ExpectTrue(Found, 'and is working on it');
    ExpectTrue(CC.TeamFeed(Team, 50, Feed, Err), 'its feed reads: ' + Err);
    ExpectStr(Feed.Project, Proj, 'the feed names its project');
    ExpectTrue(Length(Feed.Leads) > 0, 'and its lead');
    Found := False;
    for FI in Feed.Feed do
      if (FI.Kind = 'you') and (Pos('a tiny counter app', FI.Text) > 0) then Found := True;
    ExpectTrue(Found, 'the kickoff the lead was given is in it');
    ExpectTrue(CC.TeamDown(Team, Err), 'the team is parked: ' + Err);
    ExpectTrue(CC.TeamFeed(Team, 50, Feed, Err) and not Feed.Enabled, 'and reads parked');
    ExpectTrue(not CC.TeamFeed('no-such-team', 50, Feed, Err) and (Err <> ''),
               'a team that is not up has no feed');

    ExpectTrue(not CC.Steer('', 'x', Pending, Err) and (Err <> ''), 'a steer needs a session');
    ExpectTrue(not CC.Steer('desktop-client-api', '  ', Pending, Err) and (Err <> ''),
               'and some text');
  finally
    if Started then
    begin
      W.Terminate;
      CW.CancelEvents;
      W.WaitFor;
    end;
    W.Free;
    T.Free;
    CW.Free;
    CT.Free;
    CC.Free;
  end;
end;

var
  C: TPasClawClient;
  Base, Ver, Slug, TaskId, Val, Visible: string;
  Blocks: TUIBlocks;
  WS: TWorkspaceRows;
  PR: TProjectRows;
  TR: TTaskRows;
  P: TProjectRow;
  A: TAppRow;
  Iso: Boolean;
  VoiceMem: TMemoryStream;
  VoiceMime, VoiceErr, VoiceText, VoicePlain: string;
  VoiceSetup: Boolean;
  SndStyle, SndKind, SndSay: string;
  SndVolume, SndStatus: Integer;
  SndReply, SndAsk, SndFailed: Boolean;
  VoiceWav: AnsiString;
  SetupDone, SetupUsable: Boolean;
  Origin, TokenBase: string;
  C2: TPasClawClient;
  NY: TNeedsYou;
  Err: string;
  Ev: TDesktopEvent;
  ST: TSessionTurn;
  Bytes: TBytes;
  DA: TDesktopActions;
  Rects: TDeskRects;
  CurR, R: TDeskRect;
  I: Integer;
  Found: Boolean;
  Dir: TDirListing;
  Run: TRunRow;
  PageId: string;
  PG: TPageRows;
  Cur, Cnt: Integer;
  Sess: TSessionRows;
  PinA, PinB, PinC: string;
  Raw: TBytes;
  Total: Int64;
  Tracer: TTracer;
  Msgs: TChatMessages;
  Taken, Sibs: TClientStrings;
  TRs: TTaskRows;
  BJ: TBackgroundJobRow;
  BgHandles: TClientStrings;
  BgState: TBgWaitState;
  BgSync: TBgWaitSync;
  BgReason: string;
  TE: TTaskEdit;
  ARs: TActivityRows;
  ArchivedN: Integer;
  NewTask: string;
  TR1: TTaskRow;
  Skip: TClientStrings;
  Made: Integer;
  SuiteNote: string;
  Silent: TSocket;
  SilentPort: Word;
  Canceller: TCanceller;
  T0: TDateTime;
  UpFile, UpPath, UpPath2, UpData: string;
  UpProbe: TUploadProbe;
  UpStream: TFileStream;
begin
  { ---- UI block parsing: pure string work, so it runs with no gateway ---- }
  { The happy path: prose around a wizard block. }
  ParseUIBlocks(
    'Here is the plan.'#10#10 +
    '```pasclaw-ui'#10 +
    '{"ui":"wizard","title":"Plan","steps":[' +
    '{"title":"One","body":"first"},{"title":"Two","body":"second"}]}'#10 +
    '```'#10#10 +
    'Tell me if it is wrong.',
    Visible, Blocks);
  ExpectInt(Length(Blocks), 1, 'one block recognised');
  ExpectTrue(Blocks[0].Kind = ubWizard, 'recognised as a wizard');
  ExpectStr(Blocks[0].Title, 'Plan', 'title parsed');
  ExpectInt(Length(Blocks[0].Steps), 2, 'both steps parsed');
  ExpectStr(Blocks[0].Steps[1].Title, 'Two', 'step order preserved');
  ExpectTrue(Pos('Here is the plan', Visible) > 0, 'prose before survives');
  ExpectTrue(Pos('Tell me if it is wrong', Visible) > 0, 'prose after survives');
  ExpectTrue(Pos('pasclaw-ui', Visible) = 0, 'the block itself is removed');

  { A question with buttons. }
  ParseUIBlocks(
    '```pasclaw-ui'#10 +
    '{"ui":"ask","text":"IMAP or Gmail?","buttons":[' +
    '{"label":"IMAP","value":"IMAP"},{"label":"Gmail API","value":"Gmail API"}]}'#10 +
    '```',
    Visible, Blocks);
  ExpectInt(Length(Blocks), 1, 'ask block recognised');
  ExpectTrue(Blocks[0].Kind = ubAsk, 'kind is ask');
  ExpectInt(Length(Blocks[0].Buttons), 2, 'both buttons parsed');
  ExpectStr(Blocks[0].Buttons[1].Caption, 'Gmail API', 'button label parsed');
  ExpectStr(Blocks[0].Kind_, 'ask', 'icon kind defaults to ask');

  { ---- the fail-safe rules: an answer must never disappear ---- }
  { Malformed JSON stays visible rather than vanishing. }
  ParseUIBlocks('before'#10'```pasclaw-ui'#10'{not json'#10'```'#10'after',
                Visible, Blocks);
  ExpectInt(Length(Blocks), 0, 'malformed block is not rendered');
  ExpectTrue(Pos('not json', Visible) > 0, 'and is left in the visible text');
  ExpectTrue(Pos('before', Visible) > 0, 'with its surroundings intact');
  ExpectTrue(Pos('after', Visible) > 0, 'on both sides');

  { An unterminated fence must not swallow the rest of the reply. }
  ParseUIBlocks('keep me'#10'```pasclaw-ui'#10'{"ui":"wizard"}', Visible, Blocks);
  ExpectInt(Length(Blocks), 0, 'unterminated block is not rendered');
  ExpectTrue(Pos('keep me', Visible) > 0, 'and the reply before it survives');

  { An unknown ui type is not our business -- leave it alone. }
  ParseUIBlocks('```pasclaw-ui'#10'{"ui":"hologram"}'#10'```', Visible, Blocks);
  ExpectInt(Length(Blocks), 0, 'unknown ui type ignored');
  ExpectTrue(Pos('hologram', Visible) > 0, 'and left visible');

  { A wizard with no steps would render an empty window; refuse it. }
  ParseUIBlocks('```pasclaw-ui'#10'{"ui":"wizard","steps":[]}'#10'```', Visible, Blocks);
  ExpectInt(Length(Blocks), 0, 'a stepless wizard is refused');

  { A message with no buttons gets one, so it can be dismissed. }
  ParseUIBlocks('```pasclaw-ui'#10'{"ui":"message","text":"done"}'#10'```',
                Visible, Blocks);
  ExpectInt(Length(Blocks), 1, 'message recognised');
  ExpectInt(Length(Blocks[0].Buttons), 1, 'a dismiss button is supplied');

  { Plain prose is returned untouched -- the common case must cost nothing. }
  ParseUIBlocks('just an ordinary answer', Visible, Blocks);
  ExpectInt(Length(Blocks), 0, 'no blocks in plain prose');
  ExpectStr(Visible, 'just an ordinary answer', 'text returned verbatim');

  { Two blocks in one reply. }
  ParseUIBlocks(
    '```pasclaw-ui'#10'{"ui":"message","text":"a"}'#10'```'#10 +
    'middle'#10 +
    '```pasclaw-ui'#10'{"ui":"message","text":"b"}'#10'```',
    Visible, Blocks);
  ExpectInt(Length(Blocks), 2, 'both blocks recognised');
  ExpectTrue(Pos('middle', Visible) > 0, 'text between them survives');

  { ---- chat message decoding: also pure, also no gateway needed ---- }
  (* The bug this guards: a hand-rolled scanner that knew \n and \" but not
     \uXXXX turned every accented letter and dash in a reopened conversation
     into literal escape text. Model prose is full of both. *)
  Msgs := ParseChatMessages(
    '[{"role":"user","content":"caf\u00e9 \u2014 na\u00efve"},' +
    '{"role":"assistant","content":"line1\nline2 \"quoted\" back\\slash"}]');
  ExpectInt(Length(Msgs), 2, 'both messages decoded');
  ExpectStr(Msgs[0].Role, 'user', 'role decoded');
  ExpectTrue(Pos('\u', Msgs[0].Content) = 0,
             'no escape sequence survives into the text');
  ExpectTrue(Pos('caf', Msgs[0].Content) = 1, 'and the text starts as written');
  ExpectTrue(Pos(#10, Msgs[1].Content) > 0, 'a newline is a newline');
  ExpectTrue(Pos('"quoted"', Msgs[1].Content) > 0, 'quotes are unescaped');
  ExpectTrue(Pos('back\slash', Msgs[1].Content) > 0, 'and so are backslashes');

  { Malformed input yields nothing rather than raising: one odd session must
    not stop a window from opening. }
  ExpectInt(Length(ParseChatMessages('[{"role":')), 0, 'truncated array is empty');
  ExpectInt(Length(ParseChatMessages('')), 0, 'empty input is empty');
  ExpectInt(Length(ParseChatMessages('[]')), 0, 'empty array is empty');

  { Where an app window loads its page from: the web desktop's appURL. }
  ExpectTrue(AppsOriginOk('http://127.0.0.1:8081'), 'an apps origin');
  ExpectTrue(AppsOriginOk('https://apps.example.com'), 'an https apps origin');
  ExpectTrue(not AppsOriginOk('http://x/apps'), 'an origin with a path is not one');
  ExpectTrue(not AppsOriginOk('http://'), 'nor one with no host');
  ExpectTrue(not AppsOriginOk('javascript:x'), 'nor another scheme');
  ExpectTrue(not AppsOriginOk(''), 'nor nothing');
  ExpectStr(AppPageURL('http://127.0.0.1:18790/', '', 'mail', '/apps/mail/'),
    'http://127.0.0.1:18790/apps/mail/', 'on the gateway, its slash once');
  ExpectStr(AppPageURL('http://g', 'http://a:8081', 'mail',
    '/apps/mail/~0123456789abcdef0123456789abcdef/'),
    'http://a:8081/apps/mail/~0123456789abcdef0123456789abcdef/',
    'a keyed url, on the apps origin');
  ExpectStr(AppPageURL('http://g', '', 'mail', 'http://evil/'), 'http://g/apps/mail/',
    'a manifest url elsewhere is ignored');
  ExpectStr(AppPageURL('http://g', '', 'mail', '/apps/mail/~XYZ/'), 'http://g/apps/mail/',
    'a malformed key is ignored');
  ExpectStr(AppPageURL('http://g', '', 'mail', '/apps/mail/~0123456789ABCDEF0123456789abcdef/'),
    'http://g/apps/mail/', 'a key in capitals is ignored');
  ExpectStr(AppPageURL('http://g', '', 'mail', '/apps/mail/index.html'), 'http://g/apps/mail/',
    'more than the app''s root is ignored');
  ExpectStr(AppPageURL('http://g', '', 'mail', '/apps/m~x/'), 'http://g/apps/mail/',
    'a ~ in the name is ignored');
  ExpectStr(AppPageURL('http://g', 'http://a/x', 'mail', ''), 'http://g/apps/mail/',
    'a malformed apps origin falls back to the gateway');
  ExpectStr(AppReloadURL('http://g/apps/mail/', 42), 'http://g/apps/mail/?t=42',
    'a fresh address for a reload');
  ExpectStr(AppReloadURL('http://g/apps/mail/?x=1', 42), 'http://g/apps/mail/?x=1&t=42',
    'one that already has a query');

  { ---- needs you, decoded ---- }
  NY := ParseNeedsYou(
    '{"decisions":[{"id":"D0003","kind":"rule","asked_by":"lead",' +
    '"question":"Hold submits to this check?","choices":["approve","decline"],' +
    '"project":"mail","task":"T0002","payload":{"script":"make test"}}],' +
    '"reviews":[{"id":"T0004","project":"notes","title":"Search box",' +
    '"submitted_by":"builder","evidence":"ran it","criteria":"finds a note",' +
    '"status":"review"}]}',
    '{"pending":[{"id":"ask-0A1B2C-1","session":"s1","tool":"write_file",' +
    '"resource":"notes.md","args":"{}","reason":"write rules ask"}]}');
  ExpectInt(NeedsYouCount(NY), 3, 'one of each needs you');
  if Length(NY.Decisions) = 1 then
  begin
    ExpectStr(NY.Decisions[0].Id, 'D0003', 'the decision''s id');
    ExpectStr(NY.Decisions[0].AskedBy, 'lead', 'who asked');
    ExpectInt(Length(NY.Decisions[0].Choices), 2, 'its choices');
    if Length(NY.Decisions[0].Choices) = 2 then
      ExpectStr(NY.Decisions[0].Choices[1], 'decline', 'as written');
    ExpectStr(NY.Decisions[0].Script, 'make test', 'a proposed rule''s check');
    ExpectStr(NY.Decisions[0].Task, 'T0002', 'the task it holds up');
  end;
  if Length(NY.Reviews) = 1 then
  begin
    ExpectStr(NY.Reviews[0].Project, 'notes', 'the review''s project');
    ExpectStr(NY.Reviews[0].Evidence, 'ran it', 'its evidence');
    ExpectStr(NY.Reviews[0].Criteria, 'finds a note', 'its criteria');
  end;
  if Length(NY.Asks) = 1 then
  begin
    ExpectStr(NY.Asks[0].Id, 'ask-0A1B2C-1', 'the ask''s id');
    ExpectStr(NY.Asks[0].Reason, 'write rules ask', 'why it is held');
  end;
  ExpectInt(NeedsYouCount(ParseNeedsYou('', 'not json')), 0,
    'bodies that are empty or not JSON need nothing');
  ExpectStr(AskSummary('write_file', 'notes.md', '{"path":"notes.md"}'),
    'write_file: notes.md', 'a held call with a resource names it');
  ExpectStr(AskSummary('task', '', '{"action":"create","title":"Add a search box"}'),
    'task: create, title Add a search box', 'one without is told by its arguments');
  ExpectStr(AskSummary('desktop', '',
    '{"actions":[{"do":"team_up","brief":"a notes app"},{"do":"tile"}]}'),
    'desktop: team_up a notes app, tile', 'and by the actions it would take');
  ExpectStr(AskSummary('agent', '', '{"text":"' + StringOfChar('x', 100) + '"}'),
    'agent: text ' + StringOfChar('x', 80), 'a long argument is cut');
  ExpectStr(AskSummary('agent', '', '{"text":"' + StringOfChar('x', 79) + #$C3#$A9 + '"}'),
    'agent: text ' + StringOfChar('x', 79), 'never in the middle of a character');
  ExpectStr(AskSummary('task', '', '{"action":'), 'task: (no details)',
    'arguments cut off mid-JSON say so');
  ExpectTrue(ParseDesktopEvent('{"type":"permission_request","ask":{"id":"ask-01-2",' +
    '"tool":"write_file","resource":"notes.md","args":"{}"}}', Ev),
    'a held call''s event decodes');
  ExpectStr(Ev.Id, 'ask-01-2', 'with the ask''s id');
  ExpectStr(Ev.Line, 'write_file: notes.md', 'and what the call would do');
  ExpectTrue(ParseDesktopEvent('{"type":"decision","id":"D0004","status":"open"}', Ev) and
    (Ev.Id = 'D0004') and (Ev.Status = 'open'), 'a decision''s event decodes');
  ExpectTrue(ParseDesktopEvent('{"type":"app","project":"mail","state":"exited"}', Ev) and
    (Ev.Status = 'exited'), 'an app event''s state is its status');
  ExpectTrue(not ParseDesktopEvent('not json', Ev), 'a payload that is not JSON is skipped');
  ExpectTrue(ParseDesktopEvent('{"type":"background_wait","session":"s-1","handle":"sh-1",' +
    '"kind":"shell","agent":"execute_code","waiting":true,"can_kill":false}', Ev) and
    (Ev.EvType = 'background_wait') and (Ev.Id = 'sh-1') and (Ev.Session = 's-1') and
    (Ev.Status = 'shell') and (Ev.Line = 'execute_code') and Ev.Waiting,
    'background_wait: the chat, the job, what it is, and that the turn waits on it');
  ExpectTrue(ParseDesktopEvent('{"type":"background_wait","session":"s-1","handle":"sh-1",' +
    '"kind":"shell","waiting":false}', Ev) and not Ev.Waiting, 'and when it stops waiting');
  ExpectTrue(ParseDesktopEvent('{"type":"agent","name":"lead"}', Ev) and (Ev.Id = 'lead'),
    'an agent event names the agent');
  ExpectTrue(ParseDesktopEvent('{"type":"agent-activity","name":"dev","tool":"write_file",' +
    '"detail":"app/index.html"}', Ev) and (Ev.Id = 'dev') and
    (Ev.Line = 'write_file(app/index.html)'), 'and its activity says what it is doing');

  { ---- background work: a subagent sent away, and the chat carrying on ---- }
  ExpectTrue(ParseBackgroundJob('{"handle":"bg-1a2b3c","kind":"subagent","agent":"researcher",' +
    '"state":"running","finished_at":null,"session":"desktop-shop","delivered":false,' +
    '"foreground":true,"can_detach":true}', BJ), 'a running job decodes');
  ExpectTrue((BJ.Handle = 'bg-1a2b3c') and (BJ.Agent = 'researcher') and
             (BJ.Session = 'desktop-shop') and BJ.Foreground and not BJ.Finished and
             not BJ.Delivered, 'its handle, agent, chat, and that its turn waits on it');
  ExpectTrue(ParseBackgroundJob('{"handle":"bg-1a2b3c","state":"done","finished_at":1796330000,' +
    '"delivered":true,"foreground":false}', BJ) and BJ.Finished and BJ.Delivered and
    not BJ.Foreground, 'a finished job, its result delivered');
  ExpectTrue(not ParseBackgroundJob('{"error":"no background job with handle bg-x"}', BJ),
    'an error body is not a job');
  ExpectTrue(ParseDesktopEvent('{"type":"background_done","session":"desktop-shop",' +
    '"handle":"bg-1a2b3c","kind":"subagent","summary":"done: researcher"}', Ev) and
    (Ev.Id = 'bg-1a2b3c') and (Ev.Session = 'desktop-shop') and (Ev.Line = 'done: researcher'),
    'a background_done event names the job and its chat');
  ExpectStr(BackgroundCarryOnText(['researcher', ''], ['bg-1a2b3c', 'bg-4d5e6f']),
    '[Background] researcher (bg-1a2b3c), subagent (bg-4d5e6f) finished. Its result is with you now; carry on.',
    'the chat carries on in the web UI''s words');

  { ---- the board: tasks, edits, history ---- }
  TRs := ParseTasks('{"tasks":[{"id":"T0002","title":"Ship","status":"review",' +
    '"assignee":"dev","criteria":"it runs","waits_on":["T0001"],"waiting_on":[],' +
    '"submitted_by":"dev","submitted_at":"2026-12-01T10:00:00Z","evidence":"ran it",' +
    '"submitted_job":"J0003","verdict":"","finding_cause":"crash","jobs":2},' +
    '{"id":"T0003","title":"Docs","status":"todo","waits_on":["T0001","T0002"],' +
    '"waiting_on":["T0002"]}]}', 'shop');
  ExpectInt(Length(TRs), 2, 'two tasks');
  ExpectTrue((TRs[0].Assignee = 'dev') and (TRs[0].Criteria = 'it runs') and
             (TRs[0].Evidence = 'ran it') and (TRs[0].SubmittedJob = 'J0003') and
             (TRs[0].FindingCause = 'crash') and (TRs[0].Project = 'shop') and
             (TRs[0].Jobs = 2), 'a task''s owner, checks, submission and finding');
  ExpectTrue((Length(TRs[1].WaitsOn) = 2) and (Length(TRs[1].WaitingOn) = 1) and
             (TRs[1].WaitingOn[0] = 'T0002'), 'what it waits on, and what is not done');
  ExpectStr(TaskLine(TRs[0]), 'T0002  [review]  Ship  @dev  (finding: crash)  -- waiting for a verdict',
    'a task in review says so');
  ExpectStr(TaskLine(TRs[1]), 'T0003  [todo]  Docs  -- waits on T0002',
    'a todo task says what it waits on');
  ExpectInt(Length(ParseTasks('not json', 'x')), 0, 'a body that is not JSON is no tasks');

  { a new task: every field, the owner only when there is one }
  SetLength(Sibs, 1);
  Sibs[0] := 'T0001';
  TE := TaskEditFrom(Default(TTaskRow), True, ' Write docs ', 'the brief', '', ' a'#10'b ', Sibs);
  ExpectStr(JsonSquash(TaskEditJSON(TE)),
    '{"title":"Write docs","notes":"the brief","criteria":"a\nb","waits_on":["T0001"]}',
    'a new task sends its fields, and no owner when there is none');
  { an edit: only what changed }
  TE := TaskEditFrom(TRs[0], False, 'Ship', '', 'dev', 'it runs', TRs[0].WaitsOn);
  ExpectTrue(TaskEditIsEmpty(TE), 'nothing changed is nothing to send');
  TE := TaskEditFrom(TRs[0], False, 'Ship it', '', '', 'it runs', TRs[0].WaitsOn);
  ExpectStr(JsonSquash(TaskEditJSON(TE)), '{"title":"Ship it","assignee":""}',
    'a changed title, and an owner taken off, and nothing else');
  SetLength(Sibs, 2);
  Sibs[0] := 'T0002';
  Sibs[1] := 'T0001';
  TE := TaskEditFrom(TRs[1], False, 'Docs', '', '', '', Sibs);
  ExpectTrue(not TE.SetWaitsOn, 'waits-on is a set: the same ids in another order is no change');

  ARs := ParseActivity('{"events":[{"at":"2026-12-01T10:00:00Z","by":"operator","event":"create","task":"T0001"},' +
    '{"at":"2026-12-01T10:01:00Z","by":"lead","event":"assign","task":"T0001","to":"dev"},' +
    '{"at":"2026-12-01T10:02:00Z","by":"dev","event":"status","task":"T0001","from":"todo","to":"active"},' +
    '{"at":"2026-12-01T10:03:00Z","by":"operator","event":"reject","task":"T0001","reason":"no tests"}]}');
  ExpectInt(Length(ARs), 4, 'four lines of history');
  ExpectStr(ARs[0].At, '2026-12-01 10:00:00', 'a time a person reads');
  ExpectStr(ARs[1].Detail, '-> dev', 'an assignment says to whom');
  ExpectStr(ARs[2].Detail, 'todo -> active', 'a move says from and to');
  ExpectStr(ARs[3].Detail, 'no tests', 'a reject says why');

  { ---- an app with unsaved work ---- }
  ExpectTrue(ParseDesktopEvent('{"seq":3,"type":"app-dirty","project":"notes","dirty":true}', Ev) and
             (Ev.EvType = 'app-dirty') and (Ev.Project = 'notes') and (Ev.Status = 'dirty'),
             'app-dirty reads as dirty');
  ExpectTrue(ParseDesktopEvent('{"type":"app-dirty","project":"notes","dirty":false}', Ev) and
             (Ev.Status = 'clean'), 'and as clean');

  { ---- a stalled app-page probe is cancelled with the rest ----
    Closing the desktop calls CancelAll and then waits only so long; a
    probe it cannot reach runs on into a freed client. }
  Silent := SilentListener(SilentPort);
  C2 := TPasClawClient.Create('http://127.0.0.1:' + IntToStr(SilentPort));
  try
    Canceller := TCanceller.Create(C2, 300);
    T0 := Now;
    C2.AppPageNeedsToken('http://127.0.0.1:' + IntToStr(SilentPort) + '/apps/x/');
    ExpectTrue(MilliSecondsBetween(Now, T0) < 5000,
      'CancelAll cuts a stalled probe (' + IntToStr(MilliSecondsBetween(Now, T0)) + ' ms)');
    Canceller.WaitFor;
    Canceller.Free;
  finally
    C2.Free;
    CloseSocket(Silent);
  end;

  { ---- naming a new project (the shell's Plan and Build) ---- }
  { the server's GoalToTitle cases (teams_tests), capitalised as the web
    desktop names things }
  ExpectStr(DeriveProjectTitle('build me a stopwatch'), 'Stopwatch', 'the framing goes');
  ExpectStr(DeriveProjectTitle('an expense tracker'), 'Expense tracker',
    'an is an article, not a and a stray n');
  ExpectStr(DeriveProjectTitle('build a Node.js dashboard'), 'Node.js dashboard',
    'a dot inside a word is not a sentence end');
  ExpectStr(DeriveProjectTitle(''), '', 'nothing is nothing');
  ExpectStr(DeriveProjectTitle('Please can you create me a todo list. With tags!'),
    'Todo list', 'first clause, all of the framing');
  ExpectStr(DeriveProjectTitle('I want an invoice tracker'), 'Invoice tracker', 'I want');
  ExpectStr(DeriveProjectTitle('countdown timer app with a big red button and sounds'),
    'Countdown timer app', 'cut where the qualification starts');
  ExpectStr(DeriveProjectTitle('Book compare'#10'enter four URLs'), 'Book compare',
    'a line break ends the clause');
  ExpectStr(DeriveProjectTitle('makeup tracker'), 'Makeup tracker',
    'a verb only as a whole word');
  ExpectStr(DeriveProjectTitle('a'), 'A', 'all framing falls back to the text');
  ExpectTrue(Length(DeriveProjectTitle(StringOfChar('x', 70) + ' tracker')) <= 48,
    'one enormous token is still bounded');
  ExpectTrue(Length(DeriveProjectTitle('build a really quite extraordinarily ' +
    'comprehensive personal finance dashboard')) <= 48, 'long input is bounded');
  ExpectStr(TellTeamLabel('Shop', 'shop'), 'Tell the Shop team', 'a team, named');
  ExpectStr(TellTeamLabel('Software Team', 'software-team'), 'Tell the Software Team',
    'not Team team');
  ExpectStr(TellTeamLabel('', 'software-team'), 'Tell the software-team', 'its name, said once');
  ExpectStr(TellTeamLabel('Steam', 'steam'), 'Tell the Steam team', 'team as a word only');
  ExpectStr(ProjectSlugFor('My  App!! 2'), 'my-app-2', 'the store''s slug');
  ExpectStr(ProjectSlugFor('--Hi--'), 'hi', 'no leading or trailing dash');
  ExpectStr(ProjectSlugFor(StringOfChar('a', 63) + ' b'), StringOfChar('a', 63),
    'cut at 64, then trimmed');
  SetLength(Taken, 0);
  ExpectStr(FreeProjectName('Calendar', Taken, Slug, Sibs), 'Calendar', 'a free title is kept');
  ExpectStr(Slug, 'calendar', 'and its slug reserved');
  ExpectInt(Length(Sibs), 0, 'with nothing stepped over');
  SetLength(Taken, 2);
  Taken[0] := 'calendar';
  Taken[1] := 'calendar-2';
  ExpectStr(FreeProjectName('Calendar', Taken, Slug, Sibs), 'Calendar 3',
    'a taken one steps to the next number');
  ExpectStr(Slug, 'calendar-3', 'the slug that is free');
  ExpectTrue((Length(Sibs) = 2) and (Sibs[0] = 'calendar') and (Sibs[1] = 'calendar-2'),
    'and names the two it stepped over');
  ExpectStr(FreeProjectName('  ', Taken, Slug, Sibs), 'App', 'no title is App');

  { ---- opening from a link ---- }
  ExpectStr(OpenLinkTarget('http://127.0.0.1:8088/desktop?open=notes'), 'notes',
    'the web desktop''s link');
  ExpectStr(OpenLinkTarget('/desktop?x=1&open=mail#top'), 'mail', 'among other parameters');
  ExpectStr(OpenLinkTarget('--open=my%20app'), 'my app', 'a flag, decoded');
  ExpectStr(OpenLinkTarget('--open=a+b'), 'a b', 'plus is a space');
  ExpectStr(OpenLinkTarget('notes'), 'notes', 'a bare name, as after --open');
  ExpectStr(OpenLinkTarget('--verbose'), '', 'another flag is not a project');
  ExpectStr(OpenLinkTarget('/desktop?reopen=x'), '', 'nor a parameter that ends in open');
  ExpectStr(OpenLinkTarget(''), '', 'nothing is nothing');

  { ---- desktop commands ---- }
  DA := ParseDesktopActions('{"type":"desktop-command","target":"d1","actions":[' +
    '{"do":"place","key":"app:mail","at":"Top-Right","size":"quarter"},' +
    '{"do":"place","key":"log","x":10,"y":"20","w":300,"h":200},{"do":"tile"},7]}');
  ExpectInt(Length(DA), 3, 'a command''s actions, skipping one that is not an object');
  if Length(DA) = 3 then
  begin
    ExpectTrue((DA[0].Key = 'app:mail') and (DA[0].At = 'top-right') and
               (DA[0].Size = 'quarter'), 'a region and size, lower-cased');
    ExpectTrue(DA[1].HasX and DA[1].HasY and (DA[1].Y = 20) and (DA[1].W = 300),
               'pixels, as numbers or as strings');
    ExpectTrue(not DA[2].HasX, 'and none when none were given');
  end;
  ExpectTrue(ParseDesktopEvent('{"type":"hello","client":"d7"}', Ev) and (Ev.Id = 'd7'),
    'the hello names this reader');
  ExpectTrue(ParseDesktopEvent('{"type":"desktop-command","target":"d7","actions":[]}', Ev) and
    (Ev.Id = 'd7'), 'a command names the desktop that runs its effects');
  ExpectTrue(DesktopActionHasEffects('build_app') and DesktopActionHasEffects('open_page') and
    not DesktopActionHasEffects('tile') and not DesktopActionHasEffects('place'),
    'only what outlives the screen has effects');
  Rects := TileRects(5, 1000, 600);
  ExpectInt(Length(Rects), 5, 'five windows tiled');
  if Length(Rects) = 5 then
  begin
    { 3 columns, 2 rows }
    ExpectTrue((Rects[0].X = 0) and (Rects[0].W = 329) and (Rects[0].H = 296),
               'in a grid of three columns and two rows');
    ExpectTrue((Rects[4].X = 333) and (Rects[4].Y = 300), 'the fifth in the second row');
  end;
  Rects := CascadeRects(30, 1000, 600);
  ExpectTrue((Rects[0].X = 24) and (Rects[0].W = 620) and (Rects[0].H = 408), 'a cascade starts top left');
  ExpectTrue((Rects[29].X = 1000 - 620 - 8) and (Rects[29].Y = 600 - 408 - 8),
             'and never steps off the stage');
  CurR.X := 50; CurR.Y := 60; CurR.W := 400; CurR.H := 300;
  DA := ParseDesktopActions('{"actions":[{"do":"place","at":"left","size":"half"},' +
    '{"do":"place","at":"top-right","size":"half"},{"do":"place","at":"center"},' +
    '{"do":"place","x":5000,"y":-40},{"do":"place","w":50,"h":20}]}');
  R := PlaceRect(CurR, 1000, 600, DA[0]);
  ExpectTrue((R.X = 0) and (R.Y = 0) and (R.W = 500) and (R.H = 600),
             'left half: half the width, full height');
  R := PlaceRect(CurR, 1000, 600, DA[1]);
  ExpectTrue((R.X = 500) and (R.Y = 0) and (R.W = 500) and (R.H = 300),
             'a corner half: half of both');
  R := PlaceRect(CurR, 1000, 600, DA[2]);
  ExpectTrue((R.X = 300) and (R.Y = 150) and (R.W = 400), 'center keeps the size');
  R := PlaceRect(CurR, 1000, 600, DA[3]);
  ExpectTrue((R.X = 600) and (R.Y = 0), 'pixels off the stage are pulled back');
  R := PlaceRect(CurR, 1000, 600, DA[4]);
  ExpectTrue((R.W = 200) and (R.H = 110), 'and a window is never smaller than 200 x 110');

  { ---- a character split across two reads of a stream ---- }
  SetLength(Bytes, 5);
  Bytes[0] := Ord('a'); Bytes[1] := $C3; Bytes[2] := $A9;      { a, é }
  Bytes[3] := $E2; Bytes[4] := $8F;                            { ⏺, cut }
  ExpectInt(UTF8WholeLength(Bytes, 5), 3, 'a character cut off at the end is held back');
  ExpectInt(UTF8WholeLength(Bytes, 3), 3, 'whole characters are not');
  ExpectInt(UTF8WholeLength(Bytes, 2), 1, 'nor half of a two-byte one');
  ExpectInt(UTF8WholeLength(Bytes, 1), 1, 'ASCII is always whole');
  ExpectInt(UTF8WholeLength(Bytes, 0), 0, 'nothing is nothing');

  { ---- a session turn's body ---- }
  ST := Default(TSessionTurn);
  ST.Session := 'desktop-mail';
  ST.Title := 'Desktop: mail';
  ST.Text := 'add a search box';
  ST.System := 'build apps';
  ST.Mode := 'plan';
  Val := SessionTurnBody(ST);
  ExpectTrue(Pos('"session_context"', Val) > 0, 'a session turn asks for the stored context');
  ExpectTrue(Pos('add a search box', Val) > 0, 'with the new message');
  ExpectTrue(Pos('"system"', Val) > 0, 'its rules in the system field');
  ExpectTrue(Pos('"role":"system"', StringReplace(Val, ' ', '', [rfReplaceAll])) = 0,
    'and not as a system message');
  ExpectTrue((Pos('Desktop: mail', Val) > 0) and (Pos('"plan"', Val) > 0),
    'and its title and mode');
  ExpectTrue(Pos('desktop-mail', Val) = 0, 'the session goes in the header, not the body');

  Base := GetEnvironmentVariable('PASCLAW_TEST_GATEWAY');
  if Trim(Base) = '' then
  begin
    WriteLn('client_api_tests: UI parsing OK; live half skipped ' +
            '(set PASCLAW_TEST_GATEWAY to run it)');
    if Failures > 0 then Halt(1);
    Halt(0);
  end;

  C := TPasClawClient.Create(Base);
  try
    ExpectTrue(C.Ping(Ver), 'gateway reachable at ' + Base);

    WS := C.Workspaces;
    ExpectTrue(Length(WS) >= 1, 'at least one workspace');
    Found := False;
    for I := 0 to High(WS) do
      if WS[I].Active then Found := True;
    ExpectTrue(Found, 'one workspace is active');

    Slug := C.CreateProject('Client Api Test');
    ExpectTrue(Slug = 'client-api-test', 'project created with the expected slug');
    ExpectStr(C.CreateProject('Client Api Test', 'client-api-test-2'), 'client-api-test-2',
      'a create with the name a free-name search reserved');
    ExpectStr(C.CreateProject('Client Api Test'), 'client-api-test',
      'and one without it hands back the project already there');

    PR := C.Projects;
    Found := False;
    for I := 0 to High(PR) do
      if PR[I].Name = Slug then Found := True;
    ExpectTrue(Found, 'project appears in the list');

    ExpectTrue(C.Project(Slug, P), 'project loads individually');
    ExpectTrue(P.Title = 'Client Api Test', 'title round-trips');

    TaskId := C.CreateTask(Slug, 'Do the thing');
    ExpectTrue(TaskId = 'T0001', 'task created');
    TR := C.Tasks(Slug);
    ExpectTrue((Length(TR) = 1) and (TR[0].Title = 'Do the thing'), 'task listed');
    ExpectTrue(C.UpdateTaskStatus(Slug, TaskId, 'active'), 'task status updated');
    TR := C.Tasks(Slug);
    ExpectTrue((Length(TR) = 1) and (TR[0].Status = 'active'), 'status persisted');

    { ---- the board: archive ---- }
    ExpectTrue(C.ArchiveProject('client-api-test-2', True, Err), 'a project is archived: ' + Err);
    PR := C.Projects(False, ArchivedN);
    Found := False;
    for I := 0 to High(PR) do
      if PR[I].Name = 'client-api-test-2' then Found := True;
    ExpectTrue(not Found, 'and leaves the list');
    ExpectInt(ArchivedN, 1, 'which counts it as archived');
    PR := C.Projects(True, ArchivedN);
    Found := False;
    for I := 0 to High(PR) do
      if (PR[I].Name = 'client-api-test-2') and PR[I].Archived then Found := True;
    ExpectTrue(Found, 'the archive shows it, marked');
    ExpectTrue(C.ArchiveProject('client-api-test-2', False, Err), 'and it comes back: ' + Err);
    PR := C.Projects(False, ArchivedN);
    ExpectInt(ArchivedN, 0, 'none archived after');
    ExpectTrue(not C.ArchiveProject('no-such-project', True, Err) and (Err <> ''),
               'a missing project is said: ' + Err);

    { ---- the board: a task with checks and a prerequisite, then an edit ---- }
    SetLength(Sibs, 1);
    Sibs[0] := TaskId;
    TE := TaskEditFrom(Default(TTaskRow), True, 'Write the docs', 'the brief',
                       '', 'a page per route', Sibs);
    NewTask := C.SaveTask(Slug, '', TE, Err);
    ExpectStr(NewTask, 'T0002', 'a task is created with its checks: ' + Err);
    ExpectTrue(C.Task(Slug, NewTask, TR1), 'and reads back');
    ExpectTrue((TR1.Criteria = 'a page per route') and (TR1.Notes = 'the brief') and
               (Length(TR1.WaitsOn) = 1) and (TR1.WaitsOn[0] = TaskId),
               'with its checks, brief and prerequisite');
    ExpectTrue((Length(TR1.WaitingOn) = 1), 'which is not done yet');
    TE := TaskEditFrom(TR1, False, 'Write the API docs', 'the brief', '',
                       'a page per route', TR1.WaitsOn);
    ExpectStr(C.SaveTask(Slug, NewTask, TE, Err), NewTask, 'an edit saves: ' + Err);
    ExpectTrue(C.Task(Slug, NewTask, TR1) and (TR1.Title = 'Write the API docs') and
               (TR1.Criteria = 'a page per route'), 'only the title changed');
    SetLength(Sibs, 1);
    Sibs[0] := NewTask;
    TE := TaskEditFrom(TR1, False, TR1.Title, TR1.Notes, '', TR1.Criteria, Sibs);
    ExpectTrue((C.SaveTask(Slug, NewTask, TE, Err) = '') and (Err <> ''),
               'a task cannot wait on itself: ' + Err);
    ARs := C.TaskActivity(Slug, 'T0002', 20);
    ExpectTrue(Length(ARs) >= 2, 'the task has a history (' + IntToStr(Length(ARs)) + ')');
    Found := False;
    for I := 0 to High(ARs) do
      if (ARs[I].Task = 'T0002') and (ARs[I].By = 'operator') then Found := True;
    ExpectTrue(Found, 'recorded as the operator''s');

    ExpectTrue(C.App(Slug, A), 'app manifest reads');
    ExpectTrue(not A.Exists, 'a fresh project has no app');

    ExpectTrue(C.StateSet(Slug, 'k', 'hello'), 'state set');
    ExpectTrue(C.StateGet(Slug, 'k', Val) and (Val = 'hello'), 'state round-trips');
    ExpectTrue(not C.StateGet(Slug, 'nope', Val), 'unset key reports missing');

    ExpectTrue(C.AppURL(Slug) = Base + '/apps/' + Slug + '/', 'app URL composed');
    { setup: a fresh gateway with no provider -- never set up, nothing to
      call -- is the one a client opens setup on by itself }
    ExpectTrue(C.Onboarding(SetupDone, SetupUsable), 'the setup state reads');
    ExpectTrue(not SetupDone and not SetupUsable,
               'a fresh gateway: setup never done, no provider it can use');
    { voice, on a gateway with neither set up: both calls come back False
      with the gateway's own reason, which is what the buttons show }
    if GetEnvironmentVariable('REPLICATE_API_TOKEN') = '' then
    begin
      VoiceMem := TMemoryStream.Create;
      try
        { nothing set up: Automatic speaks with the Darian voice built in }
        ExpectTrue(C.Speak('Hello.', '', VoiceMem, VoiceMime, VoiceErr) and (VoiceMime = 'audio/wav') and
                   (VoiceMem.Size > 44), 'Speak with nothing set up uses the built-in voice: ' + VoiceErr);
        { Replicate chosen, with no key: no voice engine }
        PostJSON(Base + '/v1/tts/config', '{"engine":"replicate"}', [], 10);
        VoiceMem.Clear;
        ExpectTrue(not C.Speak('Hello.', '', VoiceMem, VoiceMime, VoiceErr) and
                   (Pos('Replicate API key', VoiceErr) > 0) and (VoiceMem.Size = 0),
                   'Speak with no voice engine gives the reason: ' + VoiceErr);
        { and they say it is setup that is missing, with the reply as it
          would have been spoken, for a client with a voice of its own }
        VoiceMem.Clear;
        ExpectTrue(not C.Speak('## Title' + #10 + 'The **bold** word.', '', VoiceMem, VoiceMime, VoiceErr, VoicePlain, VoiceSetup)
                   and VoiceSetup and (VoicePlain = 'Title. The bold word.'),
                   'Speak with no engine: setup is what is missing, and the text comes back speakable: ' + VoicePlain);
        VoiceWav := 'RIFF____WAVEfmt this is not really audio';
        VoiceMem.WriteBuffer(VoiceWav[1], Length(VoiceWav));
        ExpectTrue(not C.Transcribe(VoiceMem, 'audio/wav', '', VoiceText, VoiceErr, VoiceSetup) and VoiceSetup and
                   (Pos('Whisper model', VoiceErr) > 0) and (VoiceText = ''),
                   'Transcribe with nothing set up gives the reason: ' + VoiceErr);
        PostJSON(Base + '/v1/tts/config', '{"engine":"auto"}', [], 10);
      finally
        VoiceMem.Free;
      end;
    end;
    (* reply sounds: the setting, which sound a reply is, and the sound
       itself, by whichever name this gateway has for the Droid style *)
    VoiceMem := TMemoryStream.Create;
    try
      ExpectTrue(C.SoundsSettings(SndStyle, SndVolume, SndReply, SndAsk, SndFailed),
                 'the sounds setting reads');
      ExpectTrue(((SndStyle = 'tones') or (SndStyle = 'r2') or (SndStyle = 'droid')) and
                 SndReply and SndAsk and SndFailed,
                 'a fresh gateway: a style, every event on: ' + SndStyle);
      ExpectTrue(SndVolume = 60, 'and the gateway''s own volume, got ' + IntToStr(SndVolume));
      ExpectTrue(C.SoundsClassify('The build failed with an error.', True, False, SndKind, SndSay) and
                 (SndKind = 'error'), 'a failed turn classifies as error: ' + SndKind);
      ExpectTrue(C.SoundsClassify('All done.', True, False, SndKind, SndSay) and (SndKind = 'error'),
                 'it is the failure that makes it one, not the words: ' + SndKind);
      ExpectTrue(C.SoundsClassify('All done.', False, False, SndKind, SndSay) and (SndKind <> '') and
                 (SndKind <> 'error'), 'the same words from a turn that did not fail: ' + SndKind);
      ExpectTrue(C.SoundsClassify('Yes, it is.', False, False, SndKind, SndSay) and (SndKind = 'yes'),
                 'the words are sent: a yes is a yes: ' + SndKind);
      ExpectTrue(C.Sound('/v1/sounds/done?style=tones', VoiceMem, SndStatus) and (SndStatus = 200) and
                 (VoiceMem.Size > 44), 'a tone comes back as a WAV');
      VoiceMem.Clear;
      { droid on a gateway that knows the name, else 400 and its older name }
      if not C.Sound('/v1/sounds/yes?style=droid&text=Yes%20it%20is', VoiceMem, SndStatus) then
      begin
        ExpectTrue(SndStatus = 400, 'a style this gateway does not know is a 400, got ' + IntToStr(SndStatus));
        VoiceMem.Clear;
        ExpectTrue(C.Sound('/v1/sounds/yes?style=r2&text=Yes%20it%20is', VoiceMem, SndStatus),
                   'and its older name plays');
      end;
      ExpectTrue(VoiceMem.Size > 44, 'the chatter comes back as a WAV');
      VoiceMem.Clear;
      ExpectTrue(not C.Sound('/v1/sounds/nosuchkind?style=tones', VoiceMem, SndStatus) and
                 (SndStatus >= 400), 'an unknown kind is refused with its status: ' + IntToStr(SndStatus));
    finally
      VoiceMem.Free;
    end;
    ExpectTrue(C.DesktopConfig(Iso, Origin), 'the desktop config reads');
    ExpectTrue(not Iso and (Origin = ''),
               'a gateway without --apps-port has no apps origin');
    ExpectTrue(not C.AppPageNeedsToken(Base + '/apps/' + Slug + '/'),
               'a gateway without a token serves app pages to a window without one');

    { A gateway with a token: the client reads it with the token, and an app
      page asked for without one is refused -- the desktop says so instead
      of opening a window onto a 401. }
    TokenBase := GetEnvironmentVariable('PASCLAW_TEST_TOKEN_GATEWAY');
    if TokenBase <> '' then
    begin
      C2 := TPasClawClient.Create(TokenBase);
      try
        C2.Token := GetEnvironmentVariable('PASCLAW_TEST_TOKEN');
        ExpectTrue(C2.DesktopConfig(Iso, Origin), 'the token gateway''s config reads');
        ExpectTrue(C2.AppPageNeedsToken(TokenBase + '/apps/' + Slug + '/'),
                   'its app pages want the token a window cannot send');
      finally
        C2.Free;
      end;
    end;
    ExpectTrue(C.PageURL('P0001') = Base + '/pages/P0001/', 'page URL composed');

    { ---- the suite, from the desktop ---- }
    { this gateway may have it already (a fresh workspace is seeded), so the
      answer is the whole suite either added or named as skipped }
    ExpectTrue(C.InstallSuite(Made, Skip, SuiteNote, Err), 'the suite installs: ' + Err);
    ArchivedN := Made + Length(Skip);
    ExpectTrue(ArchivedN > 0, 'and accounts for its apps (' + IntToStr(Made) +
               ' added, ' + IntToStr(Length(Skip)) + ' skipped)');
    ExpectTrue(C.InstallSuite(Made, Skip, SuiteNote, Err) and (Made = 0) and
               (Length(Skip) = ArchivedN),
               'a second time adds nothing and names every one it left alone');

    { ---------------------------------------------- needs you -------- }
    (* The Makefile seeds two open decisions: D0001 "Ship it?" (yes / no)
       and D0002, which takes free text. A review can't be made over HTTP
       (a task enters review only by an agent submitting it), so the
       verdict is checked by its refusal. *)
    NY := C.NeedsYou;
    ExpectInt(Length(NY.Decisions), 2, 'the seeded decisions need you');
    ExpectInt(Length(NY.Asks), 0, 'and no tool call is held');
    if Length(NY.Decisions) = 2 then
    begin
      ExpectStr(NY.Decisions[0].Question, 'Ship it?', 'oldest first');
      ExpectInt(Length(NY.Decisions[0].Choices), 2, 'with its choices');
      ExpectInt(Length(NY.Decisions[1].Choices), 0, 'a free-text one has none');
    end;
    ExpectTrue(not C.AnswerDecision('D0001', 'maybe', Err) and
               (Pos('asks for one of', Err) > 0),
               'an answer outside the choices is refused with the choices');
    ExpectTrue(C.AnswerDecision('D0001', 'yes', Err), 'a choice answers it: ' + Err);
    ExpectTrue(not C.AnswerDecision('D0001', 'no', Err) and
               (Pos('already answered', Err) > 0), 'and only once');
    ExpectTrue(C.AnswerDecision('D0002', 'Mercury', Err), 'free text answers the other: ' + Err);
    ExpectInt(NeedsYouCount(C.NeedsYou), 0, 'answered decisions no longer need you');
    ExpectTrue(not C.AnswerAsk('ask-000000-1', 'allow', Err) and
               (Pos('no pending permission request', Err) > 0),
               'an ask nobody holds is refused');
    ExpectTrue(not C.AnswerAsk('ask-000000-1', 'maybe', Err) and (Err <> ''),
               'an answer that is not allow, session or deny is refused');
    ExpectTrue(not C.GiveVerdict(Slug, TaskId, True, '', Err) and (Err <> ''),
               'a verdict on a task that is not in review is refused');
    ExpectTrue(not C.GiveVerdict(Slug, TaskId, False, '', Err) and
               (Pos('reason', Err) > 0), 'a reject needs a reason');

    { ------------------------------------------------- files -------- }
    (* The File Manager's whole backing. Sandbox-checked and
       secret-filtered server-side, so the client shows exactly what the
       operator surface will show and cannot be talked into more. *)
    ExpectTrue(C.ListDir('', Dir), 'the default directory lists');
    ExpectTrue(Dir.Path <> '', 'and reports where it landed');
    Found := False;
    for I := 0 to High(Dir.Rows) do
      if Dir.Rows[I].Name = 'projects' then Found := True;
    ExpectTrue(Found, 'the workspace listing has projects/');
    Found := False;
    for I := 0 to High(Dir.Rows) do
      if Dir.Rows[I].Name = 'config.json' then Found := True;
    ExpectTrue(not Found, 'and never a secret-bearing file');
    ExpectTrue(C.ListDir(Dir.Path + '/projects', Dir), 'a subdirectory lists');

    { ------------------------------------------------- desktop state -- }
    (* Per workspace, on the gateway. Both desktops read the same document,
       so a layout arranged in one opens in the other. *)
    ExpectTrue(C.SetDesktopState('{"v":1,"windows":[{"fn":"library"}]}'),
               'desktop state saves');
    ExpectTrue(Pos('library', C.DesktopState) > 0, 'and reads back');
    ExpectTrue(not C.SetDesktopState('{"v":1,'), 'malformed state is refused');
    ExpectTrue(Pos('library', C.DesktopState) > 0,
               'and the good state survives the bad write');

    (* Naming the desktop. Paging desks is "save here, switch there", and
       "here" stops being current the moment the switch lands -- a save that
       says only "current" can therefore write the wrong layout onto the
       wrong desk and lose the arrangement. These four assertions are the
       whole reason the addressed form exists. *)
    ExpectTrue(C.Desktops(Cur, Cnt), 'the pager reports itself');
    ExpectTrue((Cur = 1) and (Cnt >= 1), 'starting on desktop 1');
    ExpectTrue(C.SetDesktopStateFor(1, '{"v":1,"windows":[{"fn":"files"}]}'),
               'desktop 1 saves by number');
    ExpectTrue(C.SwitchDesktop(2, Cur, Cnt), 'switch to desktop 2');
    ExpectTrue(Cur = 2, 'the switch reports where it landed');
    { The bug this guards: writing "the current layout" AFTER the switch. }
    ExpectTrue(C.SetDesktopStateFor(1, '{"v":1,"windows":[{"fn":"library"}]}'),
               'desktop 1 is still addressable from desktop 2');
    ExpectTrue(Pos('files', C.DesktopState) = 0,
               'and desktop 2 did not inherit desktop 1''s windows');
    ExpectTrue(Pos('library', C.DesktopStateFor(1)) > 0,
               'desktop 1 kept what was written to it by number');
    ExpectTrue(C.SwitchDesktop(1, Cur, Cnt), 'switch back');
    ExpectTrue(Pos('library', C.DesktopState) > 0,
               'and the arrangement is there on return');

    { -------------------------------------------------- request trace -- }
    (* The Log window's client-side half. This is the part the gateway's own
       log cannot supply: what a given WINDOW asked for, whatever the
       server's log level is set to. *)
    Tracer := TTracer.Create;
    try
      C.OnTrace := Tracer.Note;
      SetClientContext('Library');
      C.Projects;
      ExpectTrue(Tracer.Count = 1, 'a call is traced exactly once');
      ExpectStr(Tracer.LastOrigin, 'Library',
                'and carries the context it was made under');
      ExpectStr(Tracer.LastMethod, 'GET', 'with its method');
      ExpectTrue(Pos('/v1/projects', Tracer.LastPath) = 1, 'and its path');
      ExpectInt(Tracer.LastStatus, 200, 'and the status it got back');

      { A failure is the case most worth seeing, so it must trace too --
        even though the call raises and the caller may swallow it. }
      SetClientContext('Files');
      try
        C.Project('no-such-project-here', P);
      except
        { expected }
      end;
      ExpectTrue(Tracer.Count = 2, 'a failed call is traced as well');
      ExpectStr(Tracer.LastOrigin, 'Files', 'under its own context');
      ExpectTrue(Tracer.LastStatus <> 200, 'and does not claim success');

      SetClientContext('');
      C.OnTrace := nil;
    finally
      Tracer.Free;
    end;

    { ------------------------------------------------------- sessions -- }
    { Empty is a fine answer on a fresh home; the contract is that it
      returns a list rather than throwing. }
    Sess := C.Sessions;
    ExpectTrue(Length(Sess) >= 0, 'sessions list');

    (* A pin: PUT /v1/sessions/<id>/pin through PinSession, read back as
       Pinned on the row; PinnedFirst lists it above a newer chat, and the
       later of two pins first. *)
    PinA := C.CreateSession('pin me first');
    PinB := C.CreateSession('pin me second');
    PinC := C.CreateSession('never pinned, newest');
    ExpectTrue((PinA <> '') and (PinB <> '') and (PinC <> ''), 'three sessions made');
    ExpectTrue(C.PinSession(PinA, True), 'pin A');
    Sleep(1100);                       { pinned_at is in seconds }
    ExpectTrue(C.PinSession(PinB, True), 'pin B');
    ExpectTrue(not C.PinSession('20260101T000000-nosuch00', True), 'no such session: False');
    Sess := C.Sessions;
    for I := 0 to High(Sess) do
    begin
      if Sess[I].Id = PinA then ExpectTrue(Sess[I].Pinned > 0, 'A reads back pinned');
      if Sess[I].Id = PinC then ExpectTrue(Sess[I].Pinned = 0, 'C reads back unpinned');
      if (Sess[I].Id = PinA) or (Sess[I].Id = PinC) then
        ExpectTrue(Sess[I].Updated > 0, 'updated_at is read');
    end;
    Sess := PinnedFirst(Sess);
    ExpectTrue(Length(Sess) >= 3, 'the three are listed');
    ExpectStr(Sess[0].Id, PinB, 'the later pin is first');
    ExpectStr(Sess[1].Id, PinA, 'the earlier pin second');
    ExpectTrue(Sess[2].Pinned = 0, 'then the unpinned ones');
    ExpectTrue(C.PinSession(PinB, False), 'unpin B');
    Sess := PinnedFirst(C.Sessions);
    ExpectStr(Sess[0].Id, PinA, 'after the unpin A leads');
    ExpectTrue(Sess[1].Pinned = 0, 'and is the only pinned one');
    C.DeleteSession(PinA); C.DeleteSession(PinB); C.DeleteSession(PinC);

    { ----------------------------------------------------- raw bytes --- }
    (* The hex viewer's feed. A text file is bytes too, so this is testable
      without inventing a binary one. *)
    ExpectTrue(C.PeekFile(Dir.WorkspaceRoot + '/PLAN.md', 0, 16,
                          Raw, Total) or (C.LastError <> ''),
               'peek either returns bytes or says why not');
    ExpectTrue(C.SetDesktopState('{"v":1,"windows":[]}'), 'state resets');

    { --------------------------------------------------- chat uploads -- }
    (* A file attached in a desktop chat that is not inlined: streamed to
       the workspace under the chat's folder, byte for byte, with the path
       for the message to name; the progress hook hears every byte; a name
       already taken gets a new one; a cancelled upload says so; and the
       gateway's refusal comes back as its own words. *)
    UpFile := IncludeTrailingPathDelimiter(GetTempDir(False)) +
              'client-api-upload-' + IntToStr(GetProcessID) + '.bin';
    SetLength(UpData, 300000);
    for I := 1 to Length(UpData) do UpData[I] := Chr((I * 7) mod 256);
    UpStream := TFileStream.Create(UpFile, fmCreate);
    try
      UpStream.WriteBuffer(UpData[1], Length(UpData));
    finally
      UpStream.Free;
    end;
    UpProbe := TUploadProbe.Create;
    try
      ExpectTrue(C.UploadChatFile('desktop-' + Slug, 'clip.bin', UpFile,
                                  UpProbe.Note, UpPath, Err),
                 'a chat upload lands: ' + Err);
      ExpectTrue(UpPath = 'uploads/desktop-' + Slug + '/clip.bin',
                 'at the chat''s folder in the workspace: ' + UpPath);
      ExpectTrue((UpProbe.Calls > 0) and (UpProbe.LastSent = Length(UpData)) and
                 (UpProbe.LastTotal = Length(UpData)),
                 'progress heard every byte: ' + IntToStr(UpProbe.LastSent) +
                 ' of ' + IntToStr(UpProbe.LastTotal));
      ExpectTrue(C.PeekFile(UpPath, 299990, 10, Raw, Total), 'the upload can be read back');
      ExpectTrue((Total = Length(UpData)) and (Length(Raw) = 10) and
                 (Raw[9] = Ord(UpData[300000])),
                 'byte for byte: ' + IntToStr(Total) + ' bytes');
      ExpectTrue(C.UploadChatFile('desktop-' + Slug, 'clip.bin', UpFile, nil,
                                  UpPath2, Err), 'the same name again: ' + Err);
      ExpectTrue(UpPath2 = 'uploads/desktop-' + Slug + '/clip-2.bin',
                 'does not overwrite the first: ' + UpPath2);
      UpProbe.CancelAt := 1;
      ExpectTrue(not C.UploadChatFile('desktop-' + Slug, 'stop.bin', UpFile,
                                      UpProbe.Note, UpPath2, Err),
                 'a cancelled upload fails');
      ExpectTrue(Err = 'cancelled', 'and says it was cancelled: ' + Err);
    finally
      UpProbe.Free;
    end;
    UpStream := TFileStream.Create(UpFile, fmCreate);
    UpStream.Free;
    ExpectTrue(not C.UploadChatFile('desktop-' + Slug, 'empty.bin', UpFile, nil,
                                    UpPath2, Err), 'an empty file is refused');
    ExpectTrue((Err <> '') and (Pos('HTTP', Err) = 0),
               'with the gateway''s reason, not a status line: ' + Err);
    ExpectTrue(not C.UploadChatFile('desktop-' + Slug, 'gone.bin', UpFile + '.missing',
                                    nil, UpPath2, Err), 'a missing file fails before any request');
    DeleteFile(UpFile);

    { ------------------------------------------------ pages + promote -- }
    ExpectTrue(C.CreatePageOfKind('client api page', pkeReport, PageId) or
               (PageId = ''),
               'a page request either lands or fails cleanly');
    if PageId <> '' then
    begin
      ExpectTrue(C.PromotePage(PageId, Val), 'a page promotes to a project');
      ExpectTrue(Val <> '', 'and names the project it became');
      { The page is a record of an answer at a time -- promotion copies it
        and must leave it in the history. }
      Found := False;
      PG := C.Pages;
      for I := 0 to High(PG) do
        if PG[I].Id = PageId then Found := True;
      ExpectTrue(Found, 'and the page is still there afterwards');
      C.DeleteProject(Val);
    end;

    { ------------------------------------------------- process apps ---- }
    { No app on this project, so the run surface must say so rather than
      starting something. }
    ExpectTrue(not C.RunApp(Slug, Run, Val), 'running an appless project fails');
    ExpectTrue(Val <> '', 'with a reason: ' + Val);

    { ------------------------------------------------ background work -- }
    ExpectTrue(not C.DetachBackground('no-such-chat', BgHandles, Val),
               'nothing to send to the background in a chat with no subagent running');
    ExpectTrue(Pos('not waiting on a subagent or a command', Val) > 0, 'and it says so: ' + Val);
    ExpectTrue(not C.DetachBackground('no-such-chat', BgHandles, BgReason, Val) and
               (BgReason = 'nothing_waiting'), 'with the reason, as a word: ' + BgReason);
    ExpectTrue(not C.BackgroundJob('bg-000000', BJ), 'an unknown job is no job');
    { the job list, as TBgWaitState reads it when the feed connects }
    BgState := TBgWaitState.Create;
    try
      BgSync := BgState.BeginSync;
      ExpectTrue(C.BackgroundListJSON(Val) and (Pos('"jobs"', Val) > 0) and (Pos('"event_seq"', Val) > 0),
                 'the job list is read, with its event number: ' + Copy(Val, 1, 200));
      ExpectTrue(BgState.ApplyListJSON(BgSync, Val) and (BgState.Count = 0),
                 'and applies: nothing is waited on here');
    finally
      BgState.Free;
    end;

    ExpectTrue(C.DeleteProject(Slug), 'project deleted');
    ExpectTrue(not C.Project(Slug, P), 'deleted project is gone');
  finally
    C.Free;
  end;

  TestStreamStop;

  if GetEnvironmentVariable('PASCLAW_TEST_CHAT_GATEWAY') <> '' then
    TestChatGateway(GetEnvironmentVariable('PASCLAW_TEST_CHAT_GATEWAY'),
                    GetEnvironmentVariable('PASCLAW_TEST_MODEL_LOG'));

  if Failures = 0 then
    WriteLn('client_api_tests: OK')
  else
  begin
    WriteLn('client_api_tests: ', Failures, ' failure(s)');
    Halt(1);
  end;
end.
