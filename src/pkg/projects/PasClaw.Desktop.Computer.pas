(*
  PasClaw.Desktop.Computer - the screen_* tools on a CLIENT's computer.

  PasClaw may run on one machine while the person works at another, with
  PasClaw Studio connected to it. When Studio's "Let PasClaw use this
  computer" is on, Studio offers its own computer on the desktop event
  feed (GET /v1/desktop/events?passive=1&computer=look|act&computer_name=
  <name>), and the screen_* tools (PasClaw.Tools.ComputerUse) work THAT
  computer instead of the gateway's:

    1. the tool publishes {"type":"computer_request","id":...,
       "client":"c1","run":...,"conv":...,"tool":"screen_click",
       "do":"click","args":{...screen pixels...}} on the feed ("do" is
       one verb, or "batch" with the steps in args: PasClaw.ComputerUse.Act);
    2. the Studio named by "client" checks the hard floors itself, waits
       out a takeover, asks the person sitting at it, acts
       (PasClaw.ComputerUse.Act, the same code the gateway runs for its
       own screen), and POSTs the answer to /v1/desktop/computer/<id>,
       a screenshot inline as Base64;
    3. ComputerAnswer wakes the waiting call.

  The wait is long, because a person may be deciding: ComputerWaitMs. It
  ends early when the Studio that was asked goes away.

  The FMX Desktop offers its computer the same way, with the same code
  (PasClaw.Client.Computer and PasClaw.Client.ComputerStrip): wherever
  this says Studio, read "Studio or Desktop". Two clients may offer at
  once -- two machines, or Studio and the Desktop on one. One is used at
  a time: the one that offered most recently (DesktopComputerClient).
  Each request names it in "client" and only that one acts, so two
  programs on one machine never both click. When it goes away, or turns
  its switch off, the next request goes to the other.
*)
unit PasClaw.Desktop.Computer;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

var
  (* How long a call waits for the computer's answer. Studio gives the
     person 120 s to answer its question, then says no; this is that, the
     minute a batch or a screen_wait may run for once it is allowed, and
     some time to send a picture. Tests shorten it. *)
  ComputerWaitMs: Integer = 200000;

(* The computer a client offers, if any: its id ("c1"), the name it gave,
   and 1 (look) or 2 (look and act). False when no client offers one. *)
function ComputerProvider(out Id, Name: string; out Level: Integer): Boolean;

(* One round trip: publish the request to client Id, wait for its answer.
   True with the answer's body; False with Err (the computer went away,
   or did not answer in time). *)
function ComputerRequest(const Id, Run, Conv, Tool, Verb, ArgsJSON: string;
  out Body, Err: string): Boolean;

(* The client's answer to request Id (POST /v1/desktop/computer/<id>).
   False when no call waits on that id. *)
function ComputerAnswer(const Id, Body: string): Boolean;

implementation

uses
  SyncObjs, DateUtils,
  PasClaw.JSON,
  PasClaw.Desktop.Events;

type
  TComputerPending = class
  public
    Id: string;
    Event: TEvent;
    Body: string;
    constructor Create(const AId: string);
    destructor Destroy; override;
  end;

var
  GLock: TCriticalSection = nil;
  GPending: TList = nil;
  GSeq: Integer = 0;

constructor TComputerPending.Create(const AId: string);
begin
  inherited Create;
  Id := AId;
  Event := TEvent.Create(nil, True, False, '');
end;

destructor TComputerPending.Destroy;
begin
  Event.Free;
  inherited Destroy;
end;

function ComputerProvider(out Id, Name: string; out Level: Integer): Boolean;
begin
  Id := DesktopComputerClient(Name, Level);
  Result := Id <> '';
end;

function ComputerRequest(const Id, Run, Conv, Tool, Verb, ArgsJSON: string;
  out Body, Err: string): Boolean;
const
  StepMs = 250;
var
  ReqId: string;
  P: TComputerPending;
  Waited, i: Integer;
begin
  Result := False;
  Body := '';
  Err := '';
  GLock.Acquire;
  try
    Inc(GSeq);
    { the millisecond of the day keeps a restarted gateway's ids apart
      from ones a client may still be answering }
    ReqId := 'cu-' + IntToHex(MilliSecondOfTheDay(Now) and $FFFFFF, 6) + '-' +
             IntToStr(GSeq);
    P := TComputerPending.Create(ReqId);
    GPending.Add(P);
  finally
    GLock.Release;
  end;
  try
    PublishRaw('{"type":"computer_request","id":"' + JsonEscape(ReqId) +
               '","client":"' + JsonEscape(Id) +
               '","run":"' + JsonEscape(Run) +
               '","conv":"' + JsonEscape(Conv) +
               '","tool":"' + JsonEscape(Tool) +
               '","do":"' + JsonEscape(Verb) +
               '","args":' + ArgsJSON + '}');
    Waited := 0;
    while P.Event.WaitFor(StepMs) <> wrSignaled do
    begin
      Inc(Waited, StepMs);
      if not DesktopComputerConnected(Id) then
      begin
        Err := 'The computer went away before it answered: the PasClaw Studio or ' +
               'Desktop offering it disconnected, or stopped offering it. Nothing more is known about ' +
               'whether it was done.';
        Exit;
      end;
      if Waited >= ComputerWaitMs then
      begin
        Err := Format('The computer did not answer within %d s: nobody answered its ' +
               'question there, or the program offering it is busy or hung. Ask the person.',
               [ComputerWaitMs div 1000]);
        Exit;
      end;
    end;
    Body := P.Body;
    Result := True;
  finally
    GLock.Acquire;
    try
      i := GPending.IndexOf(P);
      if i >= 0 then GPending.Delete(i);
    finally
      GLock.Release;
    end;
    P.Free;
  end;
end;

function ComputerAnswer(const Id, Body: string): Boolean;
var
  i: Integer;
  P: TComputerPending;
begin
  Result := False;
  GLock.Acquire;
  try
    for i := 0 to GPending.Count - 1 do
    begin
      P := TComputerPending(GPending[i]);
      if (P.Id = Id) and (P.Body = '') then
      begin
        P.Body := Body;
        P.Event.SetEvent;
        Exit(True);
      end;
    end;
  finally
    GLock.Release;
  end;
end;

initialization
  GLock := TCriticalSection.Create;
  GPending := TList.Create;

finalization
  FreeAndNil(GPending);
  FreeAndNil(GLock);

end.
