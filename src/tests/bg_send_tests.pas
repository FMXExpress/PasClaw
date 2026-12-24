program bg_send_tests;
(*
  "Send to background" is offered exactly when the gateway can do it, and
  says something true when it cannot. Each case here is one way the
  control was shown while the gateway answered "no subagent is running in
  this chat's turn", pinned without a model or a server (SubagentBg +
  Gateway.Background + the client's texts):

    - a command in a container (any shell backend that is not the local
      one; a stand-in backend here): shell_exec and an execute_code script
      used to run outside the jobs, so there was nothing to send. They are
      jobs their call waits on now -- listed, "can_detach", sent by their
      chat, finished and drained like a local one -- and an execute_code
      script still gets its own command line and env there. Stopping one
      does not claim to have killed it ("can_kill" false);
    - a call that is still starting: "send to background" asked for then
      is answered 202 "starting", and the job goes the moment it exists;
    - a second press: the chat's job is in the background already, and the
      answer says so, with its handle;
    - nothing waited on: a plain sentence, with no "subagent" in it when
      a command was what ran, and a "reason" a client can act on;
    - the event feed: "background_wait" says when a chat's turn starts and
      stops waiting on a job, in that order, so a client shows the control
      for exactly that long;
    - the sentences the clients show for each reason.

  usage: PASCLAW_HOME=<scratch dir> bg_send_tests
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, DateUtils, SyncObjs,
  PasClaw.JSON,
  PasClaw.Config,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.Shell,
  PasClaw.Tools.ExecuteCode,
  PasClaw.Shell.Backend,
  PasClaw.Agent.Subagent,
  PasClaw.Agent.SubagentBg,
  PasClaw.Gateway.Background,
  PasClaw.Desktop.Events,
  PasClaw.Client.Api,
  PasClaw.Platform;

const
  Chat = 'bg-send-chat';

var
  Failures: Integer = 0;

procedure Fail_(const Msg: string);
begin
  WriteLn('  FAIL: ', Msg);
  Inc(Failures);
end;

procedure AssertTrue(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

procedure AssertEq(const Got, Want, Msg: string);
begin
  if Got <> Want then Fail_(Msg + ' -- got "' + Got + '", want "' + Want + '"');
end;

procedure AssertContains(const Haystack, Needle, Msg: string);
begin
  if Pos(Needle, Haystack) = 0 then
    Fail_(Msg + ' -- "' + Needle + '" not in: ' + Copy(Haystack, 1, 400));
end;

procedure AssertNotContains(const Haystack, Needle, Msg: string);
begin
  if Pos(Needle, Haystack) > 0 then
    Fail_(Msg + ' -- "' + Needle + '" in: ' + Copy(Haystack, 1, 400));
end;

(* A shell backend that is not the local one: the gateway has no process
   of its own to read from or kill, only Exec, which answers when the
   command ends. It runs the command on this machine, which is all a test
   needs of a container. Calls and the env of the last one are kept. *)
type
  TStandInContainer = class(TInterfacedObject, IShellBackend)
  public
    function Name: string;
    function Describe: string;
    procedure StartSession(const SessionId: string);
    procedure CloseSession(const SessionId: string);
    function Exec(const SessionId, Cmd, WorkDir: string;
                  ExtraEnv: TStringList; out Output: string): Integer;
  end;

var
  GExecCalls: Integer = 0;
  GExecSession: string = '';

function TStandInContainer.Name: string; begin Result := 'stand-in container'; end;
function TStandInContainer.Describe: string; begin Result := 'test'; end;
procedure TStandInContainer.StartSession(const SessionId: string); begin end;
procedure TStandInContainer.CloseSession(const SessionId: string); begin end;

function TStandInContainer.Exec(const SessionId, Cmd, WorkDir: string;
  ExtraEnv: TStringList; out Output: string): Integer;
begin
  Inc(GExecCalls);
  GExecSession := SessionId;
  Result := RunOneShotWithEnv(Cmd, WorkDir, ExtraEnv, Output);
end;

type
  { The turn, waiting on its tool call. }
  TToolCaller = class(TThread)
  public
    Reg: TToolRegistry;
    Tool, Args, Res, Err: string;
  protected
    procedure Execute; override;
  end;

procedure TToolCaller.Execute;
begin
  Res := Reg.RunTool(Tool, Args, Err);
end;

function Esc(const S: string): string;
begin
  Result := StringReplace(StringReplace(S, '"', '\"', [rfReplaceAll]), #10, '\n', [rfReplaceAll]);
end;

function StartShell(Reg: TToolRegistry; const Cmd: string): TToolCaller;
begin
  Result := TToolCaller.Create(True);
  Result.Reg := Reg;
  Result.Tool := 'shell_exec';
  Result.Args := '{"command":"' + Esc(Cmd) + '"}';
  Result.FreeOnTerminate := False;
  Result.Start;
end;

function StartCode(Reg: TToolRegistry; const Code: string): TToolCaller;
begin
  Result := TToolCaller.Create(True);
  Result.Reg := Reg;
  Result.Tool := 'execute_code';
  Result.Args := '{"lang":"bash","code":"' + Esc(Code) + '"}';
  Result.FreeOnTerminate := False;
  Result.Start;
end;

function WaitFinished(T: TThread; Ms: Integer): Boolean;
var
  Deadline: TDateTime;
begin
  Deadline := IncMilliSecond(Now, Ms);
  while not T.Finished and (Now < Deadline) do Sleep(20);
  Result := T.Finished;
end;

{ The job the chat's turn waits on now. }
function WaitingJob(out Info: TBgJobInfo): Boolean;
var
  Jobs: TBgJobInfoArray;
  i: Integer;
begin
  Result := False;
  Info := Default(TBgJobInfo);
  Jobs := ListBackgroundJobs;
  for i := 0 to High(Jobs) do
    if (Jobs[i].Session = Chat) and Jobs[i].Foreground and (Jobs[i].State = 'running') then
    begin
      Info := Jobs[i];
      Exit(True);
    end;
end;

function WaitWaitingJob(Ms: Integer; out Info: TBgJobInfo): Boolean;
var
  Deadline: TDateTime;
begin
  Deadline := IncMilliSecond(Now, Ms);
  repeat
    if WaitingJob(Info) then Exit(True);
    Sleep(20);
  until Now >= Deadline;
  Result := False;
end;

function WaitJobEnded(const Handle: string; Ms: Integer; out Info: TBgJobInfo): Boolean;
var
  Deadline: TDateTime;
begin
  Deadline := IncMilliSecond(Now, Ms);
  repeat
    if GetBackgroundJob(Handle, Info) and (Info.FinishedAt <> 0) then Exit(True);
    Sleep(20);
  until Now >= Deadline;
  Result := False;
end;

function Route(const Method, Doc, Body: string; out Status: Integer): TJsonObject;
var
  J: string;
begin
  if not HandleBackgroundRoute(Method, Doc, Body, Status, J) then
    Fail_(Doc + ' is not taken as a background route');
  Result := TJsonObject.Parse(J);
  AssertTrue(Result <> nil, Doc + ' answers JSON: ' + Copy(J, 1, 200));
end;

function MakeRegistry(out Coord: TBackgroundSpawnCoordinator): TToolRegistry;
var
  Ctx: TSubagentContext;
  Specs: TSubagentSpecArray;
begin
  Result := TToolRegistry.Create;
  RegisterShellTool(Result);
  RegisterExecuteCodeTool(Result);
  Ctx := Default(TSubagentContext);
  Ctx.ParentRegistry := Result;
  SetLength(Specs, 0);
  Coord := RegisterBackgroundSpawnTools(Result, Ctx, Specs);
  Coord.SetKey(Chat);
end;

{ The feed's "background_wait" lines since the last call, oldest first. }
function WaitEvents(Sub: TEventSubscriber): TStringList;
var
  L: TStringList;
  i: Integer;
begin
  Result := TStringList.Create;
  repeat
    L := Sub.Drain(256);
    if L = nil then Break;
    try
      if L.Count = 0 then Break;
      for i := 0 to L.Count - 1 do
        if Pos('"type":"background_wait"', L[i]) > 0 then Result.Add(L[i]);
    finally
      L.Free;
    end;
  until False;
end;

{ ------------------------------------------------------------------ }

procedure TestTexts;
var
  H: TStringArray;
  Msg: string;
begin
  AssertTrue(DetachBackgroundJobs('a-chat-with-nothing', '', H, Msg) = bdoNotFound,
             'a chat that waits on nothing: nothing sent');
  AssertNotContains(LowerCase(Msg), 'no subagent is running', 'it does not say a subagent is not running');
  AssertNotContains(Msg, 'turn', 'nor speak of the chat''s "turn"');
  AssertContains(Msg, 'not waiting on a subagent or a command', 'it says what is true: ' + Msg);
  AssertEq(BgDetachReason(bdoNotFound, False), 'nothing_waiting', 'by chat, nothing: the reason');
  AssertEq(BgDetachReason(bdoNotFound, True), 'not_found', 'by handle, unknown: the reason');
  AssertEq(BgDetachReason(bdoNotForeground, False), 'background', 'already sent');
  AssertEq(BgDetachReason(bdoNotRunning, True), 'finished', 'finished');
  AssertEq(BgDetachReason(bdoAtCap, False), 'at_cap', 'the background is full');
  AssertEq(BgDetachReason(bdoPending, False), 'starting', 'still starting');
  AssertEq(BgDetachReason(bdoDetached, False), '', 'sent: no reason');

  { what a client shows for each }
  AssertEq(BackgroundRefusalText('nothing_waiting', 'x', True),
           'That command has already finished.', 'a command that finished');
  AssertEq(BackgroundRefusalText('finished', 'x', False),
           'That subagent has already finished.', 'a subagent that finished');
  AssertContains(BackgroundRefusalText('starting', '', True), 'as soon as it has started', 'starting');
  AssertEq(BackgroundRefusalText('background', 'It is already in the background (sh-1).', True),
           'It is already in the background (sh-1).', 'sent already: the gateway''s sentence, with the handle');
  AssertEq(BackgroundRefusalText('at_cap', 'The background is full.', False),
           'The background is full.', 'full: the gateway''s sentence');
  AssertTrue(BackgroundRefusalText('something-new', '', False) <> '', 'an unknown reason still says something');
  WriteLn('  ok: the reasons, and a sentence for each that says what is true');
end;

procedure TestContainerShellIsAJob(Reg: TToolRegistry; Coord: TBackgroundSpawnCoordinator);
var
  C: TToolCaller;
  Info, Done: TBgJobInfo;
  Handles: TStringArray;
  Msg, H, Blk: string;
  O: TJsonObject;
  St, Before: Integer;
  T0: TDateTime;
begin
  Before := GExecCalls;
  C := StartShell(Reg, 'sleep 2; echo container-says-hello');
  try
    AssertTrue(WaitWaitingJob(5000, Info),
               'a command in a container is a job its turn waits on (it used to run outside the jobs)');
    H := Info.Handle;
    AssertEq(Info.Kind, 'shell', 'a shell job');
    AssertTrue(not Info.Killable, 'not one Stop can kill: the process is the backend''s');
    O := Route('GET', '/v1/background/' + H, '', St);
    AssertTrue(O.GetBool('can_detach'), 'the list says it can be sent');
    AssertTrue(not O.GetBool('can_kill', True), 'and that stopping it does not kill it');
    O.Free;
    T0 := Now;
    O := Route('POST', '/v1/background/detach', '{"session":"' + Chat + '"}', St);
    AssertEq(IntToStr(St), '200', 'sent by its chat');
    AssertContains(O.ToJSON, H, 'its handle is the one sent');
    O.Free;
    AssertTrue(WaitFinished(C, 1500), 'the call returned at once');
    AssertTrue(MilliSecondsBetween(Now, T0) < 1500, 'well before the command ended');
    AssertEq(C.Err, '', 'no error');
    AssertContains(C.Res, 'to the background as job ' + H, 'the model is told where it went');
    AssertTrue(GetBackgroundJob(H, Info) and (not Info.Foreground) and (Info.State = 'running'),
               'still running, in the background now');

    { a second press: it is there already, and the answer says so }
    AssertTrue(DetachBackgroundJobs(Chat, '', Handles, Msg) = bdoNotForeground,
               'a second press sends nothing more');
    AssertContains(Msg, 'already in the background (' + H + ')', 'and says where it is');
    O := Route('POST', '/v1/background/detach', '{"session":"' + Chat + '"}', St);
    AssertEq(IntToStr(St), '409', 'a second press: 409');
    AssertEq(O.GetStr('reason'), 'background', 'with the reason');
    O.Free;

    AssertTrue(WaitJobEnded(H, 8000, Done), 'the command finished');
    AssertEq(Done.State, 'done', 'done');
    AssertContains(Done.ResultText, 'container-says-hello', 'with its output');
    AssertTrue(GExecCalls = Before + 1, 'it ran once, through the backend');
    Blk := Coord.DrainFinishedBlock(16384, Chat);
    AssertContains(Blk, '[background shell results]', 'delivered to its chat');
    AssertContains(Blk, 'container-says-hello', 'with the output');

    { finished: there is nothing to send any more }
    O := Route('POST', '/v1/background/detach', '{"session":"' + Chat + '"}', St);
    AssertEq(IntToStr(St), '404', 'nothing waited on: 404');
    AssertEq(O.GetStr('reason'), 'nothing_waiting', 'with the reason');
    AssertNotContains(O.GetStr('error'), 'subagent is running', 'and no word of a subagent that is not running');
    O.Free;
  finally
    WaitFinished(C, 5000);
    C.Free;
  end;
  WriteLn('  ok: a shell_exec command in a container is a job: sent by its chat, finished, delivered');
end;

procedure TestContainerShortCommand(Reg: TToolRegistry);
var
  Res, Err: string;
  Info: TBgJobInfo;
begin
  Res := Reg.RunTool('shell_exec', '{"command":"echo quick-one; exit 3"}', Err);
  AssertEq(Err, '', 'no error');
  AssertContains(Res, 'exit=3', 'a short command answers with its exit code, as before: ' + Res);
  AssertContains(Res, 'quick-one', 'and its output');
  AssertTrue(not WaitingJob(Info), 'and leaves nothing waited on');
  WriteLn('  ok: a short command in a container answers as it always did');
end;

procedure TestContainerScriptIsAJob(Reg: TToolRegistry; Coord: TBackgroundSpawnCoordinator);
var
  C: TToolCaller;
  Info, Done: TBgJobInfo;
  Handles: TStringArray;
  Msg, H: string;
begin
  { the script reads a variable only the call's own env carries when code
    mode is on; here it must at least run as the SCRIPT (its own command
    line), not as the label a viewer reads }
  C := StartCode(Reg, 'echo script-part-one' + #10 + 'sleep 2' + #10 + 'echo script-part-two');
  try
    AssertTrue(WaitWaitingJob(5000, Info), 'an execute_code script in a container is a job its turn waits on');
    H := Info.Handle;
    AssertEq(Info.AgentName, 'execute_code', 'named as execute_code');
    AssertContains(Info.Command, 'execute_code (bash): echo script-part-one', 'a viewer reads the script');
    AssertTrue(DetachBackgroundJobs(Chat, '', Handles, Msg) = bdoDetached, 'sent by its chat: ' + Msg);
    AssertTrue(WaitFinished(C, 1500), 'the call returned at once');
    AssertContains(C.Res, 'still running in the background as job ' + H, 'saying where it went');
    AssertTrue(WaitJobEnded(H, 8000, Done), 'the script finished');
    AssertEq(Done.State, 'done', 'done: ' + Done.ErrMsg + Done.ResultText);
    AssertTrue(Done.ExitCode = 0, 'exit 0 -- the script itself ran, not its label');
    AssertContains(Done.ResultText, 'script-part-two', 'with all of its output');
    Coord.DrainFinishedBlock(16384, Chat);
  finally
    WaitFinished(C, 5000);
    C.Free;
  end;
  WriteLn('  ok: an execute_code script in a container is a job: sent by its chat, runs to its end');
end;

procedure TestContainerStopIsHonest(Reg: TToolRegistry);
var
  C: TToolCaller;
  Info: TBgJobInfo;
  Msg: string;
begin
  C := StartShell(Reg, 'sleep 2; echo ran-on');
  try
    AssertTrue(WaitWaitingJob(5000, Info), 'waited on');
    AssertTrue(CancelBackgroundJob(Info.Handle, Msg) = bcoAdvisory, 'stopping it is advisory: ' + Msg);
    AssertTrue(WaitFinished(C, 1500), 'the call stops waiting at once');
    AssertContains(C.Res, 'exit=130', 'answering as a stopped command does');
    AssertContains(C.Res, 'not killed from here', 'and does not claim it was killed: ' + C.Res);
    AssertTrue(not WaitingJob(Info), 'nothing waited on any more');
  finally
    WaitFinished(C, 5000);
    C.Free;
  end;
  Sleep(2300);   { the command itself runs out }
  WriteLn('  ok: stopping a command in a container stops the wait and says the command was not killed');
end;

procedure TestStartingGoesWhenItHasStarted(Reg: TToolRegistry; Coord: TBackgroundSpawnCoordinator);
var
  C: TToolCaller;
  Gate: TEvent;
  Info, Done: TBgJobInfo;
  O: TJsonObject;
  St: Integer;
  Jobs: TBgJobInfoArray;
  i: Integer;
  H: string;
begin
  Gate := TEvent.Create(nil, True, False, '');
  SetForegroundStartGateForTests(Gate);
  C := StartShell(Reg, 'sleep 2; echo started-then-sent');
  try
    Sleep(300);   { in its start: no job yet }
    AssertTrue(not WaitingJob(Info), 'still starting: no job to send yet');
    O := Route('POST', '/v1/background/detach', '{"session":"' + Chat + '"}', St);
    AssertEq(IntToStr(St), '202', 'asked for while it starts: accepted, not refused');
    AssertTrue(O.GetBool('pending'), 'pending');
    AssertEq(O.GetStr('reason'), 'starting', 'with the reason');
    AssertContains(O.GetStr('message'), 'as soon as it has started', 'and a sentence that says so');
    O.Free;
    Gate.SetEvent;
    AssertTrue(WaitFinished(C, 1500), 'once started it goes at once: the call returns');
    AssertContains(C.Res, 'to the background as job sh-', 'saying where it went: ' + C.Res);
    H := '';
    Jobs := ListBackgroundJobs;
    for i := 0 to High(Jobs) do
      if (Jobs[i].Session = Chat) and (Jobs[i].State = 'running') then H := Jobs[i].Handle;
    AssertTrue(H <> '', 'running on, in the background');
    AssertTrue(WaitJobEnded(H, 8000, Done), 'and it finishes');
    AssertContains(Done.ResultText, 'started-then-sent', 'with its output');
    Coord.DrainFinishedBlock(16384, Chat);
  finally
    SetForegroundStartGateForTests(nil);
    Gate.SetEvent;
    WaitFinished(C, 5000);
    C.Free;
    Gate.Free;
  end;

  { the request does not outlive the call it was for: the next command of
    the chat is waited on as usual }
  C := StartShell(Reg, 'sleep 1; echo next-one');
  try
    AssertTrue(WaitWaitingJob(5000, Info), 'the next command is waited on');
    AssertTrue(WaitFinished(C, 5000), 'to its end');
    AssertContains(C.Res, 'next-one', 'and answers with its output: ' + C.Res);
    AssertContains(C.Res, 'exit=0', 'and exit code');
  finally
    WaitFinished(C, 5000);
    C.Free;
  end;
  WriteLn('  ok: "send to background" while a call is starting: 202, and it goes the moment it has started; the next call is unaffected');
end;

procedure TestTheFeedSaysWhenToOffer(Reg: TToolRegistry; Coord: TBackgroundSpawnCoordinator);
var
  Sub: TEventSubscriber;
  C: TToolCaller;
  Ev: TStringList;
  Info, Done: TBgJobInfo;
  Handles: TStringArray;
  Msg, H: string;
  Res, Err: string;
begin
  Sub := DesktopSubscribe(True);
  try
    { a command that runs to its end: waiting, then not }
    Res := Reg.RunTool('shell_exec', '{"command":"echo feed-one"}', Err);
    Sleep(150);
    Ev := WaitEvents(Sub);
    try
      AssertTrue(Ev.Count = 2, 'a command start to end: two events, got ' + IntToStr(Ev.Count) + ' ' + Ev.Text);
      if Ev.Count = 2 then
      begin
        AssertContains(Ev[0], '"waiting":true', 'first: its turn waits on it');
        AssertContains(Ev[0], '"session":"' + Chat + '"', 'for its chat');
        AssertContains(Ev[0], '"kind":"shell"', 'a command');
        AssertContains(Ev[0], '"can_kill":false', 'in a container: not killable');
        AssertContains(Ev[1], '"waiting":false', 'then: no longer');
      end;
    finally
      Ev.Free;
    end;

    { sent to the background: "not waiting" at once, and only once more
      (harmless) when it ends }
    C := StartShell(Reg, 'sleep 1; echo feed-two');
    try
      AssertTrue(WaitWaitingJob(5000, Info), 'waited on');
      H := Info.Handle;
      Ev := WaitEvents(Sub);
      try
        AssertTrue((Ev.Count = 1) and (Pos('"waiting":true', Ev[0]) > 0) and (Pos(H, Ev[0]) > 0),
                   'told as soon as it is a job: ' + Ev.Text);
      finally
        Ev.Free;
      end;
      AssertTrue(DetachBackgroundJobs(Chat, '', Handles, Msg) = bdoDetached, 'sent');
      Ev := WaitEvents(Sub);
      try
        AssertTrue((Ev.Count = 1) and (Pos('"waiting":false', Ev[0]) > 0) and (Pos(H, Ev[0]) > 0),
                   'sent: told at once that nothing waits on it: ' + Ev.Text);
      finally
        Ev.Free;
      end;
      AssertTrue(WaitJobEnded(H, 8000, Done), 'it finishes');
      Coord.DrainFinishedBlock(16384, Chat);
    finally
      WaitFinished(C, 5000);
      C.Free;
    end;
  finally
    DesktopUnsubscribe(Sub);
  end;
  WriteLn('  ok: the feed says when a chat''s turn starts and stops waiting on a job, in that order');
end;

procedure TestLocalStillKills(Reg: TToolRegistry);
var
  C: TToolCaller;
  Info: TBgJobInfo;
  O: TJsonObject;
  St: Integer;
begin
  C := StartShell(Reg, 'sleep 5; echo never');
  try
    AssertTrue(WaitWaitingJob(5000, Info), 'a local command is waited on, as before');
    AssertTrue(Info.Killable, 'and Stop kills it');
    O := Route('GET', '/v1/background/' + Info.Handle, '', St);
    AssertTrue(O.GetBool('can_kill'), 'the list says so');
    O.Free;
    O := Route('POST', '/v1/background/' + Info.Handle + '/cancel', '', St);
    O.Free;
    AssertTrue(WaitFinished(C, 3000), 'killed: the call returns');
    AssertContains(C.Res, 'exit=130', 'stopped');
    AssertNotContains(C.Res, 'never', 'before it printed');
    AssertNotContains(C.Res, 'not killed', 'and nothing says it was not killed');
  finally
    WaitFinished(C, 6000);
    C.Free;
  end;
  WriteLn('  ok: on the local backend a command is still killed by Stop');
end;

var
  Reg: TToolRegistry;
  Coord: TBackgroundSpawnCoordinator;
begin
  WriteLn('bg_send_tests');
  {$IFDEF UNIX}
  Reg := MakeRegistry(Coord);
  TestTexts;
  SetActiveShellBackend(TStandInContainer.Create);
  try
    TestContainerShortCommand(Reg);
    TestContainerShellIsAJob(Reg, Coord);
    TestContainerScriptIsAJob(Reg, Coord);
    TestContainerStopIsHonest(Reg);
    TestStartingGoesWhenItHasStarted(Reg, Coord);
    TestTheFeedSaysWhenToOffer(Reg, Coord);
  finally
    SetActiveShellBackend(nil);
  end;
  TestLocalStillKills(Reg);
  {$ELSE}
  WriteLn('  skip: the commands are POSIX shell');
  {$ENDIF}
  if Failures > 0 then
  begin
    WriteLn('bg_send_tests: ', Failures, ' FAILED');
    Halt(1);
  end;
  WriteLn('bg_send_tests: OK');
end.
