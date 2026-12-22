(*
  PasClaw.Client.Computer - a client offers the computer it runs on to the
  gateway's screen_* tools ("Let PasClaw use this computer" in Studio,
  "This computer" in the FMX Desktop).

  PasClaw may run on one machine and the person sit at another, chatting
  through Studio. With this on, the agent's screen_capture, screen_click,
  screen_type... work THIS computer: the gateway sends each one over its
  desktop event feed (PasClaw.Desktop.Computer), this does it here and
  sends the answer back.

    feed     a thread on GET /v1/desktop/events?passive=1&computer=look|act
             &computer_name=<name> (PasClaw.Client.Api.WatchEvents), back
             on after a drop, which queues every computer_request named
             for it;
    worker   one request at a time: PasClaw.ComputerUse.Act's
             CUPerformJSON -- the hard floors, the takeover pause, the
             question, the action, the same code the gateway runs for its
             own screen -- against this machine's screen, then POST
             /v1/desktop/computer/<id>.

  Asked HERE, of the person at this computer: the host (Studio or the
  Desktop, through PasClaw.Client.ComputerStrip) shows the
  question (ShowAsk) and passes the answer back (Answer): allow once,
  allow for this chat, or deny. Nobody answering in AskTimeoutMs is a no.

  "Look" refuses every request that acts, whatever the gateway sends.
  StopCurrentRun -- Studio's Esc pressed twice -- refuses everything more
  from the turn that was using the computer, and answers a question that
  is up with no.

  UI-free: no FMX, no forms, so it builds with Free Pascal too and its
  e2e test drives a real gateway with it (src/tests/computer_client_e2e).
*)
unit PasClaw.Client.Computer;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes, SyncObjs,
  PasClaw.Platform.Screen,
  PasClaw.ComputerUse.Act,
  PasClaw.Client.Api;

type
  TComputerLevel = (clOff, clLook, clAct);
  TComputerAnswerKind = (caDeny, caOnce, caSession);

  (* What the host provides. Every method is called from one of this
     unit's threads: the host marshals to its UI (TThread.Queue). *)
  TComputerHost = class
  public
    { Show the question; the host calls TComputerClient.Answer with the
      person's answer. }
    procedure ShowAsk(const Question: string); virtual; abstract;
    { The question is over (answered, timed out, or stopped). }
    procedure HideAsk; virtual; abstract;
    { The agent started (Active) or finished a request on this computer. }
    procedure Busy(Active: Boolean; const Doing: string); virtual;
    { The connection, for the Settings page. }
    procedure State(const Text: string; Connected: Boolean); virtual;
    (* How long ago, in milliseconds, the PERSON last pressed a key (not
       a key the agent sent); -1 when the host cannot tell. With it, a
       pointer that moved at all while the agent works is a takeover, not
       only one that moved past the deadzone. *)
    function PersonKeyAgeMs: Int64; virtual;
  end;

  TComputerClient = class
  private
    FHost: TComputerHost;
    FBackend: TScreenBackend;
    FLock: TCriticalSection;
    FFeed, FWorker: TThread;
    FQueue: TStringList;
    FQueueSignal: TEvent;
    FAnswered: TEvent;
    FAnswer: TComputerAnswerKind;
    FAllowed: TStringList;          { conv + #1 + tool, "allow for this chat" }
    FStoppedRun: string;
    FCurrentRun: string;
    FCurrentConv: string;     { its conversation (the session id) }
    FKeysUntil: TDateTime;
    FBaseURL, FToken, FName: string;
    FLevel: TComputerLevel;
    FStopping: Boolean;       { Stop is under way: whatever runs ends now }
    FComputerId: string;
    FAskTimeoutMs: Integer;
    procedure Enqueue(const Raw: string);
    function Dequeue(out Raw: string): Boolean;
    procedure Handle(const Raw: string);
    function Post(const Id, Body: string; out Err: string): Boolean;
  public
    constructor Create(AHost: TComputerHost; ABackend: TScreenBackend = nil);
    destructor Destroy; override;
    { (Re)connect and offer this computer at Level; clOff stops. }
    procedure Start(const BaseURL, Token, Name: string; Level: TComputerLevel);
    procedure Stop;
    { The person's answer to the question ShowAsk put up. Any thread. }
    procedure Answer(Kind: TComputerAnswerKind);
    { Esc Esc: the turn using this computer gets no more from it. }
    procedure StopCurrentRun;
    { The turn using (or that last used) this computer; '' none. }
    function CurrentRun: string;
    { the conversation of the turn last served (the gateway's session id) }
    function CurrentConv: string;
    { Is the agent typing or pressing keys right now? Then an Esc the host
      sees is the agent's, not the person's. }
    function AgentKeyboardBusy: Boolean;
    { The id the gateway gave this offer ('' until connected). }
    function ComputerId: string;
    function Level: TComputerLevel;
    property AskTimeoutMs: Integer read FAskTimeoutMs write FAskTimeoutMs;
  end;

{ A name for this computer to offer itself under: its host name. }
function ThisComputerName: string;

type
  TComputerStrings = array of string;

(* Esc pressed twice: which of a client's own running chats to stop, as
   their Stop button would. Keys[i] is a chat with a turn running and
   Sessions[i] the gateway session that turn went to; Conv is the
   conversation of the turn the computer was serving (CurrentConv).
   Every running chat on that conversation is stopped, whatever kind of
   chat it is; a chat on another conversation goes on (it was not the
   turn using the computer), and with no conversation known, or a chat
   with no session, nothing is stopped. Session ids compare without
   regard to case, as the gateway's do. *)
function ComputerStopTargets(const Keys, Sessions: array of string;
  const Conv: string): TComputerStrings;

implementation

uses
  DateUtils,
  {$IFDEF MSWINDOWS}{$IFDEF FPC}Windows,{$ELSE}Winapi.Windows,{$ENDIF}{$ENDIF}
  {$IFNDEF FPC}System.IOUtils,{$ENDIF}
  PasClaw.JSON;

procedure TComputerHost.Busy(Active: Boolean; const Doing: string);
begin
end;

procedure TComputerHost.State(const Text: string; Connected: Boolean);
begin
end;

function TComputerHost.PersonKeyAgeMs: Int64;
begin
  Result := -1;
end;

function ComputerStopTargets(const Keys, Sessions: array of string;
  const Conv: string): TComputerStrings;
var
  I, N: Integer;
begin
  Result := nil;
  if Conv = '' then Exit;        { and so a chat with no session never matches }
  N := 0;
  SetLength(Result, Length(Keys));
  for I := 0 to High(Keys) do
    if (I <= High(Sessions)) and SameText(Sessions[I], Conv) then
    begin
      Result[N] := Keys[I];
      Inc(N);
    end;
  SetLength(Result, N);
end;

function ThisComputerName: string;
{$IFDEF MSWINDOWS}
var
  Buf: array[0..255] of Char;
  N: DWORD;
{$ENDIF}
begin
  Result := '';
  {$IFDEF MSWINDOWS}
  N := Length(Buf);
  if GetComputerName(@Buf[0], N) then SetString(Result, PChar(@Buf[0]), N);
  {$ENDIF}
  if Result = '' then Result := GetEnvironmentVariable('COMPUTERNAME');
  if Result = '' then Result := GetEnvironmentVariable('HOSTNAME');
  if Result = '' then Result := 'this computer';
end;

{ ---- the feed ---- }

type
  TComputerFeed = class(TThread)
  private
    FOwner: TComputerClient;
    FApi: TPasClawClient;
    FApiLock: TCriticalSection;
    FWake: TEvent;
    FBaseURL, FToken, FName, FOffer: string;
    procedure OnEvent(const Ev: TDesktopEvent; var StopIt: Boolean);
  protected
    procedure Execute; override;
  public
    constructor Create(AOwner: TComputerClient; const ABaseURL, AToken, AName,
      AOffer: string);
    destructor Destroy; override;
    procedure Cancel;
  end;

  TComputerWorker = class(TThread)
  private
    FOwner: TComputerClient;
  protected
    procedure Execute; override;
  public
    constructor Create(AOwner: TComputerClient);
  end;

constructor TComputerFeed.Create(AOwner: TComputerClient; const ABaseURL,
  AToken, AName, AOffer: string);
begin
  FOwner := AOwner;
  FBaseURL := ABaseURL;
  FToken := AToken;
  FName := AName;
  FOffer := AOffer;
  FApiLock := TCriticalSection.Create;
  FWake := TEvent.Create(nil, True, False, '');
  inherited Create(False);
end;

destructor TComputerFeed.Destroy;
begin
  FWake.Free;
  FApiLock.Free;
  inherited Destroy;
end;

procedure TComputerFeed.Cancel;
begin
  Terminate;
  FWake.SetEvent;
  FApiLock.Acquire;
  try
    if FApi <> nil then FApi.CancelEvents;
  finally
    FApiLock.Release;
  end;
end;

procedure TComputerFeed.OnEvent(const Ev: TDesktopEvent; var StopIt: Boolean);
var
  O: TJsonObject;
  Id: string;
begin
  StopIt := Terminated;
  if StopIt then Exit;
  if Ev.EvType = 'hello' then
  begin
    Id := '';
    O := nil;
    try
      O := TJsonObject.Parse(Ev.Raw);
      if O <> nil then Id := O.GetStr('computer', '');
    except
    end;
    O.Free;
    FOwner.FLock.Acquire;
    try
      FOwner.FComputerId := Id;
    finally
      FOwner.FLock.Release;
    end;
    if Id = '' then
      FOwner.FHost.State('Connected, but this gateway does not take a computer ' +
        'from a client (it is older than this program).', False)
    else if FOffer = 'act' then
      FOwner.FHost.State('PasClaw can see and use this computer ("' + FName + '").', True)
    else
      FOwner.FHost.State('PasClaw can see this computer ("' + FName + '"), not use ' +
        'its mouse or keyboard.', True);
  end
  else if Ev.EvType = 'computer_request' then
    FOwner.Enqueue(Ev.Raw);
end;

procedure TComputerFeed.Execute;
var
  Api: TPasClawClient;
  Delay, Tries: Integer;
  Err: string;
begin
  Tries := 0;
  while not Terminated do
  begin
    Api := TPasClawClient.Create(FBaseURL);
    try
      Api.Token := FToken;
      Api.ComputerOffer := FOffer;
      Api.ComputerName := FName;
      Api.BeginEvents;
      FApiLock.Acquire;
      try
        FApi := Api;
      finally
        FApiLock.Release;
      end;
      if not Terminated then
        Api.WatchEvents(OnEvent);
      Err := Api.LastError;
    finally
      FApiLock.Acquire;
      try
        FApi := nil;
      finally
        FApiLock.Release;
      end;
      Api.Free;
    end;
    FOwner.FLock.Acquire;
    try
      FOwner.FComputerId := '';
    finally
      FOwner.FLock.Release;
    end;
    if Terminated then Break;
    Inc(Tries);
    Delay := 2;
    if Tries >= 2 then Delay := 5;
    if Tries >= 4 then Delay := 15;
    if Tries >= 6 then Delay := 30;
    if Err <> '' then
      FOwner.FHost.State(Format('Not connected to the gateway (%s). Trying again in %d s.',
        [Err, Delay]), False)
    else
      FOwner.FHost.State(Format('The gateway closed the connection. Trying again in %d s.',
        [Delay]), False);
    FWake.WaitFor(Cardinal(Delay * 1000));
  end;
end;

{ ---- the worker ---- }

constructor TComputerWorker.Create(AOwner: TComputerClient);
begin
  FOwner := AOwner;
  inherited Create(False);
end;

procedure TComputerWorker.Execute;
var
  Raw: string;
begin
  while not Terminated do
  begin
    if not FOwner.Dequeue(Raw) then
    begin
      FOwner.FQueueSignal.WaitFor(500);
      Continue;
    end;
    try
      FOwner.Handle(Raw);
    except
      { a request that could not be handled is not answered; the gateway
        says the computer did not answer }
    end;
  end;
end;

{ ---- the question, asked here ---- }

type
  TClientAsker = class(TCUAsker)
  public
    Owner: TComputerClient;
    Conv, Run: string;
    Level: TComputerLevel;    { what this computer offered when the request came }
    function Allow(const Req: TCURequest; const What: string;
      out Asked: Boolean; out Refusal: string): Boolean; override;
    procedure Injecting(On: Boolean); override;
    function Stopped(out Why: string): Boolean; override;
    function PersonInputSince(AgoMs: Int64): Boolean; override;
  end;

const
  OfferGoneSaid = 'Stopped: this computer is no longer offered to PasClaw as it was (the ' +
                  'PasClaw Studio or Desktop offering it was closed, or the person there ' +
                  'switched "use this computer" off or to look only). Nothing more was done.';
  EscEscSaid = 'Stopped: the person at this computer pressed Esc twice to stop the ' +
               'agent. Do not try again in this turn; ask them.';

(* Looked at between the steps of a batch and while a wait runs. Esc Esc:
   the turn gets nothing more from this computer, at once. And the offer
   itself: Studio closing, the switch turned off, or the level changed
   (Stop, which every one of those goes through) ends what is running
   before its next step -- an approved batch does not go on pressing keys
   on a computer that is no longer offered, and closing does not wait a
   minute for a screen_wait. *)
function TClientAsker.Stopped(out Why: string): Boolean;
var
  Esc, Gone: Boolean;
begin
  Owner.FLock.Acquire;
  try
    Esc := (Run <> '') and (Owner.FStoppedRun = Run);
    Gone := Owner.FStopping or (Owner.FLevel <> Level);
  finally
    Owner.FLock.Release;
  end;
  Result := Esc or Gone;
  if Esc then Why := EscEscSaid
  else if Gone then Why := OfferGoneSaid
  else Why := '';
end;

function TClientAsker.PersonInputSince(AgoMs: Int64): Boolean;
var
  Age: Int64;
begin
  Age := Owner.FHost.PersonKeyAgeMs;
  Result := (Age >= 0) and (Age <= AgoMs);
end;

procedure TClientAsker.Injecting(On: Boolean);
begin
  (* Only while keys really go out: the Escapes the agent itself sends are
     not the person's stop. A moment's tail after, for the keys still on
     their way through the input queue. *)
  Owner.FLock.Acquire;
  try
    if On then
      Owner.FKeysUntil := IncSecond(Now, 600)
    else
      Owner.FKeysUntil := IncMilliSecond(Now, 400);
  finally
    Owner.FLock.Release;
  end;
end;

function TClientAsker.Allow(const Req: TCURequest; const What: string;
  out Asked: Boolean; out Refusal: string): Boolean;
var
  Key, Question: string;
  Got: TWaitResult;
  Kind: TComputerAnswerKind;
  Stopped: Boolean;
begin
  Asked := False;
  Refusal := '';
  Key := Conv + #1 + Req.Tool;
  Owner.FLock.Acquire;
  try
    Result := (Conv <> '') and (Owner.FAllowed.IndexOf(Key) >= 0);
    Stopped := (Run <> '') and (Owner.FStoppedRun = Run);
  finally
    Owner.FLock.Release;
  end;
  if Stopped then
  begin
    Refusal := EscEscSaid;
    Exit(False);
  end;
  if Result then Exit;
  if Req.Verb = cvCapture then
    Question := 'PasClaw wants to take a screenshot of ' + What + ' and send it to the model.'
  else if Req.Verb = cvRead then
    Question := 'PasClaw wants to ' + What + ' on this computer, and send that text to the model.'
  else if Req.Verb = cvWait then
    Question := 'PasClaw wants to ' + What + ' on this computer. Nothing of it is sent anywhere.'
  else
    Question := 'PasClaw wants to ' + What + ' on this computer.';
  Owner.FAnswered.ResetEvent;
  Owner.FHost.ShowAsk(Question);
  Got := Owner.FAnswered.WaitFor(Cardinal(Owner.FAskTimeoutMs));
  Owner.FHost.HideAsk;
  Owner.FLock.Acquire;
  try
    Kind := Owner.FAnswer;
    Stopped := (Run <> '') and (Owner.FStoppedRun = Run);
  finally
    Owner.FLock.Release;
  end;
  { they answered with this mouse: the pointer is let come to rest }
  Asked := True;
  if Stopped then
  begin
    Refusal := EscEscSaid;
    Exit(False);
  end;
  if Got <> wrSignaled then
  begin
    Refusal := Format('Refused: nobody answered the question on this computer within ' +
               '%d s, so the answer is no.', [Owner.FAskTimeoutMs div 1000]);
    Exit(False);
  end;
  case Kind of
    caOnce: Result := True;
    caSession:
      begin
        Result := True;
        if Conv <> '' then
        begin
          Owner.FLock.Acquire;
          try
            if Owner.FAllowed.IndexOf(Key) < 0 then Owner.FAllowed.Add(Key);
          finally
            Owner.FLock.Release;
          end;
        end;
      end;
  else
    Refusal := 'Refused: the person at this computer said no.';
    Result := False;
  end;
end;

{ ---- the client ---- }

constructor TComputerClient.Create(AHost: TComputerHost; ABackend: TScreenBackend);
begin
  inherited Create;
  FHost := AHost;
  FBackend := ABackend;
  FLock := TCriticalSection.Create;
  FQueue := TStringList.Create;
  FQueueSignal := TEvent.Create(nil, False, False, '');
  FAnswered := TEvent.Create(nil, True, False, '');
  FAllowed := TStringList.Create;
  FAskTimeoutMs := 120000;
end;

destructor TComputerClient.Destroy;
begin
  Stop;
  FAllowed.Free;
  FAnswered.Free;
  FQueueSignal.Free;
  FQueue.Free;
  FLock.Free;
  inherited Destroy;
end;

procedure TComputerClient.Start(const BaseURL, Token, Name: string; Level: TComputerLevel);
var
  Offer: string;
begin
  Stop;
  FLock.Acquire;
  try
    FStopping := False;
    FLevel := Level;
  finally
    FLock.Release;
  end;
  FBaseURL := BaseURL;
  FToken := Token;
  FName := Name;
  if Level = clOff then
  begin
    FHost.State('Off: PasClaw does not see or use this computer.', False);
    Exit;
  end;
  if Level = clAct then Offer := 'act' else Offer := 'look';
  FHost.State('Connecting to the gateway...', False);
  FWorker := TComputerWorker.Create(Self);
  FFeed := TComputerFeed.Create(Self, BaseURL, Token, Name, Offer);
end;

procedure TComputerClient.Stop;
begin
  { said first, before anything is waited for: a batch or a wait that is
    running sees it at its next look (TClientAsker.Stopped) and ends }
  FLock.Acquire;
  try
    FStopping := True;
  finally
    FLock.Release;
  end;
  if FFeed <> nil then
  begin
    TComputerFeed(FFeed).Cancel;
    FFeed.WaitFor;
    FreeAndNil(FFeed);
  end;
  if FWorker <> nil then
  begin
    FWorker.Terminate;
    { a question that is up is answered no, so the worker can finish }
    FLock.Acquire;
    try
      FAnswer := caDeny;
    finally
      FLock.Release;
    end;
    FAnswered.SetEvent;
    FQueueSignal.SetEvent;
    FWorker.WaitFor;
    FreeAndNil(FWorker);
  end;
  FLock.Acquire;
  try
    FQueue.Clear;
    FComputerId := '';
    FLevel := clOff;
  finally
    FLock.Release;
  end;
end;

procedure TComputerClient.Answer(Kind: TComputerAnswerKind);
begin
  FLock.Acquire;
  try
    FAnswer := Kind;
  finally
    FLock.Release;
  end;
  FAnswered.SetEvent;
end;

procedure TComputerClient.StopCurrentRun;
begin
  FLock.Acquire;
  try
    FStoppedRun := FCurrentRun;
    if FStoppedRun = '' then FStoppedRun := #0'no run';
    FAnswer := caDeny;
  finally
    FLock.Release;
  end;
  FAnswered.SetEvent;
end;

function TComputerClient.CurrentRun: string;
begin
  FLock.Acquire;
  try
    Result := FCurrentRun;
  finally
    FLock.Release;
  end;
end;

function TComputerClient.CurrentConv: string;
begin
  FLock.Acquire;
  try
    Result := FCurrentConv;
  finally
    FLock.Release;
  end;
end;

function TComputerClient.AgentKeyboardBusy: Boolean;
begin
  FLock.Acquire;
  try
    Result := Now < FKeysUntil;
  finally
    FLock.Release;
  end;
end;

function TComputerClient.ComputerId: string;
begin
  FLock.Acquire;
  try
    Result := FComputerId;
  finally
    FLock.Release;
  end;
end;

function TComputerClient.Level: TComputerLevel;
begin
  Result := FLevel;
end;

procedure TComputerClient.Enqueue(const Raw: string);
begin
  FLock.Acquire;
  try
    FQueue.Add(Raw);
  finally
    FLock.Release;
  end;
  FQueueSignal.SetEvent;
end;

function TComputerClient.Dequeue(out Raw: string): Boolean;
begin
  Raw := '';
  FLock.Acquire;
  try
    Result := FQueue.Count > 0;
    if Result then
    begin
      Raw := FQueue[0];
      FQueue.Delete(0);
    end;
  finally
    FLock.Release;
  end;
end;

function TComputerClient.Post(const Id, Body: string; out Err: string): Boolean;
var
  Api: TPasClawClient;
begin
  Api := TPasClawClient.Create(FBaseURL);
  try
    Api.Token := FToken;
    Result := Api.ComputerAnswer(Id, Body, Err);
  finally
    Api.Free;
  end;
end;

function RefusalJSON(const Text: string): string;
begin
  Result := '{"ok":false,"refusal":"' + JsonEscape(Text) + '"}';
end;

procedure TComputerClient.Handle(const Raw: string);
var
  O: TJsonObject;
  Id, Client, Run, Conv, Tool, Verb, Args, Body, Err, Doing: string;
  V: TCUVerb;
  Asker: TClientAsker;
  Stopped: Boolean;
  B: TScreenBackend;
  Req: TCURequest;
begin
  O := TJsonObject.Parse(Raw);
  if O = nil then Exit;
  try
    Id := O.GetStr('id', '');
    Client := O.GetStr('client', '');
    Run := O.GetStr('run', '');
    Conv := O.GetStr('conv', '');
    Tool := O.GetStr('tool', '');
    Verb := O.GetStr('do', '');
    Args := O.GetRaw('args', '{}');
  finally
    O.Free;
  end;
  if (Id = '') or (Client = '') or (Client <> ComputerId) then Exit;
  FLock.Acquire;
  try
    Stopped := (Run <> '') and (FStoppedRun = Run);
    FCurrentRun := Run;
    FCurrentConv := Conv;
  finally
    FLock.Release;
  end;
  if Stopped then
    Body := RefusalJSON(EscEscSaid)
  else if not CUVerbOf(Verb, V) then
    Body := '{"ok":false,"error":"this computer does not know how to ' + JsonEscape(Verb) + '"}'
  (* Look only: whatever the gateway sends, nothing that moves the pointer
     or presses a key -- a batch counts by its steps. A request that
     cannot be read does nothing either: CUPerformJSON answers it as an
     error. *)
  else if (FLevel <> clAct) and CURequestFromJSON(Verb, Tool, Args, Req, Err) and
          CURequestActs(Req) then
    Body := RefusalJSON('Refused: this computer lets PasClaw look only. Moving the ' +
      'pointer, clicking, typing and pressing keys need the person here to turn on ' +
      '"use the mouse and keyboard" in the PasClaw Studio or Desktop that offers it.')
  else
  begin
    B := FBackend;
    if B = nil then B := ScreenBackend;
    case V of
      cvCapture: Doing := 'taking a screenshot';
      cvWindows: Doing := 'listing the windows';
      cvType:    Doing := 'typing';
      cvKey:     Doing := 'pressing keys';
      cvWait:    Doing := 'waiting for the screen';
      cvRead:    Doing := 'reading a window';
      cvBatch:   Doing := 'doing several steps';
    else
      Doing := 'using the mouse';
    end;
    FHost.Busy(True, Doing);
    Asker := TClientAsker.Create;
    try
      Asker.Owner := Self;
      Asker.Conv := Conv;
      Asker.Run := Run;
      Asker.Level := FLevel;
      { the keyboard counts as the agent's only while keys go out
        (TClientAsker.Injecting), not while the person is asked }
      Body := CUPerformJSON(B, Verb, Tool, Args, Asker,
        IncludeTrailingPathDelimiter({$IFDEF FPC}GetTempDir{$ELSE}TPath.GetTempPath{$ENDIF}) + 'pasclaw-computer-' + Id + '.png');
    finally
      Asker.Free;
      FHost.Busy(False, Doing);
    end;
  end;
  if not Post(Id, Body, Err) then
    FHost.State('Could not send an answer to the gateway: ' + Err, True);
end;

end.
