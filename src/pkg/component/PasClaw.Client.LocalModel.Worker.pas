(*
  PasClaw.Client.LocalModel.Worker - serves the loaded model to a gateway
  as a relay worker (docs/providers-relay.md, docs/local-models.md).

  The gateway keeps the agent loop, the tools, the sessions and compaction;
  this is only where the model's text comes from. The worker asks the
  gateway for its relay-only token (GET /v1/relay/worker-token, with the
  user's token), and with that opens GET /v1/relay/poll with the model's id
  as its one capability, and for each
  request the gateway sends: has the host generate a reply (text only -- the
  tools the gateway offers are not used) and posts it to
  /v1/relay/respond/<id>. A request it cannot answer gets an {"error": ...}
  so the gateway can fall back at once instead of waiting out its timeout.

  One request at a time: the model is one. The gateway holds the rest.
  When the connection ends the worker waits 1, 2, 4 ... 30 seconds and
  connects again, until Stop. Stop cuts the poll, ends the generation in
  hand and waits for the thread.

  HTTP is PasClaw.Client.Api's (Indy under FPC, the platform's own stack
  under Delphi), so this unit and its test run on Linux with the echo engine.
*)
unit PasClaw.Client.LocalModel.Worker;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes, SyncObjs,
  PasClaw.Client.Api,
  PasClaw.Client.LocalModel,
  PasClaw.Client.LocalModel.Host;

type
  TLocalWorkerState = (lwStopped, lwConnecting, lwOnline, lwWorking, lwWaiting);

  TLocalWorkerStatus = record
    State: TLocalWorkerState;
    WorkerId: string;
    ModelId: string;
    Gateway: string;
    Served: Integer;        { requests answered }
    Failed: Integer;        { requests answered with an error }
    Connects: Integer;      { times the poll was opened }
    LastError: string;      { why the connection last ended or a request failed }
    RetryMs: Integer;       { while waiting: how long before the next try }
    Scoped: Boolean;        { connected with the gateway's relay-only token }
    Current: string;        { the request in hand }
    LastTokens: Integer;
    LastReplyPerSec: Double;
  end;

  TLocalRelayWorker = class
  private
    FHost: TLocalModelHost;
    FNonce: Integer;              { this worker object's part of the id }
    FSerial: Integer;             { the connection's part }
    FMain: TPasClawClient;        { the user's token: asks for the relay's }
    FClient: TPasClawClient;      { the relay's token: polls and answers }
    FLock: TCriticalSection;
    FStatus: TLocalWorkerStatus;
    FThread: TThread;
    FStopping: Boolean;
    FBuffer: string;
    procedure Data(const Text_: string; var Stop: Boolean);
    procedure Handle(const Frame: string);
    procedure SetState(S: TLocalWorkerState);
    procedure Loop;
  public
    (* Shortens the waits between connections: tests only. *)
    BackoffScale: Double;
    constructor Create(AHost: TLocalModelHost);
    destructor Destroy; override;
    (* Connect to the gateway at BaseURL as WorkerId, offering the model
       the host has loaded. False when it is already running or no model is
       ready. *)
    function Start(const BaseURL, Token, WorkerId: string): Boolean;
    procedure Stop;
    function Running: Boolean;
    function Status: TLocalWorkerStatus;
  end;

function LocalWorkerStateText(const S: TLocalWorkerStatus): string;
(* "studio-<computer>": what the gateway's Relay page shows. *)
function LocalWorkerDefaultId(const Computer: string): string;

implementation

uses
  DateUtils;

type
  TWorkerThread = class(TThread)
  private
    FWorker: TLocalRelayWorker;
  protected
    procedure Execute; override;
  end;

procedure TWorkerThread.Execute;
begin
  FWorker.Loop;
end;

function LocalWorkerStateText(const S: TLocalWorkerStatus): string;
begin
  case S.State of
    lwStopped:
      if S.LastError <> '' then Result := 'Stopped: ' + S.LastError
      else Result := 'Not serving';
    lwConnecting: Result := 'Connecting to ' + S.Gateway + '...';
    lwOnline: Result := 'Serving ' + S.ModelId + ' to ' + S.Gateway;
    lwWorking: Result := 'Answering a request';
  else
    Result := 'Connection lost (' + S.LastError + '). Trying again in ' +
      IntToStr((S.RetryMs + 999) div 1000) + ' s';
  end;
end;

function LocalWorkerDefaultId(const Computer: string): string;
var
  I: Integer;
  C: string;
begin
  C := '';
  for I := 1 to Length(Computer) do
    if CharInSet(Computer[I], ['A'..'Z', 'a'..'z', '0'..'9', '-', '_']) then
      C := C + LowerCase(Computer[I]);
  if C = '' then C := 'desktop';
  Result := 'studio-' + Copy(C, 1, 40);
end;

{ TLocalRelayWorker }

constructor TLocalRelayWorker.Create(AHost: TLocalModelHost);
begin
  inherited Create;
  FHost := AHost;
  FLock := TCriticalSection.Create;
  FStatus.State := lwStopped;
  BackoffScale := 1;
  { told apart from a Studio that was closed a moment ago and its
    connections, which the gateway may not have noticed ending yet }
  FNonce := Integer((Trunc(Frac(Now) * 86400000.0) xor (NativeInt(Self) shr 4)) and $FFFF);
end;

destructor TLocalRelayWorker.Destroy;
begin
  Stop;
  FreeAndNil(FLock);
  inherited;
end;

procedure TLocalRelayWorker.SetState(S: TLocalWorkerState);
begin
  FLock.Acquire;
  try
    FStatus.State := S;
  finally
    FLock.Release;
  end;
end;

function TLocalRelayWorker.Status: TLocalWorkerStatus;
begin
  FLock.Acquire;
  try
    Result := FStatus;
  finally
    FLock.Release;
  end;
end;

function TLocalRelayWorker.Running: Boolean;
begin
  Result := FThread <> nil;
end;

function TLocalRelayWorker.Start(const BaseURL, Token, WorkerId: string): Boolean;
var
  H: TLocalHostStatus;
  T: TWorkerThread;
begin
  Result := False;
  if FThread <> nil then Exit;
  H := FHost.Status;
  if not FHost.Ready or (H.ModelId = '') or (Trim(BaseURL) = '') then Exit;
  FMain := TPasClawClient.Create(Trim(BaseURL));
  FMain.Token := Token;
  FMain.TimeoutMs := 15000;
  FClient := TPasClawClient.Create(Trim(BaseURL));
  FClient.TimeoutMs := 20000;
  FStopping := False;
  FBuffer := '';
  FLock.Acquire;
  try
    FStatus.State := lwConnecting;
    FStatus.WorkerId := WorkerId;
    FStatus.ModelId := H.ModelId;
    FStatus.Gateway := FClient.BaseURL;
    FStatus.Served := 0;
    FStatus.Failed := 0;
    FStatus.Connects := 0;
    FStatus.LastError := '';
    FStatus.RetryMs := 0;
    FStatus.Current := '';
    FStatus.LastTokens := 0;
    FStatus.LastReplyPerSec := 0;
  finally
    FLock.Release;
  end;
  FClient.BeginRelay;
  T := TWorkerThread.Create(True);
  T.FWorker := Self;
  FThread := T;
  T.Start;
  Result := True;
end;

procedure TLocalRelayWorker.Stop;
var
  Waited: Integer;
begin
  if FThread = nil then Exit;
  FStopping := True;
  (* The generation first: the poll's thread is inside it when working.
     Then a moment for that request to be answered -- with an error, which
     lets the gateway fall back at once instead of waiting out its timeout
     for a worker that has gone -- before the connection is cut. *)
  FHost.Cancel;
  Waited := 0;
  while (Status.State = lwWorking) and (Waited < 5000) do
  begin
    Sleep(20);
    Inc(Waited, 20);
  end;
  FClient.CancelRelay;
  FClient.CancelAll;
  FMain.CancelAll;
  FThread.WaitFor;
  FreeAndNil(FThread);
  FreeAndNil(FClient);
  FreeAndNil(FMain);
  FLock.Acquire;
  try
    FStatus.State := lwStopped;
    FStatus.Current := '';
    FStatus.LastError := '';
    FStatus.RetryMs := 0;
  finally
    FLock.Release;
  end;
end;

procedure TLocalRelayWorker.Loop;
var
  Attempt, WaitMs, Slept: Integer;
  Started: TDateTime;
  Err, Scoped: string;
begin
  Attempt := 0;
  while not FStopping do
  begin
    SetState(lwConnecting);
    (* The gateway's relay-only token, asked for with the user's own: the
       worker then holds a token that opens /v1/relay/* and nothing else.
       The gateway makes a new one each time it starts, so it is asked for
       on every connection -- which also says, before the poll that says
       nothing until there is work, whether the address and the user's
       token are right. A gateway with no token set answers with one too. *)
    Err := '';
    Scoped := '';
    if not FMain.RelayWorkerToken(Scoped, Err) then
    begin
      if Err = '' then Err := 'the gateway did not answer';
    end
    else if Scoped <> '' then
      FClient.Token := Scoped
    else
      FClient.Token := FMain.Token;
    if (Err = '') and not FStopping then
    begin
      FClient.BeginRelay;
      if FStopping then Break;
      FLock.Acquire;
      try
        FStatus.State := lwOnline;
        FStatus.Scoped := FClient.Token <> FMain.Token;
        Inc(FStatus.Connects);
        FStatus.LastError := '';
      finally
        FLock.Release;
      end;
      Started := Now;
      FBuffer := '';
      (* A new id for every connection. The gateway knows a worker by its
         id alone and forgets it when the connection that registered it
         ends -- which it notices up to a second late. A worker that came
         back under the same id inside that second would be forgotten by
         the old connection's goodbye and then wait for work for ever. *)
      Inc(FSerial);
      FClient.RelayPoll(Status.WorkerId + '-' + LowerCase(IntToHex(FNonce, 4)) +
        '-' + IntToStr(FSerial), Status.ModelId, Data);
      if FStopping then Break;
      Err := FClient.LastError;
      if Err = '' then Err := 'the connection ended';
      { a connection that held is a good one: start the waits over }
      if SecondsBetween(Now, Started) >= 30 then Attempt := 0;
    end;
    if FStopping then Break;
    Inc(Attempt);
    WaitMs := Trunc(RelayBackoffMs(Attempt) * BackoffScale);
    FLock.Acquire;
    try
      FStatus.State := lwWaiting;
      FStatus.LastError := Err;
      FStatus.RetryMs := WaitMs;
      FStatus.Current := '';
    finally
      FLock.Release;
    end;
    Slept := 0;
    while (Slept < WaitMs) and not FStopping do
    begin
      Sleep(50);
      Inc(Slept, 50);
      FLock.Acquire;
      try
        FStatus.RetryMs := WaitMs - Slept;
      finally
        FLock.Release;
      end;
    end;
  end;
end;

procedure TLocalRelayWorker.Data(const Text_: string; var Stop: Boolean);
var
  Frames: TLocalStrings;
  I: Integer;
begin
  Frames := RelayTakeFrames(FBuffer, Text_);
  for I := 0 to High(Frames) do
  begin
    if FStopping then Break;
    Handle(Frames[I]);
  end;
  Stop := FStopping;
end;

procedure TLocalRelayWorker.Handle(const Frame: string);
var
  Req: TLocalRelayRequest;
  Text, Err, PostErr, Body, Reason: string;
  Stats: TLocalGenStats;
  Ok: Boolean;
  PP, TG: Double;
begin
  if not ParseRelayRequest(Frame, Req) then Exit;
  FLock.Acquire;
  try
    FStatus.State := lwWorking;
    FStatus.Current := Req.Id;
  finally
    FLock.Release;
  end;
  Ok := FHost.Run(Req.Msgs, Req.MaxTokens, Req.Temperature, 'Request',
    Text, Stats, Err);
  if Ok and (Trim(Text) = '') then
  begin
    Ok := False;
    Err := 'the model produced no text';
  end;
  if Ok then
  begin
    (* An answer that ran into its token limit is still the answer. Said to
       be "length", the gateway's loop takes a turn with no tool call for a
       tool call that was cut off and asks again, twice, with a note about
       writing files -- which a model that is given no tools cannot act on,
       and which triples the wait. So it is reported as finished. *)
    Reason := Stats.FinishReason;
    if SameText(Reason, 'length') then Reason := 'stop';
    Body := RelayAnswerJSON(Text, Reason, Stats.PromptTokens, Stats.ReplyTokens);
  end
  else
  begin
    if Err = 'cancelled' then Err := 'the local model was stopped';
    Body := RelayErrorJSON('local model ' + Req.Model + ': ' + Err);
  end;
  PostErr := '';
  if not FClient.RelayRespond(Req.Id, Body, PostErr) then
  begin
    Ok := False;
    if Err = '' then Err := 'the answer could not be sent: ' + PostErr;
  end;
  LocalSpeeds(LocalPromptRead(Stats), Stats.ReplyTokens, Stats.FirstTokenMs,
    Stats.TotalMs, PP, TG);
  FLock.Acquire;
  try
    if Ok then
    begin
      Inc(FStatus.Served);
      FStatus.LastTokens := Stats.ReplyTokens;
      FStatus.LastReplyPerSec := TG;
      FStatus.LastError := '';
    end
    else
    begin
      Inc(FStatus.Failed);
      FStatus.LastError := Err;
    end;
    FStatus.Current := '';
    if FStatus.State = lwWorking then FStatus.State := lwOnline;
  finally
    FLock.Release;
  end;
end;

end.
