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
  PasClaw.Desktop.Events,
  PasClaw.Desktop.Computer,
  PasClaw.ComputerUse.Act,
  PasClaw.Tools.ComputerUse;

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
    Captures, Clicks, Types, Keys: Integer;
    LastClick: TScreenPoint;
    LastTyped: string;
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
begin Err := ''; Pointer.X := X; Pointer.Y := Y; Result := True; end;

function TFakeScreen.Click(X, Y, Button, Count: Integer; out Err: string): Boolean;
begin
  Err := ''; Inc(Clicks); Pointer.X := X; Pointer.Y := Y; LastClick := Pointer; Result := True;
end;

function TFakeScreen.Scroll(X, Y, DX, DY: Integer; out Err: string): Boolean;
begin Err := ''; Pointer.X := X; Pointer.Y := Y; Result := True; end;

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
begin Err := ''; Result := True; end;

{ ---- the person at the client ---- }

type
  TClientPerson = class(TCUAsker)
  public
    Yes: Boolean;
    Asked: Integer;
    LastWhat: string;
    function Allow(const Req: TCURequest; const What: string;
      out WasAsked: Boolean; out Refusal: string): Boolean; override;
    procedure Injecting(On: Boolean); override;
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
    Refusal := 'Refused: the person at this computer said no.';
end;

{ ---- the stand-in Studio ---- }

type
  TClientMode = (cmAnswer, cmSilent, cmVanish);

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

procedure TestOffered(S: TFakeScreen; P: TClientPerson);
var
  C: TFakeStudio;
begin
  Setup(False);
  CheckEqInt(ToolCount, 0, 'no client, computer use off: no screen tool at all');
  C := TFakeStudio.Create(1, 'Kim''s laptop', S, P);
  try
    CheckEqInt(ToolCount, 2, 'a client that offers look: the two that look');
    CheckHas(Described('screen_capture'), '"Kim''s laptop"', 'the description names the client''s computer');
    CheckHas(Described('screen_capture'), 'not the computer PasClaw itself runs on', 'and says it is not the gateway''s');
    Check(Described('screen_click') = '', 'look only: no screen_click');
  finally
    C.Free;
  end;
  CheckEqInt(ToolCount, 0, 'the client gone: no screen tool again');
  C := TFakeStudio.Create(2, 'Kim''s laptop', S, P);
  try
    CheckEqInt(ToolCount, 7, 'a client that offers act: all seven');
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
    CheckEqInt(ToolCount, 2, 'the most recent offer wins: look only');
    R := Call('screen_capture', '{}');
    CheckHas(R, '"second"', 'the capture went to the newest');
    CheckEqInt(A.RequestCount, 0, 'not to the older one');
    L.Free;
    L := nil;
    CheckEqInt(ToolCount, 7, 'the newest gone: the older one, with act');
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
    CheckEqInt(ToolCount, 2, 'a client is preferred over the gateway''s own screen, at its level');
    R := Reg.RunTool('screen_capture', '{}', Err);
    CheckHas(R, '"viewer"', 'and the capture goes to the client, not the gateway''s screen');
  finally
    L.Free;
  end;
  CheckEqInt(ToolCount, 7, 'the client gone: the gateway''s own seven');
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
    CheckStr(Trim(GTrail), 'ask- on type+ off', 'typing: asked with the keyboard free, marked only around the typing (' + Body + ')');
    GTrail := '';
    Body := CUPerformJSON(S, 'key', 'screen_key', '{"keys":"ctrl+s tab","quiet_ms":0}', P,
      JoinPath(GetHome, 'inject-key.png'));
    CheckStr(Trim(GTrail), 'ask- on keys+ off on keys+ off', 'keys: asked with the keyboard free, marked around each chord (' + Body + ')');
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
    TestFloors(S, P);
    TestLookOnlyRefusal(S, P);
    TestLookOnlyAct(S, P);
    CheckEqInt(Local.Captures, 0, 'the gateway''s own screen was never captured while a client offered');
    TestSilentAndGone(S, P);
    TestInjectingOnlyAroundKeys(S, P);
    TestAnswerOnce;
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
