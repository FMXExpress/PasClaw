program bg_script_tools_tests;
(*
  An execute_code script that was sent to the background keeps calling
  tools -- under the rules of the moment, answering to its job.

  Its calls used to be refused from the moment it was sent away: the
  dispatcher they went through held the turn's asker, the turn's Stop and
  the turn's hooks, and the turn moves on. Now the script's RPC server
  changes to a dispatcher made for the job
  (IBackgroundableDispatcher.ForBackground). Pinned here:

  On the dispatcher, with no script:
    - a call works and is told to the job's record;
    - nothing of the turn is used: not its asker, not its Stop, not a hook
      that belongs to the turn; a hook that outlives it still runs and can
      still cancel;
    - permission rules are read at each call: a deny refuses, a rule
      changed after the script went away applies;
    - the mode is the chat's mode at each call: plan mode after the send
      refuses a tool that changes something, build mode again runs it;
    - a call that needs asking goes to the surface's background asker in
      the job's name; no surface, "nobody" or a deny all refuse; "allow for
      this chat" is remembered as for a turn, and one given earlier in the
      turn is honoured;
    - a stopped job: every call refused, the tool not run; a call in
      flight sees the stop where the tool polls for one.

  With a real script, through execute_code and the job coordinator, on
  both routes (this executable, and the script's own client) and with a
  stand-in container backend:
    - the script calls a tool, is sent to the background, calls tools
      again and they work; the job's record has the later calls and no
      token; the model is told the calls go on;
    - the channel is the job's: same port and token before and after, a
      wrong token refused, and when the job ends the port is closed and
      the info file is gone;
    - a job stopped while the script cannot be killed (a container) has
      its further calls refused.

  usage: PASCLAW_HOME=<scratch dir> bg_script_tools_tests <pasclaw-binary>
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, DateUtils, SyncObjs,
  IdTCPClient, IdGlobal,
  PasClaw.Config,
  PasClaw.Utils,
  PasClaw.JSON,
  PasClaw.Permissions,
  PasClaw.Providers.Types,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.RPC,
  PasClaw.Tools.Shell,
  PasClaw.Tools.ExecuteCode,
  PasClaw.Shell.Backend,
  PasClaw.Agent.Mode,
  PasClaw.Agent.Hooks,
  PasClaw.Agent.Subagent,
  PasClaw.Agent.SubagentBg,
  PasClaw.Gateway.Background,
  PasClaw.Tools.ToolLoop,
  PasClaw.Platform;

const
  Chat = 'bg-script-chat';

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
  if Got <> Want then Fail_(Msg + ' -- got "' + Copy(Got, 1, 300) + '", want "' + Want + '"');
end;

procedure AssertContains(const Haystack, Needle, Msg: string);
begin
  if Pos(Needle, Haystack) = 0 then
    Fail_(Msg + ' -- "' + Needle + '" not in: ' + Copy(Haystack, 1, 500));
end;

procedure AssertNotContains(const Haystack, Needle, Msg: string);
begin
  if Pos(Needle, Haystack) > 0 then
    Fail_(Msg + ' -- "' + Needle + '" in: ' + Copy(Haystack, 1, 500));
end;

{ ---- the tools a script calls ---- }

var
  GReads: Integer = 0;
  GWrites: Integer = 0;
  GSlowSawStop: Boolean = False;
  GSlowIn: Boolean = False;

function ProbeRead(const ArgsJSON: string; out ErrMsg: string): string;
begin
  ErrMsg := '';
  {$IFDEF FPC}InterlockedIncrement(GReads);{$ELSE}AtomicIncrement(GReads);{$ENDIF}
  Result := 'read-ok';
end;

function ProbeWrite(const ArgsJSON: string; out ErrMsg: string): string;
begin
  ErrMsg := '';
  {$IFDEF FPC}InterlockedIncrement(GWrites);{$ELSE}AtomicIncrement(GWrites);{$ENDIF}
  Result := 'write-ok';
end;

{ What a tool that polls for a stop is told right now. }
function ProbePoll(const ArgsJSON: string; out ErrMsg: string): string;
begin
  ErrMsg := '';
  if CurrentDispatchCancelled then Result := 'told-to-stop' else Result := 'not-told-to-stop';
end;

{ A tool that takes a while and polls for a stop, as `spawn` does. }
function ProbeSlow(const ArgsJSON: string; out ErrMsg: string): string;
var
  i: Integer;
begin
  ErrMsg := '';
  GSlowIn := True;
  for i := 1 to 200 do
  begin
    if CurrentDispatchCancelled then
    begin
      GSlowSawStop := True;
      Exit('slow-stopped');
    end;
    Sleep(25);
  end;
  Result := 'slow-ran-out';
end;

procedure AddTool(R: TToolRegistry; const Name: string; H: TToolHandler; Cat: TToolCategory);
var
  T: TTool;
begin
  FillChar(T, SizeOf(T), 0);
  T.Name := Name;
  T.Description := Name;
  T.Schema := '{"type":"object"}';
  T.Handler := H;
  T.IsCore := True;
  T.Category := Cat;
  R.Register(T);
end;

{ ---- what belongs to the turn, and what to the job ---- }

type
  TTurnThings = class
  public
    Asked, CancelAsked: Integer;
    StopTurn: Boolean;
    function Ask(const ToolName, ArgsJSON, Resource, Reason: string): TAskAnswer;
    function ShouldCancel: Boolean;
  end;

  TJobThings = class
  public
    Stopped: Boolean;
    Notes: TStringList;
    AskAnswer: TAskAnswer;
    Asks: Integer;
    AskedJob, AskedTool: string;
    constructor Create;
    destructor Destroy; override;
    function IsStopped: Boolean;
    procedure Note(const Name, ArgsJSON, Outcome: string);
    function Ask(const ToolName, ArgsJSON, Resource, Reason, JobHandle: string;
                 AStopped: TToolStoppedFn): TAskAnswer;
  end;

  TCountHook = class(TPasClawHook)
  public
    Bound: Boolean;
    Before, After: Integer;
    CancelTool: string;
    function TurnBound: Boolean; override;
    procedure BeforeToolCall(const ToolCall: TToolCall; var Cancel: Boolean;
                             var SyntheticResult: string); override;
    procedure AfterToolResult(const ToolCall: TToolCall; var ResultText, ErrMsg: string;
                              var SteeringMessage: string); override;
  end;

function TTurnThings.Ask(const ToolName, ArgsJSON, Resource, Reason: string): TAskAnswer;
begin
  Inc(Asked);
  Result := aaAllowOnce;
end;

function TTurnThings.ShouldCancel: Boolean;
begin
  Inc(CancelAsked);
  Result := StopTurn;
end;

constructor TJobThings.Create;
begin
  inherited Create;
  Notes := TStringList.Create;
  AskAnswer := aaNobody;
end;

destructor TJobThings.Destroy;
begin
  Notes.Free;
  inherited Destroy;
end;

function TJobThings.IsStopped: Boolean;
begin
  Result := Stopped;
end;

procedure TJobThings.Note(const Name, ArgsJSON, Outcome: string);
begin
  Notes.Add(Name + ' ' + ArgsJSON + ' => ' + Outcome);
end;

function TJobThings.Ask(const ToolName, ArgsJSON, Resource, Reason, JobHandle: string;
  AStopped: TToolStoppedFn): TAskAnswer;
begin
  Inc(Asks);
  AskedJob := JobHandle;
  AskedTool := ToolName;
  Result := AskAnswer;
end;

function TCountHook.TurnBound: Boolean;
begin
  Result := Bound;
end;

procedure TCountHook.BeforeToolCall(const ToolCall: TToolCall; var Cancel: Boolean;
  var SyntheticResult: string);
begin
  Inc(Before);
  if (CancelTool <> '') and (ToolCall.Func.Name = CancelTool) then
  begin
    Cancel := True;
    SyntheticResult := 'refused: the lasting hook said no';
  end;
end;

procedure TCountHook.AfterToolResult(const ToolCall: TToolCall; var ResultText, ErrMsg: string;
  var SteeringMessage: string);
begin
  Inc(After);
end;

procedure Rules(const JSON: string);
begin
  SetPermissionRules(ParsePermissionRules(JSON, 'test'));
end;

type
  TSlowCaller = class(TThread)
  public
    Disp: IToolDispatcher;
    Res, Err: string;
  protected
    procedure Execute; override;
  end;

procedure TSlowCaller.Execute;
begin
  Res := Disp.DispatchTool('probe_slow', '{}', Err);
end;

{ ------------------------------------------------------------------ }

procedure TestDispatcher;
var
  Reg: TToolRegistry;
  Cfg: TToolLoopConfig;
  Turn: TTurnThings;
  Job: TJobThings;
  TurnHook, LastingHook: TCountHook;
  Fg, Bg: IToolDispatcher;
  Able: IBackgroundableDispatcher;
  Res, Err: string;
  W0: Integer;
  Slow: TSlowCaller;
  T0: TDateTime;
begin
  Reg := TToolRegistry.Create;
  AddTool(Reg, 'probe_read', @ProbeRead, tcReadOnly);
  AddTool(Reg, 'probe_write', @ProbeWrite, tcMutating);
  AddTool(Reg, 'probe_slow', @ProbeSlow, tcReadOnly);
  AddTool(Reg, 'probe_poll', @ProbePoll, tcReadOnly);
  Turn := TTurnThings.Create;
  Job := TJobThings.Create;
  TurnHook := TCountHook.Create;
  TurnHook.Bound := True;
  LastingHook := TCountHook.Create;
  try
    Rules('[]');
    Cfg := Default(TToolLoopConfig);
    Cfg.Registry := Reg;
    Cfg.Mode := pmBuild;
    Cfg.Model := 'fake';
    Cfg.SteeringKey := Chat;
    Cfg.BackgroundDrainKey := Chat;
    Cfg.OnAsk := Turn.Ask;
    Cfg.ShouldCancel := Turn.ShouldCancel;
    SetLength(Cfg.Hooks, 2);
    Cfg.Hooks[0] := TurnHook;
    Cfg.Hooks[1] := LastingHook;
    NoteSessionMode(Chat, pmBuild);
    Fg := MakeLoopDispatcher(Cfg);
    AssertTrue(Supports(Fg, IBackgroundableDispatcher, Able), 'the loop''s dispatcher can serve a job');
    Bg := Able.ForBackground('sh-test01', Job.IsStopped, Job.Note);
    AssertTrue(Bg <> nil, 'and gives a dispatcher for it');

    { ---- a call works, is recorded; the turn's things are not used ---- }
    Res := Bg.DispatchTool('probe_read', '{"q":"one"}', Err);
    AssertEq(Res, 'read-ok', 'a call from the background works');
    AssertTrue((Job.Notes.Count = 1) and (Pos('probe_read {"q":"one"} => ok: 7 chars', Job.Notes[0]) = 1),
               'and is on the job''s record: ' + Job.Notes.Text);
    AssertTrue(TurnHook.Before = 0, 'a hook that belongs to the turn is not called');
    AssertTrue((LastingHook.Before = 1) and (LastingHook.After = 1), 'a hook that outlives it is, before and after');
    LastingHook.CancelTool := 'probe_write';
    W0 := GWrites;
    Res := Bg.DispatchTool('probe_write', '{}', Err);
    AssertContains(Res, 'the lasting hook said no', 'that hook can still cancel a call');
    AssertTrue(GWrites = W0, 'which then does not run');
    AssertContains(Job.Notes[Job.Notes.Count - 1], '=> refused: ', 'and is recorded as refused');
    LastingHook.CancelTool := '';
    WriteLn('  ok: a background call works, is recorded, and meets the hooks that outlive the turn');

    { ---- rules, read at each call ---- }
    Rules('[{"tool":"probe_write","effect":"deny"}]');
    W0 := GWrites;
    Res := Bg.DispatchTool('probe_write', '{}', Err);
    AssertContains(Res, 'refused', 'a deny rule refuses a background call');
    AssertTrue(GWrites = W0, 'the tool did not run');
    Rules('[]');
    Res := Bg.DispatchTool('probe_write', '{}', Err);
    AssertEq(Res, 'write-ok', 'the rule taken away after the send: the call runs');
    Rules('[{"tool":"probe_read","effect":"deny"}]');
    Res := Bg.DispatchTool('probe_read', '{}', Err);
    AssertContains(Res, 'refused', 'a rule added after the send applies');
    Rules('[]');
    WriteLn('  ok: permission rules are the ones in force at each call');

    { ---- the chat's mode at each call ---- }
    NoteSessionMode(Chat, pmPlan);
    W0 := GWrites;
    Res := Bg.DispatchTool('probe_write', '{}', Err);
    AssertContains(Res, 'needs build mode', 'the chat went to plan mode after the send: a changing tool is refused');
    AssertTrue(GWrites = W0, 'and did not run');
    AssertEq(Bg.DispatchTool('probe_read', '{}', Err), 'read-ok', 'a read-only tool still runs there');
    NoteSessionMode(Chat, pmBuild);
    AssertEq(Bg.DispatchTool('probe_write', '{}', Err), 'write-ok', 'back in build mode it runs');
    AssertTrue(SessionModeNow('a-chat-never-seen', pmPlan) = pmPlan, 'a chat with no turn yet: the mode it was given');
    WriteLn('  ok: the mode is the chat''s at each call -- plan mode after the send refuses a changing tool');

    { ---- a call that needs asking ---- }
    Rules('[{"tool":"probe_write","effect":"ask"}]');
    GBackgroundAsk := nil;
    W0 := GWrites;
    Res := Bg.DispatchTool('probe_write', '{}', Err);
    AssertContains(Res, 'refused', 'nobody to ask: refused');
    AssertContains(Res, 'nobody answered', 'and it says nobody answered');
    AssertTrue(GWrites = W0, 'not run');
    AssertTrue(Turn.Asked = 0, 'the turn''s asker is never used for a background call');
    GBackgroundAsk := Job.Ask;
    Job.AskAnswer := aaNobody;
    Res := Bg.DispatchTool('probe_write', '{}', Err);
    AssertContains(Res, 'refused', 'asked, unanswered: refused -- unanswered never means allowed');
    AssertTrue((Job.Asks = 1) and (Job.AskedJob = 'sh-test01') and (Job.AskedTool = 'probe_write'),
               'the question was put in the job''s name');
    AssertTrue(GWrites = W0, 'not run');
    Job.AskAnswer := aaDeny;
    Res := Bg.DispatchTool('probe_write', '{}', Err);
    AssertContains(Res, 'declined', 'denied: refused, saying so');
    AssertTrue(GWrites = W0, 'not run');
    Job.AskAnswer := aaAllowOnce;
    AssertEq(Bg.DispatchTool('probe_write', '{}', Err), 'write-ok', 'allowed once: that call runs');
    AssertTrue(Job.Asks = 3, 'asked each time so far');
    AssertEq(Bg.DispatchTool('probe_write', '{}', Err), 'write-ok', 'the next one is asked again');
    AssertTrue(Job.Asks = 4, 'asked again');
    Job.AskAnswer := aaAllowSession;
    AssertEq(Bg.DispatchTool('probe_write', '{}', Err), 'write-ok', 'allowed for this chat');
    Job.AskAnswer := aaDeny;
    AssertEq(Bg.DispatchTool('probe_write', '{}', Err), 'write-ok', 'and not asked again in it');
    AssertTrue(Job.Asks = 5, 'no further question');
    AssertTrue(Turn.Asked = 0, 'still never the turn''s asker');
    { one given earlier in the turn, for another tool }
    Rules('[{"tool":"probe_read","effect":"ask"}]');
    RememberSessionAllow(Chat, 'probe_read', ResourceOf('probe_read', '{}'));
    AssertEq(Bg.DispatchTool('probe_read', '{}', Err), 'read-ok',
             '"allow for this chat" given earlier in the turn is honoured for a background call');
    AssertTrue(Job.Asks = 5, 'without a question');
    ForgetSessionAllows(Chat);
    GBackgroundAsk := nil;
    Rules('[]');
    WriteLn('  ok: a call that needs asking goes to the job''s asker; nobody, no answer and "deny" all refuse; "for this chat" is remembered');

    { ---- stop ---- }
    Turn.StopTurn := True;   { the turn was stopped: nothing to the job }
    AssertEq(Bg.DispatchTool('probe_read', '{}', Err), 'read-ok',
             'the turn''s Stop does not stop a background script''s calls');
    AssertEq(Bg.DispatchTool('probe_poll', '{}', Err), 'not-told-to-stop',
             'a tool that polls for a stop is not told of the turn''s');
    AssertTrue(Turn.CancelAsked = 0, 'the turn''s Stop is not even looked at');
    AssertEq(Fg.DispatchTool('probe_poll', '{}', Err), 'told-to-stop',
             '(the turn''s own call is)');
    GSlowIn := False;
    GSlowSawStop := False;
    Slow := TSlowCaller.Create(True);
    Slow.Disp := Bg;
    Slow.FreeOnTerminate := False;
    Slow.Start;
    T0 := Now;
    while (not GSlowIn) and (MilliSecondsBetween(Now, T0) < 3000) do Sleep(10);
    Job.Stopped := True;
    Slow.WaitFor;
    AssertTrue(GSlowSawStop and (Slow.Res = 'slow-stopped'),
               'a call in flight sees the job''s stop where the tool polls for one: ' + Slow.Res);
    Slow.Free;
    W0 := GReads;
    Res := Bg.DispatchTool('probe_read', '{}', Err);
    AssertContains(Res, 'was stopped', 'a call after the stop is refused, saying why');
    AssertTrue(GReads = W0, 'and the tool does not run');
    AssertContains(Job.Notes[Job.Notes.Count - 1], 'refused: the job was stopped', 'recorded as such');
    AssertEq(Fg.DispatchTool('probe_read', '{}', Err), 'read-ok',
             'the turn''s own dispatcher is untouched by all of this');
    WriteLn('  ok: the turn''s Stop is nothing to the job; the job''s stop refuses every further call and reaches one in flight');
  finally
    GBackgroundAsk := nil;
    Rules('[]');
    Bg := nil;
    Fg := nil;
    Able := nil;
    TurnHook.Free;
    LastingHook.Free;
    Job.Free;
    Turn.Free;
    Reg.Free;
  end;
end;

{ ------------------------------------------------------------------ }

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

function TStandInContainer.Name: string; begin Result := 'stand-in container'; end;
function TStandInContainer.Describe: string; begin Result := 'test'; end;
procedure TStandInContainer.StartSession(const SessionId: string); begin end;
procedure TStandInContainer.CloseSession(const SessionId: string); begin end;

function TStandInContainer.Exec(const SessionId, Cmd, WorkDir: string;
  ExtraEnv: TStringList; out Output: string): Integer;
begin
  Result := RunOneShotWithEnv(Cmd, WorkDir, ExtraEnv, Output);
end;

type
  { The turn: one execute_code call through the loop's dispatcher. }
  TScriptCaller = class(TThread)
  public
    Disp: IToolDispatcher;
    Code, Res, Err: string;
  protected
    procedure Execute; override;
  end;

procedure TScriptCaller.Execute;
var
  O: TJsonObject;
begin
  O := TJsonObject.Create;
  try
    O.PutStr('lang', 'bash');
    O.PutStr('code', Code);
    Res := Disp.DispatchTool('execute_code', O.ToJSON, Err);
  finally
    O.Free;
  end;
end;

function WaitFile(const Path: string; Ms: Integer): Boolean;
var
  T0: TDateTime;
begin
  T0 := Now;
  while (not FileExists(Path)) and (MilliSecondsBetween(Now, T0) < Ms) do Sleep(20);
  Result := FileExists(Path);
end;

function WaitEnded(const Handle: string; Ms: Integer; out Info: TBgJobInfo): Boolean;
var
  T0: TDateTime;
begin
  T0 := Now;
  repeat
    if GetBackgroundJob(Handle, Info) and (Info.FinishedAt <> 0) then Exit(True);
    Sleep(20);
  until MilliSecondsBetween(Now, T0) >= Ms;
  Result := False;
end;

function ReadAll(const Path: string): string;
var
  L: TStringList;
begin
  Result := '';
  if not FileExists(Path) then Exit;
  L := TStringList.Create;
  try
    L.LoadFromFile(Path);
    Result := L.Text;
  finally
    L.Free;
  end;
end;

{ The one info file in $PASCLAW_HOME/run: the running script's channel. }
function RunInfoFile: string;
var
  SR: TSearchRec;
  Dir: string;
begin
  Result := '';
  Dir := IncludeTrailingPathDelimiter(GetHome) + 'run';
  if FindFirst(IncludeTrailingPathDelimiter(Dir) + '*', faAnyFile, SR) = 0 then
  try
    repeat
      if (SR.Attr and faDirectory) = 0 then Result := IncludeTrailingPathDelimiter(Dir) + SR.Name;
    until FindNext(SR) <> 0;
  finally
    FindClose(SR);
  end;
end;

function AskServer(Port: Integer; const Token, Name: string; out Connected: Boolean): string;
var
  C: TIdTCPClient;
begin
  Result := '';
  Connected := False;
  C := TIdTCPClient.Create(nil);
  try
    C.Host := '127.0.0.1';
    C.Port := Port;
    C.ConnectTimeout := 1500;
    C.ReadTimeout := 5000;
    try
      C.Connect;
      Connected := True;
      C.IOHandler.WriteLn('{"token":"' + Token + '","name":"' + Name + '","args":{}}');
      Result := C.IOHandler.ReadLn;
    except
      on E: Exception do Result := 'EXC ' + E.Message;
    end;
  finally
    C.Free;
  end;
end;

procedure TestScript(const Route, What: string; Container: Boolean; const PasclawBin: string);
var
  Reg: TToolRegistry;
  Coord: TBackgroundSpawnCoordinator;
  Ctx: TSubagentContext;
  Specs: TSubagentSpecArray;
  Cfg: TToolLoopConfig;
  Disp: IToolDispatcher;
  Caller: TScriptCaller;
  Dir, Mark, Go, Info, InfoText, Token, Said: string;
  Port, R0, W0, St: Integer;
  Handles: TStringArray;
  Msg, H: string;
  Done: TBgJobInfo;
  O: TJsonObject;
  Connected: Boolean;
  Jobs: TBgJobInfoArray;
  i: Integer;
begin
  Dir := IncludeTrailingPathDelimiter(GetHome) + 'ws-' + Route + IntToStr(Ord(Container));
  ForceDirectories(Dir);
  Mark := Dir + PathDelim + 'first-done';
  Go := Dir + PathDelim + 'go';
  DeleteFile(Mark);
  DeleteFile(Go);
  ExecuteCodeToolRoute := Route;
  ExecuteCodeToolBin := PasclawBin;
  if Container then SetActiveShellBackend(TStandInContainer.Create);
  Reg := TToolRegistry.Create;
  RegisterShellTool(Reg);
  RegisterExecuteCodeTool(Reg);
  AddTool(Reg, 'probe_read', @ProbeRead, tcReadOnly);
  AddTool(Reg, 'probe_write', @ProbeWrite, tcMutating);
  Ctx := Default(TSubagentContext);
  Ctx.ParentRegistry := Reg;
  SetLength(Specs, 0);
  Coord := RegisterBackgroundSpawnTools(Reg, Ctx, Specs);
  Coord.SetKey(Chat);
  try
    Rules('[]');
    NoteSessionMode(Chat, pmBuild);
    Cfg := Default(TToolLoopConfig);
    Cfg.Registry := Reg;
    Cfg.Mode := pmBuild;
    Cfg.Model := 'fake';
    Cfg.SteeringKey := Chat;
    Cfg.BackgroundDrainKey := Chat;
    Disp := MakeLoopDispatcher(Cfg);
    R0 := GReads;
    W0 := GWrites;
    Caller := TScriptCaller.Create(True);
    Caller.Disp := Disp;
    Caller.FreeOnTerminate := False;
    Caller.Code :=
      'printf "before: "; tool probe_read ''{"n":1}''; echo' + #10 +
      'touch "' + Mark + '"' + #10 +
      'while [ ! -f "' + Go + '" ]; do sleep 0.05; done' + #10 +
      'printf "after-read: "; tool probe_read ''{"n":2}''; echo' + #10 +
      'printf "after-write: "; tool probe_write ''{"n":3}''; echo' + #10 +
      'echo script-end';
    Caller.Start;
    try
      if not WaitFile(Mark, 20000) then
      begin
        Fail_(What + ': the script never made its first call');
        with TFileStream.Create(Go, fmCreate) do Free;
        Caller.WaitFor;
        WriteLn('    the call said: ', Copy(Caller.Res, 1, 600), ' / ', Copy(Caller.Err, 1, 600));
        Exit;
      end;
      AssertTrue(GReads = R0 + 1, What + ': the first tool call ran while the turn waited');
      Info := RunInfoFile;
      AssertTrue(Info <> '', What + ': the channel''s info file is there while the script runs');
      InfoText := ReadAll(Info);
      O := TJsonObject.Parse(InfoText);
      Port := 0;
      Token := '';
      if O <> nil then
      begin
        Port := O.GetInt('port', 0);
        Token := O.GetStr('token', '');
        O.Free;
      end;
      AssertTrue((Port > 0) and (Token <> ''), What + ': with a port and a token: ' + InfoText);

      AssertTrue(DetachBackgroundJobs(Chat, '', Handles, Msg) = bdoDetached, What + ': sent to the background: ' + Msg);
      H := '';
      if Length(Handles) > 0 then H := Handles[0];
      Caller.WaitFor;
      Said := Caller.Res;
      AssertContains(Said, 'still running in the background as job ' + H, What + ': the call came back');
      AssertContains(Said, 'Its `tool` calls keep working there', What + ': the model is told its tool calls go on');
      AssertNotContains(Said, 'refused from now on', What + ': and not that they are refused');
      AssertEq(ReadAll(Info), InfoText, What + ': the same channel after the send: same port, same token');
      { a wrong token is still refused, the right one still served }
      AssertContains(AskServer(Port, 'not-the-token', 'probe_read', Connected), 'invalid token',
                     What + ': a wrong token is refused');
      AssertTrue(GReads = R0 + 1, What + ': and ran nothing');

      with TFileStream.Create(Go, fmCreate) do Free;
      AssertTrue(WaitEnded(H, 30000, Done), What + ': the script finished');
      AssertEq(Done.State, 'done', What + ': done: ' + Done.ErrMsg);
      AssertContains(Done.ResultText, 'before: read-ok', What + ': the call before the send');
      AssertContains(Done.ResultText, 'after-read: read-ok', What + ': a call after the send works');
      AssertContains(Done.ResultText, 'after-write: write-ok', What + ': and one that changes something');
      AssertContains(Done.ResultText, 'script-end', What + ': to its end');
      AssertTrue((GReads = R0 + 2) and (GWrites = W0 + 1), What + ': the tools really ran');
      AssertTrue(Done.ToolCallCount = 2, What + ': the job''s record has the two calls made from the background, got ' +
                 IntToStr(Done.ToolCallCount));
      AssertContains(Done.ToolCalls, '"name":"probe_read"', What + ': the read');
      AssertContains(Done.ToolCalls, '"name":"probe_write"', What + ': the write');
      AssertContains(Done.ToolCalls, '"outcome":"ok: ', What + ': and how they ended');
      AssertNotContains(Done.ToolCalls, Token, What + ': nothing with the token in it');
      AssertNotContains(Done.ResultText, Token, What + ': nor in the output');
      { the view's JSON }
      O := nil;
      if HandleBackgroundRoute('GET', '/v1/background/' + H, '', St, Msg) then O := TJsonObject.Parse(Msg);
      AssertTrue((O <> nil) and (O.GetInt('tool_call_count', -1) = 2), What + ': the Background view is given the count: ' + Copy(Msg, 1, 300));
      AssertTrue((O <> nil) and O.Has('tool_calls') and (Pos('probe_write', Msg) > 0), What + ': and the calls');
      AssertNotContains(Msg, Token, What + ': without the token');
      O.Free;
      { the channel went with the job }
      AssertTrue(not FileExists(Info), What + ': the info file is gone once the job ended');
      AssertTrue(RunInfoFile = '', What + ': nothing left in run/');
      AskServer(Port, Token, 'probe_read', Connected);
      AssertTrue(not Connected, What + ': and the port is closed');
      AssertTrue(GReads = R0 + 2, What + ': nothing ran after the end');
      Coord.DrainFinishedBlock(16384, Chat);
    finally
      with TFileStream.Create(Go, fmCreate) do Free;
      Caller.WaitFor;
      Caller.Free;
    end;

    { ---- a stopped job whose script cannot be killed: calls refused ---- }
    if Container then
    begin
      DeleteFile(Mark);
      DeleteFile(Go);
      R0 := GReads;
      Caller := TScriptCaller.Create(True);
      Caller.Disp := Disp;
      Caller.FreeOnTerminate := False;
      Caller.Code :=
        'touch "' + Mark + '"' + #10 +
        'while [ ! -f "' + Go + '" ]; do sleep 0.05; done' + #10 +
        'tool probe_read ''{"n":9}'' > "' + Dir + PathDelim + 'after-stop.txt" 2>&1' + #10 +
        'echo rc=$? >> "' + Dir + PathDelim + 'after-stop.txt"';
      Caller.Start;
      try
        AssertTrue(WaitFile(Mark, 20000), What + ': the second script runs');
        AssertTrue(DetachBackgroundJobs(Chat, '', Handles, Msg) = bdoDetached, What + ': sent away: ' + Msg);
        H := Handles[0];
        Caller.WaitFor;
        AssertTrue(CancelBackgroundJob(H, Msg) = bcoAdvisory, What + ': stopped (not killable here): ' + Msg);
        DeleteFile(Dir + PathDelim + 'after-stop.txt');
        with TFileStream.Create(Go, fmCreate) do Free;
        AssertTrue(WaitEnded(H, 30000, Done), What + ': it ran out');
        Said := ReadAll(Dir + PathDelim + 'after-stop.txt');
        AssertContains(Said, 'was stopped', What + ': a tool call after the stop is refused, in one clear line');
        AssertNotContains(Said, 'rc=0', What + ': and fails for the script');
        AssertTrue(GReads = R0, What + ': the tool did not run');
      finally
        with TFileStream.Create(Go, fmCreate) do Free;
        Caller.WaitFor;
        Caller.Free;
      end;
    end
    else
    begin
      { ---- deleting the chat stops its scripts ---- }
      DeleteFile(Mark);
      DeleteFile(Go);
      Caller := TScriptCaller.Create(True);
      Caller.Disp := Disp;
      Caller.FreeOnTerminate := False;
      Caller.Code := 'touch "' + Mark + '"' + #10 + 'sleep 30' + #10 + 'echo never';
      Caller.Start;
      try
        AssertTrue(WaitFile(Mark, 20000), What + ': a long script runs');
        AssertTrue(DetachBackgroundJobs(Chat, '', Handles, Msg) = bdoDetached, What + ': sent away');
        H := Handles[0];
        Caller.WaitFor;
        AssertTrue(StopBackgroundScriptsOfSession('some-other-chat') = 0, What + ': another chat''s deletion touches nothing');
        AssertTrue(GetBackgroundJob(H, Done) and (Done.State = 'running'), What + ': still running');
        AssertTrue(StopBackgroundScriptsOfSession(Chat) = 1, What + ': its own chat deleted: the script is stopped');
        AssertTrue(WaitEnded(H, 10000, Done) and (Done.State = 'cancelled'), What + ': cancelled: ' + Done.State);
        AssertTrue(RunInfoFile = '', What + ': and its channel is gone');
      finally
        Caller.WaitFor;
        Caller.Free;
      end;
    end;
    Jobs := ListBackgroundJobs;
    for i := 0 to High(Jobs) do
      AssertTrue(Jobs[i].State <> 'running', What + ': no job left running: ' + Jobs[i].Handle);
  finally
    Disp := nil;
    if Container then SetActiveShellBackend(nil);
    ExecuteCodeToolRoute := '';
    ExecuteCodeToolBin := '';
    Reg.Free;
  end;
  WriteLn('  ok: ', What, ': tool calls work after the send, are on the job''s record, and the channel goes with the job');
end;

var
  Bin: string;
begin
  WriteLn('bg_script_tools_tests');
  TestDispatcher;
  {$IFDEF UNIX}
  Bin := ParamStr(1);
  if (Bin <> '') and FileExists(Bin) then
    TestScript('binary', 'through this executable (pasclaw __tool)', False, ExpandFileName(Bin))
  else
    WriteLn('  skip: no pasclaw binary given -- the executable route is not run');
  TestScript('client', 'through the script''s own client', False, '');
  TestScript('client', 'in a stand-in container, through the script''s own client', True, '');
  {$ELSE}
  WriteLn('  skip: the scripts are POSIX shell');
  {$ENDIF}
  if Failures > 0 then
  begin
    WriteLn('bg_script_tools_tests: ', Failures, ' FAILED');
    Halt(1);
  end;
  WriteLn('bg_script_tools_tests: OK');
end.
