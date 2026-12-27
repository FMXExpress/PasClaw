program computer_use_client_tests;
(*
  The screen_* tools on a CLIENT's computer (PasClaw.Desktop.Computer):
  PasClaw Studio offers the computer it runs on, and the tools work that
  one instead of the gateway's.

  The client here is a stand-in in this process: it subscribes to the
  desktop event feed as Studio does (passive, with computer=look|act and
  a name), takes the computer_request events addressed to it, and does
  what Studio does with one -- PasClaw.ComputerUse.Act's CUPerformJSON
  against a stand-in screen, asking a stand-in person -- then answers
  through ComputerAnswer, the call behind POST /v1/desktop/computer/<id>.

    - no client and the gateway's own computer use off: no screen_* tool;
      a client that offers look: the two that look, described as that
      computer's; act: all seven; the client gone: none again;
    - a screenshot travels back as a PNG, is saved where the gateway keeps
      its own, reaches the model as an image (the same marker), and its
      geometry converts a click's image pixels into the client's screen
      pixels, scaled as computer_use.max_image_edge says;
    - the person at the client is asked, with what and where; a no is a
      refusal and nothing is done; a yes does it;
    - refused at the gateway before anything is sent: a closing chord,
      typing into what the call calls a password field, a control
      character, an act on a look-only computer;
    - refused at the client by its own floors: a click on Studio's own
      window, typing into a focused password box;
    - the takeover pause runs at the client: the person there moves the
      pointer and the next action waits;
    - a client that does not answer: a timeout says so; a client that
      goes away mid-call: said at once, not after the timeout;
    - which client: the one that offered most recently; and a client is
      preferred over the gateway's own screen.

  Each check of a refusal was verified to fail with the check it tests
  taken out (the commit that added this lists them).
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, SyncObjs,
  PasClaw.Utils,
  PasClaw.JSON,
  PasClaw.Config,
  PasClaw.Permissions,
  PasClaw.Providers.ToolImage,
  PasClaw.Agent.Mode,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.ToolLoop,
  PasClaw.Platform.Screen,
  PasClaw.ComputerUse.Overlay,
  PasClaw.Desktop.Events,
  PasClaw.Desktop.Computer,
  PasClaw.ComputerUse.Act,
  PasClaw.Tools.ComputerUse,
  PasClaw.Client.Computer;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Halt(1);
end;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

procedure CheckEqInt(Got, Want: Integer; const Msg: string);
begin
  if Got <> Want then Fail_(Format('%s (got %d, want %d)', [Msg, Got, Want]));
end;

procedure CheckStr(const Got, Want, Msg: string);
begin
  Check(Got = Want, Msg + ': got "' + Got + '", want "' + Want + '"');
end;

procedure CheckHas(const Hay, Needle, Msg: string);
begin
  if Pos(Needle, Hay) = 0 then Fail_(Msg + ' -- expected "' + Needle + '" in: ' + Hay);
end;

procedure CheckHasNot(const Hay, Needle, Msg: string);
begin
  if Pos(Needle, Hay) > 0 then Fail_(Msg + ' -- did not expect "' + Needle + '" in: ' + Hay);
end;

(* What happened, in order, while GTracing: "ask" (with whether keys were
   marked as going out then), "on"/"off" for Injecting, "type"/"keys" from
   the screen (with the same mark). *)
var
  GTracing, GInjectOn: Boolean;
  GTrail: string;

procedure Note(const S: string);
begin
  if GTracing then GTrail := GTrail + S + ' ';
end;

function Mark: string;
begin
  if GInjectOn then Result := '+' else Result := '-';
end;

{ ---- a stand-in screen ---- }

type
  TFakeScreen = class(TScreenBackend)
  public
    W, H: Integer;
    Pointer: TScreenPoint;
    Focus, Under: string;
    Password: TScreenTri;
    Captures, Clicks, Types, Keys, Raises, Moves, Scrolls: Integer;
    LastClick: TScreenPoint;
    LastTyped: string;
    LastRegion: TScreenRect;
    Front: string;
    constructor Create(AW, AH: Integer);
    function Name: string; override;
    function Available(out Why: string): Boolean; override;
    function ScreenSize(out AW, AH: Integer; out Err: string): Boolean; override;
    function PointerPos(out P: TScreenPoint; out Err: string): Boolean; override;
    function Locked: TScreenTri; override;
    function FocusTitle: string; override;
    function TitleUnderPointer: string; override;
    function FocusIsPassword: TScreenTri; override;
    function Capture(const Region: TScreenRect; OutW, OutH: Integer;
      const OutFile: string; out Err: string): Boolean; override;
    function MoveTo(X, Y: Integer; out Err: string): Boolean; override;
    function Click(X, Y, Button, Count: Integer; out Err: string): Boolean; override;
    function Scroll(X, Y, DX, DY: Integer; out Err: string): Boolean; override;
    function TypeText(const Text: string; out Err: string): Boolean; override;
    function PressKeys(const Chords: TScreenChordArray; out Err: string): Boolean; override;
    function ListWindows(out Wins: TScreenWindowArray; out Err: string): Boolean; override;
    function RaiseWindow(const Id: string; out Err: string): Boolean; override;
    function Foreground(out Win: TScreenWindow): Boolean; override;
    function ReadUI(const WindowId: string; AtPoint: Boolean; X, Y, MaxDepth, MaxNodes: Integer;
      out Nodes: TScreenNodeArray; out Truncated: Boolean; out Err: string): Boolean; override;
  end;

constructor TFakeScreen.Create(AW, AH: Integer);
begin
  inherited Create;
  W := AW; H := AH;
  Pointer.X := 10; Pointer.Y := 10;
  Password := stUnknown;
  Focus := 'Notes';
  Under := 'Notes';
end;

function TFakeScreen.Name: string; begin Result := 'fake'; end;
function TFakeScreen.Available(out Why: string): Boolean; begin Why := ''; Result := True; end;
function TFakeScreen.ScreenSize(out AW, AH: Integer; out Err: string): Boolean;
begin AW := W; AH := H; Err := ''; Result := True; end;
function TFakeScreen.PointerPos(out P: TScreenPoint; out Err: string): Boolean;
begin P := Pointer; Err := ''; Result := True; end;
function TFakeScreen.Locked: TScreenTri; begin Result := stNo; end;
function TFakeScreen.FocusTitle: string; begin Result := Focus; end;
function TFakeScreen.TitleUnderPointer: string; begin Result := Under; end;
function TFakeScreen.FocusIsPassword: TScreenTri; begin Result := Password; end;

function TFakeScreen.Capture(const Region: TScreenRect; OutW, OutH: Integer;
  const OutFile: string; out Err: string): Boolean;
var
  PW, PH: Integer;
  RGB, Png: TBytes;
  F: TFileStream;
begin
  Err := '';
  Inc(Captures);
  LastRegion := Region;
  if Region.W > 0 then begin PW := Region.W; PH := Region.H; end
  else begin PW := W; PH := H; end;
  if OutW > 0 then begin PW := OutW; PH := OutH; end;
  SetLength(RGB, PW * PH * 3);
  FillChar(RGB[0], Length(RGB), 90);
  Png := EncodePng(RGB, PW, PH);
  F := TFileStream.Create(OutFile, fmCreate);
  try
    F.WriteBuffer(Png[0], Length(Png));
  finally
    F.Free;
  end;
  Result := True;
end;

function TFakeScreen.MoveTo(X, Y: Integer; out Err: string): Boolean;
begin Err := ''; Inc(Moves); Pointer.X := X; Pointer.Y := Y; Result := True; end;

function TFakeScreen.Click(X, Y, Button, Count: Integer; out Err: string): Boolean;
begin
  Err := ''; Inc(Clicks); Pointer.X := X; Pointer.Y := Y; LastClick := Pointer; Result := True;
end;

function TFakeScreen.Scroll(X, Y, DX, DY: Integer; out Err: string): Boolean;
begin Err := ''; Inc(Scrolls); Pointer.X := X; Pointer.Y := Y; Result := True; end;

function TFakeScreen.TypeText(const Text: string; out Err: string): Boolean;
begin Note('type' + Mark); Err := ''; Inc(Types); LastTyped := Text; Result := True; end;

function TFakeScreen.PressKeys(const Chords: TScreenChordArray; out Err: string): Boolean;
begin Note('keys' + Mark); Err := ''; Inc(Keys); Result := True; end;

function TFakeScreen.ListWindows(out Wins: TScreenWindowArray; out Err: string): Boolean;
begin
  Err := '';
  SetLength(Wins, 1);
  Wins[0].Id := '77';
  Wins[0].Title := 'Notes on the client';
  Wins[0].Rect.X := 1; Wins[0].Rect.Y := 2; Wins[0].Rect.W := 30; Wins[0].Rect.H := 40;
  Result := True;
end;

function TFakeScreen.RaiseWindow(const Id: string; out Err: string): Boolean;
begin Err := ''; Inc(Raises); Front := Id; Result := True; end;

function TFakeScreen.Foreground(out Win: TScreenWindow): Boolean;
var
  Err: string;
begin
  Win := Default(TScreenWindow);
  Result := (Front <> '') and WindowInfo(Front, Win, Err);
end;

{ A sign-in window, as a backend that hands over everything would give it. }
function TFakeScreen.ReadUI(const WindowId: string; AtPoint: Boolean; X, Y, MaxDepth,
  MaxNodes: Integer; out Nodes: TScreenNodeArray; out Truncated: Boolean; out Err: string): Boolean;
begin
  Err := '';
  Truncated := False;
  SetLength(Nodes, 2);
  Nodes[0] := Default(TScreenNode);
  Nodes[0].Role := 'edit';
  Nodes[0].Name := 'User name';
  Nodes[0].Value := 'kim';
  Nodes[1] := Default(TScreenNode);
  Nodes[1].Depth := 0;
  Nodes[1].Role := 'edit';
  Nodes[1].Name := 'Password';
  Nodes[1].Value := 'hunter2';
  Nodes[1].Password := True;
  Result := True;
end;

{ ---- the person at the client ---- }

type
  TClientPerson = class(TCUAsker)
  public
    Yes: Boolean;
    Asked: Integer;
    LastWhat: string;
    { Esc Esc, pressed once this many keys have gone out (0 = never) }
    Screen: TFakeScreen;
    StopAfterKeys: Integer;
    (* Esc Esc (or the corner) while the agent's pointer glides (StopOnAim),
       or just after the person said yes (StopOnAllow); StopNow: it was. *)
    StopOnAim, StopOnAllow, StopNow: Boolean;
    function Allow(const Req: TCURequest; const What: string;
      out WasAsked: Boolean; out Refusal: string): Boolean; override;
    procedure Injecting(On: Boolean); override;
    function Stopped(out Why: string): Boolean; override;
  public
    { the overlay's side: what the client would draw }
    Aims, CapOn, CapOff, Annotates: Integer;
    AimX, AimY: Integer;
    CapturingNow: Boolean;
    LastReq: TCURequest;
    Actings: Integer;
    procedure Aiming(const Req: TCURequest; X, Y: Integer); override;
    procedure Acting(const Req: TCURequest); override;
    procedure Capturing(On: Boolean); override;
    function Annotate(const Req: TCURequest; out Msg: string): Boolean; override;
  end;

procedure TClientPerson.Aiming(const Req: TCURequest; X, Y: Integer);
begin
  Inc(Aims);
  AimX := X;
  AimY := Y;
  Note('aim');
  if StopOnAim then StopNow := True;
end;

procedure TClientPerson.Acting(const Req: TCURequest);
begin
  Inc(Actings);
  Note('act');
end;

procedure TClientPerson.Capturing(On: Boolean);
begin
  CapturingNow := On;
  if On then Inc(CapOn) else Inc(CapOff);
end;

function TClientPerson.Annotate(const Req: TCURequest; out Msg: string): Boolean;
begin
  Inc(Annotates);
  LastReq := Req;
  Msg := '';
  Result := True;
end;

function TClientPerson.Stopped(out Why: string): Boolean;
begin
  Result := StopNow or
    ((StopAfterKeys > 0) and (Screen <> nil) and (Screen.Keys >= StopAfterKeys));
  if Result then Why := 'Stopped: the person at this computer pressed Esc twice to stop the agent.'
  else Why := '';
end;

procedure TClientPerson.Injecting(On: Boolean);
begin
  GInjectOn := On;
  if On then Note('on') else Note('off');
end;

function TClientPerson.Allow(const Req: TCURequest; const What: string;
  out WasAsked: Boolean; out Refusal: string): Boolean;
begin
  Note('ask' + Mark);
  Inc(Asked);
  LastWhat := What;
  WasAsked := False;   { answered from another device: the pointer stays put }
  Refusal := '';
  Result := Yes;
  if not Yes then
    Refusal := 'Refused: the person at this computer said no.'
  else if StopOnAllow then
    StopNow := True;
end;

{ ---- the stand-in Studio ---- }

type
  TClientMode = (cmAnswer, cmSilent, cmVanish,
    cmOld);   { a Studio from before batches: no "batch", "wait" or "read", no "window", no "shot" }

  TFakeStudio = class(TThread)
  private
    FSub: TEventSubscriber;
    FLock: TCriticalSection;
    FRequests: TStringList;
  protected
    procedure Execute; override;
  public
    Screen: TFakeScreen;
    Person: TClientPerson;
    Mode: TClientMode;
    Id: string;
    Gone: Boolean;
    constructor Create(Level: Integer; const AName: string; AScreen: TFakeScreen;
      APerson: TClientPerson);
    destructor Destroy; override;
    function RequestCount: Integer;
    function LastRequest: string;
    procedure Leave;
  end;

constructor TFakeStudio.Create(Level: Integer; const AName: string;
  AScreen: TFakeScreen; APerson: TClientPerson);
begin
  FLock := TCriticalSection.Create;
  FRequests := TStringList.Create;
  Screen := AScreen;
  Person := APerson;
  FSub := DesktopSubscribe(True, False, '', Level, AName);
  Id := FSub.ComputerId;
  inherited Create(False);
end;

destructor TFakeStudio.Destroy;
begin
  Terminate;
  WaitFor;
  Leave;
  FRequests.Free;
  FLock.Free;
  inherited Destroy;
end;

procedure TFakeStudio.Leave;
begin
  FLock.Acquire;
  try
    if FSub <> nil then
    begin
      DesktopUnsubscribe(FSub);
      FSub := nil;
    end;
    Gone := True;
  finally
    FLock.Release;
  end;
end;

function TFakeStudio.RequestCount: Integer;
begin
  FLock.Acquire;
  try
    Result := FRequests.Count;
  finally
    FLock.Release;
  end;
end;

function TFakeStudio.LastRequest: string;
begin
  FLock.Acquire;
  try
    { without spaces: the JSON writer's own spacing differs by compiler }
    if FRequests.Count = 0 then Result := ''
    else Result := StringReplace(FRequests[FRequests.Count - 1], ' ', '', [rfReplaceAll]);
  finally
    FLock.Release;
  end;
end;

procedure TFakeStudio.Execute;
var
  Batch: TStringList;
  i: Integer;
  O: TJsonObject;
  Typ, Client, ReqId, Verb, Tool, Args, Answer: string;
  Sub: TEventSubscriber;
begin
  while not Terminated do
  begin
    FLock.Acquire;
    Sub := FSub;
    FLock.Release;
    if Sub = nil then
    begin
      Sleep(20);
      Continue;
    end;
    Sub.WaitFor(50);
    FLock.Acquire;
    try
      if FSub = nil then Continue;
      Batch := FSub.Drain(64);
    finally
      FLock.Release;
    end;
    try
      for i := 0 to Batch.Count - 1 do
      begin
        O := TJsonObject.Parse(Batch[i]);
        try
          Typ := O.GetStr('type', '');
          Client := O.GetStr('client', '');
          if (Typ <> 'computer_request') or (Client <> Id) then Continue;
          ReqId := O.GetStr('id', '');
          Verb := O.GetStr('do', '');
          Tool := O.GetStr('tool', '');
          Args := O.GetRaw('args', '{}');
        finally
          O.Free;
        end;
        FLock.Acquire;
        FRequests.Add(Batch[i]);
        FLock.Release;
        case Mode of
          cmSilent: ;
          cmVanish: Leave;
          cmAnswer:
            begin
              Answer := CUPerformJSON(Screen, Verb, Tool, Args, Person,
                JoinPath(GetHome, 'client-shot-' + ReqId + '.png'));
              ComputerAnswer(ReqId, Answer);
            end;
          cmOld:
            begin
              if (Verb = 'batch') or (Verb = 'wait') or (Verb = 'read') or (Verb = 'pause') then
                Answer := '{"ok":false,"error":"this computer does not know how to \"' + Verb + '\""}'
              else
              begin
                { what it never knew it ignores, and it says nothing new }
                O := TJsonObject.Parse(Args);
                try
                  O.Remove('window');
                  Args := O.ToJSON;
                finally
                  O.Free;
                end;
                Answer := CUPerformJSON(Screen, Verb, Tool, Args, Person,
                  JoinPath(GetHome, 'client-shot-' + ReqId + '.png'));
                O := TJsonObject.Parse(Answer);
                try
                  O.Remove('shot');
                  O.Remove('foreground');
                  O.Remove('note');
                  Answer := O.ToJSON;
                finally
                  O.Free;
                end;
              end;
              ComputerAnswer(ReqId, Answer);
            end;
        end;
      end;
    finally
      Batch.Free;
    end;
  end;
end;

{ ---- a tool loop to dispatch through ---- }

var
  AppCfg: TConfig = nil;
  Reg: TToolRegistry = nil;
  LoopCfg: TToolLoopConfig;
  Disp: IToolDispatcher;

procedure Setup(LocalEnabled: Boolean);
begin
  Disp := nil;
  FreeAndNil(Reg);
  AppCfg.ComputerUse.Enabled := LocalEnabled;
  AppCfg.ComputerUse.Control := LocalEnabled;
  AppCfg.ComputerUse.QuietMs := 400;
  Reg := TToolRegistry.Create;
  RegisterComputerUseTools(Reg, AppCfg.ComputerUse);
  LoopCfg := Default(TToolLoopConfig);
  LoopCfg.Registry := Reg;
  LoopCfg.Mode := pmBuild;
  LoopCfg.Model := 'fake';
  LoopCfg.MaxIterations := 1;
  LoopCfg.SteeringKey := 'sess-client';
  LoopCfg.ActiveConfig := AppCfg;
  Disp := MakeLoopDispatcher(LoopCfg);
  ResetComputerUseState;
end;

function Call(const Tool, Args: string): string;
var
  Err: string;
begin
  Result := Disp.DispatchTool(Tool, Args, Err);
  if Err <> '' then Result := 'ERROR: ' + Err;
end;

function ToolCount: Integer;
begin
  Result := Length(Reg.ToProviderDefs);
end;

function Described(const Name: string): string;
var
  T: TTool;
begin
  if Reg.Find(Name, T) then Result := T.Description else Result := '';
end;

{ The first pointer look starts a quiet period; let it pass. }
procedure Settle;
begin
  Call('screen_capture', '{}');
  Sleep(AppCfg.ComputerUse.QuietMs + 80);
end;

{ ---- the tests ---- }

(* screen_point and the overlay's hooks, at a client: the marks travel in
   the client's screen pixels, through the last screenshot's scale; the
   agent's pointer is aimed before a click; a screenshot is bracketed so
   the overlay can keep itself out of it; the takeover pause can be off. *)
procedure TestPointAndOverlay(S: TFakeScreen; P: TClientPerson);
var
  C: TFakeStudio;
  R: string;
  Clicks: Integer;
begin
  Setup(False);
  AppCfg.ComputerUse.MaxImageEdge := 500;
  P.Yes := True;
  C := TFakeStudio.Create(2, 'desk-pc', S, P);
  try
    Check(Described('screen_point') <> '', 'screen_point is offered on a client''s computer');
    P.CapOn := 0; P.CapOff := 0;
    R := Call('screen_capture', '{}');
    CheckHas(R, 'Image size: 500x250', 'a scaled screenshot first');
    CheckEqInt(P.CapOn, 1, 'the capture told the overlay it was coming');
    CheckEqInt(P.CapOff, 1, 'and that it was done');
    Check(not P.CapturingNow, 'not left "capturing"');

    P.Annotates := 0;
    R := Call('screen_point', '{"marks":[{"kind":"box","x":100,"y":50,"width":50,"height":25,' +
      '"text":"the Save button"},{"kind":"arrow","x":10,"y":20},{"kind":"label","x":5,"y":5,' +
      '"text":"here"}],"seconds":4}');
    CheckHas(R, 'Drew 3 mark(s) on the screen for 4 s', 'drawn: ' + R);
    CheckHas(R, 'On "desk-pc"', 'on the client');
    CheckHas(C.LastRequest, '"do":"annotate"', 'sent as an annotate request');
    CheckEqInt(P.Annotates, 1, 'the client drew once');
    CheckEqInt(Length(P.LastReq.Marks), 3, 'three marks');
    CheckEqInt(P.LastReq.Marks[0].X, 201, 'the box''s corner in screen pixels (x)');
    CheckEqInt(P.LastReq.Marks[0].Y, 101, 'the box''s corner in screen pixels (y)');
    CheckEqInt(P.LastReq.Marks[0].W, 99, 'its width through the same scale');
    CheckEqInt(P.LastReq.Marks[0].H, 49, 'its height through the same scale');
    Check(P.LastReq.Marks[0].Text = 'the Save button', 'its caption');
    Check(P.LastReq.Marks[1].Kind = mkArrow, 'an arrow');
    CheckEqInt(P.LastReq.Marks[1].X, 21, 'its point in screen pixels');
    Check(not P.LastReq.Marks[1].HasFrom, 'with no start given');
    CheckEqInt(P.LastReq.MarkSecs, 4, 'the seconds travel');

    R := Call('screen_point', '{"marks":[{"kind":"label","x":5,"y":5}]}');
    CheckHas(R, 'a label needs "text"', 'a label with no words is refused: ' + R);
    R := Call('screen_point', '{"marks":[{"kind":"target","x":5,"y":5}]}');
    CheckHas(R, 'is one of box, circle, arrow', 'a preview is not the model''s to draw: ' + R);
    R := Call('screen_point', '{"marks":[{"kind":"box","x":5,"y":5}]}');
    CheckHas(R, 'needs "width" and "height"', 'a box with no size is refused: ' + R);
    R := Call('screen_point', '{"marks":[{"kind":"box","x":600,"y":5,"width":5,"height":5}]}');
    CheckHas(R, 'outside the last screenshot', 'a mark off the picture is refused: ' + R);
    R := Call('screen_point', '{}');
    CheckHas(R, 'no marks', 'nothing to draw is refused: ' + R);
    CheckEqInt(P.Annotates, 1, 'none of those reached the client');
    R := Call('screen_point', '{"clear":true}');
    CheckHas(R, 'Cleared the marks', 'clear: ' + R);
    Check(P.LastReq.MarkClear and (Length(P.LastReq.Marks) = 0), 'sent as a clear');

    { the agent's pointer goes to the point before the click }
    Sleep(AppCfg.ComputerUse.QuietMs + 80);
    P.Aims := 0;
    Clicks := S.Clicks;
    R := Call('screen_click', '{"x":250,"y":125}');
    CheckHas(R, 'Clicked', 'the click: ' + R);
    CheckEqInt(P.Aims, 1, 'aimed once');
    CheckEqInt(P.AimX, 501, 'at the click''s screen pixel (x)');
    CheckEqInt(P.AimY, 251, 'at the click''s screen pixel (y)');
    CheckEqInt(S.Clicks, Clicks + 1, 'and clicked');
    CheckHas(C.LastRequest, '"pointer":true', 'the pointer setting travels');
    CheckHas(C.LastRequest, '"corner_stop":true', 'and the corner stop''s');

    { takeover off: the person's hand on the mouse does not pause it }
    AppCfg.ComputerUse.Takeover := False;
    AppCfg.ComputerUse.Pointer := False;
    S.Pointer.X := 900; S.Pointer.Y := 400;
    R := Call('screen_click', '{"x":250,"y":125}');
    CheckHas(R, 'Clicked', 'takeover off: clicked though the pointer moved: ' + R);
    CheckHas(C.LastRequest, '"takeover":false', 'the setting travels');
    CheckHas(C.LastRequest, '"pointer":false', 'and the pointer''s');
    AppCfg.ComputerUse.Takeover := True;
    AppCfg.ComputerUse.Pointer := True;
    S.Pointer.X := 100; S.Pointer.Y := 100;
    R := Call('screen_click', '{"x":250,"y":125}');
    CheckHas(R, 'the person took over, so the agent is paused', 'on again: paused: ' + R);
    CheckHas(R, 'Take a new screenshot', 'told to look again first');
  finally
    C.Free;
  end;
  { the gateway's own screen has nothing to draw with: not offered }
  Setup(True);
  Check(Described('screen_point') = '', 'screen_point is not offered on the gateway''s own screen');
  Setup(False);
  WriteLn('  ok: screen_point at a client, the pointer aimed before a click, captures bracketed, takeover off');
end;

procedure TestOffered(S: TFakeScreen; P: TClientPerson);
var
  C: TFakeStudio;
begin
  Setup(False);
  CheckEqInt(ToolCount, 0, 'no client, computer use off: no screen tool at all');
  C := TFakeStudio.Create(1, 'Kim''s laptop', S, P);
  try
    CheckEqInt(ToolCount, 5, 'a client that offers look: the four that look, and screen_point');
    Check(Described('screen_do') = '', 'look only: no screen_do');
    CheckHas(Described('screen_capture'), '"Kim''s laptop"', 'the description names the client''s computer');
    CheckHas(Described('screen_capture'), 'not the computer PasClaw itself runs on', 'and says it is not the gateway''s');
    Check(Described('screen_click') = '', 'look only: no screen_click');
  finally
    C.Free;
  end;
  CheckEqInt(ToolCount, 0, 'the client gone: no screen tool again');
  C := TFakeStudio.Create(2, 'Kim''s laptop', S, P);
  try
    CheckEqInt(ToolCount, 11, 'a client that offers act: all ten, and screen_point');
  finally
    C.Free;
  end;
  CheckEqInt(ToolCount, 0, 'gone again: none');
  WriteLn('  ok: offered only while a client offers its computer, at its level, named in the description');
end;

procedure TestCaptureAndClick(S: TFakeScreen; P: TClientPerson);
var
  C: TFakeStudio;
  R, Path, Req: string;
  W, H: Integer;
begin
  Setup(False);
  AppCfg.ComputerUse.MaxImageEdge := 500;
  P.Yes := True; P.Asked := 0;
  C := TFakeStudio.Create(2, 'desk-pc', S, P);
  try
    R := Call('screen_capture', '{}');
    CheckEqInt(C.RequestCount, 1, 'the capture went to the client');
    Req := C.LastRequest;
    CheckHas(Req, '"do":"capture"', 'as a capture');
    CheckHas(Req, '"max_edge":500', 'with the gateway''s max_image_edge');
    CheckHas(Req, '"conv":"sess-client"', 'naming the conversation');
    CheckEqInt(S.Captures, 1, 'the client''s screen was captured');
    CheckEqInt(P.Asked, 1, 'the person at the client was asked');
    CheckHas(P.LastWhat, 'your whole screen', 'about the whole screen');
    CheckHas(R, 'Screenshot of the whole screen (1000x500)', 'the client''s screen size');
    CheckHas(R, 'Image size: 500x250', 'scaled at the client to max_image_edge');
    CheckHas(R, 'the screen of "desk-pc"', 'the result names the computer');
    Path := ToolImageMarkerPath(R);
    Check(Path <> '', 'the result carries the image marker, as the gateway''s own does');
    Check(PngSize(Path, W, H) and (W = 500) and (H = 250), 'the PNG arrived whole: ' + Path);
    CheckHas(ExtractFilePath(Path), CUCapturesDirName, 'saved where the gateway keeps screenshots');

    { image pixels -> the client's screen pixels }
    Sleep(AppCfg.ComputerUse.QuietMs + 80);
    R := Call('screen_click', '{"x":250,"y":125}');
    CheckHas(R, 'Clicked the left button at screen pixel (501, 251)', 'converted by the screenshot''s scale: ' + R);
    CheckHas(C.LastRequest, '"x":501', 'the request carries screen pixels');
    CheckEqInt(S.Clicks, 1, 'the client clicked');
    CheckEqInt(S.LastClick.X, 501, 'at x 501 (the middle of the two screen pixels it stands for)');
    CheckHas(P.LastWhat, 'click the left button at (501, 251)', 'the question says what and where');
    CheckHas(R, 'On "desk-pc"', 'the result says where');
    CheckHasNot(R, 'Refused', 'a yes does it');

    R := Call('screen_click', '{"x":600,"y":10}');
    CheckHas(R, 'outside the last screenshot', 'a point outside the picture is refused');

    { the person says no }
    P.Yes := False;
    R := Call('screen_type', '{"text":"hello"}');
    CheckHas(R, 'said no', 'a no from the person there is the result: ' + R);
    CheckEqInt(S.Types, 0, 'and nothing was typed');
    P.Yes := True;
    R := Call('screen_type', '{"text":"hello"}');
    CheckHas(R, 'Typed 5 character(s)', 'a yes types: ' + R);
    CheckHas(R, 'The window with the keyboard was "Notes"', 'and says where it went');
    CheckEqInt(S.Types, 1, 'typed once');

    R := Call('screen_windows', '{}');
    CheckHas(R, '"Notes on the client"', 'the window list is the client''s');
  finally
    C.Free;
    AppCfg.ComputerUse.MaxImageEdge := 1568;
  end;
  WriteLn('  ok: capture comes back as an image; a click lands at the client''s screen pixel; the person there decides');
end;

procedure TestFloors(S: TFakeScreen; P: TClientPerson);
var
  C, L: TFakeStudio;
  R, Err: string;
  N: Integer;
  T: TTool;
begin
  Setup(False);
  P.Yes := True;
  C := TFakeStudio.Create(2, 'desk-pc', S, P);
  try
    Settle;
    N := C.RequestCount;
    R := Call('screen_key', '{"keys":"alt+f4"}');
    CheckHas(R, 'Refused: alt+f4', 'a closing chord is refused');
    R := Call('screen_key', '{"keys":"ctrl+shift+w"}');
    CheckHas(R, 'Refused', 'ctrl+shift+w is refused');
    R := Call('screen_type', '{"text":"hunter2","into":"the password field"}');
    CheckHas(R, 'password or sign-in field', 'typing into what the call calls a password field is refused');
    R := Call('screen_type', '{"text":"a' + '\u0017' + 'b"}');
    CheckHas(R, 'control character', 'a control character is refused');
    CheckEqInt(C.RequestCount, N, 'none of these was sent to the client');
    CheckEqInt(S.Keys + S.Types, 0, 'and nothing was done there');

    { the client's own floors, with what only it can see }
    S.Under := 'PasClaw Studio';
    R := Call('screen_click', '{"x":20,"y":20}');
    CheckHas(R, 'PasClaw''s own windows', 'a click on Studio''s own window is refused there: ' + R);
    CheckEqInt(S.Clicks, 0, 'not clicked');
    S.Under := 'Notes';
    S.Password := stYes;
    N := P.Asked;
    R := Call('screen_type', '{"text":"secret"}');
    CheckHas(R, 'password box', 'typing into a focused password box is refused there');
    CheckEqInt(S.Types, 0, 'not typed');
    CheckEqInt(P.Asked, N, 'and the person was not even asked');
    S.Password := stUnknown;
    S.Focus := 'PasClaw is using this computer';
    R := Call('screen_key', '{"keys":"enter"}');
    CheckHas(R, 'PasClaw''s own windows', 'a key into Studio''s strip is refused there');
    S.Focus := 'Notes';

    { takeover: the person at the client moves the pointer }
    R := Call('screen_move', '{"x":30,"y":30}');
    CheckHas(R, 'Pointer moved', 'the agent moves');
    S.Pointer.X := 700; S.Pointer.Y := 300;
    R := Call('screen_click', '{"x":40,"y":40}');
    CheckHas(R, 'the person took over', 'the takeover pause runs at the client: ' + R);
    CheckEqInt(S.Clicks, 0, 'no click under the person''s hand');
    Sleep(AppCfg.ComputerUse.QuietMs + 80);
    R := Call('screen_click', '{"x":40,"y":40}');
    CheckHas(R, 'Clicked', 'resumed after the quiet period');
    S.Clicks := 0;
  finally
    C.Free;
  end;

  { look only: nothing that acts is even sent -- not by a handler the
    model was given while an act computer was offered, either }
  C := TFakeStudio.Create(2, 'actor', S, P);
  try
    Check(Reg.Find('screen_click', T), 'offered while the act computer is there');
    L := TFakeStudio.Create(1, 'viewer', S, P);
  finally
    C.Free;
  end;
  try
    N := L.RequestCount;
    R := T.Handler('{"x":5,"y":5}', Err);
    CheckHas(R, 'lets PasClaw look only', 'look only: a click is refused: ' + R + Err);
    CheckEqInt(L.RequestCount, N, 'look only: a click is not sent');
    R := Call('screen_click', '{"x":5,"y":5}');
    CheckEqInt(L.RequestCount, N, 'look only: nor through the loop');
    R := Call('screen_capture', '{}');
    CheckHas(R, 'the screen of "viewer"', 'look only: a capture is');
  finally
    L.Free;
  end;
  WriteLn('  ok: floors refused at the gateway before sending, and at the client with what it sees; takeover at the client');
end;

procedure TestLookOnlyRefusal(S: TFakeScreen; P: TClientPerson);
var
  L, A: TFakeStudio;
  R: string;
begin
  { a look-only client after an act one: the newest wins, and the tools
    that act are gone -- a call that names one anyway is refused }
  Setup(False);
  A := TFakeStudio.Create(2, 'first', S, P);
  L := TFakeStudio.Create(1, 'second', S, P);
  try
    CheckEqInt(ToolCount, 5, 'the most recent offer wins: look only');
    R := Call('screen_capture', '{}');
    CheckHas(R, '"second"', 'the capture went to the newest');
    CheckEqInt(A.RequestCount, 0, 'not to the older one');
    L.Free;
    L := nil;
    CheckEqInt(ToolCount, 11, 'the newest gone: the older one, with act');
    R := Call('screen_capture', '{}');
    CheckHas(R, '"first"', 'now the capture goes to it');
  finally
    L.Free;
    A.Free;
  end;
  WriteLn('  ok: several clients: the most recent offer wins; when it goes, the one before');
end;

procedure TestLookOnlyAct(S: TFakeScreen; P: TClientPerson);
var
  L: TFakeStudio;
  R, Err: string;
  T: TTool;
begin
  Setup(False);
  L := TFakeStudio.Create(1, 'viewer', S, P);
  try
    { the model is not offered screen_click, but a handler held from an
      earlier listing still refuses }
    Setup(True);   { the gateway's own computer use on, with control }
    Check(Reg.Find('screen_capture', T), 'listed');
    CheckEqInt(ToolCount, 5, 'a client is preferred over the gateway''s own screen, at its level');
    R := Reg.RunTool('screen_capture', '{}', Err);
    CheckHas(R, '"viewer"', 'and the capture goes to the client, not the gateway''s screen');
  finally
    L.Free;
  end;
  CheckEqInt(ToolCount, 10, 'the client gone: the gateway''s own ten');
  WriteLn('  ok: a client is preferred over the gateway''s own screen');
end;

procedure TestSilentAndGone(S: TFakeScreen; P: TClientPerson);
var
  C: TFakeStudio;
  R: string;
  T0: TDateTime;
begin
  Setup(False);
  ComputerWaitMs := 1500;
  C := TFakeStudio.Create(2, 'quiet-pc', S, P);
  try
    C.Mode := cmSilent;
    R := Call('screen_capture', '{}');
    CheckHas(R, 'did not answer within 1 s', 'a client that does not answer: the timeout says so: ' + R);
    C.Mode := cmVanish;
    ComputerWaitMs := 60000;
    T0 := Now;
    R := Call('screen_capture', '{}');
    CheckHas(R, 'went away', 'a client gone mid-call: said so: ' + R);
    Check((Now - T0) * 86400 < 10, 'and at once, not after the minute''s wait');
  finally
    C.Free;
    ComputerWaitMs := 150000;
  end;
  WriteLn('  ok: no answer: a timeout; the client gone mid-call: said at once');
end;

{ how often Needle is in Hay }
function CountOf(const Hay, Needle: string): Integer;
var
  At, From: Integer;
begin
  Result := 0;
  From := 1;
  repeat
    At := Pos(Needle, Copy(Hay, From, MaxInt));
    if At = 0 then Break;
    Inc(Result);
    From := From + At + Length(Needle) - 1;
  until False;
end;

(* A batch on a client's computer: one request on the wire, the person
   there asked once with the whole list, one picture back; a window's
   picture maps clicks to the client's screen; Esc Esc stops it between
   two steps; the gateway's deadzone is the one applied there. *)
procedure TestBatchOnClient(S: TFakeScreen; P: TClientPerson);
var
  C: TFakeStudio;
  R, Req: string;
  Before: Integer;
begin
  Setup(False);
  P.Yes := True; P.Asked := 0; P.Screen := S; P.StopAfterKeys := 0;
  C := TFakeStudio.Create(2, 'desk-pc', S, P);
  try
    Settle;
    P.Asked := 0; S.Captures := 0; S.Keys := 0; S.Raises := 0;
    Before := C.RequestCount;
    R := Call('screen_do', '{"actions":[{"do":"raise","window":"77"},{"do":"key","keys":"ctrl+f9"},' +
      '{"do":"capture","window":"77"}]}');
    CheckEqInt(C.RequestCount - Before, 1, 'a batch is ONE request to the client');
    Req := C.LastRequest;
    CheckHas(Req, '"do":"batch"', 'as a batch');
    CheckHas(Req, '"steps":[', 'with its steps');
    CheckHas(Req, '"do":"raise"', 'the raise');
    CheckHas(Req, '"keys":"ctrl+f9"', 'the key');
    CheckHas(Req, '"takeover_px":16', 'and the gateway''s deadzone');
    CheckEqInt(P.Asked, 1, 'the person at the client was asked ONCE for the batch: ' + R);
    CheckHas(P.LastWhat, '1) bring window 77 "Notes on the client" to the front', 'the question lists step 1');
    CheckHas(P.LastWhat, '2) press ctrl+f9', 'step 2');
    CheckHas(P.LastWhat, '3) take a screenshot of window 77', 'and the screenshot');
    CheckHas(R, 'All 3 steps done', 'the result says it ran: ' + R);
    CheckHas(R, '1. Brought window 77', 'a line per step');
    CheckHas(R, '2. Pressed ctrl+f9', 'the key');
    CheckHas(R, 'The foreground window is 77 "Notes on the client"', 'the foreground window, from the client');
    CheckEqInt(S.Raises, 1, 'raised at the client');
    CheckEqInt(S.Keys, 1, 'pressed at the client');
    CheckEqInt(S.Captures, 1, 'ONE capture at the client');
    CheckEqInt(CountOf(R, ToolImageMarkerOpen), 1, 'one image back');
    CheckHas(R, 'the region 30x40 at (1, 2)', 'the picture is the window''s rectangle');
    CheckEqInt(S.LastRegion.W, 30, 'the client cropped to the window');
    { a click through the window''s picture lands on the client''s screen pixel }
    R := Call('screen_click', '{"x":3,"y":4}');
    CheckHas(R, 'screen pixel (4, 6)', 'cropped picture -> the client''s screen: ' + R);
    CheckEqInt(S.LastClick.X, 4, 'x');
    CheckEqInt(S.LastClick.Y, 6, 'y');

    { "window" on one action: raised at the client first, asked once }
    P.Asked := 0; S.Front := ''; S.Raises := 0;
    R := Call('screen_key', '{"keys":"enter","window":"77","capture_after":true}');
    CheckEqInt(P.Asked, 1, 'raise, key and picture: one question');
    CheckHas(R, 'Pressed enter', 'pressed');
    CheckEqInt(S.Raises, 1, 'after the window was brought to the front');
    CheckEqInt(CountOf(R, ToolImageMarkerOpen), 1, 'and the picture came back with it');

    { Esc Esc between two steps }
    S.Keys := 0;
    P.StopAfterKeys := 1;
    R := Call('screen_do', '{"actions":[{"do":"key","keys":"a"},{"do":"key","keys":"b"},{"do":"capture"}]}');
    CheckHas(R, 'Did 1 of 3 steps', 'Esc Esc stops a batch between two steps: ' + R);
    CheckHas(R, 'pressed Esc twice', 'and the result says why');
    CheckEqInt(S.Keys, 1, 'nothing after the stop');
    CheckHas(R, 'No screenshot was taken', 'and no picture');
    P.StopAfterKeys := 0;

    { the deadzone is the gateway''s setting, applied where the hand is }
    AppCfg.ComputerUse.TakeoverPx := 5;
    R := Call('screen_click', '{"x":3,"y":4}');
    CheckHas(C.LastRequest, '"takeover_px":5', 'takeover_px travels with the request');
    CheckHas(R, 'Clicked', 'clicked');
    Inc(S.Pointer.X, 4);
    R := Call('screen_key', '{"keys":"enter"}');
    CheckHas(R, 'Pressed enter', '4 px at the client: inside a 5 px deadzone');
    Inc(S.Pointer.X, 6);
    R := Call('screen_key', '{"keys":"enter"}');
    CheckHas(R, 'the person took over', '6 px at the client: a takeover');
    AppCfg.ComputerUse.TakeoverPx := 16;
  finally
    C.Free;
  end;
  WriteLn('  ok: a batch on a client: one request, one question, one picture; Esc Esc stops it; the deadzone travels');
end;

(* What the computer that acts checks for itself, whatever it is sent: a
   batch with a closing chord in it is refused before the person is asked
   and before anything is pressed; a read never answers with a password
   field's value. And the gateway sends neither on. *)
procedure TestClientsOwnChecks(S: TFakeScreen; P: TClientPerson);
var
  C: TFakeStudio;
  Body, R: string;
  Before: Integer;
begin
  P.Yes := True; P.Asked := 0; P.StopAfterKeys := 0;
  S.Keys := 0;
  Body := CUPerformJSON(S, 'batch', 'screen_do',
    '{"quiet_ms":0,"steps":[{"do":"key","keys":"ctrl+s"},{"do":"key","keys":"alt+f4"}]}', P,
    JoinPath(GetHome, 'own-batch.png'));
  CheckHas(Body, 'alt+f4 closes the window', 'the client refuses a closing chord inside a batch: ' + Body);
  CheckHas(Body, '"ok" : false', 'as a refusal');
  CheckEqInt(P.Asked, 0, 'without asking the person');
  CheckEqInt(S.Keys, 0, 'and without pressing the step before it');
  Body := CUPerformJSON(S, 'batch', 'screen_do',
    '{"quiet_ms":0,"steps":[{"do":"type","text":"hunter2","into":"the password field"}]}', P,
    JoinPath(GetHome, 'own-batch2.png'));
  CheckHas(Body, 'password or sign-in field', 'nor types what the call says is a password: ' + Body);
  CheckEqInt(S.Types, 0, 'nothing typed');
  Body := CUPerformJSON(S, 'read', 'screen_read', '{"quiet_ms":0}', P, JoinPath(GetHome, 'own-read.png'));
  CheckHas(Body, 'User name', 'a read answers with the controls: ' + Body);
  CheckHas(Body, 'kim', 'and an ordinary field''s value');
  CheckHasNot(Body, 'hunter2', 'but a password field''s value never leaves the computer: ' + Body);
  CheckEqInt(P.Asked, 1, 'and the person was asked about the read');

  { the gateway does not even send a batch with a closing chord in it }
  Setup(False);
  C := TFakeStudio.Create(2, 'desk-pc', S, P);
  try
    Settle;
    Before := C.RequestCount;
    S.Keys := 0;
    R := Call('screen_do', '{"actions":[{"do":"key","keys":"ctrl+s"},{"do":"key","keys":"alt+f4"}]}');
    CheckHas(R, 'Refused: alt+f4', 'a batch with a closing chord is refused at the gateway: ' + R);
    CheckEqInt(C.RequestCount - Before, 0, 'and never sent to the client');
    CheckEqInt(S.Keys, 0, 'nothing pressed');
    R := Call('screen_read', '{}');
    CheckHas(R, 'edit "Password" = (a password field: its value is never read)', 'the read''s result says so: ' + R);
    CheckHasNot(R, 'hunter2', 'and carries no password');
  finally
    C.Free;
  end;
  WriteLn('  ok: the client''s own checks: a floor inside a batch, a password''s value in a read; the gateway sends neither');
end;

(* A Studio from before this: what it cannot do is said plainly, and the
   plain tools go on working. *)
procedure TestOldClient(S: TFakeScreen; P: TClientPerson);
var
  C: TFakeStudio;
  R: string;
begin
  Setup(False);
  P.Yes := True;
  C := TFakeStudio.Create(2, 'old-pc', S, P);
  try
    C.Mode := cmOld;
    Settle;
    S.Keys := 0;
    R := Call('screen_do', '{"actions":[{"do":"key","keys":"a"}]}');
    CheckHas(R, 'older version', 'a batch to an old Studio: said plainly: ' + R);
    CheckHas(R, 'update Studio', 'with what to do');
    CheckEqInt(S.Keys, 0, 'and nothing pressed');
    R := Call('screen_key', '{"keys":"a","window":"77"}');
    CheckHas(R, 'older version', '"window" to an old Studio: not sent as a plain key it would press anywhere');
    CheckEqInt(S.Keys, 0, 'nothing pressed');
    R := Call('screen_wait', '{}');
    CheckHas(R, 'older version', 'screen_wait to an old Studio');
    R := Call('screen_read', '{}');
    CheckHas(R, 'older version', 'screen_read to an old Studio');
    R := Call('screen_capture', '{"window":"77"}');
    CheckHas(R, 'cannot take a picture of one window', 'a window''s picture from an old Studio is refused, not mis-mapped: ' + R);
    Check(ToolImageMarkerPath(R) = '', 'and no image is handed on');
    { the plain tools, as they always were }
    R := Call('screen_capture', '{}');
    CheckHas(R, 'Screenshot of the whole screen (1000x500)', 'a plain capture works: ' + R);
    Sleep(AppCfg.ComputerUse.QuietMs + 80);
    R := Call('screen_key', '{"keys":"a"}');
    CheckHas(R, 'Pressed a', 'a plain key works');
    R := Call('screen_windows', '{"raise":"77"}');
    CheckHas(R, 'did not say whether it did', 'an old Studio''s raise: said that it did not say');
    R := Call('screen_capture', '{"x":10,"y":20,"width":100,"height":50}');
    CheckHas(R, 'the region 100x50 at (10, 20)', 'a region from an old Studio maps as it always did');
    R := Call('screen_click', '{"x":1,"y":2}');
    CheckHas(R, 'screen pixel (11, 22)', 'and clicks through it land');
  finally
    C.Free;
  end;
  WriteLn('  ok: an older Studio: batches, "window", wait and read are refused plainly; the plain tools still work');
end;

(* Keys count as the agent's (Studio ignores Escape then) only while they
   are sent -- never while the person is being asked, or the Esc-Esc stop
   would be deaf for as long as a typing question waits. *)
procedure TestInjectingOnlyAroundKeys(S: TFakeScreen; P: TClientPerson);
var
  Body: string;
begin
  P.Yes := True;
  GTracing := True;
  try
    GTrail := '';
    Body := CUPerformJSON(S, 'type', 'screen_type', '{"text":"hello","quiet_ms":0}', P,
      JoinPath(GetHome, 'inject-type.png'));
    CheckStr(Trim(GTrail), 'ask- act on type+ off', 'typing: asked with the keyboard free, marked only around the typing (' + Body + ')');
    GTrail := '';
    Body := CUPerformJSON(S, 'key', 'screen_key', '{"keys":"ctrl+s tab","quiet_ms":0}', P,
      JoinPath(GetHome, 'inject-key.png'));
    CheckStr(Trim(GTrail), 'ask- act on keys+ off on keys+ off', 'keys: asked with the keyboard free, marked around each chord (' + Body + ')');
    P.Yes := False;
    GTrail := '';
    CUPerformJSON(S, 'type', 'screen_type', '{"text":"no","quiet_ms":0}', P, JoinPath(GetHome, 'inject-no.png'));
    CheckStr(Trim(GTrail), 'ask-', 'refused: never marked at all');
    P.Yes := True;
  finally
    GTracing := False;
  end;
  WriteLn('  ok: the keyboard is the agent''s only while keys go out, not while the person is asked');
end;

(* A stop that comes while the agent's pointer glides to the point (Esc
   Esc, the corner), or after the person said yes and before anything is
   sent: nothing is moved, clicked, scrolled, typed, pressed or raised --
   alone or as a step of a batch. And every acting step, the pointer's or
   not, first tells the client it acts (Acting: the agent's marks go). *)
procedure TestStopDuringGlide(S: TFakeScreen; P: TClientPerson);
const
  ActVerbs: array[0..3] of string = ('type', 'key', 'raise', 'move');
  ActArgs: array[0..3] of string = ('{"text":"x","quiet_ms":0}', '{"keys":"enter","quiet_ms":0}',
    '{"window":"77","quiet_ms":0}', '{"x":5,"y":5,"quiet_ms":0}');
var
  I: Integer;
  Body: string;
  Moves, Clicks, Scrolls, Types, Keys, Raises, Actings: Integer;

  procedure Snap;
  begin
    Moves := S.Moves; Clicks := S.Clicks; Scrolls := S.Scrolls;
    Types := S.Types; Keys := S.Keys; Raises := S.Raises;
    P.StopNow := False;
  end;

  procedure Nothing(const What: string);
  begin
    CheckHas(Body, 'pressed Esc twice', What + ': stopped: ' + Body);
    CheckEqInt(S.Moves, Moves, What + ': the pointer not moved');
    CheckEqInt(S.Clicks, Clicks, What + ': nothing clicked');
    CheckEqInt(S.Scrolls, Scrolls, What + ': nothing scrolled');
    CheckEqInt(S.Types, Types, What + ': nothing typed');
    CheckEqInt(S.Keys, Keys, What + ': no key pressed');
    CheckEqInt(S.Raises, Raises, What + ': no window raised');
  end;

begin
  P.Yes := True; P.Screen := S; P.StopAfterKeys := 0;
  S.Focus := 'Notes'; S.Under := 'Notes'; S.Password := stUnknown;
  try
    P.StopOnAim := True;
    Snap;
    Body := CUPerformJSON(S, 'move', 'screen_move', '{"x":40,"y":30,"quiet_ms":0}', P,
      JoinPath(GetHome, 'glide-move.png'));
    Nothing('a move stopped during its glide');
    Snap;
    Body := CUPerformJSON(S, 'click', 'screen_click', '{"x":40,"y":30,"quiet_ms":0}', P,
      JoinPath(GetHome, 'glide-click.png'));
    Nothing('a click stopped during its glide');
    Snap;
    Body := CUPerformJSON(S, 'scroll', 'screen_scroll', '{"x":40,"y":30,"dy":3,"quiet_ms":0}', P,
      JoinPath(GetHome, 'glide-scroll.png'));
    Nothing('a scroll stopped during its glide');
    Snap;
    Body := CUPerformJSON(S, 'batch', 'screen_do', '{"quiet_ms":0,"steps":[' +
      '{"do":"click","x":40,"y":30},{"do":"key","keys":"enter"}]}', P,
      JoinPath(GetHome, 'glide-batch.png'));
    CheckHas(StringReplace(Body, ' ', '', [rfReplaceAll]), '"steps_done":0', 'a batch whose click is stopped during its glide does none: ' + Body);
    Nothing('a batch step stopped during its glide');
    P.StopOnAim := False;

    P.StopOnAllow := True;
    Snap;
    Body := CUPerformJSON(S, 'type', 'screen_type', '{"text":"hello","quiet_ms":0}', P,
      JoinPath(GetHome, 'stop-type.png'));
    Nothing('typing stopped after the yes');
    Snap;
    Body := CUPerformJSON(S, 'key', 'screen_key', '{"keys":"ctrl+s","quiet_ms":0}', P,
      JoinPath(GetHome, 'stop-key.png'));
    Nothing('keys stopped after the yes');
    Snap;
    Body := CUPerformJSON(S, 'raise', 'screen_raise', '{"window":"77","quiet_ms":0}', P,
      JoinPath(GetHome, 'stop-raise.png'));
    Nothing('a raise stopped after the yes');
    Snap;
    Body := CUPerformJSON(S, 'batch', 'screen_do', '{"quiet_ms":0,"steps":[' +
      '{"do":"key","keys":"a"},{"do":"type","text":"b"}]}', P,
      JoinPath(GetHome, 'stop-batch.png'));
    CheckHas(StringReplace(Body, ' ', '', [rfReplaceAll]), '"steps_done":0', 'a batch stopped after the yes does none: ' + Body);
    Nothing('a batch stopped after the yes');
    P.StopOnAllow := False;

    { every acting step tells the client first: the marks go for typing too }
    Snap;
    for I := 0 to High(ActVerbs) do
    begin
      Actings := P.Actings;
      CUPerformJSON(S, ActVerbs[I], 'screen_' + ActVerbs[I], ActArgs[I], P,
        JoinPath(GetHome, 'acting.png'));
      CheckEqInt(P.Actings, Actings + 1, 'one Acting for ' + ActVerbs[I]);
    end;
    GTracing := True;
    GTrail := '';
    CUPerformJSON(S, 'type', 'screen_type', '{"text":"hi","quiet_ms":0}', P,
      JoinPath(GetHome, 'acting-order.png'));
    CheckStr(Trim(GTrail), 'ask- act on type+ off', 'the marks go after the yes and before the keys');
    GTracing := False;
    Actings := P.Actings;
    CUPerformJSON(S, 'batch', 'screen_do', '{"quiet_ms":0,"steps":[' +
      '{"do":"key","keys":"a"},{"do":"pause","ms":10},{"do":"type","text":"b"}]}', P,
      JoinPath(GetHome, 'acting-batch.png'));
    CheckEqInt(P.Actings, Actings + 2, 'a batch: one Acting per acting step, none for a pause');
  finally
    P.StopOnAim := False; P.StopOnAllow := False; P.StopNow := False;
    GTracing := False;
  end;
  WriteLn('  ok: a stop during the glide or after the yes: nothing is sent, alone or in a batch; every act clears the marks first');
end;

(* Esc Esc: which of the client's running chats stop with the computer.
   Every kind of chat is matched by the session its turn went to -- a
   project's and a reopened conversation's as well as the plain chat's. *)
procedure TestStopTargets;
var
  T: TComputerStrings;
begin
  T := ComputerStopTargets([':chat', 'shop', ':session:abc', ':agent:max'],
    ['desktop-chat-1', 'desktop-shop', 'abc', 'agent-max'], 'desktop-shop');
  Check((Length(T) = 1) and (T[0] = 'shop'), 'a project chat is stopped by its session');
  T := ComputerStopTargets([':chat', 'shop', ':session:abc'],
    ['desktop-chat-1', 'desktop-shop', 'abc'], 'abc');
  Check((Length(T) = 1) and (T[0] = ':session:abc'), 'a reopened conversation by its own id');
  T := ComputerStopTargets([':chat', 'shop'], ['desktop-chat-1', 'desktop-shop'], 'desktop-chat-1');
  Check((Length(T) = 1) and (T[0] = ':chat'), 'the plain chat by the session it was given');
  T := ComputerStopTargets([':chat', 'shop'], ['desktop-chat-1', 'desktop-shop'], 'someone-elses');
  CheckEqInt(Length(T), 0, 'a turn another client started: none of these chats stop');
  T := ComputerStopTargets([':chat', 'shop'], ['desktop-chat-1', 'desktop-shop'], '');
  CheckEqInt(Length(T), 0, 'no conversation known: nothing stops');
  T := ComputerStopTargets([':research', 'shop'], ['', 'desktop-shop'], '');
  CheckEqInt(Length(T), 0, 'no conversation does not match a chat with no session');
  T := ComputerStopTargets(['shop', ':session:desktop-shop'], ['desktop-shop', 'Desktop-Shop'], 'desktop-shop');
  Check((Length(T) = 2) and (T[0] = 'shop') and (T[1] = ':session:desktop-shop'),
    'two windows on one conversation: both, whatever the case of the id');
  T := ComputerStopTargets(['a', 'b', 'c'], ['x'], 'x');
  Check((Length(T) = 1) and (T[0] = 'a'), 'a chat with no session listed is left alone');
  T := ComputerStopTargets([], [], 'x');
  CheckEqInt(Length(T), 0, 'nothing running: nothing to stop');
end;

procedure TestAnswerOnce;
begin
  Check(not ComputerAnswer('cu-nobody-1', '{"ok":true}'), 'an answer nobody waits for is refused (404)');
  WriteLn('  ok: an answer to no request is refused');
end;

var
  S, Local: TFakeScreen;
  P: TClientPerson;
begin
  ForceDirectories(GetHome);
  AppCfg := TConfig.Create;
  P := TClientPerson.Create;
  S := TFakeScreen.Create(1000, 500);
  Local := TFakeScreen.Create(640, 480);
  SetScreenBackendForTests(Local);
  try
    TestOffered(S, P);
    TestCaptureAndClick(S, P);
    S.Free; S := TFakeScreen.Create(1000, 500);
    TestPointAndOverlay(S, P);
    S.Free; S := TFakeScreen.Create(1000, 500);
    TestFloors(S, P);
    TestLookOnlyRefusal(S, P);
    TestLookOnlyAct(S, P);
    CheckEqInt(Local.Captures, 0, 'the gateway''s own screen was never captured while a client offered');
    TestSilentAndGone(S, P);
    TestInjectingOnlyAroundKeys(S, P);
    TestStopDuringGlide(S, P);
    S.Free; S := TFakeScreen.Create(1000, 500);
    TestBatchOnClient(S, P);
    S.Free; S := TFakeScreen.Create(1000, 500);
    TestClientsOwnChecks(S, P);
    S.Free; S := TFakeScreen.Create(1000, 500);
    TestOldClient(S, P);
    TestAnswerOnce;
    TestStopTargets;
  finally
    SetScreenBackendForTests(nil);
    Disp := nil;
    FreeAndNil(Reg);
    S.Free;
    Local.Free;
    P.Free;
    AppCfg.Free;
  end;
  WriteLn('computer_use_client_tests: all passed');
end.
