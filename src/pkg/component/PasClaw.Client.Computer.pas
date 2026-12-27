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
  is up with no. A stop that lands as a question is about to go up still
  cancels it: the question is opened under the same lock the stop is
  recorded under, and a host draws it only while it is open (AskOpen).
  StopConversation is the stop for a turn whose first request has not
  arrived yet -- the host's own chat was stopped before the computer was
  asked for anything. It holds for as long as that turn can still send
  something: until the host says the turn's stream has ended (TurnOver)
  and a few seconds more, or until the host sends the conversation's next
  turn (TurnBegun).

  The feed is also the host's one connection to the event feed for
  everything else on it (OnFeedEvent): Studio hears the questions of
  background jobs there (PasClaw.Client.Asks). With a listener set, the
  feed runs with the computer off too, as a passive reader that offers
  nothing (?passive=1), and reconnects the same way; OnFeedLink says when
  it is up (its hello) and when it dropped, so the host can catch up on
  what it missed. One connection, whatever the computer's level.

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
  PasClaw.ComputerUse.Overlay,
  PasClaw.ComputerUse.Act,
  PasClaw.Client.Api;

type
  TComputerLevel = (clOff, clLook, clAct);
  TComputerAnswerKind = (caDeny, caOnce, caSession);

  (* Every event the feed brings, and the feed coming up (True, on its
     hello) or dropping (False). Called on the feed's thread. *)
  TComputerFeedEvent = procedure(const Ev: TDesktopEvent) of object;
  TComputerFeedLink = procedure(Connected: Boolean) of object;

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
    (* The overlay (PasClaw.Client.Overlay), drawn by the host. *)
    { The settings that came with a request: the agent's pointer, the
      corner stop, the person's quiet time and deadzone. }
    procedure Options(ShowPointer, CornerStop: Boolean; QuietMs, TakeoverPx: Integer); virtual;
    (* The agent is about to act at the screen pixel X, Y: the host's
       pointer glides there. How many milliseconds to wait before acting
       (0: none); the caller waits at most CUGlideMaxMs and a little. *)
    function Aim(X, Y: Integer): Integer; virtual;
    { a screenshot is taken now (On) or done: PasClaw's own windows out of it }
    procedure Capturing(On: Boolean); virtual;
    { screen_point: draw (Clear: take the agent's marks away first) }
    function Annotate(const Marks: TCUMarkArray; Secs: Integer; Clear: Boolean;
      out Msg: string): Boolean; virtual;
    { the question's preview: where its clicks land; nil takes it away }
    procedure Preview(const Marks: TCUMarkArray); virtual;
  end;

  { one conversation the host stopped (StopConversation) }
  TComputerStop = record
    Conv: string;
    Open: Boolean;      { the host's stream for the turn has not ended }
    At: TDateTime;      { when it was stopped; once ended, when it ended }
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
    FAskOpen: Boolean;        { a question is up, or on its way to the host }
    (* StopConversation: the conversations whose turn is stopped, one
       entry each -- several chats can be stopped before any of their
       requests arrive. Under FLock, like the rest. See StopIndex. *)
    FStops: array of TComputerStop;
    FStopGraceMs: Integer;
    FKeysUntil: TDateTime;
    FBaseURL, FToken, FName: string;
    FLevel: TComputerLevel;
    FStopping: Boolean;       { Stop is under way: whatever runs ends now }
    FComputerId: string;
    FAskTimeoutMs: Integer;
    FOnFeedEvent: TComputerFeedEvent;
    FOnFeedLink: TComputerFeedLink;
    procedure Enqueue(const Raw: string);
    function Dequeue(out Raw: string): Boolean;
    procedure Handle(const Raw: string);
    function Post(const Id, Body: string; out Err: string): Boolean;
    { all three with FLock held }
    function StopIndex(const Conv: string): Integer;
    procedure StopForget(Index: Integer);
    procedure StopMark(const Conv: string);
  public
    constructor Create(AHost: TComputerHost; ABackend: TScreenBackend = nil);
    destructor Destroy; override;
    (* (Re)connect and offer this computer at Level; clOff stops -- except
       the feed itself, when a listener is set (OnFeedEvent, OnFeedLink):
       it keeps running then, offering nothing. *)
    procedure Start(const BaseURL, Token, Name: string; Level: TComputerLevel);
    procedure Stop;
    { The person's answer to the question ShowAsk put up. Any thread. }
    procedure Answer(Kind: TComputerAnswerKind);
    { Esc Esc: the turn using this computer gets no more from it. }
    procedure StopCurrentRun;
    (* The host stopped its own chat on Conv (a session id) and the turn's
       requests may not have reached this computer yet: the turn already
       being served on Conv is stopped as StopCurrentRun stops it, and a
       request of a turn on Conv that arrives while the stop holds stops
       that turn too -- refused, with no question. True when a turn being
       served was stopped.

       How long it holds is not a matter of seconds from the key press: a
       stopped chat's stream ends at the gateway's next byte, and that
       byte is the model's reply -- which can be the very tool call that
       asks for this computer, half a minute after the stop. So it holds
       until the host reports the stream ended (TurnOver) and for
       StopGraceMs after that, the time a request the gateway had
       already sent can take to arrive. TurnBegun -- the host sending the
       conversation's next turn -- ends it at once.

       Each conversation has its own stop: stopping a second chat leaves
       the first one's standing, and TurnOver and TurnBegun touch only
       the conversation they name. At most MaxStops are kept; ended ones
       past their time are dropped first, then the oldest. All three may
       be called from any thread. *)
    function StopConversation(const Conv: string): Boolean;
    procedure TurnOver(const Conv: string);
    procedure TurnBegun(const Conv: string);
    { StopConvGraceMs unless a test shortens it }
    property StopGraceMs: Integer read FStopGraceMs write FStopGraceMs;
    (* Is a question up, or queued for the host to draw? A host that
       queues ShowAsk to its UI thread looks here when it gets there: a
       stop that was handled first has closed the question, and drawing
       it then would show a question nobody is waiting on. *)
    function AskOpen: Boolean;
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
    { Is the feed running (connected, or trying again)? }
    function Running: Boolean;
    property AskTimeoutMs: Integer read FAskTimeoutMs write FAskTimeoutMs;
    { Set before Start; see the unit's note. }
    property OnFeedEvent: TComputerFeedEvent read FOnFeedEvent write FOnFeedEvent;
    property OnFeedLink: TComputerFeedLink read FOnFeedLink write FOnFeedLink;
  end;

const
  (* How long after a stopped conversation's stream ended (TurnOver) a
     request on it still counts as the stopped turn's. The gateway sent
     that request as the stream ended, and it arrives on the event feed:
     at once on a plain connection, but anything that buffers the feed
     holds it until the feed's next keep-alive, 15 seconds apart. Twice
     that. *)
  StopConvGraceMs = 30000;
  { stopped conversations kept at once: far more than a desktop has chats }
  MaxStops = 64;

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

procedure TComputerHost.Options(ShowPointer, CornerStop: Boolean; QuietMs, TakeoverPx: Integer);
begin
end;

function TComputerHost.Aim(X, Y: Integer): Integer;
begin
  Result := 0;
end;

procedure TComputerHost.Capturing(On: Boolean);
begin
end;

function TComputerHost.Annotate(const Marks: TCUMarkArray; Secs: Integer; Clear: Boolean;
  out Msg: string): Boolean;
begin
  Msg := 'Not done: this PasClaw program cannot draw on its screen. Say where it is in ' +
         'words instead.';
  Result := False;
end;

procedure TComputerHost.Preview(const Marks: TCUMarkArray);
begin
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
    FGreeted: Boolean;   { this connection got its hello }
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
  if Assigned(FOwner.FOnFeedEvent) then
    FOwner.FOnFeedEvent(Ev);
  if Ev.EvType = 'hello' then
  begin
    FGreeted := True;
    if Assigned(FOwner.FOnFeedLink) then
      FOwner.FOnFeedLink(True);
    { the computer offered nothing: there is nothing to say of it }
    if FOffer = '' then
      Exit;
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
  else if (Ev.EvType = 'computer_request') and (FOffer <> '') then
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
      Api.Passive := True;   { offering nothing, it only watches }
      Api.BeginEvents;
      FApiLock.Acquire;
      try
        FApi := Api;
      finally
        FApiLock.Release;
      end;
      FGreeted := False;
      if not Terminated then
        Api.WatchEvents(OnEvent);
      { a connection that was up and dropped tries again soon, not after
        the waits the failures before it ran up }
      if FGreeted then
        Tries := 0;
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
    if Assigned(FOwner.FOnFeedLink) then
      FOwner.FOnFeedLink(False);
    Inc(Tries);
    Delay := 2;
    if Tries >= 2 then Delay := 5;
    if Tries >= 4 then Delay := 15;
    if Tries >= 6 then Delay := 30;
    if FOffer = '' then
      { only listening: the computer's state is "off", whatever the feed does }
    else if Err <> '' then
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
    procedure Aiming(const Req: TCURequest; X, Y: Integer); override;
    procedure Acting(const Req: TCURequest); override;
    procedure Capturing(On: Boolean); override;
    function Annotate(const Req: TCURequest; out Msg: string): Boolean; override;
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

(* The host's pointer goes to the point first; the action waits for it,
   briefly: never longer than the longest glide and a frame. *)
procedure TClientAsker.Aiming(const Req: TCURequest; X, Y: Integer);
var
  Ms: Integer;
begin
  Ms := Owner.FHost.Aim(X, Y);
  if Ms > CUGlideMaxMs then Ms := CUGlideMaxMs;
  if Ms > 0 then Sleep(Ms + 20);
end;

(* Every acting step, pointer or not (typing, keys, a raise too): the
   agent's screen_point marks go, as the docs say -- they were for the
   person, before this. The question's preview is not the agent's and
   stays its own. *)
procedure TClientAsker.Acting(const Req: TCURequest);
var
  Msg: string;
begin
  Owner.FHost.Annotate(nil, 0, True, Msg);
end;

procedure TClientAsker.Capturing(On: Boolean);
begin
  Owner.FHost.Capturing(On);
end;

function TClientAsker.Annotate(const Req: TCURequest; out Msg: string): Boolean;
begin
  Result := Owner.FHost.Annotate(Req.Marks, Req.MarkSecs, Req.MarkClear, Msg);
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
  (* One look, under the lock a stop is recorded under: stopped, already
     allowed, or the question opens. The event the answer arrives on is
     cleared here and not after -- cleared later, a stop that landed in
     between had its wake-up wiped, and the question went up and stayed
     for the whole timeout on a turn that had been stopped. *)
  Owner.FLock.Acquire;
  try
    Result := (Conv <> '') and (Owner.FAllowed.IndexOf(Key) >= 0);
    Stopped := (Run <> '') and (Owner.FStoppedRun = Run);
    if (not Stopped) and (not Result) then
    begin
      Owner.FAnswered.ResetEvent;
      Owner.FAnswer := caDeny;
      Owner.FAskOpen := True;
    end;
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
  { where it would land, on the screen, while the question is up }
  Owner.FHost.Preview(CUPreviewMarks(Req));
  Owner.FHost.ShowAsk(Question);
  Got := Owner.FAnswered.WaitFor(Cardinal(Owner.FAskTimeoutMs));
  Owner.FLock.Acquire;
  try
    Owner.FAskOpen := False;
    Kind := Owner.FAnswer;
    Stopped := (Run <> '') and (Owner.FStoppedRun = Run);
  finally
    Owner.FLock.Release;
  end;
  Owner.FHost.Preview(nil);
  Owner.FHost.HideAsk;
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
  FStopGraceMs := StopConvGraceMs;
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
    if Assigned(FOnFeedEvent) or Assigned(FOnFeedLink) then
      FFeed := TComputerFeed.Create(Self, BaseURL, Token, Name, '');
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
    FAskOpen := False;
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
    FAskOpen := False;
  finally
    FLock.Release;
  end;
  FAnswered.SetEvent;
end;

function TComputerClient.StopIndex(const Conv: string): Integer;
var
  I: Integer;
begin
  for I := 0 to High(FStops) do
    if SameText(FStops[I].Conv, Conv) then Exit(I);
  Result := -1;
end;

procedure TComputerClient.StopForget(Index: Integer);
var
  I: Integer;
begin
  for I := Index to High(FStops) - 1 do
    FStops[I] := FStops[I + 1];
  SetLength(FStops, Length(FStops) - 1);
end;

procedure TComputerClient.StopMark(const Conv: string);
var
  I, Oldest: Integer;
  T: TDateTime;
begin
  T := Now;
  { ended, and past the time a late request is given: nothing to refuse }
  for I := High(FStops) downto 0 do
    if (not FStops[I].Open) and
       (MilliSecondsBetween(T, FStops[I].At) > FStopGraceMs) then
      StopForget(I);
  I := StopIndex(Conv);
  if I < 0 then
  begin
    { full: the oldest goes, an ended one before one still open }
    while Length(FStops) >= MaxStops do
    begin
      Oldest := -1;
      for I := 0 to High(FStops) do
        if not FStops[I].Open then
          if (Oldest < 0) or (FStops[I].At < FStops[Oldest].At) then Oldest := I;
      if Oldest < 0 then
        for I := 0 to High(FStops) do
          if (Oldest < 0) or (FStops[I].At < FStops[Oldest].At) then Oldest := I;
      StopForget(Oldest);
    end;
    I := Length(FStops);
    SetLength(FStops, I + 1);
    FStops[I].Conv := Conv;
  end;
  FStops[I].Open := True;
  FStops[I].At := T;
end;

function TComputerClient.StopConversation(const Conv: string): Boolean;
var
  Serving: Boolean;
begin
  Result := False;
  if Conv = '' then Exit;
  FLock.Acquire;
  try
    StopMark(Conv);
    { the turn being served is on it: stopped now, and its question closed }
    Serving := (FCurrentRun <> '') and SameText(FCurrentConv, Conv);
    if Serving then
    begin
      FStoppedRun := FCurrentRun;
      FAnswer := caDeny;
      FAskOpen := False;
    end;
  finally
    FLock.Release;
  end;
  if Serving then FAnswered.SetEvent;
  Result := Serving;
end;

procedure TComputerClient.TurnOver(const Conv: string);
var
  I: Integer;
begin
  FLock.Acquire;
  try
    I := StopIndex(Conv);
    if (I >= 0) and FStops[I].Open then
    begin
      FStops[I].Open := False;
      FStops[I].At := Now;
    end;
  finally
    FLock.Release;
  end;
end;

procedure TComputerClient.TurnBegun(const Conv: string);
var
  I: Integer;
begin
  FLock.Acquire;
  try
    I := StopIndex(Conv);
    if I >= 0 then StopForget(I);
  finally
    FLock.Release;
  end;
end;

function TComputerClient.AskOpen: Boolean;
begin
  FLock.Acquire;
  try
    Result := FAskOpen;
  finally
    FLock.Release;
  end;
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

function TComputerClient.Running: Boolean;
begin
  Result := FFeed <> nil;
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
  Stopped, HaveReq: Boolean;
  StopAt: Integer;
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
    (* StopConversation, for a turn whose request had not arrived: this
       is that turn. It is stopped whole, like a turn stopped while it was
       served. The stop holds while the host's stream for the turn is
       open, and a little after it ended; past that it is forgotten. *)
    StopAt := -1;
    if (Run <> '') and (Conv <> '') then StopAt := StopIndex(Conv);
    if StopAt >= 0 then
    begin
      if FStops[StopAt].Open or
         (MilliSecondsBetween(Now, FStops[StopAt].At) <= FStopGraceMs) then
        FStoppedRun := Run
      else
        StopForget(StopAt);
    end;
    Stopped := (Run <> '') and (FStoppedRun = Run);
    FCurrentRun := Run;
    FCurrentConv := Conv;
  finally
    FLock.Release;
  end;
  (* The settings that travel with each request, for the overlay. A
     request that cannot be read is answered as an error below. *)
  HaveReq := CURequestFromJSON(Verb, Tool, Args, Req, Err);
  if HaveReq then
    FHost.Options(not Req.NoPointer, not Req.NoCornerStop, Req.QuietMs, Req.TakeoverPx);
  if Stopped then
    Body := RefusalJSON(EscEscSaid)
  else if not CUVerbOf(Verb, V) then
    Body := '{"ok":false,"error":"this computer does not know how to ' + JsonEscape(Verb) + '"}'
  (* Look only: whatever the gateway sends, nothing that moves the pointer
     or presses a key -- a batch counts by its steps. A request that
     cannot be read does nothing either: CUPerformJSON answers it as an
     error. *)
  else if (FLevel <> clAct) and HaveReq and CURequestActs(Req) then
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
      cvAnnotate: Doing := 'pointing at something';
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
